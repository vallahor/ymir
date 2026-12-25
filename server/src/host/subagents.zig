//! The host side of the subagents: one scheduler per project, run on the host's loop thread.
//! The host's bell (a UDP socket on 127.0.0.1) is a loop source: a ring makes the host read
//! the request rows and the mail of every open project at once. A slice timer reads them
//! too, so a lost ring costs at most `bell.SLICE_MS`. Worktree preparation and cleanup
//! checks run on the host's pool, off the request path; their end comes back through the
//! pool's signal.

const std = @import("std");
const builtin = @import("builtin");
const c = std.c;
const host = @import("host.zig");
const host_peer = @import("peer.zig");
const runners = @import("runners.zig");
const Host = host.Host;
const store = @import("../store/store.zig");
const db_module = @import("../subagent/db.zig");
const Scheduler = @import("../subagent/scheduler.zig");
const git_exec = @import("../subagent/git_exec.zig");
const inbox = @import("inbox.zig");
const workflows = @import("workflows.zig");
const requests = @import("../subagent/requests.zig");
const ThinkingLevel = @import("../agent/thinking.zig").Level;
const Prep = @import("../subagent/prep.zig");
const bell_module = @import("../subagent/bell.zig");
const run_module = @import("../subagent/run.zig");
const Actor = @import("../subagent/actor.zig");
const wire = @import("../subagent/wire.zig");
const Child = @import("../process/child.zig");
const proc_tree = @import("../process/proc_tree.zig");
const paths = @import("../platform/paths.zig");
const pin_module = @import("../subagent/pin.zig");
const lifeline = @import("../platform/lifeline.zig");
const cleanup_module = @import("../subagent/cleanup.zig");
const housekeeping = @import("../subagent/housekeeping.zig");
const lifetime = @import("../subagent/lifetime.zig");
const branch_ledger = @import("../subagent/branch_ledger.zig");
const retention = @import("../subagent/retention.zig");
const subagent_name = @import("../subagent/subagent_name.zig");
const created_paths = @import("../subagent/created_paths.zig");
const protocol = @import("../wire/protocol.zig");
const codec = @import("../wire/codec.zig");
const frame = @import("../wire/frame.zig");
const limit_module = @import("../subagent/limit.zig");
const limits_module = @import("../subagent/limits.zig");
const plugin_host = @import("../plugin/host.zig");
const plugin_consent = @import("../plugin/consent.zig");
const providers_descriptor = @import("../providers/descriptor.zig");
const subagent_info = @import("../subagent/info.zig");
const prices = @import("../spend/prices.zig");
const ymir_db_module = @import("../store/ymir_db.zig");
const workflow_check_hook = @import("../workflow/check_hook.zig");
const workflow_remote_dispatch = @import("../workflow/remote_dispatch.zig");
const workflow_runtime = @import("../workflow/runtime.zig");
const Run = run_module.Run;

/// Bell ports one ring reaches at most.
const BELL_PORTS_MAX = 16;
const SLICE_NS: u64 = @as(u64, @intCast(bell_module.SLICE_MS)) * std.time.ns_per_ms;
/// Subagent runner processes at once over all projects: each project's run slots.
pub const PROCS_MAX: u32 = host.PROJECTS_MAX * (Actor.Config{}).slots_max;
/// The longest stdout line of a subagent runner that is kept: its end line has the agent's
/// last text.
const STDOUT_LINE_MAX: u32 = 256 * 1024;
/// The stdout of a subagent runner kept at once: its usage lines are taken as they come, its end
/// line stays until it exits. A child with `stdout_flow` reads only while one more burst fits.
const STDOUT_MAX: u32 = STDOUT_LINE_MAX + wire.TOOL_SNAPSHOT_BYTES_MAX + Child.STDOUT_BURST_MAX;
comptime {
    std.debug.assert(STDOUT_MAX > Child.STDOUT_BURST_MAX);
}
/// The last bytes of a runner's stderr that are kept. A panic's message is the first line of
/// its trace, at about 250 bytes for each frame: the limit holds a trace of about 60 frames.
const STDERR_MAX: u32 = 16 * 1024;
/// A killed subagent runner gets this long to stop before the kill.
const STOP_GRACE_NS: u64 = 2 * std.time.ns_per_s;
/// Passes of `start_pending` per call; the rest waits for the next slice.
const START_PASSES = 4;
const RUN_ID_MAX = host.SESSION_ID_MAX;
/// The error text kept of a runner's output.
const ERROR_MAX = run_module.RESULT_MAX;
/// The text a run gets when a person resumes it with `subagents/resume`.
pub const RESUME_TEXT = "A person resumed you: go on with your task.";
/// Orchestrator root session id inherited by subagent runners for `usage_ledger` subtree rollup.
pub const ROOT_SESSION_ENV = "YMIR_ROOT_SESSION";

/// One subagent runner process. `pending`: the scheduler asked for it; it starts after the
/// scheduler's message (a start inside the message would read a row not yet written).
pub const Proc = struct {
    state: enum { free, pending, running, ended } = .free,
    gen: u32 = 0,
    project: u32 = 0,
    run_id: [RUN_ID_MAX]u8 = undefined,
    run_id_len: u32 = 0,
    child: Child = undefined,
    record: ?host.records.groups.Record = null,
    /// The start failed before a process; null: it did not fail (or did not start yet).
    start_failure: ?StartFailure = null,
    /// The kept stdout was one line too long: the rest of that line is dropped.
    skip_line: bool = false,

    fn id(proc: *const Proc) []const u8 {
        return proc.run_id[0..proc.run_id_len];
    }
};

/// Why a subagent runner did not start before a process existed.
const StartFailure = enum {
    no_binary,
    no_options,

    /// The run's error text.
    fn text(failure: StartFailure) []const u8 {
        return switch (failure) {
            .no_binary => "this host has no subagent runner binary",
            .no_options => "the subagent runner's folder or arguments could not be made",
        };
    }
};

/// The subagents of one project. It must not move while open: the scheduler's seams point at it.
pub const Project = struct {
    open: bool = false,
    h: *Host = undefined,
    index: u32 = 0,
    db: db_module.Db = undefined,
    scheduler: Scheduler = undefined,
    prep: Prep = undefined,
    cleaner: cleanup_module.Cleaner = undefined,
    delete_job: ?housekeeping.Job = null,
    /// The wall time of the last automatic purge of ended runs (`lifetime.purge`).
    purge_at_ms: i64 = 0,
    /// The wall time of the last warning that non-prunable bundles exceed the total limit.
    bundle_limit_warn_at_ms: i64 = 0,
    /// The pinned subagent runner binary of this host's build; empty: the unpinned path.
    exe: [pin_module.PATH_MAX]u8 = undefined,
    exe_len: u32 = 0,
    /// Captured at open, consumed at first subagent start, or closed at project shutdown.
    source: ?pin_module.Source = null,
    /// The trusted and enabled plugins of the project root; their `limit` descriptors decide
    /// on the starts and usage of its runs. Open only with a state folder.
    plugins: plugin_host = undefined,
    plugins_open: bool = false,
    limit_route: limit_module.PluginsRoute = undefined,
    /// Global ymir.db opened read-only for `db_pricer`; null when absent.
    ymir_db: ?db_module.Db = null,
    db_pricer: prices.DbPricer = undefined,
    /// The workflow journal has its tables in `db`.
    journal_ready: bool = false,
    definitions: workflows.Definitions = .{},
    /// The held mail of its sessions, as the clients that listed them know it.
    held: inbox.Counts = .empty,
    /// Asynchronous remote target dispatcher for workflow stages (`WorkflowHooks.dispatch_remote`).
    remote: workflow_remote_dispatch.Dispatcher = undefined,

    /// The binary a subagent runner of this project starts from.
    fn runner_exe(project: *const Project) []const u8 {
        return if (project.exe_len > 0)
            project.exe[0..project.exe_len]
        else
            project.h.config.subagent_exe;
    }
};

const RUNNERS: Scheduler.Runners.VTable = .{ .spawn = spawn, .kill = kill };

/// Marks each slot of `table` closed. Only the `open` flag is written: `open` sets the other
/// fields, so a slot that never opens keeps its pages untouched and out of the host's memory.
pub fn init_table(table: []Project) void {
    for (table) |*entry| entry.open = false;
}

/// Opens the bell and arms the slice timer. Without a bell, the slice alone reads the rows.
pub fn start(h: *Host) void {
    h.bell = bell_module.open(h.io) catch |err| no_bell: {
        std.log.warn("subagents: the host bell did not open: {t}", .{err});
        break :no_bell null;
    };
    if (h.bell) |*bell| {
        h.bell_watch.start(bell, h.loop, host.token(.bell, 0, 0, 0)) catch |err| {
            std.log.warn("subagents: the host bell is not watched: {t}", .{err});
        };
    }
    arm_slice(h);
}

/// Closes every open project and the bell. Call it after the pool has no preparation left.
/// Running subagent runs pause with `.host_restart` so the next host resumes them; their
/// processes are killed and their rows stay for the next scheduler.
pub fn stop(h: *Host) void {
    for (h.subagents) |*project| {
        if (!project.open) continue;
        project.scheduler.pause_for_host_stop();
        flush_unsaved(project);
    }
    for (h.subagent_procs) |*proc| proc_free(h, proc);
    for (h.subagents) |*project| close(h, project);
    if (h.bell) |*bell| {
        h.bell_watch.stop(bell, h.loop);
        bell.close(h.io);
        h.bell = null;
    }
}

/// Flushes unsaved or dirty run rows (including terminal unheld/told state whose earlier write
/// failed) before close so a restart never reloads stale held or untold state.
fn flush_unsaved(project: *Project) void {
    for (project.scheduler.actor.entries.items, 0..) |*entry, i| {
        if (entry.gone) continue;
        if (!entry.unsaved and !entry.dirty and entry.answer_unsaved == null) continue;
        project.scheduler.persist(@intCast(i)) catch |err| std.log.warn(
            "subagents: run {s} was not flushed on host stop: {t}",
            .{ entry.run.id, err },
        );
    }
}

/// Clears stale hold fields on any recovered terminal run so a restarted host never keeps an
/// ended run marked as held.
fn reconcile_recovered(project: *Project) void {
    for (project.scheduler.actor.entries.items, 0..) |*entry, i| {
        if (entry.gone) continue;
        const run = &entry.run;
        if (!run.state.terminal() or run.retry_at != 0) continue;
        if (run.held == .none and run.held_max == 0 and
            run.wait_kind == .none and run.wait_until == 0) continue;
        run.held = .none;
        run.held_max = 0;
        run.wait_kind = .none;
        run.wait_until = 0;
        project.scheduler.persist(@intCast(i)) catch |err| std.log.warn(
            "subagents: recovered terminal run {s} was not cleared of hold state: {t}",
            .{ run.id, err },
        );
    }
}

pub const Open = enum { recover, existing, create };

/// Opens the scheduler of project `index`. Only `.create` makes a missing project.db.
/// False: the project has no scheduler now.
pub fn open(h: *Host, index: u32, mode: Open) bool {
    if (index >= h.subagents.len or index >= h.projects.items.len) return false;
    const project = &h.subagents[index];
    if (project.open) return true;
    const root = h.projects.items[index].root;
    const db = open_project_db(h.gpa, h.io, root, mode == .create) orelse return false;
    return attach(h, index, mode, db);
}

/// Takes the open DB, then wires the scheduler's callbacks on the loop thread.
pub fn attach(h: *Host, index: u32, mode: Open, db: db_module.Db) bool {
    const project = &h.subagents[index];
    if (project.open) {
        var unused = db;
        unused.close();
        return true;
    }
    const root = h.projects.items[index].root;
    var prep = Prep.init(
        h.gpa,
        h.io,
        .of_pool(h.pool),
        root,
        h.config.state_root,
        host.token(.subagent_prep, index, 0, 0),
    ) catch |err| {
        std.log.warn("subagents: the preparer did not start: {t}", .{err});
        var unused = db;
        unused.close();
        return false;
    };
    var cleaner = cleanup_module.Cleaner.init(
        h.gpa,
        h.io,
        .of_pool(h.pool),
        root,
        host.token(.subagent_clean, index, 0, 0),
    ) catch |err| {
        std.log.warn("subagents: the cleaner did not start: {t}", .{err});
        prep.deinit();
        var unused = db;
        unused.close();
        return false;
    };
    // The sweeps watch the free disk of the project's volume, or the host's fixed reading.
    cleaner.disk = if (h.config.disk_free_bytes) |free| .{ .fixed = free } else .{ .folder = root };
    project.* = .{
        .open = true,
        .h = h,
        .index = index,
        .db = db,
        .prep = prep,
        .cleaner = cleaner,
        .remote = workflow_remote_dispatch.Dispatcher.init(
            h.gpa,
            h.io,
            h.config.clock,
            ring_self_on_remote_complete,
            project,
        ),
    };
    const exe = h.config.subagent_exe;
    // A YMIR_SUBAGENT_AGENT command replaces the binary, and a dynamic runner_bin resolves
    // freshly per spawn: neither pins a frozen binary at open.
    const pinned = exe.len != 0 and
        h.config.runner_bin.len == 0 and
        agent_command(h.config.subagent_env) == null;
    if (pinned) project.source = pin_module.Source.open(h.io, exe) catch failed: {
        pin_failed(exe);
        break :failed null;
    };
    open_plugins(h, project, root);
    open_pricer(h, project);
    if (h.subagent_limits) |sent| limits_put(db, sent.limits, !sent.forced);
    project.scheduler = .init(h.gpa, db, h.config.clock, .{
        .config = .{ .idle_alarm_min = @import("project_settings.zig").idle_alarm_min(h, root) },
        .runners = .{ .context = project, .vtable = &RUNNERS },
        .preparer = project.prep.preparer(),
        .ring = .{ .context = project, .ring_fn = ring },
        .updated = .{ .context = project, .publish_fn = publish_update },
        .limit = if (project.plugins_open) project.limit_route.hook() else null,
        .cleaner = &project.cleaner,
        .project_root = root,
        .home = h.config.home,
        .state_root = h.config.state_root,
        .probe = .{ .context = project, .cpu_fn = tool_cpu },
        .io = h.io,
        .pricer = if (project.ymir_db != null) project.db_pricer.pricer() else .none,
        .alone = .{ .context = project, .alone_fn = project_is_alone },
        .workflow_hooks = .{
            .ctx = project,
            .run_check = run_workflow_check,
            .dispatch_remote = dispatch_workflow_remote,
            .is_remote_active = is_workflow_remote_active,
        },
    });
    // Without its bell row the runners are not rung: the slice still reads their rows.
    if (h.bell) |*bell| db_module.bell_put(
        db,
        bell.port(),
        requests.SCHEDULER_BELL,
        own_pid(),
    ) catch |err| {
        std.log.warn("subagents: the host bell row was not written: {t}", .{err});
    };
    reap_standalone_claims(project);
    // Keep all recorded roots until startup has tried each one.
    if (mode != .recover) record_open_roots(h);
    // Only recover persisted live runs when no other live host serves this project.db.
    if (is_alone(h, project)) {
        if (project.scheduler.recover()) |_| {
            reconcile_recovered(project);
        } else |err| std.log.warn(
            "subagents: the live runs were not recovered: {t}",
            .{err},
        );
    }
    serve(project);
    start_pending(h);
    return true;
}

