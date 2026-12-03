//! State conformance between two server binaries (docs: 13-state-layout section 4).
//!
//!   zig build state_conformance -- --writer BIN --reader BIN [--reference writer|reader]
//!
//! 1. The writer makes a state folder (a private root under the temp folder, one project, one
//!    session with one durable event). The reader opens the project and session files with its
//!    runner, reads the session and closes. The files keep their contents (WAL checkpoints aside).
//! 2. The same with the roles swapped.
//! 3. After the same workload on both binaries, project.db, session.db, planner.db and trust.db
//!    have the same user_version and the same sqlite_schema rows.
//! 4. As 1, and the writer then runs a `!!` line: when it runs it as a bypass line, session.db
//!    has the `user_bypass` table with the 13a text and one row; the reader still opens the files
//!    and does not change them.
//! 5. The same with the roles swapped.
//!
//! With --reverse --reference writer --base DIR, the reference writes the state. DIR is a
//! private folder with a short path for the sockets. The fake_provider next to the writer
//! runs on loopback. The reader checks both session pages, the transcript, plans, workers,
//! and settings on the wire.
//! Each run gets a private HOME (and USERPROFILE) and YMIR_STATE_DIR under its root, never
//! ~/.ymir. The runner reads its requests from a file in its root; the database reads open the
//! files read-only. The guard needs POSIX utilities and Git; run it only where a private /tmp
//! fixture is available.
//! Exit 0 when every check passes, 1 when one fails, 2 on a usage error.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const json = std.json;
const common = @import("common.zig");
const safe_root = @import("safe_root");
const sqlite = @import("sqlite");

const USAGE = "usage: state_conformance --writer BIN --reader BIN " ++
    "[--reference writer|reader] [--base DIR] [--prove-root | --reverse]\n";
const SESSION = "s_conformance";
const TITLE = "conformance";
const RUN_SECONDS = 60;
/// The most rows and column bytes that one database read keeps.
const QUERY_ROWS_MAX = 100_000;
const QUERY_BYTES_MAX = 64 << 20;
/// The most lines of each side that a schema or dump difference shows.
const DIFF_LINES_MAX = 20;
/// The most messages that one wire wait takes before it gives up.
const TAKES_MAX = 10_000;
/// The longest line that the wire client keeps.
const SOCKET_LINE_MAX = 16 << 20;
/// How often a wait for a line in a log file looks again.
const POLL_MS = 10;

const Role = enum {
    writer,
    reader,

    fn other(role: Role) Role {
        return switch (role) {
            .writer => .reader,
            .reader => .writer,
        };
    }
};

const Database = enum { project, session, planner, trust };
const DATABASES = [_]Database{ .project, .session, .planner, .trust };

const Workload = enum { write, write_bypass };

/// The checks of one run, from the command line.
const Args = struct {
    bins: [2][]const u8,
    reference: ?Role = null,
    base: ?[]const u8 = null,
    prove_root: bool = false,
    reverse: bool = false,
};

/// The arguments, or null on a usage error.
fn parse_args(args: []const []const u8) ?Args {
    var bins: [2]?[]const u8 = .{ null, null };
    var parsed: Args = .{ .bins = undefined };
    var i: usize = 0;
    while (i < args.len) {
        const name = args[i];
        const value: ?[]const u8 = if (i + 1 < args.len) args[i + 1] else null;
        if (std.mem.eql(u8, name, "--reverse")) {
            parsed.reverse = true;
            i += 1;
            continue;
        }
        if (std.mem.eql(u8, name, "--prove-root")) {
            parsed.prove_root = true;
            i += 1;
            continue;
        }
        const given = value orelse return null;
        if (std.mem.eql(u8, name, "--base")) {
            parsed.base = given;
        } else if (std.mem.eql(u8, name, "--reference")) {
            parsed.reference = std.meta.stringToEnum(Role, given) orelse return null;
        } else if (std.mem.eql(u8, name, "--writer")) {
            bins[@backingInt(Role.writer)] = given;
        } else if (std.mem.eql(u8, name, "--reader")) {
            bins[@backingInt(Role.reader)] = given;
        } else return null;
        i += 2;
    }
    parsed.bins = .{ bins[0] orelse return null, bins[1] orelse return null };
    if (parsed.reverse) {
        if (parsed.reference != .writer or parsed.prove_root or parsed.base == null) return null;
    }
    return parsed;
}

const Fatal = error{ Fatal, OutOfMemory, WriteFailed };

/// The state of one run: the binaries, the private temp root and the failure count. A step
/// that cannot go on sets `message` and returns error.Fatal; main prints it and exits with 1.
const Ctx = struct {
    arena: Allocator,
    gpa: Allocator,
    io: Io,
    out: common.Output,
    bins: [2][]const u8,
    reference: ?Role,
    harness: []const u8 = "",
    temp: []const u8 = "",
    failures: u32 = 0,
    message: []const u8 = "",

    fn bin(ctx: *const Ctx, role: Role) []const u8 {
        return ctx.bins[@backingInt(role)];
    }

    fn die(ctx: *Ctx, comptime format: []const u8, args: anytype) Fatal {
        ctx.message = try ctx.arena.print(format, args);
        return error.Fatal;
    }

    fn expect(ctx: *Ctx, ok: bool, comptime format: []const u8, args: anytype) Fatal!void {
        if (!ok) return ctx.die(format, args);
    }

    fn fail(ctx: *Ctx, check: u8, comptime format: []const u8, args: anytype) Fatal!void {
        ctx.failures += 1;
        const text = try ctx.arena.print(format, args);
        try ctx.out.print("FAIL check {d}: {s}\n", .{ check, text });
    }

    fn join(ctx: *Ctx, parts: []const []const u8) Fatal![]const u8 {
        return common.join(ctx.arena, parts);
    }
};

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    var out_buffer: [4096]u8 = undefined;
    var err_buffer: [4096]u8 = undefined;
    var out_file = Io.File.stdout().writer(io, &out_buffer);
    var err_file = Io.File.stderr().writer(io, &err_buffer);
    const out: common.Output = .{ .out = &out_file.interface, .err = &err_file.interface };
    const args = try init.minimal.args.toSlice(arena);
    const parsed = parse_args(args[1..]) orelse {
        try out.print_err("{s}", .{USAGE});
        return 2;
    };
    var ctx: Ctx = .{
        .arena = arena,
        .gpa = init.gpa,
        .io = io,
        .out = out,
        .bins = parsed.bins,
        .reference = parsed.reference,
    };
    const code = run(&ctx, parsed) catch |err| switch (err) {
        error.Fatal => {
            try out.print_err("error: {s}\n", .{ctx.message});
            return 1;
        },
        else => |rest| return rest,
    };
    return code;
}

fn run(ctx: *Ctx, args: Args) Fatal!u8 {
    return switch (builtin.os.tag) {
        .windows => ctx.die("state conformance requires private /tmp fixtures", .{}),
        else => run_posix(ctx, args),
    };
}

fn run_posix(ctx: *Ctx, args: Args) Fatal!u8 {
    const cwd = std.process.currentPathAlloc(ctx.io, ctx.arena) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return ctx.die("cannot read the current folder: {t}", .{err}),
    };
    for (&ctx.bins) |*bin| {
        if (bin.*.len == 0 or bin.*[0] != '/') bin.* = try ctx.join(&.{ cwd, bin.* });
    }
    ctx.harness = try ctx.arena.print("{d}", .{std.c.getpid()});

    if (args.base) |given| {
        try check_root(ctx, given, null, &.{});
        const base = try physical(ctx, given);
        try check_root(ctx, base, null, &.{});
        const dot_git = try ctx.join(&.{ base, ".git" });
        try ctx.expect(!exists(ctx, dot_git), "--base must not be a Git repository", .{});
        const uid = try output(ctx, &.{ "/usr/bin/id", "-u" }, base, null);
        const found = try output(ctx, &.{
            "/usr/bin/find", ".", "-prune", "-type", "d", "-user", uid, "-perm", "0700", "-print",
        }, base, null);
        try ctx.expect(
            std.mem.eql(u8, found, "."),
            "--base must be owned by the caller with mode 0700",
            .{},
        );
        const template = try ctx.join(&.{ base, "s.XXXXXXXX" });
        try check_root(ctx, base, null, &.{template});
        const temp = try output(ctx, &.{ "/usr/bin/mktemp", "-d", template }, base, null);
        const real = std.mem.eql(u8, common.dir_name(temp), base) and
            std.mem.eql(u8, try physical(ctx, temp), temp);
        try ctx.expect(real, "unexpected mktemp directory", .{});
        ctx.temp = temp;
    } else {
        var failure: safe_root.Failure = .{};
        ctx.temp = safe_root.create(ctx.arena, ctx.io, &failure) catch |err|
            return ctx.die("safe-root: {s}{s}: {s}", .{
                failure.path, failure.suffix, safe_root.describe(err),
            });
    }
    try check_root(ctx, ctx.temp, null, &.{});

    if (args.reverse) {
        const result = reverse_state(ctx);
        try check_root(ctx, ctx.temp, null, &.{});
        Io.Dir.cwd().deleteTree(ctx.io, ctx.temp) catch |err|
            return ctx.die("{s}: {t}", .{ ctx.temp, err });
        try result;
        return 0;
    }
    if (args.prove_root) {
        try prove_root(ctx);
        return 0;
    }

    const writer = ctx.bin(.writer);
    const reader = ctx.bin(.reader);
    const root_a = try cross(ctx, 1, writer, reader, .write);
    const root_b = try cross(ctx, 2, reader, writer, .write);
    const root_c = try cross(ctx, 4, writer, reader, .write_bypass);
    const root_d = try cross(ctx, 5, reader, writer, .write_bypass);
    const schema_a = try schema_root(ctx, .writer, "a");
    const schema_b = try schema_root(ctx, .reader, "b");
    for (DATABASES) |which| {
        const sa = try schema(ctx, try db_file(ctx, schema_a, which));
        const sb = try schema(ctx, try db_file(ctx, schema_b, which));
        const own = switch (sa) {
            .ok => |s| s,
            .failed => |why| {
                try ctx.fail(3, "{t}.db: {s}", .{ which, why });
                continue;
            },
        };
        const peer = switch (sb) {
            .ok => |s| s,
            .failed => |why| {
                try ctx.fail(3, "{t}.db: {s}", .{ which, why });
                continue;
            },
        };
        const a = try comparable(ctx, own, peer, which, .writer);
        const b = try comparable(ctx, peer, own, which, .reader);
        if (!std.mem.eql(u8, a, b)) {
            try ctx.fail(3, "{t}.db: the schemas differ (- {s}, + {s}):\n{s}", .{
                which, writer, reader, try line_diff(ctx.arena, a, b),
            });
        } else {
            var digits: usize = 0;
            while (digits < a.len and std.ascii.isDigit(a[digits])) digits += 1;
            const version = if (digits > 0) a[0..digits] else "?";
            try ctx.out.print("check 3: {t}.db schema equal (user_version {s})\n", .{
                which, version,
            });
        }
    }
    try ctx.out.print("state conformance: {d} failure(s); roots {s}, {s}, {s}, {s}, {s}, {s}\n", .{
        ctx.failures, root_a, root_b, root_c, root_d, schema_a, schema_b,
    });
    return if (ctx.failures == 0) 0 else 1;
}

