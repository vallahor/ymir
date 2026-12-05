//! The lifeline: a ymir process ends with the process that owns it. A process is known by its
//! pid and its start time, so a reused pid is never taken for the old process.
//!
//! - `OWNER_ENV` (`pid:start`): the parent that owns this process. The host sets it for its
//!   runners, so a runner ends with its host.
//! - `HARNESS_ENV` (`pid` or `pid:start`): a test harness. Every descendant keeps it and ends
//!   with the harness, also the detached host, which watches no owner.
//!
//! A thread looks at the owners every `POLL_MS`; when one is gone it calls `on_gone` once.
//! macOS reads the start from the BSD process info (microseconds), Linux from
//! `/proc/PID/stat` (clock ticks after boot), Windows the process creation FILETIME.

const std = @import("std");
const builtin = @import("builtin");

pub const OWNER_ENV = "YMIR_PROC_OWNER";
pub const HARNESS_ENV = @import("safe_root").HARNESS_ENV;
/// How often the thread looks at the owners.
pub const POLL_MS = 250;
/// Non-empty reads `poll_file` drains before it treats the peer as gone.
const FILE_READS_MAX: u32 = 1024;
/// `pid:start` with two 64-bit numbers.
pub const IDENT_BYTES_MAX = 48;

const OS = builtin.os.tag;
const win32 = @import("../loop/win32.zig");
const STAT_BYTES_MAX = 1024;
/// The largest PTHREAD_STACK_MIN of the supported C libraries: glibc on aarch64. glibc on
/// x86_64 and macOS ask for 16 KiB, musl for 2 KiB.
const PTHREAD_STACK_MIN_MAX = 128 * 1024;
/// The lifeline thread's stack: the std default (reserved, not committed). glibc refuses a
/// stack that cannot hold the static TLS, with the std signal stack, plus PTHREAD_STACK_MIN.
const STACK_SIZE = std.Thread.SpawnConfig.default_stack_size;
comptime {
    const signal_stack = std.options.signal_stack_size orelse 0;
    std.debug.assert(STACK_SIZE >= signal_stack + PTHREAD_STACK_MIN_MAX);
}

/// A process: its pid and its start time (0: the pid alone).
pub const Ident = struct {
    pid: i32,
    start: u64 = 0,

    /// `pid:start`.
    pub fn write(ident: Ident, buffer: *[IDENT_BYTES_MAX]u8) []const u8 {
        return std.mem.print(buffer, "{d}:{d}", .{ ident.pid, ident.start }) catch unreachable;
    }
};

/// `pid:start` or `pid`; null: not one of them.
pub fn parse(text: []const u8) ?Ident {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    const colon = std.mem.findScalar(u8, trimmed, ':');
    const pid_text = if (colon) |at| trimmed[0..at] else trimmed;
    const pid = std.fmt.parseInt(i32, pid_text, 10) catch return null;
    if (pid <= 0) return null;
    const at = colon orelse return .{ .pid = pid };
    const start = std.fmt.parseInt(u64, trimmed[at + 1 ..], 10) catch return null;
    return .{ .pid = pid, .start = start };
}

pub extern "c" fn proc_pidinfo(
    pid: c_int,
    flavor: c_int,
    arg: u64,
    buffer: ?*anyopaque,
    size: c_int,
) c_int;

/// `struct proc_bsdinfo` of <sys/proc_info.h>, the fields up to the start time.
pub const BsdInfo = extern struct {
    flags: u32,
    status: u32,
    xstatus: u32,
    pid: u32,
    ppid: u32,
    ids: [6]u32,
    rfu_1: u32,
    comm: [16]u8,
    name: [32]u8,
    nfiles: u32,
    pgid: u32,
    pjobc: u32,
    e_tdev: u32,
    e_tpgid: u32,
    nice: i32,
    start_tvsec: u64,
    start_tvusec: u64,
};
pub const PROC_PIDTBSDINFO = 3;
const SZOMB = 5;
comptime {
    std.debug.assert(@sizeOf(BsdInfo) == 136);
}

