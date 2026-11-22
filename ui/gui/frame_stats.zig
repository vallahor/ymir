//! The numbers of `ymir --metrics`: the time of each frame, the draw commands of each kind and
//! the use of the glyph atlas. The frames of one window (`WINDOW_FRAMES`) add up to one line on
//! the standard error, so the output stays bounded. Nothing leaves the machine.

const std = @import("std");
const ymui = @import("ymui");
const font = @import("font.zig");

const Frame = ymui.Frame;
const Kind = std.meta.Tag(ymui.Command.Kind);

/// The frames that one line sums.
pub const WINDOW_FRAMES = 120;

/// The atlas after a frame: its entries, the rows its shelves take and its resets.
pub const AtlasUse = struct {
    entries: u32 = 0,
    rows: u32 = 0,
    resets: u32 = 0,
};

pub const Stats = struct {
    frames: u32 = 0,
    /// The time from the start of a frame's build to the end of its present.
    time_us_total: u64 = 0,
    time_us_max: u64 = 0,
    draws: std.EnumArray(Kind, u64) = .initFill(0),
    /// The atlas after the last frame.
    atlas: AtlasUse = .{},

    /// Adds one frame that took `time_us`.
    pub fn add(stats: *Stats, frame: *const Frame, time_us: u64, atlas: AtlasUse) void {
        std.debug.assert(stats.frames < WINDOW_FRAMES);
        stats.frames += 1;
        stats.time_us_total += time_us;
        stats.time_us_max = @max(stats.time_us_max, time_us);
        for (frame.commands) |command| {
            const kind = std.meta.activeTag(command.kind);
            stats.draws.set(kind, stats.draws.get(kind) + 1);
        }
        stats.atlas = atlas;
    }

    /// The window holds `WINDOW_FRAMES` frames: write it.
    pub fn full(stats: *const Stats) bool {
        return stats.frames >= WINDOW_FRAMES;
    }

    /// Writes one line for the frames since the last write, then starts a new window. With no
    /// frame it writes nothing.
    pub fn write(stats: *Stats, out: *std.Io.Writer) std.Io.Writer.Error!void {
        if (stats.frames == 0) return;
        const frames: u64 = stats.frames;
        const average_ms = @as(f64, @floatFromInt(stats.time_us_total / frames)) / 1000;
        const max_ms = @as(f64, @floatFromInt(stats.time_us_max)) / 1000;
        try out.print("metrics: {d} frames, frame ms avg {d:.2} max {d:.2}, draws per frame", .{
            frames,
            average_ms,
            max_ms,
        });
        for (std.enums.values(Kind)) |kind| {
            try out.print(" {t} {d}", .{ kind, @divFloor(stats.draws.get(kind), frames) });
        }
        const atlas = stats.atlas;
        try out.print(", atlas {d}/{d} entries {d}/{d} rows {d} resets\n", .{
            atlas.entries,
            font.ENTRIES_MAX,
            atlas.rows,
            font.ATLAS_SIDE,
            atlas.resets,
        });
        try out.flush();
        stats.* = .{};
    }
};

/// The stats of a frame loop and the writer of their lines.
pub const Report = struct {
    stats: Stats = .{},
    out: *std.Io.Writer,

    /// Adds a frame; a full window goes out as one line.
    pub fn add(
        report: *Report,
        frame: *const Frame,
        time_us: u64,
        atlas: AtlasUse,
    ) std.Io.Writer.Error!void {
        report.stats.add(frame, time_us, atlas);
        if (report.stats.full()) try report.stats.write(report.out);
    }

    /// Writes the frames of the last window that is not full.
    pub fn finish(report: *Report) std.Io.Writer.Error!void {
        try report.stats.write(report.out);
    }
};

/// The microseconds from `start` until now, on the awake clock.
pub fn elapsed_us(io: std.Io, start: std.Io.Timestamp) u64 {
    return @intCast(@max(start.untilNow(io, .awake).toMicroseconds(), 0));
}

/// The atlas use of `atlas` now.
pub fn atlas_use(atlas: *const font.Atlas) AtlasUse {
    return .{
        .entries = atlas.entries.count(),
        .rows = @as(u32, atlas.shelf_y) + atlas.shelf_height,
        .resets = atlas.resets,
    };
}

test "gui frame stats: a window of frames is one bounded line, and the next starts empty" {
    const color: ymui.command.Rgba = .{ .a = 0xff };
    const commands = [_]ymui.Command{
        .{ .box = .{}, .kind = .{ .rectangle = .{ .color = color } } },
        .{ .box = .{}, .kind = .{ .rectangle = .{ .color = color } } },
        .{
            .box = .{},
            .kind = .{ .text = .{ .text = .{ .start = 0, .len = 2 }, .color = color } },
        },
    };
    const frame: Frame = .{
        .metrics = .cells(10, 2),
        .commands = &commands,
        .data = &.{},
        .text = "hi",
    };
    var stats: Stats = .{};
    var buffer: [512]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    // No frame: no line.
    try stats.write(&out);
    try std.testing.expectEqual(0, out.buffered().len);

    stats.add(&frame, 2000, .{ .entries = 10, .rows = 40, .resets = 0 });
    stats.add(&frame, 3500, .{ .entries = 12, .rows = 48, .resets = 1 });
    try std.testing.expect(!stats.full());
    try stats.write(&out);
    try std.testing.expectEqualStrings(
        "metrics: 2 frames, frame ms avg 2.75 max 3.50, draws per frame rectangle 2 border 0 " ++
            "text 1 image 0 scissor_start 0 scissor_end 0 overlay_start 0 overlay_end 0 " ++
            "custom 0, atlas 12/4096 entries 48/1024 rows 1 resets\n",
        out.buffered(),
    );
    try std.testing.expectEqual(0, stats.frames);
    try std.testing.expectEqual(0, stats.draws.get(.rectangle));

    for (0..WINDOW_FRAMES) |_| stats.add(&frame, 1000, .{});
    try std.testing.expect(stats.full());
}

test "gui frame stats: the atlas use of an empty atlas" {
    var atlas: font.Atlas = try .init(std.testing.allocator);
    defer atlas.deinit(std.testing.allocator);
    try std.testing.expectEqual(AtlasUse{}, atlas_use(&atlas));
}
