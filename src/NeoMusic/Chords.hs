-- | Chords for the staff view's legend: which chords a part plays, their
-- names, a guitar shape and a piano keyboard for each. Pure functions over
-- MIDI pitches; "NeoMusic.Sheet" turns them into LilyPond markup.
module NeoMusic.Chords
  ( soundingChords, chordName, noteName, guitarShape, guitarStrings, Shape (..)
  ) where

import Data.List (minimumBy, nub, sort, sortOn)
import Data.Maybe (catMaybes, isJust)
import Data.Ord (comparing)

-- | The chords a part plays: at each onset, every pitch sounding then (notes
-- still held count), kept when it is three pitch classes or more, or a bare
-- fifth (a power chord). Each distinct chord once, in order of first use.
soundingChords :: [(Rational, Rational, [Int])] -> [[Int]]
soundingChords notes = nubOn pitchClasses [c | t <- onsets, let c = sounding t, chordLike c]
  where
    onsets = nub (sort [t | (t, _, _) <- notes])
    sounding t = nub (sort (concat [ps | (u, d, ps) <- notes, u <= t, t < u + d]))
    chordLike c = let pcs = nub (map (`mod` 12) c) in length pcs >= 3 || fifth (sort pcs)
    fifth pcs = case pcs of
      [a, b] -> (b - a) `mod` 12 `elem` [5, 7]
      _ -> False
    -- The same pitch classes over the same bass are one chord, however voiced.
    pitchClasses c = case c of
      [] -> []
      low : _ -> low `mod` 12 : sort (nub (map (`mod` 12) c))
    nubOn f = go []
      where
        go _ [] = []
        go seen (x : xs) = if f x `elem` seen then go seen xs else x : go (f x : seen) xs

-- | A chord symbol for these pitches, lowest first: the root is the bass when
-- a quality fits from there, else a slash chord over the bass. Nothing when no
-- known quality fits.
chordName :: Bool -> [Int] -> Maybe String
chordName flats pitches = case sort pitches of
  [] -> Nothing
  low : _ ->
    let pcs = nub (map (`mod` 12) pitches)
        bass = low `mod` 12
        fits root = [q | (q, template) <- qualities, matches (sort (nub [(p - root) `mod` 12 | p <- pcs])) template]
        named = [(root, q) | root <- bass : filter (/= bass) (sort pcs), q : _ <- [fits root]]
     in case named of
          (root, q) : _ -> Just (noteName flats root ++ q ++ (if root == bass then "" else "/" ++ noteName flats bass))
          [] -> Nothing
  where
    -- Exact, or with the fifth left out of a chord of four notes or more.
    matches rel template = rel == template || (length template >= 4 && 7 `elem` template && rel == filter (/= 7) template)

-- | Qualities in order of preference, as intervals over the root.
qualities :: [(String, [Int])]
qualities =
  [ ("", [0, 4, 7]), ("m", [0, 3, 7]), ("5", [0, 7]), ("dim", [0, 3, 6]), ("aug", [0, 4, 8])
  , ("sus4", [0, 5, 7]), ("sus2", [0, 2, 7])
  , ("7", [0, 4, 7, 10]), ("maj7", [0, 4, 7, 11]), ("m7", [0, 3, 7, 10]), ("m7♭5", [0, 3, 6, 10])
  , ("dim7", [0, 3, 6, 9]), ("m(maj7)", [0, 3, 7, 11]), ("6", [0, 4, 7, 9]), ("m6", [0, 3, 7, 9])
  , ("7sus4", [0, 5, 7, 10]), ("add9", [0, 2, 4, 7]), ("m(add9)", [0, 2, 3, 7])
  , ("9", [0, 2, 4, 7, 10]), ("maj9", [0, 2, 4, 7, 11]), ("m9", [0, 2, 3, 7, 10]), ("6/9", [0, 2, 4, 7, 9])
  , ("7♭9", [0, 1, 4, 7, 10]), ("7♯9", [0, 3, 4, 7, 10]), ("maj7♯11", [0, 4, 6, 7, 11])
  , ("maj9♯11", [0, 2, 4, 6, 7, 11]), ("11", [0, 2, 4, 5, 7, 10]), ("m11", [0, 2, 3, 5, 7, 10])
  , ("13", [0, 2, 4, 7, 9, 10]), ("maj13", [0, 2, 4, 7, 9, 11]), ("m13", [0, 2, 3, 7, 9, 10]) ]

-- | A pitch class's name, with ♭ in flat keys and ♯ otherwise.
noteName :: Bool -> Int -> String
noteName flats pc =
  (if flats then ["C", "D♭", "D", "E♭", "E", "F", "G♭", "G", "A♭", "A", "B♭", "B"]
            else ["C", "C♯", "D", "D♯", "E", "F", "F♯", "G", "G♯", "A", "A♯", "B"]) !! (pc `mod` 12)

-- | Standard tuning, lowest string first: E2 A2 D3 G3 B3 E4 as sounding MIDI
-- notes (NeoMusic writes guitars at sounding pitch).
guitarStrings :: [Int]
guitarStrings = [40, 45, 50, 55, 59, 64]

-- | A guitar shape: per string, lowest first, a fret (0 is open) or muted.
-- 'Exact' plays the chord's own pitches; 'Other' is another voicing of it.
data Shape = Exact [Maybe Int] | Other [Maybe Int] deriving (Eq, Show)

-- | The chord's own voicing when a hand can play it, else the most compact
-- shape with the same pitch classes over the same bass. A hand: at most four
-- fretted strings within four frets (a span of 3), frets up to 15.
guitarShape :: [Int] -> Maybe Shape
guitarShape pitches = case exact of
  s : _ -> Just (Exact s)
  [] -> Other <$> best shapes
  where
    want = sort (nub pitches)
    pcs = nub (map (`mod` 12) want)
    bass = case want of (p : _) -> p `mod` 12; [] -> 0
    -- Assign the pitches, low to high, to rising strings.
    exact = sortOn cost (filter playable (assign want guitarStrings))
    assign [] rest = [replicate (length rest) Nothing]
    assign _ [] = []
    assign (p : ps) (open : rest) =
      [Just (p - open) : s | p - open >= 0, p - open <= 15, s <- assign ps rest]
        ++ [Nothing : s | s <- assign (p : ps) rest]
    shapes = filter (\s -> playable s && covers s && bassRight s && contiguous s) (mapM options guitarStrings)
    options open = Nothing : [Just f | f <- [0 .. 12], (open + f) `mod` 12 `elem` pcs]
    sounding s = [open + f | (open, Just f) <- zip guitarStrings s]
    covers s = all (`elem` map (`mod` 12) (sounding s)) pcs
    bassRight s = case sounding s of (p : _) -> p `mod` 12 == bass; [] -> False
    contiguous s = let inner = dropWhile (not . isJust) (reverse (dropWhile (not . isJust) s)) in all isJust inner
    best [] = Nothing
    best ss = Just (minimumBy (comparing cost) ss)
    -- Lower on the neck, a smaller stretch and more strings read best.
    cost s = let fretted = [f | Just f <- s, f > 0]
              in (maybe 0 id (safeMin fretted) + span' fretted, negate (length (catMaybes s)))
    playable s = let fretted = [f | Just f <- s, f > 0] in length fretted <= 4 && span' fretted <= 3
    span' fs = case fs of [] -> 0; _ -> maximum fs - minimum fs
    safeMin fs = case fs of [] -> Nothing; _ -> Just (minimum fs)
