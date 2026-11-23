//! Compile-verified examples for references/style-safety.md sections 5 and 6 (Zig 0.17.1): a
//! file that is its type (`Source.zig`), and an interface that an implementation embeds as a
//! field. Use this form only for an open set of implementations: style-safety.md section 5.
//! Run: zig test checks/interface.zig
const std = @import("std");
const assert = std.debug.assert;
const Source = @import("Source.zig"); // the file is the type: `Source`, not `source.Source`

// 1. A file is its type: the import is a struct with fields, nested types, decl literals and
// methods. `.empty` is a constant value, and each user copies it into a `var`, because the
// methods write the fields. `std.Io.Reader.ending` is the fault to avoid: one constant shared
// as a `*Reader` through `@constCast`, so a write through it hits read-only memory.
test "a file is its type; each user has its own copy of a constant instance" {
    comptime assert(@typeInfo(Source).@"struct".field_names.len == 4);
    comptime assert(@FieldType(Source, "vtable") == *const Source.VTable);
    var first: Source = .empty;
    var second: Source = .empty;
    try std.testing.expectEqual(null, try first.take_line());
    try std.testing.expectEqual(null, try second.take_line());
}

// 2. An implementation has the interface as a field and one constant vtable. A vtable function
// gets `*Source` and finds its own struct from the address of the field. `Chunks` is a test
// double for a socket: it delivers the input in pieces, then ends or fails.
const Chunks = struct {
    pieces: []const []const u8,
    piece_index: u32 = 0,
    piece_offset: u32 = 0,
    ending: Ending,
    /// The cause of `error.ReadFailed`: the interface has a closed error set.
    failure: ?error{ConnectionReset} = null,
    interface: Source,

    const Ending = enum { closed, reset };

    const vtable: Source.VTable = .{ .fill = fill };

    fn init(pieces: []const []const u8, buffer: []u8, ending: Ending) Chunks {
        return .{ .pieces = pieces, .ending = ending, .interface = .init(&vtable, buffer) };
    }

    fn fill(source: *Source) Source.FillError!void {
        const chunks: *Chunks = @alignCast(@fieldParentPtr("interface", source));
        for (chunks.pieces[chunks.piece_index..]) |piece| {
            const rest = piece[chunks.piece_offset..];
            if (rest.len > 0) {
                const room = source.buffer[source.end..];
                const count: u32 = @intCast(@min(rest.len, room.len));
                @memcpy(room[0..count], rest[0..count]);
                source.end += count;
                chunks.piece_offset += count;
                return;
            }
            chunks.piece_index += 1;
            chunks.piece_offset = 0;
        }
        switch (chunks.ending) {
            .closed => return error.EndOfStream,
            .reset => {
                chunks.failure = error.ConnectionReset;
                return error.ReadFailed;
            },
        }
    }
};

const lines_max = 16;
const Tally = struct { lines: u32 = 0, bytes: u32 = 0 };

/// Code that reads takes `*Source`: one function serves every implementation and the tests.
fn tally_lines(source: *Source) (Source.LineError || error{TooManyLines})!Tally {
    var tally: Tally = .{};
    while (try source.take_line()) |line| {
        if (tally.lines == lines_max) return error.TooManyLines;
        tally.lines += 1;
        tally.bytes += @intCast(line.len);
    }
    return tally;
}

test "the caller passes &implementation.interface; the input splits at every position" {
    const text = "12\n\n3456\n";
    for (0..text.len + 1) |split| {
        const pieces = [_][]const u8{ text[0..split], text[split..] };
        var buffer: [8]u8 = undefined; // smaller than the text: `take_line` must make room
        var chunks: Chunks = .init(&pieces, &buffer, .closed);
        const tally = try tally_lines(&chunks.interface);
        try std.testing.expectEqual(Tally{ .lines = 3, .bytes = 6 }, tally);
    }
}

test "a closed error set at the interface, the cause in the implementation" {
    var buffer: [4]u8 = undefined;
    var reset: Chunks = .init(&.{"1\n"}, &buffer, .reset);
    try std.testing.expectError(error.ReadFailed, tally_lines(&reset.interface));
    try std.testing.expectEqual(error.ConnectionReset, reset.failure.?);
    var cut: Chunks = .init(&.{"1\n2"}, &buffer, .closed);
    try std.testing.expectError(error.Truncated, tally_lines(&cut.interface));
    var long: Chunks = .init(&.{"1234\n"}, &buffer, .closed);
    try std.testing.expectError(error.LineTooLong, tally_lines(&long.interface));
    const empty_lines: [lines_max + 1]u8 = @splat('\n');
    var many: Chunks = .init(&.{&empty_lines}, &buffer, .closed);
    try std.testing.expectError(error.TooManyLines, tally_lines(&many.interface));
}

// 3. Pitfall: the interface works only at its address inside the implementation, because
// `@fieldParentPtr` computes the implementation from that address. A copy keeps the buffer
// state and loses the implementation:
//     var copy = chunks.interface; // wrong: `&copy` is not inside a `Chunks`
//     _ = try copy.take_line(); // `fill` makes a `*Chunks` from a stack address
// That is illegal behavior, and no build mode checks it. The test shows the same effect in a
// legal way: a copy that lands inside another implementation reaches that one.
test "the implementation comes from the address of the interface, not from its value" {
    var buffer_a: [8]u8 = undefined;
    var buffer_b: [8]u8 = undefined;
    const a: Chunks = .init(&.{"aa\n"}, &buffer_a, .closed);
    var b: Chunks = .init(&.{"b\n"}, &buffer_b, .closed);
    b.interface = a.interface;
    const line = (try b.interface.take_line()).?;
    try std.testing.expectEqualStrings("b", line); // `b` filled the buffer
    try std.testing.expect(line.ptr == @as([*]const u8, &buffer_a)); // the buffer came from `a`
    try std.testing.expectEqual(0, a.piece_offset);
    try std.testing.expectEqual(2, b.piece_offset);
}

// 4. An owner holds the implementation by value and takes the interface pointer for each
// call. A stored `*Source` (set in `init`, before the owner is returned or put in a list)
// points into the old place of the owner after the move.
const Connection = struct {
    input: Chunks,
    received: Tally = .{},

    fn pump(connection: *Connection) !void {
        connection.received = try tally_lines(&connection.input.interface);
    }
};

test "an owner takes the interface pointer per call, so the owner can move before use" {
    var buffer: [8]u8 = undefined;
    const made: Connection = .{ .input = .init(&.{ "7\n", "8\n" }, &buffer, .closed) };
    var connections: [2]Connection = undefined;
    connections[1] = made; // a move: a pointer taken before this line would be stale
    try connections[1].pump();
    try std.testing.expectEqual(2, connections[1].received.lines);
}