fn record_open_roots(h: *Host) void {
    if (h.config.records_dir.len == 0) return;
    var roots: [host.PROJECTS_MAX][]const u8 = undefined;
    var count: usize = 0;
    const projects = @min(h.projects.items.len, h.subagents.len);
    for (h.projects.items[0..projects], 0..) |entry, index| {
        if (!h.subagents[index].open) continue;
        roots[count] = entry.root;
        count += 1;
    }
    host.records.write_subagent_roots(h.io, h.config.records_dir, roots[0..count]) catch |err| {
        std.log.warn("subagents: the subagent roots record was not written: {t}", .{err});
    };
}

const OpenDbError = paths.Error || std.Io.Dir.StatFileError || std.Io.Dir.CreateDirPathError ||
    std.mem.Allocator.Error || store.OpenError;

/// Opens the project's store without touching the host. The caller owns the handle.
pub fn open_project_db(
    gpa: std.mem.Allocator,
    io: std.Io,
    root: []const u8,
    create: bool,
) ?db_module.Db {
    return open_db(gpa, io, root, create) catch |err| {
        std.log.warn("subagents: project.db did not open: {t}", .{err});
        return null;
    };
}

fn open_pricer(h: *Host, project: *Project) void {
    if (h.config.state_root.len == 0) return;
    const path = paths.join(
        h.gpa,
        .native,
        &.{ h.config.state_root, ymir_db_module.FILE_NAME },
    ) catch return;
    defer h.gpa.free(path);
    const path_z = h.gpa.dupeSentinel(u8, path, 0) catch return;
    defer h.gpa.free(path_z);
    var refusal: store.Refusal = .{};
    const ydb = store.open(.ymir, path_z, .read_only, &refusal) catch return;
    project.ymir_db = ydb;
    project.db_pricer = .{ .db = ydb, .gpa = h.gpa };
}

fn open_db(
    gpa: std.mem.Allocator,
    io: std.Io,
    root: []const u8,
    create: bool,
) OpenDbError!?db_module.Db {
    const path = try host.paths.project_file(gpa, .native, root, .project_db);
    defer gpa.free(path);
    const cwd = std.Io.Dir.cwd();
    if (!create) {
        _ = cwd.statFile(io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => |other| return other,
        };
    }
    if (std.fs.path.dirname(path)) |folder| try cwd.createDirPath(io, folder);
    const path_z = try gpa.dupeSentinel(u8, path, 0);
    defer gpa.free(path_z);
    var refusal: store.Refusal = undefined;
    const db = try store.open(.project, path_z, .read_write, &refusal);
    // The index only speeds the subagent list: a file where it cannot be made still opens.
    store.ensure(db, store.schema.in_place.run_live, &refusal) catch |err| {
        std.log.warn("subagents: the live run index was not made: {t}", .{err});
    };
    return db;
}

/// Pins the subagent runner binary in `<root>/.ymir/local/bin/<build id>/`, so a subagent that
/// starts after a rebuild still runs this host's build. A failure writes one stderr line and
/// leaves the unpinned path. With no other live host on project.db, the older pins are removed.
fn pin_exe(h: *Host, project: *Project, root: []const u8) void {
    project.exe_len = 0;
    const exe = h.config.subagent_exe;
    if (exe.len == 0) return;
    const subagents_dir = paths.project_file(
        h.gpa,
        .native,
        root,
        .state,
    ) catch return pin_failed(exe);
    defer h.gpa.free(subagents_dir);
    const source = project.source.?;
    const stat = source.image.stat;
    var id_buffer: [128]u8 = undefined;
    const id = pin_module.build_id(&id_buffer, h.config.build, stat) catch return pin_failed(exe);
    const pinned = pin_module.pin(
        source,
        h.io,
        &project.exe,
        subagents_dir,
        exe,
        id,
        @intCast(@max(0, own_pid())),
    ) catch return pin_failed(exe);
    project.exe_len = @intCast(pinned.len);
    if (h.bell == null) return;
    // A killed host leaves its bell row: only a host that still runs keeps its pin.
    const liveness: db_module.Liveness = .{ .context = &h.io, .alive_fn = process_alive };
    const alone = db_module.bell_alone(
        project.db,
        requests.SCHEDULER_BELL,
        own_pid(),
        liveness,
    ) catch return;
    if (alone) _ = pin_module.prune(h.io, subagents_dir, id);
}

/// A pid of 0 or less is not known (a host row on Windows): it counts as alive, so its
/// row stays.
fn process_alive(context: *const anyopaque, pid: i64) bool {
    const io: *const std.Io = @ptrCast(@alignCast(context));
    const number = std.math.cast(i32, pid) orelse return false;
    if (number <= 0) return true;
    return lifeline.alive(io.*, .{ .pid = number });
}

fn pin_failed(exe: []const u8) void {
    var buffer: [256]u8 = undefined;
    var stderr = std.Io.File.stderr().writerStreaming(std.Options.debug_io, &buffer);
    // stderr is the report: a failed write has nowhere else to go.
    stderr.interface.print(
        "ymir-server: the subagent runner {s} was not pinned; subagents start from it\n",
        .{exe},
    ) catch |err| switch (err) {
        error.WriteFailed => return,
    };
    stderr.interface.flush() catch |err| switch (err) {
        error.WriteFailed => {},
    };
}

fn close(h: *Host, project: *Project) void {
    if (!project.open) return;
    if (h.bell) |*bell| db_module.bell_drop(project.db, bell.port()) catch |err| {
        std.log.warn("subagents: the host bell row was not removed: {t}", .{err});
    };
    if (project.source) |source| source.close(h.io);
    if (project.delete_job) |*job| job.memory.deinit();
    project.remote.deinit(project.db);
    project.scheduler.deinit();
    if (project.ymir_db) |*ydb| ydb.close();
    if (project.plugins_open) project.plugins.deinit();
    project.prep.deinit();
    project.cleaner.deinit();
    inbox.clear(h.gpa, &project.held);
    project.definitions.deinit();
    project.db.close();
    project.* = .{};
}

fn own_pid() i64 {
    if (builtin.os.tag == .windows) return 0;
    return c.getpid();
}

/// Whether this host is the only live scheduler registered on `project.db`.
fn is_alone(h: *Host, project: *const Project) bool {
    if (h.bell == null) return true;
    const liveness: db_module.Liveness = .{ .context = &h.io, .alive_fn = process_alive };
    return db_module.bell_alone(
        project.db,
        requests.SCHEDULER_BELL,
        own_pid(),
        liveness,
    ) catch false;
}

fn project_is_alone(context: *const anyopaque) bool {
    const project: *const Project = @ptrCast(@alignCast(context));
    return is_alone(project.h, project);
}
fn run_workflow_check(
    context: *anyopaque,
    arena: std.mem.Allocator,
    target: Scheduler.CheckTarget,
) workflow_runtime.CallbackError!Scheduler.CheckResult {
    const project: *Project = @ptrCast(@alignCast(context));
    const h = project.h;
    var work_dir = project.scheduler.options.project_root;
    var base_commit: []const u8 = "";
    if (target.child_id.len > 0) {
        if (project.scheduler.actor.find(target.child_id)) |ci| {
            const r = project.scheduler.actor.get(ci);
            if (r.wt_path.len > 0) {
                work_dir = r.wt_path;
            } else if (r.cwd.len > 0) {
                work_dir = r.cwd;
            }
            if (r.wt_base.len > 0) base_commit = r.wt_base;
        } else if (db_module.run_get(project.db, arena, target.child_id) catch null) |found| {
            if (found.wt_path.len > 0) {
                work_dir = found.wt_path;
            } else if (found.cwd.len > 0) {
                work_dir = found.cwd;
            }
            if (found.wt_base.len > 0) base_commit = found.wt_base;
        }
    }
    return workflow_check_hook.run(arena, .{
        .io = h.io,
        .clock = h.config.clock,
        .project_root = project.scheduler.options.project_root,
        .work_dir = work_dir,
        .base_commit = base_commit,
        .home = h.config.home,
        .env = h.config.subagent_env,
    });
}
fn ring_self_on_remote_complete(ctx: ?*anyopaque) void {
    const project: *Project = @ptrCast(@alignCast(ctx orelse return));
    const h = project.h;
    if (h.bell) |*bell| bell.ring(h.io, bell.port());
}

fn dispatch_workflow_remote(
    context: *anyopaque,
    arena: std.mem.Allocator,
    target: []const u8,
    spec: workflow_runtime.RemoteSpec,
) workflow_runtime.CallbackError!workflow_runtime.StartResult {
    const project: *Project = @ptrCast(@alignCast(context));
    const h = project.h;
    const parent = workflow_remote_dispatch.resolve_parent_workflow(
        &project.scheduler,
        spec,
    ) orelse return .{ .refused = "remote dispatch: no active parent workflow found" };
    return project.remote.dispatch(arena, .{
        .db = project.db,
        .project_root = project.scheduler.options.project_root,
        .home = h.config.home,
        .env = h.config.subagent_env,
        .parent_id = parent.id,
        .session = parent.session,
    }, target, spec);
}
fn is_workflow_remote_active(context: *anyopaque, run_id: []const u8) bool {
    const project: *Project = @ptrCast(@alignCast(context));
    return project.remote.is_active(run_id);
}

/// Whether a `request` row's `sender` or `run` belongs to this host's sessions or subagents.
fn owns_request_sender(context: *const anyopaque, sender: []const u8, run: []const u8) bool {
    const project: *const Project = @ptrCast(@alignCast(context));
    const h = project.h;
    const session_id = std.mem.cutPrefix(u8, sender, "sup:") orelse
        std.mem.cutPrefix(u8, sender, "session:") orelse
        sender;
    for (h.runners) |entry| {
        if (entry.state == .free) continue;
        if (entry.project != project.index) continue;
        if (std.mem.eql(u8, entry.session, session_id)) return true;
    }
    for (project.scheduler.actor.entries.items) |entry| {
        if (entry.gone) continue;
        if (std.mem.eql(u8, entry.run.id, sender)) return true;
        if (run.len > 0 and std.mem.eql(u8, entry.run.id, run)) return true;
    }
    return false;
}

/// Answers the open requests and wakes the runs whose mail came. A request may decide a
/// cleanup: the trees are checked again at once.
pub fn serve(project: *Project) void {
    const owner_filter: ?db_module.RequestOwnerFilter = if (is_alone(project.h, project))
        null
    else
        .{ .context = project, .owns_fn = owns_request_sender };
    const served = requests.serve_with(&project.scheduler, .{
        .context = project,
        .begin = begin_delete,
        .folders = folders_of(project),
        .peer = host_peer.handle_request,
        .owner_filter = owner_filter,
    }) catch |err| none: {
        std.log.warn("subagents: the requests were not served: {t}", .{err});
        break :none 0;
    };
    project.scheduler.check_mail() catch |err| std.log.warn(
        "subagents: the mail check failed: {t}",
        .{err},
    );
    if (served > 0) project.cleaner.kick();
    // The delete will check any existing reservation at completion. Do not start more.
    if (project.delete_job == null and !project.h.stopping) {
        project.cleaner.sweep(&project.scheduler, project.scheduler.clock.wall_ms());
    }
}

fn begin_delete(
    context: *anyopaque,
    _: std.mem.Allocator,
    mail: db_module.Mail,
    args: housekeeping.Delete,
) Scheduler.Error!?requests.Reply {
    const project: *Project = @ptrCast(@alignCast(context));
    const h = project.h;
    if (project.delete_job != null or h.stopping) {
        return .{ .ok = false, .@"error" = housekeeping.BUSY };
    }
    var memory: std.heap.ArenaAllocator = .init(h.gpa);
    errdefer memory.deinit();
    const arena = memory.allocator();
    const sender = try arena.dupe(u8, mail.sender);
    const request = try args.clone(arena);
    project.delete_job = .{
        .memory = memory,
        .io = h.io,
        .root = h.projects.items[project.index].root,
        .sender = sender,
        .call = mail.id,
        .request = request,
        .now = project.scheduler.clock.wall_ms(),
    };
    h.pool.submit(.{
        .run = housekeeping.Job.collect,
        .context = &project.delete_job.?,
        .token = host.token(.subagent_delete, project.index, 0, 0),
        .class = .background,
    }) catch |err| switch (err) {
        error.QueueFull, error.Stopping => {
            project.delete_job.?.memory.deinit();
            project.delete_job = null;
            return .{ .ok = false, .@"error" = housekeeping.BUSY };
        },
    };
    return null;
}

/// A completed selection still owns the delete slot while the loop checks and applies it.
pub fn delete_ready(h: *Host, index: u32) void {
    if (index >= h.subagents.len) return;
    const project = &h.subagents[index];
    if (!project.open) return;
    const job = if (project.delete_job) |*job| job else return;
    defer {
        job.memory.deinit();
        project.delete_job = null;
        project.cleaner.kick();
    }
    const arena = job.memory.allocator();
    const reply: requests.Reply = if (h.stopping)
        .{ .ok = false, .@"error" = housekeeping.BUSY }
    else reply: {
        const result = job.finish(&project.scheduler, &project.cleaner);
        break :reply .{ .ok = !result.failed, .housekeep = .{
            .text = result.text,
            .details_json = result.details_json,
        } };
    };
    requests.answer(&project.scheduler, arena, job.sender, job.call, reply) catch |err| {
        std.log.warn("subagents: the delete reply was not written: {t}", .{err});
        requests.answer(&project.scheduler, arena, job.sender, job.call, .{
            .ok = false,
            .@"error" = housekeeping.ENCODE_FAILED,
        }) catch |fallback| std.log.warn(
            "subagents: the delete refusal was not written: {t}",
            .{fallback},
        );
    };
}

