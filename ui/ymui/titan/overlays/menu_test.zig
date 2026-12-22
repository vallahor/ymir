//! Exercise the kit Menu and ContextMenu through whole frames: keys, type-ahead, submenus,
//! scrolling, geometry and focus.

const std = @import("std");
const Button = @import("../controls/kit_button.zig");
const context = @import("ymui").context;
const element = @import("ymui").element;
const event = @import("ymui").event;
const id_file = @import("ymui").id;
const Menu = @import("menu.zig");
const ContextMenu = @import("context_menu.zig");
const metrics = @import("ymui").metrics;
const Testing = @import("ymui").testing.Testing;
const expect = std.testing.expect;
const equal = std.testing.expectEqual;
const gpa = std.testing.allocator;
const cells: metrics.Metrics = .cells(40, 18);
const pixels: metrics.Metrics = .pixels(.{ .width = 440, .height = 240 }, 1);

const ITEMS: []const Menu.Item = &.{
    .{ .label = "Copy", .shortcut = "Ctrl+C", .tag = "copy" },
    .{ .kind = .separator, .tag = "separator" },
    .{ .label = "Restricted", .disabled = true, .tag = "disabled" },
    .{ .label = "Flag", .kind = .{ .checked = true }, .tag = "checked" },
    .{ .label = "Format", .kind = .{ .radio = true }, .tag = "radio" },
    .{ .label = "More", .kind = .submenu, .tag = "more" },
    .{ .label = "View", .kind = .submenu, .parent = 5, .tag = "view" },
    .{ .label = "Sort", .kind = .submenu, .parent = 6, .tag = "sort" },
    .{ .label = "Name", .parent = 7, .tag = "name" },
};

const Screen = struct {
    open: bool = false,
    mode: enum { anchor, context_menu, dropdown } = .anchor,
    alignment: element.Align = .start,
    items: []const Menu.Item = ITEMS,
    closed: ?Menu.CloseCause = null,
    picked: ?u32 = null,
    fired: u32 = 0,
    /// Draws a button above the trigger that takes its own clicks.
    other: bool = false,
    other_clicks: u32 = 0,

    pub fn run(screen: *Screen, ctx: *context.Context) context.Error!void {
        _ = try element.box_begin(ctx, @src(), .{
            .width = .grow,
            .height = .grow,
            .align_x = screen.alignment,
            .align_y = screen.alignment,
        });
        defer element.box_end(ctx);
        const width: f32 = if (ctx.metrics.unit == .pixel) 160 else 17;
        if (screen.other) {
            if (try Button.wide(ctx, @src(), "Other", .{ .tag = "other" })) {
                screen.other_clicks += 1;
            }
        }
        const result = switch (screen.mode) {
            .anchor, .context_menu => action: {
                const src = @src();
                const anchor = id_file.make(ctx.scope.items[ctx.scope.items.len - 1], src, .none);
                if (try Button.wide(ctx, src, "Open", .{ .tag = "trigger" })) {
                    if (screen.mode == .anchor) screen.open = true;
                }
                break :action if (screen.mode == .anchor)
                    try Menu.new().tag("menu").width(width)
                        .show(ctx, @src(), anchor, &screen.open, screen.items)
                else
                    try ContextMenu.new().tag("menu").width(width)
                        .show(ctx, @src(), anchor, &screen.open, screen.items);
            },
            .dropdown => try Menu.new().tag("menu").width(width).dropdown(
                ctx,
                @src(),
                "Save",
                &screen.open,
                screen.items,
                .{ .button = .{ .tag = "primary" }, .trigger_tag = "caret" },
            ),
        };
        if (result.closed) |cause| screen.closed = cause;
        if (result.picked) |index| screen.picked = index;
        if (result.fired) screen.fired += 1;
    }
};

