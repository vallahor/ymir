const std = @import("std");
const list = @import("list.zig");
const context = @import("context.zig");
const element = @import("element.zig");
const measured = @import("measured_list.zig");
const metrics = @import("metrics.zig");
const event = @import("event.zig");
const Testing = @import("testing.zig").Testing;
const gpa = std.testing.allocator;
const equal = std.testing.expectEqual;
const expect = std.testing.expect;

const ROWS: []const list.Row = &.{
    .{ .kind = .section, .label = "Fruit", .tag = "fruit" },
    .{ .label = "Apple", .tag = "apple" },
    .{ .label = "Apricot", .tag = "apricot", .disabled = true },
    .{ .label = "Banana", .tag = "banana" },
    .{ .label = "Blueberry", .tag = "blueberry" },
    .{ .kind = .section, .label = "Tools", .tag = "tools" },
    .{ .label = "Axe", .tag = "axe" },
    .{ .label = "Drill", .tag = "drill" },
    .{ .label = "Saw", .tag = "saw" },
};

const ACTION_ROWS = action_rows: {
    var rows = ROWS[0..ROWS.len].*;
    rows[1].actions = &.{
        .{ .label = "Pin", .tag = "apple_pin", .icon = .oct_pin },
        .{ .label = "Copy", .tag = "apple_copy", .disabled = true },
    };
    rows[2].actions = &.{.{ .label = "Pin", .tag = "apricot_pin", .icon = .oct_pin }};
    rows[3].actions = &.{.{ .label = "Copy", .tag = "banana_copy" }};
    break :action_rows rows;
};

const Pick = struct { row: u32, action: u8 };

const Screen = struct {
    selection: list.Selection = .{},
    options: list.Options = .{ .tag = "list", .rows = 3, .sticky_headers = true },
    first: u32 = 0,
    end: u32 = 0,
    activated: ?u32 = null,
    picked: ?Pick = null,
    actions: bool = false,
    clip_height: ?f32 = null,

    pub fn run(screen: *Screen, ctx: *context.Context) list.Error!void {
        if (screen.clip_height) |height| {
            _ = try element.box_begin(ctx, @src(), .{
                .direction = .column,
                .width = .grow,
                .height = .{ .fixed = height },
                .clip_y = true,
            });
        }
        defer if (screen.clip_height != null) ctx.close();
        const rows: []const list.Row = if (screen.actions) &ACTION_ROWS else ROWS;
        const window = try list.list_begin(ctx, @src(), rows, &screen.selection, screen.options);
        defer list.list_end(ctx);
        screen.first = window.first;
        screen.end = window.end;
        if (window.result.activated) |row| screen.activated = row;
        for (window.first..window.end) |index| {
            const slot = try list.row_begin(
                ctx,
                &window,
                rows,
                @intCast(index),
                &screen.selection,
                screen.options,
            );
            defer list.row_end(ctx);
            const row = rows[index];
            if (row.kind != .item) continue;
            if (row.actions.len == 0) {
                _ = try element.label(ctx, @src(), row.label, .{ .color = slot.color });
                continue;
            }
            {
                _ = try element.box_begin(ctx, @src(), .{ .width = .grow, .clip_x = true });
                defer ctx.close();
                _ = try element.label(ctx, @src(), row.label, .{ .color = slot.color });
            }
            try list.row_actions(ctx, row, slot);
            if (slot.action) |action| screen.picked = .{ .row = @intCast(index), .action = action };
        }
    }
};