// ---- files, processes and the root guard ----

fn exists(ctx: *Ctx, path: []const u8) bool {
    return common.exists(ctx.io, .cwd(), path);
}

fn fs_failure(ctx: *Ctx, path: []const u8, err: anyerror) Fatal {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.FileNotFound => ctx.die("{s}: No such file or directory", .{path}),
        error.AccessDenied, error.PermissionDenied => ctx.die("{s}: Permission denied", .{path}),
        else => ctx.die("{s}: {s}", .{ path, @errorName(err) }),
    };
}

fn make_dir(ctx: *Ctx, path: []const u8) Fatal!void {
    Io.Dir.cwd().createDirPath(ctx.io, path) catch |err| return fs_failure(ctx, path, err);
}

fn write_file(ctx: *Ctx, path: []const u8, data: []const u8) Fatal!void {
    Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = path, .data = data }) catch |err|
        return fs_failure(ctx, path, err);
}

fn read_text(ctx: *Ctx, path: []const u8) Fatal![]const u8 {
    return switch (try common.read_file(ctx.arena, ctx.io, .cwd(), path)) {
        .ok => |data| data,
        .failed => |why| ctx.die("{s}", .{why}),
    };
}

/// The safe-root guard of the script library: the root, its project and the other paths that
/// a child may use.
fn check_root(
    ctx: *Ctx,
    root: []const u8,
    project: ?[]const u8,
    paths: []const []const u8,
) Fatal!void {
    var failure: safe_root.Failure = .{ .path = root };
    safe_root.check(ctx.gpa, ctx.io, .{
        .root = root,
        .project = project,
        .paths = paths,
    }, &failure) catch |err| return ctx.die("safe-root: {s}{s}: {s}", .{
        failure.path, failure.suffix, safe_root.describe(err),
    });
}

/// The paths that a fixture's runner uses: its folder, HOME, the state folder and planner.db.
fn guard(
    ctx: *Ctx,
    root: []const u8,
    project: ?[]const u8,
    cwd: []const u8,
    home: []const u8,
    extra: []const []const u8,
) Fatal!void {
    const state = try ctx.join(&.{ home, ".ymir" });
    var paths: std.ArrayList([]const u8) = .empty;
    const planner = try ctx.join(&.{ state, "planner.db" });
    try paths.appendSlice(ctx.arena, &.{ cwd, home, state, planner });
    try paths.appendSlice(ctx.arena, extra);
    try check_root(ctx, root, project, paths.items);
}

const RunResult = struct {
    ok: bool,
    stdout: []const u8,
    stderr: []const u8,
};

