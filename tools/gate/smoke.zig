//! The smoke run: ymir in a project that is not ymir's own, as a new user starts it.
//!
//!   zig build smoke            (smoke BIN [TUI [GUI]])
//!
//! Optionally set YMIR_SMOKE_ROOT to an empty, private /tmp/yh.XXXXXXXX directory.
//! On Windows, set YMIR_SMOKE_ROOT to a fresh absolute folder. The wire smoke keeps its logs.
//! On Linux, set YMIR_SMOKE_WIRE=1 and YMIR_SMOKE_ROOT to a fresh /tmp/yh.XXXXXXXX path
//! to run the wire smoke without a TUI. Use a throwaway container for its private state.
//!
//! BIN is ymir-server; TUI is ymir-tui and GUI is ymir (both default to binaries next to BIN).
//! With a print-only ymir, the window checks skip. The program makes private Git and non-Git
//! projects with Python files, no .ymir and no AGENTS.md. The fake provider has no prices; the
//! one-shot Zig tests cover exit 3 (cost cap). The program starts `BIN fake-provider` and a host
//! with a private HOME and state folder, and drives one-shot runs of `TUI -p` against them.
//! Nothing of the user's ~/.ymir is read or written: the host and the client start with a clean
//! environment (`env -i`), so no YMIR_* variable of the caller reaches them.
//!
//! Checks: the usage exit code (2); a run whose fake model calls codemode once to read a file,
//! edit a file and run a bash command, then answers (exit 0, the file changed on disk, the tool
//! output, the result object); a run whose provider is gone (exit 1, an error result); ymir-tui
//! in a pseudo terminal of 120 by 40, driven by keys: send a prompt, then show the reply, a
//! compact tool row and an idle footer. Ctrl+C exits 0 and restores the terminal. With
//! YMIR_SMOKE_CAPTURE=1, print the screen between capture markers. The GUI with SDL's dummy
//! video driver (no display): the gallery and the app screen on the same host draw 3 frames
//! each and exit 0 within 2 s; offscreen captures of the gallery and the app screen equal the
//! goldens in ui/gui/testdata (run from the repository root), and the ymui conformance script
//! on the real renderer gives the cell trace. Prints `ok NAME`, `FAIL NAME: why` or
//! `skip NAME: why` per check and a summary. Exit 0 when no check failed, 1 when one failed, 2
//! on a usage error. The root, the host and the fake provider go away also when a check fails.
//! The caller keeps the empty YMIR_SMOKE_ROOT.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const json = std.json;
const common = @import("common.zig");
const safe_root = @import("safe_root");
const pty = @import("pty");

const USAGE = "usage: smoke BIN [TUI [GUI]]\n";
const RUN_SECONDS = 120;
const READY_MS = 10_000;
const SCREEN_MS = 10_000;
const GUI_MS = 2000;
const PATH = "/usr/bin:/bin";
/// How often a wait for a line in a log file looks again.
const POLL_MS = 10;
/// The most folders that the checkout guard walks up.
const ANCESTORS_MAX = 256;
/// The most messages that one wire wait takes.
const MESSAGES_MAX = 512;
/// The longest wire line that the client keeps.
const LINE_BYTES_MAX = 16 << 20;
/// The most processes that one smoke run starts beside its clients.
const HANDLES_MAX = 16;

/// The project: a small Python program.
const File = struct { name: []const u8, text: []const u8 };
const FILES = [_]File{
    .{
        .name = "greet.py",
        .text = "GREETING = 'hello'\n\n\ndef greet(name):\n    return f'{GREETING}, {name}'\n",
    },
    .{ .name = "main.py", .text = "from greet import greet\n\nprint(greet('world'))\n" },
    .{ .name = "README.txt", .text = "A small Python program.\n" },
};
const GREET = FILES[0].text;

/// The fake model's one tool call: a codemode script that reads, edits and runs a command. Its
/// markers are built by concatenation, so the call's own arguments do not hold them and only
/// the tool output can.
const MODEL_SCRIPT =
    \\local r = tools.read{path="greet.py"}
    \\if tostring(r):find("GREETING", 1, true) then text("READ-" .. "OK") end
    \\
++ "tools.edit{path=\"greet.py\", oldText=[[GREETING = 'hello']], " ++
    "newText=[[GREETING = 'hello, smoke']]}\n" ++
    \\text(tools.bash{command="echo BASH-$((6*7))"})
    \\
;
/// The answer is wider than the timeline: the screen flow sees its last word only when the
/// line wraps.
const ANSWER_LINE = "the reply is long, so the timeline wraps it at the pane width; ";
const ANSWER = "SMOKE-DONE " ++ ANSWER_LINE ++ ANSWER_LINE ++ ANSWER_LINE ++ ANSWER_LINE ++
    "SMOKE-END";

const Fatal = error{ Fatal, OutOfMemory, WriteFailed };

/// The environment names that a clean child gets from the vars, in this order.
const VAR_NAMES = [_][]const u8{
    "HOME",                      "TMPDIR",     "YMIR_STATE_DIR", "YMIR_PROVIDER_FAKE_URL",
    "YMIR_PROVIDER_FAKE_MODELS", "YMIR_MODEL", "YMIR_TOOLS",     "SDL_VIDEODRIVER",
};

/// The variables of a clean child, by name (VAR_NAMES).
const Vars = struct {
    values: [VAR_NAMES.len]?[]const u8 = @splat(null),

    fn set(vars: *Vars, comptime name: []const u8, value: []const u8) void {
        vars.values[comptime index_of(name)] = value;
    }

    fn get(vars: Vars, comptime name: []const u8) ?[]const u8 {
        return vars.values[comptime index_of(name)];
    }

    fn index_of(comptime name: []const u8) usize {
        for (VAR_NAMES, 0..) |known, i| {
            if (std.mem.eql(u8, known, name)) return i;
        }
        @compileError("unknown variable " ++ name);
    }
};

const System = enum { darwin, other };

/// A process in its own group whose stdout and stderr go to files in the root.
const Spawned = struct {
    child: std.process.Child,
    stdout: []const u8,
    stderr: []const u8,
    /// The lines of stdout already taken by read_line.
    taken: usize = 0,
    ended: bool = false,

    fn kill(spawned: *Spawned, io: Io) void {
        if (spawned.ended) return;
        spawned.ended = true;
        if (builtin.os.tag != .windows) {
            if (spawned.child.id) |pid| kill_group(pid);
        }
        spawned.child.kill(io);
    }
};

const Ctx = struct {
    arena: Allocator,
    gpa: Allocator,
    io: Io,
    out: common.Output,
    environ: *const std.process.Environ.Map,
    cwd: []const u8,
    bin: []const u8 = "",
    tui: []const u8 = "",
    gui: []const u8 = "",
    harness: []const u8 = "",
    message: []const u8 = "",
    passed: u32 = 0,
    failed: u32 = 0,
    skipped: u32 = 0,
    root: ?[]const u8 = null,
    container: ?[]const u8 = null,
    container_id: []const u8 = "",
    root_id: ?[]const u8 = null,
    uid: []const u8 = "",
    system: System = .other,
    project: []const u8 = "",
    socket_path: []const u8 = "",
    handles: std.ArrayList(*Spawned) = .empty,
    logs: u32 = 0,

    fn die(ctx: *Ctx, comptime format: []const u8, args: anytype) Fatal {
        ctx.message = try ctx.arena.print(format, args);
        return error.Fatal;
    }

    fn expect(ctx: *Ctx, ok: bool, comptime format: []const u8, args: anytype) Fatal!void {
        if (!ok) return ctx.die(format, args);
    }

    fn join(ctx: *Ctx, parts: []const []const u8) Fatal![]const u8 {
        return common.join(ctx.arena, parts);
    }

    fn check(ctx: *Ctx, name: []const u8, ok: bool, why: []const u8) Fatal!void {
        if (ok) {
            ctx.passed += 1;
            try ctx.out.print("ok   {s}\n", .{name});
        } else {
            ctx.failed += 1;
            try ctx.out.print("FAIL {s}: {s}\n", .{ name, why });
        }
    }

    fn skip(ctx: *Ctx, name: []const u8, why: []const u8) Fatal!void {
        ctx.skipped += 1;
        try ctx.out.print("skip {s}: {s}\n", .{ name, why });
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
    if (args.len < 2) {
        try out.print_err("{s}", .{USAGE});
        return 2;
    }
    if (builtin.os.tag != .windows) ignore_sigpipe();
    const cwd = try std.process.currentPathAlloc(io, arena);
    var ctx: Ctx = .{
        .arena = arena,
        .gpa = init.gpa,
        .io = io,
        .out = out,
        .environ = init.environ_map,
        .cwd = cwd,
    };
    const tui: ?[]const u8 = if (args.len > 2) args[2] else null;
    const gui: ?[]const u8 = if (args.len > 3) args[3] else null;
    return smoke(&ctx, args[1], tui, gui) catch |err| switch (err) {
        error.Fatal => {
            try out.print_err("error: {s}\n", .{ctx.message});
            return 1;
        },
        else => |rest| return rest,
    };
}

/// A write to a closed pipe or socket gives an error instead of ending the program.
fn ignore_sigpipe() void {
    const action: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.IGN },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.PIPE, &action, null);
}

fn absolute(ctx: *Ctx, path: []const u8) Fatal![]const u8 {
    const drive = path.len >= 2 and std.ascii.isAlphabetic(path[0]) and path[1] == ':';
    if ((path.len > 0 and path[0] == '/') or drive) return path;
    return ctx.join(&.{ ctx.cwd, path });
}

/// The whole run; the exit code.
fn smoke(ctx: *Ctx, bin: []const u8, tui: ?[]const u8, gui: ?[]const u8) Fatal!u8 {
    ctx.bin = try absolute(ctx, bin);
    const dir = common.dir_name(ctx.bin);
    ctx.tui = try absolute(ctx, tui orelse try ctx.join(&.{ dir, "ymir-tui" }));
    ctx.gui = try absolute(ctx, gui orelse try ctx.join(&.{ dir, "ymir" }));
    ctx.harness = try ctx.arena.print("{d}", .{own_pid()});

    const windows = builtin.os.tag == .windows;
    var linux_wire = false;
    const wire = ctx.environ.get("YMIR_SMOKE_WIRE");
    if (!windows and wire != null and std.mem.eql(u8, wire.?, "1")) {
        const uname = try common.run(ctx.arena, ctx.io, &.{ "/bin/uname", "-s" }, .{
            .timeout_seconds = 10,
        });
        linux_wire = uname.ok() and std.mem.eql(u8, uname.stdout, "Linux\n");
    }
    // Windows has no TUI. Linux containers can opt in to the same wire checks.
    // no reference test: a0301b53d src/platform/local_ipc/socket_windows.odin is a stub.
    if (windows or linux_wire) return wire_smoke(ctx, linux_wire);

    const result = body(ctx);
    result catch |err| switch (err) {
        error.Fatal => try ctx.check("setup", false, ctx.message),
        else => |rest| return rest,
    };
    for (ctx.handles.items) |h| h.kill(ctx.io);
    if (ctx.root_id != null) {
        try verify_owned(ctx);
        const root = ctx.root.?;
        Io.Dir.cwd().deleteTree(ctx.io, root) catch |err| return ctx.die(
            "{s}: {t}",
            .{ root, err },
        );
    }
    try ctx.out.print("smoke: {d} passed, {d} failed, {d} skipped\n", .{
        ctx.passed, ctx.failed, ctx.skipped,
    });
    return if (ctx.failed == 0) 0 else 1;
}

