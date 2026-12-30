{-# LANGUAGE OverloadedStrings #-}
module VoiceTests (voiceGroup) where

import Control.Exception (evaluate)
import Data.Either (isLeft, isRight)
import Data.List (isInfixOf, unzip4)
import qualified Data.ByteString as BS
import qualified Data.Vector.Unboxed as VU
import Hedgehog
import qualified NeoMusic.Audio as A
import NeoMusic.Language
  ( Document (..), checkAssets, checkDocument, documentCoverage, documentVoices, loadDocument, loadViewDocument
  , parseDocument, parseSounds )
import NeoMusic.Midi (midi)
import NeoMusic.Numeric (numericPage, plain)
import NeoMusic.Recording (Recording (..), Region (..), SampleSet (..))
import qualified NeoMusic.Score as S
import NeoMusic.Sheet (engrave)
import NeoMusic.Voice
import System.Directory (createDirectoryIfMissing, findExecutable, removeFile)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)

-- | A voice recording of this many seconds.
writeVoiceWav :: FilePath -> Double -> IO ()
writeVoiceWav voiceDir seconds = A.pcmWav (voiceDir </> "voice.wav") 16000
  [VU.generate (round (seconds * 16000)) (\i -> 0.2 * sin (2 * pi * 220 * fromIntegral i / 16000))]

