# P7 limits: the limit plugin round trip

The time of one usage event through the scheduler with one Lua `limit` plugin, measured by the Debug timing tests in
`server/src/workers/limit_test.zig`:

- "workers limit route: the persisted limit round trip (Debug timing)": 200 `Scheduler.send` calls of a usage
  message on a private project.db. One call adds the usage to the run, writes the run row, encodes the usage event,
  calls the plugin, decodes its answer and writes one audit row. The plugin is `CAP_SOURCE` of that file: it decodes
  its input and answers `continue`.
- "workers limit route: the parts of one limit round trip (Debug timing)": the same round, then each part alone,
  200 times each.

Run: `YMIR_METRIC_FILE=FILE zig build test -Dfilter='workers limit route: the p'`.

- Build: Debug, Zig 0.17.1. The tests use `std.testing.allocator`. The server's `gpa` in Debug is also a safe
  allocator with the same cost per allocation.
- Machine: Apple M4, macOS (Darwin 25.6.0, arm64).
- Date: 2026-11-21. The table gives each run.

| Round trip, p50 | µs per usage event, each run |
|---|---|
| before | 459.5, 455.6, 437.5, 442.9 |
| after | 146.7, 148.6, 147.1 |

| Part, p50 (µs) | before | after |
|---|---|---|
| encode the plugin input (`limit.input_of`) | 4.2 | 4.2 |
| evaluator: a call of a plugin that does not read its input | 47.0 | 47.6 |
| the plugin call (`CAP_SOURCE`) | 96.7 | 98.5 |
| decode the answer (`limit.answer_of`) | 0.9 | 0.9 |
| db audit row (`limit.audit_write`) | 14.6 | 15.2 |
| run row (`db.run_put`) | 212.8 | 27.6 |

Notes:

- Before, most of the time was allocation, not the plugin. `run_put` encoded the run row (about 1 KB of JSON) into a
  growing heap buffer: about 160 µs of its 213 µs. With a fixed buffer the same encode is 9.5 µs. The usage event
  also made a new arena, so each of its blocks came from `gpa` again: about 120 µs per event.
- After: `run_put` encodes a row of at most 4096 bytes on the stack (`Run.encode_to`); a longer row allocates as
  before. The scheduler keeps one arena for the limit calls of usage events and resets it after each event, with at
  most 1 MiB kept (`Scheduler.usage_arena`). A nested usage event takes its own arena.
- The plugin call is now the main cost: about 48 µs is the evaluator's fixed cost of a call (the copy of the
  template and the dispatch, see p8_plugins.md), the rest is the plugin's `json.decode` and `json.encode`.
- p99 stays at 2.5 to 3.7 ms in every run, before and after: a few rounds are slow. This was not examined.
- These are Debug numbers. A speed claim needs a ReleaseFast measurement; none was made here.
