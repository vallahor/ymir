//! Test the notices with recorded layout, pointer events and a manual frame clock.
const std = @import("std");
const Button = @import("../controls/kit_button.zig");
const command = @import("ymui").command;
const context = @import("ymui").context;
const element = @import("ymui").element;
const metrics = @import("ymui").metrics;
const renderer = @import("ymui").renderer;
const host = @import("toast_host.zig");
const Testing = @import("ymui").testing.Testing;

const expect = std.testing.expect;
const equal = std.testing.expectEqual;
const CELLS: metrics.Metrics = .cells(60, 20);
const PIXELS: metrics.Metrics = .pixels(.{ .width = 500, .height = 240 }, 1);

const Model = struct {
    toasts: host.Toasts = .{},
    options: host.ToastHost = .new(),
    result: host.Result = .{},

    pub fn run(model: *Model, ctx: *context.Context) context.Error!void {
        _ = try Button.wide(ctx, @src(), "Page", .{ .tag = "page" });
        model.result = try model.options.show(ctx, @src(), &model.toasts);
    }
};

const Probe = struct {
    ctx: *context.Context,
    ui: Testing,
    model: Model = .{},

    fn init(frame_metrics: metrics.Metrics) !Probe {
        const gpa = std.testing.allocator;
        var ui: Testing = .init(gpa, frame_metrics);
        ui.frame_ms = 0;
        return .{ .ctx = try .create(gpa, .{}), .ui = ui };
    }

    fn deinit(probe: *Probe) void {
        probe.ui.deinit();
        probe.ctx.destroy(std.testing.allocator);
    }

    fn frame(probe: *Probe, now_ms: u64) !command.Frame {
        probe.ui.clock_ms = now_ms;
        return renderer.run_frame(probe.ctx, &probe.ui, &probe.model);
    }

    fn box(probe: *Probe, tag: []const u8) !metrics.Rect {
        const id = probe.ctx.find_tag(tag) orelse return error.TagNotFound;
        return probe.ctx.box_of(id) orelse error.BoxNotFound;
    }

    fn recorded(probe: *Probe, snippet: []const u8) !void {
        const record = probe.ui.recorded();
        if (std.mem.find(u8, record, snippet) != null) return;
        std.debug.print("Missing {s} in:\n{s}", .{ snippet, record });
        return error.MissingCommand;
    }

    fn closed(probe: *Probe, id: host.ToastId, cause: host.CloseCause) !void {
        const items = probe.model.result.closed();
        try equal(1, items.len);
        try equal(host.Closed{ .id = id, .cause = cause }, items[0]);
    }
};

fn expect_card(
    probe: *Probe,
    rect: metrics.Rect,
    tone: []const u8,
) !void {
    var buffer: [128]u8 = undefined;
    try probe.recorded(try std.mem.print(&buffer, "rectangle {d},{d} {d}x{d} z=5 color=surface", .{
        rect.x, rect.y, rect.width, rect.height,
    }));
    try probe.recorded(try std.mem.print(&buffer, "border {d},{d} {d}x{d} color={s}", .{
        rect.x, rect.y, rect.width, rect.height, tone,
    }));
}

fn geometry(frame: metrics.Metrics, width: f32, height: f32) !void {
    var probe = try Probe.init(frame);
    defer probe.deinit();
    probe.model.options = probe.model.options.tag("notice");
    _ = try probe.model.toasts.push(.{ .text = "First", .tone = .warning, .ms = null });
    _ = try probe.model.toasts.push(.{
        .title = "Success",
        .text = "Saved",
        .tone = .success,
        .action = "Undo",
        .ms = null,
    });
    const inset: f32 = if (frame.unit == .cell) 4 else 24;
    const gap = frame.gap(.md);
    const titled_height = height + frame.line;
    const right = frame.size.width - inset - width;
    const center = (frame.size.width - width) / 2;
    const bottom = frame.size.height - inset - titled_height;
    const middle = (frame.size.height - (titled_height + gap + height)) / 2;
    for (std.enums.values(host.Placement)) |placement| {
        probe.model.options = probe.model.options.placement(placement);
        const rendered = try probe.frame(0);
        const x: f32, const y: f32, const older_y: f32 = switch (placement) {
            .top_left => .{ inset, inset, inset + titled_height + gap },
            .top_right => .{ right, inset, inset + titled_height + gap },
            .top_center => .{ center, inset, inset + titled_height + gap },
            .bottom_left => .{ inset, bottom, bottom - height - gap },
            .bottom_right => .{ right, bottom, bottom - height - gap },
            .bottom_center => .{ center, bottom, bottom - height - gap },
            .left_center => .{ inset, middle, middle + titled_height + gap },
            .right_center => .{ right, middle, middle + titled_height + gap },
        };
        const newest: metrics.Rect = .{ .x = x, .y = y, .width = width, .height = titled_height };
        try equal(newest, try probe.box("notice"));
        try expect_card(&probe, newest, "success");
        try expect_card(&probe, .{
            .x = x,
            .y = older_y,
            .width = width,
            .height = height,
        }, "warning");
        const text_inset: f32 = if (frame.unit == .cell) 1 else 16;
        for (rendered.commands) |item| {
            if (item.kind != .text) continue;
            if (!std.mem.eql(u8, rendered.bytes(item.kind.text.text), "Success")) continue;
            try equal(x + text_inset, item.box.x);
            break;
        } else return error.TitleNotFound;
        try probe.recorded("\"Saved\"");
        try probe.recorded("\"Undo\"");
        try expect(newest.contains((try probe.box("toast_action")).center()));
        try expect(newest.contains((try probe.box("toast_close")).center()));
    }
}

