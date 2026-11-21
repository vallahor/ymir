//! The script library: what `ymir-server script FILE` adds to the base libraries. A script runs
//! with the user's rights, like any program the user starts, so these calls reach the file
//! system, the environment and other programs directly. A plugin never gets this library: only
//! the script entry installs it (engine.Options.setup).
//!
//! - `io` and `os`: Lua's libraries on the real file system (io_lib.zig, os_lib.zig).
//! - `fs`: whole-file reads and writes, folders.
//! - `path`: path text (join, dir, base, ext).
//! - `proc.run`: an argv process run, never through a shell, that returns how the program ended.
//! - `sqlite.read`: the rows of one statement on a database file opened read-only.
//! - `env.get`: the environment.
//! - `time`: wall and monotonic clocks, sleep.
//! - `arg`: the script's path at index 0 and its arguments from 1.
//! `json` and `re` come with the base libraries.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const value = @import("value.zig");
const eval = @import("eval.zig");
const lib = @import("lib.zig");
const cm_io = @import("support/io.zig");
const child = @import("../process/child.zig");
const clock = @import("../clock.zig");
const sqlite = @import("../store/sqlite.zig");

const Eval = eval.Eval;
const Value = value.Value;
const TableId = value.TableId;
const FuncId = value.FuncId;
const Error = value.Error;
const NIL = value.NIL;

/// The most argv items of a process run.
pub const ARGV_MAX: usize = child.ARGV_MAX;
/// The bytes proc.run keeps of each output stream.
pub const PROC_OUTPUT_MAX: u32 = 16 << 20;
/// The most names fs.list returns.
pub const LIST_MAX: usize = 1 << 20;
/// The most parts path.join takes.
pub const JOIN_MAX: usize = 256;
/// The most rows sqlite.read returns.
pub const SQLITE_ROWS_MAX: u32 = 1 << 20;
/// The most column bytes sqlite.read returns in all.
pub const SQLITE_BYTES_MAX: u64 = 64 << 20;

/// What the script library needs from the process. It is `Eval.lib_ctx` during the run.
pub const Context = struct {
    gpa: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    /// The script's path, then its arguments.
    args: []const []const u8,
};

fn ctx_of(ev: *Eval) *Context {
    return @ptrCast(@alignCast(ev.lib_ctx.?));
}

/// Installs the script library; `ev.lib_ctx` is a `*Context`.
pub fn setup(ev: *Eval) Error!void {
    const c = ctx_of(ev);
    try @import("io_lib.zig").setup(ev);
    ev.io.core.sys = c.io;
    ev.io.core.env = c.env;
    ev.at_end = @import("io_lib.zig").end;
    try @import("os_lib.zig").setup(ev);

    const a = try value.new_table(&ev.o, ev.arena, c.args.len, .none);
    for (c.args, 0..) |s, i| try value.raw_set(&ev.o, ev.arena, a, value.int_value(@intCast(i)), try value.str_copy(&ev.o, ev.arena, s));
    try value.raw_set_str(&ev.o, ev.arena, ev.globals, "arg", value.table_value(a));

    _ = try add_table(ev, "fs", &.{
        .{ "read", fs_read },               .{ "write", fs_write }, .{ "exists", fs_exists },
        .{ "is_dir", fs_is_dir },           .{ "list", fs_list },   .{ "mkdir", fs_mkdir },
        .{ "remove_tree", fs_remove_tree }, .{ "cwd", fs_cwd },
    });
    const p = try add_table(ev, "path", &.{
        .{ "join", path_join }, .{ "dir", path_dir }, .{ "base", path_base }, .{ "ext", path_ext },
    });
    try value.raw_set_str(&ev.o, ev.arena, p, "sep", try value.str_copy(&ev.o, ev.arena, if (builtin.os.tag == .windows) "\\" else "/"));
    _ = try add_table(ev, "proc", &.{.{ "run", proc_run }});
    _ = try add_table(ev, "sqlite", &.{.{ "read", sqlite_read }});
    _ = try add_table(ev, "env", &.{.{ "get", env_get }});
    _ = try add_table(ev, "time", &.{ .{ "now", time_now }, .{ "clock", time_clock }, .{ "sleep", time_sleep } });
}

fn add_table(ev: *Eval, name: []const u8, fns: []const struct { []const u8, value.Builtin }) Error!TableId {
    const t = try value.new_table(&ev.o, ev.arena, 0, .none);
    try value.raw_set_str(&ev.o, ev.arena, ev.globals, name, value.table_value(t));
    for (fns) |f| try lib.set_fn(ev, t, f[0], f[1]);
    return t;
}

