const std = @import("std");
const context = @import("ymui").context;
const Editor = @import("editor.zig");
const command = @import("ymui").command;
const renderer = @import("ymui").renderer;
const Metrics = @import("ymui").metrics.Metrics;
const TextBuffer = Editor.TextBuffer;
const Testing = @import("ymui").testing.Testing;

const testing = std.testing;
const gpa = testing.allocator;

const Screen = struct {
    source: TextBuffer,
    query: TextBuffer,
    result: Editor.CodeResult = undefined,
    disabled: bool = false,
    invalid_span: bool = false,

    pub fn run(screen: *Screen, ctx: *context.Context) Editor.CodeError!void {
        var spans: [1]Editor.CodeSpan = undefined;
        const count: usize = if (std.mem.startsWith(u8, screen.source.text(), "let")) 1 else 0;
        spans[0] = .{ .start = 0, .end = if (screen.invalid_span) 500 else 3, .role = .keyword };
        screen.result = try Editor.draw_code(ctx, @src(), &screen.source, &screen.query, .{
            .input_tag = "source",
            .search_tag = "query",
            .next_tag = "next",
            .lines = 3,
            .spans = spans[0..count],
            .disabled = screen.disabled,
        });
    }
};

test "ymui wave7 editor: find, wrap, edit, and disable in cells and pixels" {
    const sample = "let one = 1\nreturn one\nlast";
    for ([_]Metrics{ .cells(64, 16), .pixels(.{ .width = 640, .height = 320 }, 1) }) |metrics| {
        const ctx = try context.Context.create(gpa, .{ .reduce_motion = true });
        defer ctx.destroy(gpa);
        var recording: Testing = .init(gpa, metrics);
        defer recording.deinit();
        var source_bytes: [64]u8 = undefined;
        var query_bytes: [32]u8 = undefined;
        var screen: Screen = .{ .source = .init(&source_bytes), .query = .init(&query_bytes) };
        try screen.source.set(sample);
        try screen.query.set("one");
        _ = try recording.settle(ctx, &screen);
        try testing.expectEqual(Editor.Match{ .start = 4, .end = 7 }, screen.result.match.?);
        try testing.expectEqual(7, screen.result.input.caret);
        const frame = try renderer.run_frame(ctx, &recording, &screen);
        try expect_code_layout(frame);
        const query = ctx.box_of(ctx.find_tag("query").?).?;
        const next = ctx.box_of(ctx.find_tag("next").?).?;
        try testing.expectEqual(query.x + query.width + metrics.gap(.md), next.x);
        try testing.expectApproxEqAbs(query.center().y, next.center().y, 0.5);
        const plain = try find_text(frame, "let");

        try recording.click_tag(ctx, "next");
        _ = try recording.settle(ctx, &screen);
        try testing.expectEqual(Editor.Match{ .start = 19, .end = 22 }, screen.result.match.?);
        try recording.press_key(.enter, .none);
        _ = try recording.settle(ctx, &screen);
        try testing.expectEqual(Editor.Match{ .start = 4, .end = 7 }, screen.result.match.?);
        try testing.expectEqualStrings(sample, screen.source.text());

        // A press at the start of the source text maps to byte zero, past the number gutter.
        try recording.click(.{ .x = plain.box.x, .y = plain.box.center().y });
        _ = try recording.settle(ctx, &screen);
        try testing.expectEqual(0, screen.result.input.caret);
        try recording.type_char('!');
        _ = try recording.settle(ctx, &screen);
        try testing.expectEqualStrings("!" ++ sample, screen.source.text());
        try testing.expectEqual(null, screen.result.match);

        screen.disabled = true;
        _ = try recording.settle(ctx, &screen);
        try recording.click_tag(ctx, "source");
        try recording.type_char('?');
        _ = try recording.settle(ctx, &screen);
        try testing.expectEqualStrings("!" ++ sample, screen.source.text());
    }
}

