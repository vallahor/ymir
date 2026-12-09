//! The bell: a UDP socket on 127.0.0.1 that a writer rings after it commits a row, so the
//! reader looks again at once instead of polling. A ring carries no data and can be lost;
//! the row is the message. Every wait therefore also ends after a slice and reads again,
//! so a lost ring costs one slice, never a lost message.

const Bell = @This();

const std = @import("std");
const net = std.Io.net;
const builtin = @import("builtin");
const Loop = @import("../loop/loop.zig");

pub const Watch = switch (builtin.os.tag) {
    .windows => SignalWatch,
    else => ReadinessWatch,
};

const ReadinessWatch = struct {
    pub fn start(_: *ReadinessWatch, bell: *Bell, loop: *Loop, key: Loop.Token) Loop.Error!void {
        try loop.watch_fd(bell.socket.handle, .{ .read = true }, key);
    }

    pub fn stop(_: *ReadinessWatch, bell: *Bell, loop: *Loop) void {
        loop.unwatch_fd(bell.socket.handle) catch |err| std.log.warn(
            "subagents: the bell unwatch failed: {t}",
            .{err},
        );
    }

    pub fn drain(_: *ReadinessWatch, bell: *Bell) void {
        const rings_max = 64;
        var buffer: [16]u8 = undefined;
        for (0..rings_max) |_| {
            const count = std.c.recv(bell.socket.handle, &buffer, buffer.len, std.c.MSG.DONTWAIT);
            if (count <= 0) break;
        }
    }
};

const SignalWatch = struct {
    task: ?std.Io.Future(void) = null,
    signal: Loop.SignalId = undefined,

    const Error = error{ WrongThread, TooManySignals, ConcurrencyUnavailable };

    pub fn start(watch: *SignalWatch, bell: *Bell, loop: *Loop, key: Loop.Token) Error!void {
        const signal = try loop.signal_register(key);
        errdefer loop.signal_unregister(signal) catch unreachable;
        watch.task = try loop.io.concurrent(receive_rings, .{ bell, loop, signal });
        watch.signal = signal;
    }

    pub fn stop(watch: *SignalWatch, _: *Bell, loop: *Loop) void {
        if (watch.task) |*task| {
            task.cancel(loop.io);
            loop.signal_unregister(watch.signal) catch unreachable;
            watch.task = null;
        }
    }

    pub fn drain(_: *SignalWatch, _: *Bell) void {}

    fn receive_rings(bell: *Bell, loop: *Loop, signal: Loop.SignalId) void {
        var buffer: [16]u8 = undefined;
        // One cancellable receive at a time for the life of the watch. The wait consumes
        // the datagram before it signals the loop, so the loop does not read it again.
        while (true) {
            _ = bell.socket.receive(loop.io, &buffer) catch |err| switch (err) {
                error.Canceled => return,
                else => {
                    std.log.warn("subagents: the bell receive failed: {t}", .{err});
                    return;
                },
            };
            loop.signal(signal);
        }
    }
};

socket: net.Socket,

/// The longest a wait sleeps before it reads the rows again (a lost ring costs this much).
pub const SLICE_MS: i64 = 500;

/// Binds a new bell on an ephemeral port of 127.0.0.1.
pub fn open(io: std.Io) !Bell {
    const address = net.IpAddress.parseIp4("127.0.0.1", 0) catch unreachable;
    const socket = try address.bind(io, .{ .mode = .dgram });
    return .{ .socket = socket };
}

pub fn close(bell: *Bell, io: std.Io) void {
    bell.socket.close(io);
    bell.* = undefined;
}

pub fn port(bell: *const Bell) u16 {
    return bell.socket.address.getPort();
}

