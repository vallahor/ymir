# Keep project-specific test policies in AGENTS.md, not Ymir core prompts

- Created: 2026-12-18
- Updated: 2026-12-18
- Verified: not yet

## Symptom

Core system.zig GUARD_EDIT hardcoded "add a test only for bug regressions or silent breaks."

## Cause

Project-specific testing rules leaked into Ymir's universal system prompt where users of other projects could not override or remove them.

## Fix

Keep testing-policy enforcement (when to add or skip tests) out of Ymir core prompts (server/src/prompts/system.zig); place such rules in global (~/.ymir/AGENTS.md) or per-repo AGENTS.md so users own and customize them.

## Where

- `server/src/prompts/system.zig`
- `server/src/agent/prompt.zig`
- `AGENTS.md`
