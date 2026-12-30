module Main (main) where

import qualified Data.ByteString.Lazy as BL
import qualified NeoMusic.Audio as A
import qualified NeoMusic.Analysis as Analysis
import qualified Data.Vector.Unboxed as V
import Control.Concurrent (forkOn, getNumCapabilities, newEmptyMVar, putMVar, readMVar)
import Control.Exception (evaluate)
import Data.ByteString.Builder (doubleLE, hPutBuilder)
import System.IO (IOMode(WriteMode), hPutStrLn, hSetEncoding, stderr, stdout, withBinaryFile)
import GHC.IO.Encoding (setLocaleEncoding, utf8)
import Control.Monad (forM_, when)
import NeoMusic.Language
import NeoMusic.Midi (midi)
import NeoMusic.Numeric (NumericView (..), numericHtmlWithSections, numericPageWithSections, plain)
import NeoMusic.Sheet (Legend (..), StaffOptions (..), engraveWith)
import qualified NeoMusic.Score as S
import qualified NeoMusic.Voice as Voice
import System.Environment (getArgs)
import System.Directory (createDirectoryIfMissing, findExecutable)
import System.FilePath (dropExtension, takeExtension, (<.>), (</>))
import System.Info (os)
import System.IO.Temp (withSystemTempDirectory)
import Data.List (intercalate, isInfixOf, isPrefixOf)
import Data.Maybe (isJust)
import Text.Printf (printf)
import NeoMusic.Cli
import NeoMusic.Samples (runSamples, samplesSearchPath)
import NeoMusic.Singer (runSinger)
import System.Process (callProcess, readProcessWithExitCode)
import System.Exit (die, exitWith, ExitCode(..))

main :: IO ()
main = do
  -- Scores, LilyPond files (which use ¢ for cents) and sheets are UTF-8 by
  -- definition, not by locale. GHC's default follows the locale, so under
  -- LANG=C (Debian containers, cron, ssh without AcceptEnv) reading a score
  -- with a non-ASCII comment or writing a microtonal staff failed with
  -- "cannot encode character". Fix the encoding once, before any handle opens.
  setLocaleEncoding utf8
  hSetEncoding stdout utf8
  hSetEncoding stderr utf8
  args <- getArgs
  case parseArgs args of
    -- Usage errors exit 2 and runtime failures 1 (via 'die'), so a script can
    -- tell "I called it wrong" from "the score is wrong" (docs/REFERENCE.md).
    Left message -> hPutStrLn stderr message >> exitWith (ExitFailure 2)
    Right Version -> putStrLn versionText
    Right (Help Nothing) -> putStr usage
    Right (Help (Just name)) -> putStr (maybe usage id (commandHelp name))
    Right (Run command) -> runCommand command

runCommand :: Command -> IO ()
runCommand command = case command of
  Render input output opts -> renderTo opts input output
  Play input opts -> playNow opts input
  ExportMidi input output -> do
    doc <- readViewDocument input
    orDie (midi (performance doc) (score doc)) >>= BL.writeFile output
  ExportSheet input output opts -> do
    doc <- readViewDocument input
    let reading = plain {showMarks = optMarks opts, flatBars = optFlat opts}
        marks = [(at,name) | (name,at,_) <- sectionSpans (sheetView doc)]
        perf = performance doc
        music = score doc
    case output of
      Nothing -> orDie (numericPageWithSections marks reading perf music) >>= putStr
      Just file | takeExtension file == ".html" -> orDie (numericHtmlWithSections marks reading perf music) >>= writeFile file
                | otherwise -> orDie (numericPageWithSections marks reading perf music) >>= writeFile file
  ExportStaff input output opts -> do
    doc <- readViewDocument input
    let view = (sheetView doc) {numbers = optNumbers opts}
    text <- orDie (engraveWith StaffOptions {staffDynamics = optDynamics opts, staffLegends = [(n, legendKind k) | (n, k) <- optLegends opts]} (performance doc) view (score doc))
    writeFile output text
    when (optPdf opts) $ do
      executable <- findExecutable "lilypond"
      program <- maybe (die "LilyPond source was written; the PDF needs lilypond on PATH (brew install lilypond)") pure executable
      callProcess program ["--pdf", "-o", dropExtension output, output]
  Analyze input opts -> analyzeFile opts input
  Samples sub -> runSamples sub
  Singer sub -> runSinger sub
  -- Plain check reads no file but the score (not even NEOMUSIC_SAMPLES): loading
  -- recordings first would let a missing pack hide a score error.
  Check input withAssets -> do
    result <- if withAssets
      then do
        dirs <- sampleDirs
        checkAssetsWithWarnings dirs input
      else checkDocumentWithWarnings <$> readFile input
    (summary, warnings) <- orDie result
    mapM_ (hPutStrLn stderr . ("warning: " ++)) warnings
    summarize summary

