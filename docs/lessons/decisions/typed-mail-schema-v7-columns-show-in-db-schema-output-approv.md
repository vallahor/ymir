# Typed mail schema v7 columns show in db schema output (approved difference)

- Created: 2026-11-28
- Updated: 2026-11-28
- Verified: not yet

## Symptom

codemode_parity registry/call/db/v1+schema: the mail schema line ends with kind, priority, run, status, exit, tip, verdict; the reference ends at failed.

## Cause

The user's typed mail design (2026-11-28) adds typed columns to mail in schema v7; db{schema=true} prints the real columns.

## Fix

User 2026-11-28 18:45: approved ("sim"). Keep the columns in the printed schema; the case is in tools/codemode_parity_known.jsonl. No extension to other schema differences.

## Where

- `tools/codemode_parity_known.jsonl`
- `server/src/workers/db.zig`
