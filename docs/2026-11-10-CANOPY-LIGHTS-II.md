# Canopy Lights II: Afterglow

**Kind:** implementation and composition record. Applies to the working tree
following `492e16a`, 2026-11-10.
**Status:** version two passed acceptance on 2026-11-10, as confirmed by the
owner after listening. The owner considers it among NeoMusic's better-sounding
tracks currently. The original remains a comparison, without a separate
acceptance verdict.

## Two arrangements

The [original score](../examples/neomusic/canopy-lights.neomusic) is preserved:
D major, 3/4, rolling harp, piano and a flute bridge. Its original November 7
renders remain in `output/canopy-lights/`; a fresh render with the corrected
sample-take policy lives in `output/canopy-lights-current/`. The shareable
[original MP3](../examples/neomusic/audio/canopy-lights.mp3) uses today's engine.

[Version two](../examples/neomusic/canopy-lights-v2.neomusic), subtitled
*Afterglow*, moves to 4/4 at 108 BPM, with 48 bars (192 beats): intro 4,
A 8, A' 8, flute bridge 8, chorus 16, coda 4. The original A–B–D–F# melodic
rise remains recognizable, but pickups, offbeat sustains and rests rephrase
it. The chorus rises to A5 and uses Gmaj9–A13–F#m7–Bm9, followed by Em9–A13–Dmaj9.
The bridge borrows G minor's B-flat before returning to D.

The piano accompaniment attacks off the beat; harp accents group eighths
3+3+2. Recorded electric bass connects roots with fifths and anticipates
changes on the final eighth. A quiet kick, sidestick and alternating hat
support the groove. Bell answers replace continuous melody doubling, and a
slow triangle/sine pad sits beneath the acoustic instruments. Humanization
varies touch and onset; there is no conflicting tempo writer.

[Version-two MP3](../examples/neomusic/audio/canopy-lights-v2.mp3).
WAV, MIDI, numeric text, HTML preview, LilyPond source and mix analysis are
under `output/canopy-lights-v2/`. The 2,097-note score lasts 106.667 seconds;
the rendered release/reverb tail extends it to 114.167 seconds.

## Balance and measurements

The first version-two mix exposed why independently peak-normalized solos
cannot establish balance within the full mix. With normalization disabled,
the pad's full-length RMS was -12.29 dBFS, against the melody's -13.48 dBFS:
it was competing with the melody. Its gain was reduced from 0.5 to 0.12
(-12.40 dB). The flute and glock were far below their intended roles and
were raised 18.06 and 26.02 dB respectively. The harp and light kit also
received modest boosts. These are measured balance decisions, not an
assessment by ear.

The original's fresh analysis reproduces -18.0 LUFS / 9.6 LU LRA. Its
premaster peak is 2.308327 at 56.123878 seconds, reduced 9.20 dB to 0.8.
The final chord is no longer the peak. Both the original and the new version
retain their dynamics rather than using a limiter to force a loudness target.

Final version two measures **-19.0 LUFS**, **10.1 LU LRA**, with a sample
peak of 0.8 (-1.94 dBFS) and FFmpeg true peak of -1.9 dBFS. There are no
samples above full scale. Its premaster peak is 2.775930 at 87.538027 seconds;
normalization reduces it 10.81 dB. These measurements are from the mastered
floating-point render, before MP3 encoding. The main tune is 1:46.667;
the full WAV with tail is 1:54.167.

## Mix diagnostics

```
cabal run neo-music -- analyze examples/neomusic/canopy-lights-v2.neomusic
```

`NeoMusic.Analysis` renders once before mastering and measures the actual
master function's output. It reports premaster and mastered stereo sample
peaks (time/channel), normalization gain, full-length RMS, samples above
full scale, and named notes active at the premaster peak, including release
and one-shot tails. Silence has no peak time or normalization ratio.

With FFmpeg installed, the CLI measures integrated EBU R128 loudness, LRA
and true peak from floating-point mastered samples. This preserves overs
when normalization is disabled rather than measuring a clipped PCM export.
Without FFmpeg the core report remains available and explicitly says
loudness/true peak are unavailable. FFmpeg failures produce a nonzero exit.

The active-note list is a set of candidates, not causal per-part attribution:
room tails and bus filters can remain after those notes. With master drive,
the printed gain is only the normalization peak ratio; the transfer is
nonlinear. With normalization off the normalization gain is zero.

Correction to the November 7 note: normalization scales **both up and down**
to the requested peak. Uniform gain scaling cancels whenever normalization
is enabled, not only when the raw peak exceeds the target. Independently
normalized solos do not measure the parts' relative level in the full mix.

## Independent sample takes

`Audio.Note` now carries `notePart :: Maybe String`. Score lowering assigns
the declared instrument name; counters key on that identity plus rounded
note-on pitch and advance in onset order. Input order breaks simultaneous
onset ties. Changing another instrument, its ordering or the mix controls
cannot consume this instrument's takes. Repeated lines with the same name
intentionally share a counter. Velocity layers retain the existing sequence
policy; they do not start separate counters.

For Haskell callers, `Audio.note` retains its signature and creates an
anonymous note. Set `notePart` to separate anonymous instrument lanes.
Direct positional `Note` constructors need the new final field. Bus grouping
and stochastic synth seeds are unchanged; this change promises sample-take
independence, not independent random synthesis under arbitrary score edits.
Existing multi-instrument recordings may intentionally change take choices.

## Recorded bass

[Setup and limitations](../examples/neomusic/bass/README.md). Fashionbass
provides 285 verified note WAVs: 19 recorded pitches, five strengths and
three takes. A pinned release archive and individual file hashes make
preparation reproducible; WAVs remain outside Git. A separate audition
covers velocity layers and repeated notes.

A pitch sanity check on the medium-strength first take of each of the 19
recorded pitches used normalized waveform differences over a 250 ms window
starting 250 ms after attack, at 8 kHz, with parabolic lag interpolation
near the expected fundamental. The 15 centres from MIDI 29 through 69 were
within 18 cents; the four lowest were roughly 32–142 cents sharp in this
early window. This is not an exhaustive tuning certification across layers
and takes. Version two stays at MIDI 30 and above. Upstream mapping is
preserved; no blanket retuning hides the low-string attack behaviour.
Cabinet convolution, a separate brushed kit and choir remain future options.

## Validation

Local validation passes all 71 Haskell test groups and 19 Python tests. It includes the Haskell suite (including stereo/silence/overs/
mastering analysis, rendered sample isolation and score identity regression),
all four Python suites, the separate Haskell pieces build, offline bass
preparation, score validation and exports. Existing golden fixtures remain
unchanged. CI has been updated to include the new offline bass tests; remote
CI is not claimed. Owner listening acceptance for version two is recorded above.

Final artifact checks: all 29 example scores pass `check`; `terra-bgm --check`
passes (56 bars / 2,941 notes). Both MP3s decode as 44.1 kHz stereo.
A repeated version-two WAV render is byte-identical, SHA-256
`f1a9989442356ce2e3dadff026bfff9a430d1199af700ccda06c87ecb627d3f0`.
The analysis CLI also succeeds without FFmpeg, retaining its core report and
explicitly reporting unavailable loudness measurements.
