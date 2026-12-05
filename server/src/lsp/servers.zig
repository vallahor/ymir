//! The process side of the language servers: one thread with a loop starts each server through
//! the sandbox layer (`guard.prepare` with the harness profile), its stdin and stdout on one end
//! of a socket pair; it watches the exit and reaps the server. Callers talk to a server on their
//! own thread through the other end (client.zig). There is no idle timer: a server lives until
//! its caller frees it, when the session's agent closes.
//!
//! POSIX only: the child wrapper gives a socket pair as stdio on POSIX systems only, so on
//! Windows every start is refused as unsupported.

const Servers = @This();

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Io = std.Io;
const Loop = @import("../loop/loop.zig");
const Event = Loop.Event;
const Token = Loop.Token;
const TimerId = Loop.TimerId;
const Clock = @import("../clock.zig").Clock;
const process = @import("../process/root.zig");
const Child = process.Child;
const End = process.Child.End;
const guard_module = @import("../sandbox/guard.zig");
const Guard = guard_module.Guard;
const Capabilities = guard_module.Capabilities;
const Profile = @import("../sandbox/profile.zig");
const fd_module = @import("../loop/fd.zig");
const Procs = @import("../harness/procs.zig");

gpa: std.mem.Allocator,
io: Io,
clock: Clock,
guard: Guard,
env: []const []const u8,
accepted: Capabilities,
self_exe: []const u8,

loop: Loop = undefined,
thread: ?std.Thread = null,
ready: Io.Event = .unset,
start_failed: bool = false,
// Protected by mutex, like posts to the loop.
quit: bool = false,
mutex: Io.Mutex = .init,
/// Broadcast under the mutex when a server ends (`Slot.end` is set).
ended: Io.Condition = .init,
slots: [SLOTS_MAX]Slot = @splat(.{}),

const IS_WINDOWS = builtin.os.tag == .windows;
pub const Fd = if (IS_WINDOWS) i32 else std.c.fd_t;

/// The most servers at once.
pub const SLOTS_MAX: u32 = 16;

const PARTS: Token = process.Child.TOKEN_SPAN;
const TOKEN_WAKE: Token = SLOTS_MAX * PARTS;

pub const ServerId = enum(u32) { _ };

/// Why a server did not start.
pub const Failure = union(enum) {
    /// Every slot holds a server.
    busy,
    /// No socket stdio on this system.
    unsupported,
    /// The sandbox lacks these capabilities and the user did not accept their absence.
    sandbox: Capabilities,
    socket: enum { create, nonblocking },
    start: process.Child.StartFailure,
};

pub const Launched = union(enum) {
    server: struct { id: ServerId, socket: Fd },
    failure: Failure,
};

/// What a caller sees of a server.
pub const State = struct {
    /// The server ended; `end` says how.
    ended: bool,
    end: ?End,
};

pub const Options = struct {
    gpa: std.mem.Allocator,
    io: Io,
    clock: Clock,
    guard: Guard,
    /// The environment every server gets (the sandbox keeps the keys its profile allows).
    env: []const []const u8,
    /// The missing sandbox capabilities the user accepted.
    accepted: Capabilities = .empty,
    self_exe: []const u8 = "",
};

const Phase = enum(u8) { free, start_pending, running, ended, releasing };

const Slot = struct {
    phase: Phase = .free,
    /// Set by the caller of `launch`, valid while it waits.
    argv: []const []const u8 = &.{},
    cwd: []const u8 = "",
    profile: ?Profile = null,
    // Shared under the mutex.
    end: ?End = null,
    failure: ?Failure = null,
    started: Io.Event = .unset,
    // The thread's side.
    child: Child = undefined,
    child_live: bool = false,
    socket: Fd = -1,
};

/// Starts the thread. `servers` must not move until `deinit`.
pub fn start(servers: *Servers, options: Options) error{ SystemResources, OutOfMemory }!void {
    servers.* = .{
        .gpa = options.gpa,
        .io = options.io,
        .clock = options.clock,
        .guard = options.guard,
        .env = options.env,
        .accepted = options.accepted,
        .self_exe = options.self_exe,
    };
    servers.thread = std.Thread.spawn(.{}, thread_main, .{servers}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.SystemResources,
    };
    servers.ready.waitUncancelable(servers.io);
    if (servers.start_failed) {
        servers.thread.?.join();
        servers.thread = null;
        return error.SystemResources;
    }
}

/// Ends every server and stops the thread. No caller may still talk to a server.
pub fn deinit(servers: *Servers) void {
    if (servers.thread) |thread| {
        // The loop must not observe quit and free its queue while this post is in progress.
        servers.lock();
        servers.wake_locked();
        servers.quit = true;
        servers.unlock();
        thread.join();
    }
    servers.* = undefined;
}

