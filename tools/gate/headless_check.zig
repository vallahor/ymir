//! The headless check: the GUI's headless scripts (ui/gui/testdata/headless) on the ymir
//! binary. `zig build headless -Dgui` builds this program for the host and runs it from the
//! repository root:
//!
//!   headless_check GUI [--mode debug|safe|fast|small] [--jobs N] [--times FILE]
//!       [--budget-ms N] [SCRIPT...]
//!
//! GUI is the ymir binary. With no SCRIPT the check runs every script of the folder and its
//! subfolders but lib/ (shared defs), less the ones in SKIP; a SCRIPT is a name (`ask`,
//! `p246_matrix/stop`) or a path, and a named script runs even when SKIP lists it. Each script
//! runs as `GUI --headless SCRIPT` with a clean environment (`env -i`), a private HOME and state
//! folder under a short root in /tmp, its own working folder (shots go there), a timeout and a
//! low priority (`nice`), at most N at once (`--jobs N`, default JOBS_DEFAULT); a script in
//! SERIAL runs alone. Each script's lines wait in a buffer and print in script order, so the
//! output does not depend on N. The run makes its root (it must not exist
//! yet) and deletes only its validated root. Real mode uses a fresh root in /tmp and refuses
//! YMIR_HEADLESS_ROOT. A fixture run can name a new direct child of /tmp with that variable.
//! A script with a fixture builder (headless_fixture.zig) starts in its BASE/launch with
//! `--fixture BASE/fixture.jsonl`.
//!
//! YMIR_VIEW_COMPARE=1 compares retained views with immediate output and reports totals.
//! YMIR_HEADLESS_OFFLINE=1 runs macOS fixtures with IP denied and UNIX sockets in the test root.
//!
//! SKIP: one line per script, `NAME: YYYY-MM-DD CLASS: reason`; `#` lines are comments. CLASS is
//! one of `script-timing`, `real-resource`, `product-defect`, `load`. Lines older than 14 days
//! are listed in the summary.
//!
//! YMIR_HEADLESS_REAL=1: only the scripts whose first line is `# real ARGS` run, one at a time,
//! on the real host with `ymir-server fake-provider ARGS` as model fake/m. The server is next to
//! GUI (or YMIR_SERVER). Without it, those scripts are skipped.
//!
//! Prints `ok   NAME (T.TTs)`, `FAIL NAME (T.TTs): reason` with the last lines of the app's
//! output, `skip NAME: reason`, `headless: P passed, F failed, S skipped`, timing totals with the
//! slowest scripts, and any SKIP lines older than 14 days. A script whose GUI stderr contains a
//! SafeAllocator leak or whose duration exceeds the per-script budget fails. Exit 0 when no
//! script failed, 1 when one failed, 2 on a usage error.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const json = std.json;
const common = @import("common.zig");
const fixture = @import("headless_fixture.zig");
const safe_root = @import("safe_root");
const state_db = @import("state_db");

const USAGE = "usage: headless_check GUI [--mode debug|safe|fast|small] " ++
    "[--jobs N] [--times FILE] [--budget-ms N] [SCRIPT...]\n";
const FOLDER = "ui/gui/testdata/headless";
const PATH = "/usr/bin:/bin";
const PATH_PARTS_MAX = 256;
const JOBS_DEFAULT = 4;
const JOBS_MAX = 64;
/// The scripts that run with no other script at the same time, with the reason.
const SERIAL = [_]struct { []const u8, []const u8 }{
    .{ "modal_covers", "failed once next to other scripts (subagents fixture timing)" },
    .{ "themes_diff", "failed in gate 147f99b2 with 4 jobs (exit 1)" },
    .{ "sidebar_layout_followup", "timed out in gate 147f99b2 with 4 jobs" },
};
const BuildMode = enum {
    debug,
    safe,
    fast,
    small,
};

const ModeLimits = struct {
    budget_ms: u64,
    timeout_s: u32,
};

/// Measured maximum of a full ReleaseSafe run (189 scripts, 4 jobs, wall 91.4s):
/// `wave1_text_btns` took 8.45s (2nd: `qa2_stop` 5.37s). 45s is ~5.3x that maximum and 15s above
/// RELEASE_BUDGET_MS so a slow script finishes and reports over-budget while a hung script stops
/// in 45s instead of 180s.
const RELEASE_TIMEOUT_S: u32 = 45;
/// Per-script ReleaseSafe/Fast/Small budget (~3.5x the 8.45s measured ReleaseSafe maximum),
/// leaving headroom for shared machine load while failing slow regressions with both numbers.
const RELEASE_BUDGET_MS: u64 = 30_000;
/// Measured maximum of the 10 slowest scripts in Debug (4 jobs, wall 318.3s):
/// `wave1_text_btns` took 113.44s (2nd: `a11y_keys_palette` 92.96s, 3rd: `toasts` 91.65s).
/// 240s is ~2.1x that maximum; 270s is 30s above DEBUG_BUDGET_MS (and >= 180s) so a slow Debug
/// script finishes and reports over-budget while a hung script stops.
const DEBUG_BUDGET_MS: u64 = 240_000;
const DEBUG_TIMEOUT_S: u32 = 270;
const MODE_LIMITS: std.EnumArray(BuildMode, ModeLimits) = .init(.{
    .debug = .{ .budget_ms = DEBUG_BUDGET_MS, .timeout_s = DEBUG_TIMEOUT_S },
    .safe = .{ .budget_ms = RELEASE_BUDGET_MS, .timeout_s = RELEASE_TIMEOUT_S },
    .fast = .{ .budget_ms = RELEASE_BUDGET_MS, .timeout_s = RELEASE_TIMEOUT_S },
    .small = .{ .budget_ms = RELEASE_BUDGET_MS, .timeout_s = RELEASE_TIMEOUT_S },
});
const BUDGET_MS_MAX: u64 = 3_600_000;
const SLOWEST_COUNT: usize = 10;
const SKIP_MAX_AGE_DAYS: i64 = 14;
const SKIP_LINES_MAX: u32 = 4096;
const LEAK_MARKER = "error(SafeAllocator): leaked";
/// A failed `expect-layout` names each fault in one line.
const TAIL_LINES = 160;
const TAIL_BYTES_MAX = 400;
const POLL_MS = 20;
const WAIT_STEP_MS = 10;
const READY_MS = 10_000;
const FIXTURE_TIMEOUT_S = 120;
const LINES_PER_POLL_MAX = 1000;
const SCRIPT_DEPTH_MAX = 4;
const WALK_MAX = 4096;
const HANDLES_MAX = 4096;
const REPLIES_MAX = 16;
const RECV_MS = 1000;
const LINE_BYTES_MAX = 16 << 20;
const READ_CHUNK = 64 * 1024;
const SPACE = " \t\r\n\x0b\x0c";

const Fatal = error{ Fatal, OutOfMemory, WriteFailed };
/// Usage: the message is on stderr; the check exits 2 without its summary.
const BodyError = Fatal || error{Usage};

/// The environment names that a clean child gets from the vars, in this order.
const VAR_NAMES = [_][]const u8{
    "HOME",                   "TMPDIR",                    "YMIR_STATE_DIR",
    "YMIR_PROVIDER_FAKE_URL", "YMIR_PROVIDER_FAKE_MODELS", "YMIR_MODEL",
    "YMIR_HEADLESS_REAL",     "YMIR_HEADLESS_FILES",       "YMIR_VIEW_COMPARE",
    "YMIR_GITHUB_FAKE",
};

/// One script's private root and the variables of its clean children (VAR_NAMES).
const Vars = struct {
    root: []const u8 = "",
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
    /// The bytes of stdout already taken as lines.
    taken: u64 = 0,
    ended: bool = false,

    fn kill(spawned: *Spawned, io: Io) void {
        if (spawned.ended) return;
        spawned.ended = true;
        if (spawned.child.id) |pid| kill_group(pid);
        spawned.child.kill(io);
    }
};

/// The index of a process in Ctx.handles.
const Handle = u32;

/// One script of the run.
const Job = struct {
    name: []const u8,
    file: []const u8,
    /// The fake provider's arguments of a `# real ARGS` script.
    real: ?[]const []const u8,
    has_fixture: bool,
    fixture: ?[]const u8 = null,
    fixture_args: []const []const u8 = &.{},
    session: ?[]const u8 = null,
    project: ?[]const u8 = null,
    socket: []const u8 = "",
    handle: Handle = 0,
    lines: std.ArrayList([]const u8) = .empty,
    started_ms: i64 = 0,
    extra: []const Handle = &.{},
    /// The script's lines until they print in script order.
    out: Io.Writer.Allocating = undefined,
    done: bool = false,
};

const Ctx = struct {
    arena: Allocator,
    gpa: Allocator,
    io: Io,
    out: common.Output,
    environ: *const std.process.Environ.Map,
    cwd: []const u8,
    clock: Io.Timestamp,
    /// Optional fixed elapsed time for finished scripts (null measures wall clock).
    fake_elapsed_ms: ?u64 = null,
    gui: []const u8 = "",
    server: []const u8 = "",
    folder: []const u8 = "",
    harness: []const u8 = "",
    real: bool = false,
    jobs_max: u32 = JOBS_DEFAULT,
    offline: bool = false,
    view_compare: bool = false,
    view_totals: [4]u64 = @splat(0),
    times_path: ?[]const u8 = null,
    budget_ms: u64 = RELEASE_BUDGET_MS,
    timeout_s: u32 = RELEASE_TIMEOUT_S,
    today_day: ?i64 = null,
    run_started_ms: i64 = 0,
    timings: std.ArrayList(Timing) = .empty,
    stale_skips: std.ArrayList(StaleSkip) = .empty,
    message: []const u8 = "",
    passed: u32 = 0,
    failed: u32 = 0,
    skipped: u32 = 0,
    /// Set only after exclusive creation and the first ownership check.
    root: ?[]const u8 = null,
    root_id: []const u8 = "",
    temp: []const u8 = "",
    uid: []const u8 = "",
    system: System = .other,
    offline_profile: ?[]const u8 = null,
    handles: std.ArrayList(Spawned) = .empty,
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

    fn skip(ctx: *Ctx, name: []const u8, why: []const u8) Fatal!void {
        ctx.skipped += 1;
        try ctx.out.print("skip {s}: {s}\n", .{ name, why });
    }

    fn fail(ctx: *Ctx, name: []const u8, why: []const u8) Fatal!void {
        ctx.failed += 1;
        try ctx.out.print("FAIL {s}: {s}\n", .{ name, why });
    }

    fn now_ms(ctx: *Ctx) i64 {
        return ctx.clock.untilNow(ctx.io, .awake).toMilliseconds();
    }

    fn env_is(ctx: *Ctx, name: []const u8, value: []const u8) bool {
        const set = ctx.environ.get(name) orelse return false;
        return std.mem.eql(u8, set, value);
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
    const cli = parse_cli(args) catch {
        try out.print_err("{s}", .{USAGE});
        return 2;
    };
    if (builtin.os.tag == .windows) {
        try out.print_err("headless: the check needs a POSIX host\n", .{});
        return 2;
    }
    ignore_sigpipe();
    var ctx: Ctx = .{
        .arena = arena,
        .gpa = init.gpa,
        .io = io,
        .out = out,
        .environ = init.environ_map,
        .cwd = try std.process.currentPathAlloc(io, arena),
        .clock = .now(io, .awake),
        .jobs_max = cli.jobs_max,
        .times_path = cli.times_path,
        .budget_ms = cli.budget_ms,
        .timeout_s = cli.timeout_s,
    };
    return check(&ctx, cli.gui, cli.scripts) catch |err| switch (err) {
        error.Fatal => {
            try out.print_err("error: {s}\n", .{ctx.message});
            return 1;
        },
        else => |rest| return rest,
    };
}

const CliArgs = struct {
    gui: []const u8,
    jobs_max: u32 = JOBS_DEFAULT,
    times_path: ?[]const u8 = null,
    mode: BuildMode = .safe,
    budget_ms: u64 = RELEASE_BUDGET_MS,
    timeout_s: u32 = RELEASE_TIMEOUT_S,
    scripts: []const []const u8 = &.{},
};

const CliFlag = enum {
    @"--mode",
    @"--jobs",
    @"--times",
    @"--budget-ms",
};

fn parse_cli(args: []const []const u8) error{Usage}!CliArgs {
    if (args.len < 2) return error.Usage;
    var cli: CliArgs = .{ .gui = args[1] };
    var budget_override: ?u64 = null;
    var rest = args[2..];
    while (rest.len > 0) {
        const arg = rest[0];
        if (!std.mem.startsWith(u8, arg, "--")) break;
        const flag = std.meta.stringToEnum(CliFlag, arg) orelse return error.Usage;
        if (rest.len < 2) return error.Usage;
        const val = rest[1];
        switch (flag) {
            .@"--mode" => {
                cli.mode = std.meta.stringToEnum(BuildMode, val) orelse return error.Usage;
            },
            .@"--jobs" => {
                const n = std.fmt.parseInt(u32, val, 10) catch return error.Usage;
                if (n < 1 or n > JOBS_MAX) return error.Usage;
                cli.jobs_max = n;
            },
            .@"--times" => {
                if (val.len == 0) return error.Usage;
                cli.times_path = val;
            },
            .@"--budget-ms" => {
                const n = std.fmt.parseInt(u64, val, 10) catch return error.Usage;
                if (n < 1 or n > BUDGET_MS_MAX) return error.Usage;
                budget_override = n;
            },
        }
        rest = rest[2..];
    }
    const limits = MODE_LIMITS.get(cli.mode);
    cli.budget_ms = budget_override orelse limits.budget_ms;
    cli.timeout_s = limits.timeout_s;
    cli.scripts = rest;
    return cli;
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

/// The whole run; the exit code.
fn check(ctx: *Ctx, gui: []const u8, scripts: []const []const u8) Fatal!u8 {
    ctx.gui = try absolute(ctx, gui);
    if (!exists(ctx, ctx.gui)) {
        try ctx.out.print_err("headless: no ymir at {s}\n", .{ctx.gui});
        return 2;
    }
    ctx.folder = try absolute(ctx, FOLDER);
    ctx.view_compare = ctx.env_is("YMIR_VIEW_COMPARE", "1");
    ctx.real = ctx.env_is("YMIR_HEADLESS_REAL", "1");
    ctx.offline = ctx.env_is("YMIR_HEADLESS_OFFLINE", "1");
    const server = ctx.environ.get("YMIR_SERVER") orelse
        try ctx.join(&.{ common.dir_name(ctx.gui), "ymir-server" });
    ctx.server = try absolute(ctx, server);
    ctx.harness = try ctx.arena.print("{d}", .{std.c.getpid()});

    var usage = false;
    body(ctx, scripts) catch |err| switch (err) {
        error.Fatal => try ctx.fail("setup", ctx.message),
        error.Usage => usage = true,
        else => |rest| return rest,
    };
    for (ctx.handles.items) |*h| h.kill(ctx.io);
    if (ctx.root) |root| {
        // Refuse a replacement even at the same physical path.
        try check_root(ctx);
        Io.Dir.cwd().deleteTree(ctx.io, root) catch |err| return ctx.die(
            "{s}: {t}",
            .{ root, err },
        );
    }
    if (usage) return 2;
    if (ctx.view_compare) {
        const t = ctx.view_totals;
        try ctx.out.print("views: {d} builds, {d} replays, {d} compares, {d} mismatches\n", .{
            t[0], t[1], t[2], t[3],
        });
    }
    try ctx.out.print("headless: {d} passed, {d} failed, {d} skipped\n", .{
        ctx.passed, ctx.failed, ctx.skipped,
    });
    try write_timing_summary(ctx);
    try write_stale_skips(ctx);
    if (ctx.times_path) |path| try write_times_file(ctx, path);
    return if (ctx.failed == 0) 0 else 1;
}

/// An absolute path with no `.` or `..` parts.
fn absolute(ctx: *Ctx, path: []const u8) Fatal![]const u8 {
    const drive = path.len >= 2 and std.ascii.isAlphabetic(path[0]) and path[1] == ':';
    const full = if ((path.len > 0 and path[0] == '/') or drive)
        path
    else
        try ctx.join(&.{ ctx.cwd, path });
    var parts: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, full, '/');
    while (it.next()) |part| {
        if (parts.items.len >= PATH_PARTS_MAX) {
            return ctx.die("headless: a path has too many parts: {s}", .{full});
        }
        if (std.mem.eql(u8, part, "..")) {
            _ = parts.pop();
        } else if (!std.mem.eql(u8, part, ".")) {
            try parts.append(ctx.arena, part);
        }
    }
    const joined = try std.mem.join(ctx.arena, "/", parts.items);
    if (full.len > 0 and full[0] == '/') return std.mem.concat(ctx.arena, u8, &.{ "/", joined });
    return joined;
}

// ---- files and processes ----

fn kill_group(pid: std.process.Child.Id) void {
    std.posix.kill(-pid, .KILL) catch |err| switch (err) {
        error.ProcessNotFound => {},
        else => std.log.warn("kill {d}: {t}", .{ pid, err }),
    };
}

fn exists(ctx: *Ctx, path: []const u8) bool {
    return common.exists(ctx.io, .cwd(), path);
}

fn is_dir(ctx: *Ctx, path: []const u8) bool {
    const stat = Io.Dir.cwd().statFile(ctx.io, path, .{}) catch return false;
    return stat.kind == .directory;
}

fn read_or_empty(ctx: *Ctx, path: []const u8) Fatal![]const u8 {
    return try common.read_or_null(ctx.arena, ctx.io, .cwd(), path) orelse "";
}

fn write_file(ctx: *Ctx, path: []const u8, data: []const u8) Fatal!void {
    Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = path, .data = data }) catch |err|
        return ctx.die("{s}: {t}", .{ path, err });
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

