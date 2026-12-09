# Edit miss shows the exact indentation of a unique span (approved difference)

- Created: 2026-11-28
- Updated: 2026-11-28
- Verified: not yet

## Symptom

F06: an edit whose oldText differs from the file only in indentation fails with no exact bytes.

## Cause

The model could not see the file's exact whitespace.

## Fix

User 2026-11-28 ~19:00: approved. The miss adds 'oldText (exact file bytes, Lua string): "..."' for a unique span. Commit 37658e6c.

## Where

- `docs/lessons/decisions/typed-wait-result-fields-are-an-approved-difference.md`
