# Unify codemode into composable bare globals: run{}, grep{}, read{}, edit{}, write{}, git{}, query{}

- Created: 2026-12-09
- Updated: 2026-12-09
- Verified: not yet

## Symptom

Models fall back to tools.bash{} because ~35 fragmented helpers with an arbitrary tools. prefix split are harder to compose than shell commands.

## Cause

Separate tools.* vs bare helpers, OS-specific bash{} name, and fragmented search/read/edit helpers (grep/find/ls, read/read_all/read_lines/read_json/tail, edit/replace_all/edit_files) force multi-step Lua boilerplate.

## Fix

User 2026-12-09: remove tools. from the canonical surface (keep tools.* and legacy names as silent aliases + MCP namespace); rename bash{} to OS-neutral run{} with argv support and native Zig fast-path translation for unambiguous core commands under PolicyGate; unify grep{} to absorb find/ls via libfff_c returning composable {rows, paths, qid, text}; unify read{} to absorb read_all/read_lines/read_json/jsonl/outline/region/tail and batch paths/qid; unify edit{} to absorb replace_all/edit_files/auto-claim with glob/paths/qid and Tree-sitter kinds.

## Where

- `server/src/codemode/codemode.zig`
- `server/src/codemode/helpers.zig`
- `server/src/codemode/file_helpers.zig`
- `server/src/codemode/description.zig`
- `server/src/codemode/help.zig`
