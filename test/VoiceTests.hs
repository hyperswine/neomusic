{-# LANGUAGE OverloadedStrings #-}
module VoiceTests (voiceGroup) where

import Control.Exception (evaluate)
import Data.Either (isLeft, isRight)
import Data.List (isInfixOf)
import qualified Data.ByteString as BS
import qualified Data.Vector.Unboxed as VU
import Hedgehog
import qualified NeoMusic.Audio as A
import NeoMusic.Language
  ( Document (..), checkAssets, checkDocument, documentVoices, loadDocument, loadViewDocument
  , parseDocument, parseSounds )
import NeoMusic.Midi (midi)
import NeoMusic.Numeric (numericPage, plain)
import qualified NeoMusic.Score as S
import NeoMusic.Sheet (engrave)
import NeoMusic.Voice
import System.Directory (createDirectoryIfMissing, findExecutable)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)

writeTinyVoiceFolder :: FilePath -> IO ()
writeTinyVoiceFolder voiceDir = do
  createDirectoryIfMissing True voiceDir
  let samples = VU.generate 1600 (\i -> 0.2 * sin (2 * pi * 220 * fromIntegral i / 16000))
  A.pcmWav (voiceDir </> "voice.wav") 16000 [samples]
  writeFile (voiceDir </> "voice.neomusic") $ unlines
    [ "tempo 120"
    , "tuning 12 at C4"
    , "instrument v = sine"
    , "v: \"ooh_ ahh\" [0 2 4]"
    ]

