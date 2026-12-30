-- | Singing request format, score-to-phrase extraction, voice folder loading,
-- external runner invocation with deterministic seeding and phrase caching,
-- and timeline materialization for @sung@ voices.
module NeoMusic.Voice
  ( VoiceNoteKind (..), VoiceNote (..), VoiceControl (..), VoicePhrase (..)
  , VoiceRef (..), VoiceRequest (..), PhraseResult (..), VoiceResponse (..)
  , VoiceRunnerConfig (..), VoiceBackend (..)
  , scorePhrases, encodeVoiceRequest, parseVoiceResponse
  , defaultVoiceCacheDir, defaultSoulXDir, runnerCandidates, findVoiceRunner
  , scriptPlaces, scriptPlacesFrom
  , defaultVoiceRunnerConfig, runVoiceRunner
  , loadVoiceRef, hasSungPerformance, synthesizeTimeline
  ) where

import qualified Control.Exception as E
import Control.Monad (filterM, forM)
import Data.Char (chr, isHexDigit, ord)
import Data.List (intercalate, nub)
import qualified Data.Map.Strict as M
import Data.Ratio (denominator)
import qualified Data.Vector.Unboxed as VU
import qualified NeoMusic.Audio as A
import NeoMusic.Language (Document (..), parseDocument)
import NeoMusic.Recording (Recording (..), Region (..), SampleSet (..), readRecording)
import NeoMusic.Score
import NeoMusic.VoiceFolder (singerHome, voiceHint)
import Numeric (showFFloat, showHex)
import System.Directory
  ( XdgDirectory (XdgCache), canonicalizePath, doesFileExist, findExecutable
  , getXdgDirectory )
import System.Environment (getExecutablePath, lookupEnv)
import System.Exit (ExitCode (..))
import System.FilePath (takeDirectory, (</>))
import System.IO (hClose, hPutStr)
import System.IO.Temp (withSystemTempFile)
import System.Process (readProcessWithExitCode)
import Text.Parsec hiding (Line)
import Text.Parsec.String (Parser)

-- | Role of a note inside a sung phrase (SoulX-Singer note types 1, 2, 3).
data VoiceNoteKind = VoiceRest | VoiceSyllable | VoiceHold | VoicePhones [String]
  deriving (Eq, Show)

-- | One note in a sung phrase, timed in performed seconds.
data VoiceNote = VoiceNote
  { vnKind :: VoiceNoteKind
  , vnWord :: String        -- ^ syllable text (empty for rest/hold)
  , vnHyphen :: Bool        -- ^ True when hyphen-joined to the next syllable
  , vnMidi :: Int           -- ^ MIDI pitch 0..127 (0 for rest)
  , vnDuration :: Double    -- ^ performed duration in seconds
  } deriving (Eq, Show)

data VoiceControl = ScoreControl | MelodyControl
  deriving (Eq, Show)

data VoicePhrase = VoicePhrase
  { vpId :: String
  , vpLanguage :: String
  , vpControl :: VoiceControl
  , vpNotes :: [VoiceNote]
  , vpF0 :: [Double]
  , vpOutput :: Maybe FilePath
  } deriving (Eq, Show)

data VoiceRef = VoiceRef
  { vrWav :: FilePath
  , vrPrompt :: VoicePhrase
  } deriving (Eq, Show)

data VoiceRequest = VoiceRequest
  { reqVersion :: Int
  , reqEngine :: String
  , reqDevice :: String
  , reqVoice :: VoiceRef
  , reqPhrases :: [VoicePhrase]
  } deriving (Eq, Show)

data PhraseResult = PhraseResult
  { prId :: String
  , prHash :: String
  , prSeed :: Int
  , prWav :: FilePath
  , prCached :: Bool
  } deriving (Eq, Show)

data VoiceResponse = VoiceResponse
  { resVersion :: Int
  , resEngine :: String
  , resCacheDir :: FilePath
  , resPhrases :: [PhraseResult]
  } deriving (Eq, Show)

data VoiceBackend = SoulXBackend | MockBackend
  deriving (Eq, Show)

