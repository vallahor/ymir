//! The edit keys of the text input through whole frames: each key of the key table, its Shift
//! selection, undo and redo, the code words of a word scope and the atomic tokens.

const std = @import("std");
const TextField = @import("text_field.zig");
const Editor = @import("editor.zig");
const context = @import("ymui").context;
const event_file = @import("ymui").event;
const renderer = @import("ymui").renderer;
const text_input = TextField;
const text_edit = @import("ymui").text_edit;
const Testing = @import("ymui").testing.Testing;

const Context = context.Context;
const Error = context.Error;
const KeyCode = event_file.KeyCode;
const Modifiers = event_file.Modifiers;
const testing = std.testing;
const gpa = testing.allocator;

const Field = struct {
    multiline: bool = true,
    wrap_width: ?f32 = null,
    buffer: *text_input.TextBuffer,
    undo: ?*text_input.Undo = null,
    word_scope: ?text_edit.WordScope = null,
    word_edit_mode: text_edit.WordEditMode = .default,
    chips: ?text_edit.Chips = null,

    pub fn run(screen: Field, ctx: *Context) Error!void {
        if (screen.multiline) {
            _ = try Editor.new(.none).value(screen.buffer)
                .tag("field")
                .lines(3)
                .embedded(screen.wrap_width != null)
                .wrap_width(screen.wrap_width)
                .focus(true)
                .undo(screen.undo)
                .word_scope(screen.word_scope)
                .word_edit_mode(screen.word_edit_mode)
                .chips(screen.chips)
                .show(ctx, @src());
        } else {
            _ = try TextField.new(.none).value(screen.buffer)
                .tag("field")
                .focus(true)
                .undo(screen.undo)
                .word_scope(screen.word_scope)
                .word_edit_mode(screen.word_edit_mode)
                .show(ctx, @src());
        }
    }
};

const Harness = struct {
    multiline: bool = true,
    wrap_width: ?f32 = null,
    ctx: *Context,
    t: Testing,
    bytes: [128]u8 = undefined,
    buffer: text_input.TextBuffer,
    undo: text_input.Undo = .{},
    word_scope: ?text_edit.WordScope = null,
    word_edit_mode: text_edit.WordEditMode = .default,
    chips: ?text_edit.Chips = null,

    fn create() !*Harness {
        const harness = try gpa.create(Harness);
        errdefer gpa.destroy(harness);
        harness.* = .{
            .ctx = try Context.create(gpa, .{}),
            .t = .init(gpa, .cells(40, 6)),
            .buffer = undefined,
        };
        harness.buffer = .init(&harness.bytes);
        try harness.undo.reserve(gpa);
        return harness;
    }

    fn destroy(harness: *Harness) void {
        harness.undo.deinit(gpa);
        harness.t.deinit();
        harness.ctx.destroy(gpa);
        gpa.destroy(harness);
    }

    fn screen(harness: *Harness) Field {
        return .{
            .multiline = harness.multiline,
            .buffer = &harness.buffer,
            .undo = &harness.undo,
            .word_scope = harness.word_scope,
            .word_edit_mode = harness.word_edit_mode,
            .chips = harness.chips,
            .wrap_width = harness.wrap_width,
        };
    }

    /// The text with the caret at `caret`, set from outside.
    fn start(harness: *Harness, text: []const u8, caret: u32) !void {
        try harness.buffer.set(text);
        harness.buffer.caret_to = caret;
        _ = try harness.t.settle(harness.ctx, harness.screen());
    }

    fn key(harness: *Harness, code: KeyCode, codepoint: u21, mods: Modifiers) !void {
        try harness.t.push(.{ .key = .{ .code = code, .codepoint = codepoint, .mods = mods } });
        _ = try harness.t.settle(harness.ctx, harness.screen());
    }

    /// Types `|` at the caret (over the selection) and checks the text.
    fn expect_marked(harness: *Harness, expected: []const u8) !void {
        try harness.t.type_char('|');
        _ = try harness.t.settle(harness.ctx, harness.screen());
        try testing.expectEqualStrings(expected, harness.buffer.text());
    }
};

const Textarea = struct {
    buffer: *text_input.TextBuffer,
    wrap_width: ?f32 = null,
    lines: text_input.AutoGrow = .{ .min_lines = 2, .max_lines = 4 },

    pub fn run(screen: Textarea, ctx: *Context) Error!void {
        _ = try Editor.new(.none).value(screen.buffer).tag("textarea")
            .wrap_width(screen.wrap_width).width(.{ .fixed = ctx.metrics.line * 12 }).focus(true)
            .auto_grow(screen.lines).counter(.{ .limit = 4 }).show(ctx, @src());
    }
};

fn textarea_height(ctx: *const Context) !f32 {
    const id = ctx.find_tag("textarea") orelse return error.TextareaNotFound;
    const box = ctx.box_of(id) orelse return error.TextareaNotFound;
    return box.height;
}

fn textarea_text(frame: *const @import("ymui").command.Frame, label: []const u8) ?u8 {
    for (frame.commands) |item| {
        if (item.kind != .text) continue;
        if (std.mem.eql(u8, label, frame.bytes(item.kind.text.text))) return item.kind.text.color.r;
    }
    return null;
}

