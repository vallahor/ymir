//! Controls inside the prompt card. The host supplies the model, access mode and sandbox.
const std = @import("std");
const ymui = @import("ymui");
const view_key = @import("view_key.zig");
const status_file = @import("status.zig");
const Context = ymui.Context;
const Error = ymui.context.Error;
const Icon = ymui.command.Icon;
const THINKING_SETTING = status_file.setting_index("thinking").?;
const MODEL_LABEL_BYTES_MAX = status_file.MODEL_BYTES_MAX + " ·  ▾".len + longest: {
    var longest: usize = 0;
    for (status_file.SETTINGS[THINKING_SETTING].values) |level| longest = @max(longest, level.len);
    break :longest longest;
};

pub const Action = enum { none, model, access, send, stop };
const Control = enum { attach, model, access, mic, send, stop };

pub fn diameter(metrics: *const ymui.Metrics) f32 {
    return switch (metrics.unit) {
        .cell => 1,
        .pixel => @as(f32, @floatFromInt(metrics.space(.lg) + metrics.space(.xl))),
    };
}

pub fn draw(
    ctx: *Context,
    status: *const status_file.Status,
    width: f32,
    running: bool,
    has_text: bool,
) Error!Action {
    const d = diameter(&ctx.metrics);
    _ = try ymui.row_begin(ctx, @src(), .{
        .tag = "composer_footer",
        .width = .grow,
        .height = .{ .fixed = d },
        .gap = .sm,
        .align_y = .center,
        .clip_x = true,
    });
    var action: Action = .none;
    const key = view_key.hash(.{
        .width = width,
        .model = status.model(),
        .mode = status.current[status_file.MODE_SETTING],
        .sandbox = status.current[status_file.SANDBOX_SETTING],
        .thinking = status.current[THINKING_SETTING],
        .running = running,
        .has_text = has_text,
    });
    if (try ymui.view.begin(ctx, @src(), key)) {
        defer ymui.view.end(ctx);
        _ = try control(ctx, .attach, .paperclip, "", d, false);
        const mode = status.access_label();
        var access_buffer: [64]u8 = undefined;
        const access = std.mem.print(&access_buffer, "{s} ▾", .{mode}) catch unreachable;
        const model_name = status.model();
        const name = if (model_name.len == 0) "no model" else model_name;
        var model_buffer: [MODEL_LABEL_BYTES_MAX]u8 = undefined;
        const model = if (status.value_name(THINKING_SETTING)) |level|
            std.mem.print(&model_buffer, "{s} · {s} ▾", .{ name, level }) catch unreachable
        else
            std.mem.print(&model_buffer, "{s} ▾", .{name}) catch unreachable;
        const gap: f32 = @floatFromInt(ctx.metrics.space(.sm));
        const inset: f32 = @floatFromInt(ctx.metrics.space(.md));
        const chip_pad = gap * 2;
        const room = @max(0, width - 2 * inset - 3 * d - 5 * gap);
        const access_width = @min(ctx.text_size(.small, access).width + chip_pad, room);
        const model_width = @min(ctx.text_size(.small, model).width + chip_pad, room - access_width);
        if (try control(ctx, .model, .none, model, model_width, true)) action = .model;
        try ymui.spacer(ctx, @src(), .none);
        if (try control(ctx, .access, .none, access, access_width, true)) action = .access;
        _ = try control(ctx, .mic, .mic, "", d, false);
        if (running and !has_text) {
            if (try control(ctx, .stop, .square, "", d, true)) action = .stop;
        } else if (try control(ctx, .send, .arrow_up, "", d, has_text)) action = .send;
    }
    ymui.row_end(ctx);
    return action;
}

fn control(
    ctx: *Context,
    which: Control,
    icon: Icon,
    label: []const u8,
    width: f32,
    enabled: bool,
) Error!bool {
    const id = try ctx.make_id(@src(), .{ .number = @backingInt(which) });
    const hit = try ymui.element.interact(ctx, @src(), id, .{ .tab = null, .disabled = !enabled });
    const round = which == .send or which == .stop;
    try ymui.element.box_open(ctx, id, .{
        .tag = @tagName(which),
        .semantic = .button,
        .width = .{ .fixed = width },
        .height = .grow,
        .radius = .pill,
        .align_x = .center,
        .align_y = .center,
        .clip_x = true,
        .fill = if (round)
            (if (enabled) .text else .border)
        else if (hit.hovered) .hover else .none,
    });
    _ = try ymui.label(ctx, @src(), if (icon == .none) label else icon.glyph(), .{
        .icon = icon,
        .role = if (icon == .none) .small else .ui,
        .color = if (which == .stop) .danger else if (round) .surface else .muted,
        .wrap = .none,
    });
    ymui.box_end(ctx);
    return hit.fired();
}
