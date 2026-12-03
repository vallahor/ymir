//! Tests for the kit components in `kit/`: their boxes, their state looks, and their
//! begin/end forms (`put`, `button`).

const std = @import("std");
const components = @import("components.zig");
const context = @import("context.zig");
const element = @import("element.zig");
const elements = @import("elements.zig");
const metrics = @import("metrics.zig");
const Testing = @import("testing.zig").Testing;

const Context = context.Context;
const Error = context.Error;
const Element = elements.Element;
const Window = elements.Window;
const Gap = components.Gap;
const IconTile = components.IconTile;
const IconAction = components.IconAction;
const TextLink = components.TextLink;
const FoldSummary = components.FoldSummary;
const RaisedCard = components.RaisedCard;
const CenterRow = components.CenterRow;
const div = elements.div;

const gpa = std.testing.allocator;
const expect = std.testing.expect;
const expect_equal = std.testing.expectEqual;

const PIXELS: metrics.Metrics = .pixels(.{ .width = 320, .height = 120 }, 1);
const CELLS: metrics.Metrics = .cells(40, 8);

/// True when one line of the frame record holds both `a` and `b`.
fn line_has(t: *Testing, a: []const u8, b: []const u8) bool {
    var lines = std.mem.splitScalar(u8, t.recorded(), '\n');
    while (lines.next()) |line| {
        if (std.mem.find(u8, line, a) != null and std.mem.find(u8, line, b) != null) return true;
    }
    return false;
}

/// The box of the first text command whose line holds `needle`.
fn text_box(t: *Testing, needle: []const u8) !metrics.Rect {
    var lines = std.mem.splitScalar(u8, t.recorded(), '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "text ")) continue;
        if (std.mem.find(u8, line, needle) == null) continue;
        var fields = std.mem.tokenizeAny(u8, line["text ".len..], ", x");
        const x = try std.fmt.parseFloat(f32, fields.next() orelse return error.BadRecord);
        const y = try std.fmt.parseFloat(f32, fields.next() orelse return error.BadRecord);
        const width = try std.fmt.parseFloat(f32, fields.next() orelse return error.BadRecord);
        const height = try std.fmt.parseFloat(f32, fields.next() orelse return error.BadRecord);
        return .{ .x = x, .y = y, .width = width, .height = height };
    }
    return error.TagNotFound;
}

fn width_of(ctx: *Context, tag: []const u8) !f32 {
    const id = ctx.find_tag(tag) orelse return error.TagNotFound;
    const box = ctx.box_of(id) orelse return error.TagNotFound;
    return box.width;
}

fn box_of(ctx: *Context, tag: []const u8) !metrics.Rect {
    const id = ctx.find_tag(tag) orelse return error.TagNotFound;
    return ctx.box_of(id) orelse error.TagNotFound;
}

const ElementView = struct {
    zero_is_none: bool = false,
    pub const Cx = elements.Cx(@This());

    pub fn render(view: *@This(), _: *Window, _: *Cx) Element {
        view.zero_is_none = Gap.w(0) == .none and Gap.h(-1) == .none;
        return div().flex_col().w(.grow).tag("col")
            .child(div().tag("row").child(Gap.w(6).tag("gap_w")).child(TextLink.new(
                elements.text("Show more"),
            ).tag("link")))
            .child(Gap.h(5).tag("gap_h"))
            .child(div().child(IconTile.new(.oct_folder, 20).text_color(.muted).tag("tile"))
            .child(IconTile.new(.square, 20).icon_size(.small).tag("small")));
    }
};

// no reference test: git grep a0301b53d -- src/ has no element Gap; the sidebar's blank space
// (src/gui/app_sidebar.odin) is a box of a fixed width.
test "kit: Gap is none at 0 and a fixed box above it" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, PIXELS);
    defer t.deinit();
    var view: ElementView = .{};
    const root: elements.Root(ElementView) = .{ .view = &view };
    _ = try t.settle(ctx, root);
    try expect(view.zero_is_none);
    try expect_equal(@as(f32, 6), try width_of(ctx, "gap_w"));
    const line = try box_of(ctx, "gap_h");
    try expect_equal(@as(f32, 5), line.height);
    try expect_equal(try width_of(ctx, "col"), line.width);
}

