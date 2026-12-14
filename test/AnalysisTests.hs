{-# LANGUAGE OverloadedStrings #-}
module AnalysisTests (analysisGroup) where
import Control.Monad (forM_)
import Hedgehog
import qualified Hedgehog.Gen as Gen
import qualified Hedgehog.Range as Range
import qualified Data.Vector.Unboxed as V
import NeoMusic.Analysis
import NeoMusic.Audio

analysisGroup :: Group
analysisGroup = Group "mix analysis"
  [ ("stereo peak uses absolute magnitude and exact frame", withTests 1 $ property $ do
      stereoPeak (V.fromList [0, 0.5, -0.9]) (V.fromList [0, -1, 0]) === Peak 1 1 "R"
      stereoPeak (V.fromList [0, 1]) (V.fromList [-1, 0]) === Peak 1 0 "R"
      stereoPeak V.empty V.empty === Peak 0 0 "L")
  , ("analysis follows real mastering, gain both ways, silence and overs", withTests 1 $ property $ do
      let mix = defaultMix 8000
          timeline g = Timeline 0.2 [(note 0 500 0.1 (Tone SineWave) 1 g 0 0) {notePart = Just "lead"}]
      (quiet, l, r) <- evalEither (analyze mix (timeline 0.1))
      Just q <- pure (masterGainDb quiet)
      assert (q > 0)
      (l',r') <- evalEither (renderTimelineMix mix (timeline 0.1))
      (l,r) === (l',r')
      map notePart (activeNotes quiet) === [Just "lead"]
      (loud, _, _) <- evalEither (analyze mix (timeline 4))
      Just g <- pure (masterGainDb loud)
      assert (g < 0)
      assert (abs (peakAmplitude (outputPeak loud) - 0.8) < 1e-12)
      (raw, _, _) <- evalEither (analyze mix {mixNormalize = False} (timeline 4))
      masterGainDb raw === Just 0
      assert (clippedSamples raw > 0)
      (driven, _, _) <- evalEither (analyze mix {mixDrive = 3} (timeline 4))
      nonlinearMaster driven === True
      (silent, _, _) <- evalEither (analyze mix (Timeline 0 []))
      masterGainDb silent === Nothing
      outputRms silent === 0
      activeNotes silent === []
      length (windows silent) === 1)
  , ("integrated loudness matches EBU R128 on reference signals, at every rate", withTests 1 $ property $ do
      -- ffmpeg's ebur128 reads these as -20.0, -26.7 and -17.0 LUFS at 22050, 44100 and 48000 Hz.
      forM_ [22050, 44100, 48000 :: Int] $ \rate -> do
        let tone amp f seconds = V.generate (seconds * rate) (\i -> amp * sin (2 * pi * f * fromIntegral i / fromIntegral rate))
        Just a <- pure (integrated rate (tone 0.1 1000 6) (tone 0.1 1000 6))
        assert (abs (a + 20) < 0.1)
        Just b <- pure (integrated rate (tone 0.05 440 6) (tone 0.05 440 6))
        assert (abs (b + 26.7) < 0.1)
        Just c <- pure (integrated rate (tone 0.2 1000 6) (V.replicate (6 * rate) 0))
        assert (abs (c + 17) < 0.1)
      -- Less than one 400 ms block, or silence, has no integrated loudness.
      let x = V.generate 100 (\i -> 0.1 * sin (fromIntegral i)) :: V.Vector Double
      integrated 8000 x x === Nothing
      integrated 8000 (V.replicate 8000 0) (V.replicate 8000 0) === Nothing
      -- The gates leave out what is not the loud passage: after two loud seconds, ten
      -- more that are silent or -80 dBFS count for nothing, and -40 dBFS only through
      -- the blocks that straddle the end of the loud passage.
      let rate = 22050 :: Int
          loud = V.generate (2 * rate) (\i -> 0.1 * sin (2 * pi * 1000 * fromIntegral i / fromIntegral rate)) :: V.Vector Double
          quiet amp = V.generate (10 * rate) (\i -> amp * sin (2 * pi * 1000 * fromIntegral i / fromIntegral rate))
          padded tail' = integrated rate (loud V.++ tail') (loud V.++ tail')
      Just withSilence <- pure (padded (V.replicate (10 * rate) 0))
      Just belowGate <- pure (padded (quiet 1e-4))
      (abs (withSilence - belowGate) < 1e-4) === True
      Just withQuiet <- pure (padded (quiet 0.01))
      (withQuiet - withSilence < 0.6) === True
      (withQuiet >= withSilence) === True)
  , ("stems add up to the premaster mix, with reverb, and their levels are per window", withTests 1 $ property $ do
      let dry = defaultMix 8000
          wet = dry {mixReverb = hall, mixNormalize = False}
          part name t f d v = (note t f d (Tone SineWave) v 0.5 (if name == "left" then -0.5 else 0.5) 0.4) {notePart = Just name}
          timeline = Timeline 0.6 [part "left" 0 220 0.3 0.9, part "left" 0.3 330 0.3 0.5, part "right" 0.05 440 0.5 0.7]
      (l, r) <- evalEither (renderTimelineMix wet timeline)
      stems <- evalEither (partStems wet timeline)
      map (\(name, _, _) -> name) stems === ["left", "right"]
      let add (al, ar) (bl, br) = (V.zipWith (+) al bl, V.zipWith (+) ar br)
          total = foldr1 add [(sl, sr) | (_, sl, sr) <- stems]
          worst (a, b) = maximum (map abs (V.toList (V.zipWith (-) a l) ++ V.toList (V.zipWith (-) b r)))
      assert (worst total < 1e-9)
      -- A stem is only its own notes: the right part's stem is silent before its first note.
      let [(_, ll, _), (_, rl, rr)] = stems
      V.all (== 0) (V.take 300 rl) === True
      V.all (== 0) (V.take 300 rr) === True
      (V.maximum (V.map abs (V.take 300 ll)) > 0) === True
      -- Three windows: every window has every part, and the notes are those that start in it.
      (a, _, _) <- evalEither (analyzeWindows [(0, 2400), (2400, 4800), (4800, maxBound)] wet timeline)
      map windowFrom (windows a) === [0, 2400, 4800]
      map windowTo (windows a) === [2400, 4800, V.length l]
      map (map levelPart . windowParts) (windows a) === replicate 3 ["left", "right"]
      map (map levelNotes . windowParts) (windows a) === [[1, 1], [1, 0], [0, 0]]
      -- With normalization, the levels are the stems at the scale the mix is mastered to.
      (b, bl, _) <- evalEither (analyze dry timeline)
      (ld, _, _) <- evalEither (renderTimelinePremaster dry timeline)
      dryStems <- evalEither (partStems dry timeline)
      let [w] = windows b
          powerOf v = V.sum (V.map (^ (2 :: Int)) v)
      Just scale <- pure (masterGainDb b)
      map levelPart (windowParts w) === ["left", "right"]
      forM_ (zip (windowParts w) dryStems) $ \(level, (_, sl, sr)) ->
        assert (abs (levelRms level / (10 ** (scale / 20) * sqrt ((powerOf sl + powerOf sr) / fromIntegral (2 * V.length sl))) - 1) < 1e-9)
      -- Parts' power summed is at least the mix's: summing can only cancel.
      (sum (map levelPower (windowParts w)) >= powerOf bl) === True
      (V.maximum (V.zipWith (\x y -> abs (x - y)) bl (V.map (10 ** (scale / 20) *) ld)) < 1e-12) === True)
  , ("paired stereo convolution is the two convolutions", property $ do
      n <- forAll (Gen.integral (Range.linear 1 3000)) :: PropertyT IO Int
      m <- forAll (Gen.integral (Range.linear 1 700)) :: PropertyT IO Int
      let xs = V.fromList [sin (fromIntegral i / 7) | i <- [0 .. n - 1]] :: V.Vector Double
          ha = V.fromList [fromIntegral ((i * i) `mod` 13) / 20 - 0.3 | i <- [0 .. m - 1]] :: V.Vector Double
          hb = V.fromList [cos (fromIntegral i / 5) / 4 | i <- [0 .. m - 1]] :: V.Vector Double
          (ya, yb) = convolveTwo xs ha hb
      let worst (a, b) = V.maximum (V.zipWith (\x y -> abs (x - y)) a b)
      -- The same sums in another order: they agree far below any audible or 24-bit difference.
      (worst (ya, convolve xs ha) < 1e-9) === True
      (worst (yb, convolve xs hb) < 1e-9) === True)
  , ("a loop wraps what rings past the end onto the start", withTests 1 $ property $ do
      let mix = (defaultMix 8000) {mixNormalize = False, mixTail = 0.05}
          -- Ends at 0.18 s and rings 0.06 s past that, past the timeline's end.
          timeline = Timeline 0.2 [(note 0.15 440 0.03 (Gain (adsr 0.001 0 1 0.06) (Tone SineWave)) 1 0.5 0 0)]
          n = round (0.2 * 8000 :: Double)
      (l, _) <- evalEither (renderTimelineMix mix timeline)
      loop <- evalEither (loopTimeline mix timeline)
      -- The note's end (0.24 s) and the tail (0.05 s).
      V.length l === n + 720
      V.length (loopLeft loop) === n
      V.length (loopRight loop) === n
      loopSeconds loop === 0.2
      loopWrapped loop === 0.09
      forM_ [0, 1, 100, n - 1] $ \i ->
        loopLeft loop V.! i === (l V.! i + (if i + n < V.length l then l V.! (i + n) else 0))
      -- With normalization, the edge levels are of the mastered loop. This loop is shorter
      -- than a second, so both edges are the whole loop and the level is its RMS.
      louder <- evalEither (loopTimeline (defaultMix 8000) timeline)
      let whole v = V.sum (V.map (^ (2 :: Int)) v)
          meanSquare = (whole (loopLeft louder) + whole (loopRight louder)) / fromIntegral (2 * V.length (loopLeft louder))
      assert (abs (fst (loopEdgeDb louder) - 10 * logBase 10 meanSquare) < 1e-9)
      snd (loopEdgeDb louder) === fst (loopEdgeDb louder)
      -- The note's release rings at 0.2 s and is spent by 0.24 s, so the loop's first 0.04 s carries
      -- it and the rest of its start is the mix's own.
      let closeTo a b = V.all (\(x, y) -> abs (x - y) < 1e-13) (V.zipWith (,) a b)
      closeTo (V.take 400 (V.drop 400 (loopLeft loop))) (V.take 400 (V.drop 400 l)) === True
      closeTo (V.zipWith (-) (V.take 400 (loopLeft loop)) (V.take 400 l)) (V.take 400 (V.drop n l)) === True)
  ]