fn own_pid() i64 {
    return switch (builtin.os.tag) {
        .windows => std.os.windows.GetCurrentProcessId(),
        else => std.c.getpid(),
    };
}

// ---- processes and files ----

fn kill_group(pid: std.process.Child.Id) void {
    if (builtin.os.tag == .windows) return;
    std.posix.kill(-pid, .KILL) catch |err| switch (err) {
        error.ProcessNotFound => {},
        else => std.log.warn("kill {d}: {t}", .{ pid, err }),
    };
}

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

fn write_file(ctx: *Ctx, path: []const u8, data: []const u8) Fatal!void {
    Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = path, .data = data }) catch |err|
        return fs_failure(ctx, path, err);
}

fn read_or_empty(ctx: *Ctx, path: []const u8) Fatal![]const u8 {
    return try common.read_or_null(ctx.arena, ctx.io, .cwd(), path) orelse "";
}

fn list(ctx: *Ctx, dir: []const u8) Fatal![]const []const u8 {
    const listed = common.list_sorted(ctx.arena, ctx.io, .cwd(), dir) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TooManyEntries => return ctx.die("{s}: too many entries", .{dir}),
    };
    return switch (listed) {
        .ok => |names| names,
        .failed => |why| ctx.die("{s}", .{why}),
    };
}

fn safe_check(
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

/// A clean environment for a program: only these variables.
fn clean(ctx: *Ctx, argv: []const []const u8, vars: Vars) Fatal![]const []const u8 {
    var cmd: std.ArrayList([]const u8) = .empty;
    try cmd.appendSlice(ctx.arena, &.{
        "/usr/bin/env",
        "-i",
        "PATH=" ++ PATH,
        "GIT_CONFIG_NOSYSTEM=1",
        try ctx.arena.print("{s}={s}", .{ safe_root.HARNESS_ENV, ctx.harness }),
    });
    for (VAR_NAMES, vars.values) |name, value| {
        const v = value orelse continue;
        try cmd.append(ctx.arena, try ctx.arena.print("{s}={s}", .{ name, v }));
    }
    try cmd.appendSlice(ctx.arena, argv);
    return cmd.items;
}

fn run(ctx: *Ctx, argv: []const []const u8, cwd: ?[]const u8, seconds: u32) Fatal!common.RunResult {
    return common.run(ctx.arena, ctx.io, argv, .{ .cwd = cwd, .timeout_seconds = seconds });
}

/// The exit code, or why there is none.
fn exit_of(ctx: *Ctx, r: common.RunResult) Fatal![]const u8 {
    if (r.exit) |code| return ctx.arena.print("{d}", .{code});
    const suffix = if (r.timed_out) " (timed out)" else "";
    return ctx.arena.print("{s}{s}", .{ r.failure orelse "nil", suffix });
}

/// A failed lookup must not turn into an empty path or a missed checkout marker.
fn line_of(ctx: *Ctx, argv: []const []const u8, dir: ?[]const u8, vars: Vars) Fatal![]const u8 {
    const r = try run(ctx, try clean(ctx, argv, vars), dir, 10);
    try ctx.expect(r.ok(), "cannot verify path: {s}", .{r.stderr});
    const text = r.stdout;
    const one = text.len >= 2 and text[text.len - 1] == '\n' and
        std.mem.findAny(u8, text[0 .. text.len - 1], "\r\n") == null;
    try ctx.expect(one, "expected one output line", .{});
    return text[0 .. text.len - 1];
}

fn physical(ctx: *Ctx, dir: []const u8) Fatal![]const u8 {
    return line_of(ctx, &.{ "/bin/pwd", "-P" }, dir, .{});
}

fn outside_checkout(ctx: *Ctx, start: []const u8) Fatal!void {
    var dir = start;
    for (0..ANCESTORS_MAX) |_| {
        const lower = try std.ascii.allocLowerString(ctx.arena, dir);
        try ctx.expect(
            !std.mem.eql(u8, lower, "/users/vallahor/projects"),
            "refuse project subtree: {s}",
            .{dir},
        );
        for (try list(ctx, dir)) |name| {
            try ctx.expect(
                !std.ascii.eqlIgnoreCase(name, ".git"),
                "refuse checkout ancestor: {s}",
                .{dir},
            );
        }
        if (std.mem.eql(u8, dir, "/")) return;
        dir = common.dir_name(dir);
    }
    return ctx.die("too many root ancestors", .{});
}

/// Keep the device and inode as well as the physical name. Never remove a replacement tree.
fn private_id(ctx: *Ctx, dir: []const u8) Fatal![]const u8 {
    try ctx.expect(
        std.mem.eql(u8, try physical(ctx, dir), dir),
        "refuse redirected directory: {s}",
        .{dir},
    );
    const stat: []const []const u8 = switch (ctx.system) {
        .darwin => &.{ "/usr/bin/stat", "-f", "%d:%i:%u:%Lp", dir },
        .other => &.{ "/usr/bin/stat", "-c", "%d:%i:%u:%a", dir },
    };
    const id = try line_of(ctx, stat, null, .{});
    var fields = std.mem.splitScalar(u8, id, ':');
    var parts: [4][]const u8 = @splat("");
    var count: usize = 0;
    while (fields.next()) |part| : (count += 1) {
        if (count >= parts.len) break;
        parts[count] = part;
    }
    var digits = count == 4 and fields.next() == null;
    for (parts) |part| digits = digits and part.len > 0 and all_digits(part);
    const private = digits and std.mem.eql(
        u8,
        parts[2],
        ctx.uid,
    ) and std.mem.eql(u8, parts[3], "700");
    try ctx.expect(private, "refuse non-private directory: {s}", .{dir});
    return id;
}

fn all_digits(text: []const u8) bool {
    for (text) |c| {
        if (!std.ascii.isDigit(c)) return false;
    }
    return true;
}

fn verify_owned(ctx: *Ctx) Fatal!void {
    const root = ctx.root.?;
    try outside_checkout(ctx, root);
    try safe_check(ctx, root, null, &.{});
    if (ctx.container) |container| {
        const same = std.mem.eql(u8, try private_id(ctx, container), ctx.container_id);
        try ctx.expect(same, "refuse changed YMIR_SMOKE_ROOT", .{});
    }
    const same = std.mem.eql(u8, try private_id(ctx, root), ctx.root_id.?);
    try ctx.expect(same, "refuse changed smoke directory", .{});
}

fn mkdir(ctx: *Ctx, dir: []const u8) Fatal![]const u8 {
    try safe_check(ctx, ctx.root orelse ctx.container.?, null, &.{dir});
    const r = try run(ctx, try clean(ctx, &.{ "/bin/mkdir", "-m", "700", dir }, .{}), null, 10);
    const made = r.ok() and std.mem.eql(u8, try physical(ctx, dir), dir);
    try ctx.expect(made, "refuse existing or redirected directory: {s}", .{dir});
    return dir;
}

/// The name of a YMIR_SMOKE_ROOT that the smoke may use: yh.XXXXXXXX or yr_ and 16 hex digits
/// right under /tmp or /private/tmp; null for any other path.
fn root_name(wanted: []const u8) ?[]const u8 {
    const name = if (std.mem.startsWith(u8, wanted, "/tmp/"))
        wanted["/tmp/".len..]
    else if (std.mem.startsWith(u8, wanted, "/private/tmp/"))
        wanted["/private/tmp/".len..]
    else
        return null;
    if (name.len == 11 and std.mem.startsWith(u8, name, "yh.")) {
        for (name[3..]) |c| {
            if (!std.ascii.isAlphanumeric(c)) return null;
        }
        return name;
    }
    if (name.len == 19 and std.mem.startsWith(u8, name, "yr_")) {
        for (name[3..]) |c| {
            if (!std.ascii.isHex(c)) return null;
        }
        return name;
    }
    return null;
}

fn claim_root(ctx: *Ctx) Fatal!void {
    const wanted = ctx.environ.get("YMIR_SMOKE_ROOT") orelse {
        ctx.uid = try line_of(ctx, &.{ "/usr/bin/id", "-u" }, null, .{});
        ctx.system = system_of(try line_of(ctx, &.{ "/usr/bin/uname", "-s" }, null, .{}));
        var failure: safe_root.Failure = .{};
        const root = safe_root.create(ctx.arena, ctx.io, &failure) catch |err|
            return ctx.die("safe-root: {s}{s}: {s}", .{
                failure.path, failure.suffix, safe_root.describe(err),
            });
        ctx.root = root;
        ctx.root_id = try private_id(ctx, root);
        try ctx.expect(exists(ctx, ctx.tui), "no ymir-tui at {s}", .{ctx.tui});
        try ctx.out.print("private smoke root: {s}\n", .{root});
        return;
    };
    const name = root_name(wanted) orelse return ctx.die("refuse YMIR_SMOKE_ROOT: {s}", .{wanted});
    try safe_check(ctx, wanted, null, &.{});
    const temp = try physical(ctx, "/tmp");
    const real_tmp = std.mem.eql(u8, temp, "/tmp") or std.mem.eql(u8, temp, "/private/tmp");
    try ctx.expect(real_tmp, "refuse redirected /tmp", .{});
    const container = try ctx.join(&.{ temp, name });
    ctx.container = container;
    try safe_check(ctx, container, null, &.{});
    const same = std.mem.eql(u8, try physical(ctx, wanted), container);
    try ctx.expect(same, "refuse redirected YMIR_SMOKE_ROOT", .{});
    try outside_checkout(ctx, container);
    ctx.uid = try line_of(ctx, &.{ "/usr/bin/id", "-u" }, null, .{});
    ctx.system = system_of(try line_of(ctx, &.{ "/usr/bin/uname", "-s" }, null, .{}));
    ctx.container_id = try private_id(ctx, container);
    try ctx.expect((try list(ctx, container)).len == 0, "refuse nonempty YMIR_SMOKE_ROOT", .{});
    try ctx.expect(exists(ctx, ctx.tui), "no ymir-tui at {s}", .{ctx.tui});
    // Only this exclusive child is ours. The input itself is never a cleanup target.
    const child = try ctx.join(&.{ container, "smoke" });
    try safe_check(ctx, child, null, &.{});
    const root = try mkdir(ctx, child);
    ctx.root = root;
    ctx.root_id = try private_id(ctx, root);
    try verify_owned(ctx);
    try ctx.out.print("private smoke root: {s}\n", .{root});
}

fn system_of(name: []const u8) System {
    return if (std.mem.eql(u8, name, "Darwin")) .darwin else .other;
}

fn guard(
    ctx: *Ctx,
    repo: ?[]const u8,
    vars: Vars,
    cwd: []const u8,
    extra: []const []const u8,
) Fatal!void {
    var paths: std.ArrayList([]const u8) = .empty;
    try paths.append(ctx.arena, cwd);
    inline for (.{ "HOME", "TMPDIR", "YMIR_STATE_DIR" }) |name| {
        if (vars.get(name)) |value| try paths.append(ctx.arena, value);
    }
    if (ctx.socket_path.len > 0) try paths.append(ctx.arena, ctx.socket_path);
    try paths.appendSlice(ctx.arena, extra);
    try safe_check(ctx, ctx.root.?, repo, paths.items);
}

/// Starts argv in `cwd` in its own process group, its output in two new log files.
fn spawn_logged(
    ctx: *Ctx,
    argv: []const []const u8,
    cwd: []const u8,
    log_dir: []const u8,
    environ: ?*const std.process.Environ.Map,
) Fatal!*Spawned {
    const io = ctx.io;
    if (ctx.handles.items.len >= HANDLES_MAX) return ctx.die("too many processes", .{});
    ctx.logs += 1;
    const stdout = try ctx.join(&.{ log_dir, try ctx.arena.print("spawn{d}.stdout", .{ctx.logs}) });
    const stderr = try ctx.join(&.{ log_dir, try ctx.arena.print("spawn{d}.stderr", .{ctx.logs}) });
    const out_file = Io.Dir.cwd().createFile(io, stdout, .{}) catch |err|
        return fs_failure(ctx, stdout, err);
    defer out_file.close(io);
    const err_file = Io.Dir.cwd().createFile(io, stderr, .{}) catch |err|
        return fs_failure(ctx, stderr, err);
    defer err_file.close(io);
    const child = std.process.spawn(io, .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .environ_map = environ,
        .stdin = .ignore,
        .stdout = .{ .file = out_file },
        .stderr = .{ .file = err_file },
        .pgid = if (builtin.os.tag == .windows) null else 0,
    }) catch |err| return ctx.die("{s} did not start: {t}", .{ argv[0], err });
    const spawned = try ctx.arena.create(Spawned);
    spawned.* = .{ .child = child, .stdout = stdout, .stderr = stderr };
    try ctx.handles.append(ctx.arena, spawned);
    return spawned;
}