data VoiceRunnerConfig = VoiceRunnerConfig
  { vrcScript :: Maybe FilePath
  , vrcPython :: Maybe FilePath
  , vrcSoulXDir :: FilePath
  , vrcCacheDir :: FilePath
  , vrcBackend :: VoiceBackend
  , vrcDevice :: String
  } deriving (Eq, Show)

-- | Extract every lyricked phrase from a score with its instrument name,
-- performed onset in seconds, and 'VoicePhrase' ready for the singing runner.
-- Tempo changes are baked into each note's performed duration in seconds.
-- This is the line as written; 'synthesizeTimeline' adds the lead-in the singer needs.
scorePhrases :: Performance -> Score -> Either String [(Name, Double, VoicePhrase)]
scorePhrases perf sc = do
  validate perf sc
  ls <- vocalLines (const True) perf sc
  pure [(part, startSec, buildVoicePhrase (part ++ "-" ++ show idx) False startSec endSec ns)
       | (idx, VocalLine part startSec endSec ns) <- zip [0 :: Int ..] ls]

-- JSON encoding --------------------------------------------------------------

encodeVoiceRequest :: VoiceRequest -> String
encodeVoiceRequest req =
  jsonObj
    [ ("version", show (reqVersion req))
    , ("engine", jsonStr (reqEngine req))
    , ("device", jsonStr (reqDevice req))
    , ("voice", encodeVoiceRef (reqVoice req))
    , ("phrases", jsonArr (map encodeVoicePhrase (reqPhrases req)))
    ]

encodeVoiceRef :: VoiceRef -> String
encodeVoiceRef ref =
  jsonObj
    [ ("wav", jsonStr (vrWav ref))
    , ("prompt", encodeVoicePhrase (vrPrompt ref))
    ]

encodeVoicePhrase :: VoicePhrase -> String
encodeVoicePhrase p =
  jsonObj
    ( [ ("id", jsonStr (vpId p))
      , ("language", jsonStr (vpLanguage p))
      , ("control", jsonStr (case vpControl p of ScoreControl -> "score"; MelodyControl -> "melody"))
      , ("notes", jsonArr (map encodeVoiceNote (vpNotes p)))
      , ("f0", jsonArr (map jsonNum (vpF0 p)))
      ]
      ++ [("output", jsonStr out) | Just out <- [vpOutput p]]
    )

encodeVoiceNote :: VoiceNote -> String
encodeVoiceNote note =
  jsonObj $
    [ ("kind", jsonStr (case vnKind note of VoiceRest -> "rest"; VoiceSyllable -> "syllable"; VoiceHold -> "hold"; VoicePhones _ -> "syllable"))
    , ("word", jsonStr (vnWord note))
    , ("hyphen", if vnHyphen note then "true" else "false")
    , ("midi", show (vnMidi note))
    , ("duration", jsonNum (vnDuration note))
    ] ++ [("phones", jsonArr (map jsonStr phones)) | VoicePhones phones <- [vnKind note]]

jsonObj :: [(String, String)] -> String
jsonObj kvs = "{" ++ intercalate "," [jsonStr k ++ ":" ++ v | (k, v) <- kvs] ++ "}"

jsonArr :: [String] -> String
jsonArr xs = "[" ++ intercalate "," xs ++ "]"

jsonNum :: Double -> String
jsonNum x = showFFloat (Just 6) x ""

jsonStr :: String -> String
jsonStr s = "\"" ++ concatMap esc s ++ "\""
  where
    esc '"' = "\\\""
    esc '\\' = "\\\\"
    esc '\b' = "\\b"
    esc '\f' = "\\f"
    esc '\n' = "\\n"
    esc '\r' = "\\r"
    esc '\t' = "\\t"
    esc c
      | ord c < 0x20 =
          let h = showHex (ord c) ""
          in "\\u" ++ replicate (4 - length h) '0' ++ h
      | otherwise = [c]

-- JSON decoding for VoiceResponse --------------------------------------------

data JVal
  = JObj [(String, JVal)]
  | JArr [JVal]
  | JStr String
  | JNum Double
  | JBool Bool
  | JNull
  deriving (Eq, Show)

