//! The threads of one host link, so that no frame thread waits on the socket. A reader task
//! reads the socket, cuts the bytes into lines and queues them; a writer task writes the
//! queued requests. The frame thread takes lines (`take`) and queues requests (`send`); both
//! only lock the queues and never wait on the host, unless the caller passes a deadline.
//! `wake` is ready while lines wait or the link has ended, for a frame loop's wait. The link
//! lives on the heap: both tasks hold its address until `close` ends them.

const std = @import("std");
const builtin = @import("builtin");
const wire = @import("wire.zig");
const host_pipe = @import("host_pipe.zig");
const Wake = @import("Wake.zig");

const Link = @This();
const Io = std.Io;
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const log = std.log.scoped(.client_link);
const is_windows = builtin.os.tag == .windows;

/// The read buffer holds one whole line: the server's message limit, its CR and its LF.
pub const READ_BYTES_MAX: u32 = wire.MESSAGE_BYTES_MAX + 2;
/// The lines that may wait for the frame thread: a full replay (16,384 lines) and a margin.
/// At the limit the reader stops reading, and the host keeps the rest.
pub const LINES_MAX: u32 = 16_384 + 1024;
/// The bytes that may wait for the frame thread: twice the server's output limit per client.
pub const BYTES_MAX: u32 = 2 * wire.OUTPUT_BYTES_MAX;
/// The request bytes that may wait for the writer: four requests of the largest size.
pub const SEND_BYTES_MAX: u32 = 4 * (wire.MESSAGE_BYTES_MAX + 1);
/// Windows: the longest wait for pipe bytes before the reader checks for its end.
const PIPE_POLL_MS = 50;
/// Windows: the longest wait between anonymous pipe readability checks.
const STDIO_POLL_MS = 10;
/// Wakes of one `take` that bring no line (other changes of the link) before it gives up.
const WAKES_MAX = 1 << 20;
/// The longest wait of `close` for the writer to send the queued requests: only a host that
/// stops reading makes it wait so long.
const CLOSE_FLUSH_MS = 500;

pub const Stdio = struct {
    read_file: Io.File,
    write_file: Io.File,
};

pub const Transport = union(enum) {
    socket: Io.net.Stream,
    /// Windows: the host's named pipe.
    pipe: Io.File,
    /// Separate read and write pipes, such as a child runner's stdout and stdin.
    stdio: Stdio,

    fn close(transport: Transport, io: Io) void {
        switch (transport) {
            .socket => |stream| stream.close(io),
            .pipe => |file| file.close(io),
            .stdio => |stdio| {
                stdio.write_file.close(io);
                stdio.read_file.close(io);
            },
        }
    }
};

const State = enum {
    open,
    /// `close` waits for the writer to send the queued requests; no new request comes.
    closing,
    ended,
};

/// What `take` found.
pub const Take = enum {
    /// The line is in the caller's buffer.
    line,
    /// No line came before the deadline.
    empty,
    /// The link ended and no line waits: `failure` says why.
    ended,
};

pub const OpenError = Allocator.Error || Wake.InitError || Io.ConcurrentError;

gpa: Allocator,
io: Io,
transport: Transport,
wake: Wake,
mutex: Io.Mutex = .init,
/// One condition per waiter, so that no waiter takes a wake that another one needs: a take with
/// a passed deadline consumes a pending signal of the condition it waits on.
/// `take` waits here for a line or the end.
lines_changed: Io.Condition = .init,
/// The reader (`push`) waits here for room in the queue or the end.
room_changed: Io.Condition = .init,
/// The writer (`next_batch`) waits here for a request, `closing` or the end.
out_changed: Io.Condition = .init,
/// `flush` waits here for the end.
ended_changed: Io.Condition = .init,
state: State = .open,
/// Why the link ended, when a read or a write failed; the type of `Client.link_error`.
failure: ?anyerror = null,
/// The lines for the frame thread, back to back; `in_ends` holds the end of each.
in_bytes: std.ArrayList(u8) = .empty,
in_ends: std.ArrayList(u32) = .empty,
/// The first line the frame thread has not taken.
in_head: u32 = 0,
/// The request bytes for the writer.
out_bytes: std.ArrayList(u8) = .empty,
/// Only the reader uses these.
read_buffer: []u8,
read_start: u32 = 0,
read_end: u32 = 0,
/// The unread bytes before this offset hold no LF.
read_scanned: u32 = 0,
reader: Io.Future(void) = undefined,
writer: Io.Future(void) = undefined,

