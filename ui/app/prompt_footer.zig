//! Controls inside the prompt card. The host supplies the model, access mode and sandbox.
const std = @import("std");
const ymui = @import("ymui");
const view_key = @import("view_key.zig");
const status_file = @import("status.zig");
const menu = @import("slash_menu.zig");
const Context = ymui.Context;
const Error = ymui.context.Error;
const Icon = ymui.command.Icon;
const MODEL_LABEL_BYTES_MAX = status_file.MODEL_BYTES_MAX + " ·  ▾".len +
    status_file.THINKING_LABEL_BYTES_MAX;

pub const Action = enum { none, model, access, send, steer, stop, pick_files };
pub const Submission = enum(u8) {
    empty,
    missing_command,
    send,
    queue,
    command,
    stop,

    fn tip(state: Submission) []const u8 {
        return switch (state) {
            .empty => "Type a prompt to send it",
            .missing_command => "Type a command after the prefix",
            .send => "Send prompt",
            .queue => "Queue prompt for the running turn",
            .command => "Run shell command",
            .stop => "Stop",
        };
    }
};
const Control = enum { attach, model, access, mic, send, stop };

pub fn diameter(metrics: *const ymui.Metrics) f32 {
    return switch (metrics.unit) {
        .cell => 1,
        .pixel => @as(f32, @floatFromInt(metrics.space(.lg) + metrics.space(.xl))),
    };
}

pub fn height(metrics: *const ymui.Metrics) f32 {
    const pad: f32 = @floatFromInt(metrics.space(.md));
    return diameter(metrics) + if (metrics.unit == .pixel) pad else 0;
}

// The four gaps keep the glyphs, not the edges of their hit targets, apart.
const Gap = enum(u8) { attach_model = 5, hint_access = 6, access_mic = 1, mic_send = 11 };

fn gap(ctx: *Context, which: Gap, scale: f32) Error!void {
    _ = try ymui.row_begin(ctx, @src(), .{
        .key = .{ .number = @backingInt(which) },
        .width = .{ .fixed = @as(f32, @floatFromInt(@backingInt(which))) * scale },
    });
    ymui.row_end(ctx);
}

const Widths = struct { model: f32, access: f32 };

fn chip_widths(metrics: *const ymui.Metrics, card: f32, advances: Widths) Widths {
    const d = diameter(metrics);
    if (metrics.unit == .cell) {
        const spacing: f32 = @floatFromInt(metrics.space(.sm));
        const inset: f32 = @floatFromInt(metrics.space(.md));
        const room = @max(0, card - 2 * inset - 3 * d - 5 * spacing);
        const access = @min(advances.access + 2 * spacing, room);
        return .{ .model = @min(advances.model + 2 * spacing, room - access), .access = access };
    }
    const scale = d / 28;
    const inset: f32 = @floatFromInt(metrics.space(.md));
    const gaps = comptime total: {
        var sum: u8 = 0;
        for (std.enums.values(Gap)) |item| sum += @backingInt(item);
        break :total sum;
    };
    const room = card - 3 * d - gaps * scale - 2 * inset;
    const extra = metrics.pixel_padding(2);
    const model = 2 * inset + @min(264 * scale, advances.model + extra);
    const access = 2 * inset + @min(264 * scale, advances.access + extra);
    if (model + access <= room) return .{ .model = model, .access = access };
    const ratio = room / (model + access);
    return .{
        .model = @max(40 * scale, ratio * model),
        .access = @max(40 * scale, ratio * access),
    };
}

