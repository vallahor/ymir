const std = @import("std");
const context = @import("ymui").context;
const element = @import("ymui").element;
const metrics = @import("ymui").metrics;
const Testing = @import("ymui").testing.Testing;

const gpa = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const modes = [_]metrics.Metrics{ .cells(60, 30), .pixels(.{ .width = 480, .height = 440 }, 1) };
const EmptyState = @import("empty_state.zig");
const cut_label = @import("cut_label.zig");
const loading_row = @import("loading_row.zig");
const progress = @import("progress.zig");
const stat_tile = @import("stat_tile.zig");
const status_dot = @import("status_dot.zig");

const Parts = struct {
    retried: u32 = 0,

    pub fn run(parts: *Parts, ctx: *context.Context) context.Error!void {
        _ = try element.box_begin(ctx, @src(), .{ .direction = .column, .width = .grow });
        defer element.box_end(ctx);
        try loading_row.show(ctx, @src(), "Loading runs", .{ .tag = "loading" });
        try status_dot.show(ctx, @src(), .success, "Running", .{ .tag = "dot", .text = true });
        try stat_tile.show(ctx, @src(), "Turns", "128", .{ .tag = "tile", .detail = "today" });
        if (try EmptyState.failure("Cannot load runs").description("The host is not running.")
            .action_tag("retry").show(ctx, @src())) parts.retried += 1;
        try progress.progress_bar(ctx, @src(), 0.5, .{
            .tag = "bar",
            .track = .medium,
            .tick = 1,
        });
    }
};

test "titan status parts: the loading, dot, tile and failure states draw their text" {
    for (modes) |frame_metrics| {
        const ctx = try context.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var view: Testing = .init(gpa, frame_metrics);
        defer view.deinit();
        var parts: Parts = .{};
        _ = try view.settle(ctx, &parts);
        for ([_][]const u8{
            "Loading runs", "Running", "Turns", "128", "today", "Cannot load runs",
        }) |text| try expect(std.mem.find(u8, view.recorded(), text) != null);
        const bar = ctx.box_of(ctx.find_tag("bar").?).?;
        try expectEqual(frame_metrics.px(6, 1), bar.height);
        try view.click_tag(ctx, "retry");
        _ = try view.settle(ctx, &parts);
        try expectEqual(1, parts.retried);
    }
}

test "titan cut_label: cut_end keeps whole codepoints inside the room" {
    // Text has a size only inside a frame.
    const Probe = struct {
        buffer: [64]u8 = undefined,
        whole: bool = false,
        short: []const u8 = "",

        pub fn run(probe: *@This(), ctx: *context.Context) context.Error!void {
            _ = try element.label(ctx, @src(), "x", .{});
            probe.whole = !cut_label.cut_end(ctx, .ui, "ééé", 3, &probe.buffer).cut;
            probe.short = cut_label.cut_end(ctx, .ui, "éééééé", 4, &probe.buffer).text;
        }
    };
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var view: Testing = .init(gpa, modes[0]);
    defer view.deinit();
    var probe: Probe = .{};
    _ = try view.settle(ctx, &probe);
    try expect(probe.whole);
    try std.testing.expectEqualStrings("ééé…", probe.short);
}

test "titan status_dot: a dot without its text names the state in a tooltip" {
    const Dot = struct {
        pub fn run(_: *@This(), ctx: *context.Context) context.Error!void {
            try status_dot.show(ctx, @src(), .danger, "Stopped", .{ .tag = "dot" });
        }
    };
    for (modes) |frame_metrics| {
        const ctx = try context.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var view: Testing = .init(gpa, frame_metrics);
        defer view.deinit();
        var dot: Dot = .{};
        _ = try view.settle(ctx, &dot);
        try expect(std.mem.find(u8, view.recorded(), "Stopped") == null);
        const box = ctx.box_of(ctx.find_tag("dot").?).?;
        try view.push(.{ .motion = .{ .position = box.center() } });
        _ = try view.settle(ctx, &dot);
        view.clock_ms += 2_000;
        _ = try view.settle(ctx, &dot);
        try expect(std.mem.find(u8, view.recorded(), "Stopped") != null);
    }
}
