const std = @import("std");
const context = @import("ymui").context;
const metrics = @import("ymui").metrics;
const renderer = @import("ymui").renderer;
const Table = @import("table.zig");
const Testing = @import("ymui").testing.Testing;
const Context = context.Context;
const Error = context.Error;
const equal = std.testing.expectEqual;
const expect = std.testing.expect;
const gpa = std.testing.allocator;

const Probe = struct {
    ctx: *Context,
    testing: Testing,

    fn init(frame_metrics: metrics.Metrics) !Probe {
        return .{ .ctx = try Context.create(gpa, .{}), .testing = .init(gpa, frame_metrics) };
    }

    fn deinit(probe: *Probe) void {
        probe.testing.deinit();
        probe.ctx.destroy(gpa);
    }

    fn settle(probe: *Probe, screen: *Screen) !void {
        _ = try probe.testing.settle(probe.ctx, screen);
    }

    fn box(probe: *Probe, tag: []const u8) !metrics.Rect {
        const id = probe.ctx.find_tag(tag) orelse return error.TagNotFound;
        return probe.ctx.box_of(id) orelse error.BoxNotFound;
    }

    fn has(probe: *Probe, literal: []const u8) bool {
        return std.mem.find(u8, probe.testing.recorded(), literal) != null;
    }

    fn row_paint(probe: *Probe, tag: []const u8, paint: []const u8) bool {
        var lines = std.mem.tokenizeScalar(u8, probe.testing.recorded(), '\n');
        while (lines.next()) |line| {
            if (std.mem.endsWith(u8, line, tag) and std.mem.find(u8, line, paint) != null) {
                return true;
            }
        }
        return false;
    }
};

const Screen = struct {
    options: Table.Options = .{ .caption = "Caption" },
    count: u32 = 2,
    first: u32 = 0,
    end: u32 = 0,
    drawn: u16 = 0,
    fired: ?u32 = null,
    footer: bool = true,

    pub fn run(screen: *Screen, ctx: *Context) Error!void {
        const cell_units = ctx.metrics.unit == .cell;
        const fixed: f32 = if (cell_units) 8 else 64;
        const columns: []const Table.Column = &.{
            .{ .heading = "Fixed", .width = .{ .fixed = fixed } },
            .{ .heading = "Fit", .width = .fit, .alignment = .right },
            .{ .heading = "Grow", .alignment = .center },
            .{ .heading = "Pct", .width = .{ .percent = 0.25 }, .alignment = .right },
        };
        var opts = screen.options;
        opts.width = if (cell_units) 40 else 320;
        opts.tag = "table";
        var table = try Table.table_begin(ctx, @src(), columns, screen.count, opts);
        screen.first = table.first;
        screen.end = table.end;
        screen.drawn = 0;
        for (table.first..table.end) |index| try screen.body(ctx, &table, @intCast(index));
        if (screen.footer) {
            _ = try table.row(ctx, .footer, .{ .tag = "foot" });
            for ([_][]const u8{ "Total", "", "", "10" }) |value| try table.cell(ctx, value, .{});
            table.row_end(ctx);
        }
        try table.table_end(ctx);
    }

    fn body(screen: *Screen, ctx: *Context, table: *Table, index: u32) Error!void {
        var label: [32]u8 = undefined;
        const text = std.mem.print(&label, "{d}", .{index}) catch unreachable;
        const tag = switch (index) {
            0 => "row_0",
            1 => "row_1",
            else => "",
        };
        if (try table.row(ctx, .{ .body = index }, .{ .tag = tag })) screen.fired = index;
        if (index == 0) {
            try table.cell(ctx, "A", .{ .tag = "fixed", .text_tag = "left" });
            try table.cell(ctx, "R", .{ .tag = "fit", .text_tag = "right" });
            try table.cell(ctx, "C", .{ .tag = "grow", .text_tag = "center" });
            try table.cell(ctx, "Z", .{ .tag = "pct", .text_tag = "last" });
        } else if (index == 1) {
            try table.cell(ctx, "éééééééé", .{ .text_tag = "clip" });
            try table.cell(ctx, "longer", .{});
            try table.cell(ctx, "Up\r\nDown", .{});
            try table.cell(ctx, "2", .{});
        } else {
            try table.cell(ctx, text, .{});
            for (0..3) |_| try table.cell(ctx, "", .{});
        }
        table.row_end(ctx);
        screen.drawn += 1;
    }
};

test "ymui table: cells record the head, body, aligned widths, clipping and footer" {
    var probe: Probe = try .init(.cells(40, 12));
    defer probe.deinit();
    var screen: Screen = .{};
    try probe.settle(&screen);
    try equal(8, (try probe.box("fixed")).width);
    try equal(8, (try probe.box("fit")).width);
    try equal(13, (try probe.box("grow")).width);
    try equal(9, (try probe.box("pct")).width);
    try equal(2, (try probe.box("left")).x);
    try equal(15, (try probe.box("right")).x);
    try equal(23, (try probe.box("center")).x);
    try equal(37, (try probe.box("last")).x);
    try equal(4, (try probe.box("foot")).y);
    try expect(probe.has("\"Fixed\""));
    try expect(probe.has("\"ééééé…\" tag=clip"));
    try expect(probe.has("\"Up  Down\""));
    try expect(probe.has("\"Caption\""));
    try expect(probe.row_paint("tag=row_1", "color=surface"));
}