test "ymui textarea: hard rows grow to the cap and shrink after deletion" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var view: Testing = .init(gpa, .cells(40, 16));
    defer view.deinit();
    var storage: [64]u8 = undefined;
    var buffer: text_input.TextBuffer = .init(&storage);
    const screen: Textarea = .{ .buffer = &buffer };
    _ = try view.settle(ctx, screen);
    const minimum = try textarea_height(ctx);
    try buffer.set("a\nb\nc");
    _ = try view.settle(ctx, screen);
    try testing.expectEqual(minimum + 1, try textarea_height(ctx));
    try buffer.set("a\nb\nc\nd\ne");
    const overflow = try renderer.run_frame(ctx, &view, screen);
    try testing.expectEqual(minimum + 2, try textarea_height(ctx));
    try testing.expectEqual(null, textarea_text(&overflow, "a"));
    try testing.expect(textarea_text(&overflow, "e") != null);
    try view.push(.{ .key = .{
        .code = .codepoint,
        .codepoint = 'a',
        .mods = .{ .ctrl = true },
    } });
    try view.push(.{ .key = .{ .code = .backspace } });
    const cleared = try renderer.run_frame(ctx, &view, screen);
    try testing.expectEqualStrings("", buffer.text());
    try testing.expectEqual(minimum, try textarea_height(ctx));
    try testing.expect(textarea_text(&cleared, "0 / 4") != null);
}

test "ymui textarea: wrapped rows fit the width and count Unicode code points" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var view: Testing = .init(gpa, .pixels(.{ .width = 480, .height = 320 }, 2));
    defer view.deinit();
    var storage: [64]u8 = undefined;
    var buffer: text_input.TextBuffer = .init(&storage);
    var screen: Textarea = .{ .buffer = &buffer, .wrap_width = 16 };
    try buffer.set("éééé");
    const before = try renderer.run_frame(ctx, &view, screen);
    const initial = try textarea_height(ctx);
    const at_limit = textarea_text(&before, "4 / 4") orelse return error.CounterNotFound;
    try view.type_char('é');
    const after = try renderer.run_frame(ctx, &view, screen);
    const over_limit = textarea_text(&after, "5 / 4") orelse return error.CounterNotFound;
    try testing.expect(at_limit != over_limit);
    const grown = try textarea_height(ctx);
    try testing.expect(grown > initial);
    try buffer.set("éééééééééé");
    _ = try view.settle(ctx, screen);
    try testing.expectApproxEqAbs(grown + (grown - initial), try textarea_height(ctx), 0.01);
    screen.wrap_width = 80;
    _ = try view.settle(ctx, screen);
    try testing.expectEqual(initial, try textarea_height(ctx));
    try testing.expectEqualStrings("éééééééééé", buffer.text());
}

const Case = struct {
    caret: u32,
    code: KeyCode,
    codepoint: u21 = 0,
    mods: Modifiers = .{},
    /// The text after the key and a typed `|`.
    expected: []const u8,
};

const TEXT = "one two\nthree four";

