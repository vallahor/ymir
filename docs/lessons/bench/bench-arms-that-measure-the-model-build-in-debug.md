# Bench arms that measure the model build in Debug

- Created: 2026-12-11
- Updated: 2026-12-11
- Verified: not yet

## Symptom

Bench arms were built ReleaseFast (10-12 min each) to measure model calls, cost and pass rate.

## Cause

tools/bench_arm.zig:139 hard-codes -Doptimize=ReleaseFast; the build mode does not change what the model does, only host speed.

## Fix

User 2026-12-11: when a bench measures the model (calls, cost, pass), build both arms in Debug (zig build -j1 --prefix DIR); ReleaseFast only for a host-speed bench. Both arms use the same mode.
