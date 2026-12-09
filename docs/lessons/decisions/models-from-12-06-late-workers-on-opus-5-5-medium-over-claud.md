# Models from 12-06 late: workers on Opus 5.5 medium over claude1/claude2, then Neon medium; reviews on Neon high

- Created: 2026-12-06
- Updated: 2026-12-06
- Verified: not yet

## Symptom

User 12-06: use claude1 and claude2 for the workers with opus 5.5 medium, then neon medium, and neon high for review.

## Cause

Replaces the earlier rule that put every worker on antigravity/gemini-4-neon high. Main stays on claude-subscription/claude-opus-5-5 high.

## Fix

Code, fix, investigate workers and orchestrators: claude-subscription/claude-opus-5-5 effort medium (pool slots claude1, claude2). When both slots are limited (429 or quota): antigravity/gemini-4-neon medium. Reviews (incl. policy reviews): antigravity/gemini-4-neon high. After start{}: worker{action="model",id=RUN,model=...,effort=...}. Bench body runs stay Opus 5.5 high.
