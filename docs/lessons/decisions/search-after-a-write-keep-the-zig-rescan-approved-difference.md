# Search after a write: keep the Zig rescan (approved difference from the reference)

- Created: 2026-11-27
- Updated: 2026-11-27
- Verified: not yet

## Symptom

Replay row W13 (zig-9f77-r2 call 7): after an edit that deletes map_entry from src/runner/runner.odin, the reference grep on fff still returns the 3 deleted lines (10 hits in 3 files); Zig returns 7 in 2 files, equal to the disk.

## Cause

The reference uses a watching fff index with no rescan after a write (src/harness/fff_search.odin:36-64), so it is stale right after an edit. Zig marks the write and rescans (harness.zig:278-286, search/backends.zig:479-519).

## Fix

User, 2026-11-27 00:25, answered "1" to main's two options: keep Zig as it is (rescan after a write, correct rows). W13 is an approved difference; no lane builds the stale behavior. In the replay, a call that differs only by rows of text deleted earlier in the same script is counted apart (like X1), not as a defect.
