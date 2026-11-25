# B4 cases 57-59 and the gate marker LOG field

- Created: 2026-11-22
- Updated: 2026-11-22
- Verified: not yet

## Symptom

Cases 57-59 used a fake pre-parsed test_run table; B4 said Zig writes no log file.

## Cause

test_run is eliminated in Zig; the runner writes a private spill log.

## Fix

Reference doc 03 §2.12 B4 commit c56297da0: cases 57-59 differ only for results derived from the fake test_run table. Zig parses a fixed raw log and asserts exit 1, a failed run, and failure records whose counts, names and frames match that log; keep the original scripts and other assertions; case 60 unchanged. Gate marker LOG is '-' even with a private spill log; case 59 asserts `@@ymir-gate 2 tests - tests` with spilling on. The whole-job bash result is unchanged.
