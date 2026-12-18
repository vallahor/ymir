const std = @import("std");
const Card = @import("card.zig");
const context = @import("ymui").context;
const element = @import("ymui").element;
const Button = @import("../controls/kit_button.zig");
const metrics = @import("ymui").metrics;
const Testing = @import("ymui").testing.Testing;

const gpa = std.testing.allocator;
const expect = std.testing.expect;
const equal = std.testing.expectEqual;
const PIXELS: metrics.Metrics = .pixels(.{ .width = 320, .height = 200 }, 1);

const Screen = struct {
    variant: Card.Variant = .outlined,
    clickable: bool = false,
    disabled: bool = false,
    fired: u32 = 0,

    pub fn run(screen: *Screen, ctx: *context.Context) context.Error!void {
        _ = try element.box_begin(ctx, @src(), .{ .direction = .column, .width = .grow });
        const card = Card.new().title("Title").tag("card").variant(screen.variant)
            .clickable(screen.clickable).disabled(screen.disabled);
        if (try card.begin(ctx, @src())) screen.fired += 1;
        try Card.body_begin(ctx, @src(), .{ .tag = "body" });
        _ = try element.label(ctx, @src(), "Body", .{});
        Card.body_end(ctx);
        try Card.footer_begin(ctx, @src(), .{ .tag = "footer" });
        _ = try element.label(ctx, @src(), "Footer", .{});
        Card.footer_end(ctx);
        Card.end(ctx);
        _ = try Card.new().variant(.group).title("Group").tag("group").begin(ctx, @src());
        _ = try element.label(ctx, @src(), "Group content", .{});
        Card.end(ctx);
        _ = try Button.draw(ctx, @src(), "Next", .{ .tag = "next" });
        ctx.close();
    }
};

fn box(ctx: *context.Context, tag: []const u8) metrics.Rect {
    return ctx.box_of(ctx.find_tag(tag).?).?;
}

// no reference test: git grep -n -i 'card_begin\|group_box' a0301b53d -- 'src/*_test.odin'
// finds none; the boxes come from the ymui card this replaces
test "ymui card: the header, body, footer and group border record in cells" {
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var recorder: Testing = .init(gpa, .cells(32, 18));
    defer recorder.deinit();
    var screen: Screen = .{};
    _ = try recorder.settle(ctx, &screen);
    try equal(7, box(ctx, "card").height);
    try equal(1, box(ctx, "body").x);
    try equal(3, box(ctx, "body").y);
    try equal(5, box(ctx, "footer").y);
    try equal(7, box(ctx, "group").y);
    try expect(std.mem.find(u8, recorder.recorded(), "\"Title\"") != null);
    try expect(std.mem.find(u8, recorder.recorded(), "\"Group\"") != null);
    try expect(std.mem.find(u8, recorder.recorded(), "border") != null);
    try recorder.click_tag(ctx, "body");
    _ = try recorder.settle(ctx, &screen);
    try equal(0, screen.fired);
}

// no reference test: git grep -n -i 'card_begin\|group_box' a0301b53d -- 'src/*_test.odin'
// finds none; the paint comes from the ymui card this replaces
test "ymui card: elevation changes paint, not header or footer geometry in pixels" {
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var recorder: Testing = .init(gpa, PIXELS);
    defer recorder.deinit();
    var screen: Screen = .{};
    _ = try recorder.settle(ctx, &screen);
    const body = box(ctx, "body");
    const footer = box(ctx, "footer");
    try equal(8, body.x);
    try equal(28, body.y);
    try equal(48, footer.y);
    try expect(std.mem.find(u8, recorder.recorded(), "color=surface radius=card") != null);
    screen.variant = .elevated;
    _ = try recorder.settle(ctx, &screen);
    try equal(body, box(ctx, "body"));
    try equal(footer, box(ctx, "footer"));
    try expect(std.mem.find(u8, recorder.recorded(), "color=raised radius=card") != null);
}

// no reference test: git grep -n -i 'card_begin\|group_box' a0301b53d -- 'src/*_test.odin'
// finds none; the keys follow the ymui card this replaces
test "ymui card: click, Enter and Space fire once; Tab leaves the card as a unit" {
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var recorder: Testing = .init(gpa, PIXELS);
    defer recorder.deinit();
    var screen: Screen = .{};
    screen.clickable = true;
    _ = try recorder.settle(ctx, &screen);
    try recorder.click_tag(ctx, "body");
    _ = try recorder.settle(ctx, &screen);
    try equal(1, screen.fired);
    try equal(ctx.find_tag("card").?, ctx.focus);
    try expect(std.mem.find(u8, recorder.recorded(), "color=focus") == null);
    try recorder.press_key(.enter, .{});
    _ = try recorder.settle(ctx, &screen);
    try recorder.type_char(' ');
    _ = try recorder.settle(ctx, &screen);
    try equal(3, screen.fired);
    try recorder.press_key(.tab, .{});
    _ = try recorder.settle(ctx, &screen);
    try equal(ctx.find_tag("next").?, ctx.focus);
    try recorder.press_key(.tab, .{});
    _ = try recorder.settle(ctx, &screen);
    try equal(ctx.find_tag("card").?, ctx.focus);
    try expect(std.mem.find(u8, recorder.recorded(), "color=focus") != null);
    screen.disabled = true;
    try recorder.click_tag(ctx, "body");
    try recorder.press_key(.tab, .{});
    _ = try recorder.settle(ctx, &screen);
    try equal(3, screen.fired);
    try equal(ctx.find_tag("next").?, ctx.focus);
}
