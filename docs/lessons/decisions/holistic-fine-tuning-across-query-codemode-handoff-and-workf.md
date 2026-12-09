# Holistic fine-tuning across query{}, codemode, handoff, and workflow; use TOON/fx2 compact formats, not just JSON

- Created: 2026-12-09
- Updated: 2026-12-09
- Verified: not yet

## Symptom

Verbose JSON tool results waste context tokens and slow model reading; isolated tuning misses end-to-end multi-tool turn savings.

## Cause

Defaulting new query{}, handoff, or workflow outputs to JSON ignores Ymir's proven TOON 4.4 / fx2 conventions (sum, shown, group, samehdr, rawtail).

## Fix

User 2026-12-09: apply the same empirical fine-tuning freedom across query{}, codemode, handoff, and workflows — adopt whatever delivers the fastest, most accurate first-try completion. Use TOON 4.4 / fx2 compact tabular & grouped formats (model_text.zig, lua/toon.zig: sum, shown, group-by-path, samehdr, rawtail, drop noisy columns in text while keeping full fields in structured Lua tables) rather than defaulting to JSON.

## Where

- `server/src/harness/model_text.zig`
- `server/src/lua/toon.zig`
