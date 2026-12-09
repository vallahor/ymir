# Handoff is deterministic: the host builds the packet from stored state, no model

- Created: 2026-12-06
- Updated: 2026-12-06
- Verified: not yet

## Symptom

A handoff waited for a model to write it, or for the run to become active to see what was needed.

## Cause

Handoff was planned as a subagent verb.

## Fix

User 2026-12-06: handoff{of=} is a deterministic host command. It reads the structured state in the db and git (goal, role, typed results, journal steps, acceptance, branch and diff stat, last checks, open questions, unread mail, children ledger, residue, last messages bounded) and renders a fixed model-friendly layout, golden-tested and tuned by bench v4. Used for resume, step-limit continuation, give, model change and fallback, and as the input of summarize.
