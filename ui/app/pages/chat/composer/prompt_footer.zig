//! Controls inside the prompt card. The host supplies the model, access mode and sandbox.
const std = @import("std");
const titan = @import("titan");
const view_key = @import("../../../state/view_key.zig");
const status_file = @import("../../../layouts/status/status.zig");
const menu = @import("slash_menu.zig");
const Context = titan.Context;
const Error = titan.context.Error;
const Icon = titan.command.Icon;
const ColorToken = titan.command.ColorToken;
const elements = titan.elements;
const Element = elements.Element;
const Window = elements.Window;
const div = elements.div;
const FooterCx = elements.Cx(Footer);
const MODEL_LABEL_BYTES_MAX = status_file.MODEL_BYTES_MAX + " ·  ▾".len +
    status_file.THINKING_LABEL_BYTES_MAX;

pub const Action = enum { none, model, access, send, steer, stop, mic, mic_cancel, pick_files };
pub const Voice = enum(u8) { off, idle, permission, recording, decoding };
pub const VoiceHud = struct {
    pub const BARS: usize = 8;
    state: Voice = .idle,
    elapsed_s: u32 = 0,
    /// Recent audio level bars in 0..100 (oldest to newest).
    levels: [BARS]u8 = @splat(0),
    /// Incremented whenever `levels` updates so retained footer layout refreshes.
    level_gen: u32 = 0,
};
pub const Submission = enum(u8) {
    empty,
    send,
    queue,
    stop,

    fn tip(state: Submission) []const u8 {
        return switch (state) {
            .empty => "Type a prompt to send it",
            .send => "Send prompt",
            .queue => "Queue prompt for the running turn · Esc stops the turn",
            .stop => "Stop",
        };
    }
};
/// The controls from left to right: Tab visits them in this order.
const Control = enum { attach, model, access, voice_cancel, mic, send, stop };
pub const STOPS_MAX = std.meta.tags(Control).len;

/// The controls of this frame that Tab can reach; a control that is off is not a stop.
pub fn tab_stops(ctx: *const Context, buffer: *[STOPS_MAX]titan.Id) []titan.Id {
    var count: usize = 0;
    for (std.meta.tags(Control)) |which| {
        const id = ctx.find_tag(@tagName(which)) orelse continue;
        if (!ctx.tabs.holds(id)) continue;
        buffer[count] = id;
        count += 1;
    }
    return buffer[0..count];
}

pub fn diameter(metrics: *const titan.Metrics) f32 {
    return switch (metrics.unit) {
        .cell => 1,
        .pixel => @as(f32, @floatFromInt(metrics.space(.lg) + metrics.space(.xl))),
    };
}

pub fn height(metrics: *const titan.Metrics) f32 {
    const pad: f32 = @floatFromInt(metrics.space(.md));
    return diameter(metrics) + if (metrics.unit == .pixel) pad else 0;
}

// The four gaps keep the glyphs, not the edges of their hit targets, apart.
const Gap = enum(u8) { attach_model = 5, hint_access = 6, access_mic = 1, mic_send = 11 };

const Widths = struct { model: f32, access: f32 };