fn find_text(frame: command.Frame, text: []const u8) !command.Command {
    for (frame.commands) |item| {
        if (item.kind != .text) continue;
        if (std.mem.eql(u8, frame.bytes(item.kind.text.text), text)) return item;
    }
    return error.TextNotFound;
}

fn expect_code_layout(frame: command.Frame) !void {
    const number = try find_text(frame, " 1 ");
    const keyword = try find_text(frame, "let");
    const selected = for (frame.commands) |item| {
        if (item.kind != .text) continue;
        if (!std.mem.eql(u8, frame.bytes(item.kind.text.text), "one")) continue;
        const style = frame.user_data(&item) orelse continue;
        if (style.mods.underline) break item;
    } else return error.NoMatchStyle;
    const data = frame.user_data(&keyword) orelse return error.NoCodeStyle;
    try testing.expectEqual(command.CodeRole.keyword, data.code);
    try testing.expect(keyword.box.x > number.box.x);
    try testing.expectEqual(keyword.box.y, number.box.y);
    try testing.expect(selected.box.x > keyword.box.x);
}

test "ymui editor gutter: padded numbers share a right edge across digit widths" {
    for ([_]Metrics{ .cells(64, 16), .pixels(.{ .width = 640, .height = 320 }, 2) }) |metrics| {
        const ctx = try context.Context.create(gpa, .{ .reduce_motion = true });
        defer ctx.destroy(gpa);
        var recording: Testing = .init(gpa, metrics);
        defer recording.deinit();
        var source_bytes: [64]u8 = undefined;
        var query_bytes: [32]u8 = undefined;
        var screen: Screen = .{ .source = .init(&source_bytes), .query = .init(&query_bytes) };
        try screen.source.set("a\nb\nc\nd\ne\nf\ng\nh\ni\nj");
        _ = try recording.settle(ctx, &screen);
        const frame = try renderer.run_frame(ctx, &recording, &screen);
        const nine = (try find_text(frame, " 9 ")).box;
        const ten = (try find_text(frame, " 10 ")).box;
        const code = (try find_text(frame, "j")).box;
        try testing.expect(nine.x > ten.x);
        try testing.expectEqual(nine.x + nine.width, ten.x + ten.width);
        try testing.expectEqual(ten.x + ten.width, code.x);
        try testing.expectError(error.TextNotFound, find_text(frame, "10"));
    }
}

const FOLDED_SAMPLE = "head\nsecret é\ntail";
const HIDDEN_START = "head\n".len;
const TAIL_START = "head\nsecret é\n".len;

const FoldScreen = struct {
    source: TextBuffer,
    query: TextBuffer,
    result: Editor.CodeResult = undefined,
    fold: Editor.Fold = .{ .start = HIDDEN_START, .end = TAIL_START },
    decoration: Editor.Decoration = .{ .range = .{ .start = TAIL_START, .end = TAIL_START + 4 } },

    pub fn run(screen: *FoldScreen, ctx: *context.Context) Editor.CodeError!void {
        const original = std.mem.eql(u8, screen.source.text(), FOLDED_SAMPLE);
        screen.result = try Editor.draw_code(ctx, @src(), &screen.source, &screen.query, .{
            .input_tag = "source",
            .lines = 3,
            .folds = if (original) (&screen.fold)[0..1] else &.{},
            .decorations = if (original) (&screen.decoration)[0..1] else &.{},
        });
    }
};

