# A measurement shows the reference, Zig before and Zig after

- Created: 2026-11-25
- Updated: 2026-11-25
- Verified: not yet

## Symptom

Main reported a timing table with Zig before and Zig after and only a ratio to the reference.

## Cause

The lane measured the three binaries but the report dropped the reference column.

## Fix

User, 2026-11-25: every timing or output comparison reports three columns from the same run: the reference binary, Zig before the change, Zig after the change (median and min), plus after/reference and after/before. Zig against Zig alone is not a result.
