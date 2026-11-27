# Terra II · Front Line

**Kind:** composition and implementation record. 2026-11-18.
**Status:** written and measured. Verdict 2026-11-27 (last section): acceptable, but not quite
the feeling the owner wanted. The second version is Terra II's `main`, on trial.

The brief: a soundtrack for Terra II in the line of the Canopy Lights pieces but electronic and
progressive, a strong bassline set against the treble, with synth strings, violin, guitar and
piano used in a more interesting way than a pad under a melody.

[Front Line](../examples/neomusic/terra-front-line.neomusic) · [loop MP3](../examples/neomusic/audio/terra-front-line.mp3)

## Form

B minor, 4/4, 124 BPM, 60 bars, 116.129 s. Built to loop: the last two bars have the texture of
the first four (arp, pad, hats, no bass), so the end leads back into the opening.

| Bars | Section | What happens |
|---|---|---|
| 1–8 | signal | sixteenth-note arp and a ducking synth-string pad open from nothing; held bass from bar 5; hats enter |
| 9–16 | engine | the sixteenth-note bassline, kick on every beat, off-beat open hats, piano stabs off the beat |
| 17–24 | theme | solo violin states the theme over picked steel guitar, real strings and the pad; snare on 2 and 4 |
| 25–28 | build | iv–VI–VII–V7 (Em G A F#7), violin rising to A#, snare roll from quarters to thirty-seconds, noise riser, the kick drops for the last two beats |
| 29–36 | front | VI–VII–v–i (G A F#m Bm): the bass changes to a heavier `stride` figure with a sub under it, violin an octave up, guitar chops, piano stabs and strings an octave up |
| 37–44 | lift | the same a whole tone up (C# minor), violin to G#6 |
| 45–52 | clearing | no drums: piano figure in the treble, fingerpicked nylon guitar, strings, violin in long notes over held bass |
| 53–60 | return | bassline, arp and kick come back, then thin out: no kick or bass in the last two bars |

Harmony: the verse is i–VI–III–VII (Bm G D A). The violin theme starts off the beat and uses the
sixth and the leading tone against the arp's chord tones. The front's progression ends each
cycle on a minor v, so the tonic arrives without a dominant: the progressive-house way of
keeping a loop moving.

## Sounds

- **Bass (`growl`):** two saws 12 cents apart with a sine an octave down, and a short filter
  envelope on every note so each sixteenth has a click of brightness. **Sub (`deep`):** the
  `subBass` preset, playing roots under the front and the clearing only.
- **Arp (`spark`):** three detuned saws and a square an octave up, the filter closing in about a
  sixteenth. Its four-note figures sit between D5 and B5: the treble the bass is set against.
- **Synth strings (`wall`):** the `supersaw` preset with a slow filter swell and its amplitude
  multiplied by `0.62 + 0.38 * lfo saw 2.0666667`. The LFO runs at the beat (124/60 Hz) from each
  note's start and every chord starts on a beat, so the pad ducks with the kick: sidechain
  pumping without a sidechain.
- **Riser (`rise`):** noise with its cutoff and level climbing over the four build bars.
- **Recorded:** VSCO solo violin and string section, Meta steel guitar (picked) and nylon guitar
  (fingered), Salamander grand piano; Big Rusty Drums kick, snare, closed and open hats, crash.
- Jack Lyons Concert Hall impulse response, `wet 0.26`; master `peak 0.85`, `tail 1`.

## Measurements

```sh
neo-music check examples/neomusic/terra-front-line.neomusic     # 3,887 notes, 116.129 s
neo-music render examples/neomusic/terra-front-line.neomusic -o output/terra-front-line/full.wav
```

Loudness by section (EBU R128 integrated):

| signal | engine | theme | build | front | lift | clearing | return |
|---:|---:|---:|---:|---:|---:|---:|---:|
| −25.8 | −19.4 | −16.8 | −16.0 | −13.7 | −14.1 | −19.4 | −21.4 |

These are from the first render. After the band rebalance below, the whole loop is −16.6 LUFS
integrated with an 11.1 LU loudness range and a −1.4 dBFS peak.

Band balance in the front (mean level per band). The first render's sub was 3 dB above the
mids and buried the treble. The sub octave moved out of the bass patch into `sub` at a lower
gain, the arp and hats came up, and the held bass under the intro and clearing came down:

| | <90 Hz | 90–250 | 250–2k | 2k–8k | >8k |
|---|---:|---:|---:|---:|---:|
| first render | −17.5 | −22.2 | −20.7 | −28.4 | −41.6 |
| final | −20.6 | −22.3 | −19.9 | −27.5 | −40.4 |
| Canopy Lights III (whole) | −35.9 | −28.9 | −22.5 | −29.9 | −43.7 |

The treble stands about 7.5 dB under the mids, as in Canopy Lights III. The low end is about
15 dB stronger, which is the brief.

## The loop export

The game loops the whole file, so the file is exactly 60 bars. The render's 5.5 s of reverb and
release past the last bar are mixed onto its start rather than cut off:

```sh
T=116.12903226
ffmpeg -i full.wav -filter_complex "[0:a]asplit=2[a][b];[a]atrim=0:$T,asetpts=PTS-STARTPTS[h];\
[b]atrim=start=$T,asetpts=PTS-STARTPTS,apad[t];[h][t]amix=inputs=2:normalize=0:duration=first[m]" \
  -map "[m]" -c:a pcm_s16le loop.wav
```

The first version of the ending kept the bassline to the end, and the seam fell 6 dB. With no
bass in the last two bars, the last second and the first second of the loop are within 0.6 dB
(−34.4 and −33.8 dB mean).

## Not checked

Nobody has listened to it. Everything above is measured, and the arrangement choices are mine.
Like the earlier pieces, it should be judged by ear before Terra II switches to it.

## Second version, 2026-11-18: a JRPG melody, a deeper opening, syncopation and brass

The owner asked for a more interesting core melody, in the manner of a JRPG theme; a deeper and
richer opening; syncopated elements; and something bolder and more filling.

**Melody.** All three violin lines are new.
- *Theme (bars 17–24):* a leaping arpeggio from B4 to B5 off the beat, a dotted turn, then the
  major seventh (G#5) held across the bar over A. The answer repeats the shape an octave higher
  to F#6.
- *Build (25–28):* a step higher each bar, ending on the arpeggio of F#7 (A#–C#–E–F#) into the
  front.
- *Hook (29–36):* syncopated, with its long notes landing between beats: D6 held, a B, then D–E–F#
  rising into a held C#6, falling through the tonic's fifth to B5. It is stated twice with a
  higher second half, then a whole tone up in the lift.
- *Opening:* the glockenspiel plays the first half of the hook, an octave up, in bars 5–8, so the
  tune is heard before it arrives.

**Opening (bars 1–8).** A gong under bar 1; cellos (octave and fifth) and basses (root) swelling
from the first beat; the sub as a drone; low piano octaves with a high note on each chord; a
timpani roll rising through bars 5–8. VSCO's cellos have no samples below D2, so the roots are
the basses'. Bars 1–8 used to start empty below 250 Hz. They now carry bass and sub at the
level of the mids from the first second.

**Syncopation.** Spiccato cellos play a 3–3–2 figure (dotted eighth, dotted eighth, eighth,
twice a bar) on root and fifth from the engine through the lift. It sits against the bass's
sixteenths and the kick on every beat.

**Bold and filling.** Horns hold chords under the second half of the theme and swell through
the build. In the front they double the hook an octave down. In the lift, trumpets take it an
octave down and the horns two octaves down, both a whole tone up: a fanfare under the violin.
The low strings play through the build and the front.

Measured after the change (the lead, arp and hats were raised after the first render because
the new mid-range layers had pushed the treble to 10 dB under the mids):

| | LUFS | <90 Hz | 90–250 | 250–2k | 2k–8k |
|---|---:|---:|---:|---:|---:|
| signal (1–8) | −24.1 | −31.1 | −30.4 | −30.9 | −41.6 |
| theme (17–24) | −17.4 | −26.6 | −26.0 | −23.5 | −30.3 |
| front (29–36) | −14.3 | −23.0 | −22.0 | −20.1 | −29.1 |
| lift (37–44) | −13.9 | −23.3 | −22.2 | −19.5 | −28.3 |
| clearing (45–52) | −20.2 | −28.0 | −26.8 | −26.1 | −40.0 |

Whole loop: −17.2 LUFS, 11.2 LU loudness range, −1.4 dBFS peak; 4,534 notes. At the seam the
first second is 3 dB above the last: that is the gong, an accent where the loop starts again.
Still not listened to by anyone but the owner.

## Verdict, 2026-11-27

The owner listened and finds it acceptable, but not quite the feeling wanted: it is "kind of
getting there but not quite" the line being aimed at, which is closer to a Shin Megami Tensei
soundtrack. So it stays a candidate rather than the model to follow. The follow-up pieces
built to that brief are recorded in `2026-11-27-SMT-SUITE.md`.

Where it stands, correcting the status above as first written: the second version has been in
Terra II's `main` since 2026-11-18 (`ca41f8d`, "Front Line, second version"), wired in as
`models/music/Front_Line.mp3` and byte-identical to the MP3 in this repository. There is no
`front-line-music` branch; the trial is on `main`.
