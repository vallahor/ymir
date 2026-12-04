//! Exercise selections, nested paths, scrolling and geometry through whole frames.

const std = @import("std");
const Button = @import("kit/button.zig");
const context = @import("context.zig");
const element = @import("element.zig");
const event = @import("event.zig");
const id_file = @import("id.zig");
const menu = @import("menu.zig");
const metrics = @import("metrics.zig");
const Testing = @import("testing.zig").Testing;
const expect = std.testing.expect;
const equal = std.testing.expectEqual;
const gpa = std.testing.allocator;
const cells: metrics.Metrics = .cells(40, 18);
const pixels: metrics.Metrics = .pixels(.{ .width = 440, .height = 240 }, 1);

const ITEMS: []const menu.Item = &.{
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
    items: []const menu.Item = ITEMS,
    closed: ?menu.CloseCause = null,
    picked: ?u32 = null,
    fired: u32 = 0,

    pub fn run(screen: *Screen, ctx: *context.Context) context.Error!void {
        _ = try element.box_begin(ctx, @src(), .{
            .width = .grow,
            .height = .grow,
            .align_x = screen.alignment,
            .align_y = screen.alignment,
        });
        defer element.box_end(ctx);
        const options: menu.MenuOptions = .{
            .tag = "menu",
            .width = if (ctx.metrics.unit == .pixel) 160 else 17,
        };
        const result = switch (screen.mode) {
            .anchor, .context_menu => action: {
                const src = @src();
                const anchor = id_file.make(ctx.scope.items[ctx.scope.items.len - 1], src, .none);
                if (try Button.wide(ctx, src, "Open", .{ .tag = "trigger" })) {
                    if (screen.mode == .anchor) screen.open = true;
                }
                break :action if (screen.mode == .anchor)
                    try menu.menu(ctx, @src(), anchor, &screen.open, screen.items, options)
                else
                    try menu.context_menu(ctx, @src(), anchor, &screen.open, screen.items, options);
            },
            .dropdown => try menu.dropdown_button(
                ctx,
                @src(),
                "Save",
                &screen.open,
                screen.items,
                .{ .menu = options, .button = .{ .tag = "primary" }, .trigger_tag = "caret" },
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

    fn click(probe: *Probe, tag: []const u8) !void {
        try probe.ui.click_tag(probe.ctx, tag);
        try probe.settle();
    }

    fn click_point(probe: *Probe, x: f32, y: f32) !void {
        try probe.ui.click(.{ .x = x, .y = y });
        try probe.settle();
    }

    fn box(probe: *Probe, tag: []const u8) !metrics.Rect {
        const id = probe.ctx.find_tag(tag) orelse return error.TagNotFound;
        return probe.ctx.box_of(id) orelse error.BoxNotFound;
    }
};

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

test "ymui menu: full-size card flips and shows shortcuts in cells" {
    try geometry(cells, 17, 1);
}

test "ymui menu: full-size card flips and shows shortcuts in pixels" {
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

test "ymui menu: list inset separates first, last and nested row fills and hit targets" {
    const items: []const menu.Item = &.{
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
        const gap = 4 * density; // Space.sm in device pixels (metrics.zig).
        const pixel = 1 / density;
        try equal(gap, (first.fill.x - first.card.x) * density);
        try equal(gap, (first.fill.y - first.card.y) * density);
        try equal(gap, (right(first.card) - right(first.fill)) * density);
        try probe.click_point(first.fill.center().x, first.fill.y - pixel);
        try equal(null, probe.screen.picked);
        try probe.click_point(first.fill.center().x, first.fill.y);
        try equal(@as(?u32, 0), probe.screen.picked);

        try probe.click("trigger");
        try probe.key(.end);
        const last = try painted_row(&probe, "more");
        try equal(gap, (last.fill.x - last.card.x) * density);
        try equal(gap, (right(last.card) - right(last.fill)) * density);
        try equal(gap, (bottom(last.card) - bottom(last.fill)) * density);
        try probe.click_point(last.fill.center().x, bottom(last.fill));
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

test "ymui menu: disabled rows cannot fire and arrows skip disabled rows and separators" {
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
    try equal(menu.CloseCause.picked, probe.screen.closed.?);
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

test "ymui menu: type ahead finds a prefix and skips disabled matches" {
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

test "ymui menu: three nested submenus take arrows, Escape and clicks" {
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
    try equal(menu.CloseCause.escape, probe.screen.closed.?);
    try expect(!probe.screen.open);
}

test "ymui menu: large menus scroll by wheel and reveal the highlighted row" {
    const long: [48]menu.Item = @splat(.{ .label = "Item" });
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

test "ymui menu: context menu opens at a right press and with Shift+F10" {
    var probe: Probe = try .init(cells);
    defer probe.deinit();
    probe.screen.mode = .context_menu;
    try probe.settle();
    const trigger = try probe.box("trigger");
    const point: metrics.Point = .{ .x = trigger.x + 1, .y = trigger.y };
    try probe.ui.push(.{ .mouse = .{ .button = .right, .action = .press, .position = point } });
    try probe.settle();
    try expect(probe.screen.open);
    const card = try probe.box("menu");
    try equal(point.x, card.x);
    try equal(point.y, card.y);
    try probe.ui.click(.{ .x = 39, .y = 17 });
    try probe.settle();
    try equal(menu.CloseCause.outside_press, probe.screen.closed.?);
    try probe.ui.press_key(.f10, .{ .shift = true });
    try probe.settle();
    try expect(probe.screen.open);
    try probe.key(.tab);
    try equal(menu.CloseCause.tab, probe.screen.closed.?);
}

test "ymui menu: dropdown primary button is independent of the caret" {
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
