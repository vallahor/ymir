//! The start view of a project without a session. A user decision (lesson 128, 2026-11-30)
//! replaces the reference's unstarted composer: a project shows the model picker, the access
//! chip, Start chat and Start worktree. No composer and no runner exist until a start.
//! A folder open shows it also over an open session, with the project's sessions to open
//! (lesson 134, 2026-11-30).

const std = @import("std");
const ymui = @import("ymui");
const status_file = @import("status.zig");
const App = @import("app.zig").App;
const sidebar = @import("sidebar.zig");

const Context = ymui.Context;
const Error = ymui.context.Error;
const Status = status_file.Status;

const MODEL_LABEL_BYTES_MAX = status_file.MODEL_BYTES_MAX + " ·  ▾".len +
    status_file.THINKING_LABEL_BYTES_MAX;
const ACCESS_LABEL_BYTES_MAX = 64;
/// The recent sessions the view lists (reference EMPTY_RECENT, src/gui/app_layout.odin:996).
const EMPTY_RECENT = 5;
/// A recent session's row, in logical px (reference PALETTE_ROW, src/gui/app_palette.odin:24).
const PALETTE_ROW = 28;
const TAG_BYTES_MAX = 32;
const AGE_BYTES_MAX = sidebar.TAG_BYTES_MAX;

pub const Action = union(enum) {
    none,
    model,
    access,
    start_chat,
    /// Open the session at this index of the app's list.
    open: u32,
};

/// The start view in the composer's place, `width` wide: the project's newest sessions, the
/// chips, then the starts.
pub fn draw(ctx: *Context, app: *const App, width: f32) Error!Action {
    std.debug.assert(ctx.metrics.unit == .pixel);
    const status: *const Status = &app.status;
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

    if (try draw_recent(ctx, app)) |index| action = .{ .open = index };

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

/// "Continue last" and the project's recent sessions (title, age); a click opens one. Null:
/// nothing was clicked. Nothing shows when the project has no session.
/// reference: src/gui/app_layout.odin:1014 (draw_empty_recent)
fn draw_recent(ctx: *Context, app: *const App) Error!?u32 {
    std.debug.assert(app.current() == null);
    const count = app.session_count();
    if (count == 0) return null;
    var opened: ?u32 = null;
    // The session written last (the one the user was in), not the newest created.
    var last: u32 = 0;
    for (app.sessions.items, 0..) |entry, i| {
        if (entry.active_s > app.sessions.items[last].active_s) last = @intCast(i);
    }
    _ = try ymui.row_begin(ctx, @src(), .{ .width = .grow, .align_x = .center });
    if (try ymui.buttons.button(ctx, @src(), "Continue last", .{ .tag = "continue_last" })) {
        opened = last;
    }
    ymui.row_end(ctx);
    _ = try ymui.label(ctx, @src(), "Recent sessions", .{ .role = .small, .color = .faint });
    for (0..@min(count, EMPTY_RECENT)) |i| {
        const index: u32 = @intCast(i);
        const id = try ctx.make_id(@src(), .{ .number = index });
        const hit = try ymui.element.interact(ctx, @src(), id, .{ .tab = null });
        if (hit.clicked) opened = index;
        var tag_buffer: [TAG_BYTES_MAX]u8 = undefined;
        const tag = std.mem.print(&tag_buffer, "start_session_{d}", .{index}) catch unreachable;
        try ymui.element.box_open(ctx, id, .{
            .tag = tag,
            .semantic = .button,
            .width = .{ .percent = 1 },
            .height = .{ .fixed = PALETTE_ROW },
            .gap = .sm,
            .insets = .{ .left = .sm, .right = .sm },
            .fill = if (hit.hovered) .hover else .none,
            .radius = .card,
            .align_y = .center,
        });
        _ = try ymui.box_begin(ctx, @src(), .{ .width = .grow, .clip_x = true });
        const title = app.session_title(index);
        _ = try ymui.label(ctx, @src(), if (title.len > 0) title else "(empty)", .{
            .color = .text,
            .wrap = .none,
        });
        ymui.box_end(ctx);
        const active_s = app.sessions.items[index].active_s;
        if (app.side.now_s > 0 and active_s > 0) {
            var age_buffer: [AGE_BYTES_MAX]u8 = undefined;
            const age = sidebar.age_short(app.side.now_s - active_s, &age_buffer);
            _ = try ymui.label(ctx, @src(), age, .{
                .role = .small,
                .color = .faint,
                .wrap = .none,
            });
        }
        ymui.element.box_end(ctx);
    }
    return opened;
}
