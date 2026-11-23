const std = @import("std");
const context = @import("context.zig");
const element = @import("element.zig");
const metrics = @import("metrics.zig");
const renderer = @import("renderer.zig");
const settings = @import("settings_row.zig");
const Testing = @import("testing.zig").Testing;

const Context = context.Context;
const Error = context.Error;
const Id = @import("id.zig").Id;
const gpa = std.testing.allocator;
const expect = std.testing.expect;
const expect_equal = std.testing.expectEqual;
const expect_string = std.testing.expectEqualStrings;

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

    fn frame(probe: *Probe, screen: *Screen) !void {
        _ = try renderer.run_frame(probe.ctx, &probe.testing, screen);
    }

    fn reset_id(probe: *const Probe) ?Id {
        const items = probe.ctx.data.items;
        std.debug.assert(items.len <= probe.ctx.options.elements_max);
        for (items) |data| {
            if (data.semantic != .button) continue;
            if (std.mem.eql(u8, probe.ctx.event_text(data.label), "Reset")) return data.id;
        }
        return null;
    }
};

const Screen = struct {
    page: bool = false,
    dirty: bool = false,
    description: []const u8 = "",
    width: f32,
    width_hint: ?f32 = null,
    extra_control: bool = false,
    row: settings.Row = undefined,
    page_id: Id = .none,

    pub fn run(screen: *Screen, ctx: *Context) Error!void {
        if (screen.page) screen.page_id = try settings.page_column_begin(ctx, @src(), .{});
        defer if (screen.page) settings.page_column_end(ctx);
        if (screen.page) try settings.section_header(ctx, @src(), "General", .{});
        screen.row = try settings.settings_row_begin(ctx, @src(), .{
            .tag = "row",
            .title = "Name",
            .description = screen.description,
            .dirty = screen.dirty,
            .control_width = screen.width_hint,
        });
        defer settings.settings_row_end(ctx);
        _ = try element.box_begin(ctx, @src(), .{
            .width = .{ .fixed = screen.width },
            .height = .{ .fixed = ctx.metrics.line },
            .fill = .surface,
            .tag = "control",
        });
        ctx.close();
        if (screen.extra_control) {
            _ = try element.box_begin(ctx, @src(), .{
                .width = .{ .fixed = ctx.metrics.line },
                .height = .{ .fixed = ctx.metrics.line },
                .fill = .surface,
                .tag = "extra",
            });
            ctx.close();
        }
    }
};

fn has(recorded: []const u8, part: []const u8) !void {
    if (std.mem.find(u8, recorded, part) != null) return;
    std.debug.print("Missing {s} in:\n{s}", .{ part, recorded });
    return error.MissingCommand;
}

fn expect_heading(probe: *const Probe) !void {
    const items = probe.ctx.data.items;
    std.debug.assert(items.len <= probe.ctx.options.elements_max);
    for (items) |data| {
        if (data.semantic != .heading) continue;
        return expect_string("General", probe.ctx.event_text(data.label));
    }
    return error.MissingHeading;
}

test "ymui settings_row: record the centered page, heading and row in cells" {
    var probe: Probe = try .init(.cells(100, 30));
    defer probe.deinit();
    var screen: Screen = .{ .page = true, .width = 12 };
    try probe.settle(&screen);
    const page = probe.ctx.box_of(screen.page_id).?;
    try expect_equal(metrics.Rect{ .x = 5, .y = 0, .width = 90, .height = 12 }, page);
    try expect_heading(&probe);
    const recorded = probe.testing.recorded();
    try has(recorded, "text 8,3 7x1 role=bold color=strong \"General\"");
    try has(recorded, "border 8,4 84x1 color=border kind=hairline radius=none width=0,0,1,0");
    try has(recorded, "text 8,7 4x1 role=ui color=text \"Name\"");
    try has(recorded, "rectangle 80,7 12x1 color=surface radius=none tag=control");
    try has(recorded, "border 8,6 84x3 color=border kind=hairline radius=none width=0,0,0,1");
}