parseVoiceResponse :: String -> Either String VoiceResponse
parseVoiceResponse input = do
  val <- either (Left . ("invalid voice runner JSON: " ++) . show) Right (parse (jSpace *> jVal <* jSpace <* eof) "voice-runner" input)
  obj <- expectObj val
  ver <- expectInt =<< requireField "version" obj
  eng <- expectStr =<< requireField "engine" obj
  cdir <- expectStr =<< requireField "cache_dir" obj
  arr <- expectArr =<< requireField "phrases" obj
  ps <- mapM decodePhrase arr
  pure (VoiceResponse ver eng cdir ps)
  where
    decodePhrase v = do
      o <- expectObj v
      pid <- expectStr =<< requireField "id" o
      h <- expectStr =<< requireField "hash" o
      sd <- expectInt =<< requireField "seed" o
      w <- expectStr =<< requireField "wav" o
      c <- expectBool =<< requireField "cached" o
      pure (PhraseResult pid h sd w c)
    requireField k o = maybe (Left ("missing JSON field: " ++ k)) Right (lookup k o)
    expectObj (JObj o) = Right o
    expectObj _ = Left "expected JSON object"
    expectArr (JArr xs) = Right xs
    expectArr _ = Left "expected JSON array"
    expectStr (JStr s) = Right s
    expectStr _ = Left "expected JSON string"
    expectBool (JBool b) = Right b
    expectBool _ = Left "expected JSON boolean"
    expectInt (JNum x) = Right (round x)
    expectInt _ = Left "expected JSON integer"

jSpace :: Parser ()
jSpace = skipMany (oneOf " \t\r\n")

jVal :: Parser JVal
jVal = jObj <|> jArr <|> (JStr <$> jStr) <|> jBool <|> jNull <|> jNum

jObj :: Parser JVal
jObj = JObj <$> between (char '{' *> jSpace) (jSpace *> char '}') (sepBy pair (try (jSpace *> char ',' *> jSpace)))
  where pair = (,) <$> jStr <* jSpace <* char ':' <* jSpace <*> jVal

jArr :: Parser JVal
jArr = JArr <$> between (char '[' *> jSpace) (jSpace *> char ']') (sepBy jVal (try (jSpace *> char ',' *> jSpace)))

jStr :: Parser String
jStr = between (char '"') (char '"') (many jChar)
  where
    jChar = (char '\\' *> jEsc) <|> noneOf "\"\\"
    jEsc =
      ('"' <$ char '"')
      <|> ('\\' <$ char '\\')
      <|> ('/' <$ char '/')
      <|> ('\b' <$ char 'b')
      <|> ('\f' <$ char 'f')
      <|> ('\n' <$ char 'n')
      <|> ('\r' <$ char 'r')
      <|> ('\t' <$ char 't')
      <|> (char 'u' *> (chr . read . ("0x" ++) <$> count 4 (satisfy isHexDigit)))

jBool :: Parser JVal
jBool = (JBool True <$ string "true") <|> (JBool False <$ string "false")

jNull :: Parser JVal
jNull = JNull <$ string "null"

jNum :: Parser JVal
jNum = do
  s <- option "" (string "-")
  a <- many1 digit
  b <- option "" ((:) <$> char '.' <*> many1 digit)
  e <- option "" (do c <- oneOf "eE"; sg <- option "" ((:[]) <$> oneOf "+-"); ds <- many1 digit; pure (c : sg ++ ds))
  pure (JNum (read (s ++ a ++ b ++ e)))

-- Runner discovery & execution -----------------------------------------------

defaultVoiceCacheDir :: IO FilePath
defaultVoiceCacheDir = do
  env <- lookupEnv "NEOMUSIC_VOICE_CACHE"
  case env of
    Just p | not (null p) -> pure p
    _ -> getXdgDirectory XdgCache ("neomusic" </> "voice-cache")

-- | The singer's folder, which @neomusic singer fetch@ fills: @NEOMUSIC_SINGER_HOME@,
-- else @soulx-singer@ in the XDG data directory.
defaultSoulXDir :: IO FilePath
defaultSoulXDir = singerHome

-- | Where scripts/voice-runner.py may live: Homebrew share, beside the binary,
-- or inside a source checkout.
runnerCandidates :: FilePath -> FilePath -> Bool -> [FilePath]
runnerCandidates exeDir cwd inCheckout =
  [ takeDirectory exeDir </> "share" </> "neomusic" </> script
  , exeDir </> script ] ++ [cwd </> script | inCheckout]
  where script = "scripts" </> "voice-runner.py"

