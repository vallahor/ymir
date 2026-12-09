# Scale codemode output, spill, scout, and read budgets dynamically from active model context_window

- Created: 2026-12-08
- Updated: 2026-12-08
- Verified: not yet

## Symptom

Hardcoded byte caps (e.g. 7500 B spill cap on 1M-context models) cause 38.5% spill rate (770/2000 calls) while fixed large caps risk overloading small-context models.

## Cause

Tool output caps, scout bounds, and truncation budgets are static constants instead of functions of the active model's context_window.

## Fix

User decision (2026-12-08): make all tool return/output caps, scout bounds, and read budgets dynamic functions of the active model's context_window (small context stays lean; large context receives more inline data, separated by payload kind: code/structured vs raw bash/logs), subject only to proven transport hard limits.

## Where

- `server/src/backend/products.zig`
- `server/src/backend/mcp_server.zig`
- `server/src/codemode/trim.zig`
- `server/src/scout/query.zig`