const CASES = [_]Case{
    // Backspace: a code point, a word (Alt or Ctrl), the line start (Super), at a line start
    // the new line.
    .{ .caret = 18, .code = .backspace, .expected = "one two\nthree fou|" },
    .{ .caret = 18, .code = .backspace, .mods = .{ .alt = true }, .expected = "one two\nthree |" },
    .{ .caret = 18, .code = .backspace, .mods = .{ .ctrl = true }, .expected = "one two\nthree |" },
    .{ .caret = 18, .code = .backspace, .mods = .{ .super = true }, .expected = "one two\n|" },
    .{
        .caret = 8,
        .code = .backspace,
        .mods = .{ .super = true },
        .expected = "one two|three four",
    },
    .{ .caret = 8, .code = .backspace, .mods = .{ .alt = true }, .expected = "one |three four" },
    // Delete forward: the same units after the caret; at a line end the new line.
    .{ .caret = 8, .code = .delete, .expected = "one two\n|hree four" },
    .{ .caret = 8, .code = .delete, .mods = .{ .alt = true }, .expected = "one two\n| four" },
    .{ .caret = 8, .code = .delete, .mods = .{ .ctrl = true }, .expected = "one two\n| four" },
    .{ .caret = 8, .code = .delete, .mods = .{ .super = true }, .expected = "one two\n|" },
    .{ .caret = 7, .code = .delete, .mods = .{ .super = true }, .expected = "one two|three four" },
    // Ctrl+K: to the line end; at its end the new line.
    .{
        .caret = 4,
        .code = .codepoint,
        .codepoint = 'k',
        .mods = .{ .ctrl = true },
        .expected = "one |\nthree four",
    },
    .{
        .caret = 7,
        .code = .codepoint,
        .codepoint = 'k',
        .mods = .{ .ctrl = true },
        .expected = "one two|three four",
    },
    // Moves.
    .{ .caret = 18, .code = .left, .expected = "one two\nthree fou|r" },
    .{ .caret = 18, .code = .left, .mods = .{ .alt = true }, .expected = "one two\nthree |four" },
    .{ .caret = 18, .code = .left, .mods = .{ .ctrl = true }, .expected = "one two\nthree |four" },
    .{ .caret = 18, .code = .left, .mods = .{ .super = true }, .expected = "one two\n|three four" },
    .{ .caret = 8, .code = .right, .expected = "one two\nt|hree four" },
    .{ .caret = 8, .code = .right, .mods = .{ .alt = true }, .expected = "one two\nthree| four" },
    .{ .caret = 8, .code = .right, .mods = .{ .ctrl = true }, .expected = "one two\nthree| four" },
    .{ .caret = 8, .code = .right, .mods = .{ .super = true }, .expected = "one two\nthree four|" },
    .{ .caret = 12, .code = .home, .expected = "one two\n|three four" },
    .{ .caret = 9, .code = .end, .expected = "one two\nthree four|" },
    .{ .caret = 12, .code = .up, .mods = .{ .super = true }, .expected = "|one two\nthree four" },
    .{ .caret = 2, .code = .down, .mods = .{ .super = true }, .expected = "one two\nthree four|" },
    // Shift with each move selects; the typed `|` replaces the selection.
    .{ .caret = 18, .code = .left, .mods = .{ .shift = true }, .expected = "one two\nthree fou|" },
    .{
        .caret = 18,
        .code = .left,
        .mods = .{ .shift = true, .alt = true },
        .expected = "one two\nthree |",
    },
    .{
        .caret = 18,
        .code = .left,
        .mods = .{ .shift = true, .ctrl = true },
        .expected = "one two\nthree |",
    },
    .{
        .caret = 18,
        .code = .left,
        .mods = .{ .shift = true, .super = true },
        .expected = "one two\n|",
    },
    .{ .caret = 8, .code = .right, .mods = .{ .shift = true }, .expected = "one two\n|hree four" },
    .{
        .caret = 8,
        .code = .right,
        .mods = .{ .shift = true, .alt = true },
        .expected = "one two\n| four",
    },
    .{
        .caret = 8,
        .code = .right,
        .mods = .{ .shift = true, .super = true },
        .expected = "one two\n|",
    },
    .{ .caret = 12, .code = .home, .mods = .{ .shift = true }, .expected = "one two\n|e four" },
    .{ .caret = 9, .code = .end, .mods = .{ .shift = true }, .expected = "one two\nt|" },
    .{ .caret = 12, .code = .up, .mods = .{ .shift = true, .super = true }, .expected = "|e four" },
    .{ .caret = 2, .code = .down, .mods = .{ .shift = true, .super = true }, .expected = "on|" },
    // Select all.
    .{
        .caret = 3,
        .code = .codepoint,
        .codepoint = 'a',
        .mods = .{ .super = true },
        .expected = "|",
    },
    .{
        .caret = 3,
        .code = .codepoint,
        .codepoint = 'a',
        .mods = .{ .ctrl = true },
        .expected = "|",
    },
};

test "ymui text keys: each edit key of the table, and its Shift selection" {
    const harness = try Harness.create();
    defer harness.destroy();
    for (CASES) |case| {
        errdefer std.debug.print("case: {any}\n", .{case});
        try harness.start(TEXT, case.caret);
        try harness.key(case.code, case.codepoint, case.mods);
        try harness.expect_marked(case.expected);
    }
}

test "ymui text keys: undo and redo step back over typing, deletes and a paste" {
    const harness = try Harness.create();
    defer harness.destroy();
    try harness.start("", 0);
    try harness.t.write_text("abc");
    _ = try harness.t.settle(harness.ctx, harness.screen());
    try harness.key(.backspace, 0, .{});
    try harness.t.paste(" pasted");
    _ = try harness.t.settle(harness.ctx, harness.screen());
    try testing.expectEqualStrings("ab pasted", harness.buffer.text());
    // Super+Z undoes the paste, then the delete, then the typing (one step).
    try harness.key(.codepoint, 'z', .{ .super = true });
    try testing.expectEqualStrings("ab", harness.buffer.text());
    try harness.key(.codepoint, 'z', .{ .super = true });
    try testing.expectEqualStrings("abc", harness.buffer.text());
    try harness.key(.codepoint, 'z', .{ .ctrl = true });
    try testing.expectEqualStrings("", harness.buffer.text());
    // Super+Shift+Z and Ctrl+Shift+Z redo.
    try harness.key(.codepoint, 'z', .{ .super = true, .shift = true });
    try testing.expectEqualStrings("abc", harness.buffer.text());
    try harness.key(.codepoint, 'z', .{ .ctrl = true, .shift = true });
    try testing.expectEqualStrings("ab", harness.buffer.text());
    // A text from outside has no steps back.
    try harness.start("new", 3);
    try harness.key(.codepoint, 'z', .{ .super = true });
    try testing.expectEqualStrings("new", harness.buffer.text());
}

fn mention_scope(text: []const u8, caret: u32) ?text_edit.Range {
    const at = std.mem.findScalarLast(u8, text[0..caret], '@') orelse return null;
    const end = std.mem.findScalarPos(u8, text, at, ' ') orelse text.len;
    if (caret > end) return null;
    return .{ .start = @intCast(at), .end = @intCast(end) };
}

