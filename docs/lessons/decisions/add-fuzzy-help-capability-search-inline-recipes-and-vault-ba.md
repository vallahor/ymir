# Add fuzzy help() capability search, inline recipes, and vault-backed http{} to codemode

- Created: 2026-12-09
- Updated: 2026-12-09
- Verified: not yet

## Symptom

Models must guess exact names for signature()/contract(), rewrite multi-step Lua scripts across sessions, and shell out to curl for HTTP calls.

## Cause

User 2026-12-09 approved adding 3 high-impact discovery and vault primitives to codemode.

## Fix

Add: (1) fuzzy capability search help('...') across built-ins, MCP tools, plugins, and recipes returning compact signature + copy-paste snippet; (2) lightweight reusable inline recipes (.ymir/recipes/*.lua with declared input schema validation); (3) native vault-backed http{} egress client in codemode using existing server/src/vault/ + PolicyGate + StreamRedactor.

## Where

- `server/src/codemode/help.zig`
- `server/src/codemode/discovery.zig`
- `server/src/vault/root.zig`
- `server/src/policy/approval.zig`
