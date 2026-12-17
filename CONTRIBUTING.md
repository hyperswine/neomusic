# Contributing to neomusic

neomusic reached 1.0 with a frozen surface: what a score means, the command line,
and the public Haskell modules
([docs/2026-12-14-V1-RELEASE-CRITERIA.md](docs/2026-12-14-V1-RELEASE-CRITERIA.md)).
1.x adds and fixes; only 2.0 may break. This page explains how changes get in.

## Every change starts as an issue

1. **Open an issue** with the *Bug report* or *Feature or change proposal* template.
   Do this first, even for a change you plan to make yourself, so the intent is
   agreed before code is written.
2. **Agree on the shape in the issue.** Small fixes need a sentence. Anything that
   touches the language, CLI or API needs an example of the before and after.
3. **For anything bigger than a fix, write an intent document**:
   a dated page `docs/YYYY-MM-DD-NAME.md` that follows [docs/README.md](docs/README.md).
   Near the top it says what kind of page it is and **links the issue**
   (`Issue: #123`). It records why this design was chosen over the alternatives.
   Dated pages are never rewritten later; a newer page points back to the older one.
4. **Open a PR** that links the issue (`Closes #123`) and the intent page. Update
   [docs/REFERENCE.md](docs/REFERENCE.md), the one living reference, and add a line to
   [CHANGELOG.md](CHANGELOG.md).

## What 1.x can and can't change

- **Can:** new commands, options, prelude definitions, instruments and functions;
  bug fixes; renderer improvements that make existing scores sound better (say so
  in the CHANGELOG).
- **Can't, until 2.0:** changing what an existing score means (notes, timing,
  structure), removing or renaming a command, option or exported function, or
  changing exit codes or output formats that scripts rely on.

If you're unsure which side a change is on, say so in the issue. Breaking
proposals are welcome as 2.0 issues.

## Building and testing

```sh
cabal build all
cabal test                                         # Hedgehog properties
sh scripts/test-samples-cli.sh "$(cabal list-bin exe:neomusic)"   # samples, mocked
scripts/release check                              # release gate, also run by CI
```

`scripts/release check` fails when the VS Code extension's major version
(`lsp/package.json`) differs from the tool's (`neomusic.cabal`), or when the
public API changed since the last release without the bump it needs: additions
need at least a minor bump, removals and changes a major bump. It compares
against the snapshot in `release/api/<tag>/`; [release/api/README.md](release/api/README.md)
says what is recorded. Since 17 December 2026, each new release must have its
snapshot committed before its tag is pushed: on a release tag the check fails
unless `release/api/<tag>/api.json` is in the tagged tree and matches that
tree's API.

CI runs on ubuntu-latest and macos-15 with GHC 9.8.4. The asset-free examples are
checked without sample libraries; scores that use recordings need
`neomusic samples fetch`.

## Code style

- Add a short intent comment to any non-obvious function or fix: why this approach,
  and why the obvious alternative doesn't work.
- Keep `NeoMusic.*` exports deliberate. A new public function belongs in REFERENCE §6.

## Suggested labels

These labels are not created automatically; a maintainer adds them in the
repository settings:

| label | for |
|---|---|
| `needs-triage` | new issues, applied by both templates |
| `bug` | wrong output, crashes, disagreements with REFERENCE |
| `proposal` | a feature or change awaiting a decision |
| `accepted` | agreed shape; ready for a PR |
| `breaking-2.0` | would break the 1.x freeze; parked for 2.0 |
| `language` / `renderer` / `cli` / `api` / `samples` / `docs` / `packaging` | area |
| `good first issue` | small and well scoped |

## Releases

Before tagging, record the release's API snapshot with `scripts/release snapshot`
and commit `release/api/vX.Y.Z.W/api.json` (rule of 17 December 2026).
Maintainers then tag `vX.Y.Z.W` on main. `.github/workflows/release.yml` builds, tests and
publishes the archives and the VS Code extension (`neomusic-lsp-<version>.vsix`),
and the Homebrew formula in
[hyperswine/homebrew-tap](https://github.com/hyperswine/homebrew-tap) is updated from
the published checksums.
