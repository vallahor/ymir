# Only main runs on Opus; workers, reviews and orchestrators run on Neon high

- Created: 2026-12-06
- Updated: 2026-12-06
- Verified: not yet

## Symptom

The Claude subscription tokens ran out fast when workers, reviews and orchestrators also ran on Opus.

## Cause

Every lane used claude-subscription/claude-opus-5-5, so the subscription pool carried all the load.

## Fix

User decision 2026-12-06: main stays on claude-subscription/claude-opus-5-5 high. Every new worker, review and orchestrator runs on antigravity/gemini-4-neon at high effort (set with worker{id,model,effort} after start). Running lanes keep their model.