test "ymui text keys: in a word scope Alt and Super step code words" {
    const harness = try Harness.create();
    defer harness.destroy();
    harness.word_scope = mention_scope;
    const text = "see @src/mainLoop.zig";
    try harness.start(text, 21);
    try harness.key(.backspace, 0, .{ .alt = true });
    try harness.expect_marked("see @src/mainLoop.|");
    try harness.start(text, 21);
    try harness.key(.backspace, 0, .{ .super = true });
    try harness.expect_marked("see @src/mainLoop.|");
    try harness.start(text, 17);
    try harness.key(.left, 0, .{ .alt = true });
    try harness.expect_marked("see @src/main|Loop.zig");
    try harness.start(text, 9);
    try harness.key(.right, 0, .{ .super = true });
    try harness.expect_marked("see @src/main|Loop.zig");
    // Outside the scope the words are the plain ones.
    try harness.start(text, 3);
    try harness.key(.backspace, 0, .{ .alt = true });
    try harness.expect_marked("| @src/mainLoop.zig");
}

test "ymui text scroll: a pixel field moves the whole line inside its clip" {
    const harness = try Harness.create();
    defer harness.destroy();
    harness.multiline = false;
    harness.t.frame_metrics = .pixels(.{ .width = 96, .height = 40 }, 1);
    const text = "abcdefghijklmnopqrstuvwxyz";
    try harness.start(text, text.len);
    const frame = try renderer.run_frame(harness.ctx, &harness.t, harness.screen());
    const field = harness.ctx.box_of(harness.ctx.focus).?;
    const caret = frame.extras.caret.?.box;
    var viewport: ?@import("ymui").metrics.Rect = null;
    var line: ?@import("ymui").metrics.Rect = null;
    for (frame.commands) |cmd| switch (cmd.kind) {
        .scissor_start => |scissor| if (scissor.horizontal and !scissor.vertical) {
            viewport = cmd.box;
        },
        .text => |draw| if (std.mem.eql(u8, frame.bytes(draw.text), text)) {
            line = cmd.box;
        },
        else => {},
    };
    const clip = viewport orelse return error.NoViewport;
    const drawn = line orelse return error.NoLine;
    try testing.expect(drawn.x < clip.x);
    try testing.expect(clip.x > field.x);
    try testing.expect(clip.contains(caret.center()));
    try testing.expectEqual(caret.x, drawn.x + drawn.width);
}

test "ymui text wrap: the viewport, pointer and vertical keys use pixel rows; undo keeps bytes" {
    const harness = try Harness.create();
    defer harness.destroy();
    harness.t.frame_metrics = .pixels(.{ .width = 200, .height = 100 }, 1);
    harness.wrap_width = 24; // Three letters at 8 pixels each, three rows in view.
    try harness.start("abcdefghijk", 11);
    var frame = try renderer.run_frame(harness.ctx, &harness.t, harness.screen());
    const field = harness.ctx.box_of(harness.ctx.focus).?;
    try testing.expectEqual(field.x + 16, frame.extras.caret.?.box.x);
    try testing.expectEqual(field.y + 32, frame.extras.caret.?.box.y);
    // "def" is the first visible row. A click after its last letter stays on this row.
    try harness.t.click(.{ .x = field.x + 25, .y = field.y + 5 });
    frame = try renderer.run_frame(harness.ctx, &harness.t, harness.screen());
    try testing.expectEqual(field.x + 24, frame.extras.caret.?.box.x);
    try testing.expectEqual(field.y, frame.extras.caret.?.box.y);
    try harness.key(.down, 0, .{});
    try harness.expect_marked("abcdefghi|jk");
    try harness.key(.codepoint, 'z', .{ .ctrl = true });
    try testing.expectEqualStrings("abcdefghijk", harness.buffer.text());
    try harness.key(.codepoint, 'z', .{ .ctrl = true, .shift = true });
    try testing.expectEqualStrings("abcdefghi|jk", harness.buffer.text());
}

// reference: src/ui/widgets.odin:107-109 (next_line: the spaces after the cut stay on the line;
// only trailing spaces overflowed, so the paragraph is one line).
test "ymui text wrap: count whitespace, graphemes and empty hard lines up to the cap" {
    const harness = try Harness.create();
    defer harness.destroy();
    const ctx = harness.ctx;
    try context.begin(ctx, .{
        .metrics = harness.t.metrics(),
        .measure = .of(&harness.t),
        .events = harness.t.events(),
    });
    const count = text_input.desired_line_count;
    try testing.expectEqual(1, count(ctx, "", .ui, 1, 8));
    try testing.expectEqual(0, count(ctx, "", .ui, 1, 0));
    try testing.expectEqual(2, count(ctx, "ab   \n", .ui, 3, 8));
    try testing.expectEqual(2, count(ctx, "ab   \n", .ui, 3, 2));
    try testing.expectEqual(3, count(ctx, "a👩‍💻b", .ui, 0, 8));
    _ = try context.end(ctx);
}

