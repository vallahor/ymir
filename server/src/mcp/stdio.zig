//! The stdio transport. Each server is a child started through the sandbox layer and the one
//! child wrapper: its own process group, an explicit environment, fd 0 and 1 on one end of a
//! Unix socket pair, stderr on the null device. One thread owns the loop and the children (it
//! reaps them and kills them at the end); the callers read and write their socket ends
//! directly, one newline-delimited JSON-RPC message at a time. Windows has no stdio server yet:
//! a start there is `Unsupported`.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Loop = @import("../loop/loop.zig");
const Event = Loop.Event;
const Token = Loop.Token;
const process = @import("../process/root.zig");
const Child = process.Child;
const fd_module = @import("../loop/fd.zig");
const guard_module = @import("../sandbox/guard.zig");
const Profile = @import("../sandbox/profile.zig");
const Clock = @import("../clock.zig").Clock;
const client_module = @import("client.zig");
const protocol = @import("protocol.zig");
const Error = client_module.Error;

const IS_WINDOWS = builtin.os.tag == .windows;
pub const Fd = if (IS_WINDOWS) i32 else std.c.fd_t;

/// The most stdio servers of one host.
pub const SERVERS_MAX: u32 = 16;
/// A waiting read or write checks its stop flag this often.
pub const POLL_MS: u32 = 10;
const READ_CHUNK = 64 * 1024;
const TOKEN_QUIT: Token = SERVERS_MAX * process.Child.TOKEN_SPAN;

comptime {
    assert(TOKEN_QUIT <= Loop.TOKEN_MAX);
}

pub const Spawn = struct {
    argv: []const []const u8,
    /// "NAME=value" entries; the server gets exactly these.
    env: []const []const u8,
    cwd: ?[]const u8 = null,
};

/// The sandbox a server starts under; null profile: the user turned the sandbox off.
pub const Sandbox = struct {
    guard: *const guard_module.Guard,
    profile: ?*const Profile,
    accepted: guard_module.Capabilities = .empty,
    self_exe: []const u8 = "",
};