/// Runs argv in its own process group with stdin from a file (or the null device) and a timeout
/// of RUN_SECONDS; the group is killed at the timeout. A program that cannot start is not ok.
fn run_process(
    ctx: *Ctx,
    argv: []const []const u8,
    cwd: ?[]const u8,
    stdin: ?[]const u8,
) Fatal!RunResult {
    const io = ctx.io;
    var input: ?Io.File = null;
    if (stdin) |path| {
        input = Io.Dir.cwd().openFile(io, path, .{}) catch |err| return fs_failure(ctx, path, err);
    }
    defer if (input) |file| file.close(io);
    var child = std.process.spawn(io, .{
        .argv = argv,
        .cwd = if (cwd) |p| .{ .path = p } else .inherit,
        .stdin = if (input) |file| .{ .file = file } else .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = 0,
    }) catch return .{ .ok = false, .stdout = "", .stderr = "" };
    defer child.kill(io);
    const pid = child.id.?;

    var streams: Io.File.MultiReader.Buffer(2) = undefined;
    var multi: Io.File.MultiReader = undefined;
    multi.init(ctx.gpa, io, streams.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer multi.deinit();
    const timeout: Io.Timeout = .{ .duration = .{
        .raw = .fromSeconds(RUN_SECONDS),
        .clock = .awake,
    } };
    const deadline = timeout.toDeadline(io);
    var timed_out = false;
    while (multi.fill(64, deadline)) |_| {
        const sizes = multi.reader(0).buffered().len + multi.reader(1).buffered().len;
        if (sizes > common.OUTPUT_BYTES_MAX) return ctx.die("{s}: an output is over {d} bytes", .{
            argv[0], common.OUTPUT_BYTES_MAX,
        });
    } else |err| switch (err) {
        error.EndOfStream => {},
        error.Timeout => timed_out = true,
        else => return ctx.die("{s}: {t}", .{ argv[0], err }),
    }
    const stdout = try ctx.arena.dupe(u8, multi.reader(0).buffered());
    const stderr = try ctx.arena.dupe(u8, multi.reader(1).buffered());
    if (timed_out) {
        kill_group(pid);
        return .{ .ok = false, .stdout = stdout, .stderr = stderr };
    }
    const term = child.wait(io) catch |err| return ctx.die("{s}: {t}", .{ argv[0], err });
    return .{ .ok = term.success(), .stdout = stdout, .stderr = stderr };
}

/// Kills the process group of a child that was not waited for yet, so its pid is still ours.
fn kill_group(pid: std.posix.pid_t) void {
    std.posix.kill(-pid, .KILL) catch |err| switch (err) {
        error.ProcessNotFound => {},
        else => std.log.warn("kill {d}: {t}", .{ pid, err }),
    };
}

/// The command for a runner: no host, worker or Git selectors. Git and the runner see the same
/// PATH and HOME. The reference's Git resolver itself removes GIT_* from its environment.
fn isolated(
    ctx: *Ctx,
    argv: []const []const u8,
    cwd: ?[]const u8,
    home: ?[]const u8,
    stdin: ?[]const u8,
) Fatal!RunResult {
    var cmd: std.ArrayList([]const u8) = .empty;
    try cmd.appendSlice(ctx.arena, &.{
        "/usr/bin/env",          "-i", "PATH=/usr/bin:/bin", "LC_ALL=C",
        "GIT_CONFIG_NOSYSTEM=1",
        try ctx.arena.print("{s}={s}", .{
            safe_root.HARNESS_ENV, ctx.harness,
        }),
    });
    if (home) |h| {
        const pairs = [_][2][]const u8{
            .{ "HOME", h },
            .{ "USERPROFILE", h },
            .{ "TMPDIR", h },
            .{ "TMP", h },
            .{ "TEMP", h },
            .{ "YMIR_STATE_DIR", try ctx.join(&.{ h, ".ymir" }) },
            .{ "YMIR_PLANNER_DB", try ctx.join(&.{ h, ".ymir/planner.db" }) },
        };
        for (pairs) |pair| {
            try cmd.append(ctx.arena, try ctx.arena.print("{s}={s}", .{ pair[0], pair[1] }));
        }
    }
    try cmd.appendSlice(ctx.arena, argv);
    return run_process(ctx, cmd.items, cwd, stdin);
}

fn output(
    ctx: *Ctx,
    argv: []const []const u8,
    cwd: ?[]const u8,
    home: ?[]const u8,
) Fatal![]const u8 {
    const r = try isolated(ctx, argv, cwd, home, null);
    if (!r.ok) {
        const command = try std.mem.join(ctx.arena, " ", argv);
        return ctx.die("{s}: {s}", .{ command, r.stderr });
    }
    return std.mem.trimEnd(u8, r.stdout, "\r\n");
}

fn physical(ctx: *Ctx, dir: []const u8) Fatal![]const u8 {
    return output(ctx, &.{ "/bin/pwd", "-P" }, dir, null);
}

fn new_root(ctx: *Ctx, label: []const u8) Fatal![]const u8 {
    const root = try ctx.join(&.{ ctx.temp, label });
    const proj = try ctx.join(&.{ root, "proj" });
    const home = try ctx.join(&.{ root, "home" });
    try guard(ctx, root, null, proj, home, &.{});
    try ctx.expect(!exists(ctx, root), "fixture already exists: {s}", .{root});
    try make_dir(ctx, try ctx.join(&.{ home, ".ymir" }));
    try make_dir(ctx, proj);
    try guard(ctx, root, null, proj, home, &.{});
    _ = try output(ctx, &.{ "/usr/bin/git", "init", "-q", "--template=" }, proj, home);
    return root;
}

/// Before either process can open a DB: the non-worker runner takes its absolute --root; the
/// reference takes the real parent of the absolute Git common dir. Trust is scoped to the
/// working tree. Accept only an ordinary repository where all three agree, and the real launch
/// cwd agrees too. No folder, linked-worktree or missing-Git fallback.
fn preflight(ctx: *Ctx, proj: []const u8, cwd: []const u8, home: []const u8) Fatal!void {
    const common_dir = try output(ctx, &.{
        "git", "-C", proj, "rev-parse", "--path-format=absolute", "--git-common-dir",
    }, cwd, home);
    const top = try output(ctx, &.{ "git", "-C", proj, "rev-parse", "--show-toplevel" }, cwd, home);
    const agree = std.mem.eql(u8, try physical(ctx, proj), proj) and
        std.mem.eql(u8, try physical(ctx, common_dir), try ctx.join(&.{ proj, ".git" })) and
        std.mem.eql(u8, try physical(ctx, top), proj);
    try ctx.expect(agree, "root guard refused project: expected {s}, Git common dir {s}, " ++
        "tree {s}", .{
        proj, common_dir, top,
    });
    const real_cwd = std.mem.eql(u8, try physical(ctx, cwd), proj);
    try ctx.expect(real_cwd, "root guard refused cwd: expected {s}, got {s}", .{ proj, cwd });
}

const RunnerOptions = struct {
    trust: bool = false,
    cwd: ?[]const u8 = null,
    session: []const u8 = SESSION,
};

/// Runs a binary's runner on the root's project with these request lines.
fn run_runner(
    ctx: *Ctx,
    bin: []const u8,
    root: []const u8,
    requests: []const []const u8,
    log: []const u8,
    options: RunnerOptions,
) Fatal!RunResult {
    const proj = try ctx.join(&.{ root, "proj" });
    const home = try ctx.join(&.{ root, "home" });
    const cwd = options.cwd orelse proj;
    const stderr = try ctx.join(&.{ root, try ctx.arena.print("{s}.stderr", .{log}) });
    const stdin = try ctx.join(&.{ root, try ctx.arena.print("{s}.stdin", .{log}) });
    try guard(ctx, root, proj, cwd, home, &.{ stderr, stdin });
    try preflight(ctx, proj, cwd, home);
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(ctx.arena, bin);
    if (options.trust) try argv.appendSlice(ctx.arena, &.{ "--trust", proj });
    try argv.appendSlice(ctx.arena, &.{ "--run", "--root", proj, "--session", options.session });
    var lines: std.ArrayList(u8) = .empty;
    for (requests) |request| {
        try lines.appendSlice(ctx.arena, request);
        try lines.append(ctx.arena, '\n');
    }
    try write_file(ctx, stdin, lines.items);
    const r = try isolated(ctx, argv.items, cwd, home, stdin);
    try write_file(ctx, stderr, r.stderr);
    return r;
}

fn db_file(ctx: *Ctx, root: []const u8, which: Database) Fatal![]const u8 {
    const state = try ctx.join(&.{ root, "proj", ".ymir", "local" });
    return switch (which) {
        .trust => ctx.join(&.{ root, "home", ".ymir", "trust.db" }),
        .planner => ctx.join(&.{ root, "home", ".ymir", "planner.db" }),
        .project => ctx.join(&.{ state, "project.db" }),
        .session => ctx.join(&.{ state, "sessions", SESSION, "session.db" }),
    };
}

// ---- database reads ----

const Cell = union(enum) {
    null,
    integer: i64,
    float: f64,
    text: []const u8,
};

const Rows = struct {
    columns: []const []const u8,
    rows: []const []const Cell,
};

const Read = union(enum) {
    ok: Rows,
    failed: []const u8,
};

/// The rows of the first statement of sql on the file opened read-only, or the message.
fn sqlite_read(ctx: *Ctx, file: []const u8, sql: []const u8) Fatal!Read {
    const arena = ctx.arena;
    const file_z = try arena.dupeSentinel(u8, file, 0);
    var db = sqlite.Db.open(file_z, .read_only) catch |err|
        return .{ .failed = try arena.print("{s}: {s}", .{ file, @errorName(err) }) };
    defer db.close();
    var statement = db.prepare(sql) catch |err| return .{ .failed = try arena.print(
        "{s}: {s} ({s})",
        .{ file, db.error_message(), @errorName(err) },
    ) };
    defer statement.finalize();
    const count = statement.column_count();
    const columns = try arena.alloc([]const u8, count);
    for (columns, 0..) |*name, j| name.* = try arena.dupe(u8, statement.column_name(@intCast(j)));
    var rows: std.ArrayList([]const Cell) = .empty;
    var bytes: u64 = 0;
    while (statement.step() catch |err| return .{ .failed = try arena.print(
        "{s}: {s} ({s})",
        .{ file, db.error_message(), @errorName(err) },
    ) }) {
        if (rows.items.len >= QUERY_ROWS_MAX) {
            return ctx.die("sqlite.read: the result has too many rows", .{});
        }
        const row = try arena.alloc(Cell, count);
        for (row, 0..) |*cell, j| {
            const index: u32 = @intCast(j);
            cell.* = switch (statement.column_type(index)) {
                .integer => .{ .integer = statement.column_int(index) },
                .float => .{ .float = statement.column_float(index) },
                .text, .blob => text: {
                    const data = if (statement.column_type(index) == .text)
                        statement.column_text(index)
                    else
                        statement.column_blob(index);
                    bytes += data.len;
                    if (bytes > QUERY_BYTES_MAX) {
                        return ctx.die("sqlite.read: the result has too many bytes", .{});
                    }
                    break :text .{ .text = try arena.dupe(u8, data) };
                },
                .null => .null,
            };
        }
        try rows.append(arena, row);
    }
    return .{ .ok = .{ .columns = columns, .rows = rows.items } };
}

/// A cell as the script library's tostring shows it; NULL is empty.
fn cell_text(arena: Allocator, cell: Cell) error{OutOfMemory}![]const u8 {
    return switch (cell) {
        .null => "",
        .integer => |n| arena.print("{d}", .{n}),
        .float => |f| float_text(arena, f),
        .text => |t| t,
    };
}

/// tostring of a float: %.14g, and ".0" when that looks like an integer.
fn float_text(arena: Allocator, f: f64) error{OutOfMemory}![]const u8 {
    const g = try format_g(arena, f, 14);
    if (std.mem.findAny(u8, g, ".eni") != null) return g;
    return arena.print("{s}.0", .{g});
}

/// C's %.<precision>g of a finite or infinite float.
fn format_g(arena: Allocator, f: f64, precision: u8) error{OutOfMemory}![]const u8 {
    std.debug.assert(precision >= 1 and precision <= 17);
    if (std.math.isNan(f)) return if (std.math.signbit(f)) "-nan" else "nan";
    if (std.math.isInf(f)) return if (f < 0) "-inf" else "inf";
    var buffer: [64]u8 = undefined;
    const scientific = std.mem.print(&buffer, "{e:.[1]}", .{ @abs(f), precision - 1 }) catch
        unreachable;
    const e_at = std.mem.findScalar(u8, scientific, 'e').?;
    const exponent = std.fmt.parseInt(i32, scientific[e_at + 1 ..], 10) catch unreachable;
    var digits_buffer: [24]u8 = undefined;
    var digits_len: usize = 0;
    for (scientific[0..e_at]) |c| {
        if (c == '.') continue;
        digits_buffer[digits_len] = c;
        digits_len += 1;
    }
    const digits = digits_buffer[0..digits_len];
    var text: std.ArrayList(u8) = .empty;
    if (std.math.signbit(f)) try text.append(arena, '-');
    if (exponent < -4 or exponent >= precision) {
        try text.append(arena, digits[0]);
        const fraction = std.mem.trimEnd(u8, digits[1..], "0");
        if (fraction.len > 0) {
            try text.append(arena, '.');
            try text.appendSlice(arena, fraction);
        }
        const sign: u8 = if (exponent < 0) '-' else '+';
        try text.print(arena, "e{c}{d:0>2}", .{ sign, @abs(exponent) });
        return text.items;
    }
    if (exponent >= 0) {
        const whole: usize = @intCast(exponent + 1);
        try text.appendSlice(arena, digits[0..whole]);
        const fraction = std.mem.trimEnd(u8, digits[whole..], "0");
        if (fraction.len > 0) {
            try text.append(arena, '.');
            try text.appendSlice(arena, fraction);
        }
        return text.items;
    }
    const zeros: usize = @intCast(-exponent - 1);
    const fraction = std.mem.trimEnd(u8, digits, "0");
    try text.appendSlice(arena, "0.");
    try text.appendNTimes(arena, '0', zeros);
    try text.appendSlice(arena, fraction);
    return text.items;
}

/// A column value as SQL text.
fn sql_text(arena: Allocator, cell: Cell) error{OutOfMemory}![]const u8 {
    return switch (cell) {
        .null => "NULL",
        .integer => |n| arena.print("{d}", .{n}),
        .float => |f| format_g(arena, f, 17),
        .text => |t| quoted: {
            var text: std.ArrayList(u8) = .empty;
            try text.append(arena, '\'');
            for (t) |c| {
                if (c == '\'') try text.append(arena, '\'');
                try text.append(arena, c);
            }
            try text.append(arena, '\'');
            break :quoted text.items;
        },
    };
}

const Text = union(enum) {
    ok: []const u8,
    failed: []const u8,
};

/// The rows of sql as lines, the columns joined by "|"; or the message.
fn query(ctx: *Ctx, file: []const u8, sql: []const u8) Fatal!Text {
    const rows = switch (try sqlite_read(ctx, file, sql)) {
        .ok => |r| r,
        .failed => |why| return .{ .failed = why },
    };
    var text: std.ArrayList(u8) = .empty;
    for (rows.rows, 0..) |row, i| {
        if (i > 0) try text.append(ctx.arena, '\n');
        for (row, 0..) |cell, j| {
            if (j > 0) try text.append(ctx.arena, '|');
            try text.appendSlice(ctx.arena, try cell_text(ctx.arena, cell));
        }
    }
    return .{ .ok = text.items };
}

/// The query text, or null when the read failed.
fn query_or_null(ctx: *Ctx, file: []const u8, sql: []const u8) Fatal!?[]const u8 {
    return switch (try query(ctx, file, sql)) {
        .ok => |t| t,
        .failed => null,
    };
}

/// The `user_bypass` table, made in place at a session's first `!!` line (13a, session.db).
const USER_BYPASS = "CREATE TABLE user_bypass (id INTEGER PRIMARY KEY AUTOINCREMENT, " ++
    "at INTEGER NOT NULL, item TEXT NOT NULL,\n" ++
    " author TEXT NOT NULL, client TEXT NOT NULL DEFAULT '', cwd TEXT NOT NULL, " ++
    "command TEXT NOT NULL,\n" ++
    " exit INTEGER, ended_at INTEGER NOT NULL DEFAULT 0);";

/// Tables made in place on first use (13a): a reader may add one when its text is this DDL.
fn in_place(which: Database) []const []const u8 {
    return switch (which) {
        .session => &.{
            "CREATE TABLE agent_message (n INTEGER PRIMARY KEY AUTOINCREMENT, " ++
                "at INTEGER NOT NULL,\n" ++
                " data TEXT NOT NULL, ctx_window INTEGER NOT NULL DEFAULT 0);",
            USER_BYPASS,
        },
        .project, .planner, .trust => &.{},
    };
}

/// The schema text of each object (sqlite_schema order), each table's rows after it.
fn dump_text(ctx: *Ctx, file: []const u8) Fatal!Text {
    const arena = ctx.arena;
    const objects = switch (try sqlite_read(
        ctx,
        file,
        "SELECT type, name, sql FROM sqlite_schema ORDER BY rowid;",
    )) {
        .ok => |r| r,
        .failed => |why| return .{ .failed = why },
    };
    var text: std.ArrayList(u8) = .empty;
    for (objects.rows) |object| {
        const kind = cell_string(object[0]);
        const name = cell_string(object[1]);
        if (object[2] == .text and !std.mem.startsWith(u8, name, "sqlite_")) {
            try text.print(arena, "{s};\n", .{object[2].text});
        }
        if (!std.mem.eql(u8, kind, "table")) continue;
        var escaped: std.ArrayList(u8) = .empty;
        for (name) |c| {
            if (c == '"') try escaped.append(arena, '"');
            try escaped.append(arena, c);
        }
        const sql = try arena.print("SELECT * FROM \"{s}\" ORDER BY rowid;", .{escaped.items});
        const rows = switch (try sqlite_read(ctx, file, sql)) {
            .ok => |r| r,
            .failed => |why| return .{ .failed = why },
        };
        for (rows.rows) |row| {
            try text.print(arena, "INSERT INTO {s} VALUES(", .{name});
            for (row, 0..) |cell, j| {
                if (j > 0) try text.append(arena, ',');
                try text.appendSlice(arena, try sql_text(arena, cell));
            }
            try text.appendSlice(arena, ");\n");
        }
    }
    return .{ .ok = text.items };
}

fn cell_string(cell: Cell) []const u8 {
    return switch (cell) {
        .text => |t| t,
        .null, .integer, .float => "",
    };
}

/// The dump; with `before`, an in-place table that the reader added is left out.
fn dump(ctx: *Ctx, file: []const u8, which: Database, before: ?[]const u8) Fatal!Text {
    const result = try dump_text(ctx, file);
    const old = before orelse return result;
    var text = switch (result) {
        .ok => |t| t,
        .failed => return result,
    };
    for (in_place(which)) |ddl| {
        const at = std.mem.find(u8, text, ddl) orelse continue;
        if (std.mem.find(u8, old, ddl) != null) continue;
        const end = @min(text.len, at + ddl.len + 1);
        text = try std.mem.concat(ctx.arena, u8, &.{ text[0..at], text[end..] });
    }
    return .{ .ok = text };
}

const Side = enum { reference, zig };

/// Shared objects stay, even if an older schema did not have them. A permitted extra can be
/// absent on the other side; it cannot hide a change to shared DDL or row order.
const Extra = struct { side: Side, which: Database, kind: []const u8, name: []const u8 };
const EXTRAS = [_]Extra{
    .{ .side = .reference, .which = .project, .kind = "table", .name = "decision" },
    .{ .side = .reference, .which = .project, .kind = "index", .name = "decision_key" },
    .{ .side = .zig, .which = .session, .kind = "table", .name = "user_bypass" },
    .{ .side = .zig, .which = .planner, .kind = "table", .name = "backlog" },
    .{ .side = .zig, .which = .planner, .kind = "index", .name = "backlog_project" },
    .{ .side = .zig, .which = .trust, .kind = "table", .name = "trusted_host" },
};

fn allowed_extra(side: Side, which: Database, kind: []const u8, name: []const u8) bool {
    for (EXTRAS) |extra| {
        if (extra.side != side or extra.which != which) continue;
        if (std.mem.eql(u8, extra.kind, kind) and std.mem.eql(u8, extra.name, name)) return true;
    }
    return false;
}

const Schema = struct {
    version: []const u8,
    rows: []const []const Cell,

    fn has(s: Schema, kind: []const u8, name: []const u8) bool {
        for (s.rows) |row| {
            const same_kind = std.mem.eql(u8, cell_string(row[0]), kind);
            if (same_kind and std.mem.eql(u8, cell_string(row[1]), name)) return true;
        }
        return false;
    }
};

const SchemaRead = union(enum) {
    ok: Schema,
    failed: []const u8,
};

fn schema(ctx: *Ctx, file: []const u8) Fatal!SchemaRead {
    if (!exists(ctx, file)) return .{ .failed = try ctx.arena.print("missing {s}", .{file}) };
    const version = switch (try query(ctx, file, "PRAGMA user_version;")) {
        .ok => |t| t,
        .failed => |why| return .{ .failed = why },
    };
    const rows = switch (try sqlite_read(
        ctx,
        file,
        "SELECT type, name, tbl_name, sql FROM sqlite_schema ORDER BY rowid;",
    )) {
        .ok => |r| r,
        .failed => |why| return .{ .failed = why },
    };
    return .{ .ok = .{ .version = version, .rows = rows.rows } };
}

fn comparable(ctx: *Ctx, own: Schema, peer: Schema, which: Database, role: Role) Fatal![]const u8 {
    const side: ?Side = if (ctx.reference) |reference|
        (if (role == reference) .reference else .zig)
    else
        null;
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(ctx.arena, own.version);
    for (own.rows) |row| {
        const kind = cell_string(row[0]);
        const name = cell_string(row[1]);
        const extra = if (side) |s| allowed_extra(s, which, kind, name) else false;
        if (peer.has(kind, name) or !extra) {
            try text.print(ctx.arena, "\n{s}|{s}|{s}|{s}", .{
                kind, name, cell_string(row[2]), cell_string(row[3]),
            });
        }
    }
    return text.items;
}

/// The lines of `a` missing from `b` and of `b` missing from `a`, at most DIFF_LINES_MAX of each.
fn line_diff(arena: Allocator, a: []const u8, b: []const u8) error{OutOfMemory}![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    try missing(arena, &text, a, b, '-');
    try missing(arena, &text, b, a, '+');
    return text.items;
}

fn missing(
    arena: Allocator,
    text: *std.ArrayList(u8),
    lines: []const u8,
    other: []const u8,
    mark: u8,
) error{OutOfMemory}!void {
    var shown: u32 = 0;
    var it = std.mem.splitScalar(u8, lines, '\n');
    while (it.next()) |line| {
        if (shown >= DIFF_LINES_MAX) break;
        if (has_line(other, line)) continue;
        if (text.items.len > 0) try text.append(arena, '\n');
        try text.print(arena, "{c} {s}", .{ mark, line });
        shown += 1;
    }
}

fn has_line(text: []const u8, line: []const u8) bool {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |candidate| {
        if (std.mem.eql(u8, candidate, line)) return true;
    }
    return false;
}

// ---- runner messages ----

/// A JSON value's field; a JSON null reads as absent, as in the script library.
fn field(value: ?json.Value, key: []const u8) ?json.Value {
    const v = value orelse return null;
    if (v != .object) return null;
    const got = v.object.get(key) orelse return null;
    if (got == .null) return null;
    return got;
}

fn string_of(value: ?json.Value) ?[]const u8 {
    const v = value orelse return null;
    return if (v == .string) v.string else null;
}

fn integer_of(value: ?json.Value) ?i64 {
    const v = value orelse return null;
    return if (v == .integer) v.integer else null;
}

/// A number equal to n, integer or float.
fn number_is(value: ?json.Value, n: i64) bool {
    const v = value orelse return false;
    return switch (v) {
        .integer => |i| i == n,
        .float => |f| f == @as(f64, @floatFromInt(n)),
        else => false,
    };
}

fn string_is(value: ?json.Value, expected: []const u8) bool {
    const s = string_of(value) orelse return false;
    return std.mem.eql(u8, s, expected);
}

fn decode(arena: Allocator, line: []const u8) ?json.Value {
    return json.parseFromSliceLeaky(json.Value, arena, line, .{}) catch null;
}

fn runner_message(arena: Allocator, line: []const u8) ?json.Value {
    const message = decode(arena, line) orelse return null;
    if (message != .object) return null;
    if (!string_is(field(message, "jsonrpc"), "2.0")) return null;
    return message;
}

fn ready_seq(arena: Allocator, out: []const u8) ?i64 {
    var lines = std.mem.tokenizeScalar(u8, out, '\n');
    while (lines.next()) |line| {
        const message = runner_message(arena, line) orelse continue;
        if (!string_is(field(message, "method"), "runner/ready")) continue;
        if (field(message, "id") != null) continue;
        const params = field(message, "params") orelse continue;
        if (params != .object) continue;
        if (string_of(field(params, "session")) == null) continue;
        const seq = integer_of(field(params, "last_seq")) orelse continue;
        if (seq >= 0) return seq;
    }
    return null;
}

/// The response to this request, not a notification or another request's result.
fn response(arena: Allocator, out: []const u8, id: i64) ?json.Value {
    var lines = std.mem.tokenizeScalar(u8, out, '\n');
    while (lines.next()) |line| {
        const message = runner_message(arena, line) orelse continue;
        if (number_is(field(message, "id"), id) and field(message, "method") == null) {
            return message;
        }
    }
    return null;
}

const WRITE = [_][]const u8{
    "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"session/update\",\"params\":{\"session\":\"" ++
        SESSION ++ "\",\"title\":\"" ++ TITLE ++ "\"}}",
    "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/read\",\"params\":{\"session\":\"" ++
        SESSION ++ "\"}}",
};
/// The workload of checks 4 and 5: a `!!` line after the write. A writer that runs it as a
/// bypass line (its item has `x-ymir/bypass`) has made `user_bypass` with the 13a text; the end
/// of the input ends the line.
const WRITE_BYPASS = WRITE ++ [_][]const u8{
    "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"command/exec\",\"params\":{\"session\":\"" ++
        SESSION ++ "\",\"command\":\"echo conformance\"," ++
        "\"x-ymir/bypass\":true,\"author\":{\"id\":\"u_conformance\",\"name\":\"\"," ++
        "\"via\":\"local\"}}}",
};
const READ = [_][]const u8{
    "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"session/read\",\"params\":{\"session\":\"" ++
        SESSION ++ "\"}}",
};

fn optional_seq(arena: Allocator, seq: ?i64) error{OutOfMemory}![]const u8 {
    const n = seq orelse return "nil";
    return arena.print("{d}", .{n});
}

// ---- checks 1, 2, 4 and 5 ----

/// One writes, the other reads. Returns the root for the report.
fn cross(
    ctx: *Ctx,
    check: u8,
    writer: []const u8,
    reader: []const u8,
    workload: Workload,
) Fatal![]const u8 {
    const arena = ctx.arena;
    const root = try new_root(ctx, try arena.print("check{d}", .{check}));
    const requests: []const []const u8 = switch (workload) {
        .write => &WRITE,
        .write_bypass => &WRITE_BYPASS,
    };
    const r = try run_runner(ctx, writer, root, requests, "writer", .{});
    if (ready_seq(arena, r.stdout) == null) {
        try ctx.fail(check, "the writer did not open: {s} {s}", .{ r.stdout, r.stderr });
        return root;
    }
    const update = response(arena, r.stdout, 1);
    const result = field(update, "result");
    if (result == null or result.? != .object) {
        try ctx.fail(check, "the writer's session/update failed: {s}", .{r.stdout});
    }
    const session_db = try db_file(ctx, root, .session);
    const ran_bypass = std.mem.find(u8, r.stdout, "\"x-ymir/bypass\":true") != null;
    if (workload == .write_bypass and ran_bypass) {
        const ddl = try query(
            ctx,
            session_db,
            "SELECT sql FROM sqlite_schema WHERE name = 'user_bypass';",
        );
        const ddl_text = switch (ddl) {
            .ok => |t| t,
            .failed => "",
        };
        const ddl_full = try std.mem.concat(arena, u8, &.{ ddl_text, ";" });
        if (ddl_text.len == 0) {
            const why = switch (ddl) {
                .ok => "nil",
                .failed => |w| w,
            };
            try ctx.fail(check, "the writer ran a !! line but session.db has no user_bypass " ++
                "table: {s}", .{why});
        } else if (!std.mem.eql(u8, ddl_full, USER_BYPASS)) {
            try ctx.fail(check, "the user_bypass table is not the 13a text:\n{s}", .{ddl_text});
        } else {
            const rows = try query_or_null(ctx, session_db, "SELECT count(*) FROM user_bypass;");
            if (rows == null or !std.mem.eql(u8, rows.?, "1")) {
                try ctx.fail(check, "the !! line did not write one user_bypass row", .{});
            }
        }
    }
    const kept = [_]Database{ .project, .session };
    var before: [2]?[]const u8 = .{ null, null };
    for (kept, &before) |which, *slot| {
        switch (try dump(ctx, try db_file(ctx, root, which), which, null)) {
            .ok => |t| slot.* = t,
            .failed => |why| try ctx.fail(check, "{t}.db: {s}", .{ which, why }),
        }
    }
    const max_seq = try query_or_null(ctx, session_db, "SELECT COALESCE(MAX(seq), 0) FROM event;");
    const seq_written: ?i64 = if (max_seq) |t| std.fmt.parseInt(i64, t, 10) catch null else null;

    const read = try run_runner(ctx, reader, root, &READ, "reader", .{});
    const seq = ready_seq(arena, read.stdout);
    if (seq == null) {
        try ctx.fail(check, "the reader refused the writer's files: {s} {s}", .{
            read.stdout, read.stderr,
        });
    } else if (seq_written == null or seq.? != seq_written.?) {
        try ctx.fail(check, "the reader's last_seq {d} is not the writer's {s}", .{
            seq.?, try optional_seq(arena, seq_written),
        });
    }
    const session = field(field(response(arena, read.stdout, 3), "result"), "session");
    const titled = session != null and session.? == .object and
        string_is(field(session, "title"), TITLE);
    if (!titled) {
        try ctx.fail(check, "the reader's session/read did not return the title: {s}", .{
            read.stdout,
        });
    }
    for (kept, before) |which, old| {
        const prior = old orelse continue;
        const file = try db_file(ctx, root, which);
        const after: []const u8 = switch (try dump(ctx, file, which, prior)) {
            .ok => |t| t,
            .failed => "",
        };
        if (!std.mem.eql(u8, after, prior)) {
            try ctx.fail(check, "the reader changed {t}.db:\n{s}", .{
                which, try line_diff(arena, prior, after),
            });
        }
    }
    try ctx.out.print("check {d}: {s} writes, {s} reads, last_seq {s}\n", .{
        check, writer, reader, try optional_seq(arena, seq),
    });
    return root;
}

// ---- check 3 ----

/// A writer-only root: the reader can add first-use tables on open.
fn schema_root(ctx: *Ctx, role: Role, label: []const u8) Fatal![]const u8 {
    const arena = ctx.arena;
    const bin = ctx.bin(role);
    const root = try new_root(ctx, label);
    const create = try run_runner(ctx, bin, root, &WRITE, "create", .{ .trust = true });
    const session = field(field(response(arena, create.stdout, 1), "result"), "session");
    const created = create.ok and session != null and string_is(field(session, "id"), SESSION) and
        string_is(field(session, "title"), TITLE);
    if (!created) {
        try ctx.fail(3, "{t} session/update: {s} {s}", .{ role, create.stdout, create.stderr });
        return root;
    }
    // Both requests must read the planner. The reference rejects an absent plan after looking
    // it up. The other runner lists the empty project backlog from planner.db.
    const is_reference = ctx.reference != null and ctx.reference.? == role;
    const request = if (is_reference)
        "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"x-ymir/continuation\",\"params\":{" ++
            "\"session\":\"" ++ SESSION ++ "\",\"value\":\"{\\\"action\\\":\\\"arm\\\"," ++
            "\\\"plan\\\":1,\\\"first\\\":1,\\\"last\\\":1,\\\"budget\\\":1," ++
            "\\\"generation\\\":0}\"}}"
    else
        "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"x-ymir/backlog/list\",\"params\":{" ++
            "\"session\":\"" ++ SESSION ++ "\"}}";
    const reopen = try run_runner(ctx, bin, root, &.{request}, "reopen", .{});
    const reply = response(arena, reopen.stdout, 5);
    var found = false;
    if (is_reference) {
        const err = field(reply, "error");
        found = number_is(field(err, "code"), -32602) and
            string_is(field(err, "message"), "continuation rejected") and
            std.mem.find(u8, reopen.stdout, "Disabled (Foreign_Plan)") != null;
    } else if (field(field(reply, "result"), "items")) |items| {
        found = switch (items) {
            .array => |a| a.items.len == 0,
            .object => |o| o.count() == 0,
            else => false,
        };
    }
    if (!reopen.ok or ready_seq(arena, reopen.stdout) == null or !found) {
        try ctx.fail(3, "{t} planner lookup: {s} {s}", .{ role, reopen.stdout, reopen.stderr });
    }
    return root;
}

// ---- --prove-root ----

/// Exercises the production launch path. A bad cwd and a redirected common dir are independent
/// errors. The fake outside project is also inside this private fixture.
fn prove_root(ctx: *Ctx) Fatal!void {
    const arena = ctx.arena;
    const a = try new_root(ctx, "A");
    const proj = try ctx.join(&.{ a, "proj" });
    const home = try ctx.join(&.{ a, "home" });
    const b = try ctx.join(&.{ ctx.temp, "B" });
    try guard(ctx, ctx.temp, null, b, home, &.{});
    try make_dir(ctx, b);
    _ = try output(ctx, &.{ "/usr/bin/git", "init", "-q", "--template=" }, b, home);
    try guard(ctx, ctx.temp, b, b, home, &.{});
    const listing_before = try output(ctx, &.{ "find", ".", "-print" }, b, home);
    const proof: Proof = .{ .a = a, .b = b, .proj = proj, .home = home, .listing = listing_before };
    try refuses(ctx, proof, b, "cwd");
    const dot_git = try ctx.join(&.{ proj, ".git" });
    const saved = try ctx.join(&.{ a, "saved-git" });
    Io.Dir.cwd().rename(dot_git, .cwd(), saved, ctx.io) catch |err|
        return fs_failure(ctx, dot_git, err);
    const b_git = try ctx.join(&.{ b, ".git" });
    try write_file(ctx, dot_git, try arena.print("gitdir: {s}\n", .{b_git}));
    try refuses(ctx, proof, proj, "project");
    Io.Dir.cwd().deleteFile(ctx.io, dot_git) catch |err| return fs_failure(ctx, dot_git, err);
    Io.Dir.cwd().rename(saved, .cwd(), dot_git, ctx.io) catch |err|
        return fs_failure(ctx, saved, err);
    var expected: std.ArrayList([]const u8) = .empty;
    for ([_]Role{ .writer, .reader }) |role| {
        const id = try arena.print("s_proof_{t}", .{role});
        const read = try arena.print(
            "{{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"session/read\"," ++
                "\"params\":{{\"session\":\"{s}\"}}}}",
            .{id},
        );
        const r = try run_runner(ctx, ctx.bin(role), a, &.{read}, @tagName(role), .{
            .cwd = proj,
            .session = id,
        });
        const session = field(field(response(arena, r.stdout, 3), "result"), "session");
        try ctx.expect(r.ok and string_is(field(session, "id"), id), "{s}{s}", .{
            r.stderr, r.stdout,
        });
        const file = try ctx.join(&.{ proj, ".ymir/local/sessions", id, "session.db" });
        const stored = try query_or_null(ctx, file, "SELECT id FROM meta WHERE k = 0;");
        const confirmed = stored != null and std.mem.eql(u8, stored.?, id);
        try ctx.expect(confirmed, "missing proof session: {s}", .{file});
        try expected.append(arena, file);
        try ctx.out.print("{t} session confirmed: {s}\n", .{ role, file });
    }
    const found_argv = [_][]const u8{ "find", ctx.temp, "-name", "session.db", "-print" };
    const found = try output(ctx, &found_argv, ctx.temp, null);
    var lines = std.mem.tokenizeScalar(u8, found, '\n');
    while (lines.next()) |file| {
        const at = for (expected.items, 0..) |want, i| {
            if (std.mem.eql(u8, want, file)) break i;
        } else null;
        try ctx.expect(at != null, "unexpected session DB: {s}", .{file});
        _ = expected.swapRemove(at.?);
    }
    try ctx.expect(expected.items.len == 0, "a proof session disappeared", .{});
    try unchanged(ctx, proof);
    try ctx.out.print("A/B proof passed; sessions only under {s}; B listing unchanged: {s}\n", .{
        proj, b,
    });
}

const Proof = struct {
    a: []const u8,
    b: []const u8,
    proj: []const u8,
    home: []const u8,
    listing: []const u8,
};

fn unchanged(ctx: *Ctx, proof: Proof) Fatal!void {
    const b_state = try ctx.join(&.{ proof.b, ".ymir" });
    try ctx.expect(!exists(ctx, b_state), "B acquired project state", .{});
    const listing = try output(ctx, &.{ "find", ".", "-print" }, proof.b, proof.home);
    try ctx.expect(std.mem.eql(u8, listing, proof.listing), "B tree listing changed", .{});
}

fn refuses(ctx: *Ctx, proof: Proof, cwd: []const u8, reason: []const u8) Fatal!void {
    for ([_]Role{ .writer, .reader }) |role| {
        const r = run_runner(ctx, ctx.bin(role), proof.a, &WRITE, "refused", .{
            .trust = true,
            .cwd = cwd,
        }) catch |err| switch (err) {
            error.Fatal => continue,
            else => |rest| return rest,
        };
        return ctx.die("expected root guard to refuse {s}: {s}", .{ reason, r.stdout });
    }
    const state = try ctx.join(&.{ proof.proj, ".ymir" });
    try ctx.expect(!exists(ctx, state), "A acquired state on refusal", .{});
    const trust = try db_file(ctx, proof.a, .trust);
    try ctx.expect(!exists(ctx, trust), "trust DB opened on refusal", .{});
    try unchanged(ctx, proof);
    try ctx.out.print(
        "refused {s} before launch; B/.ymir absent; B listing unchanged\n",
        .{reason},
    );
}

// ---- --reverse ----

/// A process in its own group whose stdout and stderr go to files in the fixture.
const Spawned = struct {
    child: std.process.Child,
    stdout: []const u8,
    stderr: []const u8,

    fn kill(spawned: *Spawned, io: Io) void {
        if (spawned.child.id) |pid| kill_group(pid);
        spawned.child.kill(io);
    }
};

fn spawn_logged(
    ctx: *Ctx,
    argv: []const []const u8,
    cwd: []const u8,
    stdout: []const u8,
    stderr: []const u8,
) Fatal!Spawned {
    const io = ctx.io;
    const out_file = Io.Dir.cwd().createFile(io, stdout, .{}) catch |err|
        return fs_failure(ctx, stdout, err);
    defer out_file.close(io);
    const err_file = Io.Dir.cwd().createFile(io, stderr, .{}) catch |err|
        return fs_failure(ctx, stderr, err);
    defer err_file.close(io);
    const child = std.process.spawn(io, .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .stdin = .ignore,
        .stdout = .{ .file = out_file },
        .stderr = .{ .file = err_file },
        .pgid = 0,
    }) catch |err| return ctx.die("{s} did not start: {t}", .{ argv[0], err });
    return .{ .child = child, .stdout = stdout, .stderr = stderr };
}

