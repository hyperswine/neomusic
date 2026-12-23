{-# LANGUAGE OverloadedStrings #-}
-- | The singer commands' arguments. What fetch and clean do is tested by
-- scripts/test_fetch_singer.py and scripts/test-singer-cli.sh.
module SingerTests (singerGroup) where

import Data.Either (isLeft)
import Hedgehog
import NeoMusic.Cli

singerGroup :: Group
singerGroup = Group "neomusic singer"
  [ ("singer commands parse", withTests 1 . property $ do
      parseArgs ["singer", "path"] === Right (Run (Singer SingerPath))
      parseArgs ["singer", "fetch"] === Right (Run (Singer (SingerFetch defaultSingerFetchOpts)))
      parseArgs ["singer", "fetch", "--offline", "--archive-dir=/cache"]
        === Right (Run (Singer (SingerFetch SingerFetchOpts {singerArchiveDir = Just "/cache", singerOffline = True})))
      parseArgs ["singer", "clean"] === Right (Run (Singer (SingerClean False)))
      parseArgs ["singer", "clean", "--yes"] === Right (Run (Singer (SingerClean True)))
      parseArgs ["singer", "clean", "-y"] === Right (Run (Singer (SingerClean True)))
      parseArgs ["singer", "fetch", "--help"] === Right (Help (Just "singer"))
      mapM_ (assert . isLeft . parseArgs)
        [ ["singer"], ["singer", "list"], ["singer", "fetch", "--only", "vsco"], ["singer", "fetch", "extra"]
        , ["singer", "path", "extra"], ["singer", "clean", "--force"], ["singer", "fetch", "--archive-dir"] ])
  ]
