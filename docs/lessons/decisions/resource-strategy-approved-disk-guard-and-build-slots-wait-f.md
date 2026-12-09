# Resource strategy approved; disk guard and build slots wait for low load

- Created: 2026-12-03
- Updated: 2026-12-03
- Verified: not yet

## Symptom

Parallel lanes filled the disk; worktrees stay after merge; no native disk guard or build slot.

## Cause

User 2026-12-03 approved docs/resource-strategy.md (branch ymir/yw_76fd2a670d85f4e9, 26151b2d): disk guard, counted build slots shared by all workers, per-project cache dirs. Beyond the reference. User: wait, the machine is busy.

## Fix

Lane CU (build outputs never block cleanup, cleanup_artifacts.odin:10-13) runs first. Start disk guard (slice 1) and build slot (slice 2) lanes only after current lanes end and load allows; shared caches after a zig-pkg sharing test.