/// The first line of a log file once it is there; null after timeout_ms.
fn wait_line(ctx: *Ctx, path: []const u8, timeout_ms: i64) Fatal!?[]const u8 {
    const start: Io.Timestamp = .now(ctx.io, .awake);
    while (true) {
        const data = try common.read_or_null(ctx.arena, ctx.io, .cwd(), path) orelse "";
        if (std.mem.findScalar(u8, data, '\n')) |end| {
            return std.mem.trimEnd(u8, data[0..end], "\r");
        }
        if (start.untilNow(ctx.io, .awake).toMilliseconds() >= timeout_ms) return null;
        ctx.io.sleep(.fromMilliseconds(POLL_MS), .awake) catch return null;
    }
}

/// The fake provider's URL once its log shows it; null after timeout_ms.
fn wait_url(ctx: *Ctx, path: []const u8, timeout_ms: i64) Fatal!?[]const u8 {
    const start: Io.Timestamp = .now(ctx.io, .awake);
    const prefix = "http://127.0.0.1:";
    while (true) {
        const data = try common.read_or_null(ctx.arena, ctx.io, .cwd(), path) orelse "";
        var from: usize = 0;
        while (std.mem.findPos(u8, data, from, prefix)) |at| {
            from = at + 1;
            var end = at + prefix.len;
            while (end < data.len and std.ascii.isDigit(data[end])) end += 1;
            if (end == at + prefix.len) continue;
            if (std.mem.startsWith(u8, data[end..], "/v1")) return data[at .. end + 3];
        }
        if (start.untilNow(ctx.io, .awake).toMilliseconds() >= timeout_ms) return null;
        ctx.io.sleep(.fromMilliseconds(POLL_MS), .awake) catch return null;
    }
}

