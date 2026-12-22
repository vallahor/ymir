//! Extended tests for error history, undo actions, crash notices, composer-lift layout,
//! and Settings -> Advanced Recent errors.

const std = @import("std");
const titan = @import("titan");
const toasts_file = @import("toasts.zig");
const app_file = @import("../../app.zig");

const testing = std.testing;
const Toasts = toasts_file.Toasts;
const App = app_file.App;
const Context = titan.Context;

// reference: src/gui/app_toasts_test.odin:11
test "toasts: errors deduplicate, cap history at 20, and ignore undo key" {
    var t: Toasts = .{};
    t.push_error("boom", 100);
    t.push_error("boom", 200);
    t.push_error("", 300);
    try testing.expectEqual(@as(u32, 1), t.count);
    try testing.expectEqual(@as(u32, 1), t.history_count);

    for (0..toasts_file.HISTORY_MAX + 5) |i| {
        var buf: [32]u8 = undefined;
        const msg = std.mem.print(&buf, "e{d}", .{i}) catch unreachable;
        t.push_error(msg, 1000 + i * 10);
    }
    try testing.expectEqual(toasts_file.TOAST_MAX, t.count);
    try testing.expectEqual(toasts_file.HISTORY_MAX, t.history_count);
    var want_buf: [32]u8 = undefined;
    const want = std.mem.print(&want_buf, "e{d}", .{toasts_file.HISTORY_MAX + 4}) catch unreachable;
    try testing.expectEqualStrings(want, t.history[toasts_file.HISTORY_MAX - 1].text());
    try testing.expectEqual(toasts_file.Action.none, t.undo_key(true));
}

// reference: src/gui/app_toasts_test.odin:28
test "toasts: hide project undo respects text focus and restores on Cmd+Z" {
    var t: Toasts = .{};
    t.push_undo("Hidden project b", .unhide_project, "/b", "", 1, 100);
    try testing.expectEqual(@as(u32, 1), t.count);
    try testing.expectEqualStrings("Hidden project b", t.list[0].text());

    // Text field focused -> Cmd+Z stays with the text field.
    try testing.expectEqual(toasts_file.Action.none, t.undo_key(false));
    try testing.expectEqual(@as(u32, 1), t.count);

    // Unfocused -> Cmd+Z triggers the undo action and dismisses the toast.
    const action = t.undo_key(true);
    try testing.expectEqual(@as(u32, 0), t.count);
    switch (action) {
        .unhide_project => |p| {
            try testing.expectEqualStrings("/b", p.cwd.slice());
            try testing.expectEqual(@as(u32, 1), p.index);
        },
        else => return error.TestUnexpectedResult,
    }
}

// reference: src/gui/app_toasts.odin:118
test "toasts: undo actions for open_storage, reopen_session, unhide_session, and untrash" {
    var t: Toasts = .{};
    t.push_undo("Disk almost full", .open_storage, "", "", 0, 100);
    t.push_undo("Closed Auth refactor", .reopen_session, "/s/1.jsonl", "/repo", 0, 200);
    t.push_undo("Hidden session", .unhide_session, "/s/2.jsonl", "", 0, 300);
    t.push_undo("Moved to Trash", .untrash_session, "/trash/3.jsonl", "/s/3.jsonl", 0, 400);
    try testing.expectEqual(@as(u32, 4), t.count);

    // Newest undoable toast fires first (LIFO).
    const a1 = t.undo_key(true);
    switch (a1) {
        .untrash_session => |u| {
            try testing.expectEqualStrings("/trash/3.jsonl", u.dest.slice());
            try testing.expectEqualStrings("/s/3.jsonl", u.orig.slice());
        },
        else => return error.TestUnexpectedResult,
    }
    const a2 = t.undo_key(true);
    switch (a2) {
        .unhide_session => |s| try testing.expectEqualStrings("/s/2.jsonl", s.slice()),
        else => return error.TestUnexpectedResult,
    }
    const a3 = t.undo_key(true);
    switch (a3) {
        .reopen_session => |r| {
            try testing.expectEqualStrings("/s/1.jsonl", r.path.slice());
            try testing.expectEqualStrings("/repo", r.cwd.slice());
        },
        else => return error.TestUnexpectedResult,
    }
    // open_storage is not an undoable Cmd+Z action, only button click via undo_toast.
    try testing.expectEqual(toasts_file.Action.none, t.undo_key(true));
    try testing.expectEqual(toasts_file.Action.open_storage, t.undo_toast(0));
    try testing.expectEqual(@as(u32, 0), t.count);
}

