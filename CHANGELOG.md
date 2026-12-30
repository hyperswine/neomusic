# Changelog

NeoMusic uses four-part [PVP](https://pvp.haskell.org/) versions
(`MAJOR.MAJOR.MINOR.PATCH`, so 1.0.0.0 is the first stable release). After
1.0, every change starts as a GitHub issue; see `CONTRIBUTING.md`.

## Unreleased

- Exact phrase padding and beat-group transformations (#53, #54). Existing bindings
  named `fill` and `per` retain precedence.
- Named forms (#55) with duration checks, repeated section occurrences, whole-part
  transforms, sheet and staff rehearsal marks, and named analysis windows.
- Opt-in dictionary pronunciation (#56) with pinned phones shared by score checking
  and singing, explicit manual splits and single-note words.
- Timed spoken cues (#51) with natural voice playback, tempo-aware overrun checks,
  instrument routing, cue annotations, and independent speech caching.

- **A note outside a sampled instrument's range is reported before rendering
  starts (#58).** `check --assets`, `render`, `play` and `analyze` now match every
  note to a recording in its map first, and name the instrument, the bar and
  the keys the map has. It used to be found only when rendering reached the
  instrument, after every sung line had been sung.
- **A `neomusic` built with `cabal build` finds its scripts from any folder
  (#57).** Sung audio, `samples fetch` and `singer fetch` also look in the
  checkout the binary was built in, and the error lists where they looked.

- **Documentation:** [architecture review](docs/2026-12-28-NEOMUSIC-ARCHITECTURE-REVIEW.md) (#49). Records remaining design edges and suggested regression tests; no runtime or API changes.

## 1.0.4.0

- **Install the singer with one command (#42).** `neomusic singer fetch` downloads
  SoulX-Singer, its own Python and the English demo voice (about 3 GB), checks
  every file, and is safe to run again. `singer path` prints where it is and
  `singer clean` removes it. It needs only `python3`, and runs on Apple Silicon
  Macs and on Linux. When the singer or the demo voice is missing, `render`
  names the command. If you move the singer's folder, `singer fetch` makes it work
  again from the files already downloaded. See
  [the reference](docs/REFERENCE.md#singer).
- **Singing on the Apple GPU.** With the newly installed singer, a Mac sings
  more than twice as fast as with PyTorch 2.2 on the CPU, and the take is the
  same on both devices. A singer set up by hand keeps working as it is. Lines
  already in the cache are not sung again. `NEOMUSIC_SINGER_DEVICE=cpu` goes
  back to the CPU.
- **The demo voice works from any score.** `sung "voices/english-demo"` is also
  looked for in the singer's directory, and a voice folder without a recording
  no longer hides a complete one. The VS Code extension (1.0.2) finds it there
  too, instead of reporting it as missing.

- **Blink Twice.** A new 34-bar example for piano, strings and voice:
  `examples/neomusic/blink-twice.neomusic`.

The CLI gains the `singer` command, so this is a minor version. The public
Haskell API is unchanged. Scores without singing render as before, and so do
sung lines already in the cache.

## 1.0.3.1

- **Clearer first words in sung lines.** NeoMusic now gives the singer 0.24 s
  of rest before each line, so it no longer swallows the first consonant, and
  fades the voice in over the 0.1 s before the first note. Notes keep their
  times. Lines that already open with a longer rest are not sung again; the
  others are, on the first render.
- **A voice recording must match its score.** `render` and `check --assets`
  stop if `voice.wav` is longer or shorter than `voice.neomusic` describes,
  which used to garble the words without an error. The
  [English demo setup](examples/neomusic/voices/english-demo/README.md) had
  this fault and now cuts its recording to length. If you made `voice.wav`
  with the old command, run the new one.
- **Shaped pitch in sung glides, bends and vibrato.** A line that uses them now
  eases from note to note, starts slightly low after a rest and adds a light
  vibrato to long steady notes. The singer also takes the reference voice's
  pitch from its recording instead of its notes. These lines are sung again on
  the first render.
- **The editor knows `sung`.** The VS Code extension (1.0.1) reported it as an
  unknown word. It now highlights and explains it, and opens a voice folder at
  its score.
- **Reference.** Sung words, where sung lines are cached and where neomusic
  looks for the singer are now described, as is what a Hackage install leaves
  out.

## 1.0.3.0

- **Voice lines (#41).** Write syllables and holds above a melody using
  quoted lyrics, as in `"ooh_ ahh" [7 9 12]`. MIDI, numeric sheets and staff
  exports include lyrics and work without a singer or reference recording.
- **Singing with SoulX-Singer.** Use `sung "folder"` to render a voice line.
  Each phrase follows the score's timing, gate and dynamics. For bends,
  glides and vibrato, NeoMusic sends pitch curves at 50 Hz. The runner
  caches each phrase and keeps vocal peaks in floating point until mixing.
  Install SoulX-Singer separately for audio. See [Harbour Lights](examples/neomusic/harbour-lights.neomusic)
  and the [English demo voice setup](examples/neomusic/voices/english-demo/README.md).
- Both forms of `check` report missing lyrics, chords, overlapping notes
  and holds after rests on sung parts. `check --assets` also checks the
  reference recording and score.
- **New instrumental examples.** Gullwind is a town theme for ensemble.
  Treeline Study is a solo piano piece. Both use separately fetched samples.

## 1.0.2.0

- **Tuplets on the staff (#38).** `export staff` writes rhythms off the 32nd-note grid
  as `\tuplet` groups (3:2, 5:4, 7:4 ...) spanning 1/4 to 4 beats of a bar,
  instead of refusing them. Scores that engraved before are unchanged. See
  `docs/2026-12-20-STAFF-TUPLETS.md`.
- **Dynamic marks on the staff, opt-in (#39).** `export staff --dynamics` writes p,
  mf, f and the rest from attack strength (`vel`), once per change, taking each
  bar's strongest attack on the staff. Parts that never set strength stay
  unmarked, and humanizing doesn't change the marks. Without the flag the
  output is unchanged. Haskell: `engraveWith`, `StaffOptions` (`staffDynamics`) and
  `defaultStaffOptions` in `NeoMusic.Sheet`; `engrave` is
  `engraveWith defaultStaffOptions`. See `docs/2026-12-20-STAFF-DYNAMICS.md`.
- **Chord legends on the staff, opt-in (#40).** `export staff --legend gtr=guitar,lh=piano`
  adds, after the music, every chord each named instrument plays, once, named
  (Dm9, Gmaj7/B ...) with its notes as Neo steps, and for `guitar` a fret
  diagram with each string's step, for `piano` a keyboard with the keys marked
  and labelled; `chords` gives names and steps only. `rh+lh` joins two
  instruments. Haskell: `Legend` and the `staffLegends` field of
  `StaffOptions`. See `docs/2026-12-20-STAFF-LEGENDS.md`.
- **Release gate.** `scripts/release check` counts a usage line that only gains
  optional `[...]` groups as an addition, as RELEASE.md already said an
  optional flag is; it used to call it a removal and demand a major bump.

## 1.0.1.0

- **Sample directory safety (#29).** Fetch refuses non-empty directories without
  a sample marker. A failed fetch with 1.0.0.0 could already have marked a
  personal folder. Do not run `samples clean` on such a folder. Use a dedicated
  directory for samples.
- **WAV validation (#30).** Asset checks reject truncated data chunks and
  incomplete frames while accepting complete, unpadded PCM24 files.
- **Reference and CLI help (#31–#34).** Clarified analysis windows, native WAV
  reproducibility, export requirements and Haskell error handling. Added a
  checked rendering example and a [release guide](RELEASE.md).

## 1.0.0.0

The first stable release. Score meaning, the command line and the public
Haskell modules listed in `docs/2026-12-14-V1-RELEASE-CRITERIA.md` are frozen
for 1.x: 1.x adds and fixes, and only 2.0 may break them.

Documentation: [docs/REFERENCE.md](docs/REFERENCE.md) is the single living
reference; [docs/2026-12-14-V1-RELEASE-CRITERIA.md](docs/2026-12-14-V1-RELEASE-CRITERIA.md)
defines the freeze.

Releases: pushing a `v` tag runs `.github/workflows/release.yml`, which builds,
tests and packages `neomusic-linux-x86_64`, `neomusic-linux-arm64` and
`neomusic-macos-arm64` archives (each with a `.sha256`), smoke-tests every
archive on a fresh runner, and publishes them to the GitHub release.

Fixed: neomusic reads and writes UTF-8 whatever the locale. Under `LANG=C`, a score
with a non-ASCII comment or a microtonal `export staff` (which writes `¢`) used to
fail with "cannot encode character".

### Breaking changes and how to migrate

- **The binary is renamed from `neo-music` to `neomusic`**, matching the
  package, the repository and the Homebrew formula. Replace `neo-music` with
  `neomusic` in scripts and shell aliases; `cabal run neo-music --` becomes
  `cabal run neomusic --`. The language server now looks for `neomusic` on PATH
  and in `dist-newstyle`; update `neomusic.executablePath` if you
  set it to an old `neo-music` build.
- **Licence changed from GPL-3.0-only to MIT** (Copyright (c) 2026 Jasen Qin
  (hyperswine)). Releases up to 0.3.0.0 remain available under GPL-3.0-only.
  `pieces/` keeps its own licence file.
- **Command line regularised.** Every command takes its options in any order
  around the score, as `--flag VALUE` or `--flag=VALUE`, once each; unknown
  options are rejected by name; `-o` and `--output` are the same option.
  - `midi`, `sheet`, `staff` move under `export`: `neomusic export midi|sheet|staff`.
  - `hybrid FILE -o OUT.html` becomes `export sheet FILE -o OUT.html --flat`.
  - `play FILE -o OUT` is refused: `play` only plays; use `render FILE -o OUT`.
  - The old spellings fail with a message giving the new one.
  - New: `--help`/`-h`, `--version`/`-V`, `neomusic COMMAND --help` and
    `neomusic help [COMMAND]`, all exiting 0.
  - Exit status is now 0 success, 1 the command failed (score, file or tool
    error), 2 usage error. 0.x used 1 for usage errors too, and `--help` exited 1.
  - Output extensions are checked before rendering (`render` must name one of
    `.wav .mp3 .flac .ogg .opus .m4a`), so a typo fails at once.
- **New: `neomusic samples fetch|path|clean`.** The recorded libraries now have
  a default home, `$XDG_DATA_HOME/neomusic/samples` (else
  `~/.local/share/neomusic/samples`, on macOS too), searched when
  `NEOMUSIC_SAMPLES` is unset. `NEOMUSIC_SAMPLES` still overrides it. `fetch`
  wraps `scripts/fetch-samples.py` (Python 3), `clean` removes only a directory
  `fetch` made. Migrate: nothing is required; to move an existing pack, either
  keep `NEOMUSIC_SAMPLES` or move the directory to `neomusic samples path`.
  `clean` removes a directory only once `fetch` has run there (it writes a
  `.neomusic-samples` marker), so a pack you placed yourself is never deleted.
- **Haskell API: one name per meaning.**
  - `NeoMusic.Signal.Wave` is renamed `SignalWave` (constructors `Sine` and
    `Square` unchanged). `NeoMusic.Audio.Wave` keeps its name. Migrate: replace
    the type name `Wave` with `SignalWave` where you meant a signal oscillator;
    importing `NeoMusic.Score` and `NeoMusic.Audio` unqualified no longer clashes.
  - `NeoMusic.Audio` no longer re-exports `Recording` and `SampleSet`; import them
    from `NeoMusic.Recording` (their only home).
  - `NeoMusic.Analysis`: `analyzeIn` is removed and `analyzeWith` is renamed
    `analyzeWindows`. Migrate: `analyzeIn r` → `analyzeWindows [r]`,
    `analyzeWith rs` → `analyzeWindows rs`; `analyze` is unchanged.
  - `NeoMusic.Cli` and `NeoMusic.Prelude` are no longer exposed. The parser moved
    to a private sublibrary used by the executable and the tests; the prelude
    text is internal to `NeoMusic.Language`.
- **Homebrew moves to `hyperswine/tap`.** `brew install hyperswine/tap/neomusic`
  installs a prebuilt binary; the old `hyperswine/neomusic` tap built from
  source with `ghc@9.8`, which Homebrew disabled on 2026-12-08.

## 0.3.0.0 (tagged 2026-11-17, no GitHub release)

Canopy Lights III note and version bump.

## 0.2.0.0 (2026-10-30)

Undertow passes the acceptance test: synthetic voices blended inside the mix.

## 0.1.0.0 (2026-10-28)

First tagged release after the split from HaskPlayground.