fn run(ctx: *Ctx, argv: []const []const u8, cwd: ?[]const u8, seconds: u32) Fatal!common.RunResult {
    return common.run(ctx.arena, ctx.io, argv, .{ .cwd = cwd, .timeout_seconds = seconds });
}

/// The stderr of a run, or "nil" when the program did not start.
fn stderr_of(r: common.RunResult) []const u8 {
    return if (r.started) r.stderr else "nil";
}

/// The one output line of a run that succeeded.
fn line_of(ctx: *Ctx, r: common.RunResult) Fatal![]const u8 {
    try ctx.expect(r.ok(), "missing or incomplete output: {s}", .{stderr_of(r)});
    const text = r.stdout;
    const one = text.len >= 2 and text[text.len - 1] == '\n' and
        std.mem.findAny(u8, text[0 .. text.len - 1], "\r\n") == null;
    try ctx.expect(one, "expected one output line", .{});
    return text[0 .. text.len - 1];
}

fn physical(ctx: *Ctx, dir: []const u8) Fatal![]const u8 {
    return line_of(ctx, try run(ctx, &.{ "/bin/pwd", "-P" }, dir, 10));
}

fn system_line(ctx: *Ctx, argv: []const []const u8) Fatal![]const u8 {
    const prefix = [_][]const u8{ "/usr/bin/env", "-i", "PATH=" ++ PATH };
    const full = try std.mem.concat(ctx.arena, []const u8, &.{ &prefix, argv });
    return line_of(ctx, try run(ctx, full, null, 10));
}

fn outside_checkout(ctx: *Ctx, start: []const u8) Fatal!void {
    const checkout = try physical(ctx, ctx.cwd);
    var dir = start;
    for (0..PATH_PARTS_MAX) |_| {
        try ctx.expect(
            !std.ascii.eqlIgnoreCase(dir, checkout),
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

/// The device, inode, owner and mode of a private directory right under the temp folder.
fn private_id(ctx: *Ctx, dir: []const u8) Fatal![]const u8 {
    const placed = std.mem.eql(u8, common.dir_name(dir), ctx.temp) and
        std.mem.eql(u8, try physical(ctx, dir), dir);
    try ctx.expect(placed, "refuse root escape: {s}", .{dir});
    try outside_checkout(ctx, dir);
    const stat: []const []const u8 = switch (ctx.system) {
        .darwin => &.{ "/usr/bin/stat", "-f", "%d:%i:%u:%Lp", dir },
        .other => &.{ "/usr/bin/stat", "-c", "%d:%i:%u:%a", dir },
    };
    const id = try system_line(ctx, stat);
    var fields = std.mem.splitScalar(u8, id, ':');
    var parts: [4][]const u8 = @splat("");
    var count: usize = 0;
    while (fields.next()) |part| : (count += 1) {
        if (count >= parts.len) break;
        parts[count] = part;
    }
    var digits = count == 4 and fields.next() == null;
    for (parts) |part| digits = digits and part.len > 0 and all_digits(part);
    const private = digits and std.mem.eql(u8, parts[2], ctx.uid) and
        std.mem.eql(u8, parts[3], "700");
    try ctx.expect(private, "refuse non-private headless root: {s}", .{dir});
    return id;
}

fn all_digits(text: []const u8) bool {
    for (text) |c| {
        if (!std.ascii.isDigit(c)) return false;
    }
    return true;
}

fn check_root(ctx: *Ctx) Fatal!void {
    const root = ctx.root.?;
    try safe_check(ctx, root, null, &.{});
    const same = std.mem.eql(u8, try private_id(ctx, root), ctx.root_id);
    try ctx.expect(same, "refuse changed headless root: {s}", .{root});
}

fn identify(ctx: *Ctx, made: []const u8) Fatal!void {
    ctx.uid = try system_line(ctx, &.{ "/usr/bin/id", "-u" });
    const system = try system_line(ctx, &.{ "/usr/bin/uname", "-s" });
    ctx.system = if (std.mem.eql(u8, system, "Darwin")) .darwin else .other;
    ctx.root_id = try private_id(ctx, made);
    ctx.root = made;
    if (ctx.real) try ctx.out.print("private root: {s}\n", .{made});
}

fn real_tmp(ctx: *Ctx) Fatal![]const u8 {
    const temp = try physical(ctx, "/tmp");
    const real = std.mem.eql(u8, temp, "/tmp") or std.mem.eql(u8, temp, "/private/tmp");
    try ctx.expect(real, "refuse redirected /tmp: {s}", .{temp});
    return temp;
}

fn make_root(ctx: *Ctx) Fatal!void {
    const wanted = ctx.environ.get("YMIR_HEADLESS_ROOT") orelse {
        var made: []const u8 = undefined;
        if (ctx.real) {
            ctx.temp = try real_tmp(ctx);
            const created = try system_line(ctx, &.{ "/usr/bin/mktemp", "-d", "/tmp/yh.XXXXXXXX" });
            const name = mktemp_name(created) orelse return ctx.die("assertion failed!", .{});
            made = try ctx.join(&.{ ctx.temp, name });
            try safe_check(ctx, made, null, &.{});
        } else {
            var failure: safe_root.Failure = .{};
            made = safe_root.create(ctx.arena, ctx.io, &failure) catch |err|
                return ctx.die("safe-root: {s}{s}: {s}", .{
                    failure.path, failure.suffix, safe_root.describe(err),
                });
            ctx.temp = common.dir_name(made);
        }
        return identify(ctx, made);
    };
    if (ctx.real) return ctx.die(
        "refuse YMIR_HEADLESS_ROOT in real mode: {s}; unset it to use a fresh root",
        .{wanted},
    );
    ctx.temp = try real_tmp(ctx);
    // A fixture override must name a new direct child, never an existing tree.
    const name = override_name(wanted);
    const placed = name != null and
        std.mem.eql(u8, try physical(ctx, common.dir_name(wanted)), ctx.temp);
    try ctx.expect(placed, "refuse YMIR_HEADLESS_ROOT: {s}", .{wanted});
    const made = try ctx.join(&.{ ctx.temp, name.? });
    try safe_check(ctx, made, null, &.{});
    const r = try run(ctx, &.{ "/bin/mkdir", "-m", "700", made }, null, 10);
    try ctx.expect(r.ok(), "refuse existing or unavailable root: {s}", .{wanted});
    try safe_check(ctx, made, null, &.{});
    return identify(ctx, made);
}

/// The yh.NAME of a mktemp line `/tmp/yh.NAME`, or null.
fn mktemp_name(line: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, line, "/tmp/yh.")) return null;
    const name = line["/tmp/".len..];
    if (name.len == "yh.".len) return null;
    for (name["yh.".len..]) |c| {
        if (!common.is_alnum(c)) return null;
    }
    return name;
}

/// The NAME of `/tmp/NAME` or `/private/tmp/NAME` ([%w_.-]+, not `.` or `..`), or null.
fn override_name(wanted: []const u8) ?[]const u8 {
    const name = if (std.mem.startsWith(u8, wanted, "/tmp/"))
        wanted["/tmp/".len..]
    else if (std.mem.startsWith(u8, wanted, "/private/tmp/"))
        wanted["/private/tmp/".len..]
    else
        return null;
    if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return null;
    for (name) |c| {
        const ok = common.is_word(c) or c == '.' or c == '-';
        if (!ok) return null;
    }
    return name;
}

/// A symlink under a lexical prefix is not containment. Require the exact physical directory.
fn checked_dir(ctx: *Ctx, dir: []const u8) Fatal![]const u8 {
    const root = ctx.root.?;
    const inside = dir.len > root.len and std.mem.startsWith(u8, dir, root) and
        dir[root.len] == '/' and std.mem.eql(u8, try physical(ctx, dir), dir);
    try ctx.expect(inside, "refuse path escape: {s}", .{dir});
    return dir;
}

fn child_dir(ctx: *Ctx, parent: []const u8, name: []const u8) Fatal![]const u8 {
    var valid = name.len > 0;
    for (name) |c| valid = valid and (common.is_word(c) or c == '-');
    try ctx.expect(valid, "invalid directory name", .{});
    const root = ctx.root.?;
    const dir = try ctx.join(&.{ parent, name });
    try safe_check(ctx, root, null, &.{dir});
    if (std.mem.eql(u8, parent, root)) try check_root(ctx) else _ = try checked_dir(ctx, parent);
    const r = try run(ctx, &.{ "/bin/mkdir", "-m", "700", dir }, null, 10);
    try ctx.expect(r.ok(), "refuse existing or unavailable directory: {s}", .{dir});
    return checked_dir(ctx, dir);
}

/// A clean environment: only these variables.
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
    if (ctx.offline_profile) |profile| {
        try cmd.appendSlice(ctx.arena, &.{ "/usr/bin/sandbox-exec", "-p", profile });
    }
    try cmd.appendSlice(ctx.arena, argv);
    return cmd.items;
}

/// Starts argv in `cwd` in its own process group, its output in two new log files in the root.
const Spawn = union(enum) { started: Handle, failed: []const u8 };

fn spawn(ctx: *Ctx, argv: []const []const u8, cwd: []const u8) Fatal!Spawn {
    const io = ctx.io;
    if (ctx.handles.items.len >= HANDLES_MAX) return ctx.die("too many processes", .{});
    const root = ctx.root.?;
    ctx.logs += 1;
    const stdout = try ctx.join(&.{ root, try ctx.arena.print("spawn{d}.stdout", .{ctx.logs}) });
    const stderr = try ctx.join(&.{ root, try ctx.arena.print("spawn{d}.stderr", .{ctx.logs}) });
    const out_file = Io.Dir.cwd().createFile(io, stdout, .{}) catch |err|
        return ctx.die("{s}: {t}", .{ stdout, err });
    defer out_file.close(io);
    const err_file = Io.Dir.cwd().createFile(io, stderr, .{}) catch |err|
        return ctx.die("{s}: {t}", .{ stderr, err });
    defer err_file.close(io);
    const child = std.process.spawn(io, .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .stdin = .ignore,
        .stdout = .{ .file = out_file },
        .stderr = .{ .file = err_file },
        .pgid = 0,
    }) catch |err| return .{ .failed = try ctx.arena.print("{s}: {t}", .{ argv[0], err }) };
    try ctx.handles.append(ctx.arena, .{ .child = child, .stdout = stdout, .stderr = stderr });
    return .{ .started = @intCast(ctx.handles.items.len - 1) };
}

