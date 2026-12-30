{-# LANGUAGE BangPatterns #-}
-- | The synthesis engine. It knows only Hz, seconds and patches: no steps,
-- beats, scores or pieces. Every front end lowers to a 'Timeline' first.
module NeoMusic.Audio
  ( -- * Voices
    Voice(..), validVoice, validVoiceWith, hasSung, percussive, expandClassic, voiceTail, reaching
  , Room(..)
    -- * Patches
  , Wave(..), Osc(..), Patch(..), validPatch
    -- * Modulation
  , Mod(..), modAt, modBounds, plusM, timesM, adsr, cutoffHz, filterCutoff
  , basicPatch, sinePatch, sawPatch, squarePatch, pianoPatch
  , pluck, supersaw, reeseBass, subBass, kick, snare, hat, noiseSweep
    -- * Physical timeline
  , Note(..), Timeline(..), Contour(..), ClockSegment(..), note, contourAt, contourBounds
    -- * Mixing and export
  , Reverb(..), Mix(..), noReverb, hall, defaultMix, validMix, validMixWith
  , takeNumbers, noteTail, chokeTime, Planned(..), planned, sampleCoverage, mixNotes, partStems, convolve, convolveTwo
  , renderTimelineMix, renderTimelinePremaster, partStemName, writeTimelineMix, writeTimelineMixWith, writeTimelineMixEncoded
  , Loop(..), loopTimeline, writeTimelineLoop
  , pcmWav, pcmWavBits, pcmWavWith, pcmWavStream
  , Dither (..), defaultDither, tpdfNoise, exportAs, exportAsWith, exportStream, exportStreamWith
  , encoderArgs, audioExtensions
  ) where

import Control.Monad (foldM, forM, forM_, unless, when)
import Data.List (intercalate, sortOn)
import Numeric (showFFloat)
import GHC.Float (expm1, log1p)
import Control.Monad.ST (ST, runST)
import Data.STRef (STRef, newSTRef, readSTRef, writeSTRef)
import Data.Bits (shiftL, shiftR, xor)
import Data.ByteString.Builder
import Data.Int (Int16)
import qualified Data.Vector.Unboxed as VU
import qualified Data.Vector.Unboxed.Mutable as MV
import Data.Word (Word32, Word64)
import System.Directory (findExecutable)
import System.FilePath (takeExtension)
import System.IO (BufferMode (..), Handle, IOMode (..), hClose, hSetBinaryMode, hSetBuffering, withBinaryFile)
import System.Exit (ExitCode (..))
import System.IO.Temp (withSystemTempFile)
import System.Process (CreateProcess (std_in), StdStream (..), callProcess, createProcess, proc, waitForProcess)
import Data.Bits ((.&.), (.|.), countTrailingZeros)
import qualified Data.Map.Strict as M
import NeoMusic.Recording (Recording (..), Region (..), SampleSet (..), chooseRegions, chooseReleases, recordedPitch, recordingSeconds)

data Wave = SineWave | SawWave | SquareWave | TriangleWave | NoiseWave deriving (Eq, Show)

-- | One oscillator of a patch: waveform, pitch offset in semitones, gain, and a
-- unison voice count whose detune spreads across 'detuneCents' in total.
data Osc = Osc
  { wave :: Wave, semitones :: Double, oscGain :: Double, unison :: Int, detuneCents :: Double }
  deriving (Eq, Show)

-- | How a sound changes while a note plays, in seconds since note-on. A sound
-- has two anchors: note-on, where attack and decay count from, and note-off,
-- where 'Release' starts from wherever the sound has got to. See
-- docs/2026-10-14-NEOMUSIC-PATCH.md.
data Mod
  = K Double                      -- ^ a constant
  | Linear Double Double Double   -- ^ from a to b over d seconds, then holds b
  | Approach Double Double Double -- ^ from a toward b, 99% of the way after t seconds
  | Then Double Mod Mod           -- ^ the first for d seconds, then the second (its clock restarted)
  | Release Double Mod            -- ^ after note-off: from its value then down to 0 over r seconds
  | Lfo Wave Double               -- ^ a unit wave at f Hz, phase 0 at note-on
  | Velocity                      -- ^ how hard the note is played, 0..1
  | Key                           -- ^ the note's current pitch, octaves above C4 (261.63 Hz)
  | Mod :+ Mod
  | Mod :* Mod
  deriving (Eq, Show)
infixl 6 :+
infixl 7 :*

-- | Addition and multiplication that drop zeros and ones, so a patch built
-- from parts stays as simple (and as cheap to play) as it can.
plusM, timesM :: Mod -> Mod -> Mod
plusM (K 0) b = b
plusM a (K 0) = a
plusM a b = a :+ b
timesM (K 0) _ = K 0
timesM _ (K 0) = K 0
timesM (K 1) b = b
timesM a (K 1) = a
timesM a b = a :* b

-- | Attack, decay, sustain, release: exactly the classic envelope, built from
-- the primitives (attack at least 1 ms, release at least 2 ms).
adsr :: Double -> Double -> Double -> Double -> Mod
adsr a d s r = Release (max 0.002 r) (Then a' (Linear 0 1 a') (if d <= 0 then K s else Approach 1 s d))
  where a' = max 0.001 a

-- | A frequency as a cutoff: octaves above C4.
cutoffHz :: Double -> Mod
cutoffHz f = K (logBase 2 (f / 261.63))

-- | The classic subtractive cutoff: a base frequency, key tracking, an
-- envelope moving it by @amount@ octaves, and velocity sensitivity in octaves.
filterCutoff :: Double -> Double -> Mod -> Double -> Double -> Mod
filterCutoff base keyTrack env amount velocityAmount =
  cutoffHz base `plusM` timesM (K keyTrack) Key `plusM` timesM (K amount) env `plusM` timesM (K velocityAmount) Velocity

usesKey :: Mod -> Bool
usesKey m = case m of
  Key -> True
  Then _ a b -> usesKey a || usesKey b
  Release _ a -> usesKey a
  a :+ b -> usesKey a || usesKey b
  a :* b -> usesKey a || usesKey b
  _ -> False

-- | A modulation prepared for one note: velocity filled in, and each
-- release's level at note-off computed once (unless it follows the key).
-- Strict fields and a known recursive evaluator keep the per-sample
-- arithmetic unboxed.
data Prepared
  = PK !Double
  | PLinear !Double !Double !Double
  | PApproach !Double !Double !Double
  | PThen !Double !Prepared !Prepared
  | PRelease !Double !Double !Bool !Double !Prepared   -- note-off (local clock), time, level known?, level at note-off, body
  | PLfo !Wave !Double
  | PKey
  | PAdd !Prepared !Prepared
  | PMul !Prepared !Prepared

prepare :: Double -> Double -> Mod -> Prepared
prepare gate vel m = case m of
  K x -> PK x
  Linear a b d -> PLinear a b d
  Approach a b d -> PApproach a b d
  -- The second part's clock restarts at d, so its note-off is d earlier.
  Then d x y -> PThen d (prepare gate vel x) (prepare (gate - d) vel y)
  Release r x ->
    let px = prepare gate vel x
        known = not (usesKey x)
    in PRelease gate r known (if known then evalPrepared px gate 0 else 0) px
  Lfo w f -> PLfo w f
  Velocity -> PK vel
  Key -> PKey
  a :+ b -> PAdd (prepare gate vel a) (prepare gate vel b)
  a :* b -> PMul (prepare gate vel a) (prepare gate vel b)

-- | The value at @t@ seconds since note-on, with the current key @k@. The
-- note-off time lives in each release ('prepare' put it there).
evalPrepared :: Prepared -> Double -> Double -> Double
evalPrepared = go
  where
    go p !t !k = case p of
      PK x -> x
      PLinear a b d -> if t >= d then b else a + (b - a) * (t / d)
      PApproach a b d -> if d <= 0 then b else b + (a - b) * exp (negate (4.6 * t / d))
      PThen d x y -> if t < d then go x t k else go y (t - d) k
      -- A release carries its own note-off: 'Then' shifts it for its second part.
      PRelease off r known held x
        | t < off -> go x t k
        | t < off + r -> let u = (t - off) / r in (if known then held else go x off k) * (1 - u) * (1 - u)
        | otherwise -> 0
      PLfo w f -> waveAt w (f * t)
      PKey -> k
      PAdd a b -> go a t k + go b t k
      PMul a b -> go a t k * go b t k

-- | A modulation compiled for one note (its note-off time and velocity) into a
-- function of seconds since note-on and the current key.
compileMod :: Double -> Double -> Mod -> Double -> Double -> Double
compileMod gate vel m = evalPrepared (prepare gate vel m)

-- | A modulation's value at @t@ seconds for a note released at @gate@.
modAt :: Mod -> Double -> Double -> Double -> Double -> Double
modAt m gate vel key t = compileMod gate vel m t key

waveAt :: Wave -> Double -> Double
waveAt w phase = case w of
  SquareWave -> if frac < 0.5 then 1 else -1
  SawWave -> 2 * frac - 1
  TriangleWave -> 4 * abs (frac - 0.5) - 1
  _ -> sin (2 * pi * phase)
  where frac = phase - fromIntegral (floor phase :: Int)

-- | Lower and upper bounds over any note (velocity 0..1, key unbounded).
modBounds :: Mod -> (Double, Double)
modBounds m = case m of
  K x -> (x, x)
  Linear a b _ -> (min a b, max a b)
  Approach a b _ -> (min a b, max a b)
  Then _ a b -> let (l1, h1) = modBounds a; (l2, h2) = modBounds b in (min l1 l2, max h1 h2)
  Release _ a -> let (l, h) = modBounds a in (min 0 l, max 0 h)
  Lfo _ _ -> (-1, 1)
  Velocity -> (0, 1)
  Key -> (-1 / 0, 1 / 0)
  a :+ b -> let (l1, h1) = modBounds a; (l2, h2) = modBounds b in (l1 + l2, h1 + h2)
  a :* b -> let (l1, h1) = modBounds a; (l2, h2) = modBounds b
                ps = [mul l1 l2, mul l1 h2, mul h1 l2, mul h1 h2]
            in (minimum ps, maximum ps)
  where mul x y = if x == 0 || y == 0 then 0 else x * y

validMod :: Mod -> Bool
validMod m = case m of
  K x -> finite x
  Linear a b d -> all finite [a, b] && positive d
  Approach a b d -> all finite [a, b] && nonNegative d
  Then d a b -> nonNegative d && validMod a && validMod b
  Release r a -> positive r && validMod a
  Lfo w f -> finite f && w /= NoiseWave
  a :+ b -> validMod a && validMod b
  a :* b -> validMod a && validMod b
  _ -> True

-- | The longest release in a modulation (how long a note rings after note-off).
releaseOf :: Mod -> Double
releaseOf m = case m of
  Release r a -> max r (releaseOf a)
  Then _ a b -> max (releaseOf a) (releaseOf b)
  a :+ b -> max (releaseOf a) (releaseOf b)
  a :* b -> max (releaseOf a) (releaseOf b)
  _ -> 0

-- | A subtractive voice: oscillators summed into a resonant low-pass, an
-- optional high-pass, then amplitude. Everything that varies while a note
-- plays is a 'Mod': 'amp' (the engine applies nothing else, velocity
-- included), 'pitch' in semitones added to the note, and 'cutoff' in octaves
-- above C4. Unison voices are spread across the stereo field by 'stereoWidth'.
data Patch = Patch
  { oscillators :: [Osc]
  , amp :: Mod
  , pitch :: Mod
  , cutoff :: Mod
  , resonance :: Double, highpass :: Double, stereoWidth :: Double
  } deriving (Eq, Show)

-- | How a note varies while it sounds, over its sounding time @u@ from 0 to 1
-- (held at 1 through the release). The engine knows nothing of steps or beats:
-- 'Cycles' counts whole cycles over the note.
data Contour
  = Flat Double
  | Breaks [(Double, Double)]   -- ^ piecewise-linear @(u, value)@
  | Cycles Wave Double          -- ^ a unit sine or square, this many cycles over the note
  | Contour :+. Contour
  | Contour :*. Contour
  | Sections [(Double, Double, Contour)] -- ^ local curves over half-open intervals, zero in gaps
  | Warp [ClockSegment] Contour -- ^ elapsed position to musical position
  deriving (Eq, Show)
infixl 6 :+.
infixl 7 :*.

-- | An invertible clock segment in normalized coordinates. Its speed is
-- log-linear, with total log change 'clockCurve' from its start to its end.
-- This is a physical interpolation description, not a score or beat unit.
data ClockSegment = ClockSegment
  { timeFrom :: Double, timeTo :: Double
  , positionFrom :: Double, positionTo :: Double, clockCurve :: Double }
  deriving (Eq, Show)

clockPosition :: [ClockSegment] -> Double -> Double
clockPosition [] u = u
clockPosition (seg:more) u
  | u > timeTo seg && not (null more) = clockPosition more u
  | otherwise =
      let fraction = max 0 (min 1 ((u - timeFrom seg) / (timeTo seg - timeFrom seg)))
          k = clockCurve seg
          position | fraction == 0 = 0
                   | fraction == 1 = 1
                   | k == 0 = fraction
                   | otherwise = negate (log1p (fraction * expm1 (negate k))) / k
      in positionFrom seg + (positionTo seg - positionFrom seg) * position