voiceGroup :: Group
voiceGroup = Group "NeoMusic voice runner, sung primitive, and phrase cache"
  [ ("scorePhrases extracts performed seconds, MIDI pitches, holds, rests and hyphens", withTests 1 $ property $ do
      let src = unlines
            [ "tempo 120"
            , "meter 4"
            , "tuning 12 at C4"
            , "instrument singer = piano staff treble"
            , "singer: _:2 \"ooh_ morn-ing\" [7:2 9 _ 4:1/2 4:3/2]"
            ]
      doc <- evalEither (parseDocument src)
      phrases <- evalEither (scorePhrases (performance doc) (score doc))
      case phrases of
        [(partName, onsetSec, phrase)] -> do
          partName === "singer"
          assert (abs (onsetSec - 1.0) < 1e-9)
          vpControl phrase === ScoreControl
          vpLanguage phrase === "English"
          map (\n -> (vnKind n, vnWord n, vnHyphen n, vnMidi n)) (vpNotes phrase) ===
            [ (VoiceSyllable, "ooh", False, 67)
            , (VoiceHold, "", False, 69)
            , (VoiceRest, "", False, 0)
            , (VoiceSyllable, "morn", True, 64)
            , (VoiceSyllable, "ing", False, 64)
            ]
          let durs = map vnDuration (vpNotes phrase)
              expected = [1.0, 0.5, 0.5, 0.25, 0.75]
          assert (length durs == length expected && and (zipWith (\a b -> abs (a - b) < 1e-9) durs expected))
        other -> annotateShow other >> failure
      -- Tempo changes are reflected in performed seconds.
      slowDoc <- evalEither (parseDocument (unlines
        [ "tempo 120", "tuning 12 at C4", "instrument singer = piano"
        , "singer: speed 1/2 [\"ah\" [0:2]]" ]))
      slowPhrases <- evalEither (scorePhrases (performance slowDoc) (score slowDoc))
      case slowPhrases of
        [(_, _, p)] -> case vpNotes p of
          [note] -> assert (abs (vnDuration note - 2.0) < 1e-9)
          _ -> failure
        _ -> failure
      -- Chords inside a sung phrase are rejected as non-monophonic.
      chordDoc <- evalEither (parseDocument (unlines
        [ "tempo 120", "tuning 12 at C4", "instrument singer = piano"
        , "singer: \"ah\" [(0 4 7)]" ]))
      assert (isLeft (scorePhrases (performance chordDoc) (score chordDoc))))

  , ("runnerCandidates checks Homebrew share, beside binary, and checkout", withTests 1 $ property $ do
      runnerCandidates "/opt/homebrew/Cellar/neomusic/1.0/bin" "/tmp" False ===
        [ "/opt/homebrew/Cellar/neomusic/1.0/share/neomusic/scripts/voice-runner.py"
        , "/opt/homebrew/Cellar/neomusic/1.0/bin/scripts/voice-runner.py" ]
      runnerCandidates "/usr/local/bin" "/repo" True ===
        [ "/usr/local/share/neomusic/scripts/voice-runner.py"
        , "/usr/local/bin/scripts/voice-runner.py"
        , "/repo/scripts/voice-runner.py" ])

  , ("encodeVoiceRequest and runVoiceRunner round-trip with mock backend and phrase cache", withTests 1 $ property $ do
      let prompt = VoicePhrase "prompt" "English" ScoreControl
            [VoiceNote VoiceSyllable "ahh" False 64 0.5] [] Nothing
          p0 = VoicePhrase "singer-0" "English" ScoreControl
            [ VoiceNote VoiceSyllable "ooh" False 67 0.5
            , VoiceNote VoiceHold "" False 69 0.25 ] [] Nothing
          p1 = VoicePhrase "singer-1" "English" ScoreControl
            [ VoiceNote VoiceSyllable "morn" True 64 0.25
            , VoiceNote VoiceSyllable "ing" False 62 0.5 ] [] Nothing
      python <- evalIO (findExecutable "python3")
      py <- case python of
        Just p -> pure p
        Nothing -> annotate "python3 not found on PATH" >> failure
      (r1, r2, r3, sameBytes, reqJson) <- evalIO $ withSystemTempDirectory "neomusic-voice" $ \dir -> do
        let wavPath = dir </> "voice.wav"
            cacheDir = dir </> "cache"
        BS.writeFile wavPath (BS.pack (replicate 128 0))
        let req = VoiceRequest 1 "soulx-singer" "cpu" (VoiceRef wavPath prompt) [p0, p1]
            cfg = VoiceRunnerConfig
              { vrcScript = Just "scripts/voice-runner.py"
              , vrcPython = Just py
              , vrcSoulXDir = dir
              , vrcCacheDir = cacheDir
              , vrcBackend = MockBackend
              , vrcDevice = "cpu"
              }
        res1 <- runVoiceRunner cfg req
        res2 <- runVoiceRunner cfg req
        let p1Edited = p1 { vpNotes = [VoiceNote VoiceSyllable "morn" True 65 0.25, VoiceNote VoiceSyllable "ing" False 62 0.5] }
        res3 <- runVoiceRunner cfg req { reqPhrases = [p0, p1Edited] }
        eq <- case (res1, res2) of
          (Right a, Right b) -> case (resPhrases a, resPhrases b) of
            (x : _, y : _) -> (==) <$> BS.readFile (prWav x) <*> BS.readFile (prWav y)
            _ -> pure False
          _ -> pure False
        pure (res1, res2, res3, eq, encodeVoiceRequest req)
      assert ("\"soulx-singer\"" `isInfixOf` reqJson && "\"morn\"" `isInfixOf` reqJson)
      res1 <- evalEither r1
      res2 <- evalEither r2
      res3 <- evalEither r3
      map prCached (resPhrases res1) === [False, False]
      map prCached (resPhrases res2) === [True, True]
      map prHash (resPhrases res1) === map prHash (resPhrases res2)
      map prSeed (resPhrases res1) === map prSeed (resPhrases res2)
      assert sameBytes
      map prCached (resPhrases res3) === [True, False])

  , ("sung primitive: syntax, reserved word, check vs check --assets, and reading views without runner", withTests 1 $ property $ do
      let song = unlines
            [ "tempo 120"
            , "meter 4"
            , "tuning 12 at C4"
            , "sound alto = gain 0.8 (lowpass (hz 4000) 0 (sung \"voices/alto\"))"
            , "instrument singer = alto staff treble send 0.2"
            , "singer: \"ooh_ morn-ing\" [7 9 4 2]"
            ]
      documentVoices song === Right ["voices/alto"]
      assert (isLeft (parseSounds "sound sung = sine"))
      assert (isLeft (parseDocument song))
      -- Asset-free check passes even when the voice folder does not exist.
      summary <- evalEither (checkDocument song)
      summary === (4, 2.0)
      -- check --assets catches missing voice folder, then passes once populated;
      -- reading/export views (MIDI, sheet, staff) work without invoking any singing runner.
      (missingRes, okAssets, loadedDoc, viewDoc) <- evalIO $ withSystemTempDirectory "neomusic-sung" $ \dir -> do
        let songPath = dir </> "song.neomusic"
        writeFile songPath song
        mRes <- checkAssets [] songPath
        viewRes <- loadViewDocument [] songPath
        writeTinyVoiceFolder (dir </> "voices" </> "alto")
        okRes <- checkAssets [] songPath
        docRes <- loadDocument [] songPath
        pure (mRes, okRes, docRes, viewRes)
      assert (either (isInfixOf "voices/alto") (const False) missingRes)
      okAssets === Right summary
      assert (isRight loadedDoc)
      doc <- evalEither viewDoc
      assert (hasSungPerformance (performance doc))
      assert (isRight (midi (performance doc) (score doc)))
      assert (isRight (numericPage plain (performance doc) (score doc)))
      assert (isRight (engrave (performance doc) (sheetView doc) (score doc)))
      -- Direct pure audio render rejects unresolved Sung voices cleanly.
      rawTl <- evalEither (S.render (performance doc) (score doc))
      assert (either (isInfixOf "sung voice") (const False) (A.renderTimelineMix (S.mix (performance doc)) rawTl)))

  , ("both check modes enforce sung lyrics, contiguous holds and monophony", withTests 1 $ property $ do
      let song line = unlines ["tempo 120", "tuning 12 at C4", "sound alto = sung \"voice\""
                              , "instrument s = alto", "s: " ++ line]
          invalid = [("[0]", "without lyrics"), ("\"ah\" [(0 4)]", "chord")
                    , ("\"ah_\" [0 _ 2]", "hold"), ("\"ah_\" [gate 1/2 [0] 2]", "hold")
                    , ("\"ah oh\" [gate 3/2 [0] 2]", "overlapping")]
      results <- evalIO $ withSystemTempDirectory "neomusic-check-voice" $ \dir -> do
        writeTinyVoiceFolder (dir </> "voice")
        let path = dir </> "test.neomusic"
        mapM (\(line, expected) -> do
          let raw = song line
          writeFile path raw
          assets <- checkAssets [] path
          pure (expected, checkDocument raw, assets)) invalid
      mapM_ (\(expected, plainResult, assetsResult) -> do
        annotateShow (expected, plainResult, assetsResult)
        assert (either (isInfixOf expected) (const False) plainResult)
        assetsResult === plainResult) results)

  , ("prompt F0 spans the reference and preserves rests between lyric groups", withTests 1 $ property $ do
      ref <- evalIO (withSystemTempDirectory "neomusic-prompt" $ \dir -> do
        writeTinyVoiceFolder dir
        writeFile (dir </> "voice.neomusic") $ unlines
          ["tempo 120", "tuning 12 at C4", "instrument v = sine", "v: \"ah\" [9] _ \"oh\" [21]"]
        loadVoiceRef dir) >>= evalEither
      let prompt = vrPrompt ref
          f0 = vpF0 prompt
      vpControl prompt === ScoreControl
      map vnKind (vpNotes prompt) === [VoiceSyllable, VoiceRest, VoiceSyllable]
      length f0 === 75
      assert (all (\f -> abs (f - 440) < 1e-6) (take 25 f0))
      assert (all (== 0) (take 25 (drop 25 f0)))
      assert (all (\f -> abs (f - 880) < 1e-6) (drop 50 f0)))

  , ("sung timing, F0 and continuous loudness share the instrument clock", withTests 1 $ property $ do
      let raw = unlines
            [ "tempo 120", "tuning 12 at C4", "sound alto = sung \"voice\"", "instrument s = alto"
            , "s: \"ooh\" [lag 1/4 [gate 1/2 [level (1 + sine 8) [pitch (cents 25) [7]]]]]" ]
      (plan, tl) <- evalIO $ withSystemTempDirectory "neomusic-sung-time" $ \dir -> do
        writeTinyVoiceFolder (dir </> "voice")
        let path = dir </> "test.neomusic"
        writeFile path raw
        docRes <- loadDocument [] path
        case docRes of
          Left e -> pure (Left e, Left e)
          Right d -> do
            c <- defaultVoiceRunnerConfig
            let cfg = c { vrcBackend = MockBackend, vrcCacheDir = dir </> "cache" }
            t <- synthesizeTimeline cfg (performance d) (score d)
            pure (scorePhrases (performance d) (score d), t)
      phrases <- evalEither plan
      case phrases of
        [("s", 0, p)] -> do
          map vnKind (vpNotes p) === [VoiceRest, VoiceSyllable, VoiceRest]
          map vnDuration (vpNotes p) === [0.125, 0.25, 0.125]
          map (> 0) (vpF0 p) === replicate 6 False ++ replicate 13 True ++ replicate 6 False
        other -> annotateShow other >> failure
      timeline <- evalEither tl
      case A.notes timeline of
        [note] -> do
          let loud u = A.contourAt (A.loudness note) u
          loud 0.1 === 0
          loud 0.8 === 0
          assert (loud (0.25 + 1/32) > 1.9)
          assert (loud (0.25 + 3/32) < 0.01)
        _ -> failure)

  , ("bundled english-demo reference voice.neomusic parses into 14 notes matching en_prompt.json", withTests 1 $ property $ do
      raw <- evalIO (readFile "examples/neomusic/voices/english-demo/voice.neomusic")
      doc <- evalEither (parseDocument raw)
      ps <- evalEither (scorePhrases (performance doc) (score doc))
      case ps of
        [(_, _, phrase)] -> do
          length (vpNotes phrase) === 14
          map vnMidi (vpNotes phrase) === [0, 63, 65, 0, 65, 67, 68, 62, 62, 64, 67, 67, 65, 0]
          map vnKind (vpNotes phrase) ===
            [ VoiceRest, VoiceSyllable, VoiceHold, VoiceRest
            , VoiceSyllable, VoiceSyllable, VoiceSyllable, VoiceHold
            , VoiceSyllable, VoiceHold, VoiceSyllable, VoiceSyllable, VoiceHold, VoiceRest ]
        other -> annotateShow other >> failure)

  , ("synthesizeTimeline renders sung score end-to-end with MockBackend, shapers, dynamics, and errors", withTests 1 $ property $ do
      python <- evalIO (findExecutable "python3")
      py <- case python of
        Just p -> pure p
        Nothing -> annotate "python3 not found on PATH" >> failure
      let song = unlines
            [ "tempo 120"
            , "meter 4"
            , "tuning 12 at C4"
            , "reverb hall wet 0.2"
            , "master rate 24000"
            , "sound alto = gain 0.9 (lowpass (hz 5000) 0 (sung \"voices/alto\"))"
            , "instrument singer = alto staff treble pan -0.2 send 0.3"
            , "instrument keys = piano staff bass gain 0.5"
            , "singer: dynamics across 0.4 -> 1.0 [\"ooh_ morn-ing\" [7 9 4 2]]"
            , "keys: [0 4 7 12]"
            ]
          noLyricsSong = unlines
            [ "tempo 120"
            , "tuning 12 at C4"
            , "sound alto = sung \"voices/alto\""
            , "instrument singer = alto"
            , "singer: [0 2 4]"
            ]
      (renderedRes, secondRes, noLyricsRes, noRunnerRes) <- evalIO $ withSystemTempDirectory "neomusic-sung-e2e" $ \dir -> do
        writeTinyVoiceFolder (dir </> "voices" </> "alto")
        let songPath = dir </> "song.neomusic"
            badPath = dir </> "nolyrics.neomusic"
            cacheDir = dir </> "cache"
        writeFile songPath song
        writeFile badPath noLyricsSong
        doc1 <- loadDocument [] songPath
        docBad <- loadDocument [] badPath
        let cfg = VoiceRunnerConfig
              { vrcScript = Just "scripts/voice-runner.py"
              , vrcPython = Just py
              , vrcSoulXDir = dir
              , vrcCacheDir = cacheDir
              , vrcBackend = MockBackend
              , vrcDevice = "cpu"
              }
            badCfg = cfg { vrcScript = Nothing }
        let forceMix res = case res of
              Left e -> pure (Left e)
              Right (l, r) -> do
                _ <- evaluate (VU.length l + VU.length r)
                pure (Right (l, r))
        r1 <- case doc1 of
          Left e -> pure (Left e)
          Right d -> do
            tl <- synthesizeTimeline cfg (performance d) (score d)
            forceMix (tl >>= A.renderTimelineMix (S.mix (performance d)))
        r2 <- case doc1 of
          Left e -> pure (Left e)
          Right d -> do
            tl <- synthesizeTimeline cfg (performance d) (score d)
            forceMix (tl >>= A.renderTimelineMix (S.mix (performance d)))
        rNoLyrics <- case docBad of
          Left e -> pure (Left e)
          Right d -> synthesizeTimeline cfg (performance d) (score d)
        rNoRunner <- case doc1 of
          Left e -> pure (Left e)
          Right d -> synthesizeTimeline badCfg (performance d) (score d)
        pure (r1, r2, rNoLyrics, rNoRunner)
      (l1, r1) <- evalEither renderedRes
      (l2, r2) <- evalEither secondRes
      assert (VU.length l1 > 24000)
      assert (VU.maximum (VU.map abs l1) > 0.05)
      assert (VU.maximum (VU.map abs r1) > 0.05)
      -- Deterministic across cached re-renders.
      l1 === l2
      r1 === r2
      -- Sung instrument without lyrics fails cleanly.
      assert (either (isInfixOf "without lyrics") (const False) noLyricsRes)
      -- Missing runner fails cleanly naming scripts/voice-runner.py.
      assert (either (isInfixOf "voice-runner.py") (const False) noRunnerRes))

  , ("MelodyControl and 50 Hz F0 contour for glide, bend, vibrato, microtonal cents, and rests", withTests 1 $ property $ do
      -- Plain phrase without pitch motion stays ScoreControl with empty F0.
      plainDoc <- evalEither (parseDocument (unlines
        [ "tempo 120", "tuning 12 at C4", "instrument s = sine"
        , "s: \"ooh_\" [0:1 4:1]" ]))
      plainPs <- evalEither (scorePhrases (performance plainDoc) (score plainDoc))
      case plainPs of
        [(_, _, p)] -> do
          vpControl p === ScoreControl
          vpF0 p === []
        other -> annotateShow other >> failure

      -- Glide, bend, vibrato, microtonal cents, and rests switch to MelodyControl
      -- and produce a 50 Hz continuous F0 contour (Hz, 0.0 on rests).
      let f0Song = unlines
            [ "tempo 120"
            , "tuning 12 at C4"
            , "instrument s = sine"
            , "s: \"ooh_ ahh mmm\" [glide 1/2 [0:2 12:2] _:1 pitch (cents 50) [0:1] pitch (cents 40 * sine 5) [0:2]]"
            ]
      doc <- evalEither (parseDocument f0Song)
      ps <- evalEither (scorePhrases (performance doc) (score doc))
      case ps of
        [(_, _, p)] -> do
          vpControl p === MelodyControl
          let f0 = vpF0 p
          -- 8 beats at 120 BPM = 4.0 s -> 200 frames at 50 Hz.
          length f0 === 200
          -- Note 1 (0..1.0s, frames 0..49): holds C4 for first half, then glides to C5 over last half.
          let c4 = 440 * 2 ** (-9 / 12 :: Double)
              c5 = c4 * 2
          assert (abs (f0 !! 10 - c4) < 0.5)
          assert (f0 !! 37 > c4 + 20 && f0 !! 37 < c5 - 20)
          -- Note 2 (1.0..2.0s, frames 50..99): holds C5.
          assert (abs (f0 !! 75 - c5) < 0.5)
          -- Rest (2.0..2.5s, frames 100..124): 0.0 Hz.
          assert (all (== 0.0) (take 25 (drop 100 f0)))
          -- Microtonal +50 cents on C4 (2.5..3.0s, frames 125..149).
          let c4Plus50 = c4 * 2 ** (50 / 1200 :: Double)
          assert (abs (f0 !! 135 - c4Plus50) < 0.5)
          -- Vibrato +/- 40 cents at 5 Hz on C4 (3.0..4.0s, frames 150..199): oscillates above and below C4.
          let vibFrames = drop 150 f0
          assert (maximum vibFrames > c4 * 1.015)
          assert (minimum vibFrames < c4 * 0.985)
        other -> annotateShow other >> failure

      -- Linear pitch bend ramp switches to MelodyControl and rises monotonically.
      bendDoc <- evalEither (parseDocument (unlines
        [ "tempo 120", "tuning 12 at C4", "instrument s = sine"
        , "s: \"ooh\" [pitch 0 -> 2 [0:2]]" ]))
      bendPs <- evalEither (scorePhrases (performance bendDoc) (score bendDoc))
      case bendPs of
        [(_, _, p)] -> do
          vpControl p === MelodyControl
          let bf0 = vpF0 p
          length bf0 === 50
          assert (bf0 !! 49 > (bf0 !! 0) * 1.1)
        other -> annotateShow other >> failure)

  , ("examples/neomusic/harbour-lights.neomusic checks, splits ScoreControl/MelodyControl, and renders via MockBackend", withTests 1 $ property $ do
      raw <- evalIO (readFile "examples/neomusic/harbour-lights.neomusic")
      _ <- evalEither (checkDocument raw)
      python <- evalIO (findExecutable "python3")
      py <- case python of
        Just p -> pure p
        Nothing -> annotate "python3 not found on PATH" >> failure
      (psRes, mixRes) <- evalIO $ withSystemTempDirectory "neomusic-harbour" $ \dir -> do
        writeTinyVoiceFolder (dir </> "voices" </> "english-demo")
        let songPath = dir </> "harbour-lights.neomusic"
        writeFile songPath raw
        docRes <- loadDocument [] songPath
        case docRes of
          Left e -> pure (Left e, Left e)
          Right d -> do
            let ps = scorePhrases (performance d) (score d)
                cfg = VoiceRunnerConfig
                  { vrcScript = Just "scripts/voice-runner.py"
                  , vrcPython = Just py
                  , vrcSoulXDir = dir
                  , vrcCacheDir = dir </> "cache"
                  , vrcBackend = MockBackend
                  , vrcDevice = "cpu"
                  }
            tl <- synthesizeTimeline cfg (performance d) (score d)
            m <- case tl >>= A.renderTimelineMix (S.mix (performance d)) of
              Left e -> pure (Left e)
              Right (l, r) -> do
                _ <- evaluate (VU.length l + VU.length r)
                pure (Right (VU.length l, VU.maximum (VU.map abs l)))
            pure (ps, m)
      ps <- evalEither psRes
      case ps of
        [("singer", _, verseP), ("singer", _, refrainP)] -> do
          vpControl verseP === ScoreControl
          vpF0 verseP === []
          vpControl refrainP === MelodyControl
          assert (length (vpF0 refrainP) > 200)
        other -> annotateShow other >> failure
      (nSamples, peak) <- evalEither mixRes
      assert (nSamples > 24000 * 10)
      assert (peak > 0.05))
  ]
