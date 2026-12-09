# Optimize codemode and context for minimum turns and fastest right decision, not raw payload size

- Created: 2026-12-08
- Updated: 2026-12-08
- Verified: not yet

## Symptom

Prompt and codemode tuning plans risk chasing arbitrary byte caps (e.g. <2048 chars) that strip useful context and force extra discovery or retry turns.

## Cause

Treating smaller prompt payload as the goal instead of measuring turns-to-correct-result and decision speed.

## Fix

User 2026-12-08: optimize codemode, harness, and context for the fewest turns so the model understands context and decides right as fast as possible. Judge changes by turns saved and first-turn accuracy, never raw byte caps alone. Prioritize: named code in start packets (HG-3), removing redundant terminal/reader turns (HG-1, HG-2), actionable Error/Next-step diagnostics and copy-paste Lua recipes (CM-1), native helpers folding multi-step ops into 1 turn (CM-2), and compaction-resilient lesson surfacing (CTX-1).

## Where

- `server/src/codemode/description.zig`
- `server/src/codemode/codemode.zig`
- `docs/design/harness-gains.md`