/// The bell rang: drain the rings, then read the rows of every open project.
pub fn on_bell(h: *Host) void {
    const bell = if (h.bell) |*b| b else return;
    h.bell_watch.drain(bell);
    for (h.subagents) |*project| {
        if (!project.open) continue;
        _ = project.remote.drain(project.db, &project.scheduler);
        serve(project);
        inbox.watch(h, project.index);
    }
    start_pending(h);
}

/// The slice: timers and wait timeouts end, waiting preparations start, and the rows are
/// read again in case a ring was lost.
pub fn on_slice(h: *Host) void {
    for (h.subagents) |*project| {
        if (!project.open) continue;
        reap_standalone_claims(project);
        login_watch(h, &project.scheduler);
        project.scheduler.send(.tick) catch |err| std.log.warn(
            "subagents: the tick failed: {t}",
            .{err},
        );
        project.prep.retry(&project.scheduler);
        _ = project.remote.drain(project.db, &project.scheduler);
        serve(project);
        inbox.watch(h, project.index);
        purge_ended(project);
    }
    start_pending(h);
    arm_slice(h);
}

/// The run folders of the project root.
fn folders_of(project: *const Project) lifetime.Folders {
    return .{ .io = project.h.io, .root = project.h.projects.items[project.index].root };
}

/// Every `lifetime.CHECK_MS`: the ended runs whose end notice reached the parent leave the
/// rows and their run folders (user decision 2026-12-04, lesson 194). A delete job holds the
/// rows it selected, so the purge waits for its end.
fn purge_ended(project: *Project) void {
    if (project.h.stopping or project.delete_job != null or !is_alone(project.h, project)) return;
    const now = project.scheduler.clock.wall_ms();
    if (now - project.purge_at_ms < lifetime.CHECK_MS) return;
    project.purge_at_ms = now;
    var memory: std.heap.ArenaAllocator = .init(project.h.gpa);
    defer memory.deinit();
    const root = project.h.projects.items[project.index].root;
    const outcome = lifetime.purge(project.db, memory.allocator(), &project.scheduler.actor, .{
        .scope = .live,
        .dry = false,
        .now_ms = now,
        .folders = folders_of(project),
        .retention_days = @import("project_settings.zig").retention_days(project.h, root),
    }) catch |err| {
        std.log.warn("subagents: the ended runs were not removed: {t}", .{err});
        return;
    };
    if (outcome.bundles_over_limit and
        retention.should_warn_over_limit(project.bundle_limit_warn_at_ms, now))
    {
        project.bundle_limit_warn_at_ms = now;
        std.log.warn(
            "subagents: stored non-prunable branch bundles ({d} bytes) exceed limit ({d} bytes)",
            .{ outcome.bundles_remaining_bytes, branch_ledger.BUNDLE_TOTAL_BYTES_MAX },
        );
    }
    if (outcome.whole + outcome.partial > 0) std.log.info(
        "subagents: {d} ended runs removed, {d} kept their cleanup data",
        .{ outcome.whole, outcome.partial },
    );
}

fn reap_standalone_claims(project: *Project) void {
    var memory: std.heap.ArenaAllocator = .init(project.h.gpa);
    defer memory.deinit();
    const notes = db_module.claim_standalone_reap(
        project.db,
        memory.allocator(),
        project.h.io,
        project.scheduler.clock.wall_ms(),
    ) catch |err| {
        std.log.warn("subagents: the dead runner's claims were not released: {t}", .{err});
        return;
    };
    for (notes) |note| ring(project, note.to);
}

