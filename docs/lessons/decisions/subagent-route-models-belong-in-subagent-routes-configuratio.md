# Subagent route models belong in subagent_routes configuration, never hardcoded in the binary

- Created: 2026-12-08
- Updated: 2026-12-08
- Verified: not yet

## Symptom

S4 baked hardcoded provider/model IDs (BAKED_EXEC_ROUTES, BAKED_THINK_ROUTES, BAKED_URGENT_ROUTES) into server/src/subagent/strategy.zig.

## Cause

Copied the concrete model examples from default-strategies.md directly into comptime Zig arrays instead of reading routes strictly from settings.

## Fix

User 2026-12-07: provider/model route lists must be configurable via subagent_routes (global, project, or session settings — never project_shared) and never hardcoded in the binary. Keep only the closed RouteRole enum (exec, think, urgent) and task-kind-to-role mapping in Zig; when unconfigured, route chains are empty and use the caller's configured model/effort.

## Where

- `server/src/subagent/strategy.zig`
- `server/src/settings/table.zig`
