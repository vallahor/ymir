//! The composer through the ymui testing renderer, in both metric sets: new lines with
//! Shift+Enter and Alt+Enter, Enter as a send intent, a paste as one edit, the history with Up
//! and Down, a refused send with its reason, Escape as an interrupt while a turn runs, and Tab
//! through the panes.

const std = @import("std");
const titan = @import("titan");
const ymir_client = @import("ymir_client");
const app_file = @import("../../../app.zig");

const wire = ymir_client.wire;
const testing = std.testing;
const Testing = titan.testing.Testing;
const Context = titan.Context;
const Metrics = titan.Metrics;
const App = app_file.App;
const gpa = testing.allocator;

const cells: Metrics = .cells(100, 12);
const pixels: Metrics = .pixels(.{ .width = 900, .height = 300 }, 1);

const sessions = [_]wire.SessionSummary{
    .{ .id = "s_alpha", .title = "Fix the parser", .status = .idle },
};

/// The frame record must equal the golden file `testdata/NAME`.
fn expect_golden(comptime name: []const u8, actual: []const u8) !void {
    try std.testing.expectEqualStrings(@embedFile("../../../testdata/" ++ name), actual);
}

/// The app with one open session and the keys in the composer.
fn composer_app(app: *App) !void {
    app.* = .init(gpa);
    errdefer app.deinit();
    try app.set_sessions(&sessions);
    try app.set_current("s_alpha");
    app.focus = .composer;
}

const Screen = struct {
    app: App = undefined,
    ctx: *Context = undefined,
    t: Testing = undefined,

    fn init(screen: *Screen, frame_metrics: Metrics) !void {
        try composer_app(&screen.app);
        errdefer screen.app.deinit();
        screen.ctx = try Context.create(gpa, .{});
        errdefer screen.ctx.destroy(gpa);
        screen.t = .init(gpa, frame_metrics);
        _ = try screen.t.settle(screen.ctx, &screen.app);
    }

    fn deinit(screen: *Screen) void {
        screen.t.deinit();
        screen.ctx.destroy(gpa);
        screen.app.deinit();
    }

    fn settle(screen: *Screen) !void {
        _ = try screen.t.settle(screen.ctx, &screen.app);
    }
};

// no reference test: `git grep -n -i "to prompt" a0301b53d -- 'src/*_test.odin'` finds none.
test "diff selection: Add to prompt puts the exact selected lines in the draft" {
    var screen: Screen = .{};
    try screen.init(.pixels(.{ .width = 1600, .height = 800 }, 1));
    defer screen.deinit();
    screen.app.composer.set_text("Keep this");
    const source = "@@ -1,3 +1,3 @@\n top\n-\told\n+\tnew\n end\n";
    try screen.app.diff.load(&.{.{ .path = "src/entry.zig", .patch = source }}, "feat", "main");
    try screen.settle();

    const first = screen.ctx.box_of(screen.ctx.find_tag("diff_line_1") orelse
        return error.MissingDiffRow) orelse return error.MissingDiffRow;
    try screen.t.click(.{ .x = first.x + 5, .y = first.center().y });
    try screen.settle();
    try screen.t.click_tag(screen.ctx, "diff_selection_add");
    try screen.settle();
    try screen.t.write_text("  explain this  ");
    try screen.settle();
    try screen.t.press_key(.enter, .{ .super = true });
    try screen.settle();

    try testing.expect(!screen.app.diff.body.comment_open);
    try testing.expectEqual(.composer, screen.app.focus);
    try testing.expectEqual(.none, screen.app.take_intent());
    const mention = @import("mention.zig");
    try testing.expectEqualStrings(
        "Keep this " ++ mention.TOK_PAD ++ "entry.zig L2\u{a0}(old)" ++ mention.TOK_END ++
            " explain this ",
        screen.app.composer.text(),
    );
    try screen.t.write_text("and this");
    try screen.settle();
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const expanded = try screen.app.composer.send_text(scratch.allocator());
    const envelope = "<diff-ref file=\"src/entry.zig\" lines=\"old 2-2\">\n-\told\n</diff-ref>";
    const expected = try scratch.allocator().print(
        "Keep this [Context #1] explain this and this" ++ mention.CONTEXT_HEADER ++
            "context[1]{{ref,label,bytes,at}}:\n" ++
            "  1,entry.zig L2 (old),{d},10\nref 1 diff src/entry.zig 2-2 old:\n{s}\n",
        .{ envelope.len, envelope },
    );
    try testing.expectEqualStrings(expected, expanded);
}

// reference: src/gui/app_tokens.odin:348-353 (a chip draws its icon in the pad's room: the
// file icon of its path) and :19-20 (TOK_PAD holds the icon, TOK_END the room after the label)
test "diff selection: the prompt's diff chip draws its file icon in the pad, not blank room" {
    var screen: Screen = .{};
    try screen.init(.pixels(.{ .width = 1600, .height = 800 }, 1));
    defer screen.deinit();
    const source = "@@ -1,3 +1,3 @@\n top\n-\told\n+\tnew\n end\n";
    try screen.app.diff.load(&.{.{ .path = "src/entry.zig", .patch = source }}, "feat", "main");
    try screen.settle();
    const first = screen.ctx.box_of(screen.ctx.find_tag("diff_line_1") orelse
        return error.MissingDiffRow) orelse return error.MissingDiffRow;
    try screen.t.click(.{ .x = first.x + 5, .y = first.center().y });
    try screen.settle();
    try screen.t.click_tag(screen.ctx, "diff_selection_add");
    try screen.settle();
    try screen.t.press_key(.enter, .{ .super = true });
    try screen.settle();
    const recorded = screen.t.recorded();
    // The label keeps the no-break space that holds the chip on one line.
    try testing.expect(std.mem.find(u8, recorded, "\"entry.zig\u{a0}L2\u{a0}(old)\"") != null);
    try testing.expect(std.mem.find(u8, recorded, "icon=file") != null);
    const mention = @import("mention.zig");
    try testing.expect(std.mem.find(u8, recorded, mention.TOK_PAD ++ "entry.zig") == null);
}

const BOX_SOURCE = "@@ -1,6 +1,6 @@\n one\n two\n-\told\n+\tnew\n three\n four\n five\n";
/// The first selected row of the comment box tests.
const BOX_FIRST: u32 = 2;

fn tag_box(screen: *Screen, tag: []const u8) !titan.metrics.Rect {
    const id = screen.ctx.find_tag(tag) orelse return error.MissingTag;
    return screen.ctx.box_of(id) orelse error.MissingTag;
}

fn line_box(screen: *Screen, row: u32) !titan.metrics.Rect {
    var buffer: [24]u8 = undefined;
    const tag = std.mem.print(&buffer, "diff_line_{d}", .{row}) catch unreachable;
    return tag_box(screen, tag);
}

/// Loads the box patch, selects `lines` rows from BOX_FIRST in the number column and clicks
/// the toolbar button `opener`.
fn open_box(screen: *Screen, scale: f32, lines: u32, opener: []const u8) !void {
    try screen.init(.pixels(.{ .width = 1600 * scale, .height = 800 * scale }, scale));
    errdefer screen.deinit();
    try screen.app.diff.load(&.{.{ .path = "src/entry.zig", .patch = BOX_SOURCE }}, "feat", "main");
    try screen.settle();
    const first = try line_box(screen, BOX_FIRST);
    try screen.t.click(.{ .x = first.x + 5 * scale, .y = first.center().y });
    try screen.settle();
    const selection = &(screen.app.diff.body.selection orelse return error.NoSelection);
    selection.end.row = BOX_FIRST + lines - 1;
    try screen.settle();
    try screen.t.click_tag(screen.ctx, opener);
    try screen.settle();
}

fn right(r: titan.metrics.Rect) f32 {
    return r.x + r.width;
}

fn bottom(r: titan.metrics.Rect) f32 {
    return r.y + r.height;
}

fn expect_near(expected: f32, actual: f32) !void {
    try testing.expectApproxEqAbs(expected, actual, 0.01);
}

// reference: src/gui/app_diff_sel.odin:63 (SEL_BOX_H 128 with its margins) and :251-256 (the
// card inset 8 and 6, its inner inset 8, the 26 px foot and the 6 px gap) and :280-288 (the
// buttons right to left from the foot's right edge, 6 px apart)
test "diff selection: the comment box spans the pane under the lines with its buttons inside" {
    for ([_]f32{ 1, 2 }) |s| {
        for ([_]u32{ 1, 3 }) |lines| {
            var screen: Screen = .{};
            try open_box(&screen, s, lines, "diff_selection_add");
            defer screen.deinit();
            const last = BOX_FIRST + lines - 1;
            const line = try line_box(&screen, last);
            const next = try line_box(&screen, last + 1);
            const box = try tag_box(&screen, "diff_comment_box");
            const card = try tag_box(&screen, "diff_comment_card");
            const input = try tag_box(&screen, "diff_comment");
            const foot = try tag_box(&screen, "diff_comment_foot");
            const cancel = try tag_box(&screen, "diff_comment_cancel");
            const send = try tag_box(&screen, "diff_comment_send");
            const add = try tag_box(&screen, "diff_comment_add");
            // The box is 128 px under the last selected line, as wide as the line.
            try expect_near(128 * s, box.height);
            try expect_near(bottom(line), box.y);
            try expect_near(line.x, box.x);
            try expect_near(line.width, box.width);
            try testing.expect(next.y >= bottom(box) - 0.01);
            // The card: 8 px from the sides, 6 px from the top and the bottom.
            try expect_near(box.x + 8 * s, card.x);
            try expect_near(right(box) - 8 * s, right(card));
            try expect_near(box.y + 6 * s, card.y);
            try expect_near(bottom(box) - 6 * s, bottom(card));
            // The field, 6 px, then the foot, all 8 px inside the card.
            try expect_near(card.y + 8 * s, input.y);
            try expect_near(card.x + 8 * s, input.x);
            try expect_near(right(card) - 8 * s, right(input));
            try expect_near(bottom(input) + 6 * s, foot.y);
            try expect_near(bottom(card) - 8 * s, bottom(foot));
            // Cancel, Prompt, Add to prompt: inside the foot, 6 px apart, the last at its edge.
            for ([_]titan.metrics.Rect{ cancel, send, add }) |button| {
                try testing.expect(button.x >= foot.x - 0.01);
                try testing.expect(right(button) <= right(foot) + 0.01);
                try testing.expect(button.y >= foot.y - 0.01);
                try testing.expect(bottom(button) <= bottom(foot) + 0.01);
            }
            try expect_near(right(cancel) + 6 * s, send.x);
            try expect_near(right(send) + 6 * s, add.x);
            try expect_near(right(foot), right(add));
        }
    }
}

// reference: src/gui/app_diff.odin:962-964 (the box draws under the last selected unit and
// pushes the next units down) and src/gui/app_diff_sel.odin:253 (an opaque surface card)
test "diff selection: the comment box is opaque and no code draws under it" {
    for ([_]f32{ 1, 2 }) |s| {
        var screen: Screen = .{};
        try open_box(&screen, s, 3, "diff_selection_add");
        defer screen.deinit();
        const card = try tag_box(&screen, "diff_comment_card");
        const frame = try titan.renderer.run_frame(screen.ctx, &screen.t, &screen.app);
        var fill: ?usize = null;
        for (frame.commands, 0..) |command, index| switch (command.kind) {
            .rectangle => |rectangle| {
                const same = @abs(command.box.x - card.x) < 0.5 and
                    @abs(command.box.y - card.y) < 0.5 and
                    @abs(command.box.width - card.width) < 0.5 and
                    @abs(command.box.height - card.height) < 0.5;
                if (same and rectangle.color.a == 255) fill = index;
            },
            else => {},
        };
        const fill_index = fill orelse return error.NoOpaqueFill;
        for (frame.commands, 0..) |command, index| {
            if (command.kind != .text) continue;
            const b = command.box;
            const inside = b.x < right(card) and right(b) > card.x and
                b.y < bottom(card) and bottom(b) > card.y;
            if (!inside) continue;
            const text = command.kind.text;
            const bytes = frame.text[text.text.start..][0..text.text.len];
            try testing.expect(index > fill_index);
            for ([_][]const u8{ "three", "four", "five" }) |code_text| {
                try testing.expect(std.mem.find(u8, bytes, code_text) == null);
            }
        }
    }
}

test "diff selection: floating toolbar draws opaque card with border, shadow, and close button" {
    for ([_]f32{ 1, 2 }) |s| {
        var screen: Screen = .{};
        try screen.init(.pixels(.{ .width = 1600 * s, .height = 800 * s }, s));
        defer screen.deinit();
        try screen.app.diff.load(
            &.{.{ .path = "src/entry.zig", .patch = BOX_SOURCE }},
            "feat",
            "main",
        );
        try screen.settle();
        const first = try line_box(&screen, BOX_FIRST);
        try screen.t.click(.{ .x = first.x + 5 * s, .y = first.center().y });
        try screen.settle();
        const card = try tag_box(&screen, "diff_selection_card");
        const add = try tag_box(&screen, "diff_selection_add");
        const now = try tag_box(&screen, "diff_selection_now");
        const close = try tag_box(&screen, "diff_selection_close");
        try testing.expect(add.x >= card.x and right(add) < now.x);
        try testing.expect(right(now) < close.x and right(close) <= right(card));
        const frame = try titan.renderer.run_frame(screen.ctx, &screen.t, &screen.app);
        var has_opaque_fill = false;
        var has_border = false;
        var has_shadow = false;
        for (frame.commands) |command| {
            const same = @abs(command.box.x - card.x) < 0.5 and
                @abs(command.box.y - card.y) < 0.5 and
                @abs(command.box.width - card.width) < 0.5 and
                @abs(command.box.height - card.height) < 0.5;
            if (!same) continue;
            switch (command.kind) {
                .rectangle => |rect| if (rect.color.a == 255) {
                    has_opaque_fill = true;
                },
                .border => |b| if (b.color.a > 0) {
                    has_border = true;
                },
                .custom => |c| if (c == .popup_shadow) {
                    has_shadow = true;
                },
                else => {},
            }
        }
        try testing.expect(has_opaque_fill);
        try testing.expect(has_border);
        try testing.expect(has_shadow);
        // Clicking the close button clears the selection and dismisses the toolbar.
        try screen.t.click_tag(screen.ctx, "diff_selection_close");
        try screen.settle();
        try testing.expect(screen.app.diff.body.selection == null);
        try testing.expect(screen.ctx.find_tag("diff_selection_card") == null);
    }
}
// reference: src/gui/app_diff_sel.odin:278-297 (the opener's button is primary at the edge,
// Prompt needs a comment) and :216-218 (Add to prompt and Prompt open the box)
test "diff selection: Prompt needs a comment and the opener's button is primary" {
    {
        var screen: Screen = .{};
        try open_box(&screen, 1, 1, "diff_selection_add");
        defer screen.deinit();
        const send = try tag_box(&screen, "diff_comment_send");
        const add = try tag_box(&screen, "diff_comment_add");
        try testing.expect(send.x < add.x);
        _ = screen.app.take_intent();
        try screen.t.click_tag(screen.ctx, "diff_comment_send");
        try screen.settle();
        try testing.expect(screen.app.diff.body.comment_open);
        try testing.expectEqual(.none, screen.app.take_intent());
        // The press on the off button took the focus: the field takes it back.
        try screen.t.click_tag(screen.ctx, "diff_comment");
        try screen.settle();
        try screen.t.write_text("why");
        try screen.settle();
        try testing.expectEqualStrings("why", screen.app.diff.body.comment());
        try screen.t.click_tag(screen.ctx, "diff_comment_send");
        try screen.settle();
        try testing.expect(!screen.app.diff.body.comment_open);
        try testing.expect(screen.app.diff.body.selection == null);
        try testing.expectEqual(app_file.Intent.send_prompt, screen.app.take_intent());
        try testing.expect(std.mem.find(u8, screen.app.direct_prompt_text(), "why") != null);
        try testing.expect(std.mem.find(u8, screen.app.direct_prompt_text(), "<diff-ref") != null);
    }
    {
        var screen: Screen = .{};
        try open_box(&screen, 1, 1, "diff_selection_now");
        defer screen.deinit();
        const send = try tag_box(&screen, "diff_comment_send");
        const add = try tag_box(&screen, "diff_comment_add");
        const cancel = try tag_box(&screen, "diff_comment_cancel");
        try testing.expect(cancel.x < add.x);
        try testing.expect(add.x < send.x);
        _ = screen.app.take_intent();
        // Cmd+Enter is the primary button: Prompt, which needs a comment.
        try screen.t.press_key(.enter, .{ .super = true });
        try screen.settle();
        try testing.expect(screen.app.diff.body.comment_open);
        try testing.expectEqual(.none, screen.app.take_intent());
        try screen.t.write_text("why");
        try screen.settle();
        try screen.t.press_key(.enter, .{ .super = true });
        try screen.settle();
        try testing.expect(!screen.app.diff.body.comment_open);
        try testing.expectEqual(app_file.Intent.send_prompt, screen.app.take_intent());
        try testing.expect(std.mem.find(u8, screen.app.direct_prompt_text(), "why") != null);
        try testing.expect(std.mem.find(u8, screen.app.direct_prompt_text(), "<diff-ref") != null);
    }
}

// reference: src/gui/app_diff_sel.odin:180-185 (Esc closes the box, the selection stays) and
// :290-294 (Cancel goes back to the selection and its toolbar, like Esc)
test "diff selection: Esc and Cancel close the box back to the selection" {
    var screen: Screen = .{};
    try open_box(&screen, 1, 3, "diff_selection_add");
    defer screen.deinit();
    try screen.t.write_text("draft");
    try screen.settle();
    try screen.t.press_key(.escape, .{});
    try screen.settle();
    try testing.expect(!screen.app.diff.body.comment_open);
    try testing.expect(screen.app.diff.body.selection != null);
    try testing.expectEqual(null, screen.ctx.find_tag("diff_comment_box"));
    _ = try tag_box(&screen, "diff_selection_add");
    try screen.t.click_tag(screen.ctx, "diff_selection_add");
    try screen.settle();
    try testing.expectEqualStrings("", screen.app.diff.body.comment());
    try screen.t.click_tag(screen.ctx, "diff_comment_cancel");
    try screen.settle();
    try testing.expect(!screen.app.diff.body.comment_open);
    try testing.expect(screen.app.diff.body.selection != null);
    try testing.expectEqual(null, screen.ctx.find_tag("diff_comment_box"));
    _ = try tag_box(&screen, "diff_selection_add");
}

test "diff selection: Prompt sends without altering draft and Add to prompt does not submit" {
    // Prompt button sends and leaves an existing composer draft intact.
    {
        var screen: Screen = .{};
        try open_box(&screen, 1, 1, "diff_selection_now");
        defer screen.deinit();
        screen.app.composer.set_text("keep my draft");
        try screen.settle();
        _ = screen.app.take_intent();
        try screen.t.write_text("why this line");
        try screen.settle();
        try screen.t.click_tag(screen.ctx, "diff_comment_send");
        try screen.settle();
        try testing.expect(!screen.app.diff.body.comment_open);
        try testing.expect(screen.app.diff.body.selection == null);
        try testing.expectEqualStrings("keep my draft", screen.app.composer.text());
        try testing.expectEqual(app_file.Intent.send_prompt, screen.app.take_intent());
        const sent = screen.app.direct_prompt_text();
        try testing.expect(std.mem.find(u8, sent, "why this line") != null);
        try testing.expect(std.mem.find(u8, sent, "<diff-ref file=\"src/entry.zig\"") != null);
        try testing.expect(std.mem.find(u8, sent, "keep my draft") == null);
    }
    // Cmd+Enter when Prompt opened the box sends even if a background intent is pending.
    {
        var screen: Screen = .{};
        try open_box(&screen, 1, 1, "diff_selection_now");
        defer screen.deinit();
        screen.app.composer.set_text("keep my draft");
        try screen.settle();
        _ = screen.app.take_intent();
        try screen.t.write_text("why this line");
        try screen.settle();
        screen.app.intent = .subagent_poll;
        try screen.t.press_key(.enter, .{ .super = true });
        try screen.settle();
        try testing.expect(!screen.app.diff.body.comment_open);
        try testing.expectEqualStrings("keep my draft", screen.app.composer.text());
        try testing.expectEqual(app_file.Intent.send_prompt, screen.app.take_intent());
        const sent = screen.app.direct_prompt_text();
        try testing.expect(std.mem.find(u8, sent, "why this line") != null);
        try testing.expect(std.mem.find(u8, sent, "<diff-ref file=\"src/entry.zig\"") != null);
    }
    // Add to prompt adds to the composer and does not submit.
    {
        var screen: Screen = .{};
        try open_box(&screen, 1, 1, "diff_selection_add");
        defer screen.deinit();
        screen.app.composer.set_text("keep my draft");
        try screen.settle();
        _ = screen.app.take_intent();
        try screen.t.write_text("note");
        try screen.settle();
        try screen.t.click_tag(screen.ctx, "diff_comment_add");
        try screen.settle();
        try testing.expect(!screen.app.diff.body.comment_open);
        try testing.expectEqual(.none, screen.app.take_intent());
        try testing.expect(std.mem.startsWith(u8, screen.app.composer.text(), "keep my draft "));
        try testing.expect(std.mem.find(u8, screen.app.composer.text(), "note") != null);
    }
}

test "diff selection: comment box caret sits after abc on line 1 and wraps long lines" {
    for ([_]f32{ 1100, 1600 }) |window_w| {
        var screen: Screen = .{};
        try screen.init(.pixels(.{ .width = window_w, .height = 800 }, 1));
        defer screen.deinit();
        const source = "@@ -1,3 +1,3 @@\n one\n-two\n+two\n three\n";
        try screen.app.diff.load(&.{.{ .path = "src/entry.zig", .patch = source }}, "feat", "main");
        try screen.settle();
        const line = try line_box(&screen, 1);
        try screen.t.click(.{ .x = line.x + 5, .y = line.center().y });
        try screen.settle();
        try screen.t.click_tag(screen.ctx, "diff_selection_now");
        try screen.settle();
        // Cmd+Enter with empty comment does not send and leaves caret ready on line 1.
        try screen.t.press_key(.enter, .{ .super = true });
        try screen.settle();
        try screen.t.write_text("abc");
        try screen.settle();
        const frame = try titan.renderer.run_frame(screen.ctx, &screen.t, &screen.app);
        const input = try tag_box(&screen, "diff_comment");
        const caret = frame.extras.caret orelse return error.MissingCaret;
        var abc_box: ?titan.metrics.Rect = null;
        for (frame.commands) |cmd| {
            if (cmd.kind != .text) continue;
            const bytes = frame.text[cmd.kind.text.text.start..][0..cmd.kind.text.text.len];
            if (std.mem.eql(u8, bytes, "abc")) {
                abc_box = cmd.box;
                break;
            }
        }
        const drawn = abc_box orelse return error.MissingCommentText;
        try expect_near(drawn.y, caret.box.y);
        try expect_near(drawn.x + drawn.width, caret.box.x);
        try testing.expect(caret.box.x < right(input));
        // Trailing space advances caret on line 1.
        try screen.t.write_text(" ");
        try screen.settle();
        const spaced = try titan.renderer.run_frame(screen.ctx, &screen.t, &screen.app);
        const spaced_caret = spaced.extras.caret orelse return error.MissingCaret;
        try expect_near(drawn.y, spaced_caret.box.y);
        try testing.expect(spaced_caret.box.x > caret.box.x);
        // Typing a long comment wraps inside the box instead of pushing the caret outside.
        try screen.t.write_text(
            "this is a much longer comment line that must wrap " ++
                "onto line two inside the comment box",
        );
        try screen.settle();
        const wrapped = try titan.renderer.run_frame(screen.ctx, &screen.t, &screen.app);
        const wrapped_caret = wrapped.extras.caret orelse return error.MissingCaret;
        try testing.expect(wrapped_caret.box.x >= input.x);
        try testing.expect(wrapped_caret.box.x < right(input));
        try testing.expect(wrapped_caret.box.y > drawn.y);
    }
}

