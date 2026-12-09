# Codemode description says + is only for numbers (approved difference)

- Created: 2026-11-28
- Updated: 2026-11-28
- Verified: not yet

## Symptom

Census 1128: 16 scripts used + on strings although the description said '.. joins text'.

## Cause

The line tells what .. does but not that + is not for text.

## Fix

User 2026-11-28 19:20: approved. The Lua line reads '.. joins text (+ is only for numbers; tostring(v) for a boolean or nil)'. Keep it only if the bench shows fewer string + errors; otherwise revert to the reference text.

## Where

- `server/src/codemode/description.zig`
