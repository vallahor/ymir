# Opus only via claude1 and claude2; everything else runs on Neon (Claude Ultra at 99%)

- Created: 2026-12-06
- Updated: 2026-12-06
- Verified: not yet

## Symptom

User 2026-12-06: Claude Ultra plan reached 99%. Opus is now allowed only from pool accounts claude1 and claude2; everything else must run on Neon.

## Cause

Updates lesson 279. Claude Ultra has 1% quota left and must not be spent by main, benches, or pool fallback.

## Fix

Main runs on antigravity/gemini-4-neon (high). Workers and orchestrators may use claude-subscription/claude-opus-5-5 (medium) only while pool accounts claude1 and claude2 have quota; never let requests fall back to the shared Claude Ultra login. Outside claude1/claude2 (and for all reviews, design, and fallback), use only antigravity/gemini-4-neon (medium for execution, high for review/design/thinking). Do not run Opus benches on the Claude Ultra token.