/// The next line of a spawned program's stdout without its newline; null after timeout_ms.
fn read_line(ctx: *Ctx, h: *Spawned, timeout_ms: i64) Fatal!?[]const u8 {
    const start: Io.Timestamp = .now(ctx.io, .awake);
    while (true) {
        const data = try read_or_empty(ctx, h.stdout);
        if (h.taken <= data.len) {
            if (std.mem.findScalar(u8, data[h.taken..], '\n')) |end| {
                const line = data[h.taken..][0..end];
                h.taken += end + 1;
                return std.mem.trimEnd(u8, line, "\r");
            }
        }
        if (start.untilNow(ctx.io, .awake).toMilliseconds() >= timeout_ms) return null;
        ctx.io.sleep(.fromMilliseconds(POLL_MS), .awake) catch return null;
    }
}

/// Waits up to timeout_ms for a spawned program's end: its exit code, or null with why.
const WaitEnd = union(enum) { exited: u8, other: []const u8 };

fn wait_spawned(ctx: *Ctx, h: *Spawned, timeout_ms: i64) Fatal!WaitEnd {
    if (builtin.os.tag == .windows) {
        // A Windows child is waited for without a timeout.
        const term = h.child.wait(ctx.io) catch |err| return .{ .other = @errorName(err) };
        h.ended = true;
        return switch (term) {
            .exited => |code| .{ .exited = code },
            else => .{ .other = "ended by signal" },
        };
    }
    const pid = h.child.id.?;
    const start: Io.Timestamp = .now(ctx.io, .awake);
    while (true) {
        var status: c_int = 0;
        const rc = std.c.waitpid(pid, &status, std.c.W.NOHANG);
        if (rc == pid) {
            h.ended = true;
            h.child.id = null;
            const code: u32 = @bitCast(status);
            if (std.c.W.IFEXITED(code)) return .{ .exited = std.c.W.EXITSTATUS(code) };
            const why = try ctx.arena.print("ended by signal {d}", .{std.c.W.TERMSIG(code)});
            return .{ .other = why };
        }
        if (rc < 0 and std.posix.errno(rc) != .INTR) return .{ .other = "wait failed" };
        if (start.untilNow(ctx.io, .awake).toMilliseconds() >= timeout_ms) return .{
            .other = "timeout",
        };
        ctx.io.sleep(.fromMilliseconds(POLL_MS), .awake) catch return .{ .other = "timeout" };
    }
}

fn spawn_ready(
    ctx: *Ctx,
    argv: []const []const u8,
    vars: Vars,
    prefix: []const u8,
    what: []const u8,
) Fatal!struct { *Spawned, []const u8 } {
    try guard(ctx, ctx.project, vars, ctx.project, &.{});
    const h = try spawn_logged(ctx, argv, ctx.project, ctx.root.?, null);
    const line = try read_line(ctx, h, READY_MS);
    const value: ?[]const u8 = if (line) |l| match_word(l, prefix) else null;
    if (value) |v| return .{ h, v };
    return ctx.die("{s} did not start: {s} {s}", .{
        what, line orelse "nil", try read_or_empty(ctx, h.stderr),
    });
}

/// The rest of line after prefix when it is one nonempty word (the Lua pattern `^prefix(%S+)$`).
fn match_word(line: []const u8, prefix: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, line, prefix)) return null;
    const rest = line[prefix.len..];
    if (rest.len == 0 or std.mem.findAny(u8, rest, " \t\r\n\x0b\x0c") != null) return null;
    return rest;
}

// ---- JSON results ----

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

fn string_is(value: ?json.Value, expected: []const u8) bool {
    const s = string_of(value) orelse return false;
    return std.mem.eql(u8, s, expected);
}

fn bool_is(value: ?json.Value, expected: bool) bool {
    const v = value orelse return false;
    return v == .bool and v.bool == expected;
}

fn number_of(value: ?json.Value) ?f64 {
    const v = value orelse return null;
    return switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => null,
    };
}

/// A value as the script library's tostring shows it.
fn lua_text(arena: Allocator, value: ?json.Value) error{OutOfMemory}![]const u8 {
    const v = value orelse return "nil";
    return switch (v) {
        .null => "nil",
        .bool => |b| if (b) "true" else "false",
        .integer => |i| arena.print("{d}", .{i}),
        .float => |f| arena.print("{d}", .{f}),
        .number_string, .string => |s| s,
        .array, .object => arena.print("{f}", .{json.fmt(v, .{})}),
    };
}

fn decode(arena: Allocator, line: []const u8) ?json.Value {
    return json.parseFromSliceLeaky(json.Value, arena, line, .{}) catch null;
}

/// The result object: the last line of the output that decodes as one.
fn result_of(arena: Allocator, stdout: []const u8) ?json.Value {
    var last: ?json.Value = null;
    var lines = std.mem.tokenizeScalar(u8, stdout, '\n');
    while (lines.next()) |line| {
        const value = decode(arena, line) orelse continue;
        if (string_is(field(value, "type"), "result")) last = value;
    }
    return last;
}

/// The tool items of a stream-json output, for a failure's reason.
fn tool_output(arena: Allocator, stdout: []const u8) error{OutOfMemory}![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    var count: u32 = 0;
    var lines = std.mem.tokenizeScalar(u8, stdout, '\n');
    while (lines.next()) |line| {
        const tool = std.mem.find(u8, line, "item.completed") != null and
            std.mem.find(u8, line, "tool") != null;
        if (!tool or count >= 4) continue;
        if (count > 0) try text.append(arena, '\n');
        try text.appendSlice(arena, line[0..@min(line.len, 600)]);
        count += 1;
    }
    return if (count == 0) "no tool item" else text.items;
}

fn head(text: []const u8, n: usize) []const u8 {
    return text[0..@min(text.len, n)];
}

fn tail(text: []const u8, n: usize) []const u8 {
    return text[text.len - @min(text.len, n) ..];
}

fn contains(text: []const u8, needle: []const u8) bool {
    return std.mem.find(u8, text, needle) != null;
}

fn client_run(
    ctx: *Ctx,
    binary: []const u8,
    vars: Vars,
    args: []const []const u8,
    cwd: []const u8,
) Fatal!common.RunResult {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(ctx.arena, binary);
    try argv.appendSlice(ctx.arena, args);
    try guard(ctx, ctx.project, vars, cwd, &.{});
    return run(ctx, try clean(ctx, argv.items, vars), cwd, RUN_SECONDS);
}

fn tui_run(ctx: *Ctx, vars: Vars, args: []const []const u8) Fatal!common.RunResult {
    return client_run(ctx, ctx.tui, vars, args, ctx.project);
}

fn elapsed_ms(ctx: *Ctx, start: Io.Timestamp) f64 {
    const ns: f64 = @floatFromInt(start.untilNow(ctx.io, .awake).toNanoseconds());
    return ns / std.time.ns_per_ms;
}

// ---- the TUI in a pseudo terminal ----