// no reference test: git grep a0301b53d -- src/ has no element IconTile; side_icon
// (src/gui/app_sidebar.odin:584-595) centers a medium icon in a square.
test "kit: IconTile centers its icon in a fixed square in its color and size" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, PIXELS);
    defer t.deinit();
    var view: ElementView = .{};
    const root: elements.Root(ElementView) = .{ .view = &view };
    _ = try t.settle(ctx, root);
    const tile = try box_of(ctx, "tile");
    try expect_equal(@as(f32, 20), tile.width);
    try expect_equal(@as(f32, 20), tile.height);
    try expect(line_has(&t, "color=muted", "icon=oct_folder"));
    // The default color is `.text`.
    try expect(line_has(&t, "color=text", "icon=square"));
    // `.medium` is the default size: the small icon is smaller.
    try expect(!line_has(&t, "16x16", "icon=square"));
}

// no reference test: git grep a0301b53d -- src/ has no element TextLink; the "Show more" link
// of src/gui/app_sidebar.odin is a muted small text that turns strong on a raised fill.
test "kit: TextLink pads xs in pixels and none in cells, raised and strong under the pointer" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, PIXELS);
    defer t.deinit();
    var view: ElementView = .{};
    const root: elements.Root(ElementView) = .{ .view = &view };
    _ = try t.settle(ctx, root);
    try expect(line_has(&t, "color=muted \"Show more\"", "role=small"));
    try expect(!line_has(&t, "color=raised", "tag=link"));
    const link = try box_of(ctx, "link");
    const label = try text_box(&t, "\"Show more\"");
    const pad = label.x - link.x;
    try expect(pad > 0);
    try expect_equal(label.width + 2 * pad, link.width);
    try t.move_to(ctx, "link");
    _ = try t.settle(ctx, root);
    try expect(line_has(&t, "color=raised", "tag=link"));
    try expect(line_has(&t, "color=strong \"Show more\"", "role=small"));

    const cells_ctx = try Context.create(gpa, .{});
    defer cells_ctx.destroy(gpa);
    var cells: Testing = .init(gpa, CELLS);
    defer cells.deinit();
    _ = try cells.settle(cells_ctx, root);
    const cell_label = try text_box(&cells, "\"Show more\"");
    try expect_equal(cell_label.width, try width_of(cells_ctx, "link"));
}

/// A row in begin/end code, as a screen draws it.
const Screen = struct {
    fired: u32 = 0,
    dot: @import("command.zig").ColorToken = .warning,
    count: u32 = 3,

    pub fn run(screen: *Screen, ctx: *Context) Error!void {
        _ = try element.box_begin(ctx, @src(), .{ .tag = "row", .width = .grow });
        try Gap.put_w(ctx, @src(), 6);
        try IconTile.put(ctx, @src(), .oct_folder, 20, .faint, null);
        const look: IconAction.Look = .{ .side = 24, .tag = "pin", .tip = "Pin" };
        if (try IconAction.button(ctx, @src(), .oct_pin, look)) screen.fired += 1;
        try FoldSummary.put(ctx, @src(), screen.dot, screen.count);
        element.box_end(ctx);
    }
};

