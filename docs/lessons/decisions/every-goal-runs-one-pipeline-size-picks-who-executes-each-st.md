# Every goal runs one pipeline; size picks who executes each stage

- Created: 2026-12-06
- Updated: 2026-12-06
- Verified: not yet

## Symptom

Simple tasks and orchestrated work used different processes; results were not validated the same way, and the main had no structured way to do a task itself.

## Cause

Roles were tied to spawned runs; the verb contracts only applied to subagents.

## Fix

User 2026-12-06: one pipeline for every goal: understand, plan, do, verify, deliver. The verb contracts (subagent.code/fix/review...) are stage contracts. Size picks the executor: S, the main does all roles inline and ends with a validated deliver{}; M, the main starts subagent verbs directly; L, agent.orchestrator with a goal. Same result record either way. ORCH-FIX slice ORCH-FLOW.