/// The process `pid` now; null: no such process, a zombie, or a system without the start.
pub fn identify(io: std.Io, pid: i32) ?Ident {
    if (pid <= 0) return null;
    switch (OS) {
        .macos => {
            var info: BsdInfo = undefined;
            const size = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, @sizeOf(BsdInfo));
            if (size != @sizeOf(BsdInfo) or info.status == SZOMB) return null;
            return .{ .pid = pid, .start = info.start_tvsec * 1_000_000 + info.start_tvusec };
        },
        .linux => {
            var path_buffer: [32]u8 = undefined;
            // "/proc/" + an i32 (at most 11 bytes) + "/stat" fits in 32 bytes.
            const path = std.mem.print(&path_buffer, "/proc/{d}/stat", .{pid}) catch unreachable;
            var buffer: [STAT_BYTES_MAX]u8 = undefined;
            const text = std.Io.Dir.cwd().readFile(io, path, &buffer) catch return null;
            return .{ .pid = pid, .start = stat_start(text) orelse return null };
        },
        .windows => {
            const handle = win32.OpenProcess(
                win32.PROCESS_QUERY_LIMITED_INFORMATION | win32.SYNCHRONIZE,
                0,
                @intCast(pid),
            ) orelse return null;
            defer _ = win32.CloseHandle(handle);
            var created: std.os.windows.FILETIME = undefined;
            var exited: std.os.windows.FILETIME = undefined;
            var kernel: std.os.windows.FILETIME = undefined;
            var user: std.os.windows.FILETIME = undefined;
            if (win32.GetProcessTimes(handle, &created, &exited, &kernel, &user) == 0)
                return null;
            if (win32.WaitForSingleObject(handle, 0) != win32.WAIT_TIMEOUT) return null;
            return .{
                .pid = pid,
                .start = (@as(u64, created.dwHighDateTime) << 32) | created.dwLowDateTime,
            };
        },
        else => return null,
    }
}

/// The start time of a `/proc/PID/stat` line (field 22); null: a zombie or a bad line. The
/// command (field 2) may hold spaces and parentheses, so the fields count after its last `)`.
fn stat_start(text: []const u8) ?u64 {
    const end = std.mem.findScalarLast(u8, text, ')') orelse return null;
    var fields = std.mem.tokenizeScalar(u8, text[end + 1 ..], ' ');
    var index: u32 = 0;
    while (fields.next()) |field| : (index += 1) {
        if (index == 0 and std.mem.eql(u8, field, "Z")) return null;
        if (index == 19)
            return std.fmt.parseInt(u64, std.mem.trimEnd(u8, field, "\n"), 10) catch null;
    }
    return null;
}

/// This process; null where the start is not known.
pub fn self(io: std.Io) ?Ident {
    return switch (OS) {
        .macos, .linux => identify(io, std.c.getpid()),
        .windows => identify(io, std.math.cast(i32, std.os.windows.GetCurrentProcessId()) orelse
            return null),
        else => null,
    };
}

/// The process still runs: the same pid with the same start (start 0: the pid alone).
pub fn alive(io: std.Io, ident: Ident) bool {
    const now = identify(io, ident.pid) orelse return false;
    return ident.start == 0 or now.start == ident.start;
}

/// The owners to watch, read from the environment.
pub const Owners = struct {
    items: [2]Ident = undefined,
    count: u32 = 0,
    /// An owner was already gone when they were read.
    gone: bool = false,

    pub fn slice(owners: *const Owners) []const Ident {
        return owners.items[0..owners.count];
    }
};

/// The owner (when `watch_owner`) and the harness of `env`. A harness given by its pid alone
/// runs now, so its start now is its identity. A value that does not parse is no owner.
pub fn owners_of(io: std.Io, env: *const std.process.Environ.Map, watch_owner: bool) Owners {
    var owners: Owners = .{};
    if (self(io) == null) return owners;
    const keys = [_][]const u8{ OWNER_ENV, HARNESS_ENV };
    for (keys, 0..) |key, index| {
        if (index == 0 and !watch_owner) continue;
        var ident = parse(env.get(key) orelse continue) orelse continue;
        if (ident.start == 0) {
            if (identify(io, ident.pid)) |now| ident = now;
        }
        if (!alive(io, ident)) {
            owners.gone = true;
            return owners;
        }
        owners.items[owners.count] = ident;
        owners.count += 1;
    }
    return owners;
}

/// Is one of the owners gone?
pub fn lost(io: std.Io, owners: []const Ident) bool {
    for (owners) |ident| {
        if (!alive(io, ident)) return true;
    }
    return false;
}

/// Called once when an owner is gone; it runs on the lifeline thread.
pub const OnGone = *const fn () void;

/// Calls `on_gone` at once when an owner is already gone; else starts the thread that
/// watches them (none: no thread).
pub fn watch(io: std.Io, owners: Owners, on_gone: OnGone) std.Thread.SpawnError!void {
    if (owners.gone) return on_gone();
    if (owners.count == 0) return;
    const thread = try std.Thread.spawn(
        .{ .stack_size = STACK_SIZE },
        poll,
        .{ io, owners, on_gone },
    );
    thread.detach();
}

/// Calls `on_gone` once when `file` reaches EOF or errors.
pub fn watch_file(io: std.Io, file: std.Io.File, on_gone: OnGone) std.Thread.SpawnError!void {
    const thread = try std.Thread.spawn(
        .{ .stack_size = STACK_SIZE },
        poll_file,
        .{ io, file, on_gone },
    );
    thread.detach();
}

/// Calls `on_gone` once when stdin closes. Used by a host started for a single parent process
/// (`--exit-with-parent`), which keeps the write end of stdin open until it exits.
pub fn watch_stdin(io: std.Io, on_gone: OnGone) std.Thread.SpawnError!void {
    return watch_file(io, std.Io.File.stdin(), on_gone);
}

