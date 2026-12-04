# PROF1: one input and its server work

[Native window](window.txt) · [offscreen control](offscreen.txt). Both are raw output from
`profile_routes`, not estimates from a screenshot. Each has 31 records, no drops and no
unmatched IDs. These are single-route observations, not a latency distribution for users.

In the window sample, Enter is action 4. It produces frame 2, request 2 (`turn/start`),
11 durable session appends, one turn and one tool call. The result reaches frame 3.
That frame takes 7.662 ms wall and 4.208 ms on the drawing thread, makes 626 counted SDL
calls and uploads 45,400 RGBA bytes. Opening the tool row (action 23) refers to the same
turn and slot, not another tool invocation. The wheel changes the timeline offset. Changes
loads `fixture.zig` using request 3; 9.432 ms is the diff service span, not click-to-display.

## Run and read the sample

With Zig 0.17.1, `git` on PATH, the release fff library, and `YMIR_SCRATCH` set to a private
absolute directory:

```sh
zig build profile_routes -Dgui -Doptimize=ReleaseFast -Dstrip=false -j2 -- window
zig build profile_routes -Dgui -Doptimize=ReleaseFast -Dstrip=false -j2 -- offscreen
```

The driver creates a disposable Git project with one untracked file and a private runner
session. A deterministic provider emits 36 lines of text and one read result; the runner
assigns the real IDs and writes to SQLite. The GUI and runner share one process and one
awake clock. Session read and diff use direct runner dispatch: no socket, host queue or
live provider latency is included. Nothing is added to the application protocol.

`aid` joins an action to its frames and request. `turn` and `slot` are numeric hashes of
the runner IDs. `id` is the frame number, request ID or durable sequence depending on phase.
Spans can nest; sort by `awake_ns` for start order. A DB span ends when the session append
returns, not after an individual SQL statement. `thread_cpu_ns`, `sdl_calls` and
`upload_bytes` apply to frames only. SDL counts are renderer calls, not hardware draws.
The recorder keeps the first 256 records and reports later records as drops.

## ReleaseFast cost

Same drawable and unchanged app state, 3 paired batches, 30 measured frames per arm and
one discarded warm-up each time. Order: off/on, on/off, off/on. The frame probe includes
CPU and wall clocks, existing SDL counters and the record write. Mailbox, serialization
and DB throughput are not measured by this control.

| Target | Median of the three batch p50s, off | On | On − off |
|---|---:|---:|---:|
| Offscreen | 122.750 µs | 123.334 µs | +0.584 µs (+0.48%) |
| Window | 8.034 ms | 8.006 ms | −0.028 ms (−0.35%) |

The window result is within batch variation, not a speedup. See the raw files for all p95s
and maxima. In a separate ReleaseFast `bench_elements -- 24 32` run, each of old, new,
cached, list_1000, build and empty recorded **0 allocations in 2,400 frames**.

## Provenance and limits

- Source `7d4b05989b44ac881cdfbc992ed97cc1913b26f8`, native arm64, symbols retained.
  Binary SHA-256 `7ec53e4a452b9ea2b710b57f41a42bb126a35e7ab97848a596edb7daa0259be6`;
  Mach-O UUID `5260A49B-EDAC-338E-A924-563F76DCF0DF`. Apple M4, 16 GiB, macOS 27.2.1,
  Git 2.56.1. Logical size 960 × 540. Refresh, drawable scale and effective VSync not sampled.
- **Missing GPU data.** Instruments Metal System Trace launched the private executable and
  recorded command-buffer submissions. The independent capture has no verified join from a
  recorder frame ID to a Metal command buffer. No GPU duration or hardware draw count is
  reported. CPU wall time includes waits. These forced frames are not an idle or memory test.
- U6 correctness control (separate, not timed): the fixture in the [audit](../ui-audit-1204.md)
  had 26 modified and four added Zig files. Eight current `vcs/diff` replies matched the
  saved reply byte-for-byte: 313,211 bytes including newline, SHA-256
  `a5208045fd0416d9c1a56f6b027cf09725cc9f78bf7d1a2c034d49630e060a23`. Do not compare the
  small diff timing above with U6's published service times.
