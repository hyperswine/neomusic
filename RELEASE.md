# NeoMusic release notes

[Downloads](https://github.com/hyperswine/neomusic/releases) · [Full changelog](CHANGELOG.md) · [Maintainer guide](#releasing-neomusic)

## [1.0.4.0](https://github.com/hyperswine/neomusic/releases/tag/v1.0.4.0) · 25 December 2026

Hearing a sung line used to mean setting up SoulX-Singer by hand: its code,
a Python environment, 3 GB of weights and a trimmed demo recording. One
command now does all of it, checks every file and is safe to run again.

```sh
neomusic singer fetch
neomusic render examples/neomusic/harbour-lights.neomusic -o harbour-lights.wav
```

- **Apple Silicon Macs and Linux.** The install needs only `python3`. It was
  run in full on an M4 Mac and on Ubuntu 22.04 (x86-64). `singer path` prints
  where the singer is and `singer clean` removes it.
- **Singing on the Apple GPU.** A Mac sings a line in about twice the line's
  length, more than twice as fast as before. A singer you set up by hand keeps
  working, and lines already in the cache are not sung again.
- **The demo voice works from any score.** `sung "voices/english-demo"` is also
  looked for in the singer's folder. The VS Code extension (1.0.2) finds it
  there too.

[Blink Twice](examples/neomusic/blink-twice.neomusic) is a new 34-bar score
for piano, strings and voice. The piano calls twice and the voice answers
in bar 11. The score lists the samples and singer setup needed to render it.

```neomusic
sound closeVoice = gain 0.92 (lowpass (hz 7800) 0 (sung "voices/english-demo"))
call = breath ["Blink twice love so I know it's you" [
  pulse 7:1/2 9:1/2 11 9:1/2 shimmer [7:3/2] ]] _:1/2
```

## [1.0.3.1](https://github.com/hyperswine/neomusic/releases/tag/v1.0.3.1) · 23 December 2026

**Recheck your voice recordings before rendering.** NeoMusic now checks that
`voice.wav` and `voice.neomusic` have the same duration. If you built the
English demo voice with the old command, repeat the [recording setup](examples/neomusic/voices/english-demo/README.md)
to trim the WAV to the score.

- The singer gets at least 0.24 seconds of rest before each line and a short
  fade-in. First consonants come through more clearly without moving notes.
- Lines with pitch effects ease between notes and add light vibrato on
  sustained pitches. The first render regenerates affected cached phrases.
- The VS Code extension recognises `sung` and can open a voice folder's score.

## [1.0.3.0](https://github.com/hyperswine/neomusic/releases/tag/v1.0.3.0) · 22 December 2026

Add syllables and holds directly to a melody, for example `"ooh_ ahh" [7 9 12]`.
MIDI, numeric sheets and staff exports include lyrics without a singer.
For sung audio, install SoulX-Singer separately and use `sung "folder"` with
a reference voice. Try [Harbour Lights](examples/neomusic/harbour-lights.neomusic).

## [1.0.2.0](https://github.com/hyperswine/neomusic/releases/tag/v1.0.2.0) · 20 December 2026

Staff export engraves tuplets that previously fell outside the supported
rhythm grid. Add `--dynamics` for markings derived from attack strength or
`--legend gtr=guitar,lh=piano` for chord diagrams. Both options are opt-in.

## [1.0.1.0](https://github.com/hyperswine/neomusic/releases/tag/v1.0.1.0) · 17 December 2026

Sample downloads refuse nonempty folders without a NeoMusic marker.
**If a 1.0.0.0 fetch failed in a personal folder, avoid running
`samples clean` there.** That version could leave a marker behind.
Use a dedicated samples directory. Asset checks also catch truncated WAV
data and incomplete audio frames.

## [1.0.0.0](https://github.com/hyperswine/neomusic/releases/tag/v1.0.0.0) · 14 December 2026

The first stable release defines the [1.x compatibility guarantees](docs/2026-12-14-V1-RELEASE-CRITERIA.md).
Install with `brew install hyperswine/tap/neomusic`.

| If you used 0.x | Use in 1.x |
| --- | --- |
| `neomusic midi FILE` | `neomusic export midi FILE`. The same change applies to `sheet` and `staff`. |
| `neomusic hybrid FILE -o OUT.html` | `neomusic export sheet FILE -o OUT.html --flat` |
| `neomusic play FILE -o OUT.wav` | `neomusic render FILE -o OUT.wav` |
| Scripts expecting status 1 on bad arguments | Handle 2 for usage errors and 1 for command failures. |
| `NeoMusic.Signal.Wave` | `NeoMusic.Signal.SignalWave`. The audio type stays `NeoMusic.Audio.Wave`. |

The [changelog](CHANGELOG.md#1000) covers the remaining Haskell API changes.

## Earlier versions

| Version | Highlight |
| --- | --- |
| [0.3.0.0](https://github.com/hyperswine/neomusic/tree/v0.3.0.0) | Source tag for the Canopy Lights III note. No GitHub release was published. |
| [0.2.0.0](https://github.com/hyperswine/neomusic/releases/tag/v0.2.0.0) | Undertow demonstrated synthetic voices blended into the mix. |
| [0.1.0.0](https://github.com/hyperswine/neomusic/releases/tag/v0.1.0.0) | First tagged version after the split from HaskPlayground. |

---

## Releasing NeoMusic

## Decide what changed

Start with the [issue and contribution process](CONTRIBUTING.md). Give a
before-and-after example for any change to the language, CLI or public
Haskell API. Check the [reference](docs/REFERENCE.md) to distinguish a fix
that restores promised behaviour from a change to that promise.

Whenever possible, give each independent change its own commit. Include
the relevant tests and documentation in that commit and reference the
issue number in the commit message. This makes each change easy to review
or revert on its own.

NeoMusic uses [PVP](https://pvp.haskell.org/) versions `A.B.C.D`. Choose the
largest bump required by **all changes since the last release**.

| Change since `1.0.0.0` | Version | Example |
|---|---|---|
| Documentation or help wording only | No bump required | Explain which analysis metrics cover the full render. |
| Compatible fix or renderer improvement | Patch `1.0.0.1` | Refuse to claim an unrelated sample directory or reject a truncated WAV. |
| Compatible addition | Minor `1.0.1.0` | Export a new Haskell function or add an optional CLI flag. |
| Breaking change | Major `2.0.0.0` | Remove an export, change a CLI default or redefine how an existing score is timed. |

The first two fields together form the major version. Under the
[1.x compatibility policy](docs/2026-12-14-V1-RELEASE-CRITERIA.md), defer
breaking proposals to 2.0. A bug label alone doesn't establish compatibility.
For example, rejecting corrupt WAV data restores the asset check's contract.
Rejecting a previously supported complete PCM24 sample would break it.

## Check the candidate

Run from the repository root with the [build tools](README.md#build-and-run)
installed. Use a checkout with the previous release in its history.

```sh
git fetch --tags origin
cabal build all
cabal test
sh scripts/test-samples-cli.sh "$(cabal list-bin exe:neomusic)"
sh scripts/test-singer-cli.sh "$(cabal list-bin exe:neomusic)"
scripts/release check
```

The check compares the current tree with the highest four-part release tag
reachable from HEAD. If a shallow checkout hides the previous release, use
its known snapshot explicitly, for example
`scripts/release check --baseline v1.0.0.0` when preparing the next release
after 1.0.0.0.

Review every reported difference. The [snapshot](release/api/README.md)
covers public Haskell exports, CLI usage, defaults, selected exit codes and
score views. Additions require at least a minor bump. Removed or changed
entries require a major bump. Investigate unintended changes before
increasing the version.

A clean comparison still leaves score semantics and rendered audio to
review. Test the affected scores, add regression coverage for fixes and
describe audible changes in the [changelog](CHANGELOG.md). When the
reference changes, run `python3 site/build.py --out _site` with Pandoc
installed and check `_site/reference.html`.

## Prepare the release commit

1. Set the new four-part version in [neomusic.cabal](neomusic.cabal).
   The CLI reads it from Cabal. The extension uses a three-part version in
   [lsp/package.json](lsp/package.json). Its first number must match the
   tool's first number.
2. Finalize the changelog and reference. Run `scripts/release check` against
   the previous release before creating any tag.
3. Run `scripts/release snapshot`. Review and commit the generated
   `release/api/vA.B.C.D/api.json` with the release changes, even for a
   patch. Each snapshot includes its own version. Preserve earlier snapshots.
4. Merge to `main` and verify the release commit passes CI. If the candidate
   changes, regenerate the snapshot and review the diff before tagging.

## Publish

From a clean checkout of the verified release commit on `main`, derive the
tag from the package version. Confirm the snapshot is committed and run
the comparison before creating the local tag.

```sh
tag="v$(awk '/^version:/ {print $2; exit}' neomusic.cabal)"
git cat-file -e "HEAD:release/api/$tag/api.json" &&
  scripts/release check &&
  git tag -a "$tag" -m "NeoMusic $tag" &&
  git push origin "refs/tags/$tag"
```

Pushing the tag triggers the [release workflow](.github/workflows/release.yml).
It builds and smoke-tests the archives, packages the VS Code extension and
checks the tagged snapshot and VSIX before publishing. A manual candidate
run can validate the archives ahead of publication.

Verify the GitHub release includes each archive, its SHA-256 checksum and
the extension VSIX. Use the published checksums for the
[Homebrew formula](https://github.com/hyperswine/homebrew-tap).
