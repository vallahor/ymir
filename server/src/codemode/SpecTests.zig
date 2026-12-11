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
//! before the session ends. Stream run threads of the same session reach the state during a
//! start, so it has two locks: `mutex` for the run, the last tests{} and the edits (the start
//! holds it from its discard to its record), and `thread_mutex` for the start's thread.
const SpecTests = @This();

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const catalog_module = @import("catalog.zig");
const checks_config = @import("checks_config.zig");
const tree_print = @import("../agent/tree_print.zig");
const TestReuse = @import("../harness/TestReuse.zig");
const bash = @import("../harness/bash.zig");
const ChangedFiles = @import("../harness/changed_files.zig");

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

/// Guards the running speculative job and `last`.
mutex: std.Io.Mutex = .init,
/// Guards `edits` and `tested` (never contends with `spec_start_run`).
edits_mutex: std.Io.Mutex = .init,
/// Guards `pending_edits` and `worker_active` (leaf lock, never held across join).
thread_mutex: std.Io.Mutex = .init,
/// Serializes joining and spawning `thread` (always acquired before `thread_mutex`).
join_mutex: std.Io.Mutex = .init,
/// The start's worker thread (null: none).
thread: ?std.Thread = null,
/// True while the worker thread has not exited its pending-edits loop.
worker_active: bool = false,
/// Latest queued edits waiting for the worker thread to pick up.
pending_edits: ?Edits = null,
pending_edits_gen: u64 = 0,
/// Monotonic counter bumped on every edit, new start, or discard so obsolete starts bail early.
pending_gen: std.atomic.Value(u64) = .init(0),
/// The running speculative job's id ("" none) and its shell's pid (0 none).
job: [JOB_ID_MAX]u8 = @splat(0),
job_len: u8 = 0,
pid: i32 = 0,
/// The runner command the job runs, and its log (owned).
key: []u8 = &.{},
log: []u8 = &.{},
/// The tree's print at the start.
print: tree_print.Print = .{},
reuse_stamp: ?TestReuse.Stamp = null,
/// The `pending_gen` value this recorded run was started for.
started_gen: u64 = 0,
/// The runner command of the session's last tests{} and its time limit (owned; "" none).
last: []u8 = &.{},
last_timeout_s: i64 = 0,
/// The paths the running script edited and whether a tests{} ran after them.
edits: Edits = .{},
tested: bool = false,

/// Edited paths (owned): the state's, then the start's that took them.
pub const Edits = struct {
    paths: [EDITS_MAX][]u8 = undefined,
    len: u8 = 0,

    pub fn slice(edits: *const Edits) []const []u8 {
        return edits.paths[0..edits.len];
    }

    pub fn deinit(edits: *Edits, gpa: Allocator) void {
        for (edits.slice()) |path| gpa.free(path);
        edits.len = 0;
    }
};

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
    git_env: ?*const std.process.Environ.Map = null,
    index_cache: ?*ChangedFiles = null,
};

/// A started speculative run, for `started`.
pub const Started = struct {
    job: []const u8,
    pid: i32,
    key: []const u8,
    log: []const u8,
    print: tree_print.Print,
    reuse_stamp: ?TestReuse.Stamp = null,
    gen: u64 = 0,
};

/// Whether the environment turns the speculation off.
pub fn off(env: ?std.process.Environ.Map) bool {
    const map = env orelse return false;
    const v = map.get(ENV_NAME) orelse return false;
    return std.mem.eql(u8, v, "0");
}

/// Keeps the path of an edit or write of the running script (tried or done).
pub fn note_edit(
    spec: *SpecTests,
    gpa: Allocator,
    io: std.Io,
    path: []const u8,
) Allocator.Error!void {
    _ = spec.pending_gen.fetchAdd(1, .acq_rel);
    spec.edits_mutex.lockUncancelable(io);
    defer spec.edits_mutex.unlock(io);
    spec.tested = false;
    if (path.len == 0) return;
    if (spec.edits.len >= EDITS_MAX) return;
    spec.edits.paths[spec.edits.len] = try gpa.dupe(u8, path);
    spec.edits.len += 1;
}

/// Notes a tests{} call: the edits before it need no speculative run.
pub fn note_tested(spec: *SpecTests, io: std.Io) void {
    spec.edits_mutex.lockUncancelable(io);
    defer spec.edits_mutex.unlock(io);
    spec.tested = true;
}

/// The edits of the script that ended, when it ran no tests{} after them (else none, freed);
/// the state keeps no edit after it.
pub fn take_edits(spec: *SpecTests, gpa: Allocator, io: std.Io) Edits {
    spec.edits_mutex.lockUncancelable(io);
    defer spec.edits_mutex.unlock(io);
    defer spec.tested = false;
    if (spec.tested) {
        spec.edits.deinit(gpa);
        return .{};
    }
    const taken = spec.edits;
    spec.edits = .{};
    return taken;
}

