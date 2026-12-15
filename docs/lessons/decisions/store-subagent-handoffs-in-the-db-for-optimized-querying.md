# Store subagent handoffs in the DB for optimized querying

- Created: 2026-12-15
- Updated: 2026-12-15
- Verified: not yet

## Symptom

Subagent handoff and design outputs were written to worktree-local files or referenced nonexistent handoff.md paths, causing Not_Exist errors, worktree cleanup data loss, and multi-turn spill-file thrashing.

## Cause

Handoff artifacts lived as scattered files or 4KB-truncated mail strings instead of structured DB records.

## Fix

Store subagent handoffs and structured reports in the DB so callers can query them directly and cleanly via query{} without worktree path drift or 4KB truncation.

## Where

- `server/src/subagent/tools.zig`
- `.agents/skills/reflect/SKILL.md`
