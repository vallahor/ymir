# Keep low-frequency codemode cards on demand, omit check/tests and host internals from fixed payloads

- Created: 2026-12-18
- Updated: 2026-12-18
- Verified: not yet

## Symptom

Fixed codemode payloads grew past 16 KB with rarely used schemas, repo-specific check{}/tests{} helpers, and internal host/VM algorithm details (e.g. bottom-up edit sorting, TOON rendering, VM dispatch fallback).

## Cause

Stuffing low-frequency cards, repo-configured wrappers, and host internals into every turn bloats context and misleads models (e.g. manually sorting edits descending) without improving generated code.

## Fix

- Keep low-frequency cards (plan, workflow management, waits/run bg jobs, ask_user kinds, full done rules, Batch runs, git report mode, edge-case helper notes) in deduplicated on-demand help{load="..."} / signature("...") cards with short inline stubs.
- Omit repo-configured check{} and tests{} schemas from the fixed codemode tool description (keep live in VM/help); mention check{} and narrow tests{} concisely in the system prompt's end-of-edit verification guardrail so models skip reading test scripts and preserve speculative tests.
- Never leak internal host/VM algorithms (bottom-up edit sorting, TOON rendering, scheduler/fallback internals) into fixed prompts.

## Where

- `server/src/prompts/codemode.zig`
- `server/src/prompts/system.zig`
- `server/src/prompts/topics.zig`
- `server/src/codemode/description.zig`
- `docs/codemode-fine-tuning.md`