/// Drive ymir-tui on the same host in a pseudo terminal. The fake model calls read directly,
/// so the compact tool line names the file.
fn tui_screen(ctx: *Ctx, vars: Vars) Fatal!void {
    if (!pty.supported) return ctx.check(
        "tui: starts in a pseudo terminal",
        false,
        "pty.spawn: not supported on Windows",
    );
    try guard(ctx, ctx.project, vars, ctx.project, &.{});
    const argv = try clean(ctx, &.{ "TERM=xterm-256color", ctx.tui }, vars);
    const h = try ctx.arena.create(pty.Process);
    h.start(ctx.gpa, ctx.io, ctx.arena, .{
        .argv = argv,
        .env = &.{},
        .cwd = ctx.project,
        .columns = 120,
        .rows = 40,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            const why = try ctx.arena.print("pty.spawn: {s}", .{@errorName(err)});
            return ctx.check("tui: starts in a pseudo terminal", false, why);
        },
    };
    defer h.deinit(ctx.gpa);
    const screen: Screen = .{ .ctx = ctx, .h = h };
    const started: Io.Timestamp = .now(ctx.io, .awake);
    if (!try screen.wait_for("tui: the prompt and idle footer show", "| idle")) return;
    try screen.send("/new\r");
    const empty = try h.wait_text(ctx.gpa, ctx.io, "SMOKE-DONE", .gone, SCREEN_MS);
    try ctx.check("tui: /new opens an empty chat", empty == .done, try ctx.arena.print("{s}{s}", .{
        wait_text(empty), try screen.shot(),
    }));
    if (empty != .done) return;
    try screen.send("/settings\r");
    if (!try screen.wait_for("tui: /settings opens", "Settings / Model")) return;
    try screen.send("\t\t\x1b[A\x1b[A\x1b[A\x1b[B\x1b[B\r");
    if (!try screen.wait_for("tui: settings set access mode", "| auto |")) return;
    const prompt = "Read the greeting from the screen.";
    try screen.send(prompt);
    if (!try screen.wait_for("tui: the prompt accepts text", "> " ++ prompt)) return;
    try screen.send("\r");
    if (!try screen.wait_for("tui: the chat shows the sent prompt", "You: " ++ prompt)) return;
    _ = try screen.wait_for("tui: the read tool line shows the file", "✓ read greet.py");
    _ = try screen.wait_for("tui: the assistant reply shows", "Assistant: SMOKE-DONE");
    _ = try screen.wait_for("tui: the end of the long reply shows", "SMOKE-END");
    _ = try screen.wait_for("tui: the turn ends", "| idle");
    const capture = ctx.environ.get("YMIR_SMOKE_CAPTURE");
    if (capture != null and std.mem.eql(u8, capture.?, "1")) {
        try ctx.out.print("BEGIN TUI SCREEN\n{s}\nEND TUI SCREEN\n", .{try screen.text()});
    }
    try screen.send("\x03");
    const end = h.wait_end(ctx.io, SCREEN_MS);
    var code: []const u8 = "nil";
    var how: []const u8 = "nil";
    var exited_zero = false;
    if (end) |e| switch (e) {
        .exited => |n| {
            code = try ctx.arena.print("{d}", .{n});
            exited_zero = n == 0;
        },
        .signaled => |sig| how = try ctx.arena.print("ended by signal {d}", .{sig}),
    } else how = "timeout";
    try ctx.check("tui: Ctrl+C exits 0", exited_zero, try ctx.arena.print("{s} {s}{s}", .{
        code, how, try screen.shot(),
    }));
    h.pump(0);
    const left: ?[]const u8 = if (h.end == null) "the program still runs" else h.leftover();
    try ctx.check("tui: the terminal is restored", left == null, try ctx.arena.print("{s}{s}", .{
        left orelse "nil", try screen.shot(),
    }));
    try ctx.out.print("tui: start to exit {d:.0} ms\n", .{elapsed_ms(ctx, started)});
}

fn wait_text(wait: pty.Wait) []const u8 {
    return switch (wait) {
        .done => "nil",
        .timeout => "timeout",
        .ended => "ended",
    };
}

/// A pty program and its screen checks.
const Screen = struct {
    ctx: *Ctx,
    h: *pty.Process,

    fn text(screen: Screen) Fatal![]const u8 {
        screen.h.pump(0);
        const t = try screen.h.screen_text(screen.ctx.gpa);
        defer screen.ctx.gpa.free(t);
        return screen.ctx.arena.dupe(u8, t);
    }

    fn shot(screen: Screen) Fatal![]const u8 {
        return screen.ctx.arena.print("\n{s}", .{try screen.text()});
    }

    fn send(screen: Screen, keys: []const u8) Fatal!void {
        // A failed send shows as the next screen check's failure.
        screen.h.send(keys) catch |err| std.log.warn("pty send: {t}", .{err});
    }

    fn wait_for(screen: Screen, name: []const u8, needle: []const u8) Fatal!bool {
        const ctx = screen.ctx;
        const wait = try screen.h.wait_text(ctx.gpa, ctx.io, needle, .shown, SCREEN_MS);
        const why = try ctx.arena.print("{s}: no {s} on the screen:{s}", .{
            wait_text(wait), needle, try screen.shot(),
        });
        try ctx.check(name, wait == .done, why);
        return wait == .done;
    }
};

// ---- the GUI ----

fn gui_run(
    ctx: *Ctx,
    gui_vars: Vars,
    args: []const []const u8,
    output: ?[]const u8,
) Fatal!common.RunResult {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(ctx.arena, ctx.gui);
    try argv.appendSlice(ctx.arena, args);
    const root = ctx.root.?;
    if (output) |o| try guard(
        ctx,
        ctx.project,
        gui_vars,
        root,
        &.{o},
    ) else try guard(ctx, ctx.project, gui_vars, root, &.{});
    return run(ctx, try clean(ctx, argv.items, gui_vars), root, RUN_SECONDS);
}

/// The gallery and the app screen (from a fixture, no host) drawn offscreen at 1280x800, scale
/// 1 and 2, must equal their golden captures pixel for pixel; the gallery script on the real
/// renderer must give the cell trace.
fn gui_captures(ctx: *Ctx, gui_vars: Vars) Fatal!void {
    const goldens = try ctx.join(&.{ ctx.cwd, "ui", "gui", "testdata" });
    if (!exists(ctx, goldens)) return ctx.skip(
        "gui: captures",
        try ctx.arena.print("no goldens at {s}", .{goldens}),
    );
    const arena = ctx.arena;
    for ([_][]const u8{ "gallery", "app" }) |screen| {
        for ([_][]const u8{ "1", "2" }) |scale| {
            const name = try arena.print("{s}_1280x800_s{s}.png", .{ screen, scale });
            const out = try ctx.join(&.{ ctx.root.?, name });
            var args: std.ArrayList([]const u8) = .empty;
            if (std.mem.eql(u8, screen, "gallery")) {
                try args.append(arena, "--gallery");
            } else {
                try args.appendSlice(
                    arena,
                    &.{ "--fixture", try ctx.join(&.{ goldens, "app_fixture.json" }) },
                );
            }
            try args.appendSlice(
                arena,
                &.{ "--capture", out, "--size", "1280x800", "--scale", scale },
            );
            const r = try gui_run(ctx, gui_vars, args.items, out);
            if (r.exit == null or r.exit.? != 0) {
                try ctx.check(try arena.print(
                    "gui: capture {s}",
                    .{name},
                ), false, try arena.print("exit {s}: {s}", .{
                    try exit_of(ctx, r), head(r.stderr, 400),
                }));
            } else {
                const diff = try ctx.join(&.{ ctx.root.?, try arena.print("diff_{s}", .{name}) });
                try guard(ctx, ctx.project, gui_vars, ctx.root.?, &.{ out, diff });
                const d = try gui_run(ctx, gui_vars, &.{
                    "--diff", try ctx.join(&.{ goldens, name }), out, "--out", diff,
                }, diff);
                try ctx.check(
                    try arena.print("gui: capture {s} equals its golden", .{name}),
                    d.exit != null and d.exit.? == 0,
                    try arena.print(
                        "exit {s}: {s}{s}",
                        .{ try exit_of(ctx, d), d.stdout, head(d.stderr, 400) },
                    ),
                );
            }
        }
    }
    for ([_][]const u8{ "1", "2" }) |scale| {
        const r = try gui_run(ctx, gui_vars, &.{ "--conformance", "--scale", scale }, null);
        try ctx.check(
            try arena.print("gui: conformance at scale {s}", .{scale}),
            r.exit != null and r.exit.? == 0,
            try arena.print(
                "exit {s}: {s}{s}",
                .{ try exit_of(ctx, r), r.stdout, head(r.stderr, 400) },
            ),
        );
    }
}

fn gui_runs(ctx: *Ctx, vars: Vars) Fatal!void {
    const arena = ctx.arena;
    if (!exists(ctx, ctx.gui)) {
        const why = try arena.print("no ymir at {s}: run `zig build gui -Dgui` first", .{ctx.gui});
        return ctx.skip("gui", why);
    }
    var gui_vars = vars;
    gui_vars.set("SDL_VIDEODRIVER", "dummy");
    try guard(ctx, ctx.project, gui_vars, ctx.project, &.{});
    const usage = try run(
        ctx,
        try clean(ctx, &.{ ctx.gui, "--frames", "0" }, gui_vars),
        ctx.project,
        RUN_SECONDS,
    );
    const usage_two = usage.exit != null and usage.exit.? == 2;
    if (usage_two and std.mem.startsWith(u8, usage.stderr, "usage: ymir -p PROMPT")) {
        return ctx.skip("gui", "ymir is the print-only client");
    }
    try ctx.check(
        "gui: --frames 0 exits 2",
        usage_two,
        try arena.print("exit {s}", .{try exit_of(ctx, usage)}),
    );
    const Case = struct { name: []const u8, args: []const []const u8 };
    const cases = [_]Case{
        .{ .name = "the gallery", .args = &.{ "--gallery", "--frames", "3" } },
        .{ .name = "the app screen on the host", .args = &.{ "--frames", "3", ctx.project } },
    };
    for (cases) |case| {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.append(arena, ctx.gui);
        try argv.appendSlice(arena, case.args);
        try guard(ctx, ctx.project, gui_vars, ctx.project, &.{});
        const started: Io.Timestamp = .now(ctx.io, .awake);
        const r = try run(ctx, try clean(ctx, argv.items, gui_vars), ctx.project, RUN_SECONDS);
        const ms = elapsed_ms(ctx, started);
        try ctx.check(
            try arena.print("gui: {s} draws 3 frames headless and exits 0", .{case.name}),
            r.exit != null and r.exit.? == 0,
            try arena.print("exit {s}: {s}", .{ try exit_of(ctx, r), head(r.stderr, 400) }),
        );
        try ctx.check(
            try arena.print("gui: {s} runs under 2 s", .{case.name}),
            ms < GUI_MS,
            try arena.print("{d:.0} ms", .{ms}),
        );
    }
    try gui_captures(ctx, gui_vars);
}

// ---- the main flow ----

fn write_files(ctx: *Ctx, dir: []const u8) Fatal!void {
    for (FILES) |file| try write_file(ctx, try ctx.join(&.{ dir, file.name }), file.text);
}

