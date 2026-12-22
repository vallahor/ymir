//! Tests for the kit components in `kit/`: their boxes, their state looks, and their
//! begin/end forms (`put`, `button`).

const std = @import("std");
const components = @import("../components.zig");
const context = @import("ymui").context;
const element = @import("ymui").element;
const elements = @import("ymui").elements;
const Menu = @import("../overlays/menu.zig");
const metrics = @import("ymui").metrics;
const Testing = @import("ymui").testing.Testing;

const Context = context.Context;
const Error = context.Error;
const Element = elements.Element;
const Window = elements.Window;
const Gap = components.Gap;
const IconTile = components.IconTile;
const IconButton = components.IconButton;
const TextLink = components.TextLink;
const FoldSummary = components.FoldSummary;
const RaisedCard = components.RaisedCard;
const CenterRow = components.CenterRow;
const ButtonBar = components.ButtonBar;
const Chevron = components.Chevron;
const Rule = components.Rule;
const KeyHint = components.KeyHint;
const OptionRow = components.OptionRow;
const ChoiceRow = components.ChoiceRow;
const SideRow = components.SideRow;
const TextLine = components.TextLine;
const TabBody = components.TabBody;
const FoldEntry = components.FoldEntry;
const ShimmerLabel = components.ShimmerLabel;
const Markdown = components.Markdown;
const Select = components.Select;
const DialogHeader = components.DialogHeader;
const Segmented = components.Segmented;
const Popover = components.Popover;
const TextField = components.TextField;
const Editor = components.Editor;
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

const TextLineView = struct {
    pub const Cx = elements.Cx(@This());

    pub fn render(_: *@This(), _: *Window, _: *Cx) Element {
        return div().flex_col().w(.{ .fixed = 200 }).tag("col")
            .child(TextLine.new(elements.text("Ask first"), 30).tag("line"))
            .child(TextLine.new(elements.text("Plan"), 20).w(.{ .fixed = 40 }).tag("narrow"));
    }
};

// no reference test: git grep a0301b53d -- src/ has no element TextLine; the access menu rows
// of src/gui/app_header.odin center a name and its note in lines of a fixed height.
test "kit: TextLine fills its parent's width and centers its text in its height" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, PIXELS);
    defer t.deinit();
    var view: TextLineView = .{};
    const root: elements.Root(TextLineView) = .{ .view = &view };
    _ = try t.settle(ctx, root);
    const line = try box_of(ctx, "line");
    try expect_equal(@as(f32, 200), line.width);
    try expect_equal(@as(f32, 30), line.height);
    const label = try text_box(&t, "\"Ask first\"");
    try std.testing.expectApproxEqAbs(line.y + (line.height - label.height) / 2, label.y, 1);
    const narrow = try box_of(ctx, "narrow");
    try expect_equal(@as(f32, 40), narrow.width);
    try expect_equal(@as(f32, 20), narrow.height);
}

/// A row in begin/end code, as a screen draws it.
const Screen = struct {
    fired: u32 = 0,
    dot: @import("ymui").command.ColorToken = .warning,
    count: u32 = 3,

    pub fn run(screen: *Screen, ctx: *Context) Error!void {
        _ = try element.box_begin(ctx, @src(), .{ .tag = "row", .width = .grow });
        try Gap.put_w(ctx, @src(), 6);
        try IconTile.put(ctx, @src(), .oct_folder, 20, .faint, null);
        const look: IconButton.Options = .{
            .shape = .action,
            .side = 24,
            .tag = "pin",
            .tooltip_text = "Pin",
        };
        if (try IconButton.button(ctx, @src(), .oct_pin, look)) screen.fired += 1;
        try FoldSummary.put(ctx, @src(), screen.dot, screen.count);
        element.box_end(ctx);
    }
};

// no reference test: git grep a0301b53d -- src/ has no element IconButton.action; the sidebar's
// hover buttons (src/gui/app_sidebar.odin) are muted icons that turn strong on a hover fill.
test "kit: IconButton action is muted at rest, strong on a hover fill, and fires" {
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

test "kit: IconButton default side is 20 px in pixels and 1 cell in cells" {
    try expect_equal(@as(f32, 20), IconButton.DEFAULT_SIDE);
    const DefaultScreen = struct {
        pub fn render(_: *@This(), _: *elements.Window, _: *elements.Cx(@This())) elements.Element {
            return div().p(.sm).child(IconButton.new("default_ib", .refresh).tag("default_ib"));
        }
    };
    // Pixel mode: 20x20 square.
    {
        const ctx = try Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var t: Testing = .init(gpa, PIXELS);
        defer t.deinit();
        var view: DefaultScreen = .{};
        _ = try t.settle(ctx, elements.Root(DefaultScreen){ .view = &view });
        const box = try box_of(ctx, "default_ib");
        try expect_equal(IconButton.DEFAULT_SIDE, box.width);
        try expect_equal(IconButton.DEFAULT_SIDE, box.height);
    }
    // Cell mode: 1x1 cell preserved.
    {
        const ctx = try Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var t: Testing = .init(gpa, CELLS);
        defer t.deinit();
        var view: DefaultScreen = .{};
        _ = try t.settle(ctx, elements.Root(DefaultScreen){ .view = &view });
        const box = try box_of(ctx, "default_ib");
        try expect_equal(@as(f32, 1), box.width);
        try expect_equal(@as(f32, 1), box.height);
    }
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
    try expect(line_has(&t, "role=small color=warning", "icon=dot"));
    try expect(line_has(&t, "role=small color=faint", "\"3\""));
    screen.dot = .none;
    screen.count = 0;
    ctx.refresh(@src());
    _ = try t.settle(ctx, &screen);
    try expect(!line_has(&t, "icon=dot", ""));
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

const BarView = struct {
    pub const Cx = elements.Cx(@This());

    pub fn render(_: *@This(), _: *Window, _: *Cx) Element {
        return div().w(.{ .fixed = 300 }).h(.{ .fixed = 60 }).tag("parent")
            .child(ButtonBar.new().tag("bar").child(elements.text("Start"))
            .child(elements.text("Tall").text_role(.h2)));
    }
};

// no reference test: git grep a0301b53d -- src/ has no element ButtonBar; the start view's
// model and access chips and its Start chat / Start worktree pair sit in the middle, sm apart.
test "kit: ButtonBar fills the width and keeps its items sm apart in its middle" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, PIXELS);
    defer t.deinit();
    var view: BarView = .{};
    const root: elements.Root(BarView) = .{ .view = &view };
    _ = try t.settle(ctx, root);
    const bar = try box_of(ctx, "bar");
    try expect_equal(try width_of(ctx, "parent"), bar.width);
    const start = try text_box(&t, "\"Start\"");
    const tall = try text_box(&t, "\"Tall\"");
    const gap: f32 = @floatFromInt(ctx.metrics.space(.sm));
    try expect_equal(start.x + start.width + gap, tall.x);
    try expect_equal(start.x - bar.x, bar.x + bar.width - (tall.x + tall.width));
    try expect_equal(start.y + start.height / 2, tall.y + tall.height / 2);
}

/// Chevrons and rules in begin/end code and as elements, as the timeline and the plan draw them.
const FoldScreen = struct {
    open: bool = true,

    pub fn run(screen: *FoldScreen, ctx: *Context) Error!void {
        _ = try element.box_begin(ctx, @src(), .{
            .tag = "fold_col",
            .width = .grow,
            .direction = .column,
        });
        try Chevron.put(ctx, @src(), screen.open, .{ .tag = "fold" });
        try Chevron.put(ctx, @src(), !screen.open, .{ .color = .faint });
        try Rule.put_h(ctx, @src(), Rule.hairline(ctx));
        _ = try element.box_begin(ctx, @src(), .{ .tag = "fold_row", .height = .{ .fixed = 10 } });
        try Rule.put_v(ctx, @src(), 2);
        element.box_end(ctx);
        var tree = elements.open(ctx);
        defer tree.close();
        try tree.lower(ctx, Chevron.new(screen.open).text_color(.accent).tag("fold_el").at(@src()));
        element.box_end(ctx);
    }
};

// no reference test: git grep a0301b53d -- src/ has no element Chevron; the folds of
// src/gui/app_thinking.odin:35 and src/gui/app_ask.odin:385 draw Chevron_Down open,
// Chevron_Right shut.
test "kit: Chevron points down while open and right while shut, muted unless given a color" {
    const Icon = @import("ymui").command.Icon;
    try expect_equal(Icon.chevron_down, Chevron.icon_of(true));
    try expect_equal(Icon.chevron_right, Chevron.icon_of(false));
    try expect_equal(Icon.oct_chevron_down, Chevron.icon_in(.octicon, true));
    try expect_equal(Icon.oct_chevron_right, Chevron.icon_in(.octicon, false));
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, PIXELS);
    defer t.deinit();
    var screen: FoldScreen = .{};
    _ = try t.settle(ctx, &screen);
    try expect(line_has(&t, "16x16 role=ui color=muted", "icon=chevron_down tag=fold"));
    try expect(line_has(&t, "color=faint", "icon=chevron_right"));
    try expect(line_has(&t, "color=accent", "icon=chevron_down tag=fold_el"));
    screen.open = false;
    ctx.refresh(@src());
    _ = try t.settle(ctx, &screen);
    try expect(line_has(&t, "color=muted", "icon=chevron_right tag=fold"));
    try expect(line_has(&t, "color=faint", "icon=chevron_down"));
}

// no reference test: git grep a0301b53d -- src/ has no element Rule; the plan view's step bar
// (src/gui/app_plan.odin:204) and line (src/gui/app_plan.odin:236) are rects in THEME.border.
test "kit: Rule fills its line in the border color, one pixel thin and none in cells" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, PIXELS);
    defer t.deinit();
    var screen: FoldScreen = .{};
    _ = try t.settle(ctx, &screen);
    const width = try width_of(ctx, "fold_col");
    var buffer: [64]u8 = undefined;
    const across = try std.mem.print(&buffer, "{d}x1 color=border", .{width});
    try expect(line_has(&t, "rectangle ", across));
    try expect(line_has(&t, "rectangle ", "2x10 color=border"));

    const cells_ctx = try Context.create(gpa, .{});
    defer cells_ctx.destroy(gpa);
    var cells: Testing = .init(gpa, CELLS);
    defer cells.deinit();
    _ = try cells.settle(cells_ctx, &screen);
    try expect_equal(@as(f32, 0), Rule.hairline(cells_ctx));
    try expect_equal(@as(f32, 1), Rule.hairline(ctx));
}

/// A timeline row: a lane, then a label, in a row 30 high.
const LaneScreen = struct {
    lane: @import("ymui").id.Id = .none,

    pub fn run(screen: *LaneScreen, ctx: *Context) Error!void {
        _ = try element.box_begin(ctx, @src(), .{ .tag = "lane_row", .height = .{ .fixed = 30 } });
        var tree = elements.open(ctx);
        defer tree.close();
        screen.lane = try tree.lower_id(ctx, IconTile.lane(.brain).text_color(.accent).at(@src()));
        _ = try element.label(ctx, @src(), "Thought", .{});
        element.box_end(ctx);
    }
};

// reference: src/gui/app_thinking.odin:35 (the row's icon lane, a glyph centered in its rows)
// no reference test: git grep a0301b53d -- src/ has no element for the lane; the timeline rows
// (src/gui/app_tools.odin) center a 16-point glyph in a 24-point lane.
test "kit: IconTile.lane is as tall as its row, 1.5 glyphs wide in pixels and one cell in cells" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, PIXELS);
    defer t.deinit();
    var screen: LaneScreen = .{};
    _ = try t.settle(ctx, &screen);
    const lane = ctx.box_of(screen.lane) orelse return error.TagNotFound;
    const glyph = try text_box(&t, "icon=brain");
    try expect_equal(@as(f32, 30), lane.height);
    try expect_equal(glyph.width * 1.5, lane.width);
    try expect_equal(lane.x + glyph.width / 4, glyph.x);
    try expect(line_has(&t, "role=ui color=accent", "icon=brain"));

    const cells_ctx = try Context.create(gpa, .{});
    defer cells_ctx.destroy(gpa);
    var cells: Testing = .init(gpa, CELLS);
    defer cells.deinit();
    _ = try cells.settle(cells_ctx, &screen);
    const cell_lane = cells_ctx.box_of(screen.lane) orelse return error.TagNotFound;
    try expect_equal(@as(f32, 1), cell_lane.width);
}

/// Key hints and option rows in begin/end code and as elements, as the ask card draws them.
const OptionScreen = struct {
    disabled: bool = false,
    picked: bool = false,
    keyed: bool = false,
    hot: bool = false,

    pub fn run(screen: *OptionScreen, ctx: *Context) Error!void {
        _ = try element.box_begin(ctx, @src(), .{
            .tag = "option_col",
            .width = .grow,
            .direction = .column,
        });
        _ = try element.box_begin(ctx, @src(), .{ .gap = .sm });
        try KeyHint.put(ctx, @src(), "Cmd+K", .{ .tag = "hint", .disabled = screen.disabled });
        element.box_end(ctx);
        var tree = elements.open(ctx);
        defer tree.close();
        try tree.lower(ctx, KeyHint.new("Esc").tag("hint_el").at(@src()));
        try tree.lower(ctx, OptionRow.new(.{
            .hint = "1",
            .label = "SQLite",
            .description = "a file",
            .picked = screen.picked,
            .keyed = screen.keyed,
            .hot = screen.hot,
        }).tag("one_line").at(@src()));
        var row = try tree.begin(ctx, OptionRow.new(.{
            .label = "Postgres",
            .description = "a server",
            .one_line = false,
        }).tag("stacked").at(@src()));
        _ = try element.label(ctx, @src(), "chip", .{});
        row.end(ctx);
        element.box_end(ctx);
    }
};

const ChoiceScreen = struct {
    hot: bool = false,
    keyed: bool = false,

    pub fn run(screen: *ChoiceScreen, ctx: *Context) Error!void {
        const column = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).flex_col()
            .tag("choice_col").w(.{ .fixed = 200 }));
        defer column.end(ctx);
        var tree = elements.open(ctx);
        defer tree.close();
        const look: ChoiceRow.Look = .{ .height = 24, .hot = screen.hot, .keyed = screen.keyed };
        const note = elements.text("a long note that does not fit in the row").text_color(.muted);
        try tree.lower(ctx, ChoiceRow.new(look).at(@src()).tag("choice")
            .child(elements.text("Main")).child(note));
    }
};

