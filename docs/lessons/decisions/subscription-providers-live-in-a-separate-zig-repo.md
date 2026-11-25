# Subscription providers live in a separate Zig repo

- Created: 2026-11-22
- Updated: 2026-11-22
- Verified: not yet

## Symptom

Where the Claude native subscription and the ChatGPT Subscription (direct API) providers go in the Zig ymir.

## Cause

User 2026-11-22.

## Fix

Implement them in Zig in a separate folder /Users/vallahor/projects/ymir_third_party_providers (own repo), not in the ymir repo: the Claude native subscription route and openai-chatgpt (ChatGPT Subscription, direct API, OAuth scope chatgpt.tokens.use.direct). ymir uses them as an optional Zig package. The supervisor model: openai-chatgpt/gpt-6.2-astra high.
