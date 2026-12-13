# Remove a dropped surface; do not test that it is gone

- Created: 2026-12-09
- Updated: 2026-12-09
- Verified: not yet

## Symptom

A lane added an enum of removed codemode names and a guard test that refuses them.

## Cause

Main asked for a guard against removed names coming back.

## Fix

When a codemode form is removed, delete every occurrence from prompts, payloads, tests and goldens. Add no test, enum or refusal case for removed names: models do not write a form that is not in the prompt (user 12-09).
