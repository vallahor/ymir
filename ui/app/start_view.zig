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
const timeline_layout = @import("timeline_layout.zig");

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
/// The recent list's widest, in logical px (reference draw_empty_recent,
/// src/gui/app_layout.odin:1037: `w := min(tw, 420 * S)`).
const RECENT_WIDTH_MAX = 420;
/// The bytes of a title cut to the row, with its "…".
const TITLE_SHOWN_BYTES_MAX = 512;
const TAG_BYTES_MAX = 32;
const AGE_BYTES_MAX = sidebar.TAG_BYTES_MAX;

pub const BRANCH_BYTES_MAX = 128;
pub const ERROR_BYTES_MAX = 256;

/// State of the inline "Start worktree" branch prompt on the start view.
pub const WorktreePrompt = struct {
    open: bool = false,
    busy: bool = false,
    focus_next: bool = false,
    branch_bytes: [BRANCH_BYTES_MAX]u8 = undefined,
    branch_len: u32 = 0,
    error_bytes: [ERROR_BYTES_MAX]u8 = undefined,
    error_len: u16 = 0,

    pub fn branch(prompt: *const WorktreePrompt) []const u8 {
        return std.mem.trim(u8, prompt.branch_bytes[0..prompt.branch_len], " \t\r\n");
    }

    pub fn error_text(prompt: *const WorktreePrompt) []const u8 {
        return prompt.error_bytes[0..prompt.error_len];
    }

    pub fn set_error(prompt: *WorktreePrompt, message: []const u8) void {
        const len = @min(message.len, ERROR_BYTES_MAX);
        @memcpy(prompt.error_bytes[0..len], message[0..len]);
        prompt.error_len = @intCast(len);
        prompt.busy = false;
    }

    pub fn close(prompt: *WorktreePrompt) void {
        prompt.open = false;
        prompt.busy = false;
        prompt.focus_next = false;
        prompt.branch_len = 0;
        prompt.error_len = 0;
    }
};

pub const Action = union(enum) {
    none,
    model,
    access,
    start_chat,
    start_worktree,
    setup_provider,
    /// Open the session at this index of the app's list.
    open: u32,
};

/// The start view filling the center tab body: first-run setup (when needed), recent sessions,
/// model and access chips, Start chat / Start worktree, and inline worktree branch prompt.
pub fn draw(ctx: *Context, app: *App, width: f32) Error!Action {
    std.debug.assert(ctx.metrics.unit == .pixel);
    const status: *const Status = &app.status;
    var action: Action = .none;
    _ = try ymui.column_begin(ctx, @src(), .{
        .tag = "start_view",
        .width = .grow,
        .height = .grow,
        .align_x = .center,
        .align_y = .center,
        .padding = .xl,
        .gap = .md,
    });
    defer ymui.column_end(ctx);

    const scale = ctx.metrics.line / 20;
    const inner_width = @min(@max(width - 48 * scale, 280 * scale), 460 * scale);
    _ = try ymui.column_begin(ctx, @src(), .{
        .tag = "start_view_inner",
        .width = .{ .fixed = inner_width },
        .gap = .md,
        .align_x = .center,
    });
    defer ymui.column_end(ctx);

    if (app.session_count() == 0 and app.status.model().len == 0 and
        app.palette.providers.providers_none())
    {
        if (try timeline_layout.draw_first_run(ctx)) action = .setup_provider;
    }
    if (try draw_recent(ctx, app, inner_width)) |index| action = .{ .open = index };

    _ = try ymui.row_begin(ctx, @src(), .{
        .width = .grow,
        .gap = .sm,
        .align_x = .center,
        .align_y = .center,
    });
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

    const prompt = &app.start_worktree;
    _ = try ymui.row_begin(ctx, @src(), .{
        .width = .grow,
        .gap = .sm,
        .align_x = .center,
        .align_y = .center,
    });
    if (try ymui.buttons.button(ctx, @src(), "Start chat", .{
        .tag = "start_chat",
        .variant = .primary,
        .disabled = prompt.busy,
    })) action = .start_chat;
    if (try ymui.buttons.button(ctx, @src(), "Start worktree", .{
        .tag = "start_worktree",
        .disabled = prompt.busy,
    })) {
        prompt.open = !prompt.open;
        prompt.error_len = 0;
        prompt.focus_next = prompt.open;
        ctx.refresh(@src());
    }
    ymui.row_end(ctx);

    if (prompt.open) {
        if (try draw_worktree_form(ctx, prompt)) action = .start_worktree;
    }
    return action;
}

