# P8 plugins: plugin call overhead

The time of one plugin call through the server's call path (`server/src/plugin/invoke.zig:Plugin`), measured by
`ymir-server plugin-check DIR --call tool.greet --input '{"name":"Ada"}' --repeat N`
(`server/src/plugin/check.zig:check`). The plugin is the `greet` tool of docs/plugins.md, "A minimal example", in C
(`examples/plugins/hello_c/plugin.c`) and in Lua (the Lua block of the same section). Each timed call is one
`invoke` with a fresh arena: the operation and the input go in, one JSON text comes out.

- Build: Debug (`zig build`), Zig 0.17.1. The C library is built with `zig cc -shared -fPIC -std=c11` (no `-O`).
- Machine: Apple M4, macOS (Darwin 25.6.0, arm64).
- Date: 2026-11-21. Three runs each; the table gives each run.

| Runtime | Calls per run | ns per call, runs 1 to 3 |
|---|---|---|
| native (C) | 100000 | 529, 346, 349 |
| Lua, a fresh evaluator per call (before) | 20000 | 679283, 681325, 693169 |
| Lua, one kept evaluator per plugin (after) | 20000 | 57728, 57509, 57991 |

Notes:

- A native call is one indirect C call, the emit callback and one copy of the result.
- Before: a Lua call ran the entry chunk in a fresh evaluator run, then the dispatch function, then `json.decode` and
  `json.encode`. The fresh run was most of the cost: the libraries and the `ymir` table were set up again for each
  call.
- After: the plugin keeps one evaluator for its life (`server/src/lua/kept.zig:Kept`). The libraries, the `ymir`
  table and the code of the entry are made once, in a template. Each call starts from a copy of the template in the
  call's arena, so no state lives between calls (the tests "lua plugin: ... is whole in the next" in
  `server/src/plugin/lua_plugin.zig`). The copy and the run of the entry and the dispatch function are the cost now.
- These are Debug numbers. A speed claim needs a ReleaseFast measurement; none was made here.
- No earlier number exists to compare with.

Targets (08-plugins, Gaps), per call, p50, without the tool's own work: native at most 50 µs, Lua at most 1 ms. The
baseline is the median of 1000 calls of a no-op native tool and a no-op Lua tool through the runner's tool path. The
numbers above are means through `plugin-check`, not that path; the baseline and a ReleaseFast run are still to do.
