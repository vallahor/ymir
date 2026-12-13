# Do not ask the model to drop code comments

- Created: 2026-12-11
- Updated: 2026-12-11
- Verified: not yet

## Symptom

Bench arm concise added 'no comment that restates the code or the task' to the edit description and cut output 22%

## Cause

User 2026-12-11: ymir is a coding agent that other people use; some users want comments

## Fix

Never cut comments through the prompt. Cut output with tool forms instead: results that print themselves, an insert form for edit, short anchors. A repo's own instructions decide comment style.
