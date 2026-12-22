# Switching sessions freezes GUI for seconds because finish_open calls session/read and settings/read which cold-spawn a runner

- Created: 2026-12-08
- Updated: 2026-12-08
- Verified: not yet

## Symptom

Clicking another session in the sidebar takes several seconds before showing the model or letting the user send a message (users expect to send immediately).

## Cause

host.zig only serves session/subscribe from SQLite without a runner; link.zig finish_open then calls session/read and settings/read synchronously on the GUI thread, hitting host.zig:1414 which cold-spawns a full ymir-server --run + provider backend before answering.

## Fix

Serve session/read and settings/read (or include persisted model/settings/stats in session/subscribe snapshot) directly from the session SQLite DB in host.zig when no live runner is running, so switching sessions shows the model and unlocks sending instantaneously (<20 ms) without blocking on a cold runner launch.

## Where

- `server/src/host/host.zig`
- `server/src/host/work.zig`
- `ui/app/services/link.zig`
