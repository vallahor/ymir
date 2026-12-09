# db{} refuses an unregistered copy of the project database, also the caller's own VACUUM copy

- Created: 2026-11-27
- Updated: 2026-11-27
- Verified: not yet

## Symptom

The pinned reference test src/agent_core/query_test.odin:322,337-338 reads a VACUUM INTO copy of the caller's own project DB placed outside .ymir and expects `id\nyw_a\nyw_b\n(2 rows)`. Zig main 8e6be849 and tip 2b0144f9 return `db: not a readable SQLite file of this project or checkout`.

## Cause

Zig cannot tell a copy of the caller's own DB from a copy of another project's DB. Allowing the copy reopened the read-policy hole found on 189d4a0c (review yw_0987a9f8de1c9ac8): a foreign project.db or planner.db copy became readable.

## Fix

User, 2026-11-27 about 17:35 ("siga com o que for melhor", option a): approved difference from the reference. Keep the refusal. Mark the pinned test as an approved difference in the store/codemode ledger with this decision; do not change its expected string. Registered DB files still read.

## Where

- `server/src/runner/db_read.zig`