/// The thread that owns the server children.
pub const Host = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    clock: Clock,
    spawns: []const Spawn = &.{},
    sandbox: ?Sandbox = null,
    thread: ?std.Thread = null,
    loop: Loop = undefined,
    loop_ready: bool = false,
    started: std.Io.Event = .unset,
    children: [SERVERS_MAX]Child = undefined,
    child_live: [SERVERS_MAX]bool = @splat(false),
    /// The caller's socket ends; -1: the server did not start.
    sockets: [SERVERS_MAX]Fd = @splat(-1),
    /// The server did not start because its program was not found.
    not_found: [SERVERS_MAX]bool = @splat(false),

    /// Starts every server and returns when each one started or failed. `host` must not move
    /// until `deinit`; `spawns` is read only during this call.
    pub fn start(
        host: *Host,
        gpa: std.mem.Allocator,
        io: std.Io,
        clock: Clock,
        spawns: []const Spawn,
        sandbox: ?Sandbox,
    ) error{SystemResources}!void {
        assert(spawns.len <= SERVERS_MAX);
        host.* = .{ .gpa = gpa, .io = io, .clock = clock, .spawns = spawns, .sandbox = sandbox };
        if (IS_WINDOWS or spawns.len == 0) return;
        if (sandbox) |sb| {
            if (sb.profile != null) sb.guard.await_ps();
        }
        host.thread = std.Thread.spawn(.{}, serve, .{host}) catch return error.SystemResources;
        host.started.waitUncancelable(io);
        host.spawns = &.{};
        if (!host.loop_ready) {
            host.thread.?.join();
            host.thread = null;
            return error.SystemResources;
        }
    }

    /// The caller's end of server `index`; null: it did not start.
    pub fn socket(host: *const Host, index: usize) ?Fd {
        const fd = host.sockets[index];
        return if (fd < 0) null else fd;
    }

    /// Server `index` did not start because its program was not found.
    pub fn program_not_found(host: *const Host, index: usize) bool {
        return host.not_found[index];
    }

    /// Kills and reaps every server, then closes the socket ends.
    pub fn deinit(host: *Host) void {
        if (host.thread) |thread| {
            host.loop.post(TOKEN_QUIT) catch unreachable;
            thread.join();
        }
        if (!IS_WINDOWS) for (host.sockets) |fd| {
            if (fd >= 0) fd_module.close(fd);
        };
        host.* = undefined;
    }

    fn serve(host: *Host) void {
        host.loop = Loop.init(host.gpa, host.io, host.clock, .{ .post_max = 16 }) catch {
            host.started.set(host.io);
            return;
        };
        defer host.loop.deinit();
        host.loop_ready = true;
        for (host.spawns, 0..) |spawn, index| host.start_one(index, spawn);
        host.started.set(host.io);
        var events: [16]Event = undefined;
        var running = true;
        while (running) {
            const ready = host.loop.wait(&events, null) catch break;
            for (ready) |ev| {
                if (ev.token == TOKEN_QUIT) {
                    running = false;
                    continue;
                }
                const index = ev.token / process.Child.TOKEN_SPAN;
                if (index < SERVERS_MAX and host.child_live[index]) host.children[index].handle(ev);
            }
        }
        for (&host.children, host.child_live) |*child, live| {
            if (live) child.deinit();
        }
    }

    fn start_one(host: *Host, index: usize, spawn: Spawn) void {
        if (IS_WINDOWS) return;
        const pair = socket_pair() orelse return;
        var arena_state: std.heap.ArenaAllocator = .init(host.gpa);
        defer arena_state.deinit();
        var options: process.Child.Options = .{
            .argv = spawn.argv,
            .env = spawn.env,
            .cwd = spawn.cwd,
            .stdio = .{ .in_out = pair[1], .err = null },
        };
        if (host.sandbox) |sandbox| {
            var missing: guard_module.Capabilities = .empty;
            options = guard_module.prepare(arena_state.allocator(), sandbox.guard, .{
                .profile = sandbox.profile,
                .options = options,
                .accepted = sandbox.accepted,
                .self_exe = sandbox.self_exe,
            }, &missing) catch {
                fd_module.close_pair(pair);
                return;
            };
        }
        const child = &host.children[index];
        child.start(host.gpa, &host.loop, options, @intCast(index * process.Child.TOKEN_SPAN));
        host.child_live[index] = true;
        fd_module.close(pair[1]);
        if (child.end) |end| {
            host.not_found[index] = end == .failed_start and end.failed_start.reason == .not_found;
            fd_module.close(pair[0]);
            return;
        }
        host.sockets[index] = pair[0];
    }
};

/// A Unix socket pair: [0] the caller's end (non-blocking), [1] the server's. Both close on
/// exec; macOS: no SIGPIPE on the caller's end.
fn socket_pair() ?[2]Fd {
    if (IS_WINDOWS) return null;
    const c = std.c;
    var pair: [2]Fd = undefined;
    if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &pair) != 0) return null;
    fd_module.set_cloexec(pair[0]) catch {
        fd_module.close_pair(pair);
        return null;
    };
    fd_module.set_cloexec(pair[1]) catch {
        fd_module.close_pair(pair);
        return null;
    };
    fd_module.set_nonblock(pair[0]) catch {
        fd_module.close_pair(pair);
        return null;
    };
    if (builtin.os.tag.isDarwin()) {
        const SO_NOSIGPIPE: c_int = 0x1022;
        const on: c_int = 1;
        _ = c.setsockopt(pair[0], c.SOL.SOCKET, SO_NOSIGPIPE, std.mem.asBytes(&on), @sizeOf(c_int));
    }
    return pair;
}

