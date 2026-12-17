# API snapshots

Each `vX.Y.Z.W/api.json` records the public API of that release, as
`scripts/release snapshot` reads it. `scripts/release check` compares the
working tree with the snapshot of the newest release tag and fails when the
API changed without the version bump the change needs.

`v1.0.0.0/api.json` was recorded on 17 December 2026 from `main`, whose
`src/`, `app/`, `neomusic.cabal`, `examples/` and `test/` are identical to the
`v1.0.0.0` tag. That snapshot was added after its tag; later releases follow
the rule below.

## Snapshot before the tag (decided 17 December 2026)

Each new release must have its API snapshot committed before its tag is
pushed. On a release tag (`GITHUB_REF` is a tag, or `--tag` is passed),
`scripts/release check` fails unless `release/api/<that tag>/api.json` is in
the tagged tree and equals the API the check computes for that tree. A
snapshot added after the tag could be generated from newer code and record
the wrong baseline for the next release, so it has to be part of the tagged
commit. A snapshot copied from another version fails the equality check.

To release: run `scripts/release snapshot`, commit
`release/api/v<version>/api.json` with the release, run
`scripts/release check`, and only then push the tag.

What a snapshot holds:

- **Haskell:** the modules exposed by the public library; for each, its
  exported types, constructors, fields, functions and type synonyms with their
  signatures (from GHCi `:browse!`), the instances of each exported type
  (`:info`), and operator fixities.
- **Command line:** usage lines, option spellings and their defaults, and the
  exit status of a fixed set of invocations. Help prose is not recorded.
- **Scores:** for every `.neomusic` file in `examples/` and `test/`, the exit
  status of `check` and a SHA-256 of its MIDI, numeric sheet (`--marks`) and
  staff views.

How changes count, treating the API as a row of exports:

| Change | Needs |
|---|---|
| nothing changed | no bump (a patch bump is fine) |
| entries added only | at least a minor bump (PVP `C`) |
| an entry removed, or its signature, default, exit status, fixity or score view changed | a major bump (PVP `A.B`) |

Not covered: changes in the meaning of a function or score that leave every
recorded signature and view unchanged, scores outside the repository, scores
that need the sample libraries (only their exit status is recorded, since the
libraries are not installed in CI), audio output (the renderer may improve),
and the wording of help and error messages.
