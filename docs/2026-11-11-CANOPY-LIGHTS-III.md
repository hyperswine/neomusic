# Canopy Lights III · Where the Path Opens

**Kind:** implementation and composition record. Applies to commit `4d60c25`,
2026-11-11.
**Status:** passed acceptance on 2026-11-11, as confirmed by the owner after
listening and designated as NeoMusic's canonical example of sophisticated
arrangement.

## Form and arrangement

[Canopy Lights III](../examples/neomusic/canopy-lights-v3.neomusic) moves to
116 BPM in 4/4, opening in D major and modulating by a whole tone into E major
for the final refrain. It spans 36 bars (144 written beats, 74.483 seconds of
score; 79.435 seconds rendered with its 4-second `tail` and voice releases):

| Bars | Section | What happens |
|---|---|---|
| 1–4 | trailhead | fingerpicked nylon guitar (`pick` ostinato) over D–G–Bm7–A, with piano colour tones and bass entering on bars 3–4 |
| 5–12 | violin theme | solo violin enters with the pickup-driven A–B–D theme (`head`/`fall`/`reach`/`turn`), answered by `answer`/`curl`/`cad`/`air` |
| 13–16 | bass solo | violin and drums drop out; recorded electric bass carries a 4-bar melodic solo over nylon guitar and strings |
| 17–20 | ascent | violin climbs (`cresc 0.58 0.85`) over E–F#–G–A while drums re-enter on a crescendo |
| 21–28 | open sky | full ensemble chorus (`sky`/`wide`/`crest`/`sigh`/`flight`/`returning`/`home`), guitar switching to `chop` offbeat chords |
| 29–32 | whole-tone lift | `up 2` shifts the harmony and violin refrain up a whole tone into E major |
| 33–36 | landing | `dim 0.72 0.45` settles the violin and E-major refrain into a held final tonic |

Listen: [Canopy Lights III MP3](../examples/neomusic/audio/canopy-lights-v3.mp3).
Rendered audio lives in `output/canopy-lights-v3/full.wav`.

## Instrumentation and synthesis

Eight parts share the Jack Lyons Concert Hall impulse response (`wet 0.32`,
`predelay 0`), mastered at 44.1 kHz, 24-bit, `peak 0.8`, `tail 4`:

- **Lead and strings:** VSCO 2 CE solo violin (`vsco/solo-violin.sfz`, `gain 3.2`,
  `pan 0.09`, `send 0.38`) and VSCO 2 CE string section (`vsco/strings.sfz`) layered
  with an internal `silk` synth pad (`gain 0.065`: 3-voice unison saw detuned 9
  cents + triangle at `0.65`, slow 0.52 s attack, 0.14 Hz sine filter LFO).
- **Guitar and keys:** Meta fingerpicked nylon guitar (`acoustic/meta-nylon-finger.sfz`,
  `gain 2.6`, `pan -0.31`, `send 0.32`) and Salamander Grand Piano V3
  (`acoustic/salamander.sfz`, `gain 0.83`, `pan 0.24`, `send 0.35`).
- **Bass:** Fashionbass (`bass/fashionbass.sfz`, `gain 1.7`, `send 0.08`,
  low-passed at 3,400 Hz).
- **Kit:** Big Rusty Drums kick (`rock/kick.sfz`, `gain 1.35`, `pitch 36`),
  sidestick (`rock/sidestick.sfz`, `gain 1.7`, `pan 0.14`, `pitch 37`), and
  closed hi-hat (`rock/hat-closed.sfz`, `gain 0.43`, `pan -0.2`, `pitch 42`).

Each part uses an independent `humanize` seed (violin 7, bass 11, strings 19,
keys 23, guitar 31, kick 37, stick 41, hat 43). There is no conflicting tempo
writer.

## Mix diagnostics

```sh
cabal run neo-music -- check examples/neomusic/canopy-lights-v3.neomusic
cabal run neo-music -- analyze examples/neomusic/canopy-lights-v3.neomusic
```

- **Score check:** 1,040 notes, 74.483 seconds (`74.48275862068967 s`).
- **Rendered length:** 79.435 s, 44,100 Hz, stereo.
- **Premaster peak:** `5.84 dBFS` (`1.958890`) at `63.113220 s` (left channel),
  during the E-major modulated refrain (bars 29–32).
- **Mastered sample peak:** `-1.94 dBFS` (`0.800000`) at `63.113220 s` (left
  channel), with `-7.78 dB` normalization gain and `0` samples above full scale.
- **Mastered RMS:** `-20.79 dBFS`.
- **FFmpeg EBU R128:** integrated loudness **-17.2 LUFS** (threshold `-27.5 LUFS`),
  loudness range **7.8 LU** (`-23.1 LUFS` low to `-15.3 LUFS` high), true peak
  **-1.9 dBFS**.
- **Active candidates at the premaster peak (`63.113220 s`):** solo violin on
  C#6 (`1108.73 Hz`, vel `0.845`), nylon guitar chop chord B3–E4–G#4–D#5 (onset
  `63.109 s`, vel `0.816`), sustained strings + `silk` pad on the same voicing,
  bass overlapping G#2 release and C#3 attack (`63.110 s`), plus kick,
  sidestick, and hi-hat hits/tails.

Compared with [Canopy Lights II](2026-11-10-CANOPY-LIGHTS-II.md) (`-19.0 LUFS`,
`10.1 LU LRA`), version three sits 1.8 LU louder with a tighter `7.8 LU`
dynamic range, driven by the sustained E-major lift and denser guitar/strings
voicings.