pub fn draw(
    ctx: *Context,
    status: *const status_file.Status,
    width: f32,
    project_draft: bool,
    submission: Submission,
    recalled: bool,
    attach_open: ?*bool,
    /// Stop sent the abort and the run has not ended: Stop is off until then.
    stopping: bool,
) Error!Action {
    const d = diameter(&ctx.metrics);
    const pixels = ctx.metrics.unit == .pixel;
    const scale = d / 28;
    _ = try ymui.row_begin(ctx, @src(), .{
        .tag = "composer_footer",
        .width = .grow,
        .height = .{ .fixed = height(&ctx.metrics) },
        .padding_x = if (pixels) .md else .none,
        .padding_bottom = if (pixels) .md else .none,
        .gap = if (pixels) .none else .sm,
        .align_y = .center,
        .clip_x = true,
    });
    var action: Action = .none;
    var thinking: [status_file.THINKING_LABEL_BYTES_MAX]u8 = undefined;
    const level = status.thinking_label(&thinking);
    const name = status.model_chip_name();
    const model_known = project_draft or status.model_known;
    var mode_buffer: [64]u8 = undefined;
    const mode_chip = status.mode_chip(&mode_buffer, project_draft);
    const key = view_key.hash(.{ .composer = .{
        .width = width,
        .model = name,
        .mode = status.current[status_file.MODE_SETTING],
        .sandbox = status.current[status_file.SANDBOX_SETTING],
        .thinking = @as([]const u8, level orelse ""),
        .running = submission == .queue or submission == .stop,
        .has_text = submission != .empty and submission != .stop,
        .access_text = mode_chip.text,
        .access_color = @backingInt(mode_chip.color),
    } });
    const state_key = (@as(u64, @backingInt(submission)) << 1) | @intFromBool(recalled);
    const controls_key = (@as(u64, @intFromBool(model_known)) << 10) |
        (@as(u64, @intFromBool(project_draft)) << 9) |
        (@as(u64, @intFromBool(attach_open != null)) << 8);
    if (try ymui.view.begin(ctx, @src(), key ^ state_key ^ controls_key)) {
        defer ymui.view.end(ctx);
        if (attach_open) |open| {
            if (try control(ctx, .attach, .paperclip, "", d, true, "Add attachments", null) != null) {
                open.* = !open.*;
            }
        } else {
            _ = try control(
                ctx,
                .attach,
                .paperclip,
                "",
                d,
                false,
                "Attachments are unavailable",
                null,
            );
        }
        var access_buffer: [72]u8 = undefined;
        const access = std.mem.print(&access_buffer, "{s} ▾", .{mode_chip.text}) catch unreachable;
        var model_buffer: [MODEL_LABEL_BYTES_MAX]u8 = undefined;
        const model = if (name.len == 0)
            (if (model_known) "Select model ▾" else "")
        else if (level) |value|
            std.mem.print(&model_buffer, "{s} · {s} ▾", .{ name, value }) catch unreachable
        else
            std.mem.print(&model_buffer, "{s} ▾", .{name}) catch unreachable;
        const widths = chip_widths(&ctx.metrics, width, .{
            .model = ctx.text_size(.small, model).width,
            .access = ctx.text_size(.small, access).width,
        });
        if (model.len != 0) {
            if (pixels) try gap(ctx, .attach_model, scale);
            const chosen = try control(ctx, .model, .none, model, widths.model, true, "", null);
            if (chosen != null) action = .model;
        }
        if (pixels and (recalled or submission == .queue)) {
            // The hint can shrink to nothing. It must not push either chip or the send target.
            _ = try ymui.row_begin(ctx, @src(), .{ .width = .grow, .clip_x = true });
            const hint = if (recalled) "Esc restores draft" else "Enter queues · ⌘Enter steers";
            _ = try ymui.label(ctx, @src(), hint, .{
                .tag = "prompt_hint",
                .role = .small,
                .color = .faint_text,
                .wrap = .none,
            });
            ymui.row_end(ctx);
        } else try ymui.spacer(ctx, @src(), .none);
        if (pixels) try gap(ctx, .hint_access, scale);
        const access_color: ?ymui.command.ColorToken = if (mode_chip.color == .muted)
            null
        else
            mode_chip.color;
        const chosen = try control(
            ctx,
            .access,
            .none,
            access,
            widths.access,
            true,
            "",
            access_color,
        );
        if (chosen != null) action = .access;
        if (pixels) try gap(ctx, .access_mic, scale);
        _ = try control(ctx, .mic, .mic, "", d, false, "Voice input is unavailable", null);
        if (pixels) try gap(ctx, .mic_send, scale);
        if (submission == .stop) {
            const tip = if (stopping)
                "Stopping — waiting for the agent to end the run"
            else
                submission.tip();
            if (try control(ctx, .stop, .square, "", d, !stopping, tip, null) != null) {
                action = .stop;
            }
        } else {
            const enabled = submission != .empty and submission != .missing_command;
            // A running turn queues the typed prompt: the clock tells it apart from Send.
            const icon: Icon = if (submission == .queue) .clock else .arrow_up;
            if (try control(ctx, .send, icon, "", d, enabled, submission.tip(), null)) |mods| {
                action = if (submission == .queue and mods.is_command()) .steer else .send;
            }
        }
    }
    if (attach_open) |open| {
        const anchor = try control_id(ctx, .attach);
        const result = try ymui.menu(ctx, @src(), anchor, open, &.{
            .{ .label = "Attach files…" },
        }, .{ .side = .above });
        if (result.picked != null) action = .pick_files;
    }
    ymui.row_end(ctx);
    return action;
}