const Probe = struct {
    ctx: *context.Context,
    ui: Testing,
    screen: Screen = .{},

    fn init(frame: metrics.Metrics) !Probe {
        return .{ .ctx = try .create(gpa, .{}), .ui = .init(gpa, frame) };
    }

    fn deinit(probe: *Probe) void {
        probe.ui.deinit();
        probe.ctx.destroy(gpa);
    }

    fn settle(probe: *Probe) !void {
        _ = try probe.ui.settle(probe.ctx, &probe.screen);
    }

    fn key(probe: *Probe, code: event.KeyCode) !void {
        try probe.ui.press_key(code, .{});
        try probe.settle();
    }

    fn letter(probe: *Probe, codepoint: u21) !void {
        try probe.ui.type_char(codepoint);
        try probe.settle();
    }

    fn click(probe: *Probe, tag: []const u8) !void {
        try probe.ui.click_tag(probe.ctx, tag);
        try probe.settle();
    }

    fn click_point(probe: *Probe, x: f32, y: f32) !void {
        try probe.ui.click(.{ .x = x, .y = y });
        try probe.settle();
    }

    fn right_press(probe: *Probe, point: metrics.Point) !void {
        try probe.ui.push(.{ .mouse = .{ .button = .right, .action = .press, .position = point } });
        try probe.settle();
    }

    fn box(probe: *Probe, tag: []const u8) !metrics.Rect {
        const id = probe.ctx.find_tag(tag) orelse return error.TagNotFound;
        return probe.ctx.box_of(id) orelse error.BoxNotFound;
    }
};

// no reference test: the user's list of menu keys (lane L7 brief, docs/design/ymui-phase2.md:315)
test "kit menu: Down wraps from the last row to the first" {
    var probe: Probe = try .init(cells);
    defer probe.deinit();
    try probe.settle();
    try probe.click("trigger");
    try probe.key(.end);
    try probe.key(.down);
    try probe.key(.enter);
    try equal(0, probe.screen.picked.?);
    // Up wraps from the first row to the last, "More": Enter opens its submenu.
    try probe.click("trigger");
    try probe.key(.up);
    try equal(null, probe.ctx.find_tag("view"));
    try probe.key(.enter);
    try expect(probe.screen.open);
    try expect(probe.ctx.find_tag("view") != null);
}

test "kit menu: type-ahead s moves to the next item that starts with S" {
    const items: []const Menu.Item = &.{
        .{ .label = "Open", .tag = "open" },
        .{ .label = "Save", .tag = "save" },
        .{ .label = "Settings", .tag = "settings" },
        .{ .label = "share", .tag = "share" },
    };
    var probe: Probe = try .init(cells);
    defer probe.deinit();
    probe.screen.items = items;
    try probe.settle();
    try probe.click("trigger");
    try probe.letter('s');
    try probe.key(.enter);
    try equal(1, probe.screen.picked.?);
    try probe.click("trigger");
    try probe.letter('s');
    try probe.letter('s');
    try probe.key(.enter);
    try equal(2, probe.screen.picked.?);
    try probe.click("trigger");
    try probe.letter('S');
    try probe.letter('s');
    try probe.letter('s');
    try probe.key(.enter);
    try equal(3, probe.screen.picked.?);
}

test "kit menu: Right opens a submenu and Left closes it" {
    var probe: Probe = try .init(pixels);
    defer probe.deinit();
    try probe.settle();
    try probe.click("trigger");
    try equal(null, probe.ctx.find_tag("view"));
    try probe.key(.end);
    try probe.key(.right);
    _ = try probe.box("view");
    try probe.key(.left);
    try equal(null, probe.ctx.find_tag("view"));
    try expect(probe.screen.open);
    _ = try probe.box("more");
}

test "kit menu: Down skips a disabled item and a separator" {
    var probe: Probe = try .init(cells);
    defer probe.deinit();
    try probe.settle();
    try probe.click("trigger");
    try probe.key(.home);
    try probe.key(.down);
    try probe.key(.enter);
    try equal(3, probe.screen.picked.?);
}

