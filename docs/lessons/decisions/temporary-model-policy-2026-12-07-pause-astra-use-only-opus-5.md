# Temporary model policy (2026-12-07): pause Astra; use only Opus 5.5 medium (claude-subscription) and Neon medium/high

- Created: 2026-12-07
- Updated: 2026-12-07
- Verified: not yet

## Symptom

User 2026-12-07: 'por enquanto nao vamos mais usar o astra, apenas opus 5.5 medium no code subscription e neon medium e high'.

## Cause

User temporarily paused openai-chatgpt/gpt-6.2-astra across all lanes and critical reviews.

## Fix

Do not start any lane or review on openai-chatgpt/gpt-6.2-astra until the user re-enables it. Use only claude-subscription/claude-opus-5-5 at effort medium and antigravity/gemini-4-neon at effort medium (execution) or high (critical/policy reviews, design, supervision).