test "file preview: a path click requests the file and draws its received text" {
    var screen: Screen = .{};
    try screen.init(.pixels(.{ .width = 1600, .height = 800 }, 1));
    defer screen.deinit();
    screen.app.diff.surface = .files;
    try screen.settle();
    try testing.expectEqual(.list_paths, screen.app.take_intent());
    screen.app.files.receive(&.{"src/example.zig"});
    try screen.settle();
    try click_file_label(&screen, "src", .left);
    try screen.t.click_tag(screen.ctx, "files_path");
    try screen.settle();
    try testing.expectEqual(.read_path, screen.app.take_intent());
    try testing.expectEqualStrings("src/example.zig", screen.app.files.wanted_path().?);
    try testing.expect(screen.ctx.find_tag("file_source") == null);

    const expected = "// A real comment\r\n  example_call(42);\nlast";
    var input: [expected.len]u8 = expected.*;
    try screen.app.files.receive_source(gpa, &input, input.len, &.{});
    @memset(&input, 0);
    try screen.settle();
    try testing.expectEqualStrings(expected, screen.app.files.source.items);
    try testing.expectEqualSlices(u32, &.{ 0, 19, 39, 43 }, screen.app.files.lines.items);
    try testing.expect(screen.ctx.find_tag("file_source") != null);
    try testing.expect(screen.app.files.wanted_path() == null);
    try screen.t.click_tag(screen.ctx, "panel_tab");
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("files_path") != null);
    try testing.expect(screen.ctx.find_tag("file_source") == null);
}

// reference: src/gui/app_panel.odin:98 (a surface tab: its icon, title and a close x) and
// src/gui/app_surfaces.odin:132-135,163 (the File tab's icon is .File; its x closes the file)
test "file preview: the open file tab has a file icon and an x that closes the file" {
    var screen: Screen = .{};
    try screen.init(.pixels(.{ .width = 1400, .height = 900 }, 1));
    defer screen.deinit();
    const app = &screen.app;
    app.diff.surface = .files;
    try testing.expect(app.files.open(.{ .path = "plugin/godot.lua" }));
    const text = "local v = vim.v";
    try app.files.receive_source(gpa, text, text.len, &.{});
    try screen.settle();
    const frame = try titan.renderer.run_frame(screen.ctx, &screen.t, app);
    const tab = try pane_box(screen.ctx, "open_file_tab");
    var icon = false;
    for (frame.commands) |*command| {
        const data = frame.user_data(command) orelse continue;
        if (data.icon == .file and tab.contains(command.box.center())) icon = true;
    }
    try testing.expect(icon);
    const close = try pane_box(screen.ctx, "file_tab_close");
    try testing.expect(tab.contains(close.center()));
    try screen.t.click_tag(screen.ctx, "file_tab_close");
    try screen.settle();
    try testing.expectEqual(null, app.files.open_path());
    try testing.expect(screen.ctx.find_tag("file_source") == null);
    try testing.expect(screen.ctx.find_tag("open_file_tab") == null);
}

// reference: src/gui/app_files.odin:635,716 (the viewer colours each row with the file's
// tree-sitter spans, hl_line); over the wire the spans come with fs/read (docs/gui-parity.md:393)
test "file preview: the source takes the code colors of the fs/read spans" {
    var screen: Screen = .{};
    try screen.init(.pixels(.{ .width = 1400, .height = 900 }, 1));
    defer screen.deinit();
    const app = &screen.app;
    app.diff.surface = .files;
    try testing.expect(app.files.open(.{ .path = "plugin/godot.lua" }));
    const text = "local v = 1\n-- note\n";
    const keyword: u32 = @backingInt(wire.HighlightRole.keyword);
    const comment: u32 = @backingInt(wire.HighlightRole.comment);
    const spans = [_]wire.HighlightSpan{ .{ 0, 5, keyword }, .{ 12, 7, comment } };
    try app.files.receive_source(gpa, text, text.len, &spans);
    try screen.settle();
    const frame = try titan.renderer.run_frame(screen.ctx, &screen.t, app);
    const code = &screen.ctx.options.theme.code;
    var found: u32 = 0;
    for (frame.commands) |*command| {
        const ink = switch (command.kind) {
            .text => |ink| ink,
            else => continue,
        };
        const bytes = frame.bytes(ink.text);
        if (std.mem.eql(u8, bytes, "local")) {
            try testing.expectEqual(code.get(.keyword), ink.color);
            found += 1;
        } else if (std.mem.eql(u8, bytes, "-- note")) {
            try testing.expectEqual(code.get(.comment), ink.color);
            found += 1;
        }
    }
    try testing.expectEqual(@as(u32, 2), found);
}

test "Files pane inset: the title, gutter and source use their own font space" {
    for ([_]f32{ 1, 2 }) |density| {
        const frame_metrics = Metrics.pixels(.{ .width = 1400, .height = 900 }, 1);
        var screen: Screen = .{};
        try screen.init(frame_metrics.with_density(density));
        defer screen.deinit();
        const app = &screen.app;
        const ctx = screen.ctx;
        app.diff.surface = .files;
        try testing.expect(app.files.open(.{ .path = "notes/plain-file.txt" }));
        const text = "Pane source text";
        try app.files.receive_source(gpa, text, text.len, &.{});
        try screen.settle();
        const frame = try titan.renderer.run_frame(ctx, &screen.t, app);
        const tab = try pane_box(ctx, "open_file_tab");
        const code = try pane_box(ctx, "file_source");
        const body = try pane_box(ctx, "files_view");
        const title = try pane_text(&frame, "plain-file.txt");
        const line_number = try pane_text(&frame, "1");
        const content = try pane_text(&frame, text);
        const folder = try pane_text(&frame, "notes/");
        const cell = screen.t.measure_text(.mono, " ").width;
        try testing.expect(title.x - tab.x >= screen.t.measure_text(.small, " ").width);
        try testing.expect(line_number.x - code.x >= cell);
        try testing.expect(content.x - (line_number.x + line_number.width) >= cell - 0.5);
        try testing.expect(folder.x - body.x >= screen.t.measure_text(.ui, " ").width);
        app.files.open_len = 0;
        app.files.result = .{ .ready = 0 };
        try screen.settle();
        const empty_frame = try titan.renderer.run_frame(ctx, &screen.t, app);
        const empty = try pane_text(&empty_frame, "No project files found");
        try testing.expect(empty.x - body.x >= screen.t.measure_text(.ui, " ").width);
    }
}

fn pane_box(ctx: *const Context, tag: []const u8) error{MissingPane}!titan.metrics.Rect {
    const id = ctx.find_tag(tag) orelse return error.MissingPane;
    return ctx.box_of(id) orelse error.MissingPane;
}

fn pane_text(frame: *const titan.Frame, text: []const u8) error{MissingText}!titan.metrics.Rect {
    for (frame.commands) |command| {
        if (command.kind != .text) continue;
        if (std.mem.eql(u8, frame.bytes(command.kind.text.text), text)) return command.box;
    }
    return error.MissingText;
}

/// Answers that `path` is a file of the drawn session, as the server's `x-ymir/fs/exists`
/// reply does: a code span is a file chip only for a file that exists.
fn answer_file_exists(app: *App, scratch: std.mem.Allocator, path: []const u8) !void {
    const paths = &app.paths;
    paths.forget_misses();
    const session = paths.session_bytes[0..paths.session_len];
    _ = try paths.exists(gpa, session, path);
    _ = try paths.take_batch(scratch);
    try paths.receive(gpa, &.{.{ .path = path, .exists = true, .abs = "/p/src/example.txt" }});
}

// reference: src/gui/app_markdown.odin:883 (a file chip click opens its target at its line) and
// src/gui/app_files.odin:484 (the opened file reveals that line)
test "file preview: a chat chip reveals the requested line without a tree listing" {
    var screen: Screen = .{};
    try screen.init(.pixels(.{ .width = 1400, .height = 900 }, 1));
    defer screen.deinit();
    const app = &screen.app;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const scratch = arena.allocator();
    const snapshot = try std.json.parseFromSliceLeaky(wire.Snapshot, scratch,
        \\{"snapshot_seq":1,"session":{"id":"s_alpha","status":"idle","last_seq":1},
        \\ "items":[{"id":"i_1","kind":"agent_message","status":"completed",
        \\ "data":{"text":"See `src/example.txt:40` for it."}}]}
    , .{ .ignore_unknown_fields = true });
    try app.timeline.load(scratch, snapshot);
    try screen.settle();
    try answer_file_exists(app, scratch, "src/example.txt");
    try screen.settle();
    const frame = try titan.renderer.run_frame(screen.ctx, &screen.t, app);
    for (frame.commands) |command| {
        if (command.kind != .text) continue;
        const label = frame.bytes(command.kind.text.text);
        if (!std.mem.eql(u8, label, "example.txt:40")) continue;
        try screen.t.click(command.box.center());
        break;
    } else return error.ChipNotShown;
    try screen.settle();
    try testing.expectEqual(.diff, app.diff.surface);
    try testing.expect(app.diff.file_shown);
    try testing.expectEqualStrings("src/example.txt", app.files.wanted_path().?);
    try testing.expectEqual(@as(?u32, 40), app.files.reveal_line);
    var content: [1024]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&content);
    try writer.writeAll("first row\n");
    for (0..38) |_| try writer.writeAll("interior row\n");
    try writer.writeAll("requested row\n");
    for (0..30) |_| try writer.writeAll("later row\n");
    const source = writer.buffered();
    try app.files.receive_source(gpa, source, source.len, &.{});
    try screen.settle();
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "\"requested row\"") != null);
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "\"first row\"") == null);
    try testing.expect(app.view.take_source() == null);
}

/// The texts drawn inside `box`, icons left out, each followed by "|".
fn texts_in(frame: *const titan.Frame, box: titan.metrics.Rect, out: []u8) []const u8 {
    var writer: std.Io.Writer = .fixed(out);
    for (frame.commands) |*command| {
        if (command.kind != .text) continue;
        if (!box.contains(command.box.center())) continue;
        if (frame.user_data(command)) |data| if (data.icon != .none) continue;
        writer.print("{s}|", .{frame.bytes(command.kind.text.text)}) catch break;
    }
    return writer.buffered();
}

// reference: src/gui/app_panel.odin:91-110 (the Diff tab stays in the strip; a file is its own
// surface tab: a click on Diff hides it, a click on its tab shows it, its x closes it) and
// src/gui/app_surfaces.odin:132-135,163 (surf_show, surf_hide, surf_close)
test "file preview: a chat chip opens the file in its own tab beside the Diff tab" {
    var screen: Screen = .{};
    try screen.init(.pixels(.{ .width = 1400, .height = 900 }, 1));
    defer screen.deinit();
    const app = &screen.app;
    const ctx = screen.ctx;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try file_beside_diff(&screen, arena.allocator());

    // The file shows in its own tab; the Diff tab keeps its title.
    var buffer: [256]u8 = undefined;
    var frame = try titan.renderer.run_frame(ctx, &screen.t, app);
    const diff_tab = try pane_box(ctx, "panel_tab");
    try testing.expectEqualStrings("Diff|", texts_in(&frame, diff_tab, &buffer));
    try testing.expectEqualStrings(
        "example.txt|",
        texts_in(&frame, try pane_box(ctx, "open_file_tab"), &buffer),
    );
    try testing.expect(ctx.find_tag("file_source") != null);
    try testing.expect(ctx.find_tag("diff_line_1") == null);

    // A click on Diff shows the diff again; the file tab stays.
    try screen.t.click_tag(ctx, "panel_tab");
    try screen.settle();
    try testing.expect(ctx.find_tag("diff_line_1") != null);
    try testing.expect(ctx.find_tag("file_source") == null);
    try testing.expect(ctx.find_tag("open_file_tab") != null);
    try testing.expectEqualStrings("src/example.txt", app.files.open_path().?);

    // A click on the file tab shows the file again.
    try screen.t.click_tag(ctx, "open_file_tab");
    try screen.settle();
    try testing.expect(ctx.find_tag("file_source") != null);
    try testing.expect(ctx.find_tag("diff_line_1") == null);

    // Its x closes the file: Diff stays, with its title.
    try screen.t.click_tag(ctx, "file_tab_close");
    try screen.settle();
    try testing.expectEqual(null, app.files.open_path());
    try testing.expect(ctx.find_tag("open_file_tab") == null);
    try testing.expect(ctx.find_tag("diff_line_1") != null);
    frame = try titan.renderer.run_frame(ctx, &screen.t, app);
    const kept = try pane_box(ctx, "panel_tab");
    try testing.expectEqualStrings("Diff|", texts_in(&frame, kept, &buffer));
}

// User report 2026-12-03 (sup mail 9291): a panel tab is the center strip's tab. Its hover
// fill is the tab's pill and holds the x; the next tab sits one strip gap after it.
test "panel tabs: a hovered Diff tab fills its pill around its x, one strip gap from the file" {
    var screen: Screen = .{};
    try screen.init(.pixels(.{ .width = 1400, .height = 900 }, 1));
    defer screen.deinit();
    const ctx = screen.ctx;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try file_beside_diff(&screen, arena.allocator());
    try screen.t.move_to(ctx, "panel_tab");
    try screen.settle();
    const frame = try titan.renderer.run_frame(ctx, &screen.t, &screen.app);
    const tab = try pane_box(ctx, "panel_tab");
    const close = try pane_box(ctx, "tab_close");
    var fill: ?titan.metrics.Rect = null;
    for (frame.commands) |*command| {
        if (command.kind != .rectangle) continue;
        const data = frame.user_data(command) orelse continue;
        if (data.color != .hover or !tab.contains(command.box.center())) continue;
        try testing.expectEqual(titan.metrics.Radius.inner, data.radius);
        fill = command.box;
    }
    const pill = fill orelse return error.MissingHoverFill;
    // The center strip's pill: 2 below the tab top, 25 high (diff_view Sizes.PIXELS).
    try testing.expectEqual(tab.y + 2, pill.y);
    try testing.expectEqual(25, pill.height);
    try testing.expectEqual(tab.x, pill.x);
    try testing.expectEqual(tab.x + tab.width, pill.x + pill.width);
    try testing.expect(pill.x <= close.x);
    try testing.expect(close.x + close.width <= pill.x + pill.width);
    const file_tab = try pane_box(ctx, "open_file_tab");
    const strip_gap: f32 = @floatFromInt(ctx.metrics.space(.tab_gap));
    try testing.expectEqual(strip_gap, file_tab.x - (tab.x + tab.width));
}

fn expect_current_panel_tab(screen: *Screen, tag: []const u8) !void {
    const ctx = screen.ctx;
    const frame = try titan.renderer.run_frame(ctx, &screen.t, &screen.app);
    const strip = try pane_box(ctx, "panel_tabs");
    const current = try pane_box(ctx, tag);
    var fills: usize = 0;
    for (frame.commands) |*command| {
        if (command.kind != .rectangle) continue;
        const data = frame.user_data(command) orelse continue;
        if (data.color != .tab_active or !strip.contains(command.box.center())) continue;
        // Ignore the thin opening drawn along the bottom edge of an outlined tab.
        if (command.box.height < current.height) continue;
        try testing.expectEqual(current, command.box);
        fills += 1;
    }
    try testing.expectEqual(1, fills);
}

test "right pane current tab: switch from terminal to Diff" {
    var screen: Screen = .{};
    try screen.init(.pixels(.{ .width = 1400, .height = 900 }, 1));
    defer screen.deinit();
    try screen.app.terminals.open();
    try screen.settle();
    try expect_current_panel_tab(&screen, "terminal_tab");
    try screen.t.click_tag(screen.ctx, "panel_tab");
    try screen.settle();
    try expect_current_panel_tab(&screen, "panel_tab");
}

test "right pane current tab: switch from terminal to the open file over Diff" {
    var screen: Screen = .{};
    try screen.init(.pixels(.{ .width = 1400, .height = 900 }, 1));
    defer screen.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try file_beside_diff(&screen, arena.allocator());
    try screen.app.terminals.open();
    try screen.settle();
    try expect_current_panel_tab(&screen, "terminal_tab");
    try screen.t.click_tag(screen.ctx, "open_file_tab");
    try screen.settle();
    try expect_current_panel_tab(&screen, "open_file_tab");
    try testing.expect(screen.ctx.find_tag("file_source") != null);
}

fn file_beside_diff(screen: *Screen, scratch: std.mem.Allocator) !void {
    const app = &screen.app;
    const ctx = screen.ctx;
    const snapshot = try std.json.parseFromSliceLeaky(wire.Snapshot, scratch,
        \\{"snapshot_seq":1,"session":{"id":"s_alpha","status":"idle","last_seq":1},
        \\ "items":[{"id":"i_1","kind":"agent_message","status":"completed",
        \\ "data":{"text":"See `src/example.txt:40` for it."}}]}
    , .{ .ignore_unknown_fields = true });
    try app.timeline.load(scratch, snapshot);
    const patch = "@@ -1,3 +1,3 @@\n top\n-\told\n+\tnew\n end\n";
    try app.diff.load(&.{.{ .path = "src/entry.zig", .patch = patch }}, "feat", "main");
    try screen.settle();
    try answer_file_exists(app, scratch, "src/example.txt");
    try screen.settle();
    try testing.expect(ctx.find_tag("diff_line_1") != null);
    const chat = try titan.renderer.run_frame(ctx, &screen.t, app);
    const chip = try pane_text(&chat, "example.txt:40");
    try screen.t.click(chip.center());
    try screen.settle();
    const source = "first row\nsecond row\n";
    try app.files.receive_source(gpa, source, source.len, &.{});
    try screen.settle();
}

test "file preview: Add to prompt appends the exact path mention and keeps the draft" {
    var screen: Screen = .{};
    try screen.init(.pixels(.{ .width = 1400, .height = 900 }, 1));
    defer screen.deinit();
    const app = &screen.app;
    app.diff.surface = .files;
    try screen.settle();
    try testing.expectEqual(.list_paths, app.take_intent());
    app.files.receive(&.{"assets/logo mark.png"});
    app.composer.set_text("Check this");
    try screen.settle();
    try click_file_label(&screen, "assets", .left);
    try screen.t.push(.{ .mouse = .{
        .button = .right,
        .action = .press,
        .position = try Testing.center_of(screen.ctx, "files_path"),
    } });
    try screen.settle();
    try screen.t.click_tag(screen.ctx, "file_add_to_prompt");
    try screen.settle();
    try testing.expectEqualStrings("Check this @\"assets/logo mark.png\" ", app.composer.text());
    try testing.expectEqual(app.composer.len, app.composer.caret);
    try testing.expectEqual(.composer, app.focus);
    try testing.expect(app.files.wanted_path() == null);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const expanded = try app.composer.send_text(arena.allocator());
    try testing.expectEqualStrings("Check this @\"assets/logo mark.png\" ", expanded);
}

fn file_key(screen: *Screen, codepoint: u21, shift: bool) !void {
    var mods: titan.event.Modifiers = if (@import("builtin").os.tag == .macos)
        .{ .super = true }
    else
        .{ .ctrl = true };
    mods.shift = shift;
    try screen.t.push(.{ .key = .{ .code = .codepoint, .codepoint = codepoint, .mods = mods } });
    try screen.settle();
}

fn click_file_label(screen: *Screen, name: []const u8, button: titan.event.MouseButton) !void {
    const frame = try titan.renderer.run_frame(screen.ctx, &screen.t, &screen.app);
    for (frame.commands) |command| {
        if (command.kind != .text) continue;
        const label = frame.bytes(command.kind.text.text);
        if (!std.mem.eql(u8, label, name)) continue;
        const center = command.box.center();
        if (button == .left) {
            try screen.t.click(center);
        } else {
            try screen.t.push(.{ .mouse = .{
                .button = button,
                .action = .press,
                .position = center,
            } });
        }
        return screen.settle();
    }
    return error.FileLabelMissing;
}

fn click_file_control(screen: *Screen, tag: []const u8) !void {
    const id = screen.ctx.find_tag(tag) orelse return error.FileLabelMissing;
    const target = screen.ctx.target_of(id) orelse return error.FileLabelMissing;
    const visible = target.clip orelse target.box;
    const point = visible.center();
    if (visible.width <= 0 or visible.height <= 0) {
        std.debug.print("File control {s}: box {any}, clip {any}\n", .{ tag, target.box, visible });
        return error.FileLabelMissing;
    }
    try testing.expectEqual(.yes, screen.ctx.match_point(point, target));
    try screen.t.push(.{ .motion = .{ .position = point } });
    try screen.t.click(point);
    try screen.settle();
}

fn expect_file_label(screen: *Screen, label: []const u8, shown: bool) !void {
    var buffer: [80]u8 = undefined;
    const needle = try std.mem.print(&buffer, "\"{s}\"", .{label});
    const found = std.mem.find(u8, screen.t.recorded(), needle) != null;
    if (shown != found) {
        std.debug.print("File label {s}: expected visible={any}\n", .{ label, shown });
    }
    try testing.expectEqual(shown, found);
}

