//! Opt-in per-frame counters and fixed windows of timing samples.

const std = @import("std");
const ymui = @import("ymui");
const font = @import("font.zig");

const Frame = ymui.Frame;
const Kind = std.meta.Tag(ymui.Command.Kind);

pub const WINDOW_FRAMES = 120;
pub const Reason = enum { initial, input, host, intent, deadline, forced };
pub const Zone = enum { frame, app, layout, measure, paint, composite, present };
pub const Clock = ?std.Io.Timestamp;

pub const AtlasUse = struct { entries: u32 = 0, rows: u32 = 0, resets: u32 = 0, misses: u64 = 0 };

/// Successful SDL renderer API calls. The driver can merge or split them into hardware draws.
pub const Calls = struct {
    clear: u32 = 0,
    draw_color: u32 = 0,
    fill: u32 = 0,
    clip: u32 = 0,
    flush: u32 = 0,
    texture: u32 = 0,
    /// Geometry draws: each one draws the glyphs of a text run.
    geometry: u32 = 0,
    tint: u32 = 0,
    upload: u32 = 0,
    upload_rgba_bytes: u64 = 0,

    pub fn total(calls: Calls) u32 {
        return calls.clear + calls.draw_color + calls.fill + calls.clip + calls.flush +
            calls.texture + calls.geometry + calls.tint + calls.upload;
    }
};

pub const Sample = struct {
    ns: std.EnumArray(Zone, u64) = .initFill(0),
    measure_calls: u32 = 0,
    measure_bytes: u64 = 0,
    calls: Calls = .{},
};

pub const CountingAllocator = @import("allocation_stats.zig").CountingAllocator;

/// The frames that one timing ring keeps.
pub const TIMING_FRAMES = 128;

/// The always-on frame timings, in microseconds. SDL3's renderer exposes no GPU timestamp
/// query, so the GPU pass is the CPU wall time that encodes and submits it: `gpu` is the
/// paint, composite and present (or flush) of a frame, `gpu_submit` the present or flush
/// alone, and `interval` the time between the ends of two frames.
pub const Timing = enum { interval, gpu, gpu_submit };

/// A fixed ring of `TIMING_FRAMES` samples with nearest-rank percentiles (no allocation).
pub const Ring = struct {
    values: [TIMING_FRAMES]u32 = @splat(0),
    len: u32 = 0,
    next: u32 = 0,

    pub fn push(ring: *Ring, value: u32) void {
        std.debug.assert(ring.next < TIMING_FRAMES);
        ring.values[ring.next] = value;
        ring.next = (ring.next + 1) % TIMING_FRAMES;
        if (ring.len < TIMING_FRAMES) ring.len += 1;
    }

    pub fn last(ring: *const Ring) u32 {
        if (ring.len == 0) return 0;
        return ring.values[(ring.next + TIMING_FRAMES - 1) % TIMING_FRAMES];
    }

    /// The nearest-rank `percentile` of the kept samples; 0 when the ring is empty.
    pub fn percentile(ring: *const Ring, value_percentile: u8) u32 {
        std.debug.assert(value_percentile >= 1 and value_percentile <= 100);
        if (ring.len == 0) return 0;
        var sorted: [TIMING_FRAMES]u32 = undefined;
        const kept = sorted[0..ring.len];
        @memcpy(kept, ring.values[0..ring.len]);
        std.mem.sort(u32, kept, {}, std.sort.asc(u32));
        const n: usize = ring.len;
        return kept[@divFloor(n * value_percentile + 99, 100) - 1];
    }
};

pub const Timings = struct {
    rings: std.EnumArray(Timing, Ring) = .initFill(.{}),
    last_end: ?std.Io.Timestamp = null,

    /// Records one frame that ended at `end` and spent `gpu_ns` / `submit_ns` on its GPU pass.
    pub fn record(timings: *Timings, end: std.Io.Timestamp, gpu_ns: u64, submit_ns: u64) void {
        if (timings.last_end) |previous| {
            const interval = previous.durationTo(end).toNanoseconds();
            timings.rings.getPtr(.interval).push(micros_of(@intCast(@max(interval, 0))));
        }
        timings.last_end = end;
        timings.rings.getPtr(.gpu).push(micros_of(gpu_ns));
        timings.rings.getPtr(.gpu_submit).push(micros_of(submit_ns));
    }

    pub fn ring(timings: *const Timings, timing: Timing) *const Ring {
        return timings.rings.getPtrConst(timing);
    }
};

