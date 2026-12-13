//! The stream framer: provider bytes in, complete frames out. SSE (LF or CRLF lines, `data:`
//! fields joined with a line feed, a blank line ends a frame) and NDJSON (one frame per
//! non-empty line). Every buffer has a limit.

const Framer = @This();

const std = @import("std");
const assert = std.debug.assert;

framing: Framing,
/// Bytes not yet split into lines; `position` is the first unread byte.
input: std.ArrayList(u8) = .empty,
position: u32 = 0,
/// First byte in `input` not yet scanned for a line feed (`position <= scan_pos <= input.len`).
scan_pos: u32 = 0,
/// The data of the frame being assembled (SSE) or the last frame given out.
data: std.ArrayList(u8) = .empty,
has_data: bool = false,
total: u64 = 0,
ended: bool = false,
pub const Framing = enum { sse, ndjson };

/// The most bytes of one frame (a Responses item with its encrypted reasoning fits).
pub const FRAME_BYTES_MAX: u32 = 8 * 1024 * 1024;
/// The most bytes of one stream.
pub const STREAM_BYTES_MAX: u64 = 256 * 1024 * 1024;

pub const Error = error{ FrameTooLarge, StreamTooLarge } || std.mem.Allocator.Error;

pub fn init(framing: Framing) Framer {
    return .{ .framing = framing };
}

pub fn deinit(framer: *Framer, gpa: std.mem.Allocator) void {
    framer.input.deinit(gpa);
    framer.data.deinit(gpa);
    framer.* = undefined;
}

/// Adds bytes from the transport. Frames come out of `next`.
pub fn push(framer: *Framer, gpa: std.mem.Allocator, bytes: []const u8) Error!void {
    assert(!framer.ended);
    if (bytes.len > STREAM_BYTES_MAX - framer.total) return error.StreamTooLarge;
    framer.total += bytes.len;
    // Drop the bytes already read before the buffer grows.
    if (framer.position > 0) {
        const rest = framer.input.items[framer.position..];
        @memmove(framer.input.items[0..rest.len], rest);
        framer.input.shrinkRetainingCapacity(rest.len);
        assert(framer.scan_pos >= framer.position);
        framer.scan_pos -= framer.position;
        framer.position = 0;
    }
    if (framer.input.items.len + bytes.len > FRAME_BYTES_MAX + 2) {
        // Bytes in `input[position..scan_pos]` already contain no newline.
        if (std.mem.findScalar(u8, framer.input.items[framer.scan_pos..], '\n') == null and
            std.mem.findScalar(u8, bytes, '\n') == null) return error.FrameTooLarge;
    }
    try framer.input.appendSlice(gpa, bytes);
}
/// an unfinished SSE frame comes out as a frame.
pub fn end(framer: *Framer) void {
    framer.ended = true;
}

/// The next complete frame, valid until the next call of `next`, `push` or `deinit`.
pub fn next(framer: *Framer, gpa: std.mem.Allocator) Error!?[]const u8 {
    // Each pass consumes one line; the input length bounds the loop.
    var pass: usize = 0;
    while (pass <= framer.input.items.len + 1) : (pass += 1) {
        assert(framer.scan_pos >= framer.position);
        assert(framer.scan_pos <= framer.input.items.len);
        const rest = framer.input.items[framer.position..];
        const unscanned = framer.input.items[framer.scan_pos..];
        const newline_rel = std.mem.findScalar(u8, unscanned, '\n');
        var line: []const u8 = undefined;
        if (newline_rel) |rel| {
            const at: usize = @as(usize, framer.scan_pos) + rel;
            line = framer.input.items[framer.position..at];
            framer.position = @intCast(at + 1);
            framer.scan_pos = framer.position;
        } else if (framer.ended and rest.len > 0) {
            line = rest;
            framer.position += @intCast(rest.len);
            framer.scan_pos = framer.position;
        } else {
            framer.scan_pos = @intCast(framer.input.items.len);
            if (framer.ended and framer.framing == .sse and framer.has_data) {
                framer.has_data = false;
                return framer.data.items;
            }
            return null;
        }
        if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
        if (line.len > FRAME_BYTES_MAX) return error.FrameTooLarge;
        switch (framer.framing) {
            .ndjson => {
                if (std.mem.trim(u8, line, " \t").len == 0) continue;
                framer.data.clearRetainingCapacity();
                try framer.data.appendSlice(gpa, line);
                return framer.data.items;
            },
            .sse => {
                if (line.len == 0) {
                    if (!framer.has_data) continue;
                    framer.has_data = false;
                    return framer.data.items;
                }
                if (!std.mem.startsWith(u8, line, "data:")) continue;
                var value = line[5..];
                if (value.len > 0 and value[0] == ' ') value = value[1..];
                if (!framer.has_data) {
                    framer.data.clearRetainingCapacity();
                    framer.has_data = true;
                } else try framer.data.append(gpa, '\n');
                if (framer.data.items.len + value.len > FRAME_BYTES_MAX) return error.FrameTooLarge;
                try framer.data.appendSlice(gpa, value);
            },
        }
    }
    unreachable;
}

