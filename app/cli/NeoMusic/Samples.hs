-- | Where the recorded sample libraries live, and the @neomusic samples@
-- commands that fill, show and remove that directory.
--
-- The libraries are about 5 GB, so they are never part of the install: Homebrew
-- (or an archive) ships the binary, and @neomusic samples fetch@ downloads the
-- libraries into one known directory, which @neomusic samples clean@ removes.
module NeoMusic.Samples
  ( SamplesCommand (..), FetchOpts (..), defaultFetchOpts, libraries
  , defaultSamplesDir, samplesSearchPath, samplesTarget, resolveTarget, splitSearchPath
  , markerName, CleanResult (..), cleanDir, fetcherCandidates, runSamples
  , cleanMarkedDir, cleanFolder, findScript  -- shared with "NeoMusic.Singer"
  ) where

import Control.Exception (IOException, try)
import Control.Monad (filterM, forM, unless, when)
import Data.Char (toLower)
import System.Directory
  ( XdgDirectory (XdgData), canonicalizePath, createDirectoryIfMissing, doesDirectoryExist, doesFileExist
  , findExecutable, getFileSize, getXdgDirectory, listDirectory, pathIsSymbolicLink, removeDirectory
  , removeDirectoryRecursive )
import System.Environment (getExecutablePath, lookupEnv)
import System.Exit (ExitCode (..), die)
import System.FilePath (searchPathSeparator, takeDirectory, (</>))
import System.IO (hFlush, hIsTerminalDevice, stdin, stdout)
import System.Process (rawSystem)
import Text.Printf (printf)

