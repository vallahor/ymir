//! JSON-RPC framing of the Language Server Protocol: each message is a `Content-Length` header,
//! an empty line and a JSON body (LSP specification 3.17, "Base Protocol"). `Inbox` collects
//! the bytes a server wrote and gives one whole body at a time.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

/// The longest header block a server may send.
pub const HEADER_BYTES_MAX: u32 = 1024;
/// The largest body taken from a server; a larger one ends the session.
pub const BODY_BYTES_MAX: u32 = 16 << 20;
/// The most bytes the inbox holds: one largest message and its header.
pub const INBOX_BYTES_MAX: u32 = BODY_BYTES_MAX + HEADER_BYTES_MAX;

const LENGTH_FIELD = "content-length:";
const SEPARATOR = "\r\n\r\n";

pub const FrameError = error{ BadHeader, TooLarge };

/// One message as bytes to send: its header, then the body.
pub fn frame(arena: Allocator, body: []const u8) Allocator.Error![]const u8 {
    assert(body.len <= BODY_BYTES_MAX);
    return arena.print("Content-Length: {d}\r\n\r\n{s}", .{ body.len, body });
}

/// The bytes read from a server that do not make a whole message yet.
pub const Inbox = struct {
    data: std.ArrayList(u8) = .empty,

    pub fn deinit(inbox: *Inbox, gpa: Allocator) void {
        inbox.data.deinit(gpa);
    }

    pub fn clear(inbox: *Inbox) void {
        inbox.data.clearRetainingCapacity();
    }

    /// Adds bytes a server wrote; error.TooLarge past INBOX_BYTES_MAX.
    pub fn push(
        inbox: *Inbox,
        gpa: Allocator,
        bytes: []const u8,
    ) (Allocator.Error || FrameError)!void {
        if (inbox.data.items.len + bytes.len > INBOX_BYTES_MAX) return error.TooLarge;
        try inbox.data.appendSlice(gpa, bytes);
    }

    /// The next whole body, copied into `arena` and taken out of the inbox; null: more bytes
    /// are needed.
    pub fn next(inbox: *Inbox, arena: Allocator) (Allocator.Error || FrameError)!?[]const u8 {
        const data = inbox.data.items;
        const end = std.mem.find(u8, data, SEPARATOR) orelse {
            if (data.len > HEADER_BYTES_MAX) return error.BadHeader;
            return null;
        };
        if (end > HEADER_BYTES_MAX) return error.BadHeader;
        const length = try content_length(data[0..end]);
        if (length > BODY_BYTES_MAX) return error.TooLarge;
        const start = end + SEPARATOR.len;
        if (data.len - start < length) return null;
        const body = try arena.dupe(u8, data[start..][0..length]);
        const rest = data.len - start - length;
        @memmove(data[0..rest], data[start + length ..]);
        inbox.data.shrinkRetainingCapacity(rest);
        return body;
    }
};

/// The value of the Content-Length field of a header block; other fields are ignored.
fn content_length(header: []const u8) FrameError!u32 {
    var lines = std.mem.splitSequence(u8, header, "\r\n");
    while (lines.next()) |line| {
        if (line.len < LENGTH_FIELD.len) continue;
        if (!std.ascii.eqlIgnoreCase(line[0..LENGTH_FIELD.len], LENGTH_FIELD)) continue;
        const text = std.mem.trim(u8, line[LENGTH_FIELD.len..], " \t");
        return std.fmt.parseInt(u32, text, 10) catch error.BadHeader;
    }
    return error.BadHeader;
}

const testing = std.testing;

test "lsp rpc: a frame round-trips, split and joined messages, and bad headers" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var inbox: Inbox = .{};
    defer inbox.deinit(testing.allocator);
    const one = try frame(arena, "{\"id\":1}");
    try testing.expectEqualStrings("Content-Length: 8\r\n\r\n{\"id\":1}", one);
    // A message split over two reads comes out once it is whole.
    try inbox.push(testing.allocator, one[0..10]);
    try testing.expectEqual(@as(?[]const u8, null), try inbox.next(arena));
    try inbox.push(testing.allocator, one[10..]);
    try testing.expectEqualStrings("{\"id\":1}", (try inbox.next(arena)).?);
    // Two messages in one read, with another header field and a lower-case name.
    try inbox.push(
        testing.allocator,
        "content-length: 2\r\nContent-Type: x\r\n\r\n[]Content-Length: 4\r\n\r\nnull",
    );
    try testing.expectEqualStrings("[]", (try inbox.next(arena)).?);
    try testing.expectEqualStrings("null", (try inbox.next(arena)).?);
    try testing.expectEqual(@as(usize, 0), inbox.data.items.len);
    // No length field is a bad header.
    try inbox.push(testing.allocator, "X: 1\r\n\r\n{}");
    try testing.expectError(error.BadHeader, inbox.next(arena));
    inbox.clear();
    // A length over the bound is refused before its body arrives.
    try inbox.push(testing.allocator, "Content-Length: 99999999\r\n\r\n");
    try testing.expectError(error.TooLarge, inbox.next(arena));
}
