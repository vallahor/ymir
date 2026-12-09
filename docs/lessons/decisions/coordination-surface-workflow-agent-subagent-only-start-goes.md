# Coordination surface: workflow + agent + subagent only; start{} goes away

- Created: 2026-12-06
- Updated: 2026-12-06
- Verified: not yet

## Symptom

User 12-06: maybe remove start{} and keep only workflow.run{} or workflow.start{}, with run for the orchestrator; force models to use workflow + agent + subagents and remove everything else not needed.

## Cause

Many overlapping coordination calls (start, plan, close, worker, subagent.*, agent.*, workflow.*) let models pick ad-hoc routes; BUGS-1206 used start{} and no workflow.

## Fix

Target: one route. Models coordinate only with workflow (main: workflow.start{} async; orchestrator: workflow.run{} durable), agent.* (top-level: orchestrator, oracle, status, summarize) and subagent.* (verb starts + list/status/msg/cancel/wait). start{} and other redundant calls are removed, not aliased. A design lane inventories every coordination call, maps it to the new set or deletes it; model-visible text changes pass bench v4.