findVoiceRunner :: IO (Maybe FilePath)
findVoiceRunner = do
  found <- scriptPlaces "voice-runner.py" >>= filterM doesFileExist
  pure (case found of (f : _) -> Just f; [] -> Nothing)

-- | Every place a script neomusic ships (by its name in scripts/) is looked
-- for, in order, for this executable and working directory.
scriptPlaces :: FilePath -> IO [FilePath]
scriptPlaces name = do
  -- canonicalizePath resolves Homebrew's bin/ symlink to the Cellar, where
  -- share/neomusic sits beside bin/ in the same keg.
  exeDir <- takeDirectory <$> (getExecutablePath >>= canonicalizePath)
  scriptPlacesFrom exeDir "." name

-- | 'scriptPlaces' for an executable in @exeDir@ run from @cwd@: the Homebrew
-- layout (@bin/../share/neomusic@), an unpacked release archive (the script
-- beside the binary), the checkout the binary was built in, then a checkout
-- that is the working directory.
--
-- The binary's own checkout is found by walking up from @exeDir@ to a folder
-- holding @neomusic.cabal@. Without it a binary from @cabal build@, which sits
-- deep in @dist-newstyle@, found its scripts only when started from the
-- checkout's top folder (issue 57). It comes before the working directory
-- because those are the scripts the binary was built with.
scriptPlacesFrom :: FilePath -> FilePath -> FilePath -> IO [FilePath]
scriptPlacesFrom exeDir cwd name = do
  own <- checkoutAbove exeDir
  inCheckout <- doesFileExist (cwd </> "neomusic.cabal")
  pure (nub ([ takeDirectory exeDir </> "share" </> "neomusic" </> script, exeDir </> script ]
    ++ [dir </> script | Just dir <- [own]] ++ [cwd </> script | inCheckout]))
  where
    script = "scripts" </> name
    checkoutAbove dir = do
      here <- doesFileExist (dir </> "neomusic.cabal")
      let parent = takeDirectory dir
      if here then pure (Just dir) else if parent == dir then pure Nothing else checkoutAbove parent

defaultVoiceRunnerConfig :: IO VoiceRunnerConfig
defaultVoiceRunnerConfig = do
  script <- findVoiceRunner
  soulxDir <- defaultSoulXDir
  cacheDir <- defaultVoiceCacheDir
  deviceEnv <- lookupEnv "NEOMUSIC_SINGER_DEVICE"
  let venvPy = soulxDir </> "venv" </> "bin" </> "python"
  hasVenv <- doesFileExist venvPy
  python <- if hasVenv then pure (Just venvPy) else findExecutable "python3"
  pure VoiceRunnerConfig
    { vrcScript = script
    , vrcPython = python
    , vrcSoulXDir = soulxDir
    , vrcCacheDir = cacheDir
    , vrcBackend = SoulXBackend
    , vrcDevice = maybe "auto" (\d -> if null d then "auto" else d) deviceEnv  -- the Apple GPU if it can sing, else the CPU
    }

-- | Run the external singing runner with a 'VoiceRequest' and parse its JSON response.
runVoiceRunner :: VoiceRunnerConfig -> VoiceRequest -> IO (Either String VoiceResponse)
runVoiceRunner cfg = runVoiceJson cfg . encodeVoiceRequest

runVoiceJson :: VoiceRunnerConfig -> String -> IO (Either String VoiceResponse)
runVoiceJson cfg request = do
  case (vrcScript cfg, vrcPython cfg) of
    (Nothing, _) -> do
      places <- scriptPlaces "voice-runner.py"
      pure (Left ("voice runner scripts/voice-runner.py was not found; an install from Hackage leaves it out, so sung audio needs Homebrew, a release archive or a checkout. Looked for " ++ intercalate ", " places))
    (_, Nothing) ->
      pure (Left "python3 was not found on PATH (needed by scripts/voice-runner.py)")
    (Just script, Just python) ->
      withSystemTempFile "neomusic-voice-req.json" $ \reqPath h -> do
        hPutStr h request
        hClose h
        let backendArg = case vrcBackend cfg of SoulXBackend -> "soulx"; MockBackend -> "mock"
            args =
              [ script
              , "--request", reqPath
              , "--cache-dir", vrcCacheDir cfg
              , "--soulx-dir", vrcSoulXDir cfg
              , "--device", vrcDevice cfg
              , "--backend", backendArg
              ]
        (code, out, err) <- readProcessWithExitCode python args ""
        case code of
          ExitSuccess -> pure (parseVoiceResponse out)
          ExitFailure rc ->
            let detail = if null err then out else err
            in pure (Left ("voice runner failed (exit " ++ show rc ++ "): " ++ detail))

