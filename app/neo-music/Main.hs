module Main (main) where

import qualified Data.ByteString.Lazy as BL
import qualified NeoMusic.Audio as A
import qualified NeoMusic.Analysis as Analysis
import qualified Data.Vector.Unboxed as V
import Data.ByteString.Builder (doubleLE, hPutBuilder)
import System.IO (IOMode(WriteMode), withBinaryFile)
import Control.Monad (forM_)
import NeoMusic.Language
import NeoMusic.Midi (midi)
import NeoMusic.Numeric (NumericView (..), numericHtml, numericPage, plain)
import NeoMusic.Sheet (engrave)
import qualified NeoMusic.Score as S
import System.Environment (getArgs, lookupEnv)
import System.Directory (findExecutable)
import System.FilePath (dropExtension, searchPathSeparator, takeExtension, (</>))
import System.Info (os)
import System.IO.Temp (withSystemTempDirectory)
import Data.List (intercalate, isInfixOf, isPrefixOf)
import Data.Maybe (isJust)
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
    Analyze input -> analyzeFile input
    Check input -> do
      doc <- readDocument input
      timeline <- orDie (S.render (performance doc) (score doc))
      putStrLn (show (length (A.notes timeline))++" notes, "++show (A.seconds timeline)++" seconds")

renderTo :: AudioOpts -> FilePath -> FilePath -> IO ()
renderTo opts input output = do
  doc <- readDocument input
  let dither = if optDither opts then A.defaultDither else A.NoDither
      perf = performance doc
      base = S.mix perf
      mixed = base { A.mixRate = maybe (A.mixRate base) id (optRate opts)
                   , A.mixBits = maybe (A.mixBits base) id (optBits opts) }
  S.writeAudioEncoded dither (maybe 2 id (optMp3Quality opts)) output perf {S.mix = mixed} (score doc)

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
  dirs <- maybe [] (splitOn searchPathSeparator) <$> lookupEnv "NEOMUSIC_SAMPLES"
  loadDocument dirs path >>= orDie
  where
    splitOn c xs = case break (== c) xs of
      (a, []) -> [a | not (null a)]
      (a, _ : rest) -> [a | not (null a)] ++ splitOn c rest
orDie :: Either String a -> IO a
orDie = either die pure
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
analyzeFile :: FilePath -> IO ()
analyzeFile input = do
  doc <- readDocument input
  timeline <- orDie (S.render (performance doc) (score doc))
  let mix = S.mix (performance doc)
  (stats, l, r) <- orDie (Analysis.analyze mix timeline)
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
