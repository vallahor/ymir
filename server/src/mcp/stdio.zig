//! The stdio transport. Each server is a child started through the sandbox layer and the one
//! child wrapper: its own process group, an explicit environment, fd 0 and 1 on one end of a
//! Unix socket pair, stderr on a non-blocking pipe drained into a bounded ring buffer on the
//! host loop thread. One thread owns the loop and the children (it reaps them, stops failed
//! servers individually, and kills remaining children at the end); the callers read and write
//! their socket ends directly, one newline-delimited JSON-RPC message at a time. Windows has
//! no stdio server yet: a start there is `Unsupported`.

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
/// Fixed ring buffer size for each stdio server's captured stderr diagnostics.
pub const STDERR_RING_BYTES: usize = 4096;
/// Bounded grace timeout before force-killing a stdio child on close/shutdown (~2.5 s).
pub const CLOSE_TIMEOUT_MS: u64 = 2_500;
pub const CLOSE_TIMEOUT_NS: u64 = CLOSE_TIMEOUT_MS * std.time.ns_per_ms;
/// A waiting read or write checks its stop flag this often.
pub const POLL_MS: u32 = 10;
const READ_CHUNK = 64 * 1024;
const STDERR_READ_CHUNK = 1024;
const STDERR_READS_PER_EVENT: u32 = 32;
const TOKEN_STDERR_BASE: Token = SERVERS_MAX * process.Child.TOKEN_SPAN;
const TOKEN_STOP_BASE: Token = TOKEN_STDERR_BASE + SERVERS_MAX;
const TOKEN_QUIT: Token = TOKEN_STOP_BASE + SERVERS_MAX;

comptime {
    assert(TOKEN_QUIT <= Loop.TOKEN_MAX);
}
/// Fixed-capacity ring buffer storing the most recent `STDERR_RING_BYTES` bytes of child stderr.
pub const StderrRing = struct {
    buf: [STDERR_RING_BYTES]u8 = undefined,
    head: usize = 0,
    len: usize = 0,

    pub fn push(ring: *StderrRing, data: []const u8) void {
        if (data.len == 0) return;
        const src = if (data.len >= STDERR_RING_BYTES)
            data[data.len - STDERR_RING_BYTES ..]
        else
            data;
        if (src.len == STDERR_RING_BYTES) {
            @memcpy(&ring.buf, src);
            ring.head = 0;
            ring.len = STDERR_RING_BYTES;
            return;
        }
        const first = @min(src.len, STDERR_RING_BYTES - ring.head);
        @memcpy(ring.buf[ring.head .. ring.head + first], src[0..first]);
        const rest = src.len - first;
        if (rest > 0) {
            @memcpy(ring.buf[0..rest], src[first..]);
        }
        ring.head = (ring.head + src.len) % STDERR_RING_BYTES;
        ring.len = @min(STDERR_RING_BYTES, ring.len + src.len);
    }

    /// Copies the stored bytes in chronological order into `out` (taking the newest tail if
    /// `out.len < ring.len`) and returns the written slice.
    pub fn copy_raw(ring: *const StderrRing, out: []u8) []u8 {
        if (ring.len == 0 or out.len == 0) return out[0..0];
        const take_len = @min(ring.len, out.len);
        const start = (ring.head + STDERR_RING_BYTES - take_len) % STDERR_RING_BYTES;
        const first = @min(take_len, STDERR_RING_BYTES - start);
        @memcpy(out[0..first], ring.buf[start .. start + first]);
        const rest = take_len - first;
        if (rest > 0) {
            @memcpy(out[first .. first + rest], ring.buf[0..rest]);
        }
        return out[0..take_len];
    }

    /// Returns the sanitized tail of captured stderr inside `out`.
    pub fn sanitized_tail(ring: *const StderrRing, out: []u8) []u8 {
        var raw_buf: [STDERR_RING_BYTES]u8 = undefined;
        const raw = ring.copy_raw(&raw_buf);
        return sanitize_stderr(raw, out);
    }
};