test "kit: ChoiceRow is a full-width row of its height, filled when hot or keyed" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, PIXELS);
    defer t.deinit();
    var screen: ChoiceScreen = .{};
    _ = try t.settle(ctx, &screen);
    const row = try box_of(ctx, "choice");
    try expect_equal(@as(f32, 200), row.width);
    try expect_equal(@as(f32, 24), row.height);
    try expect(!line_has(&t, "rectangle ", "tag=choice"));
    const main = try text_box(&t, "\"Main\"");
    try expect(main.x > row.x);
    try expect(main.y > row.y);

    screen.keyed = true;
    ctx.refresh(@src());
    _ = try t.settle(ctx, &screen);
    try expect(line_has(&t, "color=selection", "tag=choice"));
    screen.hot = true;
    ctx.refresh(@src());
    _ = try t.settle(ctx, &screen);
    try expect(line_has(&t, "color=hover", "tag=choice"));
    try expect(!line_has(&t, "color=selection", "tag=choice"));
    screen.keyed = false;
    ctx.refresh(@src());
    _ = try t.settle(ctx, &screen);
    try expect(line_has(&t, "color=hover", "tag=choice"));
}

// reference: src/gui/app_settings_nav.odin:490 (keycap: a key name in a small box)
// no reference test: git -C odin/ymir grep -n 'keycap' a0301b53d -- 'src/gui/*test*' finds none;
// the cap look and its 44x18 box come from badge_test.zig ("Cmd+K", mono 8 per glyph).
test "kit: KeyHint is a key name in a chip cap with mono text, faint when disabled" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, PIXELS);
    defer t.deinit();
    var screen: OptionScreen = .{};
    _ = try t.settle(ctx, &screen);
    const cap = try box_of(ctx, "hint");
    try expect_equal(@as(f32, 48), cap.width);
    try expect_equal(@as(f32, 18), cap.height);
    try expect(line_has(&t, "rectangle ", "color=raised radius=chip tag=hint"));
    try expect(line_has(&t, "role=mono color=text", "\"Cmd+K\""));
    try expect(line_has(&t, "border ", "kind=thin radius=chip"));
    try expect(line_has(&t, "radius=chip tag=hint_el", "rectangle "));
    try expect(line_has(&t, "role=mono color=text", "\"Esc\""));
    screen.disabled = true;
    ctx.refresh(@src());
    _ = try t.settle(ctx, &screen);
    try expect(line_has(&t, "role=mono color=faint", "\"Cmd+K\""));

    const cells_ctx = try Context.create(gpa, .{});
    defer cells_ctx.destroy(gpa);
    var cells: Testing = .init(gpa, CELLS);
    defer cells.deinit();
    _ = try cells.settle(cells_ctx, &screen);
    try expect_equal(@as(f32, 1), (try box_of(cells_ctx, "hint")).height);
    try expect(!line_has(&cells, "border ", "radius=chip"));
}

// reference: src/gui/app_ask.odin:474 (the option row: the keycap of its digit, then its text)
// no reference test: git -C odin/ymir grep -n 'ask_row' a0301b53d -- 'src/gui/*test*' finds
// none; src/gui/app_ask.odin:626 (ask_row) puts the description inline or under the label.
test "kit: OptionRow puts its key hint, label and description, filled when picked or hot" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, PIXELS);
    defer t.deinit();
    var screen: OptionScreen = .{};
    _ = try t.settle(ctx, &screen);
    try expect(line_has(&t, "role=mono color=text", "\"1\""));
    try expect(line_has(&t, "role=ui color=text", "\"SQLite\""));
    try expect(line_has(&t, "role=small color=muted", "\"a file\""));
    try expect(!line_has(&t, "rectangle ", "tag=one_line"));
    try expect_equal(try width_of(ctx, "option_col"), try width_of(ctx, "one_line"));
    const label = try text_box(&t, "\"SQLite\"");
    const description = try text_box(&t, "\"a file\"");
    try expect(description.x > label.x + label.width);
    try expect(description.y < label.y + label.height);
    const hint = try text_box(&t, "\"1\"");
    try expect(hint.x < label.x);
    const stacked = try text_box(&t, "\"Postgres\"");
    const under = try text_box(&t, "\"a server\"");
    try expect_equal(stacked.x, under.x);
    try expect(under.y >= stacked.y + stacked.height);
    const chip = try text_box(&t, "\"chip\"");
    try expect(chip.x > stacked.x + stacked.width);

    screen.picked = true;
    ctx.refresh(@src());
    _ = try t.settle(ctx, &screen);
    try expect(line_has(&t, "color=selection", "tag=one_line"));
    try expect(line_has(&t, "color=strong", "\"SQLite\""));
    screen.picked = false;
    screen.keyed = true;
    ctx.refresh(@src());
    _ = try t.settle(ctx, &screen);
    try expect(line_has(&t, "color=selection", "tag=one_line"));
    try expect(line_has(&t, "role=ui color=text", "\"SQLite\""));
    screen.keyed = false;
    screen.hot = true;
    ctx.refresh(@src());
    _ = try t.settle(ctx, &screen);
    try expect(line_has(&t, "color=hover", "tag=one_line"));
    try expect(line_has(&t, "color=strong", "\"SQLite\""));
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

/// A live caption with its sweep and a still one without.
const ShimmerScreen = struct {
    pub fn run(_: *ShimmerScreen, ctx: *Context) Error!void {
        _ = try element.box_begin(ctx, @src(), .{ .direction = .column });
        var tree = elements.open(ctx);
        defer tree.close();
        const sweep: @import("ymui").command.Sweep = .{ .phase = 0.5, .width = 72 };
        try tree.lower(ctx, ShimmerLabel.new("Running", sweep).tag("live").at(@src()));
        try tree.lower(ctx, ShimmerLabel.new("Done", null).text_color(.faint).at(@src()));
        element.box_end(ctx);
    }
};

// reference: src/gui/app_tools.odin:458-462 (the live verb of a running tool sweeps)
// no reference test: git -C odin/ymir grep -n 'shimmer' a0301b53d -- 'src/gui/*test*' finds none;
// the caption is muted ui text (timeline_view.zig `shimmer_label`, now this component).
test "kit: ShimmerLabel sweeps a muted caption with a band and keeps a still one plain" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, PIXELS);
    defer t.deinit();
    var screen: ShimmerScreen = .{};
    _ = try t.settle(ctx, &screen);
    try expect(line_has(&t, "role=ui color=muted \"Running\"", "tag=live"));
    try expect(line_has(&t, "role=ui color=faint", "\"Done\""));
    const live = try text_box(&t, "\"Running\"");
    var buffer: [64]u8 = undefined;
    const band = try std.mem.print(&buffer, "shimmer {d},{d} {d}x{d}", .{
        live.x, live.y, live.width, live.height,
    });
    try expect(line_has(&t, band, ""));
    try expect_equal(1, std.mem.count(u8, t.recorded(), "shimmer "));
}

const TabBodyView = struct {
    pub const Cx = elements.Cx(@This());

    pub fn render(_: *@This(), _: *Window, _: *Cx) Element {
        return div().flex_col().w(.grow).tag("col").child(TabBody.new().tag("body")
            .child(elements.text("First")).child(elements.text("Second")));
    }
};

// no reference test: git grep -n -i 'tab_body\|fold_entry' a0301b53d -- src/ finds nothing;
// the Git and jj tab bodies (src/gui/app_git_tabs.odin:1103, :1565) start sm in from the pane.
test "kit: TabBody is a full-width column with sm padding and an sm gap" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, PIXELS);
    defer t.deinit();
    var view: TabBodyView = .{};
    const root: elements.Root(TabBodyView) = .{ .view = &view };
    _ = try t.settle(ctx, root);
    const body = try box_of(ctx, "body");
    try expect_equal(try width_of(ctx, "col"), body.width);
    const pad: f32 = @floatFromInt(ctx.metrics.space(.sm));
    const first = try text_box(&t, "\"First\"");
    try expect_equal(body.x + pad, first.x);
    try expect_equal(body.y + pad, first.y);
    const second = try text_box(&t, "\"Second\"");
    try expect_equal(first.x, second.x);
    try expect_equal(first.y + first.height + pad, second.y);
}

const FoldEntryView = struct {
    pub const Cx = elements.Cx(@This());

    pub fn render(_: *@This(), _: *Window, _: *Cx) Element {
        return div().flex_col().w(.grow).tag("col").child(FoldEntry.new().tag("entry")
            .child(elements.text("Head"))
            .child(FoldEntry.actions().tag("actions").child(elements.text("Act"))
            .child(elements.text("More"))));
    }
};

// no reference test: git grep -n -i 'tab_body\|fold_entry' a0301b53d -- src/ finds nothing;
// an open branch, commit or bookmark shows its actions in a row under it.
test "kit: FoldEntry stacks its head and its actions row xs apart; the actions sit sm in" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, PIXELS);
    defer t.deinit();
    var view: FoldEntryView = .{};
    const root: elements.Root(FoldEntryView) = .{ .view = &view };
    _ = try t.settle(ctx, root);
    const entry = try box_of(ctx, "entry");
    try expect_equal(try width_of(ctx, "col"), entry.width);
    const actions = try box_of(ctx, "actions");
    try expect_equal(entry.width, actions.width);
    const gap: f32 = @floatFromInt(ctx.metrics.space(.xs));
    const inset: f32 = @floatFromInt(ctx.metrics.space(.sm));
    const head = try text_box(&t, "\"Head\"");
    try expect_equal(entry.x, head.x);
    try expect_equal(head.y + head.height + gap, actions.y);
    const act = try text_box(&t, "\"Act\"");
    try expect_equal(actions.x + inset, act.x);
    try expect_equal(actions.y, act.y);
    const more = try text_box(&t, "\"More\"");
    try expect_equal(act.x + act.width + gap, more.x);
}

const FRUITS = [_][]const u8{ "Apple", "Banana", "Cherry" };

const SelectView = struct {
    selected: u32 = 0,
    picked: ?u32 = null,
    pub const Cx = elements.Cx(@This());

    pub fn render(view: *@This(), _: *Window, cx: *Cx) Element {
        return div().flex_col().child(Select.new(&view.selected, &FRUITS).element()
            .tag("kit_sel").accessible_label("Fruit").on_change(cx.listener(on_change)));
    }

    fn on_change(view: *@This(), cx: *Cx) void {
        switch (cx.event()) {
            .picked => |index| view.picked = index,
            else => {},
        }
    }
};

// no reference test: the reference (a0301b53d) is not in this checkout to search; the begin/end
// behavior of the select is in select_test.zig, and the element form has no reference.
test "kit: Select element opens on a click, picks a row and calls on_change with its index" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(40, 12));
    defer t.deinit();
    var view: SelectView = .{};
    const root: elements.Root(SelectView) = .{ .view = &view };
    _ = try t.settle(ctx, root);
    try expect(ctx.find_tag("kit_sel.list") == null);
    try expect(line_has(&t, "text ", "\"Apple\""));
    try t.click_tag(ctx, "kit_sel");
    _ = try t.settle(ctx, root);
    try expect(ctx.find_tag("kit_sel.list") != null);
    try t.click_tag(ctx, "kit_sel.2");
    _ = try t.settle(ctx, root);
    try expect(ctx.find_tag("kit_sel.list") == null);
    try expect_equal(@as(u32, 2), view.selected);
    try expect_equal(@as(?u32, 2), view.picked);
}

const HeaderScreen = struct {
    closed: u32 = 0,

    pub fn run(screen: *HeaderScreen, ctx: *Context) Error!void {
        const width: element.Sizing = .{ .fixed = if (ctx.metrics.unit == .pixel) 300 else 30 };
        var tree = elements.open(ctx);
        const column = try tree.begin_and_close(ctx, div().flex_col().tag("col"));
        defer column.end(ctx);
        if (try DialogHeader.show(ctx, @src(), "Save layout", .{
            .width = width,
            .title_tag = "head_title",
            .close_tag = "head_close",
        })) screen.closed += 1;
        var body_tree = elements.open(ctx);
        defer body_tree.close();
        try body_tree.lower(ctx, DialogHeader.body(width).tag("head_body")
            .child(elements.text("Body")));
    }
};

// The save layout, End session and cleanup dialogs open with this row.
test "kit: DialogHeader puts the bold title left, the close button right, and fires on a click" {
    for ([_]metrics.Metrics{ PIXELS, CELLS }) |frame| {
        const ctx = try Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var t: Testing = .init(gpa, frame);
        defer t.deinit();
        var screen: HeaderScreen = .{};
        _ = try t.settle(ctx, &screen);
        const pixel = frame.unit == .pixel;
        const col = try box_of(ctx, "col");
        try expect_equal(@as(f32, if (pixel) 300 else 30), col.width);
        try expect(line_has(&t, "role=bold color=strong \"Save layout\"", "tag=head_title"));
        const title = try box_of(ctx, "head_title");
        try expect_equal(col.x, title.x);
        const button = try box_of(ctx, "head_close");
        try expect_equal(col.x + col.width, button.x + button.width);
        try expect(button.x >= title.x + title.width);
        const body = try box_of(ctx, "head_body");
        try expect_equal(col.width, body.width);
        const pad: f32 = @floatFromInt(ctx.metrics.space(.toolbar_pad));
        const body_text = try text_box(&t, "\"Body\"");
        try expect_equal(body.y + pad, body_text.y);
        try expect_equal(@as(u32, 0), screen.closed);
        try t.click_tag(ctx, "head_close");
        _ = try t.settle(ctx, &screen);
        try expect_equal(@as(u32, 1), screen.closed);
    }
}

const TabStrip = struct {
    selected: u32 = 0,
    closed: u32 = 0,

    pub fn run(strip: *TabStrip, ctx: *Context) Error!void {
        var tree = elements.open(ctx);
        defer tree.close();
        var row = try tree.begin(ctx, div().at(@src()).tag("strip").w(.grow)
            .h(.{ .fixed = 30 }).gap(.tab_gap));
        defer row.end(ctx);
        const names = [_][]const u8{ "Main", "Notes" };
        const tags = [_][]const u8{ "tab_a", "tab_b" };
        const closes = [_][]const u8{ "close_a", "close_b" };
        for (names, tags, closes, 0..) |name, tag, close, index| {
            const tab_id = try ctx.make_id(@src(), .{ .number = index });
            try row.lower(ctx, components.Tab.new(name, .{
                .active = index == 0,
                .icon = .file,
                .close_tag = close,
                .join = if (index == 0) .flush_left else .curved,
            }).with_id(tab_id).tag(tag));
            switch (components.Tab.action(ctx, tab_id)) {
                .none => {},
                .select => strip.selected += 1,
                .close => strip.closed += 1,
            }
        }
    }
};

