# Reference texts that contain the word Odin are emitted as they are

- Created: 2026-11-25
- Updated: 2026-11-25
- Verified: not yet

## Symptom

The scout inventory prints 'candidate backend: Odin guarded scan' and a retrieval backend label 'odin'; the repo rule forbids the word in code.

## Cause

Two rules meet: model-visible text is byte-equal to a0301b53d (lessons 13, 54) and code must not name the other project.

## Fix

Main decision 2026-11-25 (user may veto): model-visible text keeps the reference bytes, as named constants with a comment that it is a parity-fixed label. Identifiers, descriptive comments, test names and commits still never name the other project.