/// Newline-delimited messages on one non-blocking socket end. Not shared: the client holds
/// its lock around every use.
pub const LineChannel = struct {
    gpa: std.mem.Allocator,
    clock: Clock,
    fd: Fd,
    message_bytes: u32,
    /// Bytes read past the last message.
    pending: std.ArrayList(u8) = .empty,
    /// The stream ended or failed: every later use is Closed.
    closed: bool = false,

    pub fn deinit(line: *LineChannel) void {
        line.pending.deinit(line.gpa);
        line.* = undefined;
    }

    pub fn channel(line: *LineChannel) client_module.Channel {
        return .{ .context = line, .vtable = &vtable };
    }

    const vtable: client_module.Channel.VTable = .{ .send = send, .receive = receive };

    fn wait_ms(line: *const LineChannel, deadline_ns: u64) i32 {
        const now = line.clock.monotonic_ns();
        if (now >= deadline_ns) return 0;
        const left = (deadline_ns - now + std.time.ns_per_ms - 1) / std.time.ns_per_ms;
        return @intCast(@min(left, POLL_MS));
    }

    fn send(
        context: *anyopaque,
        bytes: []const u8,
        _: protocol.Outgoing,
        deadline_ns: u64,
    ) Error!void {
        if (IS_WINDOWS) return error.Unsupported;
        const line: *LineChannel = @ptrCast(@alignCast(context));
        if (line.closed) return error.Closed;
        // A message holds no raw line feed: JSON escapes it inside strings.
        if (std.mem.findScalar(u8, bytes, '\n') != null) return error.Protocol;
        var parts = [_][]const u8{ bytes, "\n" };
        for (&parts) |*part| {
            var rest = part.*;
            // Each pass writes bytes or waits up to POLL_MS; the deadline bounds the waits.
            while (rest.len > 0) {
                const flags: u32 = if (builtin.os.tag == .linux) std.c.MSG.NOSIGNAL else 0;
                const n = std.c.send(line.fd, rest.ptr, rest.len, flags);
                if (n > 0) {
                    rest = rest[@intCast(n)..];
                    continue;
                }
                switch (std.c.errno(n)) {
                    .INTR => continue,
                    .AGAIN => {
                        const wait = line.wait_ms(deadline_ns);
                        if (wait == 0) return error.Timeout;
                        var poll_fd = [1]std.c.pollfd{
                            .{ .fd = line.fd, .events = std.c.POLL.OUT, .revents = 0 },
                        };
                        _ = std.c.poll(&poll_fd, 1, wait);
                    },
                    else => {
                        line.closed = true;
                        return error.Closed;
                    },
                }
            }
        }
    }

    fn receive(
        context: *anyopaque,
        arena: std.mem.Allocator,
        deadline_ns: u64,
        stop: *const std.atomic.Value(bool),
    ) Error![]const u8 {
        if (IS_WINDOWS) return error.Unsupported;
        const line: *LineChannel = @ptrCast(@alignCast(context));
        while (true) {
            if (line.take(arena)) |message| {
                const bytes = try message;
                if (bytes.len == 0) continue;
                return bytes;
            }
            if (line.pending.items.len > line.message_bytes) return error.Limit;
            if (line.closed) return error.Closed;
            // The deadline comes before the stop: at the startup deadline the start of the
            // servers also sets the stop, and a thread that wakes late must read a timeout.
            const wait = line.wait_ms(deadline_ns);
            if (wait == 0) return error.Timeout;
            if (stop.load(.acquire)) return error.Interrupted;
            var poll_fd = [1]std.c.pollfd{
                .{ .fd = line.fd, .events = std.c.POLL.IN, .revents = 0 },
            };
            if (std.c.poll(&poll_fd, 1, wait) <= 0) continue;
            try line.pending.ensureUnusedCapacity(line.gpa, READ_CHUNK);
            const free = line.pending.unusedCapacitySlice();
            const n = std.c.read(line.fd, free.ptr, @min(free.len, READ_CHUNK));
            if (n > 0) {
                line.pending.items.len += @intCast(n);
                continue;
            }
            if (n < 0) switch (std.c.errno(n)) {
                .AGAIN, .INTR => continue,
                else => {},
            };
            line.closed = true;
        }
    }

    /// The next whole line, without its line feed (and a carriage return before it).
    fn take(line: *LineChannel, arena: std.mem.Allocator) ?Error![]const u8 {
        const items = line.pending.items;
        const end = std.mem.findScalar(u8, items, '\n') orelse return null;
        if (end > line.message_bytes) return error.Limit;
        var text = items[0..end];
        if (text.len > 0 and text[text.len - 1] == '\r') text = text[0 .. text.len - 1];
        const copy = arena.dupe(u8, text) catch return error.OutOfMemory;
        const rest = items.len - end - 1;
        @memmove(items[0..rest], items[end + 1 ..]);
        line.pending.shrinkRetainingCapacity(rest);
        return copy;
    }
};
