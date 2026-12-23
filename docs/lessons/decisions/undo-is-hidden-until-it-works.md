# The undo command is hidden until it works

- Created: 2026-12-22
- Updated: 2026-12-22
- Verified: not yet

## Symptom

The TUI offers `/undo`, and the runner always refuses it.

## Cause

The runner makes no file snapshot for each turn. Snapshots run only on checkpoint and rewind.

## Fix

User decision 2026-12-22: hide `/undo` now. A real undo is a separate feature.
