//! StatusBadge (L4): a Ymir status badge built strictly from Titan's `Ymir.Badge` with a closed
//! semantic level enum mapped to YmirDS badge variants. Zero per-frame allocations.

const std = @import("std");
const titan = @import("titan");
const ymir_ds = @import("ymir_ds.zig");

const Ymir = ymir_ds.Ymir;
const YmirDS = ymir_ds.YmirDS;

pub const Cx = Ymir.Context;
pub const a11y_role: titan.command.Semantic = Ymir.Badge.a11y_role;
pub const component_name = "status_badge";

/// Semantic status level mapped to `YmirDS.BadgeVariant`.
pub const Level = enum(u8) { neutral, ok, warn, failed };

pub const Options = struct {
    label: []const u8,
    level: Level = .neutral,
    key: titan.Key = .none,
    tag: []const u8 = "",
    size: ?titan.tokens.ControlSize = .sm,
    overrides: Ymir.Badge.Overrides = .{},
    slots: Ymir.Badge.Slots = .{},
};

pub fn variant_for(level: Level) YmirDS.BadgeVariant {
    return switch (level) {
        .neutral => .neutral,
        .ok => .ok,
        .warn => .warn,
        .failed => .failed,
    };
}

pub fn show(
    cx: *Cx,
    src: std.builtin.SourceLocation,
    options: Options,
) titan.parts.Error!Ymir.Badge.Response {
    return Ymir.Badge.show(cx, src, .{
        .label = options.label,
        .variant = variant_for(options.level),
        .key = options.key,
        .tag = options.tag,
        .size = options.size,
        .overrides = options.overrides,
        .slots = options.slots,
    });
}

const BadgeApp = struct {
    runtime: *titan.Runtime,
    theme: *const Ymir.Theme,
    level: Level,
    label: []const u8,

    pub fn run(app: *BadgeApp, ctx: *titan.Context) titan.parts.Error!void {
        var frame = app.runtime.begin_frame(ctx, null);
        var cx = Ymir.context(&frame, app.theme);
        _ = try show(&cx, @src(), .{
            .label = app.label,
            .level = app.level,
            .tag = "ymir_status_badge",
        });
        _ = app.runtime.end_frame();
    }
};

test "status_badge: maps all semantic levels in both pixel and cell units" {
    const gpa = std.testing.allocator;
    const cases = [_]struct { level: Level, label: []const u8, unit: titan.tokens.Unit }{
        .{ .level = .neutral, .label = "idle", .unit = .pixel },
        .{ .level = .ok, .label = "ready", .unit = .pixel },
        .{ .level = .warn, .label = "late", .unit = .cell },
        .{ .level = .failed, .label = "offline", .unit = .cell },
    };
    for (cases) |case| {
        var runtime: titan.Runtime = try .init(gpa, .{});
        defer runtime.deinit(gpa);
        const theme = try ymir_ds.compile_targino(.{ .unit = case.unit });
        var app: BadgeApp = .{
            .runtime = &runtime,
            .theme = &theme,
            .level = case.level,
            .label = case.label,
        };
        const metrics: titan.Metrics = switch (case.unit) {
            .pixel => .pixels(.{ .width = 400, .height = 200 }, 1),
            .cell => .cells(80, 24),
        };
        var h: titan.testing.TestHarness(BadgeApp) = try .init(gpa, .{ .metrics = metrics });
        defer h.deinit();
        _ = try h.settle(&app);
        try std.testing.expectEqual(1, h.snapshot.count(.by_role(.status, case.label)));
    }
}
