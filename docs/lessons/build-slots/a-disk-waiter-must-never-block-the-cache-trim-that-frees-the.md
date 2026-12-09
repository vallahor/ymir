# A disk waiter must never block the cache trim that frees the disk

- Created: 2026-11-30
- Updated: 2026-11-30
- Verified: not yet

## Symptom

11-30 23:00: three lanes idle 17 min; free disk 12.0 GiB under the 12.5 GiB floor; cache-trim.sh did not trim.

## Cause

cache-trim.sh trimmed only when it took 3 slots, or when it took fewer slots and the cache was idle. When disk waiters held all 3 slots, it took 0 slots, so the count with 'idle' was 1 word and no case matched: a circular wait.

## Fix

Trim whenever no zig process and no lane-cache test binary runs, whatever the slots (fixed 23:10, restarted as job b2; trimmed 40851 MiB). Any build-slot change must keep a test of the case 'all slots held by waiters'. In ymir Zig: the worker status must show a long resource wait as a wait with its reason, never as 'working'.
