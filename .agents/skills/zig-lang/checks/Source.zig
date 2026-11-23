//! A byte source with a buffer. This file is the type `Source`, and `Source` is an interface
//! with a vtable, in the shape of `std.Io.Reader`. The tests and an implementation are in
//! `checks/interface.zig`. Run: zig test checks/interface.zig
//!
//! Order in a file that is a type: `@This()`, imports, fields, declarations, methods.
const Source = @This();

const std = @import("std");
const assert = std.debug.assert;

/// The functions of the implementation: constant data, one table per implementation.
vtable: *const VTable,
/// The state that every implementation shares is here, in front of the vtable. The unread
/// bytes are `buffer[seek..end]`; a method serves a call from them with no indirect call.
buffer: []u8,
seek: u32 = 0,
end: u32 = 0,

pub const VTable = struct {
    /// Writes at least one byte at `buffer[end..]` and moves `end`. A call has room in the
    /// buffer. The error set is closed: the implementation keeps the cause of `ReadFailed`
    /// in a field of its own.
    fill: *const fn (source: *Source) FillError!void,
};

pub const FillError = error{ EndOfStream, ReadFailed };
pub const LineError = error{ ReadFailed, LineTooLong, Truncated };

/// A source that has ended. It is a value: `var source: Source = .empty;` gives each user its
/// own copy. Do not share one instance through `@constCast(&Source.empty)`: a constant can be
/// in read-only memory, and the methods write `seek` and `end`.
pub const empty: Source = .{ .vtable = &.{ .fill = fill_ended }, .buffer = &.{} };

/// An implementation calls this for its `interface` field: `.interface = .init(&vtable, buffer)`.
pub fn init(vtable: *const VTable, buffer: []u8) Source {
    assert(buffer.len > 0);
    assert(buffer.len <= std.math.maxInt(u32)); // `seek` and `end` are `u32`
    return .{ .vtable = vtable, .buffer = buffer };
}

/// The next line without its '\n', or null at a clean end. The slice points into `buffer` and
/// is valid until the next call. The longest line with its '\n' is `buffer.len` bytes.
pub fn take_line(source: *Source) LineError!?[]const u8 {
    var searched: u32 = 0; // unread bytes that hold no '\n'
    for (0..source.buffer.len + 1) |_| {
        const unread = source.buffer[source.seek..source.end];
        if (std.mem.findScalarPos(u8, unread, searched, '\n')) |index| {
            source.seek += @intCast(index + 1);
            return unread[0..index];
        }
        searched = @intCast(unread.len);
        source.refill() catch |err| switch (err) {
            error.EndOfStream => return if (searched == 0) null else error.Truncated,
            error.ReadFailed, error.LineTooLong => |rest| return rest,
        };
    }
    unreachable; // each pass returns or gets a byte, and a full buffer is `LineTooLong`
}

/// Makes room in the buffer, then asks the implementation for more bytes.
fn refill(source: *Source) (FillError || error{LineTooLong})!void {
    const unread_len = source.end - source.seek;
    if (unread_len > 0) {
        if (unread_len == source.buffer.len) return error.LineTooLong; // the limit
        @memmove(source.buffer[0..unread_len], source.buffer[source.seek..source.end]);
    }
    source.seek = 0;
    source.end = unread_len;
    try source.vtable.fill(source);
    assert(source.end > unread_len); // the contract of `fill`: progress or an error
    assert(source.end <= source.buffer.len);
}

fn fill_ended(_: *Source) FillError!void {
    return error.EndOfStream;
}