const TOKEN = "[paste #1]";

/// Each `TOKEN` is a chip.
fn token_chips(_: ?*const anyopaque, text: []const u8, from: u32) ?text_edit.Range {
    const start: u32 = @intCast(std.mem.findPos(u8, text, from, TOKEN) orelse return null);
    return .{ .start = start, .end = start + @as(u32, TOKEN.len) };
}

// no reference test: `git grep -il chip a0301b53d -- 'src/ui/*_test.odin'` finds none;
// the nearest, src/ui/edit_test.odin:477, snaps by a proc over plain text, not chips.
test "ymui text keys: a token goes whole, and the caret does not stop in it" {
    const harness = try Harness.create();
    defer harness.destroy();
    harness.chips = .{ .find = token_chips };
    try harness.start("x " ++ TOKEN, 12);
    try harness.key(.backspace, 0, .{});
    try harness.expect_marked("x |");
    try harness.start("x " ++ TOKEN, 2);
    try harness.key(.right, 0, .{});
    try harness.expect_marked("x " ++ TOKEN ++ "|");
    try harness.start("x " ++ TOKEN, 2);
    try harness.key(.delete, 0, .{});
    try harness.expect_marked("x |");
}

// no reference test: `git grep -n -i disabled a0301b53d -- 'src/ui/*_test.odin'` finds only
// the style colors in src/ui/style_test.odin:10.
test "ymui field: a disabled input with text settles" {
    const Screen = struct {
        buffer: *text_input.TextBuffer,

        pub fn run(screen: @This(), ctx: *Context) Error!void {
            _ = try TextField.new(.none).value(screen.buffer)
                .disabled(true)
                .show(ctx, @src());
        }
    };
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(40, 6));
    defer t.deinit();
    var bytes: [16]u8 = undefined;
    var buffer: text_input.TextBuffer = .init(&bytes);
    try buffer.set("Read only");
    const screen: Screen = .{ .buffer = &buffer };
    _ = try renderer.run_frame(ctx, &t, screen);
    const frame = try renderer.run_frame(ctx, &t, screen);
    try testing.expectEqual(null, frame.refresh);
}

// no reference test: `git grep -n -i inset a0301b53d -- 'src/ui/*_test.odin'` finds only
// the rect helper in src/ui/ui_test.odin:347.
test "ymui field: the side inset scales without moving the vertical inset or IME anchor" {
    const Screen = struct {
        focused: bool,
        buffer: *text_input.TextBuffer,

        pub fn run(screen: @This(), ctx: *Context) Error!void {
            _ = try TextField.new(.none).value(screen.buffer)
                .tag("field")
                .placeholder("Hint")
                .focus(if (screen.focused) true else null)
                .role(.small)
                .show(ctx, @src());
        }
    };
    for ([_]f32{ 1, 2 }) |density| {
        const ctx = try Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        const metrics = @import("ymui").metrics.Metrics.pixels(.{ .width = 300, .height = 120 }, 1);
        var t: Testing = .init(gpa, metrics.with_density(density));
        defer t.deinit();
        var bytes: [16]u8 = undefined;
        var buffer: text_input.TextBuffer = .init(&bytes);
        const screen: Screen = .{ .buffer = &buffer, .focused = false };
        _ = try renderer.run_frame(ctx, &t, screen);
        try t.move_to(ctx, "field");
        const rest = try renderer.run_frame(ctx, &t, screen);
        const theme = &ctx.options.theme;
        const box = ctx.box_of(ctx.find_tag("field").?).?;
        var fill_count: u32 = 0;
        var edge_count: u32 = 0;
        var label_count: u32 = 0;
        for (rest.commands) |cmd| switch (cmd.kind) {
            .rectangle => |rect| {
                try testing.expectEqual(theme.rgba(.input), rect.color);
                try testing.expectEqual(4, rect.radius);
                fill_count += 1;
            },
            .border => |edge| {
                try testing.expectEqual(theme.rgba(.border_focus), edge.color);
                const kind = rest.user_data(&cmd).?.border;
                try testing.expectEqual(@import("ymui").metrics.BorderKind.hairline, kind);
                edge_count += 1;
            },
            .text => |ink| {
                try testing.expectEqualStrings("Hint", rest.bytes(ink.text));
                try testing.expectEqual(theme.rgba(.faint_text), ink.color);
                try testing.expectEqual(6 * density, (cmd.box.x - box.x) * density);
                try testing.expectEqual(6, (cmd.box.y - box.y) * density);
                label_count += 1;
            },
            else => {},
        };
        try testing.expectEqual(1, fill_count);
        try testing.expectEqual(1, edge_count);
        try testing.expectEqual(1, label_count);
        try t.press_key(.tab, .{});
        _ = try t.settle(ctx, screen);
        const active = try renderer.run_frame(ctx, &t, screen);
        const caret = active.extras.caret.?;
        try testing.expectEqual(@import("ymui").metrics.TextRole.small, caret.role);
        try testing.expectEqual(t.measure_text(.small, " ").height, caret.box.height);
        var ring_count: u32 = 0;
        for (active.commands) |cmd| if (cmd.kind == .border) {
            try testing.expectEqual(theme.rgba(.focus), cmd.kind.border.color);
            try testing.expectEqual(2, cmd.kind.border.width.top);
            ring_count += 1;
        };
        try testing.expectEqual(1, ring_count);
    }
}

