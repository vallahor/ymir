# Runner opens client ymir.db v4, not server.db v1

- Created: 2026-11-22
- Updated: 2026-11-22
- Verified: not yet

## Symptom

Store review: runner/process.zig:331 opens ymir.db v4; 13a:324-328,362-366 says server.db v1.

## Cause

Zig keeps one client/runner database.

## Fix

User decision 2026-11-22: keep opening ymir.db v4 in the runner. Ledger rows cite this user decision until 13a is updated by the doc owner. This does not cover the state_conformance.lua:156-162 blanket ignore of decision/decision_key; that stays a blocker.