test "ymui wave8 editor: fold rows but keep source offsets for pointer, keys and edit" {
    for ([_]Metrics{ .cells(64, 16), .pixels(.{ .width = 640, .height = 320 }, 1) }) |metrics| {
        const ctx = try context.Context.create(gpa, .{ .reduce_motion = true });
        defer ctx.destroy(gpa);
        var recording: Testing = .init(gpa, metrics);
        defer recording.deinit();
        var source_bytes: [64]u8 = undefined;
        var query_bytes: [32]u8 = undefined;
        var screen: FoldScreen = .{ .source = .init(&source_bytes), .query = .init(&query_bytes) };
        try screen.source.set(FOLDED_SAMPLE);
        _ = try recording.settle(ctx, &screen);
        const frame = try renderer.run_frame(ctx, &recording, &screen);
        const head = try find_text(frame, "head");
        const tail = try find_text(frame, "tail");
        const number = try find_text(frame, " 3 ");
        const folded = try find_text(frame, "  [folded]");
        try testing.expectEqual(head.box.y, folded.box.y);
        try testing.expectEqual(tail.box.y, number.box.y);
        try testing.expectError(error.TextNotFound, find_text(frame, " 2 "));
        try testing.expectError(error.TextNotFound, find_text(frame, "secret é"));
        const decoration = frame.user_data(&tail) orelse return error.NoDecorationStyle;
        try testing.expect(decoration.mods.underline);
        try testing.expectEqual(command.ColorToken.warning, decoration.color);

        try recording.click(.{ .x = tail.box.x, .y = tail.box.center().y });
        _ = try recording.settle(ctx, &screen);
        try testing.expectEqual(TAIL_START, screen.result.input.caret);
        try recording.press_key(.up, .{ .shift = true });
        _ = try recording.settle(ctx, &screen);
        try testing.expectEqual(0, screen.result.input.caret);
        try testing.expectEqual(TAIL_START, screen.result.input.anchor);
        try testing.expectEqualStrings(FOLDED_SAMPLE, screen.source.text());
        try recording.type_char('!');
        _ = try recording.settle(ctx, &screen);
        try testing.expectEqualStrings("!tail", screen.source.text());
        try testing.expectEqual(1, screen.result.input.caret);
    }
}

test "ymui wave8 editor: Find reveals a match inside a collapsed range" {
    const ctx = try context.Context.create(gpa, .{ .reduce_motion = true });
    defer ctx.destroy(gpa);
    var recording: Testing = .init(gpa, .cells(64, 16));
    defer recording.deinit();
    var source_bytes: [64]u8 = undefined;
    var query_bytes: [32]u8 = undefined;
    var screen: FoldScreen = .{ .source = .init(&source_bytes), .query = .init(&query_bytes) };
    try screen.source.set(FOLDED_SAMPLE);
    try screen.query.set("é");
    _ = try recording.settle(ctx, &screen);
    const expected: Editor.Match = .{ .start = TAIL_START - 3, .end = TAIL_START - 1 };
    try testing.expectEqual(expected, screen.result.match.?);
    try testing.expectEqual(TAIL_START - 1, screen.result.input.caret);
    const frame = try renderer.run_frame(ctx, &recording, &screen);
    const number = try find_text(frame, " 2 ");
    const match = for (frame.commands) |item| {
        if (item.kind != .text or item.box.y != number.box.y) continue;
        if (std.mem.eql(u8, frame.bytes(item.kind.text.text), "é")) break item;
    } else return error.NoMatchStyle;
    const style = frame.user_data(&match) orelse return error.NoMatchStyle;
    try testing.expectEqual(command.ColorToken.accent_text, style.color);
    try testing.expect(style.mods.underline);
    try testing.expectError(error.TextNotFound, find_text(frame, "  [folded]"));
    try testing.expectEqualStrings(FOLDED_SAMPLE, screen.source.text());
}

test "ymui wave8 editor: reject partial lines and split UTF-8 decorations" {
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var recording: Testing = .init(gpa, .cells(64, 16));
    defer recording.deinit();
    var source_bytes: [64]u8 = undefined;
    var query_bytes: [32]u8 = undefined;
    var screen: FoldScreen = .{ .source = .init(&source_bytes), .query = .init(&query_bytes) };
    try screen.source.set(FOLDED_SAMPLE);
    screen.fold.start += 1;
    try testing.expectError(error.InvalidCodeSpan, renderer.run_frame(ctx, &recording, &screen));
    screen.fold.start -= 1;
    screen.fold.end -= 1;
    try testing.expectError(error.InvalidCodeSpan, renderer.run_frame(ctx, &recording, &screen));
    screen.fold.end += 1;
    screen.decoration.range = .{ .start = TAIL_START - 2, .end = TAIL_START - 1 };
    try testing.expectError(error.InvalidCodeSpan, renderer.run_frame(ctx, &recording, &screen));
}

