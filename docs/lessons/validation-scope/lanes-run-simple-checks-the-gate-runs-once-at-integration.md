# Lanes run simple checks; the gate runs once, at integration

- Created: 2026-11-28
- Updated: 2026-11-28
- Verified: not yet

## Symptom

Main asked every lane for the whole suite, ReleaseFast, three-binary timing, reference_tests, conformance, doc and ledger steps, then the integrator ran the same gate again. Lanes waited on disk and slots for checks that proved nothing new; the user had seen the same fault in the earlier project.

## Cause

Each incident added a permanent check to the stored lane rules, AGENTS.md and the zig-lang skill; no check was ever removed, and main pasted the whole rule block into every brief. AGENTS.md told lanes to run the whole suite before done{}.

## Fix

Lanes: zig build check, the -Dfilter tests of the areas they touched, zig fmt, the reference test red then green, and one probe only for a model-visible row whose test does not run the real route. The integrator runs the gate once per batch, in the integration worktree with HOME and TMPDIR outside any git repo. A new incident does not add a permanent step unless the user asks. AGENTS.md and the skill change in batch 3n.