fn check_text(ev: *Eval, args: []const Value, i: usize, name: []const u8) Error![]const u8 {
    var buf: [value.NUMBER_TEXT_MAX]u8 = undefined;
    return ev.arena.dupe(u8, try lib.check_str(ev, args, i, name, &buf));
}

/// A number or a numeric text as a float, else null.
fn number(ev: *Eval, v: Value) ?f64 {
    const n = value.to_number(&ev.o, v) orelse return null;
    return if (n.kind == .int) @floatFromInt(n.u.i) else n.u.f;
}

fn str(ev: *Eval, s: []const u8) Error!Value {
    return value.str_copy(&ev.o, ev.arena, s);
}

/// nil and a message naming the path and the error: the result of a call that failed.
fn fail(ev: *Eval, path: []const u8, e: anyerror) Error![]const Value {
    const msg = switch (e) {
        error.FileNotFound => try std.fmt.allocPrint(ev.arena, "{s}: No such file or directory", .{path}),
        error.AccessDenied, error.PermissionDenied => try std.fmt.allocPrint(ev.arena, "{s}: Permission denied", .{path}),
        else => try std.fmt.allocPrint(ev.arena, "{s}: {s}", .{ path, @errorName(e) }),
    };
    return lib.ret2(ev, NIL, try str(ev, msg));
}

// ---- fs ----

/// fs.read(path): the file's bytes, or nil and a message.
fn fs_read(ev: *Eval, args: []const Value, _: FuncId) Error![]const Value {
    const path = try check_text(ev, args, 0, "read");
    const data = Io.Dir.cwd().readFileAlloc(ctx_of(ev).io, path, ev.arena, .limited(cm_io.FILE_MAX)) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return fail(ev, path, e),
    };
    return lib.ret1(ev, try str(ev, data));
}

/// fs.write(path, text): stores text as the whole file; true, or nil and a message.
fn fs_write(ev: *Eval, args: []const Value, _: FuncId) Error![]const Value {
    const path = try check_text(ev, args, 0, "write");
    var buf: [value.NUMBER_TEXT_MAX]u8 = undefined;
    const data = try lib.check_str(ev, args, 1, "write", &buf);
    Io.Dir.cwd().writeFile(ctx_of(ev).io, .{ .sub_path = path, .data = data }) catch |e| return fail(ev, path, e);
    return lib.ret1(ev, value.TRUE);
}

fn kind_of(ev: *Eval, path: []const u8) ?Io.File.Kind {
    const st = Io.Dir.cwd().statFile(ctx_of(ev).io, path, .{}) catch return null;
    return st.kind;
}

/// fs.exists(path): true when a file, folder or other entry is there.
fn fs_exists(ev: *Eval, args: []const Value, _: FuncId) Error![]const Value {
    const path = try check_text(ev, args, 0, "exists");
    return lib.ret1(ev, value.bool_value(kind_of(ev, path) != null));
}

/// fs.is_dir(path): true for a folder.
fn fs_is_dir(ev: *Eval, args: []const Value, _: FuncId) Error![]const Value {
    const path = try check_text(ev, args, 0, "is_dir");
    return lib.ret1(ev, value.bool_value(kind_of(ev, path) == .directory));
}

