const std = @import("std");
const Collapsible = @import("collapsible.zig");
const context = @import("ymui").context;
const element = @import("ymui").element;
const metrics = @import("ymui").metrics;
const Testing = @import("ymui").testing.Testing;
const renderer = @import("ymui").renderer;
const gpa = std.testing.allocator;
const expect = std.testing.expect;
const equal = std.testing.expectEqual;

const Screen = struct {
    open: bool = false,
    changed: bool = false,
    disabled: bool = false,
    icons: ?Collapsible.Icons = null,
    motion: Collapsible.Motion = .instant,
    mode: ?Collapsible.Mode = null,
    flags: [2]bool = .{ true, false },
    toggled: ?u32 = null,

    pub fn run(screen: *Screen, ctx: *context.Context) context.Error!void {
        _ = try element.box_begin(ctx, @src(), .{ .width = .grow, .direction = .column });
        defer ctx.close();
        if (screen.mode) |mode| {
            var accordion = Collapsible.accordion(&screen.flags).mode(mode).motion(screen.motion);
            if (screen.icons) |icons| accordion = accordion.icons(icons);
            const group = try accordion.begin(ctx, @src());
            if (group.toggled) |index| screen.toggled = index;
            const tags = [_][]const u8{ "first", "second" };
            const bodies = [_][]const u8{ "body_one", "body_two" };
            for (tags, bodies, screen.flags, 0..) |tag, body, open, index| {
                if (try group.item(ctx, @src(), @intCast(index), tag, open, tag)) {
                    _ = try element.label(ctx, @src(), body, .{ .tag = body });
                    Collapsible.end(ctx);
                }
            }
            Collapsible.Accordion.end(ctx);
            return;
        }
        var details = Collapsible.new("Details", &screen.open).tag("header")
            .disabled(screen.disabled).motion(screen.motion);
        if (screen.icons) |icons| details = details.icons(icons);
        const result = try details.begin(ctx, @src());
        if (result.changed) screen.changed = true;
        if (result.open) {
            _ = try element.label(ctx, @src(), "Body", .{ .tag = "body" });
            Collapsible.end(ctx);
        }
        _ = try element.label(ctx, @src(), "After", .{ .tag = "after" });
    }
};

// no reference test: git grep -n -i "collapsible\|accordion" a0301b53d -- 'src/*_test.odin'
// finds none; the rules come from the ymui disclosure this replaces
test "ymui collapsible: closed draws no body; click, Enter and Space toggle in cells" {
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var recorder: Testing = .init(gpa, .cells(24, 8));
    defer recorder.deinit();
    var screen: Screen = .{};
    _ = try recorder.settle(ctx, &screen);
    try expect(ctx.find_tag("body") == null);
    try expect(std.mem.find(u8, recorder.recorded(), "\"Body\"") == null);
    try recorder.click_tag(ctx, "header");
    _ = try recorder.settle(ctx, &screen);
    try expect(screen.open);
    try expect(screen.changed);
    try equal(2, ctx.box_of(ctx.find_tag("body").?).?.y);
    try recorder.press_key(.enter, .{});
    _ = try recorder.settle(ctx, &screen);
    try expect(!screen.open);
    try recorder.type_char(' ');
    _ = try recorder.settle(ctx, &screen);
    try expect(screen.open);
    try expect(ctx.find_tag("body") != null);
}

// no reference test: git grep -n -i "collapsible\|accordion" a0301b53d -- 'src/*_test.odin'
// finds none; the rules come from the ymui disclosure this replaces
test "ymui collapsible: pixel header and body geometry; disabled is inert" {
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    const pixels: metrics.Metrics = .pixels(.{ .width = 320, .height = 200 }, 1);
    var recorder: Testing = .init(gpa, pixels);
    defer recorder.deinit();
    var screen: Screen = .{ .open = true, .disabled = true };
    _ = try recorder.settle(ctx, &screen);
    try equal(28, ctx.box_of(ctx.find_tag("header").?).?.height);
    try equal(36, ctx.box_of(ctx.find_tag("body").?).?.y);
    try expect(std.mem.find(u8, recorder.recorded(), "rectangle") != null);
    try recorder.click_tag(ctx, "header");
    try recorder.press_key(.tab, .{});
    try recorder.press_key(.enter, .{});
    _ = try recorder.settle(ctx, &screen);
    try expect(screen.open);
    try expect(!screen.changed);
    try equal(.none, ctx.focus);
}

