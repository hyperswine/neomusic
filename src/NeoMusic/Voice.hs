-- | Singing request format, score-to-phrase extraction, and external runner
-- invocation with deterministic seeding and phrase caching.
module NeoMusic.Voice
  ( VoiceNoteKind (..), VoiceNote (..), VoiceControl (..), VoicePhrase (..)
  , VoiceRef (..), VoiceRequest (..), PhraseResult (..), VoiceResponse (..)
  , VoiceRunnerConfig (..), VoiceBackend (..)
  , scorePhrases, encodeVoiceRequest, parseVoiceResponse
  , defaultVoiceCacheDir, defaultSoulXDir, runnerCandidates, findVoiceRunner
  , defaultVoiceRunnerConfig, runVoiceRunner
  ) where

import Control.Monad (filterM, unless)
import Data.Char (chr, isHexDigit, ord)
import Data.List (intercalate, nub)
import qualified Data.Map.Strict as M
import NeoMusic.Midi (midiPitch)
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
scorePhrases perf score = do
  validate perf score
  raw <- collect 0 score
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
      notes <- buildNotes partName inst startBeat 0 es
      let onsetSec = beatSeconds perf score startBeat
          phrase = VoicePhrase
            { vpId = partName ++ "-" ++ show idx
            , vpLanguage = "English"
            , vpControl = ScoreControl
            , vpNotes = notes
            , vpF0 = []
            , vpOutput = Nothing
            }
      pure (partName, onsetSec, phrase)

    buildNotes _ _ _ _ [] = Right []
    buildNotes partName inst baseBeat cursor ((be, ml) : more) = do
      let relOnset = onset be
          ev = event be
          evStart = baseBeat + relOnset
          evEnd = evStart + dur ev
          gapSec = beatSeconds perf score evStart - beatSeconds perf score (baseBeat + cursor)
          durSec = beatSeconds perf score evEnd - beatSeconds perf score evStart
          gapNote = [VoiceNote VoiceRest "" False 0 gapSec | relOnset > cursor && gapSec > 0]
      unless (relOnset >= cursor)
        (Left ("sung part " ++ partName ++ " has overlapping notes (a voice line must be monophonic)"))
      note <- case pitches ev of
        [] -> Right (VoiceNote VoiceRest "" False 0 durSec)
        [step] -> do
          m <- midiPitch (tuning inst) step
          case ml of
            Just (Syllable w hyph) -> Right (VoiceNote VoiceSyllable w hyph m durSec)
            Just Hold -> Right (VoiceNote VoiceHold "" False m durSec)
            Nothing -> Left ("sung part " ++ partName ++ " has a note without a lyric")
        _ -> Left ("sung part " ++ partName ++ " has a chord (a voice line must be monophonic)")
      restNotes <- buildNotes partName inst baseBeat (relOnset + dur ev) more
      pure (gapNote ++ [note] ++ restNotes)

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

