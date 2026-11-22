//! The script library: what `ymir-server script FILE` adds to the base libraries. A script runs
//! with the user's rights, like any program the user starts, so these calls reach the file
//! system, the environment and other programs directly. A plugin never gets this library: only
//! the script entry installs it (engine.Options.setup).
//!
//! - `io` and `os`: Lua's libraries on the real file system (io_lib.zig, os_lib.zig).
//! - `fs`: whole-file reads and writes, file copies, sha256 digests, folders.
//! - `path`: path text (join, dir, base, ext).
//! - `proc.run`: an argv process run, never through a shell, that returns how the program ended.
//! - `proc.spawn`: an argv process that runs beside the script, read line by line; every handle
//!   still live at the script's end is killed with its process group or job (Context.deinit).
//! - `sqlite.read`: the rows of one statement on a database file opened read-only.
//! - `env.get`: the environment.
//! - `time`: wall and monotonic clocks, sleep.
//! - `sock.connect`: a line connection to a local socket (a Unix socket on POSIX, a named pipe
//!   on Windows), for example the host's (loop/line_socket.zig).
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
const line_socket = @import("../loop/line_socket.zig");
const loop_module = @import("../loop/loop.zig");
const Loop = loop_module.Loop;
const Event = loop_module.Event;
const Token = loop_module.Token;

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
/// The most bytes fs.sha256 reads from one file.
pub const SHA256_BYTES_MAX: u64 = 1 << 36;
/// The most sock connections open at once.
pub const SOCKETS_MAX: usize = 64;
/// The longest line a sock connection sends or receives, without its newline.
pub const SOCK_LINE_MAX: u32 = line_socket.LINE_BYTES_MAX;
/// The longest wait of one recv, in milliseconds.
pub const SOCK_TIMEOUT_MS_MAX: u32 = line_socket.TIMEOUT_MS_MAX;

/// The most proc.spawn handles live at once.
pub const SPAWNS_MAX: usize = 8;
/// The longest line read_line returns, without its newline; a longer line comes in parts.
pub const SPAWN_LINE_MAX: u32 = 1 << 20;
/// The stdout bytes a handle holds. stdout is not read while less than a burst fits, so a
/// held buffer always has a newline or a whole `SPAWN_LINE_MAX` part.
const SPAWN_STDOUT_MAX: u32 = SPAWN_LINE_MAX + 2 * child.STDOUT_BURST_MAX;
/// The stderr bytes a handle keeps; the rest is read and dropped.
pub const SPAWN_STDERR_MAX: u32 = 64 << 10;
/// The longest wait of one read_line or wait, in milliseconds.
pub const SPAWN_TIMEOUT_MS_MAX: u32 = 3_600_000;
/// How long kill waits for the end of the killed program before it releases the handle.
const KILL_WAIT_NS: u64 = 5 * std.time.ns_per_s;
/// Loop rounds of one wait; each round waits for at least one event or the deadline.
const PUMP_ROUNDS_MAX: u32 = 10_000_000;

/// What the script library needs from the process. It is `Eval.lib_ctx` during the run.
pub const Context = struct {
    gpa: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    /// The script's path, then its arguments.
    args: []const []const u8,
    /// The sock connections: a connection's table and its socket, null once closed. A closed
    /// slot is used again.
    sockets: [SOCKETS_MAX]SocketSlot = undefined,
    sockets_len: usize = 0,
    /// The loop of the children of proc.run and proc.spawn, made at the first one.
    loop: ?Loop = null,
    system_clock: clock.SystemClock = undefined,
    /// The next token base: each child gets new tokens, so an event left from a child that is
    /// gone matches no other.
    next_token: Token = 0,
    spawns: [SPAWNS_MAX]SpawnSlot = @splat(.{}),
    /// The child of the proc.run call in progress.
    run: child.Child = undefined,
    run_live: bool = false,
    run_timeout_token: Token = 0,
    run_timeout_fired: bool = false,

    /// Closes the connections the script left open, and kills every live proc.spawn child
    /// with its process group or job.
    pub fn deinit(ctx: *Context) void {
        for (ctx.sockets[0..ctx.sockets_len]) |*slot| {
            if (slot.socket) |*socket| socket.close(ctx.gpa);
            slot.socket = null;
        }
        ctx.sockets_len = 0;
        for (&ctx.spawns) |*slot| {
            if (slot.live) slot.child.deinit();
            slot.live = false;
        }
        if (ctx.loop) |*loop| loop.deinit();
        ctx.loop = null;
    }
};

/// One proc.spawn handle: its table and its child.
pub const SpawnSlot = struct { live: bool = false, table: TableId = undefined, child: child.Child = undefined };

pub const SocketSlot = struct { table: TableId, socket: ?line_socket.LineSocket };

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
        .{ "remove_tree", fs_remove_tree }, .{ "cwd", fs_cwd },     .{ "copy", fs_copy },
        .{ "sha256", fs_sha256 },
    });
    const p = try add_table(ev, "path", &.{
        .{ "join", path_join }, .{ "dir", path_dir }, .{ "base", path_base }, .{ "ext", path_ext },
    });
    try value.raw_set_str(&ev.o, ev.arena, p, "sep", try value.str_copy(&ev.o, ev.arena, if (builtin.os.tag == .windows) "\\" else "/"));
    _ = try add_table(ev, "proc", &.{ .{ "run", proc_run }, .{ "spawn", proc_spawn } });
    _ = try add_table(ev, "sqlite", &.{.{ "read", sqlite_read }});
    _ = try add_table(ev, "env", &.{.{ "get", env_get }});
    _ = try add_table(ev, "time", &.{ .{ "now", time_now }, .{ "clock", time_clock }, .{ "sleep", time_sleep } });
    _ = try add_table(ev, "sock", &.{.{ "connect", sock_connect }});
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

