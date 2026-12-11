# The right panel has one tab strip: Diff and Terminal

- Created: 2026-12-04
- Updated: 2026-12-04
- Verified: not yet

## Symptom

The right panel drew two tab strips: Views | Terminal on top and Diff | Terminal 1 below.

## Cause

Panel views and terminal tabs were nested as two strips.

## Fix

User decision 2026-12-04: one strip only, with Diff and the terminal tabs. The top Views/Terminal strip must not exist. Also: the right-click edit menu opens at the pointer, in the prompt and in the terminal; the terminal takes Ctrl/Cmd+Backspace/Delete like the prompt.
