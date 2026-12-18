//! The perf HUD: a small overlay of the frame rate, the frame and pass times, the process CPU
//! and RSS, and the per-frame work (allocations, layout nodes, render commands, atlas resets).
//! It turns on with `--perf-hud`, `YMIR_PERF_HUD=1` or `Hud.toggle`. The text refreshes every
//! `REFRESH_MS` into fixed line buffers: the HUD allocates nothing per frame. The renderer draws
//! the lines with SDL's built-in debug font (`window.zig`), so it needs no glyph atlas.
const std = @import("std");
const frame_stats = @import("frame_stats.zig");
const process_metrics = @import("process_metrics.zig");

pub const LINES = 4;
pub const LINE_BYTES_MAX = 80;
/// The FPS window, the process sample and the text refresh at this interval.
pub const REFRESH_MS: u64 = 500;

/// The counters of the last built frame.
pub const FrameCounts = struct {
    layout_ns: u64 = 0,
    paint_ns: u64 = 0,
    nodes: u32 = 0,
    commands: u32 = 0,
    atlas_resets: u32 = 0,
};

/// The values of `YMIR_PERF_HUD` that turn the HUD on; any other value leaves it off.
const EnvOn = enum { @"1", true, on, yes };

pub fn enabled_by_env(value: []const u8) bool {
    return std.meta.stringToEnum(EnvOn, value) != null;
}

pub const Hud = struct {
    enabled: bool = false,
    counts: FrameCounts = .{},
    /// Allocations of the last built frame (counted by the caller's allocator boundary).
    allocations: u64 = 0,
    frames: u32 = 0,
    window_start_ms: u64 = 0,
    fps: f32 = 0,
    cpu_percent: f32 = 0,
    rss_bytes: u64 = 0,
    last_cpu_ns: u64 = 0,
    lines: [LINES][LINE_BYTES_MAX + 1]u8 = @splat(@splat(0)),
    line_lens: [LINES]u8 = @splat(0),

    pub fn toggle(hud: *Hud) void {
        hud.* = .{ .enabled = !hud.enabled };
    }

    pub fn note_frame(hud: *Hud, counts: FrameCounts) void {
        hud.counts = counts;
        hud.frames +|= 1;
    }

    pub fn note_allocations(hud: *Hud, allocations: u64) void {
        hud.allocations = allocations;
    }

    /// True when `refresh` has new values to compute at `now_ms`.
    pub fn due(hud: *const Hud, now_ms: u64) bool {
        return hud.enabled and now_ms >= hud.window_start_ms +| REFRESH_MS;
    }

    /// Ends one FPS window at `now_ms`, takes a process sample (null keeps the last values)
    /// and formats the lines.
    pub fn refresh(
        hud: *Hud,
        now_ms: u64,
        timings: *const frame_stats.Timings,
        process: ?process_metrics.Sample,
    ) void {
        const elapsed_ms = now_ms -| hud.window_start_ms;
        if (hud.window_start_ms != 0 and elapsed_ms > 0) {
            const frames: f32 = @floatFromInt(hud.frames);
            hud.fps = frames * 1000.0 / @as(f32, @floatFromInt(elapsed_ms));
            if (process) |sample| {
                const cpu_ns = sample.cpu_time_ns -| hud.last_cpu_ns;
                const wall_ns: f32 = @floatFromInt(elapsed_ms * std.time.ns_per_ms);
                if (hud.last_cpu_ns != 0) {
                    hud.cpu_percent = @as(f32, @floatFromInt(cpu_ns)) * 100.0 / wall_ns;
                }
            }
        }
        if (process) |sample| {
            hud.last_cpu_ns = sample.cpu_time_ns;
            hud.rss_bytes = sample.rss_bytes;
        }
        hud.window_start_ms = now_ms;
        hud.frames = 0;
        hud.format_lines(timings);
    }

    fn format_lines(hud: *Hud, timings: *const frame_stats.Timings) void {
        const interval = timings.ring(.interval);
        const ms_per_us = 1.0 / 1000.0;
        const p50: f32 = @as(f32, @floatFromInt(interval.percentile(50))) * ms_per_us;
        const p95: f32 = @as(f32, @floatFromInt(interval.percentile(95))) * ms_per_us;
        const mib: f32 = @as(f32, @floatFromInt(hud.rss_bytes)) / (1024.0 * 1024.0);
        hud.set_line(0, std.mem.printSentinel(&hud.lines[0], "FPS {d:.1}  frame p50 {d:.2}" ++
            " p95 {d:.2} ms", .{ hud.fps, p50, p95 }, 0));
        hud.set_line(1, std.mem.printSentinel(&hud.lines[1], "layout {d}us paint {d}us gpu {d}us" ++
            " submit {d}us", .{
            frame_stats.micros_of(hud.counts.layout_ns),
            frame_stats.micros_of(hud.counts.paint_ns),
            timings.ring(.gpu).percentile(50),
            timings.ring(.gpu_submit).percentile(50),
        }, 0));
        hud.set_line(2, std.mem.printSentinel(&hud.lines[2], "cpu {d:.1}%  rss {d:.1} MiB" ++
            "  allocs/frame {d}", .{ hud.cpu_percent, mib, hud.allocations }, 0));
        hud.set_line(3, std.mem.printSentinel(&hud.lines[3], "nodes {d}  cmds {d}" ++
            "  atlas resets {d}", .{
            hud.counts.nodes, hud.counts.commands, hud.counts.atlas_resets,
        }, 0));
    }

    /// Keeps the length of a line that `printSentinel` wrote into `hud.lines[index]`.
    fn set_line(hud: *Hud, index: u32, printed: error{NoSpaceLeft}![:0]u8) void {
        std.debug.assert(index < LINES);
        const text = printed catch blk: {
            // A line over the buffer is cut, never dropped.
            hud.lines[index][LINE_BYTES_MAX] = 0;
            break :blk hud.lines[index][0..LINE_BYTES_MAX :0];
        };
        hud.line_lens[index] = @intCast(text.len);
    }

    pub fn line(hud: *const Hud, index: u32) [:0]const u8 {
        std.debug.assert(index < LINES);
        return hud.lines[index][0..hud.line_lens[index] :0];
    }
};

