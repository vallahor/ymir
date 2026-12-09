# The project and the command are named only ymir

- Created: 2026-12-02
- Updated: 2026-12-02
- Verified: not yet

## Symptom

The Zig install wrapper was named ymir-zig.

## Cause

User 12-02: it must be only ymir, the project name; ymir zig and ymir odin are only spoken names to tell the two apart.

## Fix

Commands, wrappers, folders and texts use ymir (ymir, ymir-server, ymir-tui). Never ship a name with -zig or -odin.