test "ymui table: pixels record widths and positions without a border" {
    var probe: Probe = try .init(.pixels(.{ .width = 320, .height = 180 }, 1));
    defer probe.deinit();
    var screen: Screen = .{ .options = .{ .variant = .borderless, .caption = "Caption" } };
    try probe.settle(&screen);
    try equal(64, (try probe.box("fixed")).width);
    try equal(56, (try probe.box("fit")).width);
    try equal(120, (try probe.box("grow")).width);
    try equal(80, (try probe.box("pct")).width);
    try equal(4, (try probe.box("left")).x);
    try equal(108, (try probe.box("right")).x);
    try equal(176, (try probe.box("center")).x);
    try equal(308, (try probe.box("last")).x);
    try equal(66, (try probe.box("foot")).y);
    try expect(probe.has("\"éééééé…\" tag=clip"));
    try expect(probe.has("\"Caption\""));
    try expect(!probe.has("border "));
}

test "ymui table: hover, click, keyboard focus and disabled rows" {
    var probe: Probe = try .init(.pixels(.{ .width = 320, .height = 180 }, 1));
    defer probe.deinit();
    var screen: Screen = .{ .options = .{ .selectable = true } };
    try probe.settle(&screen);
    try probe.testing.move_to(probe.ctx, "row_0");
    try probe.settle(&screen);
    try expect(probe.row_paint("tag=row_0", "color=hover"));
    try probe.testing.click_tag(probe.ctx, "row_1");
    _ = try renderer.run_frame(probe.ctx, &probe.testing, &screen);
    try equal(1, screen.fired.?);
    try expect(probe.row_paint("tag=row_1", "color=selection"));
    screen.options.selected = 1;
    try probe.settle(&screen);
    try expect(probe.row_paint("tag=row_1", "color=selection"));
    try probe.testing.press_key(.tab, .{});
    try probe.settle(&screen);
    try expect(probe.row_paint("tag=row_0", "color=focus"));
    screen.fired = null;
    try probe.testing.press_key(.enter, .{});
    try probe.settle(&screen);
    try equal(0, screen.fired.?);
    screen.options.disabled = true;
    screen.fired = null;
    try probe.settle(&screen);
    try probe.testing.click_tag(probe.ctx, "row_1");
    try probe.testing.press_key(.enter, .{});
    try probe.settle(&screen);
    try equal(null, screen.fired);
    try expect(!probe.row_paint("tag=row_0", "color=focus"));
}

test "ymui table: wheel moves the virtual body without moving the footer" {
    var probe: Probe = try .init(.cells(40, 12));
    defer probe.deinit();
    var screen: Screen = .{ .count = 1000, .options = .{ .visible_rows = 3 } };
    try probe.settle(&screen);
    try equal(0, screen.first);
    try equal(3, screen.end);
    try equal(3, screen.drawn);
    const footer = try probe.box("foot");
    const at = (try probe.box("row_1")).center();
    try probe.testing.push(.{ .wheel = .{ .position = at, .delta = .{ .x = 0, .y = 1e10 } } });
    try probe.settle(&screen);
    try equal(997, screen.first);
    try equal(1000, screen.end);
    try equal(3, screen.drawn);
    try equal(footer, try probe.box("foot"));
    try expect(probe.ctx.find_tag("row_1") == null);
    try expect(probe.has("\"999\""));
}

const Maximum = struct {
    pub fn run(_: Maximum, ctx: *Context) Error!void {
        const columns: [Table.COLUMNS_MAX]Table.Column = @splat(.{});
        var table = try Table.table_begin(ctx, @src(), &columns, 1000, .{
            .head = false,
            .visible_rows = Table.ROWS_VISIBLE_MAX,
            .tag = "max",
        });
        for (table.first..table.end) |index| {
            _ = try table.row(ctx, .{ .body = @intCast(index) }, .{});
            for (0..Table.COLUMNS_MAX) |_| try table.cell(ctx, "1", .{});
            table.row_end(ctx);
        }
        try table.table_end(ctx);
    }
};

test "ymui table: the maximum column and window counts fit in one frame" {
    var probe: Probe = try .init(.cells(320, 32));
    defer probe.deinit();
    _ = try probe.testing.settle(probe.ctx, Maximum{});
    try equal(Table.ROWS_VISIBLE_MAX + 2, (try probe.box("max")).height);
}

test "ymui table: virtual pixel table reserves right gutter clear of vertical scrollbar" {
    var probe: Probe = try .init(.pixels(.{ .width = 360, .height = 240 }, 1));
    defer probe.deinit();
    var screen: Screen = .{
        .count = 40,
        .options = .{ .visible_rows = 4, .variant = .borderless },
    };
    try probe.settle(&screen);
    const tbl = try probe.box("table");
    const thumb = try probe.box("vbar_thumb");
    const last_col = try probe.box("pct");
    const last_text = try probe.box("last");
    // Grab hit box starts 3 logical px left of the thumb (VBAR_W=12, thumb=6, inset=3).
    const grab_left = thumb.x - 3;
    try expect(thumb.x + thumb.width <= tbl.x + tbl.width);
    try expect(last_col.x + last_col.width <= grab_left);
    try expect(last_text.x + last_text.width <= grab_left);
}