/// Up to max_lines new lines of a process's stdout without their newlines. After the end, a
/// last line without a newline counts too.
fn take_lines(
    ctx: *Ctx,
    handle: Handle,
    max_lines: u32,
    ended: bool,
    lines: *std.ArrayList([]const u8),
    keep_max: ?usize,
) Fatal!void {
    const h = &ctx.handles.items[handle];
    const file = Io.Dir.cwd().openFile(ctx.io, h.stdout, .{}) catch |err|
        return ctx.die("{s}: {t}", .{ h.stdout, err });
    defer file.close(ctx.io);
    var pending: std.ArrayList(u8) = .empty;
    defer pending.deinit(ctx.gpa);
    var taken_lines: u32 = 0;
    var offset = h.taken;
    var buffer: [READ_CHUNK]u8 = undefined;
    while (taken_lines < max_lines) {
        const n = file.readPositionalAll(ctx.io, &buffer, offset) catch |err|
            return ctx.die("{s}: {t}", .{ h.stdout, err });
        if (n == 0) break;
        if (pending.items.len + n > LINE_BYTES_MAX) return ctx.die("{s}: a line is too long", .{
            h.stdout,
        });
        try pending.appendSlice(ctx.gpa, buffer[0..n]);
        offset += n;
        var start: usize = 0;
        while (taken_lines < max_lines) {
            const end = std.mem.findScalarPos(u8, pending.items, start, '\n') orelse break;
            const line = std.mem.trimEnd(u8, pending.items[start..end], "\r");
            try lines.append(ctx.arena, try ctx.arena.dupe(u8, line));
            if (keep_max) |keep| {
                if (lines.items.len > keep) _ = lines.orderedRemove(0);
            }
            h.taken += end + 1 - start;
            start = end + 1;
            taken_lines += 1;
        }
        const rest = pending.items.len - start;
        @memmove(pending.items[0..rest], pending.items[start..]);
        pending.shrinkRetainingCapacity(rest);
    }
    if (ended and taken_lines < max_lines and pending.items.len > 0) {
        const line = std.mem.trimEnd(u8, pending.items, "\r");
        try lines.append(ctx.arena, try ctx.arena.dupe(u8, line));
        h.taken += pending.items.len;
    }
}

/// The next line of a process's stdout; null after timeout_ms.
fn read_line(ctx: *Ctx, handle: Handle, timeout_ms: i64) Fatal!?[]const u8 {
    const start = ctx.now_ms();
    var lines: std.ArrayList([]const u8) = .empty;
    while (true) {
        try take_lines(ctx, handle, 1, false, &lines, null);
        if (lines.items.len > 0) return lines.items[0];
        if (ctx.now_ms() - start >= timeout_ms) return null;
        ctx.io.sleep(.fromMilliseconds(WAIT_STEP_MS), .awake) catch return null;
    }
}

/// A process's end within timeout_ms: its exit code, or why there is none ("timeout").
const WaitEnd = union(enum) { exited: u8, other: []const u8 };

fn wait_spawned(ctx: *Ctx, handle: Handle, timeout_ms: i64) Fatal!WaitEnd {
    const h = &ctx.handles.items[handle];
    const pid = h.child.id orelse return .{ .other = "killed" };
    const start = ctx.now_ms();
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
        if (ctx.now_ms() - start >= timeout_ms) return .{ .other = "timeout" };
        ctx.io.sleep(.fromMilliseconds(WAIT_STEP_MS), .awake) catch return .{ .other = "timeout" };
    }
}

fn kill_all(ctx: *Ctx, handles: []const Handle) void {
    for (handles) |h| ctx.handles.items[h].kill(ctx.io);
}

/// The rest of line after prefix when it is one nonempty word (the Lua pattern `^prefix(%S+)$`).
fn match_word(line: []const u8, prefix: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, line, prefix)) return null;
    const rest = line[prefix.len..];
    if (rest.len == 0 or std.mem.findAny(u8, rest, SPACE) != null) return null;
    return rest;
}

fn spawn_ready(
    ctx: *Ctx,
    argv: []const []const u8,
    cwd: []const u8,
    prefix: []const u8,
    what: []const u8,
) Fatal!struct { Handle, []const u8 } {
    const h = switch (try spawn(ctx, argv, cwd)) {
        .started => |h| h,
        .failed => |why| return ctx.die("{s}", .{why}),
    };
    const line = try read_line(ctx, h, READY_MS);
    const value: ?[]const u8 = if (line) |l| match_word(l, prefix) else null;
    if (value) |v| return .{ h, v };
    return ctx.die("{s} did not start: {s} {s}", .{
        what, line orelse "nil", try read_or_empty(ctx, ctx.handles.items[h].stderr),
    });
}

// ---- the scripts ----

const SkipClass = enum {
    script_timing,
    real_resource,
    product_defect,
    load,

    fn text(class: SkipClass) []const u8 {
        return switch (class) {
            .script_timing => "script-timing",
            .real_resource => "real-resource",
            .product_defect => "product-defect",
            .load => "load",
        };
    }
};

const SKIP_CLASSES = std.StaticStringMap(SkipClass).initComptime(.{
    .{ "script-timing", .script_timing },
    .{ "real-resource", .real_resource },
    .{ "product-defect", .product_defect },
    .{ "load", .load },
});

const SkipEntry = struct {
    name: []const u8,
    date: []const u8,
    date_day: i64,
    class: SkipClass,
    reason: []const u8,
};

const StaleSkip = struct {
    name: []const u8,
    date: []const u8,
    age_days: i64,
    class: SkipClass,
};

const TimingStatus = enum { ok, fail };

const Timing = struct {
    name: []const u8,
    elapsed_ms: u64,
    status: TimingStatus,
};

/// The skip list: NAME -> entry.
const Skips = std.hash_map.String(SkipEntry);

fn read_skips(ctx: *Ctx) BodyError!Skips {
    var skips: Skips = .empty;
    const text = try read_or_empty(ctx, try ctx.join(&.{ ctx.folder, "SKIP" }));
    const today = current_day(ctx);
    var lines = std.mem.splitScalar(u8, text, '\n');
    var number: u32 = 0;
    while (lines.next()) |line| {
        number += 1;
        if (number > SKIP_LINES_MAX) return ctx.die("headless: SKIP has too many lines", .{});
        const lead = std.mem.trimStart(u8, line, SPACE);
        if (line.len == 0 or (lead.len > 0 and lead[0] == '#')) continue;
        const entry = skip_entry(line) orelse {
            try ctx.out.print_err(
                "headless: SKIP line {d} must be `NAME: YYYY-MM-DD CLASS: reason`: {s}\n",
                .{ number, line },
            );
            return error.Usage;
        };
        try skips.put(ctx.arena, entry.name, entry);
        const age_days = today - entry.date_day;
        if (age_days > SKIP_MAX_AGE_DAYS) {
            try ctx.stale_skips.append(ctx.arena, .{
                .name = entry.name,
                .date = entry.date,
                .age_days = age_days,
                .class = entry.class,
            });
        }
    }
    return skips;
}

/// Parses `NAME: YYYY-MM-DD CLASS: reason`, or returns null.
fn skip_entry(line: []const u8) ?SkipEntry {
    const lead = std.mem.trimStart(u8, line, SPACE);
    var end: usize = 0;
    while (end < lead.len and lead[end] != ':' and !common.is_space(lead[end])) end += 1;
    if (end == 0) return null;
    const name = lead[0..end];
    const after_name = std.mem.trimStart(u8, lead[end..], SPACE);
    if (after_name.len == 0 or after_name[0] != ':') return null;
    const after_colon = std.mem.trimStart(u8, after_name[1..], SPACE);
    if (after_colon.len < 10) return null;
    const date = after_colon[0..10];
    const date_day = parse_date_day(date) orelse return null;
    const after_date = after_colon[10..];
    if (after_date.len == 0 or !common.is_space(after_date[0])) return null;
    const cls_start = std.mem.trimStart(u8, after_date, SPACE);
    var cls_end: usize = 0;
    while (cls_end < cls_start.len and cls_start[cls_end] != ':' and
        !common.is_space(cls_start[cls_end])) cls_end += 1;
    if (cls_end == 0) return null;
    const class = SKIP_CLASSES.get(cls_start[0..cls_end]) orelse return null;
    const after_cls = std.mem.trimStart(u8, cls_start[cls_end..], SPACE);
    if (after_cls.len == 0 or after_cls[0] != ':') return null;
    const why = std.mem.trim(u8, after_cls[1..], SPACE);
    if (why.len == 0) return null;
    return .{
        .name = name,
        .date = date,
        .date_day = date_day,
        .class = class,
        .reason = why,
    };
}

fn current_day(ctx: *Ctx) i64 {
    if (ctx.today_day) |day| return day;
    const secs = Io.Timestamp.now(ctx.io, .real).toSeconds();
    return @divFloor(secs, std.time.s_per_day);
}

/// Parses `YYYY-MM-DD` to days since 1970-01-01, or returns null.
fn parse_date_day(s: []const u8) ?i64 {
    if (s.len != 10 or s[4] != '-' or s[7] != '-') return null;
    const year = std.fmt.parseInt(i64, s[0..4], 10) catch return null;
    const month = std.fmt.parseInt(u8, s[5..7], 10) catch return null;
    const day = std.fmt.parseInt(u8, s[8..10], 10) catch return null;
    if (year < 1970 or month < 1 or month > 12 or day < 1) return null;
    if (day > days_in_month(year, month)) return null;
    return days_from_civil(year, month, day);
}

fn days_in_month(year: i64, month: u8) u8 {
    return switch (month) {
        1, 3, 5, 7, 8, 10, 12 => 31,
        4, 6, 9, 11 => 30,
        2 => if (@rem(year, 4) == 0 and (@rem(year, 100) != 0 or @rem(year, 400) == 0)) 29 else 28,
        else => 0,
    };
}

/// Days since 1970-01-01 for a Gregorian date (Howard Hinnant's days_from_civil, public domain).
fn days_from_civil(year_in: i64, month: u8, day: u8) i64 {
    const y = year_in - @intFromBool(month <= 2);
    const era = @divFloor(y, 400);
    const yoe: u64 = @intCast(y - era * 400);
    const m: u64 = month;
    const d: u64 = day;
    const doy = (153 * (if (m > 2) m - 3 else m + 9) + 2) / 5 + d - 1;
    const doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    return era * 146097 + @as(i64, @intCast(doe)) - 719468;
}

/// The scripts of the folder: names without .txt, sorted, lib/ left out.
fn all_scripts(ctx: *Ctx) Fatal![]const []const u8 {
    const Dir = struct { path: []const u8, prefix: []const u8, depth: u32 };
    var names: std.ArrayList([]const u8) = .empty;
    var stack: std.ArrayList(Dir) = .empty;
    try stack.append(ctx.arena, .{ .path = ctx.folder, .prefix = "", .depth = 0 });
    var walked: u32 = 0;
    while (stack.pop()) |dir| {
        walked += 1;
        if (walked > WALK_MAX) return ctx.die("{s}: too many folders", .{ctx.folder});
        for (try list(ctx, dir.path)) |entry| {
            const full = try ctx.join(&.{ dir.path, entry });
            if (is_dir(ctx, full)) {
                const lib = dir.prefix.len == 0 and std.mem.eql(u8, entry, "lib");
                if (!lib and dir.depth < SCRIPT_DEPTH_MAX) try stack.append(ctx.arena, .{
                    .path = full,
                    .prefix = try std.mem.concat(ctx.arena, u8, &.{ dir.prefix, entry, "/" }),
                    .depth = dir.depth + 1,
                });
            } else if (std.mem.endsWith(u8, entry, ".txt")) {
                const name = entry[0 .. entry.len - ".txt".len];
                try names.append(ctx.arena, try std.mem.concat(ctx.arena, u8, &.{
                    dir.prefix, name,
                }));
            }
        }
    }
    std.mem.sort([]const u8, names.items, {}, common.less);
    return names.items;
}

/// The fake provider's arguments of a `# real ARGS` first line, or null.
fn real_args(ctx: *Ctx, file: []const u8) Fatal!?[]const []const u8 {
    const text = try read_or_empty(ctx, file);
    const first = text[0 .. std.mem.findScalar(u8, text, '\n') orelse text.len];
    if (first.len == 0 or first[0] != '#') return null;
    const after = std.mem.trimStart(u8, first[1..], SPACE);
    if (!std.mem.startsWith(u8, after, "real")) return null;
    var words: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, after["real".len..], SPACE);
    while (it.next()) |word| try words.append(ctx.arena, word);
    return words.items;
}

/// The suite name of a script given by name or path: its path under the folder without `.txt`
/// (`ask`, `p246_matrix/stop`), so SKIP and the fixture builders know it in both forms. A file
/// outside the suite keeps its own path as its name. Null: no such script.
fn suite_name(ctx: *Ctx, name: []const u8) Fatal!?struct { []const u8, []const u8 } {
    var file = name;
    if (!(exists(ctx, file) and !is_dir(ctx, file))) {
        file = try ctx.join(&.{ ctx.folder, try ctx.arena.print("{s}.txt", .{name}) });
    }
    if (!exists(ctx, file)) return null;
    file = try absolute(ctx, file);
    const prefix = try ctx.arena.print("{s}/", .{ctx.folder});
    if (std.mem.startsWith(u8, file, prefix)) return .{ without_txt(file[prefix.len..]), file };
    return .{ without_txt(name), file };
}

fn without_txt(name: []const u8) []const u8 {
    if (std.mem.endsWith(u8, name, ".txt")) return name[0 .. name.len - ".txt".len];
    return name;
}

