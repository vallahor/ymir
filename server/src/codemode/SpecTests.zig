//! Speculative tests{}: a codemode script that ends with edits and no later tests{} starts the
//! predicted tests{} (the session's last tests{} runner command, else the packages of the
//! edited files) as a background bash job of the session while the model writes its next turn.
//! It sends no event, costs no budget and writes nothing to the session history: nothing
//! reports it. The next tests{} with the same runner command claims it when the tree's print is
//! the one it started on: its one bash call then waits for the job's log and gives that log and
//! exit code in place of a new run, so the parse, the failures and the red-green record are the
//! claiming call's. Any other tests{}, any bash call (a build: what the tree does not show), a
//! changed tree or a new speculation ends it. `YMIR_SPEC_TESTS=0` turns it off.
//!
//! The start runs on its own thread; the session joins it before the next script runs and
//! before the session ends, so the fields need no lock.
const SpecTests = @This();

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const catalog_module = @import("catalog.zig");
const checks_config = @import("checks_config.zig");
const tree_print = @import("../agent/tree_print.zig");

/// The edited paths a script keeps for the prediction.
pub const EDITS_MAX = 64;
/// A discarded run gets TERM (the runner's cleanup), then KILL after this.
pub const GRACE_S = 3;
/// The speculative run's log name: `<log_dir>/tests-spec-<hex>.txt`, its exit in `.rc`.
pub const LOG_NAME = "tests-spec";
/// The switch: this value of the variable turns the speculation off.
pub const ENV_NAME = "YMIR_SPEC_TESTS";
/// The bytes of a bash job id ("b" and a number).
const JOB_ID_MAX = 16;

/// The start's thread (null: none).
thread: ?std.Thread = null,
/// The running speculative job's id ("" none) and its shell's pid (0 none).
job: [JOB_ID_MAX]u8 = @splat(0),
job_len: u8 = 0,
pid: i32 = 0,
/// The runner command the job runs, and its log (owned).
key: []u8 = &.{},
log: []u8 = &.{},
/// The tree's print at the start.
print: tree_print.Print = .{},
/// The runner command of the session's last tests{} and its time limit (owned; "" none).
last: []u8 = &.{},
last_timeout_s: i64 = 0,
/// The paths the running script edited (owned) and whether a tests{} ran after them.
edits: [EDITS_MAX][]u8 = undefined,
edits_len: u8 = 0,
tested: bool = false,

/// What a claim and a discard reach during one script: the state and the session's tools.
pub const Link = struct {
    /// The session speculates now (mode, role, switch): a start, an edit's path and the last
    /// tests{} are kept only then; a claim and a discard reach a run that started before.
    on: bool,
    state: *SpecTests,
    gpa: Allocator,
    io: std.Io,
    catalog: catalog_module.Catalog,
    root: []const u8,
};

/// A started speculative run, for `started`.
pub const Started = struct {
    job: []const u8,
    pid: i32,
    key: []const u8,
    log: []const u8,
    print: tree_print.Print,
};

/// Whether the environment turns the speculation off.
pub fn off(env: ?std.process.Environ.Map) bool {
    const map = env orelse return false;
    const v = map.get(ENV_NAME) orelse return false;
    return std.mem.eql(u8, v, "0");
}

/// Keeps the path of an edit or write of the running script (tried or done).
pub fn note_edit(spec: *SpecTests, gpa: Allocator, path: []const u8) Allocator.Error!void {
    spec.tested = false;
    if (path.len == 0) return;
    if (spec.edits_len >= EDITS_MAX) return;
    spec.edits[spec.edits_len] = try gpa.dupe(u8, path);
    spec.edits_len += 1;
}

/// The edits of the script that ended, when it ran no tests{} after them; else none.
pub fn pending(spec: *const SpecTests) []const []u8 {
    if (spec.tested) return &.{};
    return spec.edits[0..spec.edits_len];
}

/// Forgets the script's edits (the start took what it needs).
pub fn clear_edits(spec: *SpecTests, gpa: Allocator) void {
    for (spec.edits[0..spec.edits_len]) |path| gpa.free(path);
    spec.edits_len = 0;
    spec.tested = false;
}

