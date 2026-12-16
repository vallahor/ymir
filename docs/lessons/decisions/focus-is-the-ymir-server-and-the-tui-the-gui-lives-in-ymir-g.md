# Focus is the ymir server and the TUI; the GUI lives in ../ymir-gui and gets no work now

- Created: 2026-12-10
- Updated: 2026-12-10
- Verified: not yet

## Symptom

Lanes and the queue still carried GUI work after the GUI split.

## Cause

The user can reach the UI from the current app and wants the core first.

## Fix

User 2026-12-10: focus 100% on ymir-server and ymir-tui. No GUI lanes, captures or GUI checks in the queue; ../ymir-gui only follows the wire when a server change breaks its build.

Superseded for the desktop GUI by the-desktop-gui-is-rebuilt-in-rust-on-rune-in-gui.md (2026-12-16).