const InputProbe = struct {
    buffer: *text_input.TextBuffer,
    result: *text_input.Result,
    options: text_input.FieldOptions,
    apply: ?text_input.Result.Change = null,

    pub fn run(probe: InputProbe, ctx: *Context) Error!void {
        const field: TextField = .{ .target = probe.buffer, .look = probe.options };
        probe.result.* = try field.show(ctx, @src());
        if (probe.apply) |change| {
            try probe.result.apply(ctx, probe.buffer, field.look, change);
        }
    }
};

fn contains_text(setup: *Testing, text: []const u8) bool {
    return std.mem.find(u8, setup.recorded(), text) != null;
}

fn control_key(setup: *Testing, codepoint: u21) !void {
    try setup.push(.{ .key = .{
        .code = .codepoint,
        .codepoint = codepoint,
        .mods = .{ .ctrl = true },
    } });
}

test "ymui text: password masks Unicode, uses mask columns and does not copy or cut" {
    const Metrics = @import("ymui").metrics.Metrics;
    const logical: Metrics = .pixels(.{ .width = 320, .height = 100 }, 1);
    for ([_]Metrics{ .cells(48, 8), logical, logical.with_density(2) }) |frame_metrics| {
        const ctx = try Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var setup: Testing = .init(gpa, frame_metrics);
        defer setup.deinit();
        var storage: [64]u8 = undefined;
        var buffer: text_input.TextBuffer = .init(&storage);
        const password = "aé界z";
        try buffer.set(password);
        var result: text_input.Result = undefined;
        const probe: InputProbe = .{
            .buffer = &buffer,
            .result = &result,
            .options = .{ .tag = "masked", .presentation = .password, .focus = true },
        };
        _ = try setup.settle(ctx, probe);
        const frame = try renderer.run_frame(ctx, &setup, probe);
        try testing.expect(!contains_text(&setup, password));
        try testing.expect(contains_text(&setup, "••••"));
        try testing.expectEqual(null, ctx.find_tag("input_reveal"));
        const field = ctx.box_of(result.id).?;
        const caret = frame.extras.caret.?.box;
        const unit = setup.measure_text(.ui, "•").width;
        const pointer = @import("ymui").metrics.Point{
            .x = caret.x - 2 * unit + 0.1,
            .y = field.center().y,
        };
        try setup.click(pointer);
        _ = try renderer.run_frame(ctx, &setup, probe);
        try testing.expectEqual("aé".len, result.caret);
        try control_key(&setup, 'a');
        try control_key(&setup, 'c');
        try control_key(&setup, 'x');
        const after = try renderer.run_frame(ctx, &setup, probe);
        try testing.expectEqual(null, after.extras.clipboard);
        try testing.expectEqualStrings(password, buffer.text());
        const pending = "文字";
        const span = try setup.script.events.append_text(gpa, pending);
        try setup.push(.{ .compose = .{ .text = span, .cursor = pending.len } });
        _ = try renderer.run_frame(ctx, &setup, probe);
        try testing.expect(!contains_text(&setup, pending));
        try testing.expect(contains_text(&setup, "\"••\""));
        try testing.expectEqualStrings(password, buffer.text());
    }
}

test "ymui text: a password field scales both side insets" {
    const Metrics = @import("ymui").metrics.Metrics;
    const logical: Metrics = .pixels(.{ .width = 320, .height = 100 }, 1);
    for ([_]f32{ 1, 2 }) |density| {
        const ctx = try Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var setup: Testing = .init(gpa, logical.with_density(density));
        defer setup.deinit();
        var storage: [16]u8 = undefined;
        var buffer: text_input.TextBuffer = .init(&storage);
        try buffer.set("sample");
        var result: text_input.Result = undefined;
        const probe: InputProbe = .{
            .buffer = &buffer,
            .result = &result,
            .options = .{ .width = .fit, .presentation = .password },
        };
        _ = try setup.settle(ctx, probe);
        const frame = try renderer.run_frame(ctx, &setup, probe);
        const border = for (frame.commands) |item| {
            if (item.kind == .border) break item.box;
        } else return error.FieldBorderNotFound;
        const value = for (frame.commands) |item| {
            if (item.kind == .text) break item.box;
        } else return error.PasswordMaskNotFound;
        const left = (value.x - border.x) * density;
        const right = (border.x + border.width - value.x - value.width) * density;
        try testing.expectEqual(6 * density, left);
        try testing.expectApproxEqAbs(6 * density, right, 0.01);
    }
}

