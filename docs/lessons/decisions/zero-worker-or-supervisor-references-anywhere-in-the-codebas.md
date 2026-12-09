# Zero worker or supervisor references anywhere in the codebase

- Created: 2026-12-09
- Updated: 2026-12-09
- Verified: not yet

## Symptom

Legacy terms 'worker' and 'supervisor' keep creeping back into server code, error messages, and tests.

## Cause

Old aliases and tests still reference retired 'worker'/'supervisor' names instead of the canonical roles (subagent, orchestrator, workflow, reviewer, specialist, oracle).

## Fix

User 2026-12-09: never add or keep references to 'worker' or 'supervisor' anywhere in code, errors, or tests. Use only canonical names: subagent, orchestrator, workflow, reviewer, specialist, oracle.

## Where

- `server/src/subagent/tools.zig`
- `server/src/subagent/run.zig`
