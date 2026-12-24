# An inspectable rendering plan for NeoMusic

Intent document for neomusic at `87d879a`, 25 December 2026. The changes below are proposed.

## Intent

Let a user find out which work a render requires before starting an expensive voice backend. A change to a file format should be able to reuse compatible upstream results. A change to a voice input must invalidate every dependent result.

The [CLI](../app/neomusic/Main.hs) prepares performances and calls [voice synthesis](../src/NeoMusic/Voice.hs) on multiple paths. [Audio](../src/NeoMusic/Audio.hs) already validates a timeline into a planned mix. Build on these boundaries.

## First change

Resolve a request into explicit stages for score evaluation, performance settings, voice preparation, timeline validation, mixing and output encoding. A stage identifies its inputs, dependencies, output format and required resources. Keep execution in a visible driver. Start with a printable plan and sharing within one invocation.

Preserve lead-in, ringing tails and context when selecting a section. Cutting a section before synthesis can change a phrase. Keep the current operation order until equivalence is demonstrated. Distinguish settings that affect voice preparation from those that affect only an encoder.

## Acceptance

Use a deterministic test runner to count backend calls. Request two compatible encodings and expect one upstream synthesis. Change lyrics, timing, model identity or reference material and require a fresh result. Change only the destination and reuse compatible work. Compare decoded duration, window boundaries and the pre-encoding samples with the existing path. An incomplete or failed stage must never become a valid cached result.

## Open decisions

Which backend versions and settings are reproducible enough for cross-run reuse? How should users inspect and clear private voice intermediates? Defer persistent storage and remote scheduling until identity, retention and cancellation rules are explicit.