/// Nanoseconds to whole microseconds, saturated to `u32`.
pub fn micros_of(ns: u64) u32 {
    return @intCast(@min(ns / std.time.ns_per_us, std.math.maxInt(u32)));
}

test "gui frame stats: the timing ring keeps the last frames and ranks them" {
    var ring: Ring = .{};
    try std.testing.expectEqual(0, ring.percentile(50));
    for (0..TIMING_FRAMES + 10) |index| ring.push(@intCast(index));
    try std.testing.expectEqual(TIMING_FRAMES, ring.len);
    try std.testing.expectEqual(TIMING_FRAMES + 9, ring.last());
    // The oldest 10 samples were replaced: the kept values are 10..137.
    try std.testing.expectEqual(10 + 63, ring.percentile(50));
    try std.testing.expectEqual(10 + 121, ring.percentile(95));
    var timings: Timings = .{};
    const start: std.Io.Timestamp = .{ .nanoseconds = 1_000_000 };
    timings.record(start, 4_000, 1_000);
    timings.record(.{ .nanoseconds = 17_666_000 }, 5_000, 2_000);
    try std.testing.expectEqual(1, timings.ring(.interval).len);
    try std.testing.expectEqual(16_666, timings.ring(.interval).last());
    try std.testing.expectEqual(5, timings.ring(.gpu).last());
    try std.testing.expectEqual(2, timings.ring(.gpu_submit).last());
}

pub const Report = struct {
    out: *std.Io.Writer,
    memory: *CountingAllocator,
    builds: u64 = 0,
    wakes: u64 = 0,
    first_allocation: u64 = 0,
    count: u8 = 0,
    windows: std.EnumArray(Zone, [WINDOW_FRAMES]u64) = undefined,

    pub fn wait(report: *Report, timeout_ms: ?u32) std.Io.Writer.Error!void {
        try report.out.print("metrics_wait indefinite={d} timeout_ms={?d}\n", .{
            @intFromBool(timeout_ms == null), timeout_ms,
        });
        try report.out.flush();
    }

    pub fn wake(
        report: *Report,
        result: ymui.renderer.Wake,
        sdl_events: u32,
        presents: u64,
    ) std.Io.Writer.Error!void {
        if (sdl_events != 0) report.wakes += 1;
        const row = "metrics_wake result={t} event_wakes={d} sdl_events={d} present={d}\n";
        try report.out.print(row, .{
            std.meta.activeTag(result), report.wakes, sdl_events, presents,
        });
        try report.out.flush();
    }

    pub fn begin(report: *Report) void {
        report.first_allocation = report.memory.snapshot().allocations;
        report.builds += 1;
    }

    pub fn add(
        report: *Report,
        frame: *const Frame,
        sample: *const Sample,
        reason: Reason,
        presents: u64,
        atlas: AtlasUse,
    ) std.Io.Writer.Error!void {
        const out = report.out;
        const mem = report.memory.snapshot();
        try out.print("metrics_frame build={d} present={d} reason={t} ymui_commands={d}", .{
            report.builds, presents, reason, frame.commands.len,
        });
        var kinds: std.EnumArray(Kind, u32) = .initFill(0);
        for (frame.commands) |cmd| {
            const kind = std.meta.activeTag(cmd.kind);
            kinds.set(kind, kinds.get(kind) + 1);
        }
        for (std.enums.values(Kind)) |kind| {
            try out.print(" cmd_{t}={d}", .{ kind, kinds.get(kind) });
        }
        for (std.enums.values(Zone)) |zone| {
            report.windows.getPtr(zone)[report.count] = sample.ns.get(zone);
            try out.print(" {t}_ns={d}", .{ zone, sample.ns.get(zone) });
        }
        inline for (@typeInfo(Calls).@"struct".field_names) |field| {
            try out.print(" sdl_" ++ field ++ "={d}", .{@field(sample.calls, field)});
        }
        try out.print(" measure_calls={d} measure_bytes={d} atlas_entries={d} atlas_rows={d}" ++
            " atlas_resets_total={d} atlas_misses_total={d} allocations={d} live_bytes={d}" ++
            " peak_bytes={d} gpu_ns=na hardware_draws=na", .{
            sample.measure_calls,
            sample.measure_bytes,
            atlas.entries,
            atlas.rows,
            atlas.resets,
            atlas.misses,
            mem.allocations - report.first_allocation,
            mem.live_bytes,
            mem.peak_bytes,
        });
        if (frame.refresh) |source| {
            try out.print(" refresh={s}:{d}", .{ source.file, source.line });
        }
        try out.print(" wake_at_ms={?d}\n", .{frame.wake_at_ms});
        try out.flush();
        report.count += 1;
        if (report.count == WINDOW_FRAMES) try report.finish();
    }

    pub fn finish(report: *Report) std.Io.Writer.Error!void {
        const n: usize = report.count;
        if (n == 0) return;
        try report.out.print("metrics_summary samples={d}", .{n});
        for (std.enums.values(Zone)) |zone| {
            const sorted = report.windows.getPtr(zone)[0..n];
            std.mem.sort(u64, sorted, {}, std.sort.asc(u64));
            try report.out.print(" {t}_ns_p50={d} {t}_ns_p95={d} {t}_ns_max={d}", .{
                zone, sorted[rank(n, 50)], zone, sorted[rank(n, 95)], zone, sorted[n - 1],
            });
        }
        try report.out.writeByte('\n');
        try report.out.flush();
        report.count = 0;
    }
};

