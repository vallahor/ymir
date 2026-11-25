# GPT weekly quota ended 2026-11-25: workers run on Opus 5.5

- Created: 2026-11-25
- Updated: 2026-11-25
- Verified: not yet

## Symptom

Astra workers failed with 'Subscription Sharing usage limit' (quota).

## Cause

The ChatGPT weekly quota ended during integration-12.

## Fix

All workers switched to claude-subscription/claude-opus-5-5: medium for implementation, high for reviews, audits, integrator and security. Set worker{id,model,effort} before a resume msg.