const testing = std.testing;

test "perf hud: the environment values that turn it on" {
    try testing.expect(enabled_by_env("1"));
    try testing.expect(enabled_by_env("on"));
    try testing.expect(!enabled_by_env("0"));
    try testing.expect(!enabled_by_env(""));
}

test "perf hud: a refresh computes FPS and CPU and formats every line" {
    var hud: Hud = .{};
    hud.toggle();
    try testing.expect(hud.enabled);
    try testing.expect(hud.due(1000));
    var timings: frame_stats.Timings = .{};
    timings.record(.{ .nanoseconds = 0 }, 2_000_000, 500_000);
    timings.record(.{ .nanoseconds = 16_000_000 }, 2_000_000, 500_000);
    hud.refresh(1000, &timings, .{ .pid = 1, .rss_bytes = 64 << 20, .cpu_time_ns = 1_000_000 });
    for (0..30) |_| hud.note_frame(.{
        .layout_ns = 812_000,
        .paint_ns = 1_500_000,
        .nodes = 1234,
        .commands = 567,
        .atlas_resets = 2,
    });
    hud.note_allocations(3);
    try testing.expect(!hud.due(1400));
    try testing.expect(hud.due(1500));
    hud.refresh(1500, &timings, .{ .pid = 1, .rss_bytes = 128 << 20, .cpu_time_ns = 251_000_000 });
    try testing.expectEqualStrings("FPS 60.0  frame p50 16.00 p95 16.00 ms", hud.line(0));
    const pass_line = "layout 812us paint 1500us gpu 2000us submit 500us";
    try testing.expectEqualStrings(pass_line, hud.line(1));
    try testing.expectEqualStrings("cpu 50.0%  rss 128.0 MiB  allocs/frame 3", hud.line(2));
    try testing.expectEqualStrings("nodes 1234  cmds 567  atlas resets 2", hud.line(3));
    hud.toggle();
    try testing.expect(!hud.enabled);
    try testing.expect(!hud.due(10_000));
}
