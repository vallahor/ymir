# Workers run on Opus 5.5 or Neon, medium or high; no Sonnet

- Created: 2026-12-04
- Updated: 2026-12-04
- Verified: not yet

## Symptom

The ChatGPT (Astra) quota ended on 2026-12-04; workers need another model.

## Cause

User 2026-12-04: 'sem sonnet. apenas opus 5.5 medium high e neon medium high'.

## Fix

Workers use only claude-opus-5-5 (claude-subscription, or antigravity when that route works) and antigravity/gemini-4-neon, each at effort medium or high: medium for code lanes, high for reviews, design and security. Never Sonnet. Supersedes the Astra default while its quota is out.