fn draw_worktree_form(ctx: *Context, prompt: *WorktreePrompt) Error!bool {
    var submitted = false;
    _ = try ymui.column_begin(ctx, @src(), .{
        .tag = "worktree_form",
        .width = .grow,
        .gap = .sm,
    });
    defer ymui.column_end(ctx);
    _ = try ymui.row_begin(ctx, @src(), .{ .width = .grow, .gap = .sm, .align_y = .center });
    var buffer: ymui.text_input.TextBuffer = .{
        .bytes = &prompt.branch_bytes,
        .len = prompt.branch_len,
    };
    const input = try ymui.text_input.text_input(ctx, @src(), &buffer, .{
        .tag = "worktree_branch",
        .accessible_label = "Worktree branch name",
        .placeholder = "Branch name (e.g. feat/my-change)",
        .enter = .submit,
        .height = .{ .fixed = ctx.metrics.control_height(.medium) },
        .disabled = prompt.busy,
    });
    if (prompt.focus_next) {
        ctx.focus = input.id;
        prompt.focus_next = false;
    }
    prompt.branch_len = buffer.len;
    if (input.changed and !prompt.busy) prompt.error_len = 0;
    const valid = prompt.branch().len > 0 and !prompt.busy;
    const create_label = if (prompt.busy) "Creating…" else "Create";
    const create_clicked = try ymui.buttons.button(ctx, @src(), create_label, .{
        .tag = "worktree_create",
        .variant = .primary,
        .disabled = !valid,
    });
    if (try ymui.buttons.button(ctx, @src(), "Cancel", .{
        .tag = "worktree_cancel",
        .disabled = prompt.busy,
    })) {
        prompt.close();
        ctx.refresh(@src());
    }
    ymui.row_end(ctx);
    if (valid and (create_clicked or input.submitted)) {
        prompt.busy = true;
        prompt.error_len = 0;
        submitted = true;
        ctx.refresh(@src());
    }
    if (prompt.error_text().len > 0) {
        _ = try ymui.label(ctx, @src(), prompt.error_text(), .{
            .tag = "worktree_error",
            .role = .small,
            .color = .danger,
        });
    }
    return submitted;
}

/// "Continue last" and the project's recent sessions (title, age); a click opens one. Null:
/// nothing was clicked. Nothing shows when the project has no session.
/// reference: src/gui/app_layout.odin:1014 (draw_empty_recent)
fn draw_recent(ctx: *Context, app: *const App, width: f32) Error!?u32 {
    std.debug.assert(app.current() == null);
    std.debug.assert(width > 0);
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
    const scale = ctx.metrics.line / 20;
    const list_width = @min(width, RECENT_WIDTH_MAX * scale);
    const inset = ctx.metrics.gap(.sm);
    _ = try ymui.column_begin(ctx, @src(), .{
        .tag = "start_recent",
        .width = .{ .fixed = list_width },
        .gap = .xs,
    });
    defer ymui.column_end(ctx);
    _ = try ymui.row_begin(ctx, @src(), .{ .width = .grow, .padding_left = .sm });
    _ = try ymui.label(ctx, @src(), "Recent sessions", .{ .role = .small, .color = .faint });
    ymui.row_end(ctx);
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
            .width = .grow,
            .height = .{ .fixed = PALETTE_ROW * scale },
            .gap = .sm,
            .insets = .{ .left = .sm, .right = .sm },
            .fill = if (hit.hovered) .hover else .none,
            .radius = .card,
            .align_y = .center,
        });
        const active_s = app.sessions.items[index].active_s;
        var age_buffer: [AGE_BYTES_MAX]u8 = undefined;
        const age: []const u8 = if (app.side.now_s > 0 and active_s > 0)
            sidebar.age_short(app.side.now_s - active_s, &age_buffer)
        else
            "";
        // The title takes the row but its insets and the age with its gap, cut with "…".
        var room = list_width - 2 * inset;
        if (age.len > 0) room -= ctx.text_size(.small, age).width + ctx.metrics.gap(.sm);
        _ = try ymui.box_begin(ctx, @src(), .{ .width = .grow, .clip_x = true });
        const title = app.session_title(index);
        var title_buffer: [TITLE_SHOWN_BYTES_MAX]u8 = undefined;
        const named = if (title.len > 0) title else "New session";
        const shown = sidebar.fit_text(ctx, .ui, named, @max(0, room), &title_buffer);
        _ = try ymui.label(ctx, @src(), shown, .{
            .color = .text,
            .wrap = .none,
        });
        ymui.box_end(ctx);
        if (age.len > 0) {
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
