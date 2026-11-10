# Canopy Lights: a pastoral game-music piece, and what writing it surfaced

**Kind:** piece note and composition test. Written 2026-11-07 against the
tree after 2026-11-06 (the `bus`/drums/orchestra round, commit `492e16a`).
**Status:** composed, checked, rendered, measured and balanced; **not yet
judged by ear** - the owner listens before any acceptance goes in the README.

## The brief

One of NeoMusic's founding goals was expressive end-to-end writing of
pastoral game music: a unique melody over a rolling background that spans
bass and treble, in the family of the MapleStory forest themes ("Above the
Treetops"). This piece is the test of that goal. It is an original melody,
not a copy: D major, 3/4, 92, forty bars - intro 4, A 8, A' 8, B 8, A'' 8,
coda 4.

- **The rolling background** is one harp ostinato, six eighths a bar, each
  bar climbing one chord from its low root (D2 on the low bars) to its top
  colour note (A5 on the high ones). A low roll and a high roll alternate,
  so the light keeps rising and settling across two octaves.
- **The melody** is Salamander piano, stated three times: a phrase rising to
  F#5, an answer that climbs a step to G5, and a reprise that takes the
  second half of the answer. The VSCO glockenspiel doubles it an octave up
  (a music box), and a flute carries a new lullaby through B while the
  piano rests. Strings and cellos hold the harmony and the ground.

Everything is recorded (Salamander, VSCO 2 CE harp/glockenspiel/strings/
cellos/flute) in the Jack Lyons concert hall, `wet 0.45`. Score:
`examples/neomusic/canopy-lights.neomusic`; renders under
`output/canopy-lights/`.

## The language did the job

The piece is built from nothing the engine did not already have. The
ostinato is ten two-bar bindings; the melodies are four phrase bindings
recombined (`melA3` is the first half of the first phrase and the second
half of the second); harmony and roots are chord and step bindings. One
tempo writer exists in the whole piece - the piano's own last two bars,
`rit 0.85 [_:3 hold 2 [(2 6 9 14):3]]`, a ritardando into a fermata on the
final chord, written where the music it slows belongs. `check` passed on
the first version that reached the end of the file; 512 notes, 80.8 s.

Three small frictions, none of them new and all documented:

- Statements occupy one line, so four harmony bindings cannot share a line.
- A chord literal's parentheses take only step atoms: a binding that is a
  chord must be used as `(the binding):d`... which is written without the
  inner parentheses, `hD:3`, and a number binding as a note likewise reads
  `rD:3`, not `(rD):3`. The first drafts of both part lines failed the
  parser on exactly this.
- `peak 0.8` normalizes down only, and scaling every part's gain by the
  same factor is a no-op once the mix peaks above 0.8: the peak rule
  divides it back out. Level lives in the balance between parts, not in
  the absolute gains.

## Measured balance

Each part rendered alone (headers, sounds and its one statement), EBU R128
integrated, at the final gains:

| part | gain | solo LUFS |
|---|---|---|
| piano | 2.4 | -17.6 |
| flute (B only) | 0.55 | -17.7 |
| strings | 0.65 | -18.6 |
| cello | 0.6 | -18.7 |
| harp | 1.7 | -19.3 |
| glock | 0.4 | -20.7 |

The melody leads, the flute takes its solo at the piano's own level, the
harp rolls just behind as the bed (it is the co-star, as in the pieces
this one honours), the sustained strings and cellos sit under both, the
music box behind everything. The full mix integrates at **-18.0 LUFS,
LRA 9.6** - the same master level as Undertow (-18.1).

One measurement is worth recording. The first render's single largest
transient was the final chord: harp (seven notes), piano (four), strings,
cello and the glock's last ping all attack at one beat at full strength, a
mono peak 6.8 dB above anything else in the piece, and the peak normalizer
pulled the whole mix down for that one instant (the mix integrated at
-23.0 LUFS and stayed there no matter how the gains moved). Giving the
ending's notes lower velocities - the last chord dies away, as endings do -
raised the whole piece 5 dB. The lesson generalizes: in a mix normalized
by peak, the loudest instant is found by scanning for the maximum-sample
moment and asking which notes stack there, and an ending written at the
same strength as the rest of the piece sets the level of everything.

## Open

- The listening verdict: the owner has not yet heard it. The score, the
  WAV, MP3, MIDI, numeric sheet and a LilyPond PDF (two pages, compiled)
  are in place for it.
- The B section's flute tune was written for the flute's low register
  (E4 to D5); whether its slight `vibrato 0.05` reads well is an ear
  question.
- The glockenspiel doubles at a fixed gain with no spread; a wider stereo
  placement or an echo of the last note of each phrase might be tried after
  listening.

## 2026-11-10 follow-up

The original score is preserved and now has a shareable
[MP3](../examples/neomusic/audio/canopy-lights.mp3), freshly rendered with
independent instrument sample takes. A syncopated 4/4 second arrangement and
new analysis tooling are documented in [Canopy Lights II](2026-11-10-CANOPY-LIGHTS-II.md).
On 2026-11-10 the owner confirmed that version two passes acceptance and is
among NeoMusic's better-sounding tracks currently. That verdict applies to
version two; no separate acceptance verdict was given for this original.

Correction to the normalization discussion above: the implementation scales
both upward and downward to `peak`. Uniform gain scaling cancels whenever
normalization is enabled. Independently normalized solo LUFS figures do not
establish relative level within the full mix. Today's full-mix analysis does
reproduce -18.0 LUFS and LRA 9.6; the peak is at 56.124 seconds, not the ending.