/// Starts the reader and the writer on `transport`. On an error the caller still owns
/// `transport`; on success `close` closes it.
pub fn open(gpa: Allocator, io: Io, transport: Transport) OpenError!*Link {
    const link = try gpa.create(Link);
    errdefer gpa.destroy(link);
    const read_buffer = try gpa.alloc(u8, READ_BYTES_MAX);
    errdefer gpa.free(read_buffer);
    var wake: Wake = try .init();
    errdefer wake.deinit();
    link.* = .{
        .gpa = gpa,
        .io = io,
        .transport = transport,
        .wake = wake,
        .read_buffer = read_buffer,
    };
    link.reader = try io.concurrent(read_loop, .{link});
    link.writer = io.concurrent(write_loop, .{link}) catch |err| {
        link.stop_tasks(.reader);
        link.in_bytes.deinit(gpa);
        link.in_ends.deinit(gpa);
        return err;
    };
    return link;
}

/// Sends the queued requests, ends both tasks, closes the transport and frees the link. Lines
/// that wait are dropped.
pub fn close(link: *Link) void {
    const gpa = link.gpa;
    link.flush();
    link.stop_tasks(.both);
    link.transport.close(link.io);
    link.wake.deinit();
    gpa.free(link.read_buffer);
    link.in_bytes.deinit(gpa);
    link.in_ends.deinit(gpa);
    link.out_bytes.deinit(gpa);
    gpa.destroy(link);
}

/// Waits at most CLOSE_FLUSH_MS for the writer to send what `send` accepted.
fn flush(link: *Link) void {
    const io = link.io;
    link.mutex.lockUncancelable(io);
    defer link.mutex.unlock(io);
    if (link.state != .open) return;
    link.state = .closing;
    link.out_changed.broadcast(io);
    const timeout: Io.Timeout = .{
        .duration = .{ .raw = .fromMilliseconds(CLOSE_FLUSH_MS), .clock = .awake },
    };
    const deadline = timeout.toDeadline(io);
    for (0..WAKES_MAX) |_| {
        if (link.state == .ended) return;
        link.ended_changed.waitTimeout(io, &link.mutex, deadline) catch |err| switch (err) {
            error.Timeout, error.Canceled => return,
        };
    }
}

fn stop_tasks(link: *Link, tasks: enum { reader, both }) void {
    const io = link.io;
    link.mutex.lockUncancelable(io);
    link.state = .ended;
    link.wake_waiters();
    link.mutex.unlock(io);
    // A read that waits on the socket ends at once with no bytes.
    switch (link.transport) {
        .socket => |stream| stream.shutdown(io, .both) catch |err|
            log.debug("shutdown: {t}", .{err}),
        .pipe, .stdio => {},
    }
    link.reader.cancel(io);
    switch (tasks) {
        .reader => {},
        .both => link.writer.cancel(io),
    }
}

/// Queues one request line for the writer; it never waits on the host.
pub fn send(link: *Link, line: []const u8) error{ Closed, Backlog, OutOfMemory }!void {
    assert(line.len > 0 and line[line.len - 1] == '\n');
    const io = link.io;
    link.mutex.lockUncancelable(io);
    defer link.mutex.unlock(io);
    if (link.state != .open) return error.Closed;
    if (link.out_bytes.items.len + line.len > SEND_BYTES_MAX) return error.Backlog;
    try link.out_bytes.appendSlice(link.gpa, line);
    link.out_changed.broadcast(io);
}

/// Moves the oldest line into `line` (without its CR LF). It waits for one until `deadline`;
/// a deadline that has passed only takes a line that waits.
pub fn take(
    link: *Link,
    line: *std.ArrayList(u8),
    deadline: Io.Timeout,
) error{ OutOfMemory, Canceled }!Take {
    const io = link.io;
    try link.mutex.lock(io);
    defer link.mutex.unlock(io);
    for (0..WAKES_MAX) |_| {
        if (link.in_head < link.in_ends.items.len) {
            const head = link.in_head;
            const start = if (head == 0) 0 else link.in_ends.items[head - 1];
            line.clearRetainingCapacity();
            try line.appendSlice(link.gpa, link.in_bytes.items[start..link.in_ends.items[head]]);
            link.in_head += 1;
            if (link.in_head == link.in_ends.items.len) {
                link.in_bytes.clearRetainingCapacity();
                link.in_ends.clearRetainingCapacity();
                link.in_head = 0;
                // An ended link stays ready: the next take gives the end.
                if (link.state == .open) link.wake.clear();
            }
            link.room_changed.broadcast(io);
            return .line;
        }
        if (link.state == .ended) return .ended;
        link.lines_changed.waitTimeout(io, &link.mutex, deadline) catch |err| switch (err) {
            error.Timeout => return .empty,
            error.Canceled => return error.Canceled,
        };
    }
    return .empty;
}

/// The handle a frame loop waits on: ready while lines wait or the link has ended.
pub fn wait_handle(link: *const Link) u32 {
    return link.wake.handle();
}