/// Nearest rank, converted to a zero-based index.
fn rank(n: usize, percentile: u8) usize {
    std.debug.assert(n > 0 and n <= WINDOW_FRAMES);
    return @divFloor(n * percentile + 99, 100) - 1;
}

test "gui frame stats: percentiles include the last sample in a short window" {
    try std.testing.expectEqual(0, rank(1, 95));
    try std.testing.expectEqual(1, rank(3, 50));
    try std.testing.expectEqual(2, rank(3, 95));
    try std.testing.expectEqual(113, rank(120, 95));
}

test "gui frame stats: idle wakes are not builds or presents" {
    const frame: Frame = .{ .metrics = .cells(1, 1), .commands = &.{}, .data = &.{}, .text = "" };
    var memory = CountingAllocator.init(std.testing.io, std.testing.allocator);
    var buffer: [4096]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    var report: Report = .{ .memory = &memory, .out = &out };
    try report.wait(null);
    try report.wake(.timeout, 0, 0);
    // An exposure can present during the wait without building a frame.
    try report.wake(.timeout, 2, 1);
    const exposed = "metrics_wake result=timeout event_wakes=1 sdl_events=2 present=1\n";
    try std.testing.expect(std.mem.find(u8, out.buffered(), exposed) != null);
    try std.testing.expectEqual(1, report.wakes);
    try std.testing.expectEqual(0, report.builds);
    report.begin();
    var sample: Sample = .{};
    sample.ns.set(.frame, 1000);
    try report.add(&frame, &sample, .initial, 1, .{});
    report.begin();
    sample.ns.set(.frame, 100);
    try report.add(&frame, &sample, .input, 2, .{});
    try report.finish();
    try std.testing.expectEqual(0, report.count);
    try std.testing.expect(std.mem.find(
        u8,
        out.buffered(),
        "build=2 present=2 reason=input ymui_commands=0",
    ) != null);
    try std.testing.expect(std.mem.find(
        u8,
        out.buffered(),
        "samples=2 frame_ns_p50=100 frame_ns_p95=1000 frame_ns_max=1000",
    ) != null);
}

/// The atlas use of `atlas` now.
pub fn atlas_use(atlas: *const font.Atlas) AtlasUse {
    return .{
        .entries = atlas.entries.count(),
        .rows = @as(u32, atlas.shelf_y) + atlas.shelf_height,
        .resets = atlas.resets,
        .misses = atlas.misses,
    };
}

test "gui frame stats: the atlas use of an empty atlas" {
    var atlas: font.Atlas = try .init(std.testing.allocator);
    defer atlas.deinit(std.testing.allocator);
    try std.testing.expectEqual(AtlasUse{}, atlas_use(&atlas));
}
