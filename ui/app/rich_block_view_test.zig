//! Record rich reply fences through the measured timeline in both display units.
const std = @import("std");
const ymui = @import("ymui");
const ymir_client = @import("ymir_client");
const timeline_view = @import("timeline_view.zig");
const Timeline = ymir_client.timeline.Timeline;
const Context = ymui.Context;
const Testing = ymui.testing.Testing;
const gpa = std.testing.allocator;
const expect = std.testing.expect;
const equal = std.testing.expectEqual;

const METRICS = [_]ymui.Metrics{ .cells(72, 24), .pixels(.{ .width = 640, .height = 480 }, 1) };
const CHART =
    \\```chart
    \\{"type":"line","title":"Latency","series":[{"name":"p50","points":[[0,1],[1,5],[2,3]]}]}
    \\```
;

const Screen = struct {
    arena: std.heap.ArenaAllocator = .init(gpa),
    timeline: Timeline = .init(gpa),
    view: timeline_view.View = .{},

    fn load(screen: *Screen, body: []const u8) !void {
        const arena = screen.arena.allocator();
        const json = try arena.print(
            "{{\"snapshot_seq\":1,\"session\":{{\"id\":\"s\",\"status\":\"idle\",\"last_seq\":1}}," ++
                "\"items\":[{{\"id\":\"a\",\"kind\":\"agent_message\",\"status\":\"completed\"," ++
                "\"data\":{{\"text\":{f}}}}}]}}",
            .{std.json.fmt(body, .{})},
        );
        const snapshot = try std.json.parseFromSliceLeaky(
            ymir_client.wire.Snapshot,
            arena,
            json,
            .{ .ignore_unknown_fields = true },
        );
        try screen.timeline.load(arena, snapshot);
    }

    fn deinit(screen: *Screen) void {
        screen.view.deinit(gpa);
        screen.timeline.deinit();
        screen.arena.deinit();
    }

    pub fn run(screen: *Screen, ctx: *Context) !void {
        try timeline_view.draw(&screen.view, gpa, &screen.timeline, ctx, .{
            .lines = 24,
            .focused = false,
            .open = true,
            .width = ctx.metrics.size.width,
        });
    }
};

fn box_of(ctx: *const Context, tag: []const u8) !ymui.metrics.Rect {
    const id = ctx.find_tag(tag) orelse return error.TagNotFound;
    return ctx.box_of(id) orelse error.TagNotFound;
}

fn has(output: []const u8, needle: []const u8) bool {
    return std.mem.find(u8, output, needle) != null;
}

fn expect_block(body: []const u8, tag: []const u8, needle: []const u8) !void {
    for (METRICS) |metrics| {
        var screen: Screen = .{};
        defer screen.deinit();
        try screen.load(body);
        const ctx = try Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var testing: Testing = .init(gpa, metrics);
        defer testing.deinit();
        _ = try testing.settle(ctx, &screen);
        try expect(has(testing.recorded(), needle));
        const box = try box_of(ctx, "rich_block");
        try expect(box.width <= metrics.size.width and box.width > metrics.size.width / 2);
        try equal(@import("rich_block_view.zig").height(ctx, box.width), box.height);
        try expect((try box_of(ctx, tag)).width > 0);
        try equal(1, screen.view.rich_cache.parses);
        _ = try ymui.renderer.run_frame(ctx, &testing, &screen);
        try equal(1, screen.view.rich_cache.parses);
        try equal(box, try box_of(ctx, "rich_block"));
    }
}

test "rich_block_view: record a chart in cells and pixels" {
    try expect_block(CHART, "rich_chart", "Latency");
}

test "rich_block_view: record a plot in cells and pixels" {
    try expect_block(
        "```plot\n{\"y\":{\"label\":\"Distance\"},\"marks\":[" ++
            "{\"type\":\"line\",\"data\":[[0,1],[2,3],[4,2]]}]}\n```",
        "rich_plot",
        "Distance",
    );
}

test "rich_block_view: record a table in cells and pixels" {
    try expect_block("```table\nCity,Count\nPerth,12\nOslo,9\n```", "rich_table", "Perth");
}
