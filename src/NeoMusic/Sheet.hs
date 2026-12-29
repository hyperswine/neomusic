-- | Piano engraving is a view over exact beat events, never audio samples.
module NeoMusic.Sheet (engrave, engraveWith, StaffOptions (..), Legend (..), defaultStaffOptions, sheetEvents) where

import Control.Monad (unless)
import Numeric (showFFloat)
import Data.List (intercalate, nub, sort, sortOn, (\\))
import qualified Data.Map.Strict as M
import Data.Ratio (denominator, numerator)
import NeoMusic.Chords (Shape (..), chordName, guitarShape, guitarStrings, noteName, soundingChords)
import NeoMusic.Language (SheetView (..), sectionSpans, Staff (..))
import NeoMusic.Midi (midiPitch)
import qualified NeoMusic.Pitch as P
import NeoMusic.Score hiding (chord)

-- | Shared pre-engraving representation: staff, onset, written duration, MIDI
-- chord and the event itself (for its gate and curves).
sheetEvents :: Performance -> SheetView -> Score -> Either String [(Staff, Rational, Rational, [Int], Event)]
sheetEvents perf view score = do
  validate perf score
  (total, es) <- flatten score
  unless (meter view > 0) (Left "meter must be positive")
  unless (dyadic total) (Left "sheet needs the piece to end on the 32nd-note grid")
  mapM convert es
  where
    dyadic x = denominator (x * 8) == 1
    convert e = do
      i <- maybe (Left "missing instrument") Right (M.lookup (instrument e) (instruments perf))
      staff <- maybe (Left ("missing staff for " ++ instrument e)) Right (M.lookup (instrument e) (staves view))
      ps <- case pitchIdentity i of
        Unpitched -> Left "unpitched instruments cannot be engraved without a staff mapping"
        Percussion drum -> do
          unless (drum >= 21 && drum <= 108) (Left "pitch outside piano range A0..C8")
          pure [drum | not (null (pitches (event e)))]
        Pitched -> do
          -- Validate the tuning even for an all-rest instrument.
          _ <- midiPitch (tuning i) (P.Step 0)
          ks <- mapM (midiPitch (tuning i)) (pitches (event e))
          unless (all (\p -> p >= 21 && p <= 108) ks) (Left "pitch outside piano range A0..C8")
          pure ks
      let ev = case pitchIdentity i of
            Percussion _ -> (event e) {pitchShift = Const 0}
            _ -> event e
      pure (staff, onset e, dur (event e), ps, ev)

-- | Engraving choices beyond the 'SheetView' (added in 1.0.2.0).
data StaffOptions = StaffOptions
  { staffDynamics :: Bool             -- ^ dynamic letters from attack strength (@export staff --dynamics@)
  , staffLegends :: [(Name, Legend)]  -- ^ a legend below the music for these instruments (@--legend@)
  } deriving (Eq, Show)

-- | What a legend shows for an instrument: every chord it plays, once, with
-- its name and its notes as Neo steps, and with 'LegendGuitar' a fret diagram
-- (standard tuning) or with 'LegendPiano' a keyboard with the keys marked.
data Legend = LegendChords | LegendGuitar | LegendPiano deriving (Eq, Show)

-- | What 'engrave' uses: no dynamic letters, no legend.
defaultStaffOptions :: StaffOptions
defaultStaffOptions = StaffOptions {staffDynamics = False, staffLegends = []}

engrave :: Performance -> SheetView -> Score -> Either String String
engrave = engraveWith defaultStaffOptions