/// Use the physical path of the private root. Seatbelt matches the UNIX socket path, not IP.
fn check_offline(ctx: *Ctx) Fatal!void {
    const root = ctx.root.?;
    try ctx.expect(ctx.system == .darwin and !ctx.real, "offline mode needs macOS fixtures", .{});
    const name = if (std.mem.startsWith(u8, root, "/private/tmp/"))
        override_name(root)
    else
        null;
    try ctx.expect(name != null, "refuse unsafe offline root: {s}", .{root});
    const profile = try ctx.arena.print("(version 1) (allow default) (deny network*)\n" ++
        "(allow network-bind network-inbound (local unix-socket (subpath \"{s}\")))\n" ++
        "(allow network-outbound (remote unix-socket (subpath \"{s}\")))", .{ root, root });
    ctx.offline_profile = profile;
    const probe = try run(ctx, &.{
        "/usr/bin/env", "-i", "/usr/bin/sandbox-exec", "-p", profile,     "/usr/bin/nc", "-n",
        "-v",           "-z", "-G",                    "1",  "127.0.0.1", "9",
    }, null, 5);
    const denied = probe.exit != null and probe.exit.? == 1 and
        std.mem.find(u8, probe.stderr, "Operation not permitted") != null;
    try ctx.expect(denied, "offline mode did not deny the IP connect: {s}", .{stderr_of(probe)});
    try ctx.out.print("IP connect denied; UNIX sockets allowed in {s}\n", .{root});
}

fn tail_of(ctx: *Ctx, lines: []const []const u8, stderr: []const u8) Fatal![]const u8 {
    var all: std.ArrayList([]const u8) = .empty;
    try all.appendSlice(ctx.arena, lines);
    var it = std.mem.tokenizeScalar(u8, stderr, '\n');
    while (it.next()) |line| try all.append(ctx.arena, line);
    const first = all.items.len -| TAIL_LINES;
    var out: std.ArrayList(u8) = .empty;
    for (all.items[first..], 0..) |line, i| {
        if (i > 0) try out.append(ctx.arena, '\n');
        try out.appendSlice(ctx.arena, "    ");
        try out.appendSlice(ctx.arena, line[0..@min(line.len, TAIL_BYTES_MAX)]);
    }
    return out.items;
}

// ---- the private host connection ----