validClock :: [ClockSegment] -> Bool
validClock [] = False
validClock segments@(first:_) =
  timeFrom first == 0 && positionFrom first == 0
  && all valid segments && all joined (zip segments (drop 1 segments))
  && timeTo (last segments) == 1 && positionTo (last segments) == 1
  where
    valid s = all unitRange [timeFrom s,timeTo s,positionFrom s,positionTo s]
      && timeTo s > timeFrom s && positionTo s > positionFrom s
      && finite (clockCurve s) && finite (expm1 (negate (clockCurve s)))
    joined (a,b) = timeTo a == timeFrom b && positionTo a == positionFrom b

-- | 'pitchMod' is added to the pitch in octaves; 'loudness' multiplies the
-- amplitude. @Flat 0@ and @Flat 1@ mean "none", and take the plain path.
data Note = Note
  { start :: Double, hz :: Double, duration :: Double, sound :: Voice
  , velocity :: Double, gain :: Double, pan :: Double, send :: Double
  , pitchMod :: Contour, loudness :: Contour
  , notePart :: Maybe String -- ^ Stable source instrument; Nothing is the anonymous timeline lane.
  , noteChoked :: Maybe Double -- ^ Seconds after its start when another note ends it (an instrument's choke), over 'chokeTime'; 'Nothing' never.
  }
  deriving (Eq, Show)

-- | A note that doesn't vary.
note :: Double -> Double -> Double -> Voice -> Double -> Double -> Double -> Double -> Note
note t f d p v g pn s = Note t f d p v g pn s (Flat 0) (Flat 1) Nothing Nothing

-- | How long a choked note takes to fade: a hand on a cymbal, a finger stopping a string.
chokeTime :: Double
chokeTime = 0.02

-- | 1 until a note is choked, then a linear fade to 0 over 'chokeTime'.
chokedFade :: Maybe Double -> Double -> Double
chokedFade Nothing _ = 1
chokedFade (Just c) t | t <= c = 1
                      | otherwise = max 0 (1 - (t - c) / chokeTime)

contourAt :: Contour -> Double -> Double
contourAt c u = case c of
  Flat x -> x
  Warp clock curve -> contourAt curve (clockPosition clock u)
  Sections spans -> sectionAt spans
  Breaks ps -> breaksAt ps
  Cycles w n ->
    let phase = n * u
    in case w of
         SquareWave -> if phase - fromIntegral (floor phase :: Int) < 0.5 then 1 else -1
         _ -> sin (2 * pi * phase)
  a :+. b -> contourAt a u + contourAt b u
  a :*. b -> contourAt a u * contourAt b u
  where
    sectionAt [] = 0
    sectionAt ((a, b, curve) : more)
      | u < a = 0
      | u < b = contourAt curve ((u - a) / (b - a))
      | otherwise = sectionAt more
    breaksAt [] = 0
    breaksAt ((u0, y0) : more)
      | u <= u0 = y0
      | otherwise = go u0 y0 more
    go _ y [] = y
    go ua ya ((ub, yb) : later)
      | u <= ub = if ub == ua then yb else ya + (yb - ya) * (u - ua) / (ub - ua)
      | otherwise = go ub yb later

-- | Lower and upper bounds over the whole note, by interval arithmetic.
contourBounds :: Contour -> (Double, Double)
contourBounds c = case c of
  Flat x -> (x, x)
  Warp _ curve -> contourBounds curve
  Sections spans ->
    let bounds = [contourBounds curve | (_, _, curve) <- spans]
    in (minimum (0 : map fst bounds), maximum (0 : map snd bounds))
  Breaks [] -> (0, 0)
  Breaks ps -> (minimum (map snd ps), maximum (map snd ps))
  Cycles _ _ -> (-1, 1)
  a :+. b -> let (l1, h1) = contourBounds a; (l2, h2) = contourBounds b in (l1 + l2, h1 + h2)
  a :*. b -> let (l1, h1) = contourBounds a; (l2, h2) = contourBounds b
                 ps = [l1 * l2, l1 * h2, h1 * l2, h1 * h2]
             in (minimum ps, maximum ps)

validContour :: Contour -> Bool
validContour c = case c of
  Flat x -> finite x
  Warp clock curve -> validClock clock && validContour curve
  Sections spans -> and [prev <= a && a < b && unitRange b && validContour curve
                       | (prev, (a, b, curve)) <- zip (0 : [end | (_, end, _) <- spans]) spans]
  Breaks ps -> all (\(u, y) -> unitRange u && finite y) ps
  Cycles _ n -> finite n
  a :+. b -> validContour a && validContour b
  a :*. b -> validContour a && validContour b

data Timeline = Timeline { seconds :: Double, notes :: [Note] } deriving (Eq, Show)

finite, positive, nonNegative, unitRange :: Double -> Bool
finite x = not (isNaN x || isInfinite x)
positive x = finite x && x > 0
nonNegative x = finite x && x >= 0
unitRange x = nonNegative x && x <= 1

validPatch :: Patch -> Either String ()
validPatch p = do
  let oscOk (Osc _ st g u c) = finite st && nonNegative g && u >= 1 && nonNegative c
  unless (not (null (oscillators p)) && all oscOk (oscillators p))
    (Left "patch needs oscillators with nonnegative gain and spread, and unison >= 1")
  unless (all validMod [amp p, pitch p, cutoff p])
    (Left "patch modulations need finite values and positive times")
  unless (fst (modBounds (amp p)) >= 0) (Left "a patch's amplitude cannot go below 0")
  unless (nonNegative (resonance p) && resonance p < 1
          && nonNegative (highpass p) && unitRange (stereoWidth p))
    (Left "invalid patch filter or stereo settings")

-- Voices ----------------------------------------------------------------------

-- | A voice: an audio signal built from three sources and a few shapers, each
-- shaper acting on the voice inside it (see docs/2026-10-14-NEOMUSIC-VOICE.md). Sources sound
-- at unit amplitude, at the pitch that reaches them: the note's, raised by every
-- 'Bend' above. Inside a 'Bend', 'Key' is that raised pitch. A 'Classic' patch
-- is a named shorthand; its meaning is 'expandClassic'.
data Voice
  = Tone Wave                      -- ^ a band-limited sine, saw, square or triangle
  | Noise                          -- ^ white noise, the same for the same note
  | Plucked Double Double          -- ^ a plucked string: seconds to fall 60 dB, brightness 0..1
  | Gain Mod Voice                 -- ^ multiplied by a modulation
  | Bend Mod Voice                 -- ^ everything inside sounds this many semitones higher
  | Lowpass Mod Double Voice       -- ^ cutoff (octaves above C4) and resonance 0..1
  | Highpass Mod Voice             -- ^ cutoff (octaves above C4)
  | Bandpass Mod Double Voice      -- ^ centre (octaves above C4) and width in octaves; unity at the centre
  | Drive Mod Voice                -- ^ tanh saturation (0 leaves the signal unchanged; > 0 drives harder, normalised to +-1)
  | Unison Int Double Double Voice -- ^ n copies detuned across c cents in total, spread across stereo width w
  | Pan Mod Voice                  -- ^ stereo position, -1..1
  | Bus Voice                      -- ^ every note of the instrument, summed: shapers outside act on the sum
  | Voice :& Voice                 -- ^ mixed
  | Classic Patch                  -- ^ the subtractive voice: see 'expandClassic'
  | Sampled SampleSet              -- ^ recordings, chosen by pitch, velocity and take
  | Releases SampleSet             -- ^ the recordings that answer a note's end (@trigger=release@), played from note-off
  | Sung FilePath                  -- ^ a singing voice folder (@voice.wav@ + @voice.neomusic@), synthesized per phrase
  deriving (Eq, Show)
infixl 6 :&

-- | What a classic patch means: its oscillators (each a tone or noise, raised,
-- scaled and spread), mixed, low-passed, high-passed, then shaped by the
-- amplitude, all under the patch's pitch. The engine plays 'Classic' patches by
-- a faster route that a test holds to this expansion.
expandClassic :: Patch -> Voice
expandClassic p = bent (Gain (amp p) (withHighpass (Lowpass (cutoff p) (resonance p) mixed)))
  where
    bent v = if pitch p == K 0 then v else Bend (pitch p) v
    withHighpass v = if highpass p > 0 then Highpass (cutoffHz (highpass p)) v else v
    mixed = case map oscillator (oscillators p) of
      [] -> Gain (K 0) (Tone SineWave)
      vs -> foldr1 (:&) vs
    oscillator o = spread (scaled (raised (if wave o == NoiseWave then Noise else Tone (wave o))))
      where
        raised v = if semitones o == 0 then v else Bend (K (semitones o)) v
        scaled v = if oscGain o == 1 then v else Gain (K (oscGain o)) v
        spread v = if unison o == 1 then v else Unison (unison o) (detuneCents o) (stereoWidth p) v

-- | Whether a voice can play. The recordings inside it (the regions of a 'Sampled' or
-- 'Releases' set) are checked too.
validVoice :: Voice -> Either String ()
validVoice = validVoiceWith True

-- | 'validVoice', optionally leaving the recordings unchecked. Asset-free @check@ passes
-- 'False': its sets are empty placeholders for files it must not open, and the full
-- check would reject them as having no regions. Every shaper above them is still checked.
validVoiceWith :: Bool -> Voice -> Either String ()
validVoiceWith recordings voice = busShape voice >> case voice of
  Bus v -> validVoiceWith recordings v
  Tone w -> unless (w /= NoiseWave) (Left "noise is a source of its own, not a tone")
  Noise -> pure ()
  Plucked d b -> unless (positive d && unitRange b) (Left "a plucked string needs a positive decay and brightness within 0..1")
  Gain m v -> modOk m >> validVoiceWith recordings v
  Bend m v -> modOk m >> validVoiceWith recordings v
  Lowpass m r v -> do
    modOk m
    unless (nonNegative r && r < 1) (Left "resonance must be within 0..1 (below 1)")
    validVoiceWith recordings v
  Highpass m v -> modOk m >> validVoiceWith recordings v
  Bandpass m w v -> do
    modOk m
    unless (positive w) (Left "a band's width must be positive")
    validVoiceWith recordings v
  Drive m v -> do
    modOk m
    let (lo, _) = modBounds m
    unless (lo >= 0) (Left "drive must be nonnegative")
    validVoiceWith recordings v
  Unison n c w v -> do
    unless (n >= 1 && nonNegative c && unitRange w) (Left "unison needs at least 1 copy, a nonnegative detune and width within 0..1")
    validVoiceWith recordings v
  Pan m v -> do
    modOk m
    let (lo, hi) = modBounds m
    unless (lo >= -1 && hi <= 1) (Left "pan must stay within -1..1")
    validVoiceWith recordings v
  a :& b -> validVoiceWith recordings a >> validVoiceWith recordings b
  Classic p -> validPatch p
  Sampled set -> when recordings (recorded set)
  Releases set -> when recordings $ do
    unless (any regionRelease (setRegions set)) (Left (setPath set ++ ": no regions with trigger=release"))
    recorded set
  Sung dir -> when recordings $ unless (not (null dir)) (Left "sung voice path cannot be empty")
  where
    modOk m = unless (validMod m) (Left "voice modulations need finite values and positive times")
    recorded set = do
      unless (not (null (setRegions set))) (Left (setPath set ++ ": no regions"))
      forM_ (setRegions set) $ \r -> let recording = regionRecording r in
        unless (length (recordingAudio recording) `elem` [1, 2])
          (Left (recordingPath recording ++ ": a recording must be mono or stereo"))

-- | Whether a voice contains a 'Sung' source.
hasSung :: Voice -> Bool
hasSung voice = case voice of
  Sung _ -> True
  Gain _ v -> hasSung v
  Bend _ v -> hasSung v
  Lowpass _ _ v -> hasSung v
  Highpass _ v -> hasSung v
  Bandpass _ _ v -> hasSung v
  Drive _ v -> hasSung v
  Unison _ _ _ v -> hasSung v
  Pan _ v -> hasSung v
  Bus v -> hasSung v
  a :& b -> hasSung a || hasSung b
  _ -> False

-- | Whether a voice sums its instrument's notes somewhere ('Bus').
hasBus :: Voice -> Bool
hasBus voice = case voice of
  Bus _ -> True
  Gain _ v -> hasBus v
  Bend _ v -> hasBus v
  Lowpass _ _ v -> hasBus v
  Highpass _ v -> hasBus v
  Bandpass _ _ v -> hasBus v
  Drive _ v -> hasBus v
  Unison _ _ _ v -> hasBus v
  Pan _ v -> hasBus v
  a :& b -> hasBus a || hasBus b
  _ -> False

-- | The voices inside a sound's buses, in the order the engine meets them.
busInputs :: Voice -> [Voice]
busInputs voice = case voice of
  Bus v -> [v]
  Gain _ v -> busInputs v
  Lowpass _ _ v -> busInputs v
  Highpass _ v -> busInputs v
  Bandpass _ _ v -> busInputs v
  Drive _ v -> busInputs v
  Pan _ v -> busInputs v
  a :& b -> busInputs a ++ busInputs b
  _ -> []

-- | What may stand outside a bus. There the sound is the instrument's, not a
-- note's, so nothing can follow a note: gains, filters, drive and pan hold
-- constants, every source is inside a bus, and a bus holds no other bus.
busShape :: Voice -> Either String ()
busShape voice = when (hasBus voice) (go voice)
  where
    go v = case v of
      Bus x -> when (hasBus x) (Left "a bus cannot hold another bus")
      Gain m x -> steady m >> go x
      Lowpass m _ x -> steady m >> go x
      Highpass m x -> steady m >> go x
      Bandpass m _ x -> steady m >> go x
      Drive m x -> steady m >> go x
      Pan m x -> steady m >> go x
      a :& b -> go a >> go b
      Bend _ _ -> Left "a bend cannot hold a bus: bend the voice inside it"
      Unison _ _ _ _ -> Left "a unison cannot hold a bus: put the unison inside it"
      _ -> Left "in a sound with a bus, every source must be inside a bus"
    steady m = unless (noteFree m) (Left "outside a bus nothing follows a note: gains, filters, drive and pan there must be constants")
    noteFree m = case m of
      K _ -> True
      a :+ b -> noteFree a && noteFree b
      a :* b -> noteFree a && noteFree b
      _ -> False

-- | Legacy sound-shape heuristic, not pitch identity. Exporters use the
-- instrument's explicit declaration instead. This deliberately broad heuristic
-- considers noise unpitched, and so is everything under a
-- 'Bend' that starts away from 0 (a drop or sweep into the note); a vibrato
-- starts at 0, so it isn't.
percussive :: Voice -> Bool
percussive voice = case voice of
  Tone _ -> False
  Noise -> True
  Plucked _ _ -> False
  Bend m v -> modAt m (1 / 0) 1 0 0 /= 0 || percussive v
  Gain _ v -> percussive v
  Lowpass _ _ v -> percussive v
  Highpass _ v -> percussive v
  Bandpass _ _ v -> percussive v
  Drive _ v -> percussive v
  Unison _ _ _ v -> percussive v
  Pan _ v -> percussive v
  Bus v -> percussive v
  a :& b -> percussive a && percussive b
  Classic p -> percussive (expandClassic p)
  Sampled _ -> False
  Releases _ -> False
  Sung _ -> False

-- | How long a voice sounds after note-off. A gain that falls silent (its
-- envelope released) ends everything under it; otherwise the longest release
-- counts, and a plucked string rings out its own decay. A voice with nothing
-- to end it (a tone, noise or recording with no release above it) stops at
-- note-off, faded over 'declickTime' rather than cut on a click.
voiceTail :: Voice -> Double
voiceTail = max declickTime . ringing

-- | The fade given to a voice that has no release of its own.
declickTime :: Double
declickTime = 0.002

-- | How long a voice rings after note-off by itself; 0 means it has no release
-- and is faded out at note-off.
ringing :: Voice -> Double
ringing voice = case voice of
  Gain m v -> maybe (max (releaseOf m) (ringing v)) id (silentAfter m)
  Bend _ v -> ringing v
  Lowpass _ _ v -> ringing v
  Highpass _ v -> ringing v
  Bandpass _ _ v -> ringing v
  Drive _ v -> ringing v
  Unison _ _ _ v -> ringing v
  Pan _ v -> ringing v
  Bus v -> ringing v
  a :& b -> max (ringing a) (ringing b)
  Classic p -> releaseOf (amp p)
  Plucked decayTime _ -> decayTime
  -- What a release can play after note-off: its recording's whole length.
  Releases set -> maximum (0 : [recordingSeconds r | r <- setRegions set, regionRelease r])
  _ -> 0

-- | Seconds after note-off by which a modulation is certainly zero: a release
-- ends at its length, and a product is zero once either factor is. 'Nothing'
-- when it may keep sounding (or depends on when the note ends, as in 'Then').
silentAfter :: Mod -> Maybe Double
silentAfter m = case m of
  Release r _ -> Just r
  K 0 -> Just 0
  a :* b -> case (silentAfter a, silentAfter b) of
    (Just x, Just y) -> Just (min x y)
    (x, Nothing) -> x
    (Nothing, y) -> y
  a :+ b -> max <$> silentAfter a <*> silentAfter b
  _ -> Nothing

-- | 'ringing' for one note. It differs only for a one-shot recording, which
-- rings for what is left of it at the pitch the note plays it (a pitch that
-- falls during the note plays it longer).
noteRinging :: Int -> Note -> Double
noteRinging takeNumber v = go (noteOnFrequency v) falls (sound v)
  where
    gate = duration v
    vel = velocity v
    -- How far below its note-on pitch the note's own curve takes it, as a ratio.
    falls | pitchMod v == Flat 0 = 1
          | otherwise = 2 ** max 0 (contourAt (pitchMod v) 0 - fst (contourBounds (pitchMod v)))
    go f slow voice = case voice of
      Sampled set -> maximum (0 : [seconds' r f * slow - gate | r <- chooseRegions set takeNumber vel f, regionOneShot r])
      Gain m x -> maybe (max (releaseOf m) (go f slow x)) id (silentAfter m)
      Bend m x ->
        let at0 = evalPrepared (prepare gate vel m) 0 (keyOf f)
            lowest = fst (modBounds m)
            further = if isInfinite lowest then 0 else max 0 (at0 - lowest)
        in go (f * 2 ** (at0 / 12)) (slow * 2 ** (further / 12)) x
      Lowpass _ _ x -> go f slow x
      Highpass _ x -> go f slow x
      Bandpass _ _ x -> go f slow x
      Drive _ x -> go f slow x
      Unison n c _ x
        | n <= 1 -> go f slow x
        | otherwise -> maximum [go (f * 2 ** (c * (fromIntegral j / fromIntegral (n - 1) - 0.5) / 100 / 12)) slow x | j <- [0 .. n - 1]]
      Pan _ x -> go f slow x
      Bus x -> go f slow x
      a :& b -> max (go f slow a) (go f slow b)
      Classic p -> releaseOf (amp p)
      Plucked decayTime _ -> decayTime
      -- A release starts at note-off and plays its recording whole.
      Releases set -> maximum (0 : [seconds' r f | r <- chooseReleases set takeNumber vel f])
      _ -> 0
    seconds' r f = case regionFixed r of
      Just ratio -> recordingSeconds r / ratio
      Nothing -> recordingSeconds r * recordedPitch r / f

-- | 'voiceTail' for one note.
noteTail :: Int -> Note -> Double
noteTail takeNumber = max declickTime . noteRinging takeNumber

-- | 1 while a note sounds, then (only for a voice with no release) a linear
-- fade to 0 over 'declickTime' after note-off.
declick :: Bool -> Double -> Double -> Double
declick needed gate t
  | needed && t > gate = max 0 ((gate + declickTime - t) / declickTime)
  | otherwise = 1

-- Patches ---------------------------------------------------------------------

-- | Single saw, open filter, organ-like envelope: a starting point for record updates.
basicPatch :: Patch
basicPatch = Patch
  { oscillators = [Osc SawWave 0 1 1 0]
  , amp = Velocity :* adsr 0.005 0 1 0.05
  , pitch = K 0
  , cutoff = cutoffHz 20000, resonance = 0, highpass = 0, stereoWidth = 0 }

-- | Bright plucked saw; velocity opens the filter.
pluck :: Patch
pluck = basicPatch
  { oscillators = [Osc SawWave 0 1 3 14, Osc SquareWave 12 0.25 1 0]
  , amp = Velocity :* adsr 0.002 0.4 0 0.3
  , cutoff = filterCutoff 450 0.5 (adsr 0.001 0.2 0 0.2) 3.5 1.2, resonance = 0.3
  , stereoWidth = 0.6 }

-- | Seven detuned saws plus a sub-octave, slow attack, wide stereo.
supersaw :: Patch
supersaw = basicPatch
  { oscillators = [Osc SawWave 0 1 7 38, Osc SawWave (-12) 0.35 1 0]
  , amp = Velocity :* adsr 0.4 0.6 0.8 1.2
  , cutoff = filterCutoff 900 0.3 (adsr 0.5 1.5 0.4 1) 1.5 2, resonance = 0.15
  , stereoWidth = 1 }

-- | Two slowly beating saws over a sine sub, low-passed.
reeseBass :: Patch
reeseBass = basicPatch
  { oscillators = [Osc SawWave 0 1 2 22, Osc SineWave (-12) 0.8 1 0]
  , amp = Velocity :* adsr 0.005 0.3 0.8 0.08
  , cutoff = filterCutoff 160 0 (adsr 0.002 0.25 0 0.1) 2.5 1, resonance = 0.25
  , stereoWidth = 0.3 }

subBass :: Patch
subBass = basicPatch
  { oscillators = [Osc SineWave 0 1 1 0, Osc TriangleWave 0 0.12 1 0]
  , amp = Velocity :* adsr 0.01 0 1 0.1 }

-- | Sine with a fast pitch drop: tune the note to the body frequency (~40-60 Hz).
kick :: Patch
kick = basicPatch
  { oscillators = [Osc SineWave 0 1 1 0]
  , amp = Velocity :* adsr 0.001 0.35 0 0.05
  , pitch = Approach 36 0 (4.6 * 0.035) }

-- | Noise burst over a pitched triangle body.
snare :: Patch
snare = basicPatch
  { oscillators = [Osc NoiseWave 0 1 2 0, Osc TriangleWave 0 0.6 1 0]
  , amp = Velocity :* adsr 0.001 0.22 0 0.08
  , pitch = Approach 7 0 (4.6 * 0.03)
  , cutoff = cutoffHz 8000, highpass = 180, stereoWidth = 0.3 }

-- | Closed hi-hat: short high-passed noise (pitch is ignored).
hat :: Patch
hat = basicPatch
  { oscillators = [Osc NoiseWave 0 1 2 0]
  , amp = Velocity :* adsr 0.001 0.05 0 0.03
  , highpass = 7000, stereoWidth = 0.4 }

-- | Noise swell whose resonant filter sweeps up over about four seconds.
noiseSweep :: Patch
noiseSweep = basicPatch
  { oscillators = [Osc NoiseWave 0 1 2 0]
  , amp = Velocity :* adsr 3 0 1 0.3
  , cutoff = filterCutoff 250 0 (adsr 4 0 1 0.3) 5.5 0, resonance = 0.55
  , highpass = 120, stereoWidth = 1 }

sinePatch, sawPatch, squarePatch, pianoPatch :: Patch
sinePatch = basicPatch { oscillators = [Osc SineWave 0 1 1 0], amp = Velocity :* adsr 0.005 0 1 0.015 }
sawPatch = sinePatch { oscillators = [Osc SawWave 0 1 1 0] }
squarePatch = sinePatch { oscillators = [Osc SquareWave 0 1 1 0] }
-- A synthesized piano-like preset, not a sampled acoustic piano.
pianoPatch = basicPatch
  { oscillators = [Osc SineWave 0 1 1 0, Osc SineWave 12 0.35 1 0, Osc SineWave 19 0.12 1 0]
  , amp = Velocity :* adsr 0.002 1.2 0.15 0.15 }

-- Mixing ----------------------------------------------------------------------

-- | Stereo Freeverb on the send bus. 'wet' 1/3 is Freeverb's default level.
data Reverb = Reverb
  { roomSize :: Double, damping :: Double, width :: Double, wet :: Double, preDelay :: Double }
  deriving (Eq, Show)

-- | Render settings. With 'mixNormalize' the master is scaled so its peak is
-- 'mixPeak'; 'mixDrive' > 0 adds tanh saturation before that final scaling.
-- 'mixTail' seconds are appended after the last release, for reverb decay.
data Mix = Mix
  { mixRate :: Int, mixReverb :: Reverb, mixDrive :: Double
  , mixPeak :: Double, mixTail :: Double, mixNormalize :: Bool
  , mixRoom :: Maybe Room   -- ^ a recorded room, in place of the algorithmic reverb
  , mixBits :: Int }        -- ^ export depth, 16 or 24
  deriving (Eq, Show)

-- | A recorded room: the send bus is convolved with its impulse response,
-- normalised to unit energy per channel, so 'roomWet' is the room's level
-- against the sound sent to it.
data Room = Room { roomImpulse :: Recording, roomWet :: Double, roomPreDelay :: Double }
  deriving (Eq, Show)

noReverb :: Reverb
noReverb = Reverb 0.5 0.5 1 0 0

hall :: Reverb
hall = Reverb { roomSize = 0.85, damping = 0.4, width = 1, wet = 0.4, preDelay = 0.02 }

-- | The checks every mix must pass before rendering.
validMix :: Mix -> Either String ()
validMix = validMixWith True

-- | 'validMix', optionally leaving a recorded room's impulse response unchecked: asset-free
-- @check@ holds an empty placeholder there (see 'validVoiceWith'), while the room's wet and
-- pre-delay settings are still checked.
validMixWith :: Bool -> Mix -> Either String ()
validMixWith recordings mix = do
  let rv = mixReverb mix
  unless (mixRate mix >= 8000 && mixRate mix <= 192000) (Left "sample rate must be 8000..192000")
  unless (all unitRange [roomSize rv, damping rv, width rv]
          && nonNegative (wet rv) && nonNegative (preDelay rv))
    (Left "reverb room, damping and width must be within 0..1; wet and pre-delay nonnegative")
  unless (nonNegative (mixDrive mix) && nonNegative (mixTail mix) && mixPeak mix > 0 && mixPeak mix <= 1)
    (Left "mix drive and tail must be nonnegative and peak within (0, 1]")
  unless (mixBits mix `elem` [16, 24]) (Left "export depth must be 16 or 24 bits")
  case mixRoom mix of
    Nothing -> pure ()
    Just room -> do
      unless (wet rv == 0) (Left "a mix has one reverb: a recorded room or the algorithmic reverb, not both")
      unless (nonNegative (roomWet room) && nonNegative (roomPreDelay room)) (Left "room wet and pre-delay must be nonnegative")
      when recordings $ do
        unless (recordingFrames (roomImpulse room) > 0) (Left "a room's impulse response is empty")
        unless (length (recordingAudio (roomImpulse room)) `elem` [1, 2])
          (Left "a room's impulse response must be mono or stereo (convert others first, e.g. examples/neomusic/rooms/make-room.py)")

-- | Dry, normalised to a 0.8 peak, no tail.
defaultMix :: Int -> Mix
defaultMix rate = Mix rate noReverb 0 0.8 0 True Nothing 16


-- | Stereo render. Each note is synthesised only over its own span into
-- left/right/send buffers; the send bus feeds the reverb, then the master stage.
-- Notes may ring past the gate by their release time. Base pitches at or above
-- Nyquist are rejected.
-- | Synthesize a validated physical timeline, shared by legacy pieces and scores.
renderTimelineMix :: Mix -> Timeline -> Either String (VU.Vector Double, VU.Vector Double)
renderTimelineMix mix timeline = do
  (l, r, out) <- renderTimelinePremaster mix timeline
  pure (VU.map out l, VU.map out r)

-- | The mix before the master stage, and the master stage as a per-sample
-- function: @'renderTimelineMix'@ is @'VU.map'@ of it over both channels.
-- Export applies it while writing, so the mastered copy is never held.
renderTimelinePremaster :: Mix -> Timeline -> Either String (VU.Vector Double, VU.Vector Double, Double -> Double)
renderTimelinePremaster mix timeline = do
  plan <- planned mix timeline
  let (outL, outR) = mixNotes (reverbWet False mix plan) plan (plannedNotes plan)
  -- The master stage maps finite samples to finite samples, so checking its
  -- input is the same as checking its output.
  when (VU.any (not . finite) outL || VU.any (not . finite) outR) (Left "synthesis produced a nonfinite sample")
  pure (outL, outR, master mix outL outR)

-- | A timeline with 'renderTimelinePremaster''s checks done: its rate, its
-- length in samples, and every note with the seed and take it has in the whole
-- timeline, and the room at that rate. A mix and its stems share one, so they
-- see the same numbers and resample the room once.
data Planned = Planned
  { plannedRate :: Double, plannedFrames :: Int, plannedNotes :: [(Word32, Int, Note)]
  , plannedRoom :: Maybe [VU.Vector Double] }

planned :: Mix -> Timeline -> Either String Planned
planned mix (Timeline total ns) = do
  unless (nonNegative total) (Left "timeline length must be finite and nonnegative")
  forM_ ns $ \v -> do
    unless (nonNegative (start v) && positive (duration v) && positive (hz v)
            && unitRange (velocity v) && nonNegative (gain v) && nonNegative (send v)
            && finite (pan v) && abs (pan v) <= 1) (Left "invalid timeline note")
    unless (validContour (pitchMod v) && validContour (loudness v) && fst (contourBounds (loudness v)) >= 0)
      (Left "invalid note curve")
    unless (maybe True nonNegative (noteChoked v)) (Left "a note cannot be choked before it starts")
    validVoice (sound v)
    when (hasSung (sound v)) (Left "sung voice must be synthesized before rendering (use neomusic render or NeoMusic.Voice.synthesizeTimeline)")
  let rate = mixRate mix
      fr = fromIntegral rate :: Double
  validMix mix
  let highest v = hz v * 2 ** max 0 (snd (contourBounds (pitchMod v)))
  unless (all ((< fr / 2) . highest) ns) (Left "pitch reaches Nyquist frequency")
  let takes = takeNumbers ns
      end = maximum (total : [start v + duration v + noteTail k v | (k, v) <- zip takes ns]) + mixTail mix
  unless (finite (end * fr) && end * fr < fromIntegral (maxBound :: Int))
    (Left "rendered sample count exceeds platform range")
  sampleCoverage (\v -> showFFloat (Just 3) (start v) " s") ns
  pure (Planned fr (ceiling (end * fr)) (zip3 [1 ..] takes ns) (roomAt fr <$> mixRoom mix))

-- | Every note of a sampled instrument must have a recording that answers it.
-- A note with none is an error, never a silent gap: the message has one line
-- for each instrument and key, with the first note it happens on (@place@ says
-- where that note is: a time here, a bar where the caller knows the meter) and
-- the keys the map does cover.
--
-- This needs the maps but no audio, so it can run before anything is
-- synthesized. 'planned' runs it for every render; @neomusic@ also runs it
-- before a sung line is sent to the singer and in @check --assets@, so a score
-- that cannot finish rendering stops at once.
sampleCoverage :: (Note -> String) -> [Note] -> Either String ()
sampleCoverage place ns = case M.elems firsts of
  [] -> Right ()
  missing -> Left (intercalate "\n" (map snd (sortOn fst missing)))
  where
    -- Keyed by map, instrument and key; the earliest note wins.
    firsts = M.fromListWith (\new old -> if fst new < fst old then new else old)
      [ ((setPath set, notePart v, key), (start v, line set v key))
      | (k, v) <- zip (takeNumbers ns) ns
      , (set, f) <- reaching (duration v) (velocity v) (noteOnFrequency v) (sound v)
      , null (chooseRegions set k (velocity v) f)
      , let key = round (69 + 12 * logBase 2 (f / 440)) :: Int ]
    line set v key =
      setPath set ++ ": nothing recorded for key " ++ show key ++ " at velocity "
        ++ show (max 1 (round (velocity v * 127)) :: Int)
        ++ " (" ++ keyName key ++ "; first in " ++ maybe "" (++ ", ") (notePart v) ++ place v ++ "; " ++ covered set key ++ ")"
    covered set key = case [regionKeys r | r <- setRegions set, not (regionRelease r)] of
      [] -> "the map has no regions"
      ranges
        | key < lo || key > hi -> "the map's keys are " ++ show lo ++ " to " ++ show hi
        | otherwise -> "no region of the map takes that key at that velocity and take"
        where lo = minimum (map fst ranges)
              hi = maximum (map snd ranges)

-- | A MIDI key as a note name, middle C being C4.
keyName :: Int -> String
keyName key = ["C","C#","D","D#","E","F","F#","G","G#","A","A#","B"] !! (key `mod` 12) ++ show (key `div` 12 - 1)

-- | The mix's reverb as a function of its send bus, when it has one. A stereo
-- room's two channels share each block's transforms ('roomReverbPaired') when
-- @paired@: the same convolution to rounding, in half the transforms, for
-- stems, where a mix's own arithmetic need not be kept.
reverbWet :: Bool -> Mix -> Planned -> Maybe (VU.Vector Double -> (VU.Vector Double, VU.Vector Double))
reverbWet paired mix plan
  | not reverbOn = Nothing
  | otherwise = Just $ case mixRoom mix of
      Nothing -> freeverb (plannedRate plan) rv
      Just room -> (if paired then roomReverbPaired else roomReverb) (plannedRate plan) room (maybe [] id (plannedRoom plan))
  where
    rv = mixReverb mix
    reverbOn = wet rv > 0 || maybe False ((> 0) . roomWet) (mixRoom mix)

-- | Numbered notes into the planned stereo mix, with its reverb.
mixNotes :: Maybe (VU.Vector Double -> (VU.Vector Double, VU.Vector Double)) -> Planned -> [(Word32, Int, Note)]
         -> (VU.Vector Double, VU.Vector Double)
mixNotes reverb plan numbered = runST $ do
  let fr = plannedRate plan
      len = plannedFrames plan
  left <- MV.replicate len 0
  right <- MV.replicate len 0
  sends <- MV.replicate len 0
  forM_ numbered $ \(seed, k, v) -> unless (hasBus (sound v)) (renderNote fr seed k v left right sends)
  forM_ (busGroups numbered) $ \notesOfBus -> renderBus fr notesOfBus left right sends
  sendBus <- VU.unsafeFreeze sends
  -- The wet signal is added into the dry buffers in place. Nothing sent, nothing wet.
  case reverb of
    Just toWet | not (VU.all (== 0) sendBus) -> do
      let (wetL, wetR) = toWet sendBus
      forM_ [0 .. len - 1] $ \i -> do
        addTo left i (VU.unsafeIndex wetL i)
        addTo right i (VU.unsafeIndex wetR i)
    _ -> pure ()
  (,) <$> VU.unsafeFreeze left <*> VU.unsafeFreeze right

-- | The part a note belongs to, as 'partStems' names its stem: the
-- instrument's name, and @""@ for a note with none.
partStemName :: Note -> String
partStemName = maybe "" id . notePart

-- | The premaster mix one part at a time, in the order the parts first play:
-- each part's notes with its share of the reverb. Added together, the stems
-- are the premaster mix (to rounding, and exactly unless two parts share a
-- driven bus): notes keep the numbers, and so the noise and takes, they have
-- in the whole timeline. Each stem exists only while its consumer holds it,
-- so the parts can be measured one at a time. The checks are the caller's, as
-- for the whole mix.
partStems :: Mix -> Timeline -> Either String [(String, VU.Vector Double, VU.Vector Double)]
partStems mix timeline = do
  plan <- planned mix timeline
  let reverb = reverbWet True mix plan
      names = foldr (\(_, _, v) seen -> partStemName v : filter (/= partStemName v) seen) [] (plannedNotes plan)
      stems [] = []
      stems (name : more) =
        let (l, r) = mixNotes reverb plan [x | x@(_, _, v) <- plannedNotes plan, partStemName v == name]
        in (name, l, r) : stems more
  pure (stems names)

-- | A seamless loop of the score's own length: everything that rings past its
-- last beat (releases and the room) is added to the start instead of being cut
-- off, and the result is mastered as a whole. 'loopWrapped' is how many
-- seconds went around, and 'loopEdgeDb' the RMS level in dBFS of the loop's
-- first and last second as mastered, which a listener hears joined.
data Loop = Loop
  { loopLeft :: VU.Vector Double, loopRight :: VU.Vector Double
  , loopSeconds :: Double, loopWrapped :: Double, loopEdgeDb :: (Double, Double) }
  deriving (Eq, Show)

-- | The room is given the whole ring it needs; otherwise its end would be
-- lost rather than wrapped.
loopTimeline :: Mix -> Timeline -> Either String Loop
loopTimeline mix timeline = do
  let room = maybe 0 (\r -> fromIntegral (recordingFrames (roomImpulse r)) / recordingRate (roomImpulse r)) (mixRoom mix)
  (l, r, _) <- renderTimelinePremaster mix {mixTail = max (mixTail mix) room} timeline
  let fr = mixRate mix
      n = round (seconds timeline * fromIntegral fr) :: Int
  unless (n > 0 && n <= VU.length l) (Left "a loop needs a score at least one sample long")
  let around v = VU.generate n (\i -> sum [VU.unsafeIndex v j | j <- [i, i + n .. VU.length v - 1]])
      out = master mix l' r'
      l' = around l
      r' = around r
      ml = VU.map out l'
      mr = VU.map out r'
      -- Both channels together, as mastered, over the loop's first and last second (the
      -- whole loop if shorter).
      second = min n fr
      level from = 10 * logBase 10 ((VU.sum (VU.map (^ (2 :: Int)) (VU.slice from second ml))
                                     + VU.sum (VU.map (^ (2 :: Int)) (VU.slice from second mr))) / fromIntegral (2 * second))
  pure (Loop ml mr (fromIntegral n / fromIntegral fr)
             (fromIntegral (VU.length l - n) / fromIntegral fr) (level 0, level (n - second)))

type Buffer s = MV.MVector s Double

addTo :: Buffer s -> Int -> Double -> ST s ()
addTo buf i x = MV.unsafeModify buf (+ x) i
{-# INLINE addTo #-}

-- | Equal-power pan gains, normalised so the centre is unity on both sides.
panGains :: Double -> (Double, Double)
panGains x = (sqrt 2 * cos a, sqrt 2 * sin a) where a = (x + 1) * pi / 4

sampleRange :: Double -> Int -> Double -> Double -> (Int, Int)
sampleRange fr len t0 t1 = (max 0 (ceiling (t0 * fr)), min len (ceiling (t1 * fr)))

-- | A classic patch takes the fast path; any other voice, the general one.
renderNote :: Double -> Word32 -> Int -> Note -> Buffer s -> Buffer s -> Buffer s -> ST s ()
renderNote fr seed takeNumber v = case sound v of
  Classic p -> renderSynth fr seed v p
  voice -> renderVoice fr seed takeNumber v voice

-- | Each instrument and pitch has its own take sequence, ordered by onset
-- (input order breaks ties). Unlabelled timeline notes share an anonymous lane.
-- Mix settings and instrument order never identify a lane.
takeNumbers :: [Note] -> [Int]
takeNumbers ns = map snd (sortOn fst (snd (foldl count (M.empty, []) (sortOn (start . snd) (zip [0 :: Int ..] ns)))))
  where
    count (seen, acc) (i, v) =
      let key = (notePart v, round (12 * logBase 2 (noteOnFrequency v / 440)) :: Int)
          k = M.findWithDefault 0 key seen
      in (M.insert key (k + 1) seen, (i, k) : acc)

-- | The frequency a note sounds at the instant it starts: its pitch curve's
-- value at 0, not just its base pitch. Rendering chooses recordings at this
-- frequency, so validation must check the same one.
noteOnFrequency :: Note -> Double
noteOnFrequency v
  | pitchMod v == Flat 0 = hz v
  | otherwise = hz v * 2 ** contourAt (pitchMod v) 0

-- | Every 'Sampled' instrument in a voice, with the frequency reaching it at
-- note-on (through the bends and unison copies above it). 'Releases' are not
-- listed: a note may have no release recorded for it.
reaching :: Double -> Double -> Double -> Voice -> [(SampleSet, Double)]
reaching gate vel = go
  where
    go f voice = case voice of
      Sampled set -> [(set, f)]
      Gain _ v -> go f v
      Bend m v -> go (f * 2 ** (evalPrepared (prepare gate vel m) 0 (keyOf f) / 12)) v
      Lowpass _ _ v -> go f v
      Highpass _ v -> go f v
      Bandpass _ _ v -> go f v
      Drive _ v -> go f v
      Unison n c _ v
        | n <= 1 -> go f v
        | otherwise -> concat [go (f * 2 ** (c * (fromIntegral j / fromIntegral (n - 1) - 0.5) / 100 / 12)) v | j <- [0 .. n - 1]]
      Pan _ v -> go f v
      Bus v -> go f v
      a :& b -> go f a ++ go f b
      _ -> []

renderSynth :: Double -> Word32 -> Note -> Patch -> Buffer s -> Buffer s -> Buffer s -> ST s ()
renderSynth fr seed v p left right sends = do
  let voices =
        [ ((waveCode (wave o), 2 ** ((semitones o + detuneCents o * (x - 0.5) / 100) / 12)
          , oscGain o / sqrt (fromIntegral (unison o)), vl, vr), phase0)
        | o <- oscillators p
        , j <- [0 .. unison o - 1]
        , let x = if unison o == 1 then 0.5 else fromIntegral j / fromIntegral (unison o - 1) :: Double
              (vl, vr) = panGains (stereoWidth p * (2 * x - 1))
              phase0 = if unison o == 1 then 0 else wrap (fromIntegral j * 0.618034 + 0.1)
        ]
      table = VU.fromList (map fst voices)
      nv = VU.length table
  phases <- VU.thaw (VU.fromList (map snd voices))
  -- A choke ends the note early, faded over 'chokeTime'.
  let cut = maybe id (\c -> min (start v + c + chokeTime)) (noteChoked v)
      (i0, i1) = sampleRange fr (MV.length left) (start v) (cut (start v + duration v + voiceTail (Classic p)))
      (gl, gr) = panGains (pan v)
      -- The patch's modulations, compiled for this note's note-off and velocity.
      ampAt = compileMod (duration v) (velocity v) (amp p)
      pitchAt = compileMod (duration v) (velocity v) (pitch p)
      cutoffAt = compileMod (duration v) (velocity v) (cutoff p)
      patchPitchMoves = pitch p /= K 0
      pitchKeyed = usesKey (pitch p)
      keyed = usesKey (amp p) || usesKey (cutoff p)
      -- Skipped only when the cutoff is a constant at or above 0.45 x the rate.
      lowpassOn = case cutoff p of
        K c -> 261.63 * 2 ** c < 0.45 * fr
        _ -> True
      fade t = chokedFade (noteChoked v) t * declick (releaseOf (amp p) == 0) (duration v) t
      pitchCurved = pitchMod v /= Flat 0
      kq = max 0.05 (sqrt 2 * (1 - resonance p))
      hpG = tan (pi * min (0.45 * fr) (highpass p) / fr)
      oscillate !j !f0 !accL !accR !rng
        | j >= nv = pure (accL, accR, rng)
        | otherwise = do
            let (code, mult, g, vl, vr) = VU.unsafeIndex table j
                dt = min 0.49 (f0 * mult / fr)
                rng' = if code == 4 then xorshift rng else rng
            ph <- MV.unsafeRead phases j
            let s = oscSample code ph dt rng'
            MV.unsafeWrite phases j (wrap (ph + dt))
            oscillate (j + 1) f0 (accL + g * vl * s) (accR + g * vr * s) rng'
      go !i !l1 !l2 !r1 !r2 !h1 !h2 !h3 !h4 !rng
        | i >= i1 = pure ()
        | otherwise = do
            let t = fromIntegral i / fr - start v
                u = max 0 (min 1 (t / duration v))
                -- The score's pitch first, then the patch's (whose Key is the score's pitch).
                scored
                  | not pitchCurved = hz v
                  | otherwise = hz v * 2 ** contourAt (pitchMod v) u
                freqNow
                  | not patchPitchMoves = scored
                  | otherwise = scored * 2 ** (pitchAt t (if pitchKeyed then logBase 2 (scored / 261.63) else 0) / 12)
                key = if keyed then logBase 2 (freqNow / 261.63) else 0
            (oscL, oscR, rng') <- oscillate 0 freqNow 0 0 rng
            let fc = 261.63 * 2 ** cutoffAt t key
                lpG = tan (pi * min (0.45 * fr) fc / fr)
                (lowL, l1', l2') = if lowpassOn then lowpass lpG kq oscL l1 l2 else (oscL, l1, l2)
                (lowR, r1', r2') = if lowpassOn then lowpass lpG kq oscR r1 r2 else (oscR, r1, r2)
                (outL, h1', h2') = if highpass p > 0 then highpassed hpG lowL h1 h2 else (lowL, h1, h2)
                (outR, h3', h4') = if highpass p > 0 then highpassed hpG lowR h3 h4 else (lowR, h3, h4)
                e = fade t * if loudness v == Flat 1 then gain v * ampAt t key
                                 else gain v * contourAt (loudness v) u * ampAt t key
                yl = e * gl * outL
                yr = e * gr * outR
            addTo left i yl
            addTo right i yr
            addTo sends i (send v * (yl + yr) / 2)
            go (i + 1) l1' l2' r1' r2' h1' h2' h3' h4' rng'
  go i0 0 0 0 0 0 0 0 0 (noteSeed seed)

-- | The note's own noise generator state, never 0.
noteSeed :: Word32 -> Word32
noteSeed seed = let s0 = (seed * 2654435761) `xor` 0x9E3779B9 in if s0 == 0 then 1 else s0


-- The general voice ----------------------------------------------------------

-- | A voice compiled for one note: modulations prepared for its note-off and
-- velocity, constants folded, unison copies laid out, and every source and
-- filter given its own state.
data Node s
  = NTone !Int !(MV.MVector s Double)                 -- wave code, phase
  | NNoise !(MV.MVector s Word32)                     -- the note's generator, shared in tree order
  | NString !(PluckedString s)
  | NScale !Double !Double (Node s)                   -- constant gains, left and right
  | NGain !Prepared !Bool (Node s)                    -- modulation, follows the key?
  | NRaise !Double (Node s)                           -- a constant bend, as a frequency ratio
  | NBend !Prepared !Bool (Node s)
  | NFilter !Int !Coefficient !Double !Bool !(MV.MVector s Double) (Node s)  -- low/high/band, cutoff, k, mono, state
  | NDrive !Prepared !Bool !Bool !(MV.MVector s Double) (Node s)  -- amount, follows the key?, mono?, the last input each side
  | NPan !Prepared !Bool (Node s)
  | NAdd (Node s) (Node s)
  | NSampled ![Playing s] !Bool                       -- the regions playing, mono?
  | NInput !(VU.Vector Double) !(VU.Vector Double) !(MV.MVector s Int)  -- a bus's summed notes, and how far in

-- | One recording playing: its channels, how far to move per sample per Hz
-- reaching it, its gain and loop, when it starts ('Nothing' with the note, or
-- a number of seconds after note-on for a release), and the playback position.
data Playing s = Playing
  { playChannels :: [VU.Vector Float], playStep :: !Double, playGain :: !Double
  , playLoop :: !(Maybe (Int, Int)), playSustainLoop :: !Bool, playPosition :: !(MV.MVector s Double)
  , playAt :: !(Maybe Double) }
-- | A filter's cutoff: fixed (its tan-warped gain, computed once) or moving.
data Coefficient = Fixed !Double | Moving !Prepared !Bool

-- | One output on both sides: the mono parts are filtered once.
monoNode :: Node s -> Bool
monoNode node = case node of
  NScale l r c -> l == r && monoNode c
  NGain _ _ c -> monoNode c
  NRaise _ c -> monoNode c
  NBend _ _ c -> monoNode c
  NFilter _ _ _ mono _ _ -> mono
  NDrive _ _ mono _ _ -> mono
  NPan _ _ _ -> False
  NAdd a b -> monoNode a && monoNode b
  NSampled _ mono -> mono
  NInput _ _ _ -> False
  _ -> True

constantOf :: Prepared -> Maybe Double
constantOf p = case p of
  PK x -> Just x
  PAdd a b -> (+) <$> constantOf a <*> constantOf b
  PMul a b -> (*) <$> constantOf a <*> constantOf b
  _ -> Nothing

keyOf :: Double -> Double
keyOf f = logBase 2 (f / 261.63)
{-# INLINE keyOf #-}

-- | The state of a plucked string (Karplus-Strong): a delay line one period
-- long that grows if the pitch falls, its write count, the excitation, and
-- the loop settings for the last frequency (frequency, delay, loop filter,
-- loop gain).
data PluckedString s = PluckedString
  { stringLine :: STRef s (MV.MVector s Double)
  , stringCount :: MV.MVector s Int
  , stringBurst :: VU.Vector Double
  , stringLoop :: MV.MVector s Double
  , stringDecay :: Double, stringBrightness :: Double }

-- | The excitation: one period of the note's noise, smoothed by the
-- brightness, without its mean, at unit peak.
newString :: Double -> Word32 -> Double -> Double -> Double -> ST s (PluckedString s)
newString fr seed f0 decay brightness = do
  let size = max 2 (round (fr / f0)) :: Int
      c = 0.1 + 0.9 * brightness
      raw = take size (drop 1 (iterate xorshift seed))
      smoothed = drop 1 (scanl (\e r -> e + c * ((fromIntegral r / 2147483647.5 - 1) - e)) 0 raw)
      mean = sum smoothed / fromIntegral size
      centred = map (subtract mean) smoothed
      peak = maximum (map abs centred)
      burst = VU.fromList (map (/ (if peak > 0 then peak else 1)) centred)
  line <- MV.replicate (2 * size + 8) 0
  lineRef <- newSTRef line
  count <- MV.replicate 1 0
  loop <- MV.replicate 4 0
  pure (PluckedString lineRef count burst loop decay brightness)

-- | One sample of a plucked string at frequency @f@. The loop is the delay, a
-- linear interpolation, and a two-point loss filter @(1-s) + s z^-1@. The
-- brightness sets @s@ (0.5 at 0, none at 1), lowered where needed so the
-- fundamental can still ring for the whole decay; the loop gain then makes
-- the fundamental fall exactly 60 dB in the decay.
stepString :: Double -> PluckedString s -> Double -> ST s Double
stepString fr st f = do
  n <- MV.unsafeRead (stringCount st) 0
  lastF <- MV.unsafeRead (stringLoop st) 0
  when (f /= lastF) $ do
    let w = 2 * pi * f / fr
        target = 10 ** (-3 / (f * stringDecay st))
        cw = 1 - cos w
        q = (1 - target * target) / (2 * cw)
        sMax = if q >= 0.25 then 0.5 else (1 - sqrt (1 - 4 * q)) / 2
        s = min (0.5 * (1 - stringBrightness st)) sMax
        d = max 1 (fr / f - s)
        a = wrap (negate d)
        lossH = sqrt (1 - 2 * s * (1 - s) * cw)
        lossI = sqrt (1 - 2 * a * (1 - a) * cw)
        rho = min 1 (target / (lossH * lossI))
    MV.unsafeWrite (stringLoop st) 0 f
    MV.unsafeWrite (stringLoop st) 1 d
    MV.unsafeWrite (stringLoop st) 2 s
    MV.unsafeWrite (stringLoop st) 3 rho
  d <- MV.unsafeRead (stringLoop st) 1
  s <- MV.unsafeRead (stringLoop st) 2
  rho <- MV.unsafeRead (stringLoop st) 3
  line0 <- readSTRef (stringLine st)
  line <- if ceiling d + 3 < MV.length line0 then pure line0 else do
    let cap0 = MV.length line0
        cap = 2 * (ceiling d + 3)
    grown <- MV.replicate cap 0
    forM_ [max 0 (n - cap0) .. n - 1] $ \k -> MV.unsafeRead line0 (k `mod` cap0) >>= MV.unsafeWrite grown (k `mod` cap)
    writeSTRef (stringLine st) grown
    pure grown
  let cap = MV.length line
      pos = fromIntegral n - d
      k0 = floor pos :: Int
      a = pos - fromIntegral k0
      at k = if k < 0 then pure 0 else MV.unsafeRead line (k `mod` cap)
  ym <- at (k0 - 1)
  y0 <- at k0
  y1 <- at (k0 + 1)
  let here = (1 - a) * y0 + a * y1
      before = (1 - a) * ym + a * y0
      burst = stringBurst st
      x = if n < VU.length burst then VU.unsafeIndex burst n else 0
      out = x + rho * ((1 - s) * here + s * before)
  MV.unsafeWrite line (n `mod` cap) out
  MV.unsafeWrite (stringCount st) 0 (n + 1)
  pure out

-- | Compile a voice for one note: @gate@ and @vel@ are its note-off and
-- velocity, @f0@ the frequency reaching this part at note-on, @phase@ the
-- starting phase (spread by unison copies), @seeds@ counts the strings.
compileVoice :: Double -> Double -> Double -> Word32 -> Int -> MV.MVector s Word32 -> STRef s Word32
             -> ST s (Node s) -> Double -> Double -> Voice -> ST s (Node s)
compileVoice fr gate vel seed takeNumber rng seeds onBus = build
  where
    prep = prepare gate vel
    build !phase !f0 voice = case voice of
      Tone w -> NTone (waveCode w) <$> MV.replicate 1 phase
      Noise -> pure (NNoise rng)
      Plucked d b -> do
        k <- readSTRef seeds
        writeSTRef seeds (k + 1)
        NString <$> newString fr (noteSeed (seed * 7919 + k * 104729)) f0 d b
      Gain m v -> let p = prep m in case constantOf p of
        Just g -> NScale g g <$> build phase f0 v
        Nothing -> NGain p (usesKey m) <$> build phase f0 v
      Bend m v -> let p = prep m in case constantOf p of
        Just x -> let r = 2 ** (x / 12) in NRaise r <$> build phase (f0 * r) v
        Nothing -> NBend p (usesKey m) <$> build phase (f0 * 2 ** (evalPrepared p 0 (keyOf f0) / 12)) v
      Lowpass m r v -> case constantOf (prep m) of
        Just c | 261.63 * 2 ** c >= 0.45 * fr -> build phase f0 v   -- at or above 0.45 x the rate: passes everything
        _ -> filterNode 0 m (max 0.05 (sqrt 2 * (1 - r))) phase f0 v
      Highpass m v -> filterNode 1 m (sqrt 2) phase f0 v
      Bandpass m w v -> filterNode 2 m ((2 ** w - 1) / sqrt (2 ** w)) phase f0 v
      Drive m v -> let p = prep m in case constantOf p of
        Just d | d <= 1e-9 -> build phase f0 v
        _ -> do
          child <- build phase f0 v
          state <- MV.replicate 2 0
          pure (NDrive p (usesKey m) (monoNode child) state child)
      Unison n c w v
        | n <= 1 -> build phase f0 v
        | otherwise -> foldr1 NAdd <$> mapM copy [0 .. n - 1]
        where
          copy j = do
            let x = fromIntegral j / fromIntegral (n - 1) :: Double
                r = 2 ** (c * (x - 0.5) / 100 / 12)
                (vl, vr) = if w == 0 then (1, 1) else panGains (w * (2 * x - 1))
                scale = 1 / sqrt (fromIntegral n)
            NRaise r . NScale (scale * vl) (scale * vr) <$> build (wrap (phase + fromIntegral j * 0.618034 + 0.1)) (f0 * r) v
      Pan m v -> NPan (prep m) (usesKey m) <$> build phase f0 v
      Bus _ -> onBus
      a :& b -> NAdd <$> build phase f0 a <*> build phase f0 b
      Classic p -> build phase f0 (expandClassic p)
      Sampled set -> do
        playing <- forM (chooseRegions set takeNumber vel f0) $ \r -> start f0 r (regionGain r) Nothing
        pure (NSampled playing (all ((== 1) . length . playChannels) playing))
      -- A release plays from note-off, and the longer its note was held the
      -- quieter it is (rt_decay, in dB a second).
      Releases set -> do
        playing <- forM (chooseReleases set takeNumber vel f0) $ \r ->
          start f0 r (regionGain r * 10 ** negate (regionDecay r * gate / 20)) (Just gate)
        pure (NSampled playing (all ((== 1) . length . playChannels) playing))
      Sung _ -> pure (NScale 0 0 (NNoise rng))
    start f0 r level at = do
      position <- MV.replicate 1 0
      let recording = regionRecording r
          -- Per sample per Hz: a region that follows the key is at its own
          -- speed at its recorded pitch; a fixed one, at the note's pitch.
          step = case regionFixed r of
            Nothing -> recordingRate recording / (fr * recordedPitch r)
            Just ratio -> ratio * recordingRate recording / (fr * f0)
      pure (Playing (take 2 (recordingAudio recording)) step level (regionLoop r) (regionSustainLoop r) position at)
    filterNode kind m k phase f0 v = do
      child <- build phase f0 v
      state <- MV.replicate 4 0
      let p = prep m
          coefficient = maybe (Moving p (usesKey m)) (Fixed . cutoffGain fr) (constantOf p)
      pure (NFilter kind coefficient k (monoNode child) state child)

-- | A cutoff in octaves above C4 as the filter's warped gain, at most 0.45 x the rate.
cutoffGain :: Double -> Double -> Double
cutoffGain fr octaves = tan (pi * min (0.45 * fr) (261.63 * 2 ** octaves) / fr)

-- | One stereo sample of a compiled voice at @t@ seconds since note-on, with
-- frequency @f@ reaching it.
stepVoice :: Double -> Double -> Node s -> Double -> Double -> ST s (Double, Double)
stepVoice fr gate = go
  where
    modNow p keyed t f = evalPrepared p t (if keyed then keyOf f else 0)
    go node !t !f = case node of
      NTone code phase -> do
        ph <- MV.unsafeRead phase 0
        let dt = min 0.49 (f / fr)
            x = oscSample code ph dt 0
        MV.unsafeWrite phase 0 (wrap (ph + dt))
        pure (x, x)
      NNoise rng -> do
        r <- MV.unsafeRead rng 0
        let r' = xorshift r
            x = fromIntegral r' / 2147483647.5 - 1
        MV.unsafeWrite rng 0 r'
        pure (x, x)
      NString st -> do
        x <- stepString fr st f
        pure (x, x)
      NScale l r c -> do
        (a, b) <- go c t f
        pure (l * a, r * b)
      NGain p keyed c -> do
        (a, b) <- go c t f
        let g = modNow p keyed t f
        pure (g * a, g * b)
      NRaise r c -> go c t (f * r)
      NBend p keyed c -> go c t (f * 2 ** (modNow p keyed t f / 12))
      NFilter kind coefficient k mono state c -> do
        (a, b) <- go c t f
        let g = case coefficient of
              Fixed x -> x
              Moving p keyed -> cutoffGain fr (modNow p keyed t f)
        ya <- filterStep kind g k state 0 a
        if mono then pure (ya, ya) else do
          yb <- filterStep kind g k state 2 b
          pure (ya, yb)
      NDrive p keyed mono state c -> do
        (a, b) <- go c t f
        let d = modNow p keyed t f
        ya <- driveStep d state 0 a
        if mono then pure (ya, ya) else do
          yb <- driveStep d state 1 b
          pure (ya, yb)
      NPan p keyed c -> do
        (a, b) <- go c t f
        let (gl, gr) = panGains (max (-1) (min 1 (modNow p keyed t f)))
        pure (gl * a, gr * b)
      NAdd x y -> do
        (a, b) <- go x t f
        (c, d) <- go y t f
        pure (a + c, b + d)
      NSampled playing _ -> foldPlaying playing t f 0 0
      NInput l r position -> do
        i <- MV.unsafeRead position 0
        MV.unsafeWrite position 0 (i + 1)
        pure (if i < VU.length l then (VU.unsafeIndex l i, VU.unsafeIndex r i) else (0, 0))
    foldPlaying [] _ _ !l !r = pure (l, r)
    foldPlaying (p : ps) t f !l !r = do
      (a, b) <- playStepAt gate p t f
      foldPlaying ps t f (l + a) (r + b)

-- | One sample of a recording, read between frames by a cubic (Catmull-Rom)
-- through the four nearest, then moved on in proportion to the pitch reaching
-- it. Past its end it is silent; inside a loop it wraps (a sustain loop only
-- until note-off).
playStepAt :: Double -> Playing s -> Double -> Double -> ST s (Double, Double)
playStepAt gate p t f
  -- Not started: a release waits for note-off. (A note's first sample can fall a
  -- few ulps before its onset, so only a release is held back, and only by more than that.)
  | Just at <- playAt p, t < at - 1e-9 = pure (0, 0)
playStepAt gate p t f = do
  pos <- MV.unsafeRead (playPosition p) 0
  case playChannels p of
    [] -> pure (0, 0)
    channels@(first : _) -> do
      let frames = VU.length first
          -- A note inside its loop never runs off the end: a loop may end on
          -- the last frame, and the position wraps below instead.
          looping = case playLoop p of
            Just _ -> not (playSustainLoop p) || t < gate
            Nothing -> False
      if pos >= fromIntegral (frames - 1) && not looping then pure (0, 0) else do
        let i = floor pos :: Int
            x = pos - fromIntegral i
            at ch k = realToFrac (VU.unsafeIndex ch (max 0 (min (frames - 1) k))) :: Double
            sampleOf ch =
              let y0 = at ch (i - 1); y1 = at ch i; y2 = at ch (i + 1); y3 = at ch (i + 2)
                  c1 = 0.5 * (y2 - y0)
                  c2 = y0 - 2.5 * y1 + 2 * y2 - 0.5 * y3
                  c3 = 0.5 * (y3 - y0) + 1.5 * (y1 - y2)
              in ((c3 * x + c2) * x + c1) * x + y1
            g = playGain p
            (l, r) = case channels of
              [mono] -> let y = sampleOf mono in (y, y)
              (a : b : _) -> (sampleOf a, sampleOf b)
            moved = pos + f * playStep p
            next = case playLoop p of
              Just (s0, e0) | moved >= fromIntegral (e0 + 1), not (playSustainLoop p) || t < gate ->
                moved - fromIntegral (e0 - s0 + 1)
              _ -> moved
        MV.unsafeWrite (playPosition p) 0 next
        pure (g * l, g * r)

-- | One sample of the saturation @tanh (d x) / tanh d@. A waveshaper makes
-- harmonics without limit, and those above half the sample rate would fold
-- back as tones that belong to no note. So this is the curve's mean over the
-- step from the last input to this one, by its antiderivative
-- @log (cosh (d x)) / (d tanh d)@, which removes most of that folding for
-- half a sample of delay.
driveStep :: Double -> MV.MVector s Double -> Int -> Double -> ST s Double
driveStep d state at x
  | d <= 1e-9 = MV.unsafeWrite state at x >> pure x
  | otherwise = do
      x0 <- MV.unsafeRead state at
      MV.unsafeWrite state at x
      let scale = tanh d
          dx = x - x0
          logCosh u' = let u = abs u' in
            if u < 0.01 then let u2 = u * u in u2 / 2 - u2 * u2 / 12 + u2 * u2 * u2 / 45
            else u + log1p (exp (-2 * u)) - log 2
      pure $ if abs dx < 1e-6 then tanh (d * 0.5 * (x + x0)) / scale
             else (logCosh (d * x) - logCosh (d * x0)) / (d * scale * dx)

filterStep :: Int -> Double -> Double -> MV.MVector s Double -> Int -> Double -> ST s Double
filterStep kind g k state at x = do
  ic1 <- MV.unsafeRead state at
  ic2 <- MV.unsafeRead state (at + 1)
  let (band, low, s1, s2) = svf g k x ic1 ic2
  MV.unsafeWrite state at s1
  MV.unsafeWrite state (at + 1) s2
  pure $ case kind of
    0 -> low
    1 -> x - k * band - low
    _ -> k * band
{-# INLINE filterStep #-}

renderVoice :: Double -> Word32 -> Int -> Note -> Voice -> Buffer s -> Buffer s -> Buffer s -> ST s ()
renderVoice fr seed takeNumber v voice left right sends = renderVoiceTo fr seed takeNumber v voice left right (Just sends)

-- | A note into the mix (with its gain, pan and send), or, with no send
-- buffer, into a bus: its voice and loudness only, since the instrument's
-- gain, pan and send belong to the bus.
renderVoiceTo :: Double -> Word32 -> Int -> Note -> Voice -> Buffer s -> Buffer s -> Maybe (Buffer s) -> ST s ()
renderVoiceTo fr seed takeNumber v voice left right sends = do
  rng <- MV.replicate 1 (noteSeed seed)
  seeds <- newSTRef 0
  let curved = pitchMod v /= Flat 0
      freqAt u = if curved then hz v * 2 ** contourAt (pitchMod v) u else hz v
      rings = noteRinging takeNumber v {sound = voice}
      silent = NScale 0 0 (NNoise rng)
  node <- compileVoice fr (duration v) (velocity v) seed takeNumber rng seeds (pure silent) 0 (noteOnFrequency v) voice
  -- A choke ends the note early, faded over 'chokeTime'.
  let cut = maybe id (\c -> min (start v + c + chokeTime)) (noteChoked v)
      (i0, i1) = sampleRange fr (MV.length left) (start v) (cut (start v + duration v + max declickTime rings))
      fade t = chokedFade (noteChoked v) t * declick (rings == 0) (duration v) t
      (gl, gr) = maybe (1, 1) (const (panGains (pan v))) sends
      level = maybe 1 (const (gain v)) sends
      go !i
        | i >= i1 = pure ()
        | otherwise = do
            let t = fromIntegral i / fr - start v
                u = max 0 (min 1 (t / duration v))
            (a, b) <- stepVoice fr (duration v) node t (freqAt u)
            let e = fade t * if loudness v == Flat 1 then level else level * contourAt (loudness v) u
                yl = e * gl * a
                yr = e * gr * b
            addTo left i yl
            addTo right i yr
            case sends of
              Just bus -> addTo bus i (send v * (yl + yr) / 2)
              Nothing -> pure ()
            go (i + 1)
  go i0

-- | The notes that share a bus, in the order their first notes come: those of
-- one sound with a 'Bus' at one gain, pan and send, which is an instrument.
busGroups :: [(Word32, Int, Note)] -> [[(Word32, Int, Note)]]
busGroups numbered = map (reverse . snd) (reverse (foldl place [] [x | x@(_, _, v) <- numbered, hasBus (sound v)]))
  where
    place groups x@(_, _, v) = case break (\(first, _) -> same first v) groups of
      (before, (first, xs) : after) -> before ++ (first, x : xs) : after
      (_, []) -> (v, [x]) : groups
    same a b = gain a == gain b && pan a == pan b && send a == send b && sound a == sound b

-- | One bus. The voice inside each 'Bus' is rendered for every note into one
-- stereo sum, the shapers outside run once over those sums to the end of the
-- mix (so a filter rings out), and the instrument's gain, pan and send apply
-- to the result as they would to a note.
renderBus :: Double -> [(Word32, Int, Note)] -> Buffer s -> Buffer s -> Buffer s -> ST s ()
renderBus _ [] _ _ _ = pure ()
renderBus fr notesOfBus@((_, _, first) : _) left right sends = do
  let len = MV.length left
      voice = sound first
      (i0, i1) = sampleRange fr len (minimum [start v | (_, _, v) <- notesOfBus])
                   (maximum [start v + duration v + noteTail k v | (_, k, v) <- notesOfBus])
      shift = fromIntegral i0 / fr
  inputs <- forM (busInputs voice) $ \inner -> do
    l <- MV.replicate (max 0 (i1 - i0)) 0
    r <- MV.replicate (max 0 (i1 - i0)) 0
    forM_ notesOfBus $ \(seed, k, v) -> renderVoiceTo fr seed k v {start = max 0 (start v - shift)} inner l r Nothing
    (,) <$> VU.unsafeFreeze l <*> VU.unsafeFreeze r
  pending <- newSTRef inputs
  rng <- MV.replicate 1 0
  seeds <- newSTRef 0
  let nextInput = do
        rest <- readSTRef pending
        case rest of
          (l, r) : more -> writeSTRef pending more >> (NInput l r <$> MV.replicate 1 0)
          [] -> pure (NScale 0 0 (NNoise rng))
  node <- compileVoice fr (1 / 0) 0 0 0 rng seeds nextInput 0 261.63 voice
  let (gl, gr) = panGains (pan first)
      go !i
        | i >= len = pure ()
        | otherwise = do
            (a, b) <- stepVoice fr (1 / 0) node (fromIntegral (i - i0) / fr) 261.63
            let yl = gain first * gl * a
                yr = gain first * gr * b
            addTo left i yl
            addTo right i yr
            addTo sends i (send first * (yl + yr) / 2)
            go (i + 1)
  go i0

wrap :: Double -> Double
wrap x = x - fromIntegral (floor x :: Int)
{-# INLINE wrap #-}

waveCode :: Wave -> Int
waveCode w = case w of
  SineWave -> 0
  SawWave -> 1
  SquareWave -> 2
  TriangleWave -> 3
  NoiseWave -> 4

xorshift :: Word32 -> Word32
xorshift x0 = x3
  where
    x1 = x0 `xor` (x0 `shiftL` 13)
    x2 = x1 `xor` (x1 `shiftR` 17)
    x3 = x2 `xor` (x2 `shiftL` 5)

-- | Band-limited step correction for saw/square discontinuities.
polyBlep :: Double -> Double -> Double
polyBlep t dt
  | t < dt = let x = t / dt in x + x - x * x - 1
  | t > 1 - dt = let x = (t - 1) / dt in x * x + x + x + 1
  | otherwise = 0
{-# INLINE polyBlep #-}

oscSample :: Int -> Double -> Double -> Word32 -> Double
oscSample code ph dt rng = case code of
  0 -> sin (2 * pi * ph)
  1 -> 2 * ph - 1 - polyBlep ph dt
  2 -> (if ph < 0.5 then 1 else -1) + polyBlep ph dt - polyBlep (wrap (ph + 0.5)) dt
  3 -> 4 * abs (ph - 0.5) - 1
  _ -> fromIntegral rng / 2147483647.5 - 1
{-# INLINE oscSample #-}

-- | Topology-preserving state-variable filter (Simper): returns band, low and new state.
svf :: Double -> Double -> Double -> Double -> Double -> (Double, Double, Double, Double)
svf g k x ic1 ic2 = (v1, v2, 2 * v1 - ic1, 2 * v2 - ic2)
  where
    a1 = 1 / (1 + g * (g + k))
    a2 = g * a1
    a3 = g * a2
    v3 = x - ic2
    v1 = a1 * ic1 + a2 * v3
    v2 = ic2 + a2 * ic1 + a3 * v3
{-# INLINE svf #-}

lowpass :: Double -> Double -> Double -> Double -> Double -> (Double, Double, Double)
lowpass g k x ic1 ic2 = let (_, low, s1, s2) = svf g k x ic1 ic2 in (low, s1, s2)
{-# INLINE lowpass #-}

highpassed :: Double -> Double -> Double -> Double -> (Double, Double, Double)
highpassed g x ic1 ic2 =
  let k = sqrt 2
      (band, low, s1, s2) = svf g k x ic1 ic2
  in (x - k * band - low, s1, s2)
{-# INLINE highpassed #-}

-- | Freeverb: eight parallel damped combs into four series allpasses per
-- channel, the right channel's delays offset by 23 samples for width.
freeverb :: Double -> Reverb -> VU.Vector Double -> (VU.Vector Double, VU.Vector Double)
freeverb fr rv input = runST $ do
  -- One pass over the input for both channels; each comb and allpass keeps
  -- only its delay line. Same arithmetic, in the same order, as 'comb' and
  -- 'allpass' applied to whole vectors.
  let n = VU.length input
      line size = (,,) size <$> MV.replicate size 0 <*> MV.replicate 1 (0 :: Int)
      newChannel offset = (,)
        <$> mapM (\c -> (,) <$> line (tuned (c + offset)) <*> MV.replicate 1 0)
                 [1116, 1188, 1277, 1356, 1422, 1491, 1557, 1617]
        <*> mapM (\a -> line (tuned (a + offset))) [556, 441, 341, 225]
      advance (size, _, ix) idx = MV.unsafeWrite ix 0 (if idx + 1 == size then 0 else idx + 1)
      stepComb x (l@(_, buf, ix), st) = do
        idx <- MV.unsafeRead ix 0
        store <- MV.unsafeRead st 0
        y <- MV.unsafeRead buf idx
        let store' = y * (1 - damp) + store * damp
        MV.unsafeWrite buf idx (x + store' * feedback)
        MV.unsafeWrite st 0 store'
        advance l idx
        pure y
      stepAllpass x l@(_, buf, ix) = do
        idx <- MV.unsafeRead ix 0
        y <- MV.unsafeRead buf idx
        MV.unsafeWrite buf idx (x + y * 0.5)
        advance l idx
        pure (y - x)
      step (combs, alls) x = do
        ys <- mapM (stepComb x) combs
        foldM stepAllpass (foldr1 (+) ys) alls
  left <- newChannel 0
  right <- newChannel 23
  wl <- MV.new n
  wr <- MV.new n
  forM_ [0 .. n - 1] $ \i -> do
    let x = if i >= delaySamples then 0.015 * VU.unsafeIndex input (i - delaySamples) else 0
    a <- step left x
    b <- step right x
    MV.unsafeWrite wl i (a * wet1 + b * wet2)
    MV.unsafeWrite wr i (b * wet1 + a * wet2)
  (,) <$> VU.unsafeFreeze wl <*> VU.unsafeFreeze wr
  where
    delaySamples = round (preDelay rv * fr) :: Int
    tuned :: Int -> Int
    tuned x = max 1 (round (fromIntegral x * fr / 44100))
    feedback = roomSize rv * 0.28 + 0.7
    damp = damping rv * 0.4
    wet1 = 3 * wet rv * (width rv / 2 + 0.5)
    wet2 = 3 * wet rv * ((1 - width rv) / 2)

-- | A recorded room at a sample rate: its impulse response, resampled if
-- needed, each channel at unit energy (a mono response is one channel).
roomAt :: Double -> Room -> [VU.Vector Double]
roomAt fr room = [unitEnergy (resampled (VU.map realToFrac ch)) | ch <- take 2 (recordingAudio impulse)]
  where
    impulse = roomImpulse room
    ratio = recordingRate impulse / fr
    resampled ch = if ratio == 1 then ch else resample ratio ch
    unitEnergy ch = let e = VU.sum (VU.map (^ (2 :: Int)) ch) in if e > 0 then VU.map (/ sqrt e) ch else ch

-- | A recorded room: the send bus, delayed, convolved with the response
-- ('roomAt' at the same rate; a mono response feeds both sides), scaled by
-- the room's wet.
roomReverb :: Double -> Room -> [VU.Vector Double] -> VU.Vector Double -> (VU.Vector Double, VU.Vector Double)
roomReverb fr room responses input = (side 0, side (min 1 (length responses - 1)))
  where
    delay = round (roomPreDelay room * fr) :: Int
    delayed = if delay == 0 then input else VU.generate (VU.length input) $ \i -> if i >= delay then VU.unsafeIndex input (i - delay) else 0
    side c = VU.map (* roomWet room) (VU.take (VU.length input) (convolve delayed (responses !! c)))

-- | 'roomReverb' for a stereo response by 'convolveTwo'. A mono response is
-- convolved twice over, as before.
roomReverbPaired :: Double -> Room -> [VU.Vector Double] -> VU.Vector Double -> (VU.Vector Double, VU.Vector Double)
roomReverbPaired fr room responses input = case responses of
  [a, b] -> let (ya, yb) = convolveTwo delayed a b
            in (scaled ya, scaled yb)
  _ -> roomReverb fr room responses input
  where
    delay = round (roomPreDelay room * fr) :: Int
    delayed = if delay == 0 then input else VU.generate (VU.length input) $ \i -> if i >= delay then VU.unsafeIndex input (i - delay) else 0
    scaled = VU.map (* roomWet room) . VU.take (VU.length input)

-- | One signal convolved with two responses: 'convolve' on each, to rounding,
-- in half the transforms. Each block is transformed once, multiplied by the
-- first response plus @i@ times the second, and transformed back once: since
-- both results are real, they are that inverse transform's real and imaginary
-- parts.
convolveTwo :: VU.Vector Double -> VU.Vector Double -> VU.Vector Double -> (VU.Vector Double, VU.Vector Double)
convolveTwo xs ha hb
  | VU.null xs || VU.null ha || VU.null hb =
      let zeros = VU.replicate (max 0 (VU.length xs + max (VU.length ha) (VU.length hb) - 1)) 0 in (zeros, zeros)
  | otherwise = runST $ do
      let m = max (VU.length ha) (VU.length hb)
          size = until (>= 2 * m) (* 2) (4096 :: Int)
          block = size - m + 1
          total = VU.length xs + m - 1
          padded h = h VU.++ VU.replicate (size - VU.length h) 0
          spectrum h = do
            re <- VU.thaw (padded h)
            im <- MV.replicate size 0
            fft False re im
            (,) <$> VU.freeze re <*> VU.freeze im
      (aR, aI) <- spectrum ha
      (bR, bI) <- spectrum hb
      outA <- MV.replicate total 0
      outB <- MV.replicate total 0
      xr <- MV.new size
      xi <- MV.new size
      forM_ [0, block .. VU.length xs - 1] $ \from -> do
        let count = min block (VU.length xs - from)
        unless (VU.all (== 0) (VU.slice from count xs)) $ do
          forM_ [0 .. size - 1] $ \i -> do
            MV.unsafeWrite xr i (if i < count then VU.unsafeIndex xs (from + i) else 0)
            MV.unsafeWrite xi i 0
          fft False xr xi
          -- X times (Ha + i Hb).
          forM_ [0 .. size - 1] $ \i -> do
            a <- MV.unsafeRead xr i
            b <- MV.unsafeRead xi i
            let c = VU.unsafeIndex aR i - VU.unsafeIndex bI i
                d = VU.unsafeIndex aI i + VU.unsafeIndex bR i
            MV.unsafeWrite xr i (a * c - b * d)
            MV.unsafeWrite xi i (a * d + b * c)
          fft True xr xi
          forM_ [0 .. min size (total - from) - 1] $ \i -> do
            y <- MV.unsafeRead xr i
            z <- MV.unsafeRead xi i
            MV.unsafeModify outA (+ y) (from + i)
            MV.unsafeModify outB (+ z) (from + i)
      (,) <$> VU.unsafeFreeze outA <*> VU.unsafeFreeze outB

-- | A response at another rate, by windowed-sinc interpolation (Blackman, 16
-- zero crossings each side), low-passed below the lower Nyquist frequency, so
-- nothing folds back when the rate drops. @ratio@ is the source rate over the
-- target rate.
resample :: Double -> VU.Vector Double -> VU.Vector Double
resample ratio ch = VU.generate frames $ \k ->
  let centre = fromIntegral k * ratio
      i0 = floor centre - reach
      tap j =
        let d = centre - fromIntegral j
            x = d * cut
            sinc = if abs x < 1e-12 then 1 else sin (pi * x) / (pi * x)
            w = let p = d / (fromIntegral reach + 1) in if abs p >= 1 then 0 else 0.42 + 0.5 * cos (pi * p) + 0.08 * cos (2 * pi * p)
        in if j < 0 || j >= VU.length ch then 0 else cut * sinc * w * VU.unsafeIndex ch j
  in sum [tap j | j <- [i0 .. i0 + 2 * reach + 1]]
  where
    frames = max 1 (floor (fromIntegral (VU.length ch - 1) / ratio) + 1)
    cut = min 1 (1 / ratio)                         -- cutoff, as a fraction of the source Nyquist
    reach = ceiling (16 / cut) :: Int

-- | Linear convolution by overlapping FFT blocks (exact up to rounding).
convolve :: VU.Vector Double -> VU.Vector Double -> VU.Vector Double
convolve xs h
  | VU.null xs || VU.null h = VU.replicate (max 0 (VU.length xs + VU.length h - 1)) 0
  | otherwise = runST $ do
      let m = VU.length h
          size = until (>= 2 * m) (* 2) (4096 :: Int)
          block = size - m + 1
          total = VU.length xs + m - 1
      out <- MV.replicate total 0
      hr <- VU.thaw (h VU.++ VU.replicate (size - m) 0)
      hi <- MV.replicate size 0
      fft False hr hi
      spectrumR <- VU.freeze hr
      spectrumI <- VU.freeze hi
      xr <- MV.new size
      xi <- MV.new size
      forM_ [0, block .. VU.length xs - 1] $ \from -> do
        let count = min block (VU.length xs - from)
        -- A block of silence contributes nothing: its transforms are skipped.
        unless (VU.all (== 0) (VU.slice from count xs)) $ do
          forM_ [0 .. size - 1] $ \i -> do
            MV.unsafeWrite xr i (if i < count then VU.unsafeIndex xs (from + i) else 0)
            MV.unsafeWrite xi i 0
          fft False xr xi
          forM_ [0 .. size - 1] $ \i -> do
            a <- MV.unsafeRead xr i
            b <- MV.unsafeRead xi i
            let c = VU.unsafeIndex spectrumR i
                d = VU.unsafeIndex spectrumI i
            MV.unsafeWrite xr i (a * c - b * d)
            MV.unsafeWrite xi i (a * d + b * c)
          fft True xr xi
          forM_ [0 .. min size (total - from) - 1] $ \i -> MV.unsafeRead xr i >>= \y -> MV.unsafeModify out (+ y) (from + i)
      VU.unsafeFreeze out

-- | In-place radix-2 FFT of a power-of-two length (the inverse scaled by 1/n).
fft :: Bool -> MV.MVector s Double -> MV.MVector s Double -> ST s ()
fft inverse re im = do
  let n = MV.length re
      levels = countTrailingZeros n
      reverseBits x = foldl (\acc b -> (acc `shiftL` 1) .|. ((x `shiftR` b) .&. 1)) 0 [0 .. levels - 1]
      sign = if inverse then 1 else -1
      twiddles = VU.generate (n `div` 2) $ \k -> 2 * pi * fromIntegral k / fromIntegral n :: Double
      cosines = VU.map cos twiddles
      sines = VU.map ((* sign) . sin) twiddles
  forM_ [0 .. n - 1] $ \i -> do
    let j = reverseBits i
    when (j > i) $ do
      MV.unsafeSwap re i j
      MV.unsafeSwap im i j
  let stage size = when (size <= n) $ do
        let half = size `div` 2
            stride = n `div` size
        forM_ [0, size .. n - 1] $ \from -> forM_ [0 .. half - 1] $ \k -> do
          let wr = VU.unsafeIndex cosines (k * stride)
              wi = VU.unsafeIndex sines (k * stride)
              a = from + k
              b = a + half
          br <- MV.unsafeRead re b
          bi <- MV.unsafeRead im b
          ar <- MV.unsafeRead re a
          ai <- MV.unsafeRead im a
          let tr = br * wr - bi * wi
              ti = br * wi + bi * wr
          MV.unsafeWrite re a (ar + tr)
          MV.unsafeWrite im a (ai + ti)
          MV.unsafeWrite re b (ar - tr)
          MV.unsafeWrite im b (ai - ti)
        stage (size * 2)
  stage 2
  when inverse $ forM_ [0 .. n - 1] $ \i -> do
    MV.unsafeModify re (/ fromIntegral n) i
    MV.unsafeModify im (/ fromIntegral n) i

master :: Mix -> VU.Vector Double -> VU.Vector Double -> Double -> Double
master mix l r
  | not (mixNormalize mix) = saturate
  | peakIn == 0 = id
  | otherwise = scaled
  where
    peakOf = VU.foldl' (\m x -> max m (abs x)) 0
    d = mixDrive mix
    saturate x = if d > 0 then tanh (d * x) / tanh d else x
    peakIn = max (peakOf l) (peakOf r)
    scaled x = mixPeak mix * saturate (x / peakIn)

-- Export ----------------------------------------------------------------------

-- | Interleaved little-endian 16-bit PCM WAV, one vector per channel.
pcmWav :: FilePath -> Int -> [VU.Vector Double] -> IO ()
pcmWav = pcmWavBits 16

-- | Interleaved little-endian PCM WAV at 16 or 24 bits, without dither.
pcmWavBits :: Int -> FilePath -> Int -> [VU.Vector Double] -> IO ()
pcmWavBits = pcmWavWith NoDither

-- | How samples are reduced to 16 bits. 24-bit export is never dithered.
data Dither
  = NoDither
  | Tpdf Word64  -- ^ triangular (TPDF) dither of +/-1 LSB from a seeded
                 -- generator, so the same seed gives byte-identical files
  deriving (Eq, Show)

-- | The dither used by 'writeTimelineMix': TPDF with a fixed seed.
defaultDither :: Dither
defaultDither = Tpdf 0x6e656f6d75736963

-- | TPDF noise in (-1, 1) LSB for sample index @i@: the sum of two uniform
-- values from a stateless SplitMix64 hash, so it is pure and reproducible.
tpdfNoise :: Word64 -> Int -> Double
tpdfNoise seed i = uniform (2 * fromIntegral i) + uniform (2 * fromIntegral i + 1) - 1
  where
    uniform k = fromIntegral (mix64 (seed + k * 0x9e3779b97f4a7c15) `shiftR` 11) / 9007199254740992
    mix64 z0 = let z1 = (z0 `xor` (z0 `shiftR` 30)) * 0xbf58476d1ce4e5b9
                   z2 = (z1 `xor` (z1 `shiftR` 27)) * 0x94d049bb133111eb
               in z2 `xor` (z2 `shiftR` 31)

-- | Interleaved little-endian PCM WAV at 16 or 24 bits; 16-bit samples get
-- the given dither.
pcmWavWith :: Dither -> Int -> FilePath -> Int -> [VU.Vector Double] -> IO ()
pcmWavWith dither bits path rate channels = do
  let frames = if null channels then 0 else minimum (map VU.length channels)
      sampleAt c = VU.unsafeIndex (channels !! c)
  checkWav bits (length channels) frames
  withBinaryFile path WriteMode $ \h -> pcmWavStream dither bits rate (length channels) frames sampleAt h

checkWav :: Int -> Int -> Int -> IO ()
checkWav bits chans frames = do
  when (bits `notElem` [16, 24]) (ioError (userError "WAV export supports 16 or 24 bits"))
  when (toInteger frames * toInteger chans * toInteger (bits `div` 8) > 4294967259)
    (ioError (userError "audio exceeds RIFF WAV size limit"))

-- | Stream a WAV to a handle: @sampleAt channel frame@ gives each sample, so
-- the encoded file is produced in chunks and never held whole. 16-bit
-- samples get the given dither, indexed by interleaved sample number.
pcmWavStream :: Dither -> Int -> Int -> Int -> Int -> (Int -> Int -> Double) -> Handle -> IO ()
pcmWavStream dither bits rate chans frames sampleAt h = do
  checkWav bits chans frames
  let bytesPer = bits `div` 8
      size = toInteger frames * toInteger chans * toInteger bytesPer
      header = string8 "RIFF" <> word32LE (fromInteger (36 + size)) <> string8 "WAVEfmt "
        <> word32LE 16 <> word16LE 1 <> word16LE (fromIntegral chans) <> word32LE (fromIntegral rate)
        <> word32LE (fromIntegral (rate * chans * bytesPer)) <> word16LE (fromIntegral (chans * bytesPer))
        <> word16LE (fromIntegral bits) <> string8 "data" <> word32LE (fromInteger size)
      clamp x = max (-1) (min 1 x)
      noise = case dither of
        NoDither -> const 0
        Tpdf seed -> tpdfNoise seed
      pcm k x
        | bits == 16 = int16LE (fromIntegral (max (-32767) (min 32767 (round (clamp x * 32767 + noise k) :: Int))) :: Int16)
        | otherwise = let v = round (clamp x * 8388607) :: Int
                          u = if v < 0 then v + 16777216 else v
                      in word8 (fromIntegral (u .&. 255)) <> word8 (fromIntegral ((u `shiftR` 8) .&. 255)) <> word8 (fromIntegral (u `shiftR` 16))
      frame i = mconcat [ pcm (i * chans + c) (sampleAt c i) | c <- [0 .. chans - 1] ]
  hSetBinaryMode h True
  hSetBuffering h (BlockBuffering (Just 65536))
  hPutBuilder h header
  -- One builder per block of frames keeps each chunk small.
  forM_ [0, 4096 .. frames - 1] $ \from ->
    hPutBuilder h (foldMap frame [from .. min frames (from + 4096) - 1])

-- | Stereo timeline export for the unitless score API.
-- 16-bit output gets 'defaultDither'.
writeTimelineMix :: FilePath -> Mix -> Timeline -> IO ()
writeTimelineMix = writeTimelineMixWith defaultDither

writeTimelineMixWith :: Dither -> FilePath -> Mix -> Timeline -> IO ()
writeTimelineMixWith dither = writeTimelineMixEncoded dither 2

-- | Export with a dither and an MP3 VBR quality (0 best .. 9 smallest).
-- The master stage is applied as samples are written, and encoded formats
-- are piped to ffmpeg.
writeTimelineMixEncoded :: Dither -> Int -> FilePath -> Mix -> Timeline -> IO ()
writeTimelineMixEncoded dither mp3Quality path mix timeline = do
  (l, r, out) <- either (ioError . userError) pure (renderTimelinePremaster mix timeline)
  let chans = [l, r]
      sampleAt c i = out (VU.unsafeIndex (chans !! c) i)
      frames = min (VU.length l) (VU.length r)
  checkWav (mixBits mix) 2 frames
  exportStreamWith mp3Quality path (pcmWavStream dither (mixBits mix) (mixRate mix) 2 frames sampleAt)

-- | 'loopTimeline' written like 'writeTimelineMixEncoded'.
writeTimelineLoop :: Dither -> Int -> FilePath -> Mix -> Timeline -> IO Loop
writeTimelineLoop dither mp3Quality path mix timeline = do
  loop <- either (ioError . userError) pure (loopTimeline mix timeline)
  let chans = [loopLeft loop, loopRight loop]
      sampleAt c i = VU.unsafeIndex (chans !! c) i
  exportStreamWith mp3Quality path (pcmWavStream dither (mixBits mix) (mixRate mix) 2 (VU.length (loopLeft loop)) sampleAt)
  pure loop

-- | Write a WAV stream to @path@: directly for .wav, otherwise through
-- ffmpeg's standard input (no temporary file).
exportStream :: FilePath -> (Handle -> IO ()) -> IO ()
exportStream = exportStreamWith 2

-- | 'exportStream' with an MP3 VBR quality.
exportStreamWith :: Int -> FilePath -> (Handle -> IO ()) -> IO ()
exportStreamWith mp3Quality path writeTo = case takeExtension path of
  ".wav" -> withBinaryFile path WriteMode writeTo
  extension | Just codec <- encoderArgs mp3Quality extension -> do
    executable <- findExecutable "ffmpeg"
    ffmpeg <- maybe (ioError (userError (extension ++ " export requires ffmpeg on PATH"))) pure executable
    let args = ["-v", "error", "-y", "-f", "wav", "-i", "pipe:0"] ++ codec ++ [path]
    (Just stdin', _, _, handle) <- createProcess (proc ffmpeg args) {std_in = CreatePipe}
    writeTo stdin'
    hClose stdin'
    code <- waitForProcess handle
    when (code /= ExitSuccess) (ioError (userError ("ffmpeg failed (" ++ show code ++ ") writing " ++ path)))
  _ -> ioError (userError ("supported extensions: " ++ unwords audioExtensions))



-- | Process arguments are passed directly (no shell interpolation); existing
-- outputs are replaced.
exportAs :: FilePath -> (FilePath -> IO ()) -> IO ()
exportAs = exportAsWith 2

-- | Output extensions audio export accepts.
audioExtensions :: [String]
audioExtensions = [".wav", ".mp3", ".flac", ".ogg", ".opus", ".m4a"]

-- | ffmpeg codec arguments for an output extension, given the MP3 VBR
-- quality; 'Nothing' for WAV (written natively) or unknown extensions.
encoderArgs :: Int -> String -> Maybe [String]
encoderArgs mp3Quality extension = case extension of
  ".mp3" -> Just ["-codec:a", "libmp3lame", "-q:a", show mp3Quality]
  ".flac" -> Just []
  ".ogg" -> Just ["-codec:a", "libvorbis", "-q:a", "6"]
  ".opus" -> Just ["-codec:a", "libopus", "-b:a", "160k"]
  ".m4a" -> Just ["-codec:a", "aac", "-b:a", "256k"]
  _ -> Nothing

-- | 'exportAs' with an MP3 VBR quality.
exportAsWith :: Int -> FilePath -> (FilePath -> IO ()) -> IO ()
exportAsWith mp3Quality path writeTo = case takeExtension path of
  ".wav" -> writeTo path
  extension | Just codec <- encoderArgs mp3Quality extension -> do
    executable <- findExecutable "ffmpeg"
    ffmpeg <- maybe (ioError (userError (extension ++ " export requires ffmpeg on PATH"))) pure executable
    withSystemTempFile "neomusic.wav" $ \tmp handle -> do
      hClose handle
      writeTo tmp
      callProcess ffmpeg (["-v", "error", "-y", "-i", tmp] ++ codec ++ [path])
  _ -> ioError (userError ("supported extensions: " ++ unwords audioExtensions))