/// A line connection to a host socket.
const Conn = struct {
    fd: std.posix.fd_t,
    pending: std.ArrayList(u8) = .empty,
    ended: bool = false,

    fn connect(ctx: *Ctx, path: []const u8) Fatal!Conn {
        const address = Io.net.UnixAddress.init(path) catch
            return ctx.die("{s}: NameTooLong", .{path});
        const stream = address.connect(ctx.io) catch |err| return fs_failure(ctx, path, err);
        const fd = stream.socket.handle;
        if (builtin.os.tag.isDarwin()) {
            // A write to a closed peer gives EPIPE instead of killing the process.
            const SO_NOSIGPIPE: c_int = 0x1022;
            const on: c_int = 1;
            const level = std.c.SOL.SOCKET;
            const size: std.c.socklen_t = @sizeOf(c_int);
            const set = std.c.setsockopt(fd, level, SO_NOSIGPIPE, std.mem.asBytes(&on), size);
            if (set != 0) {
                return ctx.die("{s}: cannot set SO_NOSIGPIPE", .{path});
            }
        }
        return .{ .fd = fd };
    }

    fn close(conn: *Conn) void {
        _ = std.c.close(conn.fd);
        conn.fd = -1;
    }

    fn send(conn: *Conn, ctx: *Ctx, line: []const u8) Fatal!void {
        const data = try std.mem.concat(ctx.arena, u8, &.{ line, "\n" });
        var sent: usize = 0;
        const flags: u32 = if (builtin.os.tag == .linux) std.c.MSG.NOSIGNAL else 0;
        var rounds: u32 = 0;
        while (sent < data.len) : (rounds += 1) {
            if (rounds >= TAKES_MAX) return ctx.die("send: the host takes no more bytes", .{});
            const n = std.c.send(conn.fd, data[sent..].ptr, data.len - sent, flags);
            if (n < 0) {
                switch (std.posix.errno(n)) {
                    .INTR, .AGAIN => continue,
                    else => |e| return ctx.die("send: {t}", .{e}),
                }
            }
            sent += @intCast(n);
        }
    }

    /// The next line without its newline; null on timeout or at the end ("closed").
    fn recv(conn: *Conn, ctx: *Ctx, timeout_ms: i64) Fatal!?[]const u8 {
        const start: Io.Timestamp = .now(ctx.io, .awake);
        var rounds: u32 = 0;
        while (rounds < TAKES_MAX) : (rounds += 1) {
            if (std.mem.findScalar(u8, conn.pending.items, '\n')) |end| {
                const line = try ctx.arena.dupe(u8, conn.pending.items[0..end]);
                const rest = conn.pending.items.len - end - 1;
                @memmove(conn.pending.items[0..rest], conn.pending.items[end + 1 ..]);
                conn.pending.shrinkRetainingCapacity(rest);
                return line;
            }
            if (conn.ended) return null;
            const left = timeout_ms - start.untilNow(ctx.io, .awake).toMilliseconds();
            if (left <= 0) return null;
            var poll_fd = [1]std.posix.pollfd{.{
                .fd = conn.fd,
                .events = std.posix.POLL.IN,
                .revents = 0,
            }};
            const wait_ms: i32 = @intCast(@min(left, std.math.maxInt(i32)));
            const ready = std.posix.poll(&poll_fd, wait_ms) catch |err|
                return ctx.die("recv: {t}", .{err});
            if (ready == 0) return null;
            var buffer: [64 * 1024]u8 = undefined;
            const n = std.posix.read(conn.fd, &buffer) catch |err| switch (err) {
                error.WouldBlock => continue,
                error.ConnectionResetByPeer => 0,
                else => return ctx.die("recv: {t}", .{err}),
            };
            if (n == 0) {
                conn.ended = true;
                continue;
            }
            if (conn.pending.items.len + n > SOCKET_LINE_MAX) {
                return ctx.die("recv: a line is over {d} bytes", .{SOCKET_LINE_MAX});
            }
            try conn.pending.appendSlice(ctx.gpa, buffer[0..n]);
        }
        return null;
    }
};