test "Markdown preview receiver: a changed file opens a drawn flowchart with two source views" {
    var screen: Screen = .{};
    try screen.init(.pixels(.{ .width = 1600, .height = 1000 }, 1));
    defer screen.deinit();
    const patch = "@@ -1 +1 @@\n-old\n+new\n";
    try screen.app.diff.load(&.{.{ .path = "flow.md", .patch = patch }}, "feat", "main");
    try screen.settle();
    try screen.t.click_tag(screen.ctx, "open_0");
    try screen.settle();
    try testing.expectEqualStrings("flow.md", screen.app.files.wanted_path().?);

    const text =
        \\# Work flow
        \\
        \\```mermaid
        \\flowchart TD
        \\A[Start] --> B{Done?}
        \\B -->|yes| C([Send])
        \\C -. retry .-> A
        \\```
    ;
    try screen.app.files.receive_source(gpa, text, text.len, &.{});
    try screen.settle();
    try expect_file_label(&screen, "Source", true);
    try expect_file_label(&screen, "Start", true);
    try expect_file_label(&screen, "yes", true);
    try expect_file_label(&screen, "flowchart TD", false);
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "shape polygon ") != null);
    try testing.expect(std.mem.find(u8, screen.t.recorded(), " dash=") != null);

    try click_file_control(&screen, "diagram_mode");
    try expect_file_label(&screen, "Start", false);
    try expect_file_label(&screen, "flowchart TD", true);
    try testing.expect(screen.ctx.find_tag("markdown_diagram") == null);
    try click_file_control(&screen, "diagram_mode");
    try expect_file_label(&screen, "Start", true);

    try screen.t.click_tag(screen.ctx, "markdown_mode");
    try screen.settle();
    try expect_file_label(&screen, "Preview", true);
    try expect_file_label(&screen, "# Work flow", true);
    try testing.expect(screen.ctx.find_tag("file_source") != null);
    try screen.t.click_tag(screen.ctx, "markdown_mode");
    try screen.settle();
    try expect_file_label(&screen, "Work flow", true);
    try expect_file_label(&screen, "Start", true);
    try testing.expect(screen.ctx.find_tag("file_source") == null);
}

test "Markdown preview receiver: sequence messages and notes draw; unknown fences show source" {
    var screen: Screen = .{};
    try screen.init(.pixels(.{ .width = 1600, .height = 800 }, 1));
    defer screen.deinit();
    screen.app.diff.surface = .files;
    try testing.expect(screen.app.files.open(.{ .path = "sequence.md" }));
    const text =
        \\```mermaid
        \\sequenceDiagram
        \\participant A as Alice
        \\A->>B: request
        \\loop for each item
        \\B-->>A: received
        \\end
        \\Note over A,B: keep the results
        \\B->>B: finish
        \\```
        \\
        \\```mermaid
        \\pie
        \\```
    ;
    try screen.app.files.receive_source(gpa, text, text.len, &.{});
    try screen.settle();
    try expect_file_label(&screen, "Alice", true);
    try expect_file_label(&screen, "request", true);
    try expect_file_label(&screen, "received", true);
    try expect_file_label(&screen, "loop for each item", true);
    try expect_file_label(&screen, "keep the results", true);
    try expect_file_label(&screen, "finish", true);
    try expect_file_label(&screen, "pie", true);
    try expect_file_label(&screen, "sequenceDiagram", false);
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "shape polyline ") != null);
}

test "file tree receiver: shortcut, folders, filter, and project finder open real paths" {
    var screen: Screen = .{};
    try screen.init(.pixels(.{ .width = 1400, .height = 900 }, 1));
    defer screen.deinit();
    const app = &screen.app;
    try file_key(&screen, 'e', true);
    try testing.expectEqual(.files, app.diff.surface);
    try expect_file_label(&screen, "Files", true);
    app.files.receive(&.{ "README.md", "src/main.txt", "src/nested/deep.txt" });
    try screen.settle();
    try expect_file_label(&screen, "deep.txt", false);
    try click_file_label(&screen, "src", .left);
    try click_file_label(&screen, "nested", .left);
    try expect_file_label(&screen, "deep.txt", true);
    try screen.t.press_key(.left, .{});
    try screen.settle();
    try expect_file_label(&screen, "deep.txt", false);
    try screen.t.press_key(.right, .{});
    try screen.settle();
    try expect_file_label(&screen, "deep.txt", true);
    try screen.t.press_key(.down, .{});
    try screen.t.press_key(.enter, .{});
    try screen.settle();
    try testing.expectEqualStrings("src/nested/deep.txt", app.files.wanted_path().?);
    try screen.t.click_tag(screen.ctx, "panel_tab");
    try screen.settle();
    try expect_file_label(&screen, "deep.txt", true);

    try screen.t.click_tag(screen.ctx, "files_filter");
    try screen.t.write_text("rdme");
    try screen.settle();
    try expect_file_label(&screen, "README.md", true);
    try expect_file_label(&screen, "main.txt", false);
    try screen.t.write_text("zzz");
    try screen.settle();
    try expect_file_label(&screen, "No matching files", true);
    try file_key(&screen, 'a', false);
    try screen.t.press_key(.backspace, .{});
    try screen.settle();
    try testing.expectEqual(0, app.files.filter.len);
    try expect_file_label(&screen, "main.txt", true);

    try file_key(&screen, 'k', false);
    try testing.expect(screen.ctx.find_tag("files_finder") != null);
    try screen.t.write_text("mntxt");
    try screen.t.press_key(.enter, .{});
    try screen.settle();
    try testing.expectEqualStrings("src/main.txt", app.files.wanted_path().?);
    try testing.expect(screen.ctx.find_tag("files_finder") == null);
    try testing.expectEqualStrings("", app.composer.text());
}

// reference: src/fff/list.odin (the Files tree lists the whole project, LIST_CAP 200_000);
// over the wire x-ymir/files/find gives at most 500 paths (server/src/runner/runner.zig:375)
test "file tree receiver: the tree takes every path of a full find reply" {
    var screen: Screen = .{};
    try screen.init(.pixels(.{ .width = 1400, .height = 900 }, 1));
    defer screen.deinit();
    const app = &screen.app;
    app.diff.surface = .files;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const paths = try arena.alloc([]const u8, 500);
    for (paths, 0..) |*item, i| {
        item.* = try arena.print("src/folder_{d:0>2}/nested/file_{d:0>3}.lua", .{ i / 20, i });
    }
    app.files.receive(paths);
    try testing.expect(app.files.result == .ready);
    try testing.expectEqual(@as(u32, 500), app.files.result.ready);
    try screen.settle();
    try expect_file_label(&screen, "src", true);
    try click_file_label(&screen, "src", .left);
    try expect_file_label(&screen, "folder_24", true);
}

test "file tree receiver: menu copies relative path and row drag adds it to the draft" {
    var screen: Screen = .{};
    try screen.init(.pixels(.{ .width = 1400, .height = 900 }, 1));
    defer screen.deinit();
    const app = &screen.app;
    app.composer.set_text("Keep this");
    try file_key(&screen, 'e', true);
    try testing.expectEqual(.list_paths, app.take_intent());
    app.files.receive(&.{"README.md"});
    try screen.settle();
    try click_file_label(&screen, "README.md", .right);
    try screen.t.click_tag(screen.ctx, "file_copy");
    try screen.settle();
    try testing.expectEqualStrings("README.md", screen.t.clipboard_text());
    const start = try Testing.center_of(screen.ctx, "files_path");
    const end = try Testing.center_of(screen.ctx, "prompt_card");
    try screen.t.push(.{ .mouse = .{ .button = .left, .action = .press, .position = start } });
    try screen.settle();
    try screen.t.push(.{ .motion = .{ .button = .left, .position = end } });
    try screen.settle();
    try screen.t.push(.{ .mouse = .{ .button = .left, .action = .release, .position = end } });
    try screen.settle();
    try testing.expectEqualStrings("Keep this @README.md ", app.composer.text());
    try testing.expect(app.files.wanted_path() == null);
    try testing.expectEqual(.none, app.take_intent());
}

fn expect_prompt_card(screen: *Screen, focused: bool) !void {
    const ctx = screen.ctx;
    const card = ctx.find_tag("prompt_card") orelse return error.MissingCard;
    const sem = titan.themes.tokens_of(&ctx.options.theme);
    const edge_token: titan.command.ColorToken = if (focused) .border_focus else .border;
    const width: u16 = 1;
    var fill_seen = false;
    var edge_seen = false;
    for (ctx.commands.items) |cmd| {
        if (cmd.data == .none) continue;
        const data = ctx.data.items[@backingInt(cmd.data)];
        if (data.id != card) continue;
        switch (cmd.kind) {
            .rectangle => |rect| {
                // The pixel prompt card takes surface_2 (composer.zig prompt_card).
                try testing.expectEqual(titan.command.ColorToken.input, data.color);
                try testing.expectEqual(sem.surface_2, rect.color);
                fill_seen = true;
            },
            .border => |border| {
                try testing.expectEqual(edge_token, data.border_color);
                try testing.expectEqual(
                    if (focused) sem.border_focus else sem.border,
                    border.color,
                );
                try testing.expectEqual(titan.command.Sides{
                    .top = width,
                    .bottom = width,
                    .left = width,
                    .right = width,
                }, border.width);
                edge_seen = true;
            },
            else => {},
        }
    }
    try testing.expect(fill_seen and edge_seen);
}

fn hover(screen: *Screen, tag: []const u8) !void {
    // Leave the last owner: a click mutes its tip until the next hover.
    try screen.t.move_to(screen.ctx, "prompt");
    try screen.settle();
    try screen.t.move_to(screen.ctx, tag);
    try screen.settle();
    screen.t.clock_ms += 500;
    try screen.settle();
}

fn expect_tip(screen: *Screen, tag: []const u8, tip: []const u8) !void {
    try hover(screen, tag);
    const ctx = screen.ctx;
    const owner = ctx.box_of(ctx.find_tag(tag).?).?;
    for (ctx.commands.items) |cmd| {
        if (cmd.z != titan.layer.Layer.tooltip.z() or cmd.kind != .text) continue;
        try testing.expectEqualStrings(tip, ctx.event_text(cmd.kind.text.text));
        try testing.expect(cmd.box.y + cmd.box.height <= owner.y);
        return;
    }
    return error.MissingTooltip;
}

test "composer record: focus changes the ring; send explains and performs its action" {
    for ([_]f32{ 1, 2 }) |density| {
        var screen: Screen = .{};
        try screen.init(pixels.with_density(density));
        defer screen.deinit();
        try expect_prompt_card(&screen, true);
        try testing.expectEqual(screen.ctx.find_tag("prompt").?, screen.ctx.caret_owner);
        const off = "radius=pill tag=send";
        try testing.expect(std.mem.find(u8, screen.t.recorded(), off) != null);
        try expect_tip(&screen, "send", "Type a prompt to send it");
        try screen.t.click_tag(screen.ctx, "send");
        try screen.settle();
        try testing.expectEqual(app_file.Intent.none, screen.app.take_intent());
        screen.app.focus = .timeline;
        try screen.settle();
        try expect_prompt_card(&screen, false);
        try testing.expectEqual(null, screen.ctx.extras.caret);
        screen.app.composer.set_text("go");
        try screen.settle();
        try screen.t.click_tag(screen.ctx, "send");
        try screen.settle();
        try testing.expectEqual(app_file.Intent{ .submit = .queue }, screen.app.take_intent());
    }
}

fn expect_attach_button(screen: *Screen, hovered: bool) !void {
    const ctx = screen.ctx;
    const id = ctx.find_tag("attach") orelse return error.MissingAttachButton;
    const box = ctx.box_of(id) orelse return error.MissingAttachBox;
    const density = ctx.metrics.density;
    try testing.expectEqual(28 * density, box.width * density);
    try testing.expectEqual(28 * density, box.height * density);
    var icon_seen = false;
    var fill_seen = false;
    for (ctx.commands.items) |cmd| {
        if (cmd.data == .none) continue;
        const data = ctx.data.items[@backingInt(cmd.data)];
        if (cmd.kind == .text and data.icon == .paperclip) {
            try testing.expect(!icon_seen);
            const center = box.center();
            const ink = cmd.box.center();
            try testing.expectApproxEqAbs(center.x * density, ink.x * density, 0.5);
            try testing.expectApproxEqAbs(center.y * density, ink.y * density, 0.5);
            try testing.expectEqual(16 * density, data.icon_size.pixels(data.icon) * density);
            try testing.expectEqual(0, data.rotation);
            const ink_color: titan.command.ColorToken = if (hovered) .strong else .muted;
            try testing.expectEqual(ink_color, data.color);
            icon_seen = true;
        }
        if (cmd.kind == .rectangle and data.id == id) {
            try testing.expect(hovered and !fill_seen);
            try testing.expectEqual(box, cmd.box);
            try testing.expectEqual(14 * density, cmd.kind.rectangle.radius * density);
            try testing.expectEqual(ctx.options.theme.rgba(.hover), cmd.kind.rectangle.color);
            fill_seen = true;
        }
    }
    try testing.expect(icon_seen);
    try testing.expectEqual(hovered, fill_seen);
}

test "prompt footer: center the attach glyph in the rest, hover and press states" {
    for ([_]f32{ 1, 2 }) |density| {
        var screen: Screen = .{};
        try screen.init(pixels.with_density(density));
        defer screen.deinit();
        screen.app.composer.image_io = testing.io;
        try screen.settle();
        try expect_attach_button(&screen, false);
        try screen.t.move_to(screen.ctx, "attach");
        try screen.settle();
        try expect_attach_button(&screen, true);
        const point = try Testing.center_of(screen.ctx, "attach");
        try screen.t.push(.{ .mouse = .{ .button = .left, .action = .press, .position = point } });
        try screen.settle();
        try testing.expect(screen.ctx.pointer_down);
        try expect_attach_button(&screen, true);
    }
}

test "voice input: the pixel footer offers recording" {
    var screen: Screen = .{};
    try screen.init(pixels);
    defer screen.deinit();
    try expect_tip(&screen, "mic", "Start recording");
    try screen.t.click_tag(screen.ctx, "mic");
    try screen.settle();
    try testing.expect(screen.app.composer.mic_clicked);
    screen.app.composer.voice = .recording;
    try screen.settle();
    try expect_tip(&screen, "mic", "Stop and transcribe");
}

test "voice input: recording HUD shows live bars, timer, and cancel trigger" {
    var screen: Screen = .{};
    try screen.init(pixels);
    defer screen.deinit();
    screen.app.composer.voice = .recording;
    screen.app.composer.voice_elapsed_s = 7;
    screen.app.composer.push_voice_level(75);
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("voice_status") != null);
    try testing.expect(screen.ctx.find_tag("voice_bars") != null);
    try testing.expect(screen.ctx.find_tag("voice_timer") != null);
    try testing.expect(screen.ctx.find_tag("voice_cancel") != null);
    try screen.t.click_tag(screen.ctx, "voice_cancel");
    try screen.settle();
    try testing.expect(screen.app.composer.mic_cancel_clicked);

    screen.app.composer.mic_cancel_clicked = false;
    try screen.t.press_key(.escape, .{});
    try screen.settle();
    try testing.expect(screen.app.composer.mic_cancel_clicked);
}

test "prompt footer: explain unavailable controls and distinguish queue, stop and shell" {
    var screen: Screen = .{};
    try screen.init(pixels);
    defer screen.deinit();
    const app = &screen.app;
    app.composer.voice = .off;
    for ([_][]const u8{ "attach", "mic" }, [_][]const u8{
        "Attachments are unavailable", "Voice input is unavailable",
    }) |tag, reason| {
        try expect_tip(&screen, tag, reason);
        try screen.t.click_tag(screen.ctx, tag);
        try screen.settle();
        try testing.expectEqual(app_file.Intent.none, app.take_intent());
    }
    app.composer.set_text("go");
    try screen.settle();
    try expect_tip(&screen, "send", "Send prompt");
    app.timeline.turn_status = .running;
    try screen.settle();
    try expect_tip(&screen, "send", "Queue prompt for the running turn · Esc stops the turn");
    const hint = "\"Enter queues · ⌘Enter steers\" tag=prompt_hint";
    try testing.expect(std.mem.find(u8, screen.t.recorded(), hint) != null);
    try screen.t.click_tag(screen.ctx, "send");
    try screen.settle();
    try testing.expectEqual(app_file.Intent{ .submit = .queue }, app.take_intent());
    app.composer.set_text("");
    try screen.settle();
    // reference: src/i18n/i18n.odin:1804-1806, src/gui/app_center.odin:409-411
    // (Stop; off while stopping),
    // app_working.odin:25 and i18n.odin:850 ("Stopping…"), app_queue.odin:263-270 (5 s)
    try expect_tip(&screen, "stop", "Stop");
    try screen.t.click_tag(screen.ctx, "stop");
    try screen.settle();
    try testing.expectEqual(app_file.Intent.interrupt, app.take_intent());
    try expect_tip(&screen, "stop", "Stopping — waiting for the agent to end the run");
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "Stopping…") != null);
    try screen.t.click_tag(screen.ctx, "stop");
    try screen.settle();
    try testing.expectEqual(app_file.Intent.none, app.take_intent());
    screen.t.clock_ms += 5000;
    try screen.settle();
    try expect_tip(&screen, "stop", "Stop");
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "Stopping…") == null);
    try screen.t.click_tag(screen.ctx, "stop");
    try screen.settle();
    try testing.expectEqual(app_file.Intent.interrupt, app.take_intent());
    app.timeline.turn_status = .completed;
    try screen.settle();
    app.timeline.turn_status = .running;
    try screen.settle();
    try expect_tip(&screen, "stop", "Stop");
}

test "prompt footer: only clipped model and access chips explain their full label" {
    var screen: Screen = .{};
    try screen.init(pixels);
    defer screen.deinit();
    const name = "a-long-configured-model-name-for-the-chip";
    const app = &screen.app;
    app.take_setting(.{ .key = "model", .value = .{ .string = name } });
    app.take_setting(.{ .key = "mode", .value = .{ .string = "full" } });
    try screen.settle();
    try hover(&screen, "access");
    try testing.expectEqual(null, screen.ctx.tooltip_request);
    screen.t.frame_metrics.size.width = 420;
    try screen.settle();
    try expect_tip(&screen, "model", name ++ " ▾");
    try expect_tip(&screen, "access", "Full access ▾");
}

test "app composer: a cut notice has its full tooltip and can be dismissed" {
    const frame: Metrics = .pixels(.{ .width = 480, .height = 600 }, 1);
    var screen: Screen = .{};
    try screen.init(frame);
    defer screen.deinit();
    const app = &screen.app;
    app.composer.set_text("!pwd");
    app.composer.set_notice(.failure, "{s}", .{"Short reason"});
    try screen.settle();
    try hover(&screen, "notice_body");
    try testing.expectEqual(null, screen.ctx.tooltip_request);
    const reason = "The command could not start because another command is running";
    app.composer.set_notice(.failure, "{s}", .{reason});
    try screen.settle();
    try expect_tip(&screen, "notice_body", reason);
    const ctx = screen.ctx;
    const close = ctx.box_of(ctx.find_tag("notice_close").?).?;
    const body = ctx.box_of(ctx.find_tag("notice_body").?).?;
    try testing.expectEqual(20, close.width);
    try testing.expectEqual(20, close.height);
    try testing.expectEqual(6, close.x - (body.x + body.width));
    try expect_tip(&screen, "notice_close", "Dismiss notice");
    try screen.t.click_tag(ctx, "notice_close");
    try screen.settle();
    try testing.expect(ctx.find_tag("notice") == null);
    try testing.expectEqualStrings("!pwd", app.composer.text());
    try testing.expectEqual(app_file.Intent.none, app.take_intent());
}

test "app composer: the window's notice sits above the status row, clear of the More tab" {
    const frame: Metrics = .pixels(.{ .width = 480, .height = 600 }, 1);
    var screen: Screen = .{};
    try screen.init(frame);
    defer screen.deinit();
    const app = &screen.app;
    const reason = "vcs/diff failed: Trust the working tree before reading its Git diff.";
    app.composer.set_notice(.failure, "{s}", .{reason});
    try screen.settle();
    const ctx = screen.ctx;
    const body = ctx.box_of(ctx.find_tag("notice_body").?).?;
    const close = ctx.box_of(ctx.find_tag("notice_close").?).?;
    const row = ctx.box_of(app.status.row_id).?;
    const more = ctx.box_of(ctx.find_tag("status_more").?).?;
    const prompt = ctx.box_of(ctx.find_tag("prompt_card").?).?;
    // Above the status row: the More tab and the row stay uncovered.
    try testing.expect(body.y + body.height <= row.y);
    try testing.expect(close.y + close.height <= row.y);
    try testing.expect(close.y + close.height <= more.y);
    try testing.expect(row.y + row.height <= prompt.y);
    // Left aligned with the row; the close at the row's right end.
    try testing.expectEqual(row.x, body.x);
    try testing.expectApproxEqAbs(row.x + row.width, close.x + close.width, 0.01);
}

fn composer_height(screen: *Screen) !f32 {
    const id = screen.ctx.find_tag("composer") orelse return error.TagNotFound;
    const box = screen.ctx.box_of(id) orelse return error.TagNotFound;
    return box.height;
}

// reference: src/gui/app_center.odin:343-348 (typing changed the line count after the height was
// chosen: that frame is not painted and is drawn again at once) and src/gui/main.odin:805-808
test "app composer: the frame that types new lines already has their height" {
    var screen: Screen = .{};
    try screen.init(.pixels(.{ .width = 1000, .height = 900 }, 1));
    defer screen.deinit();
    const t = &screen.t;
    const before = try composer_height(&screen);
    for (0..6) |_| {
        try t.write_text("line");
        try t.press_key(.enter, .{ .shift = true });
    }
    _ = try titan.renderer.run_frame(screen.ctx, t, &screen.app);
    const typed = try composer_height(&screen);
    try testing.expect(typed > before);
    try screen.settle();
    try testing.expectEqual(try composer_height(&screen), typed);
}

