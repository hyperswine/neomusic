-- | Line-oriented .neomusic authoring, with acyclic, first-order definitions.
--
-- Values are music (scores) and numbers (exact rationals). Definitions take
-- music parameters and, marked @#@ in the signature, number parameters. A
-- prelude of ordinary definitions ("NeoMusic.Prelude") is read before every
-- document; a document's own definitions shadow it. See docs/2026-10-13-NEOMUSIC-PRELUDE.md.
module NeoMusic.Language
  ( Document(..), SheetView(..), sectionSpans, Staff(..), Assets(..), noAssets
  , parseDocument, parseDocumentWith, parseDocumentWithVoices, checkDocument, documentAssets, documentVoices, loadDocument, loadViewDocument, checkDocumentWithWarnings, checkAssets, checkAssetsWithWarnings, documentCoverage
  , parseSounds, parseSoundsWith, parseSoundsWithVoices, prettyScore, pitchNumber ) where

import qualified Control.Exception as E
import Control.Monad (foldM, forM, forM_, unless, void, when)
import Data.Char (isSpace)
import Data.List (intercalate, nub, partition)
import qualified Data.Map.Strict as M
import Data.Ratio ((%), numerator, denominator)
import qualified NeoMusic.Audio as A
import qualified NeoMusic.Pitch as P
import NeoMusic.Prelude (preludeSource)
import NeoMusic.Recording (Recording (..), SampleSet (..), findFile, missingRecording, readRecording, readSampleSet)
import System.Directory (doesFileExist)
import System.FilePath (takeDirectory, (</>))
import NeoMusic.Score
import NeoMusic.VoiceFolder (findVoiceFolder, voiceHint)
import Numeric (showFFloat)
import Text.Parsec hiding (Line, label, token)
import Text.Parsec.String (Parser)

data Staff = Treble | Bass deriving (Eq, Ord, Show)
-- | 'numbers' prints each note's Neo step under it (chords stacked), so the
-- staff view carries the numeric notation alongside the traditional one.
data SheetView = SheetView { meter :: Int, key :: String, staves :: M.Map Name Staff, numbers :: Bool }
  | FormView { meter :: Int, key :: String, staves :: M.Map Name Staff, numbers :: Bool
             , formOccurrences :: [(Name, Rational, Rational)] }
  deriving (Eq, Show)
-- | Named occurrences with start and end in exact score beats.
sectionSpans :: SheetView -> [(Name, Rational, Rational)]
sectionSpans (FormView _ _ _ _ spans) = spans
sectionSpans _ = []

data Document = Document { performance :: Performance, sheetView :: SheetView, score :: Score }
  deriving (Eq, Show)

-- | A signal expression, kept exact until it is evaluated. A number is a
-- constant signal.
data NumE = NLit Rational | NVar Name | NBin Char NumE NumE | NNeg NumE
  | NPoints [(NumE, NumE)] | NOsc SignalWave NumE | NCents NumE | NArrow NumE NumE
  | NNoise NumE NumE (Maybe NumE) | NStart NumE
  deriving (Eq, Show)
data Param = MusicParam Name | NumberParam Name deriving (Eq, Show)
data Arg = MusicArg Expr | NumberArg NumE deriving (Eq, Show)
-- | A tempo shape as written: a signal (a constant, or a -> b), or a cycle of
-- segments (written beats, shape).
data ShapeE = SignalShape NumE | CycleShape [(NumE, ShapeE)] deriving (Eq, Show)
data Expr = Notes [Int] | NoteE NumE | Ref Name [Arg] | SeqE [Expr] | ParE Expr Expr
  | Speak NumE String | Per NumE Expr Expr | Fill NumE Expr | Scale NumE Expr | Trans NumE Expr | Repeat NumE Expr | Rev Expr | Inv Expr
  | Gate NumE Expr | Pedal Expr | TempoE ShapeE Expr | LyricsE [Lyric] Expr
  | PitchE NumE Expr | LevelE NumE Expr | PitchAcrossE NumE Expr | LevelAcrossE NumE Expr | GlideE NumE Expr
  | LagE NumE Expr | LagAcrossE NumE Expr
  | StrengthE NumE Expr | StrengthAcrossE NumE Expr | DynamicsAcrossE NumE Expr
  deriving (Eq, Show)