/// A file login can change while a subagent waits to retry. A keychain login has no file.
fn login_watch(h: *Host, scheduler: *Scheduler) void {
    for (scheduler.actor.entries.items) |entry| {
        if (entry.run.cause == .login and entry.run.retry_at != 0) break;
    } else return;
    var arena_state: std.heap.ArenaAllocator = .init(h.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const prefix = "CLAUDE_CONFIG_DIR=";
    const folder = for (h.config.subagent_env) |entry| {
        if (std.mem.startsWith(u8, entry, prefix) and entry.len > prefix.len) {
            break entry[prefix.len..];
        }
    } else paths.join(arena, .native, &.{ h.config.home, ".claude" }) catch return;
    const path = paths.join(arena, .native, &.{ folder, ".credentials.json" }) catch return;
    const stat = std.Io.Dir.cwd().statFile(h.io, path, .{}) catch return;
    scheduler.actor.login_at_ms = stat.mtime.toMilliseconds();
}

fn arm_slice(h: *Host) void {
    if (h.stopping) return;
    if (h.loop.timer_after(SLICE_NS, host.token(.subagents_slice, 0, 0, 0))) |_| {} else |err| {
        std.log.warn("subagents: the slice timer was not armed: {t}", .{err});
    }
}

/// A preparation job of project `index` came back from the pool.
pub fn prepared(h: *Host, index: u32, token: host.Token) void {
    if (index >= h.subagents.len) return;
    const project = &h.subagents[index];
    if (!project.open or !project.prep.owns(token)) return;
    project.prep.finish(&project.scheduler, token) catch |err| std.log.warn(
        "subagents: a prepared tree was not taken: {t}",
        .{err},
    );
    start_pending(h);
}

/// A cleanup check of project `index` came back from the pool.
pub fn cleaned(h: *Host, index: u32, token: host.Token) void {
    if (index >= h.subagents.len) return;
    const project = &h.subagents[index];
    if (!project.open or !project.cleaner.owns(token)) return;
    // A lost result is checked again at a later sweep.
    project.cleaner.finish(&project.scheduler, token) catch |err| std.log.warn(
        "subagents: a cleanup check was not taken: {t}",
        .{err},
    );
}

/// Answers whether a preparation or cleanup job still runs on the pool.
pub fn any_preparing(h: *const Host) bool {
    for (h.subagents) |*project| {
        if (!project.open) continue;
        for (project.prep.jobs) |job| if (job.used) return true;
        if (project.cleaner.busy()) return true;
    }
    return false;
}

/// The project of `session`: the one of its live runner, else the one whose state has its folder.
pub fn project_of_session(h: *Host, session: []const u8) ?u32 {
    if (host.runners.runner_of(h, session)) |slot| return h.runners[slot].project;
    for (h.projects.items, 0..) |entry, index| {
        const folder = paths.run_file(h.gpa, .native, entry.root, .session, session) catch continue;
        defer h.gpa.free(folder);
        std.Io.Dir.cwd().access(h.io, folder, .{}) catch continue;
        return @intCast(index);
    }
    return null;
}

pub const StartError = error{NoSubagents} || std.mem.Allocator.Error || Scheduler.Error;

/// A new run id, written in `buffer`.
pub fn new_run_id(h: *Host, buffer: *[19]u8) []const u8 {
    var bytes: [8]u8 = undefined;
    h.io.random(&bytes);
    return std.mem.print(
        buffer,
        "yw_{x:0>16}",
        .{std.mem.readInt(u64, &bytes, .little)},
    ) catch unreachable;
}

/// Admits a run that session `session` starts with `task` (and `model`; empty: the default)
/// in project `index`. The run id goes in `buffer`. `NoSubagents`: the project has no subagents.
pub fn start_run(
    h: *Host,
    index: u32,
    session: []const u8,
    name: []const u8,
    task: []const u8,
    model: []const u8,
    plan: i64,
    step: u32,
    buffer: *[19]u8,
) StartError![]const u8 {
    if (!open(h, index, .create)) return error.NoSubagents;
    const project = &h.subagents[index];
    const run_id = new_run_id(h, buffer);
    var run: Run = .{ .plan = plan, .step = step };
    // The scheduler takes the run, on an error too (a run it took then ends failed with cause
    // start); before that, it is freed here.
    var taken = false;
    defer if (!taken) run.deinit(h.gpa);
    run.parent = try h.gpa.print("sup:{s}", .{session});
    const resolved_name = try subagent_name.resolve(h.arena.allocator(), name, task);
    try run.set(h.gpa, "id", run_id);
    if (resolved_name.source != .fallback) try run.set(h.gpa, "name", resolved_name.text);
    try run.set(h.gpa, "task", task);
    try run.set(h.gpa, "model", model);
    try run.set(h.gpa, "cwd", h.projects.items[index].root);
    taken = true;
    _ = try project.scheduler.start(run);
    start_pending(h);
    return run_id;
}

/// Loads the trusted and enabled plugins of `root` from `<state>/plugins`. A failure writes
/// one log line; the project then has no limit plugin.
fn open_plugins(h: *Host, project: *Project, root: []const u8) void {
    if (h.config.state_root.len == 0) return;
    var arena_state: std.heap.ArenaAllocator = .init(h.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const built_in = arena.alloc([]const u8, providers_descriptor.BUILT_IN.len) catch return;
    for (providers_descriptor.BUILT_IN, built_in) |provider, *id| id.* = provider.id;
    const plugins_dir = std.fs.path.join(
        arena,
        &.{ h.config.state_root, plugin_host.PLUGINS_FOLDER },
    ) catch return;
    const store_path = std.fs.path.join(
        arena,
        &.{ h.config.state_root, plugin_consent.STORE_FILE },
    ) catch return;
    project.plugins = plugin_host.init(h.gpa, h.io, .{
        .plugins_dir = plugins_dir,
        .store_path = store_path,
        .root = root,
        .built_in_providers = built_in,
    }) catch return;
    project.plugins_open = true;
    project.limit_route = .{ .plugins = &project.plugins };
    var refused: plugin_host.Diagnostics = .{};
    project.plugins.reload(arena, &refused) catch |err| switch (err) {
        error.OutOfMemory => std.log.warn("plugins: no limit plugin loads: {t}", .{err}),
        else => |refusal| if (plugin_host.describe(arena, refusal, refused)) |why| {
            std.log.warn("plugins: no limit plugin loads: {s}", .{why});
        } else |describe_error| {
            std.log.warn("plugins: no limit plugin loads: {t}", .{describe_error});
        },
    };
}

/// Sends a `subagent.updated` event to the subscribers of the run's root session. The session's
/// runner owns its log: a ready runner gets the change as a host note and stores the event, so
/// it has a seq and a client that subscribes again with after_seq gets it. With no ready runner
/// (none runs, or it starts) the event goes out live with no seq; a later subscribe reads the
/// change in its snapshot's `subagents`.
fn publish_update(context: *anyopaque, run: *const Run, session: []const u8) void {
    const project: *Project = @ptrCast(@alignCast(context));
    const h = project.h;
    if (h.stopping or session.len == 0) return;
    var arena_state: std.heap.ArenaAllocator = .init(h.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const depth = depth_in_actor(&project.scheduler.actor, run);
    const plan_summary = load_project_plan_summary(h, arena, run.plan, run.step);
    var workflow = if (run.role == .workflow)
        subagent_info.load_workflow_for_run(arena, project.db, run) catch null
    else
        null;
    if (run.role == .workflow) {
        if (workflow == null) workflow = .{ .name = run.name };
        workflow.?.graph = workflows.snapshot_of(arena, project, run) catch |err| none: {
            std.log.warn("subagents: the graph of {s} was not read: {t}", .{ run.id, err });
            break :none null;
        };
    }
    const data: protocol.SubagentUpdatedData =
        subagent_info.from_run(arena, run, depth, plan_summary, workflow);
    if (host.runners.runner_of(h, session)) |slot| if (h.runners[slot].ready) {
        if (host.runners.send_subagent_update(h, slot, &data)) return;
        const why = "its runner did not take it";
        std.log.warn("subagents: the change of {s} goes out with no seq: " ++ why, .{run.id});
    };
    const w = h.begin();
    (struct {
        fn build(
            host_ptr: *Host,
            out: *std.Io.Writer,
            root: []const u8,
            update: *const protocol.SubagentUpdatedData,
        ) codec.EncodeError!void {
            try out.writeAll(host.EVENT_PREFIX ++ "{\"session\":");
            try host.quote(out, root);
            try out.writeAll(",\"type\":\"subagent.updated\",\"at\":");
            try host.write_at(host_ptr, out);
            try out.writeAll(",\"data\":");
            try codec.encode(out, update.*);
            try out.writeAll("}}");
        }
    }).build(h, w, session, &data) catch return;
    const line = h.gpa.dupe(u8, h.written()) catch return;
    defer h.gpa.free(line);
    host.fan_out(h, session, line, null);
}

fn depth_in_actor(actor: *Actor, run: *const Run) i64 {
    var depth: i64 = 0;
    var parent = run.parent;
    while (depth < 32 and parent.len > 0 and !std.mem.startsWith(u8, parent, "sup:")) {
        const idx = actor.find(parent) orelse break;
        depth += 1;
        parent = actor.get(idx).parent;
    }
    return depth;
}

fn load_project_plan_summary(
    h: *const Host,
    arena: std.mem.Allocator,
    plan_id: i64,
    step_n: u32,
) ?protocol.SubagentPlanSummary {
    if (plan_id <= 0 or h.config.state_root.len == 0) return null;
    const file = paths.join(
        arena,
        .native,
        &.{ h.config.state_root, "planner.db" },
    ) catch return null;
    const path = arena.dupeSentinel(u8, file, 0) catch return null;
    var refusal: store.Refusal = .{};
    var db = store.open(.planner, path, .read_only, &refusal) catch return null;
    defer db.close();
    return subagent_info.load_plan_summary(arena, db, plan_id, step_n);
}

/// What a person does to one subagent over the wire.
pub const Action = enum { cancel, pause, @"resume", discard };

/// The run of a subagent session: its project and its index in that project's scheduler.
pub const Found = struct { project: u32, index: u32 };

/// The run whose id is `id`. A project that is not open opens when it has the run's folder.
pub fn find_run(h: *Host, id: []const u8) ?Found {
    const count = @min(h.projects.items.len, h.subagents.len);
    for (h.projects.items[0..count], 0..) |entry, i| {
        const index: u32 = @intCast(i);
        if (!open_for_run(h, index, entry.root, id)) continue;
        const scheduler = &h.subagents[index].scheduler;
        const run = scheduler.find_or_adopt(id) catch |err| {
            std.log.warn("subagents: run {s} was not looked up: {t}", .{ id, err });
            continue;
        };
        if (run) |run_index| return .{ .project = index, .index = run_index };
    }
    return null;
}

/// The run whose id is `id` for a resume: also an ended run that no entry holds.
pub fn find_run_for_resume(h: *Host, id: []const u8) ?Found {
    const count = @min(h.projects.items.len, h.subagents.len);
    for (h.projects.items[0..count], 0..) |entry, i| {
        const index: u32 = @intCast(i);
        if (!open_for_run(h, index, entry.root, id)) continue;
        const scheduler = &h.subagents[index].scheduler;
        const run = scheduler.find_for_resume(id) catch |err| {
            std.log.warn("subagents: run {s} was not looked up: {t}", .{ id, err });
            continue;
        };
        if (run) |run_index| return .{ .project = index, .index = run_index };
    }
    return null;
}

/// The bytes a reply line keeps for its envelope (`jsonrpc`, `id`, `result`) and its end.
const REPLY_ENVELOPE_BYTES_MAX = 4096;
/// The passes that cut a too-large list: each drops a quarter of the runs that are left.
const LIST_CUT_PASSES_MAX = 64;

/// subagents/list {session}: every run whose tree has `session` at its root, in start order.
/// A list over the message limit drops its oldest runs: a reply over the limit makes the host
/// close the client's link.
pub fn serve_list(h: *Host, ref: host.Ref, id: []const u8, session: []const u8) void {
    const arena = h.arena.allocator();
    var list = if (project_of_session(h, session)) |index|
        read_subagents(h, arena, index, session) catch |err| {
            std.log.warn("subagents: the subagent list was not read: {t}", .{err});
            return host.reply_error(h, ref, id, .internal, "the subagent list was not read");
        }
    else
        &.{};
    var out: std.Io.Writer.Allocating = .init(arena);
    const room = frame.MESSAGE_BYTES_MAX - REPLY_ENVELOPE_BYTES_MAX - id.len;
    for (0..LIST_CUT_PASSES_MAX) |_| {
        out.clearRetainingCapacity();
        codec.encode(&out.writer, protocol.SubagentsListResult{ .subagents = list }) catch
            return host.reply_error(h, ref, id, .internal, "out of memory");
        if (out.written().len <= room) break;
        if (list.len > 0) {
            const cut = @max(1, list.len / 4);
            std.log.info("subagents: the list is over the message limit; {d} runs cut", .{cut});
            list = list[cut..];
        }
    } else return host.reply_error(h, ref, id, .internal, "the subagent list is too large");
    host.reply_raw(h, ref, id, .result, out.written());
}

const ReadSubagentsError = paths.Error || subagent_info.ReadError;

/// A list needs only the persisted summary, not a run that the scheduler can restart.
fn read_subagents(
    h: *Host,
    arena: std.mem.Allocator,
    index: u32,
    session: []const u8,
) ReadSubagentsError![]const protocol.SubagentInfo {
    const root = h.projects.items[index].root;
    const file = try paths.project_file(arena, .native, root, .project_db);
    const path = try arena.dupeSentinel(u8, file, 0);
    const planner_path: ?[:0]const u8 = if (h.config.state_root.len > 0) blk: {
        const pf = try paths.join(arena, .native, &.{ h.config.state_root, "planner.db" });
        break :blk try arena.dupeSentinel(u8, pf, 0);
    } else null;
    return subagent_info.read_subagents_db(arena, path, planner_path, session);
}

/// Finds a run across projects, opening any project that has a `project.db` so cleanup works
/// even when the run's scratch folder was removed before restart.
pub fn find_run_for_cleanup(h: *Host, id: []const u8) ?Found {
    if (find_run(h, id)) |found| return found;
    const count = @min(h.projects.items.len, h.subagents.len);
    for (h.projects.items[0..count], 0..) |entry, i| {
        const index: u32 = @intCast(i);
        if (!h.subagents[index].open) {
            const db_file = paths.project_file(
                h.gpa,
                .native,
                entry.root,
                .project_db,
            ) catch continue;
            defer h.gpa.free(db_file);
            std.Io.Dir.cwd().access(h.io, db_file, .{}) catch continue;
            if (!open(h, index, .existing)) continue;
        }
        const run = h.subagents[index].scheduler.find_or_adopt(id) catch continue;
        if (run) |run_index| return .{ .project = index, .index = run_index };
    }
    return null;
}

/// The subagents-at-once limits of the app's Settings > Subagents, as a client sent them last.
/// `forced`: a change of the Settings, written over a project's limits; else only where a
/// project has none.
pub const SentLimits = struct { limits: limits_module.Limits, forced: bool };

/// `x-ymir/subagents/limits`: the app's Settings > Subagents go to kv `limits` of every open
/// project, where each scheduler reads them at its next step; a project that opens later gets
/// them when it opens. A first write (`missing`) does not undo a change already sent.
pub fn serve_limits(h: *Host, ref: host.Ref, id: []const u8, raw_params: []const u8) void {
    const arena = h.arena.allocator();
    const params = codec.decode(protocol.XSubagentLimitsParams, arena, raw_params, null) catch {
        return host.reply_error(h, ref, id, .invalid_params, "expected global and session");
    };
    const value: limits_module.Limits = .{
        .global = limits_module.clamp(params.global),
        .session = limits_module.clamp(params.session),
    };
    if (!params.missing) {
        h.subagent_limits = .{ .limits = value, .forced = true };
    } else if (h.subagent_limits == null) {
        h.subagent_limits = .{ .limits = value, .forced = false };
    }
    const sent = h.subagent_limits.?;
    const projects = @min(h.projects.items.len, h.subagents.len);
    for (h.subagents[0..projects]) |*project| {
        if (!project.open) continue;
        limits_put(project.db, sent.limits, params.missing);
    }
    host.reply_raw(h, ref, id, .result, "{}");
}

fn limits_put(db: db_module.Db, value: limits_module.Limits, only_if_missing: bool) void {
    const written = if (only_if_missing)
        limits_module.write_missing(db, value)
    else
        limits_module.write(db, value);
    written catch |err| std.log.warn("subagents: the limits were not written: {t}", .{err});
}

/// `x-ymir/subagents/cleanup`: preview (`plan`) or apply (`keep`, `retry`, `discard`) person-level
/// cleanup decisions for one or more subagent runs.
pub fn serve_cleanup(
    h: *Host,
    ref: host.Ref,
    id: []const u8,
    raw_params: []const u8,
) void {
    const arena = h.arena.allocator();
    const params = codec.decode(protocol.XSubagentCleanupParams, arena, raw_params, null) catch {
        return host.reply_error(h, ref, id, .invalid_params, "expected action and runs");
    };
    if (params.runs.len == 0) {
        return host.reply_error(h, ref, id, .invalid_params, "runs: expected at least one run id");
    }
    var ended: std.ArrayList([]const u8) = .empty;
    var plan_items: std.ArrayList(protocol.XSubagentCleanupPlanItem) = .empty;
    var failed: []const u8 = "";

    for (params.runs) |run_id| {
        const found = find_run_for_cleanup(h, run_id) orelse {
            if (failed.len == 0) {
                failed = std.fmt.allocPrint(
                    arena,
                    "{s}: no such subagent",
                    .{run_id},
                ) catch "no such subagent";
            }
            continue;
        };
        const project = &h.subagents[found.project];
        const run = project.scheduler.actor.get(found.index);
        switch (params.action) {
            .plan => {
                if (run.wt_path.len > 0) {
                    plan_items.append(arena, .{
                        .run_id = run_id,
                        .path = arena.dupe(u8, run.wt_path) catch "",
                        .branch = arena.dupe(u8, run.wt_branch) catch "",
                    }) catch |err| std.log.warn(
                        "subagents: cleanup plan item dropped: {t}",
                        .{err},
                    );
                }
            },
            .keep, .retry, .discard => {
                const how: run_module.CleanupHow = switch (params.action) {
                    .keep => .keep,
                    .retry => .retry,
                    .discard => .discard,
                    .plan => unreachable,
                };
                if (cleanup_module.may_decide(run, cleanup_module.PERSON, how)) {
                    project.scheduler.send(.{
                        .cleanup_decide = .{ .run = found.index, .how = how },
                    }) catch |err| {
                        if (failed.len == 0) {
                            failed = std.fmt.allocPrint(
                                arena,
                                "{s}: {t}",
                                .{ run_id, err },
                            ) catch "cleanup failed";
                        }
                        continue;
                    };
                    ended.append(arena, run_id) catch |err| std.log.warn(
                        "subagents: cleanup ended item dropped: {t}",
                        .{err},
                    );
                } else |refusal| {
                    if (failed.len == 0) {
                        failed = std.fmt.allocPrint(
                            arena,
                            "{s}: {s}",
                            .{ run_id, cleanup_module.refusal_text(refusal) },
                        ) catch cleanup_module.refusal_text(refusal);
                    }
                }
            },
        }
    }
    start_pending(h);
    var out: std.Io.Writer.Allocating = .init(arena);
    codec.encode(&out.writer, protocol.XSubagentCleanupResult{
        .ended = ended.items,
        .failed = failed,
        .plan = plan_items.items,
    }) catch return host.reply_error(h, ref, id, .internal, "out of memory");
    host.reply_raw(h, ref, id, .result, out.written());
}

/// True when project `index` is open, or opens because it has the folder of run `id`.
fn open_for_run(h: *Host, index: u32, root: []const u8, id: []const u8) bool {
    if (h.subagents[index].open) return true;
    const folder = paths.run_file(h.gpa, .native, root, .run, id) catch return false;
    defer h.gpa.free(folder);
    std.Io.Dir.cwd().access(h.io, folder, .{}) catch return false;
    return open(h, index, .existing);
}

/// True when the scheduler holds run `id`, live or ended (an ended run is a row only).
fn run_known(scheduler: *Scheduler, id: []const u8) Scheduler.Error!bool {
    if (scheduler.actor.find(id) != null) return true;
    var row = try scheduler.db.prepare("SELECT 1 FROM run WHERE id = ?1");
    defer row.finalize();
    try row.bind_text(1, id);
    return try row.step();
}

/// subagents/set_model {session, model?, thinking?}: the user changes a subagent's model, its
/// thinking value or both, as the reference's subagent picker does (user_set_model and
/// user_set_thinking, src/subagent_host/set_model.odin:114). The texts and the order of the
/// checks are the reference's: the model, the thinking value, then the subagent. A live subagent
/// reads the pick before its next model request; an ended one keeps it for its next resume.
pub fn serve_set_model(
    h: *Host,
    ref: host.Ref,
    id: []const u8,
    session: []const u8,
    params: []const host.Member,
) void {
    const model_text = host.string_member(h, params, "model");
    const thinking_text = host.string_member(h, params, "thinking");
    // reference: src/subagent_host/set_model.odin:50, :115 (missing model with no thinking falls
    // through the model_parse("") check and refuses with `bad model "": use provider/id`).
    const effective_model: ?[]const u8 = if (model_text == null and thinking_text == null)
        ""
    else
        model_text;
    var text_buffer: [requests.MODEL_BYTES_MAX + 64]u8 = undefined;
    var change: Scheduler.ModelChange = .{ .model = "", .thinking = null };
    if (effective_model) |text| {
        const base = std.mem.trim(u8, text, " \t\r\n");
        if (!requests.valid_model(base)) {
            const why = std.mem.print(
                &text_buffer,
                "bad model \"{f}\": use provider/id",
                .{std.zig.fmtString(text)},
            ) catch "bad model: use provider/id";
            return host.reply_error(h, ref, id, .invalid_params, why);
        }
        change.model = base;
    }
    if (thinking_text) |text| {
        const value = std.mem.trim(u8, text, " \t\r\n");
        change.thinking = std.meta.stringToEnum(ThinkingLevel, value) orelse {
            const why = std.mem.print(
                &text_buffer,
                "bad thinking \"{f}\": use adaptive, off, low, medium, high or xhigh",
                .{std.zig.fmtString(text)},
            ) catch "bad thinking: use adaptive, off, low, medium, high or xhigh";
            return host.reply_error(h, ref, id, .invalid_params, why);
        };
    }
    const count = @min(h.projects.items.len, h.subagents.len);
    for (h.projects.items[0..count], 0..) |entry, i| {
        const index: u32 = @intCast(i);
        if (!open_for_run(h, index, entry.root, session)) continue;
        const scheduler = &h.subagents[index].scheduler;
        const known = run_known(scheduler, session) catch |err| {
            std.log.warn("subagents: run {s} was not looked up: {t}", .{ session, err });
            continue;
        };
        if (!known) continue;
        const arena = h.arena.allocator();
        const person = cleanup_module.PERSON;
        const why = scheduler.change_model(arena, person, session, change) catch |err| {
            std.log.warn("subagents: the model of run {s} did not change: {t}", .{ session, err });
            return host.reply_error(h, ref, id, .internal, "the subagent did not change");
        };
        if (why.len > 0) return host.reply_error(h, ref, id, .conflict, why);
        return host.reply_raw(h, ref, id, .result, "{}");
    }
    const why = std.mem.print(
        &text_buffer,
        "no subagent \"{f}\"",
        .{std.zig.fmtString(session[0..@min(session.len, requests.MODEL_BYTES_MAX)])},
    ) catch "no subagent";
    host.reply_error(h, ref, id, .not_found, why);
}

/// subagents/cancel, pause, resume or discard {session}: `session` is the subagent's own session
/// (its run id). A cancel or a pause of an ended run changes nothing and succeeds.
pub fn serve_action(
    h: *Host,
    ref: host.Ref,
    id: []const u8,
    session: []const u8,
    action: Action,
) void {
    const lookup = if (action == .@"resume")
        find_run_for_resume(h, session)
    else
        find_run(h, session);
    const found = lookup orelse {
        if (action != .@"resume")
            return host.reply_error(h, ref, id, .not_found, "no such subagent");
        // reference: src/subagent_host/scheduler.odin:487
        var text_buffer: [RUN_ID_MAX + 16]u8 = undefined;
        const why = std.mem.print(
            &text_buffer,
            "no subagent \"{f}\"",
            .{std.zig.fmtString(session[0..@min(session.len, RUN_ID_MAX)])},
        ) catch "no subagent";
        return host.reply_error(h, ref, id, .not_found, why);
    };
    const project = &h.subagents[found.project];
    const why = act(project, found.index, action) catch |err| switch (err) {
        error.CleanupBusy => return host.reply_error(h, ref, id, .conflict, Scheduler.CLEANUP_BUSY),
        else => {
            std.log.warn("subagents: {t} of run {s} failed: {t}", .{ action, session, err });
            return host.reply_error(h, ref, id, .internal, "the subagent did not change");
        },
    };
    start_pending(h);
    if (why) |text| return host.reply_error(h, ref, id, .conflict, text);
    host.reply_raw(h, ref, id, .result, "{}");
}

/// Sends `action` on run `index` to the scheduler. Returns why it does not apply, or null.
pub fn act(
    project: *Project,
    index: u32,
    action: Action,
) Scheduler.Error!?[]const u8 {
    const scheduler = &project.scheduler;
    const run = scheduler.actor.get(index);
    switch (action) {
        .cancel => try cancel_run(scheduler, index),
        .pause => try scheduler.send(.{ .pause = .{ .run = index, .cause = .manual } }),
        // A person resumes any run (reference: src/subagent_host/scheduler.odin:488, :528): an
        // ended one goes on with no text, which the actor makes its retry text; a live one
        // that is not paused does not change.
        .@"resume" => switch (run.state) {
            .done, .failed, .cancelled, .died => try scheduler.send(.{ .@"resume" = .{
                .run = index,
                .text = "",
            } }),
            .sleeping => try scheduler.send(.{ .@"resume" = .{
                .run = index,
                .text = RESUME_TEXT,
            } }),
            .queued => if (run.wait_kind == .limit)
                try scheduler.send(.{ .@"resume" = .{ .run = index, .text = RESUME_TEXT } }),
            .running => {},
        },
        // It ends first; then a tree it made is removed, its branch too.
        .discard => {
            try cancel_run(scheduler, index);
            const ended = scheduler.actor.get(index);
            if (ended.wt_path.len == 0 or ended.cleanup == .deleted) return null;
            cleanup_module.may_decide(ended, cleanup_module.PERSON, .discard) catch |refusal|
                return cleanup_module.refusal_text(refusal);
            try scheduler.send(.{ .cleanup_decide = .{ .run = index, .how = .discard } });
            project.cleaner.kick();
        },
    }
    return null;
}

/// Ends a live run as cancelled.
fn cancel_run(scheduler: *Scheduler, index: u32) Scheduler.Error!void {
    try scheduler.send(.{ .cancel = .{ .run = index } });
}

fn ring(context: *anyopaque, who: []const u8) void {
    const project: *Project = @ptrCast(@alignCast(context));
    const h = project.h;
    const bell = if (h.bell) |*b| b else return;
    var ports_buffer: [BELL_PORTS_MAX]u16 = undefined;
    const ports = db_module.bell_ports(project.db, who, &ports_buffer) catch return;
    for (ports) |port| {
        if (port != bell.port()) bell.ring(h.io, port);
    }
}

/// The CPU time of the processes under `run`'s live runner: its tool calls' trees.
fn tool_cpu(context: *anyopaque, run: *const Run) ?u64 {
    const project: *Project = @ptrCast(@alignCast(context));
    for (project.h.subagent_procs) |*proc| {
        if (proc.state != .running or proc.project != project.index or
            !std.mem.eql(u8, proc.id(), run.id)) continue;
        return proc_tree.descendants_cpu(project.h.io, @intCast(proc.child.os.pid));
    }
    return null;
}

fn spawn(context: *anyopaque, run: *const Run) void {
    const project: *Project = @ptrCast(@alignCast(context));
    const h = project.h;
    if (run.id.len > RUN_ID_MAX) return fail_now(project, run, "the run id is too long");
    for (h.subagent_procs) |*proc| {
        if (proc.state != .free) continue;
        proc.* = .{ .state = .pending, .gen = host.next_gen(proc.gen), .project = project.index };
        @memcpy(proc.run_id[0..run.id.len], run.id);
        proc.run_id_len = @intCast(run.id.len);
        return;
    }
    fail_now(project, run, "the host has no free subagent process slot");
}

/// A spawn that cannot even wait for its start ends at once (inside the scheduler's message).
fn fail_now(project: *Project, run: *const Run, text: []const u8) void {
    const index = project.scheduler.actor.find(run.id) orelse return;
    project.scheduler.send_end(.{ .turn_ended = .{
        .run = index,
        .end = .{ .failed = .{ .cause = .start, .@"error" = text } },
    } });
}

fn kill(context: *anyopaque, run: *const Run) void {
    const project: *Project = @ptrCast(@alignCast(context));
    for (project.h.subagent_procs) |*proc| {
        if (proc.state == .free or proc.project != project.index or
            !std.mem.eql(u8, proc.id(), run.id)) continue;
        switch (proc.state) {
            // Not started: nothing runs, and the actor already ended the run.
            .pending => proc.state = .free,
            .running => proc.child.cancel(STOP_GRACE_NS),
            .ended, .free => {},
        }
    }
}

fn proc_free(h: *Host, proc: *Proc) void {
    if (proc.state == .running or proc.state == .ended) {
        if (proc.start_failure == null) {
            proc.child.deinit();
            if (proc.record) |record| record.remove(h.io, h.config.records_dir);
            proc.record = null;
            if (!h.stopping) h.reaper.soon(h.io, h.config.records_dir);
        }
    }
    proc.state = .free;
    proc.start_failure = null;
}

/// Starts the asked subagent runners, then ends the ones whose start failed.
pub fn start_pending(h: *Host) void {
    var pass: u32 = 0;
    while (pass < START_PASSES) : (pass += 1) {
        var any = false;
        for (h.subagent_procs, 0..) |*proc, slot| {
            switch (proc.state) {
                .pending => {
                    proc_start(h, proc, @intCast(slot));
                    any = true;
                },
                .ended => {
                    finish(h, proc);
                    any = true;
                },
                .free, .running => {},
            }
        }
        if (!any) return;
    }
}

fn proc_start(h: *Host, proc: *Proc, slot: u32) void {
    const project = &h.subagents[proc.project];
    if (!project.open) {
        proc.state = .free;
        return;
    }
    const index = project.scheduler.actor.find(proc.id()) orelse {
        proc.state = .free;
        return;
    };
    if (!project.scheduler.ensure_persisted(index, "pre-launch")) {
        const entry = &project.scheduler.actor.entries.items[index];
        entry.run.state = .queued;
        entry.run.attempts -|= 1;
        entry.dirty = true;
        proc.state = .free;
        return;
    }
    const run = project.scheduler.actor.get(index);
    if (project.source) |source| {
        pin_exe(h, project, h.projects.items[project.index].root);
        source.close(h.io);
        project.source = null;
    }
    const agent = agent_command(h.config.subagent_env);
    var arena_state: std.heap.ArenaAllocator = .init(h.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const exe = if (agent == null)
        runners.resolve_runner_exe(arena, h.io, h.config.runner_bin, project.runner_exe()).path
    else
        "";
    if (agent == null and exe.len == 0) {
        proc.start_failure = .no_binary;
        proc.state = .ended;
        return;
    }
    const options = start_options(arena, h, project, run, exe) catch |err| {
        std.log.debug("subagents: the start options of run {s} failed: {t}", .{ run.id, err });
        proc.start_failure = .no_options;
        proc.state = .ended;
        return;
    };
    proc.child.start(h.gpa, h.loop, options, host.token(.subagent_child, slot, proc.gen, 0));
    proc.state = if (proc.child.end != null) .ended else .running;
    if (proc.state == .running and h.config.records_dir.len != 0) {
        proc.record = host.records.groups.session(
            h.io,
            h.config.records_dir,
            @intCast(proc.child.os.pid),
        ) catch null;
    }
}

/// Resolves the orchestrator root session id at the head of `run`'s parent chain.
fn root_session_of(project: *Project, run: *const Run) ?[]const u8 {
    var parent = run.parent;
    for (0..Actor.DEPTH_MAX) |_| {
        if (std.mem.cutPrefix(u8, parent, "sup:")) |session| return session;
        const index = project.scheduler.actor.find(parent) orelse return null;
        parent = project.scheduler.actor.get(index).parent;
    }
    return null;
}

/// The environment entry whose command replaces `<exe> --run --subagent` (tests): its value split
/// on spaces.
const AGENT_ENV = "YMIR_SUBAGENT_AGENT";
/// The most words of a YMIR_SUBAGENT_AGENT command.
const AGENT_WORDS_MAX = 64;

/// The YMIR_SUBAGENT_AGENT command of the host's environment; null: none or empty.
fn agent_command(env: []const []const u8) ?[]const u8 {
    for (env) |entry| {
        const value = std.mem.cutPrefix(u8, entry, AGENT_ENV ++ "=") orelse continue;
        return if (value.len > 0) value else null;
    }
    return null;
}

/// `<exe> --run --subagent --session RUN --cwd DIR --session-db FILE [--model M]`, with
/// `YMIR_SUBAGENT` and `YMIR_SUBAGENTS_DIR` added to the host's subagent environment, and
/// `YMIR_STATE_DIR` when the host's `--state` named the state root.
fn start_options(
    arena: std.mem.Allocator,
    h: *Host,
    project: *Project,
    run: *const Run,
    exe: []const u8,
) !Child.Options {
    const root = h.projects.items[project.index].root;
    const run_folder = try paths.run_file(arena, .native, root, .run, run.id);
    const run_folder_existed = if (std.Io.Dir.cwd().statFile(
        h.io,
        run_folder,
        .{ .follow_symlinks = false },
    )) |_| true else |_| false;
    try std.Io.Dir.cwd().createDirPath(h.io, run_folder);
    if (!run_folder_existed) {
        created_paths.record(
            project.db,
            run.id,
            .run_folder,
            run_folder,
            project.scheduler.clock.wall_ms(),
        ) catch |err| {
            std.log.warn("subagents: created_paths run_folder for {s} failed: {t}", .{
                run.id,
                err,
            });
        };
    }
    const session_db = try paths.join(arena, .native, &.{ run_folder, "session.db" });
    const cwd = if (run.worktree and
        run.wt_path.len > 0) run.wt_path else if (run.cwd.len > 0) run.cwd else root;
    var argv: std.ArrayList([]const u8) = .empty;
    if (agent_command(h.config.subagent_env)) |command| {
        var words = std.mem.splitScalar(u8, command, ' ');
        while (words.next()) |word| {
            if (argv.items.len >= AGENT_WORDS_MAX) return error.AgentTooLong;
            try argv.append(arena, word);
        }
    } else try argv.appendSlice(arena, &.{ exe, "--run", "--subagent" });
    try argv.appendSlice(arena, &.{
        "--session",
        run.id,
        "--cwd",
        cwd,
        "--session-db",
        session_db,
    });
    if (run.model.len > 0) try argv.appendSlice(arena, &.{ "--model", run.model });
    var env: std.ArrayList([]const u8) = .empty;
    const state_dir = h.config.state_dir;
    for (h.config.subagent_env) |entry| {
        if (std.mem.startsWith(u8, entry, "YMIR_SUBAGENT=") or
            std.mem.startsWith(u8, entry, "YMIR_SUBAGENTS_DIR=") or
            std.mem.startsWith(u8, entry, ROOT_SESSION_ENV ++ "=")) continue;
        if (state_dir.len > 0 and std.mem.startsWith(u8, entry, paths.STATE_ENV ++ "=")) continue;
        try env.append(arena, entry);
    }
    if (state_dir.len > 0) {
        try env.append(arena, try arena.print("{s}={s}", .{ paths.STATE_ENV, state_dir }));
    }
    try env.append(arena, try arena.print("YMIR_SUBAGENT={s}", .{run.id}));
    if (root_session_of(project, run)) |root_session| {
        try env.append(arena, try arena.print("{s}={s}", .{ ROOT_SESSION_ENV, root_session }));
    }
    const state = try paths.project_file(arena, .native, root, .state);
    try env.append(arena, try arena.print("YMIR_SUBAGENTS_DIR={s}", .{state}));
    return .{
        .argv = argv.items,
        .env = env.items,
        .cwd = cwd,
        .capture_max = STDOUT_MAX,
        .stderr_capture_max = STDERR_MAX,
        .stderr_tail = true,
        .stdout_flow = true,
    };
}

pub fn on_child(h: *Host, slot: u32, gen: u32, ev: host.Event) void {
    if (slot >= h.subagent_procs.len) return;
    const proc = &h.subagent_procs[slot];
    if (proc.state != .running or proc.gen != gen or !proc.child.owns(ev.token)) return;
    const seen_bytes = proc.child.stdout.data.items.len;
    proc.child.handle(ev);
    take_usage(h, proc, seen_bytes);
    if (!proc.child.done()) return;
    finish(h, proc);
    start_pending(h);
}

/// The runner ended: its end line (or its failure) goes to the scheduler, and the slot is free.
fn finish(h: *Host, proc: *Proc) void {
    defer proc_free(h, proc);
    const project = &h.subagents[proc.project];
    if (!project.open) return;
    // A run that ended may leave a tree: the next sweep checks at once.
    project.cleaner.kick();
    host.wal_fold.submit(h, proc.project, .runs, proc.id());
    const index = project.scheduler.actor.find(proc.id()) orelse return;
    var arena_state: std.heap.ArenaAllocator = .init(h.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    if (proc.start_failure) |failure| {
        project.scheduler.send_end(.{ .turn_ended = .{
            .run = index,
            .end = .{ .failed = .{ .cause = .start, .@"error" = failure.text() } },
        } });
        return;
    }
    const child = &proc.child;
    const end = child.end.?;
    if (end == .failed_start) {
        project.scheduler.send_end(.{ .turn_ended = .{ .run = index, .end = .{ .failed = .{
            .cause = .start,
            .@"error" = "the subagent runner did not start",
        } } } });
        return;
    }
    const code: i64 = switch (end) {
        .exited, .crashed => |code| code,
        .signaled => 0,
        .failed_start => unreachable,
    };
    const output = child.stdout.data.items;
    var msg: Actor.Msg = if (wire.find_end(arena, output)) |line| switch (line.status) {
        .completed => .{ .turn_ended = .{
            .run = index,
            .end = .{ .done = line.text },
            .usage = line.usage,
        } },
        // An interrupted turn is no cause by itself: a cancel ended the run already, so
        // here the agent went away, a death.
        .interrupted => interrupted: {
            if (line.usage.calls > 0) project.scheduler.send(.{ .usage = .{
                .run = index,
                .call = line.usage,
            } }) catch |err| {
                std.log.warn(
                    "subagents: the last usage of run {d} was not taken: {t}",
                    .{ index, err },
                );
            };
            break :interrupted .{ .exited = .{
                .run = index,
                .code = code,
                .why = clip(line.text),
            } };
        },
        .failed => .{ .turn_ended = .{ .run = index, .end = .{ .failed = .{
            .cause = line.cause(),
            .@"error" = clip(line.text),
            .progress = line.progress,
        } }, .usage = line.usage } },
        // The agent's wait ended the turn: the run sleeps without a process.
        .wait => .{ .turn_ended = .{ .run = index, .end = .{ .wait = .{
            .kind = line.wait.?.kind,
            .arg = line.wait.?.arg,
            .until_ms = line.wait.?.until_ms,
        } }, .usage = line.usage } },
    } else if (wire.find_failed(arena, output)) |text|
        .{ .turn_ended = .{
            .run = index,
            .end = .{ .failed = .{ .cause = .start, .@"error" = clip(text) } },
        } }
    else
        .{ .exited = .{ .run = index, .code = code, .why = exit_why(arena, child) } };
    if (msg == .exited) msg.exited.tool = wire.last_tool(arena, output);
    project.scheduler.send_end(msg);
}

/// Why a runner went away: "killed by signal N", then " · " and the panic in its stderr or,
/// with no panic, its last stderr line.
fn exit_why(arena: std.mem.Allocator, child: *const Child) []const u8 {
    var stderr = child.stderr.data.items;
    if (stderr.len == STDERR_MAX) {
        // The first line at the capture limit may start in the middle of a line.
        if (std.mem.findScalar(u8, stderr, '\n')) |at| stderr = stderr[at + 1 ..];
    }
    const last = panic_reason(arena, stderr) orelse last_exit_line(stderr);
    return switch (child.end.?) {
        // Out of memory keeps what is known without a new text: the run still ends.
        .signaled => |signal| if (last.len > 0)
            arena.print(
                "killed by signal {d} · {s}",
                .{ signal, last },
            ) catch |err| switch (err) {
                error.OutOfMemory => last,
            }
        else
            arena.print("killed by signal {d}", .{signal}) catch |err| switch (err) {
                error.OutOfMemory => "",
            },
        else => last,
    };
}

/// Sends each usage line the runner wrote so far to the scheduler, as one model call, and each
/// drift line as the run's focus signal: a limit
/// then acts after that call. The other lines stay for `finish`.
fn take_usage(h: *Host, proc: *Proc, seen_bytes: usize) void {
    const project = &h.subagents[proc.project];
    if (!project.open) return;
    const index = project.scheduler.actor.find(proc.id()) orelse return;
    const child = &proc.child;
    const Sink = struct {
        project: *Project,
        run: u32,
        pub fn call(sink: @This(), usage: run_module.Usage) void {
            if (usage.calls == 0) return;
            sink.project.scheduler.send(.{ .usage = .{
                .run = sink.run,
                .call = usage,
            } }) catch |err| {
                std.log.warn(
                    "subagents: a usage line of run {d} was not taken: {t}",
                    .{ sink.run, err },
                );
            };
        }
        pub fn tool_snapshot(sink: @This(), tool: wire.Tool) void {
            const msg: Actor.Msg = .{ .activity = .{
                .run = sink.run,
                .tool = tool.name.len > 0,
                .activity = tool.activity,
                .name = tool.name,
                .call = tool.call,
                .bytes = tool.bytes,
                .wait = tool.wait,
            } };
            sink.project.scheduler.send(msg) catch |err| {
                std.log.warn(
                    "subagents: activity of run {d} was not taken: {t}",
                    .{ sink.run, err },
                );
            };
        }
        pub fn drift(sink: @This(), line: wire.Drift) void {
            sink.project.scheduler.send(.{ .drift = .{
                .run = sink.run,
                .signal = line.signal,
                .level = line.level,
                .text = line.text,
            } }) catch |err| {
                std.log.warn(
                    "subagents: a drift line of run {d} was not taken: {t}",
                    .{ sink.run, err },
                );
            };
        }
    };
    const data = &child.stdout.data;
    const kept = wire.take_usage(Sink, data.items, &proc.skip_line, seen_bytes, .{
        .project = project,
        .run = index,
    });
    data.shrinkRetainingCapacity(kept);
    // One line fills the capture and stdout waits: that line is not kept.
    if (child.stdout_paused) {
        const complete = if (std.mem.findScalarLast(u8, data.items, '\n')) |at| at + 1 else 0;
        if (data.items.len - complete >= STDOUT_LINE_MAX) {
            data.shrinkRetainingCapacity(complete);
            proc.skip_line = true;
        }
    }
    // Reads stdout again when it waits and has room now.
    child.take_stdout(0);
}

/// Stack frames, source markers and the runtime version do not explain the exit.
fn last_exit_line(stderr: []const u8) []const u8 {
    var lines = std.mem.splitBackwardsScalar(u8, stderr, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, &std.ascii.whitespace);
        if (trimmed.len == 0) continue;
        if (std.mem.startsWith(u8, trimmed, "at ")) continue;
        if (std.mem.startsWith(u8, trimmed, "Node.js v")) continue;
        if (std.mem.trim(u8, trimmed, "^~ ").len == 0) continue;
        return trimmed;
    }
    return "";
}

/// The label between the frames of a panic's error return and the frames of the panic.
const PANIC_STACK_LABEL = "stack trace:";
/// The folder of the server's source in the path of a frame.
const SOURCE_ROOT = "server/src/";

/// The panic that ended a runner: its message line, then " · " and the first frame in the
/// server's source. The trace of a panic ends at the start of the process, so its last line
/// does not explain the exit. Null: `stderr` has no panic.
fn panic_reason(arena: std.mem.Allocator, stderr: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, stderr, '\n');
    const message = while (lines.next()) |line| {
        if (run_module.is_panic(line)) break std.mem.trim(u8, line, &std.ascii.whitespace);
    } else return null;
    var trace = lines.rest();
    // The frames of an error return come first: they are not where the panic was.
    if (std.mem.find(u8, trace, PANIC_STACK_LABEL)) |at| {
        trace = trace[at + PANIC_STACK_LABEL.len ..];
    }
    const place = source_frame(trace) orelse return message;
    // Out of memory keeps the message without its frame: the run still ends.
    return arena.print("{s} · {s}", .{ message, place }) catch |err| switch (err) {
        error.OutOfMemory => message,
    };
}

/// The first `server/src/<file>:<line>:<column>` in `trace`, without the folders before it;
/// null: no frame is in the server's source.
fn source_frame(trace: []const u8) ?[]const u8 {
    var from: usize = 0;
    while (std.mem.findPos(u8, trace, from, SOURCE_ROOT)) |at| : (from = at + SOURCE_ROOT.len) {
        // The place of a frame ends at ": " or, with colors on, at an escape.
        const end = std.mem.findAnyPos(u8, trace, at, " \t\r\n\x1b") orelse trace.len;
        const place = std.mem.trimEnd(u8, trace[at..end], ":");
        var parts = std.mem.splitBackwardsScalar(u8, place, ':');
        const column = parts.first();
        const line = parts.next() orelse continue;
        if (parts.rest().len == 0) continue;
        if (is_number(line) and is_number(column)) return place;
    }
    return null;
}

fn is_number(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |byte| if (!std.ascii.isDigit(byte)) return false;
    return true;
}

test "host subagents: a panic in the stderr is the reason, with its first server frame" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    // The frames of the error return come before the label; the trace ends at the process start.
    const trace =
        "info: a line before\n" ++
        "thread 22928379 panic: reached unreachable code\n" ++
        "error return context:\n" ++
        "/w/server/src/runner/early.zig:5:9: 0x105f622f7 in open (ymir-server)\n" ++
        "    return error.Early;\n" ++
        "\n" ++
        "stack trace:\n" ++
        "/zig/lib/std/debug.zig:442:14: 0x104f9c257 in assert (ymir-server)\n" ++
        "    if (!ok) unreachable; // assertion failure\n" ++
        "             ^\n" ++
        "/w/server/src/codemode/description.zig:77:11: 0x105dde757 in build (ymir-server)\n" ++
        "    assert(!options.report or options.form == .subagent);\n" ++
        "/w/server/src/main.zig:109:59: 0x1051416cf in main (ymir-server)\n" ++
        "???:?:?: 0x18f174d7b in start (/usr/lib/dyld)\n";
    try std.testing.expectEqualStrings(
        "thread 22928379 panic: reached unreachable code · " ++
            "server/src/codemode/description.zig:77:11",
        panic_reason(arena, trace).?,
    );
    // Colors on: an escape ends the place of the frame.
    try std.testing.expectEqualStrings(
        "panic: index out of bounds: index 9, len 4 · server/src/a.zig:3:7",
        panic_reason(
            arena,
            "panic: index out of bounds: index 9, len 4\n" ++
                "\x1b[1m/w/server/src/a.zig:3:7\x1b[0m: 0x1 in f (ymir-server)\n",
        ).?,
    );
    // No frame in the server's source: the message alone. A path with no line is not a frame.
    try std.testing.expectEqualStrings(
        "Assertion failed: (db != 0), function step, file sqlite3.c, line 9.",
        panic_reason(
            arena,
            "Assertion failed: (db != 0), function step, file sqlite3.c, line 9.\n" ++
                "see server/src/store for the schema\n",
        ).?,
    );
    try std.testing.expectEqual(null, panic_reason(arena, "first\nError: boom\n  at frame\n"));
    try std.testing.expectEqual(null, panic_reason(arena, ""));
}

fn clip(text: []const u8) []const u8 {
    return text[0..@min(text.len, ERROR_MAX)];
}

const testing = std.testing;

test "subagents table: every slot opens and closes again, and an index past the table does not" {
    const gpa = testing.allocator;
    const io = testing.io;
    var clock: @import("../clock.zig").FakeClock = .{};
    var loop = try host.Loop.init(gpa, io, clock.clock(), .{});
    defer loop.deinit();
    var pool = try host.Pool.init(gpa, io, &loop, host.token(.pool_signal, 0, 0, 0), .{
        .threads = 1,
        .jobs_max = 4,
    });
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const table = try gpa.alloc(Project, host.PROJECTS_MAX);
    defer gpa.free(table);
    init_table(table);
    var h: Host = undefined;
    h = .{
        .gpa = gpa,
        .io = io,
        .loop = &loop,
        .pool = &pool,
        .config = .{
            .listen_dir = "",
            .starter = .{ .context = &h, .vtable = &.{ .start = DeleteReceiver.no_start } },
            .build = "",
            .clock = clock.clock(),
        },
        .subagents = table,
        .out = .init(gpa),
        .arena = .init(gpa),
    };
    defer h.arena.deinit();
    defer h.out.deinit();
    defer h.projects.deinit(gpa);
    // The pool ends first: no preparation job is left when the projects close.
    defer stop(&h);
    defer pool.deinit();
    for (0..host.PROJECTS_MAX + 1) |index| {
        const root = try std.fs.path.join(arena, &.{ base, try arena.print("p{d}", .{index}) });
        try std.Io.Dir.cwd().createDirPath(io, root);
        try h.projects.append(gpa, .{ .root = root, .id = try arena.print("id{d}", .{index}) });
    }
    for (table) |*slot| try testing.expect(!slot.open);
    // Each slot opens, closes and opens again, up to the table's limit.
    for (0..host.PROJECTS_MAX) |index| {
        try testing.expect(open(&h, @intCast(index), .create));
        try testing.expect(table[index].open);
        try testing.expectEqual(@as(u32, @intCast(index)), table[index].index);
        close(&h, &table[index]);
        try testing.expect(!table[index].open);
        try testing.expect(open(&h, @intCast(index), .existing));
    }
    // A project past the table has no subagents.
    try testing.expect(!open(&h, host.PROJECTS_MAX, .create));
}

const DeleteReceiver = struct {
    const gpa = testing.allocator;
    const io = testing.io;
    const Coordination = @import("../runner/coordination.zig");
    const catalog = @import("../codemode/catalog.zig");
    const codemode = @import("../codemode/codemode.zig");
    const work = @import("work.zig");
    const BELL_TOKEN = host.token(.bell, 0, 0, 0);
    const POOL_TOKEN = host.token(.pool_signal, 0, 0, 0);
    const ARGS = "{id='yw_delete', discard=true}";
    const Answer = struct { text: []const u8, failed: bool };

    clock: @import("../clock.zig").FakeClock = .{},
    project: [1]Project = .{.{}},
    h: Host = undefined,
    loop: host.Loop = undefined,
    pool: host.Pool = undefined,
    runner: Coordination = undefined,
    /// The runner's coordination catalog.
    tools: catalog.Catalog = undefined,
    bell_ready: bool = false,
    pool_ready: bool = false,

    fn no_start(_: *anyopaque, _: host.StartRequest) ?host.Started {
        return null;
    }

    fn init(
        fixture: *DeleteReceiver,
        arena: std.mem.Allocator,
        root: []const u8,
        cwd: []const u8,
    ) !void {
        fixture.loop = try host.Loop.init(gpa, io, fixture.clock.clock(), .{});
        errdefer fixture.loop.deinit();
        fixture.pool = try host.Pool.init(gpa, io, &fixture.loop, POOL_TOKEN, .{
            .threads = 1,
            .jobs_max = 4,
        });
        fixture.h = .{
            .gpa = gpa,
            .io = io,
            .loop = &fixture.loop,
            .pool = &fixture.pool,
            .config = .{
                .listen_dir = "",
                .starter = .{ .context = fixture, .vtable = &.{ .start = no_start } },
                .build = "",
                .clock = fixture.clock.clock(),
            },
            .subagents = &fixture.project,
            .out = .init(gpa),
            .arena = .init(gpa),
        };
        errdefer fixture.close_host();
        try fixture.h.projects.append(gpa, .{ .root = root, .id = "fixture" });
        start(&fixture.h);
        try testing.expect(open(&fixture.h, 0, .create));
        const path = try paths.project_file(arena, .native, root, .project_db);
        try fixture.runner.open(gpa, io, fixture.clock.clock(), .{
            .project_db = try arena.dupeSentinel(u8, path, 0),
            .planner_db = ":memory:",
            .root = root,
            .caller = .{ .id = "sup:s_1", .session = "s_1", .cwd = cwd },
            .reply_timeout_ms = 15_000,
        });
        fixture.tools = try fixture.runner.catalog(.{
            .context = &fixture.runner,
            .vtable = &.{ .list = no_tools, .start = no_call, .wait = no_wait },
        });
    }

    fn close_host(fixture: *DeleteReceiver) void {
        fixture.pool.deinit();
        stop(&fixture.h);
        fixture.h.projects.deinit(gpa);
        fixture.h.out.deinit();
        fixture.h.arena.deinit();
    }

    fn deinit(fixture: *DeleteReceiver) void {
        fixture.runner.deinit();
        fixture.close_host();
        fixture.loop.deinit();
    }

    fn no_tools(_: *anyopaque) []const catalog.Tool {
        return &.{};
    }

    fn no_call(
        _: *anyopaque,
        _: []const u8,
        _: []const u8,
        _: catalog.StartOptions,
        _: *const std.atomic.Value(bool),
    ) catalog.StartError!catalog.CallId {
        return error.UnknownTool;
    }

    fn no_wait(
        _: *anyopaque,
        _: catalog.CallId,
        _: std.mem.Allocator,
    ) error{OutOfMemory}!catalog.Result {
        unreachable;
    }

    // Capture the Lua return or the caught error, without a codemode report heading.
    fn tool_call(fixture: *DeleteReceiver, arena: std.mem.Allocator, input: []const u8) !Answer {
        return fixture.subagent_call(arena, "cleanup", input);
    }

    fn status_call(fixture: *DeleteReceiver, arena: std.mem.Allocator, input: []const u8) !Answer {
        return fixture.subagent_call(arena, "status", input);
    }

    fn subagent_call(
        fixture: *DeleteReceiver,
        arena: std.mem.Allocator,
        verb: []const u8,
        input: []const u8,
    ) !Answer {
        const stop_flag: std.atomic.Value(bool) = .init(false);
        const script = try arena.print(
            "local args = {s}; local ok, result = pcall(workflow.{s}, args); " ++
                "return (ok and 'ok:' or 'error:') .. tostring(result)",
            .{ input, verb },
        );
        const result = try codemode.run(gpa, arena, fixture.tools, script, .{
            .stop = &stop_flag,
            .coordination = fixture.runner.helpers(),
        });
        if (result.failed) return error.ScriptFailed;
        if (std.mem.cutPrefix(u8, result.text, "ok:")) |value| {
            return .{ .text = value, .failed = false };
        }
        if (std.mem.cutPrefix(u8, result.text, "error:")) |value| {
            return .{ .text = value, .failed = true };
        }
        return error.NoToolResult;
    }

    fn receive(
        fixture: *DeleteReceiver,
        arena: std.mem.Allocator,
        input: []const u8,
        finish_delete: bool,
    ) !Answer {
        var call = try io.concurrent(tool_call, .{ fixture, arena, input });
        errdefer if (call.cancel(io)) |_| {} else |err| {
            std.log.warn("subagent delete fixture: call did not finish: {t}", .{err});
        };
        try fixture.event(BELL_TOKEN);
        on_bell(&fixture.h);
        if (finish_delete) try fixture.finish_job();
        return call.await(io);
    }

    fn finish_job(fixture: *DeleteReceiver) !void {
        try fixture.event(POOL_TOKEN);
        work.on_pool(&fixture.h);
        try testing.expect(fixture.project[0].delete_job == null);
    }

    fn event(fixture: *DeleteReceiver, wanted: host.Token) !void {
        const ready = if (wanted == POOL_TOKEN) &fixture.pool_ready else &fixture.bell_ready;
        var events: [8]host.Loop.Event = undefined;
        for (0..8) |_| {
            if (ready.*) {
                ready.* = false;
                return;
            }
            const batch = try fixture.loop.wait(&events, 5 * std.time.ns_per_s);
            if (batch.len == 0) return error.FixtureTimeout;
            for (batch) |entry| switch (entry.token) {
                POOL_TOKEN => fixture.pool_ready = true,
                BELL_TOKEN => fixture.bell_ready = true,
                else => {},
            };
        }
        return error.FixtureTimeout;
    }

    fn seed(
        fixture: *DeleteReceiver,
        id: []const u8,
        tree: []const u8,
        branch: []const u8,
        cleanup: run_module.Cleanup,
    ) !void {
        try db_module.run_put(fixture.project[0].db, gpa, &.{
            .id = id,
            .parent = "sup:s_1",
            .state = .done,
            .wt_path = tree,
            .wt_branch = branch,
            .wt_base = "main",
            .cleanup = cleanup,
        }, "s_1", null);
    }

    fn outcome(answer: Answer, expected: []const u8, failed: bool) !void {
        try testing.expectEqualStrings(expected, answer.text);
        try testing.expectEqual(failed, answer.failed);
    }

    fn git_line(arena: std.mem.Allocator, root: []const u8, argv: []const []const u8) ![]const u8 {
        return std.mem.trimEnd(u8, (try git_exec.git(arena, io, root, argv)) orelse
            return error.GitFailed, "\r\n");
    }

    fn row(
        arena: std.mem.Allocator,
        tree: []const u8,
        head: []const u8,
        tail: []const u8,
    ) ![]const u8 {
        return arena.print("yw_delete · done · branch ymir/w unmerged (ahead 2 of main)" ++
            " · worktree {s} [source] · head {s}{s}", .{ tree, head[0..12], tail });
    }

    fn expect_run(
        fixture: *DeleteReceiver,
        id: []const u8,
        cleanup: []const u8,
        tree: []const u8,
        branch: []const u8,
    ) !void {
        var query = try fixture.project[0].db.prepare("SELECT json_extract(data,'$.cleanup'), " ++
            "json_extract(data,'$.wt_path'),json_extract(data,'$.wt_branch') FROM run WHERE id=?1");
        defer query.finalize();
        try query.bind_text(1, id);
        try testing.expect(try query.step());
        try testing.expectEqualStrings(cleanup, query.column_text(0));
        try testing.expectEqualStrings(tree, query.column_text(1));
        try testing.expectEqualStrings(branch, query.column_text(2));
    }
};

const HeldCleanup = struct {
    job: ?host.Pool.Job = null,

    fn submit(context: *anyopaque, job: host.Pool.Job) error{ QueueFull, Stopping }!void {
        const held: *HeldCleanup = @ptrCast(@alignCast(context));
        if (held.job != null) return error.QueueFull;
        held.job = job;
    }
};

test "subagent delete receiver: live delete and cleanup reservations, caller/project dirs" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const tree = try @import("../subagent/git_facts.zig").test_repo(arena, io, &tmp);
    const root = std.fs.path.dirname(tree).?;
    const head = try DeleteReceiver.git_line(arena, tree, &.{ "rev-parse", "HEAD" });
    {
        var fixture: DeleteReceiver = .{};
        try fixture.init(arena, root, tree);
        defer fixture.deinit();
        try fixture.seed("yw_delete", tree, "ymir/w", .waiting);
        _ = try fixture.project[0].scheduler.recover();
        var held: HeldCleanup = .{};
        fixture.project[0].cleaner.executor = .{
            .context = &held,
            .submit_fn = HeldCleanup.submit,
        };

        // Start one delete and leave its completion in the pool. A second call may not
        // displace it, and a due cleanup sweep must not submit while it is held.
        const first = try requests.send(fixture.project[0].db, arena, "sup:s_1", .{
            .kind = .housekeep,
            .housekeep = .{ .cwd = tree, .args = .{ .id = "yw_delete", .discard = true } },
        }, 0);
        fixture.project[0].cleaner.kick();
        serve(&fixture.project[0]);
        try testing.expectEqual(first, fixture.project[0].delete_job.?.call);
        try testing.expect(held.job == null);
        try DeleteReceiver.outcome(
            try fixture.receive(arena, DeleteReceiver.ARGS, false),
            "another delete is at work; retry in a moment",
            true,
        );
        try testing.expectEqual(first, fixture.project[0].delete_job.?.call);
        try testing.expect(held.job == null);
        try fixture.finish_job();
        const reply = (try db_module.reply_take(fixture.project[0].db, arena, first)) orelse
            return error.NoFirstReply;
        try testing.expect((try requests.parse_reply(arena, reply.text)).ok);

        const caller_refusal = try DeleteReceiver.row(
            arena,
            tree,
            head,
            " · cleanup waiting · 0 min · \"two\" → refused: " ++
                "your own folder is in its worktree",
        );
        try DeleteReceiver.outcome(
            try fixture.receive(arena, DeleteReceiver.ARGS, true),
            try arena.print("0 deleted.\n{s}", .{caller_refusal}),
            false,
        );
        try testing.expect(held.job == null);

        // A real cleaner submission owns a slot and the tree, even before its executor runs it.
        serve(&fixture.project[0]);
        try testing.expect(held.job != null);
        fixture.runner.coordinator.caller.cwd = root;
        const cleanup_refusal = try DeleteReceiver.row(
            arena,
            tree,
            head,
            " · cleanup waiting · 0 min · \"two\" → refused: " ++
                "a cleanup check is at work on it; retry in a moment",
        );
        try DeleteReceiver.outcome(
            try fixture.receive(arena, DeleteReceiver.ARGS, true),
            try arena.print("0 deleted.\n{s}", .{cleanup_refusal}),
            false,
        );
        try fixture.expect_run("yw_delete", "waiting", tree, "ymir/w");
        try std.Io.Dir.cwd().access(io, tree, .{});
        try testing.expectEqualStrings(
            head,
            try DeleteReceiver.git_line(arena, root, &.{ "rev-parse", "ymir/w" }),
        );

        // Finish the retained cleaner job before freeing its slot; the dirty tree still stays.
        const job = held.job.?;
        job.run(job.context);
        cleaned(&fixture.h, 0, job.token);
    }

    // A project can have its scheduler folder inside a linked checkout. The runner is
    // outside that tree; only the independent host guard protects the project folder.
    var inside_fixture: DeleteReceiver = .{};
    try inside_fixture.init(arena, tree, root);
    defer inside_fixture.deinit();
    try inside_fixture.seed("yw_delete", tree, "ymir/w", .none);
    const host_refusal = try DeleteReceiver.row(
        arena,
        tree,
        head,
        " · 0 min · \"two\" → refused: the running Ymir's folder is in its worktree",
    );
    try DeleteReceiver.outcome(
        try inside_fixture.receive(arena, DeleteReceiver.ARGS, true),
        try arena.print("0 deleted.\n{s}", .{host_refusal}),
        false,
    );
    try inside_fixture.expect_run("yw_delete", "", tree, "ymir/w");
    try std.Io.Dir.cwd().access(io, tree, .{});
}

test "subagent delete receiver: database failure, reply failure and a committed delete" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const tree = try @import("../subagent/git_facts.zig").test_repo(arena, io, &tmp);
    const root = std.fs.path.dirname(tree).?;
    const head = try DeleteReceiver.git_line(arena, tree, &.{ "rev-parse", "HEAD" });
    var fixture: DeleteReceiver = .{};
    try fixture.init(arena, root, root);
    defer fixture.deinit();
    try fixture.seed("yw_delete", tree, "ymir/w", .none);

    // Keep the request connection open but give the pool read a root without a DB.
    fixture.h.projects.items[0].root = tree;
    // The pool read logs one warning (CantOpen) here; the outcome below asserts that failure.
    // Errors still reach the test output.
    const level = testing.log_level;
    testing.log_level = .err;
    const no_db = fixture.receive(arena, DeleteReceiver.ARGS, true);
    testing.log_level = level;
    try DeleteReceiver.outcome(try no_db, housekeeping.DB_FAILED, true);
    fixture.h.projects.items[0].root = root;
    try fixture.expect_run("yw_delete", "", tree, "ymir/w");
    try std.Io.Dir.cwd().access(io, tree, .{});

    // Reject only the result payload. The plain failure must still reach the caller.
    const db = fixture.project[0].db;
    try db.exec("CREATE TEMP TRIGGER reject_delete_answer BEFORE INSERT ON reply " ++
        "WHEN NEW.key LIKE 'scheduler-%' AND json_type(NEW.body,'$.housekeep')='object' " ++
        "BEGIN SELECT RAISE(ABORT,'fixture cannot write the answer'); END");
    // The rejected answer logs one warning (Constraint); the outcome asserts the plain failure.
    testing.log_level = .err;
    const no_answer = fixture.receive(arena, "{id='yw_delete', dry=true, " ++
        "discard=true}", true);
    testing.log_level = level;
    try DeleteReceiver.outcome(try no_answer, housekeeping.ENCODE_FAILED, true);
    try db.exec("DROP TRIGGER reject_delete_answer");
    const dry_row = try DeleteReceiver.row(arena, tree, head, " · 0 min · \"two\" → delete");
    try DeleteReceiver.outcome(
        try fixture.receive(arena, "{id='yw_delete', dry=true, discard=true, expect=1}", true),
        try arena.print("dry run: 1 would go.\n{s}", .{dry_row}),
        false,
    );
    try DeleteReceiver.outcome(
        try fixture.receive(arena, "{id='yw_delete', discard=true, expect=2}", true),
        try arena.print("expect=2, but 1 would go: nothing deleted.\n{s}", .{dry_row}),
        true,
    );
    try fixture.expect_run("yw_delete", "", tree, "ymir/w");
    try std.Io.Dir.cwd().access(io, tree, .{});

    const tail = try arena.print(
        " · 0 min · \"two\" → deleted: worktree {s} removed; branch ymir/w deleted at {s}",
        .{ tree, head },
    );
    const row = try DeleteReceiver.row(arena, tree, head, tail);
    try DeleteReceiver.outcome(
        try fixture.receive(arena, DeleteReceiver.ARGS, true),
        try arena.print("1 deleted.\n{s}", .{row}),
        false,
    );
    try fixture.expect_run("yw_delete", "deleted", "", "");
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, tree, .{}));
    try testing.expectEqual(
        null,
        try git_exec.git(arena, io, root, &.{ "show-ref", "--verify", "refs/heads/ymir/w" }),
    );
}

