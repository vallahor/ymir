# Trial: one next task on gpt-6.2-astra medium

- Created: 2026-11-24
- Updated: 2026-11-24
- Verified: not yet

## Symptom

The user wants to see the performance and cost of openai-chatgpt/gpt-6.2-astra at medium effort as a worker model.

## Cause

All workers run on claude-subscription/claude-opus-5-5 high; there is no cost and quality comparison.

## Fix

Run the next fresh worker task (the carried-items worker: --trust/--trust-save and -p start_at) on openai-chatgpt/gpt-6.2-astra medium. Report turns, time, tokens, cost, checks and rework against Opus workers of similar size. Other workers stay on Opus 5.5 high.
