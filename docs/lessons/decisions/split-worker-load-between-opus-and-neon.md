# Split worker load between opus and neon

- Created: 2026-12-02
- Updated: 2026-12-02
- Verified: not yet

## Symptom

All workers ran on one subscription model, so one quota carried all the load.

## Cause

Only claude-subscription opus was used; antigravity/gemini-4-neon (Gemini Subscription, Antigravity) works too.

## Fix

User 12-02: execution lanes split between claude-subscription/claude-opus-5-5 medium and antigravity/gemini-4-neon medium; thinking work (synthesis, design, hard reviews, codemode tuning) on neon high. Neon thinks long and is slow: keep gates, integrations and time-critical lanes on opus.