/// The box of the first rectangle whose record line holds `needle`.
fn rectangle_box(t: *Testing, needle: []const u8) !metrics.Rect {
    var lines = std.mem.splitScalar(u8, t.recorded(), '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "rectangle ")) continue;
        if (std.mem.find(u8, line, needle) == null) continue;
        var fields = std.mem.tokenizeAny(u8, line["rectangle ".len..], ", x");
        const x = try std.fmt.parseFloat(f32, fields.next() orelse return error.BadRecord);
        const y = try std.fmt.parseFloat(f32, fields.next() orelse return error.BadRecord);
        const width = try std.fmt.parseFloat(f32, fields.next() orelse return error.BadRecord);
        const height = try std.fmt.parseFloat(f32, fields.next() orelse return error.BadRecord);
        return .{ .x = x, .y = y, .width = width, .height = height };
    }
    return error.TagNotFound;
}

test "kit: Tab fills its pill around the icon, the label and the × under the pointer" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, PIXELS);
    defer t.deinit();
    var strip: TabStrip = .{};
    _ = try t.settle(ctx, &strip);
    // The active tab fills its whole box; the idle one has no fill at rest.
    try expect(line_has(&t, "color=tab_active", "tag=tab_a"));
    try expect(!line_has(&t, "color=hover", ""));
    const a = try box_of(ctx, "tab_a");
    const b = try box_of(ctx, "tab_b");
    const sizes: components.Tab.Sizes = .of(&ctx.metrics);
    try expect_equal(sizes.height, a.height);
    try expect_equal(@as(f32, @floatFromInt(ctx.metrics.space(.tab_gap))), b.x - (a.x + a.width));

    try t.move_to(ctx, "tab_b");
    _ = try t.settle(ctx, &strip);
    const pill = try rectangle_box(&t, "color=hover radius=inner");
    try expect_equal(b.x, pill.x);
    try expect_equal(b.width, pill.width);
    try expect_equal(b.y + sizes.hover_top, pill.y);
    try expect_equal(sizes.hover_height, pill.height);
    const close = try box_of(ctx, "close_b");
    try expect(pill.x <= close.x and close.x + close.width <= pill.x + pill.width);
    try expect(pill.y <= close.y and close.y + close.height <= pill.y + pill.height);
    // The active tab never takes the hover fill.
    try t.move_to(ctx, "tab_a");
    _ = try t.settle(ctx, &strip);
    try expect(!line_has(&t, "color=hover radius=inner", ""));

    try t.click_tag(ctx, "tab_b");
    _ = try t.settle(ctx, &strip);
    try expect_equal(@as(u32, 1), strip.selected);
    try t.click_tag(ctx, "close_b");
    _ = try t.settle(ctx, &strip);
    try expect_equal(@as(u32, 1), strip.closed);
    try expect_equal(@as(u32, 1), strip.selected);
}

const TabElementView = struct {
    selected: u32 = 0,
    closed: u32 = 0,

    const Cx = elements.Cx(TabElementView);

    pub fn render(_: *TabElementView, _: *elements.Window, cx: *Cx) Element {
        return div().flex_row().w(.grow).h(.{ .fixed = 30 }).gap(.tab_gap)
            .child(components.Tab.new("Main", .{
                .active = true,
                .icon = .file,
                .close_tag = "el_close_a",
                .join = .flush_left,
            }).id("el_tab_a").tag("el_tab_a")
                .on_click(cx.listener(on_select))
                .on_close(cx.listener(on_close))
                .child(div().id("el_extra").tag("el_extra").w(.{ .fixed = 4 }).h(.{ .fixed = 4 })))
            .child(components.Tab.new("Notes", .{
            .active = false,
            .icon = .file,
            .close_tag = "el_close_b",
            .join = .curved,
        }).id("el_tab_b").tag("el_tab_b")
            .on_click(cx.listener(on_select))
            .on_close(cx.listener(on_close)));
    }

    fn on_select(view: *TabElementView, cx: *Cx) void {
        view.selected += 1;
        cx.notify();
    }

    fn on_close(view: *TabElementView, cx: *Cx) void {
        view.closed += 1;
        cx.notify();
    }
};

test "kit: Tab element fires on_click, on_close and lowers child inside the tab" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, PIXELS);
    defer t.deinit();
    var view: TabElementView = .{};
    const root: elements.Root(TabElementView) = .{ .view = &view };
    _ = try t.settle(ctx, root);
    try expect(line_has(&t, "color=tab_active", "tag=el_tab_a"));
    try expect(ctx.find_tag("el_extra") != null);

    try t.click_tag(ctx, "el_tab_b");
    _ = try t.settle(ctx, root);
    try expect_equal(@as(u32, 1), view.selected);

    try t.click_tag(ctx, "el_close_b");
    _ = try t.settle(ctx, root);
    try expect_equal(@as(u32, 1), view.closed);
    try expect_equal(@as(u32, 1), view.selected);
}

const PaintedFill = struct {
    box: metrics.Rect,
    radius: metrics.Radius,
};

fn painted_fill(ctx: *const Context, tag: []const u8) !PaintedFill {
    const id = ctx.find_tag(tag) orelse return error.TagNotFound;
    for (ctx.commands.items) |cmd| {
        if (cmd.kind != .rectangle or cmd.data == .none) continue;
        const data = ctx.data.items[@backingInt(cmd.data)];
        if (data.id == id and (data.color == .hover or data.color == .selection)) {
            return .{ .box = cmd.box, .radius = data.radius };
        }
    }
    return error.MissingRowFill;
}

const MenuRowGapScreen = struct {
    open: bool = true,
    const ITEMS = [_]Menu.Item{
        .{ .label = "Changes", .tag = "row_a", .kind = .{ .radio = true } },
        .{ .label = "All recorded edits", .tag = "row_b", .kind = .{ .radio = false } },
        .{ .label = "Uncommitted", .tag = "row_c", .kind = .{ .radio = false } },
    };

    pub fn run(screen: *MenuRowGapScreen, ctx: *Context) Error!void {
        const anchor = try element.box_begin(ctx, @src(), .{
            .tag = "menu_anchor",
            .width = .{ .fixed = 80 },
            .height = .{ .fixed = 24 },
        });
        element.box_end(ctx);
        _ = try Menu.new().tag("menu_card").show(ctx, @src(), anchor, &screen.open, &ITEMS);
    }
};

const SelectRowGapScreen = struct {
    selected: u32 = 0,
    const ITEMS = [_][]const u8{
        "One", "Two", "Three", "Four", "Five", "Six", "Seven", "Eight", "Nine", "Ten",
    };

    pub fn run(screen: *SelectRowGapScreen, ctx: *Context) Error!void {
        _ = try Select.new(&screen.selected, &ITEMS).tag("sel").show(ctx, @src());
    }
};

const EditMenuRowGapScreen = struct {
    edit: components.EditMenu = .{},
    const ROWS = [_]components.EditMenu.Row{
        .{ .label = "Copy", .tag = "edit_copy" },
        .{ .label = "Paste", .tag = "edit_paste" },
    };

    pub fn run(screen: *EditMenuRowGapScreen, ctx: *Context) Error!void {
        _ = try screen.edit.draw(ctx, @src(), "edit_card", &ROWS);
    }
};

const ChoiceOptionGapScreen = struct {
    pub fn run(_: *ChoiceOptionGapScreen, ctx: *Context) Error!void {
        var tree = elements.open(ctx);
        defer tree.close();
        const card = div().flex_col().tag("choice_card").w(.{ .fixed = 220 })
            .p(.menu_hover_inset).gap(.menu_row_gap).bg(.surface).border(.thin).rounded(.card)
            .child(ChoiceRow.new(.{ .height = 24, .keyed = true }).tag("choice_0")
                .child(elements.text("First")))
            .child(ChoiceRow.new(.{ .height = 24, .hot = true }).tag("choice_1")
            .child(elements.text("Second")));
        const opts = div().flex_col().tag("option_card").w(.{ .fixed = 220 })
            .p(.menu_hover_inset).gap(.menu_row_gap).bg(.surface).border(.thin).rounded(.card)
            .child(OptionRow.new(.{ .hint = "1", .label = "Alpha", .picked = true }).tag("opt_0"))
            .child(OptionRow.new(.{ .hint = "2", .label = "Beta", .hot = true }).tag("opt_1"));
        try tree.lower(ctx, div().flex_col().gap(.md).child(card).child(opts));
    }
};

test "kit: menu and list rows keep a gap between fills and an inset from the popover" {
    for ([_]f32{ 1, 2 }) |scale| {
        const frame = metrics.Metrics.pixels(.{ .width = 640, .height = 480 }, scale);
        const expected_gap = frame.gap(.menu_row_gap);
        const expected_inset = frame.gap(.menu_hover_inset);
        try expect(expected_gap > 0);
        try expect(expected_inset > 0);

        // 1. Action menu (Diff source menu): active row 0 and hovered row 1 have a gap and inset.
        {
            const ctx = try Context.create(gpa, .{});
            defer ctx.destroy(gpa);
            var t: Testing = .init(gpa, frame);
            defer t.deinit();
            var screen: MenuRowGapScreen = .{};
            _ = try t.settle(ctx, &screen);
            // One row is lit at a time: the first by the open, then the one under the pointer.
            const first = try painted_fill(ctx, "row_a");
            try t.move_to(ctx, "row_b");
            _ = try t.settle(ctx, &screen);
            try std.testing.expectError(error.MissingRowFill, painted_fill(ctx, "row_a"));
            const card = try box_of(ctx, "menu_card");
            const second = try painted_fill(ctx, "row_b");
            const last = try box_of(ctx, "row_c");
            const right_inset = (card.x + card.width) - (first.box.x + first.box.width);
            try expect_equal(expected_gap, second.box.y - (first.box.y + first.box.height));
            try expect_equal(expected_inset, first.box.x - card.x);
            try expect_equal(expected_inset, right_inset);
            try expect_equal(expected_inset, first.box.y - card.y);
            try expect_equal(expected_inset, (card.y + card.height) - (last.y + last.height));
            try expect(first.radius != .none);
            try expect(second.radius != .none);
        }

        // 2. Scrolling Select: highlighted row 0 and hovered row 1 have a gap and inset.
        {
            const ctx = try Context.create(gpa, .{});
            defer ctx.destroy(gpa);
            var t: Testing = .init(gpa, frame);
            defer t.deinit();
            var screen: SelectRowGapScreen = .{};
            _ = try t.settle(ctx, &screen);
            try t.click_tag(ctx, "sel");
            _ = try t.settle(ctx, &screen);
            try t.move_to(ctx, "sel.1");
            _ = try t.settle(ctx, &screen);
            const card = try box_of(ctx, "sel.list");
            const first = try painted_fill(ctx, "sel.0");
            const second = try painted_fill(ctx, "sel.1");
            const right_inset = (card.x + card.width) - (first.box.x + first.box.width);
            try expect_equal(expected_gap, second.box.y - (first.box.y + first.box.height));
            try expect_equal(expected_inset, first.box.x - card.x);
            try expect_equal(expected_inset, right_inset);
            try expect_equal(expected_inset, first.box.y - card.y);
            try expect(first.radius != .none);
            try expect(second.radius != .none);
        }

        // 3. EditMenu: adjacent rows keep the row gap and card inset.
        {
            const ctx = try Context.create(gpa, .{});
            defer ctx.destroy(gpa);
            var t: Testing = .init(gpa, frame);
            defer t.deinit();
            var screen: EditMenuRowGapScreen = .{};
            screen.edit.open_at(.{ .x = 20 * scale, .y = 20 * scale });
            _ = try t.settle(ctx, &screen);
            try t.move_to(ctx, "edit_copy");
            _ = try t.settle(ctx, &screen);
            const card = try box_of(ctx, "edit_card");
            const first = try painted_fill(ctx, "edit_copy");
            const second = try box_of(ctx, "edit_paste");
            const right_inset = (card.x + card.width) - (first.box.x + first.box.width);
            try expect_equal(expected_gap, second.y - (first.box.y + first.box.height));
            try expect_equal(expected_inset, first.box.x - card.x);
            try expect_equal(expected_inset, right_inset);
            try expect_equal(expected_inset, first.box.y - card.y);
            try expect_equal(expected_inset, (card.y + card.height) - (second.y + second.height));
            try expect(first.radius != .none);
        }

        // 4. ChoiceRow and OptionRow: fills are rounded boxes, inset and parted by the row gap.
        {
            const ctx = try Context.create(gpa, .{});
            defer ctx.destroy(gpa);
            var t: Testing = .init(gpa, frame);
            defer t.deinit();
            var screen: ChoiceOptionGapScreen = .{};
            _ = try t.settle(ctx, &screen);
            const c_card = try box_of(ctx, "choice_card");
            const c0 = try painted_fill(ctx, "choice_0");
            const c1 = try painted_fill(ctx, "choice_1");
            const c_right = (c_card.x + c_card.width) - (c0.box.x + c0.box.width);
            try expect_equal(expected_gap, c1.box.y - (c0.box.y + c0.box.height));
            try expect_equal(expected_inset, c0.box.x - c_card.x);
            try expect_equal(expected_inset, c_right);
            try expect(c0.radius != .none);
            try expect(c1.radius != .none);

            const o_card = try box_of(ctx, "option_card");
            const o0 = try painted_fill(ctx, "opt_0");
            const o1 = try painted_fill(ctx, "opt_1");
            const o_right = (o_card.x + o_card.width) - (o0.box.x + o0.box.width);
            try expect_equal(expected_gap, o1.box.y - (o0.box.y + o0.box.height));
            try expect_equal(expected_inset, o0.box.x - o_card.x);
            try expect_equal(expected_inset, o_right);
            try expect(o0.radius != .none);
            try expect(o1.radius != .none);
        }
    }
}

