# Skills menu: GUI as the reference, TUI keeps /skill:NAME

- Created: 2026-11-22
- Updated: 2026-11-22
- Verified: not yet

## Symptom

Where skills appear for selection.

## Cause

User 2026-11-22: GUI follows the reference to go faster; TUI may keep /skill:NAME; GUI may get it later.

## Fix

GUI: skills in the reference's separate skills menu, not in the / menu. TUI: /skill:NAME rows in its / menu. One shared row source in ui/app with a per-client flag.
