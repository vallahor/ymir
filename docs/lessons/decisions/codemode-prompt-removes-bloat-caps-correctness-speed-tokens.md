# Codemode prompt removes bloat caps: correctness > speed > tokens

- Created: 2026-12-17
- Updated: 2026-12-17
- Verified: not yet

## Symptom

Bloat cuts and payload ceiling constraints stripped parameter descriptions, return shapes, and defaults from the codemode prompt, forcing models to guess and burn turns on errors.

## Cause

Optimizing upfront prompt token count before eliminating API ambiguity increased multi-turn failures and wasted far more tokens than the prompt saved.

## Fix

User decision 2026-12-17: remove bloat/size constraints on the codemode prompt. Priority order is correctness > speed > tokens. Document parameters, defaults, return shapes, and clear examples completely and unambiguously so models solve tasks on the first try; optimize tokens later via tool result formatting, not by starving the prompt.

## Where

- `server/src/prompts/codemode.zig`
- `server/src/codemode/description.zig`
- `server/src/codemode/codemode_test.zig`
- `server/src/agent/agent.zig`