/// The errors of the file, folder, database and socket calls whose failure `fail` reports.
const FsError = Io.Dir.ReadFileAllocError || Io.Dir.WriteFileError || Io.Dir.OpenError || Io.Dir.Iterator.Error ||
    Io.Dir.CreateDirPathError || Io.Dir.DeleteTreeError || Io.Dir.RealPathFileAllocError || sqlite.Error ||
    line_socket.ConnectError || Io.Dir.CopyFileError || Io.Reader.ShortError || error{FileTooBig};

/// nil and a message naming the path and the error: the result of a call that failed.
fn fail(ev: *Eval, path: []const u8, e: FsError) Error![]const Value {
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

/// fs.copy(from, to): copies a file with its permissions, so an executable stays one; replaces
/// `to`. true, or nil and a message.
fn fs_copy(ev: *Eval, args: []const Value, _: FuncId) Error![]const Value {
    const from = try check_text(ev, args, 0, "copy");
    const to = try check_text(ev, args, 1, "copy");
    const cwd = Io.Dir.cwd();
    Io.Dir.copyFile(cwd, from, cwd, to, ctx_of(ev).io, .{}) catch |e| {
        return fail(ev, try std.fmt.allocPrint(ev.arena, "{s} to {s}", .{ from, to }), e);
    };
    return lib.ret1(ev, value.TRUE);
}

/// fs.sha256(path): the sha256 of the file's bytes as 64 lower-case hex digits, or nil and a
/// message. The file is read in parts, up to SHA256_BYTES_MAX bytes.
fn fs_sha256(ev: *Eval, args: []const Value, _: FuncId) Error![]const Value {
    const path = try check_text(ev, args, 0, "sha256");
    const io = ctx_of(ev).io;
    const file = Io.Dir.cwd().openFile(io, path, .{}) catch |e| return fail(ev, path, e);
    defer file.close(io);
    var hash: std.crypto.hash.sha2.Sha256 = .init(.{});
    var buffer: [64 * 1024]u8 = undefined;
    var reader = file.readerStreaming(io, &.{});
    var total: u64 = 0;
    while (true) {
        const count = reader.interface.readSliceShort(&buffer) catch |e| return fail(ev, path, e);
        if (count == 0) break;
        total += count;
        if (total > SHA256_BYTES_MAX) return fail(ev, path, error.FileTooBig);
        hash.update(buffer[0..count]);
    }
    const digest = hash.finalResult();
    return lib.ret1(ev, try str(ev, &std.fmt.bytesToHex(digest, .lower)));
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

/// The argv and the options cwd, stdin and env that proc.run and proc.spawn share; `env` is the
/// child's whole environment. The text is in the run arena.
const ProcOptions = struct {
    argv: []const []const u8,
    env: []const []const u8,
    cwd: ?[]const u8 = null,
    stdin: []const u8 = "",
};

/// Reads argv (argument 1) and the options cwd, stdin and env (argument 2) of `name`. The env
/// option adds NAME = value pairs to the script's environment; a name that is there already
/// gets the new value.
fn proc_options(ev: *Eval, args: []const Value, name: []const u8) Error!ProcOptions {
    const t = try lib.check_table(ev, args, 0, name);
    const n = value.raw_len(&ev.o, t);
    if (n < 1) return lib.arg_error(ev, 0, name, "argv is empty");
    if (n > ARGV_MAX) return lib.arg_error(ev, 0, name, "argv has too many items");
    const argv = try ev.arena.alloc([]const u8, @intCast(n));
    for (argv, 1..) |*a, i| {
        const v = value.raw_get(&ev.o, t, value.int_value(@intCast(i)));
        var buf: [value.NUMBER_TEXT_MAX]u8 = undefined;
        a.* = switch (v.kind) {
            .string, .int, .float => try ev.arena.dupe(u8, value.basic_tostring(&ev.o, &buf, v)),
            else => return lib.arg_error(ev, 0, name, try std.fmt.allocPrint(ev.arena, "argv[{d}] is a {s}, not a string", .{ i, value.type_name(v) })),
        };
    }
    var result: ProcOptions = .{ .argv = argv, .env = &.{} };
    var extra: []const [2][]const u8 = &.{};
    const opts = lib.arg(args, 1);
    if (opts.kind == .table) {
        const i = value.raw_get_str(&ev.o, opts.u.t, "stdin");
        if (i.kind == .string) {
            result.stdin = try ev.arena.dupe(u8, value.as_str(&ev.o, i));
            if (result.stdin.len > child.STDIN_MAX) return lib.arg_error(ev, 1, name, try std.fmt.allocPrint(ev.arena, "stdin is over {d} bytes", .{child.STDIN_MAX}));
        } else if (i.kind != .nil) return lib.arg_error(ev, 1, name, "stdin is not a string");
        const e = value.raw_get_str(&ev.o, opts.u.t, "env");
        if (e.kind == .table) extra = try env_extra(ev, e.u.t, name) else if (e.kind != .nil) return lib.arg_error(ev, 1, name, "env is not a table");
        const c = value.raw_get_str(&ev.o, opts.u.t, "cwd");
        if (c.kind == .string) result.cwd = try ev.arena.dupe(u8, value.as_str(&ev.o, c)) else if (c.kind != .nil) return lib.arg_error(ev, 1, name, "cwd is not a string");
    } else if (opts.kind != .nil) return lib.type_error(ev, args, 1, name, "table");

    const c = ctx_of(ev);
    var env: std.ArrayList([]const u8) = .empty;
    for (c.env.keys(), c.env.values()) |k, v| {
        if (env_has(extra, k)) continue;
        try env.append(ev.arena, try std.fmt.allocPrint(ev.arena, "{s}={s}", .{ k, v }));
    }
    for (extra) |kv| try env.append(ev.arena, try std.fmt.allocPrint(ev.arena, "{s}={s}", .{ kv[0], kv[1] }));
    if (env.items.len > child.ENV_MAX) return eval.throw_at_caller(ev, try std.fmt.allocPrint(ev.arena, "{s}: the environment has too many variables", .{name}));
    result.env = env.items;
    return result;
}

/// The errors of the event loop that runs the script's children.
const WrapperError = error{ LoopExists, SystemResources, WrongThread, TooManyTimers } || Allocator.Error;

fn wrapper_failed(ev: *Eval, name: []const u8, e: WrapperError) Error {
    if (e == error.OutOfMemory) return error.OutOfMemory;
    return eval.throw_at_caller(ev, try std.fmt.allocPrint(ev.arena, "{s}: the process wrapper failed: {s}", .{ name, @errorName(e) }));
}

/// The loop of the script's children, made at the first call that needs it.
fn loop_of(ev: *Eval, name: []const u8) Error!*Loop {
    const c = ctx_of(ev);
    if (c.loop == null) {
        c.system_clock = .init(c.io);
        c.loop = Loop.init(c.gpa, c.io, c.system_clock.clock(), .{ .post_max = 4 * (SPAWNS_MAX + 1) }) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.LoopExists, error.SystemResources => return wrapper_failed(ev, name, e),
        };
    }
    return &c.loop.?;
}

/// A new token base for one child (or one timer).
fn take_tokens(c: *Context) Token {
    if (c.next_token > loop_module.TOKEN_MAX - child.TOKEN_SPAN) c.next_token = 0;
    const base = c.next_token;
    c.next_token += child.TOKEN_SPAN;
    return base;
}

/// One loop round: waits up to `timeout_ns` (null: no limit) for events, then hands each to
/// the child it belongs to. The event of a child that is gone matches none and is dropped.
fn pump(c: *Context, timeout_ns: ?u64) error{SystemResources}!void {
    var events: [32]Event = undefined;
    const ready = c.loop.?.wait(&events, timeout_ns) catch |e| switch (e) {
        error.WrongThread => unreachable,
        error.SystemResources => return error.SystemResources,
    };
    for (ready) |event| dispatch(c, event);
}

fn dispatch(c: *Context, event: Event) void {
    for (&c.spawns) |*slot| {
        if (slot.live and slot.child.owns(event.token)) return slot.child.handle(event);
    }
    if (!c.run_live) return;
    if (c.run.owns(event.token)) return c.run.handle(event);
    if (event.token == c.run_timeout_token) c.run_timeout_fired = true;
}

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
    const o = try proc_options(ev, args, "run");
    var timeout_ns: ?u64 = null;
    const opts = lib.arg(args, 1);
    if (opts.kind == .table) {
        const s = value.raw_get_str(&ev.o, opts.u.t, "timeout");
        if (number(ev, s)) |secs| {
            if (!(secs > 0) or secs > 1e9) return lib.arg_error(ev, 1, "run", "timeout is not a positive number of seconds");
            timeout_ns = @intFromFloat(secs * 1e9);
        } else if (s.kind != .nil) return lib.arg_error(ev, 1, "run", "timeout is not a number");
    }

    const c = ctx_of(ev);
    const loop = try loop_of(ev, "run");
    c.run.start(c.gpa, loop, .{
        .argv = o.argv,
        .env = o.env,
        .cwd = o.cwd,
        .stdin = o.stdin,
        .capture_max = PROC_OUTPUT_MAX,
    }, take_tokens(c));
    c.run_live = true;
    defer {
        c.run.deinit();
        c.run_live = false;
    }
    c.run_timeout_fired = false;
    var timer: ?loop_module.TimerId = null;
    if (timeout_ns) |ns| {
        if (!c.run.done()) {
            c.run_timeout_token = take_tokens(c);
            timer = loop.timer_after(ns, c.run_timeout_token) catch |e| return wrapper_failed(ev, "run", e);
        }
    }
    defer if (timer) |id| {
        _ = loop.timer_cancel(id) catch unreachable;
    };
    var timed_out = false;
    while (!c.run.done()) {
        pump(c, null) catch |e| return wrapper_failed(ev, "run", e);
        if (c.run_timeout_fired and !timed_out and !c.run.done()) {
            timed_out = true;
            c.run.kill();
        }
    }
    const end = c.run.end.?;

    const r = try value.new_table(&ev.o, ev.arena, 0, .none);
    const set = struct {
        fn f(e: *Eval, tab: TableId, k: []const u8, v: Value) Error!void {
            try value.raw_set_str(&e.o, e.arena, tab, k, v);
        }
    }.f;
    try set(ev, r, "started", value.bool_value(end != .failed_start));
    try set(ev, r, "ok", value.bool_value(end.success()));
    try set(ev, r, "timed_out", value.bool_value(timed_out));
    try set(ev, r, "stdout", try str(ev, c.run.stdout.data.items));
    try set(ev, r, "stderr", try str(ev, c.run.stderr.data.items));
    try set(ev, r, "truncated", value.bool_value(c.run.stdout.truncated() or c.run.stderr.truncated()));
    const argv0 = o.argv[0];
    var why: ?[]const u8 = null;
    switch (end) {
        .exited => |code| {
            try set(ev, r, "exit", value.int_value(code));
            if (code != 0) why = try std.fmt.allocPrint(ev.arena, "{s} exited with {d}", .{ argv0, code });
        },
        .signaled => |sig| {
            try set(ev, r, "signal", value.int_value(sig));
            why = try std.fmt.allocPrint(ev.arena, "{s} ended by signal {d}", .{ argv0, sig });
        },
        .crashed => |code| {
            try set(ev, r, "crash", value.int_value(code));
            why = try std.fmt.allocPrint(ev.arena, "{s} crashed (exception 0x{X})", .{ argv0, code });
        },
        .failed_start => |f| why = try start_failure_text(ev, argv0, f),
    }
    if (timed_out) why = "the timeout passed; the program was killed";
    if (why) |w| try set(ev, r, "error", try str(ev, w));
    return lib.ret1(ev, value.table_value(r));
}

