# An incomplete tool batch does not run; the model sends it again

- Created: 2026-12-05
- Updated: 2026-12-05
- Verified: not yet

## Symptom

A model sometimes sends a broken tool batch: a call with no id or name, a repeated id, or a tool-use stop with no call.

## Cause

Branch ymir/yw_2b6e140dcc38c3f1 ran every assembled call (guessing ids and names). User 2026-12-05 left the choice to main ('do what is best').

## Fix

Keep main's rule: nothing of an incomplete batch runs; the model gets the reminder to send the whole batch again (server/src/agent/agent.zig Continuation.broken). Nothing guessed runs. The branch is in .ymir/local/archive bundles.
