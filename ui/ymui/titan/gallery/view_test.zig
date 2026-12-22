//! Black-box tests of a retained row. The reference builds the same children without a view.
const std = @import("std");
const Button = @import("../controls/kit_button.zig");
const context = @import("ymui").context;
const component = @import("ymui").component;
const element = @import("ymui").element;
const renderer = @import("ymui").renderer;
const Testing = @import("ymui").testing.Testing;
const view = @import("ymui").view;
const Context = context.Context;
const gpa = std.testing.allocator;

const Row = struct {
    retained: bool = true,
    top: f32 = 1,
    generation: u64 = 1,
    title: []const u8 = "First",
    builds: u32 = 0,
    clicks: u32 = 0,

    pub fn run(row: *Row, ctx: *Context) context.Error!void {
        _ = try component.column_begin(ctx, @src(), .{ .width = .grow, .height = .grow });
        _ = try element.box_begin(ctx, @src(), .{ .height = .{ .fixed = row.top } });
        element.box_end(ctx);
        _ = try component.row_begin(ctx, @src(), .{
            .width = .{ .fixed = 40 },
            .height = .{ .fixed = 4 },
            .fill = .surface,
            .clip_x = true,
        });
        if (!row.retained or try view.begin(ctx, @src(), row.generation)) {
            defer if (row.retained) view.end(ctx);
            row.builds += 1;
            _ = try element.label(ctx, @src(), row.title, .{ .tag = "caption" });
            if (try Button.wide(ctx, @src(), "Open", .{ .tag = "open" })) row.clicks += 1;
        }
        component.row_end(ctx);
        _ = try element.label(ctx, @src(), "After the row", .{});
        component.column_end(ctx);
    }
};

const Probe = struct {
    ctx: *Context,
    screen: Testing,

    fn init(options: context.Options) !Probe {
        return .{ .ctx = try Context.create(gpa, options), .screen = .init(gpa, .cells(80, 40)) };
    }

    fn deinit(p: *Probe) void {
        p.screen.deinit();
        p.ctx.destroy(gpa);
    }

    const FrameError = context.Error ||
        error{ LayoutFailed, DuplicateId, NestedSettingsRow, UnnamedToggle } ||
        std.Io.Writer.Error;

    fn frame(p: *Probe, row: *Row) FrameError!void {
        _ = try renderer.run_frame(p.ctx, &p.screen, row);
    }
};

/// Compare the public geometry while its context is current, not after the other frame.
fn compare_frame(full: *Probe, full_row: *Row, kept: *Probe, kept_row: *Row) !void {
    try full.frame(full_row);
    const expected = try Testing.center_of(full.ctx, "open");
    try kept.frame(kept_row);
    try std.testing.expectEqualStrings(full.screen.recorded(), kept.screen.recorded());
    try std.testing.expectEqual(
        full.screen.snapshot_hash(full.ctx),
        kept.screen.snapshot_hash(kept.ctx),
    );
    try std.testing.expectEqual(expected, try Testing.center_of(kept.ctx, "open"));
    const id = kept.ctx.find_tag("open") orelse return error.MissingTag;
    try std.testing.expectEqual(1, kept.ctx.tabs.stops.items.len);
    try std.testing.expectEqual(id, kept.ctx.tabs.stops.items[0].id);
}

test "ymui view: replay moves commands, tags and tab stops with the row" {
    var full = try Probe.init(.{});
    defer full.deinit();
    var kept = try Probe.init(.{});
    defer kept.deinit();
    var full_row: Row = .{ .retained = false };
    var kept_row: Row = .{};
    try compare_frame(&full, &full_row, &kept, &kept_row);
    try compare_frame(&full, &full_row, &kept, &kept_row);
    const before = try Testing.center_of(kept.ctx, "open");
    const builds = kept_row.builds;
    const replays = kept.ctx.views.total.replays;
    full_row.top += 5;
    kept_row.top = full_row.top;
    try compare_frame(&full, &full_row, &kept, &kept_row);
    try std.testing.expectEqual(builds, kept_row.builds);
    try std.testing.expectEqual(replays + 1, kept.ctx.views.total.replays);
    const moved = try Testing.center_of(kept.ctx, "open");
    try std.testing.expectEqual(before.y + 5, moved.y);

    // Both runs receive the same physical click after the retained button moved.
    try full.screen.click(moved);
    try kept.screen.click_tag(kept.ctx, "open");
    try compare_frame(&full, &full_row, &kept, &kept_row);
    try std.testing.expectEqual(1, full_row.clicks);
    try std.testing.expectEqual(1, kept_row.clicks);
}

