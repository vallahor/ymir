# The user's bench is the same-task agent run

- Created: 2026-11-25
- Updated: 2026-11-25
- Verified: not yet

## Symptom

User 2026-11-25: 'sem o sandbox igual nos do pi e claude code, eh apenas 1 run ... quero esse bench com opus 5.5 high pra ter uma nocao do andamento do ymir zig'. Main had been preparing only the speed bench (tools/bench.lua, now tools/bench.zig).

## Cause

For the user 'o bench' is the same-task run of docs/design/benchmark.md in the reference repo (redo commit bbed27b8; ymir against pi and Claude Code), with a real model.

## Fix

Run it once on the Zig server with claude-subscription/claude-opus-5-5 high and the sandbox off, private HOME with login only, report next to the recorded reference rows; implementation continues in parallel. The speed bench is a separate measurement.
