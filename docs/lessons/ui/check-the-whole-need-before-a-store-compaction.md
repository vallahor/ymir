# Check the whole need before a store compaction

- Created: 2026-12-18
- Updated: 2026-12-18
- Verified: not yet

## Symptom

A Levi scope table that ran out of spill space during compaction left some scopes pointing at moved data.

## Cause

The compaction copied spill regions into the other buffer one scope at a time and found the overflow after some scopes were rewritten.

## Fix

Count every live spill entry first and return `error.CapacityExceeded` before the first move; only then copy and swap buffers (`ui/ymui/levi/store.zig`). The conformance case `ScopeTable reclaims and compacts spill regions across churn` covers it.
