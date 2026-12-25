const std = @import("std");
const context = @import("ymui").context;
const elements = @import("ymui").elements;
const metrics = @import("ymui").metrics;
const Tag = @import("tag.zig");
const Testing = @import("ymui").testing.Testing;

const Context = context.Context;
const Element = elements.Element;
const Error = context.Error;
const Window = elements.Window;
const div = elements.div;
const gpa = std.testing.allocator;
const modes = [_]metrics.Metrics{
    .cells(60, 20),
    .pixels(.{ .width = 480, .height = 200 }, 1),
};

const TagScreen = struct {
    removed: u32 = 0,
    clicked: u32 = 0,
    selected: bool = false,
    disabled: bool = false,

    const Cx = elements.Cx(TagScreen);

    pub fn run(screen: *TagScreen, ctx: *Context) Error!void {
        try elements.mount(ctx, TagScreen, screen, render);
    }

    fn render(screen: *TagScreen, _: *Window, cx: *Cx) Element {
        return div().p(.sm).gap(.sm)
            .child(Tag.closable("Zig", .{
                .tone = .accent,
                .remove_tag = "tag_close",
                .remove_label = "Remove Zig",
            }).tag("tag_closable").disabled(screen.disabled).on_click(cx.listener(on_remove)))
            .child(Tag.chip("tag_chip", "Skills (2)").tag("tag_chip")
            .selected(screen.selected).disabled(screen.disabled)
            .on_click(cx.listener(on_click)));
    }

    fn on_remove(screen: *TagScreen, _: *Cx) void {
        screen.removed += 1;
    }

    fn on_click(screen: *TagScreen, _: *Cx) void {
        screen.clicked += 1;
    }
};

test "kit tag: element closable tag removes and clickable chip activates in pixels and cells" {
    for (modes) |frame_metrics| {
        const ctx = try Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var view: Testing = .init(gpa, frame_metrics);
        defer view.deinit();
        var screen: TagScreen = .{};
        _ = try view.settle(ctx, &screen);

        const tag_box = ctx.box_of(ctx.find_tag("tag_closable").?).?;
        const close_box = ctx.box_of(ctx.find_tag("tag_close").?).?;
        const chip_box = ctx.box_of(ctx.find_tag("tag_chip").?).?;
        try std.testing.expectEqual(tag_box.height, chip_box.height);
        try std.testing.expectEqual(tag_box.center().y, close_box.center().y);

        try view.click_tag(ctx, "tag_close");
        _ = try view.settle(ctx, &screen);
        try std.testing.expectEqual(@as(u32, 1), screen.removed);
        try std.testing.expectEqual(@as(u32, 0), screen.clicked);

        try view.click_tag(ctx, "tag_chip");
        _ = try view.settle(ctx, &screen);
        try std.testing.expectEqual(@as(u32, 1), screen.clicked);

        screen.selected = true;
        _ = try view.settle(ctx, &screen);
        try std.testing.expect(std.mem.find(u8, view.recorded(), "color=selection") != null);

        screen.disabled = true;
        _ = try view.settle(ctx, &screen);
        try view.click_tag(ctx, "tag_close");
        try view.click_tag(ctx, "tag_chip");
        _ = try view.settle(ctx, &screen);
        try std.testing.expectEqual(@as(u32, 1), screen.removed);
        try std.testing.expectEqual(@as(u32, 1), screen.clicked);
    }
}

test "kit tag: unified inline chips share 22px height, 7px chip radius, eager badge, and failed state" {
    const frame_metrics = metrics.Metrics.pixels(.{ .width = 960, .height = 200 }, 1);
    try std.testing.expectEqual(@as(f32, 7), frame_metrics.radius(.chip));
    try std.testing.expectEqual(@as(f32, 22), frame_metrics.inline_chip_height());

    const InlineScreen = struct {
        pub fn run(_: *@This(), ctx: *Context) Error!void {
            _ = try @import("ymui").element.box_begin(ctx, @src(), .{ .gap = .xs });
            defer @import("ymui").element.box_end(ctx);
            inline for (std.enums.values(Tag.ChipKind), 0..) |kind, idx| {
                const label = switch (kind) {
                    .image => "Screenshot 2026.png",
                    else => @tagName(kind),
                };
                _ = try Tag.draw_inline_chip(ctx, @src(), label, kind, .{
                    .key = .{ .number = idx },
                    .tag = @tagName(kind),
                    .state = switch (kind) {
                        .symbol => .eager,
                        .secret => .failed,
                        .file => .deferred,
                        else => .normal,
                    },
                });
            }
        }
    };

    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var view: Testing = .init(gpa, frame_metrics);
    defer view.deinit();
    var screen: InlineScreen = .{};
    _ = try view.settle(ctx, &screen);

    inline for (std.enums.values(Tag.ChipKind)) |kind| {
        const box = ctx.box_of(ctx.find_tag(@tagName(kind)).?).?;
        try std.testing.expectEqual(@as(f32, 22), box.height);
    }
    const recorded = view.recorded();
    try std.testing.expect(std.mem.find(u8, recorded, "\"Screenshot 2026.png\"") != null);
    try std.testing.expect(std.mem.find(u8, recorded, "\"@\"") != null);
    try std.testing.expect(std.mem.find(u8, recorded, "\"!\"") != null);
}
