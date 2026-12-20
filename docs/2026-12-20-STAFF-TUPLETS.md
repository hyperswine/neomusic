# Tuplets in the staff view

Kind: intent and implementation record for an addition in 1.x. Applies to the
code on main (after 1.0.1.0). Issue: none; added directly at the owner's request.

## Problem

`export staff` refused any rhythm off the 32nd-note grid with "tuplets are not
supported", although MIDI and audio play such rhythms exactly. A score with one
triplet could not be printed at all. Tuplets were on the review backlog since
[the 2026-09-22 review](2026-09-22-NEOMUSIC-REVIEW.md) and are listed as a 1.x
addition in [the release criteria](2026-12-14-V1-RELEASE-CRITERIA.md).

## What changes

The score language does not change: `[0 2 4]:1/3` already means three notes in
one beat. Only the staff view learns to write it, as `\tuplet 3/2 { c'8 d'8 e'8 }`.
Scores the staff view accepted before engrave byte-identically (checked on all
41 examples).

## How a tuplet is found

Per voice, every note boundary off the 32nd-note grid needs a tuplet window:
the shortest span of 1/4, 1/2, 1, 2 or 4 beats, aligned from the start of its
bar and inside the bar, such that

- no note crosses either edge of the span (rests are split freely);
- the boundaries inside divide the span into p equal parts with p odd and
  greater than 1, so the tuplet is p in the time of q, q the largest power of
  two below p (3:2, 5:4, 7:4, 9:8 ...);
- the written values, sounding values times p/q, land on the 32nd-note grid.

Windows chosen this way nest or are disjoint, so the outermost are kept. Inside
a window, values are spelled greedily from the tuplet's start: the longest
value that starts on its own unit, or for a note's last value on half of it
(`r8 c4`), tied as needed. Outside windows, spelling is unchanged.

A rhythm that fits no window still fails, now naming its beat: a 64th note, or
a piece that ends off the grid.

## Alternatives not taken

- **One tuplet per beat only.** Simpler, but quarter-note triplets (2 beats)
  and half-note triplets in 4/4 (4 beats) are common and would fail.
- **A written tuplet in the score language** (for example a `tuplet` word).
  The meaning is already exact in durations; a view-only change keeps the
  language and its 1.x freeze untouched.
- **Nested tuplets and tuplets across bar lines.** Rare in the music NeoMusic
  targets; they still fail explicitly.
