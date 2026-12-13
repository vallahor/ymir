# Dev loop: build and test fast, it is where we lose the most time

- Created: 2026-12-11
- Updated: 2026-12-11
- Verified: not yet

## Symptom

12-11: a lane ran the full test_server in a cold worktree cache (6-8 min); bench arms built ReleaseFast (10-12 min each) to measure the model.

## Cause

Briefs and tools default to the slow path: full suites in lanes, cold caches in new worktrees, ReleaseFast where Debug proves the same.

## Fix

User 12-11: each dev step uses the fastest form that proves the claim. Lanes: zig build check plus the -Dfilter tests of touched areas only; main runs the full suite once at integration. A new worktree starts warm (--cache-dir to a warm cache, or cp -cR of the main .zig-cache), never cold. Model benches: Debug arms; ReleaseFast only for host-speed benches and releases. One build at a time. Briefs name the exact checks and say 'no other test runs'.