fn start_failure_text(ev: *Eval, argv0: []const u8, f: child.StartFailure) Error![]const u8 {
    return std.fmt.allocPrint(ev.arena, "{s} did not start: {s} ({d})", .{ argv0, @tagName(f.reason), f.code });
}

/// proc.spawn(argv [, options]): starts argv[1] with the other items as its arguments, never
/// through a shell, beside the script, in its own process group (POSIX) or job object
/// (Windows). options: cwd, stdin and env as for proc.run. Returns a handle, or nil and a
/// message when the program cannot start. The handle has `pid`, `read_line(timeout_ms)`,
/// `wait(timeout_ms)`, `kill()` and `stderr()`. At most `SPAWNS_MAX` handles are live at once:
/// a handle is released by kill, or once its program ended and its stdout was read to the end.
/// Context.deinit kills every live handle with its group or job at the script's end.
fn proc_spawn(ev: *Eval, args: []const Value, _: FuncId) Error![]const Value {
    const o = try proc_options(ev, args, "spawn");
    const c = ctx_of(ev);
    const loop = try loop_of(ev, "spawn");
    const index = try free_spawn_slot(ev) orelse {
        return eval.throw_at_caller(ev, try std.fmt.allocPrint(ev.arena, "proc.spawn: {d} handles are live; kill one or read one to its end first", .{SPAWNS_MAX}));
    };
    const t = try value.new_table(&ev.o, ev.arena, 0, .none);
    try lib.set_fn(ev, t, "read_line", spawn_read_line);
    try lib.set_fn(ev, t, "wait", spawn_wait);
    try lib.set_fn(ev, t, "kill", spawn_kill);
    try lib.set_fn(ev, t, "stderr", spawn_stderr);
    const slot = &c.spawns[index];
    slot.table = t;
    slot.child.start(c.gpa, loop, .{
        .argv = o.argv,
        .env = o.env,
        .cwd = o.cwd,
        .stdin = o.stdin,
        .capture_max = SPAWN_STDOUT_MAX,
        .stderr_capture_max = SPAWN_STDERR_MAX,
        .stdout_flow = true,
    }, take_tokens(c));
    if (slot.child.end) |end| {
        slot.child.deinit();
        return lib.ret2(ev, NIL, try str(ev, try start_failure_text(ev, o.argv[0], end.failed_start)));
    }
    slot.live = true;
    try value.raw_set_str(&ev.o, ev.arena, t, "pid", value.int_value(@intCast(slot.child.os.pid)));
    return lib.ret1(ev, value.table_value(t));
}

