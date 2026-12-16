# Eliminate hidden Debug and isolated-cache overhead in slow tests

- Created: 2026-12-16
- Updated: 2026-12-16
- Verified: not yet

## Symptom

Six server/client/app tests took 10-77 s each in Debug without doing proportionate assertions.

## Cause

safe_root hid ~/.cache/zig so nested zig builds rebuilt std; testing.allocator in hot loops ran DWARF unwinds; regex.Cache thrashed; ephemeral busy test waited 15 s; zig cc rebuilt ubsan_rt.

## Fix

- Forward repo-local .zig-cache/test-zig-global as ZIG_GLOBAL_CACHE_DIR in safe_root test drivers (never real HOME).
- Use a resettable scratch ArenaAllocator in hot Debug loops and hoist pattern loops outside data loops to keep regex.Cache warm.
- Expose real configurable timeouts (runner --lock-wait-ms) and pass -fno-sanitize=undefined to zig cc in ephemeral sandbox caches.

## Where

- `tools/test_shards.zig`
- `server/src/codemode/unified_grep.zig`
- `server/src/runner/process.zig`
- `server/src/syntax/install_tools.zig`
