# Score authoring and timed speech

Implementation preferences from the December 29 review of [#53](https://github.com/hyperswine/neomusic/issues/53), [#54](https://github.com/hyperswine/neomusic/issues/54), [#55](https://github.com/hyperswine/neomusic/issues/55), [#56](https://github.com/hyperswine/neomusic/issues/56) and [#51](https://github.com/hyperswine/neomusic/issues/51). The baseline is 1.0.4.0 at aa57b99. The review required existing 1.x scores to retain their meaning.

## Phrase length (#53)

Implement this first. Two shipped scores, sigil-boss and sigil-ritual, define and call a binding named `fill`. Preserve those calls. Use the evaluator’s existing rational `scoreLength`, including its longest-branch rule for parallel music. Append a trailing rest for a short phrase, preserve an exact match, and report both actual and requested lengths on overflow. Test fractional beats, parallel music, and both existing bindings.

## Repeated transformations (#54)

Use explicit beat intervals independent of the display meter. Cut the input on exact beat offsets. For the first version reject a note crossing a cut and report the part and boundary beat. Accept a short last group. Require the function to preserve each group’s duration. Verify that applying pedal per group produces the same note onsets and pedal releases as the explicit version. Specify supported built-ins and how to pass arguments to a user definition before finalizing grammar.

## Named sections (#55)

Expand a form in score beats before rendering. An omitted part rests for the entire section. Use the longest part as the section length and diagnose an explicitly shorter part unless the author pads it. Keep section names available to views. Before implementing the syntax, settle how a whole-part transform spans repeated sections, how section-local conductor changes are offset, and whether legacy top-level part lines can coexist with a form. Compare a repeated chorus, an omitted instrument, and a coda tempo change against a hand-expanded arrangement, including exact beat positions and whole-part humanization.

## Dictionary syllables (#56)

Keep automatic splitting opt-in in 1.x. Preserve handwritten hyphens, holds and fillers. Allow an author to put a whole word on one note explicitly. The checker and renderer must agree on the chosen pronunciation and its note boundaries. Pin the dictionary and pronunciation selection and pass the resolved boundaries to the runner. Report the per-word count on mismatch and flag unknown words treated as one syllable. Test alternate pronunciations, manual splits, unknown words and holds without a singer installation. Compare shipped scores under the legacy default.

## Timed speech (#51)

Treat spoken lines as a separate feature. A phrase has a scored time span and natural speech timing. Prefer a render error identifying the available and recorded durations when natural speech overruns. Keep checking and non-audio exports available without a backend, preserve existing uses of `speak` as a name, and route speech through instrument gain and sends. Verify onset and available duration at two constant tempos and across a tempo change within the span. Exercise cache reuse, invalidation and missing-backend diagnostics. Backend choice is open.

## Verification

Use small original fixtures for new behavior. Cover the parser, evaluator, affected exports, language reference and editor. Compare the existing score fixtures and release contract against the baseline. Report backend-independent checks and any real backend integration run separately.

### Section semantics selected for implementation

- A section header begins at the left margin. Its indented part lines use the
  existing expression grammar. A deeper indent continues the preceding part.
  Existing scores without section declarations keep their current line folding.
- A score with sections supplies one form. Expand section occurrences in the
  written order. Every explicitly present part, including the conductor, must
  fill its section. For an omitted part, insert silence of the measured length.
  Evaluate all declared sections, including unused ones, so errors name the
  offending section and part.
- Sectioned scores use section part lines exclusively. A separate whole-part
  wrapper can apply an ordinary score function to the assembled line after all
  occurrences and rests have been joined. This gives humanization one continuous
  input and lets an author choose section-local humanization explicitly.
- Offset conductor expressions by the preceding sections' exact beat lengths.
  Collect the start, end and name of each occurrence for rehearsal marks and
  analysis. Repeated occurrences retain the same section name.

## Implementation and verification

The five features are implemented on `feature/score-authoring`. The language
reference documents their syntax and the precedence of existing user bindings.
The package version is 1.0.5.0 for the additive public interface.

- `fill` pads to an exact written duration. `per` accepts a short final group and
  verifies the duration of each transformed group. It reports a cut through a
  note, spoken cue, continuing lyric hold or nonconstant tempo curve.
- Named sections expand before a whole-part wrapper runs. Tests compare a
  repeated section, a silent part and conductor changes with their hand-expanded
  equivalent. Numeric, staff and analysis views retain the form.
- Dictionary groups use the pinned first CMUdict pronunciation and pass its
  phonemes per note to the singer. Explicit hyphens, standalone and attached
  holds, forced single-note words and unknown-word warnings have regression
  coverage. Ordinary lyric groups retain their existing diagnostics.
- Speech uses the tempo map at both ends of the cue. A 0.25-second recording
  overruns a half-beat cue whose tempo doubles midway at 120 BPM. The tested
  diagnostic reports 0.1875 seconds available. The mock runner also covers
  cache reuse, voice and text changes, and missing backend diagnostics.

The macOS speech backend rendered the spoken example on the M1 mini through the
CLI. The output had 199,112 stereo frames at 44.1 kHz, with a nonzero peak.
Physical playback, Linux espeak-ng and singing through the real SoulX model were
not exercised in this verification.

The full repository CI sequence passed on the mini at implementation commit
`c6cd4bd` (GHC 9.8.2). It covered the Haskell suite, Python suites, example
pieces, CLI contracts, mock sample and singer workflows, FLAC rendering, release
comparison and the editor JSON-RPC suite. One optional Python test was skipped.
The release gate compared against v1.0.4.0 and reported 20 additions, zero
removals and zero changes. The editor checked 45 score files with zero static
errors and verified the dictionary warning over JSON-RPC.