/// Sanitizes captured child stderr into `out`: strips ANSI escape sequences and non-printable
/// control characters (preserving `\n` and `\t`), drops invalid UTF-8 bytes (including wrapped
/// leading continuation bytes), redacts common secret/env assignments and bearer/API tokens,
/// and returns the newest tail that fits in `out` on a valid UTF-8 boundary.
pub fn sanitize_stderr(raw: []const u8, out: []u8) []u8 {
    if (raw.len == 0 or out.len == 0) return out[0..0];
    var clean_buf: [STDERR_RING_BYTES]u8 = undefined;
    var clean_len: usize = 0;
    // Skip any leading UTF-8 continuation bytes left over from ring wrap-around.
    var i: usize = 0;
    while (i < raw.len and (raw[i] & 0xC0) == 0x80) : (i += 1) {}
    while (i < raw.len and clean_len < clean_buf.len) {
        const b = raw[i];
        if (b == 0x1b) {
            i = skip_ansi(raw, i);
            continue;
        }
        if (b == '\n' or b == '\t') {
            clean_buf[clean_len] = b;
            clean_len += 1;
            i += 1;
            continue;
        }
        if (b < 0x20 or b == 0x7f) {
            i += 1;
            continue;
        }
        if (b < 0x80) {
            clean_buf[clean_len] = b;
            clean_len += 1;
            i += 1;
            continue;
        }
        const seq_len = std.unicode.utf8ByteSequenceLength(b) catch {
            i += 1;
            continue;
        };
        if (i + seq_len > raw.len) {
            i += 1;
            continue;
        }
        const cp = std.unicode.utf8Decode(raw[i .. i + seq_len]) catch {
            i += 1;
            continue;
        };
        i += seq_len;
        if (cp >= 0x0080 and cp <= 0x009f) continue;
        if (clean_len + seq_len > clean_buf.len) break;
        @memcpy(clean_buf[clean_len .. clean_len + seq_len], raw[i - seq_len .. i]);
        clean_len += seq_len;
    }

    var redacted_buf: [STDERR_RING_BYTES * 2]u8 = undefined;
    const redacted = redact_secrets(clean_buf[0..clean_len], &redacted_buf);
    if (redacted.len <= out.len) {
        @memcpy(out[0..redacted.len], redacted);
        return out[0..redacted.len];
    }
    var tail_start = redacted.len - out.len;
    while (tail_start < redacted.len and (redacted[tail_start] & 0xC0) == 0x80) {
        tail_start += 1;
    }
    const tail_len = redacted.len - tail_start;
    @memcpy(out[0..tail_len], redacted[tail_start..]);
    return out[0..tail_len];
}

fn skip_ansi(raw: []const u8, start: usize) usize {
    var i = start + 1;
    if (i >= raw.len) return i;
    switch (raw[i]) {
        '[' => {
            i += 1;
            while (i < raw.len) : (i += 1) {
                if (raw[i] >= 0x40 and raw[i] <= 0x7e) return i + 1;
            }
            return i;
        },
        ']' => {
            i += 1;
            while (i < raw.len) : (i += 1) {
                if (raw[i] == 0x07) return i + 1;
                if (raw[i] == 0x1b and i + 1 < raw.len and raw[i + 1] == '\\') return i + 2;
            }
            return i;
        },
        else => return i + 1,
    }
}

const REDACTED = "[REDACTED]";

fn redact_secrets(src: []const u8, out: []u8) []u8 {
    var w: usize = 0;
    var i: usize = 0;
    while (i < src.len and w < out.len) {
        const at_boundary = i == 0 or !is_ident_char(src[i - 1]);
        if (at_boundary) {
            if (match_auth_scheme(src, i)) |scheme_end| {
                w = append_bounded(out, w, src[i..scheme_end]);
                i = scheme_end;
                while (i < src.len and (src[i] == ' ' or src[i] == '\t')) : (i += 1) {
                    w = append_bounded(out, w, src[i .. i + 1]);
                }
                const val_end = scan_secret_value(src, i);
                if (val_end > i) {
                    w = append_bounded(out, w, REDACTED);
                    i = val_end;
                }
                continue;
            }
            if (match_token_prefix(src, i)) |tok_end| {
                w = append_bounded(out, w, REDACTED);
                i = tok_end;
                continue;
            }
            if (match_sensitive_assignment(src, i)) |assign| {
                w = append_bounded(out, w, src[i..assign.prefix_end]);
                w = append_bounded(out, w, REDACTED);
                i = assign.value_end;
                continue;
            }
        }
        out[w] = src[i];
        w += 1;
        i += 1;
    }
    return out[0..w];
}

