# SURFACE payload: the prompt and payload are designed for first-delivery correctness

- Created: 2026-12-06
- Updated: 2026-12-06
- Verified: not yet

## Symptom

User 12-06: the payload / prompt must be very well thought out and aimed at making the model get it right the first time.

## Cause

Redo rounds cost more than the saved tokens; role text blocks changed as a whole measured worse in bench v4.

## Fix

Per role, draft the full model-visible payload: allowed calls first, one example per route, typed fields with required values, the shape of a correct result, refusals that name the right call. Short lines only. Tune one line at a time (ablation) against bench v4 + BENCH-WF; metric order: first-delivery pass, main-model rounds, tokens, time.