test "ymui toast_host: the reference placements stack in cells and pixels" {
    try geometry(CELLS, 40, 3);
    for ([_]f32{ 1, 2 }) |density| try geometry(PIXELS.with_density(density), 380, 36);
}

test "ymui toast_host: Targino paints only the success notice border in mauve" {
    var probe = try Probe.init(PIXELS);
    defer probe.deinit();
    _ = try probe.model.toasts.push(.{ .text = "Saved", .tone = .success, .ms = null });
    _ = try probe.model.toasts.push(.{ .text = "Warning", .tone = .warning, .ms = null });
    const rendered = try probe.frame(0);
    const theme = &probe.ctx.options.theme;
    const mauve = comptime @import("ymui").themes.hex("#887589");
    var success_count: u8 = 0;
    var warning_count: u8 = 0;
    for (rendered.commands) |*item| {
        if (item.kind != .border) continue;
        const data = rendered.user_data(item) orelse continue;
        switch (data.border_color) {
            .success => {
                try equal(mauve, item.kind.border.color);
                success_count += 1;
            },
            .warning => {
                try equal(theme.rgba(.warning), item.kind.border.color);
                warning_count += 1;
            },
            else => {},
        }
    }
    try equal(1, success_count);
    try equal(1, warning_count);
}

// no reference test: the reference ymui has no toast_host widget:
//   git ls-tree -r --name-only a0301b53d src/ymui | grep -i toast_host finds no file.
test "ymui toast_host: placement overrides stack separately but use one queue" {
    for ([_]f32{ 1, 2 }) |density| {
        var probe = try Probe.init(PIXELS.with_density(density));
        defer probe.deinit();
        const first = try probe.model.toasts.push(.{ .text = "Default", .ms = 30 });
        const second = try probe.model.toasts.push(.{
            .text = "Override",
            .placement = .top_center,
            .tone = .warning,
            .ms = 50,
        });
        const third = try probe.model.toasts.push(.{
            .text = "Newest override",
            .placement = .top_center,
            .tone = .success,
            .ms = null,
        });
        const start = try probe.frame(100);
        try equal(130, start.wake_at_ms.?);
        const newest: metrics.Rect = .{ .x = 60, .y = 24, .width = 380, .height = 36 };
        try equal(newest, try probe.box("toast"));
        try expect_card(&probe, newest, "success");
        var older = newest;
        older.y += 44;
        try expect_card(&probe, older, "warning");
        var base = newest;
        base.x = 96;
        base.y = 180;
        try expect_card(&probe, base, "border_focus");
        probe.model.options = probe.model.options.placement(.bottom_left);
        _ = try probe.frame(110);
        base.x = 24;
        try expect_card(&probe, base, "border_focus");
        try equal(newest, try probe.box("toast"));
        try probe.ui.press_key(.escape, .{});
        _ = try probe.frame(120);
        try probe.closed(third, .escape);
        try expect_card(&probe, newest, "warning");
        try expect_card(&probe, base, "border_focus");
        _ = try probe.frame(150);
        const closed = probe.model.result.closed();
        try equal(2, closed.len);
        try equal(host.Closed{ .id = first, .cause = .timeout }, closed[0]);
        try equal(host.Closed{ .id = second, .cause = .timeout }, closed[1]);
    }
}

test "ymui toast_host: hover pauses only its notice and resumes the remaining time" {
    var probe = try Probe.init(PIXELS);
    defer probe.deinit();
    const first = try probe.model.toasts.push(.{ .text = "First", .ms = 50 });
    const second = try probe.model.toasts.push(.{ .text = "Second", .ms = 100 });
    const start = try probe.frame(1000);
    try equal(1050, start.wake_at_ms.?);
    try probe.ui.move_to(probe.ctx, "toast");
    _ = try probe.frame(1025);
    const held = try probe.frame(1100);
    try probe.closed(first, .timeout);
    try equal(null, held.wake_at_ms);
    try equal(1, probe.model.toasts.len());
    try probe.ui.move_to(probe.ctx, "page");
    const resumed = try probe.frame(2000);
    try equal(2075, resumed.wake_at_ms.?);
    _ = try probe.frame(2074);
    try equal(0, probe.model.result.closed().len);
    _ = try probe.frame(2075);
    try probe.closed(second, .timeout);
    try equal(0, probe.model.toasts.len());
    _ = try probe.frame(2076);
    try equal(null, probe.ctx.find_tag("toast"));
}