fn less(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// fs.list(dir): the names in dir, sorted by bytes, without "." and ".."; or nil and a message.
fn fs_list(ev: *Eval, args: []const Value, _: FuncId) Error![]const Value {
    const path = try check_text(ev, args, 0, "list");
    const io = ctx_of(ev).io;
    var dir = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |e| return fail(ev, path, e);
    defer dir.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (it.next(io) catch |e| return fail(ev, path, e)) |entry| {
        if (names.items.len >= LIST_MAX) return eval.throw_at_caller(ev, "fs.list: the folder has too many entries");
        try names.append(ev.arena, try ev.arena.dupe(u8, entry.name));
    }
    std.mem.sort([]const u8, names.items, {}, less);
    const t = try value.new_table(&ev.o, ev.arena, names.items.len, .none);
    for (names.items, 1..) |n, i| try value.raw_set(&ev.o, ev.arena, t, value.int_value(@intCast(i)), try str(ev, n));
    return lib.ret1(ev, value.table_value(t));
}

/// fs.mkdir(path): makes the folder and its missing parents; true, or nil and a message.
fn fs_mkdir(ev: *Eval, args: []const Value, _: FuncId) Error![]const Value {
    const path = try check_text(ev, args, 0, "mkdir");
    Io.Dir.cwd().createDirPath(ctx_of(ev).io, path) catch |e| return fail(ev, path, e);
    return lib.ret1(ev, value.TRUE);
}

/// fs.remove_tree(path): removes a file or a folder with all it holds; true also when nothing
/// is there, else nil and a message.
fn fs_remove_tree(ev: *Eval, args: []const Value, _: FuncId) Error![]const Value {
    const path = try check_text(ev, args, 0, "remove_tree");
    if (path.len == 0 or std.mem.eql(u8, path, ".") or std.mem.eql(u8, path, "/")) {
        return eval.throw_at_caller(ev, "fs.remove_tree: refuses \"\", \".\" and \"/\"");
    }
    Io.Dir.cwd().deleteTree(ctx_of(ev).io, path) catch |e| return fail(ev, path, e);
    return lib.ret1(ev, value.TRUE);
}

/// fs.cwd(): the current folder as an absolute path.
fn fs_cwd(ev: *Eval, args: []const Value, _: FuncId) Error![]const Value {
    _ = args;
    const p = Io.Dir.cwd().realPathFileAlloc(ctx_of(ev).io, ".", ev.arena) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return fail(ev, ".", e),
    };
    return lib.ret1(ev, try str(ev, p));
}

// ---- path ----

fn is_sep(c: u8) bool {
    return c == '/' or (builtin.os.tag == .windows and c == '\\');
}

/// path.join(a, b, ...): the parts joined by "/"; an absolute part starts the path again.
fn path_join(ev: *Eval, args: []const Value, _: FuncId) Error![]const Value {
    if (args.len > JOIN_MAX) return eval.throw_at_caller(ev, "path.join: too many parts");
    var out: std.ArrayList(u8) = .empty;
    for (0..args.len) |i| {
        const part = try check_text(ev, args, i, "join");
        if (part.len == 0) continue;
        const absolute = is_sep(part[0]) or (builtin.os.tag == .windows and part.len > 1 and part[1] == ':');
        if (absolute) {
            out.clearRetainingCapacity();
        } else if (out.items.len > 0 and !is_sep(out.items[out.items.len - 1])) {
            try out.append(ev.arena, '/');
        }
        try out.appendSlice(ev.arena, part);
    }
    return lib.ret1(ev, try str(ev, out.items));
}

/// The path without its trailing separators (one stays for a root).
fn trim_seps(p: []const u8) []const u8 {
    var n = p.len;
    while (n > 1 and is_sep(p[n - 1])) n -= 1;
    return p[0..n];
}

/// path.dir(p): the part before the last separator; "." when there is none.
fn path_dir(ev: *Eval, args: []const Value, _: FuncId) Error![]const Value {
    const p = trim_seps(try check_text(ev, args, 0, "dir"));
    var i = p.len;
    while (i > 0 and !is_sep(p[i - 1])) i -= 1;
    if (i == 0) return lib.ret1(ev, try str(ev, "."));
    return lib.ret1(ev, try str(ev, trim_seps(p[0..i])));
}

fn base_of(p: []const u8) []const u8 {
    const t = trim_seps(p);
    var i = t.len;
    while (i > 0 and !is_sep(t[i - 1])) i -= 1;
    return t[i..];
}

/// path.base(p): the last part of the path.
fn path_base(ev: *Eval, args: []const Value, _: FuncId) Error![]const Value {
    return lib.ret1(ev, try str(ev, base_of(try check_text(ev, args, 0, "base"))));
}

/// path.ext(p): the last part's extension with its dot (".lua"), or "".
fn path_ext(ev: *Eval, args: []const Value, _: FuncId) Error![]const Value {
    const b = base_of(try check_text(ev, args, 0, "ext"));
    const dot = std.mem.findScalarLast(u8, b, '.') orelse return lib.ret1(ev, try str(ev, ""));
    if (dot == 0) return lib.ret1(ev, try str(ev, ""));
    return lib.ret1(ev, try str(ev, b[dot..]));
}

// ---- proc ----