test "ymui settings_row: record the centered page, heading and row in pixels" {
    var probe: Probe = try .init(.pixels(.{ .width = 1000, .height = 260 }, 1));
    defer probe.deinit();
    var screen: Screen = .{ .page = true, .width = 120, .extra_control = true };
    try probe.settle(&screen);
    const page = probe.ctx.box_of(screen.page_id).?;
    try expect_equal(metrics.Rect{ .x = 140, .y = 0, .width = 720, .height = 143 }, page);
    try expect_heading(&probe);
    const recorded = probe.testing.recorded();
    try has(recorded, "text 164,38 56x16 role=bold color=strong \"General\"");
    try has(recorded, "border 164,58 672x1 color=border kind=hairline radius=none width=0,0,1,0");
    try has(recorded, "text 164,79 32x16 role=ui color=text \"Name\"");
    try has(recorded, "rectangle 688,77 120x20 color=surface radius=none tag=control");
    try has(recorded, "rectangle 816,77 20x20 color=surface radius=none tag=extra");
    try has(recorded, "border 164,63 672x48 color=border kind=hairline radius=none width=0,0,0,1");
}

test "ymui settings_row: dirty shows a reset that fires on click and keyboard" {
    var probe: Probe = try .init(.pixels(.{ .width = 400, .height = 150 }, 1));
    defer probe.deinit();
    var screen: Screen = .{ .width = 100 };
    try probe.settle(&screen);
    try expect(probe.reset_id() == null);
    screen.dirty = true;
    try probe.settle(&screen);
    try expect(!screen.row.reset);
    try has(probe.testing.recorded(), "icon=rotate_ccw");
    const id = probe.reset_id() orelse return error.MissingReset;
    const box = probe.ctx.box_of(id).?;
    try expect_equal(@as(f32, 20), box.width);
    try expect_equal(@as(f32, 20), box.height);
    try probe.testing.press_key(.tab, .{});
    try probe.settle(&screen);
    try expect_equal(id, probe.ctx.focus);
    try expect(probe.ctx.tabs.visible);
    try probe.testing.press_key(.enter, .{});
    try probe.frame(&screen);
    try expect(screen.row.reset);
    try probe.frame(&screen);
    try expect(!screen.row.reset);
    try probe.testing.click(box.center());
    try probe.frame(&screen);
    try expect(screen.row.reset);
    screen.dirty = false;
    try probe.settle(&screen);
    try expect(!screen.row.reset);
    try expect(probe.reset_id() == null);
    try expect(std.mem.find(u8, probe.testing.recorded(), "icon=rotate_ccw") == null);
}

test "ymui settings_row: explicit width stacks only above the limit and wraps the note" {
    var probe: Probe = try .init(.pixels(.{ .width = 400, .height = 200 }, 1));
    defer probe.deinit();
    var screen: Screen = .{
        .width = 215,
        .width_hint = 215,
        .description = "One short phrase then another phrase that wraps.",
    };
    try probe.settle(&screen);
    try expect(!screen.row.stacked);
    try has(probe.testing.recorded(), "role=small color=muted \"One short phrase then");
    try has(probe.testing.recorded(), "role=small color=muted \"another phrase");
    screen.width = 216;
    screen.width_hint = 216;
    try probe.settle(&screen);
    try expect(!screen.row.stacked);
    screen.width = 217;
    screen.width_hint = 217;
    try probe.settle(&screen);
    try expect(screen.row.stacked);
    try has(probe.testing.recorded(), "rectangle 0,64 217x20 color=surface radius=none");
}

test "ymui settings_row: measure the control without a width hint" {
    var probe: Probe = try .init(.cells(40, 20));
    defer probe.deinit();
    var screen: Screen = .{ .width = 18 };
    try probe.frame(&screen);
    try expect(!screen.row.stacked);
    try probe.settle(&screen);
    try expect(screen.row.stacked);
    try has(probe.testing.recorded(), "rectangle 0,3 18x1 color=surface radius=none");
    probe.testing.frame_metrics = .cells(41, 20);
    try probe.settle(&screen);
    try expect(!screen.row.stacked);
    try has(probe.testing.recorded(), "rectangle 23,1 18x1 color=surface radius=none");
}