fn append_bounded(out: []u8, pos: usize, bytes: []const u8) usize {
    if (pos >= out.len) return pos;
    const n = @min(bytes.len, out.len - pos);
    @memcpy(out[pos .. pos + n], bytes[0..n]);
    return pos + n;
}

fn is_ident_char(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-';
}

fn is_token_char(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.' or c == '/' or
        c == '+' or c == '=';
}

fn is_value_delim(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == ',' or c == ';' or c == '"' or
        c == '\'' or c == ')' or c == ']' or c == '}';
}

fn scan_secret_value(src: []const u8, start: usize) usize {
    if (start >= src.len) return start;
    if (src[start] == '"' or src[start] == '\'') {
        const quote = src[start];
        var j = start + 1;
        while (j < src.len and src[j] != quote and src[j] != '\n') : (j += 1) {}
        if (j < src.len and src[j] == quote) return j + 1;
        return j;
    }
    var j = start;
    while (j < src.len and !is_value_delim(src[j])) : (j += 1) {}
    return j;
}

fn match_auth_scheme(src: []const u8, i: usize) ?usize {
    for ([_][]const u8{ "bearer", "basic" }) |scheme| {
        if (i + scheme.len < src.len and
            std.ascii.eqlIgnoreCase(src[i .. i + scheme.len], scheme) and
            (src[i + scheme.len] == ' ' or src[i + scheme.len] == '\t'))
        {
            return i + scheme.len;
        }
    }
    return null;
}

fn match_token_prefix(src: []const u8, i: usize) ?usize {
    const prefixes = [_][]const u8{
        "github_pat_",
        "sk-",
        "ghp_",
        "gho_",
        "xoxb-",
        "xoxp-",
        "xoxa-",
        "xoxr-",
        "xoxs-",
        "AKIA",
    };
    for (prefixes) |prefix| {
        if (i + prefix.len <= src.len and std.mem.eql(u8, src[i .. i + prefix.len], prefix)) {
            var j = i + prefix.len;
            while (j < src.len and is_token_char(src[j])) : (j += 1) {}
            if (j - (i + prefix.len) >= 6) return j;
        }
    }
    return null;
}

const SensitiveAssign = struct {
    prefix_end: usize,
    value_end: usize,
};

fn match_sensitive_assignment(src: []const u8, i: usize) ?SensitiveAssign {
    var end_id = i;
    while (end_id < src.len and
        (is_ident_char(src[end_id]) or src[end_id] == '.')) : (end_id += 1)
    {}
    if (end_id == i or end_id >= src.len) return null;
    const key = src[i..end_id];
    if (!is_sensitive_key(key)) return null;
    const sep = src[end_id];
    if (sep == '=') {
        const val_start = end_id + 1;
        const val_end = scan_secret_value(src, val_start);
        if (val_end == val_start) return null;
        return .{ .prefix_end = val_start, .value_end = val_end };
    }
    if (sep == ':') {
        var val_start = end_id + 1;
        if (val_start >= src.len or
            (src[val_start] != ' ' and src[val_start] != '\t')) return null;
        while (val_start < src.len and
            (src[val_start] == ' ' or src[val_start] == '\t')) : (val_start += 1)
        {}
        if (val_start >= src.len or src[val_start] == '\n') return null;
        // For Authorization header, redact the entire header value on this line.
        const val_end = if (std.ascii.eqlIgnoreCase(key, "authorization")) blk: {
            var j = val_start;
            while (j < src.len and src[j] != '\n') : (j += 1) {}
            break :blk j;
        } else scan_secret_value(src, val_start);
        if (val_end == val_start) return null;
        return .{ .prefix_end = val_start, .value_end = val_end };
    }
    return null;
}

