const std = @import("std");
const Tabs = @import("tabs.zig");
const context = @import("ymui").context;
const element = @import("ymui").element;
const metrics = @import("ymui").metrics;
const Testing = @import("ymui").testing.Testing;
const KeyCode = @import("ymui").event.KeyCode;
const Menu = @import("../overlays/menu.zig");

const gpa = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const PIXELS: metrics.Metrics = .pixels(.{ .width = 320, .height = 200 }, 1);

const Screen = struct {
    selected: u32 = 0,
    changes: u32 = 0,
    closed: ?u32 = null,
    menu_pick: ?Tabs.MenuPick = null,
    options: Look = .{},

    /// The chained options that a test changes between frames.
    const Look = struct {
        variant: Tabs.Variant = .underline,
        width: element.Sizing = .grow,
        disabled_items: []const bool = &.{ false, true, false },
        closable_items: []const bool = &.{ false, true, true },
        content: ?[]const Tabs.Content = null,
        menus: ?[]const []const Menu.Item = null,
    };

    pub fn run(screen: *Screen, ctx: *context.Context) context.Error!void {
        _ = try element.box_begin(ctx, @src(), .{ .direction = .column, .width = .grow });
        defer ctx.close();
        const labels = [_][]const u8{ "One", "Two", "Three" };
        const look = screen.options;
        var strip = Tabs.new(&screen.selected, &labels).tag("tabs").variant(look.variant)
            .width(look.width).disabled_items(look.disabled_items)
            .closable_items(look.closable_items);
        if (look.content) |slots| strip = strip.content(slots);
        if (look.menus) |lists| strip = strip.menus(lists);
        const result = try strip.show(ctx, @src());
        if (result.changed) screen.changes += 1;
        if (result.closed) |index| screen.closed = index;
        if (result.menu_pick) |pick| screen.menu_pick = pick;
        for (labels, 0..) |label, index| {
            if (try Tabs.panel_begin(ctx, @src(), screen.selected, @intCast(index), .{
                .tag = if (index == 0) "first_panel" else "other_panel",
            })) {
                _ = try element.label(ctx, @src(), label, .{ .tag = "panel_text" });
                Tabs.panel_end(ctx);
            }
        }
    }
};

const Probe = struct {
    ctx: *context.Context,
    testing: Testing,
    screen: Screen = .{},

    fn init(frame: metrics.Metrics) !Probe {
        return .{ .ctx = try .create(gpa, .{}), .testing = .init(gpa, frame) };
    }

    fn deinit(probe: *Probe) void {
        probe.testing.deinit();
        probe.ctx.destroy(gpa);
    }

    fn settle(probe: *Probe) !void {
        _ = try probe.testing.settle(probe.ctx, &probe.screen);
    }

    fn key(probe: *Probe, code: KeyCode) !void {
        try probe.testing.press_key(code, .{});
        try probe.settle();
    }

    fn click(probe: *Probe, tag: []const u8) !void {
        try probe.testing.click_tag(probe.ctx, tag);
        try probe.settle();
    }

    fn context_press(probe: *Probe, position: metrics.Point) !void {
        try probe.testing.push(.{ .mouse = .{
            .button = .right,
            .action = .press,
            .position = position,
        } });
        try probe.settle();
    }

    fn box(probe: *Probe, tag: []const u8) !metrics.Rect {
        const id = probe.ctx.find_tag(tag) orelse return error.TagNotFound;
        return probe.ctx.box_of(id) orelse error.TagNotFound;
    }

    fn recorded(probe: *Probe, part: []const u8) bool {
        return std.mem.find(u8, probe.testing.recorded(), part) != null;
    }
};

// no reference test: git grep -n 'tab strip\|tabs' a0301b53d -- src/ui finds only the tab stops
// of src/ui/tab.odin, no tab strip widget.
test "ymui tabs: the underline and only the selected panel record in cells" {
    var probe: Probe = try .init(.cells(24, 6));
    defer probe.deinit();
    try probe.settle();
    try expectEqual(1, (try probe.box("tabs")).height);
    try expectEqual(5, (try probe.box("tabs.1")).x);
    try expectEqual(1, (try probe.box("first_panel")).y);
    try expect(probe.ctx.find_tag("other_panel") == null);
    try expect(probe.recorded("\"One\" underline"));
    try expect(probe.recorded("color=faint \"Two\""));
    try probe.click("tabs.2");
    try expectEqual(2, probe.screen.selected);
    try expect(probe.ctx.find_tag("first_panel") == null);
    try expectEqual(1, (try probe.box("other_panel")).y);
}