test "subagent delete receiver: git refuses worktree/branch; status keeps deletion reason" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const tree = try @import("../subagent/git_facts.zig").test_repo(arena, io, &tmp);
    const root = std.fs.path.dirname(tree).?;
    const head = try DeleteReceiver.git_line(arena, tree, &.{ "rev-parse", "HEAD" });
    var fixture: DeleteReceiver = .{};
    try fixture.init(arena, root, root);
    defer fixture.deinit();
    try fixture.seed("yw_delete", tree, "ymir/w", .none);
    try fixture.seed("yw_missing", "", "ymir/missing", .none);

    // With no worktree, a failed ref deletion still records the reason and keeps the ref.
    _ = try DeleteReceiver.git_line(arena, root, &.{ "branch", "ymir/branch-only", "main" });
    const branch_head = try DeleteReceiver.git_line(
        arena,
        root,
        &.{ "rev-parse", "ymir/branch-only" },
    );
    try fixture.seed("yw_branch", "", "ymir/branch-only", .none);
    const branch_prefix = try arena.print(
        "0 deleted.\nyw_branch · done · branch ymir/branch-only merged (ahead 0 of main)" ++
            " · head {s} · 0 min · \"init\" → refused: ",
        .{branch_head[0..12]},
    );
    const delete_branch = "{id='yw_branch', discard=true}";
    const other_tree = try std.fs.path.join(arena, &.{ root, "branch-tree" });
    _ = try DeleteReceiver.git_line(
        arena,
        root,
        &.{ "worktree", "add", other_tree, "ymir/branch-only" },
    );
    try DeleteReceiver.outcome(
        try fixture.receive(arena, delete_branch, true),
        try arena.print("{s}its branch is checked out in {s}", .{ branch_prefix, other_tree }),
        false,
    );
    try fixture.expect_run("yw_branch", "", "", "ymir/branch-only");
    try std.Io.Dir.cwd().access(io, other_tree, .{});
    _ = try DeleteReceiver.git_line(arena, root, &.{ "worktree", "remove", other_tree });

    const lock = "repo/.git/refs/heads/ymir/branch-only.lock";
    try tmp.dir.writeFile(io, .{ .sub_path = lock, .data = "" });
    const branch_refusal = try arena.print(
        "{s}the branch ymir/branch-only could not be deleted (it moved from {s}?)",
        .{ branch_prefix, branch_head },
    );
    try DeleteReceiver.outcome(
        try fixture.receive(arena, delete_branch, true),
        branch_refusal,
        false,
    );
    try fixture.expect_run("yw_branch", "deleted", "", "ymir/branch-only");
    try testing.expectEqualStrings(
        branch_head,
        try DeleteReceiver.git_line(arena, root, &.{ "rev-parse", "ymir/branch-only" }),
    );
    try DeleteReceiver.outcome(try fixture.status_call(
        arena,
        "{id='yw_branch'}",
    ), "yw_branch · subagent · done · done: answered · " ++
        "answer cost own: cost unknown; subtree: cost unknown (excludes summaries and " ++
        "keepwarm) · usage own: 0 turns, 0 tokens, 0 s active; subtree: 0 tokens · \n" ++
        "cleanup deleted: deleted by sup:s_1: its worktree and branch were already gone\n" ++
        "worktree: none (worktree=false), works in \n" ++
        "branch: ymir/branch-only · base main · merged into base: unknown\n" ++
        "event cleanup: deleted by sup:s_1: its worktree and branch were already gone", false);
    try tmp.dir.deleteFile(io, lock);

    // A locked checkout requires two --force flags. A discard never supplies the second.
    _ = try DeleteReceiver.git_line(arena, root, &.{ "worktree", "lock", tree });
    const refusal = try DeleteReceiver.row(
        arena,
        tree,
        head,
        try arena.print(
            " · 0 min · \"two\" → refused: git could not remove the worktree {s}",
            .{tree},
        ),
    );
    try DeleteReceiver.outcome(
        try fixture.receive(arena, DeleteReceiver.ARGS, true),
        try arena.print("0 deleted.\n{s}", .{refusal}),
        false,
    );
    try fixture.expect_run("yw_delete", "", tree, "ymir/w");
    try std.Io.Dir.cwd().access(io, tree, .{});
    try testing.expectEqualStrings(
        head,
        try DeleteReceiver.git_line(arena, root, &.{ "rev-parse", "ymir/w" }),
    );
    _ = try DeleteReceiver.git_line(arena, root, &.{ "worktree", "unlock", tree });

    // The ref is readable at selection and recheck, but Git cannot lock it to delete it.
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.git/refs/heads/ymir/w.lock", .data = "" });
    const partial = try DeleteReceiver.row(
        arena,
        tree,
        head,
        try arena.print(
            " · 0 min · \"two\" → refused: worktree {s} removed; " ++
                "the branch ymir/w could not be deleted (it moved from {s}?)",
            .{ tree, head },
        ),
    );
    try DeleteReceiver.outcome(
        try fixture.receive(arena, DeleteReceiver.ARGS, true),
        try arena.print("0 deleted.\n{s}", .{partial}),
        false,
    );
    try fixture.expect_run("yw_delete", "deleted", "", "ymir/w");
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, tree, .{}));
    try testing.expectEqualStrings(
        head,
        try DeleteReceiver.git_line(arena, root, &.{ "rev-parse", "ymir/w" }),
    );
    try tmp.dir.deleteFile(io, "repo/.git/refs/heads/ymir/w.lock");

    try DeleteReceiver.outcome(
        try fixture.receive(arena, "{id='yw_missing'}", true),
        "1 deleted.\nyw_missing · done · orphan row · 0 min → deleted",
        false,
    );
    try fixture.expect_run("yw_missing", "deleted", "", "");
    try DeleteReceiver.outcome(try fixture.status_call(
        arena,
        "{id='yw_missing'}",
    ), "yw_missing · subagent · done · done: answered · " ++
        "answer cost own: cost unknown; subtree: cost unknown (excludes summaries and " ++
        "keepwarm) · usage own: 0 turns, 0 tokens, 0 s active; subtree: 0 tokens · \n" ++
        "cleanup deleted: deleted by sup:s_1: its worktree and branch were already gone\n" ++
        "worktree: none (worktree=false), works in \n" ++
        "branch: (deleted) · base main · merged into base: unknown\n" ++
        "event cleanup: deleted by sup:s_1: its worktree and branch were already gone", false);
}

