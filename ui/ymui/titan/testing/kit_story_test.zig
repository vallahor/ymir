//! The page parts through whole frames in pixels, in a narrow window and in cells: the layout
//! lint, the keys, the pointer and the text that does not fit.

const std = @import("std");
const metrics = @import("ymui").metrics;
const KitStory = @import("kit_story.zig");
const harness = @import("harness.zig");

const components = @import("../components.zig");
const context = @import("ymui").context;
const element = @import("ymui").element;
const progress = @import("../content/progress.zig");

const Harness = harness.TestHarness(KitStory);
const Id = @import("ymui").Id;
const gpa = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const modes = [_]metrics.Metrics{
    .pixels(.{ .width = 800, .height = 1000 }, 1),
    .pixels(.{ .width = 360, .height = 1000 }, 1),
    .cells(100, 60),
    .cells(44, 60),
};

fn id_of(h: *const Harness, tag: []const u8) !Id {
    return h.ctx.find_tag(tag) orelse error.TagNotFound;
}

fn box_of(h: *const Harness, tag: []const u8) !metrics.Rect {
    return h.ctx.box_of(try id_of(h, tag)) orelse error.TagNotFound;
}

fn click(h: *Harness, story: *KitStory, tag: []const u8) !void {
    _ = try h.click_at(story, (try box_of(h, tag)).center());
}

test "titan kit story: every part passes the layout lint, also narrow and in cells" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    for (modes) |frame_metrics| {
        var h: Harness = try .init(gpa, .{ .metrics = frame_metrics, .reduce_motion = true });
        defer h.deinit();
        var story: KitStory = .{};
        _ = try h.settle(&story);
        const page = try h.lint_frame(&story, arena.allocator(), &.{});
        for (page.faults) |fault| std.debug.print("{f}\n", .{fault});
        try expectEqual(0, page.faults.len);
        // Long text stays in its part, and the trailing controls share one edge (D3).
        const width = frame_metrics.size.width;
        for ([_][]const u8{ "row", "row_long", "chip", "bar", "card" }) |tag| {
            const box = try box_of(&h, tag);
            try expect(box.x + box.width <= width);
        }
        const short = try box_of(&h, "stage");
        const long = try box_of(&h, "stage_long");
        try expectEqual(short.x + short.width, long.x + long.width);
    }
}

test "titan kit story: the pointer reaches each action and not the part behind it" {
    for (modes) |frame_metrics| {
        var h: Harness = try .init(gpa, .{ .metrics = frame_metrics, .reduce_motion = true });
        defer h.deinit();
        var story: KitStory = .{};
        _ = try h.settle(&story);
        try click(&h, &story, "stage");
        try expectEqual(1, story.stage);
        try expectEqual(0, story.row_opened);
        try expectEqual(try id_of(&h, "stage"), h.ctx.focus);
        const row = try box_of(&h, "row");
        _ = try h.click_at(&story, .{ .x = row.x + row.width / 4, .y = row.center().y });
        try expectEqual(1, story.row_opened);
        try expectEqual(try id_of(&h, "row"), h.ctx.focus);
        for ([_][]const u8{ "push", "add", "retry", "web" }) |tag| try click(&h, &story, tag);
        for ([_]u32{ story.pushes, story.adds, story.retries, story.web }) |count|
            try expectEqual(1, count);
        // A passive label of the bar is not a command.
        try click(&h, &story, "sync");
        try expectEqual(1, story.pushes);
    }
}

test "titan kit story: the toolbar arrows pass over its text" {
    var h: Harness = try .init(gpa, .{ .metrics = modes[0], .reduce_motion = true });
    defer h.deinit();
    var story: KitStory = .{};
    _ = try h.settle(&story);
    try click(&h, &story, "branch");
    for (0..2) |_| _ = try h.key(&story, .right, .{});
    _ = try h.key(&story, .enter, .{});
    try expectEqual(1, story.pushes);
}

