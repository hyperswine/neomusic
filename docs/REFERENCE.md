# NeoMusic 1.0 reference

Kind: **living reference**. Updated whenever the command line, the language or
the public Haskell API changes, unlike the dated pages beside it. Written
14 December 2026 for 1.0.0.0. Where this page and a dated page disagree, this
page describes the code, and the dated page records how it got there.

- [1. The idea](#1-the-idea)
- [2. Command line](#2-command-line)
- [3. The score language](#3-the-score-language)
- [4. Sounds, instruments and the mix](#4-sounds-instruments-and-the-mix)
- [5. Views: MIDI, numeric sheet, staff](#5-views-midi-numeric-sheet-staff)
- [6. The Haskell API](#6-the-haskell-api)
- [7. Files, directories and external tools](#7-files-directories-and-external-tools)
- [8. What 1.x keeps stable](#8-what-1x-keeps-stable)

## 1. The idea

A score is integers (steps from a reference pitch) and exact rational
durations, combined by ordinary functions. Bar lines, letter names and staffs
are *views* computed from that, not the meaning. Three consequences shape
everything below:

- **Tuning is separate from the notes.** `0 4 7` is a major triad in 12-EDO and
  something else in 19-EDO; the score doesn't change, the tuning does. Hence
  steps instead of letter names ([review](2026-09-22-NEOMUSIC-REVIEW.md)).
- **Time is exact.** Durations are rationals, so `[0 2 4]:1/3` is three true
  thirds and nothing drifts over a long piece. Seconds appear once, at render
  ([time maps](2026-10-12-NEOMUSIC-TIMEMAP.md)).
- **Conveniences are definitions, not grammar.** `staccato`, `swing`,
  `humanize` and friends live in a prelude written in the language itself, so
  you can read, replace or extend them
  ([prelude](2026-10-13-NEOMUSIC-PRELUDE.md)).

## 2. Command line

```
neomusic check FILE [--assets]
neomusic play FILE [AUDIO OPTIONS]
neomusic render FILE -o OUT [AUDIO OPTIONS]
neomusic export midi FILE -o OUT.mid
neomusic export sheet FILE [-o OUT.txt|OUT.html] [--marks] [--flat]
neomusic export staff FILE -o OUT.ly [--pdf] [--no-numbers] [--dynamics] [--legend NAME=KIND,...]
neomusic analyze FILE [--bars A-B | --sections N] [--stems DIR]
neomusic samples path | fetch [...] | clean [--yes]
neomusic singer path | fetch [...] | clean [--yes]
neomusic --help | -h        neomusic --version | -V        neomusic COMMAND --help
```

**Rules shared by every command.** Options may come before or after `FILE`;
a value is written `--flag VALUE` or `--flag=VALUE`; each option may be given
once; `-o` and `--output` are the same; `--` ends options (for a file named
like `-x.neomusic`). An unknown option is an error that names it and lists
what the command accepts. *Why:* one table-driven parser for all commands
means one set of rules to learn; 0.x matched argument lists by position, so
some flags only worked in one place.

**Exit status.** `0` success (including `--help` and `--version`); `1` the
command failed: the score is invalid, a file couldn't be read or written, or a
needed tool (ffmpeg, lilypond, a player, python3) is missing; `2` usage error:
unknown command or option, missing or malformed value. *Why:* a script can
tell "I called it wrong" from "the score is wrong". Errors go to standard
error; normal output (`check`'s summary, `export sheet` without `-o`,
`analyze`'s report, `samples path`, `singer path`) goes to standard output.

### check

`neomusic check FILE` parses the score, applies the prelude, builds every sound
and checks every setting exactly as rendering would, then prints
`N notes, S seconds`. It opens no recording and does not read
`NEOMUSIC_SAMPLES`. *Why:* a score error should never be hidden behind a
missing sample pack, and check must work on a fresh install
([asset-free check](2026-12-11-ASSET-FREE-SCORE-CHECK.md)).

Both modes check that sung parts use a single pitched note at a time and
that each note has a syllable or hold. A hold must continue the preceding
syllable without a gap.

`--assets` then reads each declared SFZ map, WAV header, room impulse and
voice reference score. It reports the first missing or invalid asset.
A voice's `voice.wav` must be as long as its `voice.neomusic` describes, to
within 20 ms; rendering checks this too. *Why:* the singer hears the recording
from its start while it reads the score. If one is longer, other words sound
under those notes and every line comes out garbled, with no error to say why.
Use it to verify a sample pack. A WAV data chunk must fit in the file and contain whole sample
frames. A final alignment byte may be absent. Neither mode decodes audio.

`--assets` also matches every note of a sampled instrument to a recording in
its map. A note with none is an error naming the instrument, the bar and the
keys the map has, one line for each instrument and key:

```text
rock/guitar-direct.sfz: nothing recorded for key 88 at velocity 99 (E6; first in lead, bar 45; the map's keys are 33 to 86)
```

`render`, `play` and `analyze` make the same check before they synthesize
anything. *Why:* this used to be found only when rendering reached the
instrument, which in a score with sung lines was after every line had been
sung ([#58](https://github.com/hyperswine/neomusic/issues/58)).

### play

`neomusic play FILE` renders to a temporary WAV and plays it with `afplay` on
macOS, or the first of `ffplay`, `aplay` on PATH elsewhere; it fails (exit 1)
naming them if none is found. It never writes a file. *Why:* in 0.x
`play -o` duplicated `render`; now each command does one thing.

### render

`neomusic render FILE -o OUT` writes audio. `OUT`'s extension picks the
format: `.wav` (written natively), `.flac`, `.mp3`, `.ogg`, `.opus`, `.m4a`
(encoded by ffmpeg, which must be on PATH; Opus is resampled to 48 kHz by
ffmpeg). An unsupported extension is a usage error before anything renders.
Use native WAV for byte-for-byte regression tests. With the same score,
assets and settings, native WAV files are byte-identical. PCM generation
is deterministic, including seeded TPDF dither for 16-bit output. FFmpeg containers such as Ogg can differ in bytes even when
the decoded audio matches. For encoded formats, record the encoder version
and settings and compare decoded audio with an appropriate tolerance.

| Audio option | Meaning | Why |
|---|---|---|
| `--rate HZ` | sample rate 8000..192000; default the score's (`master rate`), usually 44100 | deliver at a game engine's rate without editing the score |
| `--bits 16\|24` | export depth; default the score's (`master bits`), usually 16 | |
| `--mp3-quality 0-9` | LAME VBR quality for `.mp3`, 0 best; default 2 | |
| `--no-dither` | truncate 16-bit output instead of dithering (24-bit is never dithered) | bit-exact comparisons with other tools |
| `--loop` | a seamless loop exactly the score's length: what rings past the end is added to the start, and the edge levels are printed | game music loops without a click or a gap ([SMT suite](2026-11-27-SMT-SUITE.md)) |

`play` takes the same audio options.

### export midi | sheet | staff

All three load the document, including declared SFZ maps, WAV headers and
room impulses. They skip singer folders and need no singing backend.
Missing sample maps or room impulses can still block export after a successful
plain `check`. *Why one `export`
command:* they are views of the same score (§5), and grouping them keeps the
top level to the things you do every day.

- `export midi FILE -o OUT.mid`: SMF type 1 with the tempo map.
- `export sheet FILE`: the numeric sheet, printed as text when `-o` is absent,
  or written to `-o OUT.txt` / `-o OUT.html`. `--marks` adds gate, bend,
  vibrato and swell marks; `--flat` (HTML only) adds flat bars above pitched
  events, the prototype 0.x called `hybrid`.
- `export staff FILE -o OUT.ly`: LilyPond source for a piano-style staff with
  the step numbers under the notes. `--no-numbers` leaves them off;
  `--dynamics` (since 1.0.2.0) writes dynamic letters from attack strength;
  `--legend NAME=KIND,...` (since 1.0.2.0) adds a legend after the music for
  each named instrument: every chord it plays, once, in order of first use,
  with its name and its notes as Neo steps. A chord is three or more pitch
  classes, or a bare fifth, sounding together; a note counts while its gate
  holds it, so pedalled and legato arpeggios count. KIND is `chords` (names and
  steps), `guitar` (a fret diagram in standard tuning, low E on the left, each
  string's step under it; when the written voicing needs more than four
  fingers within four frets, the most compact shape with the same notes over
  the same bass, marked "another voicing" with the written steps) or `piano`
  (a keyboard with the chord's keys dotted and each labelled with its step).
  `rh+lh=piano` takes two instruments as one part; they must share step 0.
  `--pdf`
  also runs `lilypond` to typeset `OUT.pdf` (the `.ly` is written first, so a
  missing lilypond loses nothing).

### analyze

`neomusic analyze FILE` renders the score and reports, before and after the
master stage: the peak and when it happens, the master gain, overs, the notes
sounding at the peak (candidates, not blame), each part's level in the mix
measured on its own stem, and, with ffmpeg on PATH, EBU R128 integrated
loudness and true peak.

- `--bars A-B` selects the mix and part tables for bars A through B inclusive,
  counting from 1 using the score's meter. `--sections N` gives those tables
  for consecutive, non-overlapping groups of N bars. The last group can be shorter.
- Headline peaks, peak times, master gain, overs, mastered RMS and FFmpeg's
  EBU R128 summary always cover the full render. A peak can fall outside
  the selected bars.
- `--stems DIR` writes full-length, 24-bit premaster files as
  `DIR/<part>.wav`, even with a window selected. They sum to the premaster mix.

The report text is diagnostic and may gain lines in 1.x.
*Why:* mixing by ear needs numbers to confirm what you hear
([Undertow](2026-10-30-UNDERTOW.md) measured blend depths this way).

### samples

Scores that use recorded instruments need sample libraries that are not
installed with neomusic (about 5 GB in all). They live in one directory:

1. the first entry of `NEOMUSIC_SAMPLES`, if set;
2. else `$XDG_DATA_HOME/neomusic/samples`, if `XDG_DATA_HOME` is set;
3. else `~/.local/share/neomusic/samples`, on macOS as on Linux.

- `samples path` prints that directory.
- `samples fetch [--only LIB,...] [--archive-dir D] [--offline]` downloads,
  checksums and unpacks the libraries there (`LIB`: `vsco`, `rooms`,
  `acoustic`, `rock`, `bass`). Downloads are cached in `DIR/downloads` (or
  `D`), so a rerun resumes; `--offline` uses only archives already there.
  It runs the installed `scripts/fetch-samples.py`, so it needs `python3`; the
  acoustic and rock libraries also need ffmpeg, and rock needs `bsdtar` or
  `7z`.
- `samples clean [--yes]` removes that directory and its downloads, asking
  first unless `--yes`/`-y` (and refusing without `--yes` when not in a
  terminal). It removes only a directory `fetch` made, which it marks with a
  `.neomusic-samples` file, or an empty one.

Use a dedicated sample directory. Fetch can start in an empty folder or
resume in a marked one. It refuses a non-empty, unmarked folder before
writing the marker or starting a download.

**Existing 1.0 installations:** even a failed fetch in 1.0.0.0 could leave
a marker in a personal directory. The marker alone cannot prove ownership.
If you used such a directory as a fetch target, **do not run `samples clean`
on it**. Point `NEOMUSIC_SAMPLES` at a new, dedicated directory instead.

When `NEOMUSIC_SAMPLES` is unset, the default directory is also where
rendering looks for recordings, so fetched samples need no setup.

*Why this shape:* the libraries are far too big to install with the binary,
and leaving them wherever a user once put them meant `brew uninstall` left
5 GB behind with no way to find it. One known directory makes `clean`
possible; the marker means pointing `NEOMUSIC_SAMPLES` at your own folder can
never get it deleted. macOS uses the XDG path rather than
`~/Library/Application Support` so there is one path to document and script.
The fetchers stay in Python because they unpack tar.gz, zip and 7z archives,
decode FLAC through ffmpeg and rebuild a room impulse whose bytes are pinned
by SHA-256; porting that would add network and archive dependencies to every
install for a command most people run once.

### singer

Rendering a [sung voice](#sung-voices) needs a singer that is not installed
with neomusic: SoulX-Singer, a separate model (Apache 2.0), with its own
Python and PyTorch. It is about 3.1 GB to download on a Mac (3.2 to 3.3 GB on
Linux) and about 4 GB on disk. It lives in one directory:

1. `NEOMUSIC_SINGER_HOME`, if set;
2. else `$XDG_DATA_HOME/soulx-singer`, if `XDG_DATA_HOME` is set;
3. else `~/.local/share/soulx-singer`, on macOS as on Linux.

- `singer path` prints that directory.
- `singer fetch [--archive-dir D] [--offline]` installs the singer and the
  English demo voice there. It prints what it will download and stops first if
  the disk is too full. It checks every file against
  `scripts/singer.lock.json`, continues an interrupted download, and is safe
  to run again: it repairs what is missing or damaged and leaves the rest.
  After you move the directory, run it again: the Python in it is linked by
  full path, and is rebuilt from the downloads.
  Downloads are kept in `DIR/downloads` (or `D`); `--offline` uses only files
  already there. It runs the installed `scripts/fetch-singer.py` and needs only
  `python3` (3.9 or later).
- `singer clean [--yes]` removes that directory and its downloads, with the
  rules of `samples clean`. It removes only a directory `fetch` made, which it
  marks with a `.neomusic-singer` file, or an empty one. Voices of your own
  that you put in there go too.

It runs on Apple Silicon Macs (macOS 14 or later), and on Linux with glibc 2.28
or later, on x86_64 and arm64. On Linux it sings on the CPU.

`fetch` refuses a non-empty directory it did not make. A singer set up by hand
before 1.0.4.0 is one: it goes on working, or you can move it away and reuse its
weights with
`singer fetch --archive-dir MOVED/SoulX-Singer/pretrained_models/SoulX-Singer`.

*Why apart from `samples`:* a score with recorded instruments rarely needs a
singer, and the reverse ([singer setup](2026-12-23-SINGER-SETUP.md)).

### help and version

`--help`/`-h` prints the command summary; `neomusic COMMAND --help` (or
`neomusic help COMMAND`) prints one command's page; `--version`/`-V` prints
`neomusic 1.0.0.0`, taken from the cabal file at build time.

### Commands removed in 1.0

`midi`, `sheet`, `staff` and `hybrid` moved under `export`, and `play -o` is
refused; each fails with exit 2 and prints the 1.0 spelling. See
[CHANGELOG](../CHANGELOG.md).

## 3. The score language

A `.neomusic` file is a sequence of statements, one per line; a line starting
with whitespace continues the statement above; `--` starts a comment.
Headers, bindings and part lines may be interleaved, except that a global
`tuning` must come before instruments. The full worked guide is
[NEOMUSIC-LANGUAGE](2026-09-22-NEOMUSIC-LANGUAGE.md); this section lists every
construct with the reason it exists.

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

### Headers

| Header | Default | Meaning and why |
|---|---|---|
| `tempo BPM` | 120 | beats per minute of the written beat. Tempo *changes* are music (`speed`), not headers, so they can sit next to what they shape. |
| `tuning N at PITCH` | `12 at C4` | N-EDO with step 0 at a named pitch (`C4`, `F#3`, `Bb2`, MIDI 0–127). Any positive N: microtonal music is the same notation. |
| `tuning HZ hz RATIO` | | a raw tuning: step 0 at `HZ`, each step multiplies by `RATIO` (plain decimals). |
| `meter N` | 4 | beats per bar, **for the views only** (sheet bars, `analyze --bars`). Meaning never depends on bar lines. |
| `key K` | `C` | spelling hint for the staff view only. |
| `instrument NAME = SOUND [attrs]` | | declares a part; required for every part that has notes (§4). |
| `sound NAME ...` | | defines a sound (§4). |
| `reverb ...`, `master ...` | none / defaults | the mix (§4), once each. |

Header values (`tempo`, `reverb`, `master`, instrument `gain`/`pan`/`send`)
are exact number expressions without names: `tempo 180/2`, `gain 1/2`. An
error in a header names its line.

### Notes, rests and combination

| Construct | Example | Meaning and why |
|---|---|---|
| step | `0`, `7`, `-2` | a note that many steps from step 0. A minus followed directly by digits is a negative note. |
| chord | `(0 4 7)` | notes sounding together, as one event. |
| rest | `_` | silence for its duration. |
| duration | `7:2`, `[0 2 4]:1/2` | multiply durations by a positive rational; a bare event is one beat. Exact, never rounded. |
| sequence | `0 2 4` | juxtaposition plays one after another. |
| overlay | `a & b` | plays together; the parallel branch of a part. |
| group | `[ ... ]` | brackets group; they also make function-argument scope explicit. |
| transpose | `[x] + 5`, `[x] - 2` | add steps (a minus followed by a space subtracts). |
| repeat | `[x]*4` | repeat a whole number of times (0 allowed). |
| `per d f` | `per 4 pedal [x]` | Apply a duration-preserving transform every `d` written beats, including a short final group. Notes, spoken cues, continuing lyric holds and nonconstant tempo curves cannot cross a cut. A score function may take numeric arguments before its final music argument. A local `per` name takes precedence. |
| `fill d` | `fill 4 [0:3/2]` | Append silence up to exactly `d` beats. An overlong phrase is an error. A binding or parameter named `fill` takes precedence. |
| `stretch d` | `stretch 2 [x]` | scale durations (and lags) by `d`; articulation is kept because gates are ratios. |
| `rev` | `rev [x]` | reverse order, durations and strengths, and play each note's own curves backwards; `rev [rev [x]]` is `x`. |
| `inv` | `inv [x]` | mirror pitches (including cents) around 0. |
| words | `"O-ver the hills, ooh_" [x]` | words for a group's notes. They split at spaces and hyphens, each syllable takes the next note, and `_` holds it for one more. Rests take none, and the counts must match. The views print the words; a `sung` sound sings them (§4). |

Precedence: `:` binds tightest; `+ - *` suffixes are read left to right; then
sequence; then `&`. After a suffix a number is a single atom (`x:(1/k)` for an
expression).

### Bindings, functions and numbers

- `name = music` binds; bindings may refer forward. `f a b = ...` defines a
  function with fixed positional arity; a call consumes that many terms
  (`f [0 2]`, `[f 0]*2`). All definitions are parsed and duplicate names
  fail even if unused. Unknown calls and recursion fail when the binding is
  evaluated. For example, `unused = unused` can pass until a part uses it.
  Missing arguments are errors. *Why fixed arity:* calls stay readable without
  parentheses everywhere, and mistakes fail instead of guessing.
- `#k` in a signature marks a **number parameter**: `hold #k x = speed 1/k [x]`;
  a number parameter takes a number expression at the call (`echo 2 1/2 [0 4]`)
  and a music parameter takes a term. Mixing them up is an error. A number in a
  music position is a note at that step (`triad #r = r & [r + 4] & [r + 7]`).
- Numbers are exact: `3`, `-1/2`, `0.25` (= 1/4), `1.0e-2`, with `+ - * /` and
  parentheses wherever a keyword takes a number. Repeats, transpositions and
  notes need whole numbers; a fraction there is an error, never rounded.
- Reserved words can't be bound: `tempo tuning meter key instrument sound reverb
  master stretch rev inv gate pedal speed cycle pitch level strength dynamics
  across glide sine square noise start lag` (and `cents` as a parameter name).

### Signals: how a note varies while it sounds

A **signal** is a number, breakpoints `{u:v ...}` over the note's sounding time
(`u` from 0 to 1, linear between), `a -> b` (= `{0:a 1:b}`), a wave `sine r` or
`square r` (unit amplitude, `r` cycles per written beat), `cents c`, `noise
seed rate`, `start s`, and `+ - * /` of these (dividing only by a constant).

| Construct | Meaning and why |
|---|---|
| `pitch s [x]` | *adds* `s` (in steps) to every note's pitch. Pitches add, so nesting composes. |
| `level s [x]` | *multiplies* every note's **expression** (loudness while it sounds). Levels multiply. A level that could go below 0 is an error. |
| `strength k [x]` | multiplies **attack strength** (0..1, MIDI velocity, chooses sample layers) by a constant. |
| `... across s [x]` | `pitch across`, `level across`, `strength across`, `lag across`: one signal spans the whole group; each note gets its part of `s` (strength and lag sample it at each onset). |
| `dynamics across s [x]` | a written crescendo: each note's strength is `s` at its onset and its expression follows the rest of the curve, so attacks and sustain both follow `s`. |
| `cents c` | a fine offset in cents, independent of the tuning's step size. |
| `noise seed rate` | a repeatable random signal in -1..1, `rate` knots a beat; the same on every render. |
| `start s` | the value of `s` at the note's start, held through the note. |
| `lag b [x]` | sound each note `b` beats late (early if negative); views ignore it. |

*Why strength and expression are separate:* how hard a note is struck (which
recording, how bright) and how its loudness moves afterwards are different
gestures on real instruments, and MIDI keeps them apart as velocity and CC 11
([composition contracts](2026-10-21-NEOMUSIC-COMPOSITION.md)). *Why written
time:* signals run in written beats, so under a ritardando a swell slows with
the music, and a phrase curve reads the same however the phrase is divided
into notes ([signals](2026-10-13-NEOMUSIC-SIGNALS.md),
[phrase](2026-10-14-NEOMUSIC-PHRASE.md)). Sound envelopes (`adsr`, `lfo`) stay
in seconds because they model the instrument, not the music.

### Articulation and gliding

| Construct | Meaning and why |
|---|---|
| `gate r [x]` | notes sound for ratio `r` of the time they occupy (`1/2` staccato, `3/2` rings on); onsets and length never change. A ratio, so it survives `stretch`. |
| `pedal [x]` | every note in the group holds until the group ends, as a sustain pedal. |
| `glide f [x]` | each single note slides into the next note of the same instrument over the last fraction `f` of its sound. Chords, rests, the last note and ambiguous successors don't glide. |

### Tempo: one shared clock

| Construct | Meaning |
|---|---|
| `speed r [x]` | perform at `r` times the written tempo (`3/4` is slower). |
| `speed a -> b [x]` | change smoothly from `a` to `b` across the group (rit./accel.). |
| `speed cycle {len:shape ...} [x]` | lay segments (written beats; a constant, `(a -> b)` or a nested cycle) end to end, repeated: swing and other grooves. |
| `conductor: ...` | a part with only rests and tempo, for tempo that belongs to no one part. No instrument, lane or MIDI channel. |

A tempo change acts on everything sounding during its beats, **in every
part**: tempo written in a part is hoisted into one shared clock without
moving. The single rule is that no two parts (or two parallel branches) may
set the tempo over the same written beats, since their factors would multiply
by accident; the error names both and the beats. Nesting inside one part
multiplies on purpose. *Why:* parts must never drift apart, and tempo should
be written next to the music it shapes
([tempo hoisting](2026-10-22-NEOMUSIC-TEMPO-HOISTING.md),
[cycles](2026-10-14-NEOMUSIC-CYCLE.md)). The written notes never change; only
the performance does.

### The prelude

Read before every score (`src/NeoMusic/prelude.neomusic`). A score's own
definition of a name replaces the prelude's for that score, and prelude
definitions always use the prelude's own names.

| Name | Definition | Use |
|---|---|---|
| `vel #v x` | `strength v [x]` | attack strength 0..1 (multiplies) |
| `swell #s x` | `level s [x]` | a loudness shape, e.g. `swell 1/4 -> 1` |
| `cresc #a #b x`, `dim #a #b x` | `dynamics across a -> b [x]` | written crescendo / diminuendo (one definition; direction is in `a`, `b`) |
| `bend #s x` | `pitch s [x]` | `bend 0 -> 1`, `bend {0:0 1/4:1 1:0}` |
| `vibrato #d x` | `pitch (d * sine 3) [x]` | depth `d` steps, 3 cycles a beat |
| `cents #c x` | `pitch (cents c) [x]` | fine detune in any tuning |
| `hold #k x` | `speed 1/k [x]` | fermata: held `k` times as long |
| `rit #r x`, `accel #r x` | `speed 1 -> r [x]` | slow down / speed up to `r` |
| `swing #s x` | two-segment `speed cycle` | long-short eighths, first takes share `s` (`2/3` = triplet swing) |
| `swingPer #p #s x` | the same over `p` beats | |
| `staccato x`, `legato x` | `gate 1/2`, `gate 3/2` | |
| `up #n x`, `octave x` | `[x + n]`, `up 12` | |
| `vary #seed #a x` | `strength across` noise | each attack up to `a` softer |
| `loose #seed #b x` | `lag across` noise | each note up to `b` beats late |
| `drift #seed #c x` | `pitch across (cents ...)` | intonation wandering within `c` cents |
| `humanize #seed x` | `loose seed 1/48 [vary seed 0.15 [x]]` | both, gently; give each part its own seed |
| `twice x`, `echo #n #v x` | `[x]*2`, `[x vel v [x]]*n` | |

*Why a prelude:* every convenience here is expressible in the core, so it
belongs in a readable file you can override, not in the grammar
([prelude](2026-10-13-NEOMUSIC-PRELUDE.md),
[humanize](2026-10-14-NEOMUSIC-HUMANIZE.md)).

## 4. Sounds, instruments and the mix

### Instruments

`instrument NAME = SOUND [attribute value]...`

| Attribute | Values | Meaning and why |
|---|---|---|
| `staff` | `treble` / `bass` | which staff in the LilyPond view |
| `gain` | ≥ 0 | level |
| `pan` | -1..1 | stereo position |
| `send` | 0..1 | reverb send |
| `pitch` | `pitched` (default), `unpitched`, or a MIDI key / note name | **pitch identity, declared, never guessed from the sound.** `pitch 36` maps every hit to GM percussion key 36 on channel 10. MIDI and the staff refuse an unmapped `unpitched` instrument; audio ignores it. |
| `choke NAME` | an instrument | a note of this instrument ends that instrument's ringing notes (closed hi-hat ends open) |
| `mono strings` | | a note ends ringing notes of this instrument on the same SFZ `group` (one string, one note) |

Notes share a bus (§ below) when their instruments have the same sound, gain,
pan and send.

### Built-in sounds

`basic`, `piano`, `sine`, `saw`, `square`, `pluck`, `supersaw`, `reeseBass`,
`subBass`, `kick`, `snare`, `hat`, `noiseSweep`.
`examples/neomusic/presets.neomusic` writes each one as a `sound` definition
that equals it exactly (a test checks), so that file is what they mean.
`piano` is a simple synthesized sound, not a sampled piano.

### Defining sounds: the classic form

`sound NAME [from BASE]` then parts that replace the base's (without `from`,
the base is `basic`): `osc WAVE [up n] [gain g] [unison u] [detune c]` (waves
`sine saw square triangle noise`; any `osc` replaces all of the base's),
`amp`, `pitch` (semitones) and `cutoff` (octaves above C4) as modulation
expressions, and `resonance`, `highpass` (Hz), `width`.

**Modulation expressions** are in physical units, seconds and Hz: numbers,
`velocity`, `key` (octaves above C4), `adsr a d s r`, `linear a b secs`,
`approach a b secs`, `then secs x y`, `release secs x`, `lfo WAVE hz`,
`hz f`, `filter base keytrack env amount velocity`, and `+ - * /` (dividing by
a constant). Velocity applies only where `amp` says so.

### Defining sounds: voices

`sound NAME = VOICE` builds a sound from sources and shapers, each shaper
acting on the voice after it ([voices](2026-10-14-NEOMUSIC-VOICE.md)):

| Word | Meaning |
|---|---|
| `tone WAVE` | sine, saw, square or triangle at the note's pitch |
| `noise` | white noise, the same for the same note |
| `plucked decay brightness` | a plucked string; falls 60 dB in `decay` seconds |
| `sung "folder"` | synthesize each quoted phrase using the folder’s `voice.wav` and `voice.neomusic` |
| `sampled "file.sfz"` | recordings chosen by pitch, velocity and take |
| `releases "file.sfz"` | the recordings that answer a note's end (`trigger=release`), from note-off |
| `gain MOD v` | `v` times a modulation |
| `bend MOD v` | `v` that many semitones higher |
| `lowpass MOD r v`, `highpass MOD v` | filters; cutoff in octaves above C4, resonance 0..1 |
| `bandpass MOD w v` | a resonance `w` octaves wide: a body or formant |
| `drive MOD v` | tanh waveshaper (0 leaves `v` unchanged) |
| `bus v` | every note of the instrument playing `v`, summed; shapers outside act on the sum (an amplifier, not per-note distortion) |
| `unison n cents width v` | `n` detuned copies spread across the stereo width |
| `pan MOD v` | stereo position |
| `a + b` | mixed |
| a sound's name | that sound |

A voice stops at note-off (faded over 2 ms) unless a releasing `gain`
envelope or a plucked string's decay keeps it sounding, so give sustained
voices an envelope with the release you want. Outside a `bus`, shapers take
constants and every source must be inside a bus. *Why voices as a graph:*
the classic oscillator-filter patch can't express a plucked string with a
body resonance or an amplifier that distorts a chord as a whole; a small
algebra of sources and shapers can ([drums, drive, orchestra](2026-11-06-NEOMUSIC-DRUMS-DRIVE-ORCHESTRA.md)).

### Recordings

`sampled "file.sfz"` resamples each recording to the pitch reaching it, so
bends, glides and vibrato retune it. A region with `loop_mode=one_shot` plays
to its end; `pitch_keytrack=0` plays as recorded on every key (together, a
drum). A note outside every region is an error.

- **SFZ opcodes:** `<control>`, `<group>`, `<region>`; `sample`,
  `default_path`, `pitch_keycenter`, `pitch_keytrack` (0 or 100), `key`,
  `lokey`, `hikey`, `lovel`, `hivel`, `tune`, `volume`, `loop_mode`,
  `loop_start`, `loop_end`, `seq_length`, `seq_position`, `group`,
  `trigger` (`attack`, `release`, `release_key`), `rt_decay`. Anything else is
  an error naming it, so a map never half-works silently.
- **WAV:** 16-, 24- and 32-bit PCM or 32/64-bit float, any rate. Audio is read
  when a note first plays it.
- **Finding files:** an SFZ map or room is found next to the score, then under
  each sample directory (`NEOMUSIC_SAMPLES`, else the default, §2 samples);
  its samples next to the map, then the same way.

### The mix

`reverb [hall|none] [room x] [damping x] [width x] [wet x] [predelay x]` sets
an algorithmic reverb (none unless `hall` is named).
`reverb space "impulse.wav" [wet x] [predelay x]` convolves the reverb bus with
a recorded room (mono or stereo impulse, normalised to unit energy).
`master [drive x] [peak x] [tail secs] [rate hz] [bits 16|24] [normalize on|off]`
sets the master stage. Both are headers, once each.

### Sung voices

In [Harbour Lights](../examples/neomusic/harbour-lights.neomusic),
`"ooh_ ahh__ mmm"` assigns six notes to three syllables. An underscore
extends the previous syllable by one note. Rests take no syllables.
Lag and gate determine the sung intervals. Strength and level apply
to the synthesized audio and leave silence in the gaps.

The singer gets at least 0.24 s of rest before a line's first word. If the score
writes less, NeoMusic adds the difference, and the notes keep their times.
*Why:* with no rest, the singer starts at full voice and swallows the first
consonant. The voice fades in over the last 0.1 s before the first note, or since
the line before ended if that is less, so a consonant can come just ahead of the
beat. An envelope on the voice starts with that fade, and so does the line's own
fade-in if it takes less than 50 ms.

A plain phrase uses score control: the singer gets the notes and finds its own
way between them. A glide, bend or vibrato selects melody control: NeoMusic
samples the written pitch at 50 Hz, and the singer follows that curve. The curve
is shaped a little first. A jump between notes is eased over about 0.1 s, the
first note after a rest starts up to 30 cents low, and a steady note of 0.56 s or
more gains a light vibrato (up to 20 cents) unless the score already moves its
pitch. *Why:* written notes are flat and change at once, which no voice does.
Melody control also needs the reference voice's own pitch. It is measured from
`voice.wav` with `pyworld`, which SoulX-Singer installs, or taken from
`voice.neomusic` without it.

To hear it, install the singer,
[SoulX-Singer](https://github.com/Soul-AILab/SoulX-Singer), once with
`neomusic singer fetch` ([§2](#singer)). Checking a sung score and exporting its
views need no singer.

A voice folder is looked for next to the score, then in each sample directory,
then in the singer's directory, where `fetch` puts `voices/english-demo`. A
folder with both `voice.wav` and `voice.neomusic` is used before one that lacks
either, so `sung "voices/english-demo"` works from any score.

The singer uses the Apple GPU where it can, and the CPU otherwise;
`NEOMUSIC_SINGER_DEVICE` chooses another device. On an M4 Mac mini's GPU,
singing takes about twice as long as the line lasts, and on a CPU several times as
long, so every sung line is cached. A later render sings a line again only if its
words, notes or timing, the reference voice, the model or the version of the
singer's software changed. The device is not part of that: with the same install,
both devices sing the same take.

## 5. Views: MIDI, numeric sheet, staff

Views read the exact beat timeline; none reconstructs it from rounded seconds.
The CLI loads declared sample maps and room impulses before constructing
any view (§2). Singer folders are only read for audio and `check --assets`.
Each view has its own restrictions.

- **MIDI** (`export midi`): SMF type 1, a conductor track with the shared
  clock as tempo changes (ramps stepped where notes sound, at least every 1/4
  beat, so notes land within a microsecond of the audio), pitched tracks on GM
  piano, strength as velocity, gated note lengths, expression as CC 11 and
  pitch curves as bends on channels shared only by notes with identical
  curves. Requires 12-EDO with a 12-TET-aligned reference and notes in
  0–127; `pitch KEY` instruments go to channel 10; `unpitched` without a key
  is refused. Synth patches, gain, pan and reverb are not exported.
- **Numeric sheet** (`export sheet`): the default reading view. Steps stay
  numbers, chords in parentheses, `_` rests, `:d` durations, aligned lanes per
  part (a column is a moment, not a bar), a legend saying what step 0 is, and a
  tempo lane when the tempo changes. `--marks` adds reading aids; `--flat` is
  the flat-bars HTML prototype. It is a reading view, not a lossless
  serialization: the source is the full notation.
- **Staff** (`export staff`): LilyPond piano staff with key hint, meter,
  tempo marks on a spacer line, ties across bars, gates as articulation,
  with `--dynamics` dynamic letters from attack strength (each bar's
  strongest attack on the staff, written where it changes; parts that never
  set strength unmarked),
  bends as glissandi or marks, and by default the step number under every
  note. Pitched parts require 12-EDO with a 12-TET-aligned reference,
  even if the numeric sheet succeeds in another tuning. Pitches must fit
  A0–C8; rhythms down to 1/8 beat, and tuplets (3:2, 5:4, 7:4 ...)
  that fill a 1/4, 1/2, 1, 2 or 4 beat span inside a bar; other rhythms
  fail explicitly, naming the beat.

## 6. The Haskell API

The library `neomusic` exposes eleven modules; they are the 1.x compatibility
surface (§8). Modules depend only on those above them in this list.

| Module | What it is for | Main exports |
|---|---|---|
| `NeoMusic.Pitch` | steps and tunings | `Step`, `Tuning`, `equalTemperament`, `freq` |
| `NeoMusic.Recording` | WAV reading and SFZ maps | `Recording`, `Region`, `SampleSet`, `readRecording`, `readSampleSet`, `parseSfz`, `findFile`, `chooseRegions`, `chooseReleases`, `recordedPitch`, `recordingSeconds`, `missingRecording` |
| `NeoMusic.Audio` | the synthesis engine in Hz and seconds | `Voice` (sources, shapers, `Classic` patches), `Wave` (a synth oscillator's waveform), `Osc`, `Patch`, `Mod` and envelopes (`adsr`, `cutoffHz`, `filterCutoff`...), presets (`pianoPatch`, `pluck`, `supersaw`...), `Note`, `Timeline`, `Contour`, `Mix`, `Reverb`, `Room`, `renderTimelineMix`, `renderTimelinePremaster`, `partStems`, `writeTimelineMix*`, `Loop`, `loopTimeline`, `pcmWav*`, `Dither`, `exportAs*`, `exportStream*`, `encoderArgs`, `audioExtensions` |
| `NeoMusic.Signal` | how a note varies while it sounds | `Signal` (`Const`, `Points`, `Osc`, `:+:`, `:*:`, `Cents`, `Noise`, `Start`), `SignalWave` (`Sine`, `Square`), `plus`, `times`, `valueAt`, `signalBounds`, `Motion`... |
| `NeoMusic.Score` | the unitless score and its performance | `Event`, `Phrase`, `Score` (`Line`, `Silence`, `:>>:`, `:\|\|:`, `Tempo`), `Shape`, `Instrument`, `Performance`, `PitchIdentity`, `Choke`, phrase builders (`n`, `chord`, `rest`, `hit`, `hush`), transforms (`transpose`, `invert`, `retro`, `stretch`, `withGate`, `pedal`, `glide`...), the clock (`timeMap`, `performed`, `tempoNodes`...), `ensemble`, `arrange`, `flatten`, `validate`, `render`, `writeAudio*`; re-exports `NeoMusic.Signal` |
| `NeoMusic.Language` | the `.neomusic` text format | `Document`, `SheetView`, `Staff`, `Assets`, `parseDocument`, `checkDocument`, `loadDocument`, `checkAssets`, `documentAssets`, `parseSounds`, `prettyScore`, `pitchNumber` |
| `NeoMusic.Voice` | sung lines (1.0.3.0) | `synthesizeTimeline` (`render`, with the `sung` parts sung by the external singer), `hasSungPerformance`, `VoiceRunnerConfig`, `defaultVoiceRunnerConfig`, `scorePhrases`, `VoiceRequest` and `VoiceResponse` |
| `NeoMusic.Midi` | MIDI view | `midi`, `midiPitch`, `tempoChanges` |
| `NeoMusic.Numeric` | numeric sheet view | `NumericView` (`showMarks`, `flatBars`), `plain`, `numeric`, `numericPage`, `numericHtml`, `numericLanes`, `Legend`, `legend` |
| `NeoMusic.Sheet` | LilyPond staff view | `engrave`, `engraveWith`, `StaffOptions` and `Legend` (1.0.2.0), `sheetEvents` |
| `NeoMusic.Analysis` | measurements of a render | `analyze` (whole render), `analyzeWindows` (a list of sample windows), `stemLevels` and `assemble` (the same, split so stems can be measured on separate threads), `Analysis`, `PartLevel`, `Window`, `Peak`, `stereoPeak`, `decibels`, `integrated`, `report` |

### Checking and writing a score

1. `checkDocument :: String -> Either String (Int, Double)` gives the note
   count and seconds without recordings. `parseDocument` instead constructs
   a document with an empty asset set and can fail on recorded instruments.
2. `loadDocument :: [FilePath] -> FilePath -> IO (Either String Document)`
   reads the score and declared asset headers. It can return a validation
   error as `Left`. Opening the score can also raise an I/O exception.
   `parseDocumentWith` and `parseSoundsWith` use assets you supply in memory.
3. `render :: Performance -> Score -> Either String Timeline` validates and
   converts the score. For a loaded document, pass its `performance` and
   `score`. For a score built in Haskell, handle the same boundary as below.
   With a `sung` part, use `synthesizeTimeline` from `NeoMusic.Voice` instead;
   the writers refuse a timeline that still has to be sung.

```haskell
import qualified NeoMusic.Audio as A
import qualified NeoMusic.Score as S
import qualified Data.Map.Strict as M
import System.Exit (die)

main :: IO ()
main = do
  let motif = S.hit [0,4,7] 1 0.8 <> S.hush (1/2) <> S.hit [7] (1/2) 0.6
      music = S.Line "keys" motif <> S.Line "keys" (S.retro motif)
      perf = S.defaultPerformance { S.bpm = 100, S.instruments = M.singleton "keys" S.defaultInstrument }
  case S.render perf music of
    Left problem -> die problem
    Right timeline -> A.writeTimelineMix "music.wav" (S.mix perf) timeline
```

A successful `render` still leaves I/O to the writer. Recorded samples can
be read lazily after header validation. Handle I/O exceptions around writing
for read, encoding and output errors. The convenience writers `writeAudio`,
`writeAudioEncoded` and `writeAudioLoop` also turn a render `Left` into an
`IOError`.

**Design notes.**

- *Score and Audio are separate layers.* `Score` is unitless (steps, beats,
  signals); `Audio` is physical (Hz, seconds). `render` is the only place beats
  meet seconds, which is what keeps the views exact. `Score` and `Audio` share
  some field names (`gain`, `pan`, `send`: an instrument's and a note's), so
  import one qualified.
- *One name, one meaning.* `Wave` is a synth oscillator's waveform
  (`NeoMusic.Audio`); a signal oscillator's shape is `SignalWave`. Recordings
  come only from `NeoMusic.Recording`.
- *The `fooWith` convention.* `foo = fooWith <default>`, with the extra
  argument made explicit: `parseDocumentWith`, `parseSoundsWith`,
  `validVoiceWith`/`validMixWith`/`validateWith` (whether recordings must be
  loaded, which is how `check` validates without opening files),
  `writeTimelineMixWith`/`writeAudioWith` (dither), `exportAsWith`/
  `exportStreamWith` (MP3 quality). Use the short form unless you need the
  argument.
- *Not API:* the command-line parser and the samples commands live in a
  private sublibrary (`app/cli`), and the prelude's text is internal to
  `NeoMusic.Language`.

## 7. Files, directories and external tools

| What | Where | Read/written by | Left after `brew uninstall`? |
|---|---|---|---|
| your scores and outputs | wherever you put them; outputs at `-o` | every command | yes (yours) |
| sample libraries (about 5 GB) and their `downloads/` cache | `neomusic samples path` (default `~/.local/share/neomusic/samples`) | `samples fetch` writes; rendering and `check --assets` read | **yes**: remove with `neomusic samples clean` before uninstalling, or delete the directory |
| the singer (about 4 GB) and its `downloads/` | `neomusic singer path` (default `~/.local/share/soulx-singer`) | `singer fetch` writes; rendering a sung voice reads | **yes**: remove with `neomusic singer clean` before uninstalling, or delete the directory |
| sung lines, one WAV each | `~/.cache/neomusic/voice-cache` | rendering a sung voice | yes: safe to delete, they are sung again |
| extra sample directories | each entry of `NEOMUSIC_SAMPLES` | rendering reads; `fetch`/`clean` use the first entry | yes (yours; `clean` only removes one `fetch` made) |
| temporary files | the system temp directory (`$TMPDIR`), `neomusic*` names | `play` (the WAV it plays) and `analyze` (float audio for ffmpeg); `render` pipes audio straight to ffmpeg | no: removed when the command ends |
| stems | `analyze --stems DIR` | `analyze` | yes (yours) |
| examples and helper scripts | `$(brew --prefix)/share/neomusic` | `samples fetch` runs `scripts/fetch-samples.py`, `singer fetch` runs `scripts/fetch-singer.py`, and rendering a sung voice runs `scripts/voice-runner.py` | no (part of the formula) |

neomusic has **no config file**, and no cache besides the sample directory, the
singer's directory and the sung lines. A `cabal install` from Hackage leaves the
helper scripts out, so `samples fetch`, `singer fetch` and sung audio need
Homebrew, a release archive or a checkout.

The scripts are looked for in this order: `share/neomusic/scripts` beside the
binary's `bin` (Homebrew), `scripts` beside the binary (a release archive),
`scripts` in the checkout the binary was built in, then `scripts` in the
working directory when that is a checkout. A binary from `cabal build`
therefore works from any folder. When a script is not found, the error lists
the places that were tried.

| Environment variable | Meaning |
|---|---|
| `NEOMUSIC_SAMPLES` | `:`-separated sample directories, replacing the default; `fetch` and `clean` use the first entry |
| `NEOMUSIC_SINGER_HOME` | the singer's directory, replacing the default |
| `NEOMUSIC_SINGER_DEVICE` | `auto` (the default: the Apple GPU if it can run the whole model, else the CPU), `cpu`, `mps` or `cuda` |
| `NEOMUSIC_VOICE_CACHE` | where sung lines are kept |
| `XDG_DATA_HOME` | moves the default sample directory to `$XDG_DATA_HOME/neomusic/samples`, and the singer's to `$XDG_DATA_HOME/soulx-singer` |
| `XDG_CACHE_HOME` | moves the sung lines to `$XDG_CACHE_HOME/neomusic/voice-cache` |
| `TMPDIR` | where temporary files go (via the system temp directory) |

| External tool | Needed for | If missing |
|---|---|---|
| `ffmpeg` (a formula dependency) | `.flac .mp3 .ogg .opus .m4a` output; LUFS in `analyze`; decoding during `samples fetch` (acoustic, rock) | render fails with exit 1; analyze skips LUFS and says so |
| `lilypond` | `export staff --pdf` | the `.ly` is written, then exit 1 naming it (`brew install lilypond`) |
| `afplay` (macOS) / `ffplay` or `aplay` | `play` | exit 1 naming them; use `render` |
| `python3` | `samples fetch` and `singer fetch` (singing uses the singer's own Python) | exit 1 naming it |
| the singer ([§2](#singer)) | sung audio | exit 1 naming `singer fetch` |
| `bsdtar` or `7z` | `samples fetch --only rock` (the guitar's .7z) | that library fails |

The sample libraries keep their own licences (VSCO 2 CE and the drums,
guitars and bass are CC0; the OpenAIR hall impulse is CC BY 4.0; Salamander
piano is CC BY 3.0); see `examples/neomusic/samples.lock.json` and the
example READMEs.

## 8. What 1.x keeps stable

The freeze is defined in [the 1.0 release criteria](2026-12-14-V1-RELEASE-CRITERIA.md).
In short: a score that checks under 1.0 checks under every 1.x with the same
notes, timing, strengths and instrument choices; the renderer may improve how
it sounds, and release notes say so. The commands, options and exit codes in
§2 and the exports of the modules in §6 are only added to in 1.x. Breaking
changes wait for 2.0. Every change after 1.0 starts as a GitHub issue (see
[CONTRIBUTING](../CONTRIBUTING.md)).

### Named sections and form

A left-margin `section name` introduces indented part lines. Deeper indentation continues a part line. List section names in performance order on one `form:` line. Names may repeat. Every explicitly written part must last the whole section, including `conductor`. An omitted part rests for its duration. Use `fill` when a short part should finish in silence. Put all part lines inside sections in this mode.

An optional top-level `wrap right: humanize 8 [sectionMusic]` receives the entire assembled right-hand part, including rests, in `sectionMusic`. Its output must preserve the total beat length. A transform inside a section starts again on each occurrence. Section-local conductor changes follow that occurrence when the form is reordered.

Sheet exports label each occurrence at its starting beat. Staff engraving places rehearsal marks on a parallel spacer line. Use `analyze FILE --sections form` for a separate measurement window for each occurrence.

### Dictionary lyric groups

`syllabify "window_" [music]` opts one lyric group into English dictionary counts.
Each unhyphenated word takes one note per vowel nucleus in the first CMUdict 0.7a
pronunciation. The word and the exact phoneme group for each note travel with the
score. Manual hyphens override the lookup; a leading equals sign (for example
`=fire`) puts the whole word on one note. Underscores extend the preceding note’s
syllable. Fillers keep one note. An unknown word takes one note and both
`neomusic check` modes warn about the fallback. Ordinary quoted lyrics keep their
original interpretation. The embedded dictionary and its distribution notice
are in `assets/dictionary/`.

### Spoken cues

Write `speak 4 "The lamp is ready."` on an instrument line to reserve four
written beats for speech. The phrase uses the instrument’s gain, pan and send.
Its recording plays at natural speed and may finish early. An overrun reports
both durations. The start and end use the score’s complete tempo map.
Score checks and sheet, staff and MIDI exports can run without a speech engine.
A user definition named `speak` still wins.

Audio rendering uses macOS `say` or Linux `espeak-ng` on PATH. Optionally set
`NEOMUSIC_SPEECH_BACKEND` and `NEOMUSIC_SPEAKER` to select the engine and
installed voice. Speech files are cached by text, backend identity and speaker.
Moving a cue or changing tempo reuses its natural recording and checks its fit
again. See `examples/neomusic/spoken-cue.neomusic`.