// reference: src/gui/app_toasts.odin:157
test "toasts: closed_title and closing_ref pick name, cached title, or file stem" {
    try testing.expectEqualStrings("Named", toasts_file.closed_title("Named", "Cached"));
    try testing.expectEqualStrings("Cached", toasts_file.closed_title("", "Cached"));

    const None: ?toasts_file.ClosedRef = null;
    try testing.expectEqual(None, toasts_file.closing_ref(false, "/a/s.jsonl", "/p", "N", "C"));
    try testing.expectEqual(None, toasts_file.closing_ref(true, "", "/p", "N", "C"));

    const ref1 = toasts_file.closing_ref(true, "/a/my-sess.jsonl", "/p", "", "").?;
    try testing.expectEqualStrings("my-sess", ref1.title.slice());
    try testing.expectEqualStrings("/a/my-sess.jsonl", ref1.path.slice());
    try testing.expectEqualStrings("/p", ref1.cwd.slice());

    const ref2 = toasts_file.closing_ref(true, "/a/my-sess.jsonl", "/p", "Fix bug", "Fallback").?;
    try testing.expectEqualStrings("Fix bug", ref2.title.slice());
}

// reference: src/gui/app_toasts.odin:108
test "toasts: scan_unseen_crashes tracks seen marker and push_crash_notice posts toast" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;

    // Create two crash logs and one non-txt file.
    {
        var f1 = try tmp.dir.createFile(io, "2026-01-01-001.txt", .{});
        f1.close(io);
        var f2 = try tmp.dir.createFile(io, "2026-01-02-002.txt", .{});
        f2.close(io);
        var f3 = try tmp.dir.createFile(io, "readme.md", .{});
        f3.close(io);
    }

    var path_buf: [toasts_file.PATH_BYTES_MAX]u8 = undefined;
    const crash_dir = "/state/crashes";
    const first = toasts_file.scan_unseen_crashes(
        testing.allocator,
        io,
        tmp.dir,
        crash_dir,
        &path_buf,
    );
    try testing.expectEqual(@as(u32, 2), first.count);
    try testing.expectEqualStrings("/state/crashes/2026-01-02-002.txt", first.path);

    // Second scan sees zero new files because `seen` was updated.
    const second = toasts_file.scan_unseen_crashes(
        testing.allocator,
        io,
        tmp.dir,
        crash_dir,
        &path_buf,
    );
    try testing.expectEqual(@as(u32, 0), second.count);

    var t: Toasts = .{};
    t.push_crash_notice(first.count, first.path, 500);
    try testing.expectEqual(@as(u32, 1), t.count);
    try testing.expect(std.mem.indexOf(u8, t.list[0].text(), "2 new crash log") != null);
}

// reference: src/gui/app_toasts.odin:175
test "toasts: stack_base_y lifts above overlapping composer and stays at margin when clear" {
    const gpa = testing.allocator;
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{.{ .id = "s1", .title = "Main", .status = .idle }});
    try app.set_current("s1");
    app.toasts.push_error("Something failed", 0);

    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();

    // Right pane closed -> composer extends to the right edge -> toast lifts above prompt_card.
    app.panels.hidden.set(.right, true);
    _ = try t.settle(ctx, &app);
    const lifted = toasts_file.stack_base_y(ctx, 380);
    const default_base = ctx.metrics.size.height - ctx.metrics.gap(.xxl);
    try testing.expect(lifted < default_base);

    // Right pane open -> composer stops before right edge -> toast stays at bottom-right margin.
    app.panels.hidden.set(.right, false);
    _ = try t.settle(ctx, &app);
    const clear = toasts_file.stack_base_y(ctx, 380);
    try testing.expectApproxEqAbs(default_base, clear, 0.5);

    // With exited strip and right pane closed, toast lifts above ymir_exited so Restart works.
    app.panels.hidden.set(.right, true);
    app.agent_exited = true;
    _ = try t.settle(ctx, &app);
    const strip = ctx.box_of(ctx.find_tag("ymir_exited").?).?;
    const above_strip = toasts_file.stack_base_y(ctx, 380);
    try testing.expect(above_strip <= strip.y);
}