test "titan kit story: the popover list moves, picks, acts and gives the focus back" {
    for (modes) |frame_metrics| {
        var h: Harness = try .init(gpa, .{ .metrics = frame_metrics, .reduce_motion = true });
        defer h.deinit();
        var story: KitStory = .{};
        _ = try h.settle(&story);
        try click(&h, &story, "opener");
        const card = try box_of(&h, "choices");
        try expect(card.x >= 0 and card.x + card.width <= frame_metrics.size.width);
        // The cursor starts on the checked row; Delete fires its action and keeps the list.
        _ = try h.key(&story, .delete, .{});
        try expectEqual(2, story.removed);
        try expect(story.open);
        // Down passes the rule and the disabled row.
        _ = try h.key(&story, .down, .{});
        _ = try h.key(&story, .enter, .{});
        try expectEqual(5, story.picked);
        try expect(!story.open);
        try expectEqual(try id_of(&h, "opener"), h.ctx.focus);

        try click(&h, &story, "opener");
        story.removed = null;
        try click(&h, &story, "remove");
        try expectEqual(2, story.removed);
        try expect(story.open);
        try click(&h, &story, "alpha");
        try expectEqual(1, story.picked);
        try expect(!story.open);

        try click(&h, &story, "opener");
        _ = try h.key(&story, .escape, .{});
        try expect(!story.open);
        try expectEqual(try id_of(&h, "opener"), h.ctx.focus);
    }
}

test "titan kit story: the popover list shows its loading, failed and empty states" {
    for ([_]metrics.Metrics{ modes[0], modes[3] }) |frame_metrics| {
        for ([_]@FieldType(KitStory, "popover_state"){
            .{ .loading = "Loading sessions" },
            .{ .failed = "Cannot load" },
            .{ .empty = "No sessions here" },
        }) |state| {
            var h: Harness = try .init(gpa, .{ .metrics = frame_metrics, .reduce_motion = true });
            defer h.deinit();
            var story: KitStory = .{ .popover_state = state };
            _ = try h.settle(&story);
            try click(&h, &story, "opener");
            const text = switch (state.?) {
                inline else => |text| text,
            };
            const frame = try h.frame(&story);
            try expect(std.mem.find(u8, frame.text, text) != null);
            _ = try h.key(&story, .escape, .{});
            try expect(!story.open);
        }
    }
}
test "titan kit story: the popover list keeps the focus when its content changes" {
    for (modes) |frame_metrics| {
        var h: Harness = try .init(gpa, .{ .metrics = frame_metrics, .reduce_motion = true });
        defer h.deinit();
        var story: KitStory = .{ .popover_state = .{ .loading = "Loading sessions" } };
        _ = try h.settle(&story);
        try click(&h, &story, "opener");
        // The items come after the list opened: the cursor starts on the checked row.
        story.popover_state = null;
        _ = try h.settle(&story);
        _ = try h.key(&story, .down, .{});
        _ = try h.key(&story, .enter, .{});
        try expectEqual(5, story.picked);
        try expectEqual(try id_of(&h, "opener"), h.ctx.focus);

        // The items go away, then the read fails: Retry is one Tab stop and reports its press.
        try click(&h, &story, "opener");
        story.popover_state = .{ .empty = "No sessions here" };
        _ = try h.settle(&story);
        story.popover_state = .{ .failed = "Cannot load" };
        _ = try h.settle(&story);
        _ = try h.key(&story, .enter, .{});
        try expectEqual(1, story.list_retries);
        try expect(story.open);
        // The pressed Retry button is gone while the list loads again.
        story.popover_state = .{ .loading = "Loading sessions" };
        _ = try h.settle(&story);
        _ = try h.key(&story, .escape, .{});
        try expect(!story.open);
        try expectEqual(try id_of(&h, "opener"), h.ctx.focus);
    }
}

