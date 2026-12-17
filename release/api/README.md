# API snapshots

Each `vX.Y.Z.W/api.json` records the public API of that release, as
`scripts/release snapshot` reads it. `scripts/release check` compares the
working tree with the snapshot of the newest release tag and fails when the
API changed without the version bump the change needs.

A snapshot describes the commit its tag points at, so it can be added after
the tag. `v1.0.0.0/api.json` was recorded on 17 December 2026 from `main`,
whose `src/`, `app/`, `neomusic.cabal`, `examples/` and `test/` are identical
to the `v1.0.0.0` tag.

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
