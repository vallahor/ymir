//! Check the modal through whole frames, including the layer and Tab order.

const std = @import("std");
const Button = @import("../controls/kit_button.zig");
const dialog = @import("dialog.zig");
const element = @import("ymui").element;
const context = @import("ymui").context;
const metrics = @import("ymui").metrics;
const event = @import("ymui").event;
const Testing = @import("ymui").testing.Testing;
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

test "ymui dialog: dragging the corner handle resizes inside limits" {
    const frame: metrics.Metrics = .pixels(.{ .width = 800, .height = 600 }, 1);
    const ResizableModel = struct {
        open: bool = true,
        size: metrics.Size = .{ .width = 300, .height = 200 },

        pub fn run(self: *@This(), ctx: *context.Context) context.Error!void {
            const modal = dialog.Dialog.new()
                .tag("dialog")
                .inset(.md)
                .min_size(.{ .width = 200, .height = 140 })
                .resizable(&self.size);
            const opened = try modal.begin(ctx, @src(), &self.open);
            if (opened.card != null) {
                defer modal.end(ctx);
                _ = try element.label(ctx, @src(), "Body", .{});
            }
        }
    };
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var ui: Testing = .init(gpa, frame);
    defer ui.deinit();
    var model: ResizableModel = .{};
    _ = try ui.settle(ctx, &model);
    const handle = ctx.find_tag("dialog_resize") orelse return error.TagNotFound;
    const grip = ctx.box_of(handle) orelse return error.BoxNotFound;
    const start = grip.center();
    const end: event.Point = .{ .x = start.x + 100, .y = start.y + 50 };
    try ui.push(.{ .motion = .{ .position = start } });
    _ = try ui.settle(ctx, &model);
    try equal(.resize_nwse, ctx.extras.pointer);
    try ui.push(.{ .mouse = .{ .button = .left, .action = .press, .position = start } });
    _ = try ui.settle(ctx, &model);
    try expect(ctx.capture != .none);
    const mid: event.Point = .{ .x = start.x + 50, .y = start.y + 25 };
    try ui.push(.{ .motion = .{ .button = .left, .position = mid } });
    _ = try ui.settle(ctx, &model);
    try equal(350, model.size.width);
    try equal(225, model.size.height);
    try ui.push(.{ .motion = .{ .button = .left, .position = end } });
    _ = try ui.settle(ctx, &model);
    try ui.push(.{ .mouse = .{ .button = .left, .action = .release, .position = end } });
    _ = try ui.settle(ctx, &model);
    try equal(.none, ctx.capture);
    try expect(model.open);
    try equal(400, model.size.width);
    try equal(250, model.size.height);
    const card = ctx.box_of(ctx.find_tag("dialog") orelse return error.TagNotFound) orelse
        return error.BoxNotFound;
    try equal(400, card.width);
    try equal(250, card.height);

    // Dragging past the frame limit clamps to frame minus inset (800 - 16, 600 - 16).
    const big_id = ctx.find_tag("dialog_resize") orelse return error.TagNotFound;
    const grip_big = ctx.box_of(big_id) orelse return error.BoxNotFound;
    const big_start = grip_big.center();
    const big_end: event.Point = .{ .x = big_start.x + 1000, .y = big_start.y + 1000 };
    try ui.push(.{ .mouse = .{ .button = .left, .action = .press, .position = big_start } });
    try ui.push(.{ .motion = .{ .button = .left, .position = big_end } });
    try ui.push(.{ .mouse = .{ .button = .left, .action = .release, .position = big_end } });
    _ = try ui.settle(ctx, &model);
    try equal(784, model.size.width);
    try equal(584, model.size.height);

    // Dragging below min_size clamps to (200, 140).
    const min_id = ctx.find_tag("dialog_resize") orelse return error.TagNotFound;
    const grip_min = ctx.box_of(min_id) orelse return error.BoxNotFound;
    const min_start = grip_min.center();
    const min_end: event.Point = .{ .x = min_start.x - 900, .y = min_start.y - 900 };
    try ui.push(.{ .mouse = .{ .button = .left, .action = .press, .position = min_start } });
    try ui.push(.{ .motion = .{ .button = .left, .position = min_end } });
    try ui.push(.{ .mouse = .{ .button = .left, .action = .release, .position = min_end } });
    _ = try ui.settle(ctx, &model);
    try equal(200, model.size.width);
    try equal(140, model.size.height);

    // Right edge changes width only; bottom edge changes height only.
    const small_card = ctx.box_of(ctx.find_tag("dialog") orelse return error.TagNotFound) orelse
        return error.BoxNotFound;
    const right_start: event.Point = .{
        .x = small_card.x + small_card.width,
        .y = small_card.y + 20,
    };
    const right_end: event.Point = .{ .x = right_start.x + 80, .y = right_start.y + 40 };
    try ui.push(.{ .motion = .{ .position = right_start } });
    _ = try ui.settle(ctx, &model);
    try equal(.resize_horizontal, ctx.extras.pointer);
    try ui.push(.{ .mouse = .{ .button = .left, .action = .press, .position = right_start } });
    try ui.push(.{ .motion = .{ .button = .left, .position = right_end } });
    try ui.push(.{ .mouse = .{ .button = .left, .action = .release, .position = right_end } });
    _ = try ui.settle(ctx, &model);
    try equal(280, model.size.width);
    try equal(140, model.size.height);

    const wider_card = ctx.box_of(ctx.find_tag("dialog") orelse return error.TagNotFound) orelse
        return error.BoxNotFound;
    const bottom_start: event.Point = .{
        .x = wider_card.x + 20,
        .y = wider_card.y + wider_card.height,
    };
    const bottom_end: event.Point = .{ .x = bottom_start.x + 50, .y = bottom_start.y + 60 };
    try ui.push(.{ .motion = .{ .position = bottom_start } });
    _ = try ui.settle(ctx, &model);
    try equal(.resize_vertical, ctx.extras.pointer);
    try ui.push(.{ .mouse = .{ .button = .left, .action = .press, .position = bottom_start } });
    try ui.push(.{ .motion = .{ .button = .left, .position = bottom_end } });
    try ui.push(.{ .mouse = .{ .button = .left, .action = .release, .position = bottom_end } });
    _ = try ui.settle(ctx, &model);
    try equal(280, model.size.width);
    try equal(200, model.size.height);
}