const KIT_MARKDOWN_SAMPLE =
    "# Title\n" ++
    "## Sub\n" ++
    "Body with **bold**, *italic*, `code`, and [docs](https://ziglang.org).\n" ++
    "- item\n" ++
    "- [x] done\n" ++
    "> quote\n" ++
    "---\n" ++
    "```zig\n" ++
    "const x = 1;\n" ++
    "```\n" ++
    "| Col | Val |\n" ++
    "| --- | --- |\n" ++
    "| a | `b` |";

const MarkdownKitScreen = struct {
    mode: Markdown.Mode = .chat,
    width: f32 = 420,
    use_element: bool = true,

    pub fn run(screen: *const MarkdownKitScreen, ctx: *Context) Error!void {
        if (screen.use_element) {
            try elements.mount(ctx, MarkdownKitScreen, @constCast(screen), render);
        } else {
            _ = try Markdown.draw(ctx, @src(), KIT_MARKDOWN_SAMPLE, .{
                .mode = screen.mode,
                .width = screen.width,
            });
        }
    }

    fn render(screen: *MarkdownKitScreen, _: *Window, _: *elements.Cx(MarkdownKitScreen)) Element {
        return Markdown.with_options(KIT_MARKDOWN_SAMPLE, .{
            .mode = screen.mode,
            .width = screen.width,
        });
    }
};

test "kit markdown: blocks, inline spans, fence Clipboard copy, table and document mode" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 520, .height = 640 }, 1));
    defer t.deinit();

    // Narrow and wide chat mode via Element API.
    for ([_]f32{ 260, 480 }) |w| {
        const screen: MarkdownKitScreen = .{ .mode = .chat, .width = w, .use_element = true };
        _ = try t.settle(ctx, &screen);
        const rec = t.recorded();
        try expect(std.mem.find(u8, rec, "\"Title\"") != null);
        try expect(std.mem.find(u8, rec, "\"bold\"") != null);
        try expect(std.mem.find(u8, rec, "\"code\"") != null);
        try expect(std.mem.find(u8, rec, "\"docs\"") != null);
        try expect(std.mem.find(u8, rec, "\"const x = 1;\"") != null);
        try expect(std.mem.find(u8, rec, "\"Col\"") != null);
        const root = try box_of(ctx, Markdown.DEFAULT_TAG);
        const fence = try box_of(ctx, "markdown_fence");
        const table = try box_of(ctx, "markdown_table");
        try expect(fence.y >= root.y and table.y >= fence.y + fence.height);
        try expect(table.y + table.height <= root.y + root.height);
    }

    // Hover fence reveals kit Clipboard copy button; click copies body and shows check.
    const screen: MarkdownKitScreen = .{ .mode = .chat, .width = 480, .use_element = false };
    _ = try t.settle(ctx, &screen);
    try expect(ctx.find_tag("copy_fence") == null);
    try t.move_to(ctx, "markdown_fence");
    _ = try t.settle(ctx, &screen);
    const hovered_fence = try box_of(ctx, "markdown_fence");
    const copy_btn = try box_of(ctx, "copy_fence");
    const pad_x = metrics.RichText.FENCE_PAD_X * Markdown.rich_scale(ctx);
    const right_inset = (hovered_fence.x + hovered_fence.width) - (copy_btn.x + copy_btn.width);
    try expect(@abs(right_inset - pad_x) <= 0.5);
    try t.click_tag(ctx, "copy_fence");
    _ = try t.settle(ctx, &screen);
    try std.testing.expectEqualStrings("const x = 1;", t.clipboard_text());
    try expect(std.mem.find(u8, t.recorded(), "icon=check") != null);

    // Document mode applies xxl page inset around blocks.
    const doc: MarkdownKitScreen = .{ .mode = .document, .width = 480, .use_element = false };
    _ = try t.settle(ctx, &doc);
    const doc_root = try box_of(ctx, Markdown.DEFAULT_TAG);
    const doc_fence = try box_of(ctx, "markdown_fence");
    try expect(doc_fence.x >= doc_root.x + ctx.metrics.gap(.xxl));

    // Cells mode draws without crashing and keeps the component tag.
    const cell_ctx = try Context.create(gpa, .{});
    defer cell_ctx.destroy(gpa);
    var ct: Testing = .init(gpa, .cells(60, 24));
    defer ct.deinit();
    const cell_screen: MarkdownKitScreen = .{ .mode = .chat, .width = 0, .use_element = true };
    _ = try ct.settle(cell_ctx, &cell_screen);
    try expect(cell_ctx.find_tag(Markdown.DEFAULT_TAG) != null);
    try expect(std.mem.find(u8, ct.recorded(), "\"Title\"") != null);
}

const DocPluginProbe = struct {
    doc: *Markdown.Document,
    width: f32 = 460,
    height: f32 = 320,

    fn measure(_: *const Context, language: []const u8, _: []const u8) ?f32 {
        return if (std.ascii.eqlIgnoreCase(language, "diagram")) 60 else null;
    }

    fn draw_diagram(
        ctx: *Context,
        _: []const u8,
        _: []const u8,
        _: f32,
        height: f32,
    ) Error!void {
        var tree = elements.open(ctx);
        defer tree.close();
        try tree.lower(ctx, div().tag("custom_diag").h(.{ .fixed = height })
            .child(elements.text("Diagram body")));
    }

    pub fn run(self: *const @This(), ctx: *Context) Error!void {
        self.doc.draw(gpa, ctx, self.width, self.height, .{
            .mode = .document,
            .document_key = "kit.md",
            .fence_plugin = .{ .measure = measure, .draw = draw_diagram },
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.CommandsFull,
            else => |rest| return rest,
        };
    }
};

test "kit markdown document: caches layout across steady frames and toggles custom fence plugin" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 520, .height = 400 }, 1));
    defer t.deinit();

    var doc: Markdown.Document = .{};
    defer doc.deinit(gpa);
    const md =
        \\# Doc Title
        \\
        \\```diagram
        \\raw source line
        \\```
        \\
    ;
    try doc.set_source(gpa, md, &.{});
    const probe: DocPluginProbe = .{ .doc = &doc };
    _ = try t.settle(ctx, &probe);
    try expect(ctx.find_tag(Markdown.DEFAULT_TAG) != null);
    try expect(ctx.find_tag("markdown_body") != null);
    try expect(ctx.find_tag("custom_diag") != null);
    try expect(std.mem.find(u8, t.recorded(), "\"Diagram body\"") != null);
    try expect(std.mem.find(u8, t.recorded(), "raw source line") == null);

    // Steady frame performs zero re-layouts.
    _ = try @import("ymui").renderer.run_frame(ctx, &t, &probe);
    try expect_equal(@as(u32, 0), doc.laid_out);

    // Toggle diagram mode to source and back.
    try t.click_tag(ctx, "diagram_mode");
    _ = try t.settle(ctx, &probe);
    try expect(std.mem.find(u8, t.recorded(), "raw source line") != null);
    try expect(ctx.find_tag("custom_diag") == null);
    try t.click_tag(ctx, "diagram_mode");
    _ = try t.settle(ctx, &probe);
    try expect(ctx.find_tag("custom_diag") != null);
}

/// How many records of the frame hold `needle`.
fn record_count(t: *Testing, needle: []const u8) usize {
    return std.mem.count(u8, t.recorded(), needle);
}

// no reference test: the reference app has no element API
// (git grep -n "fn div" a0301b53d -- src: 0 hits)
test "kit: a 1000-row List draws only its visible rows and the wheel clamps at both ends" {
    const List = components.List;
    const View = struct {
        rows: [1000]List.Row = @splat(.{ .label = "row" }),
        selection: List.Selection = .{},

        pub const Cx = elements.Cx(@This());

        pub fn render(v: *@This(), _: *Window, _: *Cx) Element {
            return div().flex_col().size_full().child(
                List.virtual(@This(), "big", &v.rows, &v.selection, .{ .rows = 6 }, v, row)
                    .tag("big"),
            );
        }

        fn row(_: *@This(), index: u32, _: List.RowSlot) Element {
            return elements.fmt_text("row-{d}", .{index});
        }
    };
    // 128 elements cannot hold 1000 rows: only a virtual list fits.
    const ctx = try Context.create(gpa, .{ .elements_max = 128 });
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 320, .height = 400 }, 1));
    defer t.deinit();
    var view: View = .{};
    const root: elements.Root(View) = .{ .view = &view };

    _ = try t.settle(ctx, root);
    try expect_equal(6, record_count(&t, "\"row-"));
    const top = try text_box(&t, "\"row-0\"");
    try expect(record_count(&t, "\"row-6\"") == 0);

    // A wheel up at the first row keeps the first row in place.
    const box = try box_of(ctx, "big");
    try t.push(.{ .wheel = .{ .position = box.center(), .delta = .{ .x = 0, .y = -10 } } });
    _ = try t.settle(ctx, root);
    try expect_equal(top.y, (try text_box(&t, "\"row-0\"")).y);
    try expect_equal(6, record_count(&t, "\"row-"));

    // A wheel far down stops at the last row; a second one does not move it.
    try t.push(.{ .wheel = .{ .position = box.center(), .delta = .{ .x = 0, .y = 100_000 } } });
    _ = try t.settle(ctx, root);
    const last = try text_box(&t, "\"row-999\"");
    try expect_equal(6, record_count(&t, "\"row-"));
    try expect(record_count(&t, "\"row-0\"") == 0);
    try t.push(.{ .wheel = .{ .position = box.center(), .delta = .{ .x = 0, .y = 100_000 } } });
    _ = try t.settle(ctx, root);
    try expect_equal(last.y, (try text_box(&t, "\"row-999\"")).y);
    try expect_equal(6, record_count(&t, "\"row-"));
}

// no reference test: the reference app has no element API
// (git grep -n "fn div" a0301b53d -- src: 0 hits)
test "kit: MeasuredList keeps its anchor row in place when a row above it changes height" {
    const MeasuredList = components.MeasuredList;
    const Feed = struct {
        state: MeasuredList.State = .{},
        /// Rows 0 to 9 grow from 20 to 60 px.
        tall: bool = false,

        pub const Cx = elements.Cx(@This());

        fn row_key(f: *const @This(), index: u32) u64 {
            return if (f.tall and index < 10) index + 1_000_000 else index;
        }

        fn measure_row(f: *const @This(), _: *Context, index: u32, _: f32) f32 {
            return if (f.tall and index < 10) 60 else 20;
        }

        fn build_row(_: *@This(), index: u32, height: f32) Element {
            return div().w_full().h(.{ .fixed = height })
                .child(elements.fmt_text("row-{d}", .{index}));
        }

        pub fn render(f: *@This(), _: *Window, _: *Cx) Element {
            const list = MeasuredList.new(
                @This(),
                "feed",
                &f.state,
                200,
                f,
                row_key,
                measure_row,
                build_row,
                .{ .height = 100 },
            );
            return div().flex_col().size_full().child(list.tag("feed"));
        }
    };
    const ctx = try Context.create(gpa, .{ .elements_max = 128 });
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 320, .height = 200 }, 1));
    defer t.deinit();
    var feed: Feed = .{};
    const root: elements.Root(Feed) = .{ .view = &feed };
    _ = try t.settle(ctx, root);

    // Scroll until the first drawn row is below the rows that grow.
    const box = try box_of(ctx, "feed");
    const WHEELS_MAX = 40;
    for (0..WHEELS_MAX) |_| {
        if (feed.state.last_first >= 20) break;
        try t.push(.{ .wheel = .{ .position = box.center(), .delta = .{ .x = 0, .y = 10 } } });
        _ = try t.settle(ctx, root);
    } else return error.TestUnexpectedResult;
    const anchor = feed.state.last_first;
    var name_buffer: [16]u8 = undefined;
    const name = try std.mem.print(&name_buffer, "\"row-{d}\"", .{anchor});
    const before = try text_box(&t, name);

    feed.tall = true;
    _ = try t.settle(ctx, root);
    try expect_equal(anchor, feed.state.last_first);
    const after = try text_box(&t, name);
    try expect_equal(before.y, after.y);
    try expect_equal(before.x, after.x);
}

// no reference test: the reference app has no element API
// (git grep -n "fn div" a0301b53d -- src: 0 hits)
test "kit: ScrollArea element clips its content and the wheel clamps at both ends" {
    const ScrollArea = components.ScrollArea;
    const View = struct {
        pub const Cx = elements.Cx(@This());

        pub fn render(_: *@This(), _: *Window, _: *Cx) Element {
            const content = div().flex_col().w_full()
                .child(elements.text("Top"))
                .child(div().w_full().h(.{ .fixed = 360 }))
                .child(elements.text("Bottom"));
            return div().flex_col().size_full().child(ScrollArea.new(.{
                .width = .{ .fixed = 120 },
                .height = .{ .fixed = 80 },
                .content_size = .{ .width = 100, .height = 400 },
                .vertical_tag = "area_bar",
            }).tag("area").child(content));
        }
    };
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 320, .height = 200 }, 1));
    defer t.deinit();
    var view: View = .{};
    const root: elements.Root(View) = .{ .view = &view };
    _ = try t.settle(ctx, root);
    const area = try box_of(ctx, "area");
    try expect_equal(120, area.width);
    try expect_equal(80, area.height);
    try expect(ctx.find_tag("area_bar") != null);
    const top = try text_box(&t, "\"Top\"");
    try expect_equal(area.y, top.y);

    // A wheel up at the start keeps the content in place.
    try t.push(.{ .wheel = .{ .position = area.center(), .delta = .{ .x = 0, .y = -10 } } });
    _ = try t.settle(ctx, root);
    try expect_equal(top.y, (try text_box(&t, "\"Top\"")).y);

    // A wheel far down ends the content at the bottom edge; a second one does not move it.
    try t.push(.{ .wheel = .{ .position = area.center(), .delta = .{ .x = 0, .y = 100_000 } } });
    _ = try t.settle(ctx, root);
    const bottom = try text_box(&t, "\"Bottom\"");
    try expect(bottom.y + bottom.height <= area.y + area.height);
    try expect(bottom.y >= area.y);
    try t.push(.{ .wheel = .{ .position = area.center(), .delta = .{ .x = 0, .y = 100_000 } } });
    _ = try t.settle(ctx, root);
    try expect_equal(bottom.y, (try text_box(&t, "\"Bottom\"")).y);

    // Dragging the vertical scrollbar back to the top returns "Top" to the viewport edge.
    const bar = try box_of(ctx, "area_bar");
    const bar_x = bar.x + bar.width * 0.5;
    const bar_bottom: metrics.Point = .{ .x = bar_x, .y = bar.y + bar.height - 2 };
    const above_top: metrics.Point = .{ .x = bar_x, .y = bar.y - 20 };
    try t.push(.{ .mouse = .{ .position = bar_bottom, .action = .press, .button = .left } });
    _ = try t.settle(ctx, root);
    try t.push(.{ .motion = .{ .position = above_top } });
    _ = try t.settle(ctx, root);
    try t.push(.{ .mouse = .{ .position = above_top, .action = .release, .button = .left } });
    _ = try t.settle(ctx, root);
    try expect_equal(top.y, (try text_box(&t, "\"Top\"")).y);
}

