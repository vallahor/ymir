//! The process side of the language servers: one thread with a loop starts each server through
//! the sandbox layer (`guard.prepare` with the harness profile), its stdin and stdout on one end
//! of a socket pair; it watches the exit, reaps the server and stops a server that stayed idle
//! too long. Callers talk to a server on their own thread through the other end (client.zig):
//! a caller marks a server busy while it talks, so the idle stop never cuts a request.
//!
//! POSIX only: the child wrapper gives a socket pair as stdio on POSIX systems only, so on
//! Windows every start is refused as unsupported.
const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Io = std.Io;
const loop_module = @import("../loop/loop.zig");
const Loop = loop_module.Loop;
const Event = loop_module.Event;
const Token = loop_module.Token;
const TimerId = loop_module.TimerId;
const Clock = @import("../clock.zig").Clock;
const process = @import("../process/root.zig");
const Child = process.Child;
const End = process.child.End;
const guard_module = @import("../sandbox/guard.zig");
const Guard = guard_module.Guard;
const Capabilities = guard_module.Capabilities;
const Profile = @import("../sandbox/profile.zig").Profile;
const fd_module = @import("../loop/fd.zig");
const procs = @import("../harness/procs.zig");

const IS_WINDOWS = builtin.os.tag == .windows;
pub const Fd = if (IS_WINDOWS) i32 else std.c.fd_t;

/// The most servers at once.
pub const SLOTS_MAX: u32 = 16;
/// A server idle this long is stopped; the next call starts a fresh one.
pub const IDLE_NS_DEFAULT: u64 = 10 * std.time.ns_per_min;
/// A stop asks the group to end, then kills it after this.
const GRACE_NS: u64 = 500 * std.time.ns_per_ms;
/// The idle check runs at most this far apart, and at least this close.
const SWEEP_NS_MAX: u64 = std.time.ns_per_s;
const SWEEP_NS_MIN: u64 = 5 * std.time.ns_per_ms;
/// The LSP exit notification, sent before an idle stop so a server can end cleanly.
const EXIT_FRAME = "Content-Length: 33\r\n\r\n{\"jsonrpc\":\"2.0\",\"method\":\"exit\"}";

const PARTS: Token = process.child.TOKEN_SPAN;
const TOKEN_WAKE: Token = SLOTS_MAX * PARTS;
const TOKEN_SWEEP: Token = TOKEN_WAKE + 1;

comptime {
    assert(EXIT_FRAME.len - std.mem.find(u8, EXIT_FRAME, "{").? == 33);
}

pub const ServerId = enum(u32) { _ };

/// Why a server did not start.
pub const Failure = union(enum) {
    /// Every slot holds a server.
    busy,
    /// No socket stdio on this system.
    unsupported,
    /// The sandbox lacks these capabilities and the user did not accept their absence.
    sandbox: Capabilities,
    start: process.child.StartFailure,
};

pub const Launched = union(enum) {
    server: struct { id: ServerId, socket: Fd },
    failure: Failure,
};

/// What a caller sees of a server.
pub const State = struct {
    /// The server ended; `end` says how.
    ended: bool,
    /// The idle stop ended it (or is ending it).
    idled: bool,
    end: ?End,
};

pub const Options = struct {
    gpa: std.mem.Allocator,
    io: Io,
    clock: Clock,
    guard: Guard,
    /// The sandbox profile; null: the sandbox is off. Must outlive the thread.
    profile: ?*const Profile,
    /// The environment every server gets (the sandbox keeps the keys its profile allows).
    env: []const []const u8,
    /// The missing sandbox capabilities the user accepted.
    accepted: Capabilities = .empty,
    self_exe: []const u8 = "",
    /// 0: servers are never stopped for idleness.
    idle_ns: u64 = IDLE_NS_DEFAULT,
};

const Phase = enum(u8) { free, start_pending, running, ended, releasing };

