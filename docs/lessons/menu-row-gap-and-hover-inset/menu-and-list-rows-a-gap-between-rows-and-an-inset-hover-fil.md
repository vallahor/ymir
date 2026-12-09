# Menu and list rows: a gap between rows and an inset hover fill

- Created: 2026-12-05
- Updated: 2026-12-05
- Verified: not yet

## Symptom

User asked several times (2026-12-05 screenshots: Skills popover rows, Diff source menu): row fills touch each other and the popover edge; the UI audit did not list it.

## Cause

Each menu or list draws its own full-width row fill with no row gap token.

## Fix

One kit rule: a row gap between list and menu rows and a hover/selected fill inset as a rounded box inside the row; a kit test asserts the gap and the inset; the UI audit checklist includes it.