const testing = std.testing;

fn collect(framer: *Framer, out: *std.ArrayList(u8)) !void {
    while (try framer.next(testing.allocator)) |frame| {
        try out.appendSlice(testing.allocator, frame);
        try out.append(testing.allocator, '|');
    }
}

test "providers sse: frames from LF, CRLF and split input" {
    const text = "event: a\ndata: {\"x\":1}\n\n: comment\ndata: one\ndata: two\n\ndata:[DONE]\n\n";
    const crlf =
        "event: a\r\ndata: {\"x\":1}\r\n\r\n: comment\r\ndata: one\r\ndata: two\r\n\r\ndata:[DON" ++
        "E]\r\n\r\n";
    const want = "{\"x\":1}|one\ntwo|[DONE]|";
    for ([_][]const u8{ text, crlf }) |input| {
        for (0..input.len + 1) |split| {
            var framer: Framer = .init(.sse);
            defer framer.deinit(testing.allocator);
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(testing.allocator);
            try framer.push(testing.allocator, input[0..split]);
            try collect(&framer, &out);
            try framer.push(testing.allocator, input[split..]);
            try collect(&framer, &out);
            framer.end();
            try collect(&framer, &out);
            try testing.expectEqualStrings(want, out.items);
        }
    }
}

test "providers sse: NDJSON and the end of a stream" {
    var framer: Framer = .init(.ndjson);
    defer framer.deinit(testing.allocator);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try framer.push(testing.allocator, "{\"a\":1}\n\n  \n{\"b\":2}");
    try collect(&framer, &out);
    try testing.expectEqualStrings("{\"a\":1}|", out.items);
    framer.end();
    try collect(&framer, &out);
    try testing.expectEqualStrings("{\"a\":1}|{\"b\":2}|", out.items);

    var sse: Framer = .init(.sse);
    defer sse.deinit(testing.allocator);
    out.clearRetainingCapacity();
    try sse.push(testing.allocator, "data: last");
    sse.end();
    try collect(&sse, &out);
    try testing.expectEqualStrings("last|", out.items);
}

test "providers sse: chunked large frame advances scan_pos linearly without rescanning" {
    var framer: Framer = .init(.sse);
    defer framer.deinit(testing.allocator);

    const payload_len: usize = 256 * 1024;
    const payload = try testing.allocator.alloc(u8, payload_len);
    defer testing.allocator.free(payload);
    @memset(payload, 'x');

    try framer.push(testing.allocator, "data: ");
    try testing.expectEqual(@as(?[]const u8, null), try framer.next(testing.allocator));
    try testing.expectEqual(@as(u32, 6), framer.scan_pos);

    const chunk_len: usize = 1024;
    var offset: usize = 0;
    while (offset < payload_len) : (offset += chunk_len) {
        const end_at = @min(offset + chunk_len, payload_len);
        try framer.push(testing.allocator, payload[offset..end_at]);
        try testing.expectEqual(@as(?[]const u8, null), try framer.next(testing.allocator));
        try testing.expectEqual(@as(u32, @intCast(6 + end_at)), framer.scan_pos);
    }

    try framer.push(testing.allocator, "\n\n");
    const frame = (try framer.next(testing.allocator)) orelse return error.ExpectedFrame;
    try testing.expectEqual(payload_len, frame.len);
    try testing.expectEqualStrings(payload, frame);
    try testing.expectEqual(framer.position, framer.scan_pos);
}