/// The socket, for its peer's process id.
pub fn socket(link: *const Link) ?Io.net.Stream {
    return switch (link.transport) {
        .socket => |stream| stream,
        .pipe, .stdio => null,
    };
}

/// Windows: the pipe, for its server's process id.
pub fn pipe(link: *const Link) ?Io.File {
    return switch (link.transport) {
        .socket, .stdio => null,
        .pipe => |file| file,
    };
}

/// Marks the link ended by `failure` and wakes the frame thread. A link that `close` ended
/// keeps no failure.
fn end(link: *Link, failure: anyerror) void {
    const io = link.io;
    link.mutex.lockUncancelable(io);
    defer link.mutex.unlock(io);
    if (link.state == .ended) return;
    link.state = .ended;
    link.failure = failure;
    link.wake.set();
    link.wake_waiters();
}

/// After `state` changed to `.ended`: every waiter stops. The caller holds the mutex.
fn wake_waiters(link: *Link) void {
    const io = link.io;
    link.lines_changed.broadcast(io);
    link.room_changed.broadcast(io);
    link.out_changed.broadcast(io);
    link.ended_changed.broadcast(io);
}

fn read_loop(link: *Link) void {
    // Each pass reads at least one byte or ends the link; the link's life bounds the loop.
    while (true) {
        link.read_lines() catch |err| switch (err) {
            error.Canceled => return,
            else => |failure| {
                link.end(failure);
                return;
            },
        };
    }
}

fn read_lines(link: *Link) !void {
    try link.fill();
    for (0..LINES_MAX + 1) |_| {
        const line = (try link.buffered_line()) orelse return;
        try link.push(line);
    }
}

/// Queues `line` for the frame thread; it waits while the queue is full.
fn push(link: *Link, line: []const u8) error{ Canceled, Closed, OutOfMemory }!void {
    const io = link.io;
    try link.mutex.lock(io);
    defer link.mutex.unlock(io);
    for (0..WAKES_MAX) |_| {
        if (link.state == .ended) return error.Closed;
        if (link.has_room(line.len)) break;
        try link.room_changed.wait(io, &link.mutex);
    } else return error.Closed;
    link.compact();
    try link.in_ends.ensureUnusedCapacity(link.gpa, 1);
    try link.in_bytes.appendSlice(link.gpa, line);
    link.in_ends.appendAssumeCapacity(@intCast(link.in_bytes.items.len));
    if (link.in_ends.items.len - link.in_head == 1) link.wake.set();
    link.lines_changed.broadcast(io);
}

/// An empty queue takes any line: one line is at most READ_BYTES_MAX.
fn has_room(link: *const Link, bytes: usize) bool {
    const lines = link.in_ends.items.len - link.in_head;
    if (lines == 0) return true;
    if (lines >= LINES_MAX) return false;
    const start = if (link.in_head == 0) 0 else link.in_ends.items[link.in_head - 1];
    return link.in_bytes.items.len - start + bytes <= BYTES_MAX;
}

/// Moves the lines that wait to the start of the queue.
fn compact(link: *Link) void {
    if (link.in_head == 0) return;
    const start = link.in_ends.items[link.in_head - 1];
    const live = link.in_bytes.items[start..];
    @memmove(link.in_bytes.items[0..live.len], live);
    link.in_bytes.shrinkRetainingCapacity(live.len);
    const ends = link.in_ends.items[link.in_head..];
    for (ends) |*line_end| line_end.* -= start;
    @memmove(link.in_ends.items[0..ends.len], ends);
    link.in_ends.shrinkRetainingCapacity(ends.len);
    link.in_head = 0;
}

/// The next whole line of the read buffer without its CR LF, valid until the next read;
/// null when the buffer holds no whole line. Then the partial line moves to the buffer's
/// start, so the next read has room.
fn buffered_line(link: *Link) error{LineTooLong}!?[]const u8 {
    const unread = link.read_buffer[link.read_start..link.read_end];
    const scan_from = link.read_scanned - link.read_start;
    if (std.mem.findScalar(u8, unread[scan_from..], '\n')) |offset| {
        const line_end = scan_from + offset;
        link.read_start += @intCast(line_end + 1);
        link.read_scanned = link.read_start;
        return std.mem.trimEnd(u8, unread[0..line_end], "\r");
    }
    link.read_scanned = link.read_end;
    if (link.read_start > 0) {
        @memmove(link.read_buffer[0..unread.len], unread);
        link.read_end = @intCast(unread.len);
        link.read_scanned = link.read_end;
        link.read_start = 0;
    }
    if (link.read_end == link.read_buffer.len) return error.LineTooLong;
    return null;
}

