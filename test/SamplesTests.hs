{-# LANGUAGE OverloadedStrings #-}
-- | The sample directory: where it is, and what clean will and won't remove.
module SamplesTests (samplesGroup) where

import Data.Either (isLeft)
import Hedgehog
import NeoMusic.Cli
import NeoMusic.Samples
import System.Directory (createDirectoryIfMissing, doesDirectoryExist, doesFileExist)
import System.FilePath ((</>), searchPathSeparator)
import System.IO.Temp (withSystemTempDirectory)

samplesGroup :: Group
samplesGroup = Group "neomusic samples"
  [ ("NEOMUSIC_SAMPLES overrides the default; its first entry is the target", unit $ do
      resolveTarget Nothing "/d" === "/d"
      resolveTarget (Just "") "/d" === "/d"
      resolveTarget (Just "/a") "/d" === "/a"
      resolveTarget (Just ("/a" ++ [searchPathSeparator] ++ "/b")) "/d" === "/a"
      resolveTarget (Just ([searchPathSeparator] ++ "/b")) "/d" === "/b")
  , ("the search path drops empty entries", unit $
      splitSearchPath ("/a" ++ [searchPathSeparator, searchPathSeparator] ++ "/b" ++ [searchPathSeparator]) === ["/a", "/b"])
  , ("the fetcher is looked for in the Homebrew keg, beside the binary, then in a checkout", unit $ do
      fetcherCandidates "/opt/keg/bin" "/w" False
        === ["/opt/keg" </> "share" </> "neomusic" </> "scripts" </> "fetch-samples.py", "/opt/keg/bin" </> "scripts" </> "fetch-samples.py"]
      length (fetcherCandidates "/opt/keg/bin" "/w" True) === 3)
  , ("samples commands parse", unit $ do
      parseArgs ["samples", "path"] === Right (Run (Samples SamplesPath))
      parseArgs ["samples", "fetch"] === Right (Run (Samples (SamplesFetch defaultFetchOpts)))
      parseArgs ["samples", "fetch", "--only=vsco,rooms", "--offline", "--archive-dir", "/cache"]
        === Right (Run (Samples (SamplesFetch FetchOpts {fetchOnly = ["vsco", "rooms"], fetchArchiveDir = Just "/cache", fetchOffline = True})))
      parseArgs ["samples", "clean", "--yes"] === Right (Run (Samples (SamplesClean True)))
      parseArgs ["samples", "clean", "-y"] === Right (Run (Samples (SamplesClean True)))
      parseArgs ["samples", "clean"] === Right (Run (Samples (SamplesClean False)))
      parseArgs ["samples", "fetch", "--help"] === Right (Help (Just "samples"))
      mapM_ (assert . isLeft . parseArgs)
        [ ["samples"], ["samples", "list"], ["samples", "fetch", "--only", "piano"], ["samples", "fetch", "--only", ""]
        , ["samples", "path", "extra"], ["samples", "clean", "--force"], ["samples", "fetch", "--only", "vsco", "--only", "bass"] ])
  , ("clean removes a directory fetch made, with everything in it", unit $ do
      gone <- evalIO $ withSystemTempDirectory "neomusic-samples-test" $ \tmp -> do
        let dir = tmp </> "samples"
        createDirectoryIfMissing True (dir </> "downloads")
        writeFile (dir </> markerName) "x"
        writeFile (dir </> "downloads" </> "a.tar.gz") (replicate 1000 'a')
        result <- cleanDir dir
        exists <- doesDirectoryExist dir
        pure (result, exists)
      gone === (Removed 1001, False))
  , ("clean leaves a non-empty directory without the marker alone", unit $ do
      kept <- evalIO $ withSystemTempDirectory "neomusic-samples-test" $ \tmp -> do
        writeFile (tmp </> "precious.wav") "RIFF"
        result <- cleanDir tmp
        still <- doesFileExist (tmp </> "precious.wav")
        pure (result, still)
      kept === (NotOurs, True))
  , ("clean of a missing directory does nothing", unit $ do
      result <- evalIO $ withSystemTempDirectory "neomusic-samples-test" $ \tmp -> cleanDir (tmp </> "absent")
      result === NothingThere)
  ]
  where unit = withTests 1 . property