/// The reason the result object of the first run is wrong, or null.
fn result_problem(arena: Allocator, result: ?json.Value) error{OutOfMemory}!?[]const u8 {
    const r = result orelse return "no result object";
    if (!string_is(field(r, "status"), "completed") or !bool_is(field(r, "is_error"), false)) {
        return try arena.print("status {s}, is_error {s}, error {s}", .{
            try lua_text(arena, field(r, "status")),
            try lua_text(arena, field(r, "is_error")),
            try lua_text(arena, field(r, "error")),
        });
    }
    if (!string_is(field(r, "result"), ANSWER)) {
        return try arena.print("answer {s}", .{try lua_text(arena, field(r, "result"))});
    }
    const session = string_of(field(r, "session_id"));
    if (session == null or session.?.len == 0) return "no session_id";
    const turns = number_of(field(r, "turns"));
    if (turns == null or turns.? < 1) {
        return try arena.print("turns {s}", .{try lua_text(arena, field(r, "turns"))});
    }
    const tokens = number_of(field(r, "tokens"));
    if (tokens == null or tokens.? <= 0) {
        return try arena.print("tokens {s}", .{try lua_text(arena, field(r, "tokens"))});
    }
    return null;
}

/// True when the result is an error result with a message.
fn is_error_result(result: ?json.Value) bool {
    const error_text = string_of(field(result, "error")) orelse return false;
    return bool_is(field(result, "is_error"), true) and error_text.len > 0;
}

fn body(ctx: *Ctx) Fatal!void {
    const arena = ctx.arena;
    try claim_root(ctx);
    const root = ctx.root.?;
    const home = try mkdir(ctx, try ctx.join(&.{ root, "home" }));
    const state = try mkdir(ctx, try ctx.join(&.{ root, "state" }));
    const project = try mkdir(ctx, try ctx.join(&.{ root, "proj" }));
    ctx.project = project;
    var vars: Vars = .{};
    vars.set("HOME", home);
    vars.set("TMPDIR", try mkdir(ctx, try ctx.join(&.{ root, "tmp" })));
    vars.set("YMIR_STATE_DIR", state);
    ctx.socket_path = try ctx.join(&.{ state, "run", "host", "server.sock" });
    try guard(ctx, null, vars, project, &.{});
    const git = try run(
        ctx,
        try clean(ctx, &.{ "/usr/bin/git", "init", "-q", "--template=" }, vars),
        project,
        10,
    );
    try ctx.expect(git.ok(), "git init: {s}", .{git.stderr});
    try guard(ctx, project, vars, project, &.{});
    const marker = try ctx.join(&.{ project, ".git" });
    try ctx.expect(
        std.mem.eql(u8, try physical(ctx, marker), marker),
        "refuse redirected Git directory",
        .{},
    );
    const identity = try line_of(
        ctx,
        &.{ "/usr/bin/git", "rev-parse", "--show-toplevel" },
        project,
        vars,
    );
    try ctx.expect(std.mem.eql(u8, identity, project), "refuse project identity: {s}", .{identity});
    try ctx.out.print("private smoke project: {s}\n", .{identity});
    try write_files(ctx, project);
    const entries = try list(ctx, project);
    var marks: std.ArrayList(u8) = .empty;
    for ([_][]const u8{ ".ymir", "AGENTS.md" }) |name| {
        if (!exists(ctx, try ctx.join(&.{ project, name }))) continue;
        if (marks.items.len > 0) try marks.append(arena, ' ');
        try marks.appendSlice(arena, name);
    }
    try ctx.check(
        "project: private Git repo, no .ymir, no AGENTS.md",
        marks.items.len == 0,
        marks.items,
    );

    const plain = try mkdir(ctx, try ctx.join(&.{ root, "plain" }));
    try guard(ctx, null, vars, plain, &.{});
    try write_files(ctx, plain);
    var plain_clean = true;
    for ([_][]const u8{ ".git", ".ymir", "AGENTS.md" }) |name| {
        plain_clean = plain_clean and !exists(ctx, try ctx.join(&.{ plain, name }));
    }
    try ctx.check(
        "project: non-Git copy, no .git, no .ymir, no AGENTS.md",
        plain_clean,
        "unexpected project marker",
    );

    const version = try client_run(ctx, ctx.bin, vars, &.{"--version"}, plain);
    try ctx.check(
        "server: version is one stdout line",
        version.exit == 0 and version.stderr.len == 0 and version_line(version.stdout),
        try std.mem.concat(arena, u8, &.{ version.stdout, version.stderr }),
    );
    const help = try client_run(ctx, ctx.bin, vars, &.{"--help"}, plain);
    try ctx.check(
        "server: help exits 0 on stdout",
        help.exit == 0 and help.stderr.len == 0 and std.mem.startsWith(
            u8,
            help.stdout,
            "usage: ymir-server ",
        ),
        try std.mem.concat(arena, u8, &.{ help.stdout, help.stderr }),
    );
    const bad = try client_run(ctx, ctx.bin, vars, &.{}, plain);
    try ctx.check(
        "server: no argv exits 2 on stderr",
        bad.exit == 2 and bad.stdout.len == 0 and std.mem.eql(u8, bad.stderr, help.stdout),
        try std.mem.concat(arena, u8, &.{ bad.stdout, bad.stderr }),
    );

    const usage = try tui_run(ctx, vars, &.{"-p"});
    try ctx.check(
        "usage: -p without a prompt exits 2",
        usage.exit == 2,
        try arena.print("exit {s}", .{try exit_of(ctx, usage)}),
    );

    const fake_argv = [_][]const u8{
        ctx.bin,      "fake-provider", "--tool", MODEL_SCRIPT, "--tool-name", "codemode",
        "--tool-arg", "code",          "--text", ANSWER,
    };
    var fake, const url = try spawn_ready(
        ctx,
        try clean(ctx, &fake_argv, vars),
        vars,
        "listening on ",
        "the fake provider",
    );
    const loopback = "http://127.0.0.1:";
    var digits: []const u8 = "";
    if (std.mem.startsWith(u8, url, loopback) and std.mem.endsWith(u8, url, "/v1")) {
        digits = url[loopback.len .. url.len - "/v1".len];
    }
    const port_ok = digits.len > 0 and digits.len <= 5 and all_digits(
        digits,
    ) and port_in_range(digits);
    try ctx.expect(port_ok, "refuse invalid loopback fake provider URL", .{});
    try ctx.out.print("private smoke provider: {s} model=fake/m\n", .{url});
    vars.set("YMIR_PROVIDER_FAKE_URL", url);
    vars.set("YMIR_PROVIDER_FAKE_MODELS", "m");
    vars.set("YMIR_MODEL", "fake/m");
    vars.set("YMIR_TOOLS", "all");
    const host_argv = [_][]const u8{ ctx.bin, "--host", "--state", state, "--project", project };
    _, const socket = try spawn_ready(
        ctx,
        try clean(ctx, &host_argv, vars),
        vars,
        "ready unix:",
        "the host",
    );
    try ctx.expect(std.mem.eql(u8, socket, ctx.socket_path), "refuse host socket: {s}", .{socket});
    try ctx.check("host: listens where ymir-tui looks", true, "");

    const prompt = "Read greet.py, change the greeting, run a command and answer.";
    const started: Io.Timestamp = .now(ctx.io, .awake);
    const r = try tui_run(
        ctx,
        vars,
        &.{ "-p", prompt, "--output-format", "stream-json", "--mode", "auto", project },
    );
    const ms = elapsed_ms(ctx, started);
    const out = r.stdout;
    try ctx.check(
        "run: exit 0",
        r.exit == 0,
        try arena.print("exit {s}: {s}", .{ try exit_of(ctx, r), head(r.stderr, 400) }),
    );
    try ctx.check(
        "read: the tool output has the file's text",
        contains(out, "READ-OK"),
        try arena.print("no READ-OK in {s}", .{try tool_output(arena, out)}),
    );
    const edited = try read_or_empty(ctx, try ctx.join(&.{ project, "greet.py" }));
    try ctx.check(
        "edit: greet.py changed on disk",
        contains(edited, "GREETING = 'hello, smoke'"),
        edited,
    );
    try ctx.check(
        "bash: the tool output has the command's output",
        contains(out, "BASH-42"),
        try arena.print("no BASH-42 in {s}", .{try tool_output(arena, out)}),
    );
    const why = try result_problem(arena, result_of(arena, out));
    try ctx.check("answer: the result object", why == null, why orelse "nil");
    try ctx.out.print("run: prompt to result {d:.0} ms\n", .{ms});

    var print_vars = vars;
    print_vars.set("SDL_VIDEODRIVER", "dummy");
    const gui_present = exists(ctx, ctx.gui);
    if (!gui_present) {
        try ctx.check(
            "print client: installed beside ymir-server",
            false,
            try arena.print("no ymir at {s}", .{ctx.gui}),
        );
    } else {
        try print_client(ctx, vars, print_vars, prompt, plain);
    }

    // Keep the same host and provider address, but give the TUI a direct read call.
    fake.kill(ctx.io);
    const read_argv = [_][]const u8{
        ctx.bin,       "fake-provider", "--port",     digits, "--tool", "greet.py",
        "--tool-name", "read",          "--tool-arg", "path", "--text", ANSWER,
    };
    fake, const read_url = try spawn_ready(
        ctx,
        try clean(ctx, &read_argv, vars),
        vars,
        "listening on ",
        "the fake read provider",
    );
    try ctx.expect(
        std.mem.eql(u8, read_url, url),
        "the fake read provider changed address: {s}",
        .{read_url},
    );
    try tui_screen(ctx, vars);
    try gui_runs(ctx, vars);

    // The provider goes away: the next turn fails, and the run says so.
    fake.kill(ctx.io);
    const gone = try tui_run(ctx, vars, &.{ "-p", "say hi", "--output-format", "json", project });
    try ctx.check(
        "failed turn: exit 1",
        gone.exit == 1,
        try arena.print("exit {s}", .{try exit_of(ctx, gone)}),
    );
    const failure = result_of(arena, gone.stdout);
    var failure_why: ?[]const u8 = null;
    if (failure == null) {
        failure_why = try arena.print("no result object: {s}", .{head(gone.stdout, 400)});
    } else if (!is_error_result(failure)) {
        failure_why = try arena.print("is_error {s}, error {s}", .{
            try lua_text(
                arena,
                field(failure, "is_error"),
            ),
            try lua_text(arena, field(failure, "error")),
        });
    }
    try ctx.check("failed turn: an error result", failure_why == null, failure_why orelse "nil");
    if (failure != null) {
        try ctx.out.print(
            "failed turn: {s}\n",
            .{head(try lua_text(arena, field(failure, "error")), 200)},
        );
    }

    if (exists(ctx, ctx.gui)) {
        const stopped = try client_run(
            ctx,
            ctx.gui,
            print_vars,
            &.{ "-p", "say hi", "--output-format", "json", plain },
            plain,
        );
        try ctx.check(
            "non-Git ymir: provider gone exits 1 with an error result",
            stopped.exit == 1 and is_error_result(result_of(arena, stopped.stdout)),
            try arena.print("exit {s} {s}", .{ try exit_of(ctx, stopped), stopped.stdout }),
        );
    }

    try note_added(ctx, project, entries, "Git");
    var file_names: [FILES.len][]const u8 = undefined;
    for (&file_names, FILES) |*name, file| name.* = file.name;
    try note_added(ctx, plain, &file_names, "non-Git");
}

