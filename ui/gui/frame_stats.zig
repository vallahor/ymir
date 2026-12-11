//! Opt-in per-frame counters and fixed windows of timing samples.

const std = @import("std");
const ymui = @import("ymui");
const font = @import("font.zig");

const Frame = ymui.Frame;
const Kind = std.meta.Tag(ymui.Command.Kind);

pub const WINDOW_FRAMES = 120;
pub const Reason = enum { initial, input, host, intent, deadline, forced };
pub const Zone = enum { frame, app, clay, measure, paint, composite, present };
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
