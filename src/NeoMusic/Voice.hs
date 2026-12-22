-- | Singing request format, score-to-phrase extraction, voice folder loading,
-- external runner invocation with deterministic seeding and phrase caching,
-- and timeline materialization for @sung@ voices.
module NeoMusic.Voice
  ( VoiceNoteKind (..), VoiceNote (..), VoiceControl (..), VoicePhrase (..)
  , VoiceRef (..), VoiceRequest (..), PhraseResult (..), VoiceResponse (..)
  , VoiceRunnerConfig (..), VoiceBackend (..)
  , scorePhrases, encodeVoiceRequest, parseVoiceResponse
  , defaultVoiceCacheDir, defaultSoulXDir, runnerCandidates, findVoiceRunner
  , defaultVoiceRunnerConfig, runVoiceRunner
  , loadVoiceRef, hasSungPerformance, synthesizeTimeline
  ) where

import qualified Control.Exception as E
import Control.Monad (filterM, forM, forM_, unless, when)
import Data.Char (chr, isHexDigit, ord)
import Data.List (intercalate, nub)
import qualified Data.Map.Strict as M
import Data.Ratio (denominator, numerator)
import qualified NeoMusic.Audio as A
import NeoMusic.Language (Document (..), parseDocument)
import NeoMusic.Midi (midiPitch)
import NeoMusic.Pitch (Step (..), Tuning (..), freq)
import NeoMusic.Recording (Recording (..), Region (..), SampleSet (..), readRecording)
import NeoMusic.Score
import Numeric (showFFloat, showHex)
import System.Directory
  ( XdgDirectory (XdgCache, XdgData), canonicalizePath, doesFileExist, findExecutable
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
data VoiceNoteKind = VoiceRest | VoiceSyllable | VoiceHold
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
scorePhrases :: Performance -> Score -> Either String [(Name, Double, VoicePhrase)]
scorePhrases perf sc = do
  validate perf sc
  raw <- collect 0 sc
  let numbered = zip [0 :: Int ..] raw
  mapM build numbered
  where
    collect _ (Line _ _) = Right []
    collect _ (Silence _) = Right []
    collect at (a :>>: b) = do
      xs <- collect at a
      ys <- collect (at + scoreLength a) b
      pure (xs ++ ys)
    collect at (a :||: b) = do
      xs <- collect at a
      ys <- collect at b
      pure (xs ++ ys)
    collect at (Tempo _ s) = collect at s
    collect at node@(Lyrics _ _) = do
      (_, es) <- flattenLyrics node
      pure [(at, es)]

    build (idx, (startBeat, es)) = do
      let names = nub [instrument b | (b, _) <- es]
      partName <- case names of
        [p] -> Right p
        [] -> Left "sung phrase has no instrument"
        ps -> Left ("sung phrase spans multiple instruments: " ++ intercalate ", " ps)
      inst <- maybe (Left ("unknown instrument: " ++ partName)) Right (M.lookup partName (instruments perf))
      unless (pitchIdentity inst == Pitched)
        (Left ("sung instrument " ++ partName ++ " must be pitched"))
      phrase <- buildVoicePhrase perf sc (partName ++ "-" ++ show idx) partName inst startBeat es
      let onsetSec = beatSeconds perf sc startBeat
      pure (partName, onsetSec, phrase)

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
  jsonObj
    [ ("kind", jsonStr (case vnKind note of VoiceRest -> "rest"; VoiceSyllable -> "syllable"; VoiceHold -> "hold"))
    , ("word", jsonStr (vnWord note))
    , ("hyphen", if vnHyphen note then "true" else "false")
    , ("midi", show (vnMidi note))
    , ("duration", jsonNum (vnDuration note))
    ]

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

defaultSoulXDir :: IO FilePath
defaultSoulXDir = do
  env <- lookupEnv "NEOMUSIC_SINGER_HOME"
  case env of
    Just p | not (null p) -> pure p
    _ -> getXdgDirectory XdgData "soulx-singer"

-- | Where scripts/voice-runner.py may live: Homebrew share, beside the binary,
-- or inside a source checkout.
runnerCandidates :: FilePath -> FilePath -> Bool -> [FilePath]
runnerCandidates exeDir cwd inCheckout =
  [ takeDirectory exeDir </> "share" </> "neomusic" </> script
  , exeDir </> script ] ++ [cwd </> script | inCheckout]
  where script = "scripts" </> "voice-runner.py"

findVoiceRunner :: IO (Maybe FilePath)
findVoiceRunner = do
  exeDir <- takeDirectory <$> (getExecutablePath >>= canonicalizePath)
  inCheckout <- doesFileExist "neomusic.cabal"
  found <- filterM doesFileExist (runnerCandidates exeDir "." inCheckout)
  pure (case found of (f : _) -> Just f; [] -> Nothing)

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
    , vrcDevice = maybe "cpu" (\d -> if null d then "cpu" else d) deviceEnv
    }

