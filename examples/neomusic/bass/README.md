# Recorded electric bass

Fashionbass by D. Smolken / Karoryfer Samples: a direct-recorded Killer
KB-Simmony, neck pickup, five velocity layers and three takes per pitch.
The [publisher's current licensing statement](https://shop.karoryfer.com/pages/free-samples)
puts its free libraries under CC0, including older downloads whose readme
predates that change. The [upstream repository](https://github.com/sfzinstruments/karoryfer.fashionbass)
also carries CC0. The original readme is retained with the downloaded files.

```sh
python3 scripts/fetch-samples.py --samples ../neomusic-samples --only bass --fetch
export NEOMUSIC_SAMPLES=../neomusic-samples
cabal run -v0 exe:neomusic -- play examples/neomusic/bass-recorded.neomusic
```

The release archive is about 302 MiB. `source.json` pins its SHA-256 and
all 285 clean-note WAV files plus the original map and readme. The preparation
script extracts only those verified files, outside Git, and regenerates
`fashionbass.sfz`. Repeating preparation is deterministic and repairs altered
local WAVs. `--archive-dir` selects a reusable cache; without `--fetch` it is
offline. The offline unit tests do not need the archive.

The map preserves upstream MIDI keys 12–72, key centres and velocity ranges
1–40, 41–65, 66–85, 86–110 and 111–127. Random takes become deterministic
round-robin takes, independently for each score instrument and pitch.
These are clean note samples, not the complete upstream player: release/noise
triggers and velocity curves are omitted. Use the score's velocity gain and
an envelope with a 150 ms release (as in the audition); there is no simulated
cabinet, string choking or legato transition. Extreme mapped keys transpose
beyond the nearest recorded pitch; they are not additional recordings.

Canopy Lights II uses this bass for anticipations, fifths and connecting notes.

An early sustain-window sanity check on one medium-strength take per recorded
pitch found the four lowest centres (MIDI 18–26) approximately 32–142 cents
sharp, and centres 29–69 within 18 cents. This does not certify every layer
or take. The map preserves upstream tuning; Canopy Lights II stays at MIDI
30 and above. See the November 10 composition note for the measurement method.