test "kit menu: Escape closes the menu and returns the focus to the trigger" {
    var probe: Probe = try .init(pixels);
    defer probe.deinit();
    try probe.settle();
    const trigger = probe.ctx.find_tag("trigger") orelse return error.TagNotFound;
    try probe.click("trigger");
    try expect(probe.screen.open);
    try expect(probe.ctx.focus != trigger);
    try probe.key(.escape);
    try expect(!probe.screen.open);
    try equal(Menu.CloseCause.escape, probe.screen.closed.?);
    try equal(trigger, probe.ctx.focus);
}

test "kit context menu: a pointer open lights no row and Down lights the first" {
    var probe: Probe = try .init(cells);
    defer probe.deinit();
    probe.screen.mode = .context_menu;
    try probe.settle();
    const trigger = try probe.box("trigger");
    try probe.right_press(.{ .x = trigger.x + 1, .y = trigger.y });
    try expect(probe.screen.open);
    try probe.key(.enter);
    try expect(probe.screen.open);
    try equal(null, probe.screen.picked);
    try probe.key(.down);
    try probe.key(.enter);
    try equal(0, probe.screen.picked.?);
    try equal(probe.ctx.find_tag("trigger").?, probe.ctx.focus);
}

const AtScreen = struct {
    open: bool = false,
    at: metrics.Point = .{ .x = 0, .y = 0 },
    picked: ?u32 = null,

    const ROWS: []const Menu.Item = &.{
        .{ .label = "Open", .tag = "at_open" },
        .{ .label = "Copy path", .shortcut = "Cmd+C", .tag = "at_copy" },
    };

    pub fn run(screen: *AtScreen, ctx: *context.Context) context.Error!void {
        const result = try ContextMenu.new().tag("at_menu").at(screen.at)
            .show(ctx, @src(), .none, &screen.open, ROWS);
        if (result.picked) |index| screen.picked = index;
    }
};

test "kit context menu: a menu opened at a point starts there and stays in the frame" {
    for ([_]f32{ 1, 2 }) |scale| {
        var t: Testing = .init(gpa, .pixels(.{ .width = 400, .height = 300 }, scale));
        defer t.deinit();
        const ctx: *context.Context = try .create(gpa, .{});
        defer ctx.destroy(gpa);
        var screen: AtScreen = .{};
        _ = try t.settle(ctx, &screen);
        try equal(null, ctx.find_tag("at_menu"));
        screen.at = .{ .x = 30 * scale, .y = 20 * scale };
        screen.open = true;
        _ = try t.settle(ctx, &screen);
        const card = ctx.box_of(ctx.find_tag("at_menu") orelse return error.TagNotFound).?;
        try equal(screen.at.x, card.x);
        try equal(screen.at.y, card.y);
        try t.click_tag(ctx, "at_copy");
        _ = try t.settle(ctx, &screen);
        try equal(1, screen.picked.?);
        try expect(!screen.open);

        // Near the bottom-right corner the card ends inside the frame.
        const size = ctx.metrics.size;
        screen.at = .{ .x = size.width - 2, .y = size.height - 2 };
        screen.open = true;
        _ = try t.settle(ctx, &screen);
        const corner = ctx.box_of(ctx.find_tag("at_menu").?).?;
        try expect(corner.x + corner.width <= size.width);
        try expect(corner.y + corner.height <= size.height);
    }
}

fn geometry(frame: metrics.Metrics, width: f32, row_height: f32) !void {
    var probe: Probe = try .init(frame);
    defer probe.deinit();
    probe.screen.alignment = .end;
    probe.screen.open = true;
    try probe.settle();
    const anchor = try probe.box("trigger");
    const card = try probe.box("menu");
    try equal(width, card.width);
    try equal(anchor.y, card.y + card.height);
    try equal(frame.size.width, card.x + card.width);
    try equal(row_height, (try probe.box("copy")).height);
    _ = try probe.box("more");
    try expect(std.mem.find(u8, probe.ui.recorded(), "role=mono") != null);
    try expect(std.mem.find(u8, probe.ui.recorded(), "\"Ctrl+C\"") != null);
    try expect(std.mem.find(u8, probe.ui.recorded(), "radius=card tag=menu") != null);
}

