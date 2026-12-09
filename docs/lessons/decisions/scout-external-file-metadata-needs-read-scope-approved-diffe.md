# Scout external file metadata needs read_scope (approved difference)

- Created: 2026-11-28
- Updated: 2026-11-28
- Verified: not yet

## Symptom

H216: the reference scout answers shallow metadata (name, size) of an external file without read_scope; Zig refuses 'external source requires read_scope'.

## Cause

Zig applies the read scope before any metadata of an external source.

## Fix

User 2026-11-28 ~19:00: keep the Zig refusal. Ledger row differs (approved). Tip c0f44907.

## Where

- `docs/parity/ledger_harness.tsv`
