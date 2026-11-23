//! Check the modal through whole frames, including the layer and Tab order.

const std = @import("std");
const dialog = @import("dialog.zig");
const element = @import("element.zig");
const context = @import("context.zig");
const metrics = @import("metrics.zig");
const event = @import("event.zig");
const Testing = @import("testing.zig").Testing;
const expect = std.testing.expect;
const equal = std.testing.expectEqual;
const gpa = std.testing.allocator;
const cells: metrics.Metrics = .cells(50, 16);
const pixels: metrics.Metrics = .pixels(.{ .width = 500, .height = 240 }, 1);

const Model = struct {
    open: bool = false,
    options: dialog.DialogOptions = .{ .tag = "dialog", .title = "Confirm" },
    closed: ?dialog.CloseCause = null,
    page_presses: u32 = 0,

    pub fn run(model: *Model, ctx: *context.Context) context.Error!void {
        _ = try element.box_begin(ctx, @src(), .{ .direction = .column });
        defer element.box_end(ctx);
        if (try element.button(ctx, @src(), "Open", .{ .tag = "opener" })) model.open = true;
        if (try element.button(ctx, @src(), "Other", .{ .tag = "other" })) {
            model.page_presses += 1;
        }
        const result = try dialog.dialog_begin(ctx, @src(), &model.open, model.options);
        if (result.closed) |cause| model.closed = cause;
        if (result.card == null) return;
        defer dialog.dialog_end(ctx);
        _ = try element.button(ctx, @src(), "First", .{ .tag = "first" });
        _ = try element.button(ctx, @src(), "Disabled", .{ .disabled = true });
        _ = try element.button(ctx, @src(), "Last", .{ .tag = "last" });
    }
};

const Probe = struct {
    ctx: *context.Context,
    ui: Testing,
    model: Model = .{},

    fn init(frame: metrics.Metrics) !Probe {
        return .{ .ctx = try .create(gpa, .{}), .ui = .init(gpa, frame) };
    }

    fn deinit(probe: *Probe) void {
        probe.ui.deinit();
        probe.ctx.destroy(gpa);
    }

    fn settle(probe: *Probe) !void {
        _ = try probe.ui.settle(probe.ctx, &probe.model);
    }

    fn click(probe: *Probe, tag: []const u8) !void {
        try probe.ui.click_tag(probe.ctx, tag);
        try probe.settle();
    }

    fn key(probe: *Probe, code: event.KeyCode, mods: event.Modifiers) !void {
        try probe.ui.press_key(code, mods);
        try probe.settle();
    }

    fn focus_is(probe: *Probe, tag: []const u8) !void {
        try equal(probe.ctx.find_tag(tag) orelse return error.TagNotFound, probe.ctx.focus);
    }
};

fn geometry(frame: metrics.Metrics, width: f32, scrim: []const u8) !void {
    var probe: Probe = try .init(frame);
    defer probe.deinit();
    probe.model.open = true;
    try probe.settle();
    const card = probe.ctx.find_tag("dialog") orelse return error.TagNotFound;
    const box = probe.ctx.box_of(card) orelse return error.BoxNotFound;
    try equal(width, box.width);
    try equal(frame.size.width / 2, box.center().x);
    try expect(@abs(frame.size.height / 2 - box.center().y) <= 0.5);
    try expect(std.mem.find(u8, probe.ui.recorded(), scrim) != null);
    try expect(std.mem.find(u8, probe.ui.recorded(), "\"Confirm\"") != null);
}

test "ymui dialog: modal geometry in cells" {
    try geometry(cells, 36, "0,0 50x16 z=20 color=scrim");
}

test "ymui dialog: modal geometry in pixels" {
    try geometry(pixels, 360, "0,0 500x240 z=20 color=scrim");
}

test "ymui dialog: Tab and Shift+Tab wrap and Escape returns focus to the opener" {
    var probe: Probe = try .init(cells);
    defer probe.deinit();
    try probe.settle();
    try probe.click("opener");
    try probe.focus_is("dialog");
    try probe.key(.tab, .{});
    try probe.focus_is("first");
    try probe.key(.tab, .{});
    try probe.focus_is("last");
    try probe.key(.tab, .{});
    try probe.focus_is("first");
    try probe.key(.tab, .{ .shift = true });
    try probe.focus_is("last");
    try probe.key(.escape, .{ .ctrl = true });
    try expect(probe.model.open);
    try probe.key(.escape, .{});
    try equal(dialog.CloseCause.escape, probe.model.closed.?);
    try expect(!probe.model.open);
    try probe.focus_is("opener");
    try probe.key(.tab, .{});
    try probe.focus_is("other");
}

test "ymui dialog: an outside press dismisses without activating the page" {
    var probe: Probe = try .init(pixels);
    defer probe.deinit();
    try probe.settle();
    try probe.click("opener");
    try probe.click("first");
    try expect(probe.model.open);
    try probe.focus_is("first");
    try probe.click("other");
    try equal(dialog.CloseCause.outside_press, probe.model.closed.?);
    try equal(0, probe.model.page_presses);
    try probe.focus_is("opener");
}

test "ymui dialog: dismiss options are independent and caller close restores focus" {
    var probe: Probe = try .init(cells);
    defer probe.deinit();
    probe.model.options.close_on_escape = false;
    try probe.settle();
    try probe.click("opener");
    try probe.key(.tab, .{ .shift = true });
    try probe.focus_is("last");
    try probe.key(.escape, .{});
    try expect(probe.model.open);
    try probe.focus_is("last");
    try probe.click("other");
    try equal(dialog.CloseCause.outside_press, probe.model.closed.?);
    probe.model.options.close_on_escape = true;
    probe.model.options.close_on_outside_press = false;
    try probe.click("opener");
    try probe.key(.tab, .{});
    try probe.click("other");
    try expect(probe.model.open);
    try probe.focus_is("first");
    try probe.key(.escape, .{});
    try equal(dialog.CloseCause.escape, probe.model.closed.?);
    try probe.click("opener");
    probe.model.open = false;
    try probe.settle();
    try equal(dialog.CloseCause.programmatic, probe.model.closed.?);
    try probe.focus_is("opener");
}