test "ymui toast_host: Escape closes the newest live notice without moving focus" {
    var probe = try Probe.init(CELLS);
    defer probe.deinit();
    const first = try probe.model.toasts.push(.{ .text = "First", .ms = null });
    const second = try probe.model.toasts.push(.{ .text = "Second", .ms = null });
    const initial = try probe.frame(0);
    try equal(null, initial.wake_at_ms);
    try probe.ui.press_key(.tab, .{});
    _ = try probe.frame(1);
    const page = probe.ctx.find_tag("page").?;
    try equal(page, probe.ctx.focus);
    try probe.ui.press_key(.tab, .{});
    _ = try probe.frame(2);
    try equal(page, probe.ctx.focus);
    try probe.ui.press_key(.escape, .{ .ctrl = true });
    _ = try probe.frame(3);
    try equal(2, probe.model.toasts.len());
    try probe.ui.press_key(.escape, .{});
    _ = try probe.frame(4);
    try probe.closed(second, .escape);
    try equal(page, probe.ctx.focus);
    try probe.ui.press_key(.escape, .{});
    _ = try probe.frame(5);
    try probe.closed(first, .escape);
    try equal(page, probe.ctx.focus);
}

test "ymui toast_host: pointer action and close report the card id without taking focus" {
    for ([_]metrics.Metrics{ CELLS, PIXELS }) |frame| {
        var probe = try Probe.init(frame);
        defer probe.deinit();
        const first = try probe.model.toasts.push(.{ .text = "First", .ms = null });
        const second = try probe.model.toasts.push(.{
            .text = "Second",
            .action = "Undo",
            .ms = null,
        });
        try probe.ui.press_key(.tab, .{});
        _ = try probe.frame(0);
        const page = probe.ctx.find_tag("page").?;
        try equal(page, probe.ctx.focus);
        try probe.ui.click_tag(probe.ctx, "toast_action");
        _ = try probe.frame(1);
        try probe.closed(second, .action);
        try equal(page, probe.ctx.focus);
        _ = try probe.frame(2);
        try equal(null, probe.ctx.find_tag("toast_action"));
        try probe.ui.click_tag(probe.ctx, "toast_close");
        _ = try probe.frame(3);
        try probe.closed(first, .button);
        try equal(page, probe.ctx.focus);
    }
}

// no reference test: the reference ymui has no toast_host widget:
//   git ls-tree -r --name-only a0301b53d src/ymui | grep -i toast_host finds no file.
test "ymui toast_host: disabled controls ignore action and Escape but still time out" {
    var probe = try Probe.init(PIXELS);
    defer probe.deinit();
    probe.model.options = probe.model.options.disabled(true);
    const id = try probe.model.toasts.push(.{ .text = "Saved", .action = "Undo", .ms = 20 });
    _ = try probe.frame(0);
    try probe.ui.click_tag(probe.ctx, "toast_action");
    try probe.ui.press_key(.escape, .{});
    _ = try probe.frame(10);
    try equal(0, probe.model.result.closed().len);
    _ = try probe.frame(20);
    try probe.closed(id, .timeout);
}

test "ymui toast_host: the queue copies text, rejects overflow and returns every timeout" {
    var probe = try Probe.init(CELLS);
    defer probe.deinit();
    const oversized: [host.TEXT_BYTES_MAX + 1]u8 = @splat('x');
    const too_long = probe.model.toasts.push(.{ .text = &oversized });
    try std.testing.expectError(error.TextTooLong, too_long);
    var text = [_]u8{ 'O', 'K' };
    var ids: [host.TOASTS_MAX]host.ToastId = undefined;
    for (&ids) |*id| id.* = try probe.model.toasts.push(.{ .text = &text, .ms = 10 });
    text[0] = 'N';
    try std.testing.expectError(error.ToastsFull, probe.model.toasts.push(.{ .text = "Extra" }));
    _ = try probe.frame(10);
    try probe.recorded("\"OK\"");
    _ = try probe.frame(20);
    const items = probe.model.result.closed();
    try equal(ids.len, items.len);
    for (ids, items) |id, item| try equal(host.Closed{ .id = id, .cause = .timeout }, item);
    try equal(0, probe.model.toasts.len());
}