// no reference test: git grep a0301b53d -- src/ has no element IconAction; the sidebar's hover
// buttons (src/gui/app_sidebar.odin) are muted icons that turn strong on a hover fill.
test "kit: IconAction is muted at rest, strong on a hover fill under the pointer, and fires" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, PIXELS);
    defer t.deinit();
    var screen: Screen = .{};
    _ = try t.settle(ctx, &screen);
    const pin = try box_of(ctx, "pin");
    try expect_equal(@as(f32, 24), pin.width);
    try expect_equal(@as(f32, 24), pin.height);
    try expect(line_has(&t, "color=muted", "icon=oct_pin"));
    try expect(!line_has(&t, "color=hover", "tag=pin"));
    try t.move_to(ctx, "pin");
    _ = try t.settle(ctx, &screen);
    try expect(line_has(&t, "color=hover radius=round", "tag=pin"));
    try expect(line_has(&t, "color=strong", "icon=oct_pin"));
    try t.click_tag(ctx, "pin");
    _ = try t.settle(ctx, &screen);
    try expect_equal(@as(u32, 1), screen.fired);
    // The begin/end forms keep the call site's id: the tile and the gap stay in the row.
    try expect(line_has(&t, "color=faint", "icon=oct_folder"));
}

// no reference test: git grep a0301b53d -- src/ has no element FoldSummary; a folded project
// header of src/gui/app_sidebar.odin shows a status dot and its session count.
test "kit: FoldSummary shows the dot only for a color and the count only above 0" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, PIXELS);
    defer t.deinit();
    var screen: Screen = .{};
    _ = try t.settle(ctx, &screen);
    try expect(line_has(&t, "role=small color=warning", "icon=circle_dot"));
    try expect(line_has(&t, "role=small color=faint", "\"3\""));
    screen.dot = .none;
    screen.count = 0;
    ctx.refresh(@src());
    _ = try t.settle(ctx, &screen);
    try expect(!line_has(&t, "icon=circle_dot", ""));
    try expect(!line_has(&t, "color=faint \"", "role=small"));
}

const CardView = struct {
    pub const Cx = elements.Cx(@This());

    pub fn render(_: *@This(), _: *Window, _: *Cx) Element {
        return div().flex_col().w(.grow).tag("col").child(RaisedCard.new().tag("card")
            .child(CenterRow.new().tag("row").child(elements.text("Name"))
                .child(elements.text("Tall").text_role(.h2)))
            .child(elements.text("Body")));
    }
};

// no reference test: git grep a0301b53d -- src/ has no element RaisedCard; the Nets place,
// transition and replay cards (src/gui/app_nets.odin) are raised bordered columns.
test "kit: RaisedCard is a full-width raised column with a thin border, sm padding, xs gap" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, PIXELS);
    defer t.deinit();
    var view: CardView = .{};
    const root: elements.Root(CardView) = .{ .view = &view };
    _ = try t.settle(ctx, root);
    const card = try box_of(ctx, "card");
    try expect_equal(try width_of(ctx, "col"), card.width);
    try expect(line_has(&t, "color=raised radius=round", "tag=card"));
    const pad: f32 = @floatFromInt(ctx.metrics.space(.sm));
    const gap: f32 = @floatFromInt(ctx.metrics.space(.xs));
    const row = try box_of(ctx, "row");
    try expect_equal(card.x + pad, row.x);
    const body = try text_box(&t, "\"Body\"");
    try expect_equal(row.y + row.height + gap, body.y);
}

// no reference test: git grep a0301b53d -- src/ has no element CenterRow; the Git and Nets
// bars (src/gui/app_git.odin, src/gui/app_nets.odin) center their items with an xs gap.
test "kit: CenterRow fills the width, centers its items and keeps them xs apart" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, PIXELS);
    defer t.deinit();
    var view: CardView = .{};
    const root: elements.Root(CardView) = .{ .view = &view };
    _ = try t.settle(ctx, root);
    const card = try box_of(ctx, "card");
    const row = try box_of(ctx, "row");
    const pad: f32 = @floatFromInt(ctx.metrics.space(.sm));
    try expect_equal(card.width - 2 * pad, row.width);
    const name = try text_box(&t, "\"Name\"");
    const tall = try text_box(&t, "\"Tall\"");
    const gap: f32 = @floatFromInt(ctx.metrics.space(.xs));
    try expect_equal(name.x + name.width + gap, tall.x);
    try expect(name.height < tall.height);
    try expect_equal(name.y + name.height / 2, tall.y + tall.height / 2);
}
