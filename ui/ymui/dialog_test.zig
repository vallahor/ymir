//! Check the modal through whole frames, including the layer and Tab order.

const std = @import("std");
const Button = @import("kit/button.zig");
const dialog = @import("kit/dialog.zig");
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
    sheet: ?dialog.Edge = null,
    alert: bool = false,
    locked: bool = false,
    nested: bool = false,
    inner_open: bool = false,
    inner_closed: ?dialog.CloseCause = null,
    options: dialog.Dialog = dialog.Dialog.new().tag("dialog").title("Confirm"),
    closed: ?dialog.CloseCause = null,
    page_presses: u32 = 0,

    pub fn run(model: *Model, ctx: *context.Context) context.Error!void {
        _ = try element.box_begin(ctx, @src(), .{ .direction = .column });
        defer element.box_end(ctx);
        if (try Button.wide(ctx, @src(), "Open", .{ .tag = "opener" })) model.open = true;
        if (try Button.wide(ctx, @src(), "Other", .{ .tag = "other" })) {
            model.page_presses += 1;
        }
        if (model.alert) {
            const cause = try dialog.AlertDialog.new("This cannot be undone.")
                .dialog(model.options)
                .action("Discard", "discard")
                .cancel("Cancel", "cancel")
                .destructive(true)
                .prevent_close(model.locked)
                .show(ctx, @src(), &model.open);
            if (cause) |closed| model.closed = closed;
            return;
        }
        const frame = if (model.sheet) |edge|
            model.options.sheet(.{ .edge = edge })
        else
            model.options;
        const result = try frame.begin(ctx, @src(), &model.open);
        if (result.closed) |cause| model.closed = cause;
        if (result.card == null) return;
        defer frame.end(ctx);
        _ = try Button.wide(ctx, @src(), "First", .{ .tag = "first" });
        _ = try Button.wide(ctx, @src(), "Disabled", .{ .disabled = true });
        _ = try Button.wide(ctx, @src(), "Last", .{ .tag = "last" });
        if (!model.nested) return;
        if (try Button.wide(ctx, @src(), "Nested", .{ .tag = "nested_opener" })) {
            model.inner_open = true;
        }
        const nested = dialog.Dialog.new()
            .tag("nested_dialog")
            .title("Nested")
            .width(20 * ctx.metrics.line);
        const inner = try nested.begin(ctx, @src(), &model.inner_open);
        if (inner.closed) |cause| model.inner_closed = cause;
        if (inner.card != null) {
            defer nested.end(ctx);
            _ = try Button.wide(ctx, @src(), "Inside", .{ .tag = "inner_stop" });
        }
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

test "ymui dialog: inset panel leaves an equal scrim on each edge" {
    var probe: Probe = try .init(pixels);
    defer probe.deinit();
    probe.model.options = probe.model.options.inset(.xxxl);
    probe.model.open = true;
    try probe.settle();
    const card = probe.ctx.find_tag("dialog") orelse return error.TagNotFound;
    const box = probe.ctx.box_of(card) orelse return error.BoxNotFound;
    try equal(32, box.x);
    try equal(box.x, box.y);
    try equal(box.x, pixels.size.width - box.x - box.width);
    try equal(box.x, pixels.size.height - box.y - box.height);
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

// no reference test: the reference ymui has no dialog widget:
//   git ls-tree -r --name-only a0301b53d src/ymui | grep -i dialog finds no file.
test "ymui dialog: dismiss options are independent and caller close restores focus" {
    var probe: Probe = try .init(cells);
    defer probe.deinit();
    probe.model.options = probe.model.options.close_on_escape(false);
    try probe.settle();
    try probe.click("opener");
    try probe.key(.tab, .{ .shift = true });
    try probe.focus_is("last");
    try probe.key(.escape, .{});
    try expect(probe.model.open);
    try probe.focus_is("last");
    try probe.click("other");
    try equal(dialog.CloseCause.outside_press, probe.model.closed.?);
    probe.model.options = probe.model.options.close_on_escape(true).close_on_outside_press(false);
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

test "ymui dialog: sheets span each edge and keep their focus trap" {
    for ([_]metrics.Metrics{ cells, pixels }) |frame| {
        for ([_]dialog.Edge{ .left, .right, .top, .bottom }) |edge| {
            var probe: Probe = try .init(frame);
            defer probe.deinit();
            probe.model.sheet = edge;
            try probe.settle();
            try probe.click("opener");
            const card = probe.ctx.find_tag("dialog") orelse return error.TagNotFound;
            const box = probe.ctx.box_of(card) orelse return error.BoxNotFound;
            switch (edge) {
                .left, .right => {
                    try equal(@round(frame.size.width * 0.4), box.width);
                    try equal(frame.size.height, box.height);
                    try equal(if (edge == .left) 0 else frame.size.width - box.width, box.x);
                    try equal(0, box.y);
                },
                .top, .bottom => {
                    try equal(@round(frame.size.height * 0.4), box.height);
                    try equal(frame.size.width, box.width);
                    try equal(if (edge == .top) 0 else frame.size.height - box.height, box.y);
                    try equal(0, box.x);
                },
            }
            try expect(std.mem.find(u8, probe.ui.recorded(), "radius=none tag=dialog") != null);
            try probe.key(.tab, .{ .shift = true });
            try probe.focus_is("last");
            try probe.key(.tab, .{});
            try probe.focus_is("first");
            try probe.key(.escape, .{});
            try probe.focus_is("opener");
        }
    }
}

test "ymui dialog: alert reports the default action and cancel and can prevent dismissal" {
    var probe: Probe = try .init(pixels);
    defer probe.deinit();
    probe.model.alert = true;
    probe.model.locked = true;
    try probe.settle();
    try probe.click("opener");
    try equal(null, probe.ctx.find_tag("cancel"));
    try probe.key(.escape, .{});
    try expect(probe.model.open);
    try probe.click("other");
    try expect(probe.model.open);
    try probe.key(.enter, .{});
    try equal(dialog.CloseCause.action, probe.model.closed.?);
    try probe.focus_is("opener");
    probe.model.locked = false;
    try probe.click("opener");
    try probe.key(.tab, .{});
    try probe.focus_is("cancel");
    try probe.key(.enter, .{});
    try equal(dialog.CloseCause.cancel, probe.model.closed.?);
    try probe.focus_is("opener");
}

test "ymui dialog: a nested modal traps Tab and restores focus in reverse order" {
    var probe: Probe = try .init(cells);
    defer probe.deinit();
    probe.model.nested = true;
    try probe.settle();
    try probe.click("opener");
    try probe.click("nested_opener");
    try probe.key(.tab, .{});
    try probe.focus_is("inner_stop");
    try probe.key(.tab, .{ .shift = true });
    try probe.focus_is("inner_stop");
    try probe.key(.escape, .{});
    try expect(probe.model.open);
    try equal(dialog.CloseCause.escape, probe.model.inner_closed.?);
    try probe.focus_is("nested_opener");
    try probe.key(.escape, .{});
    try equal(dialog.CloseCause.escape, probe.model.closed.?);
    try probe.focus_is("opener");
}
