# Changelog

NeoMusic uses four-part [PVP](https://pvp.haskell.org/) versions
(`MAJOR.MAJOR.MINOR.PATCH`, so 1.0.0.0 is the first stable release). After
1.0, every change starts as a GitHub issue; see `CONTRIBUTING.md`.

## 1.0.0.0 (unreleased)

The first stable release. Score meaning, the command line and the public
Haskell modules listed in `docs/2026-12-14-V1-RELEASE-CRITERIA.md` are frozen
for 1.x: 1.x adds and fixes, and only 2.0 may break them.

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