fn chip_widths(metrics: *const titan.Metrics, card: f32, advances: Widths) Widths {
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
    const room = controls_room(metrics, card);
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

/// The room that the model chip, the hint and the access chip share, in pixels.
fn controls_room(metrics: *const titan.Metrics, card: f32) f32 {
    const d = diameter(metrics);
    const inset: f32 = @floatFromInt(metrics.space(.md));
    const gaps = comptime total: {
        var sum: u8 = 0;
        for (std.enums.values(Gap)) |item| sum += @backingInt(item);
        break :total sum;
    };
    return card - 3 * d - gaps * (d / 28) - 2 * inset;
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
    voice: VoiceHud,
) Error!Action {
    const pixels = ctx.metrics.unit == .pixel;
    const pad: titan.metrics.Space = if (pixels) .md else .none;
    var tree = elements.open(ctx);
    defer tree.close();
    // The controls mount a view with listeners inside the row: free the builders.
    const row = try tree.begin_free(ctx, div().tag("composer_footer").w(.grow)
        .h(.{ .fixed = height(&ctx.metrics) }).px(pad).pb(pad).gap(if (pixels) .none else .sm)
        .items_center().overflow_x_hidden());
    defer row.end(ctx);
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
    const access_mode_icon = access_chip_icon(status, project_draft);
    const state_key = (@as(u64, @backingInt(submission)) << 1) | @intFromBool(recalled);
    const icon_key: u64 = if (access_mode_icon) |ic| @as(u64, @backingInt(ic)) + 1 else 0;
    const controls_key = ((@as(u64, @backingInt(voice.state)) << 12) |
        (@as(u64, @intFromBool(model_known)) << 10) |
        (@as(u64, @intFromBool(project_draft)) << 9) |
        (@as(u64, @intFromBool(attach_open != null)) << 8) |
        (icon_key << 48)) ^
        (if (voice.state == .recording)
            (@as(u64, voice.elapsed_s) << 20) ^ (@as(u64, voice.level_gen) << 36)
        else
            0);
    if (try titan.view.begin(ctx, @src(), key ^ state_key ^ controls_key)) {
        defer titan.view.end(ctx);
        var access_buffer: [72]u8 = undefined;
        const access = std.mem.print(&access_buffer, "{s} ▾", .{mode_chip.text}) catch unreachable;
        var model_buffer: [MODEL_LABEL_BYTES_MAX]u8 = undefined;
        const model = if (name.len == 0)
            (if (model_known) "Select model ▾" else "")
        else if (level) |value|
            std.mem.print(&model_buffer, "{s} · {s} ▾", .{ name, value }) catch unreachable
        else
            std.mem.print(&model_buffer, "{s} ▾", .{name}) catch unreachable;
        const access_icon_pad: f32 = if (pixels and access_mode_icon != null)
            @as(f32, @floatFromInt(ctx.metrics.space(.lg) + ctx.metrics.space(.xs)))
        else
            0;
        const widths = chip_widths(&ctx.metrics, width, .{
            .model = ctx.text_size(.small, model).width,
            .access = ctx.text_size(.small, access).width + access_icon_pad,
        });
        const hint = if (recalled)
            "Esc restores draft"
        else if (submission == .queue) "Enter queues · ⌘Enter steers" else "";
        // A hint that does not fit is not drawn: a fragment tells nothing.
        const hint_room = controls_room(&ctx.metrics, width) - widths.model - widths.access;
        const hint_fits = pixels and ctx.text_size(.small, hint).width <= hint_room;
        var footer: Footer = .{
            .submission = submission,
            .voice = voice,
            .width = width,
            .hint = if (hint_fits) hint else "",
            .stopping = stopping,
            .attach = attach_open != null,
            .model = model,
            .access = access,
            .access_color = mode_chip.color,
            .access_icon = access_mode_icon,
            .widths = widths,
        };
        try elements.mount(ctx, Footer, &footer, render);
        if (footer.attach_toggled) attach_open.?.* = !attach_open.?.*;
        action = footer.action;
    }
    if (attach_open) |open| {
        if (ctx.find_tag(@tagName(Control.attach))) |anchor| {
            const result = try titan.Menu.new().side(.above).show(ctx, @src(), anchor, open, &.{
                .{ .label = "Attach files…" },
            });
            if (result.picked != null) action = .pick_files;
        }
    }
    return action;
}

/// The inputs of one build of the controls, and what their listeners chose.
const Footer = struct {
    voice: VoiceHud,
    width: f32,
    submission: Submission,
    /// The text between the chips; empty: none.
    hint: []const u8,
    stopping: bool,
    /// Attachments can be added: the paperclip opens the attach menu.
    attach: bool,
    model: []const u8,
    access: []const u8,
    access_color: ColorToken,
    access_icon: ?Icon = null,
    widths: Widths,
    action: Action = .none,
    attach_toggled: bool = false,
};

/// The look of the chips under the pointer.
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
    const attach = glyph(.attach, .paperclip, d, attach_tip).disabled(!footer.attach);
    _ = row.child(if (footer.attach) attach.on_click(cx.listener(toggle_attach)) else attach);
    if (footer.model.len != 0) {
        if (pixels) _ = row.child(gap(.attach_model, scale));
        _ = row.child(chip(.model, footer.model, footer.widths.model, .muted, null)
            .on_click(cx.listener_with(pick, @backingInt(Action.model))));
    }
    if (footer.voice.state == .recording) {
        const show_bars = pixels and footer.width >= metrics.side_panel_width * 2;
        var timer_buf: [16]u8 = undefined;
        const mins = footer.voice.elapsed_s / 60;
        const secs = footer.voice.elapsed_s % 60;
        const timer_text = std.mem.print(&timer_buf, "{d}:{d:0>2}", .{ mins, secs }) catch "0:00";
        var status = div().tag("voice_status").flex_row().items_center().gap(.text_pad)
            .pl(if (pixels) .sm else .none);
        if (show_bars) {
            const bars_h = metrics.gap(.lg);
            const bar_w = metrics.gap(.xs);
            const min_bar = metrics.gap(.xs);
            const span_h = @max(min_bar, bars_h - min_bar);
            var bars = div().tag("voice_bars").flex_row().items_center().gap(.xs)
                .h(.{ .fixed = bars_h });
            for (footer.voice.levels, 0..) |lvl, bi| {
                const frac = @as(f32, @floatFromInt(@min(lvl, 100))) / 100.0;
                const bar_h = min_bar + frac * span_h;
                _ = bars.child(div().key(bi).w(.{ .fixed = bar_w })
                    .h(.{ .fixed = bar_h }).rounded(.pill).bg(.danger));
            }
            _ = status.child(bars);
        }
        _ = status.child(elements.fmt_text("{s}", .{timer_text}).tag("voice_timer")
            .text_role(.small).text_color(.danger).whitespace_nowrap());
        _ = row.child(div().w_full().items_center()
            .overflow_x_hidden().child(status));
    } else if (footer.voice.state == .decoding) {
        const status = div().tag("voice_status").flex_row().items_center()
            .pl(if (pixels) .sm else .none)
            .child(elements.text("Transcribing…")
            .text_role(.small).text_color(.muted).whitespace_nowrap());
        _ = row.child(div().w_full().items_center()
            .overflow_x_hidden().child(status));
    } else if (footer.hint.len > 0) {
        _ = row.child(div().w_full().overflow_x_hidden().child(elements.text(footer.hint)
            .tag("prompt_hint").text_role(.small).text_color(.faint_text).whitespace_nowrap()));
    } else _ = row.child(div().w_full().h_full());
    if (pixels) _ = row.child(gap(.hint_access, scale));
    const access_el = chip(
        .access,
        footer.access,
        footer.widths.access,
        footer.access_color,
        footer.access_icon,
    );
    _ = row.child(access_el.on_click(cx.listener_with(pick, @backingInt(Action.access))));
    if (footer.voice.state == .recording) {
        if (pixels) _ = row.child(gap(.access_mic, scale));
        _ = row.child(glyph(.voice_cancel, .close, d, "Cancel dictation · Esc")
            .accessible_label("Cancel dictation")
            .on_click(cx.listener_with(pick, @backingInt(Action.mic_cancel))));
    }
    if (pixels) _ = row.child(gap(.access_mic, scale));
    const mic_tip = switch (footer.voice.state) {
        .idle => "Start recording",
        .permission => "Waiting for microphone permission",
        .recording => "Stop and transcribe",
        .decoding => "Transcribing…",
        .off => "Voice input is unavailable",
    };
    var mic_el = glyph(.mic, .mic, d, mic_tip)
        .disabled(footer.voice.state == .off or footer.voice.state == .permission or
            footer.voice.state == .decoding)
        .on_click(cx.listener_with(pick, @backingInt(Action.mic)));
    if (footer.voice.state == .recording) mic_el = mic_el.danger().selected(true);
    _ = row.child(mic_el);
    if (pixels) _ = row.child(gap(.mic_send, scale));
    const stop = submission == .stop;
    const enabled = if (stop)
        !footer.stopping
    else
        submission != .empty;
    const tip = if (stop and footer.stopping)
        "Stopping — waiting for the agent to end the run"
    else
        submission.tip();
    const icon: Icon = if (stop) .square else if (submission == .queue) .clock else .arrow_up;
    const action: Action = if (stop) .stop else .send;
    const which: Control = if (stop) .stop else .send;
    if (pixels) {
        const sem = titan.themes.tokens_of(&window.context().options.theme);
        const fill = if (!enabled)
            sem.selection
        else if (stop)
            sem.btn_danger_bg
        else
            sem.btn_primary_bg;
        const border_col = if (!enabled)
            sem.border
        else if (stop)
            sem.btn_danger_border
        else
            sem.btn_primary_border;
        const icon_color: ColorToken = if (!enabled)
            .faint_text
        else if (stop)
            .danger
        else
            .strong;
        const cta = div().id(@tagName(which)).tag(@tagName(which)).semantic(.button)
            .accessible_label(tip).tooltip_with(tip, .{ .side = .above })
            .w(.{ .fixed = d }).h(.{ .fixed = d }).rounded(.pill)
            .justify_center().items_center()
            .bg(if (!enabled) .off else if (stop) .danger else .selection)
            .fill_override(fill).border(.thin).border_color(if (stop) .danger else .border_focus)
            .border_override(border_col).overlay_border()
            .focusable().focus(.{ .border_kind = .focus })
            .disabled(!enabled)
            .child(elements.text(icon.glyph()).icon(icon).text_color(icon_color)
                .whitespace_nowrap())
            .on_click(cx.listener_with(pick, @backingInt(action)));
        return row.child(cta);
    }
    return row.child(glyph(which, icon, d, tip).primary().disabled(!enabled)
        .on_click(cx.listener_with(pick, @backingInt(action))));
}