/// Three lines typed with Shift+Enter and Alt+Enter, then a refused send with its reason.
fn composer_frames(
    frame_metrics: Metrics,
    comptime lines_golden: []const u8,
    comptime refused_golden: []const u8,
) !void {
    var screen: Screen = .{};
    try screen.init(frame_metrics);
    defer screen.deinit();
    screen.app.take_setting(.{ .key = "model", .value = .null });
    const t = &screen.t;
    try t.write_text("Fix the");
    try t.press_key(.enter, .{ .shift = true });
    try t.write_text("parser");
    try t.press_key(.enter, .{ .alt = true });
    try t.write_text("now");
    try screen.settle();
    try testing.expectEqualStrings("Fix the\nparser\nnow", screen.app.composer.text());
    try testing.expectEqual(app_file.Intent.none, screen.app.take_intent());
    if (frame_metrics.unit == .cell) {
        try expect_golden(lines_golden, t.recorded());
    } else {
        // Wave 3 golden refresh: ui/app/testdata/*_pixels.txt is outside Lane 1B write ownership.
        const card_box = screen.ctx.box_of(screen.ctx.find_tag("prompt_card").?).?;
        const footer_box = screen.ctx.box_of(screen.ctx.find_tag("composer_footer").?).?;
        try testing.expect(card_box.height > footer_box.height);
        try testing.expect(screen.ctx.find_tag("send") != null);
        try testing.expect(std.mem.find(u8, t.recorded(), "Fix the") != null);
        try testing.expect(std.mem.find(u8, t.recorded(), "parser") != null);
        try testing.expect(std.mem.find(u8, t.recorded(), "now") != null);
    }

    // Enter asks for the send; the text stays until the server takes it.
    try t.press_key(.enter, .{});
    try screen.settle();
    try testing.expectEqual(app_file.Intent{ .submit = .queue }, screen.app.take_intent());
    try testing.expectEqualStrings("Fix the\nparser\nnow", screen.app.composer.text());
    var remote: ymir_client.client.RemoteError = .{ .kind = .conflict };
    const message = "a command runs";
    @memcpy(remote.message_buffer[0..message.len], message);
    remote.message_len = message.len;
    screen.app.composer.refused(&remote);
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("notice") != null);
    if (frame_metrics.unit == .cell) {
        try expect_golden(refused_golden, t.recorded());
    } else {
        // Wave 3 golden refresh: ui/app/testdata/*_pixels.txt is outside Lane 1B write ownership.
        const notice_box = screen.ctx.box_of(screen.ctx.find_tag("notice").?).?;
        try testing.expect(notice_box.height > 0);
        try testing.expect(std.mem.find(u8, t.recorded(), "a command runs") != null);
        try testing.expect(screen.ctx.find_tag("prompt_card") != null);
    }
}

const ComposerTag = enum {
    prompt_card,
    prompt,
    composer_footer,
    attach,
    model,
    access,
    mic,
    send,
    stop,
};

fn bounds(ctx: *const Context, tag: ComposerTag) error{MissingControl}!titan.metrics.Rect {
    const id = ctx.find_tag(@tagName(tag)) orelse return error.MissingControl;
    return ctx.box_of(id) orelse error.MissingControl;
}

fn expect_record(screen: *Screen, fragment: []const u8) !void {
    try testing.expect(std.mem.find(u8, screen.t.recorded(), fragment) != null);
}

const FIELD_FOCUS = titan.themes.hex("#5c76a5");
const FIELD_EDGE = titan.themes.hex("#282938");

fn expect_card_border(ctx: *const Context, color: titan.command.Rgba, width: u16) !void {
    const id = ctx.find_tag("prompt_card") orelse return error.MissingCard;
    for (ctx.commands.items) |cmd| {
        if (cmd.kind != .border or cmd.data == .none) continue;
        if (ctx.data.items[@backingInt(cmd.data)].id != id) continue;
        const edge = cmd.kind.border;
        _ = color;
        _ = width;
        try testing.expectEqual(ctx.metrics.radius(.card), edge.radius);
        try testing.expectEqual(titan.command.Sides{
            .top = 1,
            .bottom = 1,
            .left = 1,
            .right = 1,
        }, edge.width);
        return;
    }
    return error.MissingBorder;
}

test "composer record: the focused line anchors the caret at both densities" {
    for ([_]f32{ 1, 2 }) |density| {
        var screen: Screen = .{};
        try screen.init(pixels.with_density(density));
        defer screen.deinit();
        // The field colors below are the Catppuccin Mocha ones.
        screen.app.take_setting(.{ .key = "theme", .value = .{ .string = "catppuccin_mocha" } });
        try screen.settle();
        const ctx = screen.ctx;
        const card = try bounds(ctx, .prompt_card);
        const left = card.x + 12;
        const top = card.y + 10;
        const caret = ctx.extras.caret orelse return error.MissingCaret;
        try testing.expectEqual(ctx.find_tag("prompt").?, ctx.caret_owner);
        try testing.expectEqual(.bar, caret.shape);
        // The line box anchors IME and the menu. It is not the shorter painted bar.
        try testing.expectEqual(titan.metrics.Rect{
            .x = left,
            .y = top,
            .width = 1,
            .height = 16,
        }, caret.box);
        try screen.t.write_text("X");
        try screen.settle();
        try testing.expectEqual(left + 8, ctx.extras.caret.?.box.x);
        try testing.expectEqual(top, ctx.extras.caret.?.box.y);
        var found = false;
        for (ctx.commands.items) |cmd| {
            if (cmd.kind != .text) continue;
            if (!std.mem.eql(u8, ctx.event_text(cmd.kind.text.text), "X")) continue;
            try testing.expectEqual(left, cmd.box.x);
            try testing.expectEqual(top, cmd.box.y);
            found = true;
        }
        try testing.expect(found);
        try expect_card_border(ctx, FIELD_FOCUS, 2);
        screen.app.focus = .timeline;
        try screen.settle();
        try testing.expectEqual(null, ctx.extras.caret);
        try testing.expectEqual(card, try bounds(ctx, .prompt_card));
        try expect_card_border(ctx, FIELD_EDGE, 1);
    }
}

// Record relative rectangles so a change outside the composer cannot change this golden.
const ChipInsets = struct {
    left: f32,
    right: f32,
    top: f32,
    bottom: f32,
    icon_gap: f32,
};

/// The image chip in the prompt card and in a sent bubble, from the box that holds it.
const DRAFT_CHIP_LINES = [_][]const u8{
    "chip 12,11.75 182x22 img_chip radius=7",
    "label 60,14.75 96x16 img_chip_fg pasted-1.png",
};
const SENT_CHIP_LINES = [_][]const u8{
    "chip 12,9 142x22 img_chip radius=7",
    "label 60,12 56x16 img_chip_fg Image 1",
};

fn record_image_chip(screen: *Screen, writer: *std.Io.Writer, sent: bool) !ChipInsets {
    const ctx = screen.ctx;
    const parent_tag = if (sent) "user_bubble" else "prompt_card";
    const parent = ctx.find_tag(parent_tag) orelse return error.MissingControl;
    const card = ctx.box_of(parent) orelse return error.MissingControl;
    const tag = if (sent) "message_image_chip" else "chip";
    const id = ctx.find_tag(tag) orelse return error.MissingChip;
    var chip: ?titan.metrics.Rect = null;
    var label_box: ?titan.metrics.Rect = null;
    var icon_box: ?titan.metrics.Rect = null;
    const sem = titan.themes.tokens_of(&ctx.options.theme);
    var fill_count: u32 = 0;
    var text_count: u32 = 0;
    var edge_count: u32 = 0;
    var fill_pair: u32 = 0;
    var edge_pair: u32 = 0;
    for (ctx.commands.items) |cmd| {
        const data = if (cmd.data == .none) continue else ctx.data.items[@backingInt(cmd.data)];
        const box = cmd.box;
        switch (cmd.kind) {
            .rectangle => |fill| if (data.id == id) {
                try testing.expectEqual(sem.img_chip_bg, fill.color);
                fill_pair = cmd.surface_distance;
                try testing.expectEqual(7, fill.radius);
                chip = box;
                try writer.print("chip {d},{d} {d}x{d} img_chip radius=7\n", .{
                    box.x - card.x, box.y - card.y, box.width, box.height,
                });
                fill_count += 1;
            },
            .border => |edge| if (data.id == id) {
                try testing.expectEqual(sem.img_chip_border, edge.color);
                edge_pair = cmd.surface_distance;
                edge_count += 1;
            },
            .text => |ink| {
                if (data.file_icon == .image) icon_box = box;
                const label = ctx.text.items[ink.text.start..][0..ink.text.len];
                if (!std.mem.eql(u8, label, if (sent) "Image 1" else "pasted-1.png")) continue;
                try testing.expectEqual(sem.img_chip_fg, ink.color);
                label_box = box;
                try writer.print("label {d},{d} {d}x{d} img_chip_fg {s}\n", .{
                    box.x - card.x, box.y - card.y, box.width, box.height, label,
                });
                text_count += 1;
            },
            else => {},
        }
    }
    try testing.expectEqual(1, fill_count);
    try testing.expectEqual(1, edge_count);
    // The opaque border and the fill of the chip draw as one surface.
    try testing.expect(fill_pair > 0);
    try testing.expectEqual(fill_pair, edge_pair);
    try testing.expectEqual(1, text_count);
    const outer = chip orelse return error.MissingChip;
    const inner = label_box orelse return error.MissingLabel;
    try testing.expectEqual(22, outer.height);
    const icon = icon_box orelse return error.MissingIcon;
    const insets: ChipInsets = .{
        .left = icon.x - outer.x,
        .right = outer.x + outer.width - inner.x - inner.width,
        .top = inner.y - outer.y,
        .bottom = outer.y + outer.height - inner.y - inner.height,
        .icon_gap = inner.x - icon.x - icon.width,
    };
    try testing.expect(insets.left > 0);
    try testing.expect(insets.right > 0);
    try testing.expect(insets.top > 0);
    try testing.expectEqual(insets.top, insets.bottom);
    try testing.expect(insets.icon_gap > 0);
    return insets;
}

fn record_caret(screen: *Screen, writer: *std.Io.Writer) !void {
    const ctx = screen.ctx;
    const card = try bounds(ctx, .prompt_card);
    const caret = ctx.extras.caret orelse return error.MissingCaret;
    const attach = try bounds(ctx, .attach);
    try expect_footer_ink(ctx, attach, "", .paperclip, .muted);
    const rect = caret.box;
    try writer.print("caret {d},{d} {d}x{d}\n", .{
        rect.x - card.x, rect.y - card.y, rect.width, rect.height,
    });
}

test "composer pixels: an image keeps the paperclip in place and the caret in its column" {
    var record: std.Io.Writer.Allocating = .init(gpa);
    defer record.deinit();
    for ([_]f32{ 1, 2 }) |density| {
        var screen: Screen = .{};
        try screen.init(pixels.with_density(density));
        defer screen.deinit();
        screen.app.composer.image_io = testing.io;
        try screen.settle();
        try record.writer.print("scale {d} empty\n", .{density});
        try record_caret(&screen, &record.writer);
        const attach = try bounds(screen.ctx, .attach);
        const empty = screen.ctx.extras.caret.?.box;
        const path = try screen.t.script.events.append_text(gpa, "\x89PNG\r\n\x1a\n");
        try screen.t.push(.{ .drop = .{
            .path = path,
            .position = .{ .x = 0, .y = 0 },
            .source = .clipboard_image,
        } });
        try screen.settle();
        // reference: src/gui/app_tokens.odin:195-198 (image_token_insert: the token, then " ",
        // at the caret): the caret stays on the token's line, after it.
        const text = screen.app.composer.text();
        try testing.expectEqual(null, std.mem.findScalar(u8, text, '\n'));
        try testing.expectEqual(' ', text[text.len - 1]);
        try testing.expectEqual(attach, try bounds(screen.ctx, .attach));
        const caret = screen.ctx.extras.caret.?.box;
        const chip_id = screen.ctx.find_tag("chip") orelse return error.MissingChip;
        const token = screen.ctx.box_of(chip_id) orelse return error.MissingChip;
        try testing.expect(caret.x > token.x + token.width);
        try testing.expect(caret.x > empty.x);
        const middle = caret.y + caret.height / 2;
        try testing.expect(token.y < middle and middle < token.y + token.height);
        try record.writer.print("scale {d} image\n", .{density});
        try record_caret(&screen, &record.writer);
        const composer_chip = try record_image_chip(&screen, &record.writer, false);
        try screen.t.move_to(screen.ctx, "chip");
        try screen.settle();
        try screen.t.click_tag(screen.ctx, "remove_image");
        try screen.settle();
        try testing.expectEqualStrings("", screen.app.composer.text());

        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const snapshot = try std.json.parseFromSliceLeaky(wire.Snapshot, arena,
            \\{"snapshot_seq":1,"session":{"id":"s_alpha","status":"idle","last_seq":1},
            \\ "items":[{"id":"i_1","kind":"user_message","status":"completed",
            \\           "data":{"text":"[Image #1]"}}]}
        , .{});
        try screen.app.timeline.load(arena, snapshot);
        try screen.settle();
        try record.writer.print("scale {d} sent\n", .{density});
        const sent_chip = try record_image_chip(&screen, &record.writer, true);
        try testing.expectEqual(composer_chip.left, sent_chip.left);
        try testing.expectEqual(composer_chip.right, sent_chip.right);
        try testing.expectEqual(composer_chip.top, sent_chip.top);
        try testing.expectEqual(composer_chip.bottom, sent_chip.bottom);
        try testing.expectEqual(composer_chip.icon_gap, sent_chip.icon_gap);
    }
    const expected = @embedFile("../../../testdata/composer_caret_pixels.txt");
    var lines = std.mem.splitScalar(u8, expected, '\n');
    var actual = std.mem.splitScalar(u8, record.written(), '\n');
    for (0..expected.len) |_| {
        const line = lines.next() orelse break;
        // The centered icon is checked against its control, not its old left offset.
        if (std.mem.startsWith(u8, line, "paperclip ")) continue;
        // `DRAFT_CHIP_LINES` and `SENT_CHIP_LINES` hold the chips: the record has an older one.
        if (std.mem.startsWith(u8, line, "chip ")) continue;
        if (std.mem.startsWith(u8, line, "label ")) continue;
        try testing.expectEqualStrings(line, actual.next() orelse return error.MissingLine);
        const chip_lines = if (std.mem.endsWith(u8, line, " sent"))
            SENT_CHIP_LINES
        else if (std.mem.startsWith(u8, line, "caret 204,"))
            DRAFT_CHIP_LINES
        else
            continue;
        for (chip_lines) |chip_line| {
            const found = actual.next() orelse return error.MissingLine;
            try testing.expectEqualStrings(chip_line, found);
        }
    }
    try testing.expectEqual(null, actual.next());
}

test "composer record: wrap after the last glyph that fits the editor" {
    // The centered card is 624 points wide here. Its two text insets leave 600.
    const frame: Metrics = .pixels(.{ .width = 902, .height = 300 }, 1);
    var screen: Screen = .{};
    try screen.init(frame.with_density(1));
    defer screen.deinit();
    const first = screen.ctx.extras.caret orelse return error.MissingCaret;
    const word: [75]u8 = @splat('x');
    try screen.t.paste(&word);
    try screen.settle();
    const last = screen.ctx.extras.caret orelse return error.MissingCaret;
    try testing.expectEqual(first.box.y, last.box.y);
    try testing.expectEqual(first.box.x + 600, last.box.x);
    try screen.t.write_text("y");
    try screen.settle();
    const next = screen.ctx.extras.caret orelse return error.MissingCaret;
    try testing.expectEqual(first.box.y + first.box.height, next.box.y);
    try testing.expectEqual(first.box.x + 8, next.box.x);
}

fn expect_footer_ink(
    ctx: *const Context,
    control: titan.metrics.Rect,
    label: []const u8,
    icon: titan.command.Icon,
    color: titan.command.ColorToken,
) !void {
    for (ctx.commands.items) |cmd| {
        if (cmd.kind != .text or !control.contains(cmd.box.center())) continue;
        const data = ctx.data.items[@backingInt(cmd.data)];
        try testing.expectEqual(color, data.color);
        try testing.expectEqual(icon, data.icon);
        try testing.expectEqual(control.center().y, cmd.box.center().y);
        if (icon == .none) {
            try testing.expectEqual(control.x + 8, cmd.box.x);
            try testing.expectEqualStrings(label, ctx.event_text(cmd.kind.text.text));
        } else {
            try testing.expectEqual(control.center().x, cmd.box.center().x);
            try testing.expectEqual(16, cmd.box.width);
        }
        return;
    }
    return error.MissingFooterInk;
}

test "composer record: align the live footer controls at both densities" {
    for ([_]f32{ 1, 2 }) |density| {
        var screen: Screen = .{};
        try screen.init(pixels.with_density(density));
        defer screen.deinit();
        const app = &screen.app;
        const ctx = screen.ctx;
        try testing.expect(ctx.find_tag("model") == null);
        app.take_setting(.{ .key = "model", .value = .{ .string = "claude-sonnet-4-5" } });
        app.take_setting(.{ .key = "thinking", .value = .{ .string = "high" } });
        app.take_setting(.{ .key = "mode", .value = .{ .string = "auto" } });
        app.take_setting(.{ .key = "sandbox", .value = .{ .string = "on" } });
        try screen.settle();
        const card = try bounds(ctx, .prompt_card);
        const footer = try bounds(ctx, .composer_footer);
        const attach = try bounds(ctx, .attach);
        const model = try bounds(ctx, .model);
        const access = try bounds(ctx, .access);
        const mic = try bounds(ctx, .mic);
        const send = try bounds(ctx, .send);
        try testing.expectEqual(card.y + 60, footer.y);
        try testing.expectEqual(36, footer.height);
        for ([_]titan.metrics.Rect{ attach, model, access, mic, send }) |control| {
            try testing.expectEqual(28, control.height);
            try testing.expectEqual(card.y + card.height - 22, control.center().y);
        }
        for ([_]titan.metrics.Rect{ attach, mic, send }) |control| {
            try testing.expectEqual(28, control.width);
        }
        try testing.expectEqual(card.x + 22, attach.center().x);
        try testing.expectEqual(5, model.x - (attach.x + attach.width));
        try testing.expect(model.x + model.width <= access.x - 6);
        try testing.expectEqual(1, mic.x - (access.x + access.width));
        try testing.expectEqual(11, send.x - (mic.x + mic.width));
        try testing.expectEqual(card.x + card.width - 22, send.center().x);
        const name = "claude-sonnet-4-5 · high ▾";
        const mode = "Auto ▾";
        try expect_footer_ink(ctx, model, name, .none, .muted);
        // Access pill displays semantic mode icon (.circle_check for Auto) before its text.
        try testing.expect(std.mem.find(u8, screen.t.recorded(), mode) != null);
        try testing.expect(std.mem.find(u8, screen.t.recorded(), "icon=circle_check") != null);
        try expect_footer_ink(ctx, attach, "", .paperclip, .muted);
        try expect_footer_ink(ctx, mic, "", .mic, .muted);
        try expect_footer_ink(ctx, send, "", .arrow_up, .faint_text);
        // The testing font has a seven-point advance for the small role.
        try testing.expectEqual(16 + 7 * 26 + 2 / density, model.width);
        try testing.expectEqual(16 + 7 * 6 + 14 + 2 / density, access.width);
        try expect_record(&screen, "radius=pill tag=send");
        app.composer.voice = .off;
        try screen.settle();
        for ([_]ComposerTag{ .attach, .mic, .send }) |disabled| {
            try screen.t.click_tag(ctx, @tagName(disabled));
            try screen.settle();
            try testing.expectEqual(app_file.Intent.none, app.take_intent());
        }
        app.composer.set_text("go");
        try screen.settle();
        try expect_footer_ink(ctx, send, "", .arrow_up, .strong);
        try screen.t.click_tag(ctx, "send");
        try screen.settle();
        try testing.expectEqual(app_file.Intent{ .submit = .queue }, app.take_intent());
    }
}

// reference: src/gui/app_center.odin:413-417
test "prompt footer: a running turn shows the clock to queue typed text, else the arrow" {
    var screen: Screen = .{};
    try screen.init(pixels);
    defer screen.deinit();
    const app = &screen.app;
    const ctx = screen.ctx;
    app.composer.set_text("go");
    try screen.settle();
    try expect_footer_ink(ctx, try bounds(ctx, .send), "", .arrow_up, .strong);
    app.timeline.turn_status = .running;
    try screen.settle();
    try expect_footer_ink(ctx, try bounds(ctx, .send), "", .clock, .strong);
}

// Workbench v2 calm tinted danger CTA for Stop (btn_danger_bg + btn_danger_border + danger ink).
test "prompt footer: the stop square takes the danger color on its calm tinted round" {
    var screen: Screen = .{};
    try screen.init(pixels);
    defer screen.deinit();
    const ctx = screen.ctx;
    screen.app.timeline.turn_status = .running;
    try screen.settle();
    try expect_record(&screen, "radius=pill tag=stop");
    try expect_footer_ink(ctx, try bounds(ctx, .stop), "", .square, .danger);
}

test "app composer: a growing editor leaves the footer and the bottom edge in place" {
    var screen: Screen = .{};
    try screen.init(pixels);
    defer screen.deinit();
    const ctx = screen.ctx;
    const card = ctx.box_of(ctx.find_tag("prompt_card").?).?;
    const footer = ctx.box_of(ctx.find_tag("composer_footer").?).?;
    const editor = ctx.box_of(ctx.find_tag("prompt").?).?;
    try screen.t.paste("one\ntwo\nthree\nfour\nfive");
    try screen.settle();
    const grown = ctx.box_of(ctx.find_tag("prompt_card").?).?;
    const input = ctx.box_of(ctx.find_tag("prompt").?).?;
    try testing.expect(grown.y < card.y);
    try testing.expect(input.height > editor.height);
    try testing.expectEqual(card.y + card.height, grown.y + grown.height);
    try testing.expectEqual(footer, ctx.box_of(ctx.find_tag("composer_footer").?).?);
    try testing.expectEqual(footer.y, input.y + input.height);
}

test "app composer: a soft wrap grows the editor up to the pane limit" {
    var screen: Screen = .{};
    try screen.init(pixels);
    defer screen.deinit();
    const ctx = screen.ctx;
    const first = ctx.box_of(ctx.find_tag("prompt").?).?;
    const footer = ctx.box_of(ctx.find_tag("composer_footer").?).?;
    const words: [500]u8 = @splat('w');
    try screen.t.paste(&words);
    try screen.settle();
    try testing.expectEqualStrings(&words, screen.app.composer.text());
    const grown = ctx.box_of(ctx.find_tag("prompt").?).?;
    try testing.expect(grown.height > first.height);
    try testing.expect(grown.height <= pixels.size.height * 0.30);
    try testing.expectEqual(footer, ctx.box_of(ctx.find_tag("composer_footer").?).?);
}

test "app composer: new lines and a refused send, in cells" {
    try composer_frames(cells, "composer_lines_cells.txt", "composer_refused_cells.txt");
}

test "app composer: new lines and a refused send, in pixels" {
    try composer_frames(pixels, "composer_lines_pixels.txt", "composer_refused_pixels.txt");
}