/// A free handle slot, or null when `SPAWNS_MAX` handles are live. When all are live, the
/// handles whose program ended and whose stdout was read to the end are released first.
fn free_spawn_slot(ev: *Eval) Error!?usize {
    const c = ctx_of(ev);
    for (&c.spawns, 0..) |*slot, i| {
        if (!slot.live) return i;
    }
    // Takes the stream ends that are ready, without waiting.
    pump(c, 0) catch |e| return wrapper_failed(ev, "spawn", e);
    for (&c.spawns, 0..) |*slot, i| {
        if (slot.child.done() and slot.child.stdout.data.items.len == 0) {
            try release_spawn(ev, i);
            return i;
        }
    }
    return null;
}

/// How a spawned program ended: its exit code, or why it has none.
const SpawnEnd = union(enum) { code: u32, why: []const u8 };

fn spawn_end(ev: *Eval, ch: *const child.Child) Error!SpawnEnd {
    if (ch.killed) return .{ .why = "killed" };
    const end = ch.end orelse return .{ .why = "killed" };
    return switch (end) {
        .exited => |code| .{ .code = code },
        .signaled => |sig| .{ .why = try std.fmt.allocPrint(ev.arena, "ended by signal {d}", .{sig}) },
        .crashed => |code| .{ .why = try std.fmt.allocPrint(ev.arena, "crashed (exception 0x{X})", .{code}) },
        .failed_start => |f| .{ .why = try std.fmt.allocPrint(ev.arena, "did not start: {s} ({d})", .{ @tagName(f.reason), f.code }) },
    };
}