fn access_icon(mode: status_file.Mode) Icon {
    return switch (mode) {
        .read_only => .lock,
        .ask => .shield,
        .auto => .circle_check,
        .full => .triangle_alert,
    };
}

/// Derives the leading icon for the access chip in lockstep with `status.mode_chip`.
fn access_chip_icon(status: *const status_file.Status, project_draft: bool) ?Icon {
    switch (status.gate_state) {
        .no_gate, .unverified => return null,
        .pending => return access_icon(status.pending_mode),
        .ok => {},
    }
    if (status.policy_enabled == .off) return null;
    if (status.current[status_file.MODE_SETTING]) |raw| {
        return access_icon(@fromBackingInt(raw));
    }
    return if (project_draft) access_icon(.auto) else null;
}

fn gap(which: Gap, scale: f32) Element {
    return div().w(.{ .fixed = @as(f32, @floatFromInt(@backingInt(which))) * scale });
}

/// A control box: its id and tag are its name; it fills the height of the row.
fn control(which: Control, width: f32, tip: []const u8) Element {
    const pixels = elements.active_window().context().metrics.unit == .pixel;
    const box = div().id(@tagName(which)).tag(@tagName(which)).semantic(.button)
        .w(.{ .fixed = width }).h_full().items_center().overflow_x_hidden();
    // In cells Tab goes on to the next pane.
    if (pixels) _ = box.focusable().overlay_border().border_color(.focus)
        .focus(.{ .border_kind = .focus });
    return box
        .tooltip_with(tip, .{ .side = .above });
}

