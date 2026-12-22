-- | Unitless steps and the tunings that interpret them as frequencies.
module NeoMusic.Pitch (Step(..), Tuning(..), equalTemperament, freq, stepMidiPitch) where

import Control.Monad (unless)

newtype Step = Step Int deriving (Eq, Ord, Show)
data Tuning = Tuning { f0 :: Double, ratio :: Double } deriving (Eq, Show)

equalTemperament :: Double -> Int -> Either String Tuning
equalTemperament base divisions
  | not (positive base) || divisions <= 0 = Left "positive base Hz and divisions required"
  | otherwise = Right (Tuning base (2 ** (1 / fromIntegral divisions)))
  where positive x = not (isNaN x || isInfinite x) && x > 0
freq :: Tuning -> Step -> Double
freq (Tuning base r) (Step x) = base * r ** fromIntegral x

-- | Shared strict pitch conversion for MIDI and sung notes.
stepMidiPitch :: Tuning -> Step -> Either String Int
stepMidiPitch t (Step x) = do
  unless (f0 t > 0 && not (isInfinite (f0 t)) && abs (ratio t - 2 ** (1/12)) < 1e-10)
    (Left "view requires 12-EDO tuning")
  let base = 69 + 12 * logBase 2 (f0 t / 440)
  unless (not (isNaN base || isInfinite base) && abs (base - fromInteger (round base)) < 1e-6)
    (Left "view requires a reference frequency on the 12-TET grid")
  let p = round base + toInteger x
  unless (p >= 0 && p <= 127) (Left "pitch outside MIDI 0..127")
  pure (fromInteger p)
