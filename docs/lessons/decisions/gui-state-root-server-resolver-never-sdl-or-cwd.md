# GUI state root: server resolver, never SDL or cwd

- Created: 2026-11-23
- Updated: 2026-11-23
- Verified: not yet

## Symptom

Reference a0301b53d src/gui/app_state.odin:41-55 opens the GUI db via YMIR_STATE_DIR, then the headless folder, then SDL's pref path, then '.'; app_settings_file.odin:11 only describes ~/.ymir beside ymir.db.

## Cause

Two roots (SDL pref path vs ~/.ymir) and a '.' fallback can write ymir.db into the project.

## Fix

Deliberate Zig rule: headless always uses a private folder; interactive uses the server resolver (YMIR_STATE_DIR, else ~/.ymir, shared with server/src/platform/paths.zig). If none resolves: warn and run without saving. Never SDL's pref path, never the project dir or '.'.