/// Keeps the runner command of a tests{} call: the next prediction.
pub fn set_last(
    spec: *SpecTests,
    gpa: Allocator,
    command: []const u8,
    timeout_s: i64,
) Allocator.Error!void {
    const copy = try gpa.dupe(u8, command);
    gpa.free(spec.last);
    spec.last = copy;
    spec.last_timeout_s = timeout_s;
}

/// Notes one call of the running script: a bash call (not a git query) ends the speculative
/// run, an edit or a write keeps its path.
pub fn note_call(
    link: Link,
    arena: Allocator,
    name: []const u8,
    args_json: []const u8,
    purpose: catalog_module.BashPurpose,
) Allocator.Error!void {
    const kind = @import("../harness/catalog.zig").kind_of(name) orelse return;
    switch (kind) {
        .bash => switch (purpose) {
            .tool, .test_runner => try discard(link, arena),
            .git_query => {},
        },
        .edit, .write => {
            if (!link.on) return;
            const Args = struct { path: []const u8 = "" };
            const args = std.json.parseFromSliceLeaky(Args, arena, args_json, .{
                .ignore_unknown_fields = true,
            }) catch Args{};
            try link.state.note_edit(link.gpa, args.path);
        },
        .read, .grep, .find, .ls => {},
    }
}

/// Waits for the start's thread (none: nothing). Never on that thread.
pub fn join(spec: *SpecTests) void {
    const thread = spec.thread orelse return;
    thread.join();
    spec.thread = null;
}

/// Records a started run (the start's thread).
pub fn started(spec: *SpecTests, gpa: Allocator, run: Started) Allocator.Error!void {
    assert(spec.job_len == 0);
    if (run.job.len == 0 or run.job.len > JOB_ID_MAX) return;
    const key = try gpa.dupe(u8, run.key);
    errdefer gpa.free(key);
    const log = try gpa.dupe(u8, run.log);
    @memcpy(spec.job[0..run.job.len], run.job);
    spec.job_len = @intCast(run.job.len);
    spec.pid = run.pid;
    spec.key = key;
    spec.log = log;
    spec.print = run.print;
}

pub fn running(spec: *const SpecTests) bool {
    return spec.job_len > 0;
}

/// The tests{} of runner command `command`: when the speculative run is the same command on
/// the same tree, the bash command that takes its result (in `arena`): it waits for the run's
/// exit file while its shell lives, then prints its log and exits with its code; a run that
/// died with no exit runs the command itself (as a job that ended with no exit file). Null:
/// no claim; any other speculative run ends.
pub fn claim(
    link: Link,
    arena: Allocator,
    command: []const u8,
) Allocator.Error!?[]const u8 {
    const spec = link.state;
    if (!spec.running()) return null;
    if (!std.mem.eql(u8, command, spec.key) or
        try tree_print.changed(link.gpa, link.io, link.root, spec.print))
    {
        try discard(link, arena);
        return null;
    }
    const rc_path = try arena.print("{s}.rc", .{spec.log});
    const status = try job_call(link, arena, try std.json.Stringify.valueAlloc(
        arena,
        .{ .job = spec.job[0..spec.job_len], .status_only = true },
        .{},
    ));
    const Status = struct { state: []const u8 = "" };
    const state = std.json.parseFromSliceLeaky(Status, arena, status, .{
        .ignore_unknown_fields = true,
    }) catch Status{};
    const has_rc = if (std.Io.Dir.cwd().access(link.io, rc_path, .{})) |_| true else |_| false;
    // Ended with no exit file: killed. Its command runs direct.
    const running_now = std.meta.stringToEnum(enum { running }, state.state) != null;
    if (!running_now and !has_rc) {
        try discard(link, arena);
        return null;
    }
    if (spec.pid <= 0) {
        try discard(link, arena);
        return null;
    }
    const rc = try checks_config.shell_quote(arena, rc_path);
    const log = try checks_config.shell_quote(arena, spec.log);
    // The bash output is the tests{} log (03 B4): the run's log and exit, else its own run.
    const claimed = try arena.print(
        "while [ ! -f {s} ] && kill -0 {d} 2>/dev/null; do sleep 0.05; done; " ++
            "if [ -f {s} ]; then cat {s}; exit \"$(cat {s})\"; else {s}; fi",
        .{ rc, spec.pid, rc, log, rc, command },
    );
    spec.forget(link.gpa); // claimed: its job ends by itself
    return claimed;
}

