# Typed wait result fields are an approved difference

- Created: 2026-11-28
- Updated: 2026-11-28
- Verified: not yet

## Symptom

The wait tool result gains typed fields that the reference has not.

## Cause

User's typed mail and wait design (2026-11-28): a wait is runner state and returns a typed result.

## Fix

User 2026-11-28 ~18:50: approved ("ok") the A3 wait result fields woke, matched, status, events, remaining_ms. No extension to other wait texts.

## Where

- `server/src/workers/db.zig`
