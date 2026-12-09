# db per-call SQLite work limit is kept (approved difference)

- Created: 2026-11-28
- Updated: 2026-11-28
- Verified: not yet

## Symptom

C108: a 100M-step recursive CTE gives 'db failed' in Zig; the reference answers 'db ok' (deadline only, src/store/query.odin:121-127).

## Cause

Zig bounds SQLite work per call to protect the server.

## Fix

User 2026-11-28 ~19:00: keep the Zig bound. Tips f857534c, 6a4380e3.

## Where

- `.ymir/local/runs/yw_8967c27ab931cbc5/handoff.md`
