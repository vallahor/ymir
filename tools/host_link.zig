//! The parts of the tool programs that drive a host as a wire client: an owned child in its own
//! process group with stdout lines read under a timeout, a line connection to a Unix socket, and
//! the JSON value lookups of the wire messages. POSIX only: the host does not run on Windows yet.
const std = @import("std");
const safe_root = @import("safe_root");
const Io = std.Io;
const posix = std.posix;

/// The longest line read from a child or a socket; a longer line is an error.
pub const LINE_BYTES_MAX = 4 << 20;
/// The most polls of one line read (a poll ends at its timeout or when bytes came).
const READS_MAX = 1 << 20;
/// The step of a wait for a child's end.
const WAIT_STEP_MS = 10;

/// A line reader over a file descriptor: poll, then read, so each read has a timeout.
pub const LineReader = struct {
    fd: posix.fd_t,
    buffer: []u8,
    start: usize = 0,
    end: usize = 0,
    closed: bool = false,

    pub const Result = union(enum) { line: []const u8, timeout, closed };
    pub const Error = error{ LineTooLong, ReadFailed };

    /// The next line without its newline (and a "\r" before it); valid until the next read.
    pub fn read_line(r: *LineReader, io: Io, timeout_ms: u32) Error!Result {
        const deadline = Io.Timestamp.now(io, .awake).addDuration(.fromMilliseconds(timeout_ms));
        for (0..READS_MAX) |_| {
            if (std.mem.findScalar(u8, r.buffer[r.start..r.end], '\n')) |n| {
                var line = r.buffer[r.start..][0..n];
                r.start += n + 1;
                if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
                return .{ .line = line };
            }
            if (r.closed) {
                if (r.start == r.end) return .closed;
                const line = r.buffer[r.start..r.end];
                r.start = r.end;
                return .{ .line = line };
            }
            if (r.start > 0) {
                @memmove(r.buffer[0 .. r.end - r.start], r.buffer[r.start..r.end]);
                r.end -= r.start;
                r.start = 0;
            }
            if (r.end == r.buffer.len) return error.LineTooLong;
            const left_ns = Io.Timestamp.now(io, .awake).durationTo(deadline).toNanoseconds();
            if (left_ns <= 0) return .timeout;
            const left_whole_ms = @divFloor(left_ns, std.time.ns_per_ms) + 1;
            const left_ms: i32 = @intCast(@min(left_whole_ms, 3600_000));
            var fds = [_]posix.pollfd{.{ .fd = r.fd, .events = posix.POLL.IN, .revents = 0 }};
            const ready = posix.poll(&fds, left_ms) catch return error.ReadFailed;
            if (ready == 0) continue;
            const n = posix.read(r.fd, r.buffer[r.end..]) catch |err| switch (err) {
                error.WouldBlock => continue,
                else => return error.ReadFailed,
            };
            if (n == 0) r.closed = true;
            r.end += n;
        }
        return .timeout;
    }
};

/// How a child ended.
pub const End = union(enum) { exited: u8, signal: u32 };

