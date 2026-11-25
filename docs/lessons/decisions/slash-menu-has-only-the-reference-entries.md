# Slash menu has only the reference entries

- Created: 2026-11-22
- Updated: 2026-11-22
- Verified: not yet

## Symptom

Zig slash menu had local shortcuts settings, theme, grammars.

## Cause

Zig added local slash actions; the reference GUI lists only compact, btw, plan (app_mention.odin:338-356).

## Fix

User 2026-11-22 (a): remove the Zig-only slash shortcuts settings, theme and grammars from the GUI slash menu; settings opens from the gear. A test asserts that the prefixes /settings, /theme and /grammars give no local entry.
