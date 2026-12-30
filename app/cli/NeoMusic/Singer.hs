-- | The @neomusic singer@ commands: install, show and remove the singer that
-- @sung@ voices use. They follow "NeoMusic.Samples" in words, options and rules.
--
-- Singing needs a 2.8 GB model and PyTorch, so it is a separate, optional
-- download, and separate from @samples@: a score with recorded instruments
-- rarely needs a singer, and the reverse (docs/2026-12-23-SINGER-SETUP.md).
module NeoMusic.Singer
  ( SingerCommand (..), SingerFetchOpts (..), defaultSingerFetchOpts, singerMarker, runSinger ) where

import NeoMusic.Samples (cleanFolder, findScript)
import Data.List (intercalate)
import NeoMusic.Voice (defaultSoulXDir)
import System.Directory (findExecutable)
import System.Exit (ExitCode (..), die, exitWith)
import System.Process (rawSystem)

data SingerCommand
  = SingerPath                    -- ^ print the singer's folder
  | SingerFetch SingerFetchOpts
  | SingerClean Bool              -- ^ remove that folder; 'True' is @--yes@ (don't ask)
  deriving (Eq, Show)

data SingerFetchOpts = SingerFetchOpts
  { singerArchiveDir :: Maybe FilePath  -- ^ @--archive-dir@: keep downloads here instead of DIR/downloads
  , singerOffline :: Bool }             -- ^ @--offline@: use only files already downloaded
  deriving (Eq, Show)

defaultSingerFetchOpts :: SingerFetchOpts
defaultSingerFetchOpts = SingerFetchOpts { singerArchiveDir = Nothing, singerOffline = False }

-- | The file that marks a folder as made by fetch (MARKER in scripts/fetch-singer.py).
singerMarker :: FilePath
singerMarker = ".neomusic-singer"

runSinger :: SingerCommand -> IO ()
runSinger command = case command of
  SingerPath -> defaultSoulXDir >>= putStrLn
  SingerFetch opts -> fetch opts
  SingerClean yes -> do
    home <- defaultSoulXDir
    _ <- cleanFolder "singer" singerMarker home yes
    pure ()

-- | Everything happens in scripts/fetch-singer.py, for the reasons 'NeoMusic.Samples'
-- gives: downloads, archives and checksums need no Haskell dependencies that way. It
-- also decides whether the folder may be used, so it is as safe when run by hand.
fetch :: SingerFetchOpts -> IO ()
fetch opts = do
  home <- defaultSoulXDir
  script <- findScript "fetch-singer.py" >>= either (\places -> die ("singer fetch: scripts/fetch-singer.py was not found. "
    ++ "An install from Hackage leaves it out: use Homebrew, a release archive or a neomusic checkout. Looked for " ++ intercalate ", " places)) pure
  python <- findExecutable "python3" >>= maybe (die "singer fetch needs python3 on PATH (3.9 or later)") pure
  status <- rawSystem python ([script, "--home", home] ++ maybe [] (\d -> ["--archive-dir", d]) (singerArchiveDir opts)
    ++ ["--offline" | singerOffline opts])
  case status of
    ExitSuccess -> pure ()
    ExitFailure _ -> exitWith (ExitFailure 1)  -- the script has said why