const SEGMENT_LABELS = [_][]const u8{ "Off", "Files", "Commands", "Bash" };
const SEGMENT_OFF = [_]bool{ false, true, false, false };

const SegmentedScreen = struct {
    selected: u32 = 0,
    disabled: bool = false,
    changes: u32 = 0,

    pub fn run(screen: *SegmentedScreen, ctx: *Context) Error!void {
        if (try Segmented.new(&screen.selected, &SEGMENT_LABELS)
            .tag("seg")
            .accessible_label("Trigger action")
            .disabled(screen.disabled)
            .disabled_items(&SEGMENT_OFF)
            .show(ctx, @src())) screen.changes += 1;
    }
};

/// The semantic and the accessible name of the element with `tag` in the last frame.
const SemanticName = struct { @import("ymui").command.Semantic, []const u8 };

fn semantic_of(ctx: *Context, tag: []const u8) !SemanticName {
    const id = ctx.find_tag(tag) orelse return error.TagNotFound;
    for (ctx.data.items) |data| {
        if (data.id == id) return .{ data.semantic, ctx.event_text(data.label) };
    }
    return error.TagNotFound;
}

// no reference test: the reference (a0301b53d) is not in this checkout to search; the old
// `component.segmented` moved the choice with Left and Right and clamped at the ends.
test "kit: Segmented arrows move the choice, skip a disabled option and stop at the ends" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, PIXELS);
    defer t.deinit();
    var screen: SegmentedScreen = .{};
    _ = try t.settle(ctx, &screen);
    // Each option has its own name; the frame has the name of the control.
    const frame_semantic, const frame_name = try semantic_of(ctx, "seg");
    try expect_equal(.segmented, frame_semantic);
    try std.testing.expectEqualStrings("Trigger action", frame_name);
    for (SEGMENT_LABELS, 0..) |label, index| {
        var tag_bytes: [16]u8 = undefined;
        const option_tag = try std.mem.print(&tag_bytes, "seg.{d}", .{index});
        const semantic, const name = try semantic_of(ctx, option_tag);
        try expect_equal(.choice, semantic);
        try std.testing.expectEqualStrings(label, name);
    }
    // No focus: the arrows do nothing, and no ring shows.
    try expect(!line_has(&t, "border ", "color=focus"));
    try t.press_key(.right, .{});
    _ = try t.settle(ctx, &screen);
    try expect_equal(@as(u32, 0), screen.selected);
    // Tab gives the frame the focus and its ring.
    try t.press_key(.tab, .{});
    _ = try t.settle(ctx, &screen);
    try expect_equal(ctx.find_tag("seg").?, ctx.focus);
    try expect(line_has(&t, "border ", "color=focus"));
    // Right skips the disabled "Files" and stops at the last option.
    try t.press_key(.right, .{});
    _ = try t.settle(ctx, &screen);
    try expect_equal(@as(u32, 2), screen.selected);
    try t.press_key(.right, .{});
    try t.press_key(.right, .{});
    _ = try t.settle(ctx, &screen);
    try expect_equal(@as(u32, 3), screen.selected);
    // Left skips "Files" again and stops at the first option.
    try t.press_key(.left, .{});
    try t.press_key(.left, .{});
    try t.press_key(.left, .{});
    _ = try t.settle(ctx, &screen);
    try expect_equal(@as(u32, 0), screen.selected);
    try expect_equal(@as(u32, 3), screen.changes);
    // A click on the disabled option does not choose it; a click on an enabled one does.
    try t.click_tag(ctx, "seg.1");
    _ = try t.settle(ctx, &screen);
    try expect_equal(@as(u32, 0), screen.selected);
    try t.click_tag(ctx, "seg.3");
    _ = try t.settle(ctx, &screen);
    try expect_equal(@as(u32, 3), screen.selected);
    try expect(line_has(&t, "color=faint", "\"Files\""));
    // A disabled control takes no focus, no keys and no clicks.
    screen.disabled = true;
    _ = try t.settle(ctx, &screen);
    try expect(ctx.focus != ctx.find_tag("seg").?);
    try t.press_key(.left, .{});
    try t.click_tag(ctx, "seg.0");
    _ = try t.settle(ctx, &screen);
    try expect_equal(@as(u32, 3), screen.selected);
}

const SegmentedView = struct {
    selected: u32 = 0,
    picked: ?u32 = null,
    pub const Cx = elements.Cx(@This());

    pub fn render(view: *@This(), _: *Window, cx: *Cx) Element {
        return div().flex_col().child(Segmented.new(&view.selected, &SEGMENT_LABELS)
            .disabled_items(&SEGMENT_OFF).element()
            .tag("seg").accessible_label("Mode").on_change(cx.listener(on_change)));
    }

    fn on_change(view: *@This(), cx: *Cx) void {
        switch (cx.event()) {
            .picked => |index| view.picked = index,
            else => {},
        }
    }
};

// no reference test: the element form is new; it has no reference.
test "kit: Segmented element picks an option and calls on_change with its index" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, PIXELS);
    defer t.deinit();
    var view: SegmentedView = .{};
    const root: elements.Root(SegmentedView) = .{ .view = &view };
    _ = try t.settle(ctx, root);
    _, const name = try semantic_of(ctx, "seg");
    try std.testing.expectEqualStrings("Mode", name);
    try t.click_tag(ctx, "seg.1");
    _ = try t.settle(ctx, root);
    try expect_equal(@as(u32, 0), view.selected);
    try expect_equal(@as(?u32, null), view.picked);
    try t.click_tag(ctx, "seg.2");
    _ = try t.settle(ctx, root);
    try expect_equal(@as(u32, 2), view.selected);
    try expect_equal(@as(?u32, 2), view.picked);
}

const PopoverKitView = struct {
    open: bool = false,
    closes: u32 = 0,
    inside_clicks: u32 = 0,
    after_clicks: u32 = 0,
    align_x: element.Align = .start,
    align_y: element.Align = .start,
    pad_right: bool = false,
    side: Popover.Side = .below,
    align_to: Popover.Align = .start,

    pub const Cx = elements.Cx(PopoverKitView);

    pub fn render(view: *PopoverKitView, _: *Window, cx: *Cx) Element {
        const trigger = components.Button.new("pop_trigger")
            .tag("pop_trigger")
            .label("Open")
            .on_click(cx.listener(toggle));
        const pop = Popover.new()
            .tag("pop_card")
            .side(view.side)
            .align_to(view.align_to)
            .width(140)
            .height(80)
            .element("kit_pop", &view.open, trigger)
            .on_close(cx.listener(on_close))
            .child(components.Button.new("pop_first")
                .tag("pop_first")
                .label("First")
                .on_click(cx.listener(on_inside)))
            .child(components.Button.new("pop_second")
            .tag("pop_second")
            .label("Second")
            .on_click(cx.listener(on_inside)));
        var row = div().flex_row().w_full().justify_start();
        if (view.align_x == .end) row = row.justify_end();
        if (view.pad_right) row = row.pr(.xxl);
        row = row.child(pop);
        var root = div().flex_col().size_full();
        if (view.align_y == .end) root = root.justify_end();
        root = root.child(row);
        if (view.align_y == .start) root = root.child(div().flex_1());
        return root
            .child(components.Button.new("pop_after")
            .tag("pop_after")
            .label("After")
            .on_click(cx.listener(on_after)));
    }

    fn toggle(view: *PopoverKitView, cx: *Cx) void {
        view.open = !view.open;
        cx.notify();
    }

    fn on_close(view: *PopoverKitView, cx: *Cx) void {
        view.closes += 1;
        cx.notify();
    }

    fn on_inside(view: *PopoverKitView, cx: *Cx) void {
        view.inside_clicks += 1;
        cx.notify();
    }

    fn on_after(view: *PopoverKitView, cx: *Cx) void {
        view.after_clicks += 1;
        cx.notify();
    }
};

test "kit: popover outside press closes and drops the press" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 360, .height = 240 }, 1));
    defer t.deinit();
    var view: PopoverKitView = .{};
    const root: elements.Root(PopoverKitView) = .{ .view = &view };
    _ = try t.settle(ctx, root);

    try t.click_tag(ctx, "pop_trigger");
    _ = try t.settle(ctx, root);
    try expect(view.open);
    try expect(ctx.find_tag("pop_card") != null);

    // Click inside keeps it open and delivers the click to its child.
    try t.click_tag(ctx, "pop_first");
    _ = try t.settle(ctx, root);
    try expect(view.open);
    try expect_equal(@as(u32, 1), view.inside_clicks);

    // Press outside closes the popover and drops the press from siblings after it.
    const after = try box_of(ctx, "pop_after");
    try t.click(after.center());
    _ = try t.settle(ctx, root);
    try expect(!view.open);
    try expect_equal(@as(u32, 1), view.closes);
    try expect_equal(@as(u32, 0), view.after_clicks);
    try expect_equal(ctx.find_tag("pop_trigger").?, ctx.focus);
}

test "kit: popover Escape closes and returns focus to trigger" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 360, .height = 240 }, 1));
    defer t.deinit();
    var view: PopoverKitView = .{};
    const root: elements.Root(PopoverKitView) = .{ .view = &view };
    _ = try t.settle(ctx, root);

    try t.click_tag(ctx, "pop_trigger");
    _ = try t.settle(ctx, root);
    try expect(view.open);
    try expect_equal(ctx.find_tag("pop_first").?, ctx.focus);

    try t.press_key(.escape, .{});
    _ = try t.settle(ctx, root);
    try expect(!view.open);
    try expect_equal(@as(u32, 1), view.closes);
    try expect_equal(ctx.find_tag("pop_trigger").?, ctx.focus);
}

test "kit: popover moves focus in, traps Tab, and returns focus on close" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 360, .height = 240 }, 1));
    defer t.deinit();
    var view: PopoverKitView = .{};
    const root: elements.Root(PopoverKitView) = .{ .view = &view };
    _ = try t.settle(ctx, root);

    try t.click_tag(ctx, "pop_trigger");
    _ = try t.settle(ctx, root);
    const first = ctx.find_tag("pop_first").?;
    const second = ctx.find_tag("pop_second").?;
    try expect_equal(first, ctx.focus);

    // Tab wraps within the popover without reaching outside controls.
    try t.press_key(.tab, .{});
    _ = try t.settle(ctx, root);
    try expect_equal(second, ctx.focus);
    try t.press_key(.tab, .{});
    _ = try t.settle(ctx, root);
    try expect_equal(first, ctx.focus);
    try t.press_key(.tab, .{ .shift = true });
    _ = try t.settle(ctx, root);
    try expect_equal(second, ctx.focus);

    // Programmatic close restores focus to the trigger.
    view.open = false;
    _ = try t.settle(ctx, root);
    try expect_equal(ctx.find_tag("pop_trigger").?, ctx.focus);
}

test "kit: popover near bottom and right edges flips above and start to end" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 320, .height = 200 }, 1));
    defer t.deinit();
    var view: PopoverKitView = .{
        .open = true,
        .align_x = .end,
        .align_y = .end,
        .pad_right = true,
    };
    const root: elements.Root(PopoverKitView) = .{ .view = &view };
    _ = try t.settle(ctx, root);

    const trigger = try box_of(ctx, "pop_trigger");
    const card = try box_of(ctx, "pop_card");
    try expect_equal(trigger.y, card.y + card.height);
    try expect_equal(trigger.x + trigger.width, card.x + card.width);
    try expect(card.x >= 0 and card.y >= 0);
}

// no reference test: git ls-tree -r --name-only a0301b53d src/ymui | grep -i dialog finds none.
test "kit dialog: trap keeps Tab inside, Escape uses dismiss_outside and returns focus" {
    const Button = components.Button;
    const Dialog = components.Dialog;
    const DialogProbe = struct {
        open: bool = false,
        closed: ?@import("../overlays/dialog.zig").CloseCause = null,
        dismissed_cause: ?elements.DismissCause = null,

        pub fn run(self: *@This(), ctx: *Context) Error!void {
            _ = try element.box_begin(ctx, @src(), .{ .direction = .column });
            defer element.box_end(ctx);
            if (try Button.wide(ctx, @src(), "Open", .{ .tag = "dlg_opener" })) self.open = true;
            _ = try Button.wide(ctx, @src(), "Behind", .{ .tag = "dlg_behind" });
            const modal = Dialog.new().tag("kit_dlg").title("Confirm");
            const opened = try modal.begin(ctx, @src(), &self.open);
            if (opened.closed) |cause| self.closed = cause;
            const card = opened.card orelse return;
            _ = try Button.wide(ctx, @src(), "First", .{ .tag = "dlg_a" });
            _ = try Button.wide(ctx, @src(), "Second", .{ .tag = "dlg_b" });
            modal.end(ctx);
            if (elements.dismiss_cause(ctx, card)) |cause| self.dismissed_cause = cause;
        }
    };
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 480, .height = 240 }, 1));
    defer t.deinit();
    var screen: DialogProbe = .{};
    _ = try t.settle(ctx, &screen);

    try t.click_tag(ctx, "dlg_opener");
    _ = try t.settle(ctx, &screen);
    try expect(screen.open);

    const a = ctx.find_tag("dlg_a") orelse return error.TagNotFound;
    const b = ctx.find_tag("dlg_b") orelse return error.TagNotFound;
    const opener = ctx.find_tag("dlg_opener") orelse return error.TagNotFound;
    const behind = ctx.find_tag("dlg_behind") orelse return error.TagNotFound;

    // Tab cycles inside the open dialog and never reaches the page behind.
    try t.press_key(.tab, .{});
    _ = try t.settle(ctx, &screen);
    try expect_equal(a, ctx.focus);
    try t.press_key(.tab, .{});
    _ = try t.settle(ctx, &screen);
    try expect_equal(b, ctx.focus);
    try t.press_key(.tab, .{});
    _ = try t.settle(ctx, &screen);
    try expect_equal(a, ctx.focus);
    try t.press_key(.tab, .{ .shift = true });
    _ = try t.settle(ctx, &screen);
    try expect_equal(b, ctx.focus);

    // Escape closes through Element.dismiss_outside and returns focus to the opener.
    try t.press_key(.escape, .{});
    _ = try t.settle(ctx, &screen);
    try expect(!screen.open);
    try expect_equal(@as(?elements.DismissCause, .escape), screen.dismissed_cause);
    try expect_equal(opener, ctx.focus);

    // After closing, Tab reaches the page again.
    try t.press_key(.tab, .{});
    _ = try t.settle(ctx, &screen);
    try expect_equal(behind, ctx.focus);
}