const H22Host = struct {
    const gpa = testing.allocator;
    const io = testing.io;
    const POOL_TOKEN = host.token(.pool_signal, 0, 0, 0);
    const NOOP_RUNNERS: Scheduler.Runners.VTable = .{ .spawn = noop_spawn, .kill = noop_kill };

    clock: @import("../clock.zig").FakeClock = .{ .wall = 10_000 },
    project: [1]Project = .{.{}},
    h: Host = undefined,
    loop: host.Loop = undefined,
    pool: host.Pool = undefined,

    fn no_start(_: *anyopaque, _: host.StartRequest) ?host.Started {
        return null;
    }

    fn noop_spawn(_: *anyopaque, _: *const Run) void {}
    fn noop_kill(_: *anyopaque, _: *const Run) void {}

    fn init(self: *H22Host, root: []const u8, mode: Open) !void {
        self.loop = try host.Loop.init(gpa, io, self.clock.clock(), .{});
        errdefer self.loop.deinit();
        self.pool = try host.Pool.init(gpa, io, &self.loop, POOL_TOKEN, .{
            .threads = 1,
            .jobs_max = 4,
        });
        errdefer self.pool.deinit();
        self.h = .{
            .gpa = gpa,
            .io = io,
            .loop = &self.loop,
            .pool = &self.pool,
            .config = .{
                .listen_dir = "",
                .starter = .{ .context = self, .vtable = &.{ .start = no_start } },
                .build = "",
                .clock = self.clock.clock(),
            },
            .subagents = &self.project,
            .out = .init(gpa),
            .arena = .init(gpa),
        };
        errdefer self.deinit_host();
        try self.h.projects.append(gpa, .{ .root = root, .id = "h22" });
        start(&self.h);
        try testing.expect(open(&self.h, 0, mode));
        self.project[0].scheduler.options.runners = .{ .context = self, .vtable = &NOOP_RUNNERS };
    }

    fn deinit_host(self: *H22Host) void {
        self.pool.deinit();
        stop(&self.h);
        self.h.projects.deinit(gpa);
        self.h.out.deinit();
        self.h.arena.deinit();
    }

    fn deinit(self: *H22Host) void {
        self.deinit_host();
        self.loop.deinit();
    }

    fn new_run(id: []const u8, parent: []const u8) !Run {
        return .{
            .id = try gpa.dupe(u8, id),
            .parent = try gpa.dupe(u8, parent),
            .name = try gpa.dupe(u8, "worker"),
            .task = try gpa.dupe(u8, "task"),
            .restart = .temporary,
        };
    }
};