/// A round target with a centered glyph: attach, mic, send and stop.
fn glyph(which: Control, icon: Icon, d: f32, tip: []const u8) Element {
    const button = titan.components.IconButton.round(@tagName(which), icon, d)
        .tag(@tagName(which)).accessible_label(tip).tooltip_with(tip, .{ .side = .above });
    // In cells Tab goes on to the next pane.
    const pixels = elements.active_window().context().metrics.unit == .pixel;
    return if (pixels) button else button.no_tab_stop();
}

/// The model or the access chip. In pixels a text that does not fit is cut, and the tooltip
/// gives the full label.
fn chip(
    which: Control,
    label: []const u8,
    width: f32,
    color: ColorToken,
    lead_icon: ?Icon,
) Element {
    const ctx = elements.active_window().context();
    const pixels = ctx.metrics.unit == .pixel;
    const padding: f32 = @floatFromInt(ctx.metrics.space(.md));
    const icon_room: f32 = if (pixels and lead_icon != null)
        @floatFromInt(ctx.metrics.space(.lg) + ctx.metrics.space(.xs))
    else
        0;
    var buffer: [menu.DETAIL_BYTES_MAX]u8 = undefined;
    const visible = if (pixels)
        menu.fit_text(ctx, label, @max(0, width - 2 * padding - icon_room), &buffer)
    else
        label;
    // fit_text returns the original slice when it fits. Byte length alone is ambiguous
    // when a three-byte ellipsis replaces the last one or two characters.
    const cut = visible.ptr != label.ptr;
    const box = control(which, width, if (cut) label else "").text_role(.small).text_color(color)
        .accessible_label(if (which == .model) "Model" else "Access")
        .hover(HOVER);
    if (pixels) {
        if (lead_icon) |ic| {
            _ = box.gap(.xs).child(elements.text(ic.glyph()).icon(ic).icon_size(.small)
                .text_color(color).whitespace_nowrap());
        }
    }
    _ = box.child(elements.fmt_text("{s}", .{visible}).whitespace_nowrap());
    return if (pixels) box.px(.md).rounded(.group) else box.justify_center().rounded(.pill);
}

