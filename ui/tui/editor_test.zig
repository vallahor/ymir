//! Unit tests of the prompt editor: motions, kills and yanks, undo, lines.

const std = @import("std");
const Editor = @import("editor.zig");
const event = @import("event.zig");

const testing = std.testing;
const KillRing = Editor.KillRing;

/// An editor with `text` and the cursor at the end. The editor is large: it lives on the heap.
fn editor_with(text: []const u8) !*Editor {
    const editor = try testing.allocator.create(Editor);
    editor.* = .{};
    try testing.expect(editor.insert(text, .block));
    return editor;
}

fn ring_new() !*KillRing {
    const ring = try testing.allocator.create(KillRing);
    ring.* = .{};
    return ring;
}

test "tui editor unit: word motion skips spaces and stops at codepoint edges" {
    const editor = try editor_with("héllo wörld, ab_c");
    defer testing.allocator.destroy(editor);
    const ring = try ring_new();
    defer testing.allocator.destroy(ring);
    editor.apply(ring, .word_left);
    try testing.expectEqualStrings("ab_c", editor.text()[editor.cursor..]);
    editor.apply(ring, .word_left);
    try testing.expectEqualStrings("wörld, ab_c", editor.text()[editor.cursor..]);
    editor.apply(ring, .word_left);
    try testing.expectEqual(0, editor.cursor);
    editor.apply(ring, .word_right);
    try testing.expectEqualStrings(" wörld, ab_c", editor.text()[editor.cursor..]);
    editor.apply(ring, .word_right);
    try testing.expectEqualStrings(", ab_c", editor.text()[editor.cursor..]);
    // One codepoint at a time over the two bytes of "ö".
    editor.apply(ring, .left);
    editor.apply(ring, .left);
    editor.apply(ring, .left);
    try testing.expectEqualStrings("rld, ab_c", editor.text()[editor.cursor..]);
    editor.apply(ring, .left);
    try testing.expectEqualStrings("örld, ab_c", editor.text()[editor.cursor..]);
    editor.apply(ring, .left);
    try testing.expectEqualStrings("wörld, ab_c", editor.text()[editor.cursor..]);
}

test "tui editor unit: kills fill the ring, a kill after a kill joins it, Alt+Y cycles" {
    const editor = try editor_with("one two three");
    defer testing.allocator.destroy(editor);
    const ring = try ring_new();
    defer testing.allocator.destroy(ring);
    editor.apply(ring, .kill_to_space);
    try testing.expectEqualStrings("one two ", editor.text());
    editor.apply(ring, .kill_to_space);
    try testing.expectEqualStrings("one ", editor.text());
    // Two kills in a row are one entry, in text order.
    try testing.expectEqual(1, ring.count);
    try testing.expectEqualStrings("two three", ring.entry(0));
    editor.apply(ring, .line_start);
    editor.apply(ring, .kill_line_end);
    try testing.expectEqualStrings("", editor.text());
    try testing.expectEqual(2, ring.count);
    try testing.expectEqualStrings("one ", ring.entry(0));
    editor.apply(ring, .yank);
    try testing.expectEqualStrings("one ", editor.text());
    editor.apply(ring, .yank_pop);
    try testing.expectEqualStrings("two three", editor.text());
    editor.apply(ring, .yank_pop);
    try testing.expectEqualStrings("one ", editor.text());
    // Alt+Y after another edit does nothing.
    editor.apply(ring, .left);
    editor.apply(ring, .yank_pop);
    try testing.expectEqualStrings("one ", editor.text());
}

test "tui editor unit: Alt+Backspace, Alt+D and Ctrl+U" {
    const editor = try editor_with("path/to/file.zig\nnext line");
    defer testing.allocator.destroy(editor);
    const ring = try ring_new();
    defer testing.allocator.destroy(ring);
    editor.apply(ring, .kill_word_back);
    try testing.expectEqualStrings("path/to/file.zig\nnext ", editor.text());
    editor.apply(ring, .kill_line_start);
    try testing.expectEqualStrings("path/to/file.zig\n", editor.text());
    // At the start of a line, Ctrl+U takes the line break.
    editor.apply(ring, .kill_line_start);
    try testing.expectEqualStrings("path/to/file.zig", editor.text());
    editor.apply(ring, .line_start);
    editor.apply(ring, .kill_word_forward);
    try testing.expectEqualStrings("/to/file.zig", editor.text());
    editor.apply(ring, .kill_word_forward);
    try testing.expectEqualStrings("/file.zig", editor.text());
    try testing.expectEqualStrings("path/to", ring.entry(0));
}

