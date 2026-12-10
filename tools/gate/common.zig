//! Shared parts of the gate programs in tools/gate (conformance, doc_check, smoke, gate) and
//! the tool programs in tools/: a child run with a timeout, a file read with a message, a
//! sorted folder list, a new private folder and line output that keeps stdout and stderr in
//! order.
const std = @import("std");
const builtin = @import("builtin");
const safe_root = @import("safe_root");
const Io = std.Io;

/// The largest file that a gate program reads.
pub const FILE_BYTES_MAX = 64 << 20;
/// The largest stdout or stderr of a child that a gate program keeps.
pub const OUTPUT_BYTES_MAX = 64 << 20;
/// The most entries of a folder that a gate program lists.
pub const LIST_MAX = 100_000;

pub const RunOptions = struct {
    cwd: ?[]const u8 = null,
    timeout_seconds: ?u32 = null,
    /// The whole environment of the child; null inherits this process's environment.
    environ_map: ?*const std.process.Environ.Map = null,
};

/// The end of a child run. `failure` says why it did not start or did not exit with 0.
pub const RunResult = struct {
    started: bool,
    exit: ?u8,
    timed_out: bool,
    stdout: []const u8,
    stderr: []const u8,
    failure: ?[]const u8,

    pub fn ok(r: RunResult) bool {
        return r.exit != null and r.exit.? == 0 and !r.timed_out;
    }
};