-- | The line @check@ prints, the same for both modes.
summarize :: (Int, Double) -> IO ()
summarize (count, seconds) = putStrLn (show count ++ " notes, " ++ show seconds ++ " seconds")

renderTo :: AudioOpts -> FilePath -> FilePath -> IO ()
renderTo opts input output = do
  doc <- readDocument input
  let dither = if optDither opts then A.defaultDither else A.NoDither
      perf = performance doc
      base = S.mix perf
      mixed = base { A.mixRate = maybe (A.mixRate base) id (optRate opts)
                   , A.mixBits = maybe (A.mixBits base) id (optBits opts) }
      music = score doc
  cfg <- Voice.defaultVoiceRunnerConfig
  timeline <- Voice.synthesizeTimeline cfg perf {S.mix = mixed} music >>= orDie
  if optLoop opts
    then do
      loop <- A.writeTimelineLoop dither (maybe 2 id (optMp3Quality opts)) output mixed timeline
      let (opening, closing) = A.loopEdgeDb loop
      printf "Loop: %.3f s, with %.3f s of ring added around to the start; first second %.1f dBFS, last second %.1f dBFS\n"
        (A.loopSeconds loop) (A.loopWrapped loop) opening closing
    else A.writeTimelineMixEncoded dither (maybe 2 id (optMp3Quality opts)) output mixed timeline

-- | Render to a temporary WAV and play it with the first available player.
playNow :: AudioOpts -> FilePath -> IO ()
playNow opts input = do
  found <- mapM (\(name, _) -> (,) name . isJust <$> findExecutable name) (playerCandidates os)
  let available name = maybe False id (lookup name found)
  case pickPlayer os available "" of
    Nothing -> die ("play: no audio player found on PATH (tried "
      ++ intercalate ", " (map fst (playerCandidates os))
      ++ "). Install one, or write a file with: neomusic render "++input++" -o out.wav")
    Just _ -> withSystemTempDirectory "neomusic" $ \dir -> do
      let wav = dir </> "play.wav"
      renderTo opts input wav
      case pickPlayer os available wav of
        Just (player, playerArgs) -> callProcess player playerArgs
        Nothing -> pure ()

readViewDocument :: FilePath -> IO Document
readViewDocument path = do
  dirs <- sampleDirs
  loadViewDocument dirs path >>= orDie

-- | A document with the recordings it names, found next to it or under each
-- directory in NEOMUSIC_SAMPLES.
--
-- A note no recording answers stops here ('documentCoverage'), before a sung
-- line is sent to the singer or anything is synthesized.
readDocument :: FilePath -> IO Document
readDocument path = do
  dirs <- sampleDirs
  doc <- loadDocument dirs path >>= orDie
  doc <$ orDie (documentCoverage doc)

-- | The directories searched for recordings: NEOMUSIC_SAMPLES, or the
-- default that `neomusic samples fetch` fills ("NeoMusic.Samples").
sampleDirs :: IO [FilePath]
sampleDirs = samplesSearchPath

orDie :: Either String a -> IO a
orDie = either die pure

-- | A list of values, each made on its own thread with @force@, spread round
-- over the cores; this thread only waits. The list is read as it goes, so
-- lazily made elements are made on their own threads and no more of them
-- exist at once.
onCores :: (a -> IO b) -> [a] -> IO [b]
onCores force xs = do
  cores <- max 1 <$> getNumCapabilities
  let start (i, x) = do
        box <- newEmptyMVar
        _ <- forkOn (i `mod` cores) (force x >>= putMVar box)
        pure box
  boxes <- mapM start (zip [0 ..] xs)
  mapM readMVar boxes

