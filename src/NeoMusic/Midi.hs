-- | Strict 12-TET SMF type 1 view. No microtonal pitch rounding.
module NeoMusic.Midi (midi, midiPitch, tempoChanges) where

import Control.Monad (unless)
import Data.Bits ((.&.), (.|.), shiftR)
import qualified Data.ByteString.Lazy as BL
import Data.ByteString.Builder
import Data.Char (ord)
import Data.List (nub, nubBy, sortOn)
import qualified Data.Map.Strict as M
import Data.Ratio (denominator, numerator)
import qualified NeoMusic.Pitch as P
import NeoMusic.Score hiding (n)

midiPitch :: P.Tuning -> P.Step -> Either String Int
midiPitch t (P.Step x) = do
  unless (P.f0 t > 0 && not (isInfinite (P.f0 t)) && abs (P.ratio t - 2 ** (1/12)) < 1e-10)
    (Left "view requires 12-EDO tuning")
  let base = 69 + 12 * logBase 2 (P.f0 t / 440)
  unless (not (isNaN base || isInfinite base) && abs (base - fromInteger (round base)) < 1e-6)
    (Left "view requires a reference frequency on the 12-TET grid")
  let p = round base + toInteger x
  unless (p >= 0 && p <= 127) (Left "pitch outside MIDI 0..127")
  pure (fromInteger p)

