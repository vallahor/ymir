//! The draft limits in the app: a refused draft stays in the composer, the notice opens the list
//! of the drafts, and a discard makes room.

const std = @import("std");
const titan = @import("titan");
const App = @import("../../app.zig").App;
const Intent = @import("../../app.zig").Intent;
const composer_file = @import("../../pages/chat/composer/composer.zig");
const DraftsDialog = @import("DraftsDialog.zig");

const Context = titan.Context;
const Testing = titan.testing.Testing;
const gpa = std.testing.allocator;
const testing = std.testing;

const DRAFTS_MAX = composer_file.DRAFTS_MAX;
const NOW_MS = 1_800_000_000_000;
const HOUR_MS = 3_600_000;
const LONG_LINE: [150]u8 = @bitCast(@as([30][5]u8, @splat("word ".*)));
const LONG_NAME: [150]u8 = @bitCast(@as([30][5]u8, @splat("name ".*)));

const Screen = struct {
    app: App,
    ctx: *Context,
    t: Testing,

    /// `s_cur` is open with a text in the box; `count` other sessions have the draft `body`.
    fn init(screen: *Screen, width: f32, height: f32, count: u32, body: []const u8) !void {
        screen.app = .init(gpa);
        errdefer screen.app.deinit();
        const app = &screen.app;
        app.wall_ms = NOW_MS;
        try app.set_sessions(&.{
            .{ .id = "s_cur", .title = "Current", .status = .idle },
            .{ .id = "s_next", .title = "Next", .status = .idle },
            .{ .id = "s_0", .title = "Fix the parser", .status = .idle },
        });
        try app.set_current("s_cur");
        var buffer: [16]u8 = undefined;
        for (0..count) |index| {
            const key = try std.mem.print(&buffer, "s_{d}", .{index});
            app.composer.wall_ms = NOW_MS - HOUR_MS * @as(i64, count - @as(u32, @intCast(index)));
            try app.composer.put_draft(gpa, key, body, 0);
        }
        app.composer.set_text("my new text");
        app.focus = .composer;
        screen.ctx = try Context.create(gpa, .{});
        errdefer screen.ctx.destroy(gpa);
        screen.t = .init(gpa, .pixels(.{ .width = width, .height = height }, 1));
        try screen.settle();
    }

    fn deinit(screen: *Screen) void {
        screen.t.deinit();
        screen.ctx.destroy(gpa);
        screen.app.deinit();
    }

    fn settle(screen: *Screen) !void {
        _ = try screen.t.settle(screen.ctx, &screen.app);
    }

    fn shows(screen: *Screen, text: []const u8) bool {
        return std.mem.find(u8, screen.t.recorded(), text) != null;
    }

    /// The user goes to `s_next`; the text stays in the box and no draft goes.
    fn expect_refused(screen: *Screen, count: u32) !void {
        const app = &screen.app;
        app.ask(.{ .open = app.find_session("s_next").? });
        try testing.expectEqual(Intent.none, app.take_intent());
        try testing.expectEqualStrings("s_cur", app.current().?);
        try testing.expectEqualStrings("my new text", app.composer.text());
        try testing.expectEqual(count, app.composer.draft_count());
        try screen.settle();
        try testing.expect(screen.ctx.find_tag("notice_review_drafts") != null);
    }

    fn expect_saved(screen: *Screen) !void {
        const app = &screen.app;
        app.ask(.{ .open = app.find_session("s_next").? });
        try testing.expectEqual(Intent{ .open = app.find_session("s_next").? }, app.take_intent());
        const before = app.composer.draft_count();
        try app.set_current("s_next");
        try testing.expectEqual(before + 1, app.composer.draft_count());
        try app.set_current("s_cur");
        try testing.expectEqualStrings("my new text", app.composer.text());
    }
};

