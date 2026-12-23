//! The ink of a key cap against its box, in the physical pixels that the painter draws: the
//! insets of the digits and of the key names, at each scale, with the native and the embedded
//! faces.

const std = @import("std");
const ymui = @import("ymui");
const titan = @import("titan");
const font = @import("font.zig");
const paint = @import("paint.zig");
const SoftCanvas = @import("soft_canvas.zig");

const gpa = std.testing.allocator;
const elements = titan.elements;
const KeyHint = titan.components.KeyHint;
const BACKGROUND: ymui.command.Rgba = .{ .r = 0xff, .b = 0xff, .a = 0xff };
const LOGICAL: ymui.metrics.Size = .{ .width = 900, .height = 60 };
const NAMES = [_][]const u8{
    "1",     "2",   "3", "4", "5", "6", "7", "8", "9",
    "⌘K",
    "Cmd+K", "Esc",
    "⌘⇧P",
};
/// The names of one character: their ink is in the middle on both axes.
const DIGIT_COUNT = 9;
/// Ink is a pixel that the glyph covers at least by half, not the pale edge of a round.
const INK_PERCENT = 50;

const Measure = struct {
    fonts: *const font.Fonts,
    scale: paint.Scale,

    pub fn measure_text(
        m: *Measure,
        role: ymui.metrics.TextRole,
        bytes: []const u8,
    ) ymui.metrics.Size {
        return paint.measure(m.fonts, role, bytes, m.scale);
    }

    pub fn measure_label(
        m: *Measure,
        label: ymui.metrics.LabelType,
        bytes: []const u8,
    ) ymui.metrics.Size {
        return paint.measure_label(m.fonts, label, bytes, m.scale);
    }
};

/// The physical pixels from a side of a cap to its ink.
const Insets = struct { left: i32, right: i32, top: i32, bottom: i32 };

/// The first pixel and the one after the last, on each axis.
const Bounds = struct {
    x0: u32 = std.math.maxInt(u32),
    y0: u32 = std.math.maxInt(u32),
    x1: u32 = 0,
    y1: u32 = 0,

    fn add(b: *Bounds, x: u32, y: u32) void {
        b.x0 = @min(b.x0, x);
        b.y0 = @min(b.y0, y);
        b.x1 = @max(b.x1, x + 1);
        b.y1 = @max(b.y1, y + 1);
    }
};

fn difference(a: [4]u8, b: [4]u8) u32 {
    var most: u32 = 0;
    for (a[0..3], b[0..3]) |x, y| most = @max(most, @abs(@as(i32, x) - y));
    return most;
}

fn insets_of(
    box: ymui.metrics.Rect,
    density: f32,
    caps: *const SoftCanvas,
    full: *const SoftCanvas,
) !Insets {
    const width = caps.picture.width;
    const x0: u32 = @intFromFloat(@floor(box.x * density) - 1);
    const y0: u32 = @intFromFloat(@floor(box.y * density) - 1);
    const x1: u32 = @intFromFloat(@ceil((box.x + box.width) * density) + 1);
    const y1: u32 = @intFromFloat(@ceil((box.y + box.height) * density) + 1);
    const back: [4]u8 = .{ BACKGROUND.r, BACKGROUND.g, BACKGROUND.b, 255 };
    var most: u32 = 0;
    var cap: Bounds = .{};
    for (y0..y1) |y| for (x0..x1) |x| {
        const i = (y * width + x) * 4;
        const under = caps.picture.pixels[i..][0..4].*;
        if (difference(under, back) > 0) cap.add(@intCast(x), @intCast(y));
        most = @max(most, difference(under, full.picture.pixels[i..][0..4].*));
    };
    if (most == 0) return error.MissingInk;
    var ink: Bounds = .{};
    for (y0..y1) |y| for (x0..x1) |x| {
        const i = (y * width + x) * 4;
        const delta = difference(
            caps.picture.pixels[i..][0..4].*,
            full.picture.pixels[i..][0..4].*,
        );
        if (delta * 100 >= most * INK_PERCENT) ink.add(@intCast(x), @intCast(y));
    };
    return .{
        .left = @as(i32, @intCast(ink.x0)) - @as(i32, @intCast(cap.x0)),
        .right = @as(i32, @intCast(cap.x1)) - @as(i32, @intCast(ink.x1)),
        .top = @as(i32, @intCast(ink.y0)) - @as(i32, @intCast(cap.y0)),
        .bottom = @as(i32, @intCast(cap.y1)) - @as(i32, @intCast(ink.y1)),
    };
}

