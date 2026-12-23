//! The size from which a file is huge, and the work on huge files a window at a time.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;

/// The largest file that grep{}, read{} and edit{} take whole. A larger one is huge: they work
/// on it a window at a time.
pub const NORMAL_BYTES_MAX: usize = 8 << 20;

const BLOCK_BYTES: usize = 1 << 20;
/// A longer line of a huge file is cut in a read, with its length.
pub const LINE_BYTES_MAX: usize = 64 << 10;

/// `bytes` as a person reads a file size: `412 MiB`, `2.1 GiB`.
pub fn size_text(arena: Allocator, bytes: u64) Allocator.Error![]const u8 {
    const MIB: u64 = 1 << 20;
    if (bytes >= 100 * MIB and bytes < 1024 * MIB) return arena.print("{d} MiB", .{bytes / MIB});
    const is_gib = bytes >= 1024 * MIB;
    const unit: u64 = if (is_gib) 1024 * MIB else MIB;
    return arena.print("{d}.{d} {s}", .{
        bytes / unit,
        (bytes % unit) * 10 / unit,
        if (is_gib) "GiB" else "MiB",
    });
}

/// The line starts of one open file. It holds one count for each block, not the text.
pub const Lines = struct {
    io: Io,
    file: Io.File,
    /// The size at `init`: what the file gains after it is not read.
    size: u64,
    /// The lines as `line_finder.split_lines` counts them.
    total: u32,
    /// The newlines before each block.
    marks: []const u32,
    block: []u8,

    pub const Error = Allocator.Error || error{ Canceled, ReadFailed, TooManyLines };

    pub fn init(arena: Allocator, io: Io, file: Io.File, size: u64) Error!Lines {
        const block = try arena.alloc(u8, BLOCK_BYTES);
        const marks = try arena.alloc(u32, @intCast(@divFloor(size, BLOCK_BYTES) + 1));
        var lines: Lines = .{
            .io = io,
            .file = file,
            .size = size,
            .total = 1,
            .marks = marks,
            .block = block,
        };
        var newlines: u32 = 0;
        for (marks, 0..) |*mark, index| {
            mark.* = newlines;
            const bytes = try lines.read_block(@as(u64, index) * BLOCK_BYTES);
            const count: u32 = @intCast(std.mem.countScalar(u8, bytes, '\n'));
            newlines = std.math.add(u32, newlines, count) catch return error.TooManyLines;
            if (bytes.len > 0) lines.total = @intFromBool(bytes[bytes.len - 1] != '\n');
        }
        lines.total = std.math.add(u32, lines.total, newlines) catch return error.TooManyLines;
        return lines;
    }

    /// The bytes from `offset` on, at most one block. A file that lost bytes since `init` is a
    /// failed read.
    fn read_block(lines: *const Lines, offset: u64) Error![]const u8 {
        const want: usize = @intCast(@min(BLOCK_BYTES, lines.size -| offset));
        if (want == 0) return "";
        const got = lines.file.readPositionalAll(lines.io, lines.block[0..want], offset) catch |err|
            return if (err == error.Canceled) error.Canceled else error.ReadFailed;
        if (got < want) return error.ReadFailed;
        return lines.block[0..got];
    }

    /// The byte where line `number` starts; `total + 1` gives the end of the file.
    pub fn start_of(lines: *const Lines, number: u32) Error!u64 {
        assert(number >= 1 and number - 1 <= lines.total);
        if (number == 1) return 0;
        const newline = number - 1;
        var index = lines.marks.len - 1;
        while (lines.marks[index] >= newline) index -= 1;
        const offset = @as(u64, index) * BLOCK_BYTES;
        const bytes = try lines.read_block(offset);
        var at: usize = 0;
        for (lines.marks[index]..newline) |_| {
            const found = std.mem.findScalarPos(u8, bytes, at, '\n') orelse {
                // Only the last line has no newline.
                if (number == lines.total + 1) return lines.size;
                return error.ReadFailed;
            };
            at = found + 1;
        }
        return offset + at;
    }

    /// Lines `first..last`, at most until their bytes pass `bytes_max`, and one line more: the
    /// caller then sees that its own budget ended first.
    pub fn read(
        lines: *const Lines,
        arena: Allocator,
        first: u32,
        last: u32,
        bytes_max: usize,
    ) Error![]const []const u8 {
        assert(first >= 1 and first <= last and last <= lines.total);
        var out: std.ArrayList([]const u8) = .empty;
        var line: std.ArrayList(u8) = .empty;
        var line_len: u64 = 0;
        var used: usize = 0;
        var offset = try lines.start_of(first);
        while (offset <= lines.size) {
            const bytes = try lines.read_block(offset);
            var at: usize = 0;
            while (at < bytes.len or offset + bytes.len == lines.size) {
                const newline = std.mem.findScalarPos(u8, bytes, at, '\n');
                const part = bytes[at .. newline orelse bytes.len];
                line_len += part.len;
                const room = LINE_BYTES_MAX - line.items.len;
                try line.appendSlice(arena, part[0..@min(part.len, room)]);
                if (newline == null and offset + bytes.len < lines.size) break;
                const was_over = used > bytes_max;
                try out.append(arena, try line_text(arena, line.items, line_len));
                used += line.items.len + 1;
                if (was_over or first + out.items.len > last) return out.items;
                line.clearRetainingCapacity();
                line_len = 0;
                at = (newline orelse return error.ReadFailed) + 1;
            }
            offset += bytes.len;
        }
        return error.ReadFailed;
    }

    fn line_text(arena: Allocator, kept: []const u8, len: u64) Allocator.Error![]const u8 {
        if (kept.len == len) return arena.dupe(u8, std.mem.trimEnd(u8, kept, "\r"));
        var end = kept.len;
        while (end > 0 and kept[end - 1] & 0xC0 == 0x80) end -= 1;
        if (end > 0 and kept[end - 1] >= 0xC0) end -= 1;
        return arena.print("{s} [cut: the line has {d} bytes]", .{ kept[0..end], len });
    }
};

test "huge_file: the lines of a file are those of the text in memory" {
    const testing = std.testing;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var random: std.Random.DefaultPrng = .init(7);
    var text: std.ArrayList(u8) = .empty;
    while (text.items.len < 2 * BLOCK_BYTES + 77) {
        try text.appendNTimes(arena, 'a', random.random().uintLessThan(usize, 300));
        try text.append(arena, '\n');
    }
    for ([_][]const u8{ "", "end" }) |tail| {
        const bytes = try std.mem.concat(arena, u8, &.{ text.items, tail });
        try tmp.dir.writeFile(io, .{ .sub_path = "a.log", .data = bytes });
        var file = try tmp.dir.openFile(io, "a.log", .{});
        defer file.close(io);
        const lines: Lines = try .init(arena, io, file, bytes.len);
        var whole: std.ArrayList([]const u8) = .empty;
        var parts = std.mem.splitScalar(u8, bytes, '\n');
        while (parts.next()) |part| try whole.append(arena, part);
        if (tail.len == 0) _ = whole.pop();
        try testing.expectEqual(whole.items.len, lines.total);
        try testing.expectEqual(bytes.len, try lines.start_of(lines.total + 1));
        for ([_]u32{ 1, 2, lines.total / 2, lines.total - 2 }) |first| {
            const got = try lines.read(arena, first, first + 2, 1 << 20);
            try testing.expectEqual(3, got.len);
            for (got, whole.items[first - 1 ..][0..3]) |line, want| {
                try testing.expectEqualStrings(want, line);
            }
        }
    }
}
