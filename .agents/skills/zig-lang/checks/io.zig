//! Compile-verified examples for SKILL.md and the references (Zig 0.17.1): Reader and Writer
//! in an API, format verbs, cancel protection, an interface as an embedded field.
//! Run: zig test checks/io.zig  (also with -OReleaseFast)
const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;

// 1. Reader and Writer are concrete types: an API takes `*Io.Reader` / `*Io.Writer`, and the
// same function serves a file, a socket and a test buffer.
fn sum_lines(r: *Io.Reader, w: *Io.Writer) !u32 {
    var total: u32 = 0;
    while (try r.takeDelimiter('\n')) |line| {
        const value = std.fmt.parseInt(u32, line, 10) catch return error.InvalidLine;
        total += value;
        try w.print("{d:>4}|{x:0>4}|{s:<3}|{q}|{B}\n", .{ value, value, "ab", "a\"b", value * 1000 });
    }
    return total;
}

test "reader lines, writer formats" {
    var r: Io.Reader = .fixed("12\n30\n1");
    var out: [128]u8 = undefined;
    var w: Io.Writer = .fixed(&out);
    try std.testing.expectEqual(43, try sum_lines(&r, &w));
    try std.testing.expectStringStartsWith(w.buffered(), "  12|000c|ab |\"a\\\"b\"|12kB\n");
    var none: ?u8 = null;
    _ = &none;
    var failed: error{Bad}!u8 = error.Bad;
    _ = &failed;
    var small: [32]u8 = undefined;
    try std.testing.expectEqualStrings("null error.Bad", try std.mem.print(&small, "{?d} {!d}", .{ none, failed }));
}

// 2. A file gives the same two types: `file.reader(io, &buffer)` and `file.writer(io, &buffer)`
// hold the buffer, and `&fr.interface` is the `*Io.Reader`.
test "file reader and writer through the interface" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var file = try tmp.dir.createFile(io, "n.txt", .{});
        defer file.close(io);
        var buffer: [64]u8 = undefined;
        var fw = file.writer(io, &buffer);
        try fw.interface.writeAll("5\n6\n");
        try fw.interface.flush();
    }
    var file = try tmp.dir.openFile(io, "n.txt", .{});
    defer file.close(io);
    var buffer: [64]u8 = undefined;
    var fr = file.reader(io, &buffer);
    var discard: Io.Writer.Discarding = .init(&.{});
    try std.testing.expectEqual(11, try sum_lines(&fr.interface, &discard.writer));
}

// 3. A section that must finish even when the task is canceled.
fn commit(io: Io, mutex: *Io.Mutex, value: *u32) void {
    const previous = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(previous);
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    value.* += 1;
}

test "cancel protection" {
    var mutex: Io.Mutex = .init;
    var value: u32 = 0;
    commit(std.testing.io, &mutex, &value);
    try std.testing.expectEqual(1, value);
}

// 4. An open set at run time: the interface is a struct with a vtable pointer that the
// implementation embeds as a field; `@fieldParentPtr` gets the implementation back. This is the
// shape of `std.Io.Writer` and `std.Io.Reader`.
const Sink = struct {
    vtable: *const VTable,
    count: u32 = 0,

    const VTable = struct { put: *const fn (sink: *Sink, byte: u8) error{Full}!void };

    fn put(sink: *Sink, byte: u8) error{Full}!void {
        try sink.vtable.put(sink, byte);
        sink.count += 1;
    }
};

const BufferSink = struct {
    bytes: [2]u8 = undefined,
    interface: Sink = .{ .vtable = &.{ .put = put } },

    fn put(sink: *Sink, byte: u8) error{Full}!void {
        const self: *BufferSink = @alignCast(@fieldParentPtr("interface", sink));
        if (sink.count == self.bytes.len) return error.Full;
        self.bytes[sink.count] = byte;
    }
};

test "interface as an embedded field" {
    var buffer_sink: BufferSink = .{};
    const sink = &buffer_sink.interface;
    try sink.put('a');
    try sink.put('b');
    try std.testing.expectError(error.Full, sink.put('c'));
    try std.testing.expectEqualStrings("ab", &buffer_sink.bytes);
}
