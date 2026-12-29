# NeoMusic architecture review: boundaries and semantic edges

Kind: review. Applies to NeoMusic 1.0.4.0 at [e0de764](https://github.com/hyperswine/neomusic/tree/e0de764113dcf1602301ed7ddc64a77ed389fbd5), 28 December 2026.
Issue: [#49](https://github.com/hyperswine/neomusic/issues/49).

This is a source review, not a decision to change the language or an executed
test report. The examples below are suggested regression fixtures. No runtime,
compiler, API or score semantics change with this page.

## 1. What is worth keeping

NeoMusic is a small compositional language first, rather than a sequencer
format or a general-purpose digital audio workstation. The distinction
between musical structure and the rendering of that structure is its best
design decision. The score is not a list of MIDI messages, audio samples or
engraving instructions.

- Exact rational written time, with independent durations, gates and lags.
- A small score tree: lines, silence, sequential composition, parallel
  composition, tempo and lyrics. A shared clock turns written time into
  performed time. Nested tempo shapes and conductor ownership are deliberate.
- Acyclic first-order definitions and an ordinary prelude. Most conveniences
  need no new grammar. See the [naming review](2026-12-15-SCORE-LANGUAGE-NAMING-REVIEW.md).
- Explicit pitch identity, tuning, attack strength and expression. Notation
  and MIDI are views with their own representability constraints; audio is
  not required to make every score meaningful.
- A voice algebra of sources and shapers, with synthesis, sampled sounds and
  sung phrases, rather than one special-case instrument per sound.

The architecture at the reviewed revision looks roughly like this:

```text
.neomusic text -> signatures, expressions, evaluation
                      |
                      v
                 Document (Score, Performance, SheetView)
                      |
                      v
             flattened beat events + shared clock
               |             |              |
               v             v              v
          numeric/staff     MIDI       timed note slots
                                            |
                                            v
                              recording/voice preparation
                                            |
                                            v
                             Timeline -> planned mix -> buffers
                                            |             |
                                            v             v
                                         encoding      analysis
```

This is a conceptual diagram, not a claim that the stages already exist as
separate materialized artifacts or execute exactly once.

The concern is not that the algebra is too small. Rather, more features
(sampling, chokes, singing, analysis, buses) are now relying on boundaries
that were designed for a simpler renderer.

## 2. Score validity and audio readiness are different

[Score.hs](https://github.com/hyperswine/neomusic/blob/e0de764113dcf1602301ed7ddc64a77ed389fbd5/src/NeoMusic/Score.hs#L150-L164)
contains musical structure and performance declarations but imports the
audio engine, validates its voices, selects recorded regions and exposes
file-writing functions. This is a dependency of the public API, not necessarily
a reason to break it.

[Language.hs](https://github.com/hyperswine/neomusic/blob/e0de764113dcf1602301ed7ddc64a77ed389fbd5/src/NeoMusic/Language.hs#L341-L374)
also performs asset loading alongside parsing, binding resolution and
evaluation. Asset-free checking is already a good improvement: `Deferred`
recordings retain typed references as placeholders, while full validation
rejects empty placeholders. The existing `check --assets` deliberately checks
all declared assets, including unused declarations, before returning its summary.
It does not guarantee region coverage or successful decoding/rendering.
See [asset-free checking](2026-12-11-ASSET-FREE-SCORE-CHECK.md).

The awkward edge: `loadViewDocument` avoids singing and reference-voice
loading, but still uses the general asset loader for every sample set and
room. Thus a missing unused sample or room can prevent a numeric or staff
view even though it does not affect that view. MIDI can genuinely depend on
sample-group metadata for chokes; it does not need PCM synthesis. WAV
headers are read by the loader; this is not necessarily decoding all samples.

A useful internal division would be:

| Artifact | Contains | What it should not require |
|---|---|---|
| Checked score | validated musical structure, names, beat events, tempo, lyrics and declared settings | recorded audio, singer, encoder |
| Resolved performance | the metadata required by the requested view, including sample selection/group metadata when relevant | unrelated assets |
| Prepared timeline | performed times, frequencies, contours, voice and choke decisions, render dependencies | output-format-specific decisions |
| Rendered mix | physical buffers, master transform, explicit sample rate | parsing the score again |

This is a possible organization, not new public types to add indiscriminately.
Keep the existing API as a facade in 1.x. Use the
[render-plan intent](2026-12-25-RENDER-PLAN-INTENT.md) rather than starting a
second competing design. Retain `check --assets`'s all-declared-assets
contract and decide/document missing-asset behavior for each view before
changing it.

Acceptance candidates: remove an unused sample pack and room impulse,
then check which views truly need them; separately exercise MIDI with a
group choke and verify the resulting note-offs. A note that needs a missing
sample at render time must still fail explicitly. Check the old CLI and
Haskell entry points against the proposed internal split.

## 3. Bus identity and the meaning of a stem

[Audio.busGroups](https://github.com/hyperswine/neomusic/blob/e0de764113dcf1602301ed7ddc64a77ed389fbd5/src/NeoMusic/Audio.hs#L1484-L1497)
groups notes by equal sound, gain, pan and send; it does not include the
instrument/part name in its identity. This behavior is documented in
[REFERENCE](REFERENCE.md). Sharing an amplifier is musically useful, but
equality of output settings is a surprising way to declare shared routing.
Changing a pan or gain can split an amplifier and change the sound for
reasons beyond that parameter's apparent purpose.

A second consequence is nonlinear mixing. For a nonlinear bus operator
`D`, generally `D(a + b) != D(a) + D(b)`. The full mix runs shared driven
buses on summed input. `partStems` renders each part separately; its
[implementation comment](https://github.com/hyperswine/neomusic/blob/e0de764113dcf1602301ed7ddc64a77ed389fbd5/src/NeoMusic/Audio.hs#L903-L919)
explicitly excludes shared driven buses from its stem-summation guarantee.
The CLI reference and printed summary currently state that the stems sum
to the premaster mix without that qualification.

- **1.x:** document and report the exception, and test it. A per-part
  diagnostic stem is not a uniquely attributable contribution to a
  nonlinear shared bus. Do not silently promise exact reconstruction.
- **2.0 design option:** assign a bus identity explicitly. Independent
  instruments remain independent unless routing says otherwise; a shared
  bus may have a bus-level export. This would change existing routing
  semantics and requires a migration decision, not an unannounced fix.

Fixture: two overlapping parts with equal driven-bus settings, and the
same part pair with independent buses. Compare the pre-encoding premaster
samples with the sum of separately rendered stems (within a numerical
tolerance). Include a linear/independent control and a nonlinear shared
case. PCM quantization is a separate issue. Test that changing only pan
does not accidentally change declared routing in the explicit-bus design.

## 4. Choke decisions need a common source of truth

[Score.chokeOnsets and eventGroups](https://github.com/hyperswine/neomusic/blob/e0de764113dcf1602301ed7ddc64a77ed389fbd5/src/NeoMusic/Score.hs#L708-L739)
are shared by audio and MIDI, which is the right general idea. Two edges
are worth addressing:

1. The code excludes rests and zero-strength events from group discovery,
   but the `Choke name` branch of the predicate checks only the named
   instrument and onset/length conditions. A rest later in a closed-hat
   line can therefore qualify as a named choke without playing a sound.
   For example, in a Haskell fixture at 60 BPM, play an open hat for four
   beats at beat zero and start a closed-hat line containing only a
   one-beat `rest` at beat one (using `Silence 1 :>>: Line "closed" rest`
   in parallel). The expected open-hat choke is `Nothing`; the predicate
   appears to give `Just 1`. This is a source-derived expectation, not
   a test result. Repeat with a zero-strength pitched hit, and add a real
   closed hit at beat one as a positive control.
2. `eventGroups` asks `chooseRegions set 0` using written/base frequency
   and the written duration. Render planning instead uses
   [takeNumbers and noteOnFrequency](https://github.com/hyperswine/neomusic/blob/e0de764113dcf1602301ed7ddc64a77ed389fbd5/src/NeoMusic/Audio.hs#L976-L1013)
   with performed duration. A nonconstant pitch contour at note-on, or a
   map whose round-robin takes have different groups, can therefore yield
   different group identities. Test a small in-memory sample set with
   two different take groups, then a curve beginning on a different
   sample key, against the planned playback. Explicitly decide what
   happens for chord events with pitches on different groups: current
   choke results are per beat event, not per sounding pitch.

Also check lag ordering: a later written event can be earlier in
performed time. Preserve the rule that simultaneously written notes
do not choke each other; decide explicitly how reversed performed order
is treated and ensure neither renderer creates negative choke lengths.

Rather than adding more parallel approximations, resolve the identities
and timing needed by the choke policy in one preparation step, reused
by MIDI and audio. Group chokes may still depend on metadata; an
asset-free score check should not pretend to have made those decisions.
Existing rest/group tests in
[test/NeoMusicScoreTests.hs](https://github.com/hyperswine/neomusic/blob/e0de764113dcf1602301ed7ddc64a77ed389fbd5/test/NeoMusicScoreTests.hs#L1081-L1134)
cover ordinary played chokes and static group maps. Extend them with the
isolated cases above. Treat fixes to unintended behavior as explicit
bug fixes with compatibility assessment.

## 5. Semantic source round trips

[Language.prettyScore](https://github.com/hyperswine/neomusic/blob/e0de764113dcf1602301ed7ddc64a77ed389fbd5/src/NeoMusic/Language.hs#L954-L994)
uses `flatten`, which drops lyric annotations. It prints expanded note
leaves and reconstructs the conductor. Consequently lyrics are lost
from expanded source, and preserving individual lyric tokens would not
in itself preserve a sung phrase's boundaries and lead-in. For sung
instruments, reparsing the output with the same headers may refuse it
because notes have no lyrics. The existing public function need not
reconstruct the original authoring syntax: the problem is lost meaning.

Test parse/expand/parse with simple syllables and holds, an internal
rest, nested tempo scopes and parallel parts. Compare the relevant
normalized score data: pitches, written onsets, duration, gate, lag,
strength, pitch/level contours, tempo and lyrics, plus the sung block
boundaries. Use a mocked voice backend if audio is needed; do not
require model downloads. A canonical printer must either preserve the
supported semantics or state explicitly what it cannot represent.

## 6. Maintainable renderer, not another DSP language

At this revision `Audio.hs` is about 2,000 lines. It owns modulation,
the classic patch renderer, general voice graph compilation/stepping,
sample playback, buses, reverb, mixing, master processing and output
encoding. The `Classic` fast path has a documented expansion into the
voice algebra; a test relates them. There is a good reason for that
specialization. Do not remove it just to eliminate a second code path.

Keep the general graph as the semantic reference, with specialized
implementations that have equivalence tests at relevant sample rates and
note boundaries. Split internal concerns by purpose (signal/DSP kernels,
voice execution, sample selection, mix planning, mixing, encoding) while
keeping the public facade. Do not add exposed modules simply because
files are split.

The existing audio `Planned` representation is a useful starting point.
Premaster rendering and `partStems` both call `planned` today; analysis
prepares a whole timeline before selecting report windows. Intentional
re-rendering for stems or applying an effect to a sum is distinct from
avoidable repeated validation/resolution. Synthesis and voice caches
also have real phrase/time/model dependencies. Preserve the stage order
and compare results before sharing work. The December 25 intent already
sets out the acceptance criteria.

## 7. Finite does not mean affordable

Acyclic definitions avoid recursion, but `Repeat` accepts a nonnegative
machine-sized integer and expands using `mconcat (replicate k' x)`
([evaluator](https://github.com/hyperswine/neomusic/blob/e0de764113dcf1602301ed7ddc64a77ed389fbd5/src/NeoMusic/Language.hs#L887-L901)).
Repeated references and nested repetitions can make very large trees.
[Audio.planned](https://github.com/hyperswine/neomusic/blob/e0de764113dcf1602301ed7ddc64a77ed389fbd5/src/NeoMusic/Audio.hs#L836-L860)
checks the rendered sample count fits the platform's integer range,
not whether the buffers are affordable in memory.

An optional preflight could expose bounds/estimates for event expansion,
performed duration, largest buffers, voice/backend requests and temporary
storage. Separate exact quantities from estimates and unknowns: tails,
model behavior, graph structure, reverb and concurrent stems matter.
Reject impossible or explicitly over-budget work before expanding or
launching a backend. Do not add new restrictive defaults to 1.x silently.

Fixture: a small acyclic nested repeat whose expanded count is known,
but exceeds an explicitly chosen test budget; confirm a cheap diagnostic
before materialization. Use a tiny limit rather than exhausting a real
machine. Test a larger legal plan, arithmetic overflow and any unbounded
estimate as separate cases.

## 8. Suggested order

| When | Work | Compatibility |
|---|---|---|
| First | Regression fixtures for chokes and lyric/source round trips; clarify nonlinear stem guarantee | 1.x bug investigation and documentation; report any changed render |
| Next | Establish checked score, metadata and timeline responsibilities; inspectable render plan and cost preflight | Internal/additive 1.x where parity holds |
| Alongside | Move large audio internals behind existing exports; maintain fast-path equivalence | 1.x with API snapshots and output parity |
| Later | Explicit bus routing and a narrower, more disciplined public API where necessary | Design discussion for 2.0, with migration examples |

Avoid turning the review into a mandate to add another general-purpose
language, a full DAW, or a generalized DSP environment. The existing
score and voice algebra are useful because they are small. Prefer fewer
implicit rules and clearer intermediate artifacts to more surface
features.

All findings above were obtained by reading the pinned source and
reference. No compiler, renderer, singer, asset download or performance
benchmark was run for this review. Refer to
[the 1.x freeze](2026-12-14-V1-RELEASE-CRITERIA.md) and open separate issues
for implementation work.

## 9. Singer installation and recovery

Three fixture checks on 1.0.4.0 exposed gaps in the installer contract.

- A failed upgrade could leave the old virtual environment running new inference
  code and weights. Prepare and validate the replacement together, including its
  demo voice, before switching the paths used by the renderer. The regression
  changes both code and weights and forces environment validation to fail.
- Removing execute permission from the installed Python left its content digest
  intact. An offline fetch reported “Already installed” for an interpreter the
  renderer could no longer start. Check executable access and rebuild from the
  cached archives when it is missing.
- The Apple Silicon preflight accepted macOS 13 even though the pinned wheels
  require macOS 14. Check the OS version before creating the installation folder
  or downloading the model. Cover both sides of the version boundary.
