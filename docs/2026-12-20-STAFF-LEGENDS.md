# Chord legends in the staff view

Kind: intent and implementation record for an addition in 1.x. Applies to the
code on main after the [staff dynamics](2026-12-20-STAFF-DYNAMICS.md). Issue:
none; added directly at the owner's request.

## Problem

The staff shows notes, not how to play them. A guitarist reading Canopy Lights
III sees stacked notes and has to work out the chord and a shape; a pianist
sees spread arpeggios. The owner asked for a legend at the bottom of the page
showing the chords a piece uses and how to finger them, per instrument, when
turned on, with every note's Neo step (the numbers under the notes) beside it.

## What changes

Only the LilyPond view, and only on request: `export staff --legend
NAME=KIND,...`, or `staffLegends` in `StaffOptions`. Without it every example
engraves byte-identically (checked on all 41).

## Rules

- **Which instrument.** NeoMusic does not know that `nylonS` is a guitar: the
  legend's kind is declared on the command line, not guessed from a sound.
  `chords` names chords and lists their steps; `guitar` adds a fret diagram;
  `piano` a keyboard. `rh+lh` reads two instruments as one part, and they must
  share step 0 so one set of numbers describes both.
- **What a chord is.** At each onset, every pitch of the part still sounding,
  where a note sounds for its written length times its gate, so `pedal` and
  `legato` arpeggios form their chord. Kept when it has three pitch classes or
  more, or is a bare fifth (power chords). The same pitch classes over the same
  bass are one chord, shown in the voicing first played, in order of first use.
- **Names.** The bass is the root when a quality fits there (triads, sixths,
  sevenths, suspensions, add9, ninths, elevenths, thirteenths, a few altered
  dominants; the fifth may be left out of four-note chords), else the first
  other pitch class that fits, written as a slash chord. Flats in flat keys.
  A set that fits nothing is shown as its note names rather than a guess.
- **Steps.** Every dotted key and every sounding string is labelled with its
  step from the instrument's 0, so the legend reads with the numbers under the
  notes.
- **Guitar shapes.** Standard tuning (E2 A2 D3 G3 B3 E4, sounding pitch). The
  written voicing is drawn when a hand can play it: each note on its own
  string, low to high, at most four fretted strings within a span of three
  frets, nothing above the 15th fret. Otherwise the most compact shape with the
  same pitch classes over the same bass, marked "another voicing" with the
  written steps under it, so the diagram never claims to be what was written.
- **Layout.** Each row of the legend is a separate top-level markup, so long
  legends break across pages.

## Alternatives tried

- LilyPond's `\fret-diagram`: its strings cannot carry labels, and its
  position label collided with dots. The legend draws its own fret diagram
  and keyboard with `\path`, `\filled-box` and `\draw-circle`.
- Treating Treeline's `rh+lh` as the piano part gave 54 chords, most of them a
  melody note over the accompaniment. `lh=piano` gives the harmony (36 chords
  over the study); joining stays available for block-chord parts.

## Not done

- Finger numbers (which finger plays which key or fret): a guess, not a fact,
  so left for a later round where it can be marked as a suggestion.
- Other tunings, capos and other fretted instruments; wind fingering charts.
