# What NeoMusic 1.0 requires: the freeze and the exit criteria

14 December 2026. Kind: **decided in part.** Jack decided the version, the
licence, the binary name, the command-line shape and the samples commands on
14 December 2026 (§5). The freeze rule (§1) and the exit criteria (§3) are
written from [the 1 December proposal](2026-12-01-RELEASE-1.0.md) and from
fprisc's [V1 release criteria](https://github.com/hyperswine/fprisc/blob/main/docs/2026-12-03-V1-RELEASE-CRITERIA.md),
and are proposed until Jack accepts them. Read against neomusic `main` at
`6a49026` plus the 1.0 pull requests listed in §4.

This page defines what "frozen" means for neomusic 1.0 and lists what has to be
true before the `v1.0.0.0` tag. [REFERENCE](REFERENCE.md) describes the frozen
surface itself.

## 1. The rule

**1.0 freezes the musical meaning of documented scores, the command line and
the public Haskell modules.**

- **Scores.** A score that passes `neomusic check` under 1.0 passes under every
  1.x and keeps its pitches, onsets, durations, gates, strengths, tempo map and
  instrument selection. As a result its MIDI, numeric sheet and staff views stay
  the same. The *renderer* may improve how a score sounds (synthesis, mixing,
  reverb quality). A 1.x release that changes rendered audio says so in the
  CHANGELOG, with the scores it affects.
- **Command line.** The commands, options, defaults and exit statuses in
  REFERENCE §2 can only be added to in 1.x. A new option or command is allowed.
  Renaming or removing one, changing a default, or changing an exit status is
  not. `analyze`'s report and the wording of error messages are diagnostic and
  may change.
