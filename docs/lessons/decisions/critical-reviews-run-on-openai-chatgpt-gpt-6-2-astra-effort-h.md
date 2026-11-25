# Critical reviews run on openai-chatgpt/gpt-6.2-astra, effort high

- Created: 2026-11-22
- Updated: 2026-11-22
- Verified: not yet

## Symptom

Which model reviews critical work.

## Cause

User 2026-11-22.

## Fix

Every critical review (security, policy, confinement, wire methods, state/schema, parity ledgers, merges into main) runs on openai-chatgpt/gpt-6.2-astra with effort high: the supervisor runs on it; any separate reviewer worker main starts uses start{model="openai-chatgpt/gpt-6.2-astra", effort="high"}.