-- | Parameters, body, and whether it came from the prelude (whose bodies only
-- see prelude definitions, so a document can't change what they mean).
data Definition = Definition [Param] Expr Bool deriving (Eq, Show)
data Value = MusicV Score | SignalV Signal

paramName :: Param -> Name
paramName (MusicParam p) = p
paramName (NumberParam p) = p

isNumberParam :: Param -> Bool
isNumberParam (NumberParam _) = True
isNumberParam _ = False

white :: Parser ()
white = skipMany (oneOf " \t\r")
lexeme :: Parser a -> Parser a
lexeme p = p <* white
symbol :: String -> Parser String
symbol = lexeme . string
ident :: Parser String
ident = lexeme ((:) <$> letter <*> many (alphaNum <|> oneOf "_-"))
integerValue :: Parser Integer
integerValue = lexeme $ do
  sign <- option id (char '-' >> pure negate)
  digits <- many1 digit
  notFollowedBy (letter <|> char '.')
  pure (sign (read digits))
integer :: Parser Int
integer = do
  x <- integerValue
  if x < toInteger (minBound :: Int) || x > toInteger (maxBound :: Int)
    then fail "integer out of range" else pure (fromInteger x)
number :: Parser Double
number = lexeme $ do
  sign <- option "" (string "-")
  a <- many1 digit
  b <- option "" ((:) <$> char '.' <*> many1 digit)
  exponentPart <- option "" (do
    e <- oneOf "eE"
    signE <- option "" ((:[]) <$> oneOf "+-")
    ds <- many1 digit
    pure (e:signE++ds))
  let x = read (sign++a++b++exponentPart)
  if isInfinite x then fail "number overflow" else pure x

-- | An exact decimal literal: @3@, @-14@, @0.25@ (= 1/4), @1.0e-2@ (= 1/100).
decimal :: Parser Rational
decimal = lexeme $ do
  sign <- option id (char '-' >> pure negate)
  whole <- many1 digit
  fraction <- option "" (try (char '.' *> many1 digit))
  exponentPart <- option 0 (try (do
    _ <- oneOf "eE"
    s <- option id ((char '-' >> pure negate) <|> (char '+' >> pure id))
    ds <- many1 digit
    pure (s (read ds :: Integer))))
  notFollowedBy (letter <|> char '.')
  let mantissa = read (whole ++ fraction) % (10 ^ length fraction)
      scaled = if exponentPart >= 0 then mantissa * 10 ^ exponentPart else mantissa / 10 ^ negate exponentPart
  pure (sign scaled)

-- | A full signal expression: @a -> b@ over @+ -@ over @* /@ over atoms. A @-@
-- only subtracts when followed by a space, so @-2@ is always a negative number.
-- | A number in a header or attribute (tempo, master, gain, pan, send): the
-- same exact expressions the music takes, without names (@1/2@, @-0.25@,
-- @3e-1@).
headerNumber :: Parser Double
headerNumber = numExpr >>= \e ->
  either fail (pure . fromRational) (numberValue (Env M.empty M.empty False M.empty []) e)

numExpr :: Parser NumE
numExpr = do
  a <- chainl1 numTerm addOp
  option a (NArrow a <$> (try (symbol "->") *> chainl1 numTerm addOp))
  where
    addOp = (NBin '+' <$ symbol "+") <|> (NBin '-' <$ try (lexeme (char '-' <* lookAhead (oneOf " \t"))))
    numTerm = chainl1 numAtom (NBin '*' <$ symbol "*" <|> NBin '/' <$ symbol "/")

-- | One atom: a literal, a name, a parenthesised expression, a negation,
-- breakpoints @{u:value ...}@ over the note (u from 0 to 1), or a wave
-- (@sine r@, @square r@, r cycles per beat), or @cents c@. A literal fraction
-- @a/b@ counts as one atom, so @x:1/2@ still reads as before.
numAtom :: Parser NumE
numAtom = between (symbol "(") (symbol ")") numExpr
  <|> try (do a <- decimal; b <- optionMaybe (try (symbol "/" *> decimal)); pure (maybe (NLit a) (NBin '/' (NLit a) . NLit) b))
  <|> (NPoints <$> between (symbol "{") (symbol "}") (many1 ((,) <$> numAtom <* symbol ":" <*> numAtom)))
  <|> (keyword "sine" *> (NOsc Sine <$> numAtom))
  <|> (keyword "square" *> (NOsc Square <$> numAtom))
  <|> (keyword "cents" *> (NCents <$> numAtom))
  -- noise seed rate [at beats]: repeatable random, rate knots a beat
  <|> (keyword "noise" *> (NNoise <$> numAtom <*> numAtom <*> optionMaybe (keyword "at" *> numAtom)))
  <|> (keyword "start" *> (NStart <$> numAtom))
  <|> (NVar <$> ident)
  <|> (NNeg <$> (try (char '-' <* lookAhead (letter <|> char '(')) *> numAtom))

keyword :: String -> Parser ()
keyword word = void (try (lexeme (string word <* notFollowedBy (alphaNum <|> oneOf "_-"))))

-- | Parse music, knowing each function's parameter kinds (True = number) and
-- which names in scope are number parameters.
expression :: M.Map Name [Bool] -> [Name] -> Parser Expr
expression kinds numberNames = parallel
  where
    parallel = chainl1 sequenceP (symbol "&" >> pure ParE)
    sequenceP = SeqE <$> many1 term
    term = do
      base <- prefix <|> atom
      suffix base
    contextual word = if M.member word kinds then parserZero else keyword word
    prefix = (contextual "speak" *> (Speak <$> numAtom <*> quotedWords))
      <|> (contextual "per" *> (Per <$> numAtom <*> perFunction <*> term))
      <|> (transform <*> term)
      <|> (contextual "syllabify" *> (LyricsE <$> lyricString parseDictionaryLyrics <*> term))
      <|> (LyricsE <$> lyricString parseLyrics <*> term)
    perFunction = ($ groupArg) <$> transform <|> do
      ref <- ident
      case reverse <$> M.lookup ref kinds of
        Just (False : preceding) | and preceding -> do
          args <- mapM argument (reverse preceding)
          pure (Ref ref (args ++ [MusicArg groupArg]))
        _ -> fail ("per needs a function ending in a music argument: " ++ ref)
    groupArg = Ref "$group" []
    transform = (contextual "fill" *> (Fill <$> numExpr))
      <|> (keyword "stretch" *> (Scale <$> numExpr))
      <|> (keyword "rev" *> pure Rev)
      <|> (keyword "inv" *> pure Inv)
      <|> (keyword "gate" *> (Gate <$> numExpr))
      -- lag b: sound b beats late (early if negative); lag across s: by s where each note starts
      <|> (keyword "lag" *> ((keyword "across" *> (LagAcrossE <$> numExpr)) <|> (LagE <$> numExpr)))
      <|> (keyword "pedal" *> pure Pedal)
      -- speed r: constant; speed a -> b: a ramp (rit. or accel.).
      -- speed r; speed a -> b (rit. or accel.); speed cycle {len:shape ...}.
      <|> (keyword "speed" *> (TempoE <$> shapeP))
      -- pitch/level s: per note; pitch/level across s: spanning the group.
      <|> (keyword "pitch" *> ((keyword "across" *> (PitchAcrossE <$> numExpr)) <|> (PitchE <$> numExpr)))
      <|> (keyword "level" *> ((keyword "across" *> (LevelAcrossE <$> numExpr)) <|> (LevelE <$> numExpr)))
      <|> (keyword "strength" *> ((keyword "across" *> (StrengthAcrossE <$> numExpr)) <|> (StrengthE <$> numExpr)))
      <|> (keyword "dynamics" *> keyword "across" *> (DynamicsAcrossE <$> numExpr))
      <|> (keyword "glide" *> (GlideE <$> numExpr))
    lyricString parseWords = quotedWords >>= either fail pure . parseWords
    quotedWords = lexeme (char '"' *> many (noneOf "\"\n") <* char '"')
    atom = (Notes . pure <$> integer)
      <|> (symbol "_" >> pure (Notes []))
      <|> between (symbol "(") (symbol ")") (Notes <$> many integer)
      <|> between (symbol "[") (symbol "]") parallel
      <|> do
        name <- ident
        if name `elem` numberNames
          then pure (NoteE (NVar name))  -- a number in a music position is a note
          else Ref name <$> mapM argument (M.findWithDefault [] name kinds)
    argument isNumber = if isNumber then NumberArg <$> numExpr else MusicArg <$> term
    suffix e = (symbol ":" *> numAtom >>= suffix . (`Scale` e))
      <|> (symbol "+" *> numAtom >>= suffix . (`Trans` e))
      -- '-2' starts a negative note; '- 2' is a transpose operator.
      <|> (try (lexeme (char '-' <* lookAhead (oneOf " \t"))) *> numAtom >>= suffix . (\k -> Trans (NNeg k) e))
      <|> (symbol "*" *> numAtom >>= suffix . (`Repeat` e))
      <|> pure e

-- | A tempo shape: @cycle {len:shape ...}@, or a signal (a constant or @a -> b@).
-- Inside a cycle, a segment's shape is a number atom, or a parenthesised
-- @(a -> b)@ or @(cycle {...})@.
shapeP :: Parser ShapeE
shapeP = (keyword "cycle" *> (CycleShape <$> between (symbol "{") (symbol "}") (many1 segment)))
  <|> (SignalShape <$> numExpr)
  where
    segment = (,) <$> numAtom <* symbol ":" <*> segmentShape
    segmentShape = try (between (symbol "(") (symbol ")") shapeP) <|> (SignalShape <$> numAtom)

runLine :: Int -> Parser a -> String -> Either String a
runLine line p input = either (Left . show) Right (parse (white *> p <* eof) (".neomusic line "++show line) input)

-- | C4 = MIDI 60. Accidentals are accepted without imposing a key on the score.
pitchNumber :: String -> Either String Int
pitchNumber = runLine 0 $ do
  c <- oneOf "CDEFGAB"
  accidental <- option 0 ((char '#' >> pure 1) <|> (char 'b' >> pure (-1)))
  octave <- integer
  let pc = M.fromList (zip "CDEFGAB" [0,2,4,5,7,9,11]) M.! c
      result = 12 * (toInteger octave+1) + pc + accidental
  if result < 0 || result > 127 then fail "pitch name outside MIDI 0..127" else pure (fromInteger result)

presets :: M.Map String A.Patch
presets = M.fromList
  [("basic",A.basicPatch),("piano",A.pianoPatch),("sine",A.sinePatch),("saw",A.sawPatch),("square",A.squarePatch)
  ,("pluck",A.pluck),("supersaw",A.supersaw),("reeseBass",A.reeseBass),("subBass",A.subBass)
  ,("kick",A.kick),("snare",A.snare),("hat",A.hat),("noiseSweep",A.noiseSweep)]

-- | Words the grammar claims before any binding: every prefix and signal
-- keyword. A binding or parameter with one of these names could never be
-- called, so it is rejected where it is defined.
reserved :: [String]
reserved = ["tempo","tuning","meter","key","instrument","sound","reverb","master","stretch","rev","inv","gate","pedal","speed","cycle","pitch","level","strength","dynamics","across","glide","sine","square","noise","start","lag"]

-- | Parameter names also can't be signal keywords that only claim a number
-- position: a binding may be named @cents@ (the prelude's is), but a
-- parameter named @cents@ would be read as the keyword inside a signal.
reservedParams :: [String]
reservedParams = reserved ++ ["cents"]

-- | Source lines without comments or blank lines, numbered from 1. A line
-- that starts with whitespace continues the statement above it.
sourceLines :: String -> [(Int, String)]
sourceLines input = reverse (foldl add [] [(i, stripComment s) | (i, s) <- zip [1..] (lines input)])
  where
    add acc (i, s)
      | all isSpace s = acc
      | c : _ <- s, isSpace c, (j, prev) : earlier <- acc = (j, prev ++ " " ++ dropWhile isSpace s) : earlier
      | otherwise = (i, s) : acc
    stripComment = go False
      where
        go _ [] = []
        go False ('-':'-':_) = []
        go inQ ('"':xs) = '"' : go (not inQ) xs
        go inQ (x:xs) = x : go inQ xs

takeWord :: String -> String
takeWord = takeWhile (not . isSpace) . dropWhile isSpace

isBinding :: String -> Bool
isBinding s = '=' `elem` takeWhile (\c -> c /= ':' && c /= '"') s && takeWord s `notElem` ["instrument", "sound"]

-- Sounds --------------------------------------------------------------------

-- | One part of a @sound@ definition.
data SoundPart = SOsc A.Osc | SAmp A.Mod | SPitch A.Mod | SCutoff A.Mod
  | SResonance Double | SHighpass Double | SWidth Double

-- | A sound as written: a classic patch from a base, adjusted part by part
-- (docs/2026-10-14-NEOMUSIC-SOUNDS.md), or a voice expression (docs/2026-10-14-NEOMUSIC-VOICE.md).
data SoundDef = ClassicSound (Maybe Name) [SoundPart] | VoiceSound VoiceE

-- | A voice expression, with the sounds and recordings it names still to be
-- looked up.
data VoiceE = VLeaf A.Voice | VWrap (A.Voice -> A.Voice) VoiceE | VMix VoiceE VoiceE | VRef Name | VSampled FilePath
  | VReleases FilePath | VSung FilePath

-- | The words of a voice expression, which no sound may be named.
voiceWords :: [String]
voiceWords = ["tone","noise","plucked","sampled","releases","sung","gain","bend","lowpass","highpass","bandpass","drive","unison","pan","bus"]

-- | The recordings a document uses, loaded ('loadDocument'), by the paths it
-- writes: instruments (SFZ files) and rooms (impulse responses).
data Assets = Assets { sampleSets :: M.Map FilePath SampleSet, rooms :: M.Map FilePath Recording }

-- | Where a document's recordings come from while it is read: loaded ('Loaded'), or left as
-- placeholders ('Deferred') because the caller will not open any file.
data Recordings = Loaded Assets (M.Map FilePath FilePath) | Deferred

-- | A stand-in for an unread SFZ map or room file: the path as written and no contents. It
-- is a typed reference, never a dummy sound; any full check ('A.validVoice', 'A.validMix')
-- rejects it as having no regions or an empty impulse, so it cannot be rendered by mistake.
placeholderSet :: FilePath -> SampleSet
placeholderSet p = SampleSet p []

placeholderRoom :: FilePath -> Recording
placeholderRoom p = Recording p 1 0 Nothing []

noAssets :: Assets
noAssets = Assets M.empty M.empty

-- | Whether a 'Recordings' holds real files, so the checks that read them apply.
readsFiles :: Recordings -> Bool
readsFiles (Loaded _ _) = True
readsFiles Deferred = False

-- | A quoted path: @"halls/st george.wav"@.
quoted :: Parser String
quoted = lexeme (char '"' *> many1 (noneOf "\"\n") <* char '"')

-- | The recordings a document names: SFZ files in sounds, impulse responses in
-- @reverb space@.
documentAssets :: String -> Either String ([FilePath], [FilePath])
documentAssets input = do
  let ls = sourceLines input
  defs <- mapM (\(i, s) -> runLine i soundParser s) [(i, s) | (i, s) <- ls, takeWord s == "sound"]
  roomPaths <- mapM (\(i, s) -> runLine i (keyword "reverb" *> optionMaybe (keyword "space" *> quoted) <* many anyChar) s)
              [(i, s) | (i, s) <- ls, takeWord s == "reverb"]
  let paths e = case e of
        VSampled p -> [p]
        VReleases p -> [p]
        VWrap _ x -> paths x
        VMix a b -> paths a ++ paths b
        _ -> []
  pure (nub (concat [paths e | (_, VoiceSound e) <- defs]), nub [p | Just p <- roomPaths])

-- | The sung voice folders a document names (@sung "..."@).
documentVoices :: String -> Either String [FilePath]
documentVoices input = do
  let ls = sourceLines input
  defs <- mapM (\(i, s) -> runLine i soundParser s) [(i, s) | (i, s) <- ls, takeWord s == "sound"]
  let paths e = case e of
        VSung p -> [p]
        VWrap _ x -> paths x
        VMix a b -> paths a ++ paths b
        _ -> []
  pure (nub (concat [paths e | (_, VoiceSound e) <- defs]))

-- | Read a document and the recordings it names. Each is found relative to
-- the document, then under each search directory (neomusic passes
-- @NEOMUSIC_SAMPLES@).
loadDocument :: [FilePath] -> FilePath -> IO (Either String Document)
loadDocument = loadWithVoices loadVoiceDir

-- | Reading views still need sample maps (e.g. for MIDI choke groups), but
-- never synthesize a voice. Keep voice paths symbolic, as in asset-free check.
loadViewDocument :: [FilePath] -> FilePath -> IO (Either String Document)
loadViewDocument = loadWithVoices (\_ _ p -> pure (Right (p, p)))

type VoiceLoader = [FilePath] -> FilePath -> FilePath -> IO (Either String (FilePath, FilePath))

loadWithVoices :: VoiceLoader -> [FilePath] -> FilePath -> IO (Either String Document)
loadWithVoices resolveVoice dirs path = do
  input <- readFile path
  loaded <- loadAssets resolveVoice dirs path input
  pure (loaded >>= \(assets, voiceMap) -> parseDocumentWithVoices assets voiceMap input)

-- | Find and read every recording and voice folder a document names (headers
-- and reference score only, never invoking the singing runner). The first
-- missing or unreadable one is the error, and it names the file or folder.
loadAssets :: VoiceLoader -> [FilePath] -> FilePath -> String -> IO (Either String (Assets, M.Map FilePath FilePath))
loadAssets resolveVoice dirs path input = case (documentAssets input, documentVoices input) of
  (Left e, _) -> pure (Left e)
  (_, Left e) -> pure (Left e)
  (Right (sets, roomFiles), Right voicePaths) -> do
    let locate p = maybe (Left (missingRecording p)) Right
                     <$> findFile (takeDirectory path) dirs p
    loadedSets <- mapM (\p -> locate p >>= either (pure . Left) (readSampleSet dirs) >>= pure . fmap ((,) p)) sets
    loadedRooms <- mapM (\p -> locate p >>= either (pure . Left) readRecording >>= pure . fmap ((,) p)) roomFiles
    loadedVoices <- mapM (resolveVoice dirs path) voicePaths
    pure $ do
      ss <- sequence loadedSets
      rs <- sequence loadedRooms
      vs <- sequence loadedVoices
      pure (Assets (M.fromList ss) (M.fromList rs), M.fromList vs)

loadVoiceDir :: VoiceLoader
loadVoiceDir dirs docPath voicePath = do
  found <- findVoiceFolder (takeDirectory docPath) dirs voicePath
  case found of
    Nothing -> pure (Left ("voice folder not found: " ++ voicePath
      ++ " (searched next to the document, in the sample directories: NEOMUSIC_SAMPLES, or else"
      ++ " the directory 'neomusic samples path' prints, and in the one 'neomusic singer path' prints)" ++ voiceHint voicePath))
    Just dir -> do
      let wavPath = dir </> "voice.wav"
          scorePath = dir </> "voice.neomusic"
      hasWav <- doesFileExist wavPath
      hasScore <- doesFileExist scorePath
      if not hasWav then pure (Left (dir ++ ": missing voice.wav" ++ voiceHint voicePath))
      else if not hasScore then pure (Left (dir ++ ": missing voice.neomusic"))
      else do
        wav <- readRecording wavPath
        case wav of
          Left e -> pure (Left (dir ++ ": " ++ e))
          Right rec ->
            if recordingFrames rec <= 0 then pure (Left (wavPath ++ ": voice recording is empty"))
            else if length (recordingAudio rec) `notElem` [1, 2] then pure (Left (wavPath ++ ": voice recording must be mono or stereo"))
            else do
              raw <- E.try (readFile scorePath >>= \t -> length t `seq` pure t) :: IO (Either E.IOException String)
              pure $ case raw of
                Left e -> Left (scorePath ++ ": " ++ show e)
                Right text -> do
                  doc <- either (Left . ((scorePath ++ ": ") ++)) Right (parseDocument text)
                  VocalLine _ _ described _ <- either (Left . ((scorePath ++ ": ") ++)) Right (vocalReference (performance doc) (score doc))
                  -- The singer hears the recording from its start while it reads this score. If one is
                  -- longer, other words sound under these notes and every line comes out garbled, with
                  -- no error to say why. The singer works in 20 ms frames, so that is as close as the
                  -- two need to agree.
                  let recorded = fromIntegral (recordingFrames rec) / recordingRate rec
                      seconds x = showFFloat (Just 3) x " s"
                  when (abs (recorded - described) > 0.02 + 1e-9)
                    (Left (dir ++ ": voice.wav is " ++ seconds recorded ++ " long but voice.neomusic describes "
                      ++ seconds described ++ " (cut the recording to the passage the score describes, or"
                      ++ " write the whole recording in the score)"))
                  Right (voicePath, dir)

-- | @check --assets@: the score check first ('checkDocument'), so a score or declaration
-- error is reported even when the recordings are missing too, then the recordings the
-- document declares (unused ones included): each SFZ map, WAV header, room impulse, and
-- sung voice folder is validated as 'loadDocument' would, without invoking the singing
-- runner. The summary is the plain check's, so the two modes agree on count and duration.
-- Sample audio is not decoded. Every note is matched to a region of its map
-- ('documentCoverage'), which needs the maps and the score but no audio.
checkAssets :: [FilePath] -> FilePath -> IO (Either String (Int, Double))
checkAssets dirs path = fmap (fmap fst) (checkAssetsWithWarnings dirs path)

checkAssetsWithWarnings :: [FilePath] -> FilePath -> IO (Either String ((Int, Double), [String]))
checkAssetsWithWarnings dirs path = do
  input <- readFile path
  case checkDocumentWithWarnings input of
    Left e -> pure (Left e)
    Right summary -> do
      loaded <- loadAssets loadVoiceDir dirs path input
      -- Parsing again with the real recordings runs the checks that need them: a map with no
      -- regions, a mono/stereo recording, an empty room impulse, a voice folder.
      pure (loaded >>= \(assets, voiceMap) -> parseDocumentWithVoices assets voiceMap input >>= documentCoverage >> pure summary)

-- | Every note of a sampled instrument has a recording that answers it
-- ('A.sampleCoverage'), for a document read with its recordings. A note with
-- none is named by instrument and bar, with the keys its map covers.
--
-- @neomusic@ runs this in @check --assets@ and before @render@, @play@ and
-- @analyze@ synthesize anything. It used to be found only when rendering
-- reached the instrument, which in a score with sung lines was after every
-- line had been sung (issue 58).
documentCoverage :: Document -> Either String ()
documentCoverage doc = do
  -- Speech has no recording until it is spoken, and no map to cover.
  let music = withoutSpeech (score doc)
      perf = performance doc
  timeline <- render perf music
  (total, _) <- flatten music
  let beats = fromIntegral (meter (sheetView doc)) :: Rational
      -- When each bar starts, in seconds. A note belongs to the last bar that
      -- has started by its onset; a humanized note is only ever late, never early.
      starts = [beatSeconds perf music (fromIntegral bar * beats) | bar <- [0 .. max 0 (ceiling (total / beats) - 1 :: Int)]]
      bar v = "bar " ++ show (max 1 (length (takeWhile (<= A.start v + 1e-9) starts)))
  A.sampleCoverage bar (A.notes timeline)

-- | @sound NAME [from BASE] parts...@ or @sound NAME = voice@.
soundParser :: Parser (Name, SoundDef)
soundParser = do
  keyword "sound"
  name <- ident
  def <- (symbol "=" *> (VoiceSound <$> voiceP))
    <|> (ClassicSound <$> optionMaybe (keyword "from" *> ident) <*> many part)
  pure (name, def)
  where
    part = (keyword "osc" *> (SOsc <$> oscP))
      <|> (keyword "amp" *> (SAmp <$> modP))
      <|> (keyword "pitch" *> (SPitch <$> modP))
      <|> (keyword "cutoff" *> (SCutoff <$> modP))
      <|> (keyword "resonance" *> (SResonance <$> constant))
      <|> (keyword "highpass" *> (SHighpass <$> constant))
      <|> (keyword "width" *> (SWidth <$> constant))
    oscP = do
      w <- waveP
      opts <- many ((\x o -> o {A.semitones = x}) <$> (keyword "up" *> constant)
                <|> (\x o -> o {A.oscGain = x}) <$> (keyword "gain" *> constant)
                <|> (\x o -> o {A.unison = x}) <$> (keyword "unison" *> integer)
                <|> (\x o -> o {A.detuneCents = x}) <$> (keyword "detune" *> constant))
      pure (foldl (flip ($)) (A.Osc w 0 1 1 0) opts)

-- | Mixes of terms. A shaper's arguments are atoms, then the voice it shapes,
-- so @gain 0.5 tone saw + noise@ is @(gain 0.5 (tone saw)) + noise@.
voiceP :: Parser VoiceE
voiceP = chainl1 voiceTerm (VMix <$ symbol "+")

voiceTerm :: Parser VoiceE
voiceTerm = between (symbol "(") (symbol ")") voiceP
  <|> (keyword "tone" *> (VLeaf . A.Tone <$> waveP))
  <|> (VLeaf A.Noise <$ keyword "noise")
  <|> (keyword "plucked" *> (VLeaf <$> (A.Plucked <$> constant <*> constant)))
  <|> (keyword "sampled" *> (VSampled <$> quoted))
  <|> (keyword "releases" *> (VReleases <$> quoted))
  <|> (keyword "sung" *> (VSung <$> quoted))
  <|> (keyword "gain" *> (VWrap . A.Gain <$> modAtom <*> voiceTerm))
  <|> (keyword "bend" *> (VWrap . A.Bend <$> modAtom <*> voiceTerm))
  <|> (keyword "lowpass" *> ((\m r -> VWrap (A.Lowpass m r)) <$> modAtom <*> constant <*> voiceTerm))
  <|> (keyword "highpass" *> (VWrap . A.Highpass <$> modAtom <*> voiceTerm))
  <|> (keyword "bandpass" *> ((\m w -> VWrap (A.Bandpass m w)) <$> modAtom <*> constant <*> voiceTerm))
  <|> (keyword "drive" *> (VWrap . A.Drive <$> modAtom <*> voiceTerm))
  <|> (keyword "unison" *> ((\u c w -> VWrap (A.Unison u c w)) <$> integer <*> constant <*> constant <*> voiceTerm))
  <|> (keyword "pan" *> (VWrap . A.Pan <$> modAtom <*> voiceTerm))
  <|> (keyword "bus" *> (VWrap A.Bus <$> voiceTerm))
  <|> (VRef <$> ident)

waveP :: Parser A.Wave
waveP = (A.SineWave <$ keyword "sine") <|> (A.SawWave <$ keyword "saw") <|> (A.SquareWave <$ keyword "square")
  <|> (A.TriangleWave <$ keyword "triangle") <|> (A.NoiseWave <$ keyword "noise")

-- | A modulation expression, in the sound's physical units. Constant
-- arithmetic folds, so a written sound builds exactly what Haskell would.
modP :: Parser A.Mod
modP = chainl1 modTerm addOp
  where
    addOp = (addM <$ symbol "+") <|> ((\a b -> addM a (negM b)) <$ try (lexeme (char '-' <* lookAhead (oneOf " \t"))))
    addM (A.K x) (A.K y) = A.K (x + y)
    addM a b = A.plusM a b

modTerm :: Parser A.Mod
modTerm = modAtom >>= more
  where
    more acc = (symbol "*" *> modAtom >>= more . mulM acc)
      <|> (do _ <- symbol "/"
              b <- modAtom
              case (acc, b) of
                (A.K x, A.K y) | y /= 0 -> more (A.K (x / y))
                (_, A.K y) | y /= 0 -> more (mulM acc (A.K (1 / y)))
                _ -> fail "a sound can only divide by a nonzero number")
      <|> pure acc
    mulM (A.K x) (A.K y) = A.K (x * y)
    mulM a b = A.timesM a b

negM :: A.Mod -> A.Mod
negM (A.K x) = A.K (negate x)
negM m = A.K (-1) A.:* m

modAtom :: Parser A.Mod
modAtom = between (symbol "(") (symbol ")") modP
  <|> try (A.K . fromRational <$> decimal)
  <|> (A.Velocity <$ keyword "velocity") <|> (A.Key <$ keyword "key")
  <|> (keyword "adsr" *> (A.adsr <$> constant <*> constant <*> constant <*> constant))
  <|> (keyword "linear" *> (A.Linear <$> constant <*> constant <*> constant))
  <|> (keyword "approach" *> (A.Approach <$> constant <*> constant <*> constant))
  <|> (keyword "then" *> (A.Then <$> constant <*> modAtom <*> modAtom))
  <|> (keyword "release" *> (A.Release <$> constant <*> modAtom))
  <|> (keyword "lfo" *> (A.Lfo <$> waveP <*> constant))
  <|> (keyword "hz" *> (A.cutoffHz <$> constant))
  <|> (keyword "filter" *> (A.filterCutoff <$> constant <*> constant <*> modAtom <*> constant <*> constant))
  <|> (negM <$> (try (char '-' <* lookAhead (letter <|> char '(')) *> modAtom))

-- | A number in a sound: a literal or constant arithmetic in parentheses.
constant :: Parser Double
constant = modAtom >>= \m -> case m of
  A.K x -> pure x
  _ -> fail "expected a number"

-- | Resolve a file's sounds: a classic sound from its base (another sound in
-- the file or a preset; without @from@, the built-in @basic@), a voice from
-- the sounds it names. In any order, but without cycles.
resolveSounds :: Recordings -> [(Int, (Name, SoundDef))] -> Either String (M.Map Name A.Voice)
resolveSounds recordings defs = do
  let names = [name | (_, (name, _)) <- defs]
  unless (length names == length (nub names)) (Left "duplicate sound")
  forM_ names $ \name -> when (name `elem` voiceWords) (Left ("a sound cannot be named " ++ name))
  let table = M.fromList [(name, (i, def)) | (i, (name, def)) <- defs]
      resolve visiting name = case M.lookup name table of
        Nothing -> maybe (Left ("unknown sound: " ++ name)) (Right . A.Classic) (M.lookup name presets)
        Just (i, def) -> do
          unless (name `notElem` visiting) (Left ("sounds defined in a cycle: " ++ intercalate " -> " (reverse (name : visiting))))
          let within = either (Left . (("line " ++ show i ++ ", sound " ++ name ++ ": ") ++)) Right
              deeper = resolve (name : visiting)
          voice <- case def of
            ClassicSound base parts -> do
              -- Without "from", a sound starts from the built-in basic sound.
              start <- case base of
                Nothing -> Right A.basicPatch
                Just b -> deeper b >>= \v -> case v of
                  A.Classic patch -> Right patch
                  _ -> within (Left ("only a classic sound can be adjusted part by part, and " ++ b ++ " is a voice"))
              A.Classic <$> within (applyParts start parts)
            VoiceSound e -> voiceOf deeper e
          either (Left . (("sound " ++ name ++ ": ") ++)) Right (A.validVoiceWith (readsFiles recordings) voice)
          pure voice
      voiceOf lookupSound e = case e of
        VLeaf v -> Right v
        VWrap f x -> f <$> voiceOf lookupSound x
        VMix a b -> (A.:&) <$> voiceOf lookupSound a <*> voiceOf lookupSound b
        VRef other -> lookupSound other
        VSampled p -> A.Sampled <$> setFor p
        VReleases p -> A.Releases <$> setFor p
        VSung p -> A.Sung <$> voiceFor p
      setFor p = case recordings of
        Deferred -> Right (placeholderSet p)
        Loaded assets _ -> maybe (Left ("recordings are not loaded: " ++ p ++ " (read the document with loadDocument, as neomusic does)"))
                             Right (M.lookup p (sampleSets assets))
      voiceFor p = case recordings of
        Deferred -> Right p
        Loaded _ vs -> maybe (Left ("voice folder is not loaded: " ++ p ++ " (read the document with loadDocument, as neomusic does)"))
                         Right (M.lookup p vs)
  M.fromList <$> mapM (\name -> (,) name <$> resolve [] name) names

-- | A base sound with its parts replaced. Any @osc@ lines replace all the base's
-- oscillators; every other part may appear once.
applyParts :: A.Patch -> [SoundPart] -> Either String A.Patch
applyParts base parts = do
  let tag part = case part of
        SOsc _ -> "osc"; SAmp _ -> "amp"; SPitch _ -> "pitch"; SCutoff _ -> "cutoff"
        SResonance _ -> "resonance"; SHighpass _ -> "highpass"; SWidth _ -> "width"
      tags = [tag x | x <- parts, tag x /= "osc"]
  unless (length tags == length (nub tags)) (Left "a sound part is given twice")
  let oscs = [o | SOsc o <- parts]
      start = if null oscs then base else base {A.oscillators = oscs}
      set patch part = case part of
        SOsc _ -> patch
        SAmp m -> patch {A.amp = m}
        SPitch m -> patch {A.pitch = m}
        SCutoff m -> patch {A.cutoff = m}
        SResonance r -> patch {A.resonance = r}
        SHighpass h -> patch {A.highpass = h}
        SWidth w -> patch {A.stereoWidth = w}
  pure (foldl set start parts)

-- | The sounds a file defines (not the presets), by name.
parseSounds :: String -> Either String (M.Map Name A.Voice)
parseSounds = parseSoundsWith noAssets

parseSoundsWith :: Assets -> String -> Either String (M.Map Name A.Voice)
parseSoundsWith assets = parseSoundsWithVoices assets M.empty

parseSoundsWithVoices :: Assets -> M.Map FilePath FilePath -> String -> Either String (M.Map Name A.Voice)
parseSoundsWithVoices assets vs = parseSoundsFrom (Loaded assets vs)

parseSoundsFrom :: Recordings -> String -> Either String (M.Map Name A.Voice)
parseSoundsFrom recordings input = do
  let ls = sourceLines input
  defs <- mapM (\(i, s) -> (,) i <$> runLine i soundParser s) [(i, s) | (i, s) <- ls, takeWord s == "sound"]
  resolveSounds recordings defs

-- | Parse a file's definitions. @outer@ gives the kinds of functions defined
-- outside it (the prelude, for a document); the file's own names shadow them.
parseDefinitions :: Bool -> M.Map Name [Bool] -> [(Int, String)] -> Either String (M.Map Name Definition, M.Map Name [Bool])
parseDefinitions fromPrelude outer ls = do
  let bindings = [(i,s) | (i,s) <- ls, isBinding s]
      paramP = (NumberParam <$> (char '#' *> ident)) <|> (MusicParam <$> ident)
  signatures <- mapM (\(i,s) -> runLine i ((,) <$> ident <*> many paramP) (takeWhile (/='=') s)) bindings
  unless (all (\(name, ps) -> let xs = name : map paramName ps in length xs == length (nub xs)
                 && name `notElem` reserved && all ((`notElem` reservedParams) . paramName) ps) signatures)
    (Left "duplicate parameters or reserved binding name")
  let names = map fst signatures
  unless (length names == length (nub names)) (Left "duplicate binding")
  let kinds = M.union (M.fromList [(name, map isNumberParam ps) | (name, ps) <- signatures]) outer
  definitions <- mapM (\((i,s),(name,ps)) -> do
      let local = foldr (\p -> M.insert (paramName p) []) kinds ps
          numberNames = [p | NumberParam p <- ps]
      expr <- runLine i (expression local numberNames) (drop 1 (dropWhile (/='=') s))
      pure (name, Definition ps expr fromPrelude)) (zip bindings signatures)
  pure (M.fromList definitions, kinds)

-- | The prelude's definitions, parsed once.
prelude :: Either String (M.Map Name Definition, M.Map Name [Bool])
prelude = either (Left . ("prelude: " ++)) Right (parseDefinitions True M.empty (sourceLines preludeSource))

-- | A document without recordings ('loadDocument' reads one with them).
parseDocument :: String -> Either String Document
parseDocument = parseDocumentWith noAssets

parseDocumentWith :: Assets -> String -> Either String Document
parseDocumentWith assets = parseDocumentWithVoices assets M.empty

parseDocumentWithVoices :: Assets -> M.Map FilePath FilePath -> String -> Either String Document
parseDocumentWithVoices assets vs = parseDocumentFrom (Loaded assets vs)

-- | A document read without opening any recording ('Deferred'), for @check@: the same
-- parse, sound resolution and validation as 'parseDocumentWith', with each recording left a
-- placeholder. The result is for 'scoreSummary' only; it cannot be rendered. Reading the
-- recordings later and parsing again, rather than patching them in, keeps one code path
-- for every declaration error.
checkDocument :: String -> Either String (Int, Double)
checkDocument input = do
  doc <- parseDocumentFrom Deferred input
  scoreSummary (performance doc) (score doc)

-- | Keep unknown dictionary words visible even when the one-note fallback fits.
checkDocumentWithWarnings :: String -> Either String ((Int,Double), [String])
checkDocumentWithWarnings input = do
  doc <- parseDocumentFrom Deferred input
  summary <- scoreSummary (performance doc) (score doc)
  (_,events) <- flattenLyrics (score doc)
  let unknown = nub [word | (_,Just (UnknownWord word)) <- events]
  pure (summary,["unknown dictionary word " ++ show word ++ ": using one syllable" | word <- unknown])

type SourceRow = (Int, String)

-- Section bodies introduce one indentation level. Strip that level before
-- applying the usual continuation rule, retaining the original line numbers.
sectionSource :: String -> Either String ([SourceRow], [(Name,[SourceRow])])
sectionSource input
  | any isHeader (lines input) = scan (zip [1..] (lines input))
  | otherwise = Right (sourceLines input, [])
  where
    isHeader s = takeWord s == "section" && not (isBinding s) && take 1 s == "s"
    blank row = case dropWhile isSpace (snd row) of
      [] -> True
      '-':'-':_ -> True
      _ -> False
    inside row = blank row || maybe False isSpace (firstChar (snd row))
    firstChar [] = Nothing
    firstChar (x:_) = Just x
    logical [] = []
    logical rows@((start,_):_) =
      [(start + offset - 1, text) | (offset,text) <- sourceLines (unlines (map snd rows))]
    scan [] = Right ([],[])
    scan (row@(i,text):rest) = do
      let (body,following) = span inside rest
          whole = logical (row:body)
      (ordinary,sections) <- scan following
      case sourceLines text of
        [(_,header)] | takeWord header == "section" && not (isBinding header) -> do
          sectionName <- runLine i (keyword "section" *> ident) header
          let indents = [length (takeWhile isSpace raw) | r@(_,raw) <- body, not (blank r)]
          case indents of
            [] -> Left ("empty section: " ++ sectionName)
            _ -> pure (ordinary, (sectionName,logical [(n,drop (minimum indents) raw) | (n,raw) <- body]):sections)
        _ -> pure (whole ++ ordinary,sections)

parseDocumentFrom :: Recordings -> String -> Either String Document
parseDocumentFrom recordings input = do
  (fromPreludeDefs, preludeKinds) <- prelude
  (ls,sections) <- sectionSource input
  (defs, kinds) <- parseDefinitions False preludeKinds ls
  sounds <- (`M.union` M.map A.Classic presets) <$> parseSoundsFrom recordings input
  let nonbindings = [(i,s) | (i,s) <- ls, not (isBinding s)]
      initial = (defaultPerformance, SheetView 4 "C" M.empty True, tuning defaultInstrument, [], [])
      env = Env defs fromPreludeDefs False M.empty []
  let (formRows, otherRows) = partition (\(_,s) -> takeWhile (/= ':') s == "form" && ':' `elem` s) nonbindings
      (wrapRows, declarations) = partition (\(_,s) -> takeWord s == "wrap") otherRows
  (perf,view,_,voices,_) <- foldM (readStatement kinds sounds) initial
    (if null sections then nonbindings else declarations)
  -- Every line is a part; a conductor line is a part without notes. Tempo
  -- written anywhere is hoisted into the one shared clock ('ensemble').
  let readPart (name,expr) = do
                   part <- evaluate env name expr
                   checked <- if name == "conductor" then conductorTrack part else pure part
                   validateLyrics (meter view) checked
                   pure (name, checked)
  (parts, resultView) <- if null sections then do
    tracks <- mapM readPart voices
    pure (tracks,view)
  else do
    unless (null voices) (Left "put part lines inside sections when using a form")
    unless (length sections == length (nub (map fst sections))) (Left "duplicate section")
    order <- case formRows of
      [(i,s)] -> runLine i (keyword "form" *> symbol ":" *> many1 ident) s
      _ -> Left "a sectioned score needs exactly one form"
    decoded <- forM sections $ \(sectionName, rows) -> do
      local <- forM rows $ \(i,s) -> do
        line <- runLine i ((,) <$> ident <* symbol ":" <*> expression kinds []) s
        unless (fst line == "conductor" || M.member (fst line) (instruments perf))
          (Left ("unknown part " ++ fst line ++ " in section " ++ sectionName))
        readPart line
      let table = M.fromList local
          spanBeats = maximum (map (scoreLength . snd) local)
      unless (M.size table == length local) (Left ("duplicate part in section " ++ sectionName))
      forM_ local $ \(partName, music) -> unless (scoreLength music == spanBeats)
        (Left ("section " ++ sectionName ++ ", " ++ partName ++ ": " ++ ratText (scoreLength music)
          ++ " beats, expected " ++ ratText spanBeats))
      pure (sectionName,(spanBeats,table))
    let library = M.fromList decoded
    ordered <- forM order $ \n -> maybe (Left ("unknown section: " ++ n)) Right (M.lookup n library)
    wrappers <- forM wrapRows $ \(i,s) -> runLine i
      (keyword "wrap" *> ((,) <$> ident <* symbol ":" <*> expression (M.insert "sectionMusic" [] kinds) [])) s
    let names = nub (concatMap (M.keys . snd) ordered)
    unless (length wrappers == length (nub (map fst wrappers))) (Left "duplicate whole-part wrapper")
    forM_ wrappers $ \(n,_) -> unless (n `elem` names) (Left ("wrapper for unused part: " ++ n))
    tracks <- forM names $ \n -> do
      let joined = mconcat [M.findWithDefault (Silence d) n table | (d,table) <- ordered]
      wrapped <- case lookup n wrappers of
        Nothing -> Right joined
        Just expr -> evaluate env {locals = M.singleton "sectionMusic" (MusicV joined)} n expr
      unless (scoreLength wrapped == scoreLength joined) (Left ("wrapper changed duration of " ++ n))
      checked <- if n == "conductor" then conductorTrack wrapped else Right wrapped
      validateLyrics (meter view) checked
      pure (n,checked)
    let edges = scanl (+) 0 (map fst ordered)
        spans = zip3 order edges (drop 1 edges)
    pure (tracks,FormView (meter view) (key view) (staves view) (numbers view) spans)
  result <- ensemble parts
  validateWith (readsFiles recordings) perf result
  pure (Document perf resultView result)
  where
    readStatement kinds sounds (p,v,t,vs,seen) (line,s) = do
      let first = takeWord s
          singleton label = unless (label `notElem` seen) (Left ("duplicate header: "++label))
          unchanged = (p,v,t,vs,seen)
      case first of
        "tempo" -> do
          singleton first
          speed <- runLine line (keyword "tempo" *> headerNumber) s
          pure (p {bpm=speed},v,t,vs,first:seen)
        "meter" -> do
          singleton first
          beats <- runLine line (keyword "meter" *> integer) s
          unless (beats > 0) (Left "meter must be positive")
          pure (p,v {meter=beats},t,vs,first:seen)
        "key" -> do
          singleton first
          k <- runLine line (keyword "key" *> lexeme (many1 (oneOf "ABCDEFGb#"))) s
          unless (k `elem` ["C","G","D","A","E","B","F#","C#","F","Bb","Eb","Ab","Db","Gb","Cb"])
            (Left "unsupported major key hint")
          pure (p,v {key=k},t,vs,first:seen)
        "tuning" -> do
          singleton first
          unless (M.null (instruments p)) (Left "global tuning must precede instrument declarations")
          t' <- runLine line (keyword "tuning" *> tuningParser) s >>= id
          pure (p,v,t',vs,first:seen)
        "sound" -> pure unchanged  -- read with all the sounds, before any instrument
        "reverb" -> do
          singleton first
          (rv, room) <- runLine line reverbParser s >>= id
          let m = (mix p) {A.mixReverb = rv, A.mixRoom = room}
          either (Left . (("line " ++ show line ++ ": ") ++)) Right (A.validMixWith (readsFiles recordings) m)
          pure (p {mix = m},v,t,vs,first:seen)
        "master" -> do
          singleton first
          m <- runLine line (masterParser line (mix p)) s >>= id
          either (Left . (("line " ++ show line ++ ": ") ++)) Right (A.validMixWith (readsFiles recordings) m)
          pure (p {mix = m},v,t,vs,first:seen)
        "instrument" -> do
          (name,preset,attrs) <- runLine line instrumentParser s
          unless (name /= "conductor") (Left "conductor is reserved for the tempo track")
          unless (M.notMember name (instruments p)) (Left ("duplicate instrument: "++name))
          patch <- maybe (Left ("unknown sound: "++preset)) Right (M.lookup preset sounds)
          (inst,staff) <- foldM (applyAttr line) (defaultInstrument {tuning=t,timbre=patch},Treble) attrs
          unless (length (map fst attrs) == length (nub (map fst attrs))) (Left "duplicate instrument attribute")
          pure (p {instruments=M.insert name inst (instruments p)},v {staves=M.insert name staff (staves v)},t,vs,seen)
        _ -> do
          (name,expr) <- runLine line ((,) <$> ident <* symbol ":" <*> expression kinds []) s
          let (p0,v0,t0,vs0,seen0) = unchanged
          pure (p0,v0,t0,vs0++[(name,expr)],seen0)
    tuningParser = try (do
      edo <- integer
      keyword "at"
      name <- lexeme (many1 (alphaNum <|> oneOf "#-"))
      pure $ do
        midi <- pitchNumber name
        P.equalTemperament (440 * 2 ** (fromIntegral (midi-69)/12)) edo)
      <|> (do base <- number; keyword "hz"; r <- number; pure (Right (P.Tuning base r)))
    -- reverb [hall|none] [room x] [damping x] [width x] [wet x] [predelay x]
    -- or: reverb space "impulse.wav" [wet x] [predelay x], a recorded room
    reverbParser = do
      keyword "reverb"
      recorded <- optionMaybe (keyword "space" *> quoted)
      base <- if recorded /= Nothing then pure A.noReverb
              else option A.noReverb ((A.hall <$ keyword "hall") <|> (A.noReverb <$ keyword "none"))
      fields <- many ((,) <$> ident <*> headerNumber)
      pure $ do
        unless (length (map fst fields) == length (nub (map fst fields))) (Left "duplicate reverb setting")
        case recorded of
          Nothing -> (\rv -> (rv, Nothing)) <$> foldM (\rv (field, x) -> case field of
            "room" -> Right rv {A.roomSize = x}
            "damping" -> Right rv {A.damping = x}
            "width" -> Right rv {A.width = x}
            "wet" -> Right rv {A.wet = x}
            "predelay" -> Right rv {A.preDelay = x}
            _ -> Left ("unknown reverb setting: " ++ field)) base fields
          Just path -> do
            impulse <- case recordings of
              Deferred -> Right (placeholderRoom path)
              Loaded assets _ -> maybe (Left ("recordings are not loaded: " ++ path ++ " (read the document with loadDocument, as neomusic does)"))
                                   Right (M.lookup path (rooms assets))
            room <- foldM (\r (field, x) -> case field of
              "wet" -> Right r {A.roomWet = x}
              "predelay" -> Right r {A.roomPreDelay = x}
              _ -> Left ("a recorded room takes only wet and predelay, not " ++ field)) (A.Room impulse 0.3 0.02) fields
            Right (A.noReverb, Just room)
    -- master [drive x] [peak x] [tail x] [rate n] [normalize on|off]
    masterParser line m0 = do
      keyword "master"
      fields <- many ((,) <$> ident <*> lexeme (many1 (noneOf " \t\r")))
      pure $ do
        unless (length (map fst fields) == length (nub (map fst fields))) (Left "duplicate master setting")
        foldM (\m (field, value) -> case field of
          "drive" -> (\x -> m {A.mixDrive = x}) <$> runLine line headerNumber value
          "peak" -> (\x -> m {A.mixPeak = x}) <$> runLine line headerNumber value
          "tail" -> (\x -> m {A.mixTail = x}) <$> runLine line headerNumber value
          "rate" -> (\x -> m {A.mixRate = x}) <$> runLine line integer value
          "bits" -> (\x -> m {A.mixBits = x}) <$> runLine line integer value
          "normalize" -> case value of
            "on" -> Right m {A.mixNormalize = True}
            "off" -> Right m {A.mixNormalize = False}
            _ -> Left "normalize must be on or off"
          _ -> Left ("unknown master setting: " ++ field)) m0 fields
    instrumentParser = do
      keyword "instrument"
      name <- ident
      _ <- symbol "="
      preset <- ident
      attrs <- many ((,) <$> ident <*> lexeme (many1 (noneOf " \t\r")))
      pure (name,preset,attrs)
    applyAttr line (i,staff) (attr,value) = case attr of
      "staff" -> case value of
        "treble" -> Right (i,Treble)
        "bass" -> Right (i,Bass)
        _ -> Left "staff must be treble or bass"
      "pitch" -> case value of
        "pitched" -> Right (i {pitchIdentity=Pitched},staff)
        "unpitched" -> Right (i {pitchIdentity=Unpitched},staff)
        _ -> case percussionKey value of
          Just k -> Right (i {pitchIdentity=Percussion k},staff)
          Nothing -> Left "instrument pitch must be pitched, unpitched, or a MIDI key (0..127 or C4)"
      "gain" -> do x <- runLine line headerNumber value; pure (i {gain=x},staff)
      "pan" -> do x <- runLine line headerNumber value; pure (i {pan=x},staff)
      "send" -> do x <- runLine line headerNumber value; pure (i {send=x},staff)
      -- choke a,b: a note of this instrument ends ringing notes of a and b.
      "choke" -> do
        let names = splitOn ',' value
        when (any null names) (Left "choke takes instrument names, separated by commas")
        pure (i {chokes = map Choke names ++ chokes i},staff)
      -- mono strings: a note ends an earlier note of this instrument on the same string.
      "mono" -> case value of
        "strings" -> Right (i {chokes = ChokeGroup : chokes i},staff)
        _ -> Left "mono must be strings (a note ends an earlier note on the same string)"
      _ -> Left ("unknown instrument attribute: "++attr)
    splitOn c xs = case break (== c) xs of
      (a, []) -> [a]
      (a, _ : more) -> a : splitOn c more
    percussionKey v = case pitchNumber v of
      Right k -> Just k
      Left _ -> case runLine 0 integer v of
        Right k | k >= 0 && k <= 127 -> Just k
        _ -> Nothing

-- | What evaluation can see: the document's and the prelude's definitions,
-- whether it is inside a prelude body, the parameters bound here, and the
-- definitions being expanded (to reject recursion).
data Env = Env
  { userDefs :: M.Map Name Definition, preludeDefs :: M.Map Name Definition, inPrelude :: Bool
  , locals :: M.Map Name Value, active :: [Name] }

-- | The value of a signal expression.
signalValue :: Env -> NumE -> Either String Signal
signalValue env e = case e of
  NLit r -> Right (Const r)
  NVar v -> case M.lookup v (locals env) of
    Just (SignalV sig) -> Right sig
    Just (MusicV _) -> Left (v ++ " is music, not a number")
    Nothing -> Left ("unknown number: " ++ v)
  NNeg a -> negateSignal <$> recur a
  NBin op a b -> do
    x <- recur a
    y <- recur b
    case op of
      '+' -> Right (plus x y)
      '-' -> Right (plus x (negateSignal y))
      '*' -> Right (times x y)
      _ -> do
        k <- constantNumber "a divisor" y
        if k == 0 then Left "division by zero" else Right (times x (Const (1 / k)))
  NPoints ps -> Points <$> mapM (\(u, v) -> (,) <$> (recur u >>= constantNumber "a point") <*> (recur v >>= constantNumber "a point")) ps
  NOsc w r -> Osc w <$> (recur r >>= constantNumber "a wave's rate")
  NCents a -> do
    x <- recur a
    pure (maybe (Cents x) (Cents . Const) (constantValue x))
  NArrow a b -> do
    x <- recur a >>= constantNumber "the start of a -> b"
    y <- recur b >>= constantNumber "the end of a -> b"
    pure (Points [(0, x), (1, y)])
  NNoise seed rate offset -> do
    k <- recur seed >>= constantNumber "a noise's seed"
    unless (denominator k == 1) (Left "a noise's seed must be a whole number")
    r <- recur rate >>= constantNumber "a noise's rate"
    unless (r > 0) (Left "a noise's rate must be positive")
    o <- maybe (Right 0) (\x -> recur x >>= constantNumber "where a noise starts") offset
    pure (Noise (numerator k) r o)
  NStart a -> Start <$> recur a
  where recur = signalValue env

-- | A signal that must be a plain constant here.
constantNumber :: String -> Signal -> Either String Rational
constantNumber what sig = maybe (Left (what ++ " must be a constant number")) Right (constantValue sig)

-- | The value of an expression that must be a plain number.
numberValue :: Env -> NumE -> Either String Rational
numberValue env e = signalValue env e >>= constantNumber "this value"

ratText :: Rational -> String
ratText x = show (numerator x) ++ if denominator x == 1 then "" else "/" ++ show (denominator x)

-- | A number that must be whole (repeats, transposition, notes).
wholeNumber :: String -> Rational -> Either String Int
wholeNumber what r
  | denominator r /= 1 = Left (what ++ " must be a whole number, not " ++ ratText r)
  | numerator r < toInteger (minBound :: Int) || numerator r > toInteger (maxBound :: Int) = Left (what ++ " is out of range")
  | otherwise = Right (fromInteger (numerator r))

positiveNumber :: String -> Rational -> Either String Rational
positiveNumber what r = if r > 0 then Right r else Left (what ++ " must be positive, not " ++ ratText r)

-- Split on written beats. Preserve parallel voices and rests on both sides.
splitGroup :: Name -> Rational -> Rational -> Score -> Either String (Score, Score)
splitGroup part boundary = split
  where
    crosses what = Left ("per: " ++ what ++ " crosses beat " ++ ratText boundary ++ " in " ++ part)
    split at s | at <= 0 = Right (Silence 0, s)
               | at >= scoreLength s = Right (s, Silence 0)
    split _ (Speech _ _ _) = crosses "a spoken phrase"
    split at (Silence d) = Right (Silence at, Silence (d - at))
    split at (a :>>: b)
      | at < scoreLength a = do
          (x,y) <- split at a
          pure (x,y :>>: b)
      | otherwise = do
          (x,y) <- split (at - scoreLength a) b
          pure (a :>>: x,y)
    split at (a :||: b) = do
      (x,y) <- split at a
      (u,v) <- split at b
      pure (x :||: u, y :||: v)
    split at (Line instrumentName es) = do
      (x,y) <- events at es
      pure (Line instrumentName x, Line instrumentName y)
    split at (Tempo shape@(Ramp a b) s) | a == b = do
      (x,y) <- split at s
      pure (Tempo shape x, Tempo shape y)
    split _ (Tempo _ _) = crosses "a tempo curve"
    split at (Lyrics ls s) = do
      (x,y) <- split at s
      (_, notes) <- flatten x
      let (left,right) = splitAt (length (filter (not . null . pitches . event) notes)) ls
          attach [] music = music
          attach wordsHere music = Lyrics wordsHere music
      case right of
        Hold : _ -> crosses "a lyric hold"
        _ -> pure (attach left x, attach right y)
    events _ [] = Right ([],[])
    events at allEvents@(e:es)
      | at == 0 = Right ([],allEvents)
      | at >= dur e = do
          (x,y) <- events (at - dur e) es
          pure (e:x,y)
      | null (pitches e) = Right ([e {dur = at}], e {dur = dur e - at}:es)
      | otherwise = crosses "a note"

evaluate :: Env -> Name -> Expr -> Either String Score
evaluate env name expr = case expr of
  Notes xs -> pure (Line name (chord xs))
  NoteE e -> do
    x <- num e >>= wholeNumber "a number used as a note"
    pure (Line name (chord [x]))
  SeqE xs -> foldr (:>>:) (Silence 0) <$> mapM recur xs
  ParE a b -> (:||:) <$> recur a <*> recur b
  Speak k text -> Speech name text <$> (num k >>= positiveNumber "speech duration")
  Per k transform body -> do
    width <- num k >>= positiveNumber "per interval"
    input <- recur body
    let apply chunk = do
          output <- evaluate env {locals = M.insert "$group" (MusicV chunk) (locals env)} name transform
          unless (scoreLength output == scoreLength chunk)
            (Left ("per in " ++ name ++ ": function changed group length from " ++ ratText (scoreLength chunk)
              ++ " to " ++ ratText (scoreLength output)))
          pure output
        groups start remaining
          | scoreLength remaining <= width = apply remaining
          | otherwise = do
              (first, restOfScore) <- splitGroup name (start + width) width remaining
              (:>>:) <$> apply first <*> groups (start + width) restOfScore
    groups 0 input
  Fill k e -> do
    target <- num k
    when (target < 0) (Left "fill length must be nonnegative")
    body <- recur e
    let actual = scoreLength body
    case compare actual target of
      GT -> Left ("fill: phrase is " ++ ratText actual ++ " beats, requested " ++ ratText target)
      EQ -> pure body
      LT -> pure (body :>>: Silence (target - actual))
  Scale k e -> do k' <- num k >>= positiveNumber "a duration factor"; scaleScore k' <$> recur e
  Trans k e -> do k' <- num k >>= wholeNumber "a transposition"; mapPhrases (transpose k') <$> recur e
  Repeat k e -> do
    k' <- num k >>= wholeNumber "a repeat count"
    when (k' < 0) (Left "repeat count must be nonnegative")
    x <- recur e
    pure (mconcat (replicate k' x))
  Rev e -> reverseScore <$> recur e
  Inv e -> mapPhrases invert <$> recur e
  Gate g e -> do g' <- num g >>= positiveNumber "a gate"; mapPhrases (scaleGate g') <$> recur e
  Pedal e -> pedal <$> recur e
  TempoE shape e -> do
    s <- tempoShape shape
    Tempo s <$> recur e
  LyricsE ls e -> Lyrics ls <$> recur e
  PitchE p e -> do sig <- signalValue env p; mapPhrases (addPitch sig) <$> recur e
  LevelE l e -> do sig <- signalValue env l; mapPhrases (scaleLevel sig) <$> recur e
  PitchAcrossE p e -> do sig <- signalValue env p; recur e >>= pitchAcross sig
  StrengthE l e -> do sig <- signalValue env l; _ <- constantNumber "strength" sig; mapPhrases (scaleStrength sig) <$> recur e
  StrengthAcrossE l e -> do sig <- signalValue env l; recur e >>= strengthAcross sig
  DynamicsAcrossE l e -> do sig <- signalValue env l; recur e >>= dynamicsAcross sig
  LevelAcrossE l e -> do sig <- signalValue env l; recur e >>= levelAcross sig
  LagE l e -> do k <- num l; mapPhrases (addLag k) <$> recur e
  LagAcrossE l e -> do sig <- signalValue env l; recur e >>= lagAcross sig
  GlideE f e -> do
    f' <- num f >>= positiveNumber "a glide fraction"
    when (f' > 1) (Left "glide fraction must be within 0..1")
    glide f' <$> recur e
  Ref ref args -> case M.lookup ref (locals env) of
    Just (MusicV x) | null args -> Right x
    Just (SignalV sig) | null args -> do
      x <- constantNumber "a number used as a note" sig >>= wholeNumber "a number used as a note"
      pure (Line name (chord [x]))
    Just _ -> Left (ref ++ " is a parameter and cannot be called")
    Nothing -> do
      unless (ref `notElem` active env) (Left ("recursive definition: "++intercalate " -> " (reverse (ref:active env))))
      let visible = if inPrelude env then preludeDefs env else M.union (userDefs env) (preludeDefs env)
      Definition params body fromPrelude <- maybe (Left ("unknown binding: "++ref)) Right (M.lookup ref visible)
      unless (length params == length args) (Left ("wrong arity: "++ref))
      values <- mapM argument args
      let inner = env {inPrelude = fromPrelude, locals = M.fromList (zip (map paramName params) values), active = ref : active env}
      either (Left . (("in " ++ ref ++ ": ") ++)) Right (evaluate inner name body)
  where
    recur = evaluate env name
    num = numberValue env
    tempoShape shape = case shape of
      SignalShape r -> do
        sig <- signalValue env r
        case (constantValue sig, sig) of
          (Just k, _) -> steady <$> positiveNumber "a speed" k
          (_, Points [(0, a), (1, b)]) -> Ramp <$> positiveNumber "a speed" a <*> positiveNumber "a speed" b
          _ -> Left "speed takes a constant, a -> b, or cycle {...}"
      CycleShape segs -> Cycle <$> mapM (\(l, sub) -> (,) <$> (num l >>= positiveNumber "a cycle segment's length") <*> tempoShape sub) segs
    argument (MusicArg e) = MusicV <$> recur e
    argument (NumberArg e) = SignalV <$> signalValue env e

-- | Canonical expanded source. Instruments/headers are supplied by the caller;
-- each structural leaf is a voice with an explicit initial delay. No bindings
-- need to survive expansion. Parallel structure preserves exact beat onsets.
prettyScore :: Score -> Either String String
prettyScore s = do
  (total,events) <- flatten s
  -- Preserve the conductor's tree, including nested factors, as one owner.
  let tempos = ["conductor: " ++ clockSource (conductorOf s) | not (null (tempoNodes s))]
  pure (unlines ([instrument e ++ ": " ++ silence (onset e) ++ token (event e)
                  ++ silence (total-onset e-dur (event e)) | e <- events] ++
                [part ++ ": " ++ silence at ++ " speak " ++ rat (end-at) ++ " \"" ++ text ++ "\"" ++ silence (total-end) | (part,text,at,end) <- spokenCues s] ++
                (if null events && null (spokenCues s) then ["instrument silent = sine", "silent: "++if total == 0 then "[0]*0" else "_:"++rat total] else [])
                ++ tempos))
  where
    clockSource (Speech _ _ d) = clockSource (Silence d)
    clockSource (Silence 0) = "[_]*0"
    clockSource (Silence d) = "_:" ++ rat d
    clockSource (a :>>: b) = "[" ++ clockSource a ++ " " ++ clockSource b ++ "]"
    clockSource (a :||: b) = "[" ++ clockSource a ++ " & " ++ clockSource b ++ "]"
    clockSource (Tempo shape body) = "speed " ++ shapeSource shape ++ " [" ++ clockSource body ++ "]"
    clockSource (Lyrics _ body) = clockSource body
    clockSource (Line _ xs) = clockSource (Silence (sum (map dur xs)))
    rat = ratText
    -- Every compound is parenthesised, so it reads back as one atom.
    signalText sig = case sig of
      Const k -> rat k
      Points ps -> "{"++unwords [rat u++":"++rat y | (u, y) <- ps]++"}"
      Osc w r -> "("++(case w of Sine -> "sine "; Square -> "square ")++rat r++")"
      a :+: b -> "("++signalText a++" + "++signalText b++")"
      a :*: b -> "("++signalText a++" * "++signalText b++")"
      Cents a -> "(cents "++signalText a++")"
      Noise seed r o -> "(noise "++show seed++" "++rat r++(if o == 0 then "" else " at "++rat o)++")"
      Start a -> "(start "++signalText a++")"
    silence 0 = ""
    silence d = " _:"++rat d++" "
    token e = "["++lagged e (struck e (leveled e (pitched e (gated e (pitch (pitches e)++":"++rat (dur e))))))++"]"
    struck e body = if strength e == Const 1 || null (pitches e) then body else "strength "++signalText (strength e)++" ["++body++"]"
    lagged e body = if lag e == 0 then body else "lag "++signedRat (lag e)++" ["++body++"]"
    signedRat k = if k < 0 then "(-"++rat (negate k)++")" else rat k
    leveled e body = if level e == Const 1 then body else "level "++signalText (level e)++" ["++body++"]"
    pitched e body = if pitchShift e == Const 0 then body else "pitch "++signalText (pitchShift e)++" ["++body++"]"
    gated e body = if gate e == 1 then body else "gate "++rat (gate e)++" ["++body++"]"
    pitch [] = "_"
    pitch [P.Step x] = show x
    pitch xs = "("++unwords [show x | P.Step x <- xs]++")"