-- Voice folders & timeline synthesis -----------------------------------------

-- | Whether any declared instrument in a performance uses a 'A.Sung' voice.
hasSungPerformance :: Performance -> Bool
hasSungPerformance perf = any (A.hasSung . timbre) (M.elems (instruments perf))

-- | Load a voice folder (@voice.wav@ + @voice.neomusic@) into a 'VoiceRef'.
loadVoiceRef :: FilePath -> IO (Either String VoiceRef)
loadVoiceRef dir = do
  let wavPath = dir </> "voice.wav"
      scorePath = dir </> "voice.neomusic"
  hasWav <- doesFileExist wavPath
  hasScore <- doesFileExist scorePath
  if not hasWav then pure (Left (dir ++ ": missing voice.wav" ++ voiceHint dir))
  else if not hasScore then pure (Left (dir ++ ": missing voice.neomusic"))
  else do
    raw <- E.try (readFile scorePath >>= \t -> length t `seq` pure t) :: IO (Either E.IOException String)
    case raw of
      Left e -> pure (Left (scorePath ++ ": " ++ show e))
      Right text -> pure $ do
        doc <- either (Left . ((scorePath ++ ": ") ++)) Right (parseDocument text)
        VocalLine _ _ end ns <- either (Left . ((scorePath ++ ": ") ++)) Right
          (vocalReference (performance doc) (score doc))
        -- SoulX drops the target F0 if the prompt lacks F0. Sample the entire
        -- reference on one frame grid, including any gaps between phrases.
        pure (VoiceRef wavPath (buildVoicePhrase "prompt" True 0 end ns))

-- | Every 'A.Sung' voice folder path referenced inside a voice expression.
sungDirs :: A.Voice -> [FilePath]
sungDirs voice = nub (go voice)
  where
    go v = case v of
      A.Sung dir -> [dir]
      A.Gain _ x -> go x
      A.Bend _ x -> go x
      A.Lowpass _ _ x -> go x
      A.Highpass _ x -> go x
      A.Bandpass _ _ x -> go x
      A.Drive _ x -> go x
      A.Unison _ _ _ x -> go x
      A.Pan _ x -> go x
      A.Bus x -> go x
      a A.:& b -> go a ++ go b
      _ -> []

-- | Replace every 'A.Sung' leaf in a voice expression with a fixed-speed
-- one-shot 'A.Sampled' recording of the synthesized phrase, preserving all
-- surrounding shapers (gain, filters, drive, pan, bus, mix).
substituteSung :: (FilePath -> Either String Recording) -> A.Voice -> Either String A.Voice
substituteSung resolve = go
  where
    go v = case v of
      A.Sung dir -> do
        rec <- resolve dir
        let reg = Region
              { regionRecording = rec
              , regionPitch = 69
              , regionKeys = (0, 127)
              , regionVelocities = (1, 127)
              , regionGain = 1
              , regionTake = (1, 1)
              , regionLoop = Nothing
              , regionSustainLoop = False
              , regionFixed = Just 1
              , regionOneShot = True
              , regionGroup = Nothing
              , regionRelease = False
              , regionDecay = 0
              }
        pure (A.Sampled (SampleSet (recordingPath rec) [reg]))
      A.Gain m x -> A.Gain m <$> go x
      A.Bend m x -> A.Bend m <$> go x
      A.Lowpass m r x -> A.Lowpass m r <$> go x
      A.Highpass m x -> A.Highpass m <$> go x
      A.Bandpass m w x -> A.Bandpass m w <$> go x
      A.Drive m x -> A.Drive m <$> go x
      A.Unison k c w x -> A.Unison k c w <$> go x
      A.Pan m x -> A.Pan m <$> go x
      A.Bus x -> A.Bus <$> go x
      a A.:& b -> (A.:&) <$> go a <*> go b
      other -> pure other