fn spawn_end_values(ev: *Eval, end: SpawnEnd) Error![]const Value {
    return switch (end) {
        .code => |code| lib.ret1(ev, value.int_value(code)),
        .why => |why| lib.ret2(ev, NIL, try str(ev, why)),
    };
}

/// Releases handle `index`: its end and its stderr stay in its table (fields `_exit` or
/// `_error`, and `_stderr`) for wait and stderr; its child is killed if it still runs, and freed.
fn release_spawn(ev: *Eval, index: usize) Error!void {
    const c = ctx_of(ev);
    const slot = &c.spawns[index];
    std.debug.assert(slot.live);
    switch (try spawn_end(ev, &slot.child)) {
        .code => |code| try value.raw_set_str(&ev.o, ev.arena, slot.table, "_exit", value.int_value(code)),
        .why => |why| try value.raw_set_str(&ev.o, ev.arena, slot.table, "_error", try str(ev, why)),
    }
    try value.raw_set_str(&ev.o, ev.arena, slot.table, "_stderr", try str(ev, slot.child.stderr.data.items));
    slot.child.deinit();
    slot.live = false;
}

/// The handle of argument 1 (a method's self): its table, and its slot while it is live.
const HandleArg = struct { table: TableId, slot: ?usize };

fn handle_arg(ev: *Eval, args: []const Value, name: []const u8) Error!HandleArg {
    const v = lib.arg(args, 0);
    if (v.kind != .table) return lib.type_error(ev, args, 0, name, "handle");
    for (&ctx_of(ev).spawns, 0..) |*slot, i| {
        if (slot.live and slot.table == v.u.t) return .{ .table = v.u.t, .slot = i };
    }
    return .{ .table = v.u.t, .slot = null };
}

/// Argument 2 of a handle method: a timeout of 0 to `SPAWN_TIMEOUT_MS_MAX` ms, in ns.
fn spawn_timeout_arg(ev: *Eval, args: []const Value, name: []const u8) Error!u64 {
    const ms = number(ev, lib.arg(args, 1)) orelse return lib.type_error(ev, args, 1, name, "number");
    if (!(ms >= 0) or ms > SPAWN_TIMEOUT_MS_MAX) {
        return lib.arg_error(ev, 1, name, try std.fmt.allocPrint(ev.arena, "timeout out of range (0 to {d} ms)", .{SPAWN_TIMEOUT_MS_MAX}));
    }
    return @intFromFloat(ms * 1e6);
}

/// h:read_line(timeout_ms): the next stdout line without its newline (and without a "\r"
/// before it); nil and "timeout" when no line came in time; nil and "closed" at the end of
/// stdout or on a released handle. A line over `SPAWN_LINE_MAX` bytes comes in parts; the last
/// text before the end comes as a line without a newline.
fn spawn_read_line(ev: *Eval, args: []const Value, _: FuncId) Error![]const Value {
    const h = try handle_arg(ev, args, "read_line");
    const timeout_ns = try spawn_timeout_arg(ev, args, "read_line");
    const index = h.slot orelse return lib.ret2(ev, NIL, try str(ev, "closed"));
    const c = ctx_of(ev);
    const ch = &c.spawns[index].child;
    const deadline = c.loop.?.now_ns() +| timeout_ns;
    var rounds: u32 = 0;
    while (rounds < PUMP_ROUNDS_MAX) : (rounds += 1) {
        const data = ch.stdout.data.items;
        if (std.mem.findScalar(u8, data, '\n')) |nl| {
            const line = if (nl > 0 and data[nl - 1] == '\r') data[0 .. nl - 1] else data[0..nl];
            return take_line(ev, ch, line, nl + 1);
        }
        if (data.len >= SPAWN_LINE_MAX) return take_line(ev, ch, data[0..SPAWN_LINE_MAX], SPAWN_LINE_MAX);
        if (!ch.stdout.open) {
            if (data.len > 0) return take_line(ev, ch, data, data.len);
            return lib.ret2(ev, NIL, try str(ev, "closed"));
        }
        const now = c.loop.?.now_ns();
        if (rounds > 0 and now >= deadline) break;
        pump(c, deadline -| now) catch |e| return wrapper_failed(ev, "read_line", e);
    }
    return lib.ret2(ev, NIL, try str(ev, "timeout"));
}

/// Returns `line` (a part of the stdout buffer) and drops the first `used` bytes of the buffer.
fn take_line(ev: *Eval, ch: *child.Child, line: []const u8, used: usize) Error![]const Value {
    const v = try str(ev, line);
    ch.take_stdout(used);
    return lib.ret1(ev, v);
}

