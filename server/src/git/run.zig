//! Runs git directly, with no shell: `git -c core.quotepath=false -c core.fsmonitor=false -C DIR
//! ARGS...`. A repository's config must not make git run its fsmonitor helper; a diff caller adds
//! `--no-ext-diff` and `--no-textconv`. stdin and stderr are closed and stdout is read up to a cap.
//! `start` and `wait` split one run: several gits can run at once, and a git that fills its pipe
//! waits until its `wait` reads, so waiting in any order cannot deadlock.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// The time one local git may take from its `wait`.
pub const TIMEOUT_MS = 10_000;
/// The time a network git operation (fetch, pull, push) may take.
pub const NETWORK_TIMEOUT_MS = 60_000;

/// The words before the caller's arguments.
const HEAD_WORDS = 7;

/// How a git run ended.
pub const End = enum {
    /// git did not start.
    not_started,
    /// git exited by itself; `Result.code` is its exit code.
    exited,
    /// git did not end within TIMEOUT_MS and was killed.
    timed_out,
    /// git was killed: its output passed the cap, a signal ended it, or its pipe failed.
    killed,
};

pub const Result = struct {
    /// stdout up to the cap; also on failure (a cut output keeps its first `cap` bytes).
    output: []const u8 = "",
    success: bool = false,
    /// git's exit code; -1: git did not start, did not exit by itself, or timed out.
    code: i32 = -1,
    /// The output passed the cap: git was killed and `output` holds the first `cap` bytes.
    truncated: bool = false,
    end: End = .not_started,

    pub fn successful(result: Result) ?[]const u8 {
        return if (result.success) result.output else null;
    }
};

/// Result of a single git invocation with separated stdout and stderr.
pub const Captured = struct {
    stdout: []const u8 = "",
    stderr: []const u8 = "",
    success: bool = false,
    /// git's exit code; -1: git did not start, did not exit by itself, or timed out.
    code: i32 = -1,
    /// Combined stdout+stderr passed the cap.
    truncated: bool = false,
};

/// A git that `start` launched; `wait` reads it. Null: git did not start.
pub const Started = struct {
    child: ?std.process.Child = null,
};

/// The environment for git: `parent` without `GIT_*` (GIT_DIR, GIT_WORK_TREE and GIT_INDEX_FILE
/// would point git elsewhere) and without `LC_ALL`, plus `GIT_OPTIONAL_LOCKS=0` (a read never
/// takes the index lock) and `LC_ALL=C` (the output is parsed).
pub fn environment(
    gpa: Allocator,
    parent: *const std.process.Environ.Map,
) error{OutOfMemory}!std.process.Environ.Map {
    return environment_op(gpa, parent, true);
}

/// Environment for direct git operations. When `read_only` is true, sets `GIT_OPTIONAL_LOCKS=0`.
/// Always strips `GIT_*` and `LC_ALL`, sets `LC_ALL=C`, disables interactive credential prompts
/// and editors so mutating or network verbs never hang.
pub fn environment_op(
    gpa: Allocator,
    parent: *const std.process.Environ.Map,
    read_only: bool,
) error{OutOfMemory}!std.process.Environ.Map {
    var env: std.process.Environ.Map = .init(gpa);
    errdefer env.deinit();
    for (parent.keys(), parent.values()) |name, value| {
        if (std.mem.startsWith(u8, name, "GIT_") or std.mem.eql(u8, name, "LC_ALL")) continue;
        try env.put(name, value);
    }
    if (read_only) try env.put("GIT_OPTIONAL_LOCKS", "0");
    try env.put("GIT_TERMINAL_PROMPT", "0");
    try env.put("GIT_EDITOR", "true");
    try env.put("GIT_SEQUENCE_EDITOR", "true");
    try env.put("GIT_MERGE_AUTOEDIT", "no");
    try env.put("LC_ALL", "C");
    return env;
}