-- | Synthesize a score to a 'A.Timeline', resolving any 'A.Sung' voices via
-- the external singing runner (with phrase caching) and playing each phrase
-- through the instrument's shapers, gain, pan, send, and per-note dynamics.
-- Scores without 'A.Sung' voices take the pure 'render' path directly.
synthesizeTimeline :: VoiceRunnerConfig -> Performance -> Score -> IO (Either String A.Timeline)
synthesizeTimeline cfg perf sc = case spokenCues sc of
  [] -> synthesizeSung cfg perf sc
  cues -> case validate perf sc of
    Left err -> pure (Left err)
    Right () -> do
      base <- synthesizeSung cfg perf (withoutSpeech sc)
      case base of
        Left err -> pure (Left err)
        Right timeline -> do
          let ids = map show [1 :: Int .. length cues]
              phrase pid (_,text,_,_) = jsonObj [("id",jsonStr pid),("text",jsonStr text)]
              request = jsonObj [("version","1"),("engine",jsonStr "speech"),
                                  ("phrases",jsonArr (zipWith phrase ids cues))]
          reply <- runVoiceJson cfg request
          case reply of
            Left err -> pure (Left err)
            Right resp -> do
              let files = M.fromList [(prId r,prWav r) | r <- resPhrases resp]
              notes <- forM (zip ids cues) $ \(pid,(part,_,from,to)) -> case M.lookup pid files of
                Nothing -> pure (Left ("missing speech recording for cue " ++ pid))
                Just path -> do
                  loaded <- readRecording path
                  pure $ do
                    rec <- loaded
                    let begin = beatSeconds perf sc from
                        available = beatSeconds perf sc to - begin
                        recorded = fromIntegral (recordingFrames rec) / recordingRate rec
                        inst = instruments perf M.! part
                    if recorded > available + 1e-9 then Left ("speech in " ++ part ++ ": recorded "
                      ++ show recorded ++ " s, available " ++ show available ++ " s")
                    else do
                      voice <- substituteSung (const (Right rec)) (A.Sung "")
                      pure (A.Note begin 440 recorded voice 1 (gain inst) (pan inst) (send inst)
                              (A.Flat 0) (A.Flat 1) (Just part) Nothing)
              pure $ do
                spoken <- sequence notes
                pure timeline {A.notes = A.notes timeline ++ spoken}

synthesizeSung :: VoiceRunnerConfig -> Performance -> Score -> IO (Either String A.Timeline)
synthesizeSung cfg perf sc
  | not (hasSungPerformance perf) = pure (render perf sc)
  | otherwise = case prepareSung perf sc of
      Left e -> pure (Left e)
      Right (baseTimeline, sungPhrases) -> do
        let dirs = nub [d | sp <- sungPhrases, d <- spDirs sp]
        synthResults <- forM dirs $ \dir -> do
          refRes <- loadVoiceRef dir
          case refRes of
            Left e -> pure (Left e)
            Right ref -> do
              let needed = [spPhrase sp | sp <- sungPhrases, dir `elem` spDirs sp]
                  req = VoiceRequest
                    { reqVersion = 1
                    , reqEngine = "soulx-singer"
                    , reqDevice = vrcDevice cfg
                    , reqVoice = ref
                    , reqPhrases = needed
                    }
              runRes <- runVoiceRunner cfg req
              case runRes of
                Left e -> pure (Left e)
                Right resp -> do
                  recs <- forM (resPhrases resp) $ \pr -> do
                    r <- readRecording (prWav pr)
                    pure (fmap (\rec -> ((dir, prId pr), rec)) r)
                  pure (sequence recs)
        pure $ do
          wavMap <- M.fromList . concat <$> sequence synthResults
          let isSungNote note = case A.notePart note of
                Nothing -> False
                Just p -> maybe False (A.hasSung . timbre) (M.lookup p (instruments perf))
              nonSungNotes = filter (not . isSungNote) (A.notes baseTimeline)
          sungNotes <- forM sungPhrases $ \sp -> do
            let inst = instruments perf M.! spPart sp
                pid = vpId (spPhrase sp)
                lookupRec d = maybe (Left ("missing synthesized audio for phrase " ++ pid))
                  (Right . dropStart (spSkipSec sp)) (M.lookup (d, pid) wavMap)
            voice' <- substituteSung lookupRec (timbre inst)
            pure A.Note
              { A.start = spOnsetSec sp
              , A.hz = 440
              , A.duration = spDurSec sp
              , A.sound = voice'
              , A.velocity = 1
              , A.gain = gain inst
              , A.pan = pan inst
              , A.send = send inst
              , A.pitchMod = A.Flat 0
              , A.loudness = spLoudness sp
              , A.notePart = Just (spPart sp)
              , A.noteChoked = Nothing
              }
          pure (baseTimeline { A.notes = nonSungNotes ++ sungNotes })

