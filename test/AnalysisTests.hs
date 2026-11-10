{-# LANGUAGE OverloadedStrings #-}
module AnalysisTests (analysisGroup) where
import Hedgehog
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
      activeNotes silent === [])
  ]