fn control_id(ctx: *Context, which: Control) Error!ymui.Id {
    return ctx.make_id(@src(), .{ .number = @backingInt(which) });
}

fn control(
    ctx: *Context,
    which: Control,
    icon: Icon,
    label: []const u8,
    width: f32,
    enabled: bool,
    tip: []const u8,
    color_override: ?ymui.command.ColorToken,
) Error!?ymui.event.Modifiers {
    const id = try control_id(ctx, which);
    const hit = try ymui.element.interact(ctx, @src(), id, .{ .tab = null, .disabled = !enabled });
    // Show a hover surface even when the control is disabled.
    const hovered = switch (which) {
        .attach, .mic => if (ctx.target_of(id)) |target| ctx.hovered(target) else false,
        else => hit.hovered,
    };
    const round = which == .send or which == .stop;
    const chip = ctx.metrics.unit == .pixel and icon == .none;
    try ymui.element.box_open(ctx, id, .{
        .tag = @tagName(which),
        .semantic = .button,
        .width = .{ .fixed = width },
        .height = .grow,
        .radius = if (chip or (ctx.metrics.unit == .pixel and which == .mic)) .group else .pill,
        .padding_x = if (chip) .md else .none,
        .align_x = if (chip) .start else .center,
        .align_y = .center,
        .clip_x = true,
        .fill = if (round)
            (if (enabled) .text else if (ctx.metrics.unit == .pixel) .off else .border)
        else if (hovered) .hover else .none,
    });
    var fitted: [menu.DETAIL_BYTES_MAX]u8 = undefined;
    const padding: f32 = @floatFromInt(ctx.metrics.space(.md));
    const visible = if (chip) menu.fit_text(ctx, label, width - 2 * padding, &fitted) else label;
    // fit_text returns the original slice when it fits. Byte length alone is ambiguous
    // when a three-byte ellipsis replaces the last one or two characters.
    const clipped = chip and visible.ptr != label.ptr;
    try ymui.Tooltip.new(id).text(if (clipped) label else tip).side(.above).show(ctx);
    _ = try ymui.label(ctx, @src(), if (icon == .none) visible else icon.glyph(), .{
        .icon = icon,
        .role = if (icon == .none) .small else .ui,
        .color = if (round)
            .surface
        else if (hovered)
            .strong
        else
            color_override orelse .muted,
        .wrap = .none,
    });
    ymui.box_end(ctx);
    return if (hit.fired()) hit.click_mods else null;
}

test "prompt footer: measure chips in logical points with two physical pixels of slack" {
    var metrics = ymui.Metrics.pixels(.{ .width = 1400, .height = 900 }, 1);
    const advances: Widths = .{ .model = 118, .access = 93 };
    const single = chip_widths(&metrics, 580, advances);
    try std.testing.expectEqual(136, single.model);
    try std.testing.expectEqual(111, single.access);
    metrics.density = 2;
    const double = chip_widths(&metrics, 580, advances);
    try std.testing.expectEqual(135, double.model);
    try std.testing.expectEqual(110, double.access);
    try std.testing.expectEqual(36, height(&metrics));
}

test "prompt footer: cap long labels and share the remaining width in proportion" {
    const metrics = ymui.Metrics.pixels(.{ .width = 820, .height = 700 }, 1);
    const advances: Widths = .{ .model = 600, .access = 122 };
    const wide = chip_widths(&metrics, 580, advances);
    try std.testing.expectEqual(280, wide.model);
    try std.testing.expectEqual(140, wide.access);
    const narrow = chip_widths(&metrics, 333, advances);
    try std.testing.expectEqual(140, narrow.model);
    try std.testing.expectEqual(70, narrow.access);
    const minimum = chip_widths(&metrics, 203, .{ .model = 600, .access = 600 });
    try std.testing.expectEqual(40, minimum.model);
    try std.testing.expectEqual(40, minimum.access);
}
