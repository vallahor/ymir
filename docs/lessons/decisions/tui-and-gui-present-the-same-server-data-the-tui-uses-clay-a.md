# TUI and GUI present the same server data; the TUI uses clay and ymui too

- Created: 2026-12-11
- Updated: 2026-12-11
- Verified: not yet

## Symptom

The TUI drew its screens by hand and could not compute layout for modals and similar views.

## Cause

User decision 2026-12-11 with the move of the GUI back into ymir.

## Fix

The TUI and the GUI have the same capacity to present server data through the shared ui layer (useful for plugins); the TUI shows only the essential, simpler and direct. The TUI also uses clay and ymui for layout and components, drawn to the terminal through libghostty, so it can draw modals and the like. clay and ymui stay free of SDL and GPU code; only the GUI holds its renderer.
