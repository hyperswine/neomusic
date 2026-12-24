-- | Where the singer is installed, and how a score's voice folder is found.
-- Internal: "NeoMusic.Language" looks voices up and "NeoMusic.Voice" runs the
-- singer, and both must agree on the folder @neomusic singer fetch@ fills.
module NeoMusic.VoiceFolder (singerHome, findVoiceFolder, voiceHint) where

import Control.Monad (filterM)
import System.Directory (XdgDirectory (XdgData), doesDirectoryExist, doesFileExist, getXdgDirectory)
import System.Environment (lookupEnv)
import System.FilePath (dropTrailingPathSeparator, isAbsolute, takeFileName, (</>))

-- | The singer's folder: @NEOMUSIC_SINGER_HOME@, else @soulx-singer@ in the XDG data directory.
singerHome :: IO FilePath
singerHome = do
  env <- lookupEnv "NEOMUSIC_SINGER_HOME"
  case env of
    Just p | not (null p) -> pure p
    _ -> getXdgDirectory XdgData "soulx-singer"

-- | The folder a score means by @sung "path"@: next to the score, then under each
-- sample directory, then in the singer's folder, where fetch puts the demo voice.
--
-- A folder with both files wins over an earlier one without: the example's own
-- @voices/english-demo@ ships with a score but no recording, and must not hide the
-- complete voice. If none is complete, the first is returned, to say what it lacks.
findVoiceFolder :: FilePath -> [FilePath] -> FilePath -> IO (Maybe FilePath)
findVoiceFolder here dirs path = do
  home <- singerHome
  let places = if isAbsolute path then [path] else map (</> path) (here : dirs ++ [home])
  found <- filterM doesDirectoryExist places
  whole <- filterM (\d -> (&&) <$> doesFileExist (d </> "voice.wav") <*> doesFileExist (d </> "voice.neomusic")) found
  pure (case whole ++ found of (d : _) -> Just d; [] -> Nothing)

-- | What to add when a voice folder is missing or has no recording: 'fetch' makes
-- the demo voice, and can't help with any other.
voiceHint :: FilePath -> String
voiceHint path
  | takeFileName (dropTrailingPathSeparator path) == "english-demo" =
      "\nTo install the singer and this voice, run: neomusic singer fetch"
  | otherwise = ""