/// A wire client of one host: its connection, the next request id and the events seen.
const Client = struct {
    conn: Conn,
    id: i64 = 0,
    events: std.ArrayList(json.Value) = .empty,
    hello: json.Value = .null,

    fn take(client: *Client, ctx: *Ctx) Fatal!?json.Value {
        const line = try client.conn.recv(ctx, 1000) orelse return null;
        const message = decode(ctx.arena, line) orelse return ctx.die("not JSON: {s}", .{line});
        if (string_is(field(message, "method"), "event")) {
            try client.events.append(ctx.arena, field(message, "params") orelse .null);
        }
        return message;
    }

    fn call(client: *Client, ctx: *Ctx, method: []const u8, params: []const u8) Fatal!json.Value {
        client.id += 1;
        const request = try ctx.arena.print(
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"{s}\",\"params\":{s}}}",
            .{ client.id, method, params },
        );
        try client.conn.send(ctx, request);
        const start: Io.Timestamp = .now(ctx.io, .awake);
        for (0..TAKES_MAX) |_| {
            if (start.untilNow(ctx.io, .awake).toMilliseconds() >= RUN_SECONDS * 1000) break;
            const message = try client.take(ctx) orelse continue;
            if (number_is(field(message, "id"), client.id) and field(message, "method") == null) {
                return field(message, "result") orelse ctx.die("{s}: {f}", .{
                    method, json.fmt(field(message, "error") orelse .null, .{}),
                });
            }
        }
        return ctx.die("{s}: no reply", .{method});
    }

    fn completed(client: *Client, ctx: *Ctx, session: []const u8) Fatal!json.Value {
        const start: Io.Timestamp = .now(ctx.io, .awake);
        var at: usize = 0;
        for (0..TAKES_MAX) |_| {
            if (start.untilNow(ctx.io, .awake).toMilliseconds() >= RUN_SECONDS * 1000) break;
            if (at < client.events.items.len) {
                const event = client.events.items[at];
                at += 1;
                if (string_is(field(event, "session"), session) and
                    string_is(field(event, "type"), "turn.completed")) return event;
            } else {
                _ = try client.take(ctx);
            }
        }
        return ctx.die("the reference turn did not complete", .{});
    }
};