fn wake_locked(servers: *Servers) void {
    if (servers.quit) return;
    // A full queue already holds a wake: the thread scans every slot on each wake.
    servers.loop.post(TOKEN_WAKE) catch |err| switch (err) {
        error.QueueFull => {},
    };
}

fn lock(servers: *Servers) void {
    servers.mutex.lockUncancelable(servers.io);
}

fn unlock(servers: *Servers) void {
    servers.mutex.unlock(servers.io);
}

// Callers ---------------------------------------------------------------------------------

/// Starts a server and waits for the start. `argv` and `cwd` need to live only during the
/// call.
pub fn launch(
    servers: *Servers,
    argv: []const []const u8,
    cwd: []const u8,
    profile: ?Profile,
) Launched {
    if (IS_WINDOWS) return .{ .failure = .unsupported };
    assert(argv.len > 0);
    if (profile != null) servers.guard.await_ps();
    const stopped: Launched = .{ .failure = .{ .start = .{
        .reason = .system_resources,
        .code = 0,
    } } };
    const index = blk: {
        servers.lock();
        defer servers.unlock();
        if (servers.quit) return stopped;
        for (&servers.slots, 0..) |*slot, index| {
            if (slot.phase != .free) continue;
            slot.* = .{ .phase = .start_pending, .argv = argv, .cwd = cwd, .profile = profile };
            servers.wake_locked();
            break :blk index;
        }
        return .{ .failure = .busy };
    };
    const slot = &servers.slots[index];
    slot.started.waitUncancelable(servers.io);
    servers.lock();
    defer servers.unlock();
    slot.argv = &.{};
    slot.cwd = "";
    slot.profile = null;
    if (servers.quit) return stopped;
    if (slot.failure) |failure| {
        slot.phase = .releasing;
        servers.wake_locked();
        return .{ .failure = failure };
    }
    return .{ .server = .{ .id = @fromBackingInt(@intCast(index)), .socket = slot.socket } };
}

/// True while the server runs; false: it ended, and the caller frees it.
pub fn use(servers: *Servers, id: ServerId) bool {
    servers.lock();
    defer servers.unlock();
    return servers.slots[@backingInt(id)].phase == .running;
}

pub fn state(servers: *Servers, id: ServerId) State {
    servers.lock();
    defer servers.unlock();
    const slot = &servers.slots[@backingInt(id)];
    return .{ .ended = slot.phase == .ended, .end = slot.end };
}

/// How the server ended, after a wait of at most `timeout` for its end; null: it has not
/// ended by then.
pub fn wait_end(servers: *Servers, id: ServerId, timeout: Io.Timeout) ?End {
    const deadline = timeout.toDeadline(servers.io);
    servers.lock();
    defer servers.unlock();
    const slot = &servers.slots[@backingInt(id)];
    // Each pass is a wake-up from an end; the deadline bounds the loop.
    while (slot.end == null) {
        servers.ended.waitTimeout(servers.io, &servers.mutex, deadline) catch |err| switch (err) {
            error.Timeout, error.Canceled => return null,
        };
    }
    return slot.end;
}

/// Stops the server and frees its slot; its socket closes. The caller must not use the
/// id or the socket again.
pub fn free(servers: *Servers, id: ServerId) void {
    servers.lock();
    const slot = &servers.slots[@backingInt(id)];
    assert(slot.phase == .running or slot.phase == .ended);
    slot.phase = .releasing;
    servers.wake_locked();
    servers.unlock();
}

/// Waits until no server holds a slot or `timeout` elapses.
pub fn wait_empty(servers: *Servers, timeout: Io.Timeout) bool {
    servers.lock();
    defer servers.unlock();
    const waits_max = 64;
    for (0..waits_max) |_| {
        var n: u32 = 0;
        for (servers.slots) |slot| if (slot.phase != .free) {
            n += 1;
        };
        if (n == 0) return true;
        servers.ended.waitTimeout(servers.io, &servers.mutex, timeout) catch return false;
    }
    return false;
}

/// The servers that hold a slot, for tests and the status.
pub fn count(servers: *Servers) u32 {
    servers.lock();
    defer servers.unlock();
    var n: u32 = 0;
    for (servers.slots) |slot| {
        if (slot.phase != .free) n += 1;
    }
    return n;
}

// The thread -----------------------------------------------------------------------------

fn thread_main(servers: *Servers) void {
    servers.loop = Loop.init(servers.gpa, servers.io, servers.clock, .{ .post_max = 64 }) catch {
        servers.start_failed = true;
        servers.ready.set(servers.io);
        return;
    };
    servers.ready.set(servers.io);
    var events: [32]Event = undefined;
    while (true) {
        servers.lock();
        const quit = servers.quit;
        servers.unlock();
        if (quit) break;
        const ready = servers.loop.wait(&events, null) catch |err| switch (err) {
            error.WrongThread => unreachable,
            error.SystemResources => break,
        };
        for (ready) |ev| servers.dispatch(ev);
        servers.service();
    }
    // Stop new posts even if the loop ended because its wait failed.
    servers.lock();
    servers.quit = true;
    servers.unlock();
    for (0..SLOTS_MAX) |index| servers.release(index);
    // A caller still waiting on a start would never wake: release it (the contract says
    // none waits).
    for (&servers.slots) |*slot| slot.started.set(servers.io);
    servers.loop.deinit();
}

