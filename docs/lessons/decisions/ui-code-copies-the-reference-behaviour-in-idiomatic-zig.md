# UI code copies the reference behaviour in idiomatic Zig

- Created: 2026-11-22
- Updated: 2026-11-22
- Verified: not yet

## Symptom

Copied GUI code compares strings everywhere.

## Cause

User 2026-11-22: copy everything, but write idiomatic Zig as the zig-lang skill says.

## Fix

Parse text once at the edge (script line, wire JSON, settings) into enums, tagged unions and typed u32 indices; pass and switch on them. No std.mem.eql dispatch or string ids inside the GUI/TUI/app; text only where shown, logged or encoded. MultiArrayList, limits, named error sets.
