# Prompt editing: Cmd/Ctrl+Backspace deletes a sub-word; Alt+Backspace deletes to the line start

- Created: 2026-11-22
- Updated: 2026-11-22
- Verified: not yet

## Symptom

Which unit each delete key removes in the prompt.

## Cause

User decision 2026-11-22.

## Fix

Cmd (macOS) or Ctrl (Linux, Windows)+Backspace/Delete: to the sub-word boundary (camelCase hump, snake_case part, symbol run, spaces); Cmd/Ctrl+Left/Right move the same. Alt+Backspace/Delete: to the line start/end; Alt+Left/Right: line start/end.
