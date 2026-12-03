//! Controls inside the prompt card. The host supplies the model, access mode and sandbox.
const std = @import("std");
const ymui = @import("ymui");
const view_key = @import("view_key.zig");
const status_file = @import("status.zig");
const menu = @import("slash_menu.zig");
const Context = ymui.Context;
const Error = ymui.context.Error;
const Icon = ymui.command.Icon;
const ColorToken = ymui.command.ColorToken;
const elements = ymui.elements;
const Element = elements.Element;
const Window = elements.Window;
const div = elements.div;
const FooterCx = elements.Cx(Footer);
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
    const pixels = ctx.metrics.unit == .pixel;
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
        var fitted: [2][menu.DETAIL_BYTES_MAX]u8 = undefined;
        var footer: Footer = .{
            .submission = submission,
            .recalled = recalled,
            .stopping = stopping,
            .attach = attach_open != null,
            .model = .fit(ctx, model, widths.model, &fitted[0]),
            .access = .fit(ctx, access, widths.access, &fitted[1]),
            .access_color = mode_chip.color,
            .widths = widths,
        };
        try elements.mount(ctx, Footer, &footer, render);
        if (footer.attach_toggled) attach_open.?.* = !attach_open.?.*;
        action = footer.action;
    }
    if (attach_open) |open| {
        if (ctx.find_tag(@tagName(Control.attach))) |anchor| {
            const result = try ymui.menu(ctx, @src(), anchor, open, &.{
                .{ .label = "Attach files…" },
            }, .{ .side = .above });
            if (result.picked != null) action = .pick_files;
        }
    }
    ymui.row_end(ctx);
    return action;
}

/// A chip text that fits its box in pixels; a cut text explains its full label in a tooltip.
const Chip = struct {
    full: []const u8,
    visible: []const u8,

    fn fit(ctx: *const Context, full: []const u8, width: f32, buffer: *[menu.DETAIL_BYTES_MAX]u8) Chip {
        if (ctx.metrics.unit == .cell) return .{ .full = full, .visible = full };
        const padding: f32 = @floatFromInt(ctx.metrics.space(.md));
        return .{ .full = full, .visible = menu.fit_text(ctx, full, width - 2 * padding, buffer) };
    }

    fn tip(chip_text: Chip) []const u8 {
        // fit_text returns the original slice when it fits. Byte length alone is ambiguous
        // when a three-byte ellipsis replaces the last one or two characters.
        return if (chip_text.visible.ptr != chip_text.full.ptr) chip_text.full else "";
    }
};

/// The inputs of one build of the controls, and what their listeners chose.
const Footer = struct {
    submission: Submission,
    recalled: bool,
    stopping: bool,
    /// Attachments can be added: the paperclip opens the attach menu.
    attach: bool,
    model: Chip,
    access: Chip,
    access_color: ColorToken,
    widths: Widths,
    action: Action = .none,
    attach_toggled: bool = false,
};

/// The look of the plain controls under the pointer, also when they are off.
const HOVER: elements.Refine = .{ .bg = .hover, .text = .strong };

