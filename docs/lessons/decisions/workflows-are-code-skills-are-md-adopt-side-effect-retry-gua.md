# Workflows are code (Skills are .md); adopt side-effect retry guard, idempotency_key, revision pin, 4 KiB return cap, and phased Workflow UI

- Created: 2026-12-09
- Updated: 2026-12-09
- Verified: not yet

## Symptom

Workflow retries risk repeating side effects, orchestrators can launch duplicate workflows on retry/compaction, and workflow threads lack a phased progress opening block.

## Cause

server/src/workflow/runtime.zig lacks idempotency keys, revision pinning, side-effect retry guards, and compact result caps; UI lacks a phased WorkflowOpeningBlock.

## Fix

User 2026-12-09: keep workflows as executable code (Lua/native Zig) and skills as .md. Next workflow upgrades after current merges: (1) failed_after_side_effect retry guard with safe_to_repeat opt-in, (2) idempotency_key + workflow revision pinning, (3) saved/named project workflows, (4) compact <=4 KiB structured workflow return, and (5) phased WorkflowOpeningBlock in UI (phases N/M, clickable member rows with model/status/elapsed, collapsible script).

## Where

- `server/src/workflow/runtime.zig`
- `ui/app/pages/chat/subagents/subagent_activity.zig`
