# Parent with live children must sleep, never exit done to main

- Created: 2026-12-06
- Updated: 2026-12-06
- Verified: not yet

## Symptom

Orchestrators call codemode wait{ids=...} which times out after 30-60s, then reply 'Waiting for X' and end their turn; actor.zig marks them .done, sends [ymir_worker completed] to main, and does not auto-wake them when a child finishes.

## Cause

Codemode wait{} (coordination.zig:2729) polls in-process instead of setting TurnEnd.wait (workers/tools.zig:4222). When the turn ends with plain text (.done), actor.zig:938 ends the run even with live_children > 0 and no done{}.

## Fix

User rule (2026-12-06): never allow this for workflows or subagents. A parent run with live children ending a turn without done{} must enter .sleeping (wait on child completion/mail) and auto-wake on child end or mail, never exit .done to main.

## Where

- `server/src/workers/actor.zig`
- `server/src/runner/coordination.zig`
- `server/src/workers/tools.zig`