/// True when a newer edit, start, cancel, or discard superseded generation `gen`.
pub fn is_superseded(spec: *const SpecTests, gen: u64) bool {
    return spec.pending_gen.load(.acquire) != gen;
}

/// Cancels any pending or in-flight speculative start so teardown or discard spawns no new work.
pub fn cancel(spec: *SpecTests, gpa: Allocator, io: std.Io) void {
    _ = spec.pending_gen.fetchAdd(1, .acq_rel);
    spec.thread_mutex.lockUncancelable(io);
    if (spec.pending_edits) |*old| {
        old.deinit(gpa);
        spec.pending_edits = null;
    }
    spec.thread_mutex.unlock(io);
}

/// Keeps the runner command of a tests{} call: the next prediction.
pub fn set_last(
    spec: *SpecTests,
    gpa: Allocator,
    io: std.Io,
    command: []const u8,
    timeout_s: i64,
) Allocator.Error!void {
    spec.mutex.lockUncancelable(io);
    defer spec.mutex.unlock(io);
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
        .bash, .powershell => switch (purpose) {
            .tool, .test_runner => try discard(link, arena),
            .spec_test, .git_query, .refs_scan => {},
        },
        .edit, .write => {
            if (!link.on) return;
            const Args = struct { path: []const u8 = "" };
            const args = std.json.parseFromSliceLeaky(Args, arena, args_json, .{
                .ignore_unknown_fields = true,
            }) catch Args{};
            try link.state.note_edit(link.gpa, link.io, args.path);
        },
        .read, .grep, .find, .ls => {},
    }
}

/// Waits for the start's thread (none: nothing). Never on that thread.
pub fn join(spec: *SpecTests, io: std.Io) void {
    spec.join_mutex.lockUncancelable(io);
    defer spec.join_mutex.unlock(io);
    spec.join_locked();
}

const PendingWork = struct { edits: Edits, gen: u64 };

fn pop_pending(spec: *SpecTests, io: std.Io) ?PendingWork {
    spec.thread_mutex.lockUncancelable(io);
    defer spec.thread_mutex.unlock(io);
    if (spec.pending_edits) |edits| {
        const gen = spec.pending_edits_gen;
        spec.pending_edits = null;
        return .{ .edits = edits, .gen = gen };
    }
    spec.worker_active = false;
    return null;
}

/// Hands `edits` to the speculative start worker without blocking on an in-flight start.
pub fn start(
    spec: *SpecTests,
    gpa: Allocator,
    io: std.Io,
    comptime start_main: fn (*anyopaque, Edits, u64) void,
    context: *anyopaque,
    edits: Edits,
) void {
    const gen = spec.pending_gen.fetchAdd(1, .acq_rel) + 1;
    {
        spec.thread_mutex.lockUncancelable(io);
        if (spec.pending_edits) |*old| old.deinit(gpa);
        spec.pending_edits = edits;
        spec.pending_edits_gen = gen;
        if (spec.worker_active) {
            spec.thread_mutex.unlock(io);
            return;
        }
        spec.thread_mutex.unlock(io);
    }
    spec.join_mutex.lockUncancelable(io);
    defer spec.join_mutex.unlock(io);
    spec.join_locked();
    spec.thread_mutex.lockUncancelable(io);
    if (spec.worker_active or spec.pending_edits == null) {
        spec.thread_mutex.unlock(io);
        return;
    }
    spec.worker_active = true;
    spec.thread_mutex.unlock(io);

    const Worker = struct {
        fn run(s: *SpecTests, wio: std.Io, ctx: *anyopaque) void {
            while (s.pop_pending(wio)) |work| {
                start_main(ctx, work.edits, work.gen);
            }
        }
    };
    spec.thread = std.Thread.spawn(.{}, Worker.run, .{ spec, io, context }) catch null;
    if (spec.thread == null) {
        spec.thread_mutex.lockUncancelable(io);
        spec.worker_active = false;
        if (spec.pending_edits) |*old| {
            old.deinit(gpa);
            spec.pending_edits = null;
        }
        spec.thread_mutex.unlock(io);
    }
}

fn join_locked(spec: *SpecTests) void {
    const thread = spec.thread orelse return;
    thread.join();
    spec.thread = null;
}

/// Takes the state's lock: the start holds it from its discard to its record.
pub fn lock(spec: *SpecTests, io: std.Io) void {
    spec.mutex.lockUncancelable(io);
}

pub fn unlock(spec: *SpecTests, io: std.Io) void {
    spec.mutex.unlock(io);
}

/// Records a started run (the start's thread, with the lock).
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
    spec.reuse_stamp = run.reuse_stamp;
    spec.started_gen = run.gen;
}

/// Whether a run is kept: with the lock, or after every thread of the session ended.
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
    const taken = (try take(link, arena, command)) orelse return null;
    const rc = try checks_config.shell_quote(arena, try arena.print("{s}.rc", .{taken.log}));
    const log = try checks_config.shell_quote(arena, taken.log);
    // The bash output is the tests{} log (03 B4): the run's log and exit, else its own run.
    return try arena.print(
        "while [ ! -f {s} ] && kill -0 {d} 2>/dev/null; do sleep 0.05; done; " ++
            "if [ -f {s} ]; then cat {s}; exit \"$(cat {s})\"; else {s}; fi",
        .{ rc, taken.pid, rc, log, rc, command },
    );
}

