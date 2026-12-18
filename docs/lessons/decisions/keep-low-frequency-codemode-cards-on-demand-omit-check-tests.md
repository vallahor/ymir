# Keep low-frequency codemode cards on demand, omit check/tests schemas and host internals from tool descriptions

- Created: 2026-12-18
- Updated: 2026-12-18
- Verified: not yet

## Symptom

Fixed codemode payloads grew past 16 KB with rarely used schemas, repo-specific check{}/tests{} helpers, and internal host/VM algorithm details (e.g. bottom-up edit sorting, TOON rendering, VM dispatch fallback).

## Cause

Stuffing low-frequency cards, repo-configured wrappers, and host internals into every turn bloats context and misleads models (e.g. manually sorting edits descending) without improving generated code.

## Fix

- Keep low-frequency cards (plan, workflow mgmt, waits/bg jobs, ask_user kinds, full done rules, Batch runs, git report) in on-demand help{}/signature() cards.
- Omit check{} and tests{} schemas from the fixed tool description (keep live in VM/help); name them once in system.zig's end-of-edit guardrail so models do not read test scripts.
- Never leak host/VM internals (bottom-up sorting, TOON rendering, scheduler/fallback) into fixed prompts.

## Where

- `server/src/prompts/codemode.zig`
- `server/src/prompts/system.zig`
- `server/src/prompts/topics.zig`
- `server/src/codemode/description.zig`
- `docs/codemode-fine-tuning.md`