// no reference test: git grep -n 'tab strip\|tabs' a0301b53d -- src/ui finds only the tab stops
// of src/ui/tab.odin, no tab strip widget.
test "ymui tabs: underline and pill geometry in pixels and a stable keyboard ring" {
    var probe: Probe = try .init(PIXELS);
    defer probe.deinit();
    try probe.settle();
    const before = try probe.box("tabs.0");
    try expectEqual(28, before.height);
    try expectEqual(40, before.width);
    try expect(probe.recorded("rectangle 0,26 40x2 color=accent"));
    try probe.key(.tab);
    try expectEqual(before, try probe.box("tabs.0"));
    try expect(probe.recorded("color=focus"));
    probe.screen.options.variant = .pill;
    try probe.settle();
    try expect(probe.recorded("color=selection radius=pill"));
    try expect(!probe.recorded("rectangle 0,26 40x2 color=accent"));
}

// no reference test: git grep -n 'tab strip\|tabs' a0301b53d -- src/ui finds only the tab stops
// of src/ui/tab.odin, no tab strip widget.
test "ymui tabs: one focus stop, wrapping arrows, Home and End skip disabled tabs" {
    var probe: Probe = try .init(.cells(24, 6));
    defer probe.deinit();
    try probe.settle();
    try probe.key(.right);
    try expectEqual(0, probe.screen.selected);
    try probe.key(.tab);
    try expectEqual(probe.ctx.find_tag("tabs").?, probe.ctx.focus);
    try probe.key(.tab);
    try expectEqual(probe.ctx.find_tag("tabs").?, probe.ctx.focus);
    try probe.key(.right);
    try expectEqual(2, probe.screen.selected);
    try probe.key(.right);
    try expectEqual(0, probe.screen.selected);
    try probe.key(.left);
    try expectEqual(2, probe.screen.selected);
    try probe.key(.home);
    try expectEqual(0, probe.screen.selected);
    try probe.key(.end);
    try expectEqual(2, probe.screen.selected);
    try expectEqual(5, probe.screen.changes);
}

// no reference test: git grep -n 'tab strip\|tabs' a0301b53d -- src/ui finds only the tab stops
// of src/ui/tab.odin, no tab strip widget.
test "ymui tabs: close requests do not select, and a disabled item takes neither action" {
    var probe: Probe = try .init(.cells(24, 6));
    defer probe.deinit();
    try probe.settle();
    try probe.click("tabs.1");
    try probe.click("tabs.1.close");
    try expectEqual(0, probe.screen.selected);
    try expectEqual(null, probe.screen.closed);
    try probe.key(.delete);
    try expectEqual(null, probe.screen.closed);
    try probe.click("tabs.2.close");
    try expectEqual(2, probe.screen.closed.?);
    try expectEqual(0, probe.screen.selected);
    probe.screen.closed = null;
    try probe.key(.end);
    try probe.key(.delete);
    try expectEqual(2, probe.screen.closed.?);
    try expectEqual(2, probe.screen.selected);
}

// no reference test: git grep -n 'tab strip\|tabs' a0301b53d -- src/ui finds only the tab stops
// of src/ui/tab.odin, no tab strip widget.
test "ymui tabs: wheel scrolls the clipped strip and keyboard selection reveals a tab" {
    var probe: Probe = try .init(.cells(24, 6));
    defer probe.deinit();
    probe.screen.options.width = .{ .fixed = 8 };
    try probe.settle();
    try expectEqual(8, (try probe.box("tabs")).width);
    try expectEqual(0, (try probe.box("tabs.0")).x);
    const strip = (try probe.box("tabs")).center();
    try probe.testing.push(.{ .wheel = .{
        .position = strip,
        .delta = .{ .x = 0, .y = 6 },
        .mods = .{ .shift = true },
    } });
    try probe.settle();
    try expectEqual(-6, (try probe.box("tabs.0")).x);
    try expectEqual(0, probe.screen.selected);
    try probe.key(.tab);
    try probe.key(.end);
    const last = try probe.box("tabs.2");
    try expectEqual(8, last.x + last.width);
    try probe.key(.home);
    try expectEqual(0, (try probe.box("tabs.0")).x);
}

