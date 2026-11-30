//! The start view of a project without a session. A user decision (lesson 128, 2026-11-30)
//! replaces the reference's unstarted composer: a project shows the model picker, the access
//! chip, Start chat and Start worktree. No composer and no runner exist until a start.

const std = @import("std");
const ymui = @import("ymui");
const status_file = @import("status.zig");

const Context = ymui.Context;
const Error = ymui.context.Error;
const Status = status_file.Status;

const MODEL_LABEL_BYTES_MAX = status_file.MODEL_BYTES_MAX + " ·  ▾".len +
    status_file.THINKING_LABEL_BYTES_MAX;
const ACCESS_LABEL_BYTES_MAX = 64;

pub const Action = enum { none, model, access, start_chat };

/// The start view in the composer's place, `width` wide: the chips, then the starts.
pub fn draw(ctx: *Context, status: *const Status, width: f32) Error!Action {
    std.debug.assert(ctx.metrics.unit == .pixel);
    var action: Action = .none;
    _ = try ymui.column_begin(ctx, @src(), .{
        .tag = "start_view",
        .width = .{ .fixed = width },
        .padding = .md,
        .gap = .sm,
        .fill = .raised,
        .radius = .card,
    });
    defer ymui.column_end(ctx);

    _ = try ymui.row_begin(ctx, @src(), .{ .width = .grow, .gap = .sm, .align_y = .center });
    var thinking: [status_file.THINKING_LABEL_BYTES_MAX]u8 = undefined;
    const level = status.thinking_label(&thinking);
    const name = status.model_chip_name();
    var model_buffer: [MODEL_LABEL_BYTES_MAX]u8 = undefined;
    const model = if (name.len == 0)
        "Select model ▾"
    else if (level) |value|
        std.mem.print(&model_buffer, "{s} · {s} ▾", .{ name, value }) catch unreachable
    else
        std.mem.print(&model_buffer, "{s} ▾", .{name}) catch unreachable;
    if (try ymui.button(ctx, @src(), model, .{ .tag = "model", .role = .small })) {
        action = .model;
    }
    // The host's default mode until the project has its own, as the draft footer shows it.
    const mode = if (status.current[status_file.MODE_SETTING] == null)
        "Auto · sandbox"
    else
        status.access_label();
    var access_buffer: [ACCESS_LABEL_BYTES_MAX]u8 = undefined;
    const access = std.mem.print(&access_buffer, "{s} ▾", .{mode}) catch unreachable;
    if (try ymui.button(ctx, @src(), access, .{ .tag = "access", .role = .small })) {
        action = .access;
    }
    ymui.row_end(ctx);

    _ = try ymui.row_begin(ctx, @src(), .{ .width = .grow, .gap = .sm, .align_y = .center });
    if (try ymui.buttons.button(ctx, @src(), "Start chat", .{
        .tag = "start_chat",
        .variant = .primary,
    })) action = .start_chat;
    // No wire method makes a worktree yet (a wire gap): the choice shows, off.
    _ = try ymui.buttons.button(ctx, @src(), "Start worktree", .{
        .tag = "start_worktree",
        .disabled = true,
    });
    ymui.row_end(ctx);
    return action;
}
