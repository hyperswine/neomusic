# NeoMusic score-language names

Kind: intent note and naming review. Applies to the NeoMusic 1.x score
language as of 2026-12-15. This records what the names mean today and
what might read better in a later revision. The names below are options,
not a decision to change the language.

## What a name should tell the reader

Can I tell what will change in the score, and what will stay where it is,
without knowing the traditional term or opening the definition? Start
with the thing being changed: written spacing, sounding length, onset
offset, attack strength, expression, pitch, or tempo. These distinctions
are already in the language. The names ought to make them easier to find.

Short names are still useful when their meaning is clear in context.
Keep the ordinary definitions in the [prelude](../src/NeoMusic/prelude.neomusic)
and use the [reference](REFERENCE.md#3-the-score-language) to explain the
primitives. There is no need to turn each musical convenience into grammar.

## Current names and possible alternatives

| Current name or idea | What it does today | Names worth trying |
|---|---|---|
| `staccato x`, `legato x` | Multiply sounding length by 1/2 or 3/2 without changing the written rhythm or onset spacing. The latter can make adjacent notes overlap; it is not a separate rule for joining notes. | `shortenNotes` / `lengthenNotes` for presets; `scaleSoundingLength` for a factor. Avoid `setNoteLength`: this scales the existing gate. |
| `gate` vs `stretch` | `gate` changes how long notes sound relative to their written durations. `stretch` scales written durations and onset offsets, leaving the gate ratio alone. | `scaleSoundingLength` vs `scaleWrittenTime`. Try these side by side; shortening a note and moving the next note earlier are different operations. |
| Arpeggio | A musical idea, not a named score builtin or prelude function. A fixed broken chord can already be written as a sequence of notes; that is different from transforming a chord value. | `spreadChord` if the intent is to offset attacks; `playChordInOrder` if the intent is a sequence. `rollUp` / `rollDown` could name a chosen pitch order. The name should not silently decide whether notes overlap or whether the phrase gets longer. |
| `humanize #seed x` | Repeatably combines `loose` (delays notes by up to 1/48 beat) and `vary` (reduces attack strength by up to 15%). It does not make notes early, add pitch drift, or alter the written rhythm. | `varyTimingAndStrength` for the recipe, or `varyDelayAndStrength` if late-only matters at the call site. Try `varyDelay` and `varyStrength` for the parts. `jitterTiming` would suggest the offsets can go in either direction. |
| `vel`, `swell`, `cresc`, `dim` | `vel` scales attack strength; `swell` shapes expression within each note. `cresc` and `dim` are the same phrase-wide curve over both attack strength and expression; the arguments determine direction. | `scaleAttack`, `shapeNoteLevel`, and `shapePhraseDynamics`. `growLouder` is friendly for a preset whose direction is fixed, but would misdescribe the current two-endpoint function when the endpoints go down. |
| `hold`, `rit`, `accel` | `hold` performs a group more or less slowly by applying reciprocal speed. `rit` and `accel` both ramp from normal speed to the supplied ratio; neither name enforces direction. Written durations stay the same. | `scalePerformedTime` for `hold`; `rampSpeedTo` for the common operation. Keep these distinct from changing a note gate or the written beat count. |
| `echo #n #v x` | Sequences an original and a reduced-strength copy, then repeats the pair `n` times. It is not an audio delay or a decaying chain of copies. | `repeatWithSofterCopy`, or spell out the composition when it matters. `echo` remains a useful conventional shorthand. |

## Compare the names in a score

Today, these two lines read differently only if the reader knows the
meaning of staccato:

```text
shortSound x = staccato [x]
shortPhrase x = stretch 1/2 [x]
```

With `[0 4]` as input, the first still starts the second note at beat 1
but makes both notes sound for half a beat under a steady clock. The
second starts the second note at beat 1/2 and writes a one-beat phrase
instead of two. Put that pair alongside `shortenNotes` and
`scaleWrittenTime` when judging which names read best.

A useful direction to explore is direct names in examples, with familiar
musical words still available as prelude aliases. Existing definitions
and their behaviour stay untouched by this review. Even additive names
deserve a compatibility check if adopted: the parser uses prelude
signatures to determine what a call consumes, and existing scores can
shadow prelude names.

Related: [prelude design](2026-10-13-NEOMUSIC-PRELUDE.md),
[composition and clocks](2026-10-21-NEOMUSIC-COMPOSITION.md), and
[1.x compatibility](2026-12-14-V1-RELEASE-CRITERIA.md).