test "ymui view: a changed input rebuilds once and replays the new output" {
    var full = try Probe.init(.{});
    defer full.deinit();
    var kept = try Probe.init(.{});
    defer kept.deinit();
    var full_row: Row = .{ .retained = false };
    var kept_row: Row = .{};
    try compare_frame(&full, &full_row, &kept, &kept_row);
    try compare_frame(&full, &full_row, &kept, &kept_row);
    const builds = kept_row.builds;
    full_row.title = "Second and longer";
    kept_row.title = full_row.title;
    kept_row.generation += 1;
    try compare_frame(&full, &full_row, &kept, &kept_row);
    try std.testing.expectEqual(builds + 1, kept_row.builds);
    const replays = kept.ctx.views.total.replays;
    try compare_frame(&full, &full_row, &kept, &kept_row);
    try std.testing.expectEqual(replays + 1, kept.ctx.views.total.replays);
    try std.testing.expectEqual(builds + 1, kept_row.builds);
}

test "ymui view: compare detects a missed input generation" {
    const saved = std.testing.log_level;
    defer std.testing.log_level = saved;
    std.testing.log_level = .err;
    var p = try Probe.init(.{ .view_compare = true });
    defer p.deinit();
    var row: Row = .{};
    try p.frame(&row);
    try p.frame(&row);
    try std.testing.expect(p.ctx.views.total.compares > 0);
    try std.testing.expectEqual(0, p.ctx.views.total.mismatches);
    const compares = p.ctx.views.total.compares;
    row.title = "Wrong"; // Same length and unchanged generation; the text bytes still matter.
    try p.frame(&row);
    try std.testing.expectEqual(compares + 1, p.ctx.views.total.compares);
    try std.testing.expectEqual(1, p.ctx.views.total.mismatches);
}

test "ymui view: replay keeps the wake deadline until a build is due" {
    const Scene = struct {
        pub fn run(_: @This(), ctx: *Context) context.Error!void {
            _ = try component.row_begin(ctx, @src(), .{});
            if (try view.begin(ctx, @src(), 0)) {
                defer view.end(ctx);
                if (ctx.now_ms < 32) ctx.wake_at(32, @src());
                _ = try element.label(ctx, @src(), "Later", .{});
            }
            component.row_end(ctx);
        }
    };
    var p = try Probe.init(.{});
    defer p.deinit();
    _ = try renderer.run_frame(p.ctx, &p.screen, Scene{});
    _ = try renderer.run_frame(p.ctx, &p.screen, Scene{});
    try std.testing.expectEqual(1, p.ctx.views.total.replays);
    try std.testing.expectEqual(32, p.ctx.wake_at_ms.?);
    _ = try renderer.run_frame(p.ctx, &p.screen, Scene{});
    try std.testing.expectEqual(2, p.ctx.views.total.builds);
    try std.testing.expectEqual(null, p.ctx.wake_at_ms);
}

const ManyRows = struct {
    count: u32,

    pub fn run(scene: ManyRows, ctx: *Context) context.Error!void {
        for (0..scene.count) |i| {
            _ = try component.row_begin(ctx, @src(), .{
                .key = .{ .number = i },
                .width = .{ .fixed = 3 },
                .height = .{ .fixed = 1 },
            });
            if (try view.begin(ctx, @src(), 0)) {
                defer view.end(ctx);
                _ = try element.label(ctx, @src(), "x", .{});
            }
            component.row_end(ctx);
        }
    }
};

test "ymui view: simultaneous rows fit through VIEWS_MAX only" {
    var p = try Probe.init(.{});
    defer p.deinit();
    _ = try renderer.run_frame(p.ctx, &p.screen, ManyRows{ .count = view.VIEWS_MAX });
    const overflow: ManyRows = .{ .count = view.VIEWS_MAX + 1 };
    try std.testing.expectError(error.ViewsFull, renderer.run_frame(p.ctx, &p.screen, overflow));
}