-- | Run the external singing runner with a 'VoiceRequest' and parse its JSON response.
runVoiceRunner :: VoiceRunnerConfig -> VoiceRequest -> IO (Either String VoiceResponse)
runVoiceRunner cfg req = do
  case (vrcScript cfg, vrcPython cfg) of
    (Nothing, _) ->
      pure (Left "voice runner scripts/voice-runner.py was not found beside the neomusic binary or checkout")
    (_, Nothing) ->
      pure (Left "python3 was not found on PATH (needed by scripts/voice-runner.py)")
    (Just script, Just python) ->
      withSystemTempFile "neomusic-voice-req.json" $ \reqPath h -> do
        hPutStr h (encodeVoiceRequest req)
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
  if not hasWav then pure (Left (dir ++ ": missing voice.wav"))
  else if not hasScore then pure (Left (dir ++ ": missing voice.neomusic"))
  else do
    raw <- E.try (readFile scorePath >>= \t -> length t `seq` pure t) :: IO (Either E.IOException String)
    case raw of
      Left e -> pure (Left (scorePath ++ ": " ++ show e))
      Right text -> pure $ do
        doc <- either (Left . ((scorePath ++ ": ") ++)) Right (parseDocument text)
        ps <- either (Left . ((scorePath ++ ": ") ++)) Right (scorePhrases (performance doc) (score doc))
        case ps of
          [] -> Left (scorePath ++ ": voice reference score must contain a lyricked phrase")
          (_, _, firstPhrase) : more ->
            let allNotes = concat (vpNotes firstPhrase : [vpNotes p | (_, _, p) <- more])
                refPhrase = firstPhrase { vpId = "prompt", vpNotes = allNotes }
            in Right (VoiceRef wavPath refPhrase)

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
synthesizeTimeline cfg perf sc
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
                lookupRec d = maybe (Left ("missing synthesized audio for phrase " ++ pid)) Right (M.lookup (d, pid) wavMap)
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

data SungPhrasePlan = SungPhrasePlan
  { spPart :: Name
  , spDirs :: [FilePath]
  , spOnsetSec :: Double
  , spDurSec :: Double
  , spLoudness :: A.Contour
  , spPhrase :: VoicePhrase
  }