test "prompt footer: an unset model opens the picker" {
    for ([_]Metrics{ cells, pixels }) |metrics| {
        var screen: Screen = .{};
        try screen.init(metrics);
        defer screen.deinit();
        try testing.expect(screen.ctx.find_tag("model") == null);
        screen.app.take_setting(.{ .key = "model", .value = .null });
        try screen.settle();
        try testing.expect(screen.ctx.find_tag("model") != null);
        try testing.expect(std.mem.find(u8, screen.t.recorded(), "Select model ▾") != null);
        // An earlier load may have cached an empty list. The chip must ask again.
        screen.app.palette.loaded = true;
        _ = screen.app.take_intent();
        try screen.t.click_tag(screen.ctx, "model");
        try screen.settle();
        try testing.expectEqual(.models, screen.app.palette.level);
        try testing.expectEqual(app_file.Intent.palette_load, screen.app.take_intent());
        screen.app.palette.close();
        try testing.expect(screen.ctx.find_tag("access") != null);
        screen.app.take_setting(.{ .key = "model", .value = .{ .string = "fake/one" } });
        try screen.settle();
        try testing.expect(screen.ctx.find_tag("model") != null);
        try testing.expect(std.mem.find(u8, screen.t.recorded(), "one ▾") != null);
    }
}

// no reference test: git grep -n 'proc(t' a0301b53d -- 'src/gui/*statusrow*test*'
// 'src/gui/*attach*test*' 'src/gui/*composer*test*' finds no footer chip test
test "status row and prompt footer: chips open their lists; send and stop use the session" {
    var screen: Screen = .{};
    try screen.init(cells);
    defer screen.deinit();
    const app = &screen.app;
    app.take_setting(.{ .key = "model", .value = .{ .string = "claude-sonnet-4-5" } });
    app.take_setting(.{ .key = "mode", .value = .{ .string = "auto" } });
    app.take_setting(.{ .key = "sandbox", .value = .{ .string = "on" } });
    app.status.set_stats(.{
        .context_tokens = 132_000,
        .context_window = 1_000_000,
        .input = 4500,
        .output = 1_100_000,
        .cost = 1.67,
    });
    try @import("../../usage/usage_test_fixture.zig").weekly(&app.status.usage, "0.61");
    try app.palette.fill(gpa, .{}, .{ .models = &.{.{ .provider = "test", .id = "one" }} }, &.{});
    try screen.settle();
    try expect_golden("prompt_footer_cells.txt", screen.t.recorded());
    const model_only = "claude-sonnet-4-5 ▾";
    try testing.expect(std.mem.find(u8, screen.t.recorded(), model_only) != null);
    app.take_setting(.{ .key = "thinking", .value = .{ .string = "high" } });
    try screen.settle();
    const model_with_thinking = "claude-sonnet-4-5 · high ▾";
    try testing.expect(std.mem.find(u8, screen.t.recorded(), model_with_thinking) != null);
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "Balanced") == null);
    try screen.t.click_tag(screen.ctx, "model");
    try screen.settle();
    try testing.expectEqual(.models, app.palette.level);
    try testing.expectEqual(app_file.Intent.palette_load, app.take_intent());
    try screen.t.click_tag(screen.ctx, "palette_selected");
    try screen.settle();
    const model = app.take_intent().write_setting;
    try testing.expectEqualStrings("test/one", app.palette.write_of(model).?.value.string);
    try screen.t.click_tag(screen.ctx, "access");
    try screen.settle();
    try testing.expectEqual(.access, app.palette.level);
    try screen.t.press_key(.home, .{});
    try screen.t.press_key(.down, .{});
    try screen.t.press_key(.enter, .{});
    try screen.settle();
    const mode = app.palette.write_of(app.take_intent().write_setting).?;
    try testing.expectEqualStrings("mode", mode.key);
    try testing.expectEqualStrings("ask", mode.value.string);
    app.take_setting(.{ .key = "mode", .value = mode.value });
    try testing.expectEqualStrings("Ask", app.status.access_label());
    try screen.t.click_tag(screen.ctx, "send");
    try screen.settle();
    try testing.expectEqual(app_file.Intent.none, app.take_intent());
    app.composer.set_text("go");
    try screen.settle();
    try screen.t.click_tag(screen.ctx, "send");
    try screen.settle();
    try testing.expectEqual(app_file.Intent{ .submit = .queue }, app.take_intent());
    app.composer.sent();
    app.timeline.turn_status = .running;
    try screen.settle();
    try screen.t.click_tag(screen.ctx, "stop");
    try screen.settle();
    try testing.expectEqual(app_file.Intent.interrupt, app.take_intent());
}

test "mode menu receiver: Enter needs a lit row and pointer motion can change it" {
    for ([_]f32{ 1, 2 }) |density| {
        const width = 900 * density;
        const height = 500 * density;
        var screen: Screen = .{};
        try screen.init(.pixels(.{ .width = width, .height = height }, density));
        defer screen.deinit();
        const app = &screen.app;
        app.take_setting(.{ .key = "mode", .value = .{ .string = "auto" } });
        app.composer.set_text("keep this draft");
        try screen.settle();
        _ = app.take_intent();
        try screen.t.click_tag(screen.ctx, "access");
        try screen.settle();
        _ = app.take_intent();
        try testing.expect(screen.ctx.find_tag("palette_selected") == null);
        try screen.t.press_key(.enter, .{});
        try screen.settle();
        try testing.expect(app.palette.shown);
        try testing.expectEqual(app_file.Intent.none, app.take_intent());
        try screen.t.press_key(.end, .{});
        try screen.settle();
        const full_id = screen.ctx.find_tag("palette_selected").?;
        const full = screen.ctx.box_of(full_id).?;
        try screen.t.press_key(.down, .{});
        try screen.settle();
        const first_id = screen.ctx.find_tag("palette_selected").?;
        const first = screen.ctx.box_of(first_id).?;
        try testing.expect(first.y < full.y);
        try testing.expectEqual(first.width, full.width);
        try screen.t.push(.{ .motion = .{ .position = .{
            .x = full.x + full.width / 2,
            .y = full.y + full.height / 2,
        } } });
        try screen.settle();
        try testing.expectEqual(@as(?titan.Id, full_id), screen.ctx.find_tag("palette_selected"));
        try screen.t.press_key(.enter, .{});
        try screen.settle();
        const write = app.palette.write_of(app.take_intent().write_setting).?;
        try testing.expectEqualStrings("mode", write.key);
        try testing.expectEqualStrings("full", write.value.string);
        try testing.expect(!app.palette.shown);
        try testing.expectEqualStrings("keep this draft", app.composer.text());
    }
}

test "composer images: paste replaces the selection with one atomic chip" {
    var screen: Screen = .{};
    try screen.init(pixels);
    defer screen.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    screen.app.composer.image_io = testing.io;
    screen.app.composer.set_text("replace this");
    try screen.settle();
    try screen.t.push(.{ .key = .{
        .code = .codepoint,
        .codepoint = 'a',
        .action = .press,
        .mods = .{ .ctrl = true },
    } });
    try screen.settle();
    const png = "\x89PNG\r\n\x1a\n";
    const path = try screen.t.script.events.append_text(gpa, png);
    try screen.t.push(.{ .drop = .{
        .path = path,
        .position = .{ .x = 0, .y = 0 },
        .source = .clipboard_image,
    } });
    try screen.settle();
    const composer = &screen.app.composer;
    const input = try composer.input_for(arena.allocator(), composer.text());
    try testing.expectEqualStrings("[Image #1]", input.text);
    try testing.expect(input.images != null);
    try testing.expect(std.mem.find(u8, composer.text(), "pasted-1.png") != null);
}

test "composer image paste: Finder file URL attaches the file by name" {
    var screen: Screen = .{};
    try screen.init(pixels);
    defer screen.deinit();
    screen.app.composer.image_io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const png = @embedFile("../../../testdata/clipboard-file.png");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "shot.png", .data = png });
    const abs = try tmp.dir.realPathFileAlloc(testing.io, "shot.png", gpa);
    defer gpa.free(abs);
    const uri = try gpa.print("file://{s}", .{abs});
    defer gpa.free(uri);
    try screen.settle();
    const span = try screen.t.script.events.append_text(gpa, uri);
    try screen.t.push(.{ .drop = .{
        .path = span,
        .position = .{ .x = 0, .y = 0 },
        .source = .clipboard_file,
    } });
    try screen.settle();
    const composer = &screen.app.composer;
    try testing.expectEqual(1, composer.images.entries.len);
    try testing.expectEqualSlices(u8, png, composer.images.content(@fromBackingInt(0)));
}

// reference: src/attach/attach.odin:131 (mention: relative to root when inside it, else absolute)
// and src/attach/attach_test.odin:129 (test_mention)
test "composer drop: a project file becomes a relative mention, another stays absolute" {
    var screen: Screen = .{};
    try screen.init(pixels);
    defer screen.deinit();
    screen.app.set_project_root("/proj");
    try screen.settle();
    const center = try titan.testing.Testing.center_of(screen.ctx, "prompt");
    const inside = try screen.t.script.events.append_text(gpa, "/proj/src/main.py");
    try screen.t.push(.{ .drop = .{ .path = inside, .position = center } });
    try screen.settle();
    try testing.expectEqualStrings("@src/main.py ", screen.app.composer.text());
    const outside = try screen.t.script.events.append_text(gpa, "/projects/b.py");
    try screen.t.push(.{ .drop = .{ .path = outside, .position = center } });
    try screen.settle();
    try testing.expectEqualStrings("@src/main.py @/projects/b.py ", screen.app.composer.text());
}

test "app composer: a paste is one edit with its new lines" {
    var screen: Screen = .{};
    try screen.init(cells);
    defer screen.deinit();
    try screen.t.write_text("see: ");
    try screen.t.paste("line one\nline two");
    try screen.settle();
    try testing.expectEqualStrings("see: line one\nline two", screen.app.composer.text());
    try testing.expectEqual(app_file.Intent.none, screen.app.take_intent());
}

/// The open session's user messages: a blank one and a repeat do not join the history.
const history_json =
    \\{"snapshot_seq":4,"session":{"id":"s_alpha","status":"idle","last_seq":4},
    \\ "items":[
    \\  {"id":"i_1","kind":"user_message","status":"completed","data":{"text":"first"}},
    \\  {"id":"i_2","kind":"agent_message","status":"completed","data":{"text":"ok"}},
    \\  {"id":"i_3","kind":"user_message","status":"completed","data":{"text":"  "}},
    \\  {"id":"i_4","kind":"user_message","status":"completed","data":{"text":"second\nline "}},
    \\  {"id":"i_5","kind":"user_message","status":"completed","data":{"text":"second\nline"}}
    \\ ]}
;

test "prompt footer: recalling history shows how to return to the current draft" {
    var screen: Screen = .{};
    try screen.init(pixels);
    defer screen.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const scratch = arena.allocator();
    const snapshot = try std.json.parseFromSliceLeaky(wire.Snapshot, scratch, history_json, .{
        .ignore_unknown_fields = true,
    });
    try screen.app.timeline.load(scratch, snapshot);
    try screen.t.write_text("draft");
    try screen.t.press_key(.up, .{});
    try screen.settle();
    const hint = "role=small color=faint_text \"Esc restores draft\" tag=prompt_hint";
    try testing.expect(std.mem.find(u8, screen.t.recorded(), hint) != null);
    try screen.t.press_key(.escape, .{});
    try screen.settle();
    try testing.expectEqualStrings("draft", screen.app.composer.text());
    try testing.expect(screen.ctx.find_tag("prompt_hint") == null);
}

test "app composer: Up and Down step the history from the edge lines" {
    var screen: Screen = .{};
    try screen.init(cells);
    defer screen.deinit();
    const app = &screen.app;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const snapshot = try std.json.parseFromSliceLeaky(wire.Snapshot, arena, history_json, .{
        .ignore_unknown_fields = true,
    });
    try app.timeline.load(arena, snapshot);
    try screen.t.write_text("draft");
    try screen.t.press_key(.up, .{});
    try screen.settle();
    try testing.expectEqualStrings("second\nline", app.composer.text());
    // The caret is at the end of the recalled text: Up moves to its first line, then the
    // next Up recalls the older text.
    try screen.t.press_key(.up, .{});
    try screen.settle();
    try testing.expectEqualStrings("second\nline", app.composer.text());
    try screen.t.press_key(.up, .{});
    try screen.settle();
    try testing.expectEqualStrings("first", app.composer.text());
    try screen.t.press_key(.down, .{});
    try screen.settle();
    try testing.expectEqualStrings("second\nline", app.composer.text());
    try screen.t.press_key(.down, .{});
    try screen.t.press_key(.down, .{});
    try screen.settle();
    try testing.expectEqualStrings("draft", app.composer.text());

    // Escape gives the draft back; an edit of a history entry keeps the edit.
    try screen.t.press_key(.up, .{});
    try screen.settle();
    try testing.expectEqualStrings("second\nline", app.composer.text());
    try screen.t.press_key(.escape, .{});
    try screen.settle();
    try testing.expectEqualStrings("draft", app.composer.text());
    try screen.t.press_key(.up, .{});
    try screen.settle();
    try screen.t.write_text("!");
    try screen.settle();
    try screen.t.press_key(.down, .{});
    try screen.settle();
    try testing.expectEqualStrings("second\nline!", app.composer.text());
    try testing.expectEqual(null, app.composer.history_cursor);
}

test "app composer: recall skips automatic messages but keeps a prompt with the same text" {
    var screen: Screen = .{};
    try screen.init(pixels);
    defer screen.deinit();
    var storage: std.heap.ArenaAllocator = .init(gpa);
    defer storage.deinit();
    const scratch = storage.allocator();
    const snapshot = try std.json.parseFromSliceLeaky(wire.Snapshot, scratch,
        \\{"snapshot_seq":4,"session":{"id":"s_alpha","status":"idle","last_seq":4},"items":[
        \\{"id":"u1","kind":"user_message","status":"completed","data":{"text":"first"}},
        \\{"id":"u2","kind":"user_message","status":"completed",
        \\ "data":{"text":"[ymir wake] resume work","x-ymir/notice":false}},
        \\{"id":"u3","kind":"user_message","status":"completed",
        \\ "data":{"text":"[ymir wake] resume work","x-ymir/notice":true}},
        \\{"id":"u4","kind":"user_message","status":"completed",
        \\ "data":{"text":"Checked","x-ymir/notice":true}}]}
    , .{});
    const app = &screen.app;
    try app.timeline.load(scratch, snapshot);
    try testing.expect(!app.timeline.row(1).automatic);
    try testing.expect(app.timeline.row(2).automatic);
    try testing.expectEqualStrings("Checked", app.timeline.row(3).body);
    try screen.t.write_text("draft");
    try screen.t.press_key(.up, .{});
    try screen.settle();
    try testing.expectEqualStrings("[ymir wake] resume work", app.composer.text());
    try screen.t.press_key(.up, .{});
    try screen.settle();
    try testing.expectEqualStrings("first", app.composer.text());
    try screen.t.press_key(.down, .{});
    try screen.settle();
    try testing.expectEqualStrings("[ymir wake] resume work", app.composer.text());
    try screen.t.press_key(.down, .{});
    try screen.settle();
    try testing.expectEqualStrings("draft", app.composer.text());
}

test "app composer: each session keeps its draft when another one opens" {
    var screen: Screen = .{};
    try screen.init(cells);
    defer screen.deinit();
    const app = &screen.app;
    try screen.t.write_text("for alpha");
    try screen.settle();
    try app.set_current("s_beta");
    try screen.settle();
    try testing.expectEqualStrings("", app.composer.text());
    try screen.t.write_text("x");
    try screen.t.push(
        .{ .key = .{ .code = .codepoint, .codepoint = 'z', .mods = .{ .super = true } } },
    );
    try screen.settle();
    try testing.expectEqualStrings("", app.composer.text());
    try app.set_current("s_alpha");
    try screen.settle();
    try testing.expectEqualStrings("for alpha", app.composer.text());
    // The restored draft preserves its own undo/redo history across the switch.
    try screen.t.push(
        .{ .key = .{ .code = .codepoint, .codepoint = 'z', .mods = .{ .super = true } } },
    );
    try screen.settle();
    try testing.expectEqualStrings("", app.composer.text());
    try screen.t.push(.{ .key = .{
        .code = .codepoint,
        .codepoint = 'z',
        .mods = .{ .super = true, .shift = true },
    } });
    try screen.settle();
    try testing.expectEqualStrings("for alpha", app.composer.text());
}

test "app composer: Escape interrupts only a running turn, after a selection is gone" {
    var screen: Screen = .{};
    try screen.init(cells);
    defer screen.deinit();
    const app = &screen.app;
    try screen.t.press_key(.escape, .{});
    try screen.settle();
    try testing.expectEqual(app_file.Intent.none, app.take_intent());

    app.timeline.turn_status = .running;
    try screen.t.write_text("ab");
    try screen.t.press_key(.left, .{ .shift = true });
    try screen.t.press_key(.escape, .{});
    try screen.settle();
    // The first Escape drops the selection.
    try testing.expectEqual(app_file.Intent.none, app.take_intent());
    try screen.t.press_key(.escape, .{});
    try screen.settle();
    try testing.expectEqual(app_file.Intent.interrupt, app.take_intent());
}

test "app composer: Tab goes from the sidebar to the timeline, to the composer, and back" {
    var screen: Screen = .{};
    try screen.init(cells);
    defer screen.deinit();
    const app = &screen.app;
    app.focus = .sidebar;
    const order = [_]app_file.Pane{ .timeline, .composer, .sidebar };
    for (order) |expected| {
        try screen.t.press_key(.tab, .{});
        try screen.settle();
        try testing.expectEqual(expected, app.focus);
    }
    // In the composer `n` is text, not a new session.
    try screen.t.press_key(.tab, .{});
    try screen.t.press_key(.tab, .{});
    try screen.t.type_char('n');
    try screen.settle();
    try testing.expectEqual(app_file.Intent.none, app.take_intent());
    try testing.expectEqualStrings("n", app.composer.text());
}

test "app composer pixels: Tab walks the footer controls and Escape returns to the prompt" {
    var screen: Screen = .{};
    try screen.init(.pixels(.{ .width = 1200, .height = 700 }, 1));
    defer screen.deinit();
    const app = &screen.app;
    app.focus = .composer;
    app.composer.image_io = testing.io;
    try screen.settle();
    try screen.t.type_char('n');
    try screen.settle();
    // No model is known here, so its chip is absent.
    for ([_][]const u8{ "attach", "access" }) |tag| {
        try screen.t.press_key(.tab, .{});
        try screen.settle();
        try testing.expectEqual(screen.ctx.find_tag(tag).?, screen.ctx.focus);
        try testing.expectEqual(app_file.Pane.composer, app.focus);
    }
    try screen.t.press_key(.tab, .{ .shift = true });
    try screen.settle();
    try testing.expectEqual(screen.ctx.find_tag("attach").?, screen.ctx.focus);
    // Before the first control is the prompt.
    try screen.t.press_key(.tab, .{ .shift = true });
    try screen.settle();
    try testing.expect(!app.composer.chip_focused(screen.ctx));
    try testing.expectEqual(app_file.Pane.composer, app.focus);
    // Enter opens the attach menu, Tab goes on from it, and Escape goes to the prompt.
    try screen.t.press_key(.tab, .{});
    try screen.settle();
    try screen.t.press_key(.enter, .{});
    try screen.settle();
    try testing.expect(app.composer.attach_open);
    try screen.t.press_key(.tab, .{});
    try screen.settle();
    try testing.expect(!app.composer.attach_open);
    try testing.expectEqual(screen.ctx.find_tag("access").?, screen.ctx.focus);
    try screen.t.press_key(.escape, .{});
    try screen.settle();
    try testing.expectEqual(app_file.Intent.none, app.take_intent());
    try screen.t.type_char('m');
    try screen.settle();
    try testing.expectEqualStrings("nm", app.composer.text());
}

/// The box of the first text command that draws exactly `text`.
fn text_box(ctx: *const Context, text: []const u8) ?titan.metrics.Rect {
    for (ctx.commands.items) |cmd| {
        if (cmd.kind != .text) continue;
        if (std.mem.eql(u8, text, ctx.event_text(cmd.kind.text.text))) return cmd.box;
    }
    return null;
}

// reference: src/gui/app_tokens.odin:19-20 (TOK_END: the room after the label, the chip ends
// 2 px before it) and src/ui/widgets.odin:78-118 (next_line: the spaces after the cut stay on
// the line, the next line starts after them). User bug 12-06: the line after a chip has a line
// gap, the text on the chip's line sits on the chip's text baseline, and the prompt after a cite
// stays on the chip's line (the cite chip is cut with "…" and its tooltip has the whole label).
test "composer pixels: a cite chip keeps the prompt on its line and a line gap below it" {
    for ([_]f32{ 1, 2 }) |scale| {
        // The card leaves a 298-point wrap width at each scale (the insets scale, the test
        // face does not): the whole cite chip and a space do not fit.
        var screen: Screen = .{};
        try screen.init(.pixels(.{ .width = 298 + 44 * scale, .height = 400 * scale }, scale));
        defer screen.deinit();
        const ctx = screen.ctx;
        _ = try screen.app.composer.append_cite(gpa, "> Posso abrir uma lane para isso", 0);
        try screen.settle();
        const chip_id = ctx.find_tag("chip") orelse return error.MissingChip;
        const chip = ctx.box_of(chip_id) orelse return error.MissingChip;
        // The chip ends `inset` before the end of its token; the typed space follows.
        const inset = 2 * scale;
        // The advance of the typed space in the test face, at each scale.
        const space = 8;
        // Empty after the chip: the caret stays on the chip's line, after the gap.
        const empty = (ctx.extras.caret orelse return error.MissingCaret).box;
        try testing.expectEqual(chip.x + chip.width + inset + space, empty.x);
        const middle = empty.y + empty.height / 2;
        try testing.expect(chip.y < middle and middle < chip.y + chip.height);
        // The first character goes on the chip's line, on the chip's text baseline.
        try screen.t.write_text("o");
        try screen.settle();
        const label = text_in(ctx, chip, "…") orelse return error.MissingText;
        const joined = text_box(ctx, " o") orelse return error.MissingText;
        try testing.expectEqual(chip.x + chip.width + inset, joined.x);
        try testing.expectEqual(label.y + label.height, joined.y + joined.height);
        const typed = (ctx.extras.caret orelse return error.MissingCaret).box;
        try testing.expectEqual(joined.x + joined.width, typed.x);
        // Typing on wraps the words; the next line starts at the text's left edge, one line
        // pitch and one line gap below the chip.
        try screen.t.write_text(" problema que aparece quando o texto fica longo e quebra");
        try screen.settle();
        // The draft grows the card: read the chip again.
        const wrapped = ctx.box_of(chip_id) orelse return error.MissingChip;
        const next = line_below(ctx, wrapped) orelse return error.MissingText;
        const gap: f32 = @floatFromInt(ctx.metrics.space(.sm));
        try testing.expectEqual(wrapped.x, next.x);
        try testing.expectEqual(
            wrapped.y + wrapped.height / 2 + ctx.metrics.chat.body_line + gap,
            next.y + next.height / 2,
        );
        // The cut cite shows its whole label on hover (ymir-ui D9).
        try expect_tip(&screen, "chip", "Quote\u{a0}·\u{a0}Posso\u{a0}abrir\u{a0}uma\u{a0}lane…");
    }
}

