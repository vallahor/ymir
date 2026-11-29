# Where Zig does better, Zig stays; work outside the plan that does not improve ymir is set aside

- Created: 2026-11-29
- Updated: 2026-11-29
- Verified: not yet

## Symptom

Ledger lanes spent turns on rows only a test-only seam can reach, and a review asked to restore a reference wait text that tells the model to wait again although the runner now resumes the wait.

## Cause

Every better Zig behavior and every unreachable row waited for a user decision and stayed open work.

## Fix

User 2026-11-28: 'se o zig fizer melhor, segue com o zig; o que nao estiver nos planos e nao for deixar a ymir zig prior, deixe de lado por enquanto'. (1) Better Zig behavior or text stays: record it as an approved difference citing this decision, with both outputs. (2) Rows outside the plan that do not improve ymir Zig (test-only seams, fixture-only differences with no shipped route) are excluded as deferred, citing this decision, old evidence kept. Applied: codemode ledger rows 134, 135, 138, 139, 173, 176-179, 202, 204, 205, 208, 222; typed wait text (blocker 8).

## Where

- `docs/parity/ledger_codemode.tsv`