/// h:wait(timeout_ms): the program's exit code once it ended; nil and "timeout" when it still
/// runs; nil and the reason when it ended without an exit code ("killed", "ended by signal N").
fn spawn_wait(ev: *Eval, args: []const Value, _: FuncId) Error![]const Value {
    const h = try handle_arg(ev, args, "wait");
    const timeout_ns = try spawn_timeout_arg(ev, args, "wait");
    const index = h.slot orelse {
        const code = value.raw_get_str(&ev.o, h.table, "_exit");
        if (code.kind == .int) return lib.ret1(ev, code);
        const why = value.raw_get_str(&ev.o, h.table, "_error");
        return lib.ret2(ev, NIL, if (why.kind == .string) why else try str(ev, "closed"));
    };
    const c = ctx_of(ev);
    const ch = &c.spawns[index].child;
    const deadline = c.loop.?.now_ns() +| timeout_ns;
    var rounds: u32 = 0;
    while (rounds < PUMP_ROUNDS_MAX) : (rounds += 1) {
        // The end of stderr follows the end of the program (its group is gone), so stderr()
        // has all of it after wait.
        if (ch.end != null and !ch.stderr.open) return spawn_end_values(ev, try spawn_end(ev, ch));
        const now = c.loop.?.now_ns();
        if (rounds > 0 and now >= deadline) break;
        pump(c, deadline -| now) catch |e| return wrapper_failed(ev, "wait", e);
    }
    return lib.ret2(ev, NIL, try str(ev, "timeout"));
}

/// h:kill(): kills the program with its process group or job and releases the handle; true.
/// A released handle gives true too.
fn spawn_kill(ev: *Eval, args: []const Value, _: FuncId) Error![]const Value {
    const h = try handle_arg(ev, args, "kill");
    const index = h.slot orelse return lib.ret1(ev, value.TRUE);
    const c = ctx_of(ev);
    const ch = &c.spawns[index].child;
    ch.kill();
    const deadline = c.loop.?.now_ns() +| KILL_WAIT_NS;
    var rounds: u32 = 0;
    while (ch.end == null and rounds < PUMP_ROUNDS_MAX) : (rounds += 1) {
        const now = c.loop.?.now_ns();
        if (now >= deadline) break;
        pump(c, deadline - now) catch break;
    }
    try release_spawn(ev, index);
    return lib.ret1(ev, value.TRUE);
}

/// h:stderr(): the stderr text read so far, at most `SPAWN_STDERR_MAX` bytes.
fn spawn_stderr(ev: *Eval, args: []const Value, _: FuncId) Error![]const Value {
    const h = try handle_arg(ev, args, "stderr");
    const index = h.slot orelse {
        const text = value.raw_get_str(&ev.o, h.table, "_stderr");
        return lib.ret1(ev, if (text.kind == .string) text else try str(ev, ""));
    };
    return lib.ret1(ev, try str(ev, ctx_of(ev).spawns[index].child.stderr.data.items));
}

