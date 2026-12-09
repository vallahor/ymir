# Zig behaviour that is better than the reference stays

- Created: 2026-12-02
- Updated: 2026-12-02
- Verified: not yet

## Symptom

Lanes copied reference behaviour (texts, limits, flows) even where the Zig ymir already did it better, or asked the user for each difference.

## Cause

The old rule was: only the user approves a difference from the reference.

## Fix

User 12-02: if the Zig ymir does something better, keep the Zig version, with or without a reference line. Follow the reference only where Zig does not do it better than the Odin ymir. A lane states "Zig better: <why>" in its report for each kept difference; main records it. Priority 12-02: Zig ymir + GUI 100% ready first; Windows may wait.
