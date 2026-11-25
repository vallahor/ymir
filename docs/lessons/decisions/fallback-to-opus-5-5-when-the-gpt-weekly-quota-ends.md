# Fallback to Opus 5.5 when the GPT weekly quota ends

- Created: 2026-11-25
- Updated: 2026-11-25
- Verified: not yet

## Symptom

Workers run on gpt-6.2-astra; its weekly quota can end during the overnight work.

## Cause

User 2026-11-25: 'se o gpt weekly acabar, mude pra opus 5.5 high / medium (voce decide qual eh mais rapido e melhor)'.

## Fix

On a quota error switch all workers to claude-subscription/claude-opus-5-5: medium for implementation lanes, high for reviews, audits, integrator and security lanes. Set the model with worker{} before each msg. Tell the user once.
