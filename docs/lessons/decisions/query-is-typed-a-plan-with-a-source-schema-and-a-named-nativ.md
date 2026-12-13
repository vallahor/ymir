# query{} is typed: a plan with a source schema and a named native call, errors that carry the fixed call, labeled recovery

- Created: 2026-12-10
- Updated: 2026-12-10
- Verified: not yet

## Symptom

User 12-10: models must not get confused by query{} or lose a turn to it.

## Cause

Untyped arguments let unknown columns drop silently and errors repeat the failing call.

## Fix

Parse each query{} into a typed plan (Source enum, typed column schema, target native call shown as a via line). Errors name the valid set and give the corrected query{} with the model's args. Recover with labeled results: alias notes, fallback rows marked match=fallback, capped rows with more/qid, next backend when a native call fails. Never drop a filter silently. Tune each of these as a separate bench arm.

## Where

- `.ymir/local/runs/night-1209/design.md`