const Probe = struct {
    ctx: *context.Context,
    recorder: Testing,
    screen: Screen = .{},

    fn init(frame: metrics.Metrics) !Probe {
        return .{ .ctx = try .create(gpa, .{}), .recorder = .init(gpa, frame) };
    }

    fn deinit(probe: *Probe) void {
        probe.recorder.deinit();
        probe.ctx.destroy(gpa);
    }

    fn settle(probe: *Probe) !void {
        _ = try probe.recorder.settle(probe.ctx, &probe.screen);
    }

    fn key(probe: *Probe, code: event.KeyCode, mods: event.Modifiers) !void {
        try probe.recorder.press_key(code, mods);
        try probe.settle();
    }

    fn click(probe: *Probe, tag: []const u8, mods: event.Modifiers) !void {
        const position = try Testing.center_of(probe.ctx, tag);
        try probe.recorder.push(.{ .mouse = .{
            .button = .left,
            .position = position,
            .action = .press,
            .mods = mods,
        } });
        try probe.recorder.push(.{ .mouse = .{
            .button = .left,
            .position = position,
            .action = .release,
            .mods = mods,
        } });
        try probe.settle();
    }

    fn box(probe: *const Probe, tag: []const u8) metrics.Rect {
        return probe.ctx.box_of(probe.ctx.find_tag(tag).?).?;
    }

    fn wheel(probe: *Probe, down: f32) !void {
        try probe.recorder.push(.{ .wheel = .{
            .position = probe.box("list").center(),
            .delta = .{ .x = 0, .y = down },
        } });
        try probe.settle();
    }
};

test "ymui list: cells record row slots and a section that stays at the top" {
    var probe: Probe = try .init(.cells(30, 12));
    defer probe.deinit();
    try probe.settle();
    try equal(1, probe.screen.first);
    try equal(4, probe.screen.end);
    try equal(metrics.Rect{ .width = 30, .height = 4 }, probe.box("list"));
    try equal(1, probe.box("apple").y);
    try expect(std.mem.find(u8, probe.recorder.recorded(), "Fruit") != null);
    try probe.wheel(4);
    try equal(4, probe.screen.first);
    try equal(0, probe.box("fruit").y);
    try equal(2, probe.box("tools").y);
    try probe.wheel(1);
    try equal(6, probe.screen.first);
    try equal(0, probe.box("tools").y);
    try equal(1, probe.box("axe").y);
}

const Variable = struct {
    model: measured.Model = .{ .key = key, .measure = measure },

    fn key(_: *measured.Model, index: u32) measured.RowKey {
        return .{ .view_id = @fromBackingInt(1), .row_id = index, .generation = 0 };
    }

    fn measure(_: *measured.Model, index: u32, _: f32) f32 {
        return if (index == 1) 35 else 24;
    }
};

test "ymui list: pixels record unequal rows and reveal the last row" {
    var probe: Probe = try .init(.pixels(.{ .width = 320, .height = 200 }, 1));
    defer probe.deinit();
    var source: Variable = .{};
    var cache: list.Cache = .{};
    probe.screen.options.row_height = 24;
    probe.screen.options.measurement = .{
        .cache = &cache,
        .model = &source.model,
        .width = 240,
        .height = 60,
    };
    try probe.settle();
    try equal(metrics.Rect{ .width = 240, .height = 84 }, probe.box("list"));
    try equal(metrics.Rect{ .y = 24, .width = 240, .height = 35 }, probe.box("apple"));
    try equal(59, probe.box("apricot").y);
    try equal(83, probe.box("banana").y);
    try expect(std.mem.find(u8, probe.recorder.recorded(), "240x84") != null);
    try probe.settle();
    try equal(0, cache.last_measures);
    try probe.key(.tab, .{});
    try probe.key(.end, .{});
    try equal(8, probe.screen.selection.cursor.?);
    try equal(7, probe.screen.first);
    try equal(48, probe.box("saw").y);
}

test "ymui list: navigation, activation, and type-ahead skip disabled rows and headings" {
    var probe: Probe = try .init(.cells(30, 12));
    defer probe.deinit();
    try probe.settle();
    try probe.key(.down, .{});
    try equal(null, probe.screen.selection.cursor);
    try probe.key(.tab, .{});
    const steps = [_]struct { event.KeyCode, u32 }{
        .{ .down, 1 }, .{ .down, 3 },    .{ .up, 1 },   .{ .page_down, 4 },
        .{ .end, 8 },  .{ .page_up, 4 }, .{ .home, 1 }, .{ .up, 1 },
    };
    for (steps) |step| {
        try probe.key(step[0], .{});
        try equal(step[1], probe.screen.selection.cursor.?);
    }
    try probe.key(.enter, .{});
    try equal(1, probe.screen.activated.?);
    try probe.recorder.type_char('B');
    try probe.settle();
    try equal(3, probe.screen.selection.cursor.?);
    try probe.recorder.type_char('l');
    try probe.settle();
    try equal(4, probe.screen.selection.cursor.?);
    probe.recorder.clock_ms += 1000;
    try probe.recorder.type_char('A');
    try probe.settle();
    try equal(6, probe.screen.selection.cursor.?);
    try probe.recorder.type_char('a');
    try probe.settle();
    try equal(1, probe.screen.selection.cursor.?);
    try expect(!probe.screen.selection.contains(2));
    try expect(!probe.screen.selection.contains(5));
}

