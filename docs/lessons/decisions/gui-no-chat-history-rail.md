# GUI: no chat history rail

- Created: 2026-11-22
- Updated: 2026-11-22
- Verified: not yet

## Symptom

The Odin GUI has a rail that shows the chat history (src/gui/app_rail.odin).

## Cause

User decision 2026-11-22: the Zig GUI does not need it.

## Fix

Do not build the rail in ui/gui or ui/app. The guide's rail mentions (15-gui.md reduce_motion list) are out of scope.