/// Runs argv (never through a shell) with stdin on the null device and collects its output.
pub fn run(
    arena: std.mem.Allocator,
    io: Io,
    argv: []const []const u8,
    options: RunOptions,
) error{OutOfMemory}!RunResult {
    std.debug.assert(argv.len > 0);
    const timeout: Io.Timeout = if (options.timeout_seconds) |s|
        .{ .duration = .{ .raw = .fromSeconds(s), .clock = .awake } }
    else
        .none;
    const result = std.process.run(arena, io, .{
        .argv = argv,
        .cwd = if (options.cwd) |p| .{ .path = p } else .inherit,
        .environ_map = options.environ_map,
        .stdout_limit = .limited(OUTPUT_BYTES_MAX),
        .stderr_limit = .limited(OUTPUT_BYTES_MAX),
        .timeout = timeout,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Timeout => return .{
            .started = true,
            .exit = null,
            .timed_out = true,
            .stdout = "",
            .stderr = "",
            .failure = "the timeout passed; the program was killed",
        },
        error.StreamTooLong => return .{
            .started = true,
            .exit = null,
            .timed_out = false,
            .stdout = "",
            .stderr = "",
            .failure = try arena.print("{s}: an output is over {d} bytes", .{
                argv[0],
                OUTPUT_BYTES_MAX,
            }),
        },
        else => |e| return .{
            .started = false,
            .exit = null,
            .timed_out = false,
            .stdout = "",
            .stderr = "",
            .failure = try arena.print("{s}: {s}", .{ argv[0], @errorName(e) }),
        },
    };
    return result_from_process(arena, argv[0], result);
}

/// Runs argv (never through a shell) with a fresh, `safe_root`-checked isolated environment.
pub fn run_isolated(
    arena: std.mem.Allocator,
    io: Io,
    env_config: safe_root.IsolatedEnv,
    argv: []const []const u8,
    options: RunOptions,
) error{OutOfMemory}!RunResult {
    std.debug.assert(argv.len > 0);
    std.debug.assert(options.environ_map == null);
    const timeout: Io.Timeout = if (options.timeout_seconds) |s|
        .{ .duration = .{ .raw = .fromSeconds(s), .clock = .awake } }
    else
        .none;
    const result = safe_root.run_isolated(arena, io, env_config, .{
        .argv = argv,
        .cwd = if (options.cwd) |p| .{ .path = p } else .inherit,
        .stdout_limit = .limited(OUTPUT_BYTES_MAX),
        .stderr_limit = .limited(OUTPUT_BYTES_MAX),
        .timeout = timeout,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Timeout => return .{
            .started = true,
            .exit = null,
            .timed_out = true,
            .stdout = "",
            .stderr = "",
            .failure = "the timeout passed; the program was killed",
        },
        error.StreamTooLong => return .{
            .started = true,
            .exit = null,
            .timed_out = false,
            .stdout = "",
            .stderr = "",
            .failure = try arena.print("{s}: an output is over {d} bytes", .{
                argv[0],
                OUTPUT_BYTES_MAX,
            }),
        },
        else => |e| return .{
            .started = false,
            .exit = null,
            .timed_out = false,
            .stdout = "",
            .stderr = "",
            .failure = try arena.print("{s}: {s}", .{ argv[0], @errorName(e) }),
        },
    };
    return result_from_process(arena, argv[0], result);
}

fn result_from_process(
    arena: std.mem.Allocator,
    program: []const u8,
    result: std.process.RunResult,
) error{OutOfMemory}!RunResult {
    var r: RunResult = .{
        .started = true,
        .exit = null,
        .timed_out = false,
        .stdout = result.stdout,
        .stderr = result.stderr,
        .failure = null,
    };
    switch (result.term) {
        .exited => |code| {
            r.exit = code;
            if (code != 0) r.failure = try arena.print("{s} exited with {d}", .{ program, code });
        },
        .signal, .stopped => |sig| r.failure = try arena.print(
            "{s} ended by signal {d}",
            .{ program, signal_number(sig) },
        ),
        .unknown => |code| r.failure = try arena.print(
            "{s} crashed (exception 0x{X})",
            .{ program, code },
        ),
    }
    return r;
}

fn signal_number(sig: std.posix.SIG) u32 {
    if (@typeInfo(std.posix.SIG) == .@"enum") return @intCast(@backingInt(sig));
    return 0;
}

/// A file's bytes, or the message of the failed read ("PATH: No such file or directory").
pub const ReadResult = union(enum) {
    ok: []u8,
    failed: []const u8,
};

pub fn read_file(
    arena: std.mem.Allocator,
    io: Io,
    dir: Io.Dir,
    path: []const u8,
) error{OutOfMemory}!ReadResult {
    const data = dir.readFileAlloc(io, path, arena, .limited(FILE_BYTES_MAX)) catch |err|
        return .{ .failed = try failure_text(arena, path, err) };
    return .{ .ok = data };
}

/// The bytes of a file, or null when it cannot be read.
pub fn read_or_null(
    arena: std.mem.Allocator,
    io: Io,
    dir: Io.Dir,
    path: []const u8,
) error{OutOfMemory}!?[]u8 {
    return switch (try read_file(arena, io, dir, path)) {
        .ok => |data| data,
        .failed => null,
    };
}

const FailureError = Io.Dir.ReadFileAllocError || Io.Dir.OpenError || Io.Dir.Iterator.Error;

fn failure_text(
    arena: std.mem.Allocator,
    path: []const u8,
    err: FailureError,
) error{OutOfMemory}![]const u8 {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.FileNotFound => arena.print("{s}: No such file or directory", .{path}),
        error.AccessDenied, error.PermissionDenied => arena.print(
            "{s}: Permission denied",
            .{path},
        ),
        else => arena.print("{s}: {s}", .{ path, @errorName(err) }),
    };
}

/// True when a file, folder or other entry is at path.
pub fn exists(io: Io, dir: Io.Dir, path: []const u8) bool {
    _ = dir.statFile(io, path, .{}) catch return false;
    return true;
}

/// The names in a folder, sorted by bytes, or the message of the failed list.
pub const ListResult = union(enum) {
    ok: []const []const u8,
    failed: []const u8,
};

pub fn list_sorted(
    arena: std.mem.Allocator,
    io: Io,
    dir: Io.Dir,
    path: []const u8,
) error{ OutOfMemory, TooManyEntries }!ListResult {
    var folder = dir.openDir(io, path, .{ .iterate = true }) catch |err|
        return .{ .failed = try failure_text(arena, path, err) };
    defer folder.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var it = folder.iterate();
    while (it.next(io) catch |err| return .{ .failed = try failure_text(arena, path, err) }) |e| {
        if (names.items.len >= LIST_MAX) return error.TooManyEntries;
        try names.append(arena, try arena.dupe(u8, e.name));
    }
    std.mem.sort([]const u8, names.items, {}, less);
    return .{ .ok = names.items };
}

pub fn less(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// The most names that private_root tries before it gives up.
pub const ROOT_ATTEMPTS_MAX = 16;

/// A new folder BASE/PREFIX.XXXXXX with a random suffix and owner-only rights, as
/// `mktemp -d BASE/PREFIX.XXXXXX` makes it. BASE must exist.
pub fn private_root(
    arena: std.mem.Allocator,
    io: Io,
    base: []const u8,
    prefix: []const u8,
) error{ OutOfMemory, RootUnavailable }![]u8 {
    const alphabet = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
    for (0..ROOT_ATTEMPTS_MAX) |_| {
        var bytes: [6]u8 = undefined;
        io.random(&bytes);
        var suffix: [6]u8 = undefined;
        for (&suffix, bytes) |*s, b| s.* = alphabet[b % alphabet.len];
        const root = try arena.print("{s}/{s}.{s}", .{ base, prefix, &suffix });
        const owner_only: Io.File.Permissions =
            if (builtin.os.tag == .windows) .default_dir else .fromMode(0o700);
        Io.Dir.cwd().createDir(io, root, owner_only) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return error.RootUnavailable,
        };
        return root;
    }
    return error.RootUnavailable;
}

/// The user's cache folder: LOCALAPPDATA on Windows, else XDG_CACHE_HOME or HOME/.cache. Null
/// when the variable is not set.
pub fn user_cache_dir(
    arena: std.mem.Allocator,
    environ: *const std.process.Environ.Map,
) error{OutOfMemory}!?[]const u8 {
    if (builtin.os.tag == .windows) return environ.get("LOCALAPPDATA");
    if (environ.get("XDG_CACHE_HOME")) |dir| {
        if (dir.len > 0) return dir;
    }
    const home = environ.get("HOME") orelse return null;
    if (home.len == 0) return null;
    return try join(arena, &.{ home, ".cache" });
}

/// The most seconds that a clone or checkout of shared_clone takes.
pub const CLONE_SECONDS_MAX = 600;

/// A clone of repo at commit in dest (a new folder) that shares repo's objects, with commit
/// checked out detached. Null when it worked, else the run that failed.
pub fn shared_clone(
    arena: std.mem.Allocator,
    io: Io,
    repo: []const u8,
    commit: []const u8,
    dest: []const u8,
) error{OutOfMemory}!?RunResult {
    const options: RunOptions = .{ .timeout_seconds = CLONE_SECONDS_MAX };
    const clone = try run(arena, io, &.{
        "git", "clone", "-q", "--shared", "--no-checkout", repo, dest,
    }, options);
    if (!clone.ok()) return clone;
    const checkout = try run(arena, io, &.{
        "git", "-C", dest, "checkout", "-q", "--detach", commit,
    }, options);
    if (!checkout.ok()) return checkout;
    return null;
}

/// path.join of the script library: the parts joined by "/"; an absolute part starts again.
pub fn join(arena: std.mem.Allocator, parts: []const []const u8) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (parts) |part| {
        if (part.len == 0) continue;
        const absolute = is_separator(part[0]) or
            (builtin.os.tag == .windows and part.len > 1 and part[1] == ':');
        if (absolute) {
            out.clearRetainingCapacity();
        } else if (out.items.len > 0 and !is_separator(out.items[out.items.len - 1])) {
            try out.append(arena, '/');
        }
        try out.appendSlice(arena, part);
    }
    return out.toOwnedSlice(arena);
}

