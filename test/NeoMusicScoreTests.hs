{-# LANGUAGE OverloadedStrings #-}
module NeoMusicScoreTests (scoreGroup) where

import Hedgehog
import qualified Hedgehog.Gen as Gen
import qualified Hedgehog.Range as Range
import Data.Either (isLeft)
import Data.List (nub, sort, sortOn, isInfixOf, isPrefixOf, tails)
import qualified Data.Map.Strict as M
import qualified Data.ByteString.Lazy as BL
import qualified Data.ByteString as BS
import qualified Data.Vector.Unboxed as VU
import qualified NeoMusic.Audio as A
import System.Directory (createDirectoryIfMissing)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Control.Exception (evaluate)
import Control.Monad (forM_)
import qualified NeoMusic.Pitch as P
import NeoMusic.Recording (Recording(..), Region(..), SampleSet(..))
import NeoMusic.Score
import NeoMusic.Language
import NeoMusic.Midi
import NeoMusic.Numeric
import NeoMusic.Sheet

perf :: Performance
perf = defaultPerformance {instruments=M.singleton "right" defaultInstrument}
-- | The old per-note features, as the signals they now are.
bendBy, swellBy :: [(Rational, Rational)] -> Phrase -> Phrase
bendBy = addPitch . Points
swellBy = scaleLevel . Points
vibratoBy, detuneBy :: Rational -> Phrase -> Phrase
vibratoBy d = addPitch (Const d :*: Osc Sine 3)
detuneBy c = addPitch (Cents (Const c))

centsOf :: Event -> Rational
centsOf e = let (_, c, _) = pitchParts (pitchShift e) in c

-- | The numeric view with its reading marks on.
marked :: NumericView
marked = plain {showMarks = True}

view :: SheetView
view = SheetView 4 "C" (M.singleton "right" Treble) False
header :: String
header = "tempo 120\ntuning 12 at C4\ninstrument right = piano staff treble\n"

scoreGroup :: Group
scoreGroup = Group "NeoMusic score and views"
  [ ("phrase axes and score laws", property $ do
      xs <- forAll (Gen.list (Range.linear 0 15) (Gen.int (Range.linear (-12) 12)))
      ds <- forAll (Gen.list (Range.singleton (length xs)) (Gen.int (Range.linear 1 8)))
      let phrase = concat (zipWith (\x d -> hit [x] (fromIntegral d/4) 0.7) xs ds)
          a = Line "right" phrase
          b = Silence (3/2)
          c = Line "right" (chord [0,4,7])
      retro (retro phrase) === phrase
      stretch 2 (stretch 3 phrase) === stretch 6 phrase
      map dur (transpose 7 phrase) === map dur phrase
      flatten ((a :>>: b) :>>: c) === flatten (a :>>: (b :>>: c))
      render perf (Silence 0 :>>: a) === render perf a
      render perf (a :>>: Silence 0) === render perf a
      left <- evalEither (render perf (a :||: c))
      right <- evalEither (render perf (c :||: a))
      sort (map show (A.notes left)) === sort (map show (A.notes right))
      A.seconds left === A.seconds right)
  , ("expanded source preserves timeline", property $ do
      xs <- forAll (Gen.list (Range.linear 0 12) (Gen.int (Range.linear (-12) 12)))
      let music = Silence (1/2) :>>: Line "right" (concatMap (\x -> hit [x] (3/4) 0.7) xs)
      text <- evalEither (prettyScore music)
      doc <- evalEither (parseDocument (header++text))
      expected <- evalEither (render perf music)
      actual <- evalEither (render (performance doc) (score doc))
      A.seconds actual === A.seconds expected
      sort (map show (A.notes actual)) === sort (map show (A.notes expected)))
  , ("functions, operators, comments and negative notes", withTests 1 $ property $ do
      doc <- evalEither (parseDocument (header++"x = 0 -2 (4 7) _:2\nf y = y [x + 1]\nright: rev [f [9:1/2]] -- done\n"))
      (beats,es) <- evalEither (flatten (score doc))
      beats === 11/2
      map (pitches . event) es === [[],[P.Step 5,P.Step 8],[P.Step (-1)],[P.Step 1],[P.Step 9]]
      map (dur . event) es === [2,1,1,1,1/2]
      scaled <- evalEither (parseDocument (header++"right: vel 0.5 [0 2]*2:1/2 & stretch 2 [7 - 1]\n"))
      (d,_) <- evalEither (flatten (score scaled))
      d === 2)
  , ("fill uses exact beats and preserves existing names", withTests 1 $ property $ do
      let readScore line = parseDocument (header ++ line)
      doc <- evalEither (readScore "right: fill 5/2 [0 & 7:2] 3")
      (beats, es) <- evalEither (flatten (score doc))
      beats === 7/2
      map onset es === [0,0,5/2]
      exact <- evalEither (readScore "right: fill 1 [0]")
      plain <- evalEither (readScore "right: 0")
      flatten (score exact) === flatten (score plain)
      case readScore "right: fill 1 [0:3/2]" of
        Left err -> assert ("phrase is 3/2 beats, requested 1" `isInfixOf` err)
        Right _ -> failure
      shadow <- evalEither (readScore "fill = 0:2\nf fill = fill\nright: f fill")
      scoreLength (score shadow) === 2)
  , ("per applies duration-preserving functions to written beat groups", withTests 1 $ property $ do
      let readPart body = parseDocument (header ++ body) >>= flatten . score
      result <- evalEither (readPart "right: per 2 pedal [0 1 2 3 4]")
      explicit <- evalEither (readPart "right: pedal [0 1] pedal [2 3] pedal [4]")
      result === explicit
      custom <- evalEither (readPart "f #v x = gate v [x]\nright: per 2 f 1/2 [0 _:2 4]")
      map (gate . event) (filter (not . null . pitches . event) (snd custom)) === [1/2,1/2]
      case readPart "right: per 2 pedal [0 1:2]" of
        Left err -> assert ("a note crosses beat 2 in right" `isInfixOf` err)
        Right _ -> failure
      assert (isLeft (readPart "right: per 2 stretch 2 [0 1]")))
  , ("section forms repeat with exact rests, conductor offsets and a continuous part transform", withTests 1 $ property $ do
      let intro = "section intro\n  right: 0 2\n"
          chorus = "section chorus\n  right: 4 5\n  left: 7:2\n"
          coda = "section coda\n  right: 1:2\n  conductor: rit 0.8 [_:2]\n"
          setup = header ++ "instrument left = sine\n"
      arranged <- evalEither (parseDocument (setup ++ intro ++ chorus ++ coda
        ++ "form: intro chorus chorus coda\nwrap right: humanize 8 [sectionMusic]"))
      written <- evalEither (parseDocument (setup ++ "right: humanize 8 [0 2 4 5 4 5 1:2]\nleft: _:2 7:2 7:2 _:2\nconductor: _:6 rit 0.8 [_:2]"))
      -- Compare actual events and onsets including generated lags; each voice
      -- may be enumerated in a different order in a parallel score.
      let scheduled doc = sortOn (\e -> (instrument e,onset e)) . filter (not . null . pitches . event) . snd <$> flatten (score doc)
      sectionSpans (sheetView arranged) === [("intro",0,2),("chorus",2,4),("chorus",4,6),("coda",6,8)]
      staffText <- evalEither (engrave (performance arranged) (sheetView arranged) (score arranged))
      assert ("\\mark \\markup \\box \"chorus\"" `isInfixOf` staffText)
      let labels = [(at,nm) | (nm,at,_) <- sectionSpans (sheetView arranged)]
      page <- evalEither (numericPageWithSections labels plain (performance arranged) (score arranged))
      assert ("section:" `isInfixOf` page && "chorus" `isInfixOf` page)
      scheduled arranged === scheduled written
      tempoNodes (score arranged) === tempoNodes (score written)
      assert (isLeft (parseDocument (setup ++ "section bad\n  right: 0\n  left: 1 2\nform: bad")))
      assert (isLeft (parseDocument (setup ++ intro ++ "form: missing")))
      assert (isLeft (parseDocument (setup ++ intro ++ "right: 0\nform: intro"))))
  , ("dictionary lyrics retain chosen phones without loading a singer", withTests 1 $ property $ do
      parseDictionaryLyrics "window_" === Right [Pronounced "window" 1 2 ["W","IH1"],
        Pronounced "window" 2 2 ["N","D","OW0"],Hold]
      parseDictionaryLyrics "window _ _" === parseDictionaryLyrics "window__"
      assert (isLeft (parseDictionaryLyrics "_ window"))
      case checkDocument (header ++ "right: syllabify \"win-dow\" [0]") of
        Left err -> assert ("win-dow=2" `isInfixOf` err)
        Right _ -> failure
      fmap (map lyricLabel) (parseDictionaryLyrics "win-dow") === fmap (map lyricLabel) (parseLyrics "win-dow")
      parseDictionaryLyrics "=fire" === Right [Pronounced "fire" 1 1 ["F","AY1","ER0"]]
      one <- evalEither (checkDocument (header ++ "right: syllabify \"=fire\" [0]"))
      fst one === 1
      parseDictionaryLyrics "mmm" === Right [Pronounced "mmm" 1 1 ["M"]]
      (_, warnings) <- evalEither (checkDocumentWithWarnings (header ++ "right: syllabify \"flibzorg\" [0]"))
      assert (any ("unknown dictionary word" `isInfixOf`) warnings)
      case checkDocument (header ++ "right: syllabify \"every window\" [0]") of
        Left err -> assert ("every=3, window=2" `isInfixOf` err)
        Right _ -> failure
      legacy <- evalEither (checkDocument (header ++ "right: \"window\" [0]"))
      fst legacy === 1)
  , ("parallel retrograde and fractional timing", withTests 1 $ property $ do
      doc <- evalEither (parseDocument (header++"right: rev [0 & 7:2]"))
      (_,es) <- evalEither (flatten (score doc))
      [(onset e,pitches (event e)) | e <- es] === [(1,[P.Step 0]),(0,[P.Step 7])]
      let phrase = concat (replicate 10 (hit [0] (1/3) 1))
          a = Line "right" phrase
      timeline <- evalEither (render perf a)
      map A.start (A.notes timeline) === [fromRational (i/3)*0.5 | i <- [0..9]]
      assert (isLeft (midi perf {bpm=1e-320} (Silence 0))))
  , ("language rejects malformed and ambiguous inputs", withTests 1 $ property $ do
      mapM_ (assert . isLeft . parseDocument . (header++))
        ["right: 0:1/0", "right: 0:-1", "right: unknown", "a = b\nb = a\nright: a"
        ,"f x = x\nright: f", "right: vel 2 0", "right: [0", "instrument right = sine"
        ,"a = 1\na = 2\nright: a", "right: [0]*-1", "right: 9223372036854775808"]
      assert (isLeft (parseDocument "instrument x = sine pan 2\nx: 0"))
      assert (isLeft (withRhythm [] (n 0))))
  , ("sheet and audio agree exactly on onset and gate", withTests 1 $ property $ do
      let music = Silence (3/2) :>>: (Line "right" (hit [0,4,7] 3 0.8) :||: Line "right" (n 12 <> n 11))
      timeline <- evalEither (render perf music)
      events <- evalEither (sheetEvents perf view music)
      sort [(A.start v,A.duration v) | v <- A.notes timeline] ===
        sort [(fromRational t*0.5,fromRational d*0.5) | (_,t,d,ps,_) <- events, _ <- ps]
      sheet <- evalEither (engrave perf view music)
      assert ("~" `isInfixOf` sheet && "\\\\" `isInfixOf` sheet))
  , ("strict sheet/MIDI bounds and exact tick resolution", withTests 1 $ property $ do
      let micro = perf {instruments=M.singleton "right" defaultInstrument {tuning=P.Tuning 440 (2 ** (1/24))}}
          note = Line "right" (n 0)
      let percussion = perf {instruments=M.singleton "right" defaultInstrument {timbre=A.Classic A.kick, pitchIdentity=Unpitched}}
      assert (isLeft (midi percussion note))
      assert (isLeft (engrave percussion view note))
      assert (isLeft (midi micro note))
      assert (isLeft (engrave micro view note))
      assert (isLeft (engrave perf view (Line "right" (hit [0] (1/3) 1))))
      assert (isLeft (engrave perf view (Line "right" (n 60))))
      unisons <- evalEither (midi perf (note :||: note))
      BL.take 2 (BL.drop 10 unisons) === BL.pack [0,3]
      assert (isLeft (midi perf (Line "right" (hit [0] (1/32768) 1))))
      bytes <- evalEither (midi perf (Line "right" (hit [0] (1/3) 1 <> hit [0] (2/3) 0.5)))
      BL.take 4 bytes === "MThd"
      BL.take 6 (BL.drop 8 bytes) === BL.pack [0,1,0,2,0,3]
      assert (BS.pack [0,0x90,60,127,1,0x80,60,0,0,0x90,60,64] `BS.isInfixOf` BL.toStrict bytes))
  , ("numeric view preserves steps, durations and independent voices", withTests 1 $ property $ do
      let line = Line "voice" (n 1 <> n 2 <> n 3 <> n (-1) <> n 0 <> chord [4,5,6])
      numeric plain line === Right "voice: 1 2 3 -1 0 (4 5 6)\n"
      numeric plain (Silence 2 :>>: Line "micro" (hit [1] (1/3) 1)) === Right "micro: _:2 1:1/3\n"
      lanes <- evalEither (numericLanes (Line "a" (n 0) :||: Line "a" (hit [4] 2 1)))
      map (sum . map dur . snd) lanes === [2,2]
      length lanes === 2
      let unsafe = defaultPerformance {instruments=M.singleton "<unsafe>" defaultInstrument}
      html <- evalEither (numericHtml plain unsafe (Line "<unsafe>" (n 0)))
      assert ("&lt;unsafe&gt;" `isInfixOf` html && not ("<unsafe>" `isInfixOf` html)))
  , ("numeric lanes align on shared onsets", withTests 1 $ property $ do
      let hands = Line "a" (hit [0] 2 1 <> n 1) :||: Line "b" (n 5 <> n 6 <> n 7)
      numeric plain hands === Right "a: 0:2   1\nb: 5   6 7\n"
      -- A gap inside one lane still gets its own column in the others.
      numeric plain (Line "a" (n 0 <> hush 1 <> n 2) :||: Line "b" (hit [4] 3 1)) === Right "a: 0   _ 2\nb: 4:3\n"
      -- Wrapping only splits between columns, so every system stays aligned.
      let long = Line "right" (concatMap n [0..40]) :||: Line "right" (hit [-12] 41 1)
      page <- evalEither (numericPage plain perf long)
      let systemsOf = filter (\l -> "right / " `isPrefixOf` l) (lines page)
      assert (length systemsOf > 2 && all ((<= 80) . length) systemsOf))
  , ("legend states tempo, tuning and keys beside the numbers", withTests 1 $ property $ do
      doc <- evalEither (parseDocument (header++"instrument left = piano staff bass\nright: 0 7\nleft: -12\n"))
      page <- evalEither (numericPage plain (performance doc) (score doc))
      let legendLines = takeWhile (not . null) (lines page)
      legendLines === ["tempo 120, durations in beats (default 1)"
                      ,"right, left: 12-EDO, 0 = C4"
                      ,"  keys: -12=C3 0=C4 7=G4"]
      micro <- evalEither (parseDocument "tuning 24 at A4\ninstrument m = sine\nm: 0 1\n")
      microPage <- evalEither (numericPage plain (performance micro) (score micro))
      assert ("m: 24-EDO, 0 = 440.0 Hz" `isInfixOf` microPage && not ("keys:" `isInfixOf` microPage))
      assert (isLeft (numericPage plain perf (Line "nobody" (n 0)))))
  , ("held expression bounds use only the held value", withTests 1 $ property $ do
      let held = Start (Points [(0, 1/2), (1, -1)])
      signalBounds held === (1/2, 1/2)
      d <- evalEither (parseDocument (header ++ "right: level (start (0.5 -> -1)) [0]"))
      timeline <- evalEither (render (performance d) (score d))
      map (\v -> A.contourAt (A.loudness v) 1) (A.notes timeline) === [0.5]
      _ <- evalEither (A.renderTimelineMix (A.defaultMix 8000) timeline)
      _ <- evalEither (midi (performance d) (score d))
      assert (isLeft (parseDocument (header ++ "right: level (start (-1 -> 1)) [0]")))
      -- Oscillators at the onset have an exact value too.
      constantValue (Start (Osc Sine 3)) === Just 0
      constantValue (Start (Osc Square 3)) === Just 1
      signalBounds (Start (Const 1 :+: Osc Sine 3)) === (1, 1))
  , ("MIDI validates the effective conductor tempo", withTests 1 $ property $ do
      let slow = perf {bpm = 1}
          music = Line "right" (n 0)
          conducted = Tempo (steady 120) music
      tempoChanges slow conducted === Right [(0, 500000)]
      actual <- evalEither (midi slow conducted)
      expected <- evalEither (midi perf music)
      actual === expected
      -- An uncovered span still needs the base tempo, including trailing silence.
      assert (isLeft (midi slow (conducted :>>: Silence 1)))
      assert (isLeft (midi slow music))
      assert (isLeft (midi slow (Silence 0))))
  , ("unit-ratio tuning keeps cents independent of steps", withTests 1 $ property $ do
      let p = perf {instruments = M.singleton "right" defaultInstrument {tuning = P.Tuning 220 1}}
          ramp = Points [(0,0),(1,100)]
          contourOf sig = do
            t <- evalEither (render p (Line "right" (addPitch sig (n 7))))
            _ <- evalEither (A.renderTimelineMix (A.defaultMix 8000) t)
            pure (A.pitchMod (head (A.notes t)))
      ignored <- contourOf (Points [(0,0),(1,12)])
      map (A.contourAt ignored) [0, 0.5, 1] === [0,0,0]
      mapM_ (\sig -> do
        c <- contourOf sig
        assert (abs (A.contourAt c 0.5 - 1/24) < 1e-12))
        [Cents ramp, Const (1/2) :*: Cents (Const 2 :*: ramp)
        , Cents ramp :+: Points [(0,0),(1,12)]]
      held <- contourOf (Start (Cents (Points [(0,50),(1,100)])))
      assert (abs (A.contourAt held 1 - 1/24) < 1e-12)
      -- Mixed step/cents arithmetic also keeps its meaning in ordinary,
      -- microtonal and descending tunings.
      mapM_ (\r -> do
        let tuned = p {instruments = M.singleton "right" defaultInstrument {tuning = P.Tuning 220 r}}
            shape = Points [(0,1),(1,2)] :*: (Points [(0,0),(1,12)] :+: Cents ramp)
        t <- evalEither (render tuned (Line "right" (addPitch shape (n 0))))
        let c = A.pitchMod (head (A.notes t))
        assert (and [abs (A.contourAt c u - (1+u)*u*(12*logBase 2 r + 1/12)) < 1e-10
                    | u <- [0,0.25,0.5,0.75,1]])) [1, 2**(1/12), 2**(1/24), 2**(-1/12)]
      -- Products of two cents-valued terms have no finite step conversion here.
      assert (isLeft (render p (Line "right" (addPitch (Cents ramp :*: Cents ramp) (n 0))))))
  , ("level scales, so nested levels compose", property $ do
      a <- forAll (Gen.double (Range.linearFrac 0 1))
      b <- forAll (Gen.double (Range.linearFrac 0 1))
      let phrase = hit [0] 1 0.8 <> hit [4] 1 0.4
          by x = scaleLevel (Const (toRational x))
          close x y = abs (x - y) < 1e-12
      let amplitude e = valueAt 0 1 0 (level e)
      assert (and (zipWith close (map amplitude (by a (by b phrase))) (map amplitude (by (a*b) phrase))))
      map strength (by a phrase) === map strength phrase
      doc <- evalEither (parseDocument (header++"right: vel 0.5 [0 vel 0.6 [4] 7]\n"))
      (_,es) <- evalEither (flatten (score doc))
      map (vel . event) es === [0.5, 0.3, 0.5])
  , ("score validation is independent of the legacy tree", withTests 1 $ property $ do
      let note = Line "right" (n 0)
      validate perf note === Right ()
      assert (isLeft (validate perf (Line "missing" (n 0))))
      assert (isLeft (validate perf {bpm=0} note))
      mapM_ (\i -> assert (isLeft (validate perf {instruments=M.singleton "right" i} note)))
        [ defaultInstrument {pan=1.5}, defaultInstrument {gain= -1}, defaultInstrument {send=2}
        , defaultInstrument {tuning=P.Tuning 0 2}, defaultInstrument {timbre=A.Classic A.pianoPatch {A.resonance=1}} ]
      -- Declared-but-unused instruments are still checked.
      assert (isLeft (validate perf {instruments=M.insert "spare" defaultInstrument {pan=9} (instruments perf)} note)))
  , ("gate: sounding length is a ratio, separate from occupied time", property $ do
      xs <- forAll (Gen.list (Range.linear 1 12) (Gen.int (Range.linear (-12) 12)))
      g <- forAll (Gen.element [1/4, 1/2, 3/4, 1, 3/2, 2])
      k <- forAll (Gen.element [1/3, 1/2, 2, 3])
      let phrase = concatMap n xs
          gated = scaleGate g phrase
      -- Articulation survives stretching, and gates never move onsets or change length.
      map gate (stretch k gated) === map gate gated
      fmap (map onset . snd) (flatten (Line "right" gated)) === fmap (map onset . snd) (flatten (Line "right" phrase))
      scoreLength (Line "right" gated) === scoreLength (Line "right" phrase)
      map gate (scaleGate 2 (scaleGate g phrase)) === map gate (scaleGate (2*g) phrase)
      timeline <- evalEither (render perf (Line "right" gated))
      map A.duration (A.notes timeline) === replicate (length xs) (fromRational (g * 1/2))
      assert (isLeft (render perf (Line "right" (withGate 0 phrase)))))
  , ("pedal holds every note to the end of its own score", withTests 1 $ property $ do
      let held = pedal (Line "right" (n 0 <> rest <> n 4 <> hit [7] 2 1))
      (_, es) <- evalEither (flatten held)
      map (gate . event) es === [5, 1, 3, 1]
      -- Inside a larger score, pedal ends where its own section ends.
      doc <- evalEither (parseDocument (header++"right: pedal [0 [4 & 7:2]] 9\n"))
      (_, ds) <- evalEither (flatten (score doc))
      [(onset e, gate (event e)) | e <- ds] === [(0,3),(1,2),(1,1),(3,1)]
      staccatoDoc <- evalEither (parseDocument (header++"right: gate 1/2 [0 gate 1/2 [4]]\n"))
      (_, ss) <- evalEither (flatten (score staccatoDoc))
      map (gate . event) ss === [1/2, 1/4]
      assert (isLeft (parseDocument (header++"gate = 0\nright: gate\n")))
      -- The canonical source round-trips gates.
      text <- evalEither (prettyScore (score staccatoDoc))
      again <- evalEither (parseDocument (header++text))
      (_, rs) <- evalEither (flatten (score again))
      sort [(onset e, gate (event e)) | e <- rs, not (null (pitches (event e)))] === sort [(onset e, gate (event e)) | e <- ss])
  , ("gate in MIDI, staff and numeric views", withTests 1 $ property $ do
      short <- evalEither (midi perf (Line "right" (staccato (n 0))))
      assert (BS.pack [0,0x90,60,127,1,0x80,60,0] `BS.isInfixOf` BL.toStrict short)
      -- A note ringing past the score's end extends the track instead of being cut.
      ringing <- evalEither (midi perf (Line "right" (withGate 2 (n 0))))
      assert (BS.pack [0,0x90,60,127,2,0x80,60,0,0,0xff,0x2f,0] `BS.isInfixOf` BL.toStrict ringing)
      -- Legato repeats of one pitch overlap, so they take separate channels.
      legato <- evalEither (midi perf (Line "right" (withGate (3/2) (n 0 <> n 0))))
      BL.take 2 (BL.drop 10 legato) === BL.pack [0,3]
      sheet <- evalEither (engrave perf view (Line "right" (staccato (n 0) <> scaleGate (3/4) (n 2) <> withGate 2 (hit [4] 6 1))))
      -- Articulation goes on a note's first segment; "let ring" on its last tied segment.
      assert ("c'4-. d'4-_ e'2~ | e'1\\laissezVibrer |" `isInfixOf` sheet)
      numeric marked (Line "right" (staccato (n 0) <> withGate 2 (n 4) <> n 7)) === Right "right: 0' 4~ 7\n"
      -- The default view is just the numbers.
      numeric plain (Line "right" (staccato (n 0) <> withGate 2 (n 4) <> n 7)) === Right "right: 0 4 7\n"
      page <- evalEither (numericPage marked perf (Line "right" (staccato (n 0))))
      assert ("' = detached: sounds shorter than written" `isInfixOf` page && not ("~ = rings" `isInfixOf` page)))
  , ("tempo laws: identity, composition, stretch, closed form", property $ do
      xs <- forAll (Gen.list (Range.linear 1 10) (Gen.int (Range.linear (-12) 12)))
      ds <- forAll (Gen.list (Range.singleton (length xs)) (Gen.element [1/4, 1/2, 1, 3/2, 2]))
      a <- forAll (Gen.element [1/3, 1/2, 3/4, 1, 5/4, 2])
      b <- forAll (Gen.element [1/2, 2/3, 1, 3/2])
      let line = Line "right" (concat (zipWith (\x d -> hit [x] d 1) xs ds))
          times sc = do
            t <- evalEither (render perf sc)
            pure (A.seconds t, [(A.start v, A.duration v) | v <- A.notes t])
          close (s1, n1) (s2, n2) = abs (s1 - s2) < 1e-9 && length n1 == length n2
            && and [abs (x - y) < 1e-9 && abs (u - w) < 1e-9 | ((x, u), (y, w)) <- zip n1 n2]
      plain <- times line
      same <- times (Tempo (steady 1) line)
      assert (close plain same)
      nested <- times (Tempo (steady a) (Tempo (steady b) line))
      product' <- times (Tempo (steady (a * b)) line)
      assert (close nested product')
      -- Log-linear ramps over the same span multiply into one ramp.
      ramps <- times (Tempo (Ramp 1 a) (Tempo (Ramp b 1) line))
      oneRamp <- times (Tempo (Ramp b a) line)
      assert (close ramps oneRamp)
      -- Audio can't tell a constant speed from rewritten durations.
      slower <- times (Tempo (steady (1 / a)) line)
      stretched <- times (mapPhrases (stretch a) line)
      assert (close slower stretched)
      (whole, _) <- times (Tempo (Ramp 1 (1/2)) (Line "right" (hit [0] 4 1)))
      assert (abs (whole - 0.5 * 4 / log 2) < 1e-12))
  , ("tempo laws: swing keeps beats, locality, monotone clock", property $ do
      xs <- forAll (Gen.list (Range.linear 2 16) (Gen.int (Range.linear (-12) 12)))
      let eighths = Line "right" (concatMap (\x -> hit [x] (1/2) 1) xs)
      straight <- evalEither (render perf eighths)
      swingRender <- evalEither (render perf (Tempo (swung 1 (2/3)) eighths))
      let pairs = zip3 [0 :: Int ..] (A.notes straight) (A.notes swingRender)
      assert (and [abs (A.start u - A.start v) < 1e-12 | (i, u, v) <- pairs, even i])
      assert (and [abs (A.start v - (A.start u - 0.25 + 0.5 * 2/3)) < 1e-12 | (i, u, v) <- pairs, odd i])
      -- Whole pairs keep the total; an unpaired last eighth is played long.
      if even (length xs) then assert (abs (A.seconds swingRender - A.seconds straight) < 1e-12)
        else assert (abs (A.seconds swingRender - (A.seconds straight - 0.25 + 0.5 * 2/3)) < 1e-12)
      -- A slowed middle section leaves earlier notes alone and shifts later ones evenly.
      let before = Line "right" (n 0 <> n 1)
          middle = Line "right" (n 2 <> n 3 <> n 4)
          after = Line "right" (n 5 <> n 6)
      flat <- evalEither (render perf (before :>>: middle :>>: after))
      warped <- evalEither (render perf (before :>>: Tempo (Ramp 1 (1/2)) middle :>>: after))
      let starts t = map A.start (A.notes t)
          extra = 0.5 * (3 / log 2) - 0.5 * 3
      take 2 (starts warped) === take 2 (starts flat)
      assert (and [abs (w - f - extra) < 1e-9 | (w, f) <- drop 5 (zip (starts warped) (starts flat))])
      -- Nested and overlapping shapes still give a strictly increasing clock.
      shape1 <- forAll (Gen.element [steady 1, steady (1/3), Ramp 2 (1/2), swung 1 (3/5)])
      shape2 <- forAll (Gen.element [steady 3, Ramp (1/4) 1, swung (1/2) (1/3)])
      clocked <- evalEither (render perf (Tempo shape1 (eighths :||: Tempo shape2 (Line "right" (concatMap n xs)))))
      let ordered = sortOn fst [(A.start v, ()) | v <- A.notes clocked]
      assert (all (\(u, w) -> fst u <= fst w) (zip ordered (drop 1 ordered))))
  , ("MIDI tempo map plays back at the audio's times", property $ do
      xs <- forAll (Gen.list (Range.linear 1 12) (Gen.int (Range.linear (-12) 12)))
      ds <- forAll (Gen.list (Range.singleton (length xs)) (Gen.element [1/4, 1/2, 3/4, 1, 2]))
      g <- forAll (Gen.element [1/2, 1, 3/2])
      shape <- forAll (Gen.element [steady (2/3), Ramp 1 (1/2), Ramp (1/2) (3/2), swung 1 (2/3), Cycle [(1, Ramp 1 (1/2)), (1/2, steady 2)]])
      -- Lagged notes (humanizing) must be stepped where they actually sound.
      late <- forAll (Gen.element [0, 1/8, 1/3, -1/16])
      let line = Line "right" (addLag late (withGate g (concat (zipWith (\x d -> hit [x] d 1) xs ds))))
          music = Line "right" (n 0) :>>: Tempo shape line :>>: Line "right" (n 7)
      changes <- evalEither (tempoChanges perf music)
      timeline <- evalEither (render perf music)
      (_, es) <- evalEither (flatten music)
      -- Seconds at a written beat, from the emitted microseconds-per-quarter steps.
      let played b = sum [ fromInteger us * fromRational (min b x1 - x0) / 1e6
                         | ((x0, us), x1) <- zip changes (map fst (drop 1 changes) ++ [b]), x0 < b ]
          pitched = [e | e <- es, not (null (pitches (event e)))]
      assert (and [ abs (played (onset e + lag (event e)) - A.start v) < 1e-6
                    && abs (played (onset e + lag (event e) + dur (event e) * gate (event e)) - (A.start v + A.duration v)) < 1e-6
                  | (e, v) <- zip pitched (A.notes timeline) ]))
  , ("tempo in the language, staff and numeric views", withTests 1 $ property $ do
      doc <- evalEither (parseDocument (header++"right: 0 speed 1 -> 3/4 [2 4] swing 2/3 [5:1/2 7:1/2] hold 2 [9] 0\n"))
      map (\(t0, len, shape) -> (t0, len, shape)) (tempoNodes (score doc)) ===
        [(1, 2, Ramp 1 (3/4)), (3, 1, swung 1 (2/3)), (4, 1, steady (1/2))]
      mapM_ (assert . isLeft . parseDocument . (header++))
        ["right: speed 0 [0]", "right: swing 3/2 [0]", "right: swing 1 [0]", "right: hold 0 [0]", "right: speed 1 -> [0]"]
      reversed <- evalEither (parseDocument (header++"right: rev [speed 1 -> 1/2 [0 2] swing 1/3 [4:1/2 5:1/2]]\n"))
      map (\(_, _, shape) -> shape) (tempoNodes (score reversed)) === [swung 1 (2/3), Ramp (1/2) 1]
      -- Canonical source keeps the clock: tempo nodes are written over rests.
      text <- evalEither (prettyScore (score doc))
      again <- evalEither (parseDocument (header++text))
      t1 <- evalEither (render perf (score doc))
      t2 <- evalEither (render perf (score again))
      assert (abs (A.seconds t1 - A.seconds t2) < 1e-12)
      assert (and [abs (A.start u - A.start v) < 1e-12 | (u, v) <- zip (sortOn A.start (A.notes t1)) (sortOn A.start (filter ((> 0) . A.velocity) (A.notes t2)))])
      sheet <- evalEither (engrave perf view (score doc))
      assert (all (`isInfixOf` sheet)
        ["\\new Dynamics", "\\tempo 4 = 120", "\"rit.\"", "\"a tempo, Swing\"", "\"Straight\"", "a'4\\fermata"])
      page <- evalEither (numeric plain (score doc))
      assert (all (`isInfixOf` page) ["speed 1 -> 3/4", "a tempo, swing 2/3", "straight, hold 2"])
      -- A score without tempo changes prints no tempo lane.
      plain <- evalEither (numeric plain (Line "right" (n 0)))
      assert (not ("tempo" `isInfixOf` plain)))
  , ("signals: pitch adds, level multiplies, glide joins successors", withTests 1 $ property $ do
      let up = [(0, 0), (1, 2)]
          scoop = [(0, -1), (1/2, 0)]
          [single] = bendBy up (bendBy scoop (n 0))
      pitchShift single === Points up :+: Points scoop
      merged <- evalEither (render perf (Line "right" [single]))
      -- One pitch contour in octaves: the sum of both shapes everywhere.
      let near x y = abs (x - y) < 1e-9
          [bent] = A.notes merged
      assert (and [near (12 * A.contourAt (A.pitchMod bent) u) y | (u, y) <- [(0, -1), (1/2, 1), (1, 2), (3/4, 3/2)]])
      quiet <- evalEither (render perf (Line "right" (swellBy [(0, 1/2), (1, 1/2)] (swellBy [(0, 1), (1, 1/2)] (n 0)))))
      [near (A.contourAt (A.loudness v) 1) (1/4) && near (A.contourAt (A.loudness v) 0) (1/2) | v <- A.notes quiet] === [True]
      -- Constant parts stay note properties: strength, and frequency.
      strong <- evalEither (render perf (Line "right" (scaleStrength (Const (1/2)) (addPitch (Const 12) (n 0)))))
      octaveUp <- evalEither (render perf (Line "right" (n 12)))
      [(A.velocity v, A.pitchMod v, A.loudness v) | v <- A.notes strong] === [(0.5, A.Flat 0, A.Flat 1)]
      assert (and [near (A.hz u) (A.hz v) | (u, v) <- zip (A.notes strong) (A.notes octaveUp)])
      -- glide: 0 slides to 4, 4 to 7, 7 has no successor; the chord and the rest stop it.
      (_, es) <- evalEither (flatten (glide (1/4) (Line "right" (n 0 <> n 4 <> n 7 <> chord [0, 4] <> rest <> n 2))))
      map (pitchShift . event) es === [Points [(0,0),(3/4,0),(1,4)], Points [(0,0),(3/4,0),(1,3)], Const 0, Const 0, Const 0, Const 0]
      -- Across separate lines too (the language makes one line per note), but not
      -- when two parallel notes could follow.
      (_, gs) <- evalEither (flatten (glide (1/2) (Line "right" (n 0) :>>: Line "right" (n 2))))
      map (pitchShift . event) gs === [Points [(0,0),(1/2,0),(1,2)], Const 0]
      (_, amb) <- evalEither (flatten (glide (1/2) (Line "right" (n 0) :>>: (Line "right" (n 2) :||: Line "right" (n 5)))))
      map (pitchShift . event) amb === [Const 0, Const 0, Const 0]
      -- Bounds: a level that can go below 0 is rejected; tremolo above 0 is fine.
      assert (isLeft (render perf (Line "right" (swellBy [(0, -1)] (n 0)))))
      assert (isLeft (render perf (Line "right" (scaleLevel (Osc Sine 2) (n 0)))))
      _ <- evalEither (render perf (Line "right" (scaleLevel (Const (3/4) :+: Const (1/4) :*: Osc Sine 4) (n 0))))
      assert (isLeft (render perf (Line "right" (scaleLevel (Cents (Const 3)) (n 0)))))
      assert (isLeft (render perf (Line "right" (bendBy [(1, 0), (0, 1)] (n 0))))))
  , ("signals: a bend really moves the pitch; oscillators count beats", withTests 1 $ property $ do
      -- A sine at C4 bending up an octave over 1 s: twice the zero crossings by the end.
      let sinePerf = perf {bpm = 60, instruments = M.singleton "right" defaultInstrument {timbre = A.Classic A.sinePatch}}
      (l, _) <- evalEither (A.renderTimelineMix (A.defaultMix 8000) =<< render sinePerf (Line "right" (bendBy [(0, 0), (1, 12)] (n 0))))
      let crossings a b = length [() | i <- [a .. b - 2], l VU.! i <= 0, l VU.! (i + 1) > 0]
          early = crossings 0 800
          late = crossings 7200 8000
      assert (early >= 25 && early <= 29 && late >= 47 && late <= 53)
      plain <- evalEither (A.renderTimelineMix (A.defaultMix 8000) =<< render sinePerf (Line "right" (n 0)))
      vibrated <- evalEither (A.renderTimelineMix (A.defaultMix 8000) =<< render sinePerf (Line "right" (vibratoBy (1/2) (n 0))))
      assert (fst plain /= fst vibrated)
      -- A square trill at 8 cycles a beat: cycles over a note = rate x sounding beats.
      let trill = addPitch (Const (1/2) :+: Const (1/2) :*: Osc Square 8)
          cyclesIn phrase = do
            t <- evalEither (render perf (Line "right" phrase))
            let [v] = A.notes t
                ys = [A.contourAt (A.pitchMod v) (fromIntegral k / 4096) | k <- [0 .. 4096 :: Int]]
            -- The constant half goes to the frequency, so the varying part swings
            -- around 0; each cycle ends with a rise into the next (the last at u = 1).
            pure (length [() | (a, b) <- zip ys (drop 1 ys), a < 0, b > 0])
      one <- cyclesIn (trill (n 0))
      two <- cyclesIn (trill (hit [0] 2 1))
      half <- cyclesIn (trill (withGate (1/2) (hit [0] 2 1)))
      (one, two, half) === (8, 16, 8))
  , ("signals in the language, prelude, MIDI, staff and numeric views", withTests 1 $ property $ do
      doc <- evalEither (parseDocument (header++"instrument left = piano staff bass\nright: glide 1/2 [0 4] bend {0:0 1/2:1 1:0} [7] swell 1 -> 1/2 [9]\nleft: vibrato 1/4 [-12:4]\n"))
      (_, es) <- evalEither (flatten (score doc))
      [pitchShift (event e) | e <- es, instrument e == "right"] ===
        [Points [(0,0),(1/2,0),(1,4)], Const 0, Points [(0,0),(1/2,1),(1,0)], Const 0]
      [level (event e) | e <- es, instrument e == "right"] === [Const 1, Const 1, Const 1, Points [(0,1),(1,1/2)]]
      [pitchShift (event e) | e <- es, instrument e == "left"] === [Const (1/4) :*: Osc Sine 3]
      -- The primitives directly, and the forms the old fields couldn't say.
      let first src = do
            d <- evalEither (parseDocument (header ++ "right: " ++ src ++ "\n"))
            (_, xs) <- evalEither (flatten (score d))
            case xs of
              x : _ -> pure (event x)
              [] -> failure
      mixed <- first "pitch (2 + cents 14) [0]"
      pitchParts (pitchShift mixed) === (2, 14, Const 0)
      arrow <- first "pitch 0 -> 1 [0]"
      braces <- first "pitch {0:0 1:1} [0]"
      pitchShift arrow === pitchShift braces
      tremolo <- first "level (3/4 + 1/4 * sine 4) [0]"
      level tremolo === Const (3/4) :+: Const (1/4) :*: Osc Sine 4
      mapM_ (assert . isLeft . parseDocument . (header++))
        [ "right: glide 2 [0 4]", "right: bend 1 -> [0]", "right: bend {0:0 0} [0]"
        , "right: level (sine 2) [0]", "right: stretch (sine 1) [0]", "right: [0]*{0:1 1:2}"
        , "right: pitch 1 / (sine 1) [0]", "right: level (cents 3) [0]" ]
      assert (isLeft (parseDocument "instrument x = sine vibrato-rate 6\nx: 0"))
      text <- evalEither (prettyScore (score doc))
      again <- evalEither (parseDocument (header++"instrument left = piano staff bass\n"++text))
      (_, rs) <- evalEither (flatten (score again))
      sort [(instrument e, onset e, show (pitchShift (event e)), show (level (event e))) | e <- rs, not (null (pitches (event e)))]
        === sort [(instrument e, onset e, show (pitchShift (event e)), show (level (event e))) | e <- es]
      -- MIDI: a bend sets the channel's range, then moves the bend wheel.
      bent <- evalEither (midi perf (Line "right" (bendBy [(0, 0), (1, 2)] (n 0))))
      let bytes = BL.toStrict bent
      assert (BS.pack [0,0xb0,101,0,0,0xb0,100,0,0,0xb0,6,2] `BS.isInfixOf` bytes)
      assert (BS.pack [0,0xe0,0,64,0,0x90,60,127] `BS.isInfixOf` bytes)
      assert (BS.pack [1,0xe0,0,96] `BS.isInfixOf` bytes)  -- halfway: one semitone of two
      -- A curved note never shares a channel with a note it overlaps; a plain
      -- strength is velocity, not expression.
      shared <- evalEither (midi perf (Line "right" (bendBy [(0, 0), (1, 1)] (n 0)) :||: Line "right" (n 4)))
      BL.take 2 (BL.drop 10 shared) === BL.pack [0,3]
      softer <- evalEither (midi perf (Line "right" (scaleStrength (Const (1/2)) (n 0)) :||: Line "right" (n 4)))
      BL.take 2 (BL.drop 10 softer) === BL.pack [0,2]
      -- A chord's tones share their curves, so they share one channel: even
      -- sixteen tones under one expression fit (conductor + one track).
      wide <- evalEither (midi perf (Line "right" (scaleLevel (Const (1/2)) (hit [0 .. 15] 2 1))))
      BL.take 2 (BL.drop 10 wide) === BL.pack [0,2]
      swelled <- evalEither (midi perf (Line "right" (swellBy [(0,1/4),(1,1)] (hit [0, 4, 7] 2 1))))
      BL.take 2 (BL.drop 10 swelled) === BL.pack [0,2]
      -- Each curve is emitted once per channel, not once per tone.
      let expressions b = length [() | i <- [0 .. BS.length b - 3], BS.index b i == 0xb0, BS.index b (i+1) == 11]
      -- Retrograde plays each note's own curves backwards too, and is still
      -- its own inverse.
      let bent = bendBy [(0,0),(1/4,1),(1,2)] (n 0)
      map pitchShift (retro bent) === [Points [(0,2),(3/4,1),(1,0)]]
      map level (retro (swellBy [(0,1/4),(1,1)] (n 0 <> n 2))) === replicate 2 (Points [(0,1),(1,1/4)])
      retro (retro bent) === bent
      swellOne <- evalEither (midi perf (Line "right" (swellBy [(0,1/4),(1,1)] (hit [0] 2 1))))
      expressions (BL.toStrict swelled) === expressions (BL.toStrict swellOne)
      sheet <- evalEither (engrave perf view (Line "right" (bendBy [(0,0),(1,4)] (n 0) <> n 4 <> vibratoBy (1/4) (n 7) <> swellBy [(0,1),(1,1/2)] (n 9))))
      assert (all (`isInfixOf` sheet) ["c'4\\glissando e'4", "g'4^\\markup \\italic \"vib.\"", "a'4_\\markup \\italic \"dim.\""])
      numeric marked (Line "right" (bendBy [(0,0),(1,1)] (n 0) <> vibratoBy (1/4) (n 2) <> swellBy [(0,1),(1,0)] (n 4) <> bendBy [(0,0),(1/2,1),(1,0)] (n 5)))
        === Right "right: 0/ 2w 4> 5^\n"
      -- A constant step offset reads exactly, like cents.
      numeric plain (Line "right" (addPitch (Const (1/2)) (n 4))) === Right "right: 4+1/2\n"
      page <- evalEither (numericPage marked perf (Line "right" (vibratoBy (1/4) (n 2))))
      plainPage <- evalEither (numericPage plain perf (Line "right" (vibratoBy (1/4) (n 2))))
      assert (not ("vibrato" `isInfixOf` plainPage) && "right: 2" `isInfixOf` plainPage)
      assert ("w = vibrato" `isInfixOf` page && not ("/ = pitch" `isInfixOf` page)))
  , ("cents: a fine offset under the steps, in every view", withTests 1 $ property $ do
      -- 100 cents is one 12-EDO step; offsets add; transposing keeps them; inverting mirrors them.
      a <- evalEither (render perf (Line "right" (detuneBy 100 (n 0))))
      b <- evalEither (render perf (Line "right" (n 1)))
      assert (and [abs (A.hz u / A.hz v - 1) < 1e-12 | (u, v) <- zip (A.notes a) (A.notes b)])
      map centsOf (detuneBy 5 (detuneBy (-19) (n 4))) === [-14]
      map centsOf (transpose 7 (detuneBy 3 (n 0))) === [3]
      [(pitches e, centsOf e) | e <- invert (detuneBy 3 (n 4))] === [([P.Step (-4)], -3)]
      map centsOf (detuneBy 9 rest) === [0]
      doc <- evalEither (parseDocument (header++"right: 0:4 & cents -14 [4:4] & cents 1/2 [7:4]\n"))
      (_, es) <- evalEither (flatten (score doc))
      sort (map (centsOf . event) es) === [-14, 0, 1/2]
      text <- evalEither (prettyScore (score doc))
      again <- evalEither (parseDocument (header++text))
      (_, rs) <- evalEither (flatten (score again))
      sort [centsOf (event e) | e <- rs, not (null (pitches (event e)))] === [-14, 0, 1/2]
      -- MIDI: the key is the step, the offset a constant bend on its own channel.
      half <- evalEither (midi perf (Line "right" (detuneBy 50 (n 0))))
      assert (BS.pack [0,0xb0,6,1] `BS.isInfixOf` BL.toStrict half)
      assert (BS.pack [0,0xe0,0,96,0,0x90,60,127] `BS.isInfixOf` BL.toStrict half)
      numeric plain (Line "right" (detuneBy (-14) (n 4) <> n 7)) === Right "right: 4-14c 7\n"
      sheet <- evalEither (engrave perf view (Line "right" (detuneBy (-14) (n 4))))
      assert ("e'4^\\markup \\small \"-14¢\"" `isInfixOf` sheet))
  , ("staff carries the numeric notation under the notes", withTests 1 $ property $ do
      let numbered = view {numbers = True}
          music = Line "right" (n 0 <> chord [0, 4, 7] <> hit [12] 2 1) :||: Line "right" (hush 2 <> n 2 <> n 4)
      sheet <- evalEither (engrave perf numbered music)
      assert (all (`isInfixOf` sheet)
        [ "c'4_\\markup \\small \"0\""
        , "\\center-column { \"7\" \"4\" \"0\" }"
        , "Numbers under the notes are Neo steps: 0 = C4"
        , "{ s2 d'4" ])  -- the second voice's gap is an invisible spacer
      plain <- evalEither (engrave perf view music)
      assert (not ("Neo steps" `isInfixOf` plain) && not ("_\\markup \\small \"0\"" `isInfixOf` plain)))
  , ("number parameters: arithmetic, notes, whole numbers, kinds", withTests 1 $ property $ do
      let events src = do
            doc <- evalEither (parseDocument (header ++ src))
            (_, es) <- evalEither (flatten (score doc))
            pure es
          rejects src = assert (isLeft (parseDocument (header ++ src)))
      -- Arithmetic with parentheses; a fraction is still division.
      es <- events "f #a #b x = stretch (a + b)/2 [x]\nright: f 1 3 [0 2] 4:1/2\n"
      map (dur . event) es === [2, 2, 1/2]
      -- Decimals are exact, exponents included.
      vs <- events "right: vel 0.25 [0] vel 1.0e-2 [0]\n"
      map (vel . event) vs === [0.25, 0.01]
      -- A number parameter in a music position is a note at that step.
      ts <- events "triad #r = r & [r + 4] & [r + 7]\nright: triad 2\n"
      sort (map (pitches . event) ts) === [[P.Step 2], [P.Step 6], [P.Step 9]]
      -- Suffixes take one atom: a name, a literal fraction, or parentheses.
      ss <- events "f #k x = x:(1/k) [x + k]*k\nright: f 2 [0]\n"
      map (dur . event) ss === [1/2, 1, 1]
      map (pitches . event) ss === [[P.Step 0], [P.Step 2], [P.Step 2]]
      -- '-2' is a negative number; '- 2' subtracts.
      ns <- events "f #k x = stretch k - 1 [x]\nright: f 3 [0] -2\n"
      map (dur . event) ns === [2, 1]
      map (pitches . event) ns === [[P.Step 0], [P.Step (-2)]]
      mapM_ rejects
        [ "up2 x = up 1/2 [x]\nright: up2 [0]"           -- transposition must be whole
        , "f #k x = [x]*k\nright: f 3/2 [0]"            -- repeat count must be whole
        , "f #k = k\nright: f 1/3"                       -- a note must be a whole step
        , "f #k x = stretch 1/k [x]\nright: f 0 [0]"    -- division by zero
        , "right: hold [0] [0]"                          -- music where a number goes
        , "f x = vel x [0]\nright: f [0]"                -- music used as a number
        , "f x = vel y [x]\nright: f [0]"                -- unknown number
        , "f #k #k x = x\nright: f 1 1 [0]"             -- duplicate parameter
        , "f #speed x = x\nright: f 1 [0]"              -- reserved word
        , "strength #v x = [x x]\nright: strength 1/2 [0]"   -- a keyword can't be redefined
        , "dynamics x = x\nright: dynamics [0]"
        , "f #cents x = pitch cents [x]\nright: f 1 [0]" ]   -- nor be a parameter
      -- A binding may still be named like a signal word that only takes a number.
      redefined <- events "cents #c x = up 1 [x]\nright: cents 50 [0]"
      map (pitches . event) redefined === [[P.Step 1]])
  , ("the prelude: ordinary definitions a score can shadow", withTests 1 $ property $ do
      let events src = do
            doc <- evalEither (parseDocument (header ++ src))
            (_, es) <- evalEither (flatten (score doc))
            pure es
      -- hold is no longer a keyword: it is speed 1/k from the prelude.
      held <- evalEither (parseDocument (header ++ "right: hold 3 [0:2] 4\n"))
      tempoNodes (score held) === [(0, 2, steady (1/3))]
      gs <- events "right: staccato [0 2] legato [4]\n"
      map (gate . event) gs === [1/2, 1/2, 3/2]
      echoes <- events "right: echo 2 1/2 [0]\n"
      map (vel . event) echoes === [1, 0.5, 1, 0.5]
      os <- events "right: octave [0] twice [7]\n"
      map (pitches . event) os === [[P.Step 12], [P.Step 7], [P.Step 7]]
      -- A score's own definition wins...
      mine <- events "staccato x = gate 1/4 [x]\nright: staccato [0]\n"
      map (gate . event) mine === [1/4]
      -- ...but prelude definitions keep their own meaning: octave uses the prelude's up.
      lexical <- events "up #n x = x\nright: octave [0] up 5 [0]\n"
      map (pitches . event) lexical === [[P.Step 12], [P.Step 0]]
      -- A duplicate binding within one file is still an error.
      assert (isLeft (parseDocument (header ++ "a = 1\na = 2\nright: a\n"))))
  , ("tempo cycles: segments repeat; swing is one; source round-trips", withTests 1 $ property $ do
      let starts sc = do
            t <- evalEither (render perf sc)
            pure (A.seconds t, map A.start (A.notes t))
      -- One beat as written, one at half speed, repeated (120 bpm: 0.5 s a beat).
      (total, onsets) <- starts (Tempo (Cycle [(1, steady 1), (1, steady (1/2))]) (Line "right" (concatMap n [0, 2, 4, 5])))
      (total, onsets) === (3, [0, 0.5, 1.5, 2])
      -- A ramp inside a segment ramps over the segment, each period.
      (ramped, _) <- starts (Tempo (Cycle [(2, Ramp 1 (1/2))]) (Line "right" (hit [0] 4 1)))
      assert (abs (ramped - 2 * 0.5 * 2 / log 2) < 1e-12)
      -- swing and swingPer are cycles from the prelude.
      let nodes src = do
            d <- evalEither (parseDocument (header ++ "right: " ++ src ++ "\n"))
            pure (d, [shape | (_, _, shape) <- tempoNodes (score d)])
      (_, written) <- nodes "speed cycle {1/2:3/4 1/2:3/2} [0:1/2 2:1/2]"
      written === [swung 1 (2/3)]
      (perDoc, per) <- nodes "swingPer 1/2 2/3 [0:1/4 2:1/4 4:1/4 5:1/4]"
      per === [swung (1/2) (2/3)]
      swingOf (swung (1/2) (2/3)) === Just (1/2, 2/3)
      speedOf (steady (3/4)) === Just (3/4)
      -- Swing at any period, and nested cycles, now have a source form.
      text <- evalEither (prettyScore (score perDoc))
      again <- evalEither (parseDocument (header ++ text))
      [shape | (_, _, shape) <- tempoNodes (score again)] === per
      (nestedDoc, nested) <- nodes "speed cycle {2:(cycle {1/2:2 1/2:1}) 1:(1 -> 1/2)} [0:3]"
      nested === [Cycle [(2, Cycle [(1/2, steady 2), (1/2, steady 1)]), (1, Ramp 1 (1/2))]]
      nestedText <- evalEither (prettyScore (score nestedDoc))
      nestedAgain <- evalEither (parseDocument (header ++ nestedText))
      [shape | (_, _, shape) <- tempoNodes (score nestedAgain)] === nested
      mapM_ (assert . isLeft . parseDocument . (header++))
        [ "right: speed cycle {} [0]", "right: speed cycle {0:1} [0]", "right: speed cycle {1:0} [0]"
        , "right: speed cycle {1:(sine 1)} [0]", "cycle x = x\nright: cycle [0]" ]
      -- Views: swing at another period, and a general cycle.
      perPage <- evalEither (numeric plain (score perDoc))
      assert ("swingPer 1/2 2/3" `isInfixOf` perPage)
      general <- evalEither (parseDocument (header ++ "right: speed cycle {1:1 1:1/2} [0 2 4 5] 7\n"))
      generalPage <- evalEither (numeric plain (score general))
      assert ("speed cycle {1:1 1:1/2}" `isInfixOf` generalPage && "a tempo" `isInfixOf` generalPage)
      sheet <- evalEither (engrave perf view (score general))
      assert ("\"cycling tempo\"" `isInfixOf` sheet && "\"a tempo\"" `isInfixOf` sheet))
  , ("sounds and mix in .neomusic", withTests 1 $ property $ do
      -- The presets file writes every built-in sound; each equals its preset exactly.
      presetText <- evalIO (readFile "examples/neomusic/presets.neomusic")
      written <- evalEither (parseSounds presetText)
      let builtIn = [ ("basic", A.basicPatch), ("piano", A.pianoPatch), ("sine", A.sinePatch), ("saw", A.sawPatch)
                    , ("square", A.squarePatch), ("pluck", A.pluck), ("supersaw", A.supersaw), ("reeseBass", A.reeseBass)
                    , ("subBass", A.subBass), ("kick", A.kick), ("snare", A.snare), ("hat", A.hat), ("noiseSweep", A.noiseSweep) ]
      [(name, M.lookup name written == Just (A.Classic patch)) | (name, patch) <- builtIn] === [(name, True) | (name, _) <- builtIn]
      -- Indented lines continue the statement above, music included.
      one <- evalEither (parseDocument (header ++ "right: 0 2 4 5 7\n"))
      wrapped <- evalEither (parseDocument (header ++ "right: 0 2\n   4 5\n\t7\n"))
      score wrapped === score one
      -- A sound from a preset: parts given replace, the rest is kept; osc lines replace the set.
      doc <- evalEither (parseDocument (unlines
        [ "tempo 120", "tuning 12 at C4"
        , "sound glass from pluck"
        , "  osc triangle"
        , "  osc sine up 12 gain 0.5"
        , "  amp velocity * adsr 0.001 0.7 0 0.6"
        , "sound wobble from sine pitch 0.2 * lfo sine 5.5"
        , "reverb hall wet 0.5"
        , "master drive 1.5 peak 0.89 tail 2 rate 48000"
        , "instrument right = glass send 0.4"
        , "instrument left = wobble"
        , "right: 0", "left: 7" ]))
      let timbreOf name = case timbre (instruments (performance doc) M.! name) of
            A.Classic patch -> patch
            other -> error ("not a classic sound: " ++ show other)
          glass = timbreOf "right"
      A.oscillators glass === [A.Osc A.TriangleWave 0 1 1 0, A.Osc A.SineWave 12 0.5 1 0]
      A.amp glass === (A.Velocity A.:* A.adsr 0.001 0.7 0 0.6)
      (A.cutoff glass, A.resonance glass, A.stereoWidth glass) === (A.cutoff A.pluck, A.resonance A.pluck, A.stereoWidth A.pluck)
      A.pitch (timbreOf "left") === (A.K 0.2 A.:* A.Lfo A.SineWave 5.5)
      mix (performance doc) === A.Mix 48000 A.hall {A.wet = 0.5} 1.5 0.89 2 True Nothing 16
      -- With a reverb, send means something: the wet render rings on after a dry one stops.
      let blip extra = parseDocument (unlines ["tempo 60", extra, "instrument right = sine send 1", "right: 0"])
      dryDoc <- evalEither (blip "master tail 1 rate 8000")
      wetDoc <- evalEither (blip "reverb hall\nmaster tail 1 rate 8000")
      (dryL, _) <- evalEither (render (performance dryDoc) (score dryDoc) >>= A.renderTimelineMix (mix (performance dryDoc)))
      (wetL, _) <- evalEither (render (performance wetDoc) (score wetDoc) >>= A.renderTimelineMix (mix (performance wetDoc)))
      assert (VU.all (== 0) (VU.drop 8200 dryL) && VU.any ((> 1e-3) . abs) (VU.drop 8400 wetL))
      mapM_ (assert . isLeft . parseDocument . (header ++))
        -- Each fails for its own reason: sounds are checked even when unused.
        [ "sound a from nowhere\nright: 0"
        , "sound a from b\nsound b from a\nright: 0"
        , "sound a amp 1 amp 2\nright: 0"
        , "sound a amp lfo sine 3\nright: 0"
        , "sound a cutoff hz 400 / key\nright: 0"
        , "sound a colour 3\nright: 0"
        , "sound a\nsound a\nright: 0"
        , "instrument x = nothing\nright: 0"
        , "reverb wet -1", "reverb hall loud 1", "master peak 2", "master rate 4000"
        , "master normalize maybe", "reverb hall\nreverb none" ]
      -- Header and attribute numbers are the music's exact numbers, and an
      -- error names the line it is on.
      exact <- evalEither (parseDocument "tempo 180/2\ninstrument right = sine gain 1/2 pan -1/4\nmaster peak 9/10\nright: 0\n")
      bpm (performance exact) === 90
      fmap (\i -> (gain i, pan i)) (M.lookup "right" (instruments (performance exact))) === Just (0.5, -0.25)
      A.mixPeak (mix (performance exact)) === 0.9
      reverbed <- evalEither (parseDocument "instrument right = sine\nreverb hall wet 1/2 predelay 1/50\nmaster tail 3/2\nright: 0\n")
      (A.wet (A.mixReverb (mix (performance reverbed))), A.preDelay (A.mixReverb (mix (performance reverbed))), A.mixTail (mix (performance reverbed))) === (0.5, 0.02, 1.5)
      assert (either ("line 2" `isInfixOf`) (const False) (parseDocument "tempo 90\ninstrument right = sine gain loud\nright: 0\n")))
  , ("voices in .neomusic", withTests 1 $ property $ do
      -- A voice expression builds exactly the Voice that Haskell would, and may
      -- name other sounds, presets included, in any order.
      sounds <- evalEither (parseSounds (unlines
        [ "sound ensemble = gain 0.5 violins + harp"
        , "sound violins = gain (velocity * adsr 0.08 0.3 0.85 0.4) (unison 4 14 0.8"
        , "    (bend (0.1 * then 0.25 0 (lfo sine 5.5))"
        , "      (bandpass (hz 450) 1.2 tone saw + bandpass (hz 1600) 1 tone saw)"
        , "     + gain (0.08 * adsr 0.005 0.06 0 0.05) (highpass (hz 3000) noise)))"
        , "sound harp = gain velocity lowpass (hz 3500 + 0.4 * key) 0 plucked 2.5 0.6"
        , "sound bright = pan -0.5 pluck"
        , "sound grit = drive 2.5 tone saw"
        , "sound amp = gain 0.5 lowpass (hz 4000) 0.3 drive 30 bus grit" ]))
      let saw = A.Tone A.SawWave
          violins = A.Gain (A.Velocity A.:* A.adsr 0.08 0.3 0.85 0.4) (A.Unison 4 14 0.8
            (A.Bend (A.K 0.1 A.:* A.Then 0.25 (A.K 0) (A.Lfo A.SineWave 5.5))
               (A.Bandpass (A.cutoffHz 450) 1.2 saw A.:& A.Bandpass (A.cutoffHz 1600) 1 saw)
             A.:& A.Gain (A.K 0.08 A.:* A.adsr 0.005 0.06 0 0.05) (A.Highpass (A.cutoffHz 3000) A.Noise)))
          harp = A.Gain A.Velocity (A.Lowpass (A.cutoffHz 3500 A.:+ A.K 0.4 A.:* A.Key) 0 (A.Plucked 2.5 0.6))
      M.lookup "violins" sounds === Just violins
      M.lookup "harp" sounds === Just harp
      M.lookup "ensemble" sounds === Just (A.Gain (A.K 0.5) violins A.:& harp)
      M.lookup "bright" sounds === Just (A.Pan (A.K (-0.5)) (A.Classic A.pluck))
      M.lookup "grit" sounds === Just (A.Drive (A.K 2.5) saw)
      M.lookup "amp" sounds === Just (A.Gain (A.K 0.5) (A.Lowpass (A.cutoffHz 4000) 0.3 (A.Drive (A.K 30) (A.Bus (A.Drive (A.K 2.5) saw)))))
      -- A voice plays, and its notes go to MIDI and the staff as pitched notes.
      doc <- evalEither (parseDocument (unlines
        [ "tempo 120", "tuning 12 at C4", "sound harp = gain (velocity * adsr 0.001 0 1 1) plucked 2 0.5"
        , "instrument right = harp", "right: 0 4 7" ]))
      (l, _) <- evalEither (render (performance doc) (score doc) >>= A.renderTimelineMix (mix (performance doc)))
      assert (VU.any ((> 0.1) . abs) l)
      _ <- evalEither (midi (performance doc) (score doc))
      _ <- evalEither (engrave (performance doc) (sheetView doc) (score doc))
      mapM_ (assert . isLeft . parseDocument . (header ++))
        -- Each fails for its own reason.
        [ "sound a = tone noise\nright: 0"
        , "sound a = plucked 0 1\nright: 0"
        , "sound a = gain 1 b\nsound b = a\nright: 0"
        , "sound a = gain 1 nowhere\nright: 0"
        , "sound a = tone saw\nsound b from a amp 1\nright: 0"
        , "sound noise = tone saw\nright: 0"
        , "sound drive = tone saw\nright: 0"
        , "sound bus = tone saw\nright: 0"
        , "sound a = gain velocity bus tone saw\nright: 0"
        , "sound a = bus bus tone saw\nright: 0"
        , "sound a = drive -1 tone saw\nright: 0"
        , "sound a = pan 2 tone saw\nright: 0"
        , "sound a = tone saw +\nright: 0" ]
      -- The last parses, but a noise voice is unpitched, so it has no MIDI note.
      drums <- evalEither (parseDocument (unlines
        [ "tempo 120", "tuning 12 at C4", "sound a = noise", "instrument drums = a pitch unpitched", "drums: 0" ]))
      assert (isLeft (midi (performance drums) (score drums))))
  , ("recordings in .neomusic", withTests 1 $ property $ do
      -- A document names its recordings; loadDocument finds them next to it
      -- or in a search directory, and they play under the voice's shapers.
      let tone amp = VU.generate 8000 (\i -> amp * sin (2 * pi * 220 * fromIntegral i / 16000))
          document extra = unlines
            [ "tempo 120", "tuning 12 at C4"
            , "sound s = gain (adsr 0.001 0 1 0.2) pan -0.5 sampled \"inst.sfz\""
            , "reverb space \"rooms/room.wav\" wet 0.5 predelay 0.01"
            , "master bits 24 rate 16000 tail 0.5" ++ extra
            , "instrument x = s send 1", "x: -3 -3 -2" ]
      (loaded, rendered, unloaded, missing, badRoom, outside) <- evalIO $ withSystemTempDirectory "neomusic" $ \dir -> do
        createDirectoryIfMissing True (dir </> "library" </> "rooms")
        A.pcmWavBits 24 (dir </> "library" </> "a3.wav") 16000 [tone 0.5, tone 0.5]
        A.pcmWavBits 16 (dir </> "library" </> "rooms" </> "room.wav") 16000 [VU.generate 8000 (\i -> exp (negate (fromIntegral i) / 1500))]
        writeFile (dir </> "inst.sfz") "<region> sample=a3.wav pitch_keycenter=57 lokey=55 hikey=60\n"
        writeFile (dir </> "song.neomusic") (document "")
        writeFile (dir </> "far.neomusic") (unlines ["tempo 120", "tuning 12 at C4", "sound s = sampled \"inst.sfz\"", "instrument x = s", "x: 12"])
        writeFile (dir </> "bad.neomusic") (replace "wet 0.5" "room 0.5" (document ""))
        loaded <- loadDocument [dir </> "library"] (dir </> "song.neomusic")
        missing <- loadDocument [] (dir </> "song.neomusic")
        badRoom <- loadDocument [dir </> "library"] (dir </> "bad.neomusic")
        outside <- loadDocument [dir </> "library"] (dir </> "far.neomusic")
        -- Rendered here: recordings are read on first use, so they must still exist.
        let rendered = loaded >>= \d -> render (performance d) (score d) >>= A.renderTimelineMix (mix (performance d))
        either (const (pure ())) (\(a, b) -> () <$ evaluate (VU.length a + VU.length b)) rendered
        pure (loaded, rendered, parseDocument (document ""), missing, badRoom, outside)
      doc <- evalEither loaded
      (A.mixBits (mix (performance doc)), fmap A.roomWet (A.mixRoom (mix (performance doc)))) === (24, Just 0.5)
      case timbre (instruments (performance doc) M.! "x") of
        A.Gain _ (A.Pan _ (A.Sampled _)) -> success
        other -> annotateShow other >> failure
      (l, r) <- evalEither rendered
      -- Panned left, and the room rings on after the notes.
      assert (VU.sum (VU.map abs l) > VU.sum (VU.map abs r))
      assert (VU.all (== 0) (VU.slice 24100 100 r) == False && VU.any ((> 1e-3) . abs) (VU.slice 28000 1000 l))
      -- Recorded instruments are pitched: they go to MIDI.
      _ <- evalEither (midi (performance doc) (score doc))
      assert (isLeft unloaded && isLeft missing && isLeft badRoom)
      -- A note outside every region is an error when rendering.
      far <- evalEither outside
      assert (isLeft (render (performance far) (score far) >>= A.renderTimelineMix (mix (performance far)))))
  , ("humanizing: noise, start and lag", withTests 1 $ property $ do
      -- Noise: knots within -1..1, the same on every run, joined by lines.
      let knots = [noiseKnot 5 k | k <- [0 .. 99]]
      assert (all (\v -> v >= -1 && v <= 1) knots && length (nub knots) > 90)
      knots === [noiseKnot 5 k | k <- [0 .. 99]]
      assert (knots /= [noiseKnot 6 k | k <- [0 .. 99]])
      exactAt 1 (1/2) (Noise 5 2 0) === Just (noiseKnot 5 1)
      exactAt 1 (1/4) (Noise 5 2 0) === Just ((noiseKnot 5 0 + noiseKnot 5 1) / 2)
      -- Across a group, noise continues where each note starts; start holds it.
      restrictTo 4 (1/2) (3/4) (Noise 5 2 0) === Right (Noise 5 2 2)
      restrictTo 4 (1/2) (3/4) (Start (Noise 5 2 0)) === Right (Start (Noise 5 2 2))
      constantValue (Start (Noise 5 2 2)) === Just (noiseKnot 5 4)
      -- humanize: each note a little late (up to 1/48 beat) and a little softer
      -- (down to 0.85), repeatably, and the reading views don't change.
      let source h = header ++ "right: " ++ h ++ "[0 2 4 5 7 9 11 12 0:1/2 2:1/2 (0 4 7):2 cresc 1/3 1 [0 2 4 5 7 9]]\n"
      plainDoc <- evalEither (parseDocument (source ""))
      doc <- evalEither (parseDocument (source "humanize 3 "))
      again <- evalEither (parseDocument (source "humanize 3 "))
      score again === score doc
      (_, es) <- evalEither (flatten (score doc))
      (_, plainEs) <- evalEither (flatten (score plainDoc))
      let lags = map (lag . event) es
          strengths = zipWith (\a b -> vel (event a) / vel (event b)) es plainEs   -- against the same note unhumanized
      annotateShow (lags, strengths)
      assert (all (\x -> x >= 0 && x <= 1/48) lags && length (nub lags) > 5)
      assert (all (\x -> x >= 0.85 - 1e-12 && x <= 1 + 1e-12) strengths && length (nub strengths) > 5)
      map onset es === map onset plainEs
      -- Performed: each note starts its lag later, through the clock.
      timeline <- evalEither (render (performance doc) (score doc))
      plainTimeline <- evalEither (render (performance plainDoc) (score plainDoc))
      let starts = sort (map A.start (A.notes timeline))
          expected = sort [A.start v + 0.5 * fromRational (lag (event e)) | (v, e) <- zip (A.notes plainTimeline) (concat [replicate (length (pitches (event e))) e | e <- es])]
      assert (and (zipWith (\a b -> abs (a - b) < 1e-9) starts expected))
      sheet <- evalEither (engrave (performance doc) (sheetView doc) (score doc))
      plainSheet <- evalEither (engrave (performance plainDoc) (sheetView plainDoc) (score plainDoc))
      sheet === plainSheet
      page <- evalEither (numeric plain (score doc))
      plainPage <- evalEither (numeric plain (score plainDoc))
      page === plainPage
      -- MIDI rounds each lag to the written rhythm's grid instead of refining it.
      bytes <- evalEither (midi (performance doc) (score doc))
      plainBytes <- evalEither (midi (performance plainDoc) (score plainDoc))
      -- The same resolution (header bytes 12-13); lags may change how many channels curved notes need.
      assert (bytes /= plainBytes && BL.take 2 (BL.drop 12 bytes) == BL.take 2 (BL.drop 12 plainBytes))
      -- Lag on its own; nothing may start before the piece; a wave has no single value.
      (_, late) <- evalEither (parseDocument (header ++ "right: lag 1/4 [0 2]\n") >>= flatten . score)
      map (lag . event) late === [1/4, 1/4]
      mapM_ (assert . isLeft . parseDocument . (header ++))
        [ "right: lag -1/2 [0]", "right: lag across (sine 2) [0 2]", "right: level (noise 1/2 1) [0]"
        , "right: level (noise 1 0) [0]", "start x = x\nright: start [0]" ]
      -- The source form keeps lags, noise and start, and reads back the same.
      text <- evalEither (prettyScore (score doc))
      back <- evalEither (parseDocument (header ++ text))
      (_, backEs) <- evalEither (flatten (score back))
      [event e | e <- backEs, not (null (pitches (event e)))] === [event e | e <- es]
      wavy <- evalEither (parseDocument (header ++ "right: level across (1 + 0.2 * noise 9 2) [0:2 2:2]\n"))
      wavyText <- evalEither (prettyScore (score wavy))
      wavyBack <- evalEither (parseDocument (header ++ wavyText))
      (_, w1) <- evalEither (flatten (score wavy))
      (_, w2) <- evalEither (flatten (score wavyBack))
      [event e | e <- w2, not (null (pitches (event e)))] === map event w1
      -- Noise within a note renders as its knots.
      _ <- evalEither (render (performance wavy) (score wavy) >>= A.renderTimelineMix (A.defaultMix 8000))
      success)
  , ("phrase signals: across a group, not each note", withTests 1 $ property $ do
      let events src = do
            d <- evalEither (parseDocument (header ++ "right: " ++ src ++ "\n"))
            (_, es) <- evalEither (flatten (score d))
            pure (d, map event es)
      -- A crescendo: each note's start is its strength; the rest rises within it.
      (_, rising) <- events "cresc 0.2 1 [0 2 4 5]"
      map vel rising === [0.2, 0.4, 0.6, 0.8]
      map level rising === [Points [(0, 1), (1, 2)], Points [(0, 1), (1, 3/2)]
                           , Points [(0, 1), (1, 4/3)], Points [(0, 1), (1, 5/4)]]
      map swellMotion rising === replicate 4 Rising
      -- Breakpoints restrict exactly; a constant span folds to a constant.
      (_, held) <- events "level across {0:1 1/4:1/2 3/4:1/2 1:1} [0:4]"
      map level held === [Points [(0, 1), (1/4, 1/2), (3/4, 1/2), (1, 1)]]
      (_, flat) <- events "level across {0:1 1/2:1 1:1/2} [0:2 2:2]"
      map level flat === [Const 1, Points [(0, 1), (1, 1/2)]]
      -- Pitch adds across the group; a detached note only gets its sounding span.
      (_, drift) <- events "pitch across 0 -> -1 [0 0]"
      map pitchShift drift === [Points [(0, 0), (1, -1/2)], Points [(0, -1/2), (1, -1)]]
      -- From silence, the first note's attack is its own peak (1/4) and its
      -- expression rises to it, so strength times expression is unchanged.
      (_, short) <- events "cresc 0 1 [staccato [0 0]]"
      map vel short === [1/4, 1/2]
      map level short === [Points [(0, 0), (1, 1)], Points [(0, 1), (1, 3/2)]]
      -- Nesting multiplies; oscillators can't span a phrase.
      (_, nested) <- events "vel 0.5 [cresc 0.5 1 [0 0]]"
      map vel nested === [0.25, 0.375]
      assert (isLeft (parseDocument (header ++ "right: level across (sine 2) [0]\n")))
      (_, softer) <- events "dim 1 0.5 [0 0]"
      map vel softer === [1, 0.75]
      -- The staff marks a run once, where it starts.
      (d, _) <- events "cresc 0.2 1 [0 2 4 5] 7"
      sheet <- evalEither (engrave perf view (score d))
      length (filter (isPrefixOf "cresc.") (tails sheet)) === 1
      -- Canonical source keeps each note's share.
      text <- evalEither (prettyScore (score d))
      again <- evalEither (parseDocument (header ++ text))
      (_, xs) <- evalEither (flatten (score d))
      (_, ys) <- evalEither (flatten (score again))
      sort [(onset e, show (level (event e))) | e <- ys, not (null (pitches (event e)))]
        === sort [(onset e, show (level (event e))) | e <- xs])
  , ("strength and expression are independent of signal spelling", withTests 1 $ property $ do
      let document body = evalEither (parseDocument (header ++ "right: " ++ body ++ "\n"))
          timeline d = evalEither (render (performance d) (score d))
          mix0 = (A.defaultMix 8000) {A.mixNormalize = False, A.mixReverb = A.noReverb, A.mixTail = 0}
          equivalent a b = do
            da <- document a
            db <- document b
            ta <- timeline da
            tb <- timeline db
            map A.velocity (A.notes ta) === map A.velocity (A.notes tb)
            (la, ra) <- evalEither (A.renderTimelineMix mix0 ta)
            (lb, rb) <- evalEither (A.renderTimelineMix mix0 tb)
            VU.length la === VU.length lb
            assert (VU.maximum (VU.cons 0 (VU.map abs (VU.zipWith (-) la lb))) < 1e-10)
            assert (VU.maximum (VU.cons 0 (VU.map abs (VU.zipWith (-) ra rb))) < 1e-10)
      equivalent "level 0.5 [0]" "level (0.5 -> 0.5) [0]"
      equivalent "level (0.5 * (1 + 0.2 * sine 3)) [0]" "level (0.5 + 0.1 * sine 3) [0]"
      equivalent "level across (0.2 -> 1) [0 2 4 5]" "level across (0.2 + 0.8 * (0 -> 1)) [0 2 4 5]"
      equivalent "dynamics across (0.2 -> 1) [0 2 4 5]" "dynamics across (0.2 + 0.8 * (0 -> 1)) [0 2 4 5]"
      d <- document "vel 0.5 [level 0.25 [0]]"
      t <- timeline d
      map A.velocity (A.notes t) === [0.5]
      map (\v -> A.contourAt (A.loudness v) 0) (A.notes t) === [0.25]
      -- A crescendo beginning at zero still fades in; zero strength stays silent.
      equivalent "cresc 0 1 [0:2]" "level across (0 -> 1) [0:2]"
      -- ...and its attacks rise: the first note's strength is its own peak,
      -- not a neutral 1 louder than everything after it.
      rising <- document "cresc 0 1 [0 0 0 0]" >>= timeline
      map A.velocity (A.notes rising) === [0.25, 0.25, 0.5, 0.75]
      muted <- document "vel 0 [cresc 0 1 [0:2]]" >>= timeline
      map A.velocity (A.notes muted) === [0]
      (silence, _) <- evalEither (A.renderTimelineMix mix0 muted)
      assert (VU.all (== 0) silence)
      encoded <- evalEither (prettyScore (score d))
      back <- evalEither (parseDocument (header ++ encoded))
      roundtrip <- timeline back
      roundtrip === t
      assert (isLeft (parseDocument (header ++ "right: strength 2 [0]\n"))))
  , ("musical signals follow the clock within notes", withTests 1 $ property $ do
      let shapes = [Ramp 1 (1/2), Ramp (1/2) 2, swung 1 (2/3), Cycle [(1/2, steady 2), (1/2, Ramp 1 (1/2))]]
          ramp = Points [(0,0),(1,2)]
          near a b = abs (a-b) < 1e-9
          atBeat clock v b c = A.contourAt c ((performed clock b * 0.5 - A.start v) / A.duration v)
      mapM_ (\shape -> do
        held <- evalEither (pitchAcross ramp (Line "right" (hit [0] 2 1)) >>= levelAcross ramp)
        split <- evalEither (pitchAcross ramp (Line "right" (n 0 <> n 0)) >>= levelAcross ramp)
        let wholeScore = Tempo shape held
            clock = timeMap wholeScore
        a <- evalEither (render perf wholeScore)
        b <- evalEither (render perf (Tempo shape split))
        case (A.notes a, A.notes b) of
          ([one], [first,second]) -> mapM_ (\beat -> do
            let v = if beat < 1 then first else second
                expected = fromRational beat
            assert (near (12 * atBeat clock one beat (A.pitchMod one)) expected)
            assert (near (12 * atBeat clock v beat (A.pitchMod v)) expected)
            assert (near (atBeat clock one beat (A.loudness one)) expected)
            assert (near (atBeat clock v beat (A.loudness v)) expected)) [1/4,3/4,1,5/4,7/4]
          _ -> failure
        _ <- evalEither (A.renderTimelineMix ((A.defaultMix 8000) {A.mixTail=0}) a)
        pure ()) shapes
      -- A gated oscillator keeps cycles per written beat even across tempo boundaries.
      let music = Tempo (Ramp 1 (1/2)) (Line "right" (withGate (3/2) (addPitch (Osc Sine 1) (hit [0] 2 1))))
          clock = timeMap music
      t <- evalEither (render perf music)
      case A.notes t of
        [v] -> mapM_ (\beat -> assert (near (12 * atBeat clock v beat (A.pitchMod v)) (sin (2*pi*fromRational beat)))) [1/4,3/4,5/4,7/4,9/4,11/4]
        _ -> failure
      -- MIDI note/controller tracks remain written-beat data; only its conductor changes.
      let line = Line "right" (addPitch (Points [(0,0),(1,2)]) (scaleLevel (Points [(0,1/2),(1,1)]) (hit [0] 2 1)))
          tracks bytes | BL.null bytes = []
                       | otherwise = let count = BL.foldl' (\x y -> x*256 + fromIntegral y) 0 (BL.take 4 (BL.drop 4 bytes))
                                     in BL.take count (BL.drop 8 bytes) : tracks (BL.drop (8+count) bytes)
      straight <- evalEither (midi perf line)
      warped <- evalEither (midi perf (Tempo (Ramp 1 (1/2)) line))
      drop 1 (tracks (BL.drop 14 straight)) === drop 1 (tracks (BL.drop 14 warped)))
  , ("pitch identity is explicit and independent of the voice graph", withTests 1 $ property $ do
      let voices = [A.Tone A.SineWave, A.Bend (A.K 12) (A.Tone A.SineWave), A.Noise]
          note = Line "right" (n 0)
          performanceFor identity voice = perf {instruments=M.singleton "right" defaultInstrument {timbre=voice,pitchIdentity=identity}}
      mapM_ (\voice -> do
        let pitched = performanceFor Pitched voice
            unpitched = performanceFor Unpitched voice
            mapped = performanceFor (Percussion 36) voice
        _ <- evalEither (midi pitched note)
        _ <- evalEither (engrave pitched view note)
        _ <- evalEither (midi mapped note)
        _ <- evalEither (engrave mapped view note)
        assert (isLeft (midi unpitched note) && isLeft (engrave unpitched view note))) voices
      d <- evalEither (parseDocument "sound oct = bend 12 tone sine\ninstrument a = oct pitch pitched\na: 0\n")
      _ <- evalEither (midi (performance d) (score d))
      u <- evalEither (parseDocument "instrument a = sine pitch unpitched\na: 0\n")
      assert (isLeft (midi (performance u) (score u)))
      -- Explicit MIDI/staff percussion mappings emit GM channel 10 (0x99/0x89) at the mapped key.
      kit <- evalEither (parseDocument "instrument kick = kick pitch 36 staff bass\ninstrument snare = snare pitch D2 staff bass\nkick: -27 _\nsnare: _ 0\n")
      kitMidi <- evalEither (midi (performance kit) (score kit))
      assert (BS.pack [0,0x99,36,127,1,0x89,36,0,0,0x99,38,127,1,0x89,38,0] `BS.isInfixOf` BL.toStrict kitMidi)
      kitSheet <- evalEither (engrave (performance kit) (sheetView kit) (score kit))
      assert ("c,4" `isInfixOf` kitSheet && "d,4" `isInfixOf` kitSheet && not ("0 = " `isInfixOf` kitSheet))
      assert (isLeft (validate (performanceFor (Percussion 128) A.Noise) note))
      assert (isLeft (engrave (performanceFor (Percussion 20) A.Noise) view note))
      mapM_ (assert . isLeft . parseDocument)
        [ "instrument a = sine pitch maybe\na: 0\n"
        , "instrument a = sine pitch 128\na: 0\n"
        , "instrument a = sine pitch -1\na: 0\n" ])
  , ("one conductor owns the ensemble clock", withTests 1 $ property $ do
      let headers = header ++ "instrument left = piano staff bass\n"
          voices = "right: 0\nleft: 4\n"
          compile source = evalEither (parseDocument source)
      d <- compile (headers ++ "conductor: speed 2 [_]\n" ++ voices)
      t <- evalEither (render (performance d) (score d))
      A.seconds t === 0.25
      length (A.notes t) === 2
      (_, es) <- evalEither (flatten (score d))
      assert (all ((/= "conductor") . instrument) es)
      -- One rule: no two parts set the tempo over the same beats. The error
      -- names the parts and the beats.
      mapM_ (assert . isLeft . parseDocument)
        [ headers ++ "right: speed 2 [0]\nleft: speed 2 [4]\n"
        , headers ++ "conductor: speed 2 [_]\nright: speed 2 [0]\nleft: 4\n"
        , headers ++ "conductor: 0\n" ++ voices
        , "instrument conductor = sine\nconductor: _\n"
        , header ++ "right: speed 2 [0] & speed 2 [4]\n" ]
      parseDocument (headers ++ "right: 0 rit 1/2 [2 4]\nleft: speed 2 [_ 4 4]\n")
        === Left "right and left both set the tempo over beats 1-3; keep it in one of them, or in a conductor: track"
      assert (isLeft (flatten (Tempo (steady 2) (Line "right" (n 0)) :||: Tempo (steady 2) (Line "right" (n 4)))))
      -- Tempo written in a part is hoisted into the shared clock, so it plays
      -- exactly as the same tempo in a conductor, with any number of parts.
      inline <- compile (headers ++ "right: 0 rit 1/2 [2 4]\nleft: 4 4 4\n")
      conducted <- compile (headers ++ "conductor: _ rit 1/2 [_:2]\nright: 0 2 4\nleft: 4 4 4\n")
      ti <- evalEither (render (performance inline) (score inline))
      tc <- evalEither (render (performance conducted) (score conducted))
      sort (map show (A.notes ti)) === sort (map show (A.notes tc))
      A.seconds ti === A.seconds tc
      numeric plain (score inline) === numeric plain (score conducted)
      sheets <- traverse (\doc -> evalEither (engrave (performance doc) (sheetView doc) (score doc))) [inline, conducted]
      case sheets of
        [inlineSheet, conductedSheet] -> inlineSheet === conductedSheet
        _ -> failure
      -- Parts may each own different spans, alongside a conductor; a steady
      -- speed 1 owns nothing.
      _ <- compile (headers ++ "conductor: _ hold 2 [_]\nright: speed 3/4 [0] 2\nleft: 4 4 rit 1/2 [4 4]\n")
      _ <- compile (headers ++ "right: speed 1 [0 2]\nleft: speed 2 [4 4]\n")
      _ <- compile (headers ++ "conductor: _\nconductor: _\n" ++ voices)
      -- Hoisted, the score is one clock beside tempo-free music.
      hoisted <- evalEither (ensemble [("right", Tempo (Ramp 1 (1/2)) (Line "right" (n 0 <> n 2))), ("left", Line "left" (n 4))])
      case hoisted of
        clock :||: music -> do
          tempoNodes music === []
          (_, clockEvents) <- evalEither (flatten clock)
          assert (all (null . pitches . event) clockEvents)
        _ -> failure
      -- Explicit nesting is intentional multiplication, and both views show it.
      nested <- compile (headers ++ "conductor: speed 2 [speed 2 [_]]\n" ++ voices)
      nt <- evalEither (render (performance nested) (score nested))
      A.seconds nt === 0.125
      page <- evalEither (numeric plain (score nested))
      assert ("speed 4" `isInfixOf` page && not ("speed 2" `isInfixOf` page))
      staff <- evalEither (engrave (performance nested) (sheetView nested) (score nested))
      assert ("4 = 480" `isInfixOf` staff)
      -- Factors whose float product isn't exact still engrave exactly.
      thirds <- compile (headers ++ "conductor: speed 2 [speed 3/2 [_]]\n" ++ voices)
      staff3 <- evalEither (engrave (performance thirds) (sheetView thirds) (score thirds))
      assert ("4 = 360" `isInfixOf` staff3 && not (".99" `isInfixOf` staff3))
      encoded <- evalEither (prettyScore (score nested))
      assert ("conductor:" `isInfixOf` encoded)
      back <- compile (headers ++ encoded)
      bt <- evalEither (render (performance back) (score back))
      nt === bt
      restored <- compile (header ++ "conductor: speed 2 [_ speed 2 [_] _]\nright: 0 2 4\n")
      restoredPage <- evalEither (numeric plain (score restored))
      assert ("speed 2 speed 4 speed 2" `isInfixOf` restoredPage)
      -- Haskell callers can migrate a whole score without changing its clock,
      -- or hand arrange a part that keeps its own tempo.
      let original = Tempo (Ramp 1 (1/2)) (Line "right" (n 0 <> n 2))
      migrated <- evalEither (arrange (conductorOf original) [withoutTempo original])
      render perf migrated === render perf original
      kept <- evalEither (arrange (Silence 2) [original])
      render perf kept === render perf original
      -- The whole-score transforms are core API, including conductor tempo.
      scaled <- evalEither (render perf (scaleScore 2 migrated))
      assert (abs (A.seconds scaled - 2 * A.seconds (either (error "render") id (render perf migrated))) < 1e-9)
      reversed <- evalEither (render perf (reverseScore (reverseScore migrated)))
      expected <- evalEither (render perf migrated)
      sort (map show (A.notes reversed)) === sort (map show (A.notes expected)))
  , ("an instrument's choke ends the notes it names when it plays", withTests 1 $ property $ do
      -- An open hat that rings, a closed hat that ends it.
      let open = defaultInstrument {timbre = A.Gain (A.adsr 0.001 0 1 0.06) A.Noise, pitchIdentity = Percussion 46}
          closed = defaultInstrument {timbre = A.Noise, pitchIdentity = Percussion 42, chokes = [Choke "open"]}
          p = defaultPerformance {bpm = 60, instruments = M.fromList [("open", open), ("closed", closed)]}
          music = Line "open" (hit [0] 2 0.8 <> hit [0] 1 0.8 <> hit [0] 1 0.8)
             :||: Line "closed" (rest <> hit [0] 1 0.5 <> rest <> hit [0] 1 0.5)
      (_, es) <- evalEither (flatten music)
      -- The closed hats at beats 1 and 3 end the open hats then ringing (the second is in its
      -- release); a hat is never ended by one that starts at the same instant, nor ends itself.
      chokedAt <- evalEither (chokeOnsets p music es)
      chokedAt === [Just 1, Just 3, Nothing, Nothing, Nothing, Nothing, Nothing]
      timeline <- evalEither (render p music)
      map A.noteChoked (A.notes timeline) === [Just 1, Just 1, Nothing, Nothing, Nothing]
      -- MIDI ends the notes there too: 0x89 is the note-off, a tick a beat.
      bytes <- evalEither (midi p music)
      assert (BS.pack [0,0x99,46,102,1,0x89,46,0,0,0x99,42,64,1,0x89,42,0,0,0x99,46,102,1,0x89,46,0] `BS.isInfixOf` BL.toStrict bytes)
      assert (not (BS.pack [1,0x99,42,64,1,0x89,46,0] `BS.isInfixOf` BL.toStrict bytes))
      -- Unchoked, the first open hat sounds its full two beats: the closed hat sounds inside them.
      plain <- evalEither (midi p {instruments = M.insert "closed" closed {chokes = []} (instruments p)} music)
      assert (BS.pack [0,0x99,46,102,1,0x99,42,64,1,0x89,46,0,0,0x89,42,0,0,0x99,46,102] `BS.isInfixOf` BL.toStrict plain)
      -- Notes written together never end each other, even when the player's lags put a
      -- closed hat a few milliseconds after the open one: that one does nothing, and the
      -- open hat lasts to the closed hat on the next beat.
      let together = addLag (1/96) (hit [0] 2 0.8)
          both' = Line "open" (together <> hit [0] 1 0.8)
             :||: Line "closed" (addLag (1/48) (hit [0] 1 0.5) <> hit [0] 1 0.5)
      (_, togetherEs) <- evalEither (flatten both')
      writtenTogether <- evalEither (chokeOnsets p both' togetherEs)
      writtenTogether === [Just 1, Nothing, Nothing, Nothing]
      -- A note a player sounds late ends late too: its lag is part of where it ends. The
      -- sixteenth makes a quarter beat a tick: the second note sounds a tick late and ends
      -- a tick late (on at 2, off at 6), not at its written end (5).
      lagged <- evalEither (midi perf (Line "right" (hit [0] (1/4) 0.8 <> addLag (1/4) (hit [0] 1 0.8))))
      assert (BS.pack [0,0x90,60,102,1,0x80,60,0,1,0x90,60,102,4,0x80,60,0] `BS.isInfixOf` BL.toStrict lagged))
  , ("mono strings ends a note when its string is played again", withTests 1 $ property $ do
      -- A made-up instrument of two strings, five keys each, named by the SFZ group.
      let tone = Recording "memory" 8000 800 Nothing [VU.fromList (replicate 800 (0.5 :: Float))]
          region lo hi g = Region tone (fromIntegral lo) (lo, hi) (1, 127) 1 (1, 1) Nothing False Nothing False (Just g) False 0
          strings = A.Gain (A.adsr 0.001 0 1 0.5) (A.Sampled (SampleSet "strings" [region 60 64 1, region 65 69 2]))
          guitar = defaultInstrument {timbre = strings}
          p = perf {bpm = 60, instruments = M.singleton "right" guitar {chokes = [ChokeGroup]}}
          music = Line "right" (hit [0] 2 0.8 <> hit [2] 2 0.8 <> hit [7] 2 0.8 <> hit [0] 2 0.8)
      (_, es) <- evalEither (flatten music)
      -- The second note is the first one's string and comes within its release; the third is
      -- another string; the fourth comes after the second has rung out.
      chokedAt <- evalEither (chokeOnsets p music es)
      chokedAt === [Just 2, Nothing, Nothing, Nothing]
      -- Nothing chokes without the declaration, and a voice with no recordings has no strings.
      undeclared <- evalEither (chokeOnsets p {instruments = M.singleton "right" guitar} music es)
      undeclared === [Nothing, Nothing, Nothing, Nothing]
      let synth = perf {instruments = M.singleton "right" defaultInstrument {chokes = [ChokeGroup]}}
      noStrings <- evalEither (chokeOnsets synth music es)
      noStrings === [Nothing, Nothing, Nothing, Nothing])
  , ("choke and mono strings are declared on the instrument that ends notes", withTests 1 $ property $ do
      doc <- evalEither (parseDocument (header ++ "instrument open = noiseSweep pitch 46\ninstrument pedal = noiseSweep pitch 44\ninstrument closed = noiseSweep pitch 42 choke open,pedal\ninstrument nylon = sine mono strings\nclosed: 0\n"))
      let is = instruments (performance doc)
      map chokes [is M.! "open", is M.! "pedal", is M.! "closed", is M.! "nylon"] === [[], [], [Choke "open", Choke "pedal"], [ChokeGroup]]
      both <- evalEither (parseDocument (header ++ "instrument a = sine\ninstrument b = sine choke a mono strings\nb: 0\n"))
      chokes (instruments (performance both) M.! "b") === [ChokeGroup, Choke "a"]
      -- A name that is not an instrument, an empty name, a repeated attribute, or another thing to be mono.
      forM_ [ "instrument c = sine choke nosuch\nc: 0\n", "instrument c = sine choke\n", "instrument c = sine choke a,\n"
             , "instrument c = sine choke a choke b\n", "instrument c = sine mono\n", "instrument c = sine mono hands\n"
             , "instrument c = sine mono strings mono strings\n" ]
        (assert . isLeft . parseDocument . (header ++)))
  , ("releases are a source beside sampled, named like a recording", withTests 1 $ property $ do
      let tone = Recording "held.wav" 8000 800 Nothing [VU.fromList (replicate 800 (0.5 :: Float))]
          sustain = Region tone 60 (60, 60) (1, 127) 1 (1, 1) Nothing False Nothing False Nothing False 0
          release = Region tone 60 (60, 60) (1, 127) 0.1 (1, 1) Nothing False Nothing False Nothing True 6
          set = SampleSet "inst.sfz" [sustain, release]
          assets = Assets {sampleSets = M.singleton "inst.sfz" set, rooms = M.empty}
      -- The document names it with its recordings, and it sits in the voice where written.
      documentAssets "sound d = sampled \"inst.sfz\" + releases \"inst.sfz\"\n" === Right (["inst.sfz"], [])
      sounds <- evalEither (parseSoundsWith assets "sound d = gain 0.5 (sampled \"inst.sfz\") + releases \"inst.sfz\"")
      sounds M.! "d" === A.Gain (A.K 0.5) (A.Sampled set) A.:& A.Releases set
      -- Alone it is a sound; shapers act on it.
      only <- evalEither (parseSoundsWith assets "sound r = gain 2 (releases \"inst.sfz\")")
      only M.! "r" === A.Gain (A.K 2) (A.Releases set)
      -- Not a sound if the file has no release regions, or is not loaded; and not a name.
      let plain = Assets {sampleSets = M.singleton "p.sfz" (SampleSet "p.sfz" [sustain]), rooms = M.empty}
      assert (isLeft (parseSoundsWith plain "sound r = releases \"p.sfz\""))
      assert (isLeft (parseSoundsWith noAssets "sound r = releases \"inst.sfz\""))
      assert (isLeft (parseSoundsWith assets "sound releases = sine"))
      assert (isLeft (parseSoundsWith assets "sound r = release \"inst.sfz\"")))
  , ("staff spells rhythm by the beat and the half bar", withTests 1 $ property $ do
      let engraved m src = do
            doc <- evalEither (parseDocument (header ++ "meter " ++ show (m :: Int) ++ "\nright: " ++ src ++ "\n"))
            evalEither (engrave (performance doc) ((sheetView doc) {numbers = False}) (score doc))
      four <- engraved 4 $ "_:3/2 7:3/2 4:1  _:1/2 9:3/2 7:2  0:1/2 2:1 4:1/2 5:2  0:1 2:2 4:1  0:1 2:3/2 4:1/2 5:1"
        ++ "  0:1/4 2:3/4 4:1/4 5:1/2 7:1/4 9:2  0:1 _:3/2 2:1 4:1/2  0:7/4 2:1/4 4:2  _:3 0:2 _:3"
      assert (all (`isInfixOf` four)
        -- Off the beat: tied at the half bar, or syncopated inside it.
        [ "r4. g'8~ g'4 e'4 | r8 a'4. g'2 |", "c'8 d'4 e'8 f'2 |"
        -- On it: q h q keeps the half bar; a dotted quarter may start on any beat.
        , "c'4 d'4~ d'4 e'4 |", "c'4 d'4. e'8 f'4 |"
        -- Inside a beat, 16 8. and 16 8 16; a tie lands on the beat.
        , "c'16 d'8. e'16 f'8 g'16 a'2 |", "c'4~ c'8. d'16 e'2 |"
        -- Rests show the half bar and never syncopate.
        , "c'4 r4. d'4 e'8 |", "r2. c'4~ | c'4 r4 r2 |" ])
      -- Positions count from the bar, so every bar of 3/4 reads alike.
      three <- engraved 3 "0:3  0:3  0:1 2:2  0:2 2:1  _:1/2 0:1 2:3/2"
      assert ("c'2. | c'2. | c'4 d'2 | c'2 d'4 | r8 c'8~ c'8 d'8~ d'4 |" `isInfixOf` three))
  , ("staff writes tuplets that fill a beat-aligned span", withTests 1 $ property $ do
      let engraved m src = do
            doc <- evalEither (parseDocument (header ++ "meter " ++ show (m :: Int) ++ "\nright: " ++ src ++ "\n"))
            pure (engrave (performance doc) ((sheetView doc) {numbers = False}) (score doc))
      four <- engraved 4 $ "[0 2 4]:1/3 5 [7 9 11 12 11]:1/5 7  [0 4 7]:2/3 12:2  _:1/3 0:2/3 2:1/2 4:1/2 5:2"
        ++ "  [0 2 4 5 7 9 11]:2/7 12:2  0:4/3 2:2/3 4:2  0:2/3 2:1/3 4:3"
      written <- evalEither four
      assert (all (`isInfixOf` written)
        -- Eighth triplets, a quintuplet and a septuplet in one beat or two.
        [ "\\tuplet 3/2 { c'8 d'8 e'8 } f'4 \\tuplet 5/4 { g'16 a'16 b'16 c''16 b'16 } g'4 |"
        , "\\tuplet 7/4 { c'8 d'8 e'8 f'8 g'8 a'8 b'8 } c''2 |"
        -- Quarter triplets span two beats; a rest and the note after it share one.
        , "| \\tuplet 3/2 { c'4 e'4 g'4 } c''2 |", "| \\tuplet 3/2 { r8 c'4 } d'8 e'8 f'2 |"
        , "| \\tuplet 3/2 { c'2 d'4 } e'2 |", "| \\tuplet 3/2 { c'4 d'8 } e'4~ e'2 |" ])
      -- A tuplet that ends the bar is followed by its bar line.
      three <- engraved 3 "0 2 [4 5 7]:1/3"
      assert (either (const False) ("c'4 d'4 \\tuplet 3/2 { e'8 f'8 g'8 } |" `isInfixOf`) three)
      -- Rhythms that are neither on the 32nd-note grid nor a tuplet still fail.
      assert . isLeft =<< engraved 4 "0:1/16 2:15/16 4:3"
      assert . isLeft =<< engraved 4 "0:1/3")
  , ("staff --legend lists each chord once, named, with its notes as steps", withTests 1 $ property $ do
      let legendOf kinds src = do
            doc <- evalEither (parseDocument (header ++ "meter 4\n" ++ src))
            pure (engraveWith defaultStaffOptions {staffLegends = kinds} (performance doc) (sheetView doc) (score doc))
          -- Open C (x32010), A minor 7 twice (shown once), then C over E.
          part = "g: (-12 -8 -5 0 4):4 (-15 -12 -8 -5 0):2 (-15 -5 0 4):2 (-8 -5 0):4\n"
      out <- legendOf [("right", LegendGuitar)] ("right: " ++ drop 3 part) >>= evalEither
      -- C, Am7 (its second voicing is the same chord) and C/E.
      let count needle text = length (filter (needle `isPrefixOf`) (tails text))
      count "\\center-column { \\bold" out === 3
      assert ("\\concat { \"C\" }" `isInfixOf` out && "\\concat { \"Am7\" }" `isInfixOf` out && "\\concat { \"C/E\" }" `isInfixOf` out)
      -- Open C and C/E are playable as written; this Am7 needs a stretch, so
      -- it is shown in another voicing with the written steps beside it.
      count "another voicing" out === 1
      assert ("written -15 -12 -8 -5 0" `isInfixOf` out)
      -- Each sounding string's note is labelled with its step.
      mapM_ (\st -> assert (("\\teeny \"" ++ st ++ "\"") `isInfixOf` out)) ["-12", "-8", "-5", "0", "4"]
      piano <- legendOf [("right", LegendPiano)] ("right: " ++ drop 3 part) >>= evalEither
      assert ("\\filled-box" `isInfixOf` piano && "\\draw-circle" `isInfixOf` piano)
      chords <- legendOf [("right", LegendChords)] ("right: " ++ drop 3 part) >>= evalEither
      assert ("\\teeny \"-12 -8 -5 0 4\"" `isInfixOf` chords)
      -- A melody alone has no chords; a missing instrument is an error.
      melody <- legendOf [("right", LegendChords)] "right: 0 2 4 5\n" >>= evalEither
      assert ("no chords" `isInfixOf` melody)
      missing <- legendOf [("nobody", LegendChords)] "right: 0 2 4 5\n"
      assert (either ("unknown instrument nobody" `isInfixOf`) (const False) missing)
      -- Without a legend the page ends with the score.
      unlegended <- legendOf [] ("right: " ++ drop 3 part) >>= evalEither
      assert (not ("\\markup \\column" `isInfixOf` unlegended)))
  , ("staff --dynamics marks the dynamic where it changes", withTests 1 $ property $ do
      let engravedWith options extra src = do
            doc <- evalEither (parseDocument (header ++ extra ++ "meter 4\n" ++ src))
            evalEither (engraveWith options (performance doc) ((sheetView doc) {numbers = False}) (score doc))
          engraved = engravedWith defaultStaffOptions {staffDynamics = True}
      -- Off by default: engrave writes no letters.
      unmarked <- engravedWith defaultStaffOptions "" "right: vel 0.4 [0 2 4 5]\n"
      assert ("{ c'4 d'4 e'4 f'4 |" `isInfixOf` unmarked)
      changes <- engraved "" "right: vel 0.4 [0 2 4 5] [vel 0.4 [7:2] vel 0.3 [5 4]] cresc 0.4 0.9 [2 4 5 7] vel 0.9 [9:2 7:2] vel 0.6 [humanize 3 [5 4 2 0]] 0:4\n"
      -- A bar's dynamic is its strongest attack, so softer notes in a figure
      -- are unmarked; a cresc. is marked from where it starts, and the level
      -- it reaches after it; humanizing doesn't count; plain notes are fff.
      assert ("c'4\\p d'4 e'4 f'4 | g'2 f'4 e'4 | d'4_\\markup \\italic \"cresc.\" e'4 f'4 g'4 | a'2\\ff g'2 | f'4\\mf e'4 d'4 c'4 | c'1\\fff |" `isInfixOf` changes)
      fading <- engraved "" "right: vel 0.8 [0 2 4 5] dim 0.8 0.3 [7 5 4 2] vel 0.3 [0:4]\n"
      assert ("c'4\\f d'4 e'4 f'4 | g'4_\\markup \\italic \"dim.\" f'4 e'4 d'4 | c'1\\pp |" `isInfixOf` fading)
      -- A part that never sets strength (humanized or not) gets no marks.
      plain <- engraved "" "right: 0 2 4 5 humanize 4 [7 5 4 2]\n"
      assert ("{ c'4 d'4 e'4 f'4 | g'4 f'4 e'4 d'4 |" `isInfixOf` plain)
      -- As in a piano reduction, a staff shows the strongest dynamic in a bar,
      -- whichever instrument plays it.
      shared <- engraved "instrument a = piano staff treble\ninstrument b = piano staff treble\n" "a: vel 0.4 [0 _ 0 _ 0 _ 0 _]\nb: vel 0.8 [_ 4 _ 4 _ 4 _ 4]\n"
      assert ("c'4\\f e'4 c'4 e'4 | c'4 e'4 c'4 e'4 |" `isInfixOf` shared))
  , ("LilyPond golden views", withTests 1 $ property $ do
      mapM_ (\name -> do
        source <- evalIO (readFile ("examples/neomusic/"++name++".neomusic"))
        doc <- evalEither (parseDocument source)
        actual <- evalEither (engrave (performance doc) (sheetView doc) (score doc))
        expected <- evalIO (readFile ("test/golden/neomusic/"++name++".ly"))
        actual === expected) ["scale","twinkle","voices","ties","tempo","curves","cents"])
  , ("lyrics: parsing, validation, transforms and views", withTests 1 $ property $ do
      -- parseLyrics splits words at spaces and hyphens, and tracks holds.
      let phraseText = "ooh_ ahh__ the tree line in the morn-ing mmm"
      parsed <- evalEither (parseLyrics phraseText)
      parsed ===
        [ Syllable "ooh" False, Hold
        , Syllable "ahh" False, Hold, Hold
        , Syllable "the" False, Syllable "tree" False, Syllable "line" False
        , Syllable "in" False, Syllable "the" False
        , Syllable "morn" True, Syllable "ing" False
        , Syllable "mmm" False ]
      parseLyrics "ooh _ _" === Right [Syllable "ooh" False, Hold, Hold]
      parseLyrics "wa-ter-fall" === Right [Syllable "wa" True, Syllable "ter" True, Syllable "fall" False]
      mapM_ (assert . isLeft . parseLyrics) ["", "   ", "_ a", "-a", "a-", "a--b", "a_b"]
      -- Exact proposal example parses and attaches to all 13 pitched notes.
      let proposal = header ++ "right: \"" ++ phraseText ++ "\" [7:2 9 12 11 9:2 7:1/2 9:1/2 11 9:1/2 7:1/2 4 4:2 2:2]\n"
      doc <- evalEither (parseDocument proposal)
      (_, withLy) <- evalEither (flattenLyrics (score doc))
      [ly | (_, Just ly) <- withLy] === parsed
      -- Rests take nothing; chords take one syllable.
      restDoc <- evalEither (parseDocument (header ++ "right: \"la la\" [0 _ (2 6)]\n"))
      (_, restLy) <- evalEither (flattenLyrics (score restDoc))
      map snd restLy === [Just (Syllable "la" False), Nothing, Just (Syllable "la" False)]
      -- Transforms: stretch, transpose, and retrograde keep lyrics aligned.
      transDoc <- evalEither (parseDocument (header ++ "right: stretch 2 [\"ooh_ la\" [0 2 4] + 5]\n"))
      (_, transLy) <- evalEither (flattenLyrics (score transDoc))
      map snd transLy === [Just (Syllable "ooh" False), Just Hold, Just (Syllable "la" False)]
      revDoc <- evalEither (parseDocument (header ++ "right: rev [\"ooh_ la\" [0 2 4]]\n"))
      (_, revLy) <- evalEither (flattenLyrics (score revDoc))
      map snd revLy === [Just (Syllable "la" False), Just (Syllable "ooh" False), Just Hold]
      let rawLy = Lyrics [Syllable "ooh" False, Hold, Syllable "la" False] (Line "right" (n 0 <> n 2 <> n 4))
      reverseScore (reverseScore rawLy) === rawLy
      -- Count mismatches and malformed/nested lyrics fail naming part and bar.
      parseDocument (header ++ "right: _:4 \"la la\" [0 2 4]\n")
        === Left "right, bar 2: 2 syllables and holds for 3 notes"
      parseDocument (header ++ "meter 3\nright: _:3 \"la la la\" [0 2]\n")
        === Left "right, bar 2: 3 syllables and holds for 2 notes"
      assert (isLeft (parseDocument (header ++ "right: \"la\" [\"la\" [0]]\n")))
      assert (isLeft (parseDocument (header ++ "right: \"a--b\" [0 2]\n")))
      -- Staff (LilyPond): named Voice + Lyrics with --, __, _, and \skip 1.
      sheet <- evalEither (engrave (performance doc) ((sheetView doc) {numbers = False}) (score doc))
      assert (all (`isInfixOf` sheet)
        [ "\\new Voice = \"treble-1\""
        , "\\new Lyrics \\lyricsto \"treble-1\""
        , "\"ooh\" __ _ \"ahh\" __ _ _ \"the\" \"tree\" \"line\" \"in\" \"the\" \"morn\" -- \"ing\" \"mmm\"" ])
      partial <- evalEither (parseDocument (header ++ "right: 0 \"la\" [2] 4\n"))
      partialSheet <- evalEither (engrave (performance partial) ((sheetView partial) {numbers = False}) (score partial))
      assert ("\\skip 1 \"la\" \\skip 1" `isInfixOf` partialSheet)
      -- MIDI: SMF lyric meta events (0xff 0x05) at note onsets, skipping holds, once per chord, UTF-8.
      midBytes <- BL.toStrict <$> evalEither (midi (performance doc) (score doc))
      let meta s = BS.pack ([0xff, 0x05, fromIntegral (length s)] ++ map (fromIntegral . fromEnum) s)
      assert (all (`BS.isInfixOf` midBytes) [meta "ooh", meta "ahh", meta "morn-", meta "ing", meta "mmm"])
      assert (not (meta "_" `BS.isInfixOf` midBytes))
      chordMid <- BL.toStrict <$> evalEither (midi (performance restDoc) (score restDoc))
      let countBS needle hay = length [() | i <- [0 .. BS.length hay - BS.length needle], BS.take (BS.length needle) (BS.drop i hay) == needle]
      countBS (meta "la") chordMid === 2
      utfDoc <- evalEither (parseDocument (header ++ "right: \"caf\xe9\" [0]\n"))
      utfMid <- BL.toStrict <$> evalEither (midi (performance utfDoc) (score utfDoc))
      assert (BS.pack [0xff, 0x05, 5, 0x63, 0x61, 0x66, 0xc3, 0xa9] `BS.isInfixOf` utfMid)
      -- Numeric & HTML views: aligned lyric row under lyricked lanes.
      numText <- evalEither (numeric plain (score restDoc))
      numText === "right: 0  _ (2 6)\n       la   la\n"
      numProp <- evalEither (numeric plain (score doc))
      assert (all (`isInfixOf` numProp) ["ooh", "ahh", "morn-", "ing", "mmm"])
      htmlOut <- evalEither (numericHtml plain (performance doc) (score doc))
      assert (all (`isInfixOf` htmlOut) ["<span class=\"lyric\">ooh</span>", "<span class=\"lyric\">morn-</span>", "<span class=\"lyric\">_</span>"]))
  ]

-- | Replace the first occurrence of a substring.
replace :: String -> String -> String -> String
replace old new s = case [i | i <- [0 .. length s - length old], take (length old) (drop i s) == old] of
  (i : _) -> take i s ++ new ++ drop (i + length old) s
  [] -> s