data SamplesCommand
  = SamplesPath                 -- ^ print the directory @fetch@ fills
  | SamplesFetch FetchOpts
  | SamplesClean Bool           -- ^ remove that directory; 'True' is @--yes@ (don't ask)
  deriving (Eq, Show)

data FetchOpts = FetchOpts
  { fetchOnly :: [String]              -- ^ @--only a,b@: these libraries; empty means all
  , fetchArchiveDir :: Maybe FilePath  -- ^ @--archive-dir@: keep downloads here instead of DIR/downloads
  , fetchOffline :: Bool }             -- ^ @--offline@: verify and unpack existing archives, download nothing
  deriving (Eq, Show)

defaultFetchOpts :: FetchOpts
defaultFetchOpts = FetchOpts { fetchOnly = [], fetchArchiveDir = Nothing, fetchOffline = False }

-- | The libraries @--only@ accepts, as scripts/fetch-samples.py names them.
libraries :: [String]
libraries = ["vsco", "rooms", "acoustic", "rock", "bass"]

-- | The default sample directory: @$XDG_DATA_HOME/neomusic/samples@, else
-- @~/.local/share/neomusic/samples@.
--
-- macOS uses the same XDG path rather than @~/Library/Application Support@.
-- neomusic is a command-line tool installed by Homebrew, and one path on every
-- platform means one line in the docs, the formula caveats and scripts
-- (@export NEOMUSIC_SAMPLES=...@ works unquoted, with no space in it). It also
-- honours @XDG_DATA_HOME@ for people who already relocate their data that way.
defaultSamplesDir :: IO FilePath
defaultSamplesDir = getXdgDirectory XdgData ("neomusic" </> "samples")

-- | @NEOMUSIC_SAMPLES@ split on the platform's search-path separator, empty
-- entries dropped.
splitSearchPath :: String -> [FilePath]
splitSearchPath xs = case break (== searchPathSeparator) xs of
  (a, []) -> [a | not (null a)]
  (a, _ : rest) -> [a | not (null a)] ++ splitSearchPath rest

-- | The directories searched for recordings: every entry of @NEOMUSIC_SAMPLES@
-- when it is set, otherwise the default directory (whether or not it exists),
-- so fetched samples work with no environment variable at all.
samplesSearchPath :: IO [FilePath]
samplesSearchPath = do
  env <- lookupEnv "NEOMUSIC_SAMPLES"
  case splitSearchPath (maybe "" id env) of
    [] -> pure <$> defaultSamplesDir
    dirs -> pure dirs

-- | The one directory @fetch@ fills and @clean@ removes, given
-- @NEOMUSIC_SAMPLES@ and the default: the first entry of the variable, else
-- the default.
resolveTarget :: Maybe String -> FilePath -> FilePath
resolveTarget env def = case splitSearchPath (maybe "" id env) of
  (first : _) -> first
  [] -> def

samplesTarget :: IO FilePath
samplesTarget = resolveTarget <$> lookupEnv "NEOMUSIC_SAMPLES" <*> defaultSamplesDir

-- | A file @fetch@ writes into the directory it fills. @clean@ refuses to delete
-- a non-empty directory without it, so pointing NEOMUSIC_SAMPLES at a folder of
-- your own (or at your home directory by mistake) can never make @clean@ wipe it.
markerName :: FilePath
markerName = ".neomusic-samples"

data CleanResult
  = NothingThere
  | Removed Integer      -- ^ bytes freed
  | NotOurs              -- ^ non-empty and without the marker: left alone
  deriving (Eq, Show)

-- | Remove a sample directory @fetch@ made (or an empty one). Symbolic links
-- inside are removed, never followed.
cleanDir :: FilePath -> IO CleanResult
cleanDir = cleanMarkedDir markerName

-- | 'cleanDir' for a directory marked with another file name.
cleanMarkedDir :: FilePath -> FilePath -> IO CleanResult
cleanMarkedDir marker dir = do
  exists <- doesDirectoryExist dir
  if not exists then pure NothingThere else do
    marked <- doesFileExist (dir </> marker)
    entries <- listDirectory dir
    if not marked && not (null entries) then pure NotOurs else do
      size <- treeSize dir
      removeDirectoryRecursive dir
      pure (Removed size)

-- | Total size of the regular files under a directory, not following links.
treeSize :: FilePath -> IO Integer
treeSize dir = do
  entries <- listDirectory dir
  sizes <- forM entries $ \name -> do
    let path = dir </> name
    link <- pathIsSymbolicLink path
    isDir <- doesDirectoryExist path
    if link then pure 0 else if isDir then treeSize path else getFileSize path
  pure (sum sizes)

-- | Where scripts/fetch-samples.py may be, for an executable in @exeDir@ and
-- a working directory @cwd@ that is a neomusic checkout (or not): the Homebrew
-- layout (@bin/../share/neomusic@), an unpacked release archive (the script
-- beside the binary), and a source checkout.
fetcherCandidates :: FilePath -> FilePath -> Bool -> [FilePath]
fetcherCandidates = scriptCandidates "fetch-samples.py"

scriptCandidates :: FilePath -> FilePath -> FilePath -> Bool -> [FilePath]
scriptCandidates name exeDir cwd inCheckout =
  [ takeDirectory exeDir </> "share" </> "neomusic" </> script
  , exeDir </> script ] ++ [cwd </> script | inCheckout]
  where script = "scripts" </> name

-- | A script neomusic ships, by its name in scripts/.
findScript :: FilePath -> IO (Maybe FilePath)
findScript name = do
  -- canonicalizePath resolves Homebrew's bin/ symlink to the Cellar, where
  -- share/neomusic sits beside bin/ in the same keg.
  exeDir <- takeDirectory <$> (getExecutablePath >>= canonicalizePath)
  inCheckout <- doesFileExist "neomusic.cabal"
  found <- filterM doesFileExist (scriptCandidates name exeDir "." inCheckout)
  pure (case found of (f : _) -> Just f; [] -> Nothing)

-- | Run a samples command. Failures exit 1 through 'die'.
runSamples :: SamplesCommand -> IO ()
runSamples command = case command of
  SamplesPath -> samplesTarget >>= putStrLn
  SamplesFetch opts -> fetch opts
  SamplesClean yes -> clean yes

-- | The download and verification stay in Python (scripts/fetch-samples.py and
-- each library's prepare.py) rather than being ported: they unpack tar.gz, zip
-- and 7z archives, decode FLAC through ffmpeg, rebuild a room impulse whose
-- bytes are pinned by SHA-256 in samples.lock.json, and write SFZ maps. A
-- Haskell port would add HTTP/TLS, archive and hashing dependencies to every
-- install, and any float-order difference in the room rebuild would fail the
-- pinned checksums. Only fetching needs Python 3; nothing else in neomusic does.
fetch :: FetchOpts -> IO ()
fetch opts = do
  target <- samplesTarget
  script <- findScript "fetch-samples.py" >>= maybe (die ("samples fetch: scripts/fetch-samples.py was not found beside the neomusic "
    ++ "binary (share/neomusic/scripts in a Homebrew install). Reinstall neomusic, or run it from a neomusic checkout.")) pure
  python <- findExecutable "python3" >>= maybe (die ("samples fetch needs python3 on PATH (the downloads are checked and "
    ++ "unpacked by " ++ script ++ "); the acoustic and rock libraries also need ffmpeg, and rock needs bsdtar or 7z.")) pure
  createDirectoryIfMissing True target
  entries <- listDirectory target
  let marker = target </> markerName
  if null entries
    then writeFile marker "Created by 'neomusic samples fetch'. 'neomusic samples clean' removes this directory.\n"
    else do
      marked <- doesFileExist marker
      unless marked $ die ("samples fetch: refusing non-empty directory " ++ target
        ++ " without " ++ markerName ++ "; choose a dedicated empty sample directory")
  let args = [script, "--samples", target] ++ ["--fetch" | not (fetchOffline opts)]
          ++ concat [["--only", lib] | lib <- fetchOnly opts]
          ++ maybe [] (\d -> ["--archive-dir", d]) (fetchArchiveDir opts)
  status <- rawSystem python args
  case status of
    ExitSuccess -> do
      env <- lookupEnv "NEOMUSIC_SAMPLES"
      putStrLn ("Samples are in " ++ target ++ case env of
        Nothing -> "; neomusic searches there by default, so NEOMUSIC_SAMPLES is not needed."
        Just _ -> " (the first NEOMUSIC_SAMPLES entry).")
    ExitFailure code -> die ("samples fetch: " ++ script ++ " failed (exit " ++ show code ++ "); rerunning resumes "
      ++ "from the archives already downloaded")

clean :: Bool -> IO ()
clean yes = do
  target <- samplesTarget
  removed <- cleanFolder "samples" markerName target yes
  -- Also remove the now-empty neomusic data directory the default lives in,
  -- so an uninstall followed by clean leaves nothing behind.
  def <- defaultSamplesDir
  when (removed && target == def) $ do
    let parent = takeDirectory def
    left <- try (listDirectory parent) :: IO (Either IOException [FilePath])
    case left of
      Right [] -> removeDirectory parent
      _ -> pure ()

-- | @neomusic NAME clean@: remove the directory @NAME fetch@ made, asking first
-- unless told not to. 'True' if it was removed.
cleanFolder :: String -> FilePath -> FilePath -> Bool -> IO Bool
cleanFolder name marker target yes = do
  exists <- doesDirectoryExist target
  marked <- doesFileExist (target </> marker)
  when (exists && marked && not yes) $ do
    tty <- hIsTerminalDevice stdin
    unless tty $ die (name ++ " clean: run with --yes to remove " ++ target ++ " without asking")
    size <- treeSize target
    printf "Remove %s and everything in it (%s)? [y/N] " target (human size)
    hFlush stdout
    answer <- getLine
    unless (map toLower answer `elem` ["y", "yes"]) $ die (name ++ " clean: nothing removed")
  result <- cleanMarkedDir marker target
  case result of
    NothingThere -> False <$ putStrLn ("No " ++ what ++ " directory at " ++ target ++ "; nothing to remove.")
    NotOurs -> die (name ++ " clean: " ++ target ++ " was not made by 'neomusic " ++ name ++ " fetch' (it has no "
      ++ marker ++ " file), so it is left alone; remove it yourself if you mean to.")
    Removed size -> True <$ putStrLn ("Removed " ++ target ++ " (" ++ human size ++ ").")
  where what = if name == "samples" then "sample" else name

human :: Integer -> String
human n
  | n >= 1024 ^ (3 :: Int) = printf "%.1f GB" (fromIntegral n / 1024 ^ (3 :: Int) :: Double)
  | n >= 1024 ^ (2 :: Int) = printf "%.1f MB" (fromIntegral n / 1024 ^ (2 :: Int) :: Double)
  | n >= 1024 = printf "%.1f KB" (fromIntegral n / 1024 :: Double)
  | otherwise = show n ++ " bytes"