-- | A sung line's place in the song, from where the voice can first be heard.
data SungPhrasePlan = SungPhrasePlan
  { spPart :: Name
  , spDirs :: [FilePath]
  , spOnsetSec :: Double
  , spDurSec :: Double
  , spSkipSec :: Double -- ^ Cut from the recording's start: the lead-in nobody hears.
  , spLoudness :: A.Contour
  , spPhrase :: VoicePhrase
  }

prepareSung :: Performance -> Score -> Either String (A.Timeline, [SungPhrasePlan])
prepareSung perf sc = do
  baseTimeline <- render perf sc
  ls <- vocalLines (A.hasSung . timbre) perf sc
  let plans =
        [ SungPhrasePlan part (sungDirs (timbre inst)) start (end - start) (start - (begin - lead))
            (phraseLoudness early start end ns) phrase
        | (idx, VocalLine part begin end ns) <- zip [0 :: Int ..] ls
        , let inst = instruments perf M.! part
              (lead, phrase) = withLeadIn (buildVoicePhrase (part ++ "-" ++ show idx) False begin end ns)
              firstNote = minimum [slotStart s | VocalNote _ _ _ s <- ns]
              -- One voice sings one line at a time, so it waits for the line before to end.
              free = maximum (0 : [ slotStart s + slotLength s
                | VocalLine other _ _ earlier <- ls, other == part
                , VocalNote _ _ _ s <- earlier, slotStart s < firstNote ])
              early = max 0 (min fadeIn (firstNote - free))
              start = min begin (firstNote - early) ]
  pure (baseTimeline, plans)

-- | Seconds of silence the singer gets before a line's first word. Every example
-- SoulX-Singer ships with opens with 0.13 to 0.31 s of it. Without any, the model
-- starts the line at full voice and swallows its first consonant.
leadIn :: Double
leadIn = 0.24

-- | Seconds before a line's first note over which the voice fades in, so a consonant
-- can come just ahead of the beat. Of 318 sung words, 40 were misheard with the voice
-- muted until the beat, 27 with this, and 26 with all of the lead-in heard, which
-- also let some vowels start a sixth of a second early.
fadeIn :: Double
fadeIn = 0.1

-- | A line with at least 'leadIn' of rest before its first word, and how much was
-- added. Every line gets the same, whatever comes before it, so moving a line
-- in the score doesn't make the singer sing it again.
withLeadIn :: VoicePhrase -> (Double, VoicePhrase)
withLeadIn phrase = (added, phrase
  { vpNotes = [VoiceNote VoiceRest "" False 0 (opening + added) | opening + added > 0] ++ sung
  , vpF0 = if null (vpF0 phrase) then [] else replicate frames 0 ++ vpF0 phrase })
  where
    (opening, sung) = case vpNotes phrase of
      VoiceNote VoiceRest _ _ _ len : more -> (len, more)
      notes -> (0, notes)
    -- Whole frames, so the pitch curve stays on the model's 50 Hz grid.
    frames = max 0 (ceiling ((leadIn - opening) * 50 - 1e-6)) :: Int
    added = fromIntegral frames / 50