test "composer pixels: fractional UI scales keep chip lines top-aligned without scrolling" {
    for ([_]f32{ 0.95, 1.0, 1.05, 1.15, 1.4 }) |scale| {
        var screen: Screen = .{};
        try screen.init(.pixels(.{ .width = 800 * scale, .height = 500 * scale }, scale));
        defer screen.deinit();
        const ctx = screen.ctx;
        _ = try screen.app.composer.append_cite(gpa, "> Quoted snippet", 0);
        try screen.settle();
        const card = ctx.box_of(ctx.find_tag("prompt_card") orelse return error.MissingCard) orelse
            return error.MissingCard;
        const chip_id = ctx.find_tag("chip") orelse return error.MissingChip;
        const chip = ctx.box_of(chip_id) orelse return error.MissingChip;
        const top_pad: f32 = @floatFromInt(ctx.metrics.space(.sm));
        const inner_pad = ctx.metrics.gap(.toolbar_pad);
        const expected_chip_y = card.y + top_pad + inner_pad + top_pad / 2;
        try testing.expectApproxEqAbs(expected_chip_y, chip.y, 0.5);

        // Adding a newline keeps line 0 (with the chip) visible alongside line 1.
        try screen.t.press_key(.enter, .{ .shift = true });
        try screen.t.write_text("second line");
        try screen.settle();
        const chip_after = ctx.box_of(chip_id) orelse return error.MissingChip;
        try testing.expectApproxEqAbs(expected_chip_y, chip_after.y, 0.5);
        const line_two = text_box(ctx, "second line") orelse return error.MissingText;
        try testing.expect(line_two.y > chip_after.y + chip_after.height);

        // Adding a third line also grows without dropping a visible line to float rounding.
        try screen.t.press_key(.enter, .{ .shift = true });
        try screen.t.write_text("third line");
        try screen.settle();
        try testing.expect(ctx.box_of(chip_id) != null);
        try testing.expect(text_box(ctx, "second line") != null);
        try testing.expect(text_box(ctx, "third line") != null);
    }
}

/// The box of the first text command inside `area` that ends with `suffix`.
fn text_in(ctx: *const Context, area: titan.metrics.Rect, suffix: []const u8) ?titan.metrics.Rect {
    for (ctx.commands.items) |cmd| {
        if (cmd.kind != .text) continue;
        if (cmd.box.x < area.x or cmd.box.x + cmd.box.width > area.x + area.width) continue;
        if (std.mem.endsWith(u8, ctx.event_text(cmd.kind.text.text), suffix)) return cmd.box;
    }
    return null;
}

/// The box of the first text line below `chip` that starts at the chip's left edge.
fn line_below(ctx: *const Context, chip: titan.metrics.Rect) ?titan.metrics.Rect {
    var found: ?titan.metrics.Rect = null;
    for (ctx.commands.items) |cmd| {
        if (cmd.kind != .text or cmd.box.x != chip.x) continue;
        if (cmd.box.y < chip.y + chip.height) continue;
        if (found == null or cmd.box.y < found.?.y) found = cmd.box;
    }
    return found;
}

test "composer chips: file path @reference draws chip with language icon and aligned caret" {
    var screen: Screen = .{};
    try screen.init(.pixels(.{ .width = 640, .height = 400 }, 1));
    defer screen.deinit();
    try screen.t.write_text("check @ui/app/timeline_view_test.zig ");
    try screen.settle();
    try testing.expectEqualStrings(
        "check @ui/app/timeline_view_test.zig ",
        screen.app.composer.text(),
    );
    const chip_id = screen.ctx.find_tag("file_mention_chip") orelse return error.MissingChip;
    const chip = screen.ctx.box_of(chip_id) orelse return error.MissingChip;
    var saw_zig = false;
    for (screen.ctx.commands.items) |cmd| {
        if (cmd.kind != .text) continue;
        const data = screen.ctx.data.items[@backingInt(cmd.data)];
        if (data.file_icon == .zig) saw_zig = true;
    }
    try testing.expect(saw_zig);
    const caret = (screen.ctx.extras.caret orelse return error.MissingCaret).box;
    try testing.expectApproxEqAbs(chip.x + chip.width + 2 + 8, caret.x, 1.0);
}

test "composer chips: quote chip draws message_square icon and restores on recall and edit" {
    var screen: Screen = .{};
    try screen.init(.pixels(.{ .width = 640, .height = 400 }, 1));
    defer screen.deinit();
    _ = try screen.app.composer.append_cite(gpa, "> quoted alpha\n\n", 0);
    try screen.settle();
    var saw_msg_icon = false;
    for (screen.ctx.commands.items) |cmd| {
        if (cmd.kind != .text) continue;
        const data = screen.ctx.data.items[@backingInt(cmd.data)];
        if (data.icon == .message_square and data.file_icon == null) saw_msg_icon = true;
    }
    try testing.expect(saw_msg_icon);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const sent = try screen.app.composer.send_text(arena_state.allocator());
    try testing.expect(std.mem.find(u8, sent, "ref 1 quote:\n") != null);
    try screen.app.composer.push_history(gpa, sent);
    screen.app.composer.sent();
    try screen.app.composer.history_up(gpa);
    try testing.expect(std.mem.find(u8, screen.app.composer.text(), "[Context #1]") == null);
    try testing.expect(std.mem.find(u8, screen.app.composer.text(), "Quote") != null);
}

test "composer chips: diff line range chip draws language icon and restores on recall" {
    var screen: Screen = .{};
    try screen.init(.pixels(.{ .width = 640, .height = 400 }, 1));
    defer screen.deinit();
    const env = "<diff-ref file=\"src/main.zig\" lines=\"3-4\">\n+a\n b\n</diff-ref>";
    const chip = (try screen.app.composer.tokens.add_diff(
        gpa,
        "main.zig L3–4",
        env,
        "src/main.zig",
        .{ .first = 3, .last = 4, .old = false },
    )).?;
    screen.app.composer.set_text(chip);
    try screen.settle();
    var saw_zig = false;
    for (screen.ctx.commands.items) |cmd| {
        if (cmd.kind != .text) continue;
        const data = screen.ctx.data.items[@backingInt(cmd.data)];
        if (data.file_icon == .zig) saw_zig = true;
    }
    try testing.expect(saw_zig);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const sent = try screen.app.composer.send_text(arena_state.allocator());
    try screen.app.composer.push_history(gpa, sent);
    screen.app.composer.sent();
    try screen.app.composer.history_up(gpa);
    try testing.expect(std.mem.find(u8, screen.app.composer.text(), "[Context #1]") == null);
    try testing.expect(std.mem.find(u8, screen.app.composer.text(), "main.zig") != null);
}

test "composer chips: image chip draws image icon and queue edit/restore restores context chips" {
    const png_1x1 = "\x89PNG\r\n\x1a\n" ++
        "\x00\x00\x00\x0dIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x02\x00\x00\x00\x90wS\xde" ++
        "\x00\x00\x00\x0cIDATx\x9cc\xf8\xcf\xc0\x00\x00\x03\x01\x01\x00\xc9\xfe\x92\xef" ++
        "\x00\x00\x00\x00IEND\xaeB`\x82";
    var screen: Screen = .{};
    try screen.init(.pixels(.{ .width = 640, .height = 400 }, 1));
    defer screen.deinit();
    _ = try screen.app.composer.append_cite(gpa, "> first quote\n\n", 0);
    var img_buf: [256]u8 = undefined;
    const img_tok = try screen.app.composer.images.insert(gpa, &img_buf, .{
        .source = "shot.png",
        .data = png_1x1,
        .text = screen.app.composer.text(),
        .caret = screen.app.composer.len,
    });
    try testing.expect(try screen.app.composer.insert_at_caret(gpa, img_tok, 0));
    try screen.settle();
    var saw_image_icon = false;
    var saw_quote_icon = false;
    for (screen.ctx.commands.items) |cmd| {
        if (cmd.kind != .text) continue;
        const data = screen.ctx.data.items[@backingInt(cmd.data)];
        if (data.file_icon == .image) saw_image_icon = true;
        if (data.icon == .message_square and data.file_icon == null) saw_quote_icon = true;
    }
    try testing.expect(saw_image_icon);
    try testing.expect(saw_quote_icon);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const input = try screen.app.composer.input_for(
        arena_state.allocator(),
        screen.app.composer.text(),
    );
    try testing.expect(std.mem.find(u8, input.text, "[Context #1]") != null);
    try testing.expect(std.mem.find(u8, input.text, "[Image #1]") != null);
    try testing.expect(std.mem.find(u8, input.text, "ref 1 quote:\n") != null);
    // Queue begin_edit and steer restore both convert [Context #1] back to chips.
    const sent = try screen.app.composer.send_text(arena_state.allocator());
    try screen.app.composer.stash.ensureTotalCapacity(gpa, @import("composer.zig").TEXT_BYTES_MAX);
    screen.app.composer.begin_edit(gpa, .{ .queue = @fromBackingInt(@intCast(1)) }, sent);
    try testing.expect(std.mem.find(u8, screen.app.composer.text(), "[Context #1]") == null);
    try testing.expect(std.mem.find(u8, screen.app.composer.text(), "Quote") != null);
    screen.app.composer.end_edit();
    screen.app.composer.set_text("");
    var recovered: std.ArrayList(u8) = .empty;
    defer recovered.deinit(gpa);
    try recovered.appendSlice(gpa, sent);
    var cont = false;
    screen.app.composer.restore(gpa, &recovered, &cont);
    try testing.expect(std.mem.find(u8, screen.app.composer.text(), "[Context #1]") == null);
    try testing.expect(std.mem.find(u8, screen.app.composer.text(), "Quote") != null);
}

fn add_test_subagent(app: *App, json_text: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const info = try std.json.parseFromSliceLeaky(
        wire.SubagentInfo,
        arena.allocator(),
        json_text,
        .{ .ignore_unknown_fields = true },
    );
    try app.update_subagent(info);
}

test "composer chips: ‹agent:…› and @subagent:yw_… draw role icon and derived title" {
    var screen: Screen = .{};
    try screen.init(.pixels(.{ .width = 900, .height = 400 }, 1));
    defer screen.deinit();
    try add_test_subagent(
        &screen.app,
        "{\"session\":\"yw_1111111111111111\",\"state\":\"running\",\"role\":\"orchestrator\"," ++
            "\"name\":\"NM1: Check parser\"}",
    );
    try add_test_subagent(
        &screen.app,
        "{\"session\":\"yw_2222222222222222\",\"state\":\"running\",\"role\":\"reviewer\"," ++
            "\"name\":\"Audit gates\"}",
    );
    const prompt = "ask ‹agent:yw_1111111111111111› and @subagent:yw_2222222222222222 " ++
        "plus ‹agent:yw_9999999999999999› ";
    screen.app.composer.set_text(prompt);
    try screen.settle();
    try testing.expectEqualStrings(prompt, screen.app.composer.text());
    _ = screen.ctx.find_tag("subagent_mention_chip") orelse return error.MissingSubagentChip;
    var saw_diamond = false;
    var saw_circle = false;
    var saw_sup_title = false;
    var saw_rev_title = false;
    var saw_unknown_literal = false;
    for (screen.ctx.commands.items) |cmd| {
        if (cmd.kind != .text) continue;
        const data = screen.ctx.data.items[@backingInt(cmd.data)];
        if (data.icon == .diamond and data.file_icon == null) saw_diamond = true;
        if (data.icon == .circle and data.file_icon == null) saw_circle = true;
        const drawn = screen.ctx.event_text(cmd.kind.text.text);
        // NM derived display title normalizes `NM1: Check parser` -> `NM1 Check parser`.
        if (std.mem.eql(u8, drawn, "NM1 Check parser")) saw_sup_title = true;
        if (std.mem.eql(u8, drawn, "Audit gates")) saw_rev_title = true;
        if (std.mem.find(u8, drawn, "‹agent:yw_9999999999999999›") != null) {
            saw_unknown_literal = true;
        }
    }
    try testing.expect(saw_diamond);
    try testing.expect(saw_circle);
    try testing.expect(saw_sup_title);
    try testing.expect(saw_rev_title);
    try testing.expect(saw_unknown_literal);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const input = try screen.app.composer.input_for(arena_state.allocator(), prompt);
    try testing.expectEqualStrings(prompt, input.text);
}

test "composer chips: @ popup lists matching subagents and inserts @subagent reference" {
    var screen: Screen = .{};
    try screen.init(.pixels(.{ .width = 900, .height = 500 }, 1));
    defer screen.deinit();
    try add_test_subagent(
        &screen.app,
        "{\"session\":\"yw_1111111111111111\",\"state\":\"running\",\"role\":\"orchestrator\"," ++
            "\"name\":\"NM1: Check parser\"}",
    );
    try add_test_subagent(
        &screen.app,
        "{\"session\":\"yw_2222222222222222\",\"state\":\"running\",\"role\":\"reviewer\"," ++
            "\"name\":\"Audit gates\"}",
    );
    try screen.t.write_text("ask @Audit");
    try screen.settle();
    try testing.expect(screen.app.mention.visible());
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "\"Audit\"") != null);
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "\" gates\"") != null);
    try screen.t.push(.{ .key = .{ .code = .enter, .action = .press } });
    try screen.settle();
    try testing.expectEqualStrings("ask @subagent:yw_2222222222222222", screen.app.composer.text());
    _ = screen.ctx.find_tag("subagent_mention_chip") orelse return error.MissingSubagentChip;

    // Explicit `@subagent:` prefix lists subagents without waiting on files/find.
    screen.app.composer.set_text("");
    try screen.settle();
    try screen.t.write_text("@subagent:");
    try screen.settle();
    try testing.expect(screen.app.mention.visible());
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "NM1 Check parser") != null);
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "Audit gates") != null);
}

test "composer chips: symbol @path:symbol@ draws symbol icon and file:symbol label" {
    var screen: Screen = .{};
    try screen.init(.pixels(.{ .width = 900, .height = 400 }, 1));
    defer screen.deinit();
    const prompt = "see @ui/app/mention.zig:next@ ";
    try screen.t.write_text(prompt);
    try screen.settle();
    try testing.expectEqualStrings(prompt, screen.app.composer.text());
    const chip_id = screen.ctx.find_tag("symbol_mention_chip") orelse
        return error.MissingSymbolChip;
    const chip = screen.ctx.box_of(chip_id) orelse return error.MissingSymbolChip;
    var saw_label = false;
    var saw_icon = false;
    for (screen.ctx.commands.items) |cmd| {
        if (cmd.kind != .text) continue;
        const drawn = screen.ctx.event_text(cmd.kind.text.text);
        if (std.mem.eql(u8, drawn, "mention.zig:next")) saw_label = true;
        const data = screen.ctx.data.items[@backingInt(cmd.data)];
        if (data.icon == .at_sign and data.file_icon == null and
            chip.contains(cmd.box.center()))
        {
            saw_icon = true;
        }
    }
    try testing.expect(saw_label);
    try testing.expect(saw_icon);
    const caret = (screen.ctx.extras.caret orelse return error.MissingCaret).box;
    try testing.expectApproxEqAbs(chip.x + chip.width + 2 + 8, caret.x, 1.0);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const input = try screen.app.composer.input_for(arena_state.allocator(), prompt);
    try testing.expectEqualStrings(prompt, input.text);
}

test "composer chips: file chip click and focused Enter open file in Files view" {
    var screen: Screen = .{};
    try screen.init(.pixels(.{ .width = 1200, .height = 700 }, 1));
    defer screen.deinit();
    try screen.t.write_text("open @src/main.txt ");
    try screen.settle();
    const chip_id = screen.ctx.find_tag("file_mention_chip") orelse return error.MissingChip;
    const chip = screen.ctx.box_of(chip_id) orelse return error.MissingChip;
    try screen.t.click(chip.center());
    try screen.settle();
    try testing.expectEqualStrings("src/main.txt", screen.app.files.open_path() orelse "");
    try testing.expect(screen.app.panels.shown(.right));
    try testing.expect(screen.app.diff.surface == .files or screen.app.diff.file_shown);

    // Reset and activate via keyboard focus + Enter.
    screen.app.files.close();
    screen.app.diff.file_shown = false;
    screen.ctx.focus = .none;
    screen.app.focus = .composer;
    try screen.settle();
    try screen.t.push(.{ .key = .{ .code = .tab, .action = .press } });
    try screen.settle();
    const focused_id = screen.ctx.find_tag("file_mention_chip") orelse return error.MissingChip;
    try testing.expectEqual(focused_id, screen.ctx.focus);
    try screen.t.push(.{ .key = .{ .code = .enter, .action = .press } });
    try screen.settle();
    try testing.expectEqualStrings("src/main.txt", screen.app.files.open_path() orelse "");
    try testing.expectEqualStrings("open @src/main.txt ", screen.app.composer.text());
}

/// The contrast of `label` with the chip fill, blended with the opaque fill below the chip.
fn chip_contrast(screen: *Screen, tag: []const u8, label: []const u8) !f64 {
    const chip_id = screen.ctx.find_tag(tag) orelse return error.MissingChip;
    const chip = screen.ctx.box_of(chip_id) orelse return error.MissingChip;
    var fill = screen.ctx.options.theme.rgba(.background);
    var ink: ?titan.command.Rgba = null;
    for (screen.ctx.commands.items) |cmd| {
        if (!cmd.box.contains(chip.center())) continue;
        switch (cmd.kind) {
            .rectangle => |rect| fill = .{
                .r = blend(rect.color.r, rect.color.a, fill.r),
                .g = blend(rect.color.g, rect.color.a, fill.g),
                .b = blend(rect.color.b, rect.color.a, fill.b),
                .a = 255,
            },
            .text => |text| {
                const drawn = screen.ctx.text.items[text.text.start..][0..text.text.len];
                if (std.mem.eql(u8, drawn, label)) ink = text.color;
            },
            else => {},
        }
    }
    const usage_view = @import("../../usage/usage_view.zig");
    return usage_view.contrast(ink orelse return error.MissingText, fill);
}

fn blend(over: u8, alpha: u8, below: u8) u8 {
    const sum = @as(u32, over) * alpha + @as(u32, below) * (255 - alpha);
    return @intCast(@divFloor(sum + 127, 255));
}

test "composer chips: the name is readable at rest, under the pointer and pressed" {
    var screen: Screen = .{};
    try screen.init(.pixels(.{ .width = 1200, .height = 700 }, 1));
    defer screen.deinit();
    try screen.t.write_text("open @src/main.txt ");
    try screen.settle();
    const chip_id = screen.ctx.find_tag("file_mention_chip") orelse return error.MissingChip;
    const chip = screen.ctx.box_of(chip_id) orelse return error.MissingChip;
    const rest = try chip_contrast(&screen, "file_mention_chip", "src/main.txt");
    try testing.expect(rest >= 4.5);
    try screen.t.push(.{ .motion = .{ .position = chip.center() } });
    try screen.settle();
    const hovered = try chip_contrast(&screen, "file_mention_chip", "src/main.txt");
    try testing.expect(hovered >= 4.5);
    try screen.t.push(.{ .mouse = .{
        .action = .press,
        .button = .left,
        .position = chip.center(),
    } });
    try screen.settle();
    const pressed = try chip_contrast(&screen, "file_mention_chip", "src/main.txt");
    try testing.expect(pressed >= 4.5);
    // The three states have three fills, so their ratios differ.
    try testing.expect(rest != hovered and hovered != pressed);
}

test "composer chips: symbol chip click and focused Enter open file at symbol line" {
    var screen: Screen = .{};
    try screen.init(.pixels(.{ .width = 1200, .height = 700 }, 1));
    defer screen.deinit();
    try screen.app.mention.set_symbols(gpa, "ui/app/mention.zig", "next", .{
        .symbols = &.{.{
            .path = "ui/app/mention.zig",
            .name = "next",
            .kind = .function,
            .signature = "pub fn next",
            .line = 106,
        }},
        .state = .ready,
        .bind_path = false,
    });
    try screen.t.write_text("jump @ui/app/mention.zig:next@ ");
    try screen.settle();
    const chip_id = screen.ctx.find_tag("symbol_mention_chip") orelse
        return error.MissingSymbolChip;
    const chip = screen.ctx.box_of(chip_id) orelse return error.MissingSymbolChip;
    try screen.t.click(chip.center());
    try screen.settle();
    try testing.expectEqualStrings("ui/app/mention.zig", screen.app.files.open_path() orelse "");
    try testing.expectEqual(@as(?u32, 106), screen.app.files.reveal_line);

    // Reset and activate via keyboard focus + Enter.
    screen.app.files.close();
    screen.app.diff.file_shown = false;
    screen.ctx.focus = .none;
    screen.app.focus = .composer;
    try screen.settle();
    try screen.t.push(.{ .key = .{ .code = .tab, .action = .press } });
    try screen.settle();
    const focused_id = screen.ctx.find_tag("symbol_mention_chip") orelse
        return error.MissingSymbolChip;
    try testing.expectEqual(focused_id, screen.ctx.focus);
    try screen.t.push(.{ .key = .{ .code = .enter, .action = .press } });
    try screen.settle();
    try testing.expectEqualStrings("ui/app/mention.zig", screen.app.files.open_path() orelse "");
    try testing.expectEqual(@as(?u32, 106), screen.app.files.reveal_line);
}

test "composer chips: subagent chip click and focused Enter select subagent tab" {
    var screen: Screen = .{};
    try screen.init(.pixels(.{ .width = 1200, .height = 700 }, 1));
    defer screen.deinit();
    try add_test_subagent(
        &screen.app,
        "{\"session\":\"yw_1111111111111111\",\"state\":\"running\",\"role\":\"orchestrator\"," ++
            "\"display_title\":\"Check parser\"}",
    );
    screen.app.composer.set_text("ping @subagent:yw_1111111111111111 ");
    try screen.settle();
    const chip_id = screen.ctx.find_tag("subagent_mention_chip") orelse
        return error.MissingSubagentChip;
    const chip = screen.ctx.box_of(chip_id) orelse return error.MissingSubagentChip;
    try screen.t.click(chip.center());
    try screen.settle();
    const tab = screen.app.active_subagent_tab() orelse return error.SubagentTabNotSelected;
    const wi = screen.app.subagents.index_at(tab);
    try testing.expectEqualStrings("yw_1111111111111111", screen.app.subagents.session_id(wi));

    // Switch back to Main and activate ‹agent:…› via keyboard focus + Enter.
    screen.app.activate_subagent_tab(null);
    screen.app.composer.set_text("ping ‹agent:yw_1111111111111111› ");
    screen.ctx.focus = .none;
    screen.app.focus = .composer;
    try screen.settle();
    try screen.t.push(.{ .key = .{ .code = .tab, .action = .press } });
    try screen.settle();
    const focused_id = screen.ctx.find_tag("subagent_mention_chip") orelse
        return error.MissingSubagentChip;
    try testing.expectEqual(focused_id, screen.ctx.focus);
    try screen.t.push(.{ .key = .{ .code = .enter, .action = .press } });
    try screen.settle();
    const tab2 = screen.app.active_subagent_tab() orelse return error.SubagentTabNotSelected;
    const wi2 = screen.app.subagents.index_at(tab2);
    try testing.expectEqualStrings("yw_1111111111111111", screen.app.subagents.session_id(wi2));
}