test "tui editor unit: undo takes back typed words, kills, yanks and a replace" {
    const editor = try editor_with("");
    defer testing.allocator.destroy(editor);
    const ring = try ring_new();
    defer testing.allocator.destroy(ring);
    for ("hello world") |byte| try testing.expect(editor.insert(&.{byte}, .typed));
    editor.apply(ring, .undo);
    try testing.expectEqualStrings("hello", editor.text());
    editor.apply(ring, .kill_to_space);
    try testing.expectEqualStrings("", editor.text());
    editor.apply(ring, .yank);
    editor.apply(ring, .yank);
    try testing.expectEqualStrings("hellohello", editor.text());
    editor.apply(ring, .undo);
    editor.apply(ring, .undo);
    try testing.expectEqualStrings("", editor.text());
    editor.apply(ring, .undo);
    try testing.expectEqualStrings("hello", editor.text());
    try testing.expectEqual(5, editor.cursor);
    try testing.expect(editor.replace("other"));
    editor.apply(ring, .undo);
    try testing.expectEqualStrings("hello", editor.text());
    editor.discard();
    try testing.expectEqualStrings("", editor.text());
    editor.apply(ring, .undo);
    try testing.expectEqualStrings("hello", editor.text());
    editor.apply(ring, .undo);
    editor.apply(ring, .undo);
    try testing.expectEqualStrings("", editor.text());
}

test "tui editor unit: undo keeps the newest steps within its limits" {
    const editor = try editor_with("");
    defer testing.allocator.destroy(editor);
    const ring = try ring_new();
    defer testing.allocator.destroy(ring);
    for (0..Editor.UNDO_STEPS_MAX + 10) |_| try testing.expect(editor.insert("x", .block));
    for (0..Editor.UNDO_STEPS_MAX + 10) |_| editor.apply(ring, .undo);
    try testing.expectEqual(10, editor.len);
    // A step larger than the undo text clears the steps.
    const large: [Editor.UNDO_BYTES_MAX + 1]u8 = @splat('y');
    try testing.expect(editor.insert(&large, .block));
    editor.apply(ring, .undo);
    try testing.expectEqual(10 + large.len, editor.len);
}

test "tui editor unit: Up and Down keep the column across lines of other lengths" {
    const editor = try editor_with("abcdef\nxy\nwörld");
    defer testing.allocator.destroy(editor);
    const ring = try ring_new();
    defer testing.allocator.destroy(ring);
    editor.apply(ring, .left);
    editor.apply(ring, .left);
    // The cursor is after "wör": column 3.
    try testing.expect(editor.move_line(.up));
    try testing.expectEqualStrings("\nwörld", editor.text()[editor.cursor..]);
    try testing.expect(editor.move_line(.up));
    // The short line moved the column to 2.
    try testing.expectEqualStrings("cdef\nxy\nwörld", editor.text()[editor.cursor..]);
    try testing.expect(!editor.move_line(.up));
    try testing.expect(editor.move_line(.down));
    try testing.expect(editor.move_line(.down));
    try testing.expectEqualStrings("rld", editor.text()[editor.cursor..]);
    try testing.expect(!editor.move_line(.down));
}

fn letter(codepoint: u21, mods: event.Modifiers) event.Key {
    return .{ .code = .codepoint, .codepoint = codepoint, .mods = mods };
}

test "tui editor unit: the keys of the actions" {
    const ctrl: event.Modifiers = .{ .ctrl = true };
    const alt: event.Modifiers = .{ .alt = true };
    const Case = struct { key: event.Key, action: ?Editor.Action };
    const cases = [_]Case{
        .{ .key = letter('a', ctrl), .action = .line_start },
        .{ .key = letter('w', ctrl), .action = .kill_to_space },
        .{ .key = letter('y', alt), .action = .yank_pop },
        .{ .key = letter('_', ctrl), .action = .undo },
        .{ .key = .{ .code = .backspace, .mods = alt }, .action = .kill_word_back },
        .{ .key = .{ .code = .left, .mods = ctrl }, .action = .word_left },
        .{ .key = letter('a', .{}), .action = null },
        .{ .key = .{ .code = .enter }, .action = null },
    };
    for (cases) |case| try testing.expectEqual(case.action, Editor.Action.of(case.key));
}

test "tui editor unit: Shift+Backspace, Shift+Delete, and prefill cursor at end" {
    const shift: event.Modifiers = .{ .shift = true };
    try testing.expectEqual(
        Editor.Action.delete_back,
        Editor.Action.of(.{ .code = .backspace, .mods = shift }),
    );
    try testing.expectEqual(
        Editor.Action.delete_forward,
        Editor.Action.of(.{ .code = .delete, .mods = shift }),
    );

    const editor = try testing.allocator.create(Editor);
    defer testing.allocator.destroy(editor);
    const ring = try ring_new();
    defer testing.allocator.destroy(ring);

    // Prefilled text places the cursor at the end, not byte 0.
    try testing.expect(editor.prefill("hello"));
    try testing.expectEqual(@as(u32, 5), editor.cursor);
    editor.apply(ring, Editor.Action.of(.{ .code = .backspace, .mods = shift }).?);
    try testing.expectEqualStrings("hell", editor.text());
    try testing.expectEqual(@as(u32, 4), editor.cursor);

    // Move left once, then Shift+Delete removes the character after the cursor.
    editor.apply(ring, .left);
    editor.apply(ring, Editor.Action.of(.{ .code = .delete, .mods = shift }).?);
    try testing.expectEqualStrings("hel", editor.text());
    try testing.expectEqual(@as(u32, 3), editor.cursor);

    // Replace also leaves the cursor at the end of the text.
    try testing.expect(editor.replace("prefilled value"));
    try testing.expectEqual(@as(u32, 15), editor.cursor);
}
