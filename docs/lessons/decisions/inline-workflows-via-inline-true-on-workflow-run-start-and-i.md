# Inline workflows via inline=true on workflow.run/start and --- inline=true header

- Created: 2026-12-06
- Updated: 2026-12-06
- Verified: not yet

## Symptom

Per-call subagent{inline=true} barred orchestrator inline and left no way to run guarded deterministic workflows locally in main or across N simple tasks in parallel without spawning N*stages subagents.

## Cause

User design decision (2026-12-06) refining SURFACE inline mode.

## Fix

Closed enum ExecMode{subagents,inline_local,inline_background}: (1) workflow.run{...,inline=true} in main/orch runs locally without blocking, yielding each stage checklist+schema until deliver{} resumes the workflow; workflow.run without inline=true stays refused on main (C7). (2) workflow.start{...,inline=true} spawns 1 solo actor+worktree running all stages inline via deliver{} (N simple tasks in parallel, main free). (3) workflow.start{} default spawns subagents per stage. (4) `--- inline=true` header on a codemode block/workflow defaults inline=true; a stage may override inline=false.

## Where

- `.ymir/local/runs/yw_bc392494bd2dacbc/surface-design.md`
