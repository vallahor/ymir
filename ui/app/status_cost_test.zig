//! Session cost in the status row after a read, an event, and a session switch.

const std = @import("std");
const ymui = @import("ymui");
const wire = @import("ymir_client").wire;
const App = @import("app.zig").App;
const link = @import("link.zig");

const testing = std.testing;
const gpa = testing.allocator;
const metrics = [_]ymui.Metrics{
    .cells(100, 20),
    .pixels(.{ .width = 900, .height = 500 }, 1),
};

fn expect_cost(app: *App, expected: ?[]const u8) !void {
    for (metrics) |size| {
        const ctx = try ymui.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var renderer: ymui.testing.Testing = .init(gpa, size);
        defer renderer.deinit();
        _ = try renderer.settle(ctx, app);
        for ([_][]const u8{ "timeline", "prompt_card", "composer_footer", "status" }) |tag| {
            const id = ctx.find_tag(tag) orelse return error.MissingRegion;
            const box = ctx.box_of(id) orelse return error.MissingBox;
            try testing.expect(box.width > 0);
            try testing.expect(box.height > 0);
        }
        const record = renderer.recorded();
        if (expected) |label| {
            try testing.expect(std.mem.find(u8, record, label) != null);
        } else {
            try testing.expect(std.mem.findScalar(u8, record, '$') == null);
        }
    }
}

fn read_stats(app: *App, comptime fields: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const json = "{\"session\":{\"id\":\"a\",\"status\":\"idle\",\"last_seq\":0}" ++ fields ++ "}";
    const result = try std.json.parseFromSliceLeaky(
        wire.SessionReadResult,
        arena.allocator(),
        json,
        .{ .ignore_unknown_fields = true },
    );
    app.status.set_stats(result.stats);
}

fn update(app: *App, comptime id: []const u8, comptime data: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const json = "{\"session\":\"" ++ id ++ "\",\"type\":\"stats.updated\",\"data\":" ++
        data ++ "}";
    const event = try std.json.parseFromSliceLeaky(wire.Event, arena.allocator(), json, .{});
    _ = try link.apply(app, arena.allocator(), .{ .event = event });
}

test "status cost: no label before stats, without cost or with unpriced calls" {
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("a");
    try expect_cost(&app, null);
    try read_stats(&app, "");
    try expect_cost(&app, null);
    try read_stats(&app, ",\"stats\":{\"tokens\":5}");
    try expect_cost(&app, null);
    try read_stats(&app, ",\"stats\":{\"cost\":0}");
    try expect_cost(&app, null);
    try read_stats(&app, ",\"stats\":{\"cost\":0,\"cost_accounting\":{\"unknown\":1}}");
    try expect_cost(&app, null);
    try update(&app, "a", "{\"context_window\":4096}");
    try expect_cost(&app, null);
}

test "status cost: a priced zero in session stats and an explicit zero update show two decimals" {
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("a");
    try read_stats(&app, ",\"stats\":{\"cost\":0,\"cost_accounting\":{\"unknown\":0}}");
    try expect_cost(&app, "\"$0.00\"");
    try update(&app, "a", "{\"cost\":2}");
    try expect_cost(&app, "\"$2.00\"");
    try update(&app, "a", "{\"cost\":0}");
    try expect_cost(&app, "\"$0.00\"");
}

test "status cost: positive session stats round to cents" {
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("a");
    try read_stats(&app, ",\"stats\":{\"cost\":1.236}");
    try expect_cost(&app, "\"$1.24\"");
}

test "status cost: switching sessions clears the price and ignores late updates" {
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("a");
    try update(&app, "a", "{\"cost\":3.5}");
    try expect_cost(&app, "\"$3.50\"");
    try app.set_current("b");
    try expect_cost(&app, null);
    try update(&app, "a", "{\"cost\":9}");
    try expect_cost(&app, null);
}