/// Launches git in `dir`. `env`: from `environment`; null inherits the server's environment.
pub fn start(
    arena: Allocator,
    io: Io,
    env: ?*const std.process.Environ.Map,
    dir: []const u8,
    args: []const []const u8,
) error{OutOfMemory}!Started {
    const child = std.process.spawn(io, .{
        .argv = try argv_of(arena, dir, args),
        .environ_map = env,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{},
    };
    return .{ .child = child };
}

fn argv_of(
    arena: Allocator,
    dir: []const u8,
    args: []const []const u8,
) error{OutOfMemory}![]const []const u8 {
    assert(dir.len > 0);
    const argv = try arena.alloc([]const u8, HEAD_WORDS + args.len);
    const head = [HEAD_WORDS][]const u8{
        "git", "-c", "core.quotepath=false", "-c", "core.fsmonitor=false", "-C", dir,
    };
    @memcpy(argv[0..HEAD_WORDS], &head);
    @memcpy(argv[HEAD_WORDS..], args);
    return argv;
}

/// Runs git once more with stderr kept: stdout, then stderr, at most `cap` bytes in all. A
/// caller runs it after a failure only, for the words git gives about it. "": git did not run.
pub fn run_with_errors(
    arena: Allocator,
    io: Io,
    env: ?*const std.process.Environ.Map,
    dir: []const u8,
    args: []const []const u8,
    cap: usize,
) error{OutOfMemory}![]const u8 {
    var child = std.process.spawn(io, .{
        .argv = try argv_of(arena, dir, args),
        .environ_map = env,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return "",
    };
    defer child.kill(io);
    const timeout: Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(
        TIMEOUT_MS,
    ), .clock = .awake } };
    var storage: Io.File.MultiReader.Buffer(2) = undefined;
    var multi: Io.File.MultiReader = undefined;
    multi.init(arena, io, storage.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer multi.deinit();
    const deadline = timeout.toDeadline(io);
    while (multi.fill(1, deadline)) |_| {
        if (multi.reader(0).buffered().len + multi.reader(1).buffered().len > cap) break;
    } else |err| switch (err) {
        error.EndOfStream => {},
        error.Canceled, error.ConcurrencyUnavailable, error.Timeout => return "",
    }
    const out = try std.mem.concat(arena, u8, &.{
        multi.reader(0).buffered(), multi.reader(1).buffered(),
    });
    return out[0..@min(out.len, cap)];
}

/// Reads the started git's stdout, up to `cap` bytes, and waits for its end.
pub fn wait(
    arena: Allocator,
    io: Io,
    started: *Started,
    cap: usize,
) error{OutOfMemory}!Result {
    const child = if (started.child) |*child| child else return .{};
    defer started.child = null;
    defer child.kill(io);
    const timeout: Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(
        TIMEOUT_MS,
    ), .clock = .awake } };
    var storage: Io.File.MultiReader.Buffer(1) = undefined;
    var multi: Io.File.MultiReader = undefined;
    multi.init(arena, io, storage.toStreams(), &.{child.stdout.?});
    defer multi.deinit();
    const reader = multi.reader(0);
    const deadline = timeout.toDeadline(io);
    while (multi.fill(1, deadline)) |_| {
        if (reader.buffered().len > cap) {
            return .{
                .output = try arena.dupe(u8, reader.buffered()[0..cap]),
                .truncated = true,
                .end = .killed,
            };
        }
    } else |err| switch (err) {
        error.EndOfStream => {},
        error.Timeout => return .{ .end = .timed_out },
        error.Canceled, error.ConcurrencyUnavailable => return .{ .end = .killed },
    }
    multi.checkAnyError() catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .end = .killed },
    };
    const term = child.wait(io) catch return .{ .end = .killed };
    const code: i32, const end: End = switch (term) {
        .exited => |exit| .{ exit, .exited },
        else => .{ -1, .killed },
    };
    return .{
        .output = try multi.toOwnedSlice(0),
        .success = term.eql(.success),
        .code = code,
        .end = end,
    };
}

/// `start`, then `wait`.
pub fn run(
    arena: Allocator,
    io: Io,
    env: ?*const std.process.Environ.Map,
    dir: []const u8,
    args: []const []const u8,
    cap: usize,
) error{OutOfMemory}!Result {
    var started = try start(arena, io, env, dir, args);
    return wait(arena, io, &started, cap);
}

/// Runs git once, capturing stdout and stderr separately up to `cap` combined bytes.
pub fn run_captured(
    arena: Allocator,
    io: Io,
    env: ?*const std.process.Environ.Map,
    dir: []const u8,
    args: []const []const u8,
    cap: usize,
    timeout_ms: i64,
) error{OutOfMemory}!Captured {
    var child = std.process.spawn(io, .{
        .argv = try argv_of(arena, dir, args),
        .environ_map = env,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .stderr = "git: failed to start git process" },
    };
    defer child.kill(io);
    const timeout: Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(
        timeout_ms,
    ), .clock = .awake } };
    var storage: Io.File.MultiReader.Buffer(2) = undefined;
    var multi: Io.File.MultiReader = undefined;
    multi.init(arena, io, storage.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer multi.deinit();
    const deadline = timeout.toDeadline(io);
    var truncated = false;
    while (multi.fill(1, deadline)) |_| {
        if (multi.reader(0).buffered().len + multi.reader(1).buffered().len > cap) {
            truncated = true;
            break;
        }
    } else |err| switch (err) {
        error.EndOfStream => {},
        error.Timeout => return .{
            .stdout = try arena.dupe(u8, multi.reader(0).buffered()),
            .stderr = "git: command timed out",
            .code = -1,
        },
        error.Canceled, error.ConcurrencyUnavailable => return .{
            .stdout = try arena.dupe(u8, multi.reader(0).buffered()),
            .stderr = "git: command interrupted",
            .code = -1,
        },
    }
    if (truncated) {
        const out = multi.reader(0).buffered();
        const err_buf = multi.reader(1).buffered();
        const out_keep = @min(out.len, cap);
        const err_keep = @min(err_buf.len, cap - out_keep);
        return .{
            .stdout = try arena.dupe(u8, out[0..out_keep]),
            .stderr = try arena.dupe(u8, err_buf[0..err_keep]),
            .truncated = true,
            .code = -1,
        };
    }
    multi.checkAnyError() catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .stderr = "git: pipe read error" },
    };
    const term = child.wait(io) catch return .{ .stderr = "git: wait failed" };
    const code: i32 = switch (term) {
        .exited => |exit| exit,
        else => -1,
    };
    return .{
        .stdout = try multi.toOwnedSlice(0),
        .stderr = try multi.toOwnedSlice(1),
        .success = term.eql(.success),
        .code = code,
    };
}