-- | A list with every element evaluated, for a list made lazily that must be
-- finished before it is passed on.
deep :: [a] -> IO [a]
deep = mapM evaluate
-- Floating-point input preserves overs even with normalization disabled, so
-- loudness measurement does not silently measure a clipped PCM export.
-- Bar windows select mix and part tables. Headline values and stems stay full-length.
analyzeFile :: AnalyzeOpts -> FilePath -> IO ()
analyzeFile opts input = do
  doc <- readDocument input
  let perf = performance doc
      music = score doc
      mix = S.mix perf
      beatsPerBar = meter (sheetView doc)
      -- Bar A starts at beat (A - 1) x meter; a window ends where its last bar does.
      beatOf bar = fromIntegral (bar * beatsPerBar) :: Rational
      atBeat = S.beatSeconds perf music
      rate = fromIntegral (A.mixRate mix) :: Double
      toSamples (a, b) = (floor (atBeat (beatOf (a - 1)) * rate), ceiling (atBeat (beatOf b) * rate))
      -- One window as asked for, successive groups of N bars, or the whole piece.
      barsOf lastBar = case (optBars opts, optSections opts) of
        (Just (a, b), _) -> [(a, min b lastBar)]
        (Nothing, Just (BarsPerWindow n)) -> [(a, min (a + n - 1) lastBar) | k <- [0 .. max 0 (lastBar - 1) `div` n], let a = 1 + k * n]
        -- Unasked for, the whole render, its ring included.
        _ -> []
  let spans = sectionSpans (sheetView doc)
      named = optSections opts == Just NamedSections
  when (named && null spans) (die "--sections form needs a named form")
  cfg <- Voice.defaultVoiceRunnerConfig
  timeline <- Voice.synthesizeTimeline cfg perf music >>= orDie
  (total, _) <- orDie (S.flatten music)
  let lastBar = ceiling (total / fromIntegral beatsPerBar) :: Int
      asked = isJust (optBars opts) || isJust (optSections opts)
      windows | named = [(floor (atBeat a * rate), ceiling (atBeat b * rate)) | (_,a,b) <- spans]
              | otherwise = case map toSamples (barsOf lastBar) of [] -> [(0, maxBound)]; ws -> ws
  putStr (concat [printf "Window %d: bars %d-%d (%d beats a bar), beats %d-%d, %.3f-%.3f s\n" (i :: Int) a b beatsPerBar
                    ((a - 1) * beatsPerBar) (b * beatsPerBar) (atBeat (beatOf (a - 1))) (atBeat (beatOf b))
                 | asked, (i, (a, b)) <- zip [1 :: Int ..] (barsOf lastBar)])
  when named $ forM_ (zip [1 :: Int ..] spans) $ \(i,(name,a,b)) ->
    printf "Window %d: %s, %.3f-%.3f s\n" i name (atBeat a) (atBeat b)
  rendered <- orDie (A.renderTimelinePremaster mix timeline)
  stems <- orDie (A.partStems mix timeline)
  -- The parts are measured on their own threads, one to a core, so a stem is
  -- rendered on each at once; the list hands them out and never holds two.
  parts <- onCores deep (Analysis.stemLevels windows mix timeline rendered stems)
  let (stats, l, r) = Analysis.assemble windows mix timeline rendered stems parts
  putStr (Analysis.report stats)
  ffmpeg <- findExecutable "ffmpeg"
  case ffmpeg of
    _ | V.null l -> putStrLn "Integrated loudness/true peak undefined: empty render."
    Nothing -> putStrLn "Integrated loudness/true peak unavailable: install ffmpeg."
    Just program -> withSystemTempDirectory "neomusic-analysis" $ \dir -> do
      let raw = dir </> "master.f64"
      withBinaryFile raw WriteMode $ \handle ->
        forM_ [0, 4096 .. V.length l - 1] $ \offset ->
          hPutBuilder handle (mconcat [doubleLE (l V.! i) <> doubleLE (r V.! i)
            | i <- [offset .. min (V.length l - 1) (offset + 4095)]])
      (status, _, err) <- readProcessWithExitCode program
        ["-nostdin", "-hide_banner", "-nostats", "-f", "f64le", "-ar", show (A.mixRate mix),
         "-ac", "2", "-i", raw, "-af", "ebur128=peak=true", "-f", "null", "-"] ""
      case status of
        ExitSuccess -> case dropWhile (not . isInfixOf "Summary:") (lines err) of
          [] -> die "ffmpeg succeeded but returned no EBU R128 summary"
          summary -> putStrLn (unlines ("FFmpeg EBU R128 (mastered float audio):" : takeWhile (\line -> not ("[" `isPrefixOf` line || "size=" `isPrefixOf` line)) (drop 1 summary)))
        _ -> die ("ffmpeg loudness analysis failed:\n" ++ err)
  case optStems opts of
    Nothing -> pure ()
    Just dir -> do
      createDirectoryIfMissing True dir
      cores <- max 1 <$> getNumCapabilities
      -- The next few stems are started on other cores while this one is
      -- written; no more than those are in memory at once.
      let start (i, (_, sl, sr)) = do
            _ <- forkOn (i `mod` cores) (evaluate (V.length sl + V.length sr) >> pure ())
            pure ()
          write _ [] = pure (0 :: Int)
          write i all'@((name, sl, sr) : more) = do
            mapM_ start (take 4 (zip [i + 1 ..] (drop 1 all')))
            A.pcmWavWith A.NoDither 24 (dir </> (if null name then "unnamed" else name) <.> "wav") (A.mixRate mix) [sl, sr]
            written <- write (i + 1) more
            pure (written + 1)
      count <- write (0 :: Int) stems
      putStrLn ("Stems: " ++ show count ++ " files in " ++ dir ++ ", 24-bit and before the master stage: added together they are the mix before it.")

-- | The CLI checked the spelling; anything else is chords.
legendKind :: String -> Legend
legendKind k = case k of
  "guitar" -> LegendGuitar
  "piano" -> LegendPiano
  _ -> LegendChords
