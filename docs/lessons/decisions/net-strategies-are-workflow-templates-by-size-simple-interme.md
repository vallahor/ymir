# Net strategies are workflow templates by size: simple, intermediate, advanced, custom

- Created: 2026-12-06
- Updated: 2026-12-06
- Verified: not yet

## Symptom

Strategies had no concrete form; models and newcomers did not know which steps to run for a task of a given size.

## Cause

Strategies were a folder concept (NET_STRATEGY_FOLDER) without templates tied to the verbs.

## Fix

User 2026-12-06: a strategy is a codemode workflow template. Native defaults: simple (main inline: do, check, deliver), intermediate (code, eval, rework loop, integrate, cleanup), advanced (orchestrator: design, parallel slices, review if risky, eval, batch integrate, gate, cleanup). Custom ones come from the user, project, Lua plugin or MCP with the same API (examples: fix-the-gate, investigate-and-report, docs). The model calls one or copies and edits its source; the size rule picks the default; bench v4 compares them.
