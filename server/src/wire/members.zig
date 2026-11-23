//! The top-level members of one JSON object, found without decoding their values.
//!
//! Routing reads a few small members (`method`, `id`, `session`); a large value (a prompt, a
//! snapshot) goes on as the bytes that came, so a forwarded message costs no parse tree and no
//! second encoding. The values are validated as they are skipped.

const std = @import("std");
const assert = std.debug.assert;
const scan = @import("scan.zig");

pub const Member = struct {
    /// The key as it came, quotes included.
    key: []const u8,
    /// The value's JSON text as it came.
    value: []const u8,
    kind: scan.Kind,
    /// The key holds escapes, so its text differs from its bytes.
    escaped: bool,

    /// The key's bytes between the quotes.
    pub fn key_inner(member: Member) []const u8 {
        return member.key[1 .. member.key.len - 1];
    }
};

pub const Error = scan.Error || error{ NotAnObject, TooManyMembers, TrailingData };

/// The members of the JSON object `text`, written to `out`. The text must be one object and
/// nothing else but whitespace. More members than `out` holds is `error.TooManyMembers`.
pub fn members(text: []const u8, out: []Member) Error![]Member {
    var index = scan.skip_whitespace(text, 0);
    if (index >= text.len or text[index] != '{') return error.NotAnObject;
    index = scan.skip_whitespace(text, index + 1);
    var count: usize = 0;
    if (index < text.len and text[index] == '}') {
        index += 1;
    } else {
        // Each member takes at least one byte, so the text length bounds the loop.
        while (count <= text.len) {
            if (index >= text.len or text[index] != '"') return error.SyntaxError;
            const key = try scan.string_end(text, index);
            const key_text = text[index..key.end];
            index = scan.skip_whitespace(text, key.end);
            if (index >= text.len or text[index] != ':') return error.SyntaxError;
            index = scan.skip_whitespace(text, index + 1);
            if (index >= text.len) return error.SyntaxError;
            const kind = scan.kind_of(text[index]) orelse return error.SyntaxError;
            const end = try scan.value_end(text, index);
            if (count == out.len) return error.TooManyMembers;
            out[count] = .{
                .key = key_text,
                .value = text[index..end],
                .kind = kind,
                .escaped = key.escaped,
            };
            count += 1;
            index = scan.skip_whitespace(text, end);
            if (index >= text.len) return error.SyntaxError;
            const separator = text[index];
            index += 1;
            if (separator == '}') break;
            if (separator != ',') return error.SyntaxError;
            index = scan.skip_whitespace(text, index);
        }
    }
    if (scan.skip_whitespace(text, index) != text.len) return error.TrailingData;
    return out[0..count];
}

/// The most bytes of an escaped key that `find` compares; a longer one matches no name.
const NAME_BYTES_MAX: u32 = 256;

/// The last member named `name` (a repeated key keeps its last value, as a decode does).
pub fn find(list: []const Member, name: []const u8) ?Member {
    var index = list.len;
    while (index > 0) {
        index -= 1;
        if (name_equals(list[index], name)) return list[index];
    }
    return null;
}

fn name_equals(member: Member, name: []const u8) bool {
    const inner = member.key_inner();
    if (!member.escaped) return std.mem.eql(u8, inner, name);
    if (inner.len > NAME_BYTES_MAX) return false;
    var buffer: [NAME_BYTES_MAX]u8 = undefined;
    const count = scan.unescape(inner, buffer[0..inner.len]);
    return std.mem.eql(u8, buffer[0..count], name);
}

/// A string member's text. A string with escapes is unescaped into the arena; one without is a
/// view of the message.
pub fn string(member: Member, arena: std.mem.Allocator) error{ WrongKind, OutOfMemory }![]const u8 {
    if (member.kind != .string) return error.WrongKind;
    const inner = member.value[1 .. member.value.len - 1];
    if (std.mem.findScalar(u8, inner, '\\') == null) return inner;
    const out = try arena.alloc(u8, inner.len);
    return out[0..scan.unescape(inner, out)];
}

/// An integer member's value.
pub fn integer(member: Member) error{ WrongKind, OutOfRange }!i64 {
    if (member.kind != .number) return error.WrongKind;
    return std.fmt.parseInt(i64, member.value, 10) catch |err| switch (err) {
        error.Overflow => error.OutOfRange,
        error.InvalidCharacter => error.WrongKind,
    };
}

/// Writes the members as object members (`"key":value`, comma separated) as they came, without
/// the ones named in `drop`. Returns whether it wrote any.
pub fn write_members(
    w: *std.Io.Writer,
    list: []const Member,
    drop: []const []const u8,
) std.Io.Writer.Error!bool {
    var wrote = false;
    for (list) |member| {
        const dropped = for (drop) |name| {
            if (name_equals(member, name)) break true;
        } else false;
        if (dropped) continue;
        if (wrote) try w.writeByte(',');
        try w.writeAll(member.key);
        try w.writeByte(':');
        try w.writeAll(member.value);
        wrote = true;
    }
    return wrote;
}

const testing = std.testing;

test "members: find, read and forward" {
    const line =
        \\ {"jsonrpc":"2.0","id":7,"method":"turn/start","params":{"input":{"text":"a\nb"}},"m\u0065thod":"x","n":"\"q\""}
    ;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buffer: [8]Member = undefined;
    const list = try members(line, &buffer);
    try testing.expectEqual(@as(usize, 6), list.len);
    try testing.expectEqual(@as(i64, 7), try integer(find(list, "id").?));
    try testing.expectEqualStrings("x", try string(find(list, "method").?, arena));
    try testing.expectEqual(scan.Kind.object, find(list, "params").?.kind);
    try testing.expectEqualStrings(
        "{\"input\":{\"text\":\"a\\nb\"}}",
        find(list, "params").?.value,
    );
    try testing.expect(find(list, "nope") == null);
    try testing.expectError(error.WrongKind, integer(find(list, "params").?));
    const quoted = try string(find(list, "n").?, arena);
    try testing.expectEqualStrings("\"q\"", quoted);

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try testing.expect(try write_members(&out.writer, list, &.{ "method", "jsonrpc", "n" }));
    try testing.expectEqualStrings(
        \\"id":7,"params":{"input":{"text":"a\nb"}}
    , out.written());
}

test "members: errors" {
    var buffer: [2]Member = undefined;
    try testing.expectError(error.NotAnObject, members("[1]", &buffer));
    try testing.expectError(error.SyntaxError, members("{\"a\":}", &buffer));
    try testing.expectError(error.SyntaxError, members("{\"a\":1", &buffer));
    try testing.expectError(error.TrailingData, members("{} {}", &buffer));
    try testing.expectError(error.TooManyMembers, members("{\"a\":1,\"b\":2,\"c\":3}", &buffer));
    try testing.expectEqual(@as(usize, 0), (try members(" { } ", &buffer)).len);
}
