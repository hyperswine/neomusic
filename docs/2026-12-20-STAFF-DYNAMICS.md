# Dynamic marks in the staff view

Kind: intent and implementation record for an addition in 1.x. Applies to the
code on main after the [staff tuplets](2026-12-20-STAFF-TUPLETS.md). Issue:
none; added directly at the owner's request.

## Problem

The staff view showed swells as "cresc." and "dim." but never said how loud a
passage is: a part written `vel 0.4 [...]` looked the same as one at full
strength. Dynamic marks on the staff were on the review backlog since
[2026-09-22](2026-09-22-NEOMUSIC-REVIEW.md) and are a 1.x addition in
[the release criteria](2026-12-14-V1-RELEASE-CRITERIA.md).

## What changes

Only the LilyPond view, and only on request: `export staff --dynamics`, or
`engraveWith StaffOptions {staffDynamics = True}` in Haskell. Letters (`\p`,
`\mf` ...) are added to notes; nothing else in the output moves, which was
checked on all 41 examples by removing the letters again and comparing byte
for byte. Without the option every example engraves byte-identically.

## Why opt-in

On by default, the letters change the staff view of existing scores, and the
1.x freeze (and `scripts/release check`, which hashes each example's staff
view) counts that as a major change. The owner chose an option instead, which
is a minor addition: version 1.0.2.0. Making it the default is a 2.0
question. The gate also had to learn that adding `[--dynamics]` to a usage
line removes nothing; RELEASE.md already said an optional flag is a minor
change.

## The rules

- **Letter from strength.** A note's attack strength maps to the letter whose
  usual MIDI velocity is nearest: ppp 16, pp 33, p 49, mp 64, mf 80, f 96,
  ff 112, fff 127, split halfway (MIDI exports strength as velocity
  `127 × strength`). Expression (`level`) stays the business of the existing
  cresc./dim. marks.
- **Per staff and bar, like a piano reduction.** A staff's dynamic in a bar is
  its strongest attack there, over every instrument on it. Softer notes inside
  a figure (a root at 0.85 and its fifth at 0.7) or under a melody are
  phrasing, not changes of dynamic. A letter is written on the first note and
  wherever the bar's dynamic changes.
- **Swells.** Notes in a cresc. or dim. don't count towards a bar's dynamic.
  The note that starts one shows its own starting letter if that differs from
  the last one written; the notes continuing it show none; the first bar after
  it shows where it arrived.
- **No letters for the default.** An instrument that never sets strength
  plays at 1 (fff); writing fff over every plain score would be noise, so its
  notes are left out. A part mixing default and set strengths does show fff
  where it plays at 1.
- **Humanizing isn't a dynamic.** `vary` softens notes by noise; the letter
  reads the noise at the top of its range, which is the strength as written,
  so a humanized score engraves exactly like the plain one (an existing test
  already demanded that of every view).
- **Voices.** The first voice carries the marks; a second voice marks only bars
  where the first plays nothing.

## Alternatives tried

- **A letter per instrument.** With several instruments sharing a staff voice
  (a 9-part arrangement on two staves) letters stacked and nobody could tell
  whose they were: Front Line got about 600 marks. Per staff, it gets 6.
- **A letter per note change.** Marked accent patterns as dynamics, roughly
  every second note in Last Train.
- **Accents for single loud notes.** Left out; a later round could add `->`
  for a note well above its bar's dynamic.
