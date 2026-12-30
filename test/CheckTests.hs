{-# LANGUAGE OverloadedStrings #-}
-- | Asset-free @check@ and @check --assets@ (docs/2026-12-11-ASSET-FREE-SCORE-CHECK.md).
module CheckTests (checkGroup) where

import Control.Monad (forM_)
import qualified Data.ByteString as BS
import Data.Either (isLeft)
import Data.List (isInfixOf)
import Hedgehog
import qualified Data.Vector.Unboxed as VU
import qualified NeoMusic.Audio as A
import NeoMusic.Language
import NeoMusic.Score (Performance (..), render)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)

-- | A score whose instrument plays a recording, with an unused recorded sound and a recorded room.
recorded :: String
recorded = unlines
  [ "tempo 120", "tuning 12 at C4"
  , "sound s = sampled \"inst.sfz\""
  , "sound unused = sampled \"unused.sfz\""
  , "reverb space \"room.wav\" wet 0.5"
  , "master rate 16000"
  , "instrument x = s send 1", "x: 0 2 4:2 (0 4 7)" ]

-- | What the old @check@ printed: render the loaded document and count.
renderedSummary :: Document -> Either String (Int, Double)
renderedSummary d = (\t -> (length (A.notes t), A.seconds t)) <$> render (performance d) (score d)

-- | A mono WAV of 160 frames, written with the engine's own writer.
tinyWav :: FilePath -> IO ()
tinyWav path = A.pcmWavBits 16 path 16000 [VU.generate 160 (\i -> 0.3 * sin (fromIntegral i / 5))]

-- | The files a tiny recorded fixture needs beside its score, all valid.
tinyPack :: FilePath -> IO ()
tinyPack dir = do
  tinyWav (dir </> "a.wav")
  tinyWav (dir </> "room.wav")
  writeFile (dir </> "inst.sfz") "<region> sample=a.wav pitch_keycenter=60 lokey=0 hikey=127\n"
  writeFile (dir </> "unused.sfz") "<region> sample=a.wav pitch_keycenter=60 lokey=0 hikey=127\n"

-- | Run check --assets on a score in a fresh directory, after the setup has written its files.
assetsIn :: (FilePath -> IO ()) -> String -> IO (Either String (Int, Double))
assetsIn setup input = withSystemTempDirectory "neomusic" $ \dir -> do
  setup dir
  writeFile (dir </> "song.neomusic") input
  checkAssets [] (dir </> "song.neomusic")

-- | The document with every line equal to the first argument replaced.
replaceLine :: String -> String -> String -> String
replaceLine from to = unlines . map (\l -> if l == from then to else l) . lines

