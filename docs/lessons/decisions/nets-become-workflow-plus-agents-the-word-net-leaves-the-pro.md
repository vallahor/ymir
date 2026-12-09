# Nets become workflow plus agents; the word net leaves the product

- Created: 2026-12-06
- Updated: 2026-12-06
- Verified: not yet

## Symptom

Nets, workers, actors and strategies overlap as concepts and names.

## Cause

Nets were a separate declarative engine; workflows are now Lua codemode scripts that start agents and subagents.

## Fix

User 2026-12-06: a net is now a workflow (durable Lua codemode script: journal, replay, decide, patch) plus the agents and subagents it starts. Use the name workflow in code, wire, GUI and docs; net_* names become workflow or are removed. Replaces 'workers are nets'.