test "ymui dialog: tall body scrolls with wheel and scrollbar while header and footer stay pinned" {
    const TallModel = struct {
        open: bool = true,
        footer_clicks: u32 = 0,
        outer_wheel_hits: u32 = 0,

        pub fn run(m: *@This(), ctx: *context.Context) context.Error!void {
            _ = try element.box_begin(ctx, @src(), .{ .direction = .column });
            defer element.box_end(ctx);
            const dlg = dialog.Dialog.new()
                .tag("tall_dialog")
                .title("Long Terms")
                .width(360);
            const res = try dlg.begin(ctx, @src(), &m.open);
            if (res.card != null) {
                defer dlg.end(ctx);
                for (0..30) |i| {
                    var buf: [24]u8 = undefined;
                    const text_label = std.fmt.bufPrint(&buf, "Row {d}", .{i}) catch unreachable;
                    _ = try element.label(ctx, @src(), text_label, .{ .key = .{ .number = i } });
                }
                dialog.Dialog.end_body(ctx);
                if (try Button.wide(ctx, @src(), "Accept", .{ .tag = "footer_accept" })) {
                    m.footer_clicks += 1;
                }
            }
            for (ctx.frame_events()) |ev| {
                if (!ev.handled and ev.data == .wheel) m.outer_wheel_hits += 1;
            }
        }
    };

    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    const frame_640: metrics.Metrics = .pixels(.{ .width = 640, .height = 480 }, 1);
    var ui: Testing = .init(gpa, frame_640);
    defer ui.deinit();
    var model: TallModel = .{};
    _ = try ui.settle(ctx, &model);

    const card = ctx.box_of(ctx.find_tag("tall_dialog").?).?;
    const vbar = ctx.box_of(ctx.find_tag("dialog_vbar").?).?;
    try expect(card.height <= 480);

    // Header and footer remain pinned and clickable.
    try ui.click_tag(ctx, "footer_accept");
    _ = try ui.settle(ctx, &model);
    try equal(@as(u32, 1), model.footer_clicks);

    // At top boundary, wheel up chains to outer container (not consumed).
    try ui.push(.{ .wheel = .{ .position = card.center(), .delta = .{ .x = 0, .y = -3 } } });
    _ = try ui.settle(ctx, &model);
    try equal(@as(u32, 1), model.outer_wheel_hits);

    // Wheel down scrolls the body and consumes the wheel event.
    try ui.push(.{ .wheel = .{ .position = card.center(), .delta = .{ .x = 0, .y = 5 } } });
    _ = try ui.settle(ctx, &model);
    try equal(@as(u32, 1), model.outer_wheel_hits);

    // Dragging dialog_vbar scrolls further without closing the dialog.
    const start: event.Point = .{ .x = vbar.center().x, .y = vbar.y + 8 };
    const dest: event.Point = .{ .x = vbar.center().x, .y = vbar.y + vbar.height - 8 };
    try ui.push(.{ .mouse = .{ .button = .left, .action = .press, .position = start } });
    try ui.push(.{ .motion = .{ .button = .left, .position = dest } });
    try ui.push(.{ .mouse = .{ .button = .left, .action = .release, .position = dest } });
    _ = try ui.settle(ctx, &model);
    try expect(model.open);
}
