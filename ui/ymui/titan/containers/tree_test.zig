const std = @import("std");
const tree_file = @import("tree.zig");
const context = @import("ymui").context;
const event = @import("ymui").event;
const metrics = @import("ymui").metrics;
const Testing = @import("ymui").testing.Testing;
const equal = std.testing.expectEqual;
const expect = std.testing.expect;
const gpa = std.testing.allocator;

const NODES: []const tree_file.Node = &.{
    .{ .label = "Root", .tag = "root", .disclosure_tag = "root_arrow" },
    .{ .label = "Leaf", .tag = "leaf", .parent = 0, .depth = 1 },
    .{ .label = "Lazy", .tag = "lazy", .parent = 0, .depth = 1, .lazy_children = 3 },
    .{ .label = "Blocked", .tag = "blocked", .parent = 0, .depth = 1, .disabled = true },
    .{ .label = "Other", .tag = "other" },
};

const Screen = struct {
    nodes: []const tree_file.Node = NODES,
    state: tree_file.State = .{},
    got: tree_file.Result = .{},
    mode: @import("../layout/List.zig").Mode = .single,
    loads: u8 = 0,

    pub fn run(screen: *Screen, ctx: *context.Context) tree_file.Error!void {
        const got = try tree_file.tree(ctx, @src(), screen.nodes, &screen.state, .{
            .tag = "tree",
            .rows = 5,
            .mode = screen.mode,
        });
        if (got.load != null) screen.loads += 1;
        if (got.toggled != null or got.activated != null or got.changed or got.load != null) {
            screen.got = got;
        }
    }
};

const Probe = struct {
    runner: Testing,
    ctx: *context.Context,
    screen: Screen = .{},

    fn init(frame: metrics.Metrics) !Probe {
        return .{ .runner = .init(gpa, frame), .ctx = try .create(gpa, .{}) };
    }

    fn deinit(probe: *Probe) void {
        probe.runner.deinit();
        probe.ctx.destroy(gpa);
    }

    fn settle(probe: *Probe) !void {
        _ = try probe.runner.settle(probe.ctx, &probe.screen);
    }

    fn key(probe: *Probe, code: event.KeyCode) !void {
        try probe.runner.press_key(code, .{});
        try probe.settle();
    }

    fn click(probe: *Probe, tag: []const u8, mods: event.Modifiers) !void {
        const point = probe.box(tag).center();
        for ([_]event.ButtonAction{ .press, .release }) |action| {
            try probe.runner.push(.{ .mouse = .{
                .button = .left,
                .position = point,
                .action = action,
                .mods = mods,
            } });
        }
        try probe.settle();
    }

    fn box(probe: *const Probe, tag: []const u8) metrics.Rect {
        return probe.ctx.box_of(probe.ctx.find_tag(tag).?).?;
    }
};

test "ymui tree: in cells a collapsed node draws no children and its arrow opens it" {
    var probe: Probe = try .init(.cells(30, 12));
    defer probe.deinit();
    try probe.settle();
    try equal(null, probe.ctx.find_tag("leaf"));
    try equal(1, probe.box("other").y);
    try probe.runner.click_tag(probe.ctx, "root_arrow");
    try probe.settle();
    try equal(1, probe.box("leaf").y);
    try equal(4, probe.box("other").y);
    try expect(std.mem.find(u8, probe.runner.recorded(), "│") != null);
    try probe.runner.click_tag(probe.ctx, "blocked");
    try probe.settle();
    try equal(0, probe.screen.state.selected.?);
    try probe.runner.click_tag(probe.ctx, "root_arrow");
    try probe.settle();
    try equal(null, probe.ctx.find_tag("leaf"));
}