- **Haskell API.** The ten modules exposed by the `neomusic` library
  (`NeoMusic.Pitch`, `.Recording`, `.Audio`, `.Signal`, `.Score`,
  `.Language`, `.Midi`, `.Numeric`, `.Sheet`, `.Analysis`) follow the
  [PVP](https://pvp.haskell.org/). 1.x may add exports, constructors only
  where a type is documented as open, and modules. It may not remove, rename or
  change the type of an export.
- **Not covered:** the private `cli` library, `pieces/`, the internals of the
  VS Code extension in `lsp/`, the dated docs, and the example scores'
  *sound*. Their musical meaning is covered like any score.
- **VS Code extension** (changed 17 December 2026; it was "versioned
  separately, 0.1.0"): its major version matches the tool's major version, so
  it is 1.0.0 for 1.0.0.0 (VS Code versions have three parts), and it is
  released with the tool as `neomusic-lsp-<version>.vsix` on the GitHub
  release. `scripts/release check`, run by CI, enforces both.

So:

- **Before 1.0:** any breaking change, if it lands with a CHANGELOG migration.
- **After, in 1.x:** additions and fixes, plus renderer improvements described
  in the CHANGELOG.
- **After, in 2.0 only:** a breaking change found after the freeze.

## 2. After 1.0, changes start as GitHub issues

Every change after the `v1.0.0.0` tag starts as an issue on
[hyperswine/neomusic](https://github.com/hyperswine/neomusic/issues), using the
bug or change-proposal template. A change that needs design gets a dated intent
page in `docs/` whose header links the issue, and the issue links back. Pull
requests say `Closes #N`, add a CHANGELOG line, and state whether they break
anything under §1. A breaking change is labelled `breaking` and waits for the
2.0 milestone. [CONTRIBUTING](../CONTRIBUTING.md) has the details and the label
set.

## 3. Exit criteria

`v1.0.0.0` is tagged when all of these hold:

1. Every row in §4 is merged, or moved to §5 by Jack.
2. **CI green on `main`** (`ubuntu-latest` and `macos-15`, GHC 9.8.4). That
   includes the command-line contract step and the mocked samples end-to-end
   test.
3. **A release candidate builds.** `release.yml` run by hand (`workflow_dispatch`)
   on `main` produces the three archives (macOS arm64, Linux x86-64, Linux
   arm64) with `.sha256` files. Its install-test job passes on fresh runners
   from the archives alone.
4. **The docs say what the code does.** `neomusic --help` and each
   `COMMAND --help` match REFERENCE §2, and the README quickstart runs as
   written on a clean machine.
5. **The tag.** `v1.0.0.0` is pushed by Jack. The release workflow publishes
   the archives and `SHA256SUMS`.
6. **Homebrew.** The `hyperswine/homebrew-tap` PR gets the real sha256 values
   (from `scripts/update-release.py` or the published `.sha256` files, never
   typed by hand). The tap's CI passes `brew install` and `brew test` on
   macos-15, ubuntu-24.04 and ubuntu-24.04-arm. Then it is merged.
7. **Rehearsal.** The checklist in [RELEASE-1.0](2026-12-01-RELEASE-1.0.md) is
   run once from `brew install hyperswine/tap/neomusic` on Apple Silicon:
   install, play and edit the starter score, `samples fetch --only bass` and
   render the bass example, then the Canopy Lights III and loop checks. The
   results are recorded in a dated release record
   (`docs/<date>-NEOMUSIC-1.0.0.0-RELEASE.md`: archives, sizes, SHA-256,
   source commit, requirements, how it was qualified).
8. **Pages.** The site is live at https://hyperswine.github.io/neomusic/
   (Settings → Pages → Source: GitHub Actions).

## 4. Must land before 1.0 (they break 0.x usage)

| Item | Pull request (branch) | Status, 14 Dec |
|---|---|---|
| MIT licence, version 1.0.0.0, binary `neo-music` → `neomusic` | #18 (`ari/v1-licence-rename`) | open |
| API: `SignalWave`, `analyzeWindows`, one import path, private CLI library | #19 (`ari/v1-api-cleanup`) | open, stacked on #18 |
| CLI: `--help`/`--version`, `export` subcommands, one option parser, exit codes | #20 (`ari/v1-cli`) | open, stacked on #19 |
| `samples fetch\|path\|clean` and the XDG default directory | #21 (`ari/v1-samples`) | open, stacked on #20 |
| REFERENCE, this page, quickstart, CHANGELOG | `ari/v1-docs` | open, stacked on #21 |
| `release.yml` (three archives, SHA256SUMS, fresh-runner install test) | `ari/v1-release` | open, stacked on the docs PR |
| Binary formula `neomusic.rb` in hyperswine/homebrew-tap | `ari/neomusic-1.0` in that repo | open; merged after the tag |
| hyperswine/homebrew-neomusic README points to the new tap | `ari/point-to-tap` in that repo | open |
| GitHub Pages site and `pages.yml` | `ari/v1-pages` | open, independent |
| Issue and PR templates, CONTRIBUTING | `ari/v1-process` | open, independent |

## 5. Can follow in 1.x (additions)

| Item | Why it can wait |
|---|---|
| `man neomusic` page | additive; `--help` and REFERENCE cover it |
| `ubuntu-24.04-arm` in PR CI (release.yml already builds it) | cost only |
| `samples list` (what is installed, per library) | additive |
| A Haskell port of the sample fetchers | see REFERENCE §2 samples; Python is only needed for `fetch` |
| Packaging the VS Code extension | done from the next release: attached to the GitHub release as `neomusic-lsp-<version>.vsix`, major version matching the tool (changed 17 December 2026; was "separate artefact, separately versioned") |
| Language additions from the review backlog: tuplets, MusicXML, dynamic marks on the staff, non-equal tuning functions | additive views and syntax |

## 6. Decisions

**Decided by Jack, 14 December 2026:**

1. Version **1.0.0.0** (four-part PVP, as the cabal file has always used).
2. Licence **MIT**, `Copyright (c) 2026 Jasen Qin (hyperswine)`.
3. Binary renamed **`neomusic`**.
4. Command line: `--help`/`--version` and per-command help; consistent options;
   documented exit codes; a small surface.
5. `neomusic samples fetch|path|clean` with an XDG default that
   `NEOMUSIC_SAMPLES` overrides.
6. Homebrew moves to a binary formula in `hyperswine/tap`; Pages site; changes
   after 1.0 go through issues.

**The 1 December questions, answered by this page:** (1) what a composer can
rely on is §1; (2) the verified install route is the binary formula, rehearsed
on Apple Silicon (§3.7); (3) the first hour is the README quickstart, which
follows that proposal (play, edit, play, then fetch the bass); (4) *Canopy
Lights III* and *Undertow* stay the listening references for the rehearsal;
(5) no new features before 1.0. Each must answer a concrete need and can land
in 1.x.

**Still open for Jack:**

1. Accept §1 (the freeze) and §3 (exit criteria) as written?
2. Tag name: `v1.0.0.0` (matches the cabal version and the earlier `v0.x.0.0`
   tags; assumed by `release.yml` and the formula), or add fprisc's `v1.0-rel`
   marker as well?
3. `v0.3.0.0` has a tag but no GitHub release. Publish it, or go straight to 1.0?
4. `check` prints the duration as a raw `Double`
   (`86 notes, 28.799999999999997 seconds`). Round it before the freeze, or
   freeze it as is?
5. `pieces/` is still GPL-3.0-only. Relicense it too?
6. Sample directory on macOS: the XDG path (implemented) or
   `~/Library/Application Support/neomusic/samples`?
7. Python 3 for `samples fetch`: a caveat (implemented) or a formula
   dependency?