/// The test_run command of runner command `key` with its log `log` (`direct`: its own
/// command): when the speculative run is the same command on the same tree, the command that
/// takes its result (in `arena`). It waits for the run's exit while its shell lives, then
/// copies the run's log and exit file to `log` and `log.rc`; a run that died with no exit runs
/// `direct`. Null: no claim; any other speculative run ends.
pub fn claim_log(
    link: Link,
    arena: Allocator,
    key: []const u8,
    log: []const u8,
    direct: []const u8,
) Allocator.Error!?Claim {
    const taken = (try take(link, arena, key)) orelse return null;
    const rc = try checks_config.shell_quote(arena, try arena.print("{s}.rc", .{taken.log}));
    const shell = try arena.print(
        "while [ ! -f {s} ] && kill -0 {d} 2>/dev/null; do sleep 0.05; done; " ++
            "if [ -f {s} ]; then cp {s} {s} && cp {s} {s}; else {s}; fi",
        .{
            rc,
            taken.pid,
            rc,
            try checks_config.shell_quote(arena, taken.log),
            try checks_config.shell_quote(arena, log),
            rc,
            try checks_config.shell_quote(arena, try arena.print("{s}.rc", .{log})),
            direct,
        },
    );
    return .{ .shell = shell, .reuse = taken.reuse };
}

pub const Claim = struct {
    shell: []const u8,
    reuse: ?ReuseProof,
};

const ReuseProof = struct { stamp: TestReuse.Stamp, job: u32 };

/// A claimed speculative run: its shell's pid and its log (in the claim's arena).
const Taken = struct { pid: i32, log: []const u8, reuse: ?ReuseProof };

/// The speculative run of `command` on this tree, which the state then forgets (its job ends by
/// itself). Null: none, or it ended with no exit file; any other run ends.
fn take(link: Link, arena: Allocator, command: []const u8) Allocator.Error!?Taken {
    const spec = link.state;
    spec.join(link.io);
    spec.lock(link.io);
    defer spec.unlock(link.io);
    if (!spec.running()) return null;
    const tree: tree_print.Tree = .{
        .io = link.io,
        .cwd = link.root,
        .git_env = link.git_env,
        .index_cache = link.index_cache,
    };
    if (spec.is_superseded(spec.started_gen) or
        !std.mem.eql(u8, command, spec.key) or
        try tree.differs(link.gpa, spec.print))
    {
        try drop_locked(link, arena);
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
        try drop_locked(link, arena);
        return null;
    }
    if (spec.pid <= 0) {
        try drop_locked(link, arena);
        return null;
    }
    const number = bash.job_number_of(spec.job[0..spec.job_len]);
    const taken: Taken = .{
        .pid = spec.pid,
        .log = try arena.dupe(u8, spec.log),
        .reuse = if (spec.reuse_stamp) |stamp| if (number) |job| .{
            .stamp = stamp,
            .job = job,
        } else null else null,
    };
    spec.forget(link.gpa); // claimed: its job ends by itself
    return taken;
}

/// Ends the speculative run after the start's thread: see `drop_locked`.
pub fn discard(link: Link, arena: Allocator) Allocator.Error!void {
    const spec = link.state;
    spec.cancel(link.gpa, link.io);
    spec.join(link.io);
    spec.lock(link.io);
    defer spec.unlock(link.io);
    try drop_locked(link, arena);
}

/// Ends a speculative bash job: TERM to its process group (the runner's cleanup), up to GRACE_S
/// for its end, then the job's kill.
pub fn kill_job(
    link: Link,
    arena: Allocator,
    job: []const u8,
    pid: i32,
) Allocator.Error!void {
    if (job.len == 0) return;
    if (pid > 0 and builtin.os.tag != .windows) {
        // A group that is gone already has nothing to end.
        std.posix.kill(-pid, .TERM) catch |err| switch (err) {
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
}

/// Ends the speculative run (the caller holds the lock): TERM to its process group (the
/// runner's cleanup), up to GRACE_S for its end, then the job's kill.
pub fn drop_locked(link: Link, arena: Allocator) Allocator.Error!void {
    const spec = link.state;
    if (!spec.running()) return spec.forget(link.gpa);
    try kill_job(link, arena, spec.job[0..spec.job_len], spec.pid);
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
    spec.reuse_stamp = null;
    spec.started_gen = 0;
}

/// Frees the state; the caller joined the thread and ended the job.
pub fn deinit(spec: *SpecTests, gpa: Allocator) void {
    assert(spec.thread == null);
    if (spec.pending_edits) |*pending| pending.deinit(gpa);
    spec.edits.deinit(gpa);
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
