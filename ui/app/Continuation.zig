//! Pending continuation banner above the prompt: shows the scheduled time, first line of
//! the prompt (full text in tooltip), and Edit message / Edit time / Cancel buttons when the
//! `continue_at` extension command is registered.

const Continuation = @This();
const std = @import("std");
const markdown = @import("markdown.zig");
const wire = @import("ymir_client").wire;
const ymui = @import("ymui");
const Context = ymui.Context;
const Error = ymui.context.Error;

pub const LABEL_BYTES_MAX: u32 = 128;
pub const PROMPT_BYTES_MAX: u32 = 2048;

pub const Operation = enum(u8) {
    edit_message,
    edit_time,
    cancel,

    pub fn label(op: Operation) []const u8 {
        return switch (op) {
            .edit_message => "Edit message",
            .edit_time => "Edit time",
            .cancel => "Cancel",
        };
    }

    pub fn command_text(op: Operation) []const u8 {
        return switch (op) {
            .edit_message => "/continue_at edit-message",
            .edit_time => "/continue_at edit-time",
            .cancel => "/continue_at cancel",
        };
    }

    pub fn tag(op: Operation) []const u8 {
        return switch (op) {
            .edit_message => "continue_edit_message",
            .edit_time => "continue_edit_time",
            .cancel => "continue_cancel",
        };
    }
};

/// Scheduled Unix timestamp in milliseconds; 0 means no continuation is pending.
at: i64 = 0,
/// True when the timer elapsed and the agent waits to become idle.
waiting: bool = false,
/// True when the active session advertised `continue_at` with `source == "extension"`.
command_registered: bool = false,
label_bytes: [LABEL_BYTES_MAX]u8 = undefined,
label_len: u16 = 0,
prompt_bytes: [PROMPT_BYTES_MAX]u8 = undefined,
prompt_len: u16 = 0,

pub fn clear(c: *Continuation) void {
    c.* = .{};
}

pub fn active(c: *const Continuation) bool {
    return c.at != 0;
}

pub fn label(c: *const Continuation) []const u8 {
    return c.label_bytes[0..c.label_len];
}

pub fn prompt(c: *const Continuation) []const u8 {
    return c.prompt_bytes[0..c.prompt_len];
}

pub fn set(
    c: *Continuation,
    at: i64,
    waiting: bool,
    time_label: []const u8,
    prompt_text: []const u8,
) void {
    c.at = at;
    c.waiting = waiting;
    const clipped_label = markdown.clip_utf8(time_label, LABEL_BYTES_MAX);
    @memcpy(c.label_bytes[0..clipped_label.len], clipped_label);
    c.label_len = @intCast(clipped_label.len);
    const clipped_prompt = markdown.clip_utf8(prompt_text, PROMPT_BYTES_MAX);
    @memcpy(c.prompt_bytes[0..clipped_prompt.len], clipped_prompt);
    c.prompt_len = @intCast(clipped_prompt.len);
}

/// Only invoke a registered extension command: a missing /command would go to the model.
pub fn set_from_commands(c: *Continuation, commands: []const wire.CommandInfo) void {
    c.command_registered = false;
    for (commands) |cmd| {
        if (std.mem.eql(u8, cmd.name, "continue_at") and
            std.mem.eql(u8, cmd.source, "extension"))
        {
            c.command_registered = true;
            return;
        }
    }
}

pub fn ready(c: *const Continuation, exited: bool, switching: bool) bool {
    if (exited or switching or c.at == 0) return false;
    return c.command_registered;
}

/// Independent of Settings' status format: a pending timer stays visible even without {status}.
pub fn draw(
    c: *const Continuation,
    ctx: *Context,
    width: f32,
    can_run: bool,
) Error!?Operation {
    if (c.at == 0 or width <= 0) return null;
    const scale = ctx.metrics.line / 20;
    const pad = 8 * scale;
    const gap = 4 * scale;
    const inner_w = @max(width - 2 * pad, 1);
    const title = if (c.waiting)
        "Waiting for the agent to become idle"
    else
        "Continuation pending";
    const time_text = c.label();
    const title_w = ctx.text_size(.small, title).width;
    const time_w = ctx.text_size(.small, time_text).width;
    const split = time_text.len > 0 and title_w + time_w + 12 * scale > inner_w;
    const ops = [_]Operation{ .edit_message, .edit_time, .cancel };

    _ = try ymui.column_begin(ctx, @src(), .{
        .tag = "continuation_card",
        .width = .{ .fixed = width },
        .padding = .sm,
        .gap = .tab_gap,
        .fill = .input,
        .border = .thin,
        .border_color = .border,
        .radius = .card,
    });
    defer ymui.column_end(ctx);

    const title_color: ymui.command.ColorToken = if (c.waiting) .warning else .text;
    if (split) {
        _ = try ymui.label(ctx, @src(), title, .{
            .tag = "continuation_title",
            .role = .small,
            .color = title_color,
            .wrap = .none,
        });
        _ = try ymui.label(ctx, @src(), time_text, .{
            .tag = "continuation_time",
            .role = .small,
            .color = .muted,
            .wrap = .none,
        });
    } else {
        _ = try ymui.row_begin(ctx, @src(), .{
            .width = .grow,
            .gap = .sm,
            .align_y = .center,
        });
        _ = try ymui.label(ctx, @src(), title, .{
            .tag = "continuation_title",
            .role = .small,
            .color = title_color,
            .wrap = .none,
        });
        try ymui.spacer(ctx, @src(), .none);
        if (time_text.len > 0) {
            _ = try ymui.label(ctx, @src(), time_text, .{
                .tag = "continuation_time",
                .role = .small,
                .color = .muted,
                .wrap = .none,
            });
        }
        ymui.row_end(ctx);
    }

    const full_prompt = c.prompt();
    const first_line = if (std.mem.findScalar(u8, full_prompt, '\n')) |nl|
        full_prompt[0..nl]
    else
        full_prompt;
    const prompt_id = try ymui.label(ctx, @src(), first_line, .{
        .tag = "continuation_prompt",
        .role = .small,
        .color = .muted,
        .wrap = .none,
    });
    if (full_prompt.len > 0) {
        const hit = try ymui.element.interact(ctx, @src(), prompt_id, .{});
        if (hit.hovered) try ymui.Tooltip.new(prompt_id).text(full_prompt).side(.above).show(ctx);
    }

    var widths: [ops.len]f32 = undefined;
    for (ops, &widths) |op, *bw| {
        bw.* = @min(ctx.text_size(.ui, op.label()).width + 12 * scale, inner_w);
    }

    var chosen: ?Operation = null;
    var index: usize = 0;
    while (index < ops.len) {
        _ = try ymui.row_begin(ctx, @src(), .{
            .key = .{ .number = index },
            .width = .grow,
            .gap = .tab_gap,
            .align_y = .center,
        });
        defer ymui.row_end(ctx);
        var row_x: f32 = 0;
        while (index < ops.len) : (index += 1) {
            if (row_x > 0 and row_x + widths[index] > inner_w) break;
            const op = ops[index];
            const pressed = try ymui.buttons.button(ctx, @src(), op.label(), .{
                .key = .{ .number = index },
                .tag = op.tag(),
                .size = .default,
                .disabled = !can_run,
            });
            if (pressed and can_run) chosen = op;
            row_x += widths[index] + gap;
        }
    }
    return chosen;
}