prepareSung :: Performance -> Score -> Either String (A.Timeline, [SungPhrasePlan])
prepareSung perf sc = do
  baseTimeline <- render perf sc
  (_, allEvents) <- flattenLyrics sc
  let sungParts = [name | (name, inst) <- M.toList (instruments perf), A.hasSung (timbre inst)]
  -- Every pitched note on a sung instrument must carry a lyric.
  forM_ allEvents $ \(be, ml) ->
    when (instrument be `elem` sungParts && not (null (pitches (event be))) && ml == Nothing)
      (Left ("sung instrument " ++ instrument be ++ " has notes without lyrics"))
  raw <- collectLyrics 0 sc
  let numbered = zip [0 :: Int ..] raw
  plans <- fmap concat $ forM numbered $ \(idx, (startBeat, lenBeat, es)) -> do
    let names = nub [instrument b | (b, _) <- es]
    case names of
      [p] | p `elem` sungParts -> do
        let inst = instruments perf M.! p
        unless (pitchIdentity inst == Pitched)
          (Left ("sung instrument " ++ p ++ " must be pitched"))
        phrase <- buildVoicePhrase perf sc (p ++ "-" ++ show idx) p inst startBeat es
        let onsetSec = beatSeconds perf sc startBeat
            endSec = beatSeconds perf sc (startBeat + lenBeat)
            durSec = max 1e-4 (endSec - onsetSec)
            loud = phraseLoudness perf sc startBeat onsetSec durSec es
        pure [SungPhrasePlan p (sungDirs (timbre inst)) onsetSec durSec loud phrase]
      _ -> pure []
  pure (baseTimeline, plans)
  where
    collectLyrics _ (Line _ _) = Right []
    collectLyrics _ (Silence _) = Right []
    collectLyrics at (a :>>: b) = do
      xs <- collectLyrics at a
      ys <- collectLyrics (at + scoreLength a) b
      pure (xs ++ ys)
    collectLyrics at (a :||: b) = do
      xs <- collectLyrics at a
      ys <- collectLyrics at b
      pure (xs ++ ys)
    collectLyrics at (Tempo _ s) = collectLyrics at s
    collectLyrics at node@(Lyrics _ _) = do
      (d, es) <- flattenLyrics node
      pure [(at, d, es)]

-- | SoulX-Singer F0 frame rate: 24000 Hz / 480 hop = 50 Hz (20 ms per frame).
f0FrameRate :: Double
f0FrameRate = 50

buildVoicePhrase :: Performance -> Score -> String -> Name -> Instrument -> Rational -> [(BeatEvent, Maybe Lyric)] -> Either String VoicePhrase
buildVoicePhrase perf sc pid partName inst startBeat es = do
  notes <- buildPhraseNotes perf sc partName inst startBeat 0 es
  let useMelody = any (\(be, _) -> not (null (pitches (event be))) && hasPitchMotion (event be)) es
      totalSec = sum (map vnDuration notes)
      f0Vals = if useMelody then computePhraseF0 perf sc inst startBeat totalSec es else []
  pure VoicePhrase
    { vpId = pid
    , vpLanguage = "English"
    , vpControl = if useMelody then MelodyControl else ScoreControl
    , vpNotes = notes
    , vpF0 = f0Vals
    , vpOutput = Nothing
    }

hasPitchMotion :: Event -> Bool
hasPitchMotion ev =
  let (constSteps, constCents, varying) = pitchParts (pitchShift ev)
  in varying /= Const 0 || constCents /= 0 || denominator constSteps /= 1

computePhraseF0 :: Performance -> Score -> Instrument -> Rational -> Double -> [(BeatEvent, Maybe Lyric)] -> [Double]
computePhraseF0 perf sc inst startBeat totalSec es =
  [ sampleAt ((fromIntegral k + 0.5) / f0FrameRate) | k <- [0 .. nFrames - 1] ]
  where
    onsetSec = beatSeconds perf sc startBeat
    nFrames = max 1 (ceiling (totalSec * f0FrameRate) :: Int)
    octPerStep = logBase 2 (ratio (tuning inst))
    spans =
      [ (t0, t1, max 1e-9 (tGate - t0), fromRational (dur ev * gate ev), baseHz, varying)
      | (be, _) <- es
      , let ev = event be
      , [step] <- [pitches ev]
      , let (constSteps, constCents, varying) = pitchParts (pitchShift ev)
            baseHz = freq (tuning inst) step
              * (ratio (tuning inst) ** fromRational constSteps)
              * (2 ** (fromRational constCents / 1200))
            evStart = startBeat + onset be
            t0 = beatSeconds perf sc evStart - onsetSec
            t1 = beatSeconds perf sc (evStart + dur ev) - onsetSec
            tGate = beatSeconds perf sc (evStart + dur ev * gate ev) - onsetSec
      ]
    sampleAt t = case [sp | sp@(t0, t1, _, _, _, _) <- spans, t0 <= t && t < t1] of
      [] -> 0
      (t0, _, soundDur, beats, baseHz, varying) : _ ->
        let u = max 0 (min 1 ((t - t0) / soundDur))
            octShift = evalPitchOctaves octPerStep beats u varying
        in baseHz * (2 ** octShift)