test "subagent H22: ended held run persists unheld told state across host restart" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    {
        var first: H22Host = .{};
        try first.init(root, .create);
        defer first.deinit();
        const s = &first.project[0].scheduler;
        limits_put(first.project[0].db, .{ .global = 1, .session = 1 }, false);
        _ = try s.start(try H22Host.new_run("yw_busy", "sup:s1"));
        var held_run = try H22Host.new_run("yw_held", "sup:s1");
        try held_run.set(gpa, "wt_path", "/tmp/h22-wt");
        const held_idx = try s.start(held_run);
        try testing.expectEqual(run_module.State.queued, s.actor.get(held_idx).state);
        try testing.expectEqual(run_module.Held.global, s.actor.get(held_idx).held);

        // Cancel the held run: notice goes out and unheld + told state persists atomically.
        try s.send(.{ .cancel = .{ .run = held_idx, .reason = "skip hold" } });
        try testing.expectEqual(run_module.State.cancelled, s.actor.get(held_idx).state);
        try testing.expect(s.actor.get(held_idx).told);
        try testing.expectEqual(run_module.Held.none, s.actor.get(held_idx).held);
        try testing.expectEqual(@as(u32, 0), s.actor.get(held_idx).held_max);
        try testing.expectEqual(run_module.WaitKind.none, s.actor.get(held_idx).wait_kind);

        // Also seed a legacy stale row on disk with terminal state + held fields to verify
        // restart reconciliation clears it cleanly.
        var stale: Run = .{
            .id = "yw_stale_held",
            .parent = "sup:s1",
            .state = .done,
            .cleanup = .waiting,
            .held = .session,
            .held_max = 2,
            .wait_kind = .limit,
            .wait_until = 99_999,
            .told = true,
        };
        try db_module.run_put(first.project[0].db, gpa, &stale, "s1", null);
    }

    // Restart the host against the same project.db: recover reloads cleanup=.waiting rows.
    var restarted: H22Host = .{};
    try restarted.init(root, .existing);
    defer restarted.deinit();
    const s2 = &restarted.project[0].scheduler;

    for ([_][]const u8{ "yw_held", "yw_stale_held" }) |id| {
        const idx = s2.actor.find(id) orelse return error.MissingRecoveredRun;
        const mem = s2.actor.get(idx);
        try testing.expect(mem.state.terminal());
        try testing.expect(mem.told);
        try testing.expectEqual(run_module.Held.none, mem.held);
        try testing.expectEqual(@as(u32, 0), mem.held_max);
        try testing.expectEqual(run_module.WaitKind.none, mem.wait_kind);
        try testing.expectEqual(@as(i64, 0), mem.wait_until);

        var disk = (try db_module.run_get(restarted.project[0].db, gpa, id)) orelse
            return error.MissingPersistedRun;
        defer disk.deinit(gpa);
        try testing.expect(disk.told);
        try testing.expectEqual(run_module.Held.none, disk.held);
        try testing.expectEqual(@as(u32, 0), disk.held_max);
        try testing.expectEqual(run_module.WaitKind.none, disk.wait_kind);
        try testing.expectEqual(@as(i64, 0), disk.wait_until);
    }
}

