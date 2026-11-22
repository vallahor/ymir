//! The app state and its frame: the session sidebar, the timeline of the open session and the
//! prompt's place at the bottom. The frame reads its keys from the ymui context and draws with
//! ymui elements and the frame's Metrics only; it does no I/O. What needs the server (open a
//! session, make one) waits in `intent` for `link.perform`.

const std = @import("std");
const ymui = @import("ymui");
const ymir_client = @import("ymir_client");
const sidebar = @import("sidebar.zig");
const timeline_view = @import("timeline_view.zig");
const markdown = @import("markdown.zig");

const wire = ymir_client.wire;
const Allocator = std.mem.Allocator;
const Context = ymui.Context;
const Metrics = ymui.Metrics;
const Timeline = ymir_client.timeline.Timeline;
const assert = std.debug.assert;

/// The sessions the sidebar keeps: one page of `project/sessions`.
pub const SESSIONS_MAX: u32 = 1024;
pub const SESSION_ID_BYTES_MAX: u32 = ymir_client.client.SESSION_ID_BYTES_MAX;
/// A longer title shows its start.
pub const TITLE_BYTES_MAX: u32 = 256;

pub const Error = ymui.context.Error || Allocator.Error;
pub const FrameError = Error || error{LayoutFailed};
pub const SessionsError = Allocator.Error || error{ TooManySessions, SessionIdTooLong };

/// The pane that takes the keys.
pub const Pane = enum(u8) { sidebar, timeline };

/// Whether the sidebar shows: `auto` from the frame's width; Ctrl+B sets `shown` or `hidden`.
pub const SidebarChoice = enum(u8) { auto, shown, hidden };

/// What the frame asks of the server.
pub const Intent = union(enum) {
    none,
    /// Open the session at this index of the list.
    open: u32,
    /// Make a session in the project, then open it.
    create,
};

/// What a key does in the app.
pub const KeyCommand = enum(u8) {
    toggle_sidebar,
    switch_pane,
    up,
    down,
    enter,
    new_session,
    /// The timeline follows its end again.
    follow,
};

pub const Span = struct {
    start: u32 = 0,
    len: u32 = 0,
};

pub const SessionEntry = struct {
    id: Span,
    title: Span,
    status: wire.SessionStatus,
};

