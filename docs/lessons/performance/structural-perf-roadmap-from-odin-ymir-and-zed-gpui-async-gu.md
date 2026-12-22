# Structural perf roadmap from Odin Ymir and Zed GPUI: async GUI RPC, 1-shot session open, server offload

- Created: 2026-12-08
- Updated: 2026-12-08
- Verified: not yet

## Symptom

Native Zig Ymir feels slower and less responsive than Odin Ymir despite ReleaseFast binaries.

## Cause

Zig wire port put 82 blocking client.call() sites on GUI main thread, 6-RPC session waterfalls, and single-threaded server git/Tree-sitter/SQLite. Odin Ymir used async RPC + workers + P1/P2/P3 budgets; GPUI uses BackgroundExecutor + MetalAtlas.

## Fix

Queue 3 structural perf lanes after current wave: (1) PERF-ASYNC-WIRE-GUI: multiplexed non-blocking request table in ui/client/client.zig removing blocking client.call() from GUI main thread; (2) PERF-SESSION-SNAPSHOT-1SHOT: single-packet host subscribe/open returning model+settings+stats+queue+items so switch & send work on frame 1 (<5ms); (3) PERF-SERVER-OFFLOAD: background worker offload in host/runner for vcs/diff, usage_summary, files/find + verify Odin P1/P2/P3 shaping/warm-view/4ms budget in timeline_view.zig.

## Where

- `ui/client/client.zig`
- `ui/app/services/link.zig`
- `server/src/host/host.zig`
- `server/src/runner/runner.zig`