// reference: src/gui/app_toasts.odin:224
test "toasts: Recent errors renders empty state and newest-first copyable rows" {
    const gpa = testing.allocator;
    var app: App = .init(gpa);
    defer app.deinit();
    app.settings_window.open_page(.advanced);

    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 1280, .height = 800 }, 1));
    defer t.deinit();

    // Empty history shows "No errors yet".
    _ = try t.settle(ctx, &app);
    try testing.expect(std.mem.indexOf(u8, t.recorded(), "Recent errors") != null);
    try testing.expect(std.mem.indexOf(u8, t.recorded(), "No errors yet") != null);

    // Push two errors -> newest first, Copy button copies exact text.
    app.toasts.push_error("First error", 10);
    app.toasts.push_error("Second error", 20);
    _ = try t.settle(ctx, &app);
    try testing.expect(std.mem.indexOf(u8, t.recorded(), "Second error") != null);
    try testing.expect(std.mem.indexOf(u8, t.recorded(), "First error") != null);
    try t.click_tag(ctx, "copy_err");
    const frame = try titan.renderer.run_frame(ctx, &t, &app);
    try testing.expectEqualStrings("Second error", frame.bytes(frame.extras.clipboard.?));
}

fn tag_rect(ctx: *const Context, tag: []const u8) !titan.metrics.Rect {
    const id = ctx.find_tag(tag) orelse return error.TagNotFound;
    return ctx.box_of(id) orelse error.TagNotFound;
}

test "toasts: a stack above the composer leaves the controls under it to the pointer" {
    const gpa = testing.allocator;
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{.{ .id = "s1", .title = "Main", .status = .idle }});
    try app.set_current("s1");
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 900, .height = 600 }, 1));
    defer t.deinit();
    app.toasts.observe_disk(15 << 30);
    try testing.expectEqual(1, app.toasts.count);
    _ = try t.settle(ctx, &app);
    const stack = try tag_rect(ctx, "toasts");
    const card = try tag_rect(ctx, "toast");
    const composer = try tag_rect(ctx, "composer_area");
    try testing.expectEqual(composer.y - 8, card.y + card.height);
    try testing.expectEqual(900 - 24, card.x + card.width);

    try t.click_tag(ctx, "access");
    _ = try t.settle(ctx, &app);
    try testing.expect(app.palette.shown);
    try testing.expectEqual(.access, app.palette.level);
    try testing.expect(stack.y + stack.height <= composer.y);
}

test "toasts: a long text ends in an ellipsis before the close, with the whole text to read" {
    const gpa = testing.allocator;
    const long = "The disk of the cache is almost full and the host stops the oldest builds " ++
        "of each worktree until enough space is free again";
    const Kind = toasts_file.Kind;
    const metrics = [_]titan.Metrics{
        .pixels(.{ .width = 900, .height = 600 }, 1),
        .pixels(.{ .width = 1400, .height = 900 }, 1),
        .pixels(.{ .width = 1400, .height = 900 }, 2),
    };
    for (metrics) |frame| for ([_]Kind{ .info, .success, .undo, .disk, .failure }) |kind| {
        var app: App = .init(gpa);
        defer app.deinit();
        const ctx = try Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var t: titan.testing.Testing = .init(gpa, frame);
        defer t.deinit();
        app.toasts.push(kind, long, std.math.maxInt(u64));
        _ = try t.settle(ctx, &app);
        const scale = frame.line / 20;
        const close = try tag_rect(ctx, "toast_x");
        try testing.expect(close.x + close.width <= frame.size.width);
        var found = false;
        for (ctx.commands.items) |cmd| {
            if (cmd.kind != .text) continue;
            const bytes = ctx.event_text(cmd.kind.text.text);
            if (!std.mem.startsWith(u8, bytes, "The disk")) continue;
            found = true;
            const room = close.x - (cmd.box.x + cmd.box.width);
            if (kind != .failure) try testing.expect(std.mem.endsWith(u8, bytes, "…"));
            try testing.expect(room >= 16 * scale);
        }
        try testing.expect(found);
        // The pointer on the card reads the whole text.
        const card = try tag_rect(ctx, "toast");
        try testing.expectEqual(frame.size.width - 24 * scale, card.x + card.width);
        try testing.expectEqual(frame.size.height - 24 * scale, card.y + card.height);
        const point: titan.metrics.Point = .{ .x = card.x + 20 * scale, .y = card.center().y };
        try t.push(.{ .motion = .{ .position = point } });
        _ = try t.settle(ctx, &app);
        t.clock_ms += 5000;
        _ = try t.settle(ctx, &app);
        try testing.expect(std.mem.find(u8, t.recorded(), "free again") != null);
    };
}
