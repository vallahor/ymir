# NM slice 3: worker names are normalized or inferred, never refused

- Created: 2026-12-05
- Updated: 2026-12-05
- Verified: not yet

## Symptom

start{name=} with a name outside the standard: normalize (A) or refuse (B) was open.

## Cause

User 2026-12-05 chose A.

## Fix

Normalize to the standard form, or infer a name from the task. Never block start{}. If no name can be inferred, start with a fallback name and say in the start result that the worker needs a name and that one later codemode call can rename it.