/// The NAME = value pairs of the env option of proc.run and proc.spawn (`name_of_call`). A name is a non-empty string without
/// "=" or a zero byte; a value is a string or a number.
fn env_extra(ev: *Eval, t: TableId, name_of_call: []const u8) Error![]const [2][]const u8 {
    var pairs: std.ArrayList([2][]const u8) = .empty;
    var key = NIL;
    while (true) {
        const n = value.table_next(&ev.o, t, key) orelse return lib.arg_error(ev, 1, name_of_call, "env changed during the call");
        if (n.k.kind == .nil) break;
        if (pairs.items.len >= child.ENV_MAX) return lib.arg_error(ev, 1, name_of_call, "env has too many variables");
        key = n.k;
        if (n.k.kind != .string) return lib.arg_error(ev, 1, name_of_call, "an env name is not a string");
        const name = try ev.arena.dupe(u8, value.as_str(&ev.o, n.k));
        if (name.len == 0 or std.mem.findAny(u8, name, "=\x00") != null) {
            return lib.arg_error(ev, 1, name_of_call, try std.fmt.allocPrint(ev.arena, "env name \"{s}\" is empty or holds \"=\" or a zero byte", .{name}));
        }
        var buf: [value.NUMBER_TEXT_MAX]u8 = undefined;
        const text = switch (n.v.kind) {
            .string, .int, .float => try ev.arena.dupe(u8, value.basic_tostring(&ev.o, &buf, n.v)),
            else => return lib.arg_error(ev, 1, name_of_call, try std.fmt.allocPrint(ev.arena, "env {s} is a {s}, not a string", .{ name, value.type_name(n.v) })),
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

// ---- sock ----

/// sock.connect(path): a connection to the socket at path (on Windows a pipe name,
/// `\\.\pipe\...`), or nil and a message. The connection has `send(line)`, `recv(timeout_ms)`
/// and `close()`. At most `SOCKETS_MAX` connections are open at once.
fn sock_connect(ev: *Eval, args: []const Value, _: FuncId) Error![]const Value {
    const path = try check_text(ev, args, 0, "connect");
    const c = ctx_of(ev);
    var slot_index: ?usize = null;
    for (c.sockets[0..c.sockets_len], 0..) |slot, i| {
        if (slot.socket == null) {
            slot_index = i;
            break;
        }
    }
    if (slot_index == null and c.sockets_len >= SOCKETS_MAX) {
        return eval.throw_at_caller(ev, try std.fmt.allocPrint(ev.arena, "sock.connect: {d} connections are open; close one first", .{SOCKETS_MAX}));
    }
    const socket = line_socket.LineSocket.connect(path) catch |e| return fail(ev, path, e);
    const t = try value.new_table(&ev.o, ev.arena, 0, .none);
    errdefer {
        var s = socket;
        s.close(c.gpa);
    }
    try lib.set_fn(ev, t, "send", sock_send);
    try lib.set_fn(ev, t, "recv", sock_recv);
    try lib.set_fn(ev, t, "close", sock_close);
    const i = slot_index orelse blk: {
        c.sockets_len += 1;
        break :blk c.sockets_len - 1;
    };
    c.sockets[i] = .{ .table = t, .socket = socket };
    return lib.ret1(ev, value.table_value(t));
}

/// The open socket of argument i (a method's self).
fn socket_arg(ev: *Eval, args: []const Value, i: usize, name: []const u8) Error!*line_socket.LineSocket {
    const v = lib.arg(args, i);
    if (v.kind == .table) {
        const c = ctx_of(ev);
        for (c.sockets[0..c.sockets_len]) |*slot| {
            if (slot.table != v.u.t) continue;
            if (slot.socket) |*socket| return socket;
            return eval.throw_at_caller(ev, "attempt to use a closed connection");
        }
    }
    return lib.type_error(ev, args, i, name, "connection");
}

/// conn:send(line): sends line and a newline; true, or nil and a message. The line holds no
/// newline and is at most `SOCK_LINE_MAX` bytes.
fn sock_send(ev: *Eval, args: []const Value, _: FuncId) Error![]const Value {
    const socket = try socket_arg(ev, args, 0, "send");
    const line = try check_text(ev, args, 1, "send");
    if (std.mem.findScalar(u8, line, '\n') != null) return lib.arg_error(ev, 1, "send", "the line holds a newline");
    if (line.len > SOCK_LINE_MAX) return lib.arg_error(ev, 1, "send", try std.fmt.allocPrint(ev.arena, "the line is over {d} bytes", .{SOCK_LINE_MAX}));
    const c = ctx_of(ev);
    socket.send(c.gpa, c.io, line) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return lib.ret2(ev, NIL, try str(ev, sock_error_text(e))),
    };
    return lib.ret1(ev, value.TRUE);
}

/// conn:recv(timeout_ms): the next line without its newline; nil and "timeout" when no whole
/// line came in time, nil and "closed" at the end, nil and a message on an error. timeout_ms is
/// 0 to `SOCK_TIMEOUT_MS_MAX`.
fn sock_recv(ev: *Eval, args: []const Value, _: FuncId) Error![]const Value {
    const socket = try socket_arg(ev, args, 0, "recv");
    const v = lib.arg(args, 1);
    const ms = number(ev, v) orelse return lib.type_error(ev, args, 1, "recv", "number");
    if (!(ms >= 0) or ms > SOCK_TIMEOUT_MS_MAX) {
        return lib.arg_error(ev, 1, "recv", try std.fmt.allocPrint(ev.arena, "timeout out of range (0 to {d} ms)", .{SOCK_TIMEOUT_MS_MAX}));
    }
    const c = ctx_of(ev);
    const line = socket.recv(c.gpa, c.io, @intFromFloat(ms)) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return lib.ret2(ev, NIL, try str(ev, sock_error_text(e))),
    };
    if (line) |l| return lib.ret1(ev, try str(ev, l));
    return lib.ret2(ev, NIL, try str(ev, if (socket.ended) "closed" else "timeout"));
}

/// conn:close(): closes the connection; true. A second close fails.
fn sock_close(ev: *Eval, args: []const Value, _: FuncId) Error![]const Value {
    const socket = try socket_arg(ev, args, 0, "close");
    const c = ctx_of(ev);
    socket.close(c.gpa);
    for (c.sockets[0..c.sockets_len]) |*slot| {
        if (slot.table == args[0].u.t) slot.socket = null;
    }
    return lib.ret1(ev, value.TRUE);
}

fn sock_error_text(e: line_socket.Error) []const u8 {
    return switch (e) {
        error.LineTooLong => "the line is too long",
        error.Timeout => "timeout",
        error.Closed => "closed",
        error.IoFailed => "the socket failed",
        error.OutOfMemory => "out of memory",
    };
}

const testing = std.testing;

fn echo_peer(listener: line_socket.Handle) void {
    const fd_module = @import("../loop/fd.zig");
    var poll_fd = [1]std.c.pollfd{.{ .fd = listener, .events = std.c.POLL.IN, .revents = 0 }};
    if (std.c.poll(&poll_fd, 1, 5000) != 1) return;
    const peer = (@import("../loop/unix_socket.zig").accept(listener) catch return) orelse return;
    defer fd_module.close(peer);
    var buffer: [256]u8 = undefined;
    var len: usize = 0;
    var rounds: u32 = 0;
    // Reads one line, then sends it back twice and closes.
    while (rounds < 5000 and std.mem.findScalar(u8, buffer[0..len], '\n') == null and len < buffer.len) : (rounds += 1) {
        poll_fd[0] = .{ .fd = peer, .events = std.c.POLL.IN, .revents = 0 };
        _ = std.c.poll(&poll_fd, 1, 1);
        const n = std.c.read(peer, buffer[len..].ptr, buffer.len - len);
        if (n > 0) len += @intCast(n);
    }
    _ = std.c.write(peer, buffer[0..len].ptr, len);
    _ = std.c.write(peer, buffer[0..len].ptr, len);
}

test "script library: sock sends and receives lines, times out, ends and closes" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var random: [4]u8 = undefined;
    io.random(&random);
    var path_buffer: [64]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "/tmp/ysl_{x:0>8}.sock", .{std.mem.readInt(u32, &random, .little)});
    const unix_socket = @import("../loop/unix_socket.zig");
    const listener = try unix_socket.listen(path);
    defer {
        @import("../loop/fd.zig").close(listener);
        Io.Dir.cwd().deleteFile(io, path) catch |err| std.log.debug("sock test: remove {s}: {t}", .{ path, err });
    }
    const thread = try std.Thread.spawn(.{}, echo_peer, .{listener});
    defer thread.join();

    const source = try std.fmt.allocPrint(gpa,
        \\local c = assert(sock.connect("{s}"))
        \\print("send", c:send("hello"))
        \\print("one", c:recv(5000))
        \\print("two", c:recv(5000))
        \\print("end", c:recv(5000))
        \\print("newline", pcall(c.send, c, "a\nb"))
        \\print("range", pcall(c.recv, c, -1))
        \\print("close", c:close())
        \\print("closed", pcall(c.recv, c, 0))
        \\print("missing", sock.connect("/tmp/ymir-no-such.sock"))
        \\local left = assert(sock.connect("{s}"))
    , .{ path, path });
    defer gpa.free(source);
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var ctx: Context = .{ .gpa = gpa, .io = io, .env = &env, .args = &.{"t.lua"} };
    defer ctx.deinit();
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var err: Io.Writer.Allocating = .init(gpa);
    defer err.deinit();
    var w: @import("host.zig").WriterHost = .{ .text = &out.writer, .console = &err.writer, .err = &err.writer };
    const end = try @import("engine.zig").run(gpa, w.host(), source, .{ .chunk = "@t.lua", .setup = setup, .lib_ctx = &ctx });
    try testing.expectEqualStrings("", err.written());
    try testing.expectEqual(@import("engine.zig").End.done, end);
    try testing.expectEqualStrings("send true\n" ++
        "one hello\n" ++
        "two hello\n" ++
        "end nil closed\n" ++
        "newline false t.lua:6: bad argument #2 to 'send' (the line holds a newline)\n" ++
        "range false t.lua:7: bad argument #2 to 'recv' (timeout out of range (0 to 3600000 ms))\n" ++
        "close true\n" ++
        "closed false t.lua:9: attempt to use a closed connection\n" ++
        "missing nil /tmp/ymir-no-such.sock: NotFound\n", out.written());
    // The connection the script left open is closed by deinit.
    try testing.expectEqual(@as(usize, 1), ctx.sockets_len);
}

