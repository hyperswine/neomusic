# NeoMusic

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/brand/n9-lockup-dark.svg">
  <img src="assets/brand/n9-lockup-light.svg" width="300" alt="NeoMusic Motif Matrix wordmark">
</picture>

Algebraic music notation in Haskell. A `.neomusic` score is a small set of
uninterpreted primitives (pitch, duration, gate, signals over a note) plus
ordinary functions over them; bar lines, letter names and numeric notation
are views, not semantics. Scores render to WAV, MP3 or FLAC audio, to MIDI,
and optionally to LilyPond piano sheets.

**Docs:** [the 1.0 reference](docs/REFERENCE.md) (every command, language
construct and Haskell module, and why) · [language guide](docs/2026-09-22-NEOMUSIC-LANGUAGE.md)
· [Release notes and upgrades](RELEASE.md) · [CHANGELOG](CHANGELOG.md) · [what 1.0 freezes](docs/2026-12-14-V1-RELEASE-CRITERIA.md)
· [site](https://hyperswine.github.io/neomusic/) · [brand assets](assets/brand/README.md) · design notes, oldest first, in [docs/README.md](docs/README.md).

## Quickstart

```sh
brew install hyperswine/tap/neomusic        # or build from source, below
cp "$(brew --prefix)/share/neomusic/examples/neomusic/twinkle.neomusic" .
neomusic check twinkle.neomusic             # prints the note count and length in seconds
neomusic play twinkle.neomusic              # listen (afplay on macOS, ffplay/aplay on Linux)
```

Open `twinkle.neomusic`, change a phrase (each number is a step from C4;
`:2` doubles a note's length), then check and play it again. Then write
it out:

```sh
neomusic render twinkle.neomusic -o twinkle.flac       # .wav .flac .mp3 .ogg .opus .m4a
neomusic export sheet twinkle.neomusic                 # numeric sheet in the terminal
neomusic export staff twinkle.neomusic -o twinkle.ly --pdf   # needs lilypond
neomusic samples fetch --only bass                     # ~300 MB of recorded bass
neomusic play "$(brew --prefix)/share/neomusic/examples/neomusic/bass-recorded.neomusic"
```

A score can sing: put words over the notes, as in `"ooh_ ahh" [7 9 12]`. Install the
singer once, then render the example:

```sh
neomusic singer fetch                                  # about 3 GB; safe to run again
neomusic render "$(brew --prefix)/share/neomusic/examples/neomusic/harbour-lights.neomusic" -o harbour-lights.wav
```

`neomusic --help` lists every command; `neomusic COMMAND --help` explains one.

## Words to sing

Put the words in quotes in front of the notes, one syllable to a note. A hyphen
splits a word, and an underscore holds the syllable for one more note:

```text
sound alto = sung "voices/english-demo"
instrument singer = alto staff treble

singer: "O-ver the hills, ooh_" [4 7 9 11 12:2 9:2]
```

Checking the score, MIDI, numeric sheets and staves work right away, words
included. Audio needs [SoulX-Singer](https://github.com/Soul-AILab/SoulX-Singer),
a singing model that `neomusic singer fetch` installs with a demo voice
([the singer](#the-singer)). See
[sung voices](docs/REFERENCE.md#sung-voices) in the reference,
[Harbour Lights](examples/neomusic/harbour-lights.neomusic) and the
[English demo voice](examples/neomusic/voices/english-demo/README.md).

## Install with Homebrew

From 1.0.0.0, NeoMusic ships prebuilt binaries for macOS (Apple Silicon),
Linux x86-64 and Linux ARM64 through the shared tap:

```sh
brew install hyperswine/tap/neomusic
```

The binary is `neomusic` (it was `neo-music` before 1.0; see
[CHANGELOG.md](CHANGELOG.md)). The old source-build tap
`hyperswine/neomusic` built with `ghc@9.8`, which Homebrew disabled on
2026-12-08, so it no longer installs. The recorded-sample libraries are
separate; see below.

## Build and run

The project builds with cabal 3.10+ and GHC 9.8 (tested with 9.8.2 and
9.8.4; install one with `ghcup install ghc 9.8.4`). `cabal.project` pins
the Hackage `index-state`, so dependency resolution is reproducible without
pinning an exact compiler. With several GHCs installed, pick one with
`cabal build all -w ghc-9.8.4`. The Hackage package (`cabal install
neomusic`) builds and passes its tests with GHC 9.8, 9.10, 9.12 and 9.14
(see `tested-with` in `neomusic.cabal`). It leaves out the helper scripts, so
`samples fetch` and sung audio need Homebrew, a release archive or a checkout.

```bash
cabal build all
cabal test
cabal run -v0 exe:neomusic -- check examples/neomusic/twinkle.neomusic
cabal run -v0 exe:neomusic -- play examples/neomusic/twinkle.neomusic    # listen now
cabal run -v0 exe:neomusic -- analyze examples/neomusic/twinkle.neomusic # peaks, gain, active notes, LUFS
cabal run -v0 exe:neomusic -- render examples/neomusic/twinkle.neomusic -o twinkle.flac
```

`cabal repl neomusic` loads the library in GHCi. Audio export needs FFmpeg
on the path; sheet music needs LilyPond.

## Versioning and releases

When proposing a change, describe its effect on existing scores, CLI scripts
and Haskell callers in the [issue](CONTRIBUTING.md). NeoMusic uses four-part
[PVP](https://pvp.haskell.org/) versions. Starting from `1.0.0.0`:

| Change | Next release |
|---|---|
| Fix a bug while preserving the documented contract | Patch · `1.0.0.1` |
| Add a compatible command, option or public function | Minor · `1.0.1.0` |
| Change score meaning or break existing scripts or Haskell callers | Major · `2.0.0.0` |

Documentation alone needs no version bump. Run `scripts/release check` before
merging. Before tagging, follow the [release checklist](RELEASE.md) and commit
the new version's API snapshot.

Create the issues before making a release: one for each change that goes into
it and one for the release itself. Do not tag a version while a change in it
has no issue.

## Layout

| path | what it is |
|---|---|
| `src/NeoMusic/` | the library: `Score`, `Signal`, `Language`, `Audio`, `Recording`, `Voice`, `Midi`, `Numeric`, `Sheet`, and the prelude |
| `app/neomusic`, `app/cli` | the `neomusic` command and its argument parser (a private library, not API) |
| `pieces/` | personal pieces written against the library directly (`screw-bgm`, `screw-anime`, `terra-bgm`), a separate package not built by default: `cabal build all --project-file=cabal.project.pieces` |
| `examples/neomusic/` | example scores, SFZ instrument maps for VSCO 2 CE, Salamander and Meta guitars, Big Rusty Drums and a direct electric guitar, and room impulse tooling |
| `test/` | Hedgehog properties and LilyPond golden files |
| `docs/` | the dated design record |

Recorded instruments and rooms are kept outside this repository and are not
installed with neomusic (about 5 GB in all). `neomusic samples fetch` downloads
everything the example scores use into one directory and checks each download
and file against pinned SHA-256 manifests (`examples/neomusic/samples.lock.json`
and the individual libraries' source manifests):

```sh
neomusic samples path      # $XDG_DATA_HOME/neomusic/samples, else ~/.local/share/neomusic/samples
neomusic samples fetch     # ~5 GB; resumable; --only vsco,rooms,acoustic,rock,bass
neomusic check --assets examples/neomusic/orchestral-recorded.neomusic
neomusic samples clean     # removes that directory and its downloads (asks first; --yes to skip)
```

neomusic searches that directory by default; set `NEOMUSIC_SAMPLES` (a
`:`-separated list) to use other directories instead, in which case `fetch` and
`clean` use its first entry. `fetch` runs `scripts/fetch-samples.py` (installed
with neomusic), so it needs Python 3; the acoustic and rock steps also need
FFmpeg, and rock needs bsdtar or 7z. From a checkout without installing,
`python3 scripts/fetch-samples.py --samples DIR --fetch` still works.

`check` alone validates the score and its sound settings without opening any
recording, so it works on a clean install. `check score.neomusic --assets`
also reads the declared SFZ maps and WAV headers (and a room's impulse) and
fails naming the first missing or invalid file; use that to verify a sample
pack. Playback, render-time region coverage and audio decoding are not part of
either check.

`--only vsco|rooms|acoustic|rock|bass` fetches one library: VSCO 2 Community Edition
(CC0; the 2,358 files the maps use are extracted), the OpenAIR Jack Lyons
Concert Hall impulse response (CC BY 4.0, made stereo by
`examples/neomusic/rooms/make-room.py`), Salamander piano plus Meta guitars
(via the [acoustic setup guide](examples/neomusic/acoustic/README.md)'s
`prepare.py`), and Big Rusty Drums plus the FreePats direct electric guitar
(both CC0, via the [kit and guitar guide](examples/neomusic/rock/README.md)'s
`prepare.py`), plus [Fashionbass](examples/neomusic/bass/README.md)
(CC0; 285 clean direct-bass recordings with five velocity layers and three takes). `--archive-dir` keeps downloads in a reusable cache. A score that
names a missing recording fails with a message pointing here. Offline tests:
`python3 scripts/test_fetch_samples.py`. See also
[the samples note](docs/2026-10-14-NEOMUSIC-SAMPLES.md) and
`examples/neomusic/vsco/make-sfz.py`.

### The singer

Sung voices are made by SoulX-Singer, a separate model (Apache 2.0) that
neomusic does not install by itself. `neomusic singer fetch` downloads it, its
own Python and an English demo voice into one directory, and checks every file
against `scripts/singer.lock.json`:

```sh
neomusic singer path       # $NEOMUSIC_SINGER_HOME, else ~/.local/share/soulx-singer
neomusic singer fetch      # about 3 GB to download, 4 GB on disk; needs only python3
neomusic singer clean      # removes that directory (asks first; --yes to skip)
```

It runs on Apple Silicon Macs, where it uses the GPU, and on Linux (x86-64 and
ARM64), where it uses the CPU. On an M4 Mac mini, singing takes about twice as long
as the line lasts. Lines are cached, so a second render sings only what
changed. `check`, MIDI, sheets and staves need no singer. More in
[the reference](docs/REFERENCE.md#singer).

Listen to [Last Train, Blue Hour](examples/neomusic/audio/last-train-blue-hour.mp3),
a 2:40 J-pop/jazz piece for Salamander piano and both guitars. Its
[score and arrangement notes](docs/2026-10-27-LAST-TRAIN-BLUE-HOUR.md) describe the form and rendering.
Piano: Salamander Grand Piano V3 by Alexander Holm, licensed CC BY 3.0 (https://creativecommons.org/licenses/by/3.0/), via sfzinstruments/SalamanderGrandPiano; samples decoded to WAV and remapped. Guitars: Meta Open Sound (CC0).
For a heavier wall, [Emberfall](examples/neomusic/audio/emberfall.mp3) is a
one-minute metal-orchestral piece for VSCO 2 CE, a direct-recorded guitar
through a drive, and a recorded kit (both synthesized until 2026-11-06);
[its note](docs/2026-10-29-EMBERFALL.md) records what writing it surfaced.
For synths that sit inside the track instead of on it, [Undertow](examples/neomusic/audio/undertow.mp3)
is a downtempo piece where a blooming pad, a sub bass and a melody halo
support Salamander piano and VSCO 2 CE strings; [its note](docs/2026-10-30-UNDERTOW.md)
records the blending techniques and their measured depths.

Listen to [Canopy Lights](examples/neomusic/audio/canopy-lights.mp3), the original
pastoral waltz, and [Canopy Lights II: Afterglow](examples/neomusic/audio/canopy-lights-v2.mp3),
a syncopated 4/4 arrangement with jazz colours, a J-pop chorus and recorded
electric bass. The owner accepted version two on 2026-11-10 as passing the
acceptance criteria and being among NeoMusic's better-sounding tracks currently. The [November 10 note](docs/2026-11-10-CANOPY-LIGHTS-II.md) covers the
arrangement, mix analysis and independent instrument sample takes.

[Canopy Lights III · Where the Path Opens](examples/neomusic/audio/canopy-lights-v3.mp3)
opens on fingerpicked nylon guitar. A solo violin carries the theme, the electric
bass takes a four-bar solo, and bowed and synth strings swell together into the
final refrain in E major. [Score](examples/neomusic/canopy-lights-v3.neomusic).

## Acceptance

- **Canopy Lights III · Where the Path Opens (2026-11-11), passed.** The owner
  confirmed that the track passes the acceptance criteria and designated it
  as NeoMusic’s canonical example of sophisticated arrangement.

- **Canopy Lights II: Afterglow (2026-11-10), passed.** The owner confirms
  that version two passes the acceptance criteria and considers it among
  NeoMusic's better-sounding tracks currently. This is an owner listening
  verdict for the syncopated, jazz-atmospheric J-pop arrangement; it does
  not imply a separate acceptance verdict for the original version.
  [Arrangement and validation](docs/2026-11-10-CANOPY-LIGHTS-II.md).

- **v0.2.0.0 - Undertow (2026-10-30), passed.** A full piece in which every
  synthetic voice sits inside the mix instead of on it - slow envelopes,
  drifting filter LFOs, the pad layered inside the strings' own sound - with
  the blend depths measured by muting and subtracting: the melody halo
  16.5 dB under the tune, the inner pad about 6 dB inside the strings.
  Techniques and depths: [docs/2026-10-30-UNDERTOW.md](docs/2026-10-30-UNDERTOW.md).
  [Emberfall](docs/2026-10-29-EMBERFALL.md), the metal-orchestral piece whose
  synths read as pasted on, set the test; see also the
  [recorded-instrument audition](docs/2026-10-29-NEOMUSIC-AUDITION.md) it followed.

## History

NeoMusic was split out of [HaskPlayground](https://github.com/hyperswine/HaskPlayground)
on 2026-10-21 with its history.

## Scripting

Scripts around this project (build, test, release and other tooling) are written in [Sol](https://github.com/hyperswine/fprisc), the scripting language of the FP-RISC toolchain, and run with `sol script.sol`. Write new scripts in Sol only: no new Bash or Python scripts. Bash and Python scripts already here stay until they are ported. This is about tooling scripts, not programs written in those languages.

## License

MIT, Copyright (c) 2026 Jasen Qin (hyperswine); see [LICENSE](LICENSE).
Releases up to 0.3.0.0 were published under GPL-3.0-only. The personal pieces
in `pieces/` keep their own licence file, and the recorded sample libraries
keep their upstream licences (listed above and in `examples/neomusic/samples.lock.json`).
