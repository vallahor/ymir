//! The select and the combobox through whole frames: opening, the list keys, type-ahead,
//! picking, closing with Escape or a press outside, disabled, the ring after Tab only, the
//! filter of a combobox, the row limit, and the geometry in cells and pixels.

const std = @import("std");
const Button = @import("kit/button.zig");
const metrics = @import("metrics.zig");
const context = @import("context.zig");
const component = @import("component.zig");
const element = @import("element.zig");
const Select = @import("kit/select.zig");
const text_input = @import("kit/text_field.zig");
const Id = @import("id.zig").Id;
const Testing = @import("testing.zig").Testing;

const Context = context.Context;
const Error = context.Error;
const Metrics = metrics.Metrics;
const KeyCode = @import("event.zig").KeyCode;
const gpa = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const pixels: Metrics = .pixels(.{ .width = 320, .height = 400 }, 1);
const fruits: []const []const u8 = &.{ "Apple", "Banana", "Blueberry", "Cherry", "Mango" };

const Screen = struct {
    selected: *u32,
    changes: *u32,
    items: []const []const u8,
    filter: ?*text_input.TextBuffer,
    options: Select.Options,
    group_options: ?Select.Options,
    /// A button after the select: a second tab stop.
    next: bool,

    pub fn run(screen: Screen, ctx: *Context) Error!void {
        _ = try component.column_begin(ctx, @src(), .{});
        const selected = screen.selected;
        var select = Select.new(selected, screen.items).with(screen.group_options orelse
            screen.options);
        if (screen.filter) |filter| select = select.filter(filter);
        const changed = (try select.show(ctx, @src())).changed;
        if (changed) screen.changes.* += 1;
        if (screen.next) _ = try Button.wide(ctx, @src(), "next", .{ .tag = "next" });
        component.column_end(ctx);
    }
};

const Probe = struct {
    ctx: *Context,
    t: Testing,
    selected: u32 = 0,
    changes: u32 = 0,
    items: []const []const u8 = fruits,
    filter_bytes: [32]u8 = undefined,
    filter: text_input.TextBuffer = .{ .bytes = &.{} },
    combo: bool = false,
    next: bool = false,
    options: Select.Options = .{ .tag = "sel" },
    group_options: ?Select.Options = null,

    fn init(frame_metrics: Metrics) !Probe {
        return .{ .ctx = try Context.create(gpa, .{}), .t = .init(gpa, frame_metrics) };
    }

    fn deinit(probe: *Probe) void {
        probe.t.deinit();
        probe.ctx.destroy(gpa);
    }

    fn settle(probe: *Probe) !void {
        probe.filter.bytes = &probe.filter_bytes;
        const screen: Screen = .{
            .selected = &probe.selected,
            .changes = &probe.changes,
            .items = probe.items,
            .filter = if (probe.combo) &probe.filter else null,
            .options = probe.options,
            .group_options = probe.group_options,
            .next = probe.next,
        };
        _ = try probe.t.settle(probe.ctx, screen);
    }

    fn key(probe: *Probe, code: KeyCode) !void {
        try probe.t.press_key(code, .{});
        try probe.settle();
    }

    fn click(probe: *Probe, tag: []const u8) !void {
        try probe.t.click_tag(probe.ctx, tag);
        try probe.settle();
    }

    fn has(probe: *Probe, tag: []const u8) bool {
        return probe.ctx.find_tag(tag) != null;
    }

    fn id_of(probe: *Probe, tag: []const u8) !Id {
        return probe.ctx.find_tag(tag) orelse error.TagNotFound;
    }

    fn recorded_has(probe: *Probe, part: []const u8) bool {
        return std.mem.indexOf(u8, probe.t.recorded(), part) != null;
    }
};

test "ymui select: a click opens the list, a click on a row picks it and closes the list" {
    var probe: Probe = try .init(.cells(40, 12));
    defer probe.deinit();
    try probe.settle();
    try expect(!probe.has("sel.list"));
    try probe.click("sel");
    try expect(probe.has("sel.list"));
    try expect(!probe.recorded_has("underline"));
    try probe.click("sel.3");
    try expect(!probe.has("sel.list"));
    try expectEqual(3, probe.selected);
    try expectEqual(1, probe.changes);
    try expectEqual(try probe.id_of("sel"), probe.ctx.focus);
    // A second click on the field closes an open list.
    try probe.click("sel");
    try probe.click("sel");
    try expect(!probe.has("sel.list"));
    try expectEqual(3, probe.selected);
}

