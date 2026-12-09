# Keepwarm auto-rewait and notice/continue for waiting codemode blocks

- Created: 2026-12-09
- Updated: 2026-12-09
- Verified: not yet

## Symptom

When a codemode wait block times out, the server bounces back to the model which regenerates the exact same Lua script over and over, wasting tokens and latency.

## Cause

Wait timeouts return to the model without keeping the waiting block resumable or looping natively with keepwarm up to a threshold.

## Fix

User 2026-12-09: while a codemode block is waiting, keep it running natively with keepwarm up to a threshold and show a clear UI/wire status indicator that the wait block is running again; at the threshold, send a compact notice asking only for a minimal continue (re-running the saved waiting block without the model rewriting the code).

## Where

- `server/src/codemode/resume.zig`
- `server/src/codemode/codemode.zig`
- `server/src/runner/runner.zig`
