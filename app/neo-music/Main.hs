module Main (main) where

import qualified Data.ByteString.Lazy as BL
import qualified NeoMusic.Audio as A
import qualified NeoMusic.Analysis as Analysis
import qualified Data.Vector.Unboxed as V
import qualified Data.Vector.Unboxed as VU
import Control.Concurrent (forkOn, getNumCapabilities, newEmptyMVar, putMVar, readMVar)
import Control.Exception (evaluate)
import Data.ByteString.Builder (doubleLE, hPutBuilder)
import System.IO (IOMode(WriteMode), withBinaryFile)
import Control.Monad (forM_)
import NeoMusic.Language
import NeoMusic.Midi (midi)
import NeoMusic.Numeric (NumericView (..), numericHtml, numericPage, plain)
import NeoMusic.Sheet (engrave)
import qualified NeoMusic.Score as S
import System.Environment (getArgs, lookupEnv)
import System.Directory (createDirectoryIfMissing, findExecutable)
import System.FilePath (dropExtension, searchPathSeparator, takeExtension, (<.>), (</>))
import System.Info (os)
import System.IO.Temp (withSystemTempDirectory)
import Data.List (intercalate, isInfixOf, isPrefixOf)
import Data.Maybe (isJust)
import Text.Printf (printf)
import NeoMusic.Cli
import System.Process (callProcess, readProcessWithExitCode)
import System.Exit (die, ExitCode(..))

main :: IO ()
main = do
  args <- getArgs
  invocation <- either die pure (parseArgs args)
  case invocation of
    Audio _ input (Just output) opts -> renderTo opts input output
    Audio _ input Nothing opts -> playNow opts input
    Export command input output flags -> run command input output flags
    SheetStdout input flags -> readDocument input >>= \doc ->
      orDie (numericPage (plain {showMarks = not (null flags)}) (performance doc) (score doc)) >>= putStr
    Analyze input opts -> analyzeFile opts input
    -- Plain check reads no file but the score (not even NEOMUSIC_SAMPLES): loading
    -- recordings first would let a missing pack hide a score error.
    Check input -> readFile input >>= orDie . checkDocument >>= summarize
    CheckAssets input -> do
      dirs <- sampleDirs
      checkAssets dirs input >>= orDie >>= summarize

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
  if optLoop opts
    then do
      loop <- S.writeAudioLoop dither (maybe 2 id (optMp3Quality opts)) output perf {S.mix = mixed} music
      let (opening, closing) = A.loopEdgeDb loop
      printf "Loop: %.3f s, with %.3f s of ring added around to the start; first second %.1f dBFS, last second %.1f dBFS\n"
        (A.loopSeconds loop) (A.loopWrapped loop) opening closing
    else S.writeAudioEncoded dither (maybe 2 id (optMp3Quality opts)) output perf {S.mix = mixed} music

-- | Render to a temporary WAV and play it with the first available player.
playNow :: AudioOpts -> FilePath -> IO ()
playNow opts input = do
  found <- mapM (\(name, _) -> (,) name . isJust <$> findExecutable name) (playerCandidates os)
  let available name = maybe False id (lookup name found)
  case pickPlayer os available "" of
    Nothing -> die ("play: no audio player found on PATH (tried "
      ++ intercalate ", " (map fst (playerCandidates os))
      ++ "). Install one, or write a file with: neo-music render "++input++" -o out.wav")
    Just _ -> withSystemTempDirectory "neo-music" $ \dir -> do
      let wav = dir </> "play.wav"
      renderTo opts input wav
      case pickPlayer os available wav of
        Just (player, playerArgs) -> callProcess player playerArgs
        Nothing -> pure ()

-- | A document with the recordings it names, found next to it or under each
-- directory in NEOMUSIC_SAMPLES.
readDocument :: FilePath -> IO Document
readDocument path = do
  dirs <- sampleDirs
  loadDocument dirs path >>= orDie