-- | A 1.5 s recording, and the three beats at 120 bpm that describe it.
writeTinyVoiceFolder :: FilePath -> IO ()
writeTinyVoiceFolder voiceDir = do
  createDirectoryIfMissing True voiceDir
  writeVoiceWav voiceDir 1.5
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

  , ("a binary built in a checkout finds its scripts from any working directory", withTests 1 $ property $ do
      -- cabal puts the binary deep in dist-newstyle. Its own checkout is found by
      -- walking up to neomusic.cabal, whatever folder the command is run from.
      (elsewhere, inOther, installed) <- evalIO $ withSystemTempDirectory "neomusic-places" $ \dir -> do
        let repo = dir </> "repo"
            exeDir = repo </> "dist-newstyle" </> "build" </> "arch" </> "ghc" </> "neomusic"
            other = dir </> "other"
            songs = dir </> "songs"
            bin = dir </> "keg" </> "bin"
        mapM_ (createDirectoryIfMissing True) [exeDir, other, songs, bin]
        writeFile (repo </> "neomusic.cabal") ""
        writeFile (other </> "neomusic.cabal") ""
        a <- scriptPlacesFrom exeDir songs "voice-runner.py"
        b <- scriptPlacesFrom exeDir other "voice-runner.py"
        c <- scriptPlacesFrom bin songs "voice-runner.py"
        let rel = map (drop (length dir + 1))
        pure (rel a, rel b, rel c)
      let script = "scripts" </> "voice-runner.py"
          built = "repo" </> "dist-newstyle" </> "build" </> "arch" </> "ghc"
          own = [built </> "share" </> "neomusic" </> script, built </> "neomusic" </> script, "repo" </> script]
      elsewhere === own
      -- The binary's own checkout comes before a checkout it is merely run in.
      inOther === own ++ ["other" </> script]
      -- An installed binary, run outside any checkout, looks in the two installed places only.
      installed === ["keg" </> "share" </> "neomusic" </> script, "keg" </> "bin" </> script])

  , ("a note outside a sampled map is reported before any sung line is synthesized", withTests 1 $ property $ do
      -- The singer is the slow part of a render. A guitar note with no recording
      -- must stop the render first: documentCoverage needs no singer and no audio.
      loaded <- evalIO $ withSystemTempDirectory "neomusic-sung-range" $ \dir -> do
        writeTinyVoiceFolder (dir </> "voices" </> "alto")
        A.pcmWavBits 16 (dir </> "a.wav") 16000 [VU.generate 160 (\i -> 0.3 * sin (fromIntegral i / 5))]
        writeFile (dir </> "inst.sfz") "<region> sample=a.wav pitch_keycenter=57 lokey=55 hikey=60\n"
        writeFile (dir </> "song.neomusic") (unlines
          [ "tempo 120", "meter 4", "tuning 12 at C4"
          , "sound alto = sung \"voices/alto\"", "sound g = sampled \"inst.sfz\""
          , "instrument s = alto", "instrument gtr = g"
          , "s: \"ooh_ ahh\" [0 2 4] _", "gtr: 0 0 0 0 0 24:3" ])
        loadDocument [] (dir </> "song.neomusic")
      doc <- evalEither loaded
      assert (hasSungPerformance (performance doc))
      assert (either (isInfixOf "nothing recorded for key 84 at velocity 127 (C6; first in gtr, bar 2; the map's keys are 55 to 60)")
        (const False) (documentCoverage doc)))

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

  , ("a complete voice folder wins over one without a recording, and only the demo voice names the installer", withTests 1 $ property $ do
      let song folder = unlines ["tempo 120", "tuning 12 at C4", "sound alto = sung \"" ++ folder ++ "\"", "instrument s = alto", "s: \"ah\" [0]"]
          says expected = either (isInfixOf expected) (const False)
      (hidden, found, other, nowhere) <- evalIO $ withSystemTempDirectory "neomusic-voice-places" $ \dir -> do
        let path = dir </> "song.neomusic"
            beside = dir </> "voices" </> "english-demo"
            samples = dir </> "samples"
        -- As the example ships: a score beside it, and no recording.
        writeTinyVoiceFolder beside
        removeFile (beside </> "voice.wav")
        writeFile path (song "voices/english-demo")
        before <- checkAssets [samples] path
        writeTinyVoiceFolder (samples </> "voices" </> "english-demo")
        after <- checkAssets [samples] path
        createDirectoryIfMissing True (dir </> "voices" </> "mine")
        writeFile path (song "voices/mine")
        mine <- checkAssets [samples] path
        writeFile path (song "voices/absent")
        absent <- checkAssets [samples] path
        pure (before, after, mine, absent)
      annotateShow (hidden, found, other, nowhere)
      assert (says "missing voice.wav" hidden && says "run: neomusic singer fetch" hidden)
      assert (isRight found)
      assert (says "missing voice.wav" other && not (says "singer fetch" other))
      assert (says "voice folder not found" nowhere && not (says "singer fetch" nowhere)))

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

  , ("a voice recording must be as long as its score describes", withTests 1 $ property $ do
      results <- evalIO $ withSystemTempDirectory "neomusic-voice-length" $ \dir -> do
        let voice = dir </> "voice"
            path = dir </> "test.neomusic"
        writeTinyVoiceFolder voice
        writeFile path (unlines ["tempo 120", "tuning 12 at C4", "sound alto = sung \"voice\""
                                , "instrument s = alto", "s: \"ah\" [0]"])
        mapM (\seconds -> do
          writeVoiceWav voice seconds
          checked <- checkAssets [] path
          loaded <- loadDocument [] path
          pure (checked, () <$ loaded)) [1.5, 1.51, 3, 1.4]
      let mismatch recorded = "voice.wav is " ++ recorded ++ " s long but voice.neomusic describes 1.500 s"
          says expected = either (isInfixOf expected) (const False)
      case results of
        [exact, withinAFrame, long, short] -> do
          -- Rendering loads a score as check --assets does, so both refuse the same folders.
          mapM_ (\(checked, loaded) -> assert (isRight checked && isRight loaded)) [exact, withinAFrame]
          assert (says (mismatch "3.000") (fst long) && says (mismatch "3.000") (snd long))
          assert (says (mismatch "1.400") (fst short) && says (mismatch "1.400") (snd short))
        _ -> failure)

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
          -- The note sounds from 0.125 to 0.375 s of this 0.5 s line, and fades in over
          -- the 0.1 s before.
          loud 0.04 === 0
          assert (abs (loud 0.15 - loud 0.25 / 2) < 1e-6 && loud 0.25 > 1.9)
          loud 0.8 === 0
          assert (loud (0.25 + 1/32) > 1.9)
          assert (loud (0.25 + 3/32) < 0.01)
        _ -> failure)

  , ("the singer gets a lead-in, and the voice fades in just before each line", withTests 1 $ property $ do
      -- At 0.5 s a beat the lines are written at 0, 1.5, 2.5 (straight after the one
      -- before), 3.5 (its first note at 4.0), 5.0 (a 10 ms fade-in) and 6.0 s (a 5 s one).
      let raw = unlines
            [ "tempo 120", "tuning 12 at C4", "sound alto = sung \"voice\"", "instrument s = alto"
            , "s: \"ah\" [0] _:2 level across 0.5 -> 1 [\"oh ah\" [2 4]] \"ah\" [0] _ \"mmm\" [_ 5] _"
            , "  level across {0:0 1/50:1} [\"ah\" [7]] _ level across 0 -> 1 [\"ah\" [7:10]]" ]
      result <- evalIO $ withSystemTempDirectory "neomusic-lead-in" $ \dir -> do
        writeTinyVoiceFolder (dir </> "voice")
        let path = dir </> "test.neomusic"
        writeFile path raw
        docRes <- loadDocument [] path
        c <- defaultVoiceRunnerConfig
        let cfg = c { vrcBackend = MockBackend, vrcCacheDir = dir </> "cache" }
        tl <- either (pure . Left) (\d -> synthesizeTimeline cfg (performance d) (score d)) docRes
        -- Read each recording before its folder goes: where it is, and how long it stays silent.
        case tl of
          Left e -> pure (Left e)
          Right t -> Right <$> mapM (\n -> case A.sound n of
            A.Sampled (SampleSet _ [r]) | [audio] <- recordingAudio (regionRecording r) -> do
              quiet <- evaluate (VU.length (VU.takeWhile ((< 1e-3) . abs) audio))
              pure (n, recordingPath (regionRecording r), recordingFrames (regionRecording r), quiet)
            _ -> fail "a sung line should play one mono recording") (A.notes t)
      sungLines <- evalEither result
      let near a b = abs (a - b) < 1e-9
          (ns, paths, frames, quiets) = unzip4 sungLines
      annotateShow [(A.start n, A.duration n) | n <- ns]
      assert (and (zipWith near (map A.start ns) [0, 1.4, 2.5, 3.5, 4.9, 5.9]))
      assert (and (zipWith near (map A.duration ns) [0.5, 1.1, 0.5, 1, 0.6, 5.1]))
      -- The recordings match, so every first note still sounds on its beat. A line that
      -- already opens with a long enough rest gained none.
      frames === [12000, 26400, 12000, 24000, 14400, 122400]
      assert (and (zipWith (\quiet want -> abs (quiet - want) < 100) quiets [0, 2400, 0, 12000, 2400, 2400]))
      case (ns, paths) of
        ([first, second, third, fourth, fifth, sixth], [path0, _, path2, _, _, _]) -> do
          let at n t = A.contourAt (A.loudness n) ((t - A.start n) / A.duration n)
              level a b = abs (a - b) < 1e-6
          assert (at first 0.01 > 0)
          assert (at second 1.5 > 0 && level (at second 1.45) (at second 1.5 / 2))
          -- One voice: straight after another line there is no time to fade in.
          assert (level (at third 2.5) (at third 2.9) && at third 2.5 > 0)
          -- A written rest is silent up to there too.
          at fourth 3.89 === 0
          assert (at fourth 4 > 0 && level (at fourth 3.95) (at fourth 4 / 2))
          -- The line's own quick fade-in happens early. At the beat it would leave a hole.
          let full = at fifth 5.2
          assert (full > 0 && level (at fifth 4.95) (full / 2))
          assert (all (level full . at fifth) [5, 5.005, 5.02])
          -- A line that swells from silence is still written that way.
          assert (at sixth 5.99 < 0.02 * full && level (at sixth 8.5) (full / 2))
          -- The same words and notes are sung once, wherever they stand.
          path0 === path2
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

  , ("speech follows the whole tempo map and rejects overruns", withTests 1 $ property $ do
      let phrase tempo spanBeats = unlines ["tempo " ++ tempo, "instrument narrator = sine gain 0.6 send 0.2",
            "narrator: _ speak " ++ spanBeats ++ " \"Ready\"", "conductor: _:2 speed 0.5 [_:2]"]
      doc <- evalEither (parseDocument (phrase "120" "2"))
      S.spokenCues (score doc) === [("narrator","Ready",1,3)]
      S.beatSeconds (performance doc) (score doc) 3 === 2
      ((fast,slow),over,crossing) <- evalIO $ withSystemTempDirectory "neomusic-speech" $ \dir -> do
        config <- defaultVoiceRunnerConfig
        let cfg = config {vrcScript=Just "scripts/voice-runner.py",vrcBackend=MockBackend,vrcCacheDir=dir}
            run source = case parseDocument source of
              Left err -> pure (Left err)
              Right d -> synthesizeTimeline cfg (performance d) (score d)
        (,,) <$> ((,) <$> run (phrase "120" "2") <*> run (phrase "60" "2"))
             <*> run (phrase "120" "1/4")
             <*> run (unlines ["tempo 120", "instrument n = sine", "n: _ speak 1/2 \"Ready\"",
                               "conductor: _:5/4 speed 2 [_:1]"])
      tf <- evalEither fast
      ts <- evalEither slow
      map A.start (A.notes tf) === [0.5]
      map A.start (A.notes ts) === [1]
      map A.send (A.notes tf) === [0.2]
      map A.gain (A.notes tf) === [0.6]
      case crossing of
        Left err -> assert ("recorded 0.25 s, available 0.1875 s" `isInfixOf` err)
        Right _ -> failure
      case over of
        Left err -> assert ("recorded 0.25 s, available 0.125 s" `isInfixOf` err)
        Right _ -> failure
      assert (isRight (checkDocument "instrument n = sine\nspeak = 0\nn: speak")))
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
