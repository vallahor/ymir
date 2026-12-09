# Names follow the market: top level is an agent, what an agent starts is a subagent with a role

- Created: 2026-12-06
- Updated: 2026-12-06
- Verified: not yet

## Symptom

ymir names (supervisor, worker, nets, docs/nets) differ from the names other code agents use, and nets read as a second system.

## Cause

Names grew with the implementation, not with what users and models already know.

## Fix

User 2026-12-06 (final, replaces the earlier "not subagent"): a top-level run (a session the user or another agent opens) is an agent, started with agent{}; what an agent starts is a subagent, started with subagent{} (was worker{}), and the call names the role, so it cannot be wrong: agent.orchestrator{goal=} and agent.oracle{question=} (top-level sessions; orchestrator was supervisor), subagent.worker{kind=,task=}, subagent.reviewer{of=,task=}, subagent.specialist{name=,task=}. Management: subagent.list/status/msg/cancel/wait. Model tool names cannot hold a dot, so the native tools are agent{role=} and subagent{role=} with a role enum; codemode exposes the dotted helpers. kind exists only for worker. Extended the same day: subagents start by task verb, subagent.code/fix/investigate/design/docs/review/specialist{}, each with a typed input and a typed result that done{} must fill (the engine validates it); the role comes from the verb. Approved more verbs: eval (first: checks the result against the goal and acceptance, re-runs the checks, per-criterion verdict), rework, check and gate (nets), cleanup (net), integrate, repro, bench; no refactor or explore verb. Communication and extraction (approved): agent/subagent.summarize (since a per-reader cursor), changes{since}, subagent.extract{schema}, ask{options}, subagent.handoff (limits, restart, give and model changes), subagent.lesson, agent.status. docs/nets -> docs/orchestration. Workers are nets; no nets outside workers; no .ymir/nets folder. A design lane inventories code, wire, GUI, model-visible text and db, then plans slices; model-visible changes show old/new and update tests.
