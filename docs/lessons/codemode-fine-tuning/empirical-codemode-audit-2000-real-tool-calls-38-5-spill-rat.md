# Empirical codemode audit (2000 real tool calls): 38.5% spill rate and top 6 error causes

- Created: 2026-12-08
- Updated: 2026-12-08
- Verified: not yet

## Symptom

Models still burn extra turns on codemode errors (12.3% failure rate: 246/2000) and spills (38.5%: 770/2000).

## Cause

Measured last 2000 tool_calls: spills=770 (7500B cap in products.zig:215 on 1M-context agy), lua_syntax=233, inline_blocked=223, oldText_mismatch=218, schema(missing/unknown field)=164, not_exist=49, scout_size_bound=25, sql_err=19, expired_scout_id=8.

## Fix

Queue 2 lanes after current perf/usage wave: (1) CM-CONTEXT-BUDGETS: scale mcp_max_response_bytes (respecting proven transport cap), trim budgets, scout source_size/packet bounds, and read slices dynamically from active model context_window; fix scout clone ID persistence & close-name hints. (2) CM-ERROR-KILLER: fuzzy-match snippet+lines on oldText failure, +-10 lines on check/tests errors, copy-paste Lua equivalents on inline_python/schema errors, forgiving safe aliases, HG-1/HG-3 start/done turn elimination, and cherry-aware subagent.cleanup.

## Where

- `server/src/backend/products.zig`
- `server/src/codemode/trim.zig`
- `server/src/codemode/slip.zig`
- `server/src/scout/store.zig`
