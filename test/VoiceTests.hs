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
  ( Document (..), checkAssets, checkDocument, documentVoices, loadDocument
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
      (missingRes, okAssets, loadedDoc) <- evalIO $ withSystemTempDirectory "neomusic-sung" $ \dir -> do
        let songPath = dir </> "song.neomusic"
        writeFile songPath song
        mRes <- checkAssets [] songPath
        writeTinyVoiceFolder (dir </> "voices" </> "alto")
        okRes <- checkAssets [] songPath
        docRes <- loadDocument [] songPath
        pure (mRes, okRes, docRes)
      assert (either (isInfixOf "voices/alto") (const False) missingRes)
      okAssets === Right summary
      doc <- evalEither loadedDoc
      assert (hasSungPerformance (performance doc))
      assert (isRight (midi (performance doc) (score doc)))
      assert (isRight (numericPage plain (performance doc) (score doc)))
      assert (isRight (engrave (performance doc) (sheetView doc) (score doc)))
      -- Direct pure audio render rejects unresolved Sung voices cleanly.
      rawTl <- evalEither (S.render (performance doc) (score doc))
      assert (either (isInfixOf "sung voice") (const False) (A.renderTimelineMix (S.mix (performance doc)) rawTl)))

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
  ]