/// A line connection to the host's UNIX socket.
const Conn = struct {
    fd: std.posix.fd_t,
    pending: std.ArrayList(u8) = .empty,
    ended: bool = false,

    fn send(conn: *Conn, ctx: *Ctx, line: []const u8) Fatal!void {
        const data = try std.mem.concat(ctx.arena, u8, &.{ line, "\n" });
        var sent: usize = 0;
        for (0..REPLIES_MAX * 64) |_| {
            if (sent == data.len) return;
            const n = std.c.write(conn.fd, data[sent..].ptr, data.len - sent);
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

    /// The next line; it fails with "timeout" or "closed".
    fn recv(conn: *Conn, ctx: *Ctx, timeout_ms: i64) Fatal![]const u8 {
        const start = ctx.now_ms();
        for (0..LINE_BYTES_MAX) |_| {
            if (std.mem.findScalar(u8, conn.pending.items, '\n')) |end| {
                const line = try ctx.arena.dupe(u8, conn.pending.items[0..end]);
                const rest = conn.pending.items.len - end - 1;
                @memmove(conn.pending.items[0..rest], conn.pending.items[end + 1 ..]);
                conn.pending.shrinkRetainingCapacity(rest);
                return line;
            }
            if (conn.ended) return ctx.die("closed", .{});
            const left = timeout_ms - (ctx.now_ms() - start);
            if (left <= 0) return ctx.die("timeout", .{});
            var poll_fd = [1]std.posix.pollfd{.{
                .fd = conn.fd,
                .events = std.posix.POLL.IN,
                .revents = 0,
            }};
            const wait_ms: i32 = @intCast(@min(left, std.math.maxInt(i32)));
            const ready = std.posix.poll(&poll_fd, wait_ms) catch |err|
                return ctx.die("recv: {t}", .{err});
            if (ready == 0) return ctx.die("timeout", .{});
            var buffer: [READ_CHUNK]u8 = undefined;
            const n = std.c.read(conn.fd, &buffer, buffer.len);
            if (n < 0) {
                switch (std.posix.errno(n)) {
                    .INTR, .AGAIN => continue,
                    .CONNRESET => conn.ended = true,
                    else => |e| return ctx.die("recv: {t}", .{e}),
                }
                continue;
            }
            if (n == 0) {
                conn.ended = true;
                continue;
            }
            const count: usize = @intCast(n);
            if (conn.pending.items.len + count > LINE_BYTES_MAX) {
                return ctx.die("recv: the line is too long", .{});
            }
            try conn.pending.appendSlice(ctx.arena, buffer[0..count]);
        }
        return ctx.die("timeout", .{});
    }
};

/// The host wire calls of the new-chat check.
const Wire = struct {
    ctx: *Ctx,
    conn: Conn,
    id: i64 = 0,

    fn call(wire: *Wire, method: []const u8, params: []const u8) Fatal!json.Value {
        const ctx = wire.ctx;
        wire.id += 1;
        try wire.conn.send(ctx, try ctx.arena.print(
            "{{\"id\":{d},\"jsonrpc\":\"2.0\",\"method\":\"{s}\",\"params\":{s}}}",
            .{ wire.id, method, params },
        ));
        for (0..REPLIES_MAX) |_| {
            const text = try wire.conn.recv(ctx, RECV_MS);
            const message = json.parseFromSliceLeaky(json.Value, ctx.arena, text, .{}) catch
                return ctx.die("{s}: not JSON: {s}", .{ method, text });
            if (message != .object) continue;
            const id = message.object.get("id") orelse continue;
            if (id != .integer or id.integer != wire.id) continue;
            if (message.object.get("result")) |result| return result;
            const shown = message.object.get("error") orelse json.Value{ .null = {} };
            return ctx.die("{s}: {f}", .{ method, json.fmt(shown, .{}) });
        }
        return ctx.die("{s}: no reply", .{method});
    }

    /// The settings of a settings/read reply by key.
    fn settings(wire: *Wire, params: []const u8) Fatal!std.hash_map.String(json.Value) {
        const ctx = wire.ctx;
        var out: std.hash_map.String(json.Value) = .empty;
        const result = try wire.call("settings/read", params);
        const listed = field(result, "settings") orelse return out;
        if (listed != .array) return out;
        for (listed.array.items) |setting| {
            const key = field(setting, "key") orelse continue;
            if (key != .string) continue;
            try out.put(ctx.arena, key.string, field(setting, "value") orelse .{ .null = {} });
        }
        return out;
    }
};

fn field(value: json.Value, name: []const u8) ?json.Value {
    if (value != .object) return null;
    return value.object.get(name);
}

fn string_of(value: ?json.Value) ?[]const u8 {
    const v = value orelse return null;
    return if (v == .string) v.string else null;
}

fn string_is(value: ?json.Value, expected: []const u8) bool {
    const s = string_of(value) orelse return false;
    return std.mem.eql(u8, s, expected);
}

fn same_string(a: ?json.Value, b: ?json.Value) bool {
    const x = string_of(a);
    const y = string_of(b);
    if (x == null or y == null) return x == null and y == null;
    return std.mem.eql(u8, x.?, y.?);
}

/// Verify the launch choices over the private host socket, not from a retained UI frame. Null
/// when they hold; else why not.
fn check_new_chat(ctx: *Ctx, job: *const Job, started: bool) Fatal!?[]const u8 {
    const address = Io.net.UnixAddress.init(job.socket) catch
        return try ctx.arena.print("{s}: NameTooLong", .{job.socket});
    const stream = address.connect(ctx.io) catch |err|
        return try ctx.arena.print("{s}: {t}", .{ job.socket, err });
    var wire: Wire = .{ .ctx = ctx, .conn = .{ .fd = stream.socket.handle } };
    defer _ = std.c.close(wire.conn.fd);
    new_chat_checks(ctx, &wire, job, started) catch |err| switch (err) {
        error.Fatal => return ctx.message,
        else => |rest| return rest,
    };
    return null;
}

fn new_chat_checks(ctx: *Ctx, wire: *Wire, job: *const Job, started: bool) Fatal!void {
    const a = ctx.arena;
    const project = try quoted(a, job.project.?);
    _ = try wire.call("initialize", "{\"client_info\":{\"name\":\"new chat receiver\"," ++
        "\"version\":\"1\"},\"protocol_version\":1}");
    try wire.conn.send(ctx, "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\"}");
    const listed = try wire.call(
        "project/sessions",
        try a.print("{{\"limit\":2,\"root\":{s}}}", .{project}),
    );
    const sessions = field(listed, "sessions");
    const count: usize = if (sessions) |s| (if (s == .array) s.array.items.len else 0) else 0;
    try ctx.expect(count == @as(usize, if (started) 1 else 0), "wrong number of sessions", .{});
    if (!started) return;
    const launch = try wire.settings(try a.print("{{\"root\":{s},\"session\":\"\"}}", .{project}));
    try ctx.expect(string_is(launch.get("mode"), "ask"), "project did not save Ask", .{});
    try ctx.expect(string_is(launch.get("model"), "fake/m"), "project did not save the model", .{});
    try ctx.expect(
        string_is(launch.get("thinking"), "adaptive"),
        "project did not save Thinking",
        .{},
    );
    const session = try quoted(a, string_of(field(sessions.?.array.items[0], "id")) orelse "");
    const effective = try wire.settings(try a.print(
        "{{\"keys\":[\"mode\"],\"session\":{s}}}",
        .{session},
    ));
    try ctx.expect(string_is(effective.get("mode"), "ask"), "new session did not receive Ask", .{});
    const pinned = try wire.settings(try a.print(
        "{{\"keys\":[\"model\",\"thinking\"],\"scope\":\"session\",\"session\":{s}}}",
        .{session},
    ));
    try ctx.expect(
        same_string(pinned.get("model"), launch.get("model")),
        "new session did not pin the model",
        .{},
    );
    try ctx.expect(
        same_string(pinned.get("thinking"), launch.get("thinking")),
        "new session did not pin Thinking",
        .{},
    );
}

fn quoted(arena: Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try fixture.write_string(arena, &out, text);
    return out.items;
}

// ---- one script ----

fn finish(ctx: *Ctx, job: *Job, end_code: ?u8, end_why: ?[]const u8) Fatal!void {
    var code = end_code;
    var why = end_why;
    const ok = code != null and code.? == 0;
    if (ok and std.mem.eql(u8, job.name, "real_plain_folder")) {
        const project = job.project.?;
        const text = try common.read_or_null(
            ctx.arena,
            ctx.io,
            .cwd(),
            try ctx.join(&.{ project, "plain-file.txt" }),
        );
        const expected = "First line.\nSecond line.\nEdited plain folder contents.\n";
        if (exists(ctx, try ctx.join(&.{ project, ".git" }))) {
            code = 1;
            why = "the plain project gained a .git entry";
        } else if (text == null or !std.mem.eql(u8, text.?, expected)) {
            code = 1;
            why = "the tool did not change the expected line on disk";
        }
    }
    if (code != null and code.? == 0 and std.mem.eql(u8, job.name, "real_new_chat")) {
        if (try check_new_chat(ctx, job, true)) |failure| {
            code = 1;
            why = failure;
        }
    }
    if (code != null and code.? == 0 and std.mem.eql(u8, job.name, "usage_gpt_direct")) {
        const expected = "https://chatgpt.com/settings/usage";
        var count: u32 = 0;
        for (job.lines.items) |line| {
            const url = std.mem.startsWith(u8, line, "http://") or
                std.mem.startsWith(u8, line, "https://");
            if (!url) continue;
            count += 1;
            if (!std.mem.eql(u8, line, expected)) {
                code = 1;
                why = try ctx.arena.print("wrong usage website: {s}", .{line});
            }
        }
        if (count != 1) {
            code = 1;
            why = try ctx.arena.print("expected one usage website, got {d}", .{count});
        }
        if (code.? == 0) try ctx.out.print("{s}\n", .{expected});
    }
    if (ctx.view_compare) {
        var counts: ?[4]u64 = null;
        for (job.lines.items) |line| {
            counts = view_counts(line);
            if (counts != null) break;
        }
        if (counts) |c| {
            for (&ctx.view_totals, c) |*total, n| total.* += n;
            if (c[3] != 0) {
                code = 1;
                why = "view comparison failed";
            }
        } else if (code != null and code.? == 0) {
            code = 1;
            why = "no view comparison totals";
        }
    }
    const elapsed_ms: u64 = ctx.fake_elapsed_ms orelse
        @intCast(@max(0, ctx.now_ms() - job.started_ms));
    const stderr = try read_or_empty(ctx, ctx.handles.items[job.handle].stderr);
    if (code != null and code.? == 0) {
        if (first_leak_line(stderr)) |leak_line| {
            code = 1;
            why = try ctx.arena.print("memory leak: {s}", .{leak_line});
        }
    }
    if (code != null and code.? == 0 and elapsed_ms > ctx.budget_ms) {
        code = 1;
        why = try ctx.arena.print("over budget ({s} > {s})", .{
            try fmt_sec_ms(ctx.arena, elapsed_ms),
            try fmt_sec_ms(ctx.arena, ctx.budget_ms),
        });
    }
    const passed = code != null and code.? == 0;
    try ctx.timings.append(ctx.arena, .{
        .name = job.name,
        .elapsed_ms = elapsed_ms,
        .status = if (passed) .ok else .fail,
    });
    const dur = try fmt_sec(ctx.arena, elapsed_ms);
    if (passed) {
        ctx.passed += 1;
        try ctx.out.print("ok   {s} ({s})\n", .{ job.name, dur });
        return;
    }
    ctx.failed += 1;
    const tail = try tail_of(ctx, job.lines.items, stderr);
    const reason = why orelse if (code) |c|
        try ctx.arena.print("exit {d}", .{c})
    else
        "exit nil";
    if (tail.len > 0) {
        try ctx.out.print("FAIL {s} ({s}): {s}\n{s}\n", .{ job.name, dur, reason, tail });
    } else {
        try ctx.out.print("FAIL {s} ({s}): {s}\n", .{ job.name, dur, reason });
    }
}

/// First stderr line containing SafeAllocator's leak report, bounded to TAIL_BYTES_MAX, or null.
fn first_leak_line(stderr: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, stderr, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (std.mem.find(u8, line, LEAK_MARKER) != null) {
            return line[0..@min(line.len, TAIL_BYTES_MAX)];
        }
    }
    return null;
}

fn fmt_sec(arena: Allocator, ms: u64) Allocator.Error![]const u8 {
    return arena.print("{d}.{d:0>2}s", .{ ms / 1000, (ms % 1000) / 10 });
}

fn fmt_sec_ms(arena: Allocator, ms: u64) Allocator.Error![]const u8 {
    return arena.print("{d}.{d:0>3}s", .{ ms / 1000, ms % 1000 });
}

fn timing_desc(_: void, a: Timing, b: Timing) bool {
    if (a.elapsed_ms != b.elapsed_ms) return a.elapsed_ms > b.elapsed_ms;
    return std.mem.order(u8, a.name, b.name) == .lt;
}

fn sorted_timings(ctx: *Ctx) Fatal!struct { []const Timing, u64, u64, u64 } {
    const items = try ctx.arena.dupe(Timing, ctx.timings.items);
    std.mem.sort(Timing, items, {}, timing_desc);
    var sum_ms: u64 = 0;
    for (items) |t| sum_ms += t.elapsed_ms;
    const wall_ms: u64 = @intCast(@max(1, ctx.now_ms() - ctx.run_started_ms));
    const par_x100: u64 = (sum_ms * 100) / wall_ms;
    return .{ items, sum_ms, wall_ms, par_x100 };
}

fn write_timing_summary(ctx: *Ctx) Fatal!void {
    if (ctx.timings.items.len == 0) return;
    const items, const sum_ms, const wall_ms, const par_x100 = try sorted_timings(ctx);
    try ctx.out.print("headless times: sum {s}, wall {s}, parallel {d}.{d:0>2}x ({d} scripts)\n", .{
        try fmt_sec(ctx.arena, sum_ms),
        try fmt_sec(ctx.arena, wall_ms),
        par_x100 / 100,
        par_x100 % 100,
        items.len,
    });
    try ctx.out.print("headless slowest:\n", .{});
    const show = @min(items.len, SLOWEST_COUNT);
    for (items[0..show]) |t| {
        try ctx.out.print("  {s} {s}\n", .{ t.name, try fmt_sec(ctx.arena, t.elapsed_ms) });
    }
}

fn write_times_file(ctx: *Ctx, path: []const u8) Fatal!void {
    const items, const sum_ms, const wall_ms, const par_x100 = try sorted_timings(ctx);
    var buf: Io.Writer.Allocating = .init(ctx.arena);
    const w = &buf.writer;
    try w.writeAll("# script\tms\tstatus\n");
    for (items) |t| {
        const status_text: []const u8 = switch (t.status) {
            .ok => "ok",
            .fail => "fail",
        };
        try w.print("{s}\t{d}\t{s}\n", .{ t.name, t.elapsed_ms, status_text });
    }
    try w.print("# sum_ms={d} wall_ms={d} parallel={d}.{d:0>2} scripts={d}\n", .{
        sum_ms, wall_ms, par_x100 / 100, par_x100 % 100, items.len,
    });
    try write_file(ctx, path, buf.written());
}

fn write_stale_skips(ctx: *Ctx) Fatal!void {
    if (ctx.stale_skips.items.len == 0) return;
    try ctx.out.print("headless stale SKIP (> {d}d): {d}\n", .{
        SKIP_MAX_AGE_DAYS, ctx.stale_skips.items.len,
    });
    for (ctx.stale_skips.items) |s| {
        try ctx.out.print("  {s} ({s}, {d}d, {s})\n", .{
            s.name, s.date, s.age_days, s.class.text(),
        });
    }
}

/// The four numbers of `views: B builds, R replays, C compares, M mismatches`, or null.
fn view_counts(line: []const u8) ?[4]u64 {
    const words = [_][]const u8{ " builds, ", " replays, ", " compares, ", " mismatches" };
    if (!std.mem.startsWith(u8, line, "views: ")) return null;
    var rest = line["views: ".len..];
    var counts: [4]u64 = undefined;
    for (words, &counts) |word, *count| {
        var end: usize = 0;
        while (end < rest.len and std.ascii.isDigit(rest[end])) end += 1;
        if (end == 0 or !std.mem.startsWith(u8, rest[end..], word)) return null;
        count.* = std.fmt.parseInt(u64, rest[0..end], 10) catch return null;
        rest = rest[end + word.len ..];
    }
    if (rest.len != 0) return null;
    return counts;
}

/// One script's private root: HOME, state, TMPDIR and the working folder.
fn vars_of(ctx: *Ctx, index: usize) Fatal!struct { Vars, []const u8 } {
    const base = try child_dir(ctx, ctx.root.?, try ctx.arena.print("{d}", .{index}));
    var vars: Vars = .{ .root = base };
    vars.set("HOME", try child_dir(ctx, base, "home"));
    vars.set("YMIR_STATE_DIR", try child_dir(ctx, base, "state"));
    vars.set("TMPDIR", try child_dir(ctx, base, "tmp"));
    return .{ vars, try child_dir(ctx, base, "work") };
}

fn guard(
    ctx: *Ctx,
    project: ?[]const u8,
    cwd: []const u8,
    vars: Vars,
    extra: []const []const u8,
) Fatal!void {
    const state = vars.get("YMIR_STATE_DIR").?;
    const socket = try ctx.join(&.{ state, "run", "host", "server.sock" });
    var paths: std.ArrayList([]const u8) = .empty;
    try paths.appendSlice(ctx.arena, &.{
        cwd, vars.get("HOME").?, state, vars.get("TMPDIR").?, socket,
    });
    try paths.appendSlice(ctx.arena, extra);
    try safe_check(ctx, vars.root, project, paths.items);
}

fn guard_job(
    ctx: *Ctx,
    job: *const Job,
    project: []const u8,
    work: []const u8,
    vars: Vars,
    extra: []const []const u8,
) Fatal!void {
    if (std.mem.eql(u8, job.name, "real_plain_folder")) {
        const local = try ctx.join(&.{ project, ".ymir", "local" });
        const paths = try std.mem.concat(ctx.arena, []const u8, &.{ &.{ project, local }, extra });
        try guard(ctx, null, work, vars, paths);
        _ = try checked_dir(ctx, project);
    } else {
        try guard(ctx, project, work, vars, extra);
    }
}

fn init_project(ctx: *Ctx, project: []const u8, vars: Vars, prepared: bool) Fatal![]const u8 {
    if (!prepared) {
        try guard(ctx, null, project, vars, &.{});
        const init = try run(
            ctx,
            try clean(ctx, &.{ "/usr/bin/git", "init", "-q", "--template=" }, vars),
            project,
            10,
        );
        try ctx.expect(init.ok(), "git init: {s}", .{stderr_of(init)});
    }
    try guard(ctx, project, project, vars, &.{});
    _ = try checked_dir(ctx, try ctx.join(&.{ project, ".git" }));
    const top = try clean(ctx, &.{ "/usr/bin/git", "rev-parse", "--show-toplevel" }, vars);
    const identity = try line_of(ctx, try run(ctx, top, project, 10));
    const same = std.mem.eql(u8, identity, project);
    try ctx.expect(same, "refuse project identity: {s} != {s}", .{ identity, project });
    try ctx.out.print("private project: {s}\n", .{identity});
    return project;
}

/// Checks the place of the fixture builders before any script runs.
fn fixture_root(ctx: *Ctx) BodyError!void {
    if (!exists(ctx, ctx.server)) {
        try ctx.out.print_err("headless: no ymir-server at {s} (the fixture builders)\n", .{
            ctx.server,
        });
        return error.Usage;
    }
    const vars, const work = try vars_of(ctx, 0);
    _ = try init_project(ctx, work, vars, false);
}

/// Builds the job's fixture in its BASE: the app starts in BASE/launch with the fixture and
/// the builder's arguments.
const Built = union(enum) { launch: []const u8, failed: []const u8 };

fn build_fixture(ctx: *Ctx, job: *Job, index: usize, vars: *Vars, work: []const u8) Fatal!Built {
    const parent = try ctx.join(&.{ ctx.root.?, try ctx.arena.print("{d}", .{index}) });
    const base = try child_dir(ctx, parent, "fixture");
    try guard(ctx, work, work, vars.*, &.{base});
    var fx: fixture.Fixture = .{
        .arena = ctx.arena,
        .gpa = ctx.gpa,
        .io = ctx.io,
        .base = base,
        .repo = ctx.cwd,
        .folder = ctx.folder,
        .app_home = vars.get("HOME").?,
    };
    const args = fixture.build(&fx, job.name) catch |err| switch (err) {
        error.Failed => return .{ .failed = try ctx.arena.print("fixture: {s}", .{fx.message}) },
        error.OutOfMemory => return error.OutOfMemory,
    };
    const file = try ctx.join(&.{ base, "fixture.jsonl" });
    job.fixture = file;
    job.fixture_args = args;
    const launch = try checked_dir(ctx, try ctx.join(&.{ base, "launch" }));
    const prepared = exists(ctx, try ctx.join(&.{ launch, ".git" }));
    const project: ?[]const u8 = if (prepared) launch else null;
    const replies = try ctx.join(&.{ base, "github" });
    if (exists(ctx, replies)) {
        try guard(ctx, project, launch, vars.*, &.{replies});
        vars.set("YMIR_GITHUB_FAKE", try checked_dir(ctx, replies));
    }
    try guard(ctx, project, launch, vars.*, &.{file});
    job.project = try init_project(ctx, launch, vars.*, prepared);
    return .{ .launch = launch };
}

fn start_job(ctx: *Ctx, job: *Job, vars: *Vars, work: []const u8) Fatal!bool {
    if (ctx.view_compare) vars.set("YMIR_VIEW_COMPARE", "1");
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(ctx.arena, &.{ "nice", "-n", "10", ctx.gui, "--headless", job.file });
    if (job.fixture) |file| {
        try argv.appendSlice(ctx.arena, &.{ "--fixture", file });
        try argv.appendSlice(ctx.arena, job.fixture_args);
    }
    const resume_last = std.mem.eql(u8, job.name, "real_continue") or
        std.mem.eql(u8, job.name, "real_new_chat");
    if (resume_last) try argv.append(ctx.arena, "-c");
    if (job.session) |sid| try argv.appendSlice(ctx.arena, &.{ "--session", sid });
    if (job.project) |project| try argv.append(ctx.arena, project);
    const paths: []const []const u8 = if (job.fixture) |file| &.{file} else &.{};
    try guard_job(ctx, job, job.project orelse work, work, vars.*, paths);
    switch (try spawn(ctx, try clean(ctx, argv.items, vars.*), work)) {
        .started => |h| {
            job.handle = h;
            job.started_ms = ctx.now_ms();
            return true;
        },
        .failed => |why| {
            try ctx.fail(job.name, try ctx.arena.print("did not start: {s}", .{why}));
            return false;
        },
    }
}

/// Reads what the job wrote so far; true when it ended (and is counted).
fn poll(ctx: *Ctx, job: *Job) Fatal!bool {
    try take_lines(ctx, job.handle, LINES_PER_POLL_MAX, false, &job.lines, TAIL_LINES * 4);
    switch (try wait_spawned(ctx, job.handle, POLL_MS)) {
        .exited => |code| {
            try take_lines(ctx, job.handle, LINES_PER_POLL_MAX, true, &job.lines, null);
            try finish(ctx, job, code, null);
            return true;
        },
        .other => |why| {
            if (!std.mem.eql(u8, why, "timeout")) {
                try finish(ctx, job, null, why);
                return true;
            }
        },
    }
    if (ctx.now_ms() - job.started_ms > @as(i64, ctx.timeout_s) * 1000) {
        ctx.handles.items[job.handle].kill(ctx.io);
        const why = try ctx.arena.print("timed out after {d} s", .{ctx.timeout_s});
        try finish(ctx, job, null, why);
        return true;
    }
    return false;
}

fn fixture_files_host(
    ctx: *Ctx,
    project: []const u8,
    work: []const u8,
    vars: *Vars,
) Fatal![]const Handle {
    const state = vars.get("YMIR_STATE_DIR").?;
    const listen = try child_dir(ctx, try child_dir(ctx, state, "run"), "host");
    const socket = try ctx.join(&.{ listen, "server.sock" });
    try guard(ctx, project, work, vars.*, &.{socket});
    const argv = &.{ ctx.server, "--host", "--state", state, "--project", project };
    const host, const address = try spawn_ready(
        ctx,
        try clean(ctx, argv, vars.*),
        work,
        "ready unix:",
        "the Files host",
    );
    const same = std.mem.eql(u8, address, socket);
    try ctx.expect(same, "refuse unexpected Files host socket: {s}", .{address});
    vars.set("YMIR_HEADLESS_FILES", "1");
    return ctx.arena.dupe(Handle, &.{host});
}

/// Give the startup check three real transcripts on one host. Each second user turn has a
/// different marker: matching a shared first turn or a sidebar title cannot pass the check.
fn continue_setup(
    ctx: *Ctx,
    vars: Vars,
    work: []const u8,
    project: []const u8,
    other: []const u8,
    socket: []const u8,
) Fatal!void {
    const file = try ctx.join(&.{ work, "startup.txt" });
    const Launch = struct {
        fn run_one(
            c: *Ctx,
            v: Vars,
            w: []const u8,
            f: []const u8,
            s: []const u8,
            folder: []const u8,
            flags: []const []const u8,
            script: []const u8,
            code: u8,
        ) Fatal!void {
            try guard(c, folder, w, v, &.{ s, f });
            try write_file(c, f, script);
            var argv: std.ArrayList([]const u8) = .empty;
            try argv.appendSlice(c.arena, &.{ "nice", "-n", "10", c.gui, "--headless", f });
            try argv.appendSlice(c.arena, flags);
            try argv.append(c.arena, folder);
            const r = try run(c, try clean(c, argv.items, v), w, c.timeout_s);
            const exit_text = if (r.exit) |e| try c.arena.print("{d}", .{e}) else "nil";
            try c.expect(r.exit != null and r.exit.? == code, "startup {s} {s}: exit {s}, " ++
                "expected {d}\n{s}\n{s}", .{
                folder,   try std.mem.join(c.arena, " ", flags), exit_text, code,
                r.stdout, r.stderr,
            });
        }
    };
    const conflicts = [_][]const []const u8{
        &.{ "-c", "--new" },
        &.{ "--new", "-c" },
        &.{ "-c", "--session", "s_1" },
        &.{ "--session", "s_1", "-c" },
    };
    for (conflicts) |flags| {
        try Launch.run_one(ctx, vars, work, file, socket, project, flags, "", 2);
    }
    // No startup flag: real headless must still create a session, even with an existing one.
    const seeds = [_][2][]const u8{
        .{ project, "old copper sample" },
        .{ project, "new cobalt sample" },
    };
    for (seeds) |seed| {
        const script = try seed_script(ctx, seed[1]);
        try Launch.run_one(ctx, vars, work, file, socket, seed[0], &.{}, script, 0);
    }
    try Launch.run_one(ctx, vars, work, file, socket, other, &.{"-c"}, "expect \"=Start chat\"\n" ++
        "expect-not \"=Recorded\"\n", 0);
    try Launch.run_one(ctx, vars, work, file, socket, other, &.{}, try seed_script(
        ctx,
        "foreign zinc sample",
    ), 0);
    try Launch.run_one(
        ctx,
        vars,
        work,
        file,
        socket,
        project,
        &.{"--continue"},
        "expect \"=new cobalt sample\"\n",
        0,
    );
}

fn seed_script(ctx: *Ctx, marker: []const u8) Fatal![]const u8 {
    return ctx.arena.print("expect \"=Start chat\"\nclick \"=Start chat\"\n" ++
        "wait \"=Send a prompt to start\"\n" ++
        "type \"Record a sample\"\nkey enter\nwait \"=Recorded\" 20000\nidle 30000\n" ++
        "type \"{s}\"\nkey enter\nwait \"=Recorded\" #2 20000\nidle 30000\n", .{marker});
}

/// The loopback port of a fake provider URL `http://127.0.0.1:PORT/v1`, or null.
fn loopback_port(url: []const u8) ?u16 {
    const head = "http://127.0.0.1:";
    if (!std.mem.startsWith(u8, url, head) or !std.mem.endsWith(u8, url, "/v1")) return null;
    if (url.len < head.len + "/v1".len) return null;
    const digits = url[head.len .. url.len - "/v1".len];
    if (digits.len == 0 or digits.len > 5 or !all_digits(digits)) return null;
    const port = std.fmt.parseInt(u32, digits, 10) catch return null;
    if (port < 1 or port > 65535) return null;
    return @intCast(port);
}

/// The real host and the fake provider for one script; they stop with the script.
const RealSetup = struct { Vars, []const u8, []const Handle };

fn real_setup(ctx: *Ctx, job: *Job, index: usize) Fatal!RealSetup {
    var vars, const work = try vars_of(ctx, index);
    const base = common.dir_name(work);
    const project = try child_dir(ctx, base, "proj");
    const plain = std.mem.eql(u8, job.name, "real_plain_folder");
    if (plain) {
        try guard_job(ctx, job, project, work, vars, &.{});
        try ctx.expect(!exists(ctx, try ctx.join(&.{ project, ".git" })), "expected a plain " ++
            "project", .{});
        try write_file(
            ctx,
            try ctx.join(&.{ project, "plain-file.txt" }),
            "First line.\nSecond line.\nPlain-folder file contents.\n",
        );
    } else {
        _ = try init_project(ctx, project, vars, false);
    }
    var other: ?[]const u8 = null;
    if (std.mem.eql(u8, job.name, "real_continue")) {
        other = try init_project(ctx, try child_dir(ctx, base, "other"), vars, false);
    }
    const state = vars.get("YMIR_STATE_DIR").?;
    const listen = try child_dir(ctx, try child_dir(ctx, state, "run"), "host");
    const expected_socket = try ctx.join(&.{ listen, "server.sock" });
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(ctx.arena, &.{ ctx.server, "fake-provider" });
    const real = job.real.?;
    try ctx.expect(real.len % 2 == 0, "expected fake-provider flag/value pairs", .{});
    var rules: ?[]const u8 = null;
    var i: usize = 0;
    while (i < real.len) : (i += 2) {
        const flag = real[i];
        var value = real[i + 1];
        if (std.mem.eql(u8, flag, "--rules") and
            std.mem.eql(u8, value, "testdata/headless/real_approval.rules"))
        {
            const file = try ctx.join(&.{ work, "provider.rules" });
            rules = file;
            try guard(ctx, project, work, vars, &.{file});
            const source = try ctx.join(&.{ ctx.folder, "real_approval.rules" });
            const text = try common.read_or_null(ctx.arena, ctx.io, .cwd(), source) orelse
                return ctx.die("{s}: No such file or directory", .{source});
            try write_file(ctx, file, text);
            value = file;
        } else if (plain and std.mem.eql(u8, flag, "--tool-args") and
            std.mem.eql(u8, value, "plain_edit.json"))
        {
            const source = try ctx.join(&.{ ctx.folder, value });
            const text = try common.read_or_null(ctx.arena, ctx.io, .cwd(), source) orelse
                return ctx.die("{s}: No such file or directory", .{source});
            var flat: std.ArrayList(u8) = .empty;
            for (text) |c| {
                if (c != '\r' and c != '\n') try flat.append(ctx.arena, c);
            }
            value = flat.items;
        } else {
            const allowed = std.mem.eql(u8, flag, "--text") or (plain and
                (std.mem.eql(u8, flag, "--tool-name") or std.mem.eql(u8, flag, "--delay")));
            try ctx.expect(allowed, "unsupported headless fake-provider flag: {s}", .{flag});
        }
        try argv.appendSlice(ctx.arena, &.{ flag, value });
    }
    const rule_paths: []const []const u8 = if (rules) |file| &.{file} else &.{};
    try guard_job(ctx, job, project, work, vars, rule_paths);
    const fake, const url = try spawn_ready(
        ctx,
        try clean(ctx, argv.items, vars),
        work,
        "listening on ",
        "the fake provider",
    );
    try ctx.expect(loopback_port(url) != null, "refuse invalid loopback fake provider URL", .{});
    vars.set("YMIR_PROVIDER_FAKE_URL", url);
    vars.set("YMIR_PROVIDER_FAKE_MODELS", "m");
    if (!std.mem.eql(u8, job.name, "real_new_chat")) vars.set("YMIR_MODEL", "fake/m");
    try ctx.out.print("private provider: {s} model=fake/m\n", .{url});
    vars.set("YMIR_HEADLESS_REAL", "1");
    var host_argv: std.ArrayList([]const u8) = .empty;
    try host_argv.append(ctx.arena, ctx.server);
    if (std.mem.eql(u8, job.name, "real_new_chat") or plain) {
        try host_argv.appendSlice(ctx.arena, &.{ "--trust", project });
    }
    try host_argv.appendSlice(ctx.arena, &.{
        "--host", "--state", state, "--project", project,
    });
    if (other) |o| try host_argv.appendSlice(ctx.arena, &.{ "--project", o });
    try guard_job(ctx, job, project, work, vars, &.{expected_socket});
    if (other) |o| try guard(ctx, o, work, vars, &.{expected_socket});
    if (std.mem.eql(u8, job.name, "real_plugins_scope")) {
        const package = try ctx.join(&.{ ctx.cwd, "examples/plugins/custom_wire_lua" });
        const installed = try run(ctx, try clean(ctx, &.{
            ctx.server, "plugin", "install", package, "--state", state,
        }, vars), work, 30);
        try ctx.expect(installed.ok(), "install the example plugin: {s}", .{stderr_of(installed)});
    }
    const host, const socket = try spawn_ready(
        ctx,
        try clean(ctx, host_argv.items, vars),
        work,
        "ready unix:",
        "the host",
    );
    const same = std.mem.eql(u8, socket, expected_socket);
    try ctx.expect(same, "refuse unexpected host socket: {s}", .{socket});
    if (other) |o| try continue_setup(ctx, vars, work, project, o, socket);
    job.project = project;
    job.socket = socket;
    if (std.mem.eql(u8, job.name, "real_new_chat")) {
        if (try check_new_chat(ctx, job, false)) |failure| return ctx.die("{s}", .{failure});
    }
    return .{ vars, work, try ctx.arena.dupe(Handle, &.{ fake, host }) };
}

/// The fixtures that also need a host for the Files panel.
const FILES_HOST = [_][]const u8{
    "files_tree",          "themes_diff",          "files_chip",
    "files_inset",         "files_view",           "wave1_files_btns",
    "md_mermaid",          "mention_paths",        "mention_chips",
    "uxa_work_files",      "uxa_work_files_arrow", "uxa_work_files_esc",
    "uxa_work_files_long", "uxa_work_files_image", "uxa_work_files_md_find",
    "uxa_work_tab_label",  "uxa_lint_files",       "uxa_lint_files_markdown",
};

fn needs_files_host(name: []const u8) bool {
    for (FILES_HOST) |known| {
        if (std.mem.eql(u8, known, name)) return true;
    }
    return false;
}

/// The scripts that open stored sessions on a private ymir-server host.
const HistoryScript = enum {
    history_window,
    scroll_return_warm,
    scroll_return_cold,
    scroll_return_five,
    scroll_return_width,
    scroll_return_new,
    scroll_return_running,
    scroll_return_queued,
    scroll_return_subagent,
    scroll_return_btw,
    scroll_return_panel,
    scroll_return_refused,
    scroll_return_own_send,
    scroll_return_alert,
};

/// One stored session of a `HistoryScript`. An item text is `prefix`, its number, and the body.
const StoredSession = struct {
    id: []const u8,
    title: []const u8,
    prefix: []const u8,
    items: u32,
    body: enum { short, long } = .short,
    /// The session whose paused subagent this is.
    parent: ?[]const u8 = null,
};

/// Longer than the 200-item `auto` tail: the GUI fetches the older items on scroll to top.
const HISTORY_WINDOW = [_]StoredSession{
    .{ .id = "hw_long", .title = "History window", .prefix = "HW", .items = 260 },
};

/// Two sessions to switch between, and enough others to push the first one out of the warm pool.
const SCROLL_RETURN = [_]StoredSession{
    .{ .id = "sr_one", .title = "Return one", .prefix = "ONE", .items = 700, .body = .long },
    .{ .id = "sr_two", .title = "Return two", .prefix = "TWO", .items = 90, .body = .long },
} ++ fillers: {
    var out: [13]StoredSession = undefined;
    for (&out, 'A'..) |*session, letter| {
        const name = [_]u8{letter};
        session.* = .{
            .id = "sr_fill_" ++ name,
            .title = "Filler " ++ name,
            .prefix = "FILL" ++ name,
            .items = 2,
        };
    }
    break :fillers out;
};

const SCROLL_RETURN_SUBAGENT = SCROLL_RETURN[0..2].* ++ [_]StoredSession{.{
    .id = "yw_reader",
    .title = "Reader agent",
    .prefix = "SUB",
    .items = 120,
    .body = .long,
    .parent = "sr_one",
}};

const LONG_BODY = " The reader keeps the place in this answer while other sessions open, load " ++
    "and close. This text wraps to a number of lines that changes with the width of the " ++
    "window, so " ++
    "a kept line offset is a real position in the answer and not only the first line of it. " ++
    "The last words of the answer make one more line at the usual width of the chat column.";

/// Stores the sessions of `script` for a private ymir-server host; the GUI opens the first one.
fn history_setup(ctx: *Ctx, job: *Job, index: usize, script: HistoryScript) Fatal!RealSetup {
    const sessions: []const StoredSession = switch (script) {
        .history_window => &HISTORY_WINDOW,
        .scroll_return_warm,
        .scroll_return_cold,
        .scroll_return_five,
        .scroll_return_width,
        .scroll_return_new,
        .scroll_return_running,
        .scroll_return_queued,
        .scroll_return_btw,
        .scroll_return_panel,
        .scroll_return_refused,
        .scroll_return_own_send,
        .scroll_return_alert,
        => &SCROLL_RETURN,
        .scroll_return_subagent => &SCROLL_RETURN_SUBAGENT,
    };
    var vars, const work = try vars_of(ctx, index);
    const base = common.dir_name(work);
    const project = try init_project(ctx, try child_dir(ctx, base, "proj"), vars, false);
    const state = vars.get("YMIR_STATE_DIR").?;
    const listen = try child_dir(ctx, try child_dir(ctx, state, "run"), "host");
    const expected_socket = try ctx.join(&.{ listen, "server.sock" });
    try guard_job(ctx, job, project, work, vars, &.{expected_socket});

    const local_dir = try ctx.join(&.{ project, ".ymir", "local" });
    for (sessions, 0..) |session, order| {
        try store_session(ctx, project, local_dir, session, @intCast(order));
    }

    // A turn of about two seconds: its answer comes while another session is open. An agent
    // that still runs at the return writes its answer for about a minute.
    const deltas, const delay = switch (script) {
        .scroll_return_running, .scroll_return_queued => .{ "240", "250" },
        // The run lasts longer than a visit to another session, or than a prompt in the queue.
        .scroll_return_own_send, .scroll_return_alert => .{ "1", "4000" },
        else => .{ "1", "700" },
    };
    const fake_argv = &.{
        ctx.server, "fake-provider", "--text",  "NEWREPLY has come. ",
        "--deltas", deltas,          "--delay", delay,
    };
    const fake, const url = try spawn_ready(
        ctx,
        try clean(ctx, fake_argv, vars),
        work,
        "listening on ",
        "the fake provider",
    );
    try ctx.expect(loopback_port(url) != null, "refuse invalid loopback fake provider URL", .{});
    vars.set("YMIR_PROVIDER_FAKE_URL", url);
    vars.set("YMIR_PROVIDER_FAKE_MODELS", "m");
    vars.set("YMIR_MODEL", "fake/m");
    vars.set("YMIR_HEADLESS_REAL", "1");
    const host_argv = &.{ ctx.server, "--host", "--state", state, "--project", project };
    const host, const address = try spawn_ready(
        ctx,
        try clean(ctx, host_argv, vars),
        work,
        "ready unix:",
        "the history_window host",
    );
    const same = std.mem.eql(u8, address, expected_socket);
    try ctx.expect(same, "refuse unexpected host socket: {s}", .{address});
    job.project = project;
    job.session = sessions[0].id;
    job.socket = expected_socket;
    return .{ vars, work, try ctx.arena.dupe(Handle, &.{ fake, host }) };
}

/// Writes `session` as the host stores it. The session with the least `order` is the newest.
fn store_session(
    ctx: *Ctx,
    project: []const u8,
    local_dir: []const u8,
    session: StoredSession,
    order: u32,
) Fatal!void {
    const sid = session.id;
    const total_items = session.items;
    const created_ms = 1_761_700_000_000 - @as(i64, order) * std.time.ms_per_min;
    const sess_dir = try ctx.join(&.{ local_dir, "sessions", sid });
    try safe_check(ctx, ctx.root.?, project, &.{ local_dir, sess_dir });
    std.Io.Dir.cwd().createDirPath(ctx.io, sess_dir) catch |err|
        return ctx.die("history_window dir: {t}", .{err});
    const sess_db_path = try ctx.join(&.{ sess_dir, "session.db" });
    const sess_db_z = try ctx.arena.dupeSentinel(u8, sess_db_path, 0);
    var refusal: state_db.Refusal = .{};
    var sdb = state_db.open(.session, sess_db_z, .read_write, &refusal) catch |err|
        return ctx.die("history_window session db: {t}", .{err});
    defer sdb.close();
    sdb.exec("BEGIN") catch |err| return ctx.die("history_window begin: {t}", .{err});
    {
        var meta = sdb.prepare(
            "INSERT INTO meta(k, id, created, title) VALUES (0, ?, ?, ?)",
        ) catch |err| return ctx.die("history_window meta: {t}", .{err});
        defer meta.finalize();
        meta.bind_text(1, sid) catch |err| return ctx.die("history_window meta: {t}", .{err});
        meta.bind_int(2, created_ms) catch |err|
            return ctx.die("history_window meta: {t}", .{err});
        meta.bind_text(3, session.title) catch |err|
            return ctx.die("history_window meta: {t}", .{err});
        _ = meta.step() catch |err| return ctx.die("history_window meta: {t}", .{err});
    }
    {
        var ev = sdb.prepare(
            "INSERT INTO event(seq, type, item, at, data) " ++
                "VALUES (?, 'item.completed', ?, ?, '{}')",
        ) catch |err| return ctx.die("history_window event: {t}", .{err});
        defer ev.finalize();
        var it = sdb.prepare(
            "INSERT INTO item(id, seq, kind, data) VALUES (?, ?, ?, ?)",
        ) catch |err| return ctx.die("history_window item: {t}", .{err});
        defer it.finalize();
        var id_buf: [40]u8 = undefined;
        var data_buf: [768]u8 = undefined;
        for (0..total_items) |i| {
            const seq: i64 = @intCast(i + 1);
            const item_id = std.mem.print(&id_buf, "{s}_{d}", .{ sid, i }) catch
                return ctx.die("history_window: a session id is too long", .{});
            const kind: []const u8, const text: []const u8 =
                if (session.body == .short or i % 5 == 0)
                    .{ "user_message", " history item" }
                else
                    .{ "agent_message", LONG_BODY };
            const payload = std.mem.print(
                &data_buf,
                "{{\"id\":\"{s}\",\"kind\":\"{s}\",\"status\":\"completed\"," ++
                    "\"at\":\"2026-01-01T00:00:00Z\"," ++
                    "\"data\":{{\"text\":\"{s}{d:0>3}{s}\"}}}}",
                .{ item_id, kind, session.prefix, i, text },
            ) catch return ctx.die("history_window: an item is too long", .{});
            ev.reset();
            ev.bind_int(1, seq) catch |err| return ctx.die("history_window ev: {t}", .{err});
            ev.bind_text(2, item_id) catch |err|
                return ctx.die("history_window ev: {t}", .{err});
            ev.bind_int(3, created_ms) catch |err|
                return ctx.die("history_window ev: {t}", .{err});
            _ = ev.step() catch |err| return ctx.die("history_window ev: {t}", .{err});
            it.reset();
            it.bind_text(1, item_id) catch |err|
                return ctx.die("history_window it: {t}", .{err});
            it.bind_int(2, seq) catch |err| return ctx.die("history_window it: {t}", .{err});
            it.bind_text(3, kind) catch |err|
                return ctx.die("history_window it: {t}", .{err});
            it.bind_text(4, payload) catch |err|
                return ctx.die("history_window it: {t}", .{err});
            _ = it.step() catch |err| return ctx.die("history_window it: {t}", .{err});
        }
    }
    sdb.exec("COMMIT") catch |err| return ctx.die("history_window commit: {t}", .{err});

    const proj_db_path = try ctx.join(&.{ local_dir, "project.db" });
    const proj_db_z = try ctx.arena.dupeSentinel(u8, proj_db_path, 0);
    var pdb = state_db.open(.project, proj_db_z, .read_write, &refusal) catch |err|
        return ctx.die("history_window project db: {t}", .{err});
    defer pdb.close();
    {
        var ps = pdb.prepare(
            "INSERT INTO session(id, kind, title, created, last_seq, last_active) " ++
                "VALUES (?, ?, ?, ?, ?, ?)",
        ) catch |err| return ctx.die("history_window ps: {t}", .{err});
        defer ps.finalize();
        ps.bind_text(1, sid) catch |err| return ctx.die("history_window ps: {t}", .{err});
        ps.bind_text(2, if (session.parent == null) "user" else "run") catch |err|
            return ctx.die("history_window ps: {t}", .{err});
        ps.bind_text(3, session.title) catch |err|
            return ctx.die("history_window ps: {t}", .{err});
        ps.bind_int(4, created_ms) catch |err| return ctx.die("history_window ps: {t}", .{err});
        ps.bind_int(5, total_items) catch |err|
            return ctx.die("history_window ps: {t}", .{err});
        ps.bind_int(6, created_ms) catch |err| return ctx.die("history_window ps: {t}", .{err});
        _ = ps.step() catch |err| return ctx.die("history_window ps: {t}", .{err});
    }
    if (session.parent) |parent| try store_run(ctx, &pdb, session, parent, created_ms);
}

/// Writes the run of the subagent `session`: a person paused it, so the list of `parent` shows
/// it and the host starts no process for it.
fn store_run(
    ctx: *Ctx,
    project: *state_db.Db,
    session: StoredSession,
    parent: []const u8,
    created_ms: i64,
) Fatal!void {
    var row = project.prepare(
        "INSERT INTO run(id, parent, name, state, created, session, data) " ++
            "VALUES (?1, 'sup:' || ?2, ?3, 'sleeping', ?4, ?2, json_object('id', ?1, " ++
            "'parent', 'sup:' || ?2, 'name', ?3, 'state', 'sleeping', " ++
            "'phase', 'idle', 'wait_kind', 'paused', 'pause_cause', 'manual'))",
    ) catch |err| return ctx.die("history_window run: {t}", .{err});
    defer row.finalize();
    row.bind_text(1, session.id) catch |err| return ctx.die("history_window run: {t}", .{err});
    row.bind_text(2, parent) catch |err| return ctx.die("history_window run: {t}", .{err});
    row.bind_text(3, session.title) catch |err|
        return ctx.die("history_window run: {t}", .{err});
    row.bind_int(4, created_ms) catch |err| return ctx.die("history_window run: {t}", .{err});
    _ = row.step() catch |err| return ctx.die("history_window run: {t}", .{err});
}

fn body(ctx: *Ctx, scripts: []const []const u8) BodyError!void {
    try make_root(ctx); // No nested script, including a fixture builder, runs before the guard.
    if (ctx.offline) try check_offline(ctx);
    const skips = try read_skips(ctx);
    const named = scripts.len > 0;
    const names = if (named) scripts else try all_scripts(ctx);
    if (!ctx.real) try fixture_root(ctx);
    var queue: std.ArrayList(Job) = .empty;
    for (names) |name| {
        const short, const file = try suite_name(ctx, name) orelse {
            try ctx.fail(name, "no such script");
            continue;
        };
        const real = try real_args(ctx, file);
        if (skips.get(short)) |entry| {
            if (!named) {
                try ctx.skip(short, entry.reason);
                continue;
            }
        }
        if (real != null and !ctx.real) {
            try ctx.skip(short, "a real-host script: YMIR_HEADLESS_REAL=1 runs it");
        } else if (ctx.real and real == null) {
            try ctx.skip(short, "not a real-host script (no `# real` first line)");
        } else {
            try queue.append(ctx.arena, .{
                .name = short,
                .file = file,
                .real = real,
                .has_fixture = !ctx.real and fixture.builder_of(short) != null,
            });
        }
    }
    ctx.run_started_ms = ctx.now_ms();
    const jobs_max: usize = if (ctx.real) 1 else ctx.jobs_max;
    var running: std.ArrayList(*Job) = .empty;
    var next_index: usize = 1;
    var printed: usize = 0;
    const out = ctx.out;
    // Each job prints into its own buffer; the buffers print in queue order as jobs end.
    defer ctx.out = out;
    for (queue.items) |*job| job.out = .init(ctx.arena);
    // A setup failure stops the run: the lines of the started jobs still print.
    errdefer print_rest(out, queue.items, printed);
    const rounds = queue.items.len * (@as(usize, ctx.timeout_s) * 1000 / POLL_MS + 10);
    for (0..rounds) |_| {
        while (running.items.len < jobs_max and next_index <= queue.items.len) {
            const job = &queue.items[next_index - 1];
            // A SERIAL script starts when no other runs, and none starts while it runs.
            if (running.items.len > 0) {
                if (is_serial(job.name) or is_serial(running.items[0].name)) break;
            }
            ctx.out.out = &job.out.writer;
            var vars: Vars = .{};
            var work: []const u8 = "";
            var ready = true;
            var why: []const u8 = "";
            if (job.real != null) {
                // A host or provider that does not start fails this script only.
                if (real_setup(ctx, job, next_index)) |set| {
                    vars, work, job.extra = set;
                } else |err| switch (err) {
                    error.Fatal => {
                        ready = false;
                        why = ctx.message;
                    },
                    else => |rest| return rest,
                }
            } else if (std.meta.stringToEnum(HistoryScript, job.name)) |script| {
                if (history_setup(ctx, job, next_index, script)) |set| {
                    vars, work, job.extra = set;
                } else |err| switch (err) {
                    error.Fatal => {
                        ready = false;
                        why = ctx.message;
                    },
                    else => |rest| return rest,
                }
            } else {
                vars, work = try vars_of(ctx, next_index);
                _ = try init_project(ctx, work, vars, false);
                if (job.has_fixture) {
                    switch (try build_fixture(ctx, job, next_index, &vars, work)) {
                        .launch => |launch| work = launch,
                        .failed => |failure| {
                            ready = false;
                            why = failure;
                        },
                    }
                    if (ready and needs_files_host(job.name)) {
                        if (fixture_files_host(ctx, work, work, &vars)) |extra| {
                            job.extra = extra;
                        } else |err| switch (err) {
                            error.Fatal => {
                                ready = false;
                                why = ctx.message;
                            },
                            else => |rest| return rest,
                        }
                    }
                }
            }
            if (!ready) {
                try ctx.fail(job.name, why);
                job.done = true;
            } else if (try start_job(ctx, job, &vars, work)) {
                try running.append(ctx.arena, job);
            } else {
                job.done = true;
            }
            ctx.out = out;
            next_index += 1;
        }
        printed = try print_done(out, queue.items, printed);
        if (running.items.len == 0 and next_index > queue.items.len) break;
        var still: usize = 0;
        for (running.items) |job| {
            ctx.out.out = &job.out.writer;
            if (try poll(ctx, job)) {
                kill_all(ctx, job.extra);
                job.done = true;
            } else {
                running.items[still] = job;
                still += 1;
            }
            ctx.out = out;
        }
        running.shrinkRetainingCapacity(still);
    }
    _ = try print_done(out, queue.items, printed);
}

fn print_rest(out: common.Output, jobs: []Job, printed: usize) void {
    for (jobs[printed..]) |*job| out.out.writeAll(job.out.written()) catch return;
    out.out.flush() catch return;
}

fn is_serial(name: []const u8) bool {
    for (SERIAL) |entry| {
        if (std.mem.eql(u8, entry[0], name)) return true;
    }
    return false;
}

/// Prints the buffers of the ended jobs from `printed` on, up to the first job that runs; the
/// new count of printed jobs.
fn print_done(out: common.Output, jobs: []Job, printed: usize) Fatal!usize {
    var at = printed;
    while (at < jobs.len and jobs[at].done) : (at += 1) {
        try out.out.writeAll(jobs[at].out.written());
        try out.out.flush();
    }
    return at;
}

const testing = std.testing;

fn remove_tree(dir: []const u8) void {
    Io.Dir.cwd().deleteTree(testing.io, dir) catch |err|
        std.log.warn("{s}: {t}", .{ dir, err });
}

/// The check with these variables and a GUI file that exists: the exit code and stdout.
fn run_check(
    arena: Allocator,
    vars: []const [2][]const u8,
    gui: []const u8,
    scripts: []const []const u8,
) !struct { u8, []const u8 } {
    var environ: std.process.Environ.Map = .init(arena);
    for (vars) |v| try environ.put(v[0], v[1]);
    var out_writer: Io.Writer.Allocating = .init(arena);
    var err_writer: Io.Writer.Allocating = .init(arena);
    var ctx: Ctx = .{
        .arena = arena,
        .gpa = testing.allocator,
        .io = testing.io,
        .out = .{ .out = &out_writer.writer, .err = &err_writer.writer },
        .environ = &environ,
        .cwd = "/",
        .clock = .now(testing.io, .awake),
    };
    const code = try check(&ctx, gui, scripts);
    return .{ code, out_writer.written() };
}

// The cases of tools/headless_check_test.lua and the headless cases of tools/smoke_root_test.lua.
// no reference test: build tool moved from tools/headless_check.lua;
// proof: headless-lua.txt vs headless-zig.txt
test "headless: refuse a real-mode root, a fixture without git init and an existing root" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base = try safe_root.create(arena, testing.io, null);
    defer remove_tree(base);
    const fixture_dir = try safe_root.create(arena, testing.io, null);
    defer remove_tree(fixture_dir);
    const existing = try safe_root.create(arena, testing.io, null);
    defer remove_tree(existing);
    const gui = try common.join(arena, &.{ base, "ymir" });
    try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = gui, .data = "" });
    const missing = try common.join(arena, &.{ base, "no-server" });
    const candidate = try common.join(arena, &.{ fixture_dir, "must-not-create-root" });
    const marker = try common.join(arena, &.{ fixture_dir, ".git" });
    const marker_text = "foreign Git marker\n";
    try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = marker, .data = marker_text });
    const sentinel = try common.join(arena, &.{ existing, "sentinel" });
    const sentinel_text = "a file of another owner: the check must leave it as it is\n";
    try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = sentinel, .data = sentinel_text });
    const summary = "headless: 0 passed, 1 failed, 0 skipped\n";

    const real_code, const real = try run_check(arena, &.{
        .{ "YMIR_HEADLESS_REAL", "1" },
        .{ "YMIR_HEADLESS_ROOT", candidate },
        .{ "YMIR_SERVER", missing },
    }, gui, &.{"real_continue"});
    try testing.expectEqual(1, real_code);
    try testing.expectEqualStrings(try arena.print("FAIL setup: refuse YMIR_HEADLESS_ROOT in " ++
        "real mode: {s}; unset it to use a fresh root\n{s}", .{ candidate, summary }), real);
    try testing.expect(!common.exists(testing.io, .cwd(), candidate));

    const no_git_code, const no_git = try run_check(arena, &.{
        .{ "YMIR_HEADLESS_ROOT", fixture_dir },
        .{ "YMIR_SERVER", missing },
    }, gui, &.{"real_continue"});
    try testing.expectEqual(1, no_git_code);
    try testing.expectEqualStrings(try arena.print(
        "FAIL setup: safe-root: {s}: the fixture project needs its own git init\n{s}",
        .{ fixture_dir, summary },
    ), no_git);
    const kept = try Io.Dir.cwd().readFileAlloc(testing.io, marker, arena, .limited(64));
    try testing.expectEqualStrings(marker_text, kept);

    const existing_code, const refused = try run_check(arena, &.{
        .{ "YMIR_HEADLESS_ROOT", existing },
    }, gui, &.{"fixture_sessions"});
    try testing.expectEqual(1, existing_code);
    try testing.expectEqualStrings(try arena.print(
        "FAIL setup: refuse existing or unavailable root: {s}\n{s}",
        .{ existing, summary },
    ), refused);
    const left = try Io.Dir.cwd().readFileAlloc(testing.io, sentinel, arena, .limited(128));
    try testing.expectEqualStrings(sentinel_text, left);
}