/// A process that is gone answers kill(pid, 0) with ESRCH. An orphan is reaped by init
/// shortly after it dies, so this waits up to 2 s.
fn expect_process_gone(pid: std.c.pid_t) !void {
    var tries: u32 = 0;
    while (tries < 200) : (tries += 1) {
        if (std.c.kill(pid, @fromBackingInt(0)) < 0) return;
        try testing.io.sleep(.fromMilliseconds(10), .awake);
    }
    return error.ProcessStillAlive;
}

test "script library: spawn reads long lines in parts and kills every live group at the end" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    // The program leaves a background child in its group, prints a line of 1.5 MiB and waits.
    const source =
        \\local h = assert(proc.spawn({ "/bin/sh", "-c", "sleep 100 & echo $!; head -c 1572864 /dev/zero | tr '\\000' x; echo; echo end; wait" }))
        \\print(h.pid)
        \\print(h:read_line(5000))
        \\local a, b = h:read_line(5000), h:read_line(5000)
        \\print(#a, #b, a == ("x"):rep(#a) and b == ("x"):rep(#b))
        \\print(h:read_line(5000))
        \\print(h:read_line(50))
    ;
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var ctx: Context = .{ .gpa = gpa, .io = testing.io, .env = &env, .args = &.{"t.lua"} };
    defer ctx.deinit();
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var err: Io.Writer.Allocating = .init(gpa);
    defer err.deinit();
    var w: @import("host.zig").WriterHost = .{ .text = &out.writer, .console = &err.writer, .err = &err.writer };
    const end = try @import("engine.zig").run(gpa, w.host(), source, .{ .chunk = "@t.lua", .setup = setup, .lib_ctx = &ctx });
    try testing.expectEqualStrings("", err.written());
    try testing.expectEqual(@import("engine.zig").End.done, end);
    var lines = std.mem.splitScalar(u8, out.written(), '\n');
    const pid = try std.fmt.parseInt(std.c.pid_t, lines.next().?, 10);
    const background = try std.fmt.parseInt(std.c.pid_t, lines.next().?, 10);
    try testing.expectEqualStrings("1048576 524288 true\nend\nnil timeout\n", lines.rest());
    // The script's end: the live handle is killed with its group and reaped.
    try testing.expectEqual(true, ctx.spawns[0].live);
    ctx.deinit();
    try expect_process_gone(pid);
    try expect_process_gone(background);
}