fn slot_label(ctx: *context.Context, slot: Tabs.SlotContext) context.Error!void {
    const tag: []const u8, const text: []const u8 = switch (slot.position) {
        .prefix => .{ "rich_prefix", "P" },
        .suffix => .{ "rich_suffix", "S" },
    };
    _ = try element.label(ctx, @src(), text, .{
        .tag = tag,
        .color = slot.color,
        .mods = .{ .underline = slot.selected },
        .wrap = .none,
    });
}

fn expect_slot_layout(probe: *Probe, plain: metrics.Rect, prefix: f32, suffix: f32) !void {
    const rich = try probe.box("tabs.2");
    const start = try probe.box("rich_prefix");
    const end = try probe.box("rich_suffix");
    const close = try probe.box("tabs.2.close");
    const gap = probe.ctx.metrics.gap(.md);
    try expectEqual(plain.width + prefix + suffix + 3 * gap, rich.width);
    try expectEqual(rich.x + probe.ctx.metrics.gap(.md), start.x);
    try expectEqual(start.x + prefix + 2 * gap + 40, end.x);
    try expectEqual(close.x, end.x + suffix + gap);
    try expectEqual(close.center().y, start.center().y);
    try expectEqual(start.center().y, end.center().y);
}

// no reference test: git grep -n 'tab strip\|tabs' a0301b53d -- src/ui finds only the tab stops
// of src/ui/tab.odin, no tab strip widget.
test "ymui tabs: rich content fits around the label and shares its tab action" {
    for ([_]f32{ 1, 2 }) |density| {
        var probe: Probe = try .init(PIXELS.with_density(density));
        defer probe.deinit();
        try probe.settle();
        const plain = try probe.box("tabs.2");
        const prefix: Tabs.Slot = .{ .width = 12, .draw = slot_label };
        const suffix: Tabs.Slot = .{ .width = 16, .draw = slot_label };
        probe.screen.options.content = &.{ .{}, .{}, .{ .prefix = prefix, .suffix = suffix } };
        try probe.settle();
        try expect_slot_layout(&probe, plain, prefix.width, suffix.width);
        try expect(!probe.recorded("\"P\" underline"));
        try probe.key(.tab);
        try expectEqual(probe.ctx.find_tag("tabs").?, probe.ctx.focus);
        try probe.key(.tab);
        try expectEqual(probe.ctx.find_tag("tabs").?, probe.ctx.focus);
        try probe.click("tabs.2.close");
        try expectEqual(@as(?u32, 2), probe.screen.closed);
        try expectEqual(0, probe.screen.selected);
        probe.screen.closed = null;
        try probe.click("rich_prefix");
        try expectEqual(2, probe.screen.selected);
        try expect(probe.recorded("\"P\" underline"));
        try probe.click("tabs.0");
        try probe.click("rich_suffix");
        try expectEqual(2, probe.screen.selected);
        try expectEqual(3, probe.screen.changes);
        try expectEqual(null, probe.screen.closed);
    }
}

const PIN_MENU: []const Menu.Item = &.{.{ .label = "Pin tab", .tag = "pin_tab" }};

fn expect_no_tab_action(probe: *const Probe) !void {
    try expectEqual(0, probe.screen.selected);
    try expectEqual(0, probe.screen.changes);
    try expectEqual(null, probe.screen.closed);
}

