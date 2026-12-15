# Prompt and codemode priority order: CORRECTNESS > SPEED > TOKENS

- Created: 2026-12-15
- Updated: 2026-12-15
- Verified: not yet

## Symptom

Over-compressing the codemode prompt to save tokens dropped critical API details, workflow names, plan triggers, and reviewer rules, causing first-try model errors.

## Cause

Token reduction was prioritized over first-try accuracy and complete exposure of codemode capabilities.

## Fix

Follow strict priority CORRECTNESS > SPEED > TOKENS: the model must get edits, tasks (plan{}), workflows, and reviews right on the first try; optimize speed next, and tokens last without regressing correctness or speed.