/// A child in its own process group, with stdout read as lines and stderr in a file.
pub const Proc = struct {
    pid: posix.pid_t,
    stdout: LineReader,
    stderr_path: []const u8,
    end: ?End = null,
    /// The write end of the child's stdin while `keep_stdin` holds it open; kill closes it.
    stdin_fd: ?posix.fd_t = null,

    pub const Options = struct {
        cwd: []const u8,
        /// The file that gets the child's stderr.
        stderr_path: []const u8,
        /// Checked isolated environment for the child process.
        env: safe_root.IsolatedEnv,
        /// Text the child reads, then the end of its stdin; null: the null device.
        stdin: ?[]const u8 = null,
        /// An empty stdin that stays open until kill, for a child that ends at the end of its
        /// stdin (a terminal stays open the same way). Not with `stdin`.
        keep_stdin: bool = false,
    };

    pub fn spawn(
        arena: std.mem.Allocator,
        io: Io,
        argv: []const []const u8,
        options: Options,
    ) (Io.File.OpenError || safe_root.Error || std.process.SpawnError || Io.File.Writer.Error ||
        error{OutOfMemory})!Proc {
        // The buffer comes first: a failed allocation after the spawn would leave the child.
        const buffer = try arena.alloc(u8, LINE_BYTES_MAX);
        const err_file = try Io.Dir.cwd().createFile(io, options.stderr_path, .{});
        defer err_file.close(io);
        const child = try safe_root.spawn_isolated(arena, io, options.env, .{
            .argv = argv,
            .cwd = .{ .path = options.cwd },
            .stdin = if (options.stdin == null and !options.keep_stdin) .ignore else .pipe,
            .stdout = .pipe,
            .stderr = .{ .file = err_file },
            .pgid = 0,
        });
        var p: Proc = .{
            .pid = child.id.?,
            .stdout = .{
                .fd = child.stdout.?.handle,
                .buffer = buffer,
            },
            .stderr_path = options.stderr_path,
        };
        std.debug.assert(!(options.keep_stdin and options.stdin != null));
        if (options.keep_stdin) p.stdin_fd = child.stdin.?.handle;
        if (options.stdin) |bytes| {
            const pipe = child.stdin.?;
            defer pipe.close(io);
            pipe.writeStreamingAll(io, bytes) catch |err| switch (err) {
                // The child ended before it read: its stdout shows the end.
                error.BrokenPipe => {},
                else => |e| {
                    p.kill();
                    return e;
                },
            };
        }
        return p;
    }

    pub fn read_line(p: *Proc, io: Io, timeout_ms: u32) LineReader.Error!LineReader.Result {
        return p.stdout.read_line(io, timeout_ms);
    }

    /// The child's stderr so far: its first `bytes_max` bytes, as `h:stderr()` keeps them.
    pub fn stderr_text(
        p: *const Proc,
        arena: std.mem.Allocator,
        io: Io,
        bytes_max: usize,
    ) []const u8 {
        const bytes = Io.Dir.cwd().readFileAlloc(io, p.stderr_path, arena, .limited(64 << 20)) catch
            return "";
        return bytes[0..@min(bytes.len, bytes_max)];
    }

    /// Reaps the child if it ended; true once it has.
    fn reap(p: *Proc) bool {
        if (p.end != null) return true;
        var status: c_int = 0;
        const rc = std.c.waitpid(p.pid, &status, std.c.W.NOHANG);
        if (rc == 0) return false;
        if (rc < 0) {
            p.end = .{ .signal = 0 };
            return true;
        }
        const s: u32 = @bitCast(status);
        p.end = if (std.c.W.IFEXITED(s))
            .{ .exited = std.c.W.EXITSTATUS(s) }
        else
            .{ .signal = @intCast(@backingInt(std.c.W.TERMSIG(s))) };
        return true;
    }

    /// How the child ended, or null while it still runs after timeout_ms.
    pub fn wait(p: *Proc, io: Io, timeout_ms: u32) ?End {
        const steps = timeout_ms / WAIT_STEP_MS + 1;
        for (0..steps) |step| {
            if (p.reap()) return p.end;
            if (step + 1 < steps) {
                io.sleep(.fromMilliseconds(WAIT_STEP_MS), .awake) catch |err| switch (err) {
                    error.Canceled => return null,
                };
            }
        }
        return null;
    }

    /// Kills the child with its process group and reaps it.
    pub fn kill(p: *Proc) void {
        if (p.end == null) {
            // The group or the child may be gone already; the reap below ends the wait either way.
            for ([_]posix.pid_t{ -p.pid, p.pid }) |target| {
                posix.kill(target, .KILL) catch |err| switch (err) {
                    error.ProcessNotFound, error.PermissionDenied, error.Unexpected => {},
                };
            }
            var status: c_int = 0;
            _ = std.c.waitpid(p.pid, &status, 0);
            p.end = .{ .signal = 9 };
        }
        if (p.stdin_fd) |fd| {
            _ = std.c.close(fd);
            p.stdin_fd = null;
        }
        if (!p.stdout.closed) {
            _ = std.c.close(p.stdout.fd);
            p.stdout.closed = true;
            p.stdout.start = 0;
            p.stdout.end = 0;
        }
    }
};