test "kit menu: full-size card flips and shows shortcuts in cells" {
    try geometry(cells, 17, 1);
}

test "kit menu: full-size card flips and shows shortcuts in pixels" {
    try geometry(pixels, 160, 22);
}

fn right(box: metrics.Rect) f32 {
    return box.x + box.width;
}

fn bottom(box: metrics.Rect) f32 {
    return box.y + box.height;
}

// Read the painted surfaces, not just the hit boxes: inset paint could otherwise
// hide a row that still takes clicks in the gutter (or vice versa).
fn painted_row(probe: *Probe, tag: []const u8) !struct { card: metrics.Rect, fill: metrics.Rect } {
    const id = probe.ctx.find_tag(tag) orelse return error.MissingRow;
    const hit = probe.ctx.box_of(id) orelse return error.MissingHitBox;
    var card: ?metrics.Rect = null;
    for (probe.ctx.commands.items) |cmd| {
        if (cmd.kind != .rectangle or cmd.data == .none) continue;
        const data = probe.ctx.data.items[@backingInt(cmd.data)];
        if (data.color == .raised and cmd.box.contains(hit.center())) card = cmd.box;
        if (data.id == id) return .{
            .card = card orelse return error.MissingCard,
            .fill = cmd.box,
        };
    }
    return error.MissingRowFill;
}

test "kit menu: list inset separates first, last and nested row fills and hit targets" {
    const items: []const Menu.Item = &.{
        .{ .label = "Copy", .tag = "copy" },
        .{ .label = "More actions", .kind = .submenu, .tag = "more" },
        .{ .label = "Paste", .parent = 1, .tag = "paste" },
    };
    for ([_]f32{ 1, 2 }) |density| {
        var probe: Probe = try .init(pixels.with_density(density));
        defer probe.deinit();
        probe.screen.items = items;
        try probe.settle();
        try probe.click("trigger");
        const first = try painted_row(&probe, "copy");
        const gap = 4 * density; // Space.menu_hover_inset in device pixels (metrics.zig).
        const pixel = 1 / density;
        try equal(gap, (first.fill.x - first.card.x) * density);
        try equal(gap, (first.fill.y - first.card.y) * density);
        try equal(gap, (right(first.card) - right(first.fill)) * density);
        // The hit area takes one point of the inset and no more (LINT-01).
        const first_id = probe.ctx.find_tag("copy") orelse return error.MissingRow;
        const first_hit = probe.ctx.hit_area_of(first_id) orelse return error.MissingHitBox;
        try equal(first.fill.y - 1, first_hit.y);
        try probe.click_point(first.fill.center().x, first_hit.y - pixel);
        try equal(null, probe.screen.picked);
        try probe.click_point(first.fill.center().x, first.fill.y);
        try equal(@as(?u32, 0), probe.screen.picked);

        try probe.click("trigger");
        try probe.key(.end);
        const last = try painted_row(&probe, "more");
        try equal(gap, (last.fill.x - last.card.x) * density);
        try equal(gap, (right(last.card) - right(last.fill)) * density);
        try equal(gap, (bottom(last.card) - bottom(last.fill)) * density);
        const last_id = probe.ctx.find_tag("more") orelse return error.MissingRow;
        const last_hit = probe.ctx.hit_area_of(last_id) orelse return error.MissingHitBox;
        try equal(bottom(last.fill) + 1, bottom(last_hit));
        try probe.click_point(last.fill.center().x, bottom(last_hit));
        try equal(null, probe.ctx.find_tag("paste"));
        try probe.click_point(last.fill.center().x, bottom(last.fill) - pixel);

        const child = try painted_row(&probe, "paste");
        try equal(right(last.card), child.card.x);
        try equal(last.fill.y, child.card.y);
        try equal(gap, (child.fill.x - child.card.x) * density);
        try equal(gap, (child.fill.y - child.card.y) * density);
        try equal(gap, (right(child.card) - right(child.fill)) * density);
        try equal(gap, (bottom(child.card) - bottom(child.fill)) * density);
        try probe.click_point(child.fill.x - pixel, child.fill.center().y);
        try expect(probe.screen.open);
        try probe.click_point(child.fill.x, child.fill.center().y);
        try equal(@as(?u32, 2), probe.screen.picked);
    }
}