-- | A note's level, faded in from this many seconds before the note. If the level itself
-- opens with a short fade-in, that runs early too: at the beat it would leave a hole
-- between a consonant and its vowel. The level then waits until the note has come as far.
openEarly :: Double -> Double -> A.Contour -> A.Contour
openEarly early len curve
  | early <= 0 = curve
  | otherwise = A.Breaks [(0, 0), (early / (early + len), 1)] A.:*. A.Warp ([segment 0 rise 0 risen | rise > 0]
      ++ [segment rise (early + rise) risen waited, segment (early + rise) (early + len) waited 1]) curve
  where
    -- Where the level first peaks in the note's opening 50 ms: 0 unless it rises.
    rise = negate (snd (maximum [ (A.contourAt curve (t / len), negate t)
                                | ms <- [0 .. 50 :: Int], let t = fromIntegral ms / 1000, t <= len / 2 ]))
    risen = rise / len
    waited = risen + 1e-9 -- a clock can't stand still
    segment from to a b = A.ClockSegment (from / (early + len)) (to / (early + len)) a b 0

-- | A recording without its first seconds.
dropStart :: Double -> Recording -> Recording
dropStart seconds rec
  | cut <= 0 = rec
  | otherwise = rec
      { recordingFrames = recordingFrames rec - cut
      , recordingAudio = map (VU.drop cut) (recordingAudio rec) }
  where cut = round (seconds * recordingRate rec) :: Int

-- | Gaps in the performed notes become rests, including lag and short gates.
-- Pitch and expression use the very same tempo-warped slots as ordinary notes.
buildVoicePhrase :: String -> Bool -> Double -> Double -> [VocalNote] -> VoicePhrase
buildVoicePhrase pid reference begin end ns = VoicePhrase
  { vpId = pid
  , vpLanguage = "English"
  , vpControl = if melody then MelodyControl else ScoreControl
  , vpNotes = go begin ns
  , vpF0 = if reference || melody then frames else []
  , vpOutput = Nothing
  }
  where
    melody = any moving ns
    moving (VocalNote ev _ _ _) =
      let (steps, cents, varying) = pitchParts (pitchShift ev)
      in varying /= Const 0 || cents /= 0 || denominator steps /= 1
    gap a b = [VoiceNote VoiceRest "" False 0 (b - a) | b - a > 1e-9]
    go t [] = gap t end
    go t (VocalNote _ lyric key s : more) =
      let note = case lyric of
            ManualSyllable w hyph -> VoiceNote VoiceSyllable w hyph key (slotLength s)
            Syllable w hyph -> VoiceNote VoiceSyllable w hyph key (slotLength s)
            Pronounced word _ _ phones -> VoiceNote (VoicePhones phones) word False key (slotLength s)
            UnknownWord word -> VoiceNote VoiceSyllable word False key (slotLength s)
            Hold -> VoiceNote VoiceHold "" False key (slotLength s)
      in gap t (slotStart s) ++ (note : go (slotStart s + slotLength s) more)
    -- SoulX-Singer uses 24000 Hz / 480 samples per frame.
    frameCount = max 1 (ceiling ((end - begin) * 50) :: Int)
    frames = [sampleAt (begin + (fromIntegral k + 0.5) / 50) ns | k <- [0 .. frameCount - 1]]
    sampleAt _ [] = 0
    sampleAt t (VocalNote _ _ _ s : more)
      | t < slotStart s = 0
      | t >= slotStart s + slotLength s = sampleAt t more
      | otherwise = slotHz s * 2 ** A.contourAt (slotPitch s) ((t - slotStart s) / slotLength s)

-- Keep the original curves. Sampling a few points aliases vibrato-rate level
-- changes, and interpolating between notes would bridge rests and velocity steps.
-- The first note's level starts this many seconds early.
phraseLoudness :: Double -> Double -> Double -> [VocalNote] -> A.Contour
phraseLoudness fade begin end ns = A.Sections
  [ (position (slotStart s - early), position to, openEarly early (to - slotStart s) (A.Flat (vel ev) A.:*. slotLoud s))
  | (VocalNote ev _ _ s, next, early) <- zip3 ns nextStarts (fade : repeat 0)
  , let to = min next (slotStart s + slotLength s) ]
  where
    -- Adding a duration back to its start can round past the next onset.
    nextStarts = [slotStart s | VocalNote _ _ _ s <- drop 1 ns] ++ [end]
    position t = max 0 (min 1 ((t - begin) / (end - begin)))
