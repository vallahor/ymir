# Zig must be much faster than the best reference

- Created: 2026-11-25
- Updated: 2026-11-25
- Verified: not yet

## Symptom

Task bench: Zig 229 s against 114-209 s for the newest reference rows.

## Cause

User: the goal is to be much faster than the most optimized reference, since Zig has more performance capacity; with harness parity it should be much faster. Equal speed is not the target.

## Fix

Treat every serial tool-path cost the reference does not have (first call, per-call overhead, missing stream overlap) as a blocker for the bench claim; measure per call against a reference run of the same task.