// The suite_paths case of tools/headless_check_test.lua.
// no reference test: build tool moved from tools/headless_check.lua;
// proof: headless-lua.txt vs headless-zig.txt
test "headless: a script by name and by a suite path with . and .. parts, and a SKIP line" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var environ: std.process.Environ.Map = .init(arena);
    var out_writer: Io.Writer.Allocating = .init(arena);
    var ctx: Ctx = .{
        .arena = arena,
        .gpa = testing.allocator,
        .io = testing.io,
        .out = .{ .out = &out_writer.writer, .err = &out_writer.writer },
        .environ = &environ,
        .cwd = try std.process.currentPathAlloc(testing.io, arena),
        .clock = .now(testing.io, .awake),
    };
    ctx.folder = try absolute(&ctx, FOLDER);
    const file = try common.join(arena, &.{ ctx.folder, "fixture_sessions.txt" });
    const by_path = try common.join(arena, &.{
        ctx.cwd, "./ui/gui/testdata/headless/../headless/fixture_sessions.txt",
    });
    for ([_][]const u8{ "fixture_sessions", by_path }) |form| {
        const short, const found = try suite_name(&ctx, form) orelse return error.NoScript;
        try testing.expectEqualStrings("fixture_sessions", short);
        try testing.expectEqualStrings(file, found);
    }
    try testing.expectEqual(null, try suite_name(&ctx, "no_such_script"));
    const entry = skip_entry("  btw : 2026-12-03 product-defect : the mode picker \r").?;
    try testing.expectEqualStrings("btw", entry.name);
    try testing.expectEqualStrings("2026-12-03", entry.date);
    try testing.expectEqual(SkipClass.product_defect, entry.class);
    try testing.expectEqualStrings("the mode picker", entry.reason);
    try testing.expectEqual(null, skip_entry("btw:"));
    try testing.expectEqual(null, skip_entry("btw: the mode picker"));
    try testing.expectEqual(null, skip_entry("btw: 2026-12-03 unknown-class: reason"));
    try testing.expectEqual(null, skip_entry("btw: 2026-02-30 product-defect: bad date"));
    try testing.expectEqual(4242, loopback_port("http://127.0.0.1:4242/v1").?);
    try testing.expectEqual(null, loopback_port("http://127.0.0.1:70000/v1"));
    try testing.expectEqual(
        [4]u64{ 3, 2, 1, 0 },
        view_counts("views: 3 builds, 2 replays, 1 compares, 0 mismatches").?,
    );
}

