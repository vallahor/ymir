//! JSON lines framing: one message per line, for every wire (clients, host, runners, tests).
//!
//! Lines split only on LF; a CR before the LF is dropped; U+2028 and U+2029 are text, never line
//! ends. An input line longer than its limit is reported once and dropped up to its LF, so the
//! next line reads again. Output goes through an `Outbox` with a byte limit; a message that does
//! not fit tells the caller to drop or resync, never to grow without a bound.

const std = @import("std");
const assert = std.debug.assert;

/// The most bytes of one message line, without its line end.
pub const MESSAGE_BYTES_MAX: u32 = 4 * 1024 * 1024;
/// The most bytes queued for one receiver; past it the sender resyncs the receiver.
pub const OUTPUT_BYTES_MAX: u32 = 8 * 1024 * 1024;

pub const Status = enum {
    /// `line` holds a message.
    line,
    /// Feed more bytes.
    more,
    /// A line passed the limit; it is dropped.
    too_long,
};

pub const Next = struct {
    status: Status,
    line: []const u8 = "",
};

/// The first buffer of a `LineReader`: most messages fit, so a reader seldom grows.
pub const READER_BYTES_INITIAL: u32 = 64 * 1024;

/// Splits a byte stream into lines. The buffer starts at `READER_BYTES_INITIAL` and doubles
/// while a line does not fit, up to limit + 2 bytes (the line, a CR and the LF). A new reader
/// does not take the whole limit at once: a connection that sends small lines costs one small
/// buffer, and the steady state does not allocate.
pub const LineReader = struct {
    buffer: []u8,
    /// Bytes of `buffer` that hold data.
    end: u32 = 0,
    /// Bytes of `buffer` already returned or dropped.
    start: u32 = 0,
    /// Bytes of `buffer` known to hold no LF.
    scanned: u32 = 0,
    /// The most bytes of a line, without its line end.
    limit: u32,
    /// In a line that passed the limit.
    skipping: bool = false,

    pub fn init(gpa: std.mem.Allocator, limit: u32) std.mem.Allocator.Error!LineReader {
        assert(limit > 0);
        assert(limit <= MESSAGE_BYTES_MAX);
        return .{ .buffer = try gpa.alloc(
            u8,
            @min(limit + 2, READER_BYTES_INITIAL),
        ), .limit = limit };
    }

    pub fn deinit(reader: *LineReader, gpa: std.mem.Allocator) void {
        gpa.free(reader.buffer);
        reader.* = undefined;
    }

    /// Drops the bytes held and keeps the buffer, for the next stream.
    pub fn reset(reader: *LineReader) void {
        reader.* = .{ .buffer = reader.buffer, .limit = reader.limit };
    }

    /// The free space to read transport bytes into; then call `commit`. Lines returned before
    /// are no longer valid. Never empty after `next` returned `.more`.
    pub fn writable(reader: *LineReader, gpa: std.mem.Allocator) std.mem.Allocator.Error![]u8 {
        if (reader.start > 0) {
            const pending = reader.end - reader.start;
            @memmove(reader.buffer[0..pending], reader.buffer[reader.start..reader.end]);
            reader.scanned -= reader.start;
            reader.end = pending;
            reader.start = 0;
        }
        const size_max = reader.limit + 2;
        if (reader.end == reader.buffer.len and reader.buffer.len < size_max) {
            const size = @min(size_max, reader.buffer.len * 2);
            reader.buffer = try gpa.realloc(reader.buffer, size);
        }
        return reader.buffer[reader.end..];
    }

    pub fn commit(reader: *LineReader, count: usize) void {
        assert(count <= reader.buffer.len - reader.end);
        reader.end += @intCast(count);
    }

    /// Copies as many of `bytes` as fit (the buffer grows up to its limit) and returns the
    /// count. Call `next` until `.more` before the next feed.
    pub fn feed(
        reader: *LineReader,
        gpa: std.mem.Allocator,
        bytes: []const u8,
    ) std.mem.Allocator.Error!usize {
        var count: usize = 0;
        // Each pass fills the buffer or doubles it; 32 doublings pass any u32 limit.
        var pass: u32 = 0;
        while (count < bytes.len and pass < 32) : (pass += 1) {
            const free = try reader.writable(gpa);
            if (free.len == 0) break;
            const take = @min(free.len, bytes.len - count);
            @memcpy(free[0..take], bytes[count..][0..take]);
            reader.commit(take);
            count += take;
        }
        return count;
    }

    /// The next line, borrowed until the next `writable` or `feed`. Empty lines are skipped.
    pub fn next(reader: *LineReader) Next {
        // Each pass consumes one line end, so the buffer length bounds the loop.
        var pass: usize = 0;
        while (pass <= reader.buffer.len) : (pass += 1) {
            const window = reader.buffer[reader.scanned..reader.end];
            const found = std.mem.findScalar(u8, window, '\n') orelse {
                reader.scanned = reader.end;
                if (reader.skipping) {
                    reader.start = reader.end;
                    return .{ .status = .more };
                }
                // One byte more than the limit may be the CR of a CRLF.
                if (reader.end - reader.start > reader.limit + 1) {
                    reader.skipping = true;
                    reader.start = reader.end;
                    return .{ .status = .too_long };
                }
                return .{ .status = .more };
            };
            const line_feed: u32 = reader.scanned + @as(u32, @intCast(found));
            var line_end = line_feed;
            if (line_end > reader.start and reader.buffer[line_end - 1] == '\r') line_end -= 1;
            const line_start = reader.start;
            reader.start = line_feed + 1;
            reader.scanned = reader.start;
            if (reader.skipping) {
                reader.skipping = false;
                continue;
            }
            if (line_end - line_start > reader.limit) return .{ .status = .too_long };
            if (line_end == line_start) continue;
            return .{ .status = .line, .line = reader.buffer[line_start..line_end] };
        }
        unreachable;
    }
};

