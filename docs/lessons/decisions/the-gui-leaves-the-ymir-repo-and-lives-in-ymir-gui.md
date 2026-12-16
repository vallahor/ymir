# The GUI leaves the ymir repo and lives in ../ymir-gui

- Created: 2026-12-10
- Updated: 2026-12-10
- Verified: not yet

## Symptom

Every ymir build, check, test and gate paid for the GUI: ui/gui, ui/app, the ymui GUI parts, goldens and headless captures.

## Cause

The GUI and the server shared one repo and one build.zig, although the wire is the sole contract between them.

## Fix

User 2026-12-10: move the GUI to its own repo at ../ymir-gui (binary ymir-gui). The ymir repo keeps the server, the TUI (binary ymir) and what the TUI needs; its build, check and gate never compile GUI code. The GUI talks to the server only through the wire. Supersedes the GUI part of the 12-10 binary decision.

Superseded for the desktop GUI by the-desktop-gui-is-rebuilt-in-rust-on-rune-in-gui.md (2026-12-16).
