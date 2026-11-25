# Zig-only db objects kept as approved differences

- Created: 2026-11-22
- Updated: 2026-11-22
- Verified: not yet

## Symptom

Schema-equality rule vs four Zig-only objects.

## Cause

parity-store found user_bypass, backlog, backlog_project, trusted_host absent in the reference schema.

## Fix

User 2026-11-22 (a): keep session.db user_bypass (test: !! audit row written before process start), planner.db backlog (project answers survive a new session), planner.db index backlog_project (covers (project,state,id) in order; an index, not a table), trust.db trusted_host (trust for one root grants none to another). Reference doc 13a commit 1cae30aad. Ledger: approved differences, not verified. No extension to other diffs or user_version. Keep ui-c3, p6-text.