// no reference test: src/ymui/tooltip_test.odin tests passive tooltips only (no hoverable tip).
test "kit tooltip: pointer moving from trigger into tooltip keeps it open, delay in and out" {
    const Tooltip = components.Tooltip;
    const frame_run = @import("ymui").renderer.run_frame;
    const TooltipProbe = struct {
        pub fn run(_: @This(), ctx: *Context) Error!void {
            _ = try element.box_begin(ctx, @src(), .{
                .width = .grow,
                .height = .grow,
                .align_x = .center,
                .align_y = .center,
            });
            defer element.box_end(ctx);
            const id = try element.box_begin(ctx, @src(), .{
                .tag = "tip_trigger",
                .width = .{ .fixed = 60 },
                .height = .{ .fixed = 20 },
            });
            defer element.box_end(ctx);
            try Tooltip.new(id).text("Hoverable hint").side(.below).show(ctx);
        }
    };
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 400, .height = 200 }, 1));
    defer t.deinit();
    t.frame_ms = 0;
    const screen: TooltipProbe = .{};
    _ = try frame_run(ctx, &t, screen);

    // Delay in: hidden at 499 ms, shown at 500 ms.
    try t.move_to(ctx, "tip_trigger");
    const wait_frame = try frame_run(ctx, &t, screen);
    try expect_equal(@as(?u64, 500), wait_frame.wake_at_ms);
    t.clock_ms = 499;
    try expect_equal(@as(usize, 0), (try frame_run(ctx, &t, screen)).commands.len);
    t.clock_ms = 500;
    const open_frame = try frame_run(ctx, &t, screen);
    var tip_box: ?metrics.Rect = null;
    for (open_frame.commands) |cmd| {
        if (cmd.kind == .rectangle) tip_box = cmd.box;
    }
    const rect = tip_box orelse return error.MissingTooltip;
    const trigger = try box_of(ctx, "tip_trigger");

    // Crossing the gap between trigger and tooltip keeps it open during delay-out.
    const gap_point: metrics.Point = .{
        .x = trigger.center().x,
        .y = (trigger.y + trigger.height + rect.y) / 2,
    };
    t.clock_ms = 520;
    try t.push(.{ .motion = .{ .position = gap_point } });
    const in_gap = try frame_run(ctx, &t, screen);
    try expect(in_gap.commands.len > 0);

    // Entering the tooltip box cancels delay-out and keeps it open indefinitely.
    t.clock_ms = 560;
    try t.push(.{ .motion = .{ .position = rect.center() } });
    const in_tip = try frame_run(ctx, &t, screen);
    try expect(in_tip.commands.len > 0);
    t.clock_ms = 2000;
    const still_open = try frame_run(ctx, &t, screen);
    try expect(still_open.commands.len > 0);
    try expect_equal(@as(?u64, null), still_open.wake_at_ms);

    // Leaving the tooltip starts delay-out, then closes after the delay.
    t.clock_ms = 2010;
    try t.push(.{ .motion = .{ .position = .{ .x = 2, .y = 2 } } });
    const leaving = try frame_run(ctx, &t, screen);
    try expect(leaving.commands.len > 0);
    const close_at = leaving.wake_at_ms orelse return error.MissingCloseDelay;
    try expect(close_at > 2010);
    t.clock_ms = close_at - 1;
    try expect((try frame_run(ctx, &t, screen)).commands.len > 0);
    t.clock_ms = close_at;
    try expect_equal(@as(usize, 0), (try frame_run(ctx, &t, screen)).commands.len);
}

// no reference test: git ls-tree -r --name-only a0301b53d src/ymui | grep -i toast_host finds none.
test "kit toast_host: stacks notices with 24 px edge inset, pauses on hover and expires" {
    const ToastHost = components.ToastHost;
    const Toasts = components.Toasts;
    const frame_run = @import("ymui").renderer.run_frame;
    const ToastHostProbe = struct {
        toasts: Toasts = .{},
        closed_count: u8 = 0,

        pub fn run(self: *@This(), ctx: *Context) Error!void {
            const host = ToastHost.new().placement(.bottom_right);
            const res = try host.show(ctx, @src(), &self.toasts);
            self.closed_count = @intCast(res.closed().len);
        }
    };
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 500, .height = 240 }, 1));
    defer t.deinit();
    t.frame_ms = 0;
    var screen: ToastHostProbe = .{};
    _ = try screen.toasts.push(.{ .text = "Older", .ms = 100 });
    _ = try screen.toasts.push(.{ .text = "Newer", .ms = 200 });

    t.clock_ms = 1000;
    const f1 = try frame_run(ctx, &t, &screen);
    try expect_equal(@as(?u64, 1100), f1.wake_at_ms);
    const newest = try box_of(ctx, "toast");
    // A7: 24 logical px from the window edges.
    try expect_equal(@as(f32, 500 - 24 - newest.width), newest.x);
    try expect_equal(@as(f32, 240 - 24 - newest.height), newest.y);

    // Hovering the newest toast pauses its timer while the older one expires.
    try t.move_to(ctx, "toast");
    t.clock_ms = 1050;
    _ = try frame_run(ctx, &t, &screen);
    t.clock_ms = 1100;
    _ = try frame_run(ctx, &t, &screen);
    try expect_equal(@as(u8, 1), screen.closed_count);
    try expect_equal(@as(u8, 1), screen.toasts.len());

    // Moving away resumes the remaining 150 ms.
    try t.push(.{ .motion = .{ .position = .{ .x = 4, .y = 4 } } });
    t.clock_ms = 2000;
    const resumed = try frame_run(ctx, &t, &screen);
    try expect_equal(@as(?u64, 2150), resumed.wake_at_ms);
    t.clock_ms = 2150;
    _ = try frame_run(ctx, &t, &screen);
    try expect_equal(@as(u8, 0), screen.toasts.len());
}
test "kit markdown: sibling Markdown elements lower with distinct ids" {
    const Dual = struct {
        pub fn run(self: *const @This(), ctx: *Context) Error!void {
            try elements.mount(ctx, @This(), @constCast(self), render);
        }

        fn render(_: *@This(), _: *Window, _: *elements.Cx(@This())) Element {
            return div().flex_col().w_full().gap(.sm)
                .child(Markdown.new("First **block**").tag("md_first"))
                .child(Markdown.with_options(
                "Second `block`",
                .{ .mode = .document, .tag = "md_second" },
            ));
        }
    };
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 520, .height = 400 }, 1));
    defer t.deinit();
    const view: Dual = .{};
    _ = try t.settle(ctx, &view);
    const first = ctx.find_tag("md_first") orelse return error.TestUnexpectedResult;
    const second = ctx.find_tag("md_second") orelse return error.TestUnexpectedResult;
    try expect(first != second);
}

const TextFieldView = struct {
    storage: [128]u8 = undefined,
    buffer: TextField.TextBuffer = undefined,
    undo: TextField.Undo = .{},
    max_len: ?u32 = null,
    placeholder: []const u8 = "Type here",
    invalid: bool = false,
    disabled: bool = false,
    last: TextField.Result = .{},

    fn setup(view: *TextFieldView, initial: []const u8) void {
        view.buffer = .init(&view.storage);
        view.buffer.set(initial) catch unreachable;
    }

    pub fn run(view: *TextFieldView, ctx: *Context) Error!void {
        view.last = try TextField.new(.none)
            .value(&view.buffer)
            .tag("tf")
            .placeholder(view.placeholder)
            .undo(&view.undo)
            .max_length(view.max_len)
            .invalid(view.invalid)
            .disabled(view.disabled)
            .show(ctx, @src());
    }
};

test "kit: TextField double-click selects a word" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, PIXELS);
    defer t.deinit();
    var view: TextFieldView = .{};
    view.setup("red green blue");
    defer view.undo.deinit(gpa);
    _ = try t.settle(ctx, &view);

    const box = try box_of(ctx, "tf");
    // In Testing pixels, each glyph is 8 px wide; inset_x is 6 px. "red " is 4*8 = 32 px.
    // Byte 6 ('e' in "green") sits around x = box.x + 6 + 6*8 = box.x + 54.
    const pos: metrics.Point = .{ .x = box.x + 54, .y = box.y + box.height / 2 };
    try t.push(.{ .mouse = .{ .button = .left, .action = .press, .position = pos, .clicks = 2 } });
    try t.push(.{ .mouse = .{
        .button = .left,
        .action = .release,
        .position = pos,
        .clicks = 2,
    } });
    _ = try t.settle(ctx, &view);

    try expect_equal(@as(u32, 4), view.last.anchor);
    try expect_equal(@as(u32, 9), view.last.caret);
    try t.write_text("GOLD");
    _ = try t.settle(ctx, &view);
    try std.testing.expectEqualStrings("red GOLD blue", view.buffer.text());
}

test "kit: TextField IME preedit shows and commit inserts" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, PIXELS);
    defer t.deinit();
    var view: TextFieldView = .{};
    view.setup("hi ");
    defer view.undo.deinit(gpa);
    _ = try t.settle(ctx, &view);

    try t.click_tag(ctx, "tf");
    try t.press_key(.end, .{});
    _ = try t.settle(ctx, &view);

    const preedit = try t.script.events.append_text(gpa, "nihon");
    try t.push(.{ .compose = .{ .text = preedit, .cursor = 5 } });
    _ = try t.settle(ctx, &view);
    // Preedit renders underlined without mutating the committed buffer.
    try std.testing.expectEqualStrings("hi ", view.buffer.text());
    try expect(line_has(&t, "\"nihon\"", "underline"));

    // End preedit and commit final text.
    try t.push(.{ .compose = .{ .text = .empty, .cursor = 0 } });
    try t.write_text("日本");
    _ = try t.settle(ctx, &view);
    try std.testing.expectEqualStrings("hi 日本", view.buffer.text());
}

test "kit: TextField max length stops input" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, PIXELS);
    defer t.deinit();
    var view: TextFieldView = .{};
    view.setup("abc");
    view.max_len = 5;
    defer view.undo.deinit(gpa);
    _ = try t.settle(ctx, &view);

    try t.click_tag(ctx, "tf");
    try t.press_key(.end, .{});
    try t.write_text("defgh");
    _ = try t.settle(ctx, &view);
    try std.testing.expectEqualStrings("abcde", view.buffer.text());

    // Paste also stops at max_length.
    try t.paste("XYZ");
    _ = try t.settle(ctx, &view);
    try std.testing.expectEqualStrings("abcde", view.buffer.text());
}

test "kit: TextField mouse drag selection, clipboard copy/cut/paste, and redo" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, PIXELS);
    defer t.deinit();
    var view: TextFieldView = .{};
    view.setup("abcdef");
    try view.undo.reserve(gpa);
    defer view.undo.deinit(gpa);
    _ = try t.settle(ctx, &view);

    const box = try box_of(ctx, "tf");
    // Drag across bytes 1..4 ("bcd"): inset_x is 6 px, 8 px per glyph.
    const y = box.y + box.height / 2;
    try t.push(.{ .mouse = .{
        .button = .left,
        .action = .press,
        .position = .{ .x = box.x + 6 + 8, .y = y },
    } });
    try t.push(.{ .motion = .{
        .position = .{ .x = box.x + 6 + 32, .y = y },
        .button = .left,
    } });
    try t.push(.{ .mouse = .{
        .button = .left,
        .action = .release,
        .position = .{ .x = box.x + 6 + 32, .y = y },
    } });
    _ = try t.settle(ctx, &view);
    try expect_equal(@as(u32, 1), view.last.anchor);
    try expect_equal(@as(u32, 4), view.last.caret);

    // Copy and cut to clipboard, then undo and redo.
    try t.push(.{ .key = .{ .code = .codepoint, .codepoint = 'c', .mods = .{ .ctrl = true } } });
    _ = try t.settle(ctx, &view);
    try std.testing.expectEqualStrings("bcd", t.clipboard_text());

    try t.push(.{ .key = .{ .code = .codepoint, .codepoint = 'x', .mods = .{ .ctrl = true } } });
    _ = try t.settle(ctx, &view);
    try std.testing.expectEqualStrings("aef", view.buffer.text());

    try t.push(.{ .key = .{ .code = .codepoint, .codepoint = 'z', .mods = .{ .ctrl = true } } });
    _ = try t.settle(ctx, &view);
    try std.testing.expectEqualStrings("abcdef", view.buffer.text());

    try t.push(.{ .key = .{
        .code = .codepoint,
        .codepoint = 'z',
        .mods = .{ .ctrl = true, .shift = true },
    } });
    _ = try t.settle(ctx, &view);
    try std.testing.expectEqualStrings("aef", view.buffer.text());
}

