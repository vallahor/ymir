# New lanes run on Astra 6.2 and Neon, medium or high; Claude only when needed

- Created: 2026-12-04
- Updated: 2026-12-04
- Verified: not yet

## Symptom

The Claude subscription carried most worker lanes (Opus 5.5) and its 5-hour windows run out.

## Cause

User 2026-12-04: back on Claude Ultra; the other Claude window ends soon. Spread the load to the other subscriptions.

## Fix

New lanes: openai-chatgpt/gpt-6.2-astra or antigravity/gemini-4-neon, effort medium for execution, high for thinking (design, hard reviews, latency, policy). Neon is slow: keep merges and time-critical lanes on Astra. Running Opus lanes finish as they are. Claude Opus only when a lane needs it. Updates split-worker-load-between-opus-and-neon.md and ruling 19.

## Where

- `docs/lessons/decisions/split-worker-load-between-opus-and-neon.md`
