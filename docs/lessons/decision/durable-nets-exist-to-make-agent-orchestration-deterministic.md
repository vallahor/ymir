# Durable nets exist to make agent orchestration deterministic and controlled, not to save tokens

- Created: 2026-11-30
- Updated: 2026-11-30
- Verified: not yet

## Symptom

N0: only 2.8 % of orchestration context is pure wait/status turns; the user still wants nets.

## Cause

User 2026-11-30: orchestration is too loose and always breaks (merge loop ran in the main checkout, missing reference lines, forgotten gate files, quota stops, stalls).

## Fix

Priority: built-in orchestration nets (lane life cycle; batch integration gate -> ff-merge) whose guards enforce the rules the model forgets: worktree and branch check before a merge, every gate step 0, reference lines, one resume, stall and quota handling. The model starts workers (a net is a worker) and answers asks; the worker's strategy owns the order. N3 binds the worker/check/bash handlers to real routes first.
