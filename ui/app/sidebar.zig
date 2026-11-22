//! The session sidebar: the project's sessions in a scroll list, the open session marked, each
//! with its status. Up and Down select, Enter or a click opens, `n` makes a session.

const std = @import("std");
const ymui = @import("ymui");
const ymir_client = @import("ymir_client");
const app_file = @import("app.zig");

const wire = ymir_client.wire;
const Context = ymui.Context;
const App = app_file.App;
const Error = app_file.Error;

const OPEN_MARK = app_file.OPEN_MARK;

/// The bytes of a row's test tag (`session_N`).
const TAG_BYTES_MAX = 24;

pub fn draw(app: *App, ctx: *Context, lines: u16, focused: bool) Error!void {
    const line = ctx.metrics.line;
    _ = try ymui.column_begin(ctx, @src(), .{
        .tag = "sidebar",
        .width = .{ .fixed = ctx.metrics.side_panel_width },
        .height = .grow,
        .fill = .surface,
        .border = .thin,
        .border_sides = .{ .left = false, .top = false, .bottom = false },
    });
    // The header and the empty list start where a row's title starts: after the open mark.
    _ = try ymui.row_begin(ctx, @src(), .{
        .width = .grow,
        .height = .{ .fixed = line },
        .gap = .sm,
        .align_y = .center,
    });
    try app_file.blank(ctx, @src(), OPEN_MARK);
    _ = try ymui.label(ctx, @src(), "Sessions", .{ .role = .bold, .wrap = .none });
    try ymui.spacer(ctx, @src(), .none);
    _ = try ymui.label(ctx, @src(), "n new", .{ .color = .muted, .wrap = .none });
    ymui.row_end(ctx);
    const count = app.session_count();
    if (lines > 1 and count == 0) {
        _ = try ymui.row_begin(ctx, @src(), .{
            .width = .grow,
            .height = .{ .fixed = line },
            .gap = .sm,
        });
        try app_file.blank(ctx, @src(), OPEN_MARK);
        _ = try ymui.label(ctx, @src(), "No sessions", .{ .color = .muted, .wrap = .none });
        ymui.row_end(ctx);
    } else if (lines > 1) {
        try draw_list(app, ctx, lines - 1, focused);
    }
    ymui.column_end(ctx);
}

fn draw_list(app: *App, ctx: *Context, lines: u16, focused: bool) Error!void {
    const count = app.session_count();
    std.debug.assert(app.selected < count);
    const window = try ymui.scroll.scroll_list_begin(ctx, @src(), count, .{
        .tag = "sessions",
        .rows = lines,
        .reveal = app.selected,
    });
    for (window.first..window.end) |index_usize| {
        const index: u32 = @intCast(index_usize);
        const id = try ctx.make_id(@src(), .{ .number = index });
        const hit = try ymui.element.interact(ctx, @src(), id, .{ .tab = null });
        if (hit.clicked) {
            app.selected = index;
            app.intent = .{ .open = index };
            app.focus = .composer;
        }
        const selected = index == app.selected;
        var tag_buffer: [TAG_BYTES_MAX]u8 = undefined;
        const tag = std.mem.print(&tag_buffer, "session_{d}", .{index}) catch unreachable;
        try ymui.element.box_open(ctx, id, .{
            .tag = tag,
            // A part of the list, not `.grow`: a grow row in a clipped list takes the width of
            // the widest row, and the status would leave the list.
            .width = .{ .percent = 1 },
            .height = .{ .fixed = ctx.metrics.line },
            .gap = .sm,
            .align_y = .center,
            .fill = if (selected and focused) .selection else if (selected) .raised else if (hit.hovered) .hover else .none,
        });
        const current = app.is_current(index);
        if (current) {
            _ = try ymui.label(ctx, @src(), OPEN_MARK, .{ .color = .accent, .wrap = .none });
        } else {
            try app_file.blank(ctx, @src(), OPEN_MARK);
        }
        // The title takes the width the status leaves, and a long title is cut at its edge.
        _ = try ymui.box_begin(ctx, @src(), .{ .width = .grow, .clip_x = true });
        const title = app.session_title(index);
        _ = try ymui.label(ctx, @src(), if (title.len > 0) title else app.session_id(index), .{
            .color = if (current) .strong else .text,
            .wrap = .none,
        });
        ymui.box_end(ctx);
        const status = app.session_status(index);
        _ = try ymui.label(ctx, @src(), @tagName(status), .{ .color = status_color(status), .wrap = .none });
        ymui.box_end(ctx);
    }
    ymui.scroll.scroll_list_end(ctx);
}

fn status_color(status: wire.SessionStatus) ymui.command.ColorToken {
    return switch (status) {
        .running => .accent,
        .idle => .muted,
        .interrupted => .warning,
    };
}
