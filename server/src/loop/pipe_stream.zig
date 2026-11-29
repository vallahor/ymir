//! Overlapped reads and writes for the host's stable transport slots on Windows.

const PipeStream = @This();
const std = @import("std");
const Loop = @import("loop.zig");
const win32 = @import("win32.zig");

const WRITE_BYTES_MAX = 16 * 1024;

read_pipe: ?win32.HANDLE = null,
write_pipe: ?win32.HANDLE = null,
read_op: Operation = .{},
write_op: Operation = .{},
// An outbox can move when a later message arrives while this write is pending.
write_bytes: [WRITE_BYTES_MAX]u8 = undefined,

pub const Error = Loop.Error || error{ PipeClosed, NotAssociated };

pub const Operation = struct {
    overlapped: win32.OVERLAPPED = .{},
    event: ?win32.HANDLE = null,
    pending: bool = false,

    pub fn prepare(op: *Operation) error{SystemResources}!void {
        std.debug.assert(!op.pending);
        if (op.event == null) {
            op.event = win32.CreateEventW(null, 1, 0, null) orelse return error.SystemResources;
        }
        if (win32.ResetEvent(op.event.?) == 0) return error.SystemResources;
        op.overlapped = .{ .hEvent = op.event };
    }

    pub fn finish(op: *Operation, ev: Loop.Event) bool {
        const address: *anyopaque = &op.overlapped;
        if (!op.pending or ev.overlapped != address) return false;
        op.pending = false;
        return true;
    }

    /// Wait for the kernel to release the operation and its buffer. A queued completion
    /// can still arrive; its token must not resolve a subsequent owner of this slot.
    pub fn deinit(op: *Operation, pipe: win32.HANDLE) void {
        if (op.pending) {
            _ = win32.CancelIoEx(pipe, &op.overlapped);
            var moved: u32 = 0;
            _ = win32.GetOverlappedResult(pipe, &op.overlapped, &moved, 1);
        }
        if (op.event) |handle| _ = win32.CloseHandle(handle);
        op.* = .{};
    }
};

/// Takes ownership only on success. A client pipe is already associated from its accept.
pub fn open(
    stream: *PipeStream,
    loop: *Loop,
    read_pipe: win32.HANDLE,
    write_pipe: win32.HANDLE,
    key: Loop.Token,
    association: enum { already_associated, associate },
) error{ WrongThread, SystemResources }!void {
    std.debug.assert(stream.read_pipe == null);
    std.debug.assert(stream.write_pipe == null);
    if (association == .associate) {
        try loop.associate(read_pipe, key);
        if (write_pipe != read_pipe) try loop.associate(write_pipe, key);
    }
    stream.read_pipe = read_pipe;
    stream.write_pipe = write_pipe;
}

pub fn read(stream: *PipeStream, space: []u8) Error!void {
    const pipe = stream.read_pipe orelse return error.NotAssociated;
    std.debug.assert(space.len > 0);
    try stream.read_op.prepare();
    const op = &stream.read_op.overlapped;
    if (win32.ReadFile(pipe, space.ptr, @intCast(space.len), null, op) == 0) {
        if (win32.GetLastError() != win32.ERROR_IO_PENDING) return error.PipeClosed;
    }
    stream.read_op.pending = true;
}

pub fn write(stream: *PipeStream, bytes: []const u8) Error!void {
    const pipe = stream.write_pipe orelse return error.NotAssociated;
    std.debug.assert(bytes.len > 0);
    try stream.write_op.prepare();
    const count = @min(bytes.len, stream.write_bytes.len);
    @memcpy(stream.write_bytes[0..count], bytes[0..count]);
    const op = &stream.write_op.overlapped;
    if (win32.WriteFile(pipe, &stream.write_bytes, @intCast(count), null, op) == 0) {
        if (win32.GetLastError() != win32.ERROR_IO_PENDING) return error.PipeClosed;
    }
    stream.write_op.pending = true;
}

/// Runners have separate pipe ends. A failed write closes stdin so the runner exits.
pub fn close_write(stream: *PipeStream) void {
    const pipe = stream.write_pipe orelse return;
    std.debug.assert(pipe != stream.read_pipe);
    stream.write_op.deinit(pipe);
    _ = win32.CloseHandle(pipe);
    stream.write_pipe = null;
}

pub fn close(stream: *PipeStream) void {
    if (stream.write_pipe) |pipe| stream.write_op.deinit(pipe);
    if (stream.read_pipe) |pipe| stream.read_op.deinit(pipe);
    if (stream.write_pipe) |pipe| {
        if (pipe != stream.read_pipe) _ = win32.CloseHandle(pipe);
    }
    if (stream.read_pipe) |pipe| _ = win32.CloseHandle(pipe);
    stream.* = .{};
}
