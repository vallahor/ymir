# SURFACE constraints: the host forces the workflow, agent and subagent route; every subagent verb has inline

- Created: 2026-12-06
- Updated: 2026-12-06
- Verified: not yet

## Symptom

User 12-06: we need many constraints to force models to use workflow + agent + subagents; subagents need inline so main can use their concept itself.

## Cause

Text alone does not steer models (bench v4: role text changes measured worse); routes stay optional while old calls exist.

## Fix

Enforce in the host, not in prose: per-role tool sets with no fallback calls, typed refusals that name the allowed call, schema-checked inputs and typed results (done{} must fill), workflow steps as the only multi-step route. Every subagent verb takes inline=true: main gets the stage checklist + result schema, does the stage itself and ends it with deliver{}, checked like a subagent result.