fn port_in_range(digits: []const u8) bool {
    const port = std.fmt.parseInt(u32, digits, 10) catch return false;
    return port >= 1 and port <= 65535;
}

/// `ymir-server VERSION build BUILD` and a newline (`^ymir%-server %S+ build %S+\n$`).
fn version_line(text: []const u8) bool {
    const prefix = "ymir-server ";
    if (!std.mem.startsWith(u8, text, prefix) or !std.mem.endsWith(u8, text, "\n")) return false;
    const rest = text[prefix.len .. text.len - 1];
    const at = std.mem.find(u8, rest, " build ") orelse return false;
    const version = rest[0..at];
    const build = rest[at + " build ".len ..];
    return version.len > 0 and build.len > 0 and
        std.mem.findAny(u8, version, " \t\r\n\x0b\x0c") == null and
        std.mem.findAny(u8, build, " \t\r\n\x0b\x0c") == null;
}

/// The one-shot runs of ymir and ymir-tui in the Git and the non-Git project.
fn print_client(
    ctx: *Ctx,
    vars: Vars,
    print_vars: Vars,
    prompt: []const u8,
    plain: []const u8,
) Fatal!void {
    const arena = ctx.arena;
    const Refusal = struct { args: []const []const u8, why: []const u8 };
    const refusals = [_]Refusal{
        .{ .args = &.{"-p"}, .why = "a flag without its value" },
        .{
            .args = &.{ "-p", "x", "--output-format", "yaml" },
            .why = "--output-format is text, json or stream-json",
        },
    };
    for (refusals) |case| {
        const refused = try client_run(ctx, ctx.gui, print_vars, case.args, plain);
        const prefix = try arena.print("ymir -p: {s}\nusage: ymir -p PROMPT", .{case.why});
        try ctx.check(
            try arena.print("print usage: {s}", .{case.why}),
            refused.exit == 2 and refused.stdout.len == 0 and std.mem.startsWith(
                u8,
                refused.stderr,
                prefix,
            ),
            refused.stderr,
        );
    }
    const print_help = try client_run(ctx, ctx.gui, print_vars, &.{ "-p", "x", "-h" }, plain);
    const tui_help = try tui_run(ctx, vars, &.{ "-p", "x", "-h" });
    try ctx.check(
        "print help: matches ymir-tui",
        print_help.exit == 0 and print_help.stderr.len == 0 and
            std.mem.startsWith(u8, print_help.stdout, "usage: ymir -p PROMPT") and
            std.mem.eql(u8, print_help.stdout, tui_help.stdout),
        try std.mem.concat(arena, u8, &.{ print_help.stdout, print_help.stderr }),
    );
    const Sample = struct { name: []const u8, binary: []const u8, cwd: []const u8 };
    const samples = [_]Sample{
        .{ .name = "non-Git ymir", .binary = ctx.gui, .cwd = plain },
        .{ .name = "Git ymir", .binary = ctx.gui, .cwd = ctx.project },
        .{ .name = "Git ymir-tui", .binary = ctx.tui, .cwd = ctx.project },
    };
    for (samples) |sample| {
        for ([_][]const u8{ "text", "json", "stream-json" }) |format| {
            // The fake tool edits an exact line. Give each run the same input bytes.
            try guard(ctx, ctx.project, print_vars, sample.cwd, &.{});
            const greeting = try ctx.join(&.{ sample.cwd, "greet.py" });
            try write_file(ctx, greeting, GREET);
            const r = try client_run(ctx, sample.binary, print_vars, &.{
                "-p", prompt, "--mode", "auto", "--output-format", format, sample.cwd,
            }, sample.cwd);
            const label = try arena.print("{s}: {s}", .{ sample.name, format });
            try ctx.check(
                try arena.print("{s} exits 0", .{label}),
                r.exit == 0,
                try arena.print("exit {s} {s}", .{ try exit_of(ctx, r), r.stderr }),
            );
            const changed = try read_or_empty(ctx, greeting);
            try ctx.check(
                try arena.print("{s} edits greet.py", .{label}),
                contains(changed, "GREETING = 'hello, smoke'"),
                changed,
            );
            if (std.mem.eql(u8, format, "text")) {
                try ctx.check(
                    try arena.print("{s} prints the answer", .{label}),
                    contains(r.stdout, "SMOKE-END"),
                    r.stdout,
                );
                continue;
            }
            var valid = true;
            var last: ?json.Value = null;
            var count: u32 = 0;
            var lines = std.mem.tokenizeScalar(u8, r.stdout, '\n');
            while (lines.next()) |line| {
                const value = decode(arena, line);
                valid = valid and value != null and value.? == .object;
                last = value;
                count += 1;
            }
            const reply = result_of(arena, r.stdout);
            const completed = valid and reply != null and string_is(
                field(last, "type"),
                "result",
            ) and
                string_is(
                    field(reply, "status"),
                    "completed",
                ) and bool_is(field(reply, "is_error"), false) and
                string_is(field(reply, "result"), ANSWER) and
                (!std.mem.eql(u8, format, "json") or count == 1);
            try ctx.check(
                try arena.print("{s} ends with a completed result", .{label}),
                completed,
                tail(r.stdout, 400),
            );
            if (std.mem.eql(u8, format, "stream-json")) {
                try ctx.check(
                    try arena.print("{s} has tool output", .{label}),
                    contains(r.stdout, "READ-OK") and contains(r.stdout, "BASH-42"),
                    try tool_output(arena, r.stdout),
                );
            }
        }
    }
}

fn note_added(
    ctx: *Ctx,
    cwd: []const u8,
    initial: []const []const u8,
    label: []const u8,
) Fatal!void {
    var added: std.ArrayList(u8) = .empty;
    for (try list(ctx, cwd)) |name| {
        const known = for (initial) |old| {
            if (std.mem.eql(u8, old, name)) break true;
        } else false;
        if (known) continue;
        if (added.items.len > 0) try added.append(ctx.arena, ' ');
        try added.appendSlice(ctx.arena, name);
    }
    try ctx.out.print("note: the runs added to the {s} project: {s}\n", .{
        label, if (added.items.len == 0) "nothing" else added.items,
    });
}

// ---- the wire smoke (Windows, or Linux with YMIR_SMOKE_WIRE=1) ----

