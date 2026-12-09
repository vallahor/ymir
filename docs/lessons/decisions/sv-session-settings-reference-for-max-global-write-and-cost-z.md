# SV session settings: reference for max, global write and cost; Zig for thinking level per request

- Created: 2026-12-02
- Updated: 2026-12-02
- Verified: not yet

## Symptom

Lane SV found four differences from the reference.

## Cause

User 2026-12-02: 'siga o que for melhor' on main's suggestion.

## Fix

(1) Keep the Zig behaviour: the thinking level is read on every request. (2) Accept 'max' as the reference does. (3) Global settings/write without YMIR_STATE_DB is refused as in the reference. (4) cost counts as the reference counts (no estimates or keepwarm in it).