test "titan kit story: the find bar counts a match for text and Enter of one frame" {
    for (modes) |frame_metrics| {
        var h: Harness = try .init(gpa, .{ .metrics = frame_metrics, .reduce_motion = true });
        defer h.deinit();
        var story: KitStory = .{};
        _ = try h.settle(&story);
        try click(&h, &story, "find");
        _ = try h.settle_with(&story, &.{
            .{ .text = "row" },
            .{ .key = .{ .code = .enter } },
        });
        try expectEqual(3, story.query_len);
        try expectEqual(1, story.find_steps);
    }
}

test "titan kit story: Escape closes the find bar from each of its controls" {
    for ([_]u32{ 0, 1, 2, 3 }) |tabs| {
        var h: Harness = try .init(gpa, .{ .metrics = modes[0], .reduce_motion = true });
        defer h.deinit();
        var story: KitStory = .{};
        _ = try h.settle(&story);
        try click(&h, &story, "find");
        for (0..tabs) |_| _ = try h.key(&story, .tab, .{});
        if (tabs == 3) try expectEqual(try id_of(&h, "find_close"), h.ctx.focus);
        _ = try h.key(&story, .escape, .{});
        try expect(!story.finding);
    }
}

/// A tick over a track that has the width of the window.
const Meter = struct {
    pub fn run(_: *Meter, ctx: *context.Context) context.Error!void {
        _ = try element.box_begin(ctx, @src(), .{ .width = .grow });
        defer element.box_end(ctx);
        try progress.progress_bar(ctx, @src(), 0.2, .{ .track = .medium, .tick = 1, .tag = "bar" });
    }
};

test "titan progress: the tick is on the track in the first frame of a new width" {
    var h: harness.TestHarness(Meter) = try .init(gpa, .{ .metrics = modes[0] });
    defer h.deinit();
    var meter: Meter = .{};
    _ = try h.settle(&meter);
    for ([_]f32{ 800, 300, 500 }) |width| {
        h.sim.testing.frame_metrics.size.width = width;
        const frame = try h.frame(&meter);
        var right: f32 = 0;
        for (frame.commands) |command| {
            if (command.kind == .rectangle and command.box.width == 2)
                right = command.box.x + command.box.width;
        }
        try expectEqual(width, right);
    }
}

/// The small controls in tight rows: tab close buttons, toggles, compact buttons, icon buttons.
const Small = struct {
    tab: u32 = 0,
    on: bool = false,
    off: bool = false,

    pub fn run(small: *Small, ctx: *context.Context) context.Error!void {
        _ = try element.box_begin(ctx, @src(), .{
            .direction = .column,
            .width = .grow,
            .padding = .md,
            .gap = .md,
        });
        defer element.box_end(ctx);
        _ = try components.Tabs.new(&small.tab, &.{ "One", "Two" })
            .closable_items(&.{ true, true }).show(ctx, @src());
        _ = try components.Toggle.draw(ctx, @src(), "First", &small.on, .{});
        _ = try components.Toggle.draw(ctx, @src(), "Second", &small.off, .{});
        _ = try element.box_begin(ctx, @src(), .{ .gap = .md });
        defer element.box_end(ctx);
        for ([_]metrics.ControlSize{ .compact, .default, .medium }, 0..) |size, index| {
            const key: @import("ymui").id.Key = .{ .number = index };
            _ = try components.IconButton.button(ctx, @src(), .plus, .{
                .key = key,
                .size = size,
                .tooltip_text = "Add",
            });
            _ = try components.Button.draw(ctx, @src(), "x", .{ .key = key, .size = size });
        }
    }
};

test "titan hit area: small controls reach 24 points beside their siblings" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var h: harness.TestHarness(Small) = try .init(gpa, .{ .metrics = modes[0] });
    defer h.deinit();
    var small: Small = .{};
    _ = try h.settle(&small);
    const report = try h.lint_frame(&small, arena.allocator(), &.{});
    for (report.faults) |fault| std.debug.print("{f}\n", .{fault});
    try expect(report.controls >= 10);
    try expectEqual(0, report.faults.len);
}