/// A line connection to the host: a Unix socket, or a Windows named pipe opened as a file.
const Conn = struct {
    handle: Handle,
    pending: std.ArrayList(u8) = .empty,
    ended: bool = false,

    const Handle = if (builtin.os.tag == .windows) Io.File else std.posix.fd_t;

    fn connect(ctx: *Ctx, path: []const u8) Fatal!Conn {
        if (builtin.os.tag == .windows) {
            const file = Io.Dir.cwd().openFile(ctx.io, path, .{ .mode = .read_write }) catch |err|
                return fs_failure(ctx, path, err);
            return .{ .handle = file };
        }
        const address = Io.net.UnixAddress.init(path) catch return ctx.die(
            "{s}: NameTooLong",
            .{path},
        );
        const stream = address.connect(ctx.io) catch |err| return fs_failure(ctx, path, err);
        return .{ .handle = stream.socket.handle };
    }

    fn close(conn: *Conn, ctx: *Ctx) void {
        if (builtin.os.tag == .windows) {
            conn.handle.close(ctx.io);
        } else {
            _ = std.c.close(conn.handle);
        }
    }

    fn send(conn: *Conn, ctx: *Ctx, line: []const u8) Fatal!void {
        const data = try std.mem.concat(ctx.arena, u8, &.{ line, "\n" });
        if (builtin.os.tag == .windows) {
            conn.handle.writeStreamingAll(ctx.io, data) catch |err| return ctx.die(
                "send: {t}",
                .{err},
            );
            return;
        }
        var sent: usize = 0;
        for (0..MESSAGES_MAX) |_| {
            if (sent == data.len) return;
            const n = std.c.write(conn.handle, data[sent..].ptr, data.len - sent);
            if (n < 0) {
                switch (std.posix.errno(n)) {
                    .INTR, .AGAIN => continue,
                    else => |e| return ctx.die("send: {t}", .{e}),
                }
            }
            sent += @intCast(n);
        }
        return ctx.die("send: the host takes no more bytes", .{});
    }

    /// The next line; null with "timeout" or "closed" in `why`.
    fn recv(conn: *Conn, ctx: *Ctx, timeout_ms: i64, why: *[]const u8) Fatal!?[]const u8 {
        const start: Io.Timestamp = .now(ctx.io, .awake);
        for (0..LINE_BYTES_MAX) |_| {
            if (std.mem.findScalar(u8, conn.pending.items, '\n')) |end| {
                const line = try ctx.arena.dupe(u8, conn.pending.items[0..end]);
                const rest = conn.pending.items.len - end - 1;
                @memmove(conn.pending.items[0..rest], conn.pending.items[end + 1 ..]);
                conn.pending.shrinkRetainingCapacity(rest);
                return line;
            }
            if (conn.ended) {
                why.* = "closed";
                return null;
            }
            const left = timeout_ms - start.untilNow(ctx.io, .awake).toMilliseconds();
            if (left <= 0) {
                why.* = "timeout";
                return null;
            }
            var buffer: [64 * 1024]u8 = undefined;
            const n = try conn.read_some(ctx, &buffer, left) orelse {
                why.* = "timeout";
                return null;
            };
            if (n == 0) {
                conn.ended = true;
                continue;
            }
            if (conn.pending.items.len + n > LINE_BYTES_MAX) return ctx.die(
                "recv: the line is too long",
                .{},
            );
            try conn.pending.appendSlice(ctx.arena, buffer[0..n]);
        }
        why.* = "timeout";
        return null;
    }

    /// The bytes read, 0 at the end, or null when none came in left_ms. A Windows pipe read
    /// waits without a timeout.
    fn read_some(conn: *Conn, ctx: *Ctx, buffer: []u8, left_ms: i64) Fatal!?usize {
        if (builtin.os.tag == .windows) {
            var vecs = [1][]u8{buffer};
            return conn.handle.readStreaming(ctx.io, &vecs) catch |err| switch (err) {
                error.EndOfStream => 0,
                else => return ctx.die("recv: {t}", .{err}),
            };
        }
        var poll_fd = [1]std.posix.pollfd{.{
            .fd = conn.handle,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        const wait_ms: i32 = @intCast(@min(left_ms, std.math.maxInt(i32)));
        const ready = std.posix.poll(&poll_fd, wait_ms) catch |err| return ctx.die(
            "recv: {t}",
            .{err},
        );
        if (ready == 0) return null;
        const n = std.c.read(conn.handle, buffer.ptr, buffer.len);
        if (n < 0) {
            return switch (std.posix.errno(n)) {
                .INTR, .AGAIN => null,
                .CONNRESET => 0,
                else => |e| ctx.die("recv: {t}", .{e}),
            };
        }
        return @intCast(n);
    }
};

const Shell = enum { powershell, bash };

/// The wire client of the wire smoke: the connection and what the turn showed so far.
const Wire = struct {
    ctx: *Ctx,
    conn: Conn,
    id: i64 = 0,
    shell: ?Shell,
    marker: []const u8,
    answer: []const u8,
    tool: bool = false,
    answered: bool = false,
    completed: bool = false,

    fn send(wire: *Wire, message: []const u8) Fatal!void {
        try wire.conn.send(wire.ctx, message);
    }

    fn receive(wire: *Wire) Fatal!json.Value {
        const ctx = wire.ctx;
        var problem: []const u8 = "nil";
        const line = try wire.conn.recv(ctx, READY_MS, &problem) orelse
            return ctx.die("wire receive: {s}", .{problem});
        const message = decode(ctx.arena, line) orelse return ctx.die("not JSON: {s}", .{line});
        const method = string_of(field(message, "method")) orelse "";
        if (std.mem.eql(u8, method, "request/approval") and wire.shell == .powershell) {
            const card = string_of(field(field(message, "params"), "message")) orelse "";
            const known = std.mem.eql(u8, card, "Write-Output PS-SMOKE-7") or
                std.mem.eql(u8, card, "cmd.exe /d /c exit 7; exit $LASTEXITCODE");
            try ctx.expect(known, "unexpected approval: {s}", .{line});
            try ctx.out.print("{s}\n", .{line});
            try wire.send(try ctx.arena.print(
                "{{\"id\":{f},\"result\":{{\"decision\":\"once\"}},\"jsonrpc\":\"2.0\"}}",
                .{json.fmt(field(message, "id") orelse .null, .{})},
            ));
        } else if (std.mem.eql(u8, method, "event")) {
            const event = field(message, "params");
            const kind = string_of(field(event, "type")) orelse "";
            const data = field(event, "data");
            const item_completed = std.mem.eql(u8, kind, "item.completed");
            const turn_completed = std.mem.eql(u8, kind, "turn.completed");
            if (item_completed and string_is(field(data, "kind"), "tool_call") and
                string_is(field(field(data, "data"), "tool"), "codemode"))
            {
                const output = string_of(field(field(data, "data"), "output")) orelse "";
                const first = output[0 .. std.mem.findScalar(u8, output, '\n') orelse output.len];
                wire.tool = string_is(field(data, "status"), "completed") and first.len > 0 and
                    std.mem.eql(u8, first, wire.marker);
            }
            if (item_completed or turn_completed) try ctx.out.print("{s}\n", .{line});
            if (item_completed and string_is(field(data, "kind"), "agent_message") and
                string_is(field(field(data, "data"), "text"), wire.answer)) wire.answered = true;
            if (turn_completed) {
                try ctx.expect(
                    string_is(field(data, "status"), "completed"),
                    "turn failed: {s}",
                    .{line},
                );
                wire.completed = true;
            }
        }
        return message;
    }

    fn call(wire: *Wire, method: []const u8, params: []const u8) Fatal!json.Value {
        const ctx = wire.ctx;
        wire.id += 1;
        try wire.send(try ctx.arena.print(
            "{{\"id\":{d},\"method\":\"{s}\",\"params\":{s},\"jsonrpc\":\"2.0\"}}",
            .{ wire.id, method, params },
        ));
        for (0..MESSAGES_MAX) |_| {
            const reply = try wire.receive();
            const id = field(reply, "id") orelse continue;
            if (id != .integer or id.integer != wire.id) continue;
            if (field(reply, "result")) |result| return result;
            const shown = field(reply, "error") orelse reply;
            return ctx.die("{s}: {f}", .{ method, json.fmt(shown, .{}) });
        }
        return ctx.die("{s}: no reply", .{method});
    }

    fn initialize(wire: *Wire) Fatal!void {
        const params = "{\"protocol_version\":1," ++
            "\"client_info\":{\"name\":\"smoke\",\"version\":\"0\"}}";
        _ = try wire.call("initialize", params);
        try wire.send("{\"method\":\"initialized\",\"jsonrpc\":\"2.0\"}");
    }
};

const POWERSHELL_CODE =
    \\local r = tools.powershell({command="Write-Output PS-SMOKE-7"},{structured=true})
    \\assert(r.exit == 0 and r.text:find("PS-SMOKE-7",1,true), r.text)
    \\text("PS-SMOKE-7")
    \\text("PowerShell success exit " .. r.exit)
    \\local bad = tools.powershell({command="cmd.exe /d /c exit 7; exit $LASTEXITCODE"},
    \\  {structured=true,expect="fail"})
    \\assert(bad.exit == 7, bad.text)
    \\text("PowerShell native exit " .. bad.exit)
    \\
;
const BASH_CODE =
    \\local r = tools.bash({command="echo BASH-SMOKE-7"},{structured=true})
    \\assert(r.exit == 0 and r.text:find("BASH-SMOKE-7",1,true), r.text)
    \\text("BASH-SMOKE-7")
    \\text("Git Bash exit " .. r.exit)
    \\
;

/// The wire environment of the host and the fake provider.
const WireEnv = struct {
    names: std.ArrayList([]const u8) = .empty,
    values: std.ArrayList([]const u8) = .empty,

    fn put(
        env: *WireEnv,
        arena: Allocator,
        name: []const u8,
        value: []const u8,
    ) error{OutOfMemory}!void {
        for (env.names.items, 0..) |known, i| {
            if (std.mem.eql(u8, known, name)) {
                env.values.items[i] = value;
                return;
            }
        }
        try env.names.append(arena, name);
        try env.values.append(arena, value);
    }
};

fn wire_spawn(
    ctx: *Ctx,
    env: *const WireEnv,
    argv: []const []const u8,
    project: []const u8,
    logs: []const u8,
) Fatal!*Spawned {
    if (builtin.os.tag == .windows) {
        const map = try ctx.arena.create(std.process.Environ.Map);
        map.* = try ctx.environ.clone(ctx.arena);
        for (env.names.items, env.values.items) |name, value| try map.put(name, value);
        return spawn_logged(ctx, argv, project, logs, map);
    }
    var cmd: std.ArrayList([]const u8) = .empty;
    try cmd.appendSlice(ctx.arena, &.{ "/usr/bin/env", "-i", "PATH=" ++ PATH });
    for (env.names.items, env.values.items) |name, value| {
        try cmd.append(ctx.arena, try ctx.arena.print("{s}={s}", .{ name, value }));
    }
    try cmd.appendSlice(ctx.arena, argv);
    return spawn_logged(ctx, cmd.items, project, logs, null);
}

fn is_drive_path(path: []const u8) bool {
    return path.len >= 3 and std.ascii.isAlphabetic(path[0]) and path[1] == ':' and
        (path[2] == '/' or path[2] == '\\');
}

/// `/tmp/yh.` and 8 letters or digits.
fn wire_root_name(root: []const u8) bool {
    const prefix = "/tmp/yh.";
    if (root.len != prefix.len + 8 or !std.mem.startsWith(u8, root, prefix)) return false;
    for (root[prefix.len..]) |c| {
        if (!std.ascii.isAlphanumeric(c)) return false;
    }
    return true;
}

fn wire_smoke(ctx: *Ctx, linux_wire: bool) Fatal!u8 {
    const arena = ctx.arena;
    const windows = builtin.os.tag == .windows;
    const root = ctx.environ.get("YMIR_SMOKE_ROOT") orelse return ctx.die(
        "set YMIR_SMOKE_ROOT to a fresh folder",
        .{},
    );
    if (windows) {
        try ctx.expect(is_drive_path(root), "YMIR_SMOKE_ROOT must be absolute", .{});
        try ctx.expect(!exists(ctx, root), "YMIR_SMOKE_ROOT must not exist", .{});
    } else {
        try ctx.expect(wire_root_name(root), "refuse YMIR_SMOKE_ROOT: {s}", .{root});
        try safe_check(ctx, root, null, &.{});
        const made = try run(ctx, &.{ "/bin/mkdir", "-m", "700", root }, null, 10);
        try ctx.expect(made.ok(), "refuse existing or unavailable wire smoke root: {s}", .{root});
    }
    const home = try ctx.join(&.{ root, "home" });
    const temp = try ctx.join(&.{ root, "tmp" });
    const state = try ctx.join(&.{ root, "state" });
    const project = try ctx.join(&.{ root, "project" });
    for ([_][]const u8{ home, temp, state, project }) |dir| {
        Io.Dir.cwd().createDirPath(ctx.io, dir) catch |err| return fs_failure(ctx, dir, err);
    }
    var env: WireEnv = .{};
    for ([_][2][]const u8{
        .{ "HOME", home },            .{ "USERPROFILE", home },     .{ "LOCALAPPDATA", home },
        .{ "APPDATA", home },         .{ "TEMP", temp },            .{ "TMP", temp },
        .{ "TMPDIR", temp },          .{ "YMIR_STATE_DIR", state }, .{ "YMIR_PROC_OWNER", "" },
        .{ "YMIR_PROC_HARNESS", "" },
    }) |pair| try env.put(arena, pair[0], pair[1]);
    const answer = "WINDOWS-SMOKE-ANSWER";
    var code: []const u8 = "text(\"WIN-SMOKE-\" .. (6 * 7))";
    var marker: []const u8 = "WIN-SMOKE-42";
    const shell_name: ?[]const u8 = if (windows) ctx.environ.get("YMIR_SMOKE_SHELL") else null;
    var shell: ?Shell = null;
    if (shell_name) |name| {
        shell = std.meta.stringToEnum(Shell, name) orelse
            return ctx.die("YMIR_SMOKE_SHELL must be powershell or bash", .{});
        // The VM has no OS sandbox. Keep this setting in the smoke's private state only.
        try write_file(ctx, try ctx.join(&.{ state, "settings.json" }), "{\"sandbox\":\"off\"}");
    }
    if (shell) |s| switch (s) {
        .powershell => {
            marker = "PS-SMOKE-7";
            code = POWERSHELL_CODE;
        },
        .bash => {
            marker = "BASH-SMOKE-7";
            code = BASH_CODE;
        },
    };
    const fake = try wire_spawn(ctx, &env, &.{
        ctx.bin,      "fake-provider", "--tool", code,   "--tool-name", "codemode",
        "--tool-arg", "code",          "--text", answer,
    }, project, root);
    var wire: ?*Wire = null;
    const result = wire_checks(ctx, &env, fake, &wire, .{
        .state = state,
        .project = project,
        .root = root,
        .linux_wire = linux_wire,
        .shell = shell,
        .marker = marker,
        .answer = answer,
    });
    if (wire) |w| w.conn.close(ctx);
    for (ctx.handles.items) |h| h.kill(ctx.io);
    result catch |err| switch (err) {
        error.Fatal => {
            try ctx.out.print("FAIL {s} wire smoke: {s}\n", .{
                if (windows) "Windows" else "Linux", ctx.message,
            });
            return 1;
        },
        else => |rest| return rest,
    };
    return 0;
}

const WireSetup = struct {
    state: []const u8,
    project: []const u8,
    root: []const u8,
    linux_wire: bool,
    shell: ?Shell,
    marker: []const u8,
    answer: []const u8,
};

fn wire_checks(
    ctx: *Ctx,
    env: *WireEnv,
    fake: *Spawned,
    wire_out: *?*Wire,
    setup: WireSetup,
) Fatal!void {
    const arena = ctx.arena;
    const ready_line = try read_line(ctx, fake, READY_MS) orelse "";
    const url = loopback_url(ready_line) orelse
        return ctx.die("fake provider readiness: {s}", .{try read_or_empty(ctx, fake.stderr)});
    try env.put(arena, "YMIR_PROVIDER_FAKE_URL", url);
    try env.put(arena, "YMIR_PROVIDER_FAKE_MODELS", "m");
    try env.put(arena, "YMIR_MODEL", "fake/m");
    try env.put(arena, "YMIR_TOOLS", "codemode");
    try env.put(arena, "YMIR_PROC_HARNESS", try arena.print("{d}", .{fake.child.id.?}));
    const host = try wire_spawn(ctx, env, &.{
        ctx.bin, "--host", "--state", setup.state, "--project", setup.project,
    }, setup.project, setup.root);
    const ready = try read_line(ctx, host, READY_MS);
    const prefix = if (builtin.os.tag == .windows) "ready pipe:" else "ready unix:";
    const endpoint: ?[]const u8 = if (ready) |line|
        (if (std.mem.startsWith(
            u8,
            line,
            prefix,
        ) and line.len > prefix.len) line[prefix.len..] else null)
    else
        null;
    if (endpoint == null) {
        return ctx.die(
            "host readiness: {s} {s}",
            .{ ready orelse "nil", try read_or_empty(ctx, host.stderr) },
        );
    }
    if (setup.linux_wire) {
        const expected = try ctx.join(&.{ setup.state, "run", "host", "server.sock" });
        try ctx.expect(
            std.mem.eql(u8, endpoint.?, expected),
            "refuse host socket: {s}",
            .{endpoint.?},
        );
    }
    try ctx.out.print("{s}\n", .{ready.?});
    const wire = try arena.create(Wire);
    wire.* = .{
        .ctx = ctx,
        .conn = try Conn.connect(ctx, endpoint.?),
        .shell = setup.shell,
        .marker = setup.marker,
        .answer = setup.answer,
    };
    wire_out.* = wire;
    try wire.initialize();
    const created = field(try wire.call("session/create", try arena.print(
        "{{\"root\":{f}}}",
        .{json.fmt(setup.project, .{})},
    )), "session");
    const session = string_of(field(created, "id")) orelse string_of(created) orelse "";
    try ctx.expect(session.len > 0, "no session id", .{});
    try ctx.out.print("ok   wire session {s}\n", .{session});
    const session_json = try arena.print("{f}", .{json.fmt(session, .{})});
    _ = try wire.call(
        "session/subscribe",
        try arena.print("{{\"session\":{s},\"after_seq\":0}}", .{session_json}),
    );
    _ = try wire.call("turn/start", try arena.print(
        "{{\"session\":{s},\"input\":{{\"text\":\"Run the smoke tool and answer.\"}}}}",
        .{session_json},
    ));
    for (0..MESSAGES_MAX) |_| {
        if (wire.completed) break;
        _ = try wire.receive();
    }
    try ctx.expect(wire.completed, "no completed turn", .{});
    try ctx.expect(wire.tool, "no codemode result {s}", .{setup.marker});
    try ctx.expect(wire.answered, "no assistant answer {s}", .{setup.answer});
    try ctx.out.print("ok   codemode {s}; answer {s}\n", .{ setup.marker, setup.answer });
    wire.conn.close(ctx);
    wire_out.* = null;
    wire.conn = try Conn.connect(ctx, endpoint.?);
    wire_out.* = wire;
    try wire.initialize();
    try ctx.out.print("ok   wire reconnect\n", .{});
    fake.kill(ctx.io);
    const end = try wait_spawned(ctx, host, READY_MS);
    switch (end) {
        .exited => |code| if (code != 0) {
            return ctx.die("host stop: {d} {s}", .{ code, try read_or_empty(ctx, host.stderr) });
        },
        .other => |why| return ctx.die(
            "host stop: {s} {s}",
            .{ why, try read_or_empty(ctx, host.stderr) },
        ),
    }
    try ctx.out.print("ok   host exit 0\n", .{});
}

/// The URL of `listening on http://127.0.0.1:PORT/v1`, or null.
fn loopback_url(line: []const u8) ?[]const u8 {
    const prefix = "listening on ";
    const head_text = "http://127.0.0.1:";
    if (!std.mem.startsWith(u8, line, prefix)) return null;
    const url = line[prefix.len..];
    if (!std.mem.startsWith(u8, url, head_text) or !std.mem.endsWith(u8, url, "/v1")) return null;
    if (url.len <= head_text.len + "/v1".len) return null;
    const digits = url[head_text.len .. url.len - "/v1".len];
    if (!all_digits(digits)) return null;
    return url;
}

// ---- tests ----

const testing = std.testing;

/// The smoke run with this YMIR_SMOKE_ROOT and a missing server: the exit code and stdout.
fn run_refused(
    arena: Allocator,
    wanted: []const u8,
    missing: []const u8,
) !struct { u8, []const u8 } {
    var environ: std.process.Environ.Map = .init(arena);
    try environ.put("YMIR_SMOKE_ROOT", wanted);
    var out_writer: Io.Writer.Allocating = .init(arena);
    var err_writer: Io.Writer.Allocating = .init(arena);
    var ctx: Ctx = .{
        .arena = arena,
        .gpa = testing.allocator,
        .io = testing.io,
        .out = .{ .out = &out_writer.writer, .err = &err_writer.writer },
        .environ = &environ,
        .cwd = "/",
    };
    const code = try smoke(&ctx, missing, null, null);
    return .{ code, out_writer.written() };
}

test "smoke: refuse a YMIR_SMOKE_ROOT outside the private names and a fixture without git init" {
    // no reference test: build tool moved from tools/smoke.lua (tools/smoke_root_test.lua);
    // proof: smoke-lua.txt vs smoke-zig.txt
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base = try safe_root.create(arena, testing.io, null);
    defer Io.Dir.cwd().deleteTree(testing.io, base) catch {};
    const fixture = try safe_root.create(arena, testing.io, null);
    defer Io.Dir.cwd().deleteTree(testing.io, fixture) catch {};
    const candidate = try common.join(arena, &.{ fixture, "must-not-create-root" });
    const missing = try common.join(arena, &.{ base, "no-server" });
    const marker = try common.join(arena, &.{ fixture, ".git" });
    const sentinel = "foreign Git marker\n";
    try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = marker, .data = sentinel });

    const summary = "smoke: 0 passed, 1 failed, 0 skipped\n";
    const refused_code, const refused = try run_refused(arena, candidate, missing);
    try testing.expectEqual(1, refused_code);
    try testing.expectEqualStrings(
        try arena.print("FAIL setup: refuse YMIR_SMOKE_ROOT: {s}\n{s}", .{ candidate, summary }),
        refused,
    );
    try testing.expect(!common.exists(testing.io, .cwd(), candidate));

    const fixture_code, const no_git = try run_refused(arena, fixture, missing);
    try testing.expectEqual(1, fixture_code);
    try testing.expectEqualStrings(try arena.print(
        "FAIL setup: safe-root: {s}: the fixture project needs its own git init\n{s}",
        .{ fixture, summary },
    ), no_git);
    const kept = try Io.Dir.cwd().readFileAlloc(testing.io, marker, arena, .limited(64));
    try testing.expectEqualStrings(sentinel, kept);
    try testing.expect(
        !common.exists(testing.io, .cwd(), try common.join(arena, &.{ base, ".ymir" })),
    );
}