test "drafts: the mouse discards drafts at the limit, and the new draft is saved" {
    for ([_][2]f32{ .{ 1400, 900 }, .{ 900, 600 } }) |size| {
        var screen: Screen = undefined;
        try screen.init(size[0], size[1], DRAFTS_MAX, "\n  first line\nsecond line");
        defer screen.deinit();
        const app = &screen.app;
        try screen.expect_refused(DRAFTS_MAX);
        try testing.expect(std.mem.startsWith(u8, app.composer.notice(), "Draft limit (200)"));

        try screen.t.click_tag(screen.ctx, "notice_review_drafts");
        try screen.settle();
        try testing.expect(app.drafts_dialog.open);
        // The whole dialog is in the window.
        const button = screen.ctx.box_of(screen.ctx.find_tag("drafts_discard").?).?;
        try testing.expect(button.y + button.height <= size[1]);
        try testing.expect(screen.shows("Fix the parser"));
        try testing.expect(screen.shows("first line"));
        try testing.expect(!screen.shows("second line"));
        try testing.expect(screen.shows("8d"));

        // With no selection the button does nothing.
        try screen.t.click_tag(screen.ctx, "drafts_discard");
        try screen.settle();
        try testing.expectEqual(DRAFTS_MAX, app.composer.draft_count());

        try screen.t.click_tag(screen.ctx, "drafts_row");
        try screen.settle();
        try screen.t.click_tag(screen.ctx, "drafts_discard");
        try screen.settle();
        try testing.expectEqual(DRAFTS_MAX - 1, app.composer.draft_count());
        const oldest = app.composer.drafts.items[0];
        try testing.expectEqualStrings("s_1", app.composer.draft_key(oldest));
        // There is room again: the list and the notice go, the text stays.
        try testing.expect(!app.drafts_dialog.open);
        try testing.expectEqualStrings("", app.composer.notice());
        try testing.expectEqualStrings("my new text", app.composer.text());
        try screen.expect_saved();
    }
}

/// `text` has a start of `word` before an ellipsis.
fn ends_cut(text: []const u8, word: []const u8) bool {
    var rest = text;
    while (std.mem.find(u8, rest, "…")) |at| : (rest = rest[at + "…".len ..]) {
        for (1..word.len + 1) |len| {
            if (std.mem.endsWith(u8, rest[0..at], word[0..len])) return true;
        }
    }
    return false;
}

test "drafts: a long name and a long first line end with an ellipsis, and the age stays" {
    for ([_][2]f32{ .{ 1400, 900 }, .{ 900, 600 } }) |size| {
        var screen: Screen = undefined;
        try screen.init(size[0], size[1], 2, &LONG_LINE);
        defer screen.deinit();
        const app = &screen.app;
        try app.set_sessions(&.{
            .{ .id = "s_cur", .title = "Current", .status = .idle },
            .{ .id = "s_0", .title = &LONG_NAME, .status = .idle },
        });
        app.drafts_dialog.show();
        try screen.settle();
        const recorded = screen.t.recorded();
        const dialog = recorded[std.mem.find(u8, recorded, "Oldest first.").?..];
        try testing.expect(ends_cut(dialog, "name "));
        try testing.expect(ends_cut(dialog, "word "));
        const list = screen.ctx.box_of(screen.ctx.find_tag("drafts_list").?).?;
        const at = screen.ctx.box_of(screen.ctx.find_tag("drafts_age").?).?;
        try testing.expect(at.width > 0);
        try testing.expect(at.x + at.width <= list.x + list.width);
        // The row under the tooltip still takes the click.
        try screen.t.click_tag(screen.ctx, "drafts_row");
        try screen.settle();
        try testing.expectEqual(1, app.drafts_dialog.selection.selected.count());
    }
}

test "drafts: the keyboard selects and discards two drafts" {
    for ([_][2]f32{ .{ 1400, 900 }, .{ 900, 600 } }) |size| {
        var screen: Screen = undefined;
        try screen.init(size[0], size[1], DRAFTS_MAX, "text");
        defer screen.deinit();
        const app = &screen.app;
        try screen.expect_refused(DRAFTS_MAX);
        // The button is the first stop after the prompt.
        try screen.t.press_key(.tab, .{});
        try screen.settle();
        try testing.expectEqual(screen.ctx.find_tag("notice_review_drafts").?, screen.ctx.focus);
        try screen.t.press_key(.enter, .{});
        try screen.settle();
        try testing.expect(app.drafts_dialog.open);
        try screen.t.press_key(.down, .{});
        try screen.settle();
        try screen.t.press_key(.down, .{ .shift = true });
        try screen.settle();
        try testing.expectEqual(2, app.drafts_dialog.selection.selected.count());
        try screen.t.press_key(.tab, .{});
        try screen.settle();
        try testing.expectEqual(screen.ctx.find_tag("drafts_discard").?, screen.ctx.focus);
        try screen.t.press_key(.enter, .{});
        try screen.settle();
        try testing.expectEqual(DRAFTS_MAX - 2, app.composer.draft_count());
        const kept = app.composer.drafts.items;
        try testing.expectEqualStrings("s_0", app.composer.draft_key(kept[0]));
        try testing.expectEqualStrings("s_3", app.composer.draft_key(kept[1]));
        try screen.expect_saved();
    }
}

