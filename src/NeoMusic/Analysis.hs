{-# LANGUAGE BangPatterns #-}
-- | Measurements of the actual stereo render, before and after mastering.
-- Active notes are candidates, not a causal attribution of a reverb/bus peak.
-- Each part is measured on its own stem: its notes with its share of the
-- reverb, which add up to the premaster mix.
module NeoMusic.Analysis
  ( Peak(..), Analysis(..), PartLevel(..), Window(..), analyze, analyzeIn, analyzeWith, stemLevels, assemble
  , stereoPeak, decibels, integrated, report ) where

import qualified Data.Vector.Unboxed as V
import qualified Data.Vector.Unboxed.Mutable as MV
import Control.Monad.ST (runST)
import Data.List (transpose)
import Data.Maybe (fromMaybe)
import Text.Printf (printf)
import NeoMusic.Audio

data Peak = Peak { peakAmplitude :: Double, peakFrame :: Int, peakChannel :: String }
  deriving (Eq, Show)
data Analysis = Analysis
  { inputPeak :: Peak, outputPeak :: Peak, masterGainDb :: Maybe Double
  , outputRms :: Double, clippedSamples :: Int, activeNotes :: [Note]
  , analysisRate :: Int, analysisFrames :: Int, nonlinearMaster :: Bool
  , windows :: [Window] }
  deriving (Eq, Show)

-- | One part alone, over the analysis span, at the mastered scale. The fields
-- are strict, so a level keeps no hold on the stem it was measured from.
-- | One part alone, over a window, at the mastered scale. The fields are
-- strict, so a level keeps no hold on the stem it was measured from.
data PartLevel = PartLevel
  { levelPart :: !String        -- ^ 'partStemName'; @""@ is the notes with no part
  , levelLufs :: !(Maybe Double) -- ^ integrated loudness ('integrated'); 'Nothing' for silence or less than one block
  , levelRms :: !Double         -- ^ RMS over the whole window
  , levelPower :: !Double       -- ^ sum of squares over the window: shares are these over their sum
  , levelPeak :: !Double        -- ^ the largest sample
  , levelNotes :: !Int }        -- ^ notes that start in the window
  deriving (Eq, Show)

-- | A span of the render, measured: the mix in it, and every part alone.
data Window = Window
  { windowFrom :: !Int, windowTo :: !Int          -- ^ samples, in the render
  , windowLufs :: !(Maybe Double)                 -- ^ the mix ('integrated')
  , windowRms :: !Double, windowPeak :: !Double   -- ^ the mix, mastered
  , windowParts :: ![PartLevel] }                 -- ^ in play order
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
analyze = analyzeIn (0, maxBound)

-- | 'analyze' with the mix and every part measured over the samples from
-- @from@ to @to@ of 'windows', clamped to the render, at the scale the whole
-- mix is mastered to. The levels are found one part at a time, each stem
-- measured and released before the next is rendered, so a consumer that walks
-- them in order holds one stem at a time.
analyzeIn :: (Int, Int) -> Mix -> Timeline -> Either String (Analysis, V.Vector Double, V.Vector Double)
analyzeIn range = analyzeWith [range]

-- | 'analyzeIn' over several windows at once, in the order given.
analyzeWith :: [(Int, Int)] -> Mix -> Timeline -> Either String (Analysis, V.Vector Double, V.Vector Double)
analyzeWith ranges mix timeline = do
  rendered <- renderTimelinePremaster mix timeline
  stems <- partStems mix timeline
  pure (assemble ranges mix timeline rendered stems (stemLevels ranges mix timeline rendered stems))

-- | For each stem in turn, its level in every window: a stem is measured whole
-- (all of its windows) while it exists, so read a whole inner list at a time.
-- Each inner list is its own piece of work, ready for its own thread.
stemLevels :: [(Int, Int)] -> Mix -> Timeline -> (V.Vector Double, V.Vector Double, Double -> Double)
           -> [(String, V.Vector Double, V.Vector Double)] -> [[PartLevel]]
stemLevels ranges mix timeline (l, r, out) stems = map perStem stems
  where
    frames = V.length l
    clamped range = let i0 = max 0 (min (fst range) frames); i1 = max i0 (min (snd range) frames) in (i0, i1)
    perStem (name, sl, sr) =
      let pl = V.map partOut sl
          pr = V.map partOut sr
          -- Measured before the drive, at the level the mix is scaled to.
          partOut x | mixDrive mix > 0 = if mixNormalize mix then x * mixPeak mix / max (peakOf l) (peakOf r) else x
                    | otherwise = out x
      in [level name (within pl) (within pr) (unclamped i0) (unclamped i1)
         | (i0, i1) <- map clamped ranges, let within = V.slice i0 (i1 - i0)]
    unclamped i = fromIntegral i / fromIntegral (mixRate mix)
    level name pl pr t0 t1 =
      let both = power pl + power pr
          n = V.length pl
          lufs = case integrated (mixRate mix) pl pr of
            Nothing -> Nothing
            Just x -> Just $! x
      in PartLevel name lufs (if n == 0 then 0 else sqrt (both / fromIntegral (2 * n))) both
           (max (peakOf pl) (peakOf pr))
           (length [v | v <- notes timeline, partStemName v == name, start v >= t0, start v < t1])

-- | 'analyzeWith' from a render and its stems' levels, so the whole is
-- rendered once and the stems can be handed to separate threads: @parts@ is
-- every stem's level in every window, as 'stemLevels' lists them.
assemble :: [(Int, Int)] -> Mix -> Timeline -> (V.Vector Double, V.Vector Double, Double -> Double)
         -> [(String, V.Vector Double, V.Vector Double)] -> [[PartLevel]] -> (Analysis, V.Vector Double, V.Vector Double)
assemble ranges mix timeline (l, r, out) _ parts = (whole, ml, mr)
  where
    frames = V.length l
    ml = V.map out l
    mr = V.map out r
    before = stereoPeak l r
    after = stereoPeak ml mr
    tPeak = fromIntegral (peakFrame before) / fromIntegral (mixRate mix)
    gainDb | not (mixNormalize mix) = Just 0
           | peakAmplitude before == 0 = Nothing
           | otherwise = Just (decibels (mixPeak mix / peakAmplitude before))
    sounding = [v | (k,v) <- zip (takeNumbers (notes timeline)) (notes timeline)
                  , peakAmplitude before > 0, start v <= tPeak, tPeak < start v + duration v + noteTail k v]
    overs = V.foldl' (\n x -> if abs x > 1 then n+1 else n) 0
    whole = Analysis before after gainDb
              (if frames == 0 then 0 else sqrt ((power ml + power mr) / fromIntegral (2 * frames)))
              (overs ml + overs mr) sounding (mixRate mix) frames (mixDrive mix > 0)
              (zipWith (\range k -> window range [row !! k | row <- parts]) ranges [0 ..])
    window range levels =
      let i0 = max 0 (min (fst range) frames)
          i1 = max i0 (min (snd range) frames)
          wl = V.slice i0 (i1 - i0) ml
          wr = V.slice i0 (i1 - i0) mr
          n = i1 - i0
          lufs = case integrated (mixRate mix) wl wr of
            Nothing -> Nothing
            Just x -> Just $! x
      in Window i0 i1 lufs (if n == 0 then 0 else sqrt ((power wl + power wr) / fromIntegral (2 * n)))
           (max (peakOf wl) (peakOf wr)) levels

power, peakOf :: V.Vector Double -> Double
power = V.foldl' (\a x -> a + x*x) 0
peakOf = V.foldl' (\m x -> max m (abs x)) 0

-- | Integrated loudness of a stereo signal (ITU-R BS.1770): K-weighted, the
-- mean square over 400 ms blocks every 100 ms, and of those the blocks louder
-- than -70 LUFS and than 10 LU below their own mean. 'Nothing' for silence or
-- anything shorter than one block.
integrated :: Int -> V.Vector Double -> V.Vector Double -> Maybe Double
integrated rate l r
  | count <= 0 || null kept = Nothing
  | otherwise = Just (lufsOf (mean kept))
  where
    block = max 1 (round (0.4 * fromIntegral rate :: Double)) :: Int
    hop = max 1 (block `div` 4)
    lufsOf z = -0.691 + 10 * logBase 10 z
    squares = V.zipWith (\a b -> a * a + b * b) (weight rate l) (weight rate r)
    count = V.length squares - block + 1
    -- Each block's mean square, both channels.
    values = [V.foldl' (+) 0 (V.slice i block squares) / fromIntegral block | i <- [0, hop .. count - 1]]
    mean xs = sum xs / fromIntegral (length xs)
    absolute = [z | z <- values, lufsOf z > -70]
    kept = [z | z <- absolute, lufsOf z > lufsOf (mean absolute) - 10]

-- | The K-weighting of loudness measurement, for a sample rate: a high shelf,
-- then the RLB high-pass.
weight :: Int -> V.Vector Double -> V.Vector Double
weight rate = biquad rlb . biquad shelf
  where
    k f = tan (pi * f / fromIntegral rate)
    kh = k 1681.97
    qh = 0.7071752
    vh = 10 ** (3.99984 / 20)
    vb = vh ** 0.4996667741545416
    a = 1 + kh / qh + kh * kh
    shelf = ((vh + vb * kh / qh + kh * kh) / a, 2 * (kh * kh - vh) / a, (vh - vb * kh / qh + kh * kh) / a
            , 2 * (kh * kh - 1) / a, (1 - kh / qh + kh * kh) / a)
    kr = k 38.13547
    qr = 0.5003270
    a' = 1 + kr / qr + kr * kr
    rlb = (1 / a', -2 / a', 1 / a', 2 * (kr * kr - 1) / a', (1 - kr / qr + kr * kr) / a')

-- | A biquad @(b0, b1, b2, a1, a2)@ at rest.
biquad :: (Double, Double, Double, Double, Double) -> V.Vector Double -> V.Vector Double
biquad (b0, b1, b2, a1, a2) xs = runST $ do
  out <- MV.new (V.length xs)
  let go !i !z1 !z2
        | i >= V.length xs = pure ()
        | otherwise = do
            let x = V.unsafeIndex xs i
                y = b0 * x + z1
            MV.unsafeWrite out i y
            go (i + 1) (b1 * x - a1 * y + z2) (b2 * x - a2 * y)
  go 0 0 0
  V.unsafeFreeze out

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
  ++ case windows a of
       [] -> []
       [w] -> byPart w
       ws -> byWindow ws
  where
    rate = analysisRate a
    spanText :: Int -> Int -> String
    spanText from to = printf "%.3f-%.3f s" (fromIntegral from / fromIntegral rate :: Double) (fromIntegral to / fromIntegral rate :: Double)
    spanOf :: Window -> String
    spanOf w = spanText (windowFrom w) (windowTo w)
    db :: Double -> String
    db x = if x > 0 then printf "%.2f" (decibels x) else "-inf"
    lufsText :: Maybe Double -> String
    lufsText = maybe "n/a" (printf "%.1f")
    shown "" = "(no part)"
    shown name = name
    describe name p | peakAmplitude p == 0 = name ++ ": silence (no peak time)"
                    | otherwise = printf "%s: %.2f dBFS (%.6f), %.6f s, %s" name
                        (decibels (peakAmplitude p)) (peakAmplitude p)
                        (fromIntegral (peakFrame p) / fromIntegral rate :: Double) (peakChannel p)
    describeNote n = printf "  %s: %.2f Hz, onset %.3f s, gate %.3f s, velocity %.3f"
      (fromMaybe "<anonymous>" (notePart n)) (hz n) (start n) (duration n) (velocity n)
    scaleNote = if nonlinearMaster a then " (before the drive, at the level the mix is scaled to)" else ""
    -- One window: every figure for every part.
    byPart w =
      ["By part over " ++ spanOf w ++ ", each alone with its reverb, at the mastered scale" ++ scaleNote
        ++ ", adding up to the mix: a part rendered alone and normalized on its own does not measure its level in it."
      , "  LUFS is the part while it sounds (BS.1770); RMS is over the whole span; share is of the parts' power;"
      , "  notes are the ones that start in the span."
      , printf "  %-16s %8s %10s %7s %9s %6s" ("part" :: String) ("LUFS" :: String) ("RMS dBFS" :: String)
          ("share" :: String) ("peak dBFS" :: String) ("notes" :: String)]
      ++ [ printf "  %-16s %8s %10s %7s %9s %6d" (shown (levelPart p)) (lufsText (levelLufs p))
             (db (levelRms p)) (printf "%.1f%%" (100 * levelPower p / total :: Double) :: String) (db (levelPeak p)) (levelNotes p)
         | p <- windowParts w ]
      ++ [ printf "  %-16s %8s %10s %7s" ("power sum" :: String) ("" :: String)
            (db (sqrt (total / fromIntegral (2 * max 1 (windowTo w - windowFrom w))))) (printf "%.1f%%" (100 :: Double) :: String)
         , printf "  The mix in this span: LUFS %s, RMS %s dBFS; the parts' power agrees with it unless they cancel."
             (lufsText (windowLufs w)) (db (windowRms w))]
      where total = sum (map levelPower (windowParts w))
    -- Several: the mix in each, then every part's loudness across them.
    byWindow ws =
      ["By window, the mix at the mastered scale:"]
      ++ [ printf "  %-8s %8s %10s %9s" ("window" :: String) ("LUFS" :: String) ("RMS dBFS" :: String) ("peak dBFS" :: String)]
      ++ [ printf "  %-8d %8s %10s %9s   %s" (i :: Int) (lufsText (windowLufs w)) (db (windowRms w)) (db (windowPeak w)) (spanOf w)
         | (i, w) <- zip [1 :: Int ..] ws ]
      ++ [ "Each part's LUFS in the same windows (the part alone while it sounds, before the master's drive"
         , "if it has one); the mix's row is the table above:"
         , "  " ++ printf "%-16s" ("part" :: String) ++ concat [printf " %8d" (i :: Int) | i <- [1 .. length ws]] ]
      ++ [ "  " ++ printf "%-16s" (shown name) ++ concat [printf " %8s" (lufsText (levelLufs q)) | q <- row]
         | (name, row) <- zip names (transpose (map windowParts ws)) ]
      ++ [ "  " ++ printf "%-16s" ("mix" :: String) ++ concat [printf " %8s" (lufsText (windowLufs w)) | w <- ws]]
      where names = case ws of (w : _) -> map levelPart (windowParts w); [] -> []