test "ymui text: Reveal and Clear take effect in the frame that activates them" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var setup: Testing = .init(gpa, .cells(48, 8));
    defer setup.deinit();
    var storage: [64]u8 = undefined;
    var buffer: text_input.TextBuffer = .init(&storage);
    try buffer.set("test value");
    var result: text_input.Result = undefined;
    var probe: InputProbe = .{
        .buffer = &buffer,
        .result = &result,
        .options = .{
            .tag = "masked",
            .placeholder = "Password",
            .presentation = .password_with_reveal,
            .clear_button = true,
        },
    };
    _ = try setup.settle(ctx, probe);
    try setup.press_key(.tab, .none);
    _ = try setup.settle(ctx, probe);
    try testing.expect(result.focused);
    try setup.press_key(.tab, .none);
    _ = try setup.settle(ctx, probe);
    try testing.expectEqual(ctx.find_tag("input_reveal").?, ctx.focus);
    try setup.press_key(.enter, .none);
    _ = try renderer.run_frame(ctx, &setup, probe);
    try testing.expect(contains_text(&setup, "test value"));
    try testing.expect(!result.changed);
    try setup.click_tag(ctx, "input_reveal");
    _ = try renderer.run_frame(ctx, &setup, probe);
    try testing.expect(!contains_text(&setup, "test value"));
    try testing.expect(contains_text(&setup, "••••••••••"));
    probe.options.disabled = true;
    _ = try setup.settle(ctx, probe);
    try setup.click_tag(ctx, "input_clear");
    _ = try renderer.run_frame(ctx, &setup, probe);
    try testing.expectEqualStrings("test value", buffer.text());
    probe.options.disabled = false;
    _ = try setup.settle(ctx, probe);
    try setup.click_tag(ctx, "input_clear");
    _ = try renderer.run_frame(ctx, &setup, probe);
    try testing.expectEqualStrings("", buffer.text());
    try testing.expectEqual(null, ctx.find_tag("input_clear"));
    try testing.expect(result.changed);
    try testing.expect(result.focused);
    try testing.expectEqual(0, result.caret);
    try testing.expectEqual(0, result.anchor);
}

test "ymui text: read-only fields navigate and copy, but reject edit commands" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var setup: Testing = .init(gpa, .cells(48, 8));
    defer setup.deinit();
    var storage: [64]u8 = undefined;
    var buffer: text_input.TextBuffer = .init(&storage);
    try buffer.set("read only");
    var result: text_input.Result = undefined;
    var probe: InputProbe = .{
        .buffer = &buffer,
        .result = &result,
        .options = .{ .focus = true, .read_only = true, .clear_button = true, .escape = .clear },
    };
    _ = try setup.settle(ctx, probe);
    try testing.expectEqual(null, ctx.find_tag("input_clear"));
    try setup.press_key(.left, .{ .shift = true });
    try control_key(&setup, 'c');
    const copied = try renderer.run_frame(ctx, &setup, probe);
    try testing.expectEqualStrings("y", copied.bytes(copied.extras.clipboard.?));
    try testing.expectEqual(buffer.len - 1, result.caret);
    try testing.expectEqual(buffer.len, result.anchor);
    try setup.press_key(.delete, .none);
    try setup.press_key(.backspace, .none);
    try setup.type_char('w');
    try setup.paste("paste attempt");
    try control_key(&setup, 'x');
    try control_key(&setup, 'z');
    try setup.press_key(.escape, .none);
    probe.apply = .{ .replace_selection = "menu attempt" };
    _ = try renderer.run_frame(ctx, &setup, probe);
    try testing.expectEqualStrings("read only", buffer.text());
    try testing.expect(!result.changed);
    try testing.expectEqual(result.anchor, result.caret);
    probe.apply = .clear;
    _ = try renderer.run_frame(ctx, &setup, probe);
    try testing.expectEqualStrings("read only", buffer.text());
}

test "ymui text: Escape clears only when enabled and Clear can be undone" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var setup: Testing = .init(gpa, .cells(48, 8));
    defer setup.deinit();
    var storage: [64]u8 = undefined;
    var buffer: text_input.TextBuffer = .init(&storage);
    try buffer.set("ordinary text");
    var result: text_input.Result = undefined;
    var undo: text_input.Undo = .{};
    try undo.reserve(gpa);
    defer undo.deinit(gpa);
    var probe: InputProbe = .{
        .buffer = &buffer,
        .result = &result,
        .options = .{ .focus = true, .undo = &undo },
    };
    _ = try setup.settle(ctx, probe);
    try testing.expectEqual(null, ctx.find_tag("input_clear"));
    try control_key(&setup, 'a');
    try setup.press_key(.escape, .none);
    _ = try renderer.run_frame(ctx, &setup, probe);
    try testing.expectEqualStrings("ordinary text", buffer.text());
    try testing.expectEqual(result.anchor, result.caret);
    probe.options.escape = .clear;
    try setup.press_key(.escape, .none);
    _ = try renderer.run_frame(ctx, &setup, probe);
    try testing.expectEqualStrings("", buffer.text());
    try testing.expect(result.changed);
    try control_key(&setup, 'z');
    _ = try renderer.run_frame(ctx, &setup, probe);
    try testing.expectEqualStrings("ordinary text", buffer.text());
}

