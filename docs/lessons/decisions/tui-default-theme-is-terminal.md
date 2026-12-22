# TUI default theme is terminal

- Created: 2026-11-22
- Updated: 2026-12-22
- Verified: not yet

## Symptom

Which theme does the TUI start with?

## Cause

User wants the simple pi / Claude Code look that inherits the terminal palette.

## Fix

User decision 2026-11-22: TUI default = `terminal` preset (default fg/bg, ANSI 16, reverse video for selection). GUI default stays the current look. Other themes (Targino, Catppuccin, ...) stay selectable.

Confirmed by the user on 2026-12-22.