/// proc.run(argv [, options]): runs argv[1] with the other items as its arguments, never through
/// a shell, with the script's environment. options: cwd (a folder), timeout (seconds; the
/// program and its process group or job are killed after it), stdin (text the program reads,
/// then the end of the stream; at most `child.STDIN_MAX` bytes; else the null device), env (a
/// table of NAME = value added to the script's environment; a name that is there already gets
/// the new value).
/// Returns a table: started (false when the program could not start), ok (it exited with 0),
/// exit (the exit code), signal (the POSIX signal that ended it), crash (the Windows exception
/// code that ended it), timed_out, stdout, stderr, truncated (an output was over
/// `PROC_OUTPUT_MAX` bytes and was cut), error (why it did not start or did not exit with 0).
fn proc_run(ev: *Eval, args: []const Value, _: FuncId) Error![]const Value {
    const t = try lib.check_table(ev, args, 0, "run");
    const n = value.raw_len(&ev.o, t);
    if (n < 1) return lib.arg_error(ev, 0, "run", "argv is empty");
    if (n > ARGV_MAX) return lib.arg_error(ev, 0, "run", "argv has too many items");
    const argv = try ev.arena.alloc([]const u8, @intCast(n));
    for (argv, 1..) |*a, i| {
        const v = value.raw_get(&ev.o, t, value.int_value(@intCast(i)));
        var buf: [value.NUMBER_TEXT_MAX]u8 = undefined;
        a.* = switch (v.kind) {
            .string, .int, .float => try ev.arena.dupe(u8, value.basic_tostring(&ev.o, &buf, v)),
            else => return lib.arg_error(ev, 0, "run", try std.fmt.allocPrint(ev.arena, "argv[{d}] is a {s}, not a string", .{ i, value.type_name(v) })),
        };
    }
    var cwd: ?[]const u8 = null;
    var timeout_ns: ?u64 = null;
    var stdin: []const u8 = "";
    var extra: []const [2][]const u8 = &.{};
    const opts = lib.arg(args, 1);
    if (opts.kind == .table) {
        const i = value.raw_get_str(&ev.o, opts.u.t, "stdin");
        if (i.kind == .string) {
            stdin = try ev.arena.dupe(u8, value.as_str(&ev.o, i));
            if (stdin.len > child.STDIN_MAX) return lib.arg_error(ev, 1, "run", try std.fmt.allocPrint(ev.arena, "stdin is over {d} bytes", .{child.STDIN_MAX}));
        } else if (i.kind != .nil) return lib.arg_error(ev, 1, "run", "stdin is not a string");
        const e = value.raw_get_str(&ev.o, opts.u.t, "env");
        if (e.kind == .table) extra = try env_extra(ev, e.u.t) else if (e.kind != .nil) return lib.arg_error(ev, 1, "run", "env is not a table");
        const c = value.raw_get_str(&ev.o, opts.u.t, "cwd");
        if (c.kind == .string) cwd = try ev.arena.dupe(u8, value.as_str(&ev.o, c)) else if (c.kind != .nil) return lib.arg_error(ev, 1, "run", "cwd is not a string");
        const s = value.raw_get_str(&ev.o, opts.u.t, "timeout");
        if (number(ev, s)) |secs| {
            if (!(secs > 0) or secs > 1e9) return lib.arg_error(ev, 1, "run", "timeout is not a positive number of seconds");
            timeout_ns = @intFromFloat(secs * 1e9);
        } else if (s.kind != .nil) return lib.arg_error(ev, 1, "run", "timeout is not a number");
    } else if (opts.kind != .nil) return lib.type_error(ev, args, 1, "run", "table");

    const c = ctx_of(ev);
    const names = c.env.keys();
    const values = c.env.values();
    var env: std.ArrayList([]const u8) = .empty;
    for (names, values) |k, v| {
        if (env_has(extra, k)) continue;
        try env.append(ev.arena, try std.fmt.allocPrint(ev.arena, "{s}={s}", .{ k, v }));
    }
    for (extra) |kv| try env.append(ev.arena, try std.fmt.allocPrint(ev.arena, "{s}={s}", .{ kv[0], kv[1] }));
    if (env.items.len > child.ENV_MAX) return eval.throw_at_caller(ev, "run: the environment has too many variables");

    var system: clock.SystemClock = .init(c.io);
    var out = child.run(c.gpa, c.io, system.clock(), .{
        .argv = argv,
        .env = env.items,
        .cwd = cwd,
        .stdin = stdin,
        .capture_max = PROC_OUTPUT_MAX,
    }, timeout_ns) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.LoopExists, error.SystemResources => return eval.throw_at_caller(ev, try std.fmt.allocPrint(ev.arena, "run: the process wrapper failed: {s}", .{@errorName(e)})),
    };
    defer out.deinit(c.gpa);

    const r = try value.new_table(&ev.o, ev.arena, 0, .none);
    const set = struct {
        fn f(e: *Eval, tab: TableId, k: []const u8, v: Value) Error!void {
            try value.raw_set_str(&e.o, e.arena, tab, k, v);
        }
    }.f;
    try set(ev, r, "started", value.bool_value(out.end != .failed_start));
    try set(ev, r, "ok", value.bool_value(out.end.success()));
    try set(ev, r, "timed_out", value.bool_value(out.timed_out));
    try set(ev, r, "stdout", try str(ev, out.stdout));
    try set(ev, r, "stderr", try str(ev, out.stderr));
    try set(ev, r, "truncated", value.bool_value(out.stdout_total > out.stdout.len or out.stderr_total > out.stderr.len));
    var why: ?[]const u8 = null;
    switch (out.end) {
        .exited => |code| {
            try set(ev, r, "exit", value.int_value(code));
            if (code != 0) why = try std.fmt.allocPrint(ev.arena, "{s} exited with {d}", .{ argv[0], code });
        },
        .signaled => |sig| {
            try set(ev, r, "signal", value.int_value(sig));
            why = try std.fmt.allocPrint(ev.arena, "{s} ended by signal {d}", .{ argv[0], sig });
        },
        .crashed => |code| {
            try set(ev, r, "crash", value.int_value(code));
            why = try std.fmt.allocPrint(ev.arena, "{s} crashed (exception 0x{X})", .{ argv[0], code });
        },
        .failed_start => |f| why = try std.fmt.allocPrint(ev.arena, "{s} did not start: {s} ({d})", .{ argv[0], @tagName(f.reason), f.code }),
    }
    if (out.timed_out) why = "the timeout passed; the program was killed";
    if (why) |w| try set(ev, r, "error", try str(ev, w));
    return lib.ret1(ev, value.table_value(r));
}

