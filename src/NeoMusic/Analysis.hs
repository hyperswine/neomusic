-- | Measurements of the actual stereo render, before and after mastering.
-- Active notes are candidates, not a causal attribution of a reverb/bus peak.
module NeoMusic.Analysis
  ( Peak(..), Analysis(..), analyze, stereoPeak, decibels, report ) where

import qualified Data.Vector.Unboxed as V
import Data.Maybe (fromMaybe)
import Text.Printf (printf)
import NeoMusic.Audio

data Peak = Peak { peakAmplitude :: Double, peakFrame :: Int, peakChannel :: String }
  deriving (Eq, Show)
data Analysis = Analysis
  { inputPeak :: Peak, outputPeak :: Peak, masterGainDb :: Maybe Double
  , outputRms :: Double, clippedSamples :: Int, activeNotes :: [Note]
  , analysisRate :: Int, analysisFrames :: Int, nonlinearMaster :: Bool }
  deriving (Eq, Show)

-- | Earliest absolute peak, left channel wins ties; silence has no peak time.
stereoPeak :: V.Vector Double -> V.Vector Double -> Peak
stereoPeak l r = if peakAmplitude rp > peakAmplitude lp
    || (peakAmplitude rp == peakAmplitude lp && peakFrame rp < peakFrame lp) then rp else lp
  where
    side name = V.ifoldl' (\p i x -> if abs x > peakAmplitude p then Peak (abs x) i name else p) (Peak 0 0 name)
    lp = side "L" l
    rp = side "R" r

decibels :: Double -> Double
decibels x = 20 * logBase 10 x

analyze :: Mix -> Timeline -> Either String (Analysis, V.Vector Double, V.Vector Double)
analyze mix timeline = do
  (l, r, master) <- renderTimelinePremaster mix timeline
  let ml = V.map master l
      mr = V.map master r
      before = stereoPeak l r
      after = stereoPeak ml mr
      frames = V.length l
      t = fromIntegral (peakFrame before) / fromIntegral (mixRate mix)
      sounding = [v | (k,v) <- zip (takeNumbers (notes timeline)) (notes timeline)
                    , peakAmplitude before > 0, start v <= t, t < start v + duration v + noteTail k v]
      gainDb | not (mixNormalize mix) = Just 0
             | peakAmplitude before == 0 = Nothing
             | otherwise = Just (decibels (mixPeak mix / peakAmplitude before))
      power xs = V.foldl' (\a x -> a + x*x) 0 xs
      rms = if frames == 0 then 0 else sqrt ((power ml + power mr) / (2 * fromIntegral frames))
      clipped = overs ml + overs mr
      overs = V.foldl' (\n x -> if abs x > 1 then n+1 else n) 0
  pure (Analysis before after gainDb rms clipped sounding (mixRate mix) frames (mixDrive mix > 0), ml, mr)

report :: Analysis -> String
report a = unlines $
  [ printf "Rendered: %.3f s, %d Hz, stereo" (fromIntegral (analysisFrames a) / fromIntegral (analysisRate a) :: Double) (analysisRate a)
  , describe "Premaster peak" (inputPeak a)
  , describe "Mastered sample peak" (outputPeak a)
  , "Normalization gain: " ++ maybe "n/a (silence)" (printf "%+.2f dB") (masterGainDb a)
      ++ if nonlinearMaster a then " (peak-ratio only; drive is nonlinear)" else ""
  , printf "Mastered RMS: %.2f dBFS (not LUFS)" (decibels (outputRms a))
  , printf "Samples above full scale: %d" (clippedSamples a)
  , "Notes active at the premaster peak (including release/one-shot tails):"
  ] ++ map describeNote (activeNotes a) ++
  ["These are candidates: room tails and bus filters may also contribute; this is not per-part peak attribution."]
  where
    describe name p | peakAmplitude p == 0 = name ++ ": silence (no peak time)"
                    | otherwise = printf "%s: %.2f dBFS (%.6f), %.6f s, %s" name
                        (decibels (peakAmplitude p)) (peakAmplitude p)
                        (fromIntegral (peakFrame p) / fromIntegral (analysisRate a) :: Double) (peakChannel p)
    describeNote n = printf "  %s: %.2f Hz, onset %.3f s, gate %.3f s, velocity %.3f"
      (fromMaybe "<anonymous>" (notePart n)) (hz n) (start n) (duration n) (velocity n)