/// The processes and connections of the reverse check, ended in reverse order.
const Fixture = struct {
    processes: std.ArrayList(Spawned) = .empty,
    clients: std.ArrayList(*Client) = .empty,

    fn end(fixture: *Fixture, io: Io) void {
        for (fixture.clients.items) |client| {
            if (client.conn.fd >= 0) client.conn.close();
        }
        var at = fixture.processes.items.len;
        while (at > 0) {
            at -= 1;
            fixture.processes.items[at].kill(io);
        }
    }
};

const PROMPT = "Read the reference transcript";
const PLAN_TITLE = "Reference plan";
const STEP_TITLE = "Reference step";
const REFERENCE_CODE =
    \\    local p = plan{title="Reference plan", steps={"Reference step"}}
    \\    local w = start{task="Report the fixture result", plan=p.plan, step=1, worktree=false,
    \\      model="fake/m", scout_skip="The fixture has no source files"}
    \\    text(w)
    \\  
;

/// Both hosts share this fixture, but only the reference runs a turn or writes settings.
fn reverse_state(ctx: *Ctx) Fatal!void {
    const arena = ctx.arena;
    const root = try new_root(ctx, "r");
    const proj = try ctx.join(&.{ root, "proj" });
    const home = try ctx.join(&.{ root, "home" });
    const opened = try run_runner(ctx, ctx.bin(.writer), root, &WRITE, "writer", .{
        .trust = true,
    });
    const open_ok = opened.ok and ready_seq(arena, opened.stdout) != null;
    try ctx.expect(open_ok, "reference did not open " ++
        "the fixture: {s}{s}", .{ opened.stderr, opened.stdout });
    const index_count_sql = "SELECT count(*) FROM session;";
    const project_file = try db_file(ctx, root, .project);
    const before = try query_or_null(ctx, project_file, index_count_sql);
    const empty = before != null and std.mem.eql(u8, before.?, "0");
    try ctx.expect(empty, "fixture already has index rows", .{});
    const rules = try ctx.join(&.{ root, "rules.tsv" });
    const code_args = try arena.print("{f}", .{json.fmt(.{
        .language = "lua",
        .code = REFERENCE_CODE,
    }, .{})});
    try guard(ctx, root, proj, proj, home, &.{rules});
    const rule = try arena.print("user\t{s}\tcodemode\t{s}\n", .{ PROMPT, code_args });
    try write_file(ctx, rules, rule);
    const commit = [_][]const u8{
        "git",
        "-c",
        "user.name=Fixture",
        "-c",
        "user.email=fixture@example.invalid",
        "commit",
        "--allow-empty",
        "-qm",
        "Make the fixture",
    };
    _ = try output(ctx, &commit, proj, home);

    var fixture: Fixture = .{};
    defer fixture.end(ctx.io);
    const fake_bin = try ctx.join(&.{ common.dir_name(ctx.bin(.writer)), "fake_provider" });
    const fake_log = try ctx.join(&.{ root, "fake.log" });
    try guard(ctx, root, proj, proj, home, &.{ rules, fake_log });
    const fake_argv = try host_env(ctx, home, &.{
        fake_bin, "--rules", rules, "--text", "Reference reply",
    });
    try fixture.processes.append(arena, try spawn_logged(ctx, fake_argv, proj, fake_log, fake_log));
    const url = try wait_url(ctx, fake_log, 10_000) orelse {
        const screen = try common.read_or_null(arena, ctx.io, .cwd(), fake_log) orelse "";
        return ctx.die("the fake provider did not start: {s}", .{screen});
    };
    const writer = try start_host(ctx, &fixture, root, proj, home, .writer, url);
    const created = field(try writer.call(ctx, "session/create", try arena.print(
        "{{\"root\":{f}}}",
        .{json.fmt(proj, .{})},
    )), "session");
    const newest = string_of(field(created, "id")) orelse string_of(created);
    const made = newest != null and !std.mem.eql(u8, newest.?, SESSION);
    try ctx.expect(made, "reference did not create a session", .{});
    const session_json = try arena.print("{f}", .{json.fmt(newest.?, .{})});
    _ = try writer.call(ctx, "session/subscribe", try arena.print(
        "{{\"session\":{s},\"after_seq\":0}}",
        .{session_json},
    ));
    _ = try writer.call(ctx, "turn/start", try arena.print(
        "{{\"session\":{s},\"input\":{{\"text\":\"{s}\"}}}}",
        .{ session_json, PROMPT },
    ));
    const ended = try writer.completed(ctx, newest.?);
    const turn_ok = string_is(field(field(ended, "data"), "status"), "completed");
    try ctx.expect(turn_ok, "reference turn: {f}", .{
        json.fmt(field(ended, "data") orelse .null, .{}),
    });
    const settings = [_]struct { scope: []const u8, key: []const u8, value: []const u8 }{
        .{ .scope = "project", .key = "mode", .value = "ask" },
        .{ .scope = "session", .key = "mode", .value = "read-only" },
    };
    for (settings) |s| {
        _ = try writer.call(ctx, "settings/write", try arena.print(
            "{{\"session\":{s},\"scope\":\"{s}\",\"values\":{{\"{s}\":\"{s}\"}}}}",
            .{ session_json, s.scope, s.key, s.value },
        ));
    }
    const planner_file = try db_file(ctx, root, .planner);
    const plans = switch (try sqlite_read(ctx, planner_file, "SELECT id, title FROM plan")) {
        .ok => |r| r.rows,
        .failed => |why| return ctx.die("{s}", .{why}),
    };
    const plan_ok = plans.len == 1 and plans[0][1] == .text and
        std.mem.eql(u8, plans[0][1].text, PLAN_TITLE);
    try ctx.expect(plan_ok, "reference did not write the plan", .{});
    const plan_id = plans[0][0];
    const workers = switch (try sqlite_read(ctx, project_file,
        \\
        \\      SELECT id, state FROM run WHERE json_extract(data, '$.plan') > 0
        \\    
    )) {
        .ok => |r| r.rows,
        .failed => |why| return ctx.die("{s}", .{why}),
    };
    try ctx.expect(workers.len == 1, "reference did not write a worker", .{});
    const run_id = workers[0][0];

    const writer_client = fixture.clients.pop().?;
    writer_client.conn.close();
    var writer_host = fixture.processes.pop().?;
    writer_host.kill(ctx.io);
    const reader = try start_host(ctx, &fixture, root, proj, home, .reader, url);
    const project = blk: {
        const projects = field(field(reader.hello, "host"), "projects");
        if (projects) |p| if (p == .array and p.array.items.len > 0) break :blk p.array.items[0];
        break :blk json.Value.null;
    };
    const listed_root = string_is(field(project, "root"), proj);
    try ctx.expect(listed_root, "initialize did not list the fixture's root", .{});
    const project_id = field(project, "id") orelse .null;
    const project_json = try arena.print("{f}", .{json.fmt(project_id, .{})});
    const listed = try reader.call(ctx, "project/sessions", try arena.print(
        "{{\"project\":{s},\"limit\":1}}",
        .{project_json},
    ));
    const first = only_item(field(listed, "sessions"));
    const next = field(listed, "next");
    try ctx.expect(
        first != null and string_is(field(first, "id"), newest.?) and truthy(next),
        "the first page did not list the newest session",
        .{},
    );
    const first_title = string_is(field(first, "title"), PROMPT);
    try ctx.expect(first_title, "the list did not use the first user message", .{});
    const older = try reader.call(ctx, "project/sessions", try arena.print(
        "{{\"project\":{s},\"before\":{f}}}",
        .{ project_json, json.fmt(next.?, .{}) },
    ));
    const second = only_item(field(older, "sessions"));
    try ctx.expect(
        second != null and string_is(field(second, "id"), SESSION) and
            !truthy(field(older, "next")),
        "the second page did not list the older session",
        .{},
    );
    const second_title = string_is(field(second, "title"), TITLE);
    try ctx.expect(second_title, "the list did not use the saved title", .{});
    const snap = field(try reader.call(ctx, "session/subscribe", try arena.print(
        "{{\"session\":{s},\"snapshot\":\"full\"}}",
        .{session_json},
    )), "snapshot");
    try ctx.expect(
        snap != null and string_is(field(field(snap, "session"), "id"), newest.?),
        "wrong session snapshot",
        .{},
    );
    var user = false;
    var reply = false;
    if (field(snap, "items")) |items| if (items == .array) for (items.array.items) |item| {
        const kind = field(item, "kind");
        const item_text = field(field(item, "data"), "text");
        if (string_is(kind, "user_message") and string_is(item_text, PROMPT)) user = true;
        if (string_is(kind, "agent_message") and string_is(item_text, "Reference reply")) {
            reply = true;
        }
    };
    try ctx.expect(user, "the snapshot lost the user message", .{});
    try ctx.expect(reply, "the snapshot lost the reply", .{});
    const plan_rows = field(try reader.call(ctx, "plan/read", try arena.print(
        "{{\"project\":{s}}}",
        .{project_json},
    )), "plans");
    const plan = only_item(plan_rows);
    try ctx.expect(
        plan != null and cell_is(plan_id, field(plan, "id")) and
            string_is(field(plan, "title"), PLAN_TITLE),
        "the planner list lost the reference plan",
        .{},
    );
    const step = blk: {
        const steps = field(plan, "steps") orelse break :blk null;
        if (steps != .array or steps.array.items.len == 0) break :blk null;
        break :blk steps.array.items[0];
    };
    try ctx.expect(
        step != null and string_is(field(step, "title"), STEP_TITLE) and
            number_is(field(step, "step"), 1) and cell_is(run_id, field(step, "worker")),
        "the plan lost the reference step or its worker",
        .{},
    );
    const runs = field(try reader.call(ctx, "workers/list", try arena.print(
        "{{\"session\":{s}}}",
        .{session_json},
    )), "workers");
    const run_item = only_item(runs);
    try ctx.expect(
        run_item != null and cell_is(run_id, field(run_item, "session")) and
            cell_is(plan_id, field(run_item, "plan")) and number_is(field(run_item, "step"), 1),
        "the worker list lost the reference run or its plan link",
        .{},
    );
    for (settings) |s| {
        const read = field(try reader.call(ctx, "settings/read", try arena.print(
            "{{\"session\":{s},\"scope\":\"{s}\",\"keys\":[\"{s}\"]}}",
            .{ session_json, s.scope, s.key },
        )), "settings");
        const setting = only_item(read);
        try ctx.expect(
            setting != null and string_is(field(setting, "key"), s.key) and
                string_is(field(setting, "value"), s.value),
            "the settings read lost the {s} override: {f}",
            .{ s.scope, json.fmt(read orelse json.Value{ .array = .init(arena) }, .{}) },
        );
    }
    const after = try query_or_null(ctx, project_file, index_count_sql);
    const still_empty = after != null and std.mem.eql(u8, after.?, "0");
    try ctx.expect(still_empty, "the reader wrote session index rows", .{});
    try ctx.out.print("reverse state: sessions, transcript, plan, worker and setting passed; " ++
        "index unchanged\n", .{});
}

