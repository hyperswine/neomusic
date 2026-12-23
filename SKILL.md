---
name: neomusic
description: Use when writing, editing, checking, rendering or mixing `.neomusic` scores, running the `neomusic` command (check, render, play, export midi|sheet|staff, analyze, samples fetch|path|clean), defining NeoMusic sounds or SFZ-sampled instruments, or changing the NeoMusic Haskell library, prelude, tests or language server. Do NOT use for LilyPond, ABC, MusicXML, Sonic Pi, TidalCycles, Strudel or other notations, for DAW projects, or for general MIDI or audio processing with no `.neomusic` file involved.
---

# NeoMusic

An algebraic music notation in Haskell. A score is integers (steps from a
reference pitch) and exact rational durations, combined by ordinary functions.
Bar lines, letter names and staffs are views, not semantics.

Verified 2026-12-01 at commit `2dca620` (package 0.3.0.0), macOS arm64, GHC 9.8.2,
FFmpeg and LilyPond on PATH. Full reference: [REFERENCE](docs/REFERENCE.md) (1.0); language guide: [LANGUAGE](docs/2026-09-22-NEOMUSIC-LANGUAGE.md).
Where dated docs disagree, the later one wins ([index](docs/README.md)); "curves" were
replaced by signals, and tempo shapes by `speed`/`cycle`.

## Build and find the binary

The binary is not normally on PATH. Any GHC 9.8 works (9.8.2, 9.8.4).

```sh
cabal build all                       # add -w ghc-9.8.x if several are installed
NM=$(cabal list-bin exe:neomusic)    # or: cabal run -v0 exe:neomusic -- check FILE
$NM check examples/neomusic/twinkle.neomusic     # 86 notes, 28.8 seconds
```

## Minimal score (verified)

```text
tempo 100
tuning 12 at C4
meter 4
key C
instrument right = piano staff treble
instrument left = piano staff bass gain 0.8

x = 0 0 7 7 9 9 7:2
answer y = y [y + 5]
right: answer [x]
left: [(-12 -5):4]*4
```

`check` prints `22 notes, 9.6 seconds`.

## Richer score (verified: check, wav, mp3, flac, midi, sheet, staff PDF, analyze, loop)

```text
-- 8 bars of 3/4 in A minor. Built-in and defined sounds only, no samples.
tempo 96
tuning 12 at A3
meter 3
key C
sound reed = gain (velocity * adsr 0.04 0.2 0.8 0.2)
  (lowpass (hz 2600 + 0.3 * key) 0.1 (tone triangle + gain 0.15 tone saw))
sound pad from basic
  osc saw unison 3 detune 9
  amp velocity * adsr 0.4 1 0.7 0.9
  cutoff filter 600 0.3 (lfo sine 0.2) 0.8 0.5
reverb hall wet 0.25
master peak 0.8 tail 3
instrument lead = reed gain 0.7 pan 0.1 send 0.3 staff treble
instrument harp = pluck gain 0.6 pan -0.2 send 0.25 staff treble
instrument bass = subBass gain 0.3 staff bass
instrument air  = pad gain 0.25 send 0.4 staff treble
instrument tick = hat gain 0.3 pitch 42          -- GM percussion key 42

tune = 12 11 12 15:2 14 12 [10 8]:1/2 10 7:3      -- 12 beats = 4 bars
triad #r #t = r & [r + t] & [r + 7]               -- #r, #t are number parameters
arp #r #t = [r [r + 7] [r + 12] [r + 12 + t] [r + 12] [r + 7]]:1/2

conductor: _:21 rit 3/4 [_:3]                     -- shared clock; slows the last bar
lead: humanize 1 [cresc 0.5 0.8 [tune] glide 1/4 [vel 0.7 [tune]]]
harp: humanize 2 [vel 0.5 [[arp 0 3 arp -4 4 arp 3 4 arp -2 4]*2]]
bass: legato [[-12:3 -16:3 -9:3 -14:3]*2]
air: level (3/4 + 1/4 * sine 1) [[[triad 0 3]:3 [triad -4 4]:3 _:6]*2]
tick: [_ 0 vel 0.6 [0]]*8
```