/// path.dir of the script library: the part before the last separator; "." when none.
pub fn dir_name(p: []const u8) []const u8 {
    const t = trim_separators(p);
    var i = t.len;
    while (i > 0 and !is_separator(t[i - 1])) i -= 1;
    if (i == 0) return ".";
    return trim_separators(t[0..i]);
}

fn trim_separators(p: []const u8) []const u8 {
    var n = p.len;
    while (n > 1 and is_separator(p[n - 1])) n -= 1;
    return p[0..n];
}

fn is_separator(c: u8) bool {
    return c == '/' or (builtin.os.tag == .windows and c == '\\');
}

/// Lua's `string.format("%q", text)`.
pub fn lua_quote(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(arena, '"');
    for (text, 0..) |c, i| {
        if (c == '"' or c == '\\' or c == '\n') {
            try out.append(arena, '\\');
            try out.append(arena, c);
        } else if (c < 0x20 or c == 0x7f) {
            const digit_next = i + 1 < text.len and std.ascii.isDigit(text[i + 1]);
            if (digit_next) {
                try out.print(arena, "\\{d:0>3}", .{c});
            } else {
                try out.print(arena, "\\{d}", .{c});
            }
        } else {
            try out.append(arena, c);
        }
    }
    try out.append(arena, '"');
    return out.items;
}