test "drafts: Escape closes the list and discards nothing" {
    var screen: Screen = undefined;
    try screen.init(900, 600, DRAFTS_MAX, "text");
    defer screen.deinit();
    try screen.expect_refused(DRAFTS_MAX);
    try screen.t.click_tag(screen.ctx, "notice_review_drafts");
    try screen.settle();
    try screen.t.press_key(.escape, .{});
    try screen.settle();
    try testing.expect(!screen.app.drafts_dialog.open);
    try testing.expectEqual(DRAFTS_MAX, screen.app.composer.draft_count());
}

test "drafts: the total size limit refuses the draft in the same way" {
    const long: [composer_file.TEXT_BYTES_MAX - 32]u8 = @splat('x');
    var screen: Screen = undefined;
    try screen.init(1400, 900, 8, &long);
    defer screen.deinit();
    const app = &screen.app;
    // Fill the last bytes, so that the text in the box does not fit.
    const room = composer_file.DRAFTS_BYTES_MAX - app.composer.drafts_cost();
    try app.composer.put_draft(gpa, "s_fill", long[0..@intCast(room - "s_fill".len)], 0);
    try screen.expect_refused(9);
    try testing.expect(std.mem.startsWith(u8, app.composer.notice(), "Draft size limit (512 KiB)"));
    try screen.t.click_tag(screen.ctx, "notice_review_drafts");
    try screen.settle();
    try screen.t.click_tag(screen.ctx, "drafts_row");
    try screen.settle();
    try screen.t.click_tag(screen.ctx, "drafts_discard");
    try screen.settle();
    try testing.expectEqual(8, app.composer.draft_count());
    try screen.expect_saved();
}

test "drafts: a full box says that the text past the limit is cut" {
    var screen: Screen = undefined;
    try screen.init(900, 600, 0, "");
    defer screen.deinit();
    const app = &screen.app;
    const long: [composer_file.TEXT_BYTES_MAX]u8 = @splat('x');
    app.composer.set_text(&long);
    try testing.expectEqualStrings("", app.composer.notice());
    try screen.settle();
    try testing.expect(std.mem.find(u8, app.composer.notice(), "64 KiB") != null);
    try testing.expectEqual(null, screen.ctx.find_tag("notice_review_drafts"));
}

test "drafts: the draft of a new session comes back on Home Hub and is not replaced" {
    var app: App = .init(gpa);
    defer app.deinit();
    gpa.free(app.new_draft_key);
    app.new_draft_key = try gpa.dupe(u8, "new:/p");
    app.composer.set_text("for a new session");
    try app.set_sessions(&.{
        .{ .id = "s_a", .title = "A", .status = .idle },
        .{ .id = "s_b", .title = "B", .status = .idle },
    });
    try app.set_current("s_a");
    try testing.expectEqualStrings("", app.composer.text());
    try app.leave_session();
    try testing.expectEqualStrings("for a new session", app.composer.text());
    // The way into another session puts the text away again.
    try testing.expect(app.may_leave("s_b"));
    try app.set_current("s_b");
    try app.leave_session();
    try testing.expectEqualStrings("for a new session", app.composer.text());
}

test "drafts: the first line skips blank lines and keeps whole characters" {
    try testing.expectEqualStrings("one", DraftsDialog.first_line("\n \t\n  one\r\ntwo"));
    try testing.expectEqualStrings("", DraftsDialog.first_line(" \n"));
}
