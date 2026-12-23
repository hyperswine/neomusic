# Voice lines: words a score sings

Kind: intent and implementation record for an addition in 1.x. Sung lines shipped
in 1.0.3.0, and the dated sections at the end record what changed since. Spoken
lines are not implemented. Issue: #41.

## Problem

A score can have every instrument but a voice. Getting words into a piece
means rendering the music, making the vocal in another tool and lining it up
by hand. Nothing in the score says what is sung: the staff can't show lyrics,
and a change of tempo or melody means redoing the vocal.

The owner wants a part where you write the words, fillers included ("ahh",
"ooh", "mmm"), and the renderer sings them at the notes' pitches and lengths.

## What was tried (20 December 2026)

Two engines were run on this Mac (M4, 16 GB) with the same melody, "Over the
hills and the harbour lights, we wait" at 84 BPM, and a filler phrase.

**Kokoro-82M as tuned speech** (Apache 2.0). Kokoro speaks the phrase and
reports each word's start and end; the WORLD vocoder stretches each word to
its note and replaces its pitch. Fast (about 8 times real time on the CPU)
and exactly on pitch, since the vocoder forces it, but it is speech with its
pitch replaced: held notes are a stretched slice of a spoken vowel. Fillers
are read, though their written length means little ("ahhh" gave three vowels,
"ahhhhhh" one).