evalPitchOctaves :: Double -> Double -> Double -> Signal -> Double
evalPitchOctaves octPerStep beats u sig
  | not (hasCents sig) = octPerStep * valueAt 0 beats u sig
  | otherwise = case sig of
      Cents a | not (hasCents a) -> valueAt 0 beats u a / 1200
      a :+: b -> evalPitchOctaves octPerStep beats u a + evalPitchOctaves octPerStep beats u b
      a :*: b
        | not (hasCents a) -> valueAt 0 beats u a * evalPitchOctaves octPerStep beats u b
        | not (hasCents b) -> evalPitchOctaves octPerStep beats u a * valueAt 0 beats u b
      Start a -> evalPitchOctaves octPerStep beats 0 a
      _ ->
        let spc = if octPerStep == 0 then 0 else 1 / (1200 * octPerStep)
        in octPerStep * valueAt spc beats u sig

buildPhraseNotes :: Performance -> Score -> Name -> Instrument -> Rational -> Rational -> [(BeatEvent, Maybe Lyric)] -> Either String [VoiceNote]
buildPhraseNotes _ _ _ _ _ _ [] = Right []
buildPhraseNotes perf sc partName inst baseBeat cursor ((be, ml) : more) = do
  let relOnset = onset be
      ev = event be
      evStart = baseBeat + relOnset
      evEnd = evStart + dur ev
      gapSec = beatSeconds perf sc evStart - beatSeconds perf sc (baseBeat + cursor)
      durSec = beatSeconds perf sc evEnd - beatSeconds perf sc evStart
      gapNote = [VoiceNote VoiceRest "" False 0 gapSec | relOnset > cursor && gapSec > 0]
  unless (relOnset >= cursor)
    (Left ("sung part " ++ partName ++ " has overlapping notes (a voice line must be monophonic)"))
  note <- case pitches ev of
    [] -> Right (VoiceNote VoiceRest "" False 0 durSec)
    [Step s] -> do
      let (constSteps, _, _) = pitchParts (pitchShift ev)
          shiftedStep = if denominator constSteps == 1 then Step (s + fromInteger (numerator constSteps)) else Step s
      m <- midiPitch (tuning inst) shiftedStep
      case ml of
        Just (Syllable w hyph) -> Right (VoiceNote VoiceSyllable w hyph m durSec)
        Just Hold -> Right (VoiceNote VoiceHold "" False m durSec)
        Nothing -> Left ("sung part " ++ partName ++ " has a note without a lyric")
    _ -> Left ("sung part " ++ partName ++ " has a chord (a voice line must be monophonic)")
  restNotes <- buildPhraseNotes perf sc partName inst baseBeat (relOnset + dur ev) more
  pure (gapNote ++ [note] ++ restNotes)

phraseLoudness :: Performance -> Score -> Rational -> Double -> Double -> [(BeatEvent, Maybe Lyric)] -> A.Contour
phraseLoudness perf sc startBeat onsetSec durSec es =
  let pts = concatMap eventPts [be | (be, _) <- es, not (null (pitches (event be)))]
      mono = monotonic pts
  in if null mono || all (\(_, y) -> abs (y - 1) < 1e-12) mono
       then A.Flat 1
       else A.Breaks mono
  where
    clamp01 x = max 0 (min 1 x)
    eventPts be =
      let ev = event be
          evStart = startBeat + onset be + lag ev
          evEnd = evStart + dur ev * gate ev
          t0 = beatSeconds perf sc evStart - onsetSec
          t1 = beatSeconds perf sc evEnd - onsetSec
          v = vel ev
          beats = fromRational (dur ev * gate ev)
          samples = if level ev == Const 1 then [0, 1] else [0, 0.25, 0.5, 0.75, 1]
      in [ (clamp01 ((t0 + s * (t1 - t0)) / durSec), max 0 (v * valueAt 0 beats s (level ev)))
         | s <- samples ]
    monotonic [] = []
    monotonic (p : ps) = p : go (fst p) ps
    go _ [] = []
    go prev ((u, y) : ps)
      | u < prev = go prev ps
      | otherwise = (u, y) : go u ps

