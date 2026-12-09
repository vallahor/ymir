# Measure total time-to-correct (including rework), not first-pass only

- Created: 2026-12-06
- Updated: 2026-12-06
- Verified: not yet

## Symptom

Treating first-pass accuracy as mandatory ignores faster iterative loops, while measuring only single-attempt speed hides rework cost.

## Cause

Refinement to Lesson 291 from user (2026-12-06).

## Fix

Metric for workflow/SURFACE benches is total end-to-end time (and tokens) until 100% correct, summing all retries, reviews and rework. First-pass is not mandatory if a multi-pass flow reaches 100% correctness in less total time. Priority: correctness > total time-to-correct > total tokens-to-correct.

## Where

- `docs/lessons/workflow-tuning/workflow-optimization-hierarchy-correctness-time-tokens.md`
