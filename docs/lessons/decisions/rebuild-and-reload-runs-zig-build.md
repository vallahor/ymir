# Rebuild and reload runs zig build

- Created: 2026-12-01
- Updated: 2026-12-01
- Verified: not yet

## Symptom

F05: the reference Rebuild & reload runs build.sh in the background, then restarts the app in place (src/gui/app_rebuild.odin:106); the Zig GUI has no handler.

## Cause

User 2026-12-01: the command is `zig build`.

## Fix

Rebuild & reload (Cmd+Shift+R) runs `zig build` in the ymir source folder in the background, then restarts the app in place as the reference does.