test "kit menu: disabled rows cannot fire and arrows skip disabled rows and separators" {
    var probe: Probe = try .init(cells);
    defer probe.deinit();
    try probe.settle();
    try probe.click("trigger");
    try probe.click("disabled");
    try expect(probe.screen.open);
    try equal(null, probe.screen.picked);
    try probe.key(.down);
    try probe.key(.enter);
    try equal(3, probe.screen.picked.?);
    try equal(Menu.CloseCause.picked, probe.screen.closed.?);
    try equal(probe.ctx.find_tag("trigger").?, probe.ctx.focus);
    try probe.click("trigger");
    try probe.key(.end);
    try probe.key(.up);
    try probe.ui.type_char(' ');
    try probe.settle();
    try equal(4, probe.screen.picked.?);
    try probe.click("trigger");
    try probe.key(.end);
    try probe.key(.home);
    try probe.key(.enter);
    try equal(0, probe.screen.picked.?);
}

test "kit menu: type ahead finds a prefix and skips disabled matches" {
    var probe: Probe = try .init(cells);
    defer probe.deinit();
    try probe.settle();
    try probe.click("trigger");
    try probe.ui.type_char('r');
    try probe.settle();
    try probe.ui.type_char('f');
    try probe.settle();
    try probe.ui.type_char('o');
    try probe.settle();
    try probe.key(.enter);
    try equal(4, probe.screen.picked.?);
}

test "kit menu: a pointer that rests on a row opens its submenu, and one that crosses keeps it" {
    var probe: Probe = try .init(pixels);
    defer probe.deinit();
    try probe.settle();
    try probe.click("trigger");
    try probe.ui.move_to(probe.ctx, "more");
    try probe.settle();
    try equal(null, probe.ctx.find_tag("view"));
    probe.ui.clock_ms += 150;
    try probe.settle();
    _ = try probe.box("view");

    // The way to the submenu crosses another row for a moment.
    try probe.ui.move_to(probe.ctx, "radio");
    try probe.settle();
    probe.ui.clock_ms += 100;
    try probe.settle();
    _ = try probe.box("view");
    try probe.ui.move_to(probe.ctx, "view");
    try probe.settle();
    probe.ui.clock_ms += 500;
    try probe.settle();
    _ = try probe.box("view");

    try probe.ui.move_to(probe.ctx, "copy");
    try probe.settle();
    probe.ui.clock_ms += 400;
    try probe.settle();
    try equal(null, probe.ctx.find_tag("view"));
    try expect(probe.screen.open);
}

test "kit menu: three nested submenus take arrows, Escape and clicks" {
    var probe: Probe = try .init(pixels);
    defer probe.deinit();
    probe.screen.alignment = .end;
    try probe.settle();
    try probe.click("trigger");
    try probe.key(.end);
    try probe.key(.right);
    const root = try probe.box("menu");
    const child = try probe.box("view");
    try expect(child.x < root.x);
    try probe.key(.right);
    try probe.key(.right);
    _ = try probe.box("name");
    try probe.key(.escape);
    try expect(probe.screen.open);
    try equal(null, probe.ctx.find_tag("name"));
    try probe.key(.left);
    try equal(null, probe.ctx.find_tag("sort"));
    try probe.click("view");
    try probe.key(.right);
    try probe.click("name");
    try equal(8, probe.screen.picked.?);
    try probe.click("trigger");
    try probe.key(.escape);
    try equal(Menu.CloseCause.escape, probe.screen.closed.?);
    try expect(!probe.screen.open);
}