**SoulX-Singer** ([code](https://github.com/Soul-AILab/SoulX-Singer),
[paper](https://arxiv.org/abs/2602.07803), Apache 2.0, 704M parameters).
A singing model trained on over 42,000 hours of aligned singing in Mandarin,
English and Cantonese. It sings from lyrics and notes ("score control") in the
voice of a short sung reference clip, with no training per voice. Measured:

- 20 of 21 notes within half a semitone of the written pitch; the one outside
  is a short "the" sliding up into its note, as a singer would.
- Each phrase exactly its written length.
- About 4 times slower than real time on the CPU (80 s for 22 s of audio).
- On PyTorch 2.2 (the version it pins) the model runs on the Apple GPU but its
  vocoder doesn't: the GPU backend can't multiply complex tensors, so it runs
  on the CPU.

The owner listened to both and chose SoulX-Singer: "a lot better and quite
close to what I want". Kokoro may still serve spoken lines (below).

## The model's input is close to a score

SoulX-Singer takes, per note: the word, its phonemes (ARPAbet with stress,
`en_M-AO1-R-N-IH0-NG`), a MIDI pitch, a length in seconds and a type: 1 a rest,
2 a new word, 3 the previous word held onto this note. That is almost exactly
what a score already knows once its tempo map is applied, so NeoMusic writes
the input directly; nothing is transcribed or guessed.

## Proposal

### In the score

```text
sound alto = sung "voices/alto"
instrument singer = alto gain 0.8 send 0.3 staff treble

singer: "ooh_ ahh__ the tree line in the morn-ing mmm" [7:2 9 12 11 9:2 7:1/2 9:1/2 11 9:1/2 7:1/2 4 4:2 2:2]
```

- **Words on a group.** A quoted string before a group gives the group's
  words. A quoted string is not a term today, so this changes no existing
  score and reserves no word.
- **Syllables to notes.** Words split at spaces and hyphens; each piece takes
  the next pitched note (rests take nothing). `_` holds the syllable before it
  onto one more note (type 3), as LilyPond's `__` extends a lyric. A
  hyphenated word's phonemes are split between its notes at vowels, each
  syllable one vowel with the consonants between going to the later syllable.
- **Counts must match.** If the syllables (with their holds) and the pitched
  notes differ in number, it is an error naming the part and bar. Never a
  silent best fit.
- **Fillers are words.** They're written like any other word. A small filler
  lexicon comes first, because a dictionary guesses badly: g2p_en reads "mmm"
  as "mem". Measured working: `mmm`/`mm` M, `hmm` HH M, `ooh` UW, `ahh` AA,
  `oh` OW. Elsewhere the CMU dictionary, then g2p_en's guess for unknown words.
- **Pitch comes from the notes.** The tuning must put the notes on the 12-EDO
  grid (as MIDI and the staff require), since the model takes MIDI pitches.
  A phrase with bends, glides or vibrato is sent with an F0 curve instead
  ("melody control", which the model also accepts) computed from the notes and
  their pitch signals, so what the score says about pitch is what is sung.
- **Strength and level** act on the sung audio like any source (`gain`
  envelopes, `vel`, `level`, cresc.), and the instrument's shapers, sends and
  reverb apply as usual.

### Voices

`sung "voices/alto"` names a voice folder, found like an SFZ map (next to the
score, then under each sample directory). It holds the reference clip and what
it sings, so the model knows the voice's notes and words:

- `voice.wav`: 5 to 15 seconds of the singer, dry.
- `voice.neomusic`: the clip's melody and words as a voice line, which NeoMusic
  turns into the reference's input the same way as a score's.

Writing the reference as a score keeps one format and avoids the upstream
transcription pipeline (vocal separation, ASR, note transcription), which
needs CUDA-only packages and whose output the authors advise correcting by
hand. The model's bundled English example becomes the first fetched voice.

### Rendering

- **One phrase at a time.** Each quoted group is a phrase, sent to the model
  whole so its phrasing is natural, and placed at its onset.
- **A separate runner.** The model is Python and PyTorch, as ffmpeg is a
  separate encoder: `neomusic render` calls a runner with a JSON request and
  gets a WAV back. `check` and every view work without it; `render` names what
  is missing when it isn't installed. Setting it up (a Python environment and
  2.8 GB of weights) is its own command, kept apart from `samples fetch`.
- **Deterministic renders.** The model draws unseeded noise, so the same
  phrase sings slightly differently each run. The runner seeds it from the
  request, and each phrase is cached under a hash of (engine version, weights,
  voice files, request). A render is then byte-identical, and editing one line
  synthesizes only that line again.
- **CPU by default** until the GPU path works (a newer PyTorch may fix the
  vocoder), with the device as a runner setting.

### Views

The staff writes the words under the notes (`\lyricsto`), MIDI gets lyric
meta events, and the numeric sheet shows each syllable. None of them run the
model.

### Spoken lines, later

Spoken words (`"mm, hold on"` said, not sung) fit the same shape with Kokoro
as the engine, but need a way to say "spoken" that reserves no word. Left for
a later page.

## Compatibility

Additive, a minor version in 1.x:

- The quoted string before a group is new syntax and reserves nothing.
- A new voice word (`sung`) is a word a sound can no longer be named
  (`a sound cannot be named ...`), so a score with `sound sung = ...` would stop
  parsing. Check the examples and pick a word no score uses; the release gate's
  score snapshot shows it if one does.
- No existing score's audio or views change.

## Alternatives

- **Kokoro as tuned speech:** tried; exact but speech-like, the owner chose
  SoulX-Singer. Kept in mind for spoken lines.
- **DiffSinger with OpenUtau voicebanks:** many voices, but the voicebanks
  are built for OpenUtau, English ones are few, licences vary per voicebank,
  and running them outside OpenUtau has no maintained command-line path.
- **VocalRender** (2026, 48 kHz from lyrics, MIDI and tempo): the weights'
  licence wasn't clear when checked.
- **Song generators** (ACE-Step, YuE): write whole songs from lyrics and style
  tags but don't follow a given melody, so a score can't drive them.
- **Per-note syllables** (`0"ah" 2"la"`): exact but tiring, and it breaks
  words apart, losing the phrase the model sings best from.

## Open questions

- How a word that ends a phrase on a consonant ("lights") should be timed:
  the model places consonants inside the note; singers often put them late.
- Whether breaths should be written (`<AP>` exists in the model's phone set).
- Languages: the model also sings Mandarin and Cantonese; a `lang` setting per
  voice would choose the phoneme front end.
- Running on the mini when this Mac is busy, since a long song takes minutes.

## Plan

1. Parser and checks: quoted words on a group, syllable and hold rules,
   errors. Views: lyrics on the staff, in MIDI and in the numeric sheet.
2. The request format and the runner, with seeding and the phrase cache.
3. `sung` voices: voice folders, the reference written as a score, the bundled
   English voice.
4. F0 for bends and vibrato (melody control); an example score.

## 2026-12-23: clip length, lead-in and cache keys

Voice lines shipped in 1.0.3.0. Singing a whole song with them (14 lines of
words, 106 words) showed the words were often hard to make out. Whisper
(large-v3-turbo) transcribed the singer's track of the finished song, and the
transcript was compared with the lyric:

| Version | Words misheard |
| --- | --- |
| Before these changes | 33 of 106 |
| Clip cut to its score, rests written before each line | 18 of 106 |
| These changes | 10 of 106 |

Each row is one take, so small differences mean little.

**The clip must match its score.** The model's bundled English example lasts
10.8 s, but its notes describe only 5.22 to 10.28 s, and the model does not
trim it. The singer heard other words under the reference notes. The demo's
recipe now cuts that passage, and NeoMusic refuses a voice folder whose
recording and score differ by more than one 20 ms model frame.

**The singer needs a moment before the first word.** The model's own examples
open with 0.13 to 0.31 s of silence. Without any, it starts at full voice and
the first consonant is lost, so each line now gets 0.24 s, added outside the
written notes. How much of that to hear was tested on 42 sung lines (318
words), by muting the same takes up to different points:

| Voice heard from | Words misheard |
| --- | --- |
| The beat | 40 of 318 |
| 0.1 s before the beat, fading in | 27 of 318 |
| The start of the lead-in | 26 of 318 |

Hearing all of it let two lines that open on a vowel start 0.14 to 0.17 s
early, so the voice fades in over the last 0.1 s.

**Cache keys cover what is sung, and seeds what is written.** A line's key now
includes the pitch curves the model is given: the phrase's after shaping, and
the reference voice's. Only melody control reads them, so a change there sings
only those lines again. The seed comes from the request alone, so two settings
can be compared on the same take.

Lines with a written glide, bend or vibrato are still the least clear: 7 of
their 29 words were misheard, against 3 of 77 in the others.

## 2026-12-23: shaping the written pitch

For a line with a glide, bend or vibrato, the model follows the pitch curve the
score writes, which is flat within a note and jumps between notes. The runner now
shapes that curve first (`humanize_f0_contour` in `scripts/voice-runner.py`):

- A jump of 50 cents or more is eased over 80 to 120 ms.
- The first note after a rest, if it lasts 0.24 s or more, starts 22 to 30 cents
  low and reaches its pitch within 80 ms.
- A steady note of 0.56 s or more gains vibrato after its first 0.26 s: 16 to 20
  cents deep, 5.1 to 5.5 times a second. A note whose pitch the score already
  moves gets none.

The reference voice's pitch, which only these lines use, now comes from its
recording, measured with `pyworld`, instead of from the notes of
`voice.neomusic`. A curve saved beside the recording as `voice.wav.f0.npy` is
used first, and the notes are the fallback.

Setting `NEOMUSIC_F0_HUMANIZE=0` turns both off. It exists to compare takes, so
the reference doesn't list it. Both ways sing from the same seeds.