pub const App = struct {
    gpa: Allocator,
    sessions: std.ArrayList(SessionEntry) = .empty,
    /// The ids and the titles of `sessions`.
    store: std.ArrayList(u8) = .empty,
    /// The sidebar's cursor.
    selected: u32 = 0,
    current_bytes: [SESSION_ID_BYTES_MAX]u8 = undefined,
    current_len: u32 = 0,
    sidebar: SidebarChoice = .auto,
    focus: Pane = .sidebar,
    /// The open session's timeline.
    timeline: Timeline,
    view: timeline_view.View = .{},
    intent: Intent = .none,

    pub fn init(gpa: Allocator) App {
        return .{ .gpa = gpa, .timeline = .init(gpa) };
    }

    pub fn deinit(app: *App) void {
        app.sessions.deinit(app.gpa);
        app.store.deinit(app.gpa);
        app.timeline.deinit();
        app.view.deinit(app.gpa);
        app.* = undefined;
    }

    pub fn session_count(app: *const App) u32 {
        return @intCast(app.sessions.items.len);
    }

    fn text(app: *const App, span: Span) []const u8 {
        return app.store.items[span.start..][0..span.len];
    }

    pub fn session_id(app: *const App, index: u32) []const u8 {
        return app.text(app.sessions.items[index].id);
    }

    pub fn session_title(app: *const App, index: u32) []const u8 {
        return app.text(app.sessions.items[index].title);
    }

    pub fn session_status(app: *const App, index: u32) wire.SessionStatus {
        return app.sessions.items[index].status;
    }

    pub fn find_session(app: *const App, id: []const u8) ?u32 {
        for (app.sessions.items, 0..) |entry, index| {
            if (std.mem.eql(u8, app.text(entry.id), id)) return @intCast(index);
        }
        return null;
    }

    /// Replaces the list with one page of `project/sessions`; the cursor stays on the open
    /// session when the page has it.
    pub fn set_sessions(app: *App, summaries: []const wire.SessionSummary) SessionsError!void {
        if (summaries.len > SESSIONS_MAX) return error.TooManySessions;
        var bytes: usize = 0;
        for (summaries) |summary| {
            if (summary.id.len > SESSION_ID_BYTES_MAX) return error.SessionIdTooLong;
            bytes += summary.id.len + @min(summary.title.len, TITLE_BYTES_MAX);
        }
        app.sessions.clearRetainingCapacity();
        app.store.clearRetainingCapacity();
        try app.sessions.ensureTotalCapacity(app.gpa, summaries.len);
        try app.store.ensureTotalCapacity(app.gpa, bytes);
        errdefer comptime unreachable;
        for (summaries) |summary| {
            const id = app.put(summary.id);
            const title = app.put(markdown.clip_utf8(summary.title, TITLE_BYTES_MAX));
            app.sessions.appendAssumeCapacity(.{ .id = id, .title = title, .status = summary.status });
        }
        const count = app.session_count();
        app.selected = if (app.current()) |id| app.find_session(id) orelse 0 else 0;
        if (app.selected >= count) app.selected = if (count == 0) 0 else count - 1;
    }

    fn put(app: *App, bytes: []const u8) Span {
        const start: u32 = @intCast(app.store.items.len);
        app.store.appendSliceAssumeCapacity(bytes);
        return .{ .start = start, .len = @intCast(bytes.len) };
    }

    pub fn set_status(app: *App, id: []const u8, status: wire.SessionStatus) void {
        const index = app.find_session(id) orelse return;
        app.sessions.items[index].status = status;
    }

    /// The open session's id, or null.
    pub fn current(app: *const App) ?[]const u8 {
        if (app.current_len == 0) return null;
        return app.current_bytes[0..app.current_len];
    }

    pub fn is_current(app: *const App, index: u32) bool {
        const id = app.current() orelse return false;
        return std.mem.eql(u8, app.session_id(index), id);
    }

    /// Marks `id` as the open session and selects it; the timeline view starts again.
    pub fn set_current(app: *App, id: []const u8) error{SessionIdTooLong}!void {
        if (id.len == 0 or id.len > SESSION_ID_BYTES_MAX) return error.SessionIdTooLong;
        @memcpy(app.current_bytes[0..id.len], id);
        app.current_len = @intCast(id.len);
        if (app.find_session(id)) |index| app.selected = index;
        app.view.reset();
    }

    /// The intent of the last frames, which the caller now performs.
    pub fn take_intent(app: *App) Intent {
        const intent = app.intent;
        app.intent = .none;
        return intent;
    }

    pub fn sidebar_visible(app: *const App, frame_metrics: *const Metrics) bool {
        return switch (app.sidebar) {
            .auto => frame_metrics.side_panel_fits(),
            .shown => true,
            .hidden => false,
        };
    }

    /// The frame for `ymui.renderer.run_frame` (its `build`): keys first, then the screens.
    pub fn run(app: *App, ctx: *Context) Error!void {
        const frame_metrics = &ctx.metrics;
        app.take_keys(ctx);
        const show_sidebar = app.sidebar_visible(frame_metrics);
        const lines_total = frame_metrics.lines_in(frame_metrics.size.height);
        const prompt_lines = prompt_lines_of(frame_metrics);
        _ = try ymui.row_begin(ctx, @src(), .{ .tag = "app", .width = .grow, .height = .grow, .fill = .background });
        if (show_sidebar) try sidebar.draw(app, ctx, lines_total, app.focus == .sidebar);
        _ = try ymui.column_begin(ctx, @src(), .{ .width = .grow, .height = .grow });
        if (lines_total > prompt_lines) {
            try timeline_view.draw(&app.view, app.gpa, &app.timeline, ctx, .{
                .lines = lines_total - prompt_lines,
                .focused = !show_sidebar or app.focus == .timeline,
                .open = app.current() != null,
            });
        }
        try draw_prompt(ctx, prompt_lines);
        ymui.column_end(ctx);
        ymui.row_end(ctx);
    }

    fn take_keys(app: *App, ctx: *Context) void {
        var show_sidebar = app.sidebar_visible(&ctx.metrics);
        for (ctx.frame_events()) |*event| {
            if (event.handled) continue;
            const key = switch (event.data) {
                .key => |key| key,
                else => continue,
            };
            const pane: Pane = if (show_sidebar) app.focus else .timeline;
            const key_command = command_of(key, pane) orelse continue;
            ctx.handle(event, @src());
            switch (key_command) {
                .toggle_sidebar => {
                    app.sidebar = if (show_sidebar) .hidden else .shown;
                    app.focus = if (show_sidebar) .timeline else .sidebar;
                    show_sidebar = !show_sidebar;
                },
                .switch_pane => {
                    if (show_sidebar) app.focus = if (app.focus == .sidebar) .timeline else .sidebar;
                },
                .up, .down, .enter, .new_session, .follow => switch (pane) {
                    .sidebar => app.sidebar_key(key_command),
                    .timeline => app.view.key(&app.timeline, key_command),
                },
            }
        }
    }

    fn sidebar_key(app: *App, key_command: KeyCommand) void {
        const count = app.session_count();
        switch (key_command) {
            .up => app.selected -|= 1,
            .down => {
                if (app.selected + 1 < count) app.selected += 1;
            },
            .enter => {
                if (app.selected < count) {
                    app.intent = .{ .open = app.selected };
                    app.focus = .timeline;
                }
            },
            .new_session => app.intent = .create,
            .toggle_sidebar, .switch_pane, .follow => {},
        }
    }
};