// no reference test: git grep -n 'tab strip\|tabs' a0301b53d -- src/ui finds only the tab stops
// of src/ui/tab.odin, no tab strip widget.
test "ymui tabs: tab menus isolate selection and Close at both densities" {
    for ([_]f32{ 1, 2 }) |density| {
        var probe: Probe = try .init(PIXELS.with_density(density));
        defer probe.deinit();
        probe.screen.options.menus = &.{ &.{}, PIN_MENU, PIN_MENU };
        try probe.settle();
        try probe.context_press((try probe.box("tabs.0")).center());
        try expect(probe.ctx.find_tag("pin_tab") == null);
        try probe.context_press((try probe.box("tabs.1")).center());
        try expect(probe.ctx.find_tag("pin_tab") == null);
        const close = (try probe.box("tabs.2.close")).center();
        const tab = (try probe.box("tabs.2")).center();
        try probe.context_press(tab);
        const pin = try probe.box("pin_tab");
        try expect(pin.x >= tab.x);
        try expect(pin.y >= tab.y);
        try expect_no_tab_action(&probe);
        try probe.click("pin_tab");
        try expectEqual(Tabs.MenuPick{ .tab = 2, .item = 0 }, probe.screen.menu_pick.?);
        try expect_no_tab_action(&probe);
        try expect(probe.ctx.find_tag("pin_tab") == null);
        try expectEqual(probe.ctx.find_tag("tabs").?, probe.ctx.focus);

        probe.screen.menu_pick = null;
        const face = try probe.box("tabs.2");
        try probe.context_press(.{ .x = tab.x, .y = face.y + face.height - 1 });
        try expect(close.y < (try probe.box("pin_tab")).y);
        try probe.testing.click(close);
        try probe.settle();
        try expect(probe.ctx.find_tag("pin_tab") == null);
        try expectEqual(null, probe.screen.menu_pick);
        try expect_no_tab_action(&probe);
        try probe.click("tabs.2.close");
        try expectEqual(@as(?u32, 2), probe.screen.closed);
    }
}

// no reference test: git grep -n 'tab strip\|tabs' a0301b53d -- src/ui finds only the tab stops
// of src/ui/tab.odin, no tab strip widget.
test "ymui tabs: keyboard opens the focused tab menu and restores strip focus" {
    var probe: Probe = try .init(PIXELS);
    defer probe.deinit();
    probe.screen.options.menus = &.{ PIN_MENU, &.{}, PIN_MENU };
    try probe.settle();
    try probe.key(.tab);
    try probe.testing.press_key(.f10, .{ .shift = true });
    try probe.settle();
    try expect(probe.ctx.find_tag("pin_tab") != null);
    try probe.key(.escape);
    try expect(probe.ctx.find_tag("pin_tab") == null);
    try expectEqual(probe.ctx.find_tag("tabs").?, probe.ctx.focus);
    try expectEqual(null, probe.screen.menu_pick);
    try probe.testing.press_key(.f10, .{ .shift = true });
    try probe.settle();
    try probe.key(.enter);
    try expectEqual(Tabs.MenuPick{ .tab = 0, .item = 0 }, probe.screen.menu_pick.?);
    try expect_no_tab_action(&probe);
}

// no reference test: git grep -n 'tab strip\|tabs' a0301b53d -- src/ui finds only the tab stops
// of src/ui/tab.odin, no tab strip widget.
test "ymui tabs: clipped tabs do not open a menu" {
    var probe: Probe = try .init(PIXELS);
    defer probe.deinit();
    probe.screen.options.menus = &.{ &.{}, &.{}, PIN_MENU };
    probe.screen.options.width = .{ .fixed = 80 };
    try probe.settle();
    const point = (try probe.box("tabs.2")).center();
    try expect(!(try probe.box("tabs")).contains(point));
    try probe.context_press(point);
    try expect(probe.ctx.find_tag("pin_tab") == null);
    try expect_no_tab_action(&probe);
}

// no reference test: git grep -n 'tab strip\|tabs' a0301b53d -- src/ui finds only the tab stops
// of src/ui/tab.odin, no tab strip widget.
test "ymui tabs: an entirely disabled strip does not take focus" {
    var probe: Probe = try .init(.cells(24, 6));
    defer probe.deinit();
    probe.screen.options.disabled_items = &.{ true, true, true };
    try probe.settle();
    try probe.key(.tab);
    try expectEqual(.none, probe.ctx.focus);
    try probe.key(.end);
    try expectEqual(0, probe.screen.selected);
}
test "titan tabs: the icon and the count draw in the tab, and a count of 0 shows" {
    for ([_]metrics.Metrics{ .cells(60, 6), PIXELS }) |frame| {
        var probe: Probe = try .init(frame);
        defer probe.deinit();
        const slots = [_]Tabs.Content{ .{ .icon = .search }, .{ .count = 0 }, .{ .count = 42 } };
        probe.screen.options.content = &slots;
        try probe.settle();
        try expect(probe.recorded("icon=search"));
        try expect(probe.recorded("\"0\""));
        try expect(probe.recorded("\"42\""));
    }
}