fn token(index: usize, part: Token) Token {
    return @as(Token, @intCast(index)) * PARTS + part;
}

fn dispatch(servers: *Servers, ev: Event) void {
    if (ev.token == TOKEN_WAKE) return;
    const index: usize = @intCast(ev.token / PARTS);
    if (index >= SLOTS_MAX) return;
    const slot = &servers.slots[index];
    if (!slot.child_live or !slot.child.owns(ev.token)) return;
    slot.child.handle(ev);
    const end = slot.child.end orelse return;
    servers.lock();
    defer servers.unlock();
    slot.end = end;
    if (slot.phase == .running) slot.phase = .ended;
    servers.ended.broadcast(servers.io);
}

/// Acts on what callers asked: starts and releases.
fn service(servers: *Servers) void {
    var starts: [SLOTS_MAX]bool = @splat(false);
    var releases: [SLOTS_MAX]bool = @splat(false);
    servers.lock();
    for (&servers.slots, 0..) |*slot, index| {
        switch (slot.phase) {
            .start_pending => starts[index] = true,
            .releasing => releases[index] = true,
            .free, .running, .ended => {},
        }
    }
    servers.unlock();
    for (0..SLOTS_MAX) |index| {
        if (releases[index]) {
            servers.release(index);
            servers.lock();
            servers.slots[index] = .{};
            servers.ended.broadcast(servers.io);
            servers.unlock();
        }
        if (starts[index]) servers.start_server(index);
    }
}

fn start_server(servers: *Servers, index: usize) void {
    const slot = &servers.slots[index];
    assert(!slot.child_live);
    var arena_state: std.heap.ArenaAllocator = .init(servers.gpa);
    defer arena_state.deinit();
    const failure = servers.spawn(arena_state.allocator(), index);
    servers.lock();
    slot.failure = failure;
    if (failure == null) slot.phase = .running;
    servers.unlock();
    slot.started.set(servers.io);
}

fn spawn(servers: *Servers, arena: std.mem.Allocator, index: usize) ?Failure {
    if (IS_WINDOWS) return .unsupported;
    const slot = &servers.slots[index];
    const pair = Procs.socket_pair_checked() catch |err| return switch (err) {
        error.Unsupported => .unsupported,
        error.Create => .{ .socket = .create },
        error.Nonblocking => .{ .socket = .nonblocking },
        error.CloseOnExec => .{ .start = .{ .reason = .system_resources, .code = 0 } },
    };
    defer fd_module.close(pair[1]);
    var missing: Capabilities = .empty;
    const prepared = guard_module.prepare(arena, &servers.guard, .{
        .profile = if (slot.profile) |*base| base else null,
        .options = .{
            .argv = slot.argv,
            .env = servers.env,
            .cwd = slot.cwd,
            .stdio = .{ .in_out = pair[1] },
        },
        .accepted = servers.accepted,
        .self_exe = servers.self_exe,
    }, &missing) catch |err| {
        fd_module.close(pair[0]);
        return switch (err) {
            error.CapabilityMissing => .{ .sandbox = missing },
            error.PathUnresolved => .{ .start = .{ .reason = .access_denied, .code = 0 } },
            error.OutOfMemory => .{ .start = .{ .reason = .system_resources, .code = 0 } },
        };
    };
    slot.child.start(servers.gpa, &servers.loop, prepared, token(index, 0));
    slot.child_live = true;
    if (slot.child.end) |end| {
        fd_module.close(pair[0]);
        return switch (end) {
            .failed_start => |start_failure| .{ .start = start_failure },
            // A start that did not fail has not ended yet: the exit comes as an event.
            .exited, .signaled, .crashed => unreachable,
        };
    }
    slot.socket = pair[0];
    return null;
}

/// Frees what the slot holds: a running server is killed and reaped.
fn release(servers: *Servers, index: usize) void {
    const slot = &servers.slots[index];
    if (slot.child_live) {
        slot.child.deinit();
        slot.child_live = false;
    }
    if (!IS_WINDOWS and slot.socket >= 0) fd_module.close(slot.socket);
    slot.socket = -1;
}

test "lsp start requests carry the profile by value" {
    try std.testing.expect(@FieldType(Slot, "profile") == ?Profile);
}

test {
    // The live tests skip on Windows; these references keep the code analyzed there.
    _ = &Servers.start;
    _ = &Servers.deinit;
    _ = &Servers.launch;
    _ = &Servers.use;
    _ = &Servers.state;
    _ = &Servers.free;
    _ = &Servers.count;
}
