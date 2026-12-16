# Keep server leaf layers acyclic for fast leaf test roots

- Created: 2026-12-16
- Updated: 2026-12-16
- Verified: not yet

## Symptom

Splitting server/src/root.zig tests duplicated ~3600 tests and kept cold compiles over 120 s.

## Cause

Importing a few closed enums or glob helpers from harness/codemode/agent pulled the entire strongly connected component and stb_png into providers and syntax.

## Fix

- Place shared closed enums and pure helpers in leaf files (server/src/codemode/tool_names.zig, server/src/platform/glob.zig, providers/types.zig).
- Use fast leaf steps (test_server_lua, test_server_foundation, test_server_providers, test_server_syntax) for ~12-25 s inner loops.
- Do not set .use_llvm = false on macOS aarch64 C-linked Zig 0.17.1 test binaries (compile fail/hang).

## Where

- `server/src/codemode/tool_names.zig`
- `server/src/platform/glob.zig`
- `server/src/test_providers.zig`
- `server/src/test_syntax.zig`
