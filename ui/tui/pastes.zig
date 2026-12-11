//! Large pastes in the prompt. The prompt holds a `[Pasted N lines]` token; the store holds the
//! text of the paste until the prompt is sent or discarded. Sending puts the text back.

const std = @import("std");

const assert = std.debug.assert;
const Pastes = @This();

/// A paste of this many lines or more becomes a token.
pub const LINES_MIN = 6;
/// A paste of this many bytes or more becomes a token.
pub const BYTES_MIN = 400;
/// The tokens of one prompt.
pub const ENTRIES_MAX = 16;
/// The bytes of the pastes of one prompt: as much as one paste event keeps.
pub const BYTES_MAX: u32 = 8 << 20;
const LABEL_BYTES_MAX = 48;
const LABEL_START = "[Pasted ";

bytes: std.ArrayList(u8) = .empty,
labels: [ENTRIES_MAX][LABEL_BYTES_MAX]u8 = undefined,
label_lens: [ENTRIES_MAX]u8 = undefined,
/// Where the text of each paste ends in `bytes`; the next one starts there.
ends: [ENTRIES_MAX]u32 = undefined,
count: u8 = 0,

pub fn deinit(pastes: *Pastes, gpa: std.mem.Allocator) void {
    pastes.bytes.deinit(gpa);
    pastes.* = undefined;
}

/// A paste that the prompt shows as a token.
pub fn is_large(text: []const u8) bool {
    if (text.len >= BYTES_MIN) return true;
    return line_count(text) >= LINES_MIN;
}

/// The lines of `text`; a final line break ends the last line, it starts no new one.
pub fn line_count(text: []const u8) u32 {
    if (text.len == 0) return 0;
    const breaks: u32 = @intCast(std.mem.countScalar(u8, text, '\n'));
    return if (text[text.len - 1] == '\n') breaks else breaks + 1;
}

pub fn label(pastes: *const Pastes, index: u32) []const u8 {
    assert(index < pastes.count);
    return pastes.labels[index][0..pastes.label_lens[index]];
}

pub fn body(pastes: *const Pastes, index: u32) []const u8 {
    assert(index < pastes.count);
    const start = if (index == 0) 0 else pastes.ends[index - 1];
    return pastes.bytes.items[start..pastes.ends[index]];
}

/// Keeps `text` and returns its token; null when the store is full.
pub fn add(
    pastes: *Pastes,
    gpa: std.mem.Allocator,
    text: []const u8,
) error{OutOfMemory}!?[]const u8 {
    if (pastes.count == ENTRIES_MAX) return null;
    if (text.len > BYTES_MAX - pastes.bytes.items.len) return null;
    const index = pastes.count;
    const lines = line_count(text);
    var buffer: [LABEL_BYTES_MAX]u8 = undefined;
    const plain = std.mem.print(&buffer, LABEL_START ++ "{d} {s}]", .{
        lines,
        if (lines == 1) "line" else "lines",
    }) catch unreachable;
    // Two pastes of the same length get two tokens: the second one has its number.
    const taken = for (0..index) |at| {
        if (std.mem.eql(u8, pastes.label(@intCast(at)), plain)) break true;
    } else false;
    const shown = if (taken)
        std.mem.print(&pastes.labels[index], LABEL_START ++ "{d} {s} #{d}]", .{
            lines,
            if (lines == 1) "line" else "lines",
            index + 1,
        }) catch unreachable
    else
        plain;
    if (!taken) @memcpy(pastes.labels[index][0..plain.len], plain);
    try pastes.bytes.appendSlice(gpa, text);
    pastes.label_lens[index] = @intCast(shown.len);
    pastes.ends[index] = @intCast(pastes.bytes.items.len);
    pastes.count += 1;
    return pastes.label(index);
}

/// Forgets the pastes: the prompt was sent or discarded.
pub fn clear(pastes: *Pastes, gpa: std.mem.Allocator) void {
    pastes.bytes.clearAndFree(gpa);
    pastes.count = 0;
}