const Budget = struct {
    suffix: bool = false,
    builds: u32 = 0,

    pub fn run(scene: *Budget, ctx: *Context) context.Error!void {
        _ = try component.column_begin(ctx, @src(), .{ .width = .grow, .height = .grow });
        _ = try component.row_begin(ctx, @src(), .{
            .width = .{ .fixed = 40 },
            .height = .{ .fixed = 1 },
        });
        if (try view.begin(ctx, @src(), 0)) {
            defer view.end(ctx);
            scene.builds += 1;
            for (0..8) |i| {
                _ = try element.label(ctx, @src(), "a", .{ .key = .{ .number = i } });
            }
        }
        component.row_end(ctx);
        if (scene.suffix) {
            for (0..9) |i| {
                _ = try element.label(ctx, @src(), "b", .{ .key = .{ .number = i } });
            }
        }
        component.column_end(ctx);
    }
};

/// Overflows a budget of 16 inside a view that builds, after a label that fits.
const Overflow = struct {
    pub fn run(_: *Overflow, ctx: *Context) context.Error!void {
        _ = try component.column_begin(ctx, @src(), .{ .width = .grow, .height = .grow });
        _ = try element.label(ctx, @src(), "first", .{});
        _ = try component.row_begin(ctx, @src(), .{
            .width = .{ .fixed = 40 },
            .height = .{ .fixed = 1 },
        });
        if (try view.begin(ctx, @src(), 0)) {
            defer view.end(ctx);
            for (0..32) |i| {
                _ = try element.label(ctx, @src(), "a", .{ .key = .{ .number = i } });
            }
        }
        component.row_end(ctx);
        component.column_end(ctx);
    }
};

// no reference test: the reference app exits on a full element budget.
test "ymui view: a frame out of elements draws what fits and returns the frame" {
    var p = try Probe.init(.{ .elements_max = 16, .draw_on_overflow = true });
    defer p.deinit();
    var scene: Overflow = .{};
    for (0..3) |_| {
        const frame = try renderer.run_frame(p.ctx, &p.screen, &scene);
        var first: u32 = 0;
        for (frame.commands) |item| {
            if (item.kind != .text) continue;
            if (std.mem.eql(u8, frame.bytes(item.kind.text.text), "first")) first += 1;
        }
        try std.testing.expectEqual(1, first);
        const source = p.ctx.overflow_source orelse return error.NoOverflowSource;
        try std.testing.expectEqualStrings("view_test.zig", std.fs.path.basename(source.file));
        try std.testing.expect(p.ctx.overflow_logged);
    }
}

/// Takes one state slot per row; `tail` is after the rows.
const StateRows = struct {
    rows: u32,

    pub fn run(scene: *StateRows, ctx: *Context) context.Error!void {
        _ = try component.column_begin(ctx, @src(), .{ .width = .grow, .height = .grow });
        for (0..scene.rows) |i| {
            const id = try element.label(ctx, @src(), "row", .{ .key = .{ .number = i } });
            _ = try ctx.state(u32, id, 0, 0);
        }
        _ = try element.label(ctx, @src(), "tail", .{ .tag = "tail" });
        component.column_end(ctx);
    }
};

test "ymui view: a full state store draws a notice and the next small frame is whole" {
    var p = try Probe.init(.{ .state_slots_max = 16, .draw_on_overflow = true });
    defer p.deinit();
    var scene: StateRows = .{ .rows = 17 };
    for (0..3) |_| {
        _ = try renderer.run_frame(p.ctx, &p.screen, &scene);
        const id = p.ctx.find_tag(renderer.STATE_FULL_TAG) orelse return error.NoNotice;
        const notice = p.ctx.box_of(id) orelse return error.NoNotice;
        try std.testing.expect(notice.width > 0 and notice.height > 0);
        try std.testing.expect(p.ctx.find_tag("tail") == null);
    }
    scene.rows = 16;
    _ = try renderer.run_frame(p.ctx, &p.screen, &scene);
    try std.testing.expect(p.ctx.find_tag("tail") != null);
    try std.testing.expect(p.ctx.find_tag(renderer.STATE_FULL_TAG) == null);
}