-- | 'engrave' with options.
engraveWith :: StaffOptions -> Performance -> SheetView -> Score -> Either String String
engraveWith options perf view score = do
  es <- sheetEvents perf view score
  (total, _) <- flattenLyrics score
  keyName <- maybe (Left "unsupported major key hint") Right (M.lookup (key view) keys)
  let staff name clef = do
        -- Each event carries its instrument and optional lyric beside its staff.
        let tagged = zipWith (\(b, ml) (s, t, d, ps, ev) -> ((s, instrument b, ml), t, d, ps, ev)) flattenedWithLyrics es
            voices = separate (sortOn (\(_, t, _, _, _) -> t) [e | e@((s, _, _), _, _, ps, _) <- tagged, s == name, not (null ps)])
            -- An instrument that never sets strength plays at the default 1; it gets no marks.
            quiet = nub [i | ((s, i, _), _, _, _, _) <- tagged, s == name] \\ nub [i | ((s, i, _), _, _, ps, ev) <- tagged, s == name, not (null ps), abs (attack ev - 1) > 1e-9]
            -- As in a piano reduction, a staff's dynamic in a bar is that of its
            -- strongest attack there, over every instrument that sets one:
            -- softer notes inside a figure or under a melody are phrasing, not
            -- changes of dynamic. Notes in a cresc. or dim. don't count: that
            -- is marked from where it starts.
            levels = M.map dynamicOf (M.fromListWith max [(barOf t, attack ev) | ((s, i, _), t, _, ps, ev) <- tagged, s == name, not (null ps), i `notElem` quiet, not (swells ev)])
            voiceLyrics v = [ml | ((_, _, ml), _, _, _, _) <- v]
            hasLyrics = any (any (/= Nothing) . voiceLyrics) voices
        -- Gaps in secondary voices are invisible spacers, as LilyPond expects.
        content <- case voices of
          [] -> pure [emitRest 0 total]
          main : _ -> sequence (zipWith (\i v -> emitVoice total (if i == (0 :: Int) then "r" else "s") quiet levels (if i == 0 then [] else [barOf t | ((_, who, _), t, _, _, _) <- main, who `notElem` quiet]) v) [0 ..] voices)
        let bodyBlock
              | not hasLyrics =
                  "    << " ++ intercalate " \\\\ " ["{ " ++ v ++ " }" | v <- content] ++ " >>\n"
              | otherwise =
                  let multi = length voices > 1
                      voiceDir i
                        | not multi = ""
                        | i == (0 :: Int) = "\\voiceOne "
                        | i == 1 = "\\voiceTwo "
                        | i == 2 = "\\voiceThree "
                        | otherwise = "\\voiceFour "
                      entries = concat
                        [ let vName = clef ++ "-" ++ show (i + 1)
                              ls = voiceLyrics lane
                          in ["\\new Voice = \"" ++ vName ++ "\" { " ++ voiceDir i ++ body ++ " }"]
                             ++ ["\\new Lyrics \\lyricsto \"" ++ vName ++ "\" { " ++ emitLyrics ls ++ " }" | any (/= Nothing) ls]
                        | (i, lane, body) <- zip3 [0 :: Int ..] voices content ]
                  in "    <<\n      " ++ intercalate "\n      " entries ++ "\n    >>\n"
        pure $ "  \\new Staff { \\clef "
              ++ clef
              ++ " \\time "
              ++ show (meter view)
              ++ "/4 \\key "
              ++ keyName
              ++ " \\major\n"
              ++ (if null marks then "    " ++ metronome (bpm perf) ++ "\n" else "")
              ++ (if name == Treble && not (null rehearsal) then
                    "    << { " ++ spacers 0 rehearsal ++ "} { " ++ bodyBlock ++ "} >>\n" else bodyBlock)
              ++ "  }\n"
      -- Tempo marks live on a spacer line between the staves, so they never
      -- split the notes; LilyPond prints them above the system.
      rehearsal = sortOn fst $ [(at, "\\mark \\markup \\box " ++ show title) | (title,at,_) <- sectionSpans view]
        ++ [(at, "\\mark \\markup " ++ show (part ++ ": " ++ text)) | (part,text,at,_) <- spokenCues score]
      tempoLine = if null marks then "" else "  \\new Dynamics { " ++ spacers 0 marks ++ "}\n"
      spacers at [] = spacer (total - at)
      spacers at ((t, mark) : more) = spacer (t - at) ++ mark ++ " " ++ spacers t more
      spacer d
        | d <= 0 = ""
        | otherwise = "s4*" ++ show (numerator d) ++ (if denominator d == 1 then "" else "/" ++ show (denominator d)) ++ " "
      -- With numbers on, say what they mean once, above the music.
      zeros = nub [ (name, z) | e <- flattened, let name = instrument e, M.member name (staves view)
                  , Just i <- [M.lookup name (instruments perf)], pitchIdentity i == Pitched, Right z <- [midiPitch (tuning i) (P.Step 0)] ]
      zeroText = case nub (map snd zeros) of
        [z] -> "0 = " ++ keyName' z
        _ -> intercalate ", " [name ++ " 0 = " ++ keyName' z | (name, z) <- zeros]
      header = if numbers view && not (null zeros)
        then " \\header { piece = \\markup \\small \"Numbers under the notes are Neo steps: " ++ zeroText ++ "\" }\n" else ""
  treble <- staff Treble "treble"
  bass <- staff Bass "bass"
  legends <- mapM (legendFor es) (staffLegends options)
  pure ("\\version \"2.24.3\"\n\\score {\n \\new PianoStaff <<\n" ++ treble ++ tempoLine ++ bass ++ " >>\n" ++ header ++ " \\layout { }\n}\n" ++ concat legends)
  where
    -- A legend: the chords one instrument plays, each once, below the music.
    -- "rh+lh" is one part played by both instruments (a piano's two hands).
    legendFor es (spec, kind) = do
      let names = splitOn '+' spec
      zeros <- mapM zeroOf names
      zero <- case nub zeros of
        [z] -> Right z
        _ -> Left ("legend: " ++ intercalate ", " names ++ " have different step 0s, so one legend can't number their notes")
      -- A note rings for its gate (pedal and legato hold it into the next), so
      -- an arpeggio under the pedal is a chord.
      let notes = [(t, d * max 1 (gate ev), ps) | (b, (_, t, d, ps, ev)) <- zip flattened es, instrument b `elem` names, not (null ps)]
      pure (legendMarkup (key view `elem` flatKeys) kind (intercalate " + " names) zero (soundingChords notes))
    zeroOf name = do
      i <- maybe (Left ("legend: unknown instrument " ++ name)) Right (M.lookup name (instruments perf))
      unless (pitchIdentity i == Pitched) (Left ("legend: " ++ name ++ " is not a pitched instrument"))
      midiPitch (tuning i) (P.Step 0)
    splitOn c text = case break (== c) text of
      (a, _ : b) -> a : splitOn c b
      (a, []) -> [a]
    flatKeys = ["F", "Bb", "Eb", "Ab", "Db", "Gb", "Cb"]
    metronome speed
      | speed == fromInteger (round speed) = "\\tempo 4 = " ++ show (round speed :: Integer)
      | otherwise = "\\tempo \"" ++ show speed ++ " BPM\""
    -- Only reached after sheetEvents succeeded in the do block above.
    events = either (const []) id (sheetEvents perf view score)
    flattenedWithLyrics = either (const []) snd (flattenLyrics score)
    flattened = map fst flattenedWithLyrics
    keyName' z = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"] !! (z `mod` 12) ++ show (z `div` 12 - 1)
    nodes = [node | node@(_, len, _) <- tempoNodes score, len > 0]
    pitchedOnsets = nub (sort [t | (_, t, _, ps, _) <- events, not (null ps)])
    -- A constant slow-down covering exactly one onset, starting on it, is a fermata.
    isFermata (t0, len, shape) = maybe False (< 1) (speedOf shape) && [t | t <- pitchedOnsets, t0 <= t, t < t0 + len] == [t0]
    fermatas = [t0 | not (overlappingTempo score), node@(t0, _, _) <- nodes, isFermata node]
    -- Inside a tempo change that began earlier (one starting here doesn't count).
    active x = any (\(t0, len, _) -> t0 < x && x < t0 + len) nodes
    lastBeat = maximum (0 : [t + d | (_, t, d, _, _) <- events])
    -- (beat, text, metronome factor), merged per beat into one \tempo each.
    rawMarks = concat
      [ (t0, startText shape, startFactor shape)
          : [(t0 + len, endText shape, Just 1) | t0 + len < lastBeat, not (active (t0 + len))]
      | node@(t0, len, shape) <- nodes, not (isFermata node) ]
    -- A constant speed is a metronome mark (and ends with one); a ramp is rit.
    -- or accel. then "a tempo"; swing is "Swing" then "Straight".
    startText shape
      | swingOf shape /= Nothing = Just "Swing"
      | Ramp a b <- shape, b < a = Just "rit."
      | Ramp a b <- shape, b > a = Just "accel."
      | Cycle _ <- shape = Just "cycling tempo"
      | otherwise = Nothing
    startFactor = speedOf
    endText shape
      | swingOf shape /= Nothing = Just "Straight"
      | speedOf shape /= Nothing = Nothing
      | otherwise = Just "a tempo"
    marks
      | overlappingTempo score =
          [ (u, case exactSpeedAt score u of
                  Just f -> tempoMark texts (Just f)
                  -- Inside a ramp the factor is irrational: say so, rounded.
                  Nothing -> tempoMark (texts ++ ["~" ++ showFFloat (Just 2) (bpm perf * a) "" ++ " BPM"]) Nothing)
          | (u,_,a,b) <- tempoSpans score
          , let texts = if b < a then ["rit."] else if b > a then ["accel."] else [] ]
      | null rawMarks = []
      | otherwise =
          [ (t, tempoMark texts factor)
          | t <- nub (sort (0 : [u | (u, _, _) <- rawMarks]))
          , let here = [m | m@(u, _, _) <- rawMarks, u == t]
                texts = [x | (_, Just x, _) <- here]
                factor = case [f | (_, _, Just f) <- here] of
                  f : _ -> Just f
                  [] -> if t == 0 && not (any (\(u, len, _) -> u == 0 && len > 0) nodes) then Just 1 else Nothing ]
    -- \tempo "text" 4 = n, with exact BPM text when the speed is fractional.
    tempoMark texts factor =
      let speed = fmap (\f -> bpm perf * fromRational f) factor
          whole = maybe False (\x -> x == fromInteger (round x)) speed
          shown = texts ++ [show x ++ " BPM" | Just x <- [speed], not whole]
          text = if null shown then "" else "\\markup \\italic \"" ++ intercalate ", " shown ++ "\" "
          number = case speed of
            Just x | whole -> "4 = " ++ show (round x :: Integer)
            _ -> ""
      in "\\tempo " ++ text ++ number
    flats = key view `elem` ["F", "Bb", "Eb", "Ab", "Db", "Gb", "Cb"]
    keys =
      M.fromList
        ( zip
            ["C", "G", "D", "A", "E", "B", "F#", "C#", "F", "Bb", "Eb", "Ab", "Db", "Gb", "Cb"]
            ["c", "g", "d", "a", "e", "b", "fis", "cis", "f", "bes", "ees", "aes", "des", "ges", "ces"]
        )
    pitch p = (if flats then flatNames else sharpNames) !! (p `mod` 12) ++ octave (p `div` 12 - 4)
    sharpNames = ["c", "cis", "d", "dis", "e", "f", "fis", "g", "gis", "a", "ais", "b"]
    flatNames = ["c", "des", "d", "ees", "e", "f", "ges", "g", "aes", "a", "bes", "b"]
    octave k = replicate (abs k) (if k >= 0 then '\'' else ',')
    emitRest t d = emit "r" True ("", "") t d []
    -- The previous note's swell (direction, level at its end) is carried along
    -- the voice, so a phrase-long crescendo is marked once where it starts. A
    -- note that restarts quieter (a new swell) is marked again.
    -- A voice is a run of segments (onset, length, chord, marks): its notes
    -- and the gaps between them. Segments inside a tuplet window are written
    -- in a \tuplet; everything else is spelled by emit, as before.
    emitVoice total gap quiet levels primary lane = do
      windows <- tupletWindows total lane
      pure (place windows (segments 0 (Flat, 0) Nothing lane))
      where
        -- shown: the dynamic last written in this voice.
        segments at _ _ [] = [(at, total - at, [], ("", "")) | total > at]
        segments at previous shown (((_, name, _), t, d, ps, ev) : xs) =
          let swelling = continuing previous ev
              letter = if swells ev then dynamicOf (attack ev) else M.findWithDefault (dynamicOf (attack ev)) (barOf t) levels
              -- Mark the first note and each change, but not inside a marked
              -- cresc. or dim.; a second voice leaves the mark to the main
              -- voice when that plays in this bar.
              covered = barOf t `elem` primary
              mark = staffDynamics options && name `notElem` quiet && not swelling && Just letter /= shown && not covered
              (front, back) = articulation ev t (continues (t + d) xs) swelling
           in [(at, t - at, [], ("", "")) | t > at]
                ++ [(t, d, ps, (front ++ (if mark then "\\" ++ letter else ""), back))]
                ++ segments (t + d) (swellMotion ev, levelAt ev 1) (if mark || covered then Just letter else shown) xs
        -- Without noise: a humanized note's scatter isn't a written dynamic.
        levelAt ev u = valueAt 0 0 0 (withoutOsc (strength ev)) * valueAt 0 1 u (withoutOsc (level ev))
        continuing (before, end) ev = case (before, swellMotion ev) of
          (Rising, Rising) -> levelAt ev 0 >= end - 1e-9
          (Falling, Falling) -> levelAt ev 0 <= end + 1e-9
          _ -> False
        continues t ((_, u, _, qs, _) : _) = u == t && not (null qs)
        continues _ [] = False
        place _ [] = ""
        place windows ((t, d, ps, m) : later) = case [w | w@(a, l, _) <- windows, a <= t, t < a + l] of
          w@(a, l, _) : _ ->
            let (inside, after) = within (a + l) ((t, d, ps, m) : later)
             in tuplet w inside ++ place windows after
          [] ->
            -- Only a gap can reach into a window; it is split at the window's start.
            let cut = minimum (t + d : [a | (a, _, _) <- windows, t < a, a < t + d])
             in emit gap True m t (cut - t) ps ++ place windows ([(cut, t + d - cut, ps, m) | cut < t + d] ++ later)
        -- The segments before the window's end, splitting a gap that crosses it.
        within end ((t, d, ps, m) : later)
          | t + d <= end = let (xs, ys) = within end later in ((t, d, ps, m) : xs, ys)
          | t < end = ([(t, end - t, ps, m)], (end, t + d - end, ps, m) : later)
        within _ later = ([], later)
        -- p notes in the time of q: written values are the sounding ones times p/q.
        tuplet (a, l, p) inside =
          let q = tupletBase p
              scale x = x * fromInteger p / fromInteger q
              body = concat [emitIn gap True m (scale (t - a)) (scale d) ps | (t, d, ps, m) <- inside]
              barline = if aligned beats (a + l) then "| " else ""
           in "\\tuplet " ++ show p ++ "/" ++ show q ++ " { " ++ body ++ "} " ++ barline
    -- The gate becomes an articulation on the note's first segment, or for a
    -- note that rings past its written length, a "let ring" tie on its last.
    -- Gate and fermata as before; a bend that ends elsewhere draws a glissando
    -- to the next note in the voice, any other bend, vibrato and swells are
    -- written as words or an espressivo.
    articulation ev t followed continuesSwell =
      let (front, back) = gateMarks (gate ev)
          sliding = bendMotion ev `elem` [Rising, Falling] && followed
          curveFront = concat
            [ if bendMotion ev /= Flat && not sliding then "^\\markup \\italic \"bend\"" else ""
            , if vibrates ev then "^\\markup \\italic \"vib.\"" else ""
            , case swellMotion ev of
                Rising | not continuesSwell -> "_\\markup \\italic \"cresc.\""
                Falling | not continuesSwell -> "_\\markup \\italic \"dim.\""
                Returning -> "\\espressivo"
                _ -> "" ]
          -- The numeric notation under each note: its steps, highest on top.
          stepsBelow = case reverse (sort [x | P.Step x <- pitches ev]) of
            _ | not (numbers view) -> ""
            [x] -> "_\\markup \\small \"" ++ show x ++ "\""
            xs -> "_\\markup \\small \\override #'(baseline-skip . 1.7) \\center-column { " ++ unwords ["\"" ++ show x ++ "\"" | x <- xs] ++ " }"
          centsAbove
            | offsetCents == 0 = ""
            | otherwise = "^\\markup \\small \"" ++ (if offsetCents > 0 then "+" else "") ++ centsNumber offsetCents ++ "¢\""
          -- The staff is 12-TET, so a constant step offset is 100 cents a step.
          offsetCents = let (steps, cs, _) = pitchParts (pitchShift ev) in cs + 100 * steps
       in (front ++ (if t `elem` fermatas then "\\fermata" else "") ++ curveFront ++ centsAbove ++ stepsBelow, back ++ (if sliding then "\\glissando" else ""))
    centsNumber c = show (numerator c) ++ (if denominator c == 1 then "" else "/" ++ show (denominator c))
    gateMarks g
      | g <= 1 / 2 = ("-.", "")
      | g < 1 = ("-_", "")
      | g > 1 = ("", "\\laissezVibrer")
      | otherwise = ("", "")
    emit _ _ _ _ 0 _ = ""
    emit gap first (front, back) at remaining ps =
      let bar = fromIntegral (meter view)
          start = fromInteger (floor (at / bar)) * bar
          boundary = start + bar
          allowed = min remaining (boundary - at)
          -- The longest value that reads conventionally here (a 32nd always does).
          fitting = [(value, s) | (value, s) <- choices, value <= allowed, readable (not (null ps)) (at - start) value (value == remaining)]
          (d, spelling) = case fitting of x : _ -> x; [] -> (1 / 8, "32")
          chord = case ps of [] -> gap; [p] -> pitch p; _ -> "<" ++ unwords (map pitch ps) ++ ">"
          tie = if not (null ps) && d < remaining then "~" else ""
          barline = if at + d == boundary then " | " else " "
          marked = (if first then front else "") ++ (if d == remaining then back else "")
       in chord ++ spelling ++ (if null ps then "" else marked) ++ tie ++ barline ++ emit gap False (front, back) (at + d) (remaining - d) ps
    -- Inside a tuplet, positions are written ones from its start: the longest
    -- value that fits and starts on its own unit (or on a beat), tied as needed.
    -- A note's last value may also start halfway through its unit (r8 c4).
    emitIn _ _ _ _ 0 _ = ""
    emitIn gap first (front, back) at remaining ps =
      let fitting = [(value, s) | (value, s) <- choices, value <= remaining, placed value]
          unit value = min 1 (undotted value)
          placed value = aligned (unit value) at || (value == remaining && not (null ps) && aligned (unit value / 2) at)
          (d, spelling) = case fitting of x : _ -> x; [] -> (1 / 8, "32")
          chord = case ps of [] -> gap; [p] -> pitch p; _ -> "<" ++ unwords (map pitch ps) ++ ">"
          tie = if not (null ps) && d < remaining then "~" else ""
          marked = (if first then front else "") ++ (if d == remaining then back else "")
       in chord ++ spelling ++ (if null ps then "" else marked) ++ tie ++ " " ++ emitIn gap False (front, back) (at + d) (remaining - d) ps
    undotted value = if value `elem` [6, 3, 3 / 2, 3 / 4, 3 / 8] then value * 2 / 3 else value
    -- An attack strength as a dynamic letter, by the usual MIDI velocity of each
    -- (ppp 16, pp 33, p 49, mp 64, mf 80, f 96, ff 112, fff 127), split halfway.
    -- The written attack: humanizing only ever softens a note by its noise
    -- (vary), so the noise at the top of its range gives the strength as
    -- written, and a humanized score reads as the plain one.
    attack ev = valueAt 0 0 0 (written (strength ev)) :: Double
    written sig = case sig of
      Noise {} -> Const 1
      Osc _ _ -> Const 0
      a :+: b -> written a :+: written b
      a :*: b -> written a :*: written b
      Cents a -> Cents (written a)
      Start a -> Start (written a)
      _ -> sig
    barOf t = floor (t / beats) :: Integer
    swells ev = swellMotion ev `elem` [Rising, Falling]
    dynamicOf a =
      let velocity = 127 * a
       in case [letter | (edge, letter) <- zip [24.5, 41, 56.5, 72, 88, 104, 119.5] ["ppp", "pp", "p", "mp", "mf", "f", "ff"], velocity < edge] of
            letter : _ -> letter
            [] -> "fff"
    -- Tuplet windows for one voice, as (start, length, p). A boundary off the
    -- 32nd-note grid needs one: the shortest span of 1/4, 1/2, 1, 2 or 4 beats,
    -- aligned from the bar and inside it, that no note crosses, where the
    -- boundaries divide the span into p equal parts (p odd) and the written
    -- values land on the 32nd-note grid. Windows chosen this way nest, so the
    -- outermost ones are kept.
    tupletWindows total lane =
      let notes = [(t, d) | (_, t, d, _, _) <- lane]
          points = nub (sort (total : concat [[t, t + d] | (t, d) <- notes]))
          off = [x | x <- points, denominator (x * 8) /= 1]
          candidates x =
            [ (a, l, p)
            | l <- [1 / 4, 1 / 2, 1, 2, 4], l <= beats
            , let bar = fromInteger (floor (x / beats)) * beats
                  a = bar + fromInteger (floor ((x - bar) / l)) * l
                  inner = [(y - a) / l | y <- points, a < y, y < a + l]
                  p = oddPart (foldr (lcm . denominator) 1 inner)
                  q = tupletBase p
            , a + l <= bar + beats
            , p > 1
            , null [() | (t, d) <- notes, edge <- [a, a + l], t < edge, edge < t + d]
            , all (\y -> denominator (y * l * fromInteger p / fromInteger q * 8) == 1) inner ]
          window x = case candidates x of
            w : _ -> Right w
            [] -> Left ("sheet cannot write the rhythm at beat " ++ showBeat x ++ ": it is off the 32nd-note grid and is not a tuplet filling a 1/4, 1/2, 1, 2 or 4 beat span of its bar")
          outer ws = [w | w@(a, l, _) <- ws, not (any (\(b, m, _) -> (b, m) /= (a, l) && b <= a && a + l <= b + m) ws)]
       in outer . nub <$> mapM window off
    oddPart k = if even k && k > 0 then oddPart (k `div` 2) else k
    -- 3 in the time of 2, 5 or 7 in the time of 4, 9 to 15 in the time of 8.
    tupletBase p = last (takeWhile (< p) (iterate (* 2) 1))
    showBeat x = show (numerator x) ++ (if denominator x == 1 then "" else "/" ++ show (denominator x))
    choices = [(6, "1."), (4, "1"), (3, "2."), (2, "2"), (3 / 2, "4."), (1, "4"), (3 / 4, "8."), (1 / 2, "8"), (3 / 8, "16."), (1 / 4, "16"), (1 / 8, "32")]
    -- Rhythm spelling by the usual rules for simple time (as in Gould, Behind
    -- Bars). A value may be written at beat p of the bar (p from 0) when:
    --  * a beat or longer, it starts on a beat and does not hide the half bar
    --    of 4/4 or 6/4 unless it starts the bar; a dotted quarter may start on
    --    any beat (q q. e q);
    --  * shorter than a beat, it starts on half its undotted unit and stays
    --    inside one unit twice as long, so 8. 16, 16 8. and 16 8 16 inside a
    --    beat (a rest starts on its own unit);
    --  * off the beat, a note syncopates as a quarter or dotted quarter only
    --    inside its half bar (8 4 8, 8 4.), and is otherwise tied at the beat;
    --    rests never syncopate;
    --  * a value ending off its unit's grid ends the note: 4. 8, never 4.~16.
    -- Positions are measured from the bar, so every bar of 3/4 reads alike.
    readable note p value closes = closing && placed
      where
        end = p + value
        unit = if value `elem` [6, 3, 3 / 2, 3 / 4, 3 / 8] then value * 2 / 3 else value
        closing = closes || aligned (min unit 1) end
        placed
          | aligned 1 p && value >= 1 = p == 0 || value == 3 / 2 || null [h | h <- halfBar, p < h, h < end]
          | value < 1 = aligned (if note then unit / 2 else unit) p && within (2 * unit)
          | otherwise = note && aligned (1 / 2) p && value `elem` [1, 3 / 2] && within syncopation
        within size = ceiling (end / size) - floor (p / size) == (1 :: Integer)
    aligned unit x = denominator (x / unit) == 1
    beats = fromIntegral (meter view) :: Rational
    halfBar = [beats / 2 | even (meter view), meter view >= 4]
    -- Where an off-beat note may syncopate: its half bar, the bar of 2/4, or
    -- else only its own beat.
    syncopation
      | even (meter view) && meter view >= 4 = beats / 2
      | meter view == 2 = 2
      | otherwise = 1

-- Greedy interval partition: each lane is monophonic; chord events stay intact.
emitLyrics :: [Maybe Lyric] -> String
emitLyrics = unwords . go
  where
    go [] = []
    go (Nothing : xs) = "\\skip 1" : go xs
    go (Just Hold : xs) = "_" : go xs
    go (Just lyric : xs) | Just (txt,hyph) <- lyricLabel lyric =
      let (holds, rest') = span (== Just Hold) xs
          tok = quoteLyric txt
          mid
            | hyph = "--" : replicate (length holds) "_"
            | not (null holds) = "__" : replicate (length holds) "_"
            | otherwise = []
      in tok : mid ++ go rest'
    quoteLyric s = "\"" ++ concatMap (\c -> if c == '"' || c == '\\' then ['\\', c] else [c]) s ++ "\""

separate :: [(a, Rational, Rational, [Int], Event)] -> [[(a, Rational, Rational, [Int], Event)]]
separate = foldl insert []
  where
    insert [] e = [[e]]
    insert (lane : lanes) e@(_, t, _, _, _) = case reverse lane of
      (_, a, d, _, _) : _ | a + d <= t -> (lane ++ [e]) : lanes
      _ -> lane : insert lanes e

-- | LilyPond markup for one instrument's legend, set after the score: a title,
-- then the chords in rows, each with its name, its drawing and its notes as
-- Neo steps from the instrument's 0 (lowest first).
legendMarkup :: Bool -> Legend -> Name -> Int -> [[Int]] -> String
-- Each row is its own top-level markup, so a long legend breaks across pages.
legendMarkup flats kind name zero chords =
  "\\markup \\column { \\vspace #1.5 \\line { \\bold \"" ++ name ++ "\" \\hspace #1 \\italic \""
    ++ title ++ "\" } }\n"
    ++ (if null chords then "\\markup \\line { \\italic \"no chords: nothing sounds as three notes or a fifth together\" }\n"
        else concatMap row (pack 0 [] [(width c, cell c) | c <- chords]))
  where
    title = case kind of
      LegendChords -> "chords (numbers are Neo steps)"
      LegendGuitar -> "guitar chords, standard tuning (numbers are Neo steps)"
      LegendPiano -> "piano chords (numbers are Neo steps)"
    row cells = "\\markup \\column { \\vspace #0.6 \\line { " ++ intercalate " \\hspace #2.5 " cells ++ " } }\n"
    -- Fill rows up to about a line's width (staff spaces).
    pack _ current [] = [reverse current | not (null current)]
    pack used current ((w, c) : more)
      | not (null current) && used + w > lineWidth = reverse current : pack w [c] more
      | otherwise = pack (used + w + 2.5) (c : current) more
    lineWidth = 88 :: Double
    width c = case kind of
      LegendChords -> max 6 (0.9 * fromIntegral (length (stepsText c)))
      LegendGuitar -> 10
      LegendPiano -> max (keyboardWidth c) (0.9 * fromIntegral (length (stepsText c)))
    stepsText c = unwords [show (p - zero) | p <- c]
    label c = maybe (unwords (map (noteName flats) (nub [p `mod` 12 | p <- c]))) id (chordName flats c)
    cell c = "\\center-column { \\bold " ++ symbol (label c) ++ " \\vspace #0.2 " ++ drawing c ++ " }"
    -- Accidentals as LilyPond's glyphs, raised and close to the letter.
    symbol text = "\\concat { " ++ unwords (map piece (chunks text)) ++ " }"
      where
        piece (Left '♯') = "\\raise #0.6 \\teeny \\sharp"
        piece (Left _) = "\\raise #0.4 \\teeny \\flat"
        piece (Right t) = show t
        chunks t = case break (`elem` "♯♭") t of
          ("", []) -> []
          (a, []) -> [Right a]
          (a, x : more) -> [Right a | not (null a)] ++ Left x : chunks more
    drawing c = case kind of
      LegendChords -> "\\teeny \"" ++ stepsText c ++ "\""
      LegendGuitar -> case guitarShape c of
        Just (Exact frets) -> fretboard frets []
        Just (Other frets) -> fretboard frets ["another voicing", "written " ++ stepsText c]
        Nothing -> "\\column { \\teeny \\italic \"no hand shape\" \\teeny \"" ++ stepsText c ++ "\" }"
      LegendPiano -> keyboard c
    -- A fret diagram, low E on the left, top at the baseline, with each
    -- sounding string's note as a Neo step under it.
    fretboard frets notes =
      let fretted = [f | Just f <- frets, f > 0]
          base = if null fretted || maximum fretted <= 4 then 1 else minimum fretted
          rows = max 4 (maybe 0 id (if null fretted then Nothing else Just (maximum fretted - base + 1)))
          top = -1.2
          bottom = top - fromIntegral rows * fretStep
          x i = fromIntegral i * stringStep
          line (x0, y0) (x1, y1) w = "\\path #" ++ num w ++ " #'((moveto " ++ num x0 ++ " " ++ num y0
            ++ ") (lineto " ++ num x1 ++ " " ++ num y1 ++ "))"
          strings = [line (x i, top) (x i, bottom) 0.1 | i <- [0 .. 5 :: Int]]
          bars = [line (0, top - fromIntegral r * fretStep) (x (5 :: Int), top - fromIntegral r * fretStep) (if r == 0 && base == 1 then 0.45 else 0.1) | r <- [0 .. rows]]
          marks = concat
            [ case fret of
                Nothing -> ["\\translate #'(" ++ num (x i) ++ " . " ++ num (top + 0.45) ++ ") \\center-align \\teeny \"×\""]
                Just 0 -> ["\\translate #'(" ++ num (x i) ++ " . " ++ num (top + 0.6) ++ ") \\draw-circle #0.32 #0.1 ##f"]
                Just f -> ["\\translate #'(" ++ num (x i) ++ " . " ++ num (top - (fromIntegral (f - base) + 0.5) * fretStep) ++ ") \\draw-circle #0.45 #0 ##t"]
            | (i, fret) <- zip [0 :: Int ..] frets ]
          -- The lowest fret shown, left of its row, when the shape is up the neck.
          position = ["\\translate #'(-0.5 . " ++ num (top - 0.75 * fretStep) ++ ") \\right-align \\teeny \"" ++ show base ++ "fr\"" | base > 1]
          -- Neighbouring strings' labels alternate rows so wide ones don't touch.
          labels = [ "\\translate #'(" ++ num (x i) ++ " . " ++ num (bottom - (if odd i then 2.2 else 1.1)) ++ ") \\center-align \\teeny \"" ++ show (open + f - zero) ++ "\""
                   | (i, open, Just f) <- zip3 [0 :: Int ..] guitarStrings frets ]
          extra = [ "\\translate #'(" ++ num (x (5 :: Int) / 2) ++ " . " ++ num (bottom - 3.6 - 1.4 * fromIntegral k) ++ ") \\center-align \\teeny \\italic \"" ++ t ++ "\""
                  | (k, t) <- zip [0 :: Int ..] notes ]
       in "\\overlay { " ++ unwords (strings ++ bars ++ marks ++ position ++ labels ++ extra) ++ " }"
    stringStep = 1.6 :: Double
    fretStep = 1.4 :: Double
    -- A keyboard from the white key below the lowest note to the one above
    -- the highest, top at the baseline, the chord's keys dotted and labelled
    -- with their steps.
    keyRange c = (whiteAtOrBelow (minimum c - 1), whiteAtOrAbove (maximum c + 1))
    whites (lo, hi) = [k | k <- [lo .. hi], isWhite k]
    keyboardWidth c = keyWidth * fromIntegral (length (whites (keyRange c)))
    keyboard c =
      let range@(lo, hi) = keyRange c
          ws = whites range
          xOf k = keyWidth * fromIntegral (length (takeWhile (< k) ws))
          centre k = if isWhite k then xOf k + keyWidth / 2 else xOf k
          y0 = -keyHeight - 0.3
          outline k = "\\translate #'(" ++ num (xOf k) ++ " . " ++ num y0 ++ ") \\path #0.1 #'((moveto 0 0) (lineto " ++ num keyWidth
            ++ " 0) (lineto " ++ num keyWidth ++ " " ++ num keyHeight ++ ") (lineto 0 " ++ num keyHeight ++ ") (closepath))"
          black k = "\\translate #'(" ++ num (centre k - blackWidth / 2) ++ " . " ++ num (y0 + keyHeight - blackHeight)
            ++ ") \\filled-box #'(0 . " ++ num blackWidth ++ ") #'(0 . " ++ num blackHeight ++ ") #0"
          dot k = (if isWhite k then "" else "\\with-color #white ") ++ "\\translate #'(" ++ num (centre k) ++ " . "
            ++ num (y0 + if isWhite k then 0.9 else keyHeight - blackHeight + 0.7) ++ ") \\draw-circle #0.42 #0 ##t"
          -- Labels under the keys, dropped a line when the last one is close.
          labels = go Nothing (sort c)
            where
              go _ [] = []
              go previous (k : ks) =
                let x = centre k
                    lowered = case previous of Just (px, False) -> x - px < 1.9; _ -> False
                 in ("\\translate #'(" ++ num x ++ " . " ++ num (y0 + if lowered then -2.4 else -1.3)
                      ++ ") \\center-align \\teeny \"" ++ show (k - zero) ++ "\"") : go (Just (x, lowered)) ks
       in "\\overlay { " ++ unwords (map outline ws ++ [black k | k <- [lo .. hi], not (isWhite k)] ++ map dot c ++ labels) ++ " }"
    keyWidth = 1.5 :: Double
    keyHeight = 5.2
    blackWidth = 0.95
    blackHeight = 3.3
    isWhite k = (k `mod` 12) `elem` [0, 2, 4, 5, 7, 9, 11]
    whiteAtOrBelow k = if isWhite k then k else k - 1
    whiteAtOrAbove k = if isWhite k then k else k + 1
    num x = showFFloat (Just 2) (x :: Double) ""