fn expect_centered(fonts: *const font.Fonts, scale: paint.Scale, picked: bool) !void {
    var atlas: font.Atlas = try .init(gpa);
    defer atlas.deinit(gpa);
    const ctx = try ymui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var measure: Measure = .{ .fonts = fonts, .scale = scale };
    const events: ymui.EventList = .empty;
    try ymui.context.begin(ctx, .{
        .metrics = ymui.Metrics.pixels(scale.logical, scale.ui).with_density(scale.density),
        .events = &events,
        .measure = .of(&measure),
    });
    _ = try ymui.element.box_begin(ctx, @src(), .{ .gap = .sm, .padding = .sm });
    {
        var tree = elements.open(ctx);
        defer tree.close();
        for (NAMES, 0..) |name, i| {
            const cap = if (picked) KeyHint.new_picked(name) else KeyHint.new(name);
            try tree.lower(ctx, cap.key(i).tag(name).at(@src()));
        }
    }
    ymui.element.box_end(ctx);
    const frame = try ymui.context.end(ctx);

    const width: u32 = @intFromFloat(@ceil(scale.logical.width * scale.density));
    const height: u32 = @intFromFloat(@ceil(scale.logical.height * scale.density));
    const resources: paint.Resources = .{ .fonts = fonts, .atlas = &atlas };
    var full: SoftCanvas = try .init(gpa, width, height, &atlas, BACKGROUND);
    defer full.deinit(gpa);
    try paint.paint(&frame, &full, resources, scale, BACKGROUND);
    // The same frame with clear text: only the caps.
    const commands = try gpa.dupe(ymui.Command, frame.commands);
    defer gpa.free(commands);
    for (commands) |*command| {
        if (command.kind == .text) command.kind.text.color.a = 0;
    }
    var under = frame;
    under.commands = commands;
    var caps: SoftCanvas = try .init(gpa, width, height, &atlas, BACKGROUND);
    defer caps.deinit(gpa);
    try paint.paint(&under, &caps, resources, scale, BACKGROUND);

    var baseline: ?i32 = null;
    for (NAMES, 0..) |name, i| {
        const id = ctx.find_tag(name) orelse return error.MissingCap;
        const box = ctx.box_of(id) orelse return error.MissingCap;
        const insets = try insets_of(box, scale.density, &caps, &full);
        errdefer std.debug.print("key cap {s} at {d} x {d}, picked {}: {}\n", .{
            name, scale.density, scale.ui, picked, insets,
        });
        try std.testing.expect(@abs(insets.left - insets.right) <= 1);
        if (i < DIGIT_COUNT) try std.testing.expect(@abs(insets.top - insets.bottom) <= 1);
        // The embedded face has no command key: that glyph goes below the baseline.
        if (std.mem.find(u8, name, "⌘") != null) continue;
        try std.testing.expectEqual(baseline orelse insets.bottom, insets.bottom);
        baseline = insets.bottom;
    }
}

test "gui paint: the ink of a key cap has equal opposite insets at each scale" {
    for ([_]bool{ true, false }) |native| {
        var fonts: font.Fonts = if (native) try .init_system() else try .init();
        defer fonts.deinit();
        for ([_]paint.Scale{
            .{ .logical = LOGICAL },
            .{ .logical = LOGICAL, .density = 1.25 },
            .{ .logical = LOGICAL, .density = 2 },
            .{ .logical = LOGICAL, .ui = 1.25 },
            .{ .logical = LOGICAL, .density = 2, .ui = 1.1 },
        }) |scale| {
            for ([_]bool{ false, true }) |picked| try expect_centered(&fonts, scale, picked);
        }
    }
}