test "ymui select: Enter, Space and Down open; the arrows, Home and End move; Enter picks" {
    var probe: Probe = try .init(.cells(40, 12));
    defer probe.deinit();
    try probe.settle();
    try probe.key(.tab);
    try expectEqual(try probe.id_of("sel"), probe.ctx.focus);
    try probe.key(.enter);
    try expect(probe.has("sel.list"));
    try probe.key(.down);
    try probe.key(.down);
    try probe.key(.up);
    try probe.key(.enter);
    try expect(!probe.has("sel.list"));
    try expectEqual(1, probe.selected);
    try probe.t.type_char(' ');
    try probe.settle();
    try expect(probe.has("sel.list"));
    try probe.key(.end);
    try probe.t.type_char(' ');
    try probe.settle();
    try expectEqual(4, probe.selected);
    try probe.key(.down);
    try expect(probe.has("sel.list"));
    try probe.key(.home);
    try probe.key(.up);
    try probe.key(.enter);
    try expectEqual(0, probe.selected);
    try expectEqual(3, probe.changes);
}

test "ymui select: a letter jumps to the next item that starts with it" {
    var probe: Probe = try .init(.cells(40, 12));
    defer probe.deinit();
    try probe.settle();
    try probe.click("sel");
    try probe.t.type_char('b');
    try probe.settle();
    try probe.t.type_char('B');
    try probe.settle();
    try probe.key(.enter);
    try expectEqual(2, probe.selected);
    try probe.click("sel");
    try probe.t.type_char('b');
    try probe.settle();
    try probe.key(.enter);
    try expectEqual(1, probe.selected);
    const rows = [_]u32{ 0, 1, 2 };
    try expectEqual(null, Select.type_ahead(fruits, &rows, 0, 'z'));
}

test "ymui select: Escape and a press outside close the list; the focus stays on the field" {
    var probe: Probe = try .init(.cells(40, 12));
    defer probe.deinit();
    try probe.settle();
    try probe.click("sel");
    try probe.key(.down);
    try probe.key(.escape);
    try expect(!probe.has("sel.list"));
    try expectEqual(try probe.id_of("sel"), probe.ctx.focus);
    try expectEqual(0, probe.selected);
    try probe.click("sel");
    try expect(probe.has("sel.list"));
    try probe.t.click(.{ .x = 39, .y = 11 });
    try probe.settle();
    try expect(!probe.has("sel.list"));
    try expectEqual(try probe.id_of("sel"), probe.ctx.focus);
    try expectEqual(0, probe.changes);
}

test "ymui select: Tab away closes the list" {
    var probe: Probe = try .init(.cells(40, 12));
    defer probe.deinit();
    probe.next = true;
    try probe.settle();
    try probe.key(.tab);
    try probe.key(.enter);
    try expect(probe.has("sel.list"));
    try probe.key(.tab);
    try expectEqual(try probe.id_of("next"), probe.ctx.focus);
    try expect(!probe.has("sel.list"));
}

test "ymui select: a disabled select takes no click, no key and no tab stop" {
    var probe: Probe = try .init(.cells(40, 12));
    defer probe.deinit();
    probe.options.disabled = true;
    try probe.settle();
    try probe.click("sel");
    try expect(!probe.has("sel.list"));
    try probe.key(.tab);
    try probe.key(.enter);
    try expect(!probe.has("sel.list"));
    try expectEqual(Id.none, probe.ctx.focus);
    try expect(probe.recorded_has("color=faint \"Apple\""));
}

test "ymui select: the ring shows after Tab only" {
    var probe: Probe = try .init(pixels);
    defer probe.deinit();
    try probe.settle();
    try probe.click("sel");
    try probe.key(.escape);
    try expect(!probe.recorded_has("color=focus"));
    try probe.key(.tab);
    try probe.key(.tab);
    try expectEqual(try probe.id_of("sel"), probe.ctx.focus);
    try expect(probe.recorded_has("color=focus"));
}

test "ymui select: a value out of range shows the placeholder; the list shows 256 rows at most" {
    var many: [300][]const u8 = undefined;
    var names: [300][8]u8 = undefined;
    for (&many, &names, 0..) |*item, *name, index| {
        item.* = std.mem.print(name, "i{d}", .{index}) catch unreachable;
    }
    var probe: Probe = try .init(.cells(40, 20));
    defer probe.deinit();
    probe.items = &many;
    probe.selected = 400;
    probe.options.placeholder = "Pick";
    try probe.settle();
    try expect(probe.recorded_has("color=muted \"Pick\""));
    try probe.click("sel");
    // 12 rows show; the list scrolls.
    try expect(probe.has("sel.11"));
    try expect(!probe.has("sel.12"));
    try probe.key(.end);
    try expect(probe.has("sel.255"));
    try expect(!probe.has("sel.256"));
    try probe.key(.down);
    try probe.key(.enter);
    try expectEqual(255, probe.selected);
}

