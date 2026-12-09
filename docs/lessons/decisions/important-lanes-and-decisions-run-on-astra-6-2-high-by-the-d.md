# Important lanes and decisions run on Astra 6.2 high by the direct API; the rest on Neon or Opus 5.5

- Created: 2026-12-04
- Updated: 2026-12-04
- Verified: not yet

## Symptom

Many workers ran at once and the Claude subscription quota ended in the middle of 5 lanes.

## Cause

User 2026-12-04: too much is running; go back to finishing the earlier work.

## Fix

Audit and fix lanes of important findings, and every lane with a decision: openai/gpt-6.2-astra (direct API) high. Other lanes: antigravity/gemini-4-neon or claude-subscription/claude-opus-5-5, medium or high. Do not add lanes beyond what is running; finish the open items first. Updates lesson 188.

## Where

- `docs/lessons/decisions/new-lanes-run-on-astra-6-2-and-neon-medium-or-high-claude-on.md`
