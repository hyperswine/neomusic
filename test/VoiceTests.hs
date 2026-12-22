{-# LANGUAGE OverloadedStrings #-}
module VoiceTests (voiceGroup) where

import Data.Either (isLeft)
import Data.List (isInfixOf)
import qualified Data.ByteString as BS
import Hedgehog
import NeoMusic.Language (Document (..), parseDocument)
import NeoMusic.Voice
import System.Directory (findExecutable)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)

voiceGroup :: Group
voiceGroup = Group "NeoMusic voice runner and phrase cache"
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
  ]
