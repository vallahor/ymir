const std = @import("std");
const disclosure = @import("collapsible.zig");
const context = @import("context.zig");
const element = @import("element.zig");
const metrics = @import("metrics.zig");
const Testing = @import("testing.zig").Testing;
const gpa = std.testing.allocator;
const expect = std.testing.expect;
const equal = std.testing.expectEqual;

const Screen = struct {
    open: bool = false,
    changed: bool = false,
    disabled: bool = false,
    icons: ?disclosure.Icons = null,
    mode: ?disclosure.Mode = null,
    flags: [2]bool = .{ true, false },
    toggled: ?u32 = null,

    pub fn run(screen: *Screen, ctx: *context.Context) context.Error!void {
        if (screen.mode) |mode| {
            const group = try disclosure.accordion_begin(ctx, @src(), &screen.flags, .{
                .mode = mode,
                .icons = screen.icons,
            });
            if (group.toggled) |index| screen.toggled = index;
            const tags = [_][]const u8{ "first", "second" };
            const bodies = [_][]const u8{ "body_one", "body_two" };
            for (tags, bodies, screen.flags, 0..) |tag, body, open, index| {
                if (try disclosure.accordion_item_begin(
                    ctx,
                    @src(),
                    &group,
                    @intCast(index),
                    tag,
                    open,
                    tag,
                )) {
                    _ = try element.label(ctx, @src(), body, .{ .tag = body });
                    disclosure.collapsible_end(ctx);
                }
            }
            disclosure.accordion_end(ctx);
            return;
        }
        const result = try disclosure.collapsible_begin(ctx, @src(), "Details", &screen.open, .{
            .tag = "header",
            .disabled = screen.disabled,
            .icons = screen.icons,
        });
        if (result.changed) screen.changed = true;
        if (result.open) {
            _ = try element.label(ctx, @src(), "Body", .{ .tag = "body" });
            disclosure.collapsible_end(ctx);
        }
    }
};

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
