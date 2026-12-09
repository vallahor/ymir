# Workflow bench measures first-delivery correctness and saved main-model rounds, not one-shot speed

- Created: 2026-12-06
- Updated: 2026-12-06
- Verified: not yet

## Symptom

BENCH-WF compared raw time and cost of a workflow against plain turns on small tasks, so the workflow looked slower and more expensive.

## Cause

The metric ignored redo rounds: plain turns often deliver a wrong result and the user must ask again.

## Fix

User decision 2026-12-06: the workflow with .eval exists to deliver a right result the first time and to save the main model rounds. Bench and tune for: first-delivery correctness (charge redo rounds to the turns arm), main-model rounds to a correct result, ease of writing, adjusting and calling a workflow; cost and time only after these hold.