fn poll_file(io: std.Io, file: std.Io.File, on_gone: OnGone) void {
    var buffer: [64]u8 = undefined;
    var vectors = [1][]u8{&buffer};
    for (0..FILE_READS_MAX) |_| {
        const count = file.readStreaming(io, &vectors) catch |err| switch (err) {
            error.Canceled => continue,
            else => return on_gone(),
        };
        if (count == 0) return on_gone();
    }
    on_gone();
}

fn poll(io: std.Io, owners: Owners, on_gone: OnGone) void {
    // The thread lives as long as the process, or until the owner is gone.
    while (true) {
        io.sleep(.fromMilliseconds(POLL_MS), .awake) catch |err| switch (err) {
            // Nothing cancels this detached thread; a check after a short sleep is harmless.
            error.Canceled => {},
        };
        if (lost(io, owners.slice())) return on_gone();
    }
}

const testing = std.testing;

test "lifeline: parse takes pid:start or pid, and nothing else" {
    try testing.expectEqual(Ident{ .pid = 12, .start = 34 }, parse("12:34").?);
    try testing.expectEqual(Ident{ .pid = 12 }, parse(" 12\n").?);
    try testing.expect(parse("") == null);
    try testing.expect(parse("0") == null);
    try testing.expect(parse("-3") == null);
    try testing.expect(parse("12:x") == null);
    var buffer: [IDENT_BYTES_MAX]u8 = undefined;
    try testing.expectEqualStrings("12:34", (Ident{ .pid = 12, .start = 34 }).write(&buffer));
}

test "lifeline: the start of a /proc stat line" {
    try testing.expectEqual(
        @as(?u64, 777),
        stat_start("5 (a b) c) S 1 5 5 0 -1 0 0 0 0 0 0 0 0 0 20 0 1 0 777 100 2\n"),
    );
    try testing.expect(stat_start(
        "5 (z) Z 1 5 5 0 -1 0 0 0 0 0 0 0 0 0 20 0 1 0 777 100 2",
    ) == null);
    try testing.expect(stat_start("5 (short) S 1") == null);
}

test "lifeline: the C library accepts the lifeline thread's stack" {
    const thread = try std.Thread.spawn(.{ .stack_size = STACK_SIZE }, noop, .{});
    thread.join();
}

fn noop() void {}

test "lifeline: this process is alive; another start or a gone owner is not" {
    // skip: process identity lookup unsupported on this OS.
    const me = self(testing.io) orelse return error.SkipZigTest;
    try testing.expect(alive(testing.io, me));
    try testing.expect(alive(testing.io, .{ .pid = me.pid }));
    try testing.expect(!alive(testing.io, .{ .pid = me.pid, .start = me.start + 1 }));
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    var buffer: [IDENT_BYTES_MAX]u8 = undefined;
    try env.put(OWNER_ENV, me.write(&buffer));
    var pid_buffer: [16]u8 = undefined;
    try env.put(HARNESS_ENV, try std.mem.print(&pid_buffer, "{d}", .{me.pid}));
    const both = owners_of(testing.io, &env, true);
    try testing.expectEqual(@as(u32, 2), both.count);
    try testing.expect(!both.gone);
    try testing.expectEqual(me, both.items[1]);
    try testing.expect(!lost(testing.io, both.slice()));
    // A detached host watches the harness alone.
    try testing.expectEqual(@as(u32, 1), owners_of(testing.io, &env, false).count);
    // An owner with another start is gone.
    var gone_buffer: [IDENT_BYTES_MAX]u8 = undefined;
    try env.put(OWNER_ENV, (Ident{ .pid = me.pid, .start = me.start + 1 }).write(&gone_buffer));
    try testing.expect(owners_of(testing.io, &env, true).gone);
}

var file_gone_flag: std.atomic.Value(bool) = .init(false);

fn mark_file_gone() void {
    file_gone_flag.store(true, .release);
}

test "lifeline: watch_file fires when the write end of a pipe closes" {
    // skip: requires POSIX (not supported on Windows).
    if (OS == .windows) return error.SkipZigTest;
    var fds: [2]std.posix.fd_t = undefined;
    if (std.c.pipe(&fds) != 0) return error.SystemResources;
    var read_open = true;
    var write_open = true;
    defer if (read_open) {
        _ = std.c.close(fds[0]);
    };
    defer if (write_open) {
        _ = std.c.close(fds[1]);
    };
    file_gone_flag.store(false, .release);
    const read_file: std.Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = false } };
    try watch_file(testing.io, read_file, mark_file_gone);
    try testing.expect(!file_gone_flag.load(.acquire));
    _ = std.c.close(fds[1]);
    write_open = false;
    var fired = false;
    for (0..100) |_| {
        if (file_gone_flag.load(.acquire)) {
            fired = true;
            break;
        }
        try testing.io.sleep(.fromMilliseconds(10), .awake);
    }
    try testing.expect(fired);
    _ = std.c.close(fds[0]);
    read_open = false;
}