test "ymui select: the combobox filter keeps the matches in order; Enter picks a match" {
    var probe: Probe = try .init(.cells(40, 12));
    defer probe.deinit();
    probe.combo = true;
    try probe.settle();
    try probe.click("sel");
    try expect(probe.has("sel.list"));
    try expectEqual(try probe.id_of("sel.filter"), probe.ctx.focus);
    // An empty filter shows every item.
    const all = [_][]const u8{ "sel.0", "sel.1", "sel.2", "sel.3", "sel.4" };
    for (all) |tag| try expect(probe.has(tag));
    try probe.t.write_text("AN");
    try probe.settle();
    try expect(!probe.has("sel.0"));
    try expect(probe.has("sel.1"));
    try expect(!probe.has("sel.2"));
    try expect(probe.has("sel.4"));
    try probe.key(.down);
    try probe.key(.enter);
    try expectEqual(4, probe.selected);
    try expect(!probe.has("sel.list"));
    try expectEqual(try probe.id_of("sel"), probe.ctx.focus);
    // The list opens again with an empty filter.
    try probe.click("sel");
    try expectEqual(0, probe.filter.len);
    try expect(probe.has("sel.0"));
    try probe.key(.escape);
    try expect(!probe.has("sel.list"));
}

test "ymui select: a grouped select can skip disabled matches without a search input" {
    var probe: Probe = try .init(pixels);
    defer probe.deinit();
    var disabled: Select.ChoiceSet = .empty;
    disabled.set(1);
    var grouped = probe.options;
    grouped.disabled_items = disabled;
    grouped.groups = &.{.{ .first = 1, .title = "Other fruits" }};
    grouped.empty_label = "No fruit";
    probe.group_options = grouped;
    try probe.settle();
    try probe.click("sel");
    try expect(!probe.has("sel.filter"));
    try expect(probe.recorded_has("\"Other fruits\""));
    try probe.t.type_char('b');
    try probe.t.press_key(.enter, .{});
    try probe.settle();
    try expectEqual(2, probe.selected);
    try expectEqual(1, probe.changes);
    try expect(!probe.has("sel.list"));
    try expectEqual(try probe.id_of("sel"), probe.ctx.focus);

    probe.items = &.{};
    probe.group_options.?.groups = &.{};
    try probe.settle();
    try probe.click("sel");
    try expect(probe.has("sel.empty"));
    try expect(probe.recorded_has("\"No fruit\""));
    try probe.key(.enter);
    try expectEqual(2, probe.selected);
    try expect(probe.has("sel.list"));
    try probe.key(.escape);
    try expect(!probe.has("sel.list"));
    try expectEqual(try probe.id_of("sel"), probe.ctx.focus);
}

test "ymui select: a match is every query letter in order, ignoring case" {
    try expect(Select.matches("Blueberry", ""));
    try expect(Select.matches("Blueberry", "bry"));
    try expect(Select.matches("Blueberry", "BLUE"));
    try expect(!Select.matches("Blueberry", "yb"));
    try expect(!Select.matches("Fig", "figs"));
}

test "ymui select: the geometry in cells" {
    var probe: Probe = try .init(.cells(40, 12));
    defer probe.deinit();
    try probe.settle();
    try probe.click("sel");
    const field = probe.ctx.box_of(try probe.id_of("sel")).?;
    const list = probe.ctx.box_of(try probe.id_of("sel.list")).?;
    try expectEqual(20, field.width);
    try expectEqual(1, field.height);
    try expectEqual(field.x, list.x);
    try expectEqual(field.y + field.height, list.y);
    try expect(list.width >= field.width);
    try expect(probe.recorded_has("\"▾\""));
}

test "ymui select: the geometry in pixels" {
    var probe: Probe = try .init(pixels);
    defer probe.deinit();
    try probe.settle();
    try probe.click("sel");
    const field = probe.ctx.box_of(try probe.id_of("sel")).?;
    const list = probe.ctx.box_of(try probe.id_of("sel.list")).?;
    const row = probe.ctx.box_of(try probe.id_of("sel.0")).?;
    try expectEqual(150, field.width);
    try expectEqual(28, field.height);
    try expectEqual(field.y + field.height, list.y);
    try expect(list.width >= 150);
    // A row is one line and two xs paddings.
    try expectEqual(24, row.height);
    try expect(probe.recorded_has("color=raised radius=round tag=sel.list"));
    try expect(probe.recorded_has("color=selection radius=round tag=sel.0"));
}

test "ymui select: value_label, value_color, tab_navigates, full_width, and part tags" {
    var probe: Probe = try .init(pixels);
    defer probe.deinit();
    probe.options.value_label = "Custom (warn)";
    probe.options.value_color = .warning;
    probe.options.tab_navigates = true;
    probe.options.full_width = true;
    try probe.settle();
    try expect(probe.recorded_has("color=warning \"Custom (warn)\" tag=sel.value"));
    try expect(probe.has("sel.chevron"));
    try probe.click("sel");
    try expect(probe.has("sel.list"));
    // Tab moves the highlight inside the open list when tab_navigates is true.
    try probe.key(.tab);
    try probe.key(.enter);
    try expect(!probe.has("sel.list"));
    try expectEqual(1, probe.selected);
}