/// The NAME = value pairs of proc.run's env option. A name is a non-empty string without
/// "=" or a zero byte; a value is a string or a number.
fn env_extra(ev: *Eval, t: TableId) Error![]const [2][]const u8 {
    var pairs: std.ArrayList([2][]const u8) = .empty;
    var key = NIL;
    while (true) {
        const n = value.table_next(&ev.o, t, key) orelse return lib.arg_error(ev, 1, "run", "env changed during the call");
        if (n.k.kind == .nil) break;
        if (pairs.items.len >= child.ENV_MAX) return lib.arg_error(ev, 1, "run", "env has too many variables");
        key = n.k;
        if (n.k.kind != .string) return lib.arg_error(ev, 1, "run", "an env name is not a string");
        const name = try ev.arena.dupe(u8, value.as_str(&ev.o, n.k));
        if (name.len == 0 or std.mem.findAny(u8, name, "=\x00") != null) {
            return lib.arg_error(ev, 1, "run", try std.fmt.allocPrint(ev.arena, "env name \"{s}\" is empty or holds \"=\" or a zero byte", .{name}));
        }
        var buf: [value.NUMBER_TEXT_MAX]u8 = undefined;
        const text = switch (n.v.kind) {
            .string, .int, .float => try ev.arena.dupe(u8, value.basic_tostring(&ev.o, &buf, n.v)),
            else => return lib.arg_error(ev, 1, "run", try std.fmt.allocPrint(ev.arena, "env {s} is a {s}, not a string", .{ name, value.type_name(n.v) })),
        };
        try pairs.append(ev.arena, .{ name, text });
    }
    return pairs.items;
}

/// True when `name` is one of the pairs; Windows names ignore case.
fn env_has(pairs: []const [2][]const u8, name: []const u8) bool {
    for (pairs) |kv| {
        const same = if (builtin.os.tag == .windows) std.ascii.eqlIgnoreCase(kv[0], name) else std.mem.eql(u8, kv[0], name);
        if (same) return true;
    }
    return false;
}

// ---- sqlite ----