test "kit: TextField placeholder, disabled, invalid border, and Tab-only focus ring" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, PIXELS);
    defer t.deinit();
    var view: TextFieldView = .{};
    view.setup("");
    defer view.undo.deinit(gpa);
    _ = try t.settle(ctx, &view);
    try expect(line_has(&t, "\"Type here\"", "color=faint_text"));
    try expect(!line_has(&t, "border ", "color=focus"));

    // Mouse click focuses the field for typing without drawing the Tab-only focus ring.
    try t.click_tag(ctx, "tf");
    _ = try t.settle(ctx, &view);
    try expect(view.last.focused);
    try expect(!line_has(&t, "border ", "color=focus"));
    try expect(line_has(&t, "caret ", "shape=bar"));

    // Tab focus shows the 2 px focus ring.
    ctx.focus = .none;
    try t.press_key(.tab, .{});
    _ = try t.settle(ctx, &view);
    try expect(view.last.focused);
    try expect(line_has(&t, "border ", "color=focus kind=focus"));

    // Invalid border takes precedence with danger color.
    view.invalid = true;
    _ = try t.settle(ctx, &view);
    try expect(line_has(&t, "border ", "color=danger"));

    // Disabled blocks input and clears caret.
    view.invalid = false;
    view.disabled = true;
    _ = try t.settle(ctx, &view);
    try t.write_text("nope");
    _ = try t.settle(ctx, &view);
    try std.testing.expectEqualStrings("", view.buffer.text());
    try expect(!line_has(&t, "caret ", "shape=bar"));
}

test "kit: TextField two stacked fields show one caret and Tab ring does not move text" {
    const TwoFields = struct {
        a_bytes: [32]u8 = undefined,
        b_bytes: [32]u8 = undefined,
        a: TextField.TextBuffer = undefined,
        b: TextField.TextBuffer = undefined,

        pub fn run(s: *@This(), ctx: *Context) Error!void {
            var tree = elements.open(ctx);
            defer tree.close();
            var col = try tree.begin(ctx, div().flex_col().w(.grow).gap(.sm).p(.sm));
            defer col.end(ctx);
            _ = try TextField.new(.{ .number = 1 }).value(&s.a).tag("first").show(ctx, @src());
            _ = try TextField.new(.{ .number = 2 }).value(&s.b).tag("second").show(ctx, @src());
        }
    };

    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, PIXELS);
    defer t.deinit();
    var screen: TwoFields = .{};
    screen.a = .init(&screen.a_bytes);
    screen.b = .init(&screen.b_bytes);
    try screen.a.set("one");
    try screen.b.set("two");
    _ = try t.settle(ctx, &screen);

    const a_rest = try text_box(&t, "\"one\"");
    const b_rest = try text_box(&t, "\"two\"");

    // Tab to first field: one caret, text stays at exact same origin.
    try t.press_key(.tab, .{});
    _ = try t.settle(ctx, &screen);
    try expect_equal(ctx.find_tag("first").?, ctx.focus);
    try expect_equal(a_rest, try text_box(&t, "\"one\""));
    try expect_equal(b_rest, try text_box(&t, "\"two\""));
    try expect_equal(@as(usize, 1), std.mem.count(u8, t.recorded(), "\ncaret "));

    // Tab to second field: caret moves to second, still one caret, text unmoved.
    try t.press_key(.tab, .{});
    _ = try t.settle(ctx, &screen);
    try expect_equal(ctx.find_tag("second").?, ctx.focus);
    try expect_equal(a_rest, try text_box(&t, "\"one\""));
    try expect_equal(b_rest, try text_box(&t, "\"two\""));
    try expect_equal(@as(usize, 1), std.mem.count(u8, t.recorded(), "\ncaret "));
}

test "kit: Editor multiline caret, selection, scroll, undo, max length, and Tab ring" {
    const EditorView = struct {
        storage: [256]u8 = undefined,
        buffer: Editor.TextBuffer = undefined,
        undo: Editor.Undo = .{},
        max_len: ?u32 = null,
        last: Editor.Result = .{},

        pub fn run(v: *@This(), ctx: *Context) Error!void {
            v.last = try Editor.new(.none)
                .value(&v.buffer)
                .tag("ed")
                .lines(2)
                .undo(&v.undo)
                .max_length(v.max_len)
                .show(ctx, @src());
        }
    };

    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, PIXELS);
    defer t.deinit();
    var view: EditorView = .{};
    view.buffer = .init(&view.storage);
    try view.buffer.set("line1\nline2\nline3");
    try view.undo.reserve(gpa);
    defer view.undo.deinit(gpa);
    _ = try t.settle(ctx, &view);

    // Click focuses without ring; Tab adds ring.
    try t.click_tag(ctx, "ed");
    _ = try t.settle(ctx, &view);
    try expect(view.last.focused);
    try expect(!line_has(&t, "border ", "color=focus"));

    // Caret at end scrolls viewport so "line3" is visible and "line1" scrolled off.
    try expect(line_has(&t, "\"line3\"", "color=text"));
    try expect(!line_has(&t, "\"line1\"", "color=text"));

    // Move up twice brings "line1" back into view, then Enter inserts a newline.
    try t.press_key(.up, .{});
    try t.press_key(.up, .{});
    _ = try t.settle(ctx, &view);
    try expect(line_has(&t, "\"line1\"", "color=text"));

    try t.press_key(.end, .{});
    try t.press_key(.enter, .{});
    try t.write_text("mid");
    _ = try t.settle(ctx, &view);
    try std.testing.expectEqualStrings("line1\nmid\nline2\nline3", view.buffer.text());

    // Undo restores before typed insertion, max_length stops further input.
    try t.push(.{ .key = .{ .code = .codepoint, .codepoint = 'z', .mods = .{ .ctrl = true } } });
    _ = try t.settle(ctx, &view);
    try std.testing.expectEqualStrings("line1\nline2\nline3", view.buffer.text());

    view.max_len = 18;
    try t.write_text("XY");
    _ = try t.settle(ctx, &view);
    try std.testing.expectEqualStrings("line1X\nline2\nline3", view.buffer.text());

    // Tab focus ring.
    ctx.focus = .none;
    try t.press_key(.tab, .{});
    _ = try t.settle(ctx, &view);
    try expect(line_has(&t, "border ", "color=focus kind=focus"));
}

test "kit: Editor element() tree fires on_change and on_submit with zero leaks" {
    const View = struct {
        storage: [64]u8 = undefined,
        buf: Editor.TextBuffer = undefined,
        changes: u32 = 0,
        submits: u32 = 0,
        pub const Cx = elements.Cx(@This());

        pub fn render(v: *@This(), _: *Window, cx: *Cx) Element {
            return div().flex_col().w_full().p(.xs).child(
                Editor.new(.none).value(&v.buf).lines(2).enter(.submit)
                    .placeholder("Write here").element().id("notes")
                    .tag("ed_el")
                    .on_change(cx.listener(@This().on_change))
                    .on_submit(cx.listener(@This().on_submit)),
            );
        }

        fn on_change(v: *@This(), cx: *Cx) void {
            if (cx.event() == .changed) v.changes += 1;
            cx.notify();
        }

        fn on_submit(v: *@This(), cx: *Cx) void {
            if (cx.event() == .submitted) v.submits += 1;
            cx.notify();
        }
    };

    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, PIXELS);
    defer t.deinit();
    var view: View = .{};
    view.buf = .init(&view.storage);
    const root: elements.Root(View) = .{ .view = &view };
    _ = try t.settle(ctx, root);
    try expect(line_has(&t, "\"Write here\"", "color=faint_text"));

    try t.click_tag(ctx, "ed_el");
    try t.write_text("hi");
    try t.press_key(.enter, .{});
    _ = try t.settle(ctx, root);
    try std.testing.expectEqualStrings("hi", view.buf.text());
    try expect(view.changes >= 1);
    try expect_equal(@as(u32, 1), view.submits);
}

test "kit: Editor multiline scrolls with mouse wheel and draws vertical scrollbar" {
    const View = struct {
        pub const Cx = elements.Cx(@This());
        storage: [512]u8 = undefined,
        buf: Editor.TextBuffer = undefined,

        pub fn render(v: *@This(), _: *Window, _: *Cx) Element {
            return div().w(.{ .fixed = 240 }).h(.{ .fixed = 120 }).child(
                Editor.new(.none)
                    .value(&v.buf)
                    .lines(3)
                    .tag("wheel_ed")
                    .element(),
            );
        }
    };

    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, PIXELS);
    defer t.deinit();
    var view: View = .{};
    view.buf = .init(&view.storage);
    try view.buf.set("line 1\nline 2\nline 3\nline 4\nline 5\nline 6\nline 7\nline 8");
    const root: elements.Root(View) = .{ .view = &view };
    _ = try t.settle(ctx, root);

    // Caret starts at end (line 8), so line 1 is scrolled out and vertical scrollbar is drawn.
    try expect(ctx.find_tag("editor_vbar") != null);
    try expect(std.mem.find(u8, t.recorded(), "\"line 1\"") == null);
    try expect(std.mem.find(u8, t.recorded(), "\"line 8\"") != null);

    // Wheel up over the editor scrolls to reveal line 1 without moving caret back down.
    const ed_box = try box_of(ctx, "wheel_ed");
    try t.push(.{ .wheel = .{ .position = ed_box.center(), .delta = .{ .x = 0, .y = -10 } } });
    _ = try t.settle(ctx, root);
    try expect(std.mem.find(u8, t.recorded(), "\"line 1\"") != null);
}

test "kit: Editor multiline chains wheel events at scroll boundaries and drags vertical scrollbar" {
    const ChainScreen = struct {
        storage: [512]u8 = undefined,
        buf: Editor.TextBuffer = undefined,
        outer_wheel_hits: u32 = 0,

        pub fn run(s: *@This(), ctx: *Context) Error!void {
            _ = try element.box_begin(ctx, @src(), .{
                .direction = .column,
                .width = .{ .fixed = 240 },
                .height = .{ .fixed = 120 },
            });
            defer element.box_end(ctx);
            _ = try TextField.draw_textarea(ctx, @src(), &s.buf, .{
                .tag = "chain_ed",
                .lines = 3,
                .width = .{ .fixed = 220 },
            }, null, null);
            for (ctx.frame_events()) |event| {
                if (!event.handled and event.data == .wheel) s.outer_wheel_hits += 1;
            }
        }
    };

    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, PIXELS);
    defer t.deinit();
    var screen: ChainScreen = .{};
    screen.buf = .init(&screen.storage);
    try screen.buf.set("line 1\nline 2\nline 3\nline 4\nline 5\nline 6\nline 7\nline 8");
    _ = try t.settle(ctx, &screen);

    const ed_box = try box_of(ctx, "chain_ed");
    const vbar_box = try box_of(ctx, "editor_vbar");

    // Already at bottom (caret at line 8): wheel down must NOT be consumed.
    try t.push(.{ .wheel = .{ .position = ed_box.center(), .delta = .{ .x = 0, .y = 5 } } });
    _ = try t.settle(ctx, &screen);
    try expect_equal(@as(u32, 1), screen.outer_wheel_hits);

    // Drag vertical scrollbar thumb upward to reveal line 1.
    const drag_start: metrics.Point = vbar_box.center();
    const drag_end: metrics.Point = .{ .x = vbar_box.center().x, .y = ed_box.y + 4 };
    try t.push(.{ .mouse = .{ .button = .left, .action = .press, .position = drag_start } });
    try t.push(.{ .motion = .{ .button = .left, .position = drag_end } });
    try t.push(.{ .mouse = .{ .button = .left, .action = .release, .position = drag_end } });
    _ = try t.settle(ctx, &screen);
    try expect(std.mem.find(u8, t.recorded(), "\"line 1\"") != null);

    // Already at top (line 1): wheel up must NOT be consumed.
    const before_top_hits = screen.outer_wheel_hits;
    try t.push(.{ .wheel = .{ .position = ed_box.center(), .delta = .{ .x = 0, .y = -5 } } });
    _ = try t.settle(ctx, &screen);
    try expect_equal(before_top_hits + 1, screen.outer_wheel_hits);
}

test "kit: Markdown Document code fence code_hbar drag scrolls horizontally without selection" {
    const FenceScreen = struct {
        doc: Markdown.Document = .{},
        pub fn run(s: *@This(), ctx: *Context) Error!void {
            _ = try element.box_begin(ctx, @src(), .{
                .direction = .column,
                .width = .{ .fixed = 260 },
                .height = .{ .fixed = 200 },
            });
            defer element.box_end(ctx);
            s.doc.draw(gpa, ctx, 260, 200, .{ .wrap_lines = false }) catch |err| switch (err) {
                error.OutOfMemory => unreachable,
                else => |e| return e,
            };
        }
    };

    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, PIXELS);
    defer t.deinit();
    var screen: FenceScreen = .{};
    defer screen.doc.deinit(gpa);
    try screen.doc.set_source(
        gpa,
        "```zig\nconst very_long_identifier_name_that_exceeds_viewport_width = " ++
            "1234567890;\n```\n",
        &.{},
    );
    _ = try t.settle(ctx, &screen);
    try t.push(.{ .motion = .{ .position = .{ .x = 80, .y = 40 } } });
    _ = try t.settle(ctx, &screen);

    const hbar = try box_of(ctx, "code_hbar");
    const start: metrics.Point = .{ .x = hbar.x + 8, .y = hbar.center().y };
    const dest: metrics.Point = .{ .x = start.x + 40, .y = start.y };
    try t.push(.{ .mouse = .{ .button = .left, .action = .press, .position = start } });
    try t.push(.{ .motion = .{ .button = .left, .position = dest } });
    try t.push(.{ .mouse = .{ .button = .left, .action = .release, .position = dest } });
    _ = try t.settle(ctx, &screen);

    var scrolled = false;
    var it = screen.doc.code_scrolls.valueIterator();
    while (it.next()) |cs| {
        if (cs.offset > 0) scrolled = true;
    }
    try expect(scrolled);
    try expect(screen.doc.selection.anchor == null);
}

