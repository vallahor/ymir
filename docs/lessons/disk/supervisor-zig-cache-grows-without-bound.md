# Supervisor .zig-cache grows without bound

- Created: 2026-11-22
- Updated: 2026-11-22
- Verified: not yet

## Symptom

NoSpaceLeft in worker builds; / at 98%

## Cause

the supervisor worktree's .zig-cache reached 12 GB over many gates; zig never prunes caches

## Fix

delete the supervisor worktree .zig-cache when idle or past 3 GB; delete zig-pkg in merged worker worktrees at cleanup