/// The key map: Ctrl+B and Tab in every pane, `n` in the sidebar, End in the timeline.
pub fn command_of(key: ymui.event.Key, pane: Pane) ?KeyCommand {
    const ctrl_only: ymui.event.Modifiers = .{ .ctrl = true };
    if (key.code == .codepoint and key.codepoint == 'b' and key.mods.eql(ctrl_only)) return .toggle_sidebar;
    if (!key.mods.is_none()) return null;
    return switch (key.code) {
        .tab => .switch_pane,
        .up => .up,
        .down => .down,
        .enter => .enter,
        .end => if (pane == .timeline) .follow else null,
        .codepoint => if (pane == .sidebar and key.codepoint == 'n') .new_session else null,
        else => null,
    };
}

/// The prompt box: one text line and its border, in whole lines.
fn prompt_lines_of(frame_metrics: *const Metrics) u16 {
    const border: f32 = @floatFromInt(frame_metrics.border(.thin));
    const height = frame_metrics.line + 2 * border;
    return @intFromFloat(@ceil(height / frame_metrics.line));
}

/// The prompt's place; C2 puts the prompt in it.
fn draw_prompt(ctx: *Context, lines: u16) Error!void {
    const height = @as(f32, @floatFromInt(lines)) * ctx.metrics.line;
    _ = try ymui.box_begin(ctx, @src(), .{
        .tag = "prompt",
        .width = .grow,
        .height = .{ .fixed = height },
        .border = .thin,
        .radius = .round,
        .fill = .surface,
        .align_y = .center,
    });
    _ = try ymui.label(ctx, @src(), "Prompt", .{ .color = .faint, .wrap = .none });
    ymui.box_end(ctx);
}

/// An empty place as wide as `sample` in the text role `.ui`, one line high. A label of only
/// spaces has no height, so a blank place is a box, not a text.
pub fn blank(ctx: *Context, src: std.builtin.SourceLocation, sample: []const u8) Error!void {
    _ = try ymui.box_begin(ctx, src, .{
        .width = .{ .fixed = ctx.text_size(.ui, sample).width },
        .height = .{ .fixed = ctx.metrics.line },
    });
    ymui.box_end(ctx);
}

/// One frame of the app from a renderer's input: the per-frame call of a client's loop. The
/// events come in `input`; the commands go out in the frame, and `app.intent` holds what the
/// frame asks of the server.
pub fn frame(app: *App, ctx: *Context, input: ymui.context.Input) FrameError!ymui.Frame {
    try ymui.begin(ctx, input);
    app.run(ctx) catch |err| {
        ymui.context.cancel(ctx);
        return err;
    };
    return ymui.end(ctx);
}

comptime {
    assert(SESSION_ID_BYTES_MAX <= std.math.maxInt(u8));
}
