# Diff header stays on a0301b53d; icons measured at 1x and 2x

- Created: 2026-11-22
- Updated: 2026-11-22
- Verified: not yet

## Symptom

A user screenshot of the reference showed 'feat v main v' while a0301b53d shows 'feat -> main v'.

## Cause

The screenshot's binary hash is unknown and app_panel.odin did not change after a0301b53d.

## Fix

Keep reference a0301b53d. 'feat' is a label; the separator is '->' in a wide Diff panel and the localized diff_vs text in a narrow one; then the base menu. No chevron on 'feat'. Icon checks run at density 1 (1920x1080) and 2: visible glyph size and centering inside its button, same logical panel width in both apps. No reference change, no full oracle redo.