pub const PushError = error{ MessageTooLarge, OutputFull } || std.mem.Allocator.Error;

/// The bytes queued for one receiver, at most `limit`, line ends included.
pub const Outbox = struct {
    bytes: std.ArrayList(u8) = .empty,
    /// Bytes at the front already sent.
    head: u32 = 0,
    limit: u32,

    pub fn init(limit: u32) Outbox {
        assert(limit > 0);
        return .{ .limit = limit };
    }

    pub fn deinit(outbox: *Outbox, gpa: std.mem.Allocator) void {
        outbox.bytes.deinit(gpa);
        outbox.* = undefined;
    }

    /// Drops the queued bytes and keeps the buffer, for the next receiver.
    pub fn reset(outbox: *Outbox) void {
        outbox.bytes.clearRetainingCapacity();
        outbox.head = 0;
    }

    /// Bytes queued and not sent.
    pub fn pending_bytes(outbox: *const Outbox) u32 {
        return @as(u32, @intCast(outbox.bytes.items.len)) - outbox.head;
    }

    /// Queues one message and its LF. `error.OutputFull` leaves the queue unchanged, so the
    /// caller can resync the receiver.
    pub fn push(outbox: *Outbox, gpa: std.mem.Allocator, message: []const u8) PushError!void {
        assert(message.len > 0);
        assert(std.mem.findScalar(u8, message, '\n') == null);
        if (message.len > MESSAGE_BYTES_MAX) return error.MessageTooLarge;
        const size: u32 = @intCast(message.len + 1);
        if (size > outbox.limit - outbox.pending_bytes()) return error.OutputFull;
        if (outbox.head > 0 and outbox.bytes.items.len + size > outbox.bytes.capacity)
            outbox.compact();
        try outbox.bytes.ensureUnusedCapacity(gpa, size);
        outbox.bytes.appendSliceAssumeCapacity(message);
        outbox.bytes.appendAssumeCapacity('\n');
    }

    /// The queued bytes to send.
    pub fn pending(outbox: *const Outbox) []const u8 {
        return outbox.bytes.items[outbox.head..];
    }

    /// Marks `count` queued bytes as sent.
    pub fn consume(outbox: *Outbox, count: usize) void {
        assert(count <= outbox.pending_bytes());
        outbox.head += @intCast(count);
        if (outbox.head == outbox.bytes.items.len) {
            outbox.bytes.clearRetainingCapacity();
            outbox.head = 0;
        }
    }

    fn compact(outbox: *Outbox) void {
        const rest = outbox.bytes.items[outbox.head..];
        @memmove(outbox.bytes.items[0..rest.len], rest);
        outbox.bytes.shrinkRetainingCapacity(rest.len);
        outbox.head = 0;
    }
};

const testing = std.testing;

/// Reads all lines of `parts` (fed in order) and joins them as `line|` or `!|` for a long line.
fn read_parts(reader: *LineReader, parts: []const []const u8, out: *std.ArrayList(u8)) !void {
    for (parts) |part| {
        var rest = part;
        // The first feed may be empty. After each drain, the next feed consumes input.
        while (true) {
            rest = rest[try reader.feed(testing.allocator, rest)..];
            // Each result before .more consumes buffered bytes.
            while (true) {
                const result = reader.next();
                switch (result.status) {
                    .line => {
                        try out.appendSlice(testing.allocator, result.line);
                        try out.append(testing.allocator, '|');
                    },
                    .too_long => try out.appendSlice(testing.allocator, "!|"),
                    .more => break,
                }
            }
            if (rest.len == 0) break;
        }
    }
}

