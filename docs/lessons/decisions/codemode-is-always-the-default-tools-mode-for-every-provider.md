# Codemode is always the default tools mode, for every provider and backend

- Created: 2026-12-02
- Updated: 2026-12-02
- Verified: not yet

## Symptom

User 2026-12-02: "sempre deixar codemode ativo por default".

## Cause

The user runs the Zig ymir in production; direct tools must never become the default by a settings, backend or provider change.

## Fix

tools_mode default stays "codemode" (server/src/settings/table.zig:295). The claude-code backend runs Claude Code with --tools "" and --allowedTools mcp__ymir__codemode only (server/src/backend/products.zig:102-113). A change that makes another mode the default needs a new user decision.

## Where

- `server/src/settings/table.zig`
- `server/src/backend/products.zig`
