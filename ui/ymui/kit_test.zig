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
const SideRow = components.SideRow;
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

/// A group header over a row, in the states that the view sets.
const SideRowView = struct {
    hot: bool = false,
    selected: bool = false,
    cursor: bool = false,
    pub const Cx = elements.Cx(@This());

    pub fn render(view: *@This(), window: *Window, _: *Cx) Element {
        const ctx = window.context();
        const head_id = ctx.make_id(@src(), .none) catch return .none;
        const row_id = ctx.make_id(@src(), .none) catch return .none;
        const look: SideRow.Look = .{
            .height = 30,
            .hot = view.hot,
            .selected = view.selected,
            .cursor = view.cursor,
        };
        return div().flex_col().w(.{ .fixed = 200 }).tag("list")
            .child(SideRow.header(head_id, .{ .id = head_id }, .{ .height = 32, .hot = view.hot })
                .tag("head").child(SideRow.label("ymir", .bold, .text)))
            .child(SideRow.new(row_id, .{ .id = row_id }, look).tag("row")
            .child(SideRow.icon(.circle, 16, .muted))
            .child(SideRow.label("A session title", .medium, .strong))
            .child(SideRow.meta("3m", .faint)));
    }
};

// no reference test: git grep -n -i 'side_row' a0301b53d -- src/ finds nothing; the rows of
// src/gui/app_sidebar.odin:737 and :972 draw a hover pill, a selection pill and a raised header.
test "kit: SideRow pills the hot row, the selection over it, and a raised card header" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, PIXELS);
    defer t.deinit();
    var view: SideRowView = .{};
    const root: elements.Root(SideRowView) = .{ .view = &view };
    _ = try t.settle(ctx, root);
    const row = try box_of(ctx, "row");
    try expect_equal(@as(f32, 30), row.height);
    try expect_equal(@as(f32, 200), row.width);
    try expect_equal(@as(f32, 32), (try box_of(ctx, "head")).height);
    try expect(!line_has(&t, "color=hover", "tag=row"));
    try expect(!line_has(&t, "color=raised", "tag=head"));
    try expect(line_has(&t, "color=muted", "icon=circle"));
    try expect(line_has(&t, "color=strong \"A session title\"", "role=medium"));
    try expect(line_has(&t, "role=small color=faint", "\"3m\""));
    view.hot = true;
    ctx.refresh(@src());
    _ = try t.settle(ctx, root);
    try expect(line_has(&t, "color=hover radius=round", "tag=row"));
    try expect(line_has(&t, "color=raised radius=card", "tag=head"));
    view.cursor = true;
    ctx.refresh(@src());
    _ = try t.settle(ctx, root);
    try expect(line_has(&t, "color=raised radius=round", "tag=row"));
    view.selected = true;
    ctx.refresh(@src());
    _ = try t.settle(ctx, root);
    try expect(line_has(&t, "color=selection radius=round", "tag=row"));
}

/// A row in begin/end code that counts the right presses of its menu hook.
const MenuScreen = struct {
    presses: u32 = 0,
    at: metrics.Point = .{ .x = 0, .y = 0 },

    pub fn run(screen: *MenuScreen, ctx: *Context) Error!void {
        const id = try ctx.make_id(@src(), .none);
        const hit = try element.interact(ctx, @src(), id, .{ .tab = null });
        if (SideRow.right_press(ctx, hit)) |point| {
            screen.presses += 1;
            screen.at = point;
        }
        _ = try element.box_begin(ctx, @src(), .{ .direction = .column, .width = .grow });
        var tree = elements.open(ctx);
        defer tree.close();
        try tree.lower(ctx, SideRow.new(id, hit, .{ .height = 24 }).tag("menu_row")
            .child(SideRow.meta("Row", .text)));
        try tree.lower(ctx, Gap.h(40).tag("below"));
        element.box_end(ctx);
    }
};

// no reference test: git grep -n -i 'side_row' a0301b53d -- src/ finds nothing; the rows of
// src/gui/app_sidebar.odin:737 and :896 open their menu on a right press in their box.
test "kit: SideRow right_press takes a right press on the row, not a left one or one outside" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, PIXELS);
    defer t.deinit();
    var screen: MenuScreen = .{};
    _ = try t.settle(ctx, &screen);
    const center = try Testing.center_of(ctx, "menu_row");
    try t.push(.{ .mouse = .{ .button = .left, .action = .press, .position = center } });
    try t.push(.{ .mouse = .{ .button = .left, .action = .release, .position = center } });
    _ = try t.settle(ctx, &screen);
    try expect_equal(@as(u32, 0), screen.presses);
    const below = try Testing.center_of(ctx, "below");
    try t.push(.{ .mouse = .{ .button = .right, .action = .press, .position = below } });
    _ = try t.settle(ctx, &screen);
    try expect_equal(@as(u32, 0), screen.presses);
    try t.push(.{ .mouse = .{ .button = .right, .action = .press, .position = center } });
    _ = try t.settle(ctx, &screen);
    try expect_equal(@as(u32, 1), screen.presses);
    try expect_equal(center.x, screen.at.x);
    try expect_equal(center.y, screen.at.y);
}