/// Lua's %s: space, \t, \n, \v, \f, \r.
pub fn is_space(c: u8) bool {
    return c == ' ' or (c >= '\t' and c <= '\r');
}

/// Lua's %w.
pub fn is_alnum(c: u8) bool {
    return std.ascii.isAlphanumeric(c);
}

/// Lua's %w and "_".
pub fn is_word(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// Words that docs, code comments, and skills must not use: code is described in its own terms,
/// never as derived from another version or project (AGENTS.md). Compared in lower case.
pub const FORBIDDEN_WORDS = [_][]const u8{
    "translated from", "copied from", "ported from", "port of", "a port", "as in the old code",
    "same as before",  "odin",
};

/// Returns the first index where `needle` appears in `text` bounded on both sides by bytes that do
/// not match `class`, or null if absent.
pub fn find_bounded(text: []const u8, needle: []const u8, class: fn (u8) bool) ?usize {
    var from: usize = 0;
    while (std.mem.findPos(u8, text, from, needle)) |at| : (from = at + 1) {
        const end = at + needle.len;
        const before_ok = at == 0 or !class(text[at - 1]);
        const after_ok = end == text.len or !class(text[end]);
        if (before_ok and after_ok) return at;
    }
    return null;
}

/// Lines to stdout and stderr. Each stderr write flushes stdout first, so a terminal that shows
/// both gets them in the order they were written.
pub const Output = struct {
    out: *Io.Writer,
    err: *Io.Writer,

    pub fn print(o: Output, comptime format: []const u8, args: anytype) Io.Writer.Error!void {
        try o.out.print(format, args);
        try o.out.flush();
    }

    pub fn print_err(o: Output, comptime format: []const u8, args: anytype) Io.Writer.Error!void {
        try o.out.flush();
        try o.err.print(format, args);
        try o.err.flush();
    }
};

test "join and dir_name follow the script library" {
    // no reference test: build tool moved from tools/*.lua; proof: <tool>-lua.txt vs <tool>-zig.txt
    const gpa = std.testing.allocator;
    const joined = try join(gpa, &.{ "docs", "", "wire.md" });
    defer gpa.free(joined);
    try std.testing.expectEqualStrings("docs/wire.md", joined);
    try std.testing.expectEqualStrings(".", dir_name("README.md"));
    try std.testing.expectEqualStrings("docs/orchestration", dir_name("docs/orchestration/a.md"));
}