midi :: Performance -> Score -> Either String BL.ByteString
midi perf score = do
  validate perf score
  (total,esWithLyrics) <- flattenLyrics score
  let es = map fst esWithLyrics
  -- A choked note ends where the note that ends it starts.
  chokedAt <- chokeOnsets perf score es
  let tagged = zipWith (\(e, ml) c -> (e, c, ml)) esWithLyrics chokedAt
      names = nub [instrument e | e <- es]
      -- A note sounds until onset + dur * gate, which may pass the score's end.
      release e = onset e + dur (event e) * gate (event e)
  -- The written rhythm sets the resolution; curves are sampled every 1/64
  -- beat, so they need that too. A lag (a performance nuance) is rounded to
  -- the nearest tick rather than refining the grid, and the tempo track then
  -- follows the notes where they actually sound.
  unlagged <- tempoChangesWith (const 0) perf score
  let sounding e = not (null (pitches (event e))) && vel (event e) > 0
      anyCurved = any (\e -> sounding e && curvedEvent (event e)) es
      division = foldl lcm (if anyCurved then 64 else 1)
        (map denominator (total : map fst unlagged ++ concat [[onset e,release e] | e <- es]))
      ticks x = numerator (x * fromInteger division)
      lagOf e = fromInteger (round (lag (event e) * fromInteger division)) / fromInteger division
      end = maximum (total : [release e + lagOf e | e <- es])
  unless (division <= 32767) (Left "exact rhythm needs MIDI resolution above 32767 ticks/quarter")
  -- Rounded lags are on the grid, so the lagged breaks need no finer one.
  changes <- tempoChangesWith lagOf perf score
  lanes <- concat <$> mapM (instrumentLanes lagOf tagged) names
  unless (length lanes <= 15) (Left "MIDI needs more than 15 pitched channels for instruments, overlapping unisons and curved notes")
  pitchedTracks <- mapM (makeTrack ticks end) (zip lanes ([0..8]++[10..15]))
  drums <- concat <$> mapM (percussionNotes lagOf tagged) names
  drumTracks <- if null drums then pure [] else (:[]) <$> makeDrumTrack ticks end (retrigger (sortOn noteOn drums))
  let tracks = pitchedTracks ++ drumTracks
  conductor <- track (ticks end) [(ticks at, [0xff,0x51,3] ++ bytes3 micros) | (at, micros) <- changes]
  pure $ toLazyByteString (string8 "MThd" <> word32BE 6 <> word16BE 1
    <> word16BE (fromIntegral (length tracks+1)) <> word16BE (fromInteger division)
    <> conductor <> mconcat tracks)
  where
    instrumentLanes lagOf es name = do
      i <- maybe (Left "missing instrument") Right (M.lookup name (instruments perf))
      case pitchIdentity i of
        Unpitched -> Left "unpitched instruments need an explicit MIDI percussion mapping"
        Percussion _ -> pure []
        Pitched -> do
          notes <- concat <$> mapM (convert lagOf i) [item | item@(e, _, _) <- es, instrument e == name]
          -- A separate channel prevents one unison's note-off cutting another
          -- short, and pitch bend and expression act on a whole channel, so a
          -- curved note shares its channel only with notes that overlap it under
          -- exactly the same curves (a chord's tones).
          pure (foldl place [] (sortOn noteOn notes))
    percussionNotes lagOf es name = do
      i <- maybe (Left "missing instrument") Right (M.lookup name (instruments perf))
      case pitchIdentity i of
        Percussion key -> pure
          [ MidiNote on (ended lagOf e c) key (max 1 (round (127 * vel (event e)))) (event e) ml
          | (e, c, ml) <- es, instrument e == name, not (null (pitches (event e))), vel (event e) > 0
          , let on = onset e + lagOf e ]
        _ -> pure []
    -- A note ends at its own release, lag included, or where a note of an
    -- instrument that chokes it starts, if that is sooner.
    ended lagOf e c = foldr min (onset e + lagOf e + dur (event e) * gate (event e)) c
    -- On GM channel 10 (index 9), retrigger a repeated drum key cleanly before the new hit.
    retrigger [] = []
    retrigger (n0 : more) =
      let nextSame = [noteOn n1 | n1 <- more, noteKey n1 == noteKey n0, noteOn n1 > noteOn n0]
          off = foldr min (noteOff n0) nextSame
      in n0 {noteOff = max (noteOn n0) off} : retrigger more
    makeDrumTrack ticks total notes =
      let events = sortOn (\(t,priority,_) -> (t,priority)) $ concat
            [ lyricEvent ticks n ++ [(ticks (noteOn n),3::Int,[0x99,noteKey n,noteVel n]), (ticks (noteOff n),0,[0x89,noteKey n,0])]
            | n <- notes ]
      in track (ticks total) ((0,[0xc9,0]) : [(t,bytes) | (t,_,bytes) <- events])
    place [] n0 = [[n0]]
    place (lane:lanes) n0
      | all (fits n0) lane = (n0:lane):lanes
      | otherwise = lane:place lanes n0
    fits n0 n1 = noteOff n0 <= noteOn n1 || noteOff n1 <= noteOn n0
      || (noteKey n0 /= noteKey n1 && (not (curved n0 || curved n1) || sameCurves n0 n1))
    makeTrack ticks total (notes,channel) = do
      let bendRange = maximum (0 : [ceiling (maximum (0 : map abs (bendSamples n))) | n <- notes, curved n]) :: Integer
      unless (bendRange <= 127) (Left "a bend exceeds the MIDI pitch-bend range of 127 semitones")
      let range = max 1 bendRange
          -- At one tick: note-offs, then resets, then curve/lyric events, then note-ons.
          events = sortOn (\(t,priority,_) -> (t,priority)) $ concat
            ([ lyricEvent ticks n ++ [(ticks (noteOn n),3::Int,[0x90+channel,noteKey n,noteVel n]), (ticks (noteOff n),0,[0x80+channel,noteKey n,0])]
             | n <- notes ]
             -- Notes sharing a channel share their curves: emit each once.
             ++ [curveEvents ticks channel range n | n <- nubBy sameCurves (filter curved notes)])
          -- RPN 0 sets the bend range in semitones, then the null RPN.
          rpn = [(0,[0xb0+channel,101,0]),(0,[0xb0+channel,100,0]),(0,[0xb0+channel,6,fromInteger range]),(0,[0xb0+channel,38,0]),(0,[0xb0+channel,101,127]),(0,[0xb0+channel,100,127])]
      track (ticks total) ((0,[0xc0+channel,0]) : (if any curved notes then rpn else []) ++ [(t,bytes) | (t,_,bytes) <- events])
    -- Sample times: every 1/64 beat from the onset, up to the note-off.
    sampleBeats n = takeWhile (< noteOff n) [noteOn n, noteOn n + 1/64 ..]
    -- Signals follow written beats; the tempo track maps these samples to
    -- physical time, just as audio's inverse clock does within each note.
    position n b = fromRational ((b - noteOn n) / (noteOff n - noteOn n))
    soundingBeats n = fromRational (noteOff n - noteOn n)
    -- The whole pitch signal in semitones (12-EDO: a step is a semitone, a cent 1/100).
    bendSamples n = [valueAt (1 / 100) (soundingBeats n) (position n b) (pitchShift (noteEvent n)) | b <- sampleBeats n] :: [Double]
    -- Expression is independent of attack velocity.
    swellSamples n = [valueAt 0 (soundingBeats n) (position n b) (varyingLevel n) | b <- sampleBeats n] :: [Double]
    curveEvents ticks channel range n =
      let bendValue x = max 0 (min 16383 (8192 + round (8191 * x / fromInteger range))) :: Int
          bendsAt = [ (ticks b, 2, [0xe0+channel, v `mod` 128, v `div` 128]) | (b, x) <- zip (sampleBeats n) (bendSamples n), let v = bendValue x ]
          -- Expression above 1 is clipped to full; below, it scales the channel.
          exprAt = [ (ticks b, 2, [0xb0+channel, 11, max 0 (min 127 (round (127 * x)))]) | (b, x) <- zip (sampleBeats n) (swellSamples n) ]
          dedupe xs = [x | (x, prev) <- zip xs (Nothing : map Just xs), fmap thd prev /= Just (thd x)]
          thd (_, _, x) = x
          resets = [(ticks (noteOff n), 1, [0xe0+channel, 0, 64]), (ticks (noteOff n), 1, [0xb0+channel, 11, 127])]
      in dedupe bendsAt ++ (if varyingLevel n == Const 1 then [] else dedupe exprAt) ++ resets
    lyricEvent ticks n = case noteLyric n of
      Just (Syllable txt hyph) -> [(ticks (noteOn n), 2 :: Int, lyricMetaEvent txt hyph)]
      _ -> []
    convert lagOf i (e, c, ml) = do
      ps <- mapM (midiPitch (tuning i)) (pitches (event e))
      let on = onset e + lagOf e
      pure [ MidiNote on (ended lagOf e c) p (max 1 (round (127 * vel (event e)))) (event e) ly
           | (p, ly) <- zip ps (ml : repeat Nothing), vel (event e) > 0]

-- | One sounding note on its way into a track.
data MidiNote = MidiNote
  { noteOn :: Rational, noteOff :: Rational, noteKey :: Int, noteVel :: Int
  , noteEvent :: Event, noteLyric :: Maybe Lyric }

-- | Any pitch signal (a constant offset is a constant bend) or a varying level
-- needs a channel of its own.
curved :: MidiNote -> Bool
curved = curvedEvent . noteEvent

curvedEvent :: Event -> Bool
curvedEvent e = pitchShift e /= Const 0 || constantValue (level e) /= Just 1

-- | Both notes sound over the same span under the same pitch and expression
-- signals, so one channel's bend and expression serve both.
sameCurves :: MidiNote -> MidiNote -> Bool
sameCurves a b = noteOn a == noteOn b && noteOff a == noteOff b
  && pitchShift (noteEvent a) == pitchShift (noteEvent b) && level (noteEvent a) == level (noteEvent b)

varyingLevel :: MidiNote -> Signal
varyingLevel = level . noteEvent

-- | The conductor track as (written beat, microseconds per quarter) changes.
--
-- Ticks stay in written beats, so every onset and gate is exact; the shared
-- clock becomes tempo changes. Constant stretches are one change each. A ramp
-- is stepped at every note-on and note-off inside it and at least every 1/4
-- beat, and each step's tempo makes the step last exactly as long as the
-- clock says. Integer microseconds are the only rounding, and its error is
-- carried into the next step, so note times stay within about a microsecond.
tempoChanges :: Performance -> Score -> Either String [(Rational, Integer)]
tempoChanges = tempoChangesWith (lag . event)

-- | The tempo map stepped at each note where it sounds: its onset and release
-- moved by the given lag.
tempoChangesWith :: (BeatEvent -> Rational) -> Performance -> Score -> Either String [(Rational, Integer)]
tempoChangesWith lagOf perf score = do
  validate perf score
  (total, es) <- flatten score
  let clock = timeMap score
      notes = concat [[onset e + lagOf e, onset e + lagOf e + dur (event e) * gate (event e)] | e <- es]
      end = maximum (total : notes)
      inside u v x = u < x && x < v
      ramps = [(u, v) | (u, v, k) <- timePieces clock, k /= 0]
      breaks = M.keys (M.fromList [(x, ()) | x <- 0 : end : concat
        [ [u, v] ++ filter (inside u v) notes ++ takeWhile (< v) [u + 1/4, u + 1/2 ..] | (u, v) <- ramps ]
        ++ concat [[u, v] | (u, v, _) <- timePieces clock], x <= end])
      micros x = performed clock x * 60000000 / bpm perf
      steps = zip breaks (drop 1 breaks)
      go _ [] = Right []
      go emitted ((x0, x1) : more) = do
        let width = x1 - x0
            target = toRational (micros x1)
            tempo = round ((target - emitted) / width) :: Integer
        unless (tempo >= 1 && tempo <= 16777215) (Left "tempo outside MIDI representable range")
        ((x0, tempo) :) <$> go (emitted + fromInteger tempo * width) more
  stepped <- if null steps then pure [] else go 0 steps
  -- A nonempty score already has its effective tempo at beat zero. The
  -- unmodified base tempo need only be representable when it is actually used.
  case stepped of
    [] -> let microsPerBeat = 60000000 / bpm perf
              b = round microsPerBeat :: Integer
          in if not (isInfinite microsPerBeat) && b >= 1 && b <= 16777215
               then Right [(0, b)] else Left "tempo outside MIDI representable range"
    -- Drop changes that repeat the tempo already in force.
    first : later -> pure (first : [c | (c, (_, prev)) <- zip later stepped, snd c /= prev])

bytes3 :: Integer -> [Int]
bytes3 x = [fromInteger (x `div` 65536),fromInteger (x `div` 256 `mod` 256),fromInteger (x `mod` 256)]

track :: Integer -> [(Integer,[Int])] -> Either String Builder
track end events = do
  (_,chunks) <- foldl step (Right (0,[])) (events ++ [(end,[0xff,0x2f,0])])
  let content = toLazyByteString (mconcat (reverse chunks))
  unless (BL.length content <= 4294967295) (Left "MIDI track exceeds size limit")
  pure (string8 "MTrk" <> word32BE (fromIntegral (BL.length content)) <> lazyByteString content)
  where
    step acc (at,bytes) = do
      (previous,chunks) <- acc
      delta <- vlq (at-previous)
      pure (at,(delta <> foldMap (word8 . fromIntegral) bytes):chunks)
lyricMetaEvent :: String -> Bool -> [Int]
lyricMetaEvent txt hyph =
  let bs = utf8Bytes (txt ++ if hyph then "-" else "")
  in [0xff, 0x05] ++ vlqBytes (fromIntegral (length bs)) ++ bs

utf8Bytes :: String -> [Int]
utf8Bytes = concatMap encodeChar
  where
    encodeChar ch =
      let c = ord ch
      in if c < 0x80 then [c]
         else if c < 0x800 then [0xc0 .|. (c `shiftR` 6), 0x80 .|. (c .&. 0x3f)]
         else if c < 0x10000 then [0xe0 .|. (c `shiftR` 12), 0x80 .|. ((c `shiftR` 6) .&. 0x3f), 0x80 .|. (c .&. 0x3f)]
         else [0xf0 .|. (c `shiftR` 18), 0x80 .|. ((c `shiftR` 12) .&. 0x3f), 0x80 .|. ((c `shiftR` 6) .&. 0x3f), 0x80 .|. (c .&. 0x3f)]

vlqBytes :: Integer -> [Int]
vlqBytes x = case reverse (digits x) of
  [] -> [0]
  xs -> zipWith (\i b -> if i < length xs-1 then b .|. 128 else b) [0..] xs
  where
    digits n = fromInteger (n `mod` 128) : if n < 128 then [] else digits (n `div` 128)

vlq :: Integer -> Either String Builder
vlq value
  | value < 0 || value > 268435455 = Left "MIDI delta time exceeds 28-bit range"
  | otherwise = Right (foldMap (word8 . fromIntegral) (vlqBytes value))
