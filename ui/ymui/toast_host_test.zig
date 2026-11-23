//! Test the notices with recorded layout, pointer events and a manual frame clock.
const std = @import("std");
const command = @import("command.zig");
const context = @import("context.zig");
const element = @import("element.zig");
const metrics = @import("metrics.zig");
const renderer = @import("renderer.zig");
const host = @import("toast_host.zig");
const Testing = @import("testing.zig").Testing;

const expect = std.testing.expect;
const equal = std.testing.expectEqual;
const CELLS: metrics.Metrics = .cells(60, 20);
const PIXELS: metrics.Metrics = .pixels(.{ .width = 500, .height = 240 }, 1);

const Model = struct {
    toasts: host.Toasts = .{},
    options: host.ToastHostOptions = .{},
    result: host.Result = .{},

    pub fn run(model: *Model, ctx: *context.Context) context.Error!void {
        _ = try element.button(ctx, @src(), "Page", .{ .tag = "page" });
        model.result = try host.toast_host(ctx, @src(), &model.toasts, model.options);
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
    probe.model.options.tag = "notice";
    _ = try probe.model.toasts.push(.{ .text = "First", .tone = .warning, .ms = null });
    _ = try probe.model.toasts.push(.{
        .title = "Success",
        .text = "Saved",
        .tone = .success,
        .action = "Undo",
        .ms = null,
    });
    const inset = frame.gap(.xl);
    const gap = frame.gap(.md);
    const titled_height = height + frame.line;
    const placements = [_]host.Placement{ .top_left, .top_right, .bottom_left, .bottom_right };
    for (placements) |placement| {
        probe.model.options.placement = placement;
        _ = try probe.frame(0);
        const left = placement == .top_left or placement == .bottom_left;
        const top = placement == .top_left or placement == .top_right;
        const x = if (left) inset else frame.size.width - inset - width;
        const y = if (top) inset else frame.size.height - inset - titled_height;
        const newest: metrics.Rect = .{ .x = x, .y = y, .width = width, .height = titled_height };
        try equal(newest, try probe.box("notice"));
        try expect_card(&probe, newest, "success");
        try expect_card(&probe, .{
            .x = x,
            .y = if (top) y + titled_height + gap else y - height - gap,
            .width = width,
            .height = height,
        }, "warning");
        try probe.recorded("\"Success\"");
        try probe.recorded("\"Saved\"");
        try probe.recorded("\"Undo\"");
        try expect(newest.contains((try probe.box("toast_action")).center()));
        try expect(newest.contains((try probe.box("toast_close")).center()));
    }
}

test "ymui toast_host: four corners and stacked commands in cells" {
    try geometry(CELLS, 40, 3);
}

test "ymui toast_host: four corners and stacked commands in pixels" {
    try geometry(PIXELS, 380, 36);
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

test "ymui toast_host: disabled controls ignore action and Escape but still time out" {
    var probe = try Probe.init(PIXELS);
    defer probe.deinit();
    probe.model.options.disabled = true;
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
