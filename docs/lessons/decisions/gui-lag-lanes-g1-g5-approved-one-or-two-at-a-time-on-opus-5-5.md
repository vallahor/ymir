# GUI lag lanes G1-G5 approved, one or two at a time, on opus 5.5 medium

- Created: 2026-12-11
- Updated: 2026-12-11
- Verified: not yet

## Symptom

Lesson 373 kept GUI work out of the queue while the GUI froze and lagged more than the old repository.

## Cause

The GUI lag audit (gui-lag-audit.md) found blocking wire calls, UI-thread decoding, per-glyph paint, redraw storms and retained memory.

## Fix

User 2026-12-11: do all GUI lag lanes G1-G5, one or two at a time, on claude-subscription/claude-opus-5-5 effort medium. Lanes work in a ymir-gui git worktree inside their ymir worktree (<W>/.gui) and build with zig build --fork=<W>.
