-- | Command-line parsing for @neomusic@, kept pure so it can be tested.
--
-- One small table-driven parser serves every command, so every command has the
-- same rules: options in any order around the input file, @--flag VALUE@ and
-- @--flag=VALUE@ both accepted, each option at most once, unknown options
-- rejected by name, and @-h@/@--help@ always meaning help. 0.x matched whole
-- argument lists by position per command, which is why @staff ... --pdf@
-- worked only after @-o@ and @--help@ fell through to the usage error.
module NeoMusic.Cli
  ( Invocation (..), Command (..)
  , AudioOpts (..), defaultAudioOpts, SectionGrouping (..), AnalyzeOpts (..), defaultAnalyzeOpts
  , SheetOpts (..), defaultSheetOpts, StaffOpts (..), defaultStaffOpts
  , SamplesCommand (..), FetchOpts (..), defaultFetchOpts
  , SingerCommand (..), SingerFetchOpts (..), defaultSingerFetchOpts
  , parseArgs, usage, commandHelp, versionText, commands
  , playerCandidates, pickPlayer
  ) where

import Data.List (intercalate, isPrefixOf)
import Data.Version (showVersion)
import NeoMusic.Audio (audioExtensions)
import NeoMusic.Samples (FetchOpts (..), SamplesCommand (..), defaultFetchOpts, libraries)
import NeoMusic.Singer (SingerCommand (..), SingerFetchOpts (..), defaultSingerFetchOpts)
import qualified Paths_neomusic as Paths
import System.FilePath (takeExtension)
import Text.Read (readMaybe)

-- | What the command line asked for. 'Left' from 'parseArgs' is a usage error
-- (exit status 2); help and version are successful invocations (exit 0).
data Invocation
  = Run Command
  | Help (Maybe String)     -- ^ general help, or help for one command
  | Version
  deriving (Eq, Show)

data Command
  = Check FilePath Bool
    -- ^ validate the score and its sound settings, opening no recording; with
    -- @--assets@ ('True'), then every recording the document declares
  | Play FilePath AudioOpts
    -- ^ render to a temporary WAV and play it; never writes a file
  | Render FilePath FilePath AudioOpts
    -- ^ input, output (its extension picks the format)
  | ExportMidi FilePath FilePath
  | ExportSheet FilePath (Maybe FilePath) SheetOpts
    -- ^ the numeric sheet to @.txt@ or @.html@, or to standard output
  | ExportStaff FilePath FilePath StaffOpts
    -- ^ LilyPond source, optionally typeset to PDF
  | Analyze FilePath AnalyzeOpts
  | Samples SamplesCommand
  | Singer SingerCommand
  deriving (Eq, Show)

-- | Options for @render@ and @play@.
data AudioOpts = AudioOpts
  { optDither :: Bool             -- ^ TPDF-dither 16-bit output (default on; @--no-dither@)
  , optRate :: Maybe Int          -- ^ @--rate@: override the score's sample rate
  , optBits :: Maybe Int          -- ^ @--bits@: override the score's export depth
  , optMp3Quality :: Maybe Int    -- ^ @--mp3-quality@: LAME VBR 0 (best) .. 9; default 2
  , optLoop :: Bool }             -- ^ @--loop@: a seamless loop of the score's own length
  deriving (Eq, Show)

defaultAudioOpts :: AudioOpts
defaultAudioOpts = AudioOpts { optDither = True, optRate = Nothing, optBits = Nothing, optMp3Quality = Nothing, optLoop = False }

-- | Options for @analyze@.
data SectionGrouping = BarsPerWindow Int | NamedSections deriving (Eq, Show)

data AnalyzeOpts = AnalyzeOpts
  { optBars :: Maybe (Int, Int)   -- ^ @--bars A-B@: select mix and part tables for bars A to B
  , optSections :: Maybe SectionGrouping      -- ^ @--sections N@: group consecutive bars in non-overlapping windows
  , optStems :: Maybe FilePath }  -- ^ @--stems DIR@: also write each part's premaster stem there
  deriving (Eq, Show)