test "headless: leak on stderr fails the script and summary lists slowest" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base = try safe_root.create(arena, testing.io, null);
    defer remove_tree(base);
    const gui = try common.join(arena, &.{ base, "ymir" });
    const server = try common.join(arena, &.{ base, "ymir-server" });
    const leak = "error(SafeAllocator): leaked [addr: 1, len: 64] allocated at:";
    const script_body = try arena.print("#!/bin/sh\necho '{s}' >&2\nexit 0\n", .{leak});
    try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = gui, .data = script_body });
    try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = server, .data = "" });
    const gui_file = try Io.Dir.cwd().openFile(testing.io, gui, .{});
    defer gui_file.close(testing.io);
    try gui_file.setPermissions(testing.io, .executable_file);
    var environ: std.process.Environ.Map = .init(arena);
    var out_writer: Io.Writer.Allocating = .init(arena);
    var err_writer: Io.Writer.Allocating = .init(arena);
    var ctx: Ctx = .{
        .arena = arena,
        .gpa = testing.allocator,
        .io = testing.io,
        .out = .{ .out = &out_writer.writer, .err = &err_writer.writer },
        .environ = &environ,
        .cwd = try std.process.currentPathAlloc(testing.io, arena),
        .clock = .now(testing.io, .awake),
    };
    const code = try check(&ctx, gui, &.{"stop_marker"});
    try testing.expectEqual(1, code);
    try testing.expect(std.mem.find(u8, out_writer.written(), "stop_marker") != null);
    try testing.expect(std.mem.find(u8, out_writer.written(), leak) != null);
    try testing.expect(std.mem.find(u8, out_writer.written(), "headless slowest:") != null);
}