// no reference test: git grep -n -i "collapsible\|accordion" a0301b53d -- 'src/*_test.odin'
// finds none; the rules come from the ymui disclosure this replaces
test "ymui collapsible: single-open and multiple-open accordions share caller flags" {
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var recorder: Testing = .init(gpa, .cells(24, 10));
    defer recorder.deinit();
    var screen: Screen = .{ .mode = .single };
    _ = try recorder.settle(ctx, &screen);
    try recorder.click_tag(ctx, "second");
    _ = try recorder.settle(ctx, &screen);
    try equal(@as([2]bool, .{ false, true }), screen.flags);
    try equal(1, screen.toggled.?);
    try expect(ctx.find_tag("body_one") == null);
    try expect(ctx.find_tag("body_two") != null);
    screen.mode = .multiple;
    try recorder.click_tag(ctx, "first");
    _ = try recorder.settle(ctx, &screen);
    try equal(@as([2]bool, .{ true, true }), screen.flags);
    try expect(ctx.find_tag("body_one") != null);
    try expect(ctx.find_tag("body_two") != null);
}

// no reference test: git grep -n -i "collapsible\|accordion" a0301b53d -- 'src/*_test.odin'
// finds none; the rules come from the ymui disclosure this replaces
test "ymui disclosure: pixel reveal measures the body and moves the next item" {
    for ([_]bool{ false, true }) |reduced| {
        const ctx = try context.Context.create(gpa, .{ .reduce_motion = reduced });
        defer ctx.destroy(gpa);
        var recorder: Testing = .init(gpa, .pixels(.{ .width = 320, .height = 220 }, 1));
        defer recorder.deinit();
        recorder.frame_ms = 0;
        var screen: Screen = .{ .motion = .reveal, .icons = .{
            .closed = .folder,
            .open = .expand_all,
        } };
        _ = try recorder.settle(ctx, &screen);
        const after = ctx.find_tag("after").?;
        const closed_y = ctx.box_of(after).?.y;
        try recorder.click_tag(ctx, "header");
        _ = try renderer.run_frame(ctx, &recorder, &screen);
        try expect(screen.open);
        const start_y = ctx.box_of(after).?.y;
        if (!reduced) try std.testing.expectApproxEqAbs(closed_y, start_y, 0.01);
        recorder.clock_ms = 48;
        _ = try renderer.run_frame(ctx, &recorder, &screen);
        const mid_y = ctx.box_of(after).?.y;
        recorder.clock_ms = 120;
        _ = try renderer.run_frame(ctx, &recorder, &screen);
        const final_y = ctx.box_of(after).?.y;
        try expect(final_y > closed_y);
        if (reduced) {
            try equal(final_y, start_y);
            try equal(final_y, mid_y);
        } else {
            try expect(closed_y < mid_y);
            try expect(mid_y < final_y);
        }
        try recorder.click_tag(ctx, "header");
        _ = try renderer.run_frame(ctx, &recorder, &screen);
        try expect(!screen.open);
        try equal(closed_y, ctx.box_of(after).?.y);
        try equal(null, ctx.find_tag("body"));
    }
}

// no reference test: git grep -n -i "collapsible\|accordion" a0301b53d -- 'src/*_test.odin'
// finds none; the rules come from the ymui disclosure this replaces
test "ymui disclosure: an accordion reveals its new panel and closes the previous panel" {
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var recorder: Testing = .init(gpa, .pixels(.{ .width = 320, .height = 220 }, 1));
    defer recorder.deinit();
    recorder.frame_ms = 0;
    var screen: Screen = .{ .mode = .single, .motion = .reveal };
    _ = try recorder.settle(ctx, &screen);
    try recorder.click_tag(ctx, "second");
    _ = try renderer.run_frame(ctx, &recorder, &screen);
    try equal(@as([2]bool, .{ false, true }), screen.flags);
    try equal(null, ctx.find_tag("body_one"));
    const panel = ctx.find_tag("body_two").?;
    recorder.clock_ms = 120;
    _ = try renderer.run_frame(ctx, &recorder, &screen);
    try expect(ctx.box_of(panel).?.height > 0);
}

// no reference test: git grep -n -i "collapsible\|accordion" a0301b53d -- 'src/*_test.odin'
// finds none; the rules come from the ymui disclosure this replaces
test "ymui wave8 disclosure: custom icons follow each accordion header" {
    const ctx = try context.Context.create(gpa, .{ .reduce_motion = true });
    defer ctx.destroy(gpa);
    var recorder: Testing = .init(gpa, .cells(24, 10));
    defer recorder.deinit();
    var screen: Screen = .{
        .mode = .single,
        .icons = .{ .closed = .folder, .open = .expand_all },
    };
    _ = try recorder.settle(ctx, &screen);
    const closed = "icon=folder";
    const open = "icon=expand_all";
    try expect(std.mem.find(u8, recorder.recorded(), open).? <
        std.mem.find(u8, recorder.recorded(), closed).?);
    try recorder.click_tag(ctx, "second");
    _ = try recorder.settle(ctx, &screen);
    try expect(std.mem.find(u8, recorder.recorded(), closed).? <
        std.mem.find(u8, recorder.recorded(), open).?);
}