-- | The directories in NEOMUSIC_SAMPLES, searched for recordings.
sampleDirs :: IO [FilePath]
sampleDirs = maybe [] (splitOn searchPathSeparator) <$> lookupEnv "NEOMUSIC_SAMPLES"
  where
    splitOn c xs = case break (== c) xs of
      (a, []) -> [a | not (null a)]
      (a, _ : rest) -> [a | not (null a)] ++ splitOn c rest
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
run :: String -> FilePath -> FilePath -> [String] -> IO ()
run command input output flags = do
  doc <- readDocument input
  let perf = performance doc
      music = score doc
      reading = plain {showMarks = "--marks" `elem` flags}
  case command of
    "midi" -> orDie (midi perf music) >>= BL.writeFile output
    "sheet" -> case takeExtension output of
      ".txt" -> orDie (numericPage reading perf music) >>= writeFile output
      ".html" -> orDie (numericHtml reading perf music) >>= writeFile output
      _ -> die "numeric sheet output must be .txt or .html; use staff for LilyPond/PDF"
    "hybrid" -> if takeExtension output == ".html"
      then orDie (numericHtml reading {flatBars = True} perf music) >>= writeFile output
      else die "hybrid preview output must be .html"
    "staff" -> do
      if takeExtension output /= ".ly" then die "staff output must have .ly extension" else pure ()
      let view = (sheetView doc) {numbers = "--no-numbers" `notElem` flags}
      text <- orDie (engrave perf view music)
      writeFile output text
      if "--pdf" `elem` flags then do
        executable <- findExecutable "lilypond"
        program <- maybe (die "LilyPond source was written; PDF requires lilypond on PATH") pure executable
        callProcess program ["--pdf","-o",dropExtension output,output]
      else pure ()
    _ -> die ("unknown command: "++command)

-- Floating-point input preserves overs even with normalization disabled, so
-- loudness measurement does not silently measure a clipped PCM export.
-- With --bars, everything is measured over those bars; with --stems, each
-- part is also written alone, before the master stage.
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
      -- One window as asked for, every run of N bars, or the whole piece.
      barsOf lastBar = case (optBars opts, optSections opts) of
        (Just (a, b), _) -> [(a, min b lastBar)]
        (Nothing, Just n) -> [(a, min (a + n - 1) lastBar) | k <- [0 .. max 0 (lastBar - 1) `div` n], let a = 1 + k * n]
        -- Unasked for, the whole render, its ring included.
        _ -> []
  timeline <- orDie (S.render perf music)
  (total, _) <- orDie (S.flatten music)
  let lastBar = ceiling (total / fromIntegral beatsPerBar) :: Int
      asked = isJust (optBars opts) || isJust (optSections opts)
      windows = case map toSamples (barsOf lastBar) of [] -> [(0, maxBound)]; ws -> ws
  putStr (concat [printf "Window %d: bars %d-%d (%d beats a bar), beats %d-%d, %.3f-%.3f s\n" (i :: Int) a b beatsPerBar
                    ((a - 1) * beatsPerBar) (b * beatsPerBar) (atBeat (beatOf (a - 1))) (atBeat (beatOf b))
                 | asked, (i, (a, b)) <- zip [1 :: Int ..] (barsOf lastBar)])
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
    Just program -> withSystemTempDirectory "neo-music-analysis" $ \dir -> do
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
            _ <- forkOn (i `mod` cores) (evaluate (VU.length sl + VU.length sr) >> pure ())
            pure ()
          write _ [] = pure (0 :: Int)
          write i all'@((name, sl, sr) : more) = do
            mapM_ start (take 4 (zip [i + 1 ..] (drop 1 all')))
            A.pcmWavWith A.NoDither 24 (dir </> (if null name then "unnamed" else name) <.> "wav") (A.mixRate mix) [sl, sr]
            written <- write (i + 1) more
            pure (written + 1)
      count <- write (0 :: Int) stems
      putStrLn ("Stems: " ++ show count ++ " files in " ++ dir ++ ", 24-bit and before the master stage: added together they are the mix before it.")