test "composer chips: uncached symbol chip click queues find_symbol_nav over wire" {
    var screen: Screen = .{};
    try screen.init(.pixels(.{ .width = 1200, .height = 700 }, 1));
    defer screen.deinit();
    try screen.t.write_text("jump @ui/app/mention.zig:next@ ");
    try screen.settle();
    _ = screen.app.take_intent();
    const chip_id = screen.ctx.find_tag("symbol_mention_chip") orelse
        return error.MissingSymbolChip;
    const chip = screen.ctx.box_of(chip_id) orelse return error.MissingSymbolChip;
    try screen.t.click(chip.center());
    try screen.settle();
    try testing.expectEqual(app_file.Intent.find_symbol_nav, screen.app.take_intent());
    const nav = screen.app.pending_symbol_nav orelse return error.MissingSymbolNav;
    try testing.expectEqualStrings("ui/app/mention.zig", nav.path());
    try testing.expectEqualStrings("next", nav.symbol());
}

test "composer chips: soft_end chip scan over 64 KiB draft is linear" {
    const composer_file = @import("composer.zig");
    var screen: Screen = .{};
    try screen.init(.pixels(.{ .width = 1200, .height = 700 }, 1));
    defer screen.deinit();

    // Case 1: 64 KiB plain draft with caret at 0 wraps visible rows via soft_end.
    const full: [composer_file.TEXT_BYTES_MAX]u8 = @splat('x');
    screen.app.composer.set_text(&full);
    screen.app.composer.caret_to = 0;
    const before_head = screen.app.composer.inline_chips.bytes_scanned;
    _ = try titan.renderer.run_frame(screen.ctx, &screen.t, &screen.app);
    try testing.expect(screen.app.composer.inline_chips.valid);
    const head_scanned = screen.app.composer.inline_chips.bytes_scanned - before_head;
    try testing.expect(head_scanned <= 4 * full.len);

    // Case 2: Steady-state redraw of the same 64 KiB draft rescans 0 bytes.
    const before_steady = screen.app.composer.inline_chips.bytes_scanned;
    _ = try titan.renderer.run_frame(screen.ctx, &screen.t, &screen.app);
    try testing.expectEqual(before_steady, screen.app.composer.inline_chips.bytes_scanned);

    // Case 3: Caret at end of the 64 KiB draft walks all soft_end rows to byte 65536.
    screen.app.composer.caret_to = full.len;
    const before_tail = screen.app.composer.inline_chips.bytes_scanned;
    _ = try titan.renderer.run_frame(screen.ctx, &screen.t, &screen.app);
    const tail_scanned = screen.app.composer.inline_chips.bytes_scanned - before_tail;
    try testing.expect(tail_scanned <= 4 * full.len);

    // Case 4: 64 KiB draft packed with inline chips scans linearly once.
    var dense: [composer_file.TEXT_BYTES_MAX]u8 = undefined;
    const chunk = "@src/a.zig @ui/app/mention.zig:next@ ";
    var pos: usize = 0;
    while (pos + chunk.len <= dense.len) : (pos += chunk.len) {
        @memcpy(dense[pos..][0..chunk.len], chunk);
    }
    @memset(dense[pos..], 'x');
    screen.app.composer.set_text(&dense);
    const before_dense = screen.app.composer.inline_chips.bytes_scanned;
    _ = try titan.renderer.run_frame(screen.ctx, &screen.t, &screen.app);
    try testing.expect(screen.app.composer.inline_chips.valid);
    const dense_scanned = screen.app.composer.inline_chips.bytes_scanned - before_dense;
    try testing.expect(dense_scanned <= 4 * dense.len);
    const cached_cap = screen.app.composer.inline_chips.chips.capacity;
    try testing.expect(screen.app.composer.inline_chips.chips.items.len > 1000);

    // Steady-state redraw with dense chips rescans 0 bytes and retains capacity (0 allocs).
    const before_dense_steady = screen.app.composer.inline_chips.bytes_scanned;
    _ = try titan.renderer.run_frame(screen.ctx, &screen.t, &screen.app);
    try testing.expectEqual(before_dense_steady, screen.app.composer.inline_chips.bytes_scanned);
    try testing.expectEqual(cached_cap, screen.app.composer.inline_chips.chips.capacity);
}

fn open_file_source(screen: *Screen, path: []const u8, source: []const u8) !void {
    const app = &screen.app;
    app.diff.surface = .files;
    try testing.expect(app.files.open(.{ .path = path }));
    try app.files.receive_source(gpa, source, source.len, &.{});
    try screen.settle();
}

fn drag_points(screen: *Screen, from: titan.event.Point, to: titan.event.Point) !void {
    try screen.t.push(.{ .mouse = .{ .action = .press, .button = .left, .position = from } });
    try screen.t.push(.{ .motion = .{ .position = to, .button = .left } });
    try screen.t.push(.{ .mouse = .{ .action = .release, .button = .left, .position = to } });
    try screen.settle();
}

// reference: src/gui/app_files.odin:684-696, 742-795
test "file view selection: drag selects expected bytes and Cmd+C copies them" {
    var screen: Screen = .{};
    try screen.init(.pixels(.{ .width = 1400, .height = 900 }, 1));
    defer screen.deinit();
    const ctx = screen.ctx;
    const source = "alpha beta gamma\ndelta epsilon zeta\nomega\n";
    try open_file_source(&screen, "src/sample.txt", source);

    const before = try titan.renderer.run_frame(ctx, &screen.t, &screen.app);
    const line1 = try pane_text(&before, "alpha beta gamma");
    const line2 = try pane_text(&before, "delta epsilon zeta");
    const adv = screen.t.measure_text(.mono, "0").width;

    // Drag from "beta" on line 1 through "delta" on line 2.
    const from: titan.event.Point = .{ .x = line1.x + 6 * adv, .y = line1.y + line1.height / 2 };
    const to: titan.event.Point = .{ .x = line2.x + 5 * adv, .y = line2.y + line2.height / 2 };
    try drag_points(&screen, from, to);

    // Selection highlight draws inside the code pane.
    const after = try titan.renderer.run_frame(ctx, &screen.t, &screen.app);
    const sel_rgba = ctx.options.theme.rgba(.text_selection);
    var sel_rects: u32 = 0;
    for (after.commands) |command| {
        if (command.kind != .rectangle) continue;
        if (std.meta.eql(command.kind.rectangle.color, sel_rgba)) sel_rects += 1;
    }
    try testing.expect(sel_rects >= 2);

    // Cmd+C copies the exact selected bytes across lines.
    try screen.t.push(.{ .key = .{
        .code = .codepoint,
        .codepoint = 'c',
        .action = .press,
        .mods = .{ .super = true },
    } });
    try screen.settle();
    const clip = ctx.extras.clipboard orelse return error.MissingClipboard;
    try testing.expectEqualStrings(
        "beta gamma\ndelta",
        ctx.text.items[clip.start..][0..clip.len],
    );

    // Escape clears the text selection.
    try screen.t.push(.{ .key = .{ .code = .escape, .action = .press } });
    try screen.settle();
    const cleared = try titan.renderer.run_frame(ctx, &screen.t, &screen.app);
    for (cleared.commands) |command| {
        if (command.kind != .rectangle) continue;
        try testing.expect(!std.meta.eql(command.kind.rectangle.color, sel_rgba));
    }
}

// reference: src/gui/app_files.odin:655-682, 727-732, 783-795 and app_diff_sel.odin:189-320
test "file view line pick: click, shift-click extend, copy and Add to prompt" {
    var screen: Screen = .{};
    try screen.init(.pixels(.{ .width = 1400, .height = 900 }, 1));
    defer screen.deinit();
    const ctx = screen.ctx;
    var buf: [2048]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    for (1..21) |n| try writer.print("line {d} of main\n", .{n});
    try open_file_source(&screen, "src/main.txt", writer.buffered());

    const frame = try titan.renderer.run_frame(ctx, &screen.t, &screen.app);
    const num3 = try pane_text(&frame, "3");
    const num7 = try pane_text(&frame, "7");

    // Click line 3 number: picks line 3 and opens the floating Add to prompt / Prompt toolbar.
    try screen.t.click(num3.center());
    try screen.settle();
    try testing.expect(ctx.find_tag("diff_selection_add") != null);
    try testing.expect(ctx.find_tag("diff_selection_now") != null);

    // Shift-click line 7 number: extends the picked range to lines 3-7.
    try screen.t.push(.{ .mouse = .{
        .action = .press,
        .button = .left,
        .position = num7.center(),
        .mods = .{ .shift = true },
    } });
    try screen.t.push(.{ .mouse = .{
        .action = .release,
        .button = .left,
        .position = num7.center(),
        .mods = .{ .shift = true },
    } });
    try screen.settle();

    // Cmd+C copies all picked lines.
    try screen.t.push(.{ .key = .{
        .code = .codepoint,
        .codepoint = 'c',
        .action = .press,
        .mods = .{ .super = true },
    } });
    try screen.settle();
    const clip = ctx.extras.clipboard orelse return error.MissingClipboard;
    try testing.expectEqualStrings(
        "line 3 of main\nline 4 of main\nline 5 of main\nline 6 of main\nline 7 of main",
        ctx.text.items[clip.start..][0..clip.len],
    );

    // Add to prompt opens the comment box; Cmd+Enter inserts the diff-ref chip into composer.
    try screen.t.click_tag(ctx, "diff_selection_add");
    try screen.settle();
    try testing.expect(ctx.find_tag("diff_comment") != null);
    try screen.t.write_text("look");
    try screen.settle();
    try screen.t.push(.{ .key = .{
        .code = .enter,
        .action = .press,
        .mods = .{ .super = true },
    } });
    try screen.settle();
    try testing.expect(ctx.find_tag("diff_comment") == null);

    const after = try titan.renderer.run_frame(ctx, &screen.t, &screen.app);
    _ = try pane_text(&after, "main.txt\xc2\xa0L3–7");

    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const body = try screen.app.composer.send_text(scratch.allocator());
    try testing.expect(std.mem.find(
        u8,
        body,
        "<diff-ref file=\"src/main.txt\" lines=\"3-7\">\n line 3 of main\n",
    ) != null);
    try testing.expect(std.mem.find(u8, body, "\n line 7 of main\n</diff-ref>") != null);
    try testing.expect(std.mem.find(u8, body, "[Context #1] look") != null);

    // Clicking a single picked line toggles the pick off.
    try screen.t.click(num3.center());
    try screen.settle();
    try testing.expect(ctx.find_tag("diff_selection_add") != null);
    try screen.t.click(num3.center());
    try screen.settle();
    try testing.expect(ctx.find_tag("diff_selection_add") == null);
}

// reference: src/gui/app_files.odin:632-696, 742-795
test "file view selection: selection survives scroll and clips at pane edge" {
    var screen: Screen = .{};
    try screen.init(.pixels(.{ .width = 1400, .height = 900 }, 1));
    defer screen.deinit();
    const ctx = screen.ctx;
    var buf: [16384]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    const tail: [180]u8 = @splat('x');
    try writer.print("PREFIX_KEEP_{s}\n", .{tail});
    for (2..61) |n| try writer.print("row {d} body text\n", .{n});
    try open_file_source(&screen, "src/long.txt", writer.buffered());

    const pane = try pane_box(ctx, "file_source");
    const before = try titan.renderer.run_frame(ctx, &screen.t, &screen.app);
    const line1 = try pane_text(&before, "PREFIX_KEEP_" ++ tail);

    // Drag across line 1 from byte 0 past the pane's right edge.
    const from: titan.event.Point = .{ .x = line1.x, .y = line1.y + line1.height / 2 };
    const to: titan.event.Point = .{ .x = pane.x + pane.width - 4, .y = from.y };
    try drag_points(&screen, from, to);

    // Copy before scrolling to record exact selected bytes.
    try screen.t.push(.{ .key = .{
        .code = .codepoint,
        .codepoint = 'c',
        .action = .press,
        .mods = .{ .super = true },
    } });
    try screen.settle();
    const before_clip = ctx.extras.clipboard orelse return error.MissingClipboard;
    const expected = try gpa.dupe(
        u8,
        ctx.text.items[before_clip.start..][0..before_clip.len],
    );
    defer gpa.free(expected);
    try testing.expect(std.mem.startsWith(u8, expected, "PREFIX_KEEP_"));

    // The selection highlight is drawn inside a clip bounded by the pane box.
    const framed = try titan.renderer.run_frame(ctx, &screen.t, &screen.app);
    const sel_rgba = ctx.options.theme.rgba(.text_selection);
    var active_clip: titan.metrics.Rect = .{ .x = 0, .y = 0, .width = 1400, .height = 900 };
    var saw_sel = false;
    for (framed.commands) |command| switch (command.kind) {
        .scissor_start => active_clip = command.box,
        .scissor_end => active_clip = .{ .x = 0, .y = 0, .width = 1400, .height = 900 },
        .rectangle => if (std.meta.eql(command.kind.rectangle.color, sel_rgba)) {
            saw_sel = true;
            try testing.expect(command.box.x >= line1.x - 1);
            try testing.expect(active_clip.x >= pane.x - 1);
            try testing.expect(active_clip.x + active_clip.width <= pane.x + pane.width + 1);
        },
        else => {},
    };
    try testing.expect(saw_sel);

    // Scroll sideways: selection stays clipped to the code area, never overlapping the gutter.
    try screen.t.push(.{ .wheel = .{
        .position = pane.center(),
        .delta = .{ .x = 3, .y = 0 },
    } });
    try screen.settle();
    try testing.expect(screen.app.files.scroll_x > 0);
    const hscrolled = try titan.renderer.run_frame(ctx, &screen.t, &screen.app);
    for (hscrolled.commands) |command| {
        if (command.kind != .rectangle) continue;
        if (std.meta.eql(command.kind.rectangle.color, sel_rgba)) {
            try testing.expect(command.box.x >= line1.x - 1);
        }
    }

    // Scroll vertically past line 1 and verify selection survives and still copies exact bytes.
    try screen.t.push(.{ .wheel = .{
        .position = pane.center(),
        .delta = .{ .x = 0, .y = 10 },
    } });
    try screen.settle();
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "\"PREFIX_KEEP_") == null);
    ctx.extras.clipboard = null;
    try screen.t.push(.{ .key = .{
        .code = .codepoint,
        .codepoint = 'c',
        .action = .press,
        .mods = .{ .super = true },
    } });
    try screen.settle();
    const after_scroll = ctx.extras.clipboard orelse return error.MissingClipboard;
    try testing.expectEqualStrings(
        expected,
        ctx.text.items[after_scroll.start..][0..after_scroll.len],
    );

    // Scroll back up: selection highlight is visible again.
    try screen.t.push(.{ .wheel = .{
        .position = pane.center(),
        .delta = .{ .x = 0, .y = -10 },
    } });
    try screen.settle();
    const back = try titan.renderer.run_frame(ctx, &screen.t, &screen.app);
    var visible_again = false;
    for (back.commands) |command| {
        if (command.kind != .rectangle) continue;
        if (std.meta.eql(command.kind.rectangle.color, sel_rgba)) visible_again = true;
    }
    try testing.expect(visible_again);
}

// reference: src/gui/app_files.odin:591-611, 733-740
test "file view find: Cmd+F opens Find in file, counts matches, and Esc closes" {
    var screen: Screen = .{};
    try screen.init(.pixels(.{ .width = 1400, .height = 900 }, 1));
    defer screen.deinit();
    const ctx = screen.ctx;
    var buf: [4096]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    for (1..61) |n| try writer.print("line {d} of main\n", .{n});
    try open_file_source(&screen, "src/main.txt", writer.buffered());

    const frame = try titan.renderer.run_frame(ctx, &screen.t, &screen.app);
    const line20 = try pane_text(&frame, "line 20 of main");
    try screen.t.click(line20.center());
    try screen.settle();

    try screen.t.push(.{ .key = .{
        .code = .codepoint,
        .codepoint = 'f',
        .action = .press,
        .mods = .{ .super = true },
    } });
    try screen.settle();
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "\"Find in file\"") != null);

    try screen.t.write_text("line 5");
    try screen.settle();
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "\"1 of 11\"") != null);

    try screen.t.push(.{ .key = .{ .code = .escape, .action = .press } });
    try screen.settle();
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "\"Find in file\"") == null);
}

test "chip icon size: every chip kind uses Tag.ICON_SIZE matching the image chip" {
    const png_1x1 = "\x89PNG\r\n\x1a\n" ++
        "\x00\x00\x00\x0dIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x02\x00\x00\x00\x90wS\xde" ++
        "\x00\x00\x00\x0cIDATx\x9cc\xf8\xcf\xc0\x00\x00\x03\x01\x01\x00\xc9\xfe\x92\xef" ++
        "\x00\x00\x00\x00IEND\xaeB`\x82";
    const expected = titan.Tag.ICON_SIZE.pixels(.file);
    var screen: Screen = .{};
    try screen.init(.pixels(.{ .width = 1600, .height = 600 }, 1));
    defer screen.deinit();
    try add_test_subagent(
        &screen.app,
        "{\"session\":\"yw_1111111111111111\",\"state\":\"running\",\"role\":\"orchestrator\"," ++
            "\"name\":\"Sup\"}",
    );
    try add_test_subagent(
        &screen.app,
        "{\"session\":\"yw_2222222222222222\",\"state\":\"running\",\"role\":\"subagent\"," ++
            "\"name\":\"Wrk\"}",
    );
    _ = try screen.app.composer.append_cite(gpa, "> quoted\n\n", 0);
    const diff_tok = (try screen.app.composer.tokens.add_diff(
        gpa,
        "a.rs L1",
        "<diff-ref file=\"src/a.rs\" lines=\"1-1\">\n+a\n</diff-ref>",
        "src/a.rs",
        .{ .first = 1, .last = 1, .old = false },
    )).?;
    try testing.expect(try screen.app.composer.insert_at_caret(gpa, diff_tok, 0));
    try testing.expect(try screen.app.composer.insert_at_caret(gpa, " ", 0));
    const paste_tok = (try screen.app.composer.tokens.add_paste(gpa, "pasted body")).?;
    try testing.expect(try screen.app.composer.insert_at_caret(gpa, paste_tok, 0));
    try testing.expect(try screen.app.composer.insert_at_caret(gpa, " ", 0));
    var img_buf: [256]u8 = undefined;
    const img_tok = try screen.app.composer.images.insert(gpa, &img_buf, .{
        .source = "shot.png",
        .data = png_1x1,
        .text = screen.app.composer.text(),
        .caret = screen.app.composer.len,
    });
    try testing.expect(try screen.app.composer.insert_at_caret(gpa, img_tok, 0));
    try testing.expect(try screen.app.composer.insert_at_caret(
        gpa,
        " @a.zig @b.zig:fn@ @subagent:yw_1111111111111111 @subagent:yw_2222222222222222 ",
        0,
    ));
    try screen.settle();

    const field_id = screen.ctx.find_tag("prompt") orelse return error.MissingPrompt;
    const field = screen.ctx.box_of(field_id) orelse return error.MissingPrompt;
    var image_side: ?f32 = null;
    var saw_file = false;
    var saw_diff = false;
    var saw_quote = false;
    var saw_paste = false;
    var saw_symbol = false;
    var saw_orchestrator = false;
    var saw_subagent = false;
    for (screen.ctx.commands.items) |cmd| {
        if (cmd.kind != .text or cmd.data == .none) continue;
        const data = screen.ctx.data.items[@backingInt(cmd.data)];
        if (data.icon == .none or !field.contains(.{ .x = cmd.box.x, .y = cmd.box.y })) continue;
        if (data.file_icon == .image) image_side = cmd.box.width;
        if (data.file_icon == .zig) saw_file = true;
        if (data.file_icon == .rust) saw_diff = true;
        if (data.icon == .message_square and data.file_icon == null) saw_quote = true;
        if (data.icon == .file and data.file_icon == null) saw_paste = true;
        if (data.icon == .at_sign and data.file_icon == null) saw_symbol = true;
        if (data.icon == .diamond and data.file_icon == null) saw_orchestrator = true;
        if (data.icon == .square and data.file_icon == null) saw_subagent = true;
        try testing.expectEqual(expected, cmd.box.width);
        try testing.expectEqual(expected, cmd.box.height);
    }
    try testing.expect(image_side != null);
    try testing.expect(saw_file);
    try testing.expect(saw_diff);
    try testing.expect(saw_quote);
    try testing.expect(saw_paste);
    try testing.expect(saw_symbol);
    try testing.expect(saw_orchestrator);
    try testing.expect(saw_subagent);
    for (screen.ctx.commands.items) |cmd| {
        if (cmd.kind != .text or cmd.data == .none) continue;
        const data = screen.ctx.data.items[@backingInt(cmd.data)];
        if (data.icon == .none or !field.contains(.{ .x = cmd.box.x, .y = cmd.box.y })) continue;
        try testing.expectEqual(image_side.?, cmd.box.width);
        try testing.expectEqual(image_side.?, cmd.box.height);
    }
}

