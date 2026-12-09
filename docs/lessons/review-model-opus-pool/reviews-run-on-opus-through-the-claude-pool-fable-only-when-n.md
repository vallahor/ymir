# Reviews run on Opus through the Claude pool; Fable only when needed

- Created: 2026-12-05
- Updated: 2026-12-05
- Verified: not yet

## Symptom

Weekly Claude subscription use reached 90% (2026-12-05) with reviews on claude-fable-5-2.

## Cause

Lesson 223 put every review and design run on Fable at high effort.

## Fix

Reviews and design: anthropic/claude-opus-5-5 at high (pool accounts claude1/claude2, cost 0). Code lanes: antigravity/gemini-4-neon at medium. Fable only when the user asks or Opus fails a hard review. Goal: claude-subscription/claude-opus-5-5 rotates the same accounts (lane ACCT).
