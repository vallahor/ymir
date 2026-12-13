# UI layer between the server and both clients; build modes tui, gui, both

- Created: 2026-12-11
- Updated: 2026-12-11
- Verified: not yet

## Symptom

The TUI and the GUI each implement the same client logic, and a GUI build compiles parts it does not use.

## Cause

User decision 2026-12-11 after moving the GUI back into ymir.

## Fix

Design: ui <- layer -> server. One shared layer (wire client plus the state and logic both clients need) is used by the TUI and the GUI; the clients depend on the layer, never on each other. A GUI-only build does not compile the TUI; the TUI compiles only in TUI mode or TUI + GUI mode.