test "ymui view: a full state store is an error without draw_on_overflow" {
    var p = try Probe.init(.{ .state_slots_max = 16 });
    defer p.deinit();
    var scene: StateRows = .{ .rows = 17 };
    try std.testing.expectError(
        error.StateFull,
        renderer.run_frame(p.ctx, &p.screen, &scene),
    );
}

fn expect_budget(options: context.Options, expected: context.Error) !void {
    var p = try Probe.init(options);
    defer p.deinit();
    var scene: Budget = .{};
    _ = try renderer.run_frame(p.ctx, &p.screen, &scene);
    _ = try renderer.run_frame(p.ctx, &p.screen, &scene);
    try std.testing.expect(p.ctx.views.total.replays > 0);
    const builds = scene.builds;
    // Each group fits alone, but all 17 labels cannot fit a budget of 16.
    scene.suffix = true;
    try std.testing.expectError(expected, renderer.run_frame(p.ctx, &p.screen, &scene));
    try std.testing.expectEqual(builds, scene.builds);
}

test "ymui view: replayed commands share the command budget with immediate siblings" {
    try expect_budget(.{ .commands_max = 16 }, error.CommandsFull);
}

test "ymui view: replayed elements share the element budget with immediate siblings" {
    try expect_budget(.{ .elements_max = 16 }, error.ElementsFull);
}

// no reference test: the reference app has no element API
// (git grep -n "fn div" a0301b53d -- src: 0 hits)
test "ymui view: VIEWS_MAX is 32 and nested views match uncached output" {
    try std.testing.expectEqual(@as(usize, 32), view.VIEWS_MAX);
    const Nested = struct {
        retained: bool = true,
        outer_key: u64 = 1,
        inner_key: u64 = 1,
        outer_builds: u32 = 0,
        inner_builds: u32 = 0,

        pub fn run(n: *@This(), ctx: *Context) context.Error!void {
            _ = try component.column_begin(ctx, @src(), .{ .width = .grow, .height = .grow });
            // Keep pointer (0, 0) outside the cached outer view.
            _ = try element.box_begin(ctx, @src(), .{ .height = .{ .fixed = 1 } });
            element.box_end(ctx);
            _ = try component.column_begin(ctx, @src(), .{ .width = .{ .fixed = 40 } });
            if (!n.retained or try view.begin(ctx, @src(), n.outer_key)) {
                defer if (n.retained) view.end(ctx);
                n.outer_builds += 1;
                _ = try element.label(ctx, @src(), "Outer", .{});
                _ = try component.row_begin(ctx, @src(), .{ .width = .{ .fixed = 30 } });
                if (!n.retained or try view.begin(ctx, @src(), n.inner_key)) {
                    defer if (n.retained) view.end(ctx);
                    n.inner_builds += 1;
                    _ = try element.label(ctx, @src(), "Inner", .{});
                }
                component.row_end(ctx);
            }
            component.column_end(ctx);
            component.column_end(ctx);
        }
    };
    var full = try Probe.init(.{});
    defer full.deinit();
    var kept = try Probe.init(.{});
    defer kept.deinit();
    var full_scene: Nested = .{ .retained = false };
    var kept_scene: Nested = .{};

    for (0..3) |_| {
        _ = try renderer.run_frame(full.ctx, &full.screen, &full_scene);
        _ = try renderer.run_frame(kept.ctx, &kept.screen, &kept_scene);
        try std.testing.expectEqualStrings(full.screen.recorded(), kept.screen.recorded());
    }
    try std.testing.expectEqual(@as(u32, 1), kept_scene.outer_builds);
    try std.testing.expectEqual(@as(u32, 1), kept_scene.inner_builds);

    // Changing only outer_key rebuilds outer while inner still replays!
    kept_scene.outer_key += 1;
    _ = try renderer.run_frame(full.ctx, &full.screen, &full_scene);
    _ = try renderer.run_frame(kept.ctx, &kept.screen, &kept_scene);
    try std.testing.expectEqualStrings(full.screen.recorded(), kept.screen.recorded());
    try std.testing.expectEqual(@as(u32, 2), kept_scene.outer_builds);
    try std.testing.expectEqual(@as(u32, 1), kept_scene.inner_builds);
}
