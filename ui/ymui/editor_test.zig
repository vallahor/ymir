const std = @import("std");
const context = @import("context.zig");
const editor = @import("editor.zig");
const command = @import("command.zig");
const renderer = @import("renderer.zig");
const Metrics = @import("metrics.zig").Metrics;
const TextBuffer = @import("text_input.zig").TextBuffer;
const Testing = @import("testing.zig").Testing;

const testing = std.testing;
const gpa = testing.allocator;

const Screen = struct {
    source: TextBuffer,
    query: TextBuffer,
    result: editor.Result = undefined,
    disabled: bool = false,
    invalid_span: bool = false,

    pub fn run(screen: *Screen, ctx: *context.Context) editor.Error!void {
        var spans: [1]editor.CodeSpan = undefined;
        const count: usize = if (std.mem.startsWith(u8, screen.source.text(), "let")) 1 else 0;
        spans[0] = .{ .start = 0, .end = if (screen.invalid_span) 500 else 3, .role = .keyword };
        screen.result = try editor.editor(ctx, @src(), &screen.source, &screen.query, .{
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
        try testing.expectEqual(editor.Match{ .start = 4, .end = 7 }, screen.result.match.?);
        try testing.expectEqual(7, screen.result.input.caret);
        const frame = try renderer.run_frame(ctx, &recording, &screen);
        try expect_code_layout(frame);
        const plain = try find_text(frame, "let");

        try recording.click_tag(ctx, "next");
        _ = try recording.settle(ctx, &screen);
        try testing.expectEqual(editor.Match{ .start = 19, .end = 22 }, screen.result.match.?);
        try recording.press_key(.enter, .none);
        _ = try recording.settle(ctx, &screen);
        try testing.expectEqual(editor.Match{ .start = 4, .end = 7 }, screen.result.match.?);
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
    const number = try find_text(frame, "1");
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