fn make_fake_gui(arena: Allocator, dir: []const u8, body_text: []const u8) ![]const u8 {
    const gui = try common.join(arena, &.{ dir, "ymir" });
    const server = try common.join(arena, &.{ dir, "ymir-server" });
    try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = gui, .data = body_text });
    try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = server, .data = "" });
    const file = try Io.Dir.cwd().openFile(testing.io, gui, .{});
    defer file.close(testing.io);
    try file.setPermissions(testing.io, .executable_file);
    return gui;
}

test "headless: over budget fails with both numbers and times file records scripts" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base = try safe_root.create(arena, testing.io, null);
    defer remove_tree(base);
    const gui = try make_fake_gui(arena, base, "#!/bin/sh\nexit 0\n");
    const times_file = try common.join(arena, &.{ base, "headless-times.txt" });
    var environ: std.process.Environ.Map = .init(arena);
    var out_writer: Io.Writer.Allocating = .init(arena);
    var err_writer: Io.Writer.Allocating = .init(arena);
    var ctx: Ctx = .{
        .arena = arena,
        .gpa = testing.allocator,
        .io = testing.io,
        .out = .{ .out = &out_writer.writer, .err = &err_writer.writer },
        .environ = &environ,
        .cwd = try std.process.currentPathAlloc(testing.io, arena),
        .clock = .now(testing.io, .awake),
        .fake_elapsed_ms = 80,
        .budget_ms = 20,
        .times_path = times_file,
    };
    const code = try check(&ctx, gui, &.{"stop_marker"});
    try testing.expectEqual(1, code);
    const out = out_writer.written();
    try testing.expect(std.mem.find(u8, out, "FAIL stop_marker") != null);
    try testing.expect(std.mem.find(u8, out, "over budget (") != null);
    try testing.expect(std.mem.find(u8, out, " > 0.020s)") != null);
    try testing.expect(std.mem.find(u8, out, "headless times: sum ") != null);
    try testing.expect(std.mem.find(u8, out, "headless slowest:\n  stop_marker ") != null);
    const saved = try Io.Dir.cwd().readFileAlloc(testing.io, times_file, arena, .limited(4096));
    try testing.expect(std.mem.find(u8, saved, "# script\tms\tstatus\n") != null);
    try testing.expect(std.mem.find(u8, saved, "stop_marker\t") != null);
    try testing.expect(std.mem.find(u8, saved, "\tfail\n") != null);
    try testing.expect(std.mem.find(u8, saved, "# sum_ms=") != null);
}

test "headless: slowest list orders scripts and lists SKIP lines older than 14 days" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base = try safe_root.create(arena, testing.io, null);
    defer remove_tree(base);
    const skip_path = try common.join(arena, &.{ base, "SKIP" });
    try Io.Dir.cwd().writeFile(testing.io, .{
        .sub_path = skip_path,
        .data = "# header\n" ++
            "fresh: 2026-11-21 product-defect: at 14 days\n" ++
            "old_one: 2026-11-20 script-timing: at 15 days\n" ++
            "very_old: 2026-10-01 real-resource: at 65 days\n",
    });
    var environ: std.process.Environ.Map = .init(arena);
    var out_writer: Io.Writer.Allocating = .init(arena);
    var err_writer: Io.Writer.Allocating = .init(arena);
    var ctx: Ctx = .{
        .arena = arena,
        .gpa = testing.allocator,
        .io = testing.io,
        .out = .{ .out = &out_writer.writer, .err = &err_writer.writer },
        .environ = &environ,
        .cwd = base,
        .folder = base,
        .clock = .now(testing.io, .awake),
        .today_day = parse_date_day("2026-12-05").?,
    };
    const skips = try read_skips(&ctx);
    try testing.expectEqual(3, skips.count());
    try ctx.timings.appendSlice(arena, &.{
        .{ .name = "fast_one", .elapsed_ms = 250, .status = .ok },
        .{ .name = "slow_one", .elapsed_ms = 3400, .status = .ok },
        .{ .name = "mid_one", .elapsed_ms = 1100, .status = .ok },
    });
    try write_timing_summary(&ctx);
    try write_stale_skips(&ctx);
    const out = out_writer.written();
    const slow_idx = std.mem.find(u8, out, "  slow_one 3.40s\n").?;
    const mid_idx = std.mem.find(u8, out, "  mid_one 1.10s\n").?;
    const fast_idx = std.mem.find(u8, out, "  fast_one 0.25s\n").?;
    try testing.expect(slow_idx < mid_idx and mid_idx < fast_idx);
    try testing.expect(std.mem.find(u8, out, "headless stale SKIP (> 14d): 2\n") != null);
    try testing.expect(
        std.mem.find(u8, out, "  old_one (2026-11-20, 15d, script-timing)\n") != null,
    );
    try testing.expect(
        std.mem.find(u8, out, "  very_old (2026-10-01, 65d, real-resource)\n") != null,
    );
    try testing.expect(std.mem.find(u8, out, "fresh") == null);
    const cli = try parse_cli(&.{
        "headless_check", "ymir", "--jobs", "2", "--times", "/tmp/t.txt", "--budget-ms", "5000",
        "stop_marker",
    });
    try testing.expectEqual(2, cli.jobs_max);
    try testing.expectEqualStrings("/tmp/t.txt", cli.times_path.?);
    try testing.expectEqual(5000, cli.budget_ms);
    try testing.expectEqual(1, cli.scripts.len);
    try testing.expectError(error.Usage, parse_cli(&.{ "headless_check", "ymir", "--bad", "1" }));
}

test "headless: debug mode gets debug budget and timeout while --budget-ms overrides" {
    const debug_cli = try parse_cli(&.{ "headless_check", "ymir", "--mode", "debug" });
    try testing.expectEqual(BuildMode.debug, debug_cli.mode);
    try testing.expectEqual(DEBUG_BUDGET_MS, debug_cli.budget_ms);
    try testing.expectEqual(DEBUG_TIMEOUT_S, debug_cli.timeout_s);
    for ([_][]const u8{ "safe", "fast", "small" }) |mode| {
        const rel = try parse_cli(&.{ "headless_check", "ymir", "--mode", mode });
        try testing.expectEqual(RELEASE_BUDGET_MS, rel.budget_ms);
        try testing.expectEqual(RELEASE_TIMEOUT_S, rel.timeout_s);
    }
    const override_after = try parse_cli(&.{
        "headless_check", "ymir", "--mode", "debug", "--budget-ms", "7500",
    });
    try testing.expectEqual(7500, override_after.budget_ms);
    try testing.expectEqual(DEBUG_TIMEOUT_S, override_after.timeout_s);
    const override_before = try parse_cli(&.{
        "headless_check", "ymir", "--budget-ms", "7500", "--mode", "debug",
    });
    try testing.expectEqual(7500, override_before.budget_ms);
    try testing.expectEqual(DEBUG_TIMEOUT_S, override_before.timeout_s);
    try testing.expectError(
        error.Usage,
        parse_cli(&.{ "headless_check", "ymir", "--mode", "bogus" }),
    );
}

test {
    _ = fixture;
}