test "ymui wave7 editor: reject a span past the buffer" {
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var recording: Testing = .init(gpa, .cells(64, 16));
    defer recording.deinit();
    var source_bytes: [64]u8 = undefined;
    var query_bytes: [32]u8 = undefined;
    var screen: Screen = .{
        .source = .init(&source_bytes),
        .query = .init(&query_bytes),
        .invalid_span = true,
    };
    try screen.source.set("let one = 1");
    try testing.expectError(error.InvalidCodeSpan, renderer.run_frame(ctx, &recording, &screen));
}

const GrowEditorScreen = struct {
    buffer: TextBuffer,
    wrap_width: ?f32 = null,
    height: f32 = 80,

    pub fn run(screen: *GrowEditorScreen, ctx: *context.Context) context.Error!void {
        const elements = @import("ymui").elements;
        const box = try elements.open(ctx).begin_and_close(ctx, elements.div().at(@src())
            .flex_col().w(.grow).h(.{ .fixed = screen.height }));
        defer box.end(ctx);
        _ = try Editor.new(.none).value(&screen.buffer)
            .tag("grow_editor")
            .lines(2)
            .height(.grow)
            .wrap_width(screen.wrap_width)
            .focus(true)
            .show(ctx, @src());
    }
};

test "ymui editor: multiline empty leading line keeps row height aligned with caret" {
    const ctx = try context.Context.create(gpa, .{ .reduce_motion = true });
    defer ctx.destroy(gpa);
    var recording: Testing = .init(gpa, Metrics.pixels(.{ .width = 360, .height = 140 }, 1));
    defer recording.deinit();
    var bytes: [128]u8 = undefined;
    var screen: GrowEditorScreen = .{ .buffer = .init(&bytes) };
    try screen.buffer.set("\nabc");
    _ = try recording.settle(ctx, &screen);
    const frame = try renderer.run_frame(ctx, &recording, &screen);
    const text_cmd = try find_text(frame, "abc");
    const caret = frame.extras.caret orelse return error.MissingCaret;
    try testing.expectApproxEqAbs(text_cmd.box.y, caret.box.y, 0.5);
    try testing.expectApproxEqAbs(text_cmd.box.x + text_cmd.box.width, caret.box.x, 1.0);
}

test "ymui editor: caret sits right after typed text on line 1 in grow-height box" {
    for ([_]f32{ 240, 560 }) |width| {
        const ctx = try context.Context.create(gpa, .{ .reduce_motion = true });
        defer ctx.destroy(gpa);
        var recording: Testing = .init(gpa, Metrics.pixels(.{ .width = width, .height = 140 }, 1));
        defer recording.deinit();
        var bytes: [128]u8 = undefined;
        var screen: GrowEditorScreen = .{
            .buffer = .init(&bytes),
            .wrap_width = width - 16,
        };
        _ = try recording.settle(ctx, &screen);
        try recording.write_text("abc");
        _ = try recording.settle(ctx, &screen);
        const frame = try renderer.run_frame(ctx, &recording, &screen);
        const text_cmd = try find_text(frame, "abc");
        const caret = frame.extras.caret orelse return error.MissingCaret;
        try testing.expectApproxEqAbs(text_cmd.box.y, caret.box.y, 0.5);
        try testing.expectApproxEqAbs(text_cmd.box.x + text_cmd.box.width, caret.box.x, 1.0);
        try recording.write_text(" ");
        _ = try recording.settle(ctx, &screen);
        const spaced = try renderer.run_frame(ctx, &recording, &screen);
        const spaced_caret = spaced.extras.caret orelse return error.MissingCaret;
        try testing.expectApproxEqAbs(text_cmd.box.y, spaced_caret.box.y, 0.5);
        try testing.expect(spaced_caret.box.x > caret.box.x);
    }
}
