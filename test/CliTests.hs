{-# LANGUAGE OverloadedStrings #-}
-- | Command-line parsing and player selection for neomusic.
module CliTests (cliGroup) where

import Data.Either (isLeft)
import Data.List (isInfixOf)
import Hedgehog
import NeoMusic.Cli
import NeoMusic.Audio (encoderArgs)

cliGroup :: Group
cliGroup = Group "neomusic command line"
  [ ("render writes the named file", unit $
      parseArgs ["render", "a.neomusic", "-o", "a.wav"] === Right (Run (Render "a.neomusic" "a.wav" defaultAudioOpts)))
  , ("render without -o is an error", unit $
      assert (isLeft (parseArgs ["render", "a.neomusic"])))
  , ("render rejects an unsupported extension at parse time", unit $
      assert (isLeft (parseArgs ["render", "a.neomusic", "-o", "a.aiff"])))
  , ("play never writes: -o is refused with directions to render", unit $ do
      let refused = parseArgs ["play", "a.neomusic", "-o", "a.mp3"]
      assert (isLeft refused)
      assert (either ("render" `isInfixOf`) (const False) refused))
  , ("play plays now", unit $
      parseArgs ["play", "a.neomusic"] === Right (Run (Play "a.neomusic" defaultAudioOpts)))
  , ("options go before or after the file", unit $ do
      parseArgs ["render", "--no-dither", "a.neomusic", "-o", "a.wav"]
        === Right (Run (Render "a.neomusic" "a.wav" defaultAudioOpts {optDither = False}))
      parseArgs ["render", "-o", "a.wav", "a.neomusic"] === Right (Run (Render "a.neomusic" "a.wav" defaultAudioOpts))
      parseArgs ["play", "a.neomusic", "--no-dither"] === Right (Run (Play "a.neomusic" defaultAudioOpts {optDither = False})))
  , ("--flag VALUE and --flag=VALUE mean the same; -o is --output", unit $ do
      let want = Right (Run (Render "a.neomusic" "a.mp3" defaultAudioOpts {optRate = Just 48000, optBits = Just 24, optMp3Quality = Just 0}))
      parseArgs ["render", "a.neomusic", "-o", "a.mp3", "--rate", "48000", "--bits", "24", "--mp3-quality", "0"] === want
      parseArgs ["render", "a.neomusic", "--output=a.mp3", "--rate=48000", "--bits=24", "--mp3-quality=0"] === want
      parseArgs ["render", "a.neomusic", "--output", "a.mp3", "--rate=48000", "--bits", "24", "--mp3-quality=0"] === want)
  , ("out-of-range, malformed, missing or repeated values are rejected", unit $
      mapM_ (\flags -> assert (isLeft (parseArgs (["render", "a.neomusic", "-o", "a.wav"] ++ flags))))
        [ ["--rate", "4000"], ["--rate", "200000"], ["--rate", "fast"], ["--rate"], ["--rate="]
        , ["--bits", "32"], ["--bits", "8"], ["--mp3-quality", "10"], ["--mp3-quality", "-1"]
        , ["--rate", "48000", "--rate", "44100"], ["--rate=48000", "--rate", "44100"], ["-o", "b.wav"], ["--output=b.wav"] ])
  , ("switches take no value", unit $
      assert (isLeft (parseArgs ["render", "a.neomusic", "-o", "a.wav", "--loop=yes"])))
  , ("defaults are unchanged", unit $ do
      defaultAudioOpts === AudioOpts True Nothing Nothing Nothing False
      defaultSheetOpts === SheetOpts False False
      defaultStaffOpts === StaffOpts False True False [])
  , ("--loop is a flag, once", unit $ do
      parseArgs ["render", "a.neomusic", "-o", "a.wav", "--loop"]
        === Right (Run (Render "a.neomusic" "a.wav" defaultAudioOpts {optLoop = True}))
      parseArgs ["render", "a.neomusic", "--loop", "-o", "a.flac", "--bits", "24"]
        === Right (Run (Render "a.neomusic" "a.flac" defaultAudioOpts {optLoop = True, optBits = Just 24}))
      assert (isLeft (parseArgs ["render", "a.neomusic", "-o", "a.wav", "--loop", "--loop"])))
  , ("encoder arguments per extension", unit $ do
      encoderArgs 2 ".mp3" === Just ["-codec:a", "libmp3lame", "-q:a", "2"]
      encoderArgs 0 ".mp3" === Just ["-codec:a", "libmp3lame", "-q:a", "0"]
      encoderArgs 2 ".flac" === Just []
      fmap (take 2) (encoderArgs 2 ".ogg") === Just ["-codec:a", "libvorbis"]
      fmap (take 2) (encoderArgs 2 ".opus") === Just ["-codec:a", "libopus"]
      fmap (take 2) (encoderArgs 2 ".m4a") === Just ["-codec:a", "aac"]
      encoderArgs 2 ".wav" === Nothing
      encoderArgs 2 ".aiff" === Nothing)
  , ("unknown options are rejected by name", unit $ do
      let refused = parseArgs ["render", "a.neomusic", "-o", "a.wav", "--dither"]
      assert (either ("--dither" `isInfixOf`) (const False) refused)
      assert (isLeft (parseArgs ["check", "a.neomusic", "--verbose"]))
      assert (isLeft (parseArgs ["analyze", "a.neomusic", "--loudness"])))
  , ("export midi, sheet and staff", unit $ do
      parseArgs ["export", "midi", "a.neomusic", "-o", "a.mid"] === Right (Run (ExportMidi "a.neomusic" "a.mid"))
      parseArgs ["export", "staff", "a.neomusic", "-o", "a.ly", "--pdf"]
        === Right (Run (ExportStaff "a.neomusic" "a.ly" defaultStaffOpts {optPdf = True}))
      parseArgs ["export", "staff", "--no-numbers", "a.neomusic", "--pdf", "--output=a.ly"]
        === Right (Run (ExportStaff "a.neomusic" "a.ly" StaffOpts {optPdf = True, optNumbers = False, optDynamics = False, optLegends = []}))
      parseArgs ["export", "staff", "a.neomusic", "-o", "a.ly", "--dynamics"]
        === Right (Run (ExportStaff "a.neomusic" "a.ly" defaultStaffOpts {optDynamics = True}))
      parseArgs ["export", "staff", "a.neomusic", "-o", "a.ly", "--legend", "gtr=guitar,keys=piano"]
        === Right (Run (ExportStaff "a.neomusic" "a.ly" defaultStaffOpts {optLegends = [("gtr", "guitar"), ("keys", "piano")]}))
      assert (isLeft (parseArgs ["export", "staff", "a.neomusic", "-o", "a.ly", "--legend", "gtr=banjo"]))
      assert (isLeft (parseArgs ["export", "staff", "a.neomusic", "-o", "a.ly", "--legend", "gtr"]))
      parseArgs ["export", "sheet", "a.neomusic", "--marks"] === Right (Run (ExportSheet "a.neomusic" Nothing defaultSheetOpts {optMarks = True}))
      parseArgs ["export", "sheet", "a.neomusic", "-o", "a.txt"] === Right (Run (ExportSheet "a.neomusic" (Just "a.txt") defaultSheetOpts))
      parseArgs ["export", "sheet", "--flat", "a.neomusic", "-o", "a.html"]
        === Right (Run (ExportSheet "a.neomusic" (Just "a.html") defaultSheetOpts {optFlat = True})))
  , ("export output names are checked", unit $
      mapM_ (\a -> assert (isLeft (parseArgs a)))
        [ ["export", "staff", "a.neomusic", "-o", "a.pdf"], ["export", "staff", "a.neomusic"]
        , ["export", "sheet", "a.neomusic", "-o", "a.ly"], ["export", "sheet", "a.neomusic", "--flat"]
        , ["export", "sheet", "a.neomusic", "--flat", "-o", "a.txt"], ["export", "midi", "a.neomusic"]
        , ["export", "pdf", "a.neomusic", "-o", "a.pdf"], ["export"] ])
  , ("0.x export commands point at their replacement", unit $
      mapM_ (\(old, new) -> assert (either (new `isInfixOf`) (const False) (parseArgs (old : ["a.neomusic", "-o", "a.x"]))))
        [ ("midi", "export midi"), ("sheet", "export sheet"), ("hybrid", "--flat"), ("staff", "export staff") ])
  , ("check takes --assets, and nothing else", unit $ do
      parseArgs ["check", "a.neomusic"] === Right (Run (Check "a.neomusic" False))
      parseArgs ["check", "a.neomusic", "--assets"] === Right (Run (Check "a.neomusic" True))
      parseArgs ["check", "--assets", "a.neomusic"] === Right (Run (Check "a.neomusic" True))
      mapM_ (\flags -> assert (isLeft (parseArgs (["check", "a.neomusic"] ++ flags))))
        [ ["--asset"], ["--assets", "--assets"], ["-o", "a.wav"], ["b.neomusic"] ])
  , ("a file whose name starts with a dash follows --", unit $
      parseArgs ["check", "--", "-odd.neomusic"] === Right (Run (Check "-odd.neomusic" False)))
  , ("analyze takes --bars A-B or --sections N, and --stems DIR, once each, in any order", unit $ do
      let bars = defaultAnalyzeOpts {optBars = Just (29, 36)}
      parseArgs ["analyze", "a.neomusic"] === Right (Run (Analyze "a.neomusic" defaultAnalyzeOpts))
      parseArgs ["analyze", "a.neomusic", "--bars", "29-36"] === Right (Run (Analyze "a.neomusic" bars))
      parseArgs ["analyze", "a.neomusic", "--bars=29-36"] === Right (Run (Analyze "a.neomusic" bars))
      parseArgs ["analyze", "--stems", "out/stems", "a.neomusic", "--bars", "1-8"]
        === Right (Run (Analyze "a.neomusic" bars {optBars = Just (1, 8), optStems = Just "out/stems"}))
      let sections = defaultAnalyzeOpts {optSections = Just (BarsPerWindow 8)}
      parseArgs ["analyze", "a.neomusic", "--sections", "8"] === Right (Run (Analyze "a.neomusic" sections))
      mapM_ (\flags -> assert (isLeft (parseArgs (["analyze", "a.neomusic"] ++ flags))))
        [ ["--bars", "0-8"], ["--bars", "9-8"], ["--bars", "8"], ["--bars", "a-b"], ["--bars"], ["--stems"]
        , ["--sections", "0"], ["--sections", "-2"], ["--sections", "eight"], ["--sections"]
        , ["--sections", "8", "--sections", "4"], ["--sections", "8", "--bars", "1-4"], ["--bars", "1-4", "--sections", "8"]
        , ["--bars", "1-4", "--bars", "5-8"], ["--stems", "a", "--stems", "b"], ["--loudness"] ])
  , ("--help and --version succeed, anywhere after a command", unit $ do
      parseArgs ["--help"] === Right (Help Nothing)
      parseArgs ["-h"] === Right (Help Nothing)
      parseArgs ["help"] === Right (Help Nothing)
      parseArgs ["--version"] === Right Version
      parseArgs ["-V"] === Right Version
      parseArgs ["render", "--help"] === Right (Help (Just "render"))
      parseArgs ["render", "a.neomusic", "-o", "a.wav", "-h"] === Right (Help (Just "render"))
      parseArgs ["export", "sheet", "--help"] === Right (Help (Just "export"))
      parseArgs ["help", "analyze"] === Right (Help (Just "analyze")))
  , ("every command has help, and the general help names every command", unit $
      mapM_ (\(name, _) -> do
        assert (maybe False (("neomusic " ++ name) `isInfixOf`) (commandHelp name))
        assert (("  " ++ name ++ " ") `isInfixOf` usage)) commands)
  , ("the version line names the program and the cabal version", unit $
      assert ("neomusic 1." `isInfixOf` versionText))
  , ("no arguments, unknown commands and unknown global options are usage errors", unit $ do
      parseArgs [] === Left usage
      assert (either ("unknown command" `isInfixOf`) (const False) (parseArgs ["bogus", "a.neomusic"]))
      assert (either ("unknown option" `isInfixOf`) (const False) (parseArgs ["--bogus"])))
  , ("macOS prefers afplay", unit $
      pickPlayer "darwin" (const True) "x.wav" === Just ("afplay", ["x.wav"]))
  , ("Linux uses ffplay, then aplay", unit $ do
      fmap fst (pickPlayer "linux" (const True) "x.wav") === Just "ffplay"
      pickPlayer "linux" (== "aplay") "x.wav" === Just ("aplay", ["-q", "x.wav"])
      pickPlayer "linux" (== "afplay") "x.wav" === Nothing)
  , ("no player available", unit $
      pickPlayer "darwin" (const False) "x.wav" === Nothing)
  ]
  where unit = withTests 1 . property