/// Reads at least one byte; the end of the link is `error.EndOfStream`.
fn fill(link: *Link) !void {
    var vectors = [1][]u8{link.read_buffer[link.read_end..]};
    assert(vectors[0].len > 0);
    const count: usize = switch (link.transport) {
        .socket => |stream| count: {
            const operation: Io.Operation = .{ .net_read = .{
                .socket_handle = stream.socket.handle,
                .data = &vectors,
            } };
            const result = try link.io.operate(operation);
            const read = try result.net_read;
            break :count read.data_len;
        },
        .pipe => |file| if (is_windows) try link.fill_pipe(file, &vectors) else unreachable,
        .stdio => |stdio| try link.fill_stdio(stdio.read_file, &vectors),
    };
    if (count == 0) return error.EndOfStream;
    link.read_end += @intCast(count);
}

/// Waits for bytes on the pipe's own wait (`host_pipe.wait_readable`) in short rounds that
/// check for a cancel, then reads what came.
fn fill_pipe(link: *Link, file: Io.File, vectors: *[1][]u8) !usize {
    // Each round waits PIPE_POLL_MS; `close` cancels the task.
    while (true) {
        try link.io.checkCancel();
        if (try host_pipe.wait_readable(file.handle, PIPE_POLL_MS)) break;
    }
    const operation: Io.Operation = .{ .file_read_streaming = .{
        .file = file,
        .data = vectors,
    } };
    const result = try link.io.operate(operation);
    return try result.file_read_streaming;
}
const win_stdio = if (is_windows) struct {
    const windows = std.os.windows;
    extern "kernel32" fn PeekNamedPipe(
        hNamedPipe: windows.HANDLE,
        lpBuffer: ?*anyopaque,
        nBufferSize: u32,
        lpBytesRead: ?*u32,
        lpTotalBytesAvail: ?*u32,
        lpBytesLeftThisMessage: ?*u32,
    ) callconv(.winapi) c_int;
} else struct {};

fn fill_stdio(link: *Link, file: Io.File, vectors: *[1][]u8) !usize {
    if (is_windows) {
        const windows = std.os.windows;
        while (true) {
            try link.io.checkCancel();
            var avail: u32 = 0;
            if (win_stdio.PeekNamedPipe(file.handle, null, 0, null, &avail, null) == 0) {
                return switch (windows.kernel32.GetLastError()) {
                    .BROKEN_PIPE, .PIPE_NOT_CONNECTED => 0,
                    else => error.BrokenPipe,
                };
            }
            if (avail > 0) break;
            try link.io.sleep(.fromMilliseconds(STDIO_POLL_MS), .awake);
        }
    }
    const operation: Io.Operation = .{ .file_read_streaming = .{
        .file = file,
        .data = vectors,
    } };
    const result = try link.io.operate(operation);
    return try result.file_read_streaming;
}

fn write_loop(link: *Link) void {
    var batch: std.ArrayList(u8) = .empty;
    defer batch.deinit(link.gpa);
    // Each pass writes one batch or ends the link; the link's life bounds the loop.
    while (true) {
        link.write_batch(&batch) catch |err| switch (err) {
            error.Canceled, error.Closed => return,
            else => |failure| {
                link.end(failure);
                return;
            },
        };
    }
}

fn write_batch(link: *Link, batch: *std.ArrayList(u8)) !void {
    try link.next_batch(batch);
    switch (link.transport) {
        .socket => |stream| {
            var writer = stream.writer(link.io, &.{});
            writer.interface.writeAll(batch.items) catch
                return writer.err orelse error.WriteFailed;
        },
        .pipe => |file| {
            var writer = file.writerStreaming(link.io, &.{});
            writer.interface.writeAll(batch.items) catch
                return writer.err orelse error.WriteFailed;
        },
        .stdio => |stdio| {
            var writer = stdio.write_file.writerStreaming(link.io, &.{});
            writer.interface.writeAll(batch.items) catch
                return writer.err orelse error.WriteFailed;
        },
    }
    batch.clearRetainingCapacity();
}

/// Waits for queued requests and moves them all into `batch`.
fn next_batch(link: *Link, batch: *std.ArrayList(u8)) error{ Canceled, Closed }!void {
    assert(batch.items.len == 0);
    const io = link.io;
    try link.mutex.lock(io);
    defer link.mutex.unlock(io);
    for (0..WAKES_MAX) |_| {
        if (link.state == .ended) return error.Closed;
        if (link.out_bytes.items.len > 0) break;
        if (link.state == .closing) {
            // All that `send` accepted went out: `close` may end the tasks.
            link.state = .ended;
            link.wake_waiters();
            return error.Closed;
        }
        try link.out_changed.wait(io, &link.mutex);
    } else return error.Closed;
    std.mem.swap(std.ArrayList(u8), batch, &link.out_bytes);
}