/// The controls in one row that fills the footer: attach, model, the hint, access, mic, send.
fn render(footer: *Footer, window: *Window, cx: *FooterCx) Element {
    const metrics = window.metrics_of();
    const d = diameter(metrics);
    const pixels = metrics.unit == .pixel;
    const scale = d / 28;
    const submission = footer.submission;
    const row = div().flex_row().w_full().h_full().gap(if (pixels) .none else .sm).items_center();
    const attach_tip = if (footer.attach) "Add attachments" else "Attachments are unavailable";
    const attach = glyph(.attach, .paperclip, d, attach_tip).text_color(.muted).hover(HOVER)
        .hover_when_disabled().disabled(!footer.attach);
    _ = row.child(if (footer.attach) attach.on_click(cx.listener(toggle_attach)) else attach);
    if (footer.model.full.len != 0) {
        if (pixels) _ = row.child(gap(.attach_model, scale));
        _ = row.child(chip(.model, footer.model, footer.widths.model, pixels).text_color(.muted)
            .on_click(cx.listener_with(pick, @backingInt(Action.model))));
    }
    if (pixels and (footer.recalled or submission == .queue)) {
        // The hint can shrink to nothing. It must not push either chip or the send target.
        const hint = if (footer.recalled) "Esc restores draft" else "Enter queues · ⌘Enter steers";
        _ = row.child(div().w_full().overflow_x_hidden().child(elements.text(hint)
            .tag("prompt_hint").text_role(.small).text_color(.faint_text).whitespace_nowrap()));
    } else _ = row.child(div().w_full().h_full());
    if (pixels) _ = row.child(gap(.hint_access, scale));
    _ = row.child(chip(.access, footer.access, footer.widths.access, pixels)
        .text_color(footer.access_color)
        .on_click(cx.listener_with(pick, @backingInt(Action.access))));
    if (pixels) _ = row.child(gap(.access_mic, scale));
    _ = row.child(glyph(.mic, .mic, d, "Voice input is unavailable").text_color(.muted)
        .rounded(if (pixels) .group else .pill).hover(HOVER).hover_when_disabled().disabled(true));
    if (pixels) _ = row.child(gap(.mic_send, scale));
    const stop = submission == .stop;
    const enabled = if (stop)
        !footer.stopping
    else
        submission != .empty and submission != .missing_command;
    const tip = if (stop and footer.stopping)
        "Stopping — waiting for the agent to end the run"
    else
        submission.tip();
    // A running turn queues the typed prompt: the clock tells it apart from Send.
    const icon: Icon = if (stop) .square else if (submission == .queue) .clock else .arrow_up;
    const fill: ColorToken = if (enabled) .text else if (pixels) .off else .border;
    return row.child(glyph(if (stop) .stop else .send, icon, d, tip).bg(fill).text_color(.surface)
        .disabled(!enabled).on_click(cx.listener(pick_send)));
}

fn gap(which: Gap, scale: f32) Element {
    return div().w(.{ .fixed = @as(f32, @floatFromInt(@backingInt(which))) * scale });
}

/// A control box: its id and tag are its name; it fills the height of the row.
fn control(which: Control, width: f32, tip: []const u8) Element {
    return div().id(@tagName(which)).tag(@tagName(which)).semantic(.button)
        .w(.{ .fixed = width }).h_full().items_center().overflow_x_hidden()
        .tooltip_with(tip, .{ .side = .above });
}

/// A round target with a centered glyph: attach, mic, send and stop.
fn glyph(which: Control, icon: Icon, d: f32, tip: []const u8) Element {
    return control(which, d, tip).justify_center().rounded(.pill)
        .child(elements.text(icon.glyph()).icon(icon).whitespace_nowrap());
}

/// The model or the access chip; in pixels its text starts after the padding.
fn chip(which: Control, label: Chip, width: f32, pixels: bool) Element {
    const box = control(which, width, label.tip()).text_role(.small).hover(HOVER)
        .child(elements.text(label.visible).whitespace_nowrap());
    return if (pixels) box.px(.md).rounded(.group) else box.justify_center().rounded(.pill);
}

fn toggle_attach(footer: *Footer, _: *FooterCx) void {
    footer.attach_toggled = true;
}

fn pick(footer: *Footer, cx: *FooterCx) void {
    footer.action = @fromBackingInt(@as(@typeInfo(Action).@"enum".tag_type, @intCast(cx.tag())));
}

fn pick_send(footer: *Footer, cx: *FooterCx) void {
    const mods: ymui.event.Modifiers = switch (cx.event()) {
        .click => |click| click,
        else => .none,
    };
    footer.action = switch (footer.submission) {
        .stop => .stop,
        .queue => if (mods.is_command()) .steer else .send,
        else => .send,
    };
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
