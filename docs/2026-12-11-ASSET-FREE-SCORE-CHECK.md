# Check a score without loading recordings

Proposal, 2026-12-11.

## Why

A composer should be able to open a score, edit a phrase, and run `check` on a clean install. Today the command calls [`loadDocument`](../src/NeoMusic/Language.hs) and then [`Score.render`](../src/NeoMusic/Score.hs). The loader looks up every declared `sampled` and `releases` SFZ map and every recorded room, even if nothing plays through that sound. It reads the maps and WAV headers before the full score is checked. Sample audio is lazy and `check` does not mix it, but a missing pack can still hide a score error.

## Command contract

```sh
neo-music check score.neomusic
neo-music check score.neomusic --assets
```

- **`check`** validates the score and the sound configuration written in it: syntax, phrase expansion, references and cycles, instrument assignments, sound and mix settings, and the shared tempo and note schedule. Keep the existing `N notes, T seconds` summary and nonzero exit on error. Count each pitch in a chord as one note; duration is the score clock, before release and reverb tails. Open no SFZ or WAV files, including for unused sound declarations. Do not probe sample paths or require `NEOMUSIC_SAMPLES`.
- **`check --assets`** first runs the same score check, then checks the declared recordings, including unused declarations as today. Use the existing path search and loaders: look up and parse SFZ maps, check their referenced WAV headers, and check recorded room headers, including that a room impulse is nonempty. On asset failure, return nonzero and identify the missing or invalid asset; on success, keep the same summary. This is the replacement for scripts that rely on today's `check` to catch a missing pack.

Both modes leave playback, waveform generation, clipping, and loop seams to the audio commands. Asset verification should not decode sample payloads, download packs, or promise that every note has a matching SFZ region; region coverage remains a render-time check. Keep the behavior of `play`, `render`, `analyze`, and exports unchanged.

## Implementation outline

1. Share a document preparation step in [`Language`](../src/NeoMusic/Language.hs). Resolve sound names and validate the graph and declared parameters normally, but keep sample/release leaves and room impulses as typed path references with source context until asset resolution. Invalid declarations must still fail without the files: a missing WAV must not turn an unknown sound, cyclic alias, or negative room wet level into a valid score. Do not replace recordings with a dummy synth or skip sound declarations.
2. Share the timing work in [`Score`](../src/NeoMusic/Score.hs) between `check` and `render`: score flattening, the tempo map, and pitch and time representability. Count and summarise scheduled notes before attaching loaded voices or computing release-dependent choke timing. Check and render should not grow two implementations of beats-to-seconds conversion. The concrete audio timeline still requires real assets.
3. Add the explicit `--assets` mode in [`Cli`](../src/NeoMusic/Cli.hs) and wire it to the existing loader logic after score validation. Keep existing public Haskell entry points compatible in this change. Update the README's recorded-orchestra setup command and any CI or packaging checks that meant to verify installed packs.

## Acceptance checks

| Fixture | `check` | `check --assets` |
| --- | --- | --- |
| Bundled Twinkle, no sample configuration | Pass; same summary as today | Same summary |
| Valid score using `sampled`, `releases`, and `reverb space`, with packs absent | Pass without asset I/O | Fail and name the missing asset |
| Bad phrase reference or overlapping tempo changes, plus missing recordings | Fail on the score error | Same score error first |
| Bad voice setting or cyclic sound declaration, plus missing recordings | Fail on the declaration | Same declaration error first |
| Valid score and SFZ, malformed WAV header | Pass | Fail with the affected file |
| Valid score with a tiny valid SFZ/WAV and room fixture | Pass | Pass with identical count and duration |

Use small local fixtures, not downloaded packs. Include an unused sampled sound in a fixture and assert the plain path never invokes the asset resolver. Retain the existing audio goldens to catch accidental changes to releases, choking, or the rendered mix.