test "ymui list: Shift selects a range, Ctrl and Super toggle, and disabled clicks do nothing" {
    var probe: Probe = try .init(.cells(30, 12));
    defer probe.deinit();
    probe.screen.options.mode = .multiple;
    try probe.settle();
    try probe.click("apricot", .{});
    try equal(null, probe.screen.selection.cursor);
    try probe.click("apple", .{});
    try probe.click("banana", .{ .shift = true });
    const selection = &probe.screen.selection;
    try expect(selection.contains(1));
    try expect(!selection.contains(2));
    try expect(selection.contains(3));
    try probe.click("banana", .{ .super = true });
    try expect(!selection.contains(3));
    try probe.click("banana", .{ .ctrl = true });
    try expect(selection.contains(3));
    try probe.key(.down, .{ .ctrl = true });
    try equal(4, selection.cursor.?);
    try expect(!selection.contains(4));
    try probe.recorder.type_char(' ');
    try probe.settle();
    try expect(selection.contains(4));
    try probe.key(.end, .{ .shift = true, .super = true });
    try expect(selection.contains(1));
    try expect(selection.contains(8));
    try expect(!selection.contains(5));
    probe.screen.options.disabled = true;
    try probe.settle();
    const first = probe.screen.first;
    try probe.key(.home, .{});
    try probe.wheel(-10);
    try equal(8, selection.cursor.?);
    try equal(first, probe.screen.first);
}

test "ymui list: trailing actions report separately and leave one roving focus stop" {
    const logical: metrics.Metrics = .pixels(.{ .width = 320, .height = 200 }, 1);
    for ([_]f32{ 1, 2 }) |density| {
        var probe = try Probe.init(logical.with_density(density));
        defer probe.deinit();
        probe.screen.actions = true;
        try probe.settle();
        try probe.key(.tab, .{});
        const list_id = probe.ctx.find_tag("list").?;
        try equal(list_id, probe.ctx.focus);
        try probe.key(.down, .{});
        try probe.key(.down, .{});
        try equal(3, probe.screen.selection.cursor.?);
        const row = probe.box("apple");
        const pin = probe.box("apple_pin");
        const copy = probe.box("apple_copy");
        try equal(row.y, pin.y);
        try equal(row.height, pin.height);
        try equal(copy.x - 2, pin.x + pin.width);
        try equal(row.x + row.width - 4, copy.x + copy.width);
        try probe.click("apple_pin", .{ .shift = true });
        try equal(Pick{ .row = 1, .action = 0 }, probe.screen.picked.?);
        probe.screen.picked = null;
        try probe.click("apple_copy", .{});
        try equal(null, probe.screen.picked);
        try probe.click("apricot_pin", .{});
        try equal(null, probe.screen.picked);
        try equal(3, probe.screen.selection.cursor.?);
        try expect(probe.screen.selection.contains(3));
        try expect(!probe.screen.selection.contains(1));
        try equal(list_id, probe.ctx.focus);
        try probe.key(.tab, .{});
        try equal(list_id, probe.ctx.focus);
        try probe.key(.enter, .{});
        try equal(3, probe.screen.activated.?);
        try equal(null, probe.screen.picked);
        try probe.click("apple", .{});
        try equal(1, probe.screen.selection.cursor.?);
    }
}

test "ymui list: a clipped action does not pick or select its row" {
    var probe = try Probe.init(.pixels(.{ .width = 320, .height = 200 }, 1));
    defer probe.deinit();
    probe.screen.actions = true;
    probe.screen.clip_height = 60;
    try probe.settle();
    const target = probe.ctx.target_of(probe.ctx.find_tag("banana_copy").?).?;
    try expect(!target.clip.?.contains(target.box.center()));
    try probe.click("banana_copy", .{});
    try equal(null, probe.screen.picked);
    try equal(null, probe.screen.selection.cursor);
}