const Slot = struct {
    phase: Phase = .free,
    /// Set by the caller of `launch`, valid while it waits.
    argv: []const []const u8 = &.{},
    cwd: []const u8 = "",
    // Shared under the mutex.
    busy: bool = false,
    last_used_ns: u64 = 0,
    stop_asked: bool = false,
    idled: bool = false,
    end: ?End = null,
    failure: ?Failure = null,
    started: Io.Event = .unset,
    // The thread's side.
    child: Child = undefined,
    child_live: bool = false,
    socket: Fd = -1,
    stopping: bool = false,
};

pub const Servers = struct {
    gpa: std.mem.Allocator,
    io: Io,
    clock: Clock,
    guard: Guard,
    profile: ?*const Profile,
    env: []const []const u8,
    accepted: Capabilities,
    self_exe: []const u8,
    idle_ns: u64,

    loop: Loop = undefined,
    thread: ?std.Thread = null,
    ready: Io.Event = .unset,
    start_failed: bool = false,
    quit: std.atomic.Value(bool) = .init(false),
    mutex: Io.Mutex = .init,
    slots: [SLOTS_MAX]Slot = @splat(.{}),

    /// Starts the thread. `servers` must not move until `deinit`.
    pub fn start(servers: *Servers, options: Options) error{ SystemResources, OutOfMemory }!void {
        servers.* = .{
            .gpa = options.gpa,
            .io = options.io,
            .clock = options.clock,
            .guard = options.guard,
            .profile = options.profile,
            .env = options.env,
            .accepted = options.accepted,
            .self_exe = options.self_exe,
            .idle_ns = options.idle_ns,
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
            servers.quit.store(true, .release);
            servers.wake();
            thread.join();
        }
        servers.* = undefined;
    }

    fn wake(servers: *Servers) void {
        // A full queue already holds a wake: the thread scans every slot on each wake.
        servers.loop.post(TOKEN_WAKE) catch {};
    }

    fn lock(servers: *Servers) void {
        servers.mutex.lockUncancelable(servers.io);
    }

    fn unlock(servers: *Servers) void {
        servers.mutex.unlock(servers.io);
    }

    // Callers ---------------------------------------------------------------------------------

    /// Starts a server and waits for the start. A started server is busy for the caller: it
    /// calls `done_with` after its first exchange. `argv` and `cwd` need to live only during
    /// the call.
    pub fn launch(servers: *Servers, argv: []const []const u8, cwd: []const u8) Launched {
        if (IS_WINDOWS) return .{ .failure = .unsupported };
        assert(argv.len > 0);
        const index = blk: {
            servers.lock();
            defer servers.unlock();
            for (&servers.slots, 0..) |*slot, index| {
                if (slot.phase != .free) continue;
                slot.* = .{ .phase = .start_pending, .argv = argv, .cwd = cwd, .busy = true };
                break :blk index;
            }
            return .{ .failure = .busy };
        };
        servers.wake();
        const slot = &servers.slots[index];
        slot.started.waitUncancelable(servers.io);
        servers.lock();
        defer servers.unlock();
        slot.argv = &.{};
        slot.cwd = "";
        if (slot.failure) |failure| {
            slot.phase = .releasing;
            servers.wake();
            return .{ .failure = failure };
        }
        slot.last_used_ns = servers.clock.monotonic_ns();
        return .{ .server = .{ .id = @fromBackingInt(@intCast(index)), .socket = slot.socket } };
    }

    /// Marks a running server busy for one exchange; false: it ended or is stopping, and the
    /// caller frees it.
    pub fn use(servers: *Servers, id: ServerId) bool {
        servers.lock();
        defer servers.unlock();
        const slot = &servers.slots[@backingInt(id)];
        if (slot.phase != .running or slot.stop_asked) return false;
        slot.busy = true;
        return true;
    }

    /// Ends one exchange: the idle time counts from now.
    pub fn done_with(servers: *Servers, id: ServerId) void {
        servers.lock();
        defer servers.unlock();
        const slot = &servers.slots[@backingInt(id)];
        slot.busy = false;
        slot.last_used_ns = servers.clock.monotonic_ns();
    }

    pub fn state(servers: *Servers, id: ServerId) State {
        servers.lock();
        defer servers.unlock();
        const slot = &servers.slots[@backingInt(id)];
        return .{ .ended = slot.phase == .ended, .idled = slot.idled, .end = slot.end };
    }

    /// Stops the server and frees its slot; its socket closes. The caller must not use the
    /// id or the socket again.
    pub fn free(servers: *Servers, id: ServerId) void {
        servers.lock();
        const slot = &servers.slots[@backingInt(id)];
        assert(slot.phase == .running or slot.phase == .ended);
        slot.phase = .releasing;
        slot.busy = false;
        servers.unlock();
        servers.wake();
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
        if (servers.idle_ns > 0) servers.arm_sweep();
        var events: [32]Event = undefined;
        while (!servers.quit.load(.acquire)) {
            const ready = servers.loop.wait(&events, null) catch |err| switch (err) {
                error.WrongThread => unreachable,
                error.SystemResources => break,
            };
            for (ready) |ev| servers.dispatch(ev);
            servers.service();
        }
        for (0..SLOTS_MAX) |index| servers.release(index);
        // A caller still waiting on a start would never wake: release it (the contract says
        // none waits).
        for (&servers.slots) |*slot| slot.started.set(servers.io);
        servers.loop.deinit();
    }

    fn arm_sweep(servers: *Servers) void {
        const every = std.math.clamp(servers.idle_ns / 4, SWEEP_NS_MIN, SWEEP_NS_MAX);
        // No timer: idle servers stay until a call or the end; nothing else depends on it.
        _ = servers.loop.timer_after(every, TOKEN_SWEEP) catch null;
    }

    fn token(index: usize, part: Token) Token {
        return @as(Token, @intCast(index)) * PARTS + part;
    }

    fn dispatch(servers: *Servers, ev: Event) void {
        if (ev.token == TOKEN_WAKE) return;
        if (ev.token == TOKEN_SWEEP) {
            servers.sweep();
            servers.arm_sweep();
            return;
        }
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
                servers.unlock();
            }
            if (starts[index]) servers.start_server(index);
        }
    }

    /// Stops each server idle for `idle_ns`: the exit notification, then a stop of its group.
    fn sweep(servers: *Servers) void {
        const now = servers.clock.monotonic_ns();
        var stops: [SLOTS_MAX]bool = @splat(false);
        servers.lock();
        for (&servers.slots, 0..) |*slot, index| {
            if (slot.phase != .running or slot.busy or slot.stop_asked) continue;
            if (now -| slot.last_used_ns < servers.idle_ns) continue;
            slot.stop_asked = true;
            slot.idled = true;
            stops[index] = true;
        }
        servers.unlock();
        for (0..SLOTS_MAX) |index| {
            if (!stops[index]) continue;
            const slot = &servers.slots[index];
            if (!IS_WINDOWS and slot.socket >= 0) send_now(slot.socket, EXIT_FRAME);
            if (slot.child_live) slot.child.cancel(GRACE_NS);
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
        const pair = procs.socket_pair() orelse return .{ .start = .{ .reason = .system_resources, .code = 0 } };
        defer fd_module.close(pair[1]);
        var missing: Capabilities = .empty;
        const prepared = guard_module.prepare(arena, &servers.guard, .{
            .profile = servers.profile,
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
};

/// One non-blocking send: what does not fit now is dropped (the stop follows anyway).
fn send_now(socket: Fd, bytes: []const u8) void {
    const flags: u32 = if (builtin.os.tag == .linux) std.c.MSG.NOSIGNAL else 0;
    _ = std.c.send(socket, bytes.ptr, bytes.len, flags);
}

test {
    // The live tests skip on Windows; these references keep the code analyzed there.
    _ = &Servers.start;
    _ = &Servers.deinit;
    _ = &Servers.launch;
    _ = &Servers.use;
    _ = &Servers.done_with;
    _ = &Servers.state;
    _ = &Servers.free;
    _ = &Servers.count;
}