fn is_sensitive_key(key: []const u8) bool {
    const needles = [_][]const u8{
        "secret",
        "token",
        "password",
        "passwd",
        "api_key",
        "apikey",
        "access_key",
        "private_key",
        "authorization",
        "cookie",
        "credential",
        "auth_key",
        "session_key",
    };
    for (needles) |needle| {
        if (contains_ignore_case(key, needle)) return true;
    }
    return false;
}

fn contains_ignore_case(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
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
    /// The caller's socket ends; -1: the server did not start or was stopped.
    sockets: [SERVERS_MAX]Fd = @splat(-1),
    socket_mutex: std.Io.Mutex = .init,
    /// Non-blocking stderr read ends owned by the loop thread; -1: closed.
    stderr_fds: [SERVERS_MAX]Fd = @splat(-1),
    /// Per-server fixed ring buffers allocated once in `start` (`spawns.len` entries).
    stderr_rings: []StderrRing = &.{},
    stderr_mutex: std.Io.Mutex = .init,
    /// Per-server isolated stop coordination.
    stop_requested: [SERVERS_MAX]std.atomic.Value(bool) = @splat(.init(false)),
    stop_done: [SERVERS_MAX]std.Io.Event = @splat(.unset),
    /// The server did not start because its program was not found.
    not_found: [SERVERS_MAX]bool = @splat(false),
    /// Bounded timeout for graceful child shutdown before SIGKILL.
    close_timeout_ns: u64 = CLOSE_TIMEOUT_NS,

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
        const rings = gpa.alloc(StderrRing, spawns.len) catch return error.SystemResources;
        for (rings) |*ring| ring.* = .{};
        host.stderr_rings = rings;
        if (sandbox) |sb| {
            if (sb.profile != null) sb.guard.await_ps();
        }
        host.thread = std.Thread.spawn(.{}, serve, .{host}) catch {
            gpa.free(host.stderr_rings);
            host.stderr_rings = &.{};
            return error.SystemResources;
        };
        host.started.waitUncancelable(io);
        host.spawns = &.{};
        if (!host.loop_ready) {
            host.thread.?.join();
            host.thread = null;
            gpa.free(host.stderr_rings);
            host.stderr_rings = &.{};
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

    /// Reads the sanitized stderr tail captured for server `index` into `buf`.
    /// Strips control characters (preserving `\n`/`\t`) and redacts common secret/env patterns.
    pub fn stderr_tail(host: *Host, index: usize, buf: []u8) []u8 {
        if (index >= host.stderr_rings.len or buf.len == 0) return buf[0..0];
        var raw_buf: [STDERR_RING_BYTES]u8 = undefined;
        host.stderr_mutex.lockUncancelable(host.io);
        const raw_len = host.stderr_rings[index].copy_raw(&raw_buf).len;
        host.stderr_mutex.unlock(host.io);
        return sanitize_stderr(raw_buf[0..raw_len], buf);
    }

    /// Stops and reaps ONLY server `index`, drains its remaining stderr, and closes its socket.
    /// Enforces a bounded shutdown timeout (~2.5 s default) so slow/hung children cannot stall.
    pub fn stop_server(host: *Host, index: usize) void {
        if (IS_WINDOWS or index >= host.stderr_rings.len) return;
        // Close our socket end first so well-behaved children see stdin EOF immediately.
        host.socket_mutex.lockUncancelable(host.io);
        const fd = host.sockets[index];
        host.sockets[index] = -1;
        host.socket_mutex.unlock(host.io);
        if (fd >= 0) fd_module.close(fd);
        if (host.thread != null) {
            if (!host.stop_requested[index].swap(true, .acq_rel)) {
                host.loop.post(TOKEN_STOP_BASE + @as(Token, @intCast(index))) catch unreachable;
            }
            const wait_ns = host.close_timeout_ns +| (500 * std.time.ns_per_ms);
            host.stop_done[index].waitTimeout(host.io, .{ .duration = .{
                .raw = .fromNanoseconds(@intCast(@min(wait_ns, std.math.maxInt(i96)))),
                .clock = .awake,
            } }) catch |err| switch (err) {
                error.Timeout, error.Canceled => {},
            };
        }
    }
    /// Kills and reaps every remaining server, closes all socket ends, and frees ring buffers.
    pub fn deinit(host: *Host) void {
        if (!IS_WINDOWS) {
            host.socket_mutex.lockUncancelable(host.io);
            for (&host.sockets) |*slot| {
                const fd = slot.*;
                slot.* = -1;
                if (fd >= 0) fd_module.close(fd);
            }
            host.socket_mutex.unlock(host.io);
        }
        if (host.thread) |thread| {
            host.loop.post(TOKEN_QUIT) catch unreachable;
            thread.join();
        }
        if (host.stderr_rings.len > 0) host.gpa.free(host.stderr_rings);
        host.* = undefined;
    }

    fn serve(host: *Host) void {
        host.loop = Loop.init(host.gpa, host.io, host.clock, .{ .post_max = 64 }) catch {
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
                if (ev.token >= TOKEN_STOP_BASE and ev.token < TOKEN_STOP_BASE + SERVERS_MAX) {
                    const index: usize = @intCast(ev.token - TOKEN_STOP_BASE);
                    host.stop_one_on_loop(index);
                    continue;
                }
                if (ev.token >= TOKEN_STDERR_BASE and ev.token < TOKEN_STDERR_BASE + SERVERS_MAX) {
                    const index: usize = @intCast(ev.token - TOKEN_STDERR_BASE);
                    host.drain_stderr(index, STDERR_READS_PER_EVENT);
                    continue;
                }
                const index = ev.token / process.Child.TOKEN_SPAN;
                if (index < SERVERS_MAX and host.child_live[index]) {
                    host.children[index].handle(ev);
                    if (host.children[index].end != null) {
                        host.drain_stderr(index, STDERR_READS_PER_EVENT);
                    }
                }
            }
        }
        var all: [SERVERS_MAX]usize = undefined;
        var count: usize = 0;
        for (0..SERVERS_MAX) |index| {
            if (host.child_live[index]) {
                all[count] = index;
                count += 1;
            }
        }
        host.close_children_bounded(all[0..count]);
        for (0..SERVERS_MAX) |index| host.close_stderr(index);
    }

    /// Gracefully stops `indices` (SIGTERM) up to `host.close_timeout_ns`, then force-kills and
    /// reaps any child that has not exited within the bound.
    fn close_children_bounded(host: *Host, indices: []const usize) void {
        if (indices.len == 0) return;
        const grace_ns = host.close_timeout_ns;
        for (indices) |index| {
            if (host.child_live[index] and host.children[index].end == null) {
                host.children[index].cancel(grace_ns);
            }
        }
        const deadline = host.clock.monotonic_ns() +| grace_ns;
        var events: [16]Event = undefined;
        // Bounded event-loop drain until all target children exit or the close deadline passes.
        while (true) {
            var remaining_live = false;
            for (indices) |index| {
                if (host.child_live[index] and host.children[index].end == null) {
                    remaining_live = true;
                    break;
                }
            }
            if (!remaining_live) break;
            const now = host.clock.monotonic_ns();
            if (now >= deadline) break;
            const ready = host.loop.wait(&events, deadline - now) catch break;
            if (ready.len == 0) break;
            for (ready) |ev| {
                if (ev.token >= TOKEN_STDERR_BASE and ev.token < TOKEN_STDERR_BASE + SERVERS_MAX) {
                    const idx: usize = @intCast(ev.token - TOKEN_STDERR_BASE);
                    host.drain_stderr(idx, STDERR_READS_PER_EVENT);
                    continue;
                }
                const idx = ev.token / process.Child.TOKEN_SPAN;
                if (idx < SERVERS_MAX and host.child_live[idx]) {
                    host.children[idx].handle(ev);
                    if (host.children[idx].end != null) {
                        host.drain_stderr(idx, STDERR_READS_PER_EVENT);
                    }
                }
            }
        }
        for (indices) |index| {
            if (host.child_live[index]) {
                host.children[index].deinit();
                host.child_live[index] = false;
            }
        }
    }

    fn stop_one_on_loop(host: *Host, index: usize) void {
        if (IS_WINDOWS or index >= SERVERS_MAX) return;
        host.drain_stderr(index, STDERR_READS_PER_EVENT);
        if (host.child_live[index]) {
            const one = [_]usize{index};
            host.close_children_bounded(&one);
        }
        host.drain_stderr(index, STDERR_READS_PER_EVENT);
        host.close_stderr(index);
        host.stop_done[index].set(host.io);
    }

    fn drain_stderr(host: *Host, index: usize, max_reads: u32) void {
        if (IS_WINDOWS or index >= host.stderr_rings.len) return;
        const fd = host.stderr_fds[index];
        if (fd < 0) return;
        var scratch: [STDERR_READ_CHUNK]u8 = undefined;
        var reads: u32 = 0;
        while (reads < max_reads) : (reads += 1) {
            const n = std.c.read(fd, &scratch, scratch.len);
            if (n > 0) {
                host.stderr_mutex.lockUncancelable(host.io);
                host.stderr_rings[index].push(scratch[0..@intCast(n)]);
                host.stderr_mutex.unlock(host.io);
                continue;
            }
            if (n < 0) {
                switch (std.c.errno(n)) {
                    .AGAIN => return,
                    .INTR => continue,
                    else => {},
                }
            }
            host.close_stderr(index);
            return;
        }
    }

    fn close_stderr(host: *Host, index: usize) void {
        if (IS_WINDOWS) return;
        const fd = host.stderr_fds[index];
        if (fd < 0) return;
        host.loop.unwatch_fd(fd) catch unreachable;
        fd_module.close(fd);
        host.stderr_fds[index] = -1;
    }

    fn drain_unwatched_stderr(host: *Host, index: usize, fd: Fd) void {
        if (IS_WINDOWS or index >= host.stderr_rings.len) return;
        var scratch: [STDERR_READ_CHUNK]u8 = undefined;
        var reads: u32 = 0;
        while (reads < STDERR_READS_PER_EVENT) : (reads += 1) {
            const n = std.c.read(fd, &scratch, scratch.len);
            if (n > 0) {
                host.stderr_mutex.lockUncancelable(host.io);
                host.stderr_rings[index].push(scratch[0..@intCast(n)]);
                host.stderr_mutex.unlock(host.io);
                continue;
            }
            if (n < 0 and std.c.errno(n) == .INTR) continue;
            return;
        }
    }

    fn start_one(host: *Host, index: usize, spawn: Spawn) void {
        if (IS_WINDOWS) return;
        const pair = socket_pair() orelse return;
        const err_pipe = fd_module.pipe_cloexec() catch {
            fd_module.close_pair(pair);
            return;
        };
        fd_module.set_nonblock(err_pipe[0]) catch {
            fd_module.close_pair(err_pipe);
            fd_module.close_pair(pair);
            return;
        };
        var arena_state: std.heap.ArenaAllocator = .init(host.gpa);
        defer arena_state.deinit();
        var options: process.Child.Options = .{
            .argv = spawn.argv,
            .env = spawn.env,
            .cwd = spawn.cwd,
            .stdio = .{ .in_out = pair[1], .err = err_pipe[1] },
        };
        if (host.sandbox) |sandbox| {
            var missing: guard_module.Capabilities = .empty;
            options = guard_module.prepare(arena_state.allocator(), sandbox.guard, .{
                .profile = sandbox.profile,
                .options = options,
                .accepted = sandbox.accepted,
                .self_exe = sandbox.self_exe,
            }, &missing) catch {
                fd_module.close_pair(err_pipe);
                fd_module.close_pair(pair);
                return;
            };
        }
        const child = &host.children[index];
        child.start(host.gpa, &host.loop, options, @intCast(index * process.Child.TOKEN_SPAN));
        host.child_live[index] = true;
        fd_module.close(pair[1]);
        fd_module.close(err_pipe[1]);
        if (child.end) |end| {
            host.not_found[index] = end == .failed_start and end.failed_start.reason == .not_found;
            host.drain_unwatched_stderr(index, err_pipe[0]);
            fd_module.close(err_pipe[0]);
            fd_module.close(pair[0]);
            return;
        }
        if (host.loop.watch_fd(
            err_pipe[0],
            .{ .read = true },
            TOKEN_STDERR_BASE + @as(Token, @intCast(index)),
        )) {
            host.stderr_fds[index] = err_pipe[0];
        } else |_| {
            fd_module.close(err_pipe[0]);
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
    /// First byte in `pending` not yet scanned for `'\n'` (avoids O(N^2) rescans).
    scan_offset: usize = 0,
    /// The stream ended or failed: every read after the pending lines is Closed.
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
        assert(line.scan_offset <= items.len);
        const rel = std.mem.findScalar(u8, items[line.scan_offset..], '\n') orelse {
            line.scan_offset = items.len;
            return null;
        };
        const end = line.scan_offset + rel;
        if (end > line.message_bytes) return error.Limit;
        var text = items[0..end];
        if (text.len > 0 and text[text.len - 1] == '\r') text = text[0 .. text.len - 1];
        const copy = arena.dupe(u8, text) catch return error.OutOfMemory;
        const rest = items.len - end - 1;
        @memmove(items[0..rest], items[end + 1 ..]);
        line.pending.shrinkRetainingCapacity(rest);
        line.scan_offset = 0;
        return copy;
    }
};

const testing = std.testing;
const SystemClock = @import("../clock.zig").SystemClock;
test "mcp stdio: stderr ring wraps around and keeps newest tail" {
    var ring: StderrRing = .{};
    const prefix: [STDERR_RING_BYTES - 10]u8 = @splat('A');
    const middle: [30]u8 = @splat('B');
    const suffix = "TAIL-END\n";
    ring.push(&prefix);
    ring.push(&middle);
    ring.push(suffix);

    try testing.expectEqual(STDERR_RING_BYTES, ring.len);
    var out: [STDERR_RING_BYTES]u8 = undefined;
    const raw = ring.copy_raw(&out);
    try testing.expectEqual(STDERR_RING_BYTES, raw.len);
    try testing.expect(std.mem.endsWith(u8, raw, suffix));
    try testing.expectEqual(@as(u8, 'A'), raw[0]);

    // Pushing more than capacity in one call keeps only the last STDERR_RING_BYTES bytes.
    var big: [STDERR_RING_BYTES + 128]u8 = undefined;
    @memset(big[0..128], 'X');
    @memset(big[128..], 'Y');
    big[big.len - 1] = 'Z';
    ring.push(&big);
    const raw2 = ring.copy_raw(&out);
    try testing.expectEqual(STDERR_RING_BYTES, raw2.len);
    try testing.expectEqual(@as(u8, 'Y'), raw2[0]);
    try testing.expectEqual(@as(u8, 'Z'), raw2[raw2.len - 1]);
}

test "mcp stdio: sanitize_stderr strips controls, preserves newline/tab, and redacts secrets" {
    var out: [512]u8 = undefined;
    const dirty = "\x80\xbf\x1b[31mERR:\x1b[0m\tbad\x00\x07\r\n" ++
        "OPENAI_API_KEY=sk-1234567890abcdef Authorization: Bearer eyJhbGciOiJIUzI1NiJ9\n" ++
        "normal detail ok\n";
    const clean = sanitize_stderr(dirty, &out);
    try testing.expectEqualStrings(
        "ERR:\tbad\nOPENAI_API_KEY=[REDACTED] Authorization: [REDACTED]\nnormal detail ok\n",
        clean,
    );
    // Tail truncation respects UTF-8 boundaries.
    var small: [5]u8 = undefined;
    const utf8_tail = sanitize_stderr("abéé", &small);
    try testing.expect(std.unicode.utf8ValidateSlice(utf8_tail));
    try testing.expect(std.mem.endsWith(u8, utf8_tail, "éé"));
}

test "mcp stdio: host captures child stderr non-blockingly past pipe buffer" {
    if (IS_WINDOWS) return error.SkipZigTest;
    var system: SystemClock = .init(testing.io);
    var host: Host = undefined;
    // Write > 128 KiB to stderr (larger than OS pipe buffer) so a blocking pipe would deadlock,
    // then print a marker and exit cleanly.
    const script =
        "i=0; while [ $i -lt 256 ]; do " ++
        "printf '0123456789abcdef%.0s' 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 " ++
        "17 18 19 20 21 22 23 24 25 26 27 28 29 30 31 32 >&2; i=$((i+1)); done; " ++
        "printf '\\033[31mFINAL_MARKER\\033[0m\\tAPI_TOKEN=supersecret123\\n' >&2; exit 0";
    const spawns = [_]Spawn{.{
        .argv = &.{ "/bin/sh", "-c", script },
        .env = &.{"PATH=/usr/bin:/bin"},
    }};
    try host.start(testing.allocator, testing.io, system.clock(), &spawns, null);
    defer host.deinit();
    const fd = host.socket(0) orelse return error.TestUnexpectedResult;
    // Wait for EOF on the socket (the child exited without deadlocking on stderr).
    var line: LineChannel = .{
        .gpa = testing.allocator,
        .clock = system.clock(),
        .fd = fd,
        .message_bytes = 1024,
    };
    defer line.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const stop: std.atomic.Value(bool) = .init(false);
    const deadline = system.clock().monotonic_ns() + 10 * std.time.ns_per_s;
    try testing.expectError(
        error.Closed,
        line.channel().receive(arena_state.allocator(), deadline, &stop),
    );
    host.stop_server(0);
    var tail_buf: [256]u8 = undefined;
    const tail = host.stderr_tail(0, &tail_buf);
    try testing.expect(std.mem.find(u8, tail, "FINAL_MARKER\tAPI_TOKEN=[REDACTED]\n") != null);
    try testing.expect(std.mem.find(u8, tail, "supersecret123") == null);
    try testing.expect(std.mem.findScalar(u8, tail, 0x1b) == null);
}

test "mcp stdio: LineChannel tracks scan_offset across partial chunks without rescanning" {
    var clock: SystemClock = .init(testing.io);
    var line: LineChannel = .{
        .gpa = testing.allocator,
        .clock = clock.clock(),
        .fd = -1,
        .message_bytes = 256 * 1024,
    };
    defer line.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Feed chunks with no newline: scan_offset advances monotonically to pending.items.len.
    var chunk: [1024]u8 = undefined;
    @memset(&chunk, 'a');
    for (1..17) |step| {
        try line.pending.appendSlice(testing.allocator, &chunk);
        try testing.expectEqual(@as(?Error![]const u8, null), line.take(arena));
        try testing.expectEqual(step * chunk.len, line.scan_offset);
    }

    // Feed newline plus a trailing partial frame: first frame pops and scan_offset resets to 0.
    try line.pending.appendSlice(testing.allocator, "end\r\nnext");
    const first = try (line.take(arena) orelse return error.ExpectedLine);
    try testing.expectEqual(16 * chunk.len + 3, first.len);
    try testing.expect(std.mem.endsWith(u8, first, "end"));
    try testing.expectEqual(@as(usize, 0), line.scan_offset);
    try testing.expectEqualStrings("next", line.pending.items);

    try testing.expectEqual(@as(?Error![]const u8, null), line.take(arena));
    try testing.expectEqual(@as(usize, 4), line.scan_offset);
}

test "mcp stdio: Host enforces bounded close timeout on SIGTERM-ignoring child" {
    if (IS_WINDOWS) return error.SkipZigTest;
    try testing.expectEqual(@as(u64, 2_500), CLOSE_TIMEOUT_MS);

    var clock: SystemClock = .init(testing.io);
    const argv = [_][]const u8{ "/bin/sh", "-c", "trap '' TERM; sleep 30" };
    const spawns = [_]Spawn{.{
        .argv = &argv,
        .cwd = ".",
        .env = &.{},
    }};
    var host: Host = undefined;
    try host.start(testing.allocator, testing.io, clock.clock(), &spawns, null);
    defer host.deinit();
    // Use a short bounded timeout in the unit test to verify force-kill without stalling CI.
    host.close_timeout_ns = 150 * std.time.ns_per_ms;

    const started_ns = clock.clock().monotonic_ns();
    host.stop_server(0);
    const elapsed_ms = (clock.clock().monotonic_ns() -| started_ns) / std.time.ns_per_ms;
    try testing.expect(elapsed_ms < 2_000);
}
