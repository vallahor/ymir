# Priority order: query{} near-100% accuracy -> CM-CONTEXT-BUDGETS + CM-ERROR-KILLER + query{} combos/handoff -> perf/workflow/UI backlog

- Created: 2026-12-09
- Updated: 2026-12-09
- Verified: not yet

## Symptom

Powerful codemode features still lose speed when models write failing calls and burn multiple retry turns.

## Cause

Static caps (spills), strict failure-prone query/codemode ergonomics, and unintegrated recipes/handoffs cause avoidable retry turns.

## Fix

User 2026-12-09 priority order: (1) Fine-tune query{} for near-100% first-try accuracy, speed, forgiving usable fallbacks, and assertive usage; (2) CM-CONTEXT-BUDGETS + CM-ERROR-KILLER + global query{} integration/combos/compact examples to cut turns; (3) Deterministic handoff + query{} integration (qid packets); (4) Remaining perf, Workflow Hardening + Opening Block, backlog #32, COMMIT-CLOSE (#979 S2), K15/K24, and docs/lessons cleanup.

## Where

- `server/src/codemode/codemode.zig`
- `server/src/codemode/trim.zig`
- `server/src/codemode/slip.zig`
- `server/src/backend/products.zig`