fn toggle_attach(footer: *Footer, _: *FooterCx) void {
    footer.attach_toggled = true;
}

/// The listener tag is the action; Cmd on Send while a turn runs steers it.
fn pick(footer: *Footer, cx: *FooterCx) void {
    const action: Action = @fromBackingInt(@as(std.meta.Tag(Action), @intCast(cx.tag())));
    const command = switch (cx.event()) {
        .click => |mods| mods.is_command(),
        else => false,
    };
    const steer = action == .send and footer.submission == .queue and command;
    footer.action = if (steer) .steer else action;
}

test "prompt footer: measure chips in logical points with two physical pixels of slack" {
    var metrics = titan.Metrics.pixels(.{ .width = 1400, .height = 900 }, 1);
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
    const metrics = titan.Metrics.pixels(.{ .width = 820, .height = 700 }, 1);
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

test "prompt footer: access_chip_icon matches status.mode_chip for every gate and policy state" {
    var s: status_file.Status = .{};
    // Unset non-draft has no leading icon.
    try std.testing.expectEqual(@as(?Icon, null), access_chip_icon(&s, false));
    // Project draft with null mode labels "Auto" -> circle_check, not shield.
    try std.testing.expectEqual(@as(?Icon, .circle_check), access_chip_icon(&s, true));
    // Active modes map to their distinct icons.
    s.set_setting(.{ .key = "mode", .value = .{ .string = "read-only" } });
    try std.testing.expectEqual(@as(?Icon, .lock), access_chip_icon(&s, false));
    s.set_setting(.{ .key = "mode", .value = .{ .string = "ask" } });
    try std.testing.expectEqual(@as(?Icon, .shield), access_chip_icon(&s, false));
    s.set_setting(.{ .key = "mode", .value = .{ .string = "auto" } });
    try std.testing.expectEqual(@as(?Icon, .circle_check), access_chip_icon(&s, false));
    s.set_setting(.{ .key = "mode", .value = .{ .string = "full" } });
    try std.testing.expectEqual(@as(?Icon, .triangle_alert), access_chip_icon(&s, false));
    // Pending mode shows pending_mode icon, not stale current mode icon.
    s.gate_state = .pending;
    s.pending_mode = .read_only;
    try std.testing.expectEqual(@as(?Icon, .lock), access_chip_icon(&s, false));
    // No security gate and unverified omit any mode icon.
    s.gate_state = .no_gate;
    try std.testing.expectEqual(@as(?Icon, null), access_chip_icon(&s, false));
    s.gate_state = .unverified;
    try std.testing.expectEqual(@as(?Icon, null), access_chip_icon(&s, false));
    // Policy off omits any active mode icon.
    s.gate_state = .ok;
    s.policy_enabled = .off;
    try std.testing.expectEqual(@as(?Icon, null), access_chip_icon(&s, false));
}
