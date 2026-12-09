# edit result lists remaining uses of a removed identifier (approved trial, rejected after bench)

- Created: 2026-11-29
- Updated: 2026-11-29
- Verified: not yet

## Symptom

Bench v2 zig-r2: after an edit removed field s.pending the model spent 3 calls (grep + 2 adjacent reads) to find its remaining uses before the fix; v2 runs spread 9 to 17 calls.

## Cause

The edit result shows the change only; uses of a removed name elsewhere surface later through check/tests or extra searches.

## Fix

User 2026-11-29 approved ("sim"): the codemode edit result adds a bounded list of remaining uses (path:line: text) of identifiers that the edit removed. A model-visible difference from a0301b53d. Keep it only if a minimal bench shows fewer calls; else revert.

## Where

- `.ymir/local/runs/task-bench-v2/37413007.md`

## Result (2026-11-29)

Rejected. Bench `task-bench-v2/e68d9a97.md`: 2 v2 Zig runs, 15 and 14 calls (main 9 and 17), both pass.
No edit result showed "remaining uses of" in either run: the task never removes a used identifier.
The change is not merged; branch `ymir/yw_ec52f914f2554451` (TIP `e68d9a97`) stays as a record.