test "smoke: the root names, the version line and the loopback URL" {
    // no reference test: build tool moved from tools/smoke.lua;
    // proof: smoke-lua.txt vs smoke-zig.txt
    try testing.expectEqualStrings("yh.Ab12Cd34", root_name("/tmp/yh.Ab12Cd34").?);
    try testing.expectEqualStrings("yh.Ab12Cd34", root_name("/private/tmp/yh.Ab12Cd34").?);
    try testing.expectEqualStrings("yr_0123456789abcdef", root_name("/tmp/yr_0123456789abcdef").?);
    try testing.expectEqual(null, root_name("/tmp/yr_0123"));
    try testing.expectEqual(null, root_name("/tmp/yh.Ab12Cd3!"));
    try testing.expectEqual(null, root_name("/var/yh.Ab12Cd34"));
    try testing.expect(wire_root_name("/tmp/yh.Ab12Cd34"));
    try testing.expect(!wire_root_name("/private/tmp/yh.Ab12Cd34"));
    try testing.expect(version_line("ymir-server 0.1.0 build abc\n"));
    try testing.expect(!version_line("ymir-server 0.1.0 build abc"));
    try testing.expect(!version_line("ymir-server 0.1 x build abc\n"));
    try testing.expectEqualStrings(
        "http://127.0.0.1:61732/v1",
        loopback_url("listening on http://127.0.0.1:61732/v1").?,
    );
    try testing.expectEqual(null, loopback_url("listening on http://127.0.0.1:/v1"));
    try testing.expectEqualStrings("61732", match_word("ready unix:61732", "ready unix:").?);
    try testing.expectEqual(null, match_word("ready unix:a b", "ready unix:"));
}