test "ymui tree: pixels record rows; arrows, lazy load, and Enter use original indices" {
    const frame: metrics.Metrics = .pixels(.{ .width = 300, .height = 200 }, 1);
    var probe: Probe = try .init(frame);
    defer probe.deinit();
    try probe.settle();
    const gap = frame.gap(.menu_row_gap);
    try equal(metrics.Rect{ .width = 300, .height = 5 * 28 + 4 * gap }, probe.box("tree"));
    try equal(16, probe.box("root_arrow").width);
    try probe.key(.tab);
    try probe.key(.down);
    try equal(0, probe.screen.state.selected.?);
    try probe.key(.right);
    try equal(0, probe.screen.got.toggled.?);
    try equal(28 + gap, probe.box("leaf").y);
    try expect(std.mem.find(u8, probe.runner.recorded(), "Leaf") != null);
    try probe.key(.right);
    try equal(1, probe.screen.state.selected.?);
    try probe.key(.down);
    try equal(2, probe.screen.state.selected.?);
    try probe.key(.right);
    try equal(tree_file.Load{ .node = 2, .count = 3 }, probe.screen.got.load.?);
    try probe.key(.enter);
    try equal(2, probe.screen.got.activated.?);
    try probe.key(.left);
    try equal(2, probe.screen.got.toggled.?);
    try probe.key(.left);
    try equal(0, probe.screen.state.selected.?);
    try probe.key(.left);
    try equal(0, probe.screen.got.toggled.?);
    try equal(null, probe.ctx.find_tag("lazy"));
    try probe.key(.end);
    try equal(4, probe.screen.state.selected.?);
    try probe.key(.up);
    try equal(0, probe.screen.state.selected.?);
}

test "ymui tree: keep selections when a branch closes or lazy children arrive" {
    var probe: Probe = try .init(.cells(35, 14));
    defer probe.deinit();
    probe.screen.mode = .multiple;
    try probe.settle();
    try probe.click("root_arrow", .{});
    try probe.click("leaf", .{});
    try probe.click("other", .{ .shift = true });
    const state = &probe.screen.state;
    const selected = &state.multiple;
    try expect(selected.contains(@fromBackingInt(1)));
    try expect(selected.contains(@fromBackingInt(2)));
    try expect(!selected.contains(@fromBackingInt(3)));
    try expect(selected.contains(@fromBackingInt(4)));
    try probe.click("root_arrow", .{});
    try equal(null, probe.ctx.find_tag("leaf"));
    try expect(selected.contains(@fromBackingInt(1)));
    try expect(selected.contains(@fromBackingInt(4)));
    try probe.click("root_arrow", .{});
    try probe.click("lazy", .{ .ctrl = true });
    try expect(!selected.contains(@fromBackingInt(2)));
    try probe.key(.right);
    try equal(1, probe.screen.loads);
    try probe.key(.left);
    try probe.key(.right);
    try equal(1, probe.screen.loads);
    state.retry_load(@fromBackingInt(2));
    try probe.settle();
    try equal(2, probe.screen.loads);

    var loaded: [NODES.len + 1]tree_file.Node = undefined;
    @memcpy(loaded[0..3], NODES[0..3]);
    @memcpy(loaded[4..], NODES[3..]);
    loaded[2].lazy_children = 0;
    loaded[3] = .{ .label = "Loaded", .tag = "loaded", .parent = 2, .depth = 2 };
    state.insert_positions(NODES.len, 3, 1);
    probe.screen.nodes = &loaded;
    try probe.settle();
    try equal(2, probe.screen.loads);
    try expect(selected.contains(@fromBackingInt(1)));
    try expect(selected.contains(@fromBackingInt(5)));
    try expect(!selected.contains(@fromBackingInt(3)));
    try expect(!state.pending_loads.isSet(2));
    try probe.key(.right);
    try probe.key(.enter);
    try equal(3, probe.screen.got.activated.?);
    try expect(selected.contains(@fromBackingInt(5)));
}

test "ymui tree: reject a depth beyond the limit and a parent outside the current path" {
    var probe: Probe = try .init(.cells(20, 10));
    defer probe.deinit();
    var nodes: [tree_file.DEPTH_MAX + 1]tree_file.Node = undefined;
    for (&nodes, 0..) |*node, index| {
        node.* = .{
            .label = "Node",
            .depth = @intCast(index),
            .parent = if (index == 0) null else @intCast(index - 1),
        };
    }
    probe.screen.nodes = nodes[0..tree_file.DEPTH_MAX];
    try probe.settle();
    probe.screen.nodes = &nodes;
    try std.testing.expectError(error.InvalidTree, probe.settle());
    nodes[1].parent = 1;
    probe.screen.nodes = nodes[0..2];
    try std.testing.expectError(error.InvalidTree, probe.settle());
}