/// The only item of a JSON array, or null when it is not an array of one item.
fn only_item(value: ?json.Value) ?json.Value {
    const v = value orelse return null;
    if (v != .array or v.array.items.len != 1) return null;
    return v.array.items[0];
}

fn truthy(value: ?json.Value) bool {
    const v = value orelse return false;
    return switch (v) {
        .bool => |b| b,
        .null => false,
        else => true,
    };
}

/// A database value equal to a JSON value, as the script library's == compares them.
fn cell_is(cell: Cell, value: ?json.Value) bool {
    return switch (cell) {
        .integer => |n| number_is(value, n),
        .text => |t| string_is(value, t),
        .float => |f| if (value) |v| (v == .float and v.float == f) else false,
        .null => value == null,
    };
}

/// argv run with the reference fixture's environment.
fn host_env(ctx: *Ctx, home: []const u8, argv: []const []const u8) Fatal![]const []const u8 {
    var cmd: std.ArrayList([]const u8) = .empty;
    try cmd.appendSlice(ctx.arena, &.{
        "/usr/bin/env",
        "-i",
        "PATH=/usr/bin:/bin",
        try ctx.arena.print("HOME={s}", .{home}),
        try ctx.arena.print("TMPDIR={s}", .{home}),
        try ctx.arena.print("YMIR_STATE_DIR={s}", .{try ctx.join(&.{ home, ".ymir" })}),
        "GIT_CONFIG_NOSYSTEM=1",
        try ctx.arena.print("{s}={s}", .{ safe_root.HARNESS_ENV, ctx.harness }),
        "YMIR_TOOLS=all",
        "YMIR_MODEL=fake/m",
        "YMIR_PROVIDER_FAKE_MODELS=m",
    });
    try cmd.appendSlice(ctx.arena, argv);
    return cmd.items;
}

fn start_host(
    ctx: *Ctx,
    fixture: *Fixture,
    root: []const u8,
    proj: []const u8,
    home: []const u8,
    role: Role,
    url: []const u8,
) Fatal!*Client {
    const arena = ctx.arena;
    const listen_dir = try ctx.join(&.{ root, if (role == .writer) "w" else "z" });
    const zig_socket = try ctx.join(&.{ listen_dir, "server.sock" });
    const out_log = try ctx.join(&.{ root, try arena.print("{t}.stdout", .{role}) });
    const err_log = try ctx.join(&.{ root, try arena.print("{t}.host.stderr", .{role}) });
    try guard(ctx, root, proj, proj, home, &.{ listen_dir, zig_socket, out_log, err_log });
    const argv = try host_env(ctx, home, &.{
        try arena.print("YMIR_PROVIDER_FAKE_URL={s}", .{url}),
        ctx.bin(role),
        "--host",
        "--project",
        proj,
        "--listen",
        try arena.print("unix:{s}", .{listen_dir}),
    });
    try fixture.processes.append(arena, try spawn_logged(ctx, argv, proj, out_log, err_log));
    const ready = try wait_line(ctx, out_log, RUN_SECONDS * 1000);
    const socket: ?[]const u8 = if (ready) |line| socket: {
        const prefix = "ready unix:";
        if (!std.mem.startsWith(u8, line, prefix)) break :socket null;
        const rest = line[prefix.len..];
        const spaced = std.mem.findAny(u8, rest, " \t\r\n\x0b\x0c") != null;
        if (rest.len == 0 or spaced) break :socket null;
        break :socket rest;
    } else null;
    const known = socket != null and (std.mem.eql(u8, socket.?, listen_dir) or
        std.mem.eql(u8, socket.?, zig_socket));
    if (!known) {
        const stderr = try common.read_or_null(arena, ctx.io, .cwd(), err_log) orelse "";
        return ctx.die("{t} did not start: {s} {s}", .{ role, ready orelse "nil", stderr });
    }
    try guard(ctx, root, proj, proj, home, &.{socket.?});
    const client = try arena.create(Client);
    client.* = .{ .conn = try Conn.connect(ctx, socket.?) };
    try fixture.clients.append(arena, client);
    client.hello = try client.call(ctx, "initialize", "{\"protocol_version\":1," ++
        "\"client_info\":{\"name\":\"state conformance\",\"version\":\"1\"}}");
    try client.conn.send(ctx, "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\"}");
    return client;
}

// ---- tests ----

test "state_conformance: the arguments of the step" {
    // no reference test: build tool moved from tools/state_conformance.lua;
    // proof: state_conformance-lua.txt vs state_conformance-zig.txt
    const both = parse_args(&.{ "--writer", "w", "--reader", "r" }).?;
    try std.testing.expectEqualStrings("w", both.bins[0]);
    try std.testing.expectEqualStrings("r", both.bins[1]);
    try std.testing.expectEqual(null, both.reference);
    try std.testing.expectEqual(null, parse_args(&.{ "--writer", "w" }));
    try std.testing.expectEqual(null, parse_args(&.{ "--writer", "w", "--reader" }));
    try std.testing.expectEqual(null, parse_args(&.{ "--writer", "w", "--reader", "r", "--x" }));
    const bad_reference = &.{ "--writer", "w", "--reader", "r", "--reference", "both" };
    try std.testing.expectEqual(null, parse_args(bad_reference));
    // --reverse needs --reference writer and --base, and no --prove-root.
    const reverse_no_base = &.{
        "--writer", "w", "--reader", "r", "--reverse", "--reference", "writer",
    };
    try std.testing.expectEqual(null, parse_args(reverse_no_base));
    const reverse = parse_args(&.{
        "--reverse", "--writer", "w", "--reader", "r", "--reference", "writer", "--base", "/b",
    }).?;
    try std.testing.expect(reverse.reverse);
    try std.testing.expectEqual(Role.writer, reverse.reference.?);
    try std.testing.expectEqual(null, parse_args(&.{
        "--reverse", "--prove-root", "--writer", "w", "--reader", "r", "--reference", "writer",
        "--base",    "/b",
    }));
}

test "state_conformance: line_diff lists each side's missing lines" {
    // no reference test: build tool moved from tools/state_conformance.lua;
    // proof: state_conformance-lua.txt vs state_conformance-zig.txt
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("- b\n+ c", try line_diff(arena, "6\na\nb", "6\na\nc"));
    try std.testing.expectEqualStrings("", try line_diff(arena, "6\na", "6\na"));
    var many: std.ArrayList(u8) = .empty;
    for (0..25) |i| try many.print(arena, "{d}\n", .{i});
    const diff = try line_diff(arena, many.items, "");
    try std.testing.expectEqual(DIFF_LINES_MAX - 1, std.mem.count(u8, diff, "\n"));
}

test "state_conformance: SQL text and tostring of values" {
    // no reference test: build tool moved from tools/state_conformance.lua;
    // proof: state_conformance-lua.txt vs state_conformance-zig.txt
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("NULL", try sql_text(arena, .null));
    try std.testing.expectEqualStrings("'it''s'", try sql_text(arena, .{ .text = "it's" }));
    try std.testing.expectEqualStrings("-7", try sql_text(arena, .{ .integer = -7 }));
    try std.testing.expectEqualStrings("1.5", try sql_text(arena, .{ .float = 1.5 }));
    try std.testing.expectEqualStrings("1e+20", try format_g(arena, 1e20, 17));
    try std.testing.expectEqualStrings("1.25e-05", try format_g(arena, 1.25e-5, 17));
    try std.testing.expectEqualStrings("0.0001", try format_g(arena, 1e-4, 17));
    try std.testing.expectEqualStrings("3.0", try float_text(arena, 3.0));
    try std.testing.expectEqualStrings("0.1", try float_text(arena, 0.1));
}

test "state_conformance: in-place tables the reader added are left out" {
    // no reference test: build tool moved from tools/state_conformance.lua;
    // proof: state_conformance-lua.txt vs state_conformance-zig.txt
    try std.testing.expect(allowed_extra(.zig, .session, "table", "user_bypass"));
    try std.testing.expect(!allowed_extra(.reference, .session, "table", "user_bypass"));
    try std.testing.expect(allowed_extra(.reference, .project, "index", "decision_key"));
    try std.testing.expectEqual(2, in_place(.session).len);
    try std.testing.expectEqual(0, in_place(.project).len);
}