/// Waits up to `timeout_ms` for a ring; true when one came. Rings that came before are
/// taken too, so one wait answers many rings.
pub fn wait(bell: *Bell, io: std.Io, timeout_ms: i64) bool {
    var buffer: [16]u8 = undefined;
    const timeout: std.Io.Timeout = .{ .duration = .{
        .raw = .fromMilliseconds(@max(timeout_ms, 0)),
        .clock = .awake,
    } };
    // A timeout is the normal "no ring"; a socket failure answers the same, because the
    // caller reads its row again after each wait.
    _ = bell.socket.receiveTimeout(io, &buffer, timeout) catch return false;
    // Drain what is already there without a wait.
    var drained: u32 = 0;
    while (drained < 64) : (drained += 1) {
        _ = bell.socket.receiveTimeout(io, &buffer, .{ .duration = .{
            .raw = .fromMilliseconds(0),
            .clock = .awake,
        } }) catch break;
    }
    return true;
}

/// Rings the bell at `to_port` from this socket. A failed send is not an error: the
/// reader's slice reads the row anyway.
pub fn ring(bell: *const Bell, io: std.Io, to_port: u16) void {
    const address = net.IpAddress.parseIp4("127.0.0.1", to_port) catch unreachable;
    bell.socket.send(io, &address, "r") catch |err|
        std.log.debug("bell: the ring to port {d} failed: {t}", .{ to_port, err });
}

/// Waits for a row: calls `found` until it gives a value, between bell waits of at most
/// `SLICE_MS`, until `timeout_ms` passes. This one helper replaces every reply polling loop.
/// `found` is `fn (context) E!?T`.
pub fn await_row(
    comptime T: type,
    comptime E: type,
    comptime Context: type,
    io: std.Io,
    bell: *Bell,
    timeout_ms: i64,
    context: Context,
    comptime found: fn (Context) E!?T,
) E!?T {
    const start = std.Io.Timestamp.now(io, .awake);
    const rounds_max: u64 = @intCast(@divFloor(@max(timeout_ms, 0), 1) + 2);
    var round: u64 = 0;
    while (round < rounds_max) : (round += 1) {
        if (try found(context)) |value| return value;
        const spent: i64 = @intCast(@divFloor(
            start.durationTo(std.Io.Timestamp.now(io, .awake)).nanoseconds,
            std.time.ns_per_ms,
        ));
        const left = timeout_ms - spent;
        if (left <= 0) return null;
        _ = bell.wait(io, @min(left, SLICE_MS));
    }
    return null;
}

const testing = std.testing;

test "subagents bell: a ring wakes a wait; no ring times out" {
    const io = testing.io;
    var a = try Bell.open(io);
    defer a.close(io);
    var b = try Bell.open(io);
    defer b.close(io);
    try testing.expect(a.port() != 0);
    try testing.expect(!a.wait(io, 10));
    b.ring(io, a.port());
    b.ring(io, a.port());
    try testing.expect(a.wait(io, 2000));
    // Both rings were taken by the one wait.
    try testing.expect(!a.wait(io, 10));
}

const Box = struct {
    value: std.atomic.Value(u32) = .init(0),

    fn get(box: *Box) error{}!?u32 {
        const value = box.value.load(.acquire);
        return if (value == 0) null else value;
    }
};

fn set_and_ring(box: *Box, bell_port: u16) void {
    const io = testing.io;
    var other = Bell.open(io) catch return;
    defer other.close(io);
    box.value.store(7, .release);
    other.ring(io, bell_port);
}

test "subagents bell: await_row returns the row after a ring, null after the timeout" {
    const io = testing.io;
    var bell = try Bell.open(io);
    defer bell.close(io);
    var box: Box = .{};
    const missing = try await_row(u32, error{}, *Box, io, &bell, 20, &box, Box.get);
    try testing.expectEqual(@as(?u32, null), missing);
    const thread = try std.Thread.spawn(.{}, set_and_ring, .{ &box, bell.port() });
    const got = try await_row(u32, error{}, *Box, io, &bell, 5000, &box, Box.get);
    thread.join();
    try testing.expectEqual(@as(?u32, 7), got);
}