/// Ends the speculative run: TERM to its process group (the runner's cleanup), up to GRACE_S
/// for its end, then the job's kill.
pub fn discard(link: Link, arena: Allocator) Allocator.Error!void {
    const spec = link.state;
    if (!spec.running()) return spec.forget(link.gpa);
    const job = spec.job[0..spec.job_len];
    if (spec.pid > 0 and builtin.os.tag != .windows) {
        // A group that is gone already has nothing to end.
        std.posix.kill(-spec.pid, .TERM) catch |err| switch (err) {
            error.ProcessNotFound, error.PermissionDenied, error.Unexpected => {},
        };
        _ = try job_call(link, arena, try std.json.Stringify.valueAlloc(
            arena,
            .{ .job = job, .wait = GRACE_S, .status_only = true },
            .{},
        ));
    }
    _ = try job_call(link, arena, try std.json.Stringify.valueAlloc(
        arena,
        .{ .job = job, .kill = true, .status_only = true },
        .{},
    ));
    spec.forget(link.gpa);
}

/// One status call on the job: no event, no record. Its details ("" with no bash).
fn job_call(link: Link, arena: Allocator, args_json: []const u8) Allocator.Error![]const u8 {
    const id = link.catalog.start_with("bash", args_json, .{
        .structured = true,
        .script = true,
        .helper = true,
        .bash_purpose = .test_runner,
    }, &never_stop) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // No bash in this catalog: nothing runs, so nothing ends.
        error.UnknownTool => return "",
    };
    return (try link.catalog.wait(id, arena)).details_json;
}

/// The stop of the speculation's own calls: only the session's end ends its job.
var never_stop: std.atomic.Value(bool) = .init(false);

pub fn never() *const std.atomic.Value(bool) {
    return &never_stop;
}

fn forget(spec: *SpecTests, gpa: Allocator) void {
    gpa.free(spec.key);
    gpa.free(spec.log);
    spec.key = &.{};
    spec.log = &.{};
    spec.job_len = 0;
    spec.pid = 0;
    spec.print = .{};
}

/// Frees the state; the caller joined the thread and ended the job.
pub fn deinit(spec: *SpecTests, gpa: Allocator) void {
    assert(spec.thread == null);
    spec.clear_edits(gpa);
    spec.forget(gpa);
    gpa.free(spec.last);
    spec.* = undefined;
}

/// The runner items (package names) of the edited files: each file in a package's own folder
/// of the runner's first `dirs` pattern (`{arg}`), once each, in `arena`.
pub fn items_of(
    arena: Allocator,
    r: *const checks_config.Runner,
    root: []const u8,
    edits: []const []const u8,
) Allocator.Error![]const []const u8 {
    if (r.dirs.len == 0 or std.mem.find(u8, r.dirs[0], "{arg}") == null) return &.{};
    var items: std.ArrayList([]const u8) = .empty;
    for (edits) |path| {
        var rel = path;
        if (root.len > 0 and std.mem.startsWith(u8, rel, root) and rel.len > root.len and
            rel[root.len] == '/') rel = rel[root.len + 1 ..];
        while (std.mem.startsWith(u8, rel, "./")) rel = rel[2..];
        const slash = std.mem.findScalarLast(u8, rel, '/') orelse continue;
        if (slash == 0) continue;
        const dir = rel[0..slash];
        const item = checks_config.package_name(r.dirs, dir);
        const package = try std.mem.replaceOwned(u8, arena, r.dirs[0], "{arg}", item);
        if (!std.mem.eql(u8, package, dir)) continue; // only a file in a package's own folder
        const seen = for (items.items) |x| {
            if (std.mem.eql(u8, x, item)) break true;
        } else false;
        if (!seen) try items.append(arena, item);
    }
    return items.items;
}
