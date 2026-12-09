# Workflows and agents clean their own residue; stored run data expires after 30 days by default

- Created: 2026-12-06
- Updated: 2026-12-06
- Verified: not yet

## Symptom

Cleanup depended on the orchestrator or main, and residue was left or blocked.

## Cause

No host-side cleanup step and no retention rule for run data.

## Fix

User 2026-12-06: after merge or abandon the host workflow removes worktree, branch and build folders itself, evidence first. A cleaned run can come back: workflow resume plus db rows rebuild it from branch or bundle. Stored run data expires, default 30 days, configurable; held items never auto-expire; a prune command. Fine-tune it by measurement. Then tune speed and workflow strategies by bench.
