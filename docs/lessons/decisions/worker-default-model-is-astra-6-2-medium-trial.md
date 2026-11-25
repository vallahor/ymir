# Worker default model is Astra 6.2 medium (trial)

- Created: 2026-11-24
- Updated: 2026-11-24
- Verified: not yet

## Symptom

Workers ran on claude-subscription/claude-opus-5-5 high; the first Astra 6.2 medium worker did a bounded task in 58 turns, 5.8 M tokens, 26 min, $6.12 against 161 turns, 18.1 M tokens, 44 min, $10.23 for an Opus worker of similar size.

## Cause

User decision 2026-11-24: "deixe o astra medium como default entao, vamos ver, se comecar a demorar muito voltamos pro opus 5.5 high".

## Fix

Start, resume and reopen workers with model openai-chatgpt/gpt-6.2-astra, effort medium. Running Opus workers finish on Opus. If Astra medium workers become slow, return to claude-subscription/claude-opus-5-5 high and tell the user. Critical reviews stay on Astra high.