`check` prints `104 notes, 15.29... seconds`; it masters at -13.4 LUFS.

## Language

One statement per line; a line starting with whitespace continues the previous
one; `--` starts a comment. Headers: `tempo` (120), `tuning 12 at C4` (or
`tuning 440 hz 1.0595`) before any instrument, `meter` and `key` (sheet views
only), `reverb`, `master`.

| Write | Meaning |
|---|---|
| `0 -2 (0 4 7) _` | note, negative step, chord, rest; one beat each |
| `7:2` `[0 2 4]:1/2` | multiply duration |
| `a b` / `a & b` / `[ ... ]` | sequence / parallel / group |
| `x + 5`, `x - 5`, `x*3` | transpose, repeat (suffixes, left to right) |
| `stretch 2 [x]` `rev [x]` `inv [x]` | time, retrograde, inversion |
| `"O-ver the hills, ooh_" [x]` | words for `x`: one syllable a note, `_` holds one more note, rests take none; counts must match |
| `name = ...`, `f y #n = ...` | binding; function with music (`y`) and number (`#n`) parameters |
| `gate 1/2 [x]` `pedal [x]` | sounding length as a ratio; hold to the group's end |
| `strength 0.5 [x]`, `vel 0.5 [x]` | attack strength 0..1: MIDI velocity, sample layer |
| `level S [x]`, `pitch S [x]` | signal over **each note**: multiplies expression / adds steps |
| `level across S [x]` (also `pitch`, `strength`, `lag`, `dynamics across`) | one phrase-long signal over the whole group |
| `glide 1/4 [x]` | slide into the next note |
| `lag 1/8 [x]` | sound later than written |
| `speed 3/4 [x]`, `speed 1 -> 3/4 [x]`, `speed cycle {1:(1 -> 1.1) 1:(1.1 -> 1)} [x]` | tempo, ramp, repeating time map |

**Signals** `S`: a number, `a -> b`, breakpoints `{0:a 1/4:b 1:c}`, `sine r`,
`square r` (cycles per beat), `noise seed rate`, `start s`, `cents c`, and
`+ - * /`. They run in written time.

**Prelude** ([source](src/NeoMusic/prelude.neomusic); a score may redefine any of it):
`vel swell cresc dim bend vibrato cents hold rit accel swing swingPer staccato
legato up octave vary loose drift humanize twice echo`. New conveniences belong
there, not in the grammar.

**Instruments:** `instrument NAME = SOUND` with `gain pan send staff
treble|bass`, `pitch pitched|unpitched|KEY`, `choke a,b` (a note of this one
ends ringing notes of those), `mono strings`. Built-in sounds: `basic piano sine saw square pluck supersaw
reeseBass subBass kick snare hat noiseSweep` (`piano` is synthesized).

