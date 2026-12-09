# A long tool call puts a worker in a 'long running' state that the loop checks without a model

- Created: 2026-11-30
- Updated: 2026-11-30
- Verified: not yet

## Symptom

A worker stuck inside one tool call (a hung test read, a bash wait loop, a wait on a slot) showed only 'working' or 'idle N min'; the reference does not call it a stall (actor_test.odin:370).

## Cause

User 2026-11-30: approved difference from the reference.

## Fix

After a tool call passes a time limit, the worker enters a 'long running' state with the tool, the command and the time. The loop itself checks it again and again with no model: the process and its children use CPU, the output or files grow, a wait has a named reason (slot, disk, lock). The status and the parent see the state and the latest check; the checks get more frequent with time. Only when the checks show no progress does the parent get the stalled notice with the evidence. A model is used only if the deterministic checks cannot decide.
