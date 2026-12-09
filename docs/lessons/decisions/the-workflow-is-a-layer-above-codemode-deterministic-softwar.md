# The workflow is a layer above codemode: deterministic software that runs agents

- Created: 2026-12-06
- Updated: 2026-12-06
- Verified: not yet

## Symptom

Risk of building the workflow as a set of codemode helpers.

## Cause

Both are interpreted Lua on one evaluator.

## Fix

User 2026-12-06: main -> workflow -> runs the main agent -> codemode; orch -> workflow -> runs subagents -> codemode. The workflow is the orchestrator in code: it controls agents, escalates only judgment to a model. Its own module, journal and workflow.* API on actor+scheduler; it may share the evaluator, but a workflow step is not a codemode call. Codemode stays the tool layer inside one turn.