/// sqlite.read(file, sql): runs the first statement of sql on the database file, opened
/// read-only. Returns the rows (each an array of the column values: integer, number, string
/// for text and blobs, nil for NULL) and the column names; or nil and a message. At most
/// `SQLITE_ROWS_MAX` rows and `SQLITE_BYTES_MAX` column bytes.
fn sqlite_read(ev: *Eval, args: []const Value, _: FuncId) Error![]const Value {
    const file = try check_text(ev, args, 0, "read");
    const sql = try check_text(ev, args, 1, "read");
    const file_z = try ev.arena.dupeSentinel(u8, file, 0);
    var db = sqlite.Db.open(file_z, .read_only) catch |e| return fail(ev, file, e);
    defer db.close();
    var statement = db.prepare(sql) catch |e| return sqlite_fail(ev, file, e, db.error_message());
    defer statement.finalize();
    const columns = statement.column_count();
    const names = try value.new_table(&ev.o, ev.arena, columns, .none);
    for (0..columns) |j| try value.raw_set(&ev.o, ev.arena, names, value.int_value(@intCast(j + 1)), try str(ev, statement.column_name(@intCast(j))));
    const rows = try value.new_table(&ev.o, ev.arena, 0, .none);
    var count: u32 = 0;
    var bytes: u64 = 0;
    while (statement.step() catch |e| return sqlite_fail(ev, file, e, db.error_message())) {
        if (count >= SQLITE_ROWS_MAX) return eval.throw_at_caller(ev, "sqlite.read: the result has too many rows");
        count += 1;
        const row = try value.new_table(&ev.o, ev.arena, columns, .none);
        for (0..columns) |j| {
            const index: u32 = @intCast(j);
            const v: Value = switch (statement.column_type(index)) {
                .integer => value.int_value(statement.column_int(index)),
                .float => value.float_value(statement.column_float(index)),
                .text, .blob => blk: {
                    const data = if (statement.column_type(index) == .text) statement.column_text(index) else statement.column_blob(index);
                    bytes += data.len;
                    if (bytes > SQLITE_BYTES_MAX) return eval.throw_at_caller(ev, "sqlite.read: the result has too many bytes");
                    break :blk try str(ev, data);
                },
                .null => NIL,
            };
            if (v.kind != .nil) try value.raw_set(&ev.o, ev.arena, row, value.int_value(@intCast(j + 1)), v);
        }
        try value.raw_set(&ev.o, ev.arena, rows, value.int_value(count), value.table_value(row));
    }
    return lib.ret2(ev, value.table_value(rows), value.table_value(names));
}

/// nil and "file: SQLite's message (the error name)".
fn sqlite_fail(ev: *Eval, file: []const u8, e: sqlite.Error, message: []const u8) Error![]const Value {
    const msg = try std.fmt.allocPrint(ev.arena, "{s}: {s} ({s})", .{ file, message, @errorName(e) });
    return lib.ret2(ev, NIL, try str(ev, msg));
}

// ---- env ----

/// env.get(name): the variable's value, or nil when it is not set.
fn env_get(ev: *Eval, args: []const Value, _: FuncId) Error![]const Value {
    const name = try check_text(ev, args, 0, "get");
    const v = ctx_of(ev).env.get(name) orelse return lib.ret1(ev, NIL);
    return lib.ret1(ev, try str(ev, v));
}

// ---- time ----

fn seconds(ts: Io.Timestamp) f64 {
    return @as(f64, @floatFromInt(ts.toNanoseconds())) / 1e9;
}

/// time.now(): the wall clock in seconds since 1970, with a fraction.
fn time_now(ev: *Eval, args: []const Value, _: FuncId) Error![]const Value {
    _ = args;
    return lib.ret1(ev, value.float_value(seconds(Io.Clock.real.now(ctx_of(ev).io))));
}

/// time.clock(): a monotonic clock in seconds, for durations.
fn time_clock(ev: *Eval, args: []const Value, _: FuncId) Error![]const Value {
    _ = args;
    return lib.ret1(ev, value.float_value(seconds(Io.Clock.awake.now(ctx_of(ev).io))));
}

/// time.sleep(seconds): waits that long (at most one day).
fn time_sleep(ev: *Eval, args: []const Value, _: FuncId) Error![]const Value {
    const v = lib.arg(args, 0);
    const secs = number(ev, v) orelse return lib.type_error(ev, args, 0, "sleep", "number");
    if (!(secs >= 0) or secs > 86400) return lib.arg_error(ev, 0, "sleep", "seconds out of range (0 to 86400)");
    ctx_of(ev).io.sleep(.fromNanoseconds(@intFromFloat(secs * 1e9)), .awake) catch return eval.throw_at_caller(ev, "time.sleep: canceled");
    return lib.ret1(ev, NIL);
}