/// A token of the store in a prompt: its byte range and its paste.
pub const Token = struct { start: u32, end: u32, index: u8 };

/// The token that ends at `at` in `text`.
pub fn token_before(pastes: *const Pastes, text: []const u8, at: u32) ?Token {
    for (0..pastes.count) |index| {
        const shown = pastes.label(@intCast(index));
        if (std.mem.endsWith(u8, text[0..at], shown)) {
            const start = at - @as(u32, @intCast(shown.len));
            return .{ .start = start, .end = at, .index = @intCast(index) };
        }
    }
    return null;
}

/// The token that starts at `at` in `text`.
pub fn token_after(pastes: *const Pastes, text: []const u8, at: u32) ?Token {
    for (0..pastes.count) |index| {
        const shown = pastes.label(@intCast(index));
        if (std.mem.startsWith(u8, text[at..], shown)) {
            const end = at + @as(u32, @intCast(shown.len));
            return .{ .start = at, .end = end, .index = @intCast(index) };
        }
    }
    return null;
}

/// `text` with each token of the store replaced by its paste.
pub fn expand(
    pastes: *const Pastes,
    arena: std.mem.Allocator,
    text: []const u8,
) error{OutOfMemory}![]const u8 {
    if (pastes.count == 0) return text;
    var out: std.ArrayList(u8) = .empty;
    var at: u32 = 0;
    var copied: u32 = 0;
    for (0..text.len) |_| {
        const found = std.mem.findPos(u8, text, at, LABEL_START) orelse break;
        at = @intCast(found);
        const token = pastes.token_after(text, at) orelse {
            at += 1;
            continue;
        };
        try out.appendSlice(arena, text[copied..token.start]);
        try out.appendSlice(arena, pastes.body(token.index));
        at = token.end;
        copied = token.end;
    }
    try out.appendSlice(arena, text[copied..]);
    return out.items;
}

const testing = std.testing;

test "tui pastes: the size of a large paste, tokens, and the text back" {
    try testing.expect(!is_large("a\nb\nc\nd\ne\n"));
    try testing.expect(is_large("a\nb\nc\nd\ne\nf"));
    try testing.expect(is_large(&@as([BYTES_MIN]u8, @splat('x'))));
    try testing.expectEqual(5, line_count("a\nb\nc\nd\ne\n"));
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var pastes: Pastes = .{};
    defer pastes.deinit(testing.allocator);
    const first = (try pastes.add(testing.allocator, "1\n2\n3\n4\n5\n6")).?;
    try testing.expectEqualStrings("[Pasted 6 lines]", first);
    const second = (try pastes.add(testing.allocator, "a\nb\nc\nd\ne\nf\n")).?;
    try testing.expectEqualStrings("[Pasted 6 lines #2]", second);
    const prompt = "see [Pasted 6 lines] and [Pasted 6 lines #2]; [Pasted 7 lines]";
    try testing.expectEqualStrings(
        "see 1\n2\n3\n4\n5\n6 and a\nb\nc\nd\ne\nf\n; [Pasted 7 lines]",
        try pastes.expand(arena, prompt),
    );
    const token: Token = .{ .start = 4, .end = 20, .index = 0 };
    try testing.expectEqual(token, pastes.token_before(prompt, 20).?);
    try testing.expectEqual(token, pastes.token_after(prompt, 4).?);
    try testing.expectEqual(null, pastes.token_before(prompt, 19));
    pastes.clear(testing.allocator);
    try testing.expectEqualStrings(prompt, try pastes.expand(arena, prompt));
}

test "tui pastes: the store refuses a paste when it is full" {
    var pastes: Pastes = .{};
    defer pastes.deinit(testing.allocator);
    const six = "1\n2\n3\n4\n5\n6";
    for (0..ENTRIES_MAX) |_| try testing.expect(try pastes.add(testing.allocator, six) != null);
    try testing.expectEqual(null, try pastes.add(testing.allocator, six));
    try testing.expectEqualStrings("[Pasted 6 lines #16]", pastes.label(ENTRIES_MAX - 1));
}