checkGroup :: Group
checkGroup = Group "asset-free check"
  [ ("WAV data must fit and contain whole frames, even without final padding", withTests 1 $ property $ do
      let checkWav bits change = evalIO $ assetsIn (\dir -> do
            tinyPack dir
            let path = dir </> "a.wav"
            A.pcmWavBits bits path 16000 [VU.singleton 0.25]
            bytes <- BS.readFile path
            BS.writeFile path (change bytes)) recorded
      valid <- checkWav 16 id
      valid === checkDocument recorded
      -- A 44-byte PCM header and one complete 3-byte sample.
      odd24 <- checkWav 24 (BS.take 47)
      odd24 === valid
      truncated <- checkWav 16 BS.init
      -- Declare only one byte in the data chunk, leaving the second as padding.
      partial <- checkWav 16 (\b -> BS.take 40 b <> BS.singleton 1 <> BS.drop 41 b)
      forM_ [truncated, partial] $ \result ->
        assert (either (isInfixOf "a.wav") (const False) result))
  , ("bundled scores: same summary as the old check", withTests 1 $ property $ do
      forM_ ["twinkle", "composition", "ties", "voices", "tempo"] $ \name -> do
        input <- evalIO (readFile ("examples/neomusic/" ++ name ++ ".neomusic"))
        old <- evalEither (parseDocument input >>= renderedSummary)
        checkDocument input === Right old)
  , ("recorded score, packs absent: check passes, --assets names the missing asset", withTests 1 $ property $ do
      -- checkDocument is pure and takes no search path, so the plain path cannot invoke the
      -- asset resolver; passing here with nothing on disk shows it needs none.
      assets <- evalIO (assetsIn (const (pure ())) recorded)
      -- Every chord pitch counts as a note.
      checkDocument recorded === Right (6, 2.5)
      assert (either (isInfixOf "recording not found") (const False) assets))
  , ("a score or declaration error comes first, whether or not recordings are missing", withTests 1 $ property $ do
      let twoParts = replaceLine "instrument x = s send 1" "instrument x = s send 1\ninstrument y = s"
          broken =
            [ replaceLine "x: 0 2 4:2 (0 4 7)" "x: nosuchphrase" recorded
            , replaceLine "x: 0 2 4:2 (0 4 7)" "x: speed 2 [0]\ny: speed 2 [4]" (twoParts recorded)
            , replaceLine "sound s = sampled \"inst.sfz\"" "sound s = pan 2 sampled \"inst.sfz\"" recorded
            , replaceLine "sound s = sampled \"inst.sfz\"" "sound s = s2\nsound s2 = s" recorded
            , replaceLine "sound s = sampled \"inst.sfz\"" "sound s = nosuchsound" recorded
            , replaceLine "reverb space \"room.wav\" wet 0.5" "reverb space \"room.wav\" wet -0.5" recorded ]
      forM_ broken $ \input -> do
        annotate input
        let plain = checkDocument input
        assert (isLeft plain)
        -- The same error with no recordings on disk, none of them reported missing.
        assets <- evalIO (assetsIn (const (pure ())) input)
        assets === plain
        assert (either (not . isInfixOf "recording not found") (const False) plain))
  , ("valid SFZ, malformed WAV header: check passes, --assets names the file", withTests 1 $ property $ do
      assets <- evalIO (assetsIn (\dir -> tinyPack dir >> writeFile (dir </> "room.wav") "not a wav file at all") recorded)
      assert (either (isInfixOf "room.wav") (const False) assets)
      assert (not (isLeft (checkDocument recorded))))
  , ("tiny valid recordings: --assets agrees with check and with a full render", withTests 1 $ property $ do
      assets <- evalIO (assetsIn tinyPack recorded)
      loaded <- evalIO $ withSystemTempDirectory "neomusic" $ \dir -> do
        tinyPack dir
        writeFile (dir </> "song.neomusic") recorded
        loadDocument [] (dir </> "song.neomusic")
      assets === checkDocument recorded
      doc <- evalEither loaded
      renderedSummary doc === assets)
  , ("an empty room impulse fails --assets only", withTests 1 $ property $ do
      assets <- evalIO (assetsIn (\dir -> tinyPack dir >> A.pcmWavBits 16 (dir </> "room.wav") 16000 [VU.empty]) recorded)
      assert (either (isInfixOf "empty") (const False) assets)
      assert (not (isLeft (checkDocument recorded))))
  , ("--assets names every note no recording answers, by instrument, bar and the map's keys", withTests 1 $ property $ do
      -- The map covers keys 55-60 and 70-72 (C4 is key 60). Bar 1 is in range.
      -- Bar 2 has a note above the map, bar 3 one below it and one in the gap
      -- between its regions; the gap note comes back in bar 4 and is listed once.
      let gapped dir = do
            tinyWav (dir </> "a.wav")
            writeFile (dir </> "inst.sfz") (unlines
              [ "<region> sample=a.wav pitch_keycenter=57 lokey=55 hikey=60"
              , "<region> sample=a.wav pitch_keycenter=71 lokey=70 hikey=72" ])
          song notes = unlines
            [ "tempo 120", "meter 4", "tuning 12 at C4", "sound s = sampled \"inst.sfz\"", "master rate 16000"
            , "instrument x = s", "x: " ++ notes ]
          far = song "0 -2 -5 12  0 0 0 28  -30 0 5 0  5 0 0 0"
          says expected = either (isInfixOf expected) (const False)
      outside <- evalIO (assetsIn gapped far)
      annotateShow outside
      either (length . lines) (const 0) outside === 3
      assert (says "nothing recorded for key 88 at velocity 127 (E6; first in x, bar 2; the map's keys are 55 to 72)" outside)
      assert (says "nothing recorded for key 30 at velocity 127 (F#1; first in x, bar 3; the map's keys are 55 to 72)" outside)
      assert (says "nothing recorded for key 65 at velocity 127 (F4; first in x, bar 3; no region of the map takes that key" outside)
      -- The plain check opens no map, so it still passes; a score inside the map passes both.
      assert (not (isLeft (checkDocument far)))
      inside <- evalIO (assetsIn gapped (song "0 -2 -5 12  0 10 11 12"))
      inside === checkDocument (song "0 -2 -5 12  0 10 11 12")
      -- A loaded document reports the same before anything is rendered, and
      -- rendering it anyway still refuses, naming the instrument and the time.
      loaded <- evalIO $ withSystemTempDirectory "neomusic" $ \dir -> do
        gapped dir
        writeFile (dir </> "song.neomusic") far
        loadDocument [] (dir </> "song.neomusic")
      doc <- evalEither loaded
      assert (says "(E6; first in x, bar 2; the map's keys are 55 to 72)" (documentCoverage doc))
      let rendered = render (performance doc) (score doc) >>= A.renderTimelineMix (mix (performance doc))
      assert (says "first in x, 3.500 s" (() <$ rendered)))
  ]