test "kit menu: large menus scroll by wheel and reveal the highlighted row" {
    const long: [48]Menu.Item = @splat(.{ .label = "Item" });
    var rows = long;
    rows[0].tag = "top";
    rows[47].tag = "bottom";
    var probe: Probe = try .init(cells);
    defer probe.deinit();
    probe.screen.items = &rows;
    try probe.settle();
    try probe.click("trigger");
    _ = try probe.box("top");
    try equal(null, probe.ctx.find_tag("bottom"));
    const card = try probe.box("menu");
    try expect(card.y >= 0 and card.y + card.height <= cells.size.height);
    try probe.ui.push(.{ .wheel = .{ .position = card.center(), .delta = .{ .x = 0, .y = 10 } } });
    try probe.settle();
    try equal(null, probe.ctx.find_tag("top"));
    try probe.key(.end);
    _ = try probe.box("bottom");
    try probe.key(.enter);
    try equal(47, probe.screen.picked.?);
}

test "kit context menu: opens at a right press and with Shift+F10" {
    var probe: Probe = try .init(cells);
    defer probe.deinit();
    probe.screen.mode = .context_menu;
    try probe.settle();
    const trigger = try probe.box("trigger");
    const point: metrics.Point = .{ .x = trigger.x + 1, .y = trigger.y };
    try probe.right_press(point);
    try expect(probe.screen.open);
    const card = try probe.box("menu");
    try equal(point.x, card.x);
    try equal(point.y, card.y);
    try probe.ui.click(.{ .x = 39, .y = 17 });
    try probe.settle();
    try equal(Menu.CloseCause.outside_press, probe.screen.closed.?);
    try probe.ui.press_key(.f10, .{ .shift = true });
    try probe.settle();
    try expect(probe.screen.open);
    try probe.key(.tab);
    try equal(Menu.CloseCause.tab, probe.screen.closed.?);
}

test "kit menu: dropdown primary button is independent of the caret" {
    var probe: Probe = try .init(pixels);
    defer probe.deinit();
    probe.screen.mode = .dropdown;
    try probe.settle();
    try probe.click("primary");
    try equal(1, probe.screen.fired);
    try expect(!probe.screen.open);
    try probe.click("caret");
    try expect(probe.screen.open);
    try equal(1, probe.screen.fired);
    try probe.key(.enter);
    try equal(0, probe.screen.picked.?);
    try equal(probe.ctx.find_tag("caret").?, probe.ctx.focus);
}

// no reference test: the subagent tab menu draws its pin glyph in the mark column (lane L7).
test "kit menu: an action row draws its icon in the mark column, inside the row" {
    var probe: Probe = try .init(pixels);
    defer probe.deinit();
    probe.screen.items = &.{
        .{ .label = "Pin tab", .icon = .oct_pin, .tag = "pin" },
        .{ .label = "Close", .tag = "close" },
    };
    try probe.settle();
    try probe.click("trigger");
    const row = try probe.box("pin");
    const label_row = try probe.box("close");
    var pins: u32 = 0;
    for (probe.ctx.commands.items) |cmd| {
        if (cmd.kind != .text or cmd.data == .none) continue;
        if (probe.ctx.data.items[@backingInt(cmd.data)].icon != .oct_pin) continue;
        pins += 1;
        try expect(row.contains(cmd.box.center()));
        // The mark column comes before the label: the glyph starts left of the labels.
        try expect(cmd.box.x < label_row.x + label_row.width / 2);
    }
    try equal(1, pins);
}

// no reference test: user report 2026-12-05 (a right-click menu stayed open after a click on
//   another control).
test "kit menu: a press that a control under the menu took still closes the menu" {
    var probe: Probe = try .init(pixels);
    defer probe.deinit();
    probe.screen.mode = .context_menu;
    probe.screen.other = true;
    try probe.settle();
    try probe.right_press(try Testing.center_of(probe.ctx, "trigger"));
    try expect(probe.ctx.find_tag("menu") != null);
    try probe.click("other");
    try equal(1, probe.screen.other_clicks);
    try expect(probe.ctx.find_tag("menu") == null);
    try equal(Menu.CloseCause.outside_press, probe.screen.closed.?);
}
