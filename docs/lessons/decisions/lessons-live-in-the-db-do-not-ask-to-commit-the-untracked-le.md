# Lessons live in the db; do not ask to commit the untracked lesson files

- Created: 2026-12-06
- Updated: 2026-12-06
- Verified: not yet

## Symptom

Main asked twice whether to commit the untracked docs/lessons/decisions files.

## Cause

The user answered already: the lessons exist in the db; the files are not a pending decision.

## Fix

Never ask again about committing lesson or decision files. Leave the untracked lesson files as they are; lessons{} and the db are the record.
