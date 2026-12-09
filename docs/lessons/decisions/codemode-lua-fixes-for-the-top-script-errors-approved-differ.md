# Codemode Lua fixes for the top script errors (approved difference)

- Created: 2026-11-28
- Updated: 2026-11-28
- Verified: not yet

## Symptom

Census 1128: expect in result options (53), generic-for reassignment (46), long literal hints (44), string literal method call (30), open delimiter names (52), string + (16).

## Cause

The reference evaluator refuses or gives poor errors for frequent model forms.

## Fix

User 2026-11-28 ~19:00: approved branch to bbfb3e10 (a78595db, c7eeae45, a40f24a6, 3b980872, 6c6b7257, bbfb3e10). '+' on strings stays an error with the '..' hint: Lua coerces numeric strings, so '1'+'2' is 3, and a concat fallback would give silent wrong results for digit strings (ids, counts); an error costs one retry.

## Where

- `.ymir/local/runs/analysis-1128/lua-causes.md`