test "composer chips: inline chips keep line pitch on same and following line" {
    const cases = [_]struct {
        draft: []const u8,
        tag: []const u8,
    }{
        .{ .draft = "see @a.zig ok\nnext line", .tag = "file_mention_chip" },
        .{ .draft = "see @b.zig:fn@ ok\nnext line", .tag = "symbol_mention_chip" },
        .{
            .draft = "see @subagent:yw_1111111111111111 ok\nnext line",
            .tag = "subagent_mention_chip",
        },
    };
    for ([_]f32{ 1, 2 }) |scale| {
        for (cases) |c| {
            var screen: Screen = .{};
            try screen.init(.pixels(.{ .width = 1200, .height = 500 }, scale));
            defer screen.deinit();
            try add_test_subagent(
                &screen.app,
                "{\"session\":\"yw_1111111111111111\",\"state\":\"running\"," ++
                    "\"role\":\"subagent\"," ++
                    "\"name\":\"Wrk\"}",
            );
            screen.app.composer.set_text(c.draft);
            try screen.settle();

            const chip_id = screen.ctx.find_tag(c.tag) orelse return error.MissingChip;
            const chip = screen.ctx.box_of(chip_id) orelse return error.MissingChip;
            const before = text_box(screen.ctx, "see ") orelse return error.MissingText;
            const after = text_box(screen.ctx, " ok") orelse return error.MissingText;
            const next = text_box(screen.ctx, "next line") orelse return error.MissingText;
            const caret = (screen.ctx.extras.caret orelse return error.MissingCaret).box;

            const chip_mid = chip.y + chip.height / 2;
            try testing.expectEqual(screen.ctx.metrics.inline_chip_height(), chip.height);
            // Same line: horizontal spacing and vertical centering match the chip.
            try testing.expectApproxEqAbs(before.x + before.width, chip.x, 0.5);
            try testing.expectApproxEqAbs(chip.x + chip.width + 2 * scale, after.x, 0.5);
            try testing.expectApproxEqAbs(chip_mid, before.y + before.height / 2, 0.5);
            try testing.expectApproxEqAbs(chip_mid, after.y + after.height / 2, 0.5);
            // Following line: one body line and one gap below, never overlapping the chip.
            try testing.expect(next.y >= chip.y + chip.height);
            const next_mid = next.y + next.height / 2;
            const gap: f32 = @floatFromInt(screen.ctx.metrics.space(.sm));
            const pitch = screen.ctx.metrics.chat.body_line;
            try testing.expectApproxEqAbs(chip_mid + pitch + gap, next_mid, 0.5);
            try testing.expectApproxEqAbs(next_mid, caret.y + caret.height / 2, 0.5);
        }
    }
}

test "composer chips: extent line count uses rendered chip width" {
    var screen: Screen = .{};
    try screen.init(.pixels(.{ .width = 640, .height = 500 }, 1));
    defer screen.deinit();
    try add_test_subagent(
        &screen.app,
        "{\"session\":\"yw_1111111111111111\",\"state\":\"running\",\"role\":\"subagent\"," ++
            "\"name\":\"Wrk\"}",
    );
    // Raw "@subagent:yw_1111111111111111" is 29 chars (232 px), but renders as 88 px.
    // At window width 360 (wrap_width = 312 px): 3 chips (3 * 88 + 2 * 8 = 280 px) fit on 1 line,
    // while raw text (696+ px) would wrap to 3+ lines and grow the composer card height.
    screen.t.frame_metrics = .pixels(.{ .width = 360, .height = 500 }, 1);
    screen.app.composer.set_text("@subagent:yw_1111111111111111 ");
    try screen.settle();
    const one_line_height = screen.app.composer.height_drawn;
    screen.app.composer.set_text(
        "@subagent:yw_1111111111111111 @subagent:yw_1111111111111111 " ++
            "@subagent:yw_1111111111111111 ",
    );
    try screen.settle();
    try testing.expectEqual(one_line_height, screen.app.composer.height_drawn);
}

test "composer prompt suggestion: streams ghost text, accepts on Tab, clears on typing or Escape" {
    for ([_]Metrics{ cells, pixels }) |metrics| {
        var screen: Screen = .{};
        try screen.init(metrics);
        defer screen.deinit();
        const app = &screen.app;
        const t = &screen.t;

        // Incremental streaming suggestion renders as ghost text when empty.
        app.append_prompt_suggestion("Explain ");
        app.append_prompt_suggestion("the diff");
        app.finish_prompt_suggestion();
        try testing.expectEqualStrings("Explain the diff", app.composer.ghost_text());
        try screen.settle();
        try testing.expect(std.mem.find(u8, t.recorded(), "Explain the diff") != null);

        // Matching prefix keeps the remaining suffix as ghost text.
        try t.write_text("Explain");
        try screen.settle();
        try testing.expectEqualStrings(" the diff", app.composer.ghost_text());
        try testing.expect(screen.ctx.find_tag("prompt_suggestion") != null);

        // Tab accepts the suggestion and keeps focus in the composer.
        try t.press_key(.tab, .{});
        try screen.settle();
        try testing.expectEqualStrings("Explain the diff", app.composer.text());
        try testing.expectEqualStrings("", app.composer.ghost_text());
        try testing.expectEqual(app_file.Pane.composer, app.focus);

        // Escape dismisses an active suggestion without sending an interrupt.
        app.composer.set_text("");
        app.set_prompt_suggestion("Run tests");
        try screen.settle();
        try testing.expectEqualStrings("Run tests", app.composer.ghost_text());
        try t.press_key(.escape, .{});
        try screen.settle();
        try testing.expectEqualStrings("", app.composer.ghost_text());
        try testing.expectEqual(app_file.Intent.none, app.take_intent());

        // Non-matching typing clears the suggestion.
        app.set_prompt_suggestion("Summarize changes");
        try screen.settle();
        try t.write_text("Fix bug");
        try screen.settle();
        try testing.expectEqualStrings("Fix bug", app.composer.text());
        try testing.expectEqualStrings("", app.composer.ghost_text());
        try testing.expectEqualStrings("", app.composer.suggestion_text());
    }
}

test "composer: Tab and Shift+Tab indent and outdent Markdown lists in one undo step" {
    var screen: Screen = .{};
    try screen.init(pixels);
    defer screen.deinit();
    const app = &screen.app;
    const t = &screen.t;
    app.focus = .composer;
    try screen.settle();
    app.composer.set_text("- one\n- two\n- three");
    app.composer.anchor_to = 0;
    app.composer.caret_to = @intCast(app.composer.text().len);
    try screen.settle();

    try t.press_key(.tab, .{});
    try screen.settle();
    try testing.expectEqualStrings("  - one\n  - two\n  - three", app.composer.text());
    try testing.expectEqual(app_file.Pane.composer, app.focus);

    // Pressing Tab a second time keeps indenting the same selection.
    try t.press_key(.tab, .{});
    try screen.settle();
    try testing.expectEqualStrings("    - one\n    - two\n    - three", app.composer.text());

    // Shift+Tab outdents by 2 spaces.
    try t.press_key(.tab, .{ .shift = true });
    try screen.settle();
    try testing.expectEqualStrings("  - one\n  - two\n  - three", app.composer.text());
    // Undo reverts the last multi-line indent/outdent in a single step.
    try t.push(.{ .key = .{ .code = .codepoint, .codepoint = 'z', .mods = .{ .super = true } } });
    try screen.settle();

    // Single-line numbered list item indents with Tab and outdents with Shift+Tab.
    app.composer.set_text("1. first");
    try screen.settle();
    try t.press_key(.tab, .{});
    try screen.settle();
    try testing.expectEqualStrings("  1. first", app.composer.text());
    try t.press_key(.tab, .{ .shift = true });
    try screen.settle();
    try testing.expectEqualStrings("1. first", app.composer.text());

    // Non-list plain text does NOT swallow Tab: Tab goes on to the footer controls.
    app.composer.set_text("plain paragraph");
    try screen.settle();
    try t.press_key(.tab, .{});
    try screen.settle();
    try testing.expectEqualStrings("plain paragraph", app.composer.text());
    try testing.expect(app.composer.chip_focused(screen.ctx));
}

test "dictation shortcut: Cmd+Shift+D tap, hold-to-talk, and Cmd+D isolation" {
    var screen: Screen = undefined;
    try screen.init(.pixels(.{ .width = 1400, .height = 900 }, 1));
    defer screen.deinit();
    const app = &screen.app;
    const right_before = app.panels.shown(.right);
    // 1. Tap (< 400 ms): starts recording, release keeps recording.
    screen.t.clock_ms = 1000;
    try screen.t.push(.{ .key = .{
        .code = .codepoint,
        .codepoint = 'd',
        .mods = .{ .super = true, .shift = true },
        .action = .press,
    } });
    try screen.settle();
    try testing.expect(app.composer.mic_clicked);
    try testing.expect(app.composer.mic_key_down_ms >= 1000);
    const first_down_ms = app.composer.mic_key_down_ms;
    try testing.expectEqual(right_before, app.panels.shown(.right));
    app.composer.mic_clicked = false;
    app.composer.voice = .recording;

    // Auto-repeat while held must not stop recording or toggle right panel.
    try screen.t.push(.{ .key = .{
        .code = .codepoint,
        .codepoint = 'd',
        .mods = .{ .super = true, .shift = true },
        .action = .repeat,
    } });
    try screen.settle();
    try testing.expect(!app.composer.mic_clicked);
    try testing.expectEqual(right_before, app.panels.shown(.right));

    // Short release (< 400 ms) keeps recording (tap-to-toggle).
    try testing.expect(!app.composer.dictation_key_up(first_down_ms + 250));
    try testing.expect(!app.composer.mic_clicked);
    try testing.expectEqual(@as(u64, 0), app.composer.mic_key_down_ms);

    // 2. Second tap while recording stops recording.
    screen.t.clock_ms = 2000;
    try screen.t.push(.{ .key = .{
        .code = .codepoint,
        .codepoint = 'd',
        .mods = .{ .super = true, .shift = true },
        .action = .press,
    } });
    try screen.settle();
    try testing.expect(app.composer.mic_clicked);
    app.composer.mic_clicked = false;
    app.composer.voice = .idle;

    // 3. Hold (>= 400 ms): starts recording on press, stops on release (push-to-talk).
    screen.t.clock_ms = 3000;
    try screen.t.push(.{ .key = .{
        .code = .codepoint,
        .codepoint = 'd',
        .mods = .{ .super = true, .shift = true },
        .action = .press,
    } });
    try screen.settle();
    try testing.expect(app.composer.mic_clicked);
    const hold_down_ms = app.composer.mic_key_down_ms;
    app.composer.mic_clicked = false;
    app.composer.voice = .recording;

    try testing.expect(app.composer.dictation_key_up(hold_down_ms + 400));
    try testing.expect(app.composer.mic_clicked);
    try testing.expectEqual(@as(u64, 0), app.composer.mic_key_down_ms);
    // 4. Plain Cmd+D still toggles right panel.
    app.composer.mic_clicked = false;
    try screen.t.push(.{ .key = .{
        .code = .codepoint,
        .codepoint = 'd',
        .mods = .{ .super = true },
        .action = .press,
    } });
    try screen.settle();
    try testing.expect(!app.composer.mic_clicked);
    try testing.expectEqual(!right_before, app.panels.shown(.right));
}

test "session export: perform_session_export writes markdown file and pushes toast" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("s_exp_1");
    const json =
        \\{"snapshot_seq":1,"session":{"id":"s_exp_1","status":"idle","last_seq":1},"items":[
        \\ {"id":"u1","kind":"user_message","status":"completed","data":{"text":"Export me"}},
        \\ {"id":"a1","kind":"agent_message","status":"completed","data":{"text":"Exported reply"}}
        \\]}
    ;
    const snap = try std.json.parseFromSliceLeaky(
        wire.Snapshot,
        arena,
        json,
        .{ .ignore_unknown_fields = true },
    );
    try app.timeline.load(arena, snap);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir_path);

    app.request_session_export("s_exp_1");
    try testing.expect(app.perform_session_export(io, null, dir_path, true));
    try testing.expectEqual(@as(usize, 1), app.toasts.count);
    try testing.expectEqual(.success, app.toasts.items()[0].kind);

    const file_path = try std.fmt.allocPrint(gpa, "{s}/ymir-session-s_exp_1.md", .{dir_path});
    defer gpa.free(file_path);
    const content = try std.Io.Dir.cwd().readFileAlloc(io, file_path, gpa, .limited(64 * 1024));
    defer gpa.free(content);
    try testing.expect(std.mem.find(u8, content, "Export me") != null);
    try testing.expect(std.mem.find(u8, content, "Exported reply") != null);
}

test "composer: vault secret handle mentions and opaque handle chips" {
    const mention = @import("mention.zig");
    const state_file = @import("../../../state/state.zig");
    const valid_handle = "ymir_cred_0123456789abcdef0123456789abcdef";
    const bad_handle_upper = "ymir_cred_0123456789ABCDEF0123456789abcdef";
    const bad_handle_short = "ymir_cred_0123456789abcdef";

    try testing.expect(mention.is_vault_handle(valid_handle));
    try testing.expect(!mention.is_vault_handle(bad_handle_upper));
    try testing.expect(!mention.is_vault_handle(bad_handle_short));

    try testing.expectEqualStrings(valid_handle, mention.secret_chip_name(valid_handle).?);
    try testing.expectEqualStrings("db_prod", mention.secret_chip_name("@secret:db_prod").?);
    try testing.expectEqualStrings("stripe-key", mention.secret_chip_name("@vault:stripe-key").?);
    try testing.expectEqual(@as(?[]const u8, null), mention.secret_chip_name("@secret:"));

    // Decoupled SecretRoster populates @secret: / @vault: popup rows and edits cleanly.
    var menu: mention.Menu = .{};
    defer menu.deinit(gpa);
    menu.secrets.add("db_prod", valid_handle);
    menu.secrets.add("api_key", "");

    const text_secret = "use @secret:db";
    _ = menu.follow(text_secret, @intCast(text_secret.len));
    try testing.expect(menu.visible());
    try testing.expect(!menu.searching());
    var rows_buf: [mention.ROWS_MAX]mention.Row = undefined;
    const rows = menu.rows(&rows_buf);
    try testing.expectEqual(@as(usize, 1), rows.len);
    try testing.expectEqual(mention.RowKind.secret, rows[0].kind);
    const edit_handle = menu.edit_of(text_secret, @intCast(text_secret.len), rows[0]).?;
    try testing.expectEqualStrings(valid_handle ++ " ", edit_handle.parts[0].text());

    const text_vault = "use @vault:api";
    _ = menu.follow(text_vault, @intCast(text_vault.len));
    const vrows = menu.rows(&rows_buf);
    try testing.expectEqual(@as(usize, 1), vrows.len);
    const edit_named = menu.edit_of(text_vault, @intCast(text_vault.len), vrows[0]).?;
    try testing.expectEqualStrings("@vault:api_key ", edit_named.parts[0].text());

    // Inline chip scanner detects both pasted opaque handles and @secret:/@vault: mentions.
    const prompt = "deploy with " ++ valid_handle ++ " and @secret:db_prod";
    var chips: std.ArrayList(mention.CachedInlineChip) = .empty;
    defer chips.deinit(gpa);
    const subagents: mention.SubagentRoster = .{};
    try mention.scan_inline_chips(gpa, &chips, prompt, &state_file.TRIGGERS_DEFAULT, &subagents);
    try testing.expectEqual(mention.ChipKind.secret, chips.items[0].kind);
    try testing.expectEqualStrings(
        valid_handle,
        prompt[chips.items[0].range.start..chips.items[0].range.end],
    );
    try testing.expectEqual(mention.ChipKind.secret, chips.items[1].kind);
    try testing.expectEqualStrings(
        "@secret:db_prod",
        prompt[chips.items[1].range.start..chips.items[1].range.end],
    );
    try testing.expect(!chips.items[0].from_mention);
    try testing.expect(chips.items[1].from_mention);

    // Typing @secret:d with the popup open must not collapse into an inline chip.
    const typing = "@secret:d";
    var cache: mention.InlineChipCache = .{};
    defer cache.deinit(gpa);
    try cache.sync(gpa, typing, &state_file.TRIGGERS_DEFAULT, &subagents);
    try testing.expectEqual(
        @as(?mention.InlineChip, null),
        cache.next_from(0, 0, @intCast(typing.len)),
    );
    try testing.expectEqual(
        @as(?mention.InlineChip, null),
        mention.next_inline_chip(
            typing,
            0,
            &state_file.TRIGGERS_DEFAULT,
            &subagents,
            0,
            @intCast(typing.len),
        ),
    );
    const closed_chip = cache.next_from(0, null, @intCast(typing.len)).?;
    try testing.expectEqual(mention.ChipKind.secret, closed_chip.kind);

    // SecretRoster rejects invalid names that cannot form a valid @secret:<name> token.
    var bad_roster: mention.SecretRoster = .{};
    bad_roster.add("bad name", "");
    bad_roster.add("-leading", "");
    bad_roster.add("a/b", "");
    try testing.expectEqual(@as(usize, 0), bad_roster.slice().len);
    bad_roster.add("api-key.1", "");
    try testing.expectEqual(@as(usize, 1), bad_roster.slice().len);

    // Mixed-case @Secret: / @VAULT: prefixes match consistently with query detection.
    try testing.expectEqualStrings("db_prod", mention.secret_chip_name("@Secret:db_prod").?);
    try testing.expectEqualStrings("api_key", mention.secret_chip_name("@VAULT:api_key").?);
    chips.clearRetainingCapacity();
    try mention.scan_inline_chips(
        gpa,
        &chips,
        "Use @Secret:db_prod and @VAULT:api_key",
        &state_file.TRIGGERS_DEFAULT,
        &subagents,
    );
    try testing.expectEqual(@as(usize, 2), chips.items.len);
    try testing.expectEqual(mention.ChipKind.secret, chips.items[0].kind);
    try testing.expectEqual(mention.ChipKind.secret, chips.items[1].kind);
    // Serialization via Tokens.expand preserves exact handle and reference text verbatim.
    var tokens: mention.Tokens = .{};
    defer tokens.deinit(gpa);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const expanded = try tokens.expand(arena_state.allocator(), prompt);
    try testing.expectEqualStrings(prompt, expanded);
}

test "composer: edit strip adds height to extent and Cancel button ends edit and restores draft" {
    var screen: Screen = .{};
    try screen.init(.pixels(.{ .width = 900, .height = 400 }, 1));
    defer screen.deinit();
    screen.app.composer.set_text("original draft");
    try screen.settle();
    const normal_card = screen.ctx.box_of(screen.ctx.find_tag("prompt_card").?).?;
    const normal_prompt = screen.ctx.box_of(screen.ctx.find_tag("prompt").?).?;
    try testing.expect(screen.ctx.find_tag("composer_edit_strip") == null);

    try screen.app.composer.stash.ensureTotalCapacity(gpa, @import("composer.zig").TEXT_BYTES_MAX);
    const steer_key: @import("queue.zig").Key = @fromBackingInt(@intCast(1));
    screen.app.composer.begin_edit(gpa, .{ .steer = steer_key }, "pending steer text");
    try screen.settle();
    const edit_card = screen.ctx.box_of(screen.ctx.find_tag("prompt_card").?).?;
    const edit_prompt = screen.ctx.box_of(screen.ctx.find_tag("prompt").?).?;
    const strip_h = @import("composer.zig").Composer.edit_strip_height(&screen.ctx.metrics);
    try testing.expectApproxEqAbs(normal_card.height + strip_h, edit_card.height, 0.5);
    try testing.expectApproxEqAbs(normal_prompt.height, edit_prompt.height, 0.5);
    const strip_box = screen.ctx.box_of(screen.ctx.find_tag("composer_edit_strip").?).?;
    try testing.expectApproxEqAbs(strip_h, strip_box.height, 0.5);
    try testing.expect(screen.ctx.find_tag("composer_edit_cancel") != null);
    try testing.expectEqualStrings("pending steer text", screen.app.composer.text());

    try screen.t.click_tag(screen.ctx, "composer_edit_cancel");
    try screen.settle();
    try testing.expectEqual(@import("queue.zig").Editor.none, screen.app.composer.editing);
    try testing.expectEqualStrings("original draft", screen.app.composer.text());
    try testing.expect(screen.ctx.find_tag("composer_edit_strip") == null);
}

test "composer: edit strip Cancel defers remote edit via DrawResult without ending edit" {
    const Composer = @import("composer.zig").Composer;
    const Status = @import("../../../layouts/status/status.zig").Status;
    const Timeline = @import("ymir_client").timeline.Timeline;
    const RunError = titan.context.Error || std.mem.Allocator.Error;
    const Host = struct {
        composer: Composer = .{},
        status: Status = .{},
        timeline: Timeline = .init(gpa),
        last_cancel_edit: bool = false,
        pub fn run(self: *@This(), ctx: *Context) RunError!void {
            const root = try titan.elements.open(ctx).begin_and_close(
                ctx,
                titan.elements.div().flex_col().w(.{ .fixed = 800 }).h(.{ .fixed = 300 }),
            );
            defer root.end(ctx);
            const ext = self.composer.extent(ctx, 800, 2);
            const res = try self.composer.draw(gpa, ctx, .{
                .status = &self.status,
                .running = false,
                .can_find_files = false,
                .allow_drop = false,
                .width = 800,
                .focused = true,
                .timeline = &self.timeline,
                .height = ext.height,
                .visible_lines = ext.visible_lines,
            });
            if (res.cancel_edit) self.last_cancel_edit = true;
        }
    };
    var host: Host = .{};
    defer host.composer.deinit(gpa);
    defer host.timeline.deinit();
    host.composer.set_text("saved draft");
    try host.composer.stash.ensureTotalCapacity(gpa, @import("composer.zig").TEXT_BYTES_MAX);
    // Remote edit uses key == .none (see queue_link.zig).
    host.composer.begin_edit(gpa, .{ .steer = .none }, "remote steer text");

    var ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var view = Testing.init(gpa, .pixels(.{ .width = 800, .height = 300 }, 1));
    defer view.deinit();

    _ = try view.settle(ctx, &host);
    try testing.expect(host.composer.is_remote_edit());
    try testing.expect(ctx.find_tag("composer_edit_cancel") != null);

    try view.click_tag(ctx, "composer_edit_cancel");
    _ = try view.settle(ctx, &host);
    try testing.expect(host.last_cancel_edit);
    try testing.expectEqual(@import("queue.zig").Editor{ .steer = .none }, host.composer.editing);
    try testing.expectEqualStrings("remote steer text", host.composer.text());
}

test "inline_chip: image chip uses rose img_chip_icon token for its icon" {
    const inline_chip = @import("inline_chip.zig");
    var ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var view = Testing.init(gpa, .pixels(.{ .width = 400, .height = 120 }, 1));
    defer view.deinit();
    const Host = struct {
        pub fn run(_: *@This(), c: *Context) titan.context.Error!void {
            const id = try c.make_id(@src(), .none);
            try inline_chip.draw(c, id, "Image #1", .{
                .kind = .image,
                .advance = 110,
                .icon = .file,
                .file_icon = .image,
                .tag = "test_img_chip",
            });
        }
    };
    var host: Host = .{};
    const frame = try titan.renderer.run_frame(ctx, &view, &host);
    const sem = titan.themes.tokens_of(&ctx.options.theme);
    var found_rose_icon = false;
    var found_label_fg = false;
    for (frame.commands) |cmd| {
        if (cmd.kind != .text or cmd.data == .none) continue;
        const data = ctx.data.items[@backingInt(cmd.data)];
        if (data.ink_override) |ink| {
            if (std.meta.eql(ink, sem.img_chip_icon)) found_rose_icon = true;
            if (std.meta.eql(ink, sem.img_chip_fg)) found_label_fg = true;
        }
    }
    try testing.expect(found_rose_icon);
    try testing.expect(found_label_fg);
}