test "frame: split at every offset" {
    const xs: [20]u8 = @splat('x');
    const ys: [17]u8 = @splat('y');
    const zs: [18]u8 = @splat('z');
    const input = "{\"a\":1}\r\n\n\n{\"b\":\"\u{2028}\"}\nshort\n" ++ xs ++ "\r\n" ++
        ys ++ "\r\n" ++ zs ++ "\nlast\r\n";
    const expected = "{\"a\":1}|{\"b\":\"\u{2028}\"}|short|!|" ++ ys ++ "|!|last|";
    var reader: LineReader = try .init(testing.allocator, 17);
    defer reader.deinit(testing.allocator);
    for (0..input.len + 1) |split| {
        for (split..input.len + 1) |split_two| {
            reader.start = 0;
            reader.end = 0;
            reader.scanned = 0;
            reader.skipping = false;
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(testing.allocator);
            try read_parts(
                &reader,
                &.{ input[0..split], input[split..split_two], input[split_two..] },
                &out,
            );
            try testing.expectEqualStrings(expected, out.items);
        }
    }
}

test "frame: byte by byte, and a line without LF waits" {
    var reader: LineReader = try .init(testing.allocator, 8);
    defer reader.deinit(testing.allocator);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    const input = "12345678\n123456789\nab";
    for (0..input.len) |index| try read_parts(&reader, &.{input[index .. index + 1]}, &out);
    try testing.expectEqualStrings("12345678|!|", out.items);
    try read_parts(&reader, &.{"\n"}, &out);
    try testing.expectEqualStrings("12345678|!|ab|", out.items);
}

test "frame: message limit" {
    var reader: LineReader = try .init(testing.allocator, MESSAGE_BYTES_MAX);
    defer reader.deinit(testing.allocator);
    const big = try testing.allocator.alloc(u8, MESSAGE_BYTES_MAX + 2);
    defer testing.allocator.free(big);
    @memset(big, 'a');
    big[MESSAGE_BYTES_MAX] = '\r';
    big[MESSAGE_BYTES_MAX + 1] = '\n';
    // A new reader holds a small buffer; it grows to the limit for a long line.
    try testing.expectEqual(@as(usize, READER_BYTES_INITIAL), reader.buffer.len);
    try testing.expectEqual(big.len, try reader.feed(testing.allocator, big));
    try testing.expectEqual(@as(usize, MESSAGE_BYTES_MAX + 2), reader.buffer.len);
    const at_limit = reader.next();
    try testing.expectEqual(Status.line, at_limit.status);
    try testing.expectEqual(@as(usize, MESSAGE_BYTES_MAX), at_limit.line.len);
    big[MESSAGE_BYTES_MAX] = 'a';
    try testing.expectEqual(big.len, try reader.feed(testing.allocator, big));
    try testing.expectEqual(Status.too_long, reader.next().status);
    try testing.expectEqual(Status.more, reader.next().status);
}

test "frame: the 8,388,608-byte output limit" {
    try testing.expectEqual(@as(u32, 8_388_608), OUTPUT_BYTES_MAX);
    var outbox: Outbox = .init(OUTPUT_BYTES_MAX);
    defer outbox.deinit(testing.allocator);
    const too_large = try testing.allocator.alloc(u8, MESSAGE_BYTES_MAX + 1);
    defer testing.allocator.free(too_large);
    @memset(too_large, 'm');
    try testing.expectError(error.MessageTooLarge, outbox.push(testing.allocator, too_large));
    try testing.expectEqual(@as(u32, 0), outbox.pending_bytes());
    // Two messages of MESSAGE_BYTES_MAX - 1 bytes and their LFs fill the limit exactly.
    const message = too_large[0 .. MESSAGE_BYTES_MAX - 1];
    try outbox.push(testing.allocator, message);
    try outbox.push(testing.allocator, message);
    try testing.expectEqual(OUTPUT_BYTES_MAX, outbox.pending_bytes());
    try testing.expectError(error.OutputFull, outbox.push(testing.allocator, "x"));
    try testing.expectEqual(OUTPUT_BYTES_MAX, outbox.pending_bytes());
    outbox.consume(1);
    try testing.expectError(error.OutputFull, outbox.push(testing.allocator, "x"));
    outbox.consume(1);
    try outbox.push(testing.allocator, "x");
    try testing.expectEqual(OUTPUT_BYTES_MAX, outbox.pending_bytes());
    try testing.expectEqualStrings("x\n", outbox.pending()[outbox.pending_bytes() - 2 ..]);
    outbox.consume(outbox.pending_bytes());
    try testing.expectEqual(@as(u32, 0), outbox.pending_bytes());
}