test "kit: Markdown Document tables render header code, fill, and hbar scroll" {
    const TableScreen = struct {
        doc: Markdown.Document = .{},
        pub fn run(s: *@This(), ctx: *Context) Error!void {
            _ = try element.box_begin(ctx, @src(), .{
                .direction = .column,
                .width = .{ .fixed = 260 },
                .height = .{ .fixed = 260 },
            });
            defer element.box_end(ctx);
            s.doc.draw(gpa, ctx, 260, 260, .{}) catch |err| switch (err) {
                error.OutOfMemory => unreachable,
                else => |e| return e,
            };
        }
    };

    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, PIXELS);
    defer t.deinit();
    var screen: TableScreen = .{};
    defer screen.doc.deinit(gpa);
    try screen.doc.set_source(
        gpa,
        "| `HeaderCode` | ColTwo | ColThree | ColFour | " ++
            "ColFive | ColSix | ColSeven | ColEight |\n" ++
            "|---|---|---|---|---|---|---|---|\n" ++
            "| val1 | val2 | val3 | val4 | val5 | val6 | val7 | val8 |\n" ++
            "| row2a | row2b | row2c | row2d | row2e | row2f | row2g | row2h |\n",
        &.{},
    );
    _ = try t.settle(ctx, &screen);

    // Inline code in header renders without raw backticks and header row uses raised fill.
    try expect(std.mem.find(u8, t.recorded(), "\"HeaderCode\"") != null);
    try expect(std.mem.find(u8, t.recorded(), "`HeaderCode`") == null);
    try expect(std.mem.find(u8, t.recorded(), "color=raised") != null);
    try expect(std.mem.find(u8, t.recorded(), "color=surface") != null);

    const table_before = try box_of(ctx, "markdown_table");
    const names = [_][]const u8{
        "val1", "val2", "val3", "val4", "val5", "val6", "val7", "val8",
    };
    const needles = [_][]const u8{
        "\"val1\"", "\"val2\"", "\"val3\"", "\"val4\"",
        "\"val5\"", "\"val6\"", "\"val7\"", "\"val8\"",
    };
    var before_boxes: [names.len]?metrics.Rect = undefined;
    for (needles, 0..) |needle, i| before_boxes[i] = text_box(&t, needle) catch null;
    try expect(before_boxes[0] != null);
    try expect(before_boxes[names.len - 1] == null);

    // Wide 8-column table scrolls horizontally via table_hbar drag without creating selection.
    try t.push(.{ .motion = .{ .position = .{ .x = 80, .y = 30 } } });
    _ = try t.settle(ctx, &screen);
    const hbar = try box_of(ctx, "table_hbar");
    const start: metrics.Point = .{ .x = hbar.x + 8, .y = hbar.center().y };
    const dest: metrics.Point = .{ .x = start.x + 100, .y = start.y };
    try t.push(.{ .mouse = .{ .button = .left, .action = .press, .position = start } });
    try t.push(.{ .motion = .{ .button = .left, .position = dest } });
    try t.push(.{ .mouse = .{ .button = .left, .action = .release, .position = dest } });
    _ = try t.settle(ctx, &screen);

    var scroll_offset: f32 = 0;
    var it = screen.doc.table_scrolls.valueIterator();
    while (it.next()) |ts| {
        if (ts.offset > 0) scroll_offset = ts.offset;
    }
    try expect(scroll_offset > 0);
    try expect(screen.doc.selection.anchor == null);

    // Painted geometry of the table and cells shifts left by scroll_offset.
    const table_after = try box_of(ctx, "markdown_table");
    try expect(@abs((table_after.x - table_before.x) + scroll_offset) <= 1.0);

    // Mouse selection at a scrolled-in cell's painted coordinates hits that cell's text.
    var shifted_cells: usize = 0;
    var picked_name: ?[]const u8 = null;
    var picked_box: metrics.Rect = undefined;
    const view_left = table_before.x + 1;
    const view_right = table_before.x + 259;
    for (names, needles, before_boxes) |name, needle, before_opt| {
        const after = text_box(&t, needle) catch continue;
        if (before_opt) |before| {
            try expect(@abs((after.x - before.x) + scroll_offset) <= 1.0);
            shifted_cells += 1;
        } else if (picked_name == null and
            after.x >= view_left and after.x + after.width <= view_right)
        {
            picked_name = name;
            picked_box = after;
        }
    }
    try expect(shifted_cells > 0);
    const target_name = picked_name orelse return error.ScrolledCellNotVisible;
    try t.push(.{ .mouse = .{
        .button = .left,
        .action = .press,
        .position = .{ .x = picked_box.x + 1, .y = picked_box.center().y },
    } });
    try t.push(.{ .motion = .{
        .button = .left,
        .position = .{ .x = picked_box.x + picked_box.width, .y = picked_box.center().y },
    } });
    try t.push(.{ .mouse = .{
        .button = .left,
        .action = .release,
        .position = .{ .x = picked_box.x + picked_box.width, .y = picked_box.center().y },
    } });
    _ = try t.settle(ctx, &screen);
    const body = screen.doc.source.items;
    const a = screen.doc.selection.anchor orelse return error.NoSelection;
    const b = screen.doc.selection.end orelse return error.NoSelection;
    try std.testing.expectEqualStrings(target_name, body[@min(a, b)..@max(a, b)]);
}

test "kit: Markdown Document and standalone tables handle ragged rows safely" {
    const ragged_md =
        "| HeadA | HeadB |\n" ++
        "|---|---|\n" ++
        "| short_only |\n" ++
        "| wide1 | wide2 | dropped3 | dropped4 |\n" ++
        "| c01 | c02 | c03 | c04 | c05 | c06 | c07 | c08 | c09 | " ++
        "c10 | c11 | c12 | c13 | c14 | c15 | c16 | c17 | c18 |\n";

    // Document mode (pixel) with ragged short, wide, and >16-cell rows + scrolled past header.
    const DocScreen = struct {
        doc: Markdown.Document = .{},
        pub fn run(s: *@This(), ctx: *Context) Error!void {
            _ = try element.box_begin(ctx, @src(), .{
                .direction = .column,
                .width = .{ .fixed = 360 },
                .height = .{ .fixed = 220 },
            });
            defer element.box_end(ctx);
            s.doc.draw(gpa, ctx, 360, 220, .{}) catch |err| switch (err) {
                error.OutOfMemory => unreachable,
                else => |e| return e,
            };
        }
    };

    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, PIXELS);
    defer t.deinit();
    var screen: DocScreen = .{};
    defer screen.doc.deinit(gpa);
    try screen.doc.set_source(gpa, ragged_md, &.{});
    _ = try t.settle(ctx, &screen);

    const rec = t.recorded();
    try expect(std.mem.find(u8, rec, "\"short_only\"") != null);
    try expect(std.mem.find(u8, rec, "\"wide1\"") != null);
    try expect(std.mem.find(u8, rec, "\"wide2\"") != null);
    try expect(std.mem.find(u8, rec, "\"c01\"") != null);
    try expect(std.mem.find(u8, rec, "\"c02\"") != null);
    try expect(std.mem.find(u8, rec, "\"dropped3\"") == null);
    try expect(std.mem.find(u8, rec, "\"c18\"") == null);

    // Standalone Markdown.draw with the same ragged rows.
    const StandaloneScreen = struct {
        pub fn run(_: *@This(), c: *Context) Error!void {
            _ = try element.box_begin(c, @src(), .{
                .direction = .column,
                .width = .{ .fixed = 360 },
                .height = .{ .fixed = 220 },
            });
            defer element.box_end(c);
            _ = try Markdown.draw(c, @src(), ragged_md, .{ .width = 360 });
        }
    };
    const ctx2 = try Context.create(gpa, .{});
    defer ctx2.destroy(gpa);
    var t2: Testing = .init(gpa, PIXELS);
    defer t2.deinit();
    var standalone: StandaloneScreen = .{};
    _ = try t2.settle(ctx2, &standalone);

    const rec2 = t2.recorded();
    try expect(std.mem.find(u8, rec2, "\"short_only\"") != null);
    try expect(std.mem.find(u8, rec2, "\"c01\"") != null);
    try expect(std.mem.find(u8, rec2, "\"c02\"") != null);
    try expect(std.mem.find(u8, rec2, "\"dropped3\"") == null);
    try expect(std.mem.find(u8, rec2, "\"c18\"") == null);
}

test "kit: Markdown Document and standalone tables honor GFM column alignments and header code" {
    const aligned_md =
        "| `LeftCol` | `CenterColumn` | `RightColumn` |\n" ++
        "|:---|:---:|---:|\n" ++
        "| L | C | R |\n" ++
        "| LeftLongerText | CenterLongerText | RightLongerText |\n";

    const Helper = struct {
        const Command = @import("ymui").command.Command;
        fn find_text(c: *const Context, needle: []const u8) !metrics.Rect {
            for (c.commands.items) |cmd| {
                if (cmd.kind != .text) continue;
                const span = cmd.kind.text.text;
                const slice = c.text.items[span.start..][0..span.len];
                if (std.mem.eql(u8, slice, needle)) return cmd.box;
            }
            return error.MissingText;
        }
        fn find_rules(cmds: []const Command, table: metrics.Rect) ![2]f32 {
            var rules: [2]f32 = undefined;
            var n: usize = 0;
            for (cmds) |cmd| {
                if (cmd.kind != .rectangle or cmd.box.width > 2) continue;
                if (@abs(cmd.box.height - table.height) > 1) continue;
                if (cmd.box.x <= table.x or cmd.box.x >= table.x + table.width) continue;
                if (n < 2) rules[n] = cmd.box.x;
                n += 1;
            }
            try expect_equal(@as(usize, 2), n);
            if (rules[0] > rules[1]) std.mem.swap(f32, &rules[0], &rules[1]);
            return rules;
        }
    };

    // Document mode (draw_doc_table).
    const DocScreen = struct {
        doc: Markdown.Document = .{},
        pub fn run(s: *@This(), c: *Context) Error!void {
            _ = try element.box_begin(c, @src(), .{
                .direction = .column,
                .width = .{ .fixed = 560 },
                .height = .{ .fixed = 260 },
            });
            defer element.box_end(c);
            s.doc.draw(gpa, c, 560, 260, .{}) catch |err| switch (err) {
                error.OutOfMemory => unreachable,
                else => |e| return e,
            };
        }
    };

    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 600, .height = 300 }, 1));
    defer t.deinit();
    var screen: DocScreen = .{};
    defer screen.doc.deinit(gpa);
    try screen.doc.set_source(gpa, aligned_md, &.{});
    _ = try t.settle(ctx, &screen);

    const rec = t.recorded();
    try expect(std.mem.find(u8, rec, "\"LeftCol\"") != null);
    try expect(std.mem.find(u8, rec, "`LeftCol`") == null);
    try expect(std.mem.find(u8, rec, "\"RightColumn\"") != null);
    try expect(std.mem.find(u8, rec, "`RightColumn`") == null);
    try expect(std.mem.find(u8, rec, "color=raised") != null);

    const table = try box_of(ctx, "markdown_table");
    const rules = try Helper.find_rules(ctx.commands.items, table);
    const pad_x = metrics.RichText.TABLE_PAD_X * Markdown.rich_scale(ctx);
    const left_short = try Helper.find_text(ctx, "L");
    const left_long = try Helper.find_text(ctx, "LeftLongerText");
    const center_short = try Helper.find_text(ctx, "C");
    const center_long = try Helper.find_text(ctx, "CenterLongerText");
    const right_short = try Helper.find_text(ctx, "R");
    const right_long = try Helper.find_text(ctx, "RightLongerText");

    try expect(@abs(left_short.x - left_long.x) <= 0.5);
    try expect(@abs((left_short.x - table.x) - pad_x) <= 1.0);
    const col1_mid = (rules[0] + rules[1]) * 0.5;
    try expect(@abs(center_short.center().x - col1_mid) <= 1.5);
    try expect(@abs(center_short.center().x - center_long.center().x) <= 1.5);
    try expect(center_short.x > rules[0] + pad_x + 2);
    try expect(
        @abs((right_short.x + right_short.width) - (right_long.x + right_long.width)) <= 1.5,
    );
    try expect(
        @abs(((table.x + table.width) - (right_short.x + right_short.width)) - pad_x) <= 2.0,
    );
    try expect(right_short.x > (rules[1] + table.x + table.width) * 0.5);

    // Standalone mode (draw_standalone_table).
    const StandaloneScreen = struct {
        pub fn run(_: *@This(), c: *Context) Error!void {
            _ = try element.box_begin(c, @src(), .{
                .direction = .column,
                .width = .{ .fixed = 560 },
                .height = .{ .fixed = 260 },
            });
            defer element.box_end(c);
            _ = try Markdown.draw(c, @src(), aligned_md, .{ .width = 560 });
        }
    };
    const ctx2 = try Context.create(gpa, .{});
    defer ctx2.destroy(gpa);
    var t2: Testing = .init(gpa, .pixels(.{ .width = 600, .height = 300 }, 1));
    defer t2.deinit();
    var standalone: StandaloneScreen = .{};
    _ = try t2.settle(ctx2, &standalone);

    const rec2 = t2.recorded();
    try expect(std.mem.find(u8, rec2, "\"LeftCol\"") != null);
    try expect(std.mem.find(u8, rec2, "`LeftCol`") == null);
    try expect(std.mem.find(u8, rec2, "color=raised") != null);

    const table2 = try box_of(ctx2, "markdown_table");
    const rules2 = try Helper.find_rules(ctx2.commands.items, table2);
    const sl = try Helper.find_text(ctx2, "L");
    const sc = try Helper.find_text(ctx2, "C");
    const sr = try Helper.find_text(ctx2, "R");
    try expect(@abs((sl.x - table2.x) - pad_x) <= 1.0);
    try expect(@abs(sc.center().x - (rules2[0] + rules2[1]) * 0.5) <= 1.5);
    try expect(@abs(((table2.x + table2.width) - (sr.x + sr.width)) - pad_x) <= 2.0);
}

test "kit: Markdown Document renders multiple wide scrollable tables without duplicate ids" {
    const MultiScreen = struct {
        doc: Markdown.Document = .{},
        pub fn run(s: *@This(), ctx: *Context) Error!void {
            _ = try element.box_begin(ctx, @src(), .{
                .direction = .column,
                .width = .{ .fixed = 260 },
                .height = .{ .fixed = 400 },
            });
            defer element.box_end(ctx);
            s.doc.draw(gpa, ctx, 260, 400, .{}) catch |err| switch (err) {
                error.OutOfMemory => unreachable,
                else => |e| return e,
            };
        }
    };
    const wide =
        "| ColOne | ColTwo | ColThree | ColFour | ColFive | ColSix | ColSeven | ColEight |\n" ++
        "|---|---|---|---|---|---|---|---|\n" ++
        "| v1 | v2 | v3 | v4 | v5 | v6 | v7 | v8 |\n";
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 300, .height = 420 }, 1));
    defer t.deinit();
    var screen: MultiScreen = .{};
    defer screen.doc.deinit(gpa);
    try screen.doc.set_source(gpa, wide ++ "\n" ++ wide, &.{});
    _ = try t.settle(ctx, &screen);
    try std.testing.expectEqual(@as(u32, 0), ctx.duplicate_ids);
}
