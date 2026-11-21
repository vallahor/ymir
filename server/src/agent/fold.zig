//! Folds: when the context grows past the trigger, the older messages become one summary note.
//! The summary request sees the folded span as text, each tool result cut to its head and tail.
//! The fold id names the span: FNV-1a 64 of its rendered text, so the same span gives the
//! same id in every run.

const std = @import("std");
const assert = std.debug.assert;
const types = @import("../providers/types.zig");

const Message = types.Message;
const Writer = std.Io.Writer;

/// The fold trigger in tokens when the model's window would allow more. A 1M window's bare
/// trigger (850K) would make every later call read too much.
pub const AT_DEFAULT_MAX: u64 = 180_000;
/// The share of the window where the fold triggers when the window is smaller.
pub const TRIGGER_PERCENT: u64 = 85;
/// The chars of a tool result's head and of its tail in the summary input.
pub const RESULT_CUT_CHARS: usize = 2_000;
/// The most bytes of the rendered span sent to the summary call.
pub const RENDER_BYTES_MAX: usize = 4 * 1024 * 1024;

pub const NOTE_PREFIX = "[ymir summary] The conversation before this point was compacted; this is its summary. " ++
    "Finished work and checks that passed stand: do not redo or rerun them unless you edit a file they cover. " ++
    "Continue the current task.\n\n";

pub const SUMMARY_PROMPT =
    \\Write a handoff note for the agent that continues this work once the conversation above leaves its context.
    \\That agent sees only this note and the newest messages, and it has the same tools. State the task in the
    \\user's words, what is done, the checks that passed, the files changed, what is in progress and the next
    \\steps. Keep exact names, paths, commands and numbers. Write no greeting.
;

/// The context size in tokens where the next request folds first.
pub fn trigger(window: u64) u64 {
    if (window == 0) return AT_DEFAULT_MAX;
    return @min(window * TRIGGER_PERCENT / 100, AT_DEFAULT_MAX);
}

pub fn due(context_tokens: u64, window: u64) bool {
    return context_tokens > trigger(window);
}

/// Where the kept messages start: the newest step (the last assistant message and the results
/// after it) stays. 0: nothing to fold.
pub fn keep_from(messages: []const Message) usize {
    var index = messages.len;
    while (index > 0) {
        index -= 1;
        if (messages[index].role == .assistant) return index;
    }
    return 0;
}

/// FNV-1a 64 of the rendered span.
pub fn fold_id(rendered: []const u8) u64 {
    return std.hash.Fnv1a_64.hash(rendered);
}

/// The fold id as text: "v" and the low 48 bits in 12 hex digits.
pub fn id_text(buffer: *[13]u8, id: u64) []const u8 {
    return std.fmt.bufPrint(buffer, "v{x:0>12}", .{id & 0xffff_ffff_ffff}) catch unreachable;
}

/// Writes `text`, or its first and last RESULT_CUT_CHARS chars with a cut line between them.
/// The cut never splits a UTF-8 sequence.
pub fn write_cut(w: *Writer, text: []const u8) Writer.Error!void {
    if (text.len <= 2 * RESULT_CUT_CHARS) return w.writeAll(text);
    var head = RESULT_CUT_CHARS;
    // A continuation byte is 10xxxxxx: step back to the start of its sequence (at most 3).
    var step: u8 = 0;
    while (step < 3 and head > 0 and text[head] & 0xC0 == 0x80) : (step += 1) head -= 1;
    var tail = text.len - RESULT_CUT_CHARS;
    step = 0;
    while (step < 3 and tail < text.len and text[tail] & 0xC0 == 0x80) : (step += 1) tail += 1;
    try w.writeAll(text[0..head]);
    try w.print("\n[... {d} bytes cut ...]\n", .{tail - head});
    try w.writeAll(text[tail..]);
}

/// The span as plain text, one block per paragraph. `cut`: tool results are cut.
pub fn render(w: *Writer, messages: []const Message, cut: bool) Writer.Error!void {
    for (messages) |message| {
        for (message.blocks) |block| {
            switch (block) {
                .text => |text| try w.print("{t}: {s}\n\n", .{ message.role, text }),
                .thinking, .redacted_thinking, .image => {},
                .tool_call => |call| try w.print("tool call {s} {s}: {s}\n\n", .{ call.id, call.name, call.args_json }),
                .tool_result => |result| {
                    try w.print("tool result {s}{s}:\n", .{ result.call_id, if (result.is_error) " (error)" else "" });
                    for (result.parts) |part| switch (part) {
                        .text => |text| if (cut) try write_cut(w, text) else try w.writeAll(text),
                        .image => try w.writeAll("[image]"),
                    };
                    try w.writeAll("\n\n");
                },
            }
        }
    }
}

const testing = std.testing;

test "agent fold: trigger, kept step, id and the head and tail cut" {
    try testing.expectEqual(AT_DEFAULT_MAX, trigger(1_000_000));
    try testing.expectEqual(@as(u64, 170_000), trigger(200_000));
    try testing.expect(due(180_001, 0));
    try testing.expect(!due(180_000, 0));

    const call = [_]types.Block{.{ .tool_call = .{ .id = "c1", .name = "bash", .args_json = "{}" } }};
    const messages = [_]Message{
        .{ .role = .user, .blocks = &.{.{ .text = "go" }} },
        .{ .role = .assistant, .blocks = &.{.{ .text = "a" }} },
        .{ .role = .assistant, .blocks = &call },
        .{ .role = .user, .blocks = &.{.{ .text = "r" }} },
    };
    try testing.expectEqual(@as(usize, 2), keep_from(&messages));
    try testing.expectEqual(@as(usize, 0), keep_from(messages[0..1]));

    // FNV-1a 64 of "a" is af63dc4c8601ec8c.
    try testing.expectEqual(@as(u64, 0xaf63dc4c8601ec8c), fold_id("a"));
    var id_buffer: [13]u8 = undefined;
    try testing.expectEqualStrings("vdc4c8601ec8c", id_text(&id_buffer, fold_id("a")));

    var big: [5_000]u8 = undefined;
    @memset(&big, 'x');
    big[0] = 'H';
    big[big.len - 1] = 'T';
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try write_cut(&out.writer, &big);
    const cut = out.written();
    try testing.expect(cut[0] == 'H' and cut[cut.len - 1] == 'T');
    try testing.expect(std.mem.find(u8, cut, "[... 1000 bytes cut ...]") != null);
    try testing.expectEqual(@as(usize, 4_000 + "\n[... 1000 bytes cut ...]\n".len), cut.len);
}
