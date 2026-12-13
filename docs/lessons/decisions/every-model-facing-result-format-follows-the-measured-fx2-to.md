# Every model-facing result format follows the measured fx2/TOON rules; new formats reuse the renderer

- Created: 2026-12-10
- Updated: 2026-12-10
- Verified: not yet

## Symptom

Main and lanes proposed new result shapes (a short text table for query{}, free-text notes, JSON) and the user had to repeat the format decision several times.

## Cause

The measured format rules (fx2 = TOON 4.4 plus summary, shown, group per path, samehdr, rawtail; plain TOON for git log; JSON for objects) and their numbers were not written in this repo's docs, only in the user's memory and in lessons 331 and 361.

## Fix

User 12-10: every result a model reads (tool text, query{}, errors, handoff, workflow, printed values) follows the fx2/TOON rules in docs/architecture/model-text.md and is rendered by server/src/harness/model_text.zig and server/src/lua/toon.zig. A new kind or a change to a format needs a measured A/B (correct answers first, then speed, then tokens). Do not ask the user again; cite this lesson.

## Where

- `server/src/harness/model_text.zig`
- `server/src/lua/toon.zig`