/// A line connection to a Unix socket: each send is a line, each receive has a timeout.
pub const LineConn = struct {
    stream: Io.net.Stream,
    reader: LineReader,
    writer: Io.net.Stream.Writer,
    open: bool = true,

    /// Connects in place: the writer's interface must not move after this call.
    pub fn connect(
        c: *LineConn,
        arena: std.mem.Allocator,
        io: Io,
        path: []const u8,
    ) (Io.net.UnixAddress.InitError || Io.net.UnixAddress.ConnectError || error{OutOfMemory})!void {
        const read_buffer = try arena.alloc(u8, LINE_BYTES_MAX);
        const write_buffer = try arena.alloc(u8, 64 << 10);
        const address = try Io.net.UnixAddress.init(path);
        const stream = try address.connect(io);
        c.* = .{
            .stream = stream,
            .reader = .{ .fd = stream.socket.handle, .buffer = read_buffer },
            .writer = stream.writer(io, write_buffer),
        };
    }

    pub fn send(c: *LineConn, line: []const u8) Io.Writer.Error!void {
        try c.writer.interface.writeAll(line);
        try c.writer.interface.writeByte('\n');
        try c.writer.interface.flush();
    }

    pub fn recv(c: *LineConn, io: Io, timeout_ms: u32) LineReader.Error!LineReader.Result {
        return c.reader.read_line(io, timeout_ms);
    }

    pub fn close(c: *LineConn, io: Io) void {
        if (!c.open) return;
        c.open = false;
        c.stream.close(io);
    }
};

/// The member `name` of an object, or null.
pub fn get(value: ?std.json.Value, name: []const u8) ?std.json.Value {
    const v = value orelse return null;
    if (v != .object) return null;
    return v.object.get(name);
}

/// The text of a string value, or null.
pub fn text(value: ?std.json.Value) ?[]const u8 {
    const v = value orelse return null;
    return if (v == .string) v.string else null;
}

/// The integer of a number value, or null.
pub fn int(value: ?std.json.Value) ?i64 {
    const v = value orelse return null;
    return switch (v) {
        .integer => |i| i,
        .float => |f| if (@floor(f) == f) @intFromFloat(f) else null,
        else => null,
    };
}

/// True when two optional texts are both present and equal.
pub fn same(a: ?[]const u8, b: []const u8) bool {
    const left = a orelse return false;
    return std.mem.eql(u8, left, b);
}

/// The JSON text of a value.
pub fn encode(arena: std.mem.Allocator, value: std.json.Value) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(value, .{})});
}

test "line reader splits lines and reports the end" {
    // no reference test: shared part of the tools moved from tools/*.lua; it reads the lines
    // as proc.spawn's read_line does.
    var fds: [2]posix.fd_t = undefined;
    // skip: OS pipe creation failed.
    if (std.c.pipe(&fds) != 0) return error.SkipZigTest;
    defer _ = std.c.close(fds[0]);
    const data = "one\r\ntwo\nthree";
    try std.testing.expectEqual(@as(isize, data.len), std.c.write(fds[1], data, data.len));
    _ = std.c.close(fds[1]);
    var buffer: [64]u8 = undefined;
    var r: LineReader = .{ .fd = fds[0], .buffer = &buffer };
    const io = std.testing.io;
    try std.testing.expectEqualStrings("one", (try r.read_line(io, 1000)).line);
    try std.testing.expectEqualStrings("two", (try r.read_line(io, 1000)).line);
    try std.testing.expectEqualStrings("three", (try r.read_line(io, 1000)).line);
    try std.testing.expectEqual(.closed, try r.read_line(io, 1000));
}
