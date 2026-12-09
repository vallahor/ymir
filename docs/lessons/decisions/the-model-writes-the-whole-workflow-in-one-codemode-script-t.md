# The model writes the whole workflow in one codemode script; the host runs it durably

- Created: 2026-12-06
- Updated: 2026-12-06
- Verified: not yet

## Symptom

Orchestrators and the main spend many rounds on steps they already know (start, wait, review, rework, integrate).

## Cause

Each subagent step needs a model turn; there is no durable host-side workflow for a codemode script.

## Fix

User 2026-12-06: the model writes the workflow once in codemode (subagent.code -> eval -> rework -> integrate). The host runs it as a durable workflow run on the workers actor and scheduler (actor.zig, scheduler.zig: suspend/resume, restart, scheduling; NETS-AUDIT yw_fcc32dcdb64de50a removes the nets engine): journaled checkpoints, replay after restart, no turns while waiting, the model woken only at decide{}, unhandled failure or mail. State (memory, queue, ledger) is read at each step, so edits propagate. Main: fixed once submitted; orchestrator: workflow.patch{} edits the steps not started. ORCH-FIX slice ORCH-WORKFLOW after ORCH-VERBS.