defaultAnalyzeOpts :: AnalyzeOpts
defaultAnalyzeOpts = AnalyzeOpts { optBars = Nothing, optSections = Nothing, optStems = Nothing }

-- | Options for @export sheet@.
data SheetOpts = SheetOpts
  { optMarks :: Bool   -- ^ @--marks@: show dynamics and articulation marks
  , optFlat :: Bool }  -- ^ @--flat@: HTML with flat bars (0.x's @hybrid@ command)
  deriving (Eq, Show)

defaultSheetOpts :: SheetOpts
defaultSheetOpts = SheetOpts { optMarks = False, optFlat = False }

-- | Options for @export staff@.
data StaffOpts = StaffOpts
  { optPdf :: Bool       -- ^ @--pdf@: also run lilypond
  , optNumbers :: Bool   -- ^ step numbers over the notes (default on; @--no-numbers@)
  , optDynamics :: Bool  -- ^ dynamic letters from attack strength (@--dynamics@)
  , optLegends :: [(String, String)] } -- ^ @--legend NAME=KIND,...@: instrument and chords, guitar or piano
  deriving (Eq, Show)

defaultStaffOpts :: StaffOpts
defaultStaffOpts = StaffOpts { optPdf = False, optNumbers = True, optDynamics = False, optLegends = [] }

versionText :: String
versionText = "neomusic " ++ showVersion Paths.version

-- | Every command name, with a one-line summary, in help order.
commands :: [(String, String)]
commands =
  [ ("check", "validate a score without rendering it")
  , ("play", "render a score and play it now")
  , ("render", "write a score as audio")
  , ("export", "write a score as MIDI, a numeric sheet or a LilyPond staff")
  , ("analyze", "measure the render: peaks, gain, each part's level, LUFS")
  , ("samples", "fetch, locate or remove the recorded sample libraries")
  , ("singer", "fetch, locate or remove the singer for sung voices")
  ]

usage :: String
usage = unlines $
  [ versionText ++ ": algebraic music notation, .neomusic scores to audio, MIDI and sheets"
  , ""
  , "usage: neomusic COMMAND [ARGUMENTS] [OPTIONS]"
  , "       neomusic COMMAND --help        help for one command"
  , ""
  , "commands:"
  , "  check FILE [--assets]                       validate a score (--assets: and its recordings)"
  , "  play FILE [AUDIO OPTIONS]                   render to a temporary file and play it"
  , "  render FILE -o OUT [AUDIO OPTIONS]          write audio: " ++ unwords audioExtensions
  , "  export midi FILE -o OUT.mid                 write a standard MIDI file"
  , "  export sheet FILE [-o OUT] [--marks] [--flat]"
  , "                                              numeric sheet: .txt, .html, or standard output"
  , "  export staff FILE -o OUT.ly [--pdf] [--no-numbers] [--dynamics] [--legend NAME=KIND,...]"
  , "                                              LilyPond staff (--pdf needs lilypond)"
  , "  analyze FILE [--bars A-B | --sections N] [--stems DIR]"
  , "                                              peaks, master gain, part levels, LUFS"
  , "  samples fetch|path|clean                    the recorded sample libraries (about 5 GB)"
  , "  singer fetch|path|clean                     the singer for sung voices (about 3 GB)"
  , ""
  , "options:"
  , "  -h, --help       show help"
  , "  -V, --version    print the version"
  ] ++ conventions

-- | The rules every command shares, at the foot of each help page.
conventions :: [String]
conventions =
  [ ""
  , "Options may come before or after FILE, take a value as --flag VALUE or --flag=VALUE,"
  , "and may be given once. -o and --output are the same option."
  , "Recordings are found next to the score and under each directory in NEOMUSIC_SAMPLES."
  , "exit status: 0 success; 1 the command failed (score, file or tool error); 2 usage error."
  , "Reference: https://hyperswine.github.io/neomusic/ (docs/REFERENCE.md)"
  ]

audioHelp :: [String]
audioHelp =
  [ "audio options:"
  , "  --rate HZ          sample rate, 8000..192000 (default: the score's, usually 44100)"
  , "  --bits 16|24       export depth (default: the score's, usually 16)"
  , "  --mp3-quality 0-9  LAME VBR quality for .mp3, 0 best (default 2)"
  , "  --no-dither        truncate to 16 bits instead of TPDF dither (24-bit is never dithered)"
  , "  --loop             a seamless loop: exactly the score's length, with what rings past its end"
  , "                     added to its start"
  ]

-- | Help for one command, or 'Nothing' for a name that isn't one.
commandHelp :: String -> Maybe String
commandHelp name = fmap (unlines . (++ conventions)) $ case name of
  "check" -> Just
    [ "usage: neomusic check FILE [--assets]"
    , ""
    , "Parses the score, applies the prelude and checks every sound setting, then prints"
    , "'N notes, S seconds'. It opens no recording, so it works without any sample pack."
    , "  --assets   then read every SFZ map, WAV header and room impulse the score declares,"
    , "             failing on the first missing or invalid file"
    ]
  "play" -> Just $
    [ "usage: neomusic play FILE [AUDIO OPTIONS]"
    , ""
    , "Renders to a temporary WAV and plays it with afplay (macOS) or ffplay/aplay"
    , "(whichever is on PATH). It never writes a file; use render for that."
    , "" ] ++ audioHelp
  "render" -> Just $
    [ "usage: neomusic render FILE -o OUT [AUDIO OPTIONS]"
    , ""
    , "Writes the score as audio. OUT's extension picks the format: " ++ unwords audioExtensions ++ "."
    , "WAV is written directly; the others are encoded by ffmpeg, which must be on PATH."
    , "  -o, --output OUT   the file to write (required)"
    , "" ] ++ audioHelp
  "export" -> Just
    [ "usage: neomusic export midi FILE -o OUT.mid"
    , "       neomusic export sheet FILE [-o OUT.txt|OUT.html] [--marks] [--flat]"
    , "       neomusic export staff FILE -o OUT.ly [--pdf] [--no-numbers] [--dynamics] [--legend NAME=KIND,...]"
    , ""
    , "midi    a standard MIDI file with the score's tempo map"
    , "sheet   the numeric sheet; without -o it is printed as text"
    , "          --marks   show dynamics and articulation marks"
    , "          --flat    HTML with flat bars (needs -o OUT.html)"
    , "staff   LilyPond source for a piano-style staff"
    , "          --pdf          also typeset OUT.pdf with lilypond (must be on PATH)"
    , "          --no-numbers   leave the step numbers off the notes"
    , "          --dynamics     write dynamics (p, mf, f ...) from the notes' strength"
    , "          --legend NAME=KIND,...   below the music, every chord an instrument plays,"
    , "                         named, with its notes as Neo steps; KIND is chords, guitar"
    , "                         (fret diagrams) or piano (keyboards); NAME may join"
    , "                         instruments with + (rh+lh=piano)"
    ]
  "analyze" -> Just
    [ "usage: neomusic analyze FILE [--bars A-B | --sections N] [--stems DIR]"
    , ""
    , "Renders the score and reports peaks, the master gain, the notes sounding at the peak,"
    , "each part's level in the mix and, with ffmpeg on PATH, EBU R128 loudness."
    , "  --bars A-B       show mix and part tables for bars A to B (from 1)"
    , "  --sections N|form  group by N bars or by named section occurrences"
    , "  --stems DIR      write full-length premaster files as DIR/<part>.wav"
    , "Headline peaks, gain, overs, mastered RMS and FFmpeg measurements cover the full render."
    ]
  "samples" -> Just
    [ "usage: neomusic samples path"
    , "       neomusic samples fetch [--only LIB[,LIB...]] [--archive-dir DIR] [--offline]"
    , "       neomusic samples clean [--yes]"
    , ""
    , "Scores that use recorded instruments need sample libraries that are not installed with"
    , "neomusic (about 5 GB in all). They live in one directory: the first entry of"
    , "NEOMUSIC_SAMPLES if it is set, else $XDG_DATA_HOME/neomusic/samples, else"
    , "~/.local/share/neomusic/samples (the same on macOS and Linux)."
    , ""
    , "path    print that directory"
    , "fetch   download, checksum and unpack the libraries there (resumable; needs python3, and"
    , "        ffmpeg plus bsdtar or 7z for some libraries). Downloads are kept in DIR/downloads."
    , "          --only LIB       just these: " ++ intercalate ", " libraries
    , "          --archive-dir D  keep the downloaded archives in D instead"
    , "          --offline        use archives already downloaded; never touch the network"
    , "clean   remove that directory and its downloads. It only removes a directory that"
    , "        fetch made; it asks first unless --yes (-y) is given."
    ]
  "singer" -> Just
    [ "usage: neomusic singer path"
    , "       neomusic singer fetch [--archive-dir DIR] [--offline]"
    , "       neomusic singer clean [--yes]"
    , ""
    , "Rendering a score with a sung voice needs a singer (SoulX-Singer) that is not installed"
    , "with neomusic: about 3 GB to download, 4 GB on disk. It lives in one directory:"
    , "NEOMUSIC_SINGER_HOME if it is set, else $XDG_DATA_HOME/soulx-singer, else"
    , "~/.local/share/soulx-singer (the same on macOS and Linux). check, export midi, export"
    , "sheet and export staff work without it."
    , ""
    , "path    print that directory"
    , "fetch   install the singer, its own Python and the English demo voice there, checking"
    , "        every file (resumable; safe to run again; needs only python3). Apple Silicon"
    , "        Macs, and Linux on x86_64 and arm64."
    , "          --archive-dir D  keep the downloaded files in D instead of DIR/downloads"
    , "          --offline        use files already downloaded; never touch the network"
    , "clean   remove that directory and its downloads. It only removes a directory that"
    , "        fetch made; it asks first unless --yes (-y) is given."
    ]
  _ -> Nothing

-- | An option a command accepts: its names (the first is canonical) and
-- whether it takes a value.
data Opt = Opt [String] Bool

output :: Opt
output = Opt ["--output", "-o"] True

audioOpts :: [Opt]
audioOpts = [Opt ["--rate"] True, Opt ["--bits"] True, Opt ["--mp3-quality"] True, Opt ["--no-dither"] False, Opt ["--loop"] False]

-- | Commands removed in 1.0, with what replaced them, so old scripts fail with
-- directions instead of a bare usage error.
removed :: String -> Maybe String
removed name = case name of
  "midi" -> Just "export midi FILE -o OUT.mid"
  "sheet" -> Just "export sheet FILE [-o OUT.txt|OUT.html] [--marks]"
  "hybrid" -> Just "export sheet FILE -o OUT.html --flat"
  "staff" -> Just "export staff FILE -o OUT.ly [--pdf] [--no-numbers] [--dynamics] [--legend NAME=KIND,...]"
  _ -> Nothing

isHelp :: String -> Bool
isHelp a = a `elem` ["-h", "--help"]

parseArgs :: [String] -> Either String Invocation
parseArgs args = case args of
  [] -> Left usage
  [flag] | isHelp flag -> Right (Help Nothing)
  [flag] | flag `elem` ["-V", "--version"] -> Right Version
  ["help"] -> Right (Help Nothing)
  ["help", name] | Just _ <- commandHelp name -> Right (Help (Just name))
  name : rest
    | any isHelp (takeWhile (/= "--") rest), Just _ <- commandHelp name -> Right (Help (Just name))
    | Just replacement <- removed name ->
        Left ("'neomusic " ++ name ++ "' was replaced in 1.0 by: neomusic " ++ replacement)
  "check" : rest -> do
    (flags, files) <- options "check" [Opt ["--assets"] False] rest
    file <- one "check" files
    Right (Run (Check file (has "--assets" flags)))
  "play" : rest
    | any (\a -> a `elem` ["-o", "--output"] || "--output=" `isPrefixOf` a) rest ->
        Left "play never writes a file in 1.0; use: neomusic render FILE -o OUT"
    | otherwise -> do
        (flags, files) <- options "play" audioOpts rest
        file <- one "play" files
        Run . Play file <$> audio flags
  "render" : rest -> do
    (flags, files) <- options "render" (output : audioOpts) rest
    file <- one "render" files
    out <- value "--output" flags `orElse` "render needs an output file: neomusic render FILE -o OUT.wav"
    if takeExtension out `elem` audioExtensions then Right ()
      else Left ("render: unsupported output " ++ show out ++ "; use one of " ++ unwords audioExtensions)
    Run . Render file out <$> audio flags
  ["export"] -> Left "export needs a format: neomusic export midi|sheet|staff FILE ... (see neomusic export --help)"
  "export" : kind : rest -> case kind of
    "midi" -> do
      (flags, files) <- options "export midi" [output] rest
      file <- one "export midi" files
      out <- value "--output" flags `orElse` "export midi needs an output file: neomusic export midi FILE -o OUT.mid"
      Right (Run (ExportMidi file out))
    "sheet" -> do
      (flags, files) <- options "export sheet" [output, Opt ["--marks"] False, Opt ["--flat"] False] rest
      file <- one "export sheet" files
      let opts = SheetOpts { optMarks = has "--marks" flags, optFlat = has "--flat" flags }
          out = value "--output" flags
      case out of
        Nothing | optFlat opts -> Left "export sheet --flat writes HTML: add -o OUT.html"
        Just o | optFlat opts, takeExtension o /= ".html" -> Left "export sheet --flat writes HTML: the output must end in .html"
               | takeExtension o `notElem` [".txt", ".html"] -> Left "export sheet: the output must end in .txt or .html (use export staff for LilyPond/PDF)"
        _ -> Right (Run (ExportSheet file out opts))
    "staff" -> do
      (flags, files) <- options "export staff" [output, Opt ["--pdf"] False, Opt ["--no-numbers"] False, Opt ["--dynamics"] False, Opt ["--legend"] True] rest
      file <- one "export staff" files
      out <- value "--output" flags `orElse` "export staff needs an output file: neomusic export staff FILE -o OUT.ly"
      if takeExtension out == ".ly" then Right () else Left "export staff: the output must end in .ly (--pdf writes the PDF beside it)"
      legends <- maybe (Right []) legendSpec (value "--legend" flags)
      Right (Run (ExportStaff file out StaffOpts { optPdf = has "--pdf" flags, optNumbers = not (has "--no-numbers" flags), optDynamics = has "--dynamics" flags, optLegends = legends }))
    _ -> Left ("export: unknown format " ++ show kind ++ "; use midi, sheet or staff (see neomusic export --help)")
  "analyze" : rest -> do
    (flags, files) <- options "analyze" [Opt ["--bars"] True, Opt ["--sections"] True, Opt ["--stems"] True] rest
    file <- one "analyze" files
    bars <- traverse barsOf (value "--bars" flags)
    sections <- traverse (\s -> if s == "form" then Right NamedSections else BarsPerWindow <$> sectionsOf s) (value "--sections" flags)
    case (bars, sections) of
      (Just _, Just _) -> Left "analyze: give --bars or --sections, not both"
      _ -> Right (Run (Analyze file AnalyzeOpts { optBars = bars, optSections = sections, optStems = value "--stems" flags }))
  ["samples"] -> Left "samples needs an action: neomusic samples fetch|path|clean (see neomusic samples --help)"
  "samples" : action : rest -> case action of
    "path" -> do
      (_, extra) <- options "samples path" [] rest
      none "samples path" extra
      Right (Run (Samples SamplesPath))
    "fetch" -> do
      (flags, extra) <- options "samples fetch" [Opt ["--only"] True, Opt ["--archive-dir"] True, Opt ["--offline"] False] rest
      none "samples fetch" extra
      only <- traverse libs (value "--only" flags)
      Right (Run (Samples (SamplesFetch defaultFetchOpts
        { fetchOnly = maybe [] id only, fetchArchiveDir = value "--archive-dir" flags, fetchOffline = has "--offline" flags })))
    "clean" -> do
      (flags, extra) <- options "samples clean" [Opt ["--yes", "-y"] False] rest
      none "samples clean" extra
      Right (Run (Samples (SamplesClean (has "--yes" flags))))
    _ -> Left ("samples: unknown action " ++ show action ++ "; use fetch, path or clean")
  ["singer"] -> Left "singer needs an action: neomusic singer fetch|path|clean (see neomusic singer --help)"
  "singer" : action : rest -> case action of
    "path" -> do
      (_, extra) <- options "singer path" [] rest
      none "singer path" extra
      Right (Run (Singer SingerPath))
    "fetch" -> do
      (flags, extra) <- options "singer fetch" [Opt ["--archive-dir"] True, Opt ["--offline"] False] rest
      none "singer fetch" extra
      Right (Run (Singer (SingerFetch defaultSingerFetchOpts
        { singerArchiveDir = value "--archive-dir" flags, singerOffline = has "--offline" flags })))
    "clean" -> do
      (flags, extra) <- options "singer clean" [Opt ["--yes", "-y"] False] rest
      none "singer clean" extra
      Right (Run (Singer (SingerClean (has "--yes" flags))))
    _ -> Left ("singer: unknown action " ++ show action ++ "; use fetch, path or clean")
  name : _
    | "-" `isPrefixOf` name -> Left ("unknown option " ++ name ++ "\n\n" ++ usage)
    | otherwise -> Left ("unknown command " ++ show name ++ "; commands are " ++ intercalate ", " (map fst commands) ++ "\n\n" ++ usage)
  where
    none cmd extra = if null extra then Right () else Left (cmd ++ " takes no file, got " ++ unwords extra)
    libs v = let names = splitOn ',' v in
      case [x | x <- names, x `notElem` libraries] of
        [] | not (null names) -> Right names
        bad -> Left ("--only must name libraries from " ++ intercalate ", " libraries ++ "; got " ++ unwords (if null bad then [show v] else bad))
    splitOn c xs = case break (== c) xs of
      (a, []) -> [a | not (null a)]
      (a, _ : rest) -> [a | not (null a)] ++ splitOn c rest
    barsOf v = case break (== '-') v of
      (a, '-' : b) | Just x <- readMaybe a, Just y <- readMaybe b, x >= 1, y >= x -> Right (x, y)
      _ -> Left ("--bars must be A-B with A at least 1 and B not before A, got " ++ show v)
    sectionsOf v = case readMaybe v of
      Just n | n >= (1 :: Int) -> Right n
      _ -> Left ("--sections must be a number of bars, at least 1, got " ++ show v)

orElse :: Maybe a -> String -> Either String a
orElse m msg = maybe (Left msg) Right m

-- | Split a command's arguments into options and operands. Each option is
-- returned under its canonical name with its value (switches have none).
-- @--@ ends the options, for a file whose name starts with a dash.
options :: String -> [Opt] -> [String] -> Either String ([(String, Maybe String)], [String])
options cmd known = go [] []
  where
    go flags files args = case args of
      [] -> Right (reverse flags, reverse files)
      "--" : rest -> Right (reverse flags, reverse files ++ rest)
      arg : rest
        | "-" `isPrefixOf` arg && arg /= "-" ->
            let (name, inline) = case break (== '=') arg of
                  (n, '=' : v) | "--" `isPrefixOf` n -> (n, Just v)
                  _ -> (arg, Nothing)
            in case [o | o@(Opt names _) <- known, name `elem` names] of
                 [Opt names takesValue] -> do
                   let canonical = case names of (c : _) -> c; [] -> name
                   if canonical `elem` map fst flags then Left (cmd ++ ": " ++ name ++ " given more than once") else Right ()
                   case (takesValue, inline, rest) of
                     (True, Just v, _) -> go ((canonical, Just v) : flags) files rest
                     (True, Nothing, v : rest') -> go ((canonical, Just v) : flags) files rest'
                     (True, Nothing, []) -> Left (cmd ++ ": " ++ name ++ " needs a value")
                     (False, Just _, _) -> Left (cmd ++ ": " ++ name ++ " takes no value")
                     (False, Nothing, _) -> go ((canonical, Nothing) : flags) files rest
                 _ -> Left (cmd ++ ": unknown option " ++ name ++ allowed)
        | otherwise -> go flags (arg : files) rest
    top = takeWhile (/= ' ') cmd
    allowed = case [n | Opt (n : _) _ <- known] of
      [] -> " (it takes none; see neomusic " ++ top ++ " --help)"
      names -> " (allowed: " ++ unwords names ++ "; see neomusic " ++ top ++ " --help)"

one :: String -> [String] -> Either String FilePath
one cmd files = case files of
  [file] -> Right file
  [] -> Left (cmd ++ " needs a score: neomusic " ++ cmd ++ " FILE.neomusic")
  _ -> Left (cmd ++ " takes one score, got " ++ unwords files)

has :: String -> [(String, Maybe String)] -> Bool
has name = any ((== name) . fst)

-- | @gtr=guitar,keys=piano@: which instruments get a legend, and what kind.
legendSpec :: String -> Either String [(String, String)]
legendSpec text = mapM one' (splitOn ',' text)
  where
    one' item = case break (== '=') item of
      (name, '=' : kind) | not (null name), kind `elem` ["chords", "guitar", "piano"] -> Right (name, kind)
      _ -> Left ("export staff: --legend takes NAME=KIND items separated by commas, KIND chords, guitar or piano; got " ++ show item)
    splitOn c s = case break (== c) s of
      (a, _ : b) -> a : splitOn c b
      (a, []) -> [a]

value :: String -> [(String, Maybe String)] -> Maybe String
value name flags = case [v | (n, Just v) <- flags, n == name] of
  (v : _) -> Just v
  [] -> Nothing

audio :: [(String, Maybe String)] -> Either String AudioOpts
audio flags = do
  rate <- traverse (number "--rate" (\r -> r >= 8000 && r <= 192000) "8000..192000") (value "--rate" flags)
  bits <- traverse (number "--bits" (`elem` [16, 24]) "16 or 24") (value "--bits" flags)
  quality <- traverse (number "--mp3-quality" (\q -> q >= 0 && q <= 9) "0..9") (value "--mp3-quality" flags)
  Right AudioOpts { optDither = not (has "--no-dither" flags), optRate = rate, optBits = bits
                  , optMp3Quality = quality, optLoop = has "--loop" flags }

number :: String -> (Int -> Bool) -> String -> String -> Either String Int
number flag ok range v = case readMaybe v of
  Just x | ok x -> Right x
  _ -> Left (flag ++ " must be " ++ range ++ ", got " ++ show v)

-- | Audio players to try, in order, for an operating system name as in
-- 'System.Info.os', with the arguments that play a WAV file and exit.
playerCandidates :: String -> [(String, FilePath -> [String])]
playerCandidates os = (if os == "darwin" then (afplay :) else id) [ffplay, aplay]
  where
    afplay = ("afplay", \f -> [f])
    ffplay = ("ffplay", \f -> ["-nodisp", "-autoexit", "-loglevel", "error", f])
    aplay = ("aplay", \f -> ["-q", f])

-- | The first candidate player that is available, with its full argument list.
pickPlayer :: String -> (String -> Bool) -> FilePath -> Maybe (String, [String])
pickPlayer os available file =
  case [ (name, mk file) | (name, mk) <- playerCandidates os, available name ] of
    (p : _) -> Just p
    [] -> Nothing