test "subagent H22: failed told mark and failed notice delivery recover on slice and stop" {
    const gpa = testing.allocator;
    const io = testing.io;
    testing.log_level = .err;
    defer testing.log_level = .warn;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    // Case 1: told mark and row update fail on end, then host stop flushes unheld/told state
    // before restart so the next host never reloads it as untold/running.
    {
        var first: H22Host = .{};
        try first.init(root, .create);
        defer first.deinit();
        const s = &first.project[0].scheduler;
        var run_a = try H22Host.new_run("yw_told_fail", "sup:s1");
        try run_a.set(gpa, "wt_path", "/tmp/h22-told");
        run_a.report = .pass;
        const a = try s.start(run_a);

        try first.project[0].db.exec(
            "CREATE TRIGGER h22_block_told BEFORE UPDATE ON run " ++
                "WHEN NEW.state <> 'running' OR json_extract(NEW.data, '$.told') = 1 " ++
                "BEGIN SELECT RAISE(ABORT, 'told_fail'); END",
        );
        s.send_end(.{ .turn_ended = .{ .run = a, .end = .{ .done = "finished" } } });
        try testing.expectEqual(run_module.State.done, s.actor.get(a).state);
        try testing.expect(s.actor.get(a).told);
        try testing.expect(s.actor.entries.items[a].unsaved);
        try testing.expectEqual(
            @as(u32, 1),
            try db_module.mail_unread(first.project[0].db, "sup:s1"),
        );

        // DB recovers before host stop: stop() flushes the unsaved told+unheld row.
        try first.project[0].db.exec("DROP TRIGGER h22_block_told");
    }

    // Restart and verify Case 1 persisted told=true with no duplicate notice, then test Case 2.
    var second: H22Host = .{};
    try second.init(root, .existing);
    defer second.deinit();
    const db = second.project[0].db;
    const s2 = &second.project[0].scheduler;

    var disk_a = (try db_module.run_get(db, gpa, "yw_told_fail")) orelse
        return error.MissingPersistedRun;
    defer disk_a.deinit(gpa);
    try testing.expectEqual(run_module.State.done, disk_a.state);
    try testing.expect(disk_a.told);
    try testing.expectEqual(run_module.Held.none, disk_a.held);
    try testing.expectEqual(@as(u32, 1), try db_module.mail_unread(db, "sup:s1"));

    // Case 2: notice delivery itself fails (mail write blocked), so told is not set yet;
    // the next on_slice retries cleanly instead of stranding the notice until restart.
    const parent = try s2.start(try H22Host.new_run("yw_parent", "sup:s1"));
    var child_run = try H22Host.new_run("yw_child", "yw_parent");
    child_run.report = .pass;
    const child = try s2.start(child_run);
    try s2.send(.{ .turn_ended = .{
        .run = parent,
        .end = .{ .wait = .{ .kind = .subagent, .arg = "yw_child" } },
    } });
    try testing.expectEqual(run_module.State.sleeping, s2.actor.get(parent).state);
    try db.exec(
        "CREATE TRIGGER h22_block_mail BEFORE INSERT ON mail " ++
            "BEGIN SELECT RAISE(ABORT, 'mail_fail'); END",
    );
    s2.send_end(.{ .turn_ended = .{ .run = child, .end = .{ .done = "child done" } } });
    try testing.expectEqual(run_module.State.done, s2.actor.get(child).state);
    try testing.expect(!s2.actor.get(child).told);
    try testing.expect(s2.actor.entries.items[child].end_notice_pending);
    try testing.expectEqual(@as(u32, 0), try db_module.mail_unread(db, "yw_parent"));
    try testing.expectEqual(run_module.State.sleeping, s2.actor.get(parent).state);

    // DB recovers: the next host slice delivers the stranded notice, marks told, and wakes parent.
    try db.exec("DROP TRIGGER h22_block_mail");
    second.clock.wall += 500;
    on_slice(&second.h);
    try testing.expect(s2.actor.get(child).told);
    try testing.expect(!s2.actor.entries.items[child].end_notice_pending);
    try testing.expectEqual(@as(u32, 1), try db_module.mail_unread(db, "yw_parent"));
    try testing.expectEqual(run_module.State.running, s2.actor.get(parent).state);

    var disk_c = (try db_module.run_get(db, gpa, "yw_child")) orelse
        return error.MissingPersistedRun;
    defer disk_c.deinit(gpa);
    try testing.expect(disk_c.told);
    try testing.expectEqual(run_module.Held.none, disk_c.held);

    // Another slice sends no duplicate notice.
    second.clock.wall += 500;
    on_slice(&second.h);
    try testing.expectEqual(@as(u32, 1), try db_module.mail_unread(db, "yw_parent"));
}
