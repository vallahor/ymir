# Rename server/src/workers/ to server/src/subagent/ and migrate remaining worker occurrences

- Created: 2026-12-07
- Updated: 2026-12-07
- Verified: not yet

## Symptom

The coordination folder is still named server/src/workers/ and UI/wire still show worker terms (e.g. Unnamed worker, worker_tabs, workers/*) after SURFACE moved to subagent.*.

## Cause

server/src/agent/ already exists for the agent loop; workers/ kept its legacy name during S1-S5.

## Fix

After SURFACE S5 and COMMITMENTS S2 merge into main (before S6 starts): (1) rename server/src/workers/ -> server/src/subagent/, update all server/build/tools imports and user-visible labels (including workflow run.name fix); (2) rename UI files/symbols and migrate wire methods/events with conformance tests. Tracked in commitment #2.