**Sounds:** `sound N from BASE` plus `osc/amp/pitch/cutoff/resonance/highpass/width`
lines, or a voice graph: sources `tone W`, `noise`, `plucked d b`,
`sampled "f.sfz"`, `releases "f.sfz"` (note-off samples), `sung "folder"` (sings the
part's words; audio needs SoulX-Singer and takes minutes for a song); shapers `gain bend
lowpass highpass bandpass drive unison pan bus`. Envelopes here are in seconds.
Full tables: LANGUAGE "Sounds", "Voices", "A bus". `releases`, `choke` and
`mono strings` are described only in [SMT-SUITE](docs/2026-11-27-SMT-SUITE.md).

### Recorded samples

SFZ maps are in `examples/neomusic/{vsco,acoustic,rock,bass}`, audio in a
separate library. A score outside `examples/neomusic` needs **both** directories:

```sh
export NEOMUSIC_SAMPLES=/path/to/neomusic-samples:/path/to/neomusic/examples/neomusic
```

```text
tempo 96
sound damper = gain ((0.6 + 0.4 * velocity) * adsr 0.001 0 1 0.12) sampled "acoustic/salamander.sfz"
             + releases "acoustic/salamander.sfz"
sound kickS  = sampled "rock/kick.sfz"
sound closed = sampled "rock/hat-closed.sfz"
sound opened = gain (adsr 0.001 0 1 0.06) sampled "rock/hat-open.sfz"
reverb space "rooms/jack-lyons/jack-lyons-lp2-stereo.wav" wet 0.3
instrument keys = damper gain 1.2 send 0.3
instrument kick = kickS pitch 36
instrument hat  = closed gain 0.5 pitch 42 choke open
instrument open = opened gain 0.5 pitch 46
keys: humanize 3 [vel 0.6 [pedal [(0 4 7):2 (5 9 12):2] (0 4 7 12):4]]
kick: [0:2 0:2]*2
hat: [_:1/2 0:1/2 0 _ 0]*2
open: [0:1/2 _:7/2]*2
```

Verified: `22 notes, 5.0 seconds`, and renders to FLAC. Drums (one-shot regions) need
no envelope; other sampled sounds stop at note-off unless `gain` has a release.
Samples are fetched by `neomusic samples fetch [--only bass]` into `neomusic samples path` (searched by default when `NEOMUSIC_SAMPLES` is unset), or directly by `scripts/fetch-samples.py --samples DIR [--only bass] [--fetch]`
(about 5 GB for all; the download itself was not run here). Treat an existing
library as read-only.

## CLI

| Command | Output |
|---|---|
| `check S` | note count and seconds; run after every edit |
| `render S -o out.{wav,mp3,flac,ogg,opus,m4a}` | audio; all but WAV need FFmpeg; ogg also needs `libvorbis` in it (Homebrew's lacked it, so ogg failed here) |
| `render S -o l.wav --loop` | seamless loop of the exact score length (game music) |
| `play S` | plays aloud (*not run here*); never writes a file |
| `analyze S [--bars A-B \| --sections N] [--stems DIR]` | peaks, gain, LUFS, per-part levels, stems |
| `export midi S -o s.mid` | MIDI type 1, GM piano and channel 10 |
| `export sheet S [--marks]`, or `-o s.txt\|s.html` | numeric notation |
| `export sheet S -o s.html --flat` | numeric with flat bars (0.x `hybrid`) |
| `export staff S -o s.ly [--pdf] [--no-numbers] [--dynamics] [--legend gtr=guitar,lh=piano]` | LilyPond; `--pdf` needs `lilypond`; `--dynamics` adds p/mf/f from strength; `--legend` lists each chord an instrument plays (chords, guitar or piano diagrams, notes as steps) |

Audio options: `--rate 8000..192000`, `--bits 16|24`, `--mp3-quality 0-9`,
`--no-dither`, `--loop`. Options go anywhere after the command, as `--flag VALUE`
or `--flag=VALUE`. Outputs are overwritten silently. Exit 0 success, 1 failure,
2 usage error; `--help` (also `neomusic COMMAND --help`) and `--version` exit 0.
0.x's `midi`/`sheet`/`hybrid`/`staff` commands and `play -o` fail with the 1.0 spelling.

Renders are deterministic (seeded noise and dither), so you can compare files.

**LSP:** `node lsp/server/server.js --stdio`; VS Code extension in `lsp/` (extension not run)
([README](lsp/README.md)). Its test (`cd lsp && node test/test_lsp.js`) passes.

## Pitfalls and errors

- `0 - 2` transposes (one note); `0 -2` and `0-2` are **two** notes.
- Functions take exactly their arity in terms: `f 0 2` is `[f 0] 2`. Bracket multi-note arguments.
- **Two statements for one instrument overlay**, they do not continue. Use one
  statement or continuation lines. Parts of unequal length are not an error either;
  compare beats with `sheet`.
- Most errors carry no line number. Parse errors report `".neomusic line N"` and a
  column counted inside that statement.

| Message | Cause |
|---|---|
| `unknown instrument: x` / `unknown binding: foo` / `unknown sound:` | undeclared name; every voice needs an `instrument` |
| `duplicate binding` | same name bound twice in the score |
| `duplicate parameters or reserved binding name` | bound a grammar word (`rev`, `pitch`, `gate`, `level`, `speed`...) |
| `recursive definition` | bindings cannot recurse |
| `p and q both set the tempo over beats 0-4` | one tempo owner per beat; use `conductor:` |
| `a conductor track contains rests and tempo, not notes` | note in `conductor:` |
| `a repeat count must be a whole number` / `a duration factor must be positive` | bad number |
| `a note's strength must be within 0..1` / `a level cannot go below 0` | `vel 2`, negative level |
| `global tuning must precede instrument declarations` | move `tuning` up |
| `recording not found:` | `neomusic samples fetch`, or `NEOMUSIC_SAMPLES` (see above) |
| `missing voice.wav`, `the singer (SoulX-Singer) is not installed` | `neomusic singer fetch` (about 3 GB) installs the singer and the `voices/english-demo` voice |
| `view requires 12-EDO tuning` / `unpitched instruments need an explicit MIDI percussion mapping` | MIDI or staff limits: use `pitch KEY` |
| `sheet cannot write the rhythm at beat X` | staff writes the 32nd grid and tuplets filling a 1/4–4 beat span of a bar; MIDI and audio accept any rhythm |

## Design principles

- Composition stays in integer steps and exact rationals; units enter once, in `render`.
- Few primitives; everything conventional is a prelude definition.
- Strength (attack) and expression (while sounding) are independent; only `dynamics across` couples them.
- One shared clock with no overlapping owners. Views reject what they cannot
  represent and never approximate silently. Pitch identity is declared, not guessed.
- Background: [DESIGN](docs/2026-09-12-NEOMUSIC-DESIGN.md), [COMPOSITION](docs/2026-10-21-NEOMUSIC-COMPOSITION.md),
  [TEMPO-HOISTING](docs/2026-10-22-NEOMUSIC-TEMPO-HOISTING.md).
- An agent cannot hear: report `analyze` numbers, and leave musical acceptance to the owner.

## Release decisions

[RELEASE-1.0](docs/2026-12-01-RELEASE-1.0.md) is a **proposal**, not a commitment:
preserve the meaning of documented scores across 1.x while the renderer may
improve; verify one install route per release (Homebrew on Apple Silicon first);
judge arrangement against *Canopy Lights III*, synth blend against *Undertow*;
add features only for a concrete audible problem. The rehearsal checklist is
pending. Homebrew install (README) was not run here and depends on the deprecated `ghc@9.8`.

## Development

```sh
cabal test                                        # Hedgehog, goldens, audio: passes
python3 scripts/test_fetch_samples.py             # offline
python3 scripts/test_fetch_singer.py              # offline
for d in acoustic rock bass; do python3 examples/neomusic/$d/test_prepare.py; done
cabal build all --project-file=cabal.project.pieces
cabal run -v0 terra-bgm --project-file=cabal.project.pieces -- --check
cabal run -v0 screw-anime --project-file=cabal.project.pieces -- --check
```

All of the above passed. With samples set, all scores in `examples/neomusic` pass
`check`; CI checks the sample-free ones ([ci.yml](.github/workflows/ci.yml)).
Layout: `src/NeoMusic/` `Pitch, Recording, Audio, Signal, Score, Language, Midi,
Numeric, Sheet, Analysis, Prelude`; `app/neomusic` and `app/cli`; `test/golden`. A change
of meaning must update goldens deliberately and say so; a new language word also
goes in LANGUAGE and `lsp/`. Docs are dated and never renamed: add a page and an
index line.
