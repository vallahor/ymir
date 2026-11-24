//! The edit keys of the text input through whole frames: each key of the key table, its Shift
//! selection, undo and redo, the code words of a word scope and the atomic tokens.

const std = @import("std");
const context = @import("context.zig");
const event_file = @import("event.zig");
const renderer = @import("renderer.zig");
const text_input = @import("text_input.zig");
const text_edit = @import("text_edit.zig");
const Testing = @import("testing.zig").Testing;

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
    chips: ?text_edit.Chips = null,

    pub fn run(screen: Field, ctx: *Context) Error!void {
        _ = try text_input.text_input(ctx, @src(), screen.buffer, .{
            .tag = "field",
            .multiline = screen.multiline,
            .lines = if (screen.multiline) 3 else 1,
            .embedded = screen.wrap_width != null,
            .wrap_width = screen.wrap_width,
            .focus = true,
            .undo = screen.undo,
            .word_scope = screen.word_scope,
            .chips = screen.chips,
        });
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
        _ = try text_input.textarea(ctx, @src(), screen.buffer, .{
            .input = .{
                .tag = "textarea",
                .wrap_width = screen.wrap_width,
                .width = .{ .fixed = ctx.metrics.line * 12 },
                .focus = true,
            },
            .auto_grow = screen.lines,
            .counter = .{ .limit = 4 },
        });
    }
};

fn textarea_height(ctx: *const Context) !f32 {
    const id = ctx.find_tag("textarea") orelse return error.TextareaNotFound;
    const box = ctx.box_of(id) orelse return error.TextareaNotFound;
    return box.height;
}

fn textarea_text(frame: *const @import("command.zig").Frame, label: []const u8) ?u8 {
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
    var viewport: ?@import("metrics.zig").Rect = null;
    var line: ?@import("metrics.zig").Rect = null;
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
    try testing.expectEqual(3, count(ctx, "ab   \n", .ui, 3, 8));
    try testing.expectEqual(2, count(ctx, "ab   \n", .ui, 3, 2));
    try testing.expectEqual(3, count(ctx, "a👩‍💻b", .ui, 0, 8));
    _ = try context.end(ctx);
}

const TOKEN = "[paste #1]";

/// Each `TOKEN` is a chip.
fn token_chips(text: []const u8, from: u32) ?text_edit.Range {
    const start: u32 = @intCast(std.mem.findPos(u8, text, from, TOKEN) orelse return null);
    return .{ .start = start, .end = start + @as(u32, TOKEN.len) };
}

test "ymui text keys: a token goes whole, and the caret does not stop in it" {
    const harness = try Harness.create();
    defer harness.destroy();
    harness.chips = token_chips;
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

test "ymui field: a disabled input with text settles" {
    const Screen = struct {
        buffer: *text_input.TextBuffer,

        pub fn run(screen: @This(), ctx: *Context) Error!void {
            _ = try text_input.text_input(ctx, @src(), screen.buffer, .{ .disabled = true });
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

test "ymui field: two densities preserve the inset, frame, placeholder and IME anchor" {
    const Screen = struct {
        focused: bool,
        buffer: *text_input.TextBuffer,

        pub fn run(screen: @This(), ctx: *Context) Error!void {
            _ = try text_input.text_input(ctx, @src(), screen.buffer, .{
                .tag = "field",
                .placeholder = "Hint",
                .focus = screen.focused,
                .role = .small,
            });
        }
    };
    for ([_]f32{ 1, 2 }) |density| {
        const ctx = try Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        const metrics = @import("metrics.zig").Metrics.pixels(.{ .width = 300, .height = 120 }, 1);
        var t: Testing = .init(gpa, metrics.with_density(density));
        defer t.deinit();
        var bytes: [16]u8 = undefined;
        var buffer: text_input.TextBuffer = .init(&bytes);
        var screen: Screen = .{ .buffer = &buffer, .focused = false };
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
                try testing.expectEqual(4, rect.radius * density);
                fill_count += 1;
            },
            .border => |edge| {
                try testing.expectEqual(theme.rgba(.border), edge.color);
                const kind = rest.user_data(&cmd).?.border;
                try testing.expectEqual(@import("metrics.zig").BorderKind.hairline, kind);
                edge_count += 1;
            },
            .text => |ink| {
                try testing.expectEqualStrings("Hint", rest.bytes(ink.text));
                try testing.expectEqual(theme.rgba(.faint_text), ink.color);
                try testing.expectEqual(6, (cmd.box.x - box.x) * density);
                try testing.expectEqual(6, (cmd.box.y - box.y) * density);
                label_count += 1;
            },
            else => {},
        };
        try testing.expectEqual(1, fill_count);
        try testing.expectEqual(1, edge_count);
        try testing.expectEqual(1, label_count);
        screen.focused = true;
        const active = try renderer.run_frame(ctx, &t, screen);
        const caret = active.extras.caret.?;
        try testing.expectEqual(@import("metrics.zig").TextRole.small, caret.role);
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
