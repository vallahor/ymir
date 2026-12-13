# Restart is zig build restart, after the subagents end

- Created: 2026-12-09
- Updated: 2026-12-09
- Verified: not yet

## Symptom

Main told the user to restart with .ymir/local/runs/restart.command.

## Cause

restart.command is gone; the restart is a build step now.

## Fix

Tell the user to run `zig build restart` (docs/gate.md) once the running subagent has ended and its work is merged. Never point to restart.command.