test "ymui text keys: granular mode steps sub-words with Alt and Ctrl across all text" {
    const harness = try Harness.create();
    defer harness.destroy();
    harness.word_edit_mode = .granular;

    // foo_bar| deletes bar -> _ -> foo for both Alt (.alt) and Ctrl (.ctrl).
    for ([_]Modifiers{ .{ .alt = true }, .{ .ctrl = true } }) |mod| {
        try harness.start("foo_bar", 7);
        try harness.key(.backspace, 0, mod);
        try testing.expectEqualStrings("foo_", harness.buffer.text());
        try harness.key(.backspace, 0, mod);
        try testing.expectEqualStrings("foo", harness.buffer.text());
        try harness.key(.backspace, 0, mod);
        try testing.expectEqualStrings("", harness.buffer.text());

        // Forward delete from start: foo -> _ -> bar.
        try harness.start("foo_bar", 0);
        try harness.key(.delete, 0, mod);
        try testing.expectEqualStrings("_bar", harness.buffer.text());
        try harness.key(.delete, 0, mod);
        try testing.expectEqualStrings("bar", harness.buffer.text());
        try harness.key(.delete, 0, mod);
        try testing.expectEqualStrings("", harness.buffer.text());

        // camelCase and acronyms: parseHTTPServer navigation left and right.
        try harness.start("parseHTTPServer", 0);
        try harness.key(.right, 0, mod);
        try harness.expect_marked("parse|HTTPServer");
        try harness.start("parseHTTPServer", 5);
        try harness.key(.right, 0, mod);
        try harness.expect_marked("parseHTTP|Server");
        try harness.start("parseHTTPServer", 15);
        try harness.key(.left, 0, mod);
        try harness.expect_marked("parseHTTP|Server");
        try harness.start("parseHTTPServer", 9);
        try harness.key(.left, 0, mod);
        try harness.expect_marked("parse|HTTPServer");

        // Shift + Alt/Ctrl extends selection by sub-word.
        var shift_mod = mod;
        shift_mod.shift = true;
        try harness.start("camelCase", 9);
        try harness.key(.left, 0, shift_mod);
        try harness.expect_marked("camel|");
        try harness.start("camelCase", 0);
        try harness.key(.right, 0, shift_mod);
        try harness.expect_marked("|Case");
    }

    // Also applies to single-line TextField.
    harness.multiline = false;
    try harness.start("foo_bar", 7);
    try harness.key(.backspace, 0, .{ .alt = true });
    try testing.expectEqualStrings("foo_", harness.buffer.text());
}

test "ymui text keys: granular mode uses Cmd for line navigation, deletion, and selection" {
    const harness = try Harness.create();
    defer harness.destroy();
    harness.word_edit_mode = .granular;
    // Even inside a word scope, Super still jumps/deletes to the line edge in granular mode.
    harness.word_scope = mention_scope;

    try harness.start("first\nsee @src/mainLoop.zig", 27);
    try harness.key(.left, 0, .{ .super = true });
    try harness.expect_marked("first\n|see @src/mainLoop.zig");

    try harness.start("first\nsee @src/mainLoop.zig", 6);
    try harness.key(.right, 0, .{ .super = true });
    try harness.expect_marked("first\nsee @src/mainLoop.zig|");

    try harness.start("first\nsee @src/mainLoop.zig", 27);
    try harness.key(.backspace, 0, .{ .super = true });
    try testing.expectEqualStrings("first\n", harness.buffer.text());

    try harness.start("first\nsee @src/mainLoop.zig", 6);
    try harness.key(.delete, 0, .{ .super = true });
    try testing.expectEqualStrings("first\n", harness.buffer.text());

    // Shift + Cmd extends selection to line start / end.
    try harness.start("first\nsecond line", 17);
    try harness.key(.left, 0, .{ .super = true, .shift = true });
    try harness.expect_marked("first\n|");

    try harness.start("first\nsecond line", 6);
    try harness.key(.right, 0, .{ .super = true, .shift = true });
    try harness.expect_marked("first\n|");
}

test "ymui text keys: default mode keeps OS whole-word and line bindings plus word_scope" {
    const harness = try Harness.create();
    defer harness.destroy();
    harness.word_edit_mode = .default;
    harness.word_scope = mention_scope;

    // Outside @mention: Alt/Ctrl treats snake_case and camelCase as whole words; Super is line.
    try harness.start("alpha foo_bar parseHTTPServer", 29);
    try harness.key(.backspace, 0, .{ .alt = true });
    try testing.expectEqualStrings("alpha foo_bar ", harness.buffer.text());
    try harness.key(.backspace, 0, .{ .ctrl = true });
    try testing.expectEqualStrings("alpha ", harness.buffer.text());

    try harness.start("alpha foo_bar", 13);
    try harness.key(.backspace, 0, .{ .super = true });
    try testing.expectEqualStrings("", harness.buffer.text());

    // Inside @mention word_scope: Alt and Super still step code words.
    try harness.start("see @src/mainLoop.zig", 21);
    try harness.key(.backspace, 0, .{ .alt = true });
    try testing.expectEqualStrings("see @src/mainLoop.", harness.buffer.text());
    try harness.start("see @src/mainLoop.zig", 17);
    try harness.key(.left, 0, .{ .super = true });
    try harness.expect_marked("see @src/main|Loop.zig");
}
