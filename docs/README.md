# docs/: a chronological record

Kind: index. Every document in this directory is named
`YYYY-MM-DD-NAME.md`, dated by the day it was first written, so a listing of
the directory is the timeline of the project's thinking. Older and newer pages
are not reconciled with each other: a page says what was true or intended when
it was written, and a later page may supersede it without the earlier one
being rewritten. When two pages disagree, the later date wins.

The repository [README](../README.md) and the [terra-bgm note](../pieces/terra-bgm/README.md) stay beside the code they describe.

## Living references

[REFERENCE](REFERENCE.md) is the one page kept current: every command, language construct and public Haskell module, with why each is the way it is. It is the only undated page here, and it is updated in place. Dated pages before 2026-12-14 write the command as `neo-music`, the 0.x name.

## Adding a page

Name it with today's date, add one line to the end of the list below, and say
near the top what kind of page it is and what state of the code it applies to.
Do not rename a page when it changes: its date is when it began, and the record
of what changed goes in dated sections inside it. Do not fold an older page
into a newer one to make them agree; write the newer one and point back.

Pages written before 2026-10-21 came from HaskPlayground, where they moved into docs/ on 2026-10-20; they keep the date already in their name, or else the date of their first commit.

## The record, oldest first

| date | page | what it is |
|---|---|---|
| 2026-09-12 | [NEOMUSIC-DESIGN](2026-09-12-NEOMUSIC-DESIGN.md) | Neo Music Notation and Neo Keyboard design document, draft v0.1 |
| 2026-09-12 | [NEOMUSIC-V1](2026-09-12-NEOMUSIC-V1.md) | the first playable NeoMusic implementation (`Seq`, `Part`, `Piece`); historical since 2026-10-12 |
| 2026-09-16 | [NEOMUSIC-V2](2026-09-16-NEOMUSIC-V2.md) | NeoMusic v2: velocity, synth voices, stereo mixing and reverb; historical since 2026-10-12 |
| 2026-09-22 | [NEOMUSIC-REVIEW](2026-09-22-NEOMUSIC-REVIEW.md) | review of v0.1, v1 and v2, and the proposal that led to `.neomusic` files and piano sheets |
| 2026-09-22 | [NEOMUSIC-LANGUAGE](2026-09-22-NEOMUSIC-LANGUAGE.md) | the current NeoMusic score language and `.neomusic` file guide: authoring, audio, MIDI, LilyPond |
| 2026-10-12 | [NEOMUSIC-CURVES](2026-10-12-NEOMUSIC-CURVES.md) | curves within a note; superseded 2026-10-13 by signals |
| 2026-10-12 | [NEOMUSIC-TIMEMAP](2026-10-12-NEOMUSIC-TIMEMAP.md) | time maps: one shared clock, tempo shapes and views |
| 2026-10-13 | [NEOMUSIC-PRELUDE](2026-10-13-NEOMUSIC-PRELUDE.md) | number parameters and a prelude: conveniences as definitions, not keywords |
| 2026-10-13 | [NEOMUSIC-SIGNALS](2026-10-13-NEOMUSIC-SIGNALS.md) | signals: one algebra for everything that varies over a note |
| 2026-10-14 | [NEOMUSIC-CYCLE](2026-10-14-NEOMUSIC-CYCLE.md) | tempo shapes as Ramp and Cycle |
| 2026-10-14 | [NEOMUSIC-HUMANIZE](2026-10-14-NEOMUSIC-HUMANIZE.md) | humanizing: timing and level variation per part |
| 2026-10-14 | [NEOMUSIC-PATCH](2026-10-14-NEOMUSIC-PATCH.md) | patches as modulation signals |
| 2026-10-14 | [NEOMUSIC-PHRASE](2026-10-14-NEOMUSIC-PHRASE.md) | phrase-level signals across notes |
| 2026-10-14 | [NEOMUSIC-SAMPLES](2026-10-14-NEOMUSIC-SAMPLES.md) | recorded sources (WAV, SFZ) and real rooms |
| 2026-10-14 | [NEOMUSIC-SOUNDS](2026-10-14-NEOMUSIC-SOUNDS.md) | sounds and mix defined in `.neomusic` files |
| 2026-10-14 | [NEOMUSIC-VOICE](2026-10-14-NEOMUSIC-VOICE.md) | voices as signal graphs: sources, shapers, mixing |
| 2026-10-21 | [NEOMUSIC-COMPOSITION](2026-10-21-NEOMUSIC-COMPOSITION.md) | plan and implementation record: strength, clocks, conductor ownership and pitch identity |
| 2026-10-21 | [NEOMUSIC-BUG-REVIEW](2026-10-21-NEOMUSIC-BUG-REVIEW.md) | follow-up fixes: held expression bounds, effective MIDI tempo and unit-ratio cents |
| 2026-10-22 | [NEOMUSIC-TEMPO-HOISTING](2026-10-22-NEOMUSIC-TEMPO-HOISTING.md) | prototype: tempo hoisted from any part, one ownership rule instead of three |
| 2026-10-24 | [NEOMUSIC-PIANO-AND-GUITARS](2026-10-24-NEOMUSIC-PIANO-AND-GUITARS.md) | intent: integrate Salamander piano and Meta nylon- and steel-string guitars |
| 2026-10-27 | [NEOMUSIC-ACOUSTIC-INSTRUMENTS](2026-10-27-NEOMUSIC-ACOUSTIC-INSTRUMENTS.md) | first Salamander and Meta guitar integration, setup, render evidence and remaining limits |
| 2026-10-27 | [LAST-TRAIN-BLUE-HOUR](2026-10-27-LAST-TRAIN-BLUE-HOUR.md) | original 72-bar J-pop/jazz acoustic trio, MP3 audition and score |
| 2026-10-29 | [NEOMUSIC-AUDITION](2026-10-29-NEOMUSIC-AUDITION.md) | audition pass on the recorded instruments: measurements, humanized examples, what still needs ears |
| 2026-10-29 | [EMBERFALL](2026-10-29-EMBERFALL.md) | a metal-orchestral minute: where the system stands after tempo hoisting and the audition |
| 2026-10-30 | [UNDERTOW](2026-10-30-UNDERTOW.md) | a downtempo piece blending synths into recorded instruments: techniques and measured blend depths |
| 2026-11-06 | [NEOMUSIC-DRUMS-DRIVE-ORCHESTRA](2026-11-06-NEOMUSIC-DRUMS-DRIVE-ORCHESTRA.md) | recorded drums (fixed, one-shot regions), high-gain guitar (`bus`, antialiased `drive`) and the whole VSCO 2 CE orchestra: design, measurements, three scores |
| 2026-11-07 | [CANOPY-LIGHTS](2026-11-07-CANOPY-LIGHTS.md) | a pastoral game-music piece (rolling harp ostinato, piano melody, music box, flute): the founding-goal test, measured balance and the final-chord peak lesson |
| 2026-11-10 | [CANOPY-LIGHTS-II](2026-11-10-CANOPY-LIGHTS-II.md) | accepted syncopated atmospheric J-pop arrangement, mix diagnostics, independent sample takes and recorded bass |
| 2026-11-11 | [CANOPY-LIGHTS-III](2026-11-11-CANOPY-LIGHTS-III.md) | canonical sophisticated arrangement: nylon guitar, solo violin, bass solo and whole-tone lift to E major, with mix diagnostics |
| 2026-11-18 | [TERRA-FRONT-LINE](2026-11-18-TERRA-FRONT-LINE.md) | Terra II soundtrack candidate: progressive electronic in B minor, 124 BPM, sixteenth-note bass against a treble arp, beat-synced ducking synth strings, violin, steel and nylon guitar, piano; exported as a seamless loop |
| 2026-11-27 | [SMT-SUITE](2026-11-27-SMT-SUITE.md) | SMT-inspired suite (`Ritual` and `Night Walk`) plus `releases`, `choke`/`mono strings`, `--loop`, and per-part `analyze` |
| 2026-12-01 | [RELEASE-1.0](2026-12-01-RELEASE-1.0.md) | proposed compatibility, installation and musical acceptance decisions, M1 trial findings and candidate rehearsal |
| 2026-12-14 | [V1-RELEASE-CRITERIA](2026-12-14-V1-RELEASE-CRITERIA.md) | what 1.0 freezes (scores, CLI, ten public modules), the exit criteria, and that changes after 1.0 start as GitHub issues |
| 2026-12-15 | [SCORE-LANGUAGE-NAMING-REVIEW](2026-12-15-SCORE-LANGUAGE-NAMING-REVIEW.md) | review of current score terms and more direct naming options |
| 2026-12-20 | [STAFF-TUPLETS](2026-12-20-STAFF-TUPLETS.md) | intent and record: the staff view writes triplets, quintuplets and other tuplets that fill a beat-aligned span |
| 2026-12-20 | [STAFF-DYNAMICS](2026-12-20-STAFF-DYNAMICS.md) | intent and record: dynamic letters on the staff, from attack strength, per staff and bar |
| 2026-12-20 | [STAFF-LEGENDS](2026-12-20-STAFF-LEGENDS.md) | intent and record: chord legends (names, guitar and piano diagrams, notes as steps) after the staff |
| 2026-12-20 | [VOICE-LINES](2026-12-20-VOICE-LINES.md) | intent and record (#41): words a score sings, with SoulX-Singer; Kokoro and SoulX-Singer trials measured |
| 2026-12-23 | [SINGER-SETUP](2026-12-23-SINGER-SETUP.md) | intent and record: `neomusic singer fetch`, and SoulX-Singer measured on the Apple GPU |
| 2026-12-25 | [An inspectable rendering plan for NeoMusic](2026-12-25-RENDER-PLAN-INTENT.md) | Share validated render stages across outputs and make reuse explainable. |
| 2026-12-28 | [NEOMUSIC-ARCHITECTURE-REVIEW](2026-12-28-NEOMUSIC-ARCHITECTURE-REVIEW.md) | Review of score/audio boundaries, bus identity, chokes, lyric round trips, render planning and resource costs. |
