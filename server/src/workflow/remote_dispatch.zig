//! Asynchronous remote target dispatcher for workflow stages and nested workflows
//! (`WorkflowHooks.dispatch_remote`).
//!
//! Validates the target from the layered `.zon` registry (`targets.zig`), resolves any `auth_env`
//! fail-closed, records an initial `.running` row in `project.db`, and executes the transport
//! (`.local`, `.ssh`, `.http`, `.unix`) on a dedicated worker thread so the host event loop is
//! never blocked. When the worker finishes, it pushes a `Completion` onto the dispatcher's
//! mutex-protected queue and invokes the `on_complete` callback (which rings the host bell).
//! The host thread then drains completions, writes the terminal run state (`done` or `failed`)
//! to `project.db`, and wakes the sleeping parent workflow immediately.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Clock = @import("../clock.zig").Clock;
const Child = @import("../process/child.zig");
const db_module = @import("../subagent/db.zig");
const run_module = @import("../subagent/run.zig");
const Scheduler = @import("../subagent/scheduler.zig");
const workflow_runtime = @import("runtime.zig");
const targets = @import("targets.zig");

pub const OUTPUT_BYTES_MAX: usize = 256 * 1024;
const ERROR_BYTES_MAX: usize = 8 * 1024;
pub const RESULT_BYTES_MAX: usize = 64 * 1024;
const TRUNCATED_SUFFIX = "...[truncated]";
pub const MAX_CONCURRENT_REMOTE: usize = 16;
const WATCH_POLL_MS: i64 = 15;
pub const NotifyFn = *const fn (ctx: ?*anyopaque) void;

pub const DispatchOptions = struct {
    db: db_module.Db,
    project_root: []const u8,
    home: []const u8 = "",
    env: []const []const u8 = &.{},
    parent_id: []const u8,
    session: []const u8 = "",
};

pub const ParentWorkflow = struct {
    id: []const u8,
    session: []const u8,
};

pub const Completion = struct {
    run_id: []u8,
    parent_id: []u8,
    session: []u8,
    name: []u8,
    task: []u8,
    cwd: []u8,
    kind: run_module.TaskKind,
    role: run_module.Role,
    created_ms: i64,
    ended_ms: i64,
    ok: bool,
    cancelled: bool = false,
    result: []u8,
    err_msg: []u8,
    worker: ?std.Thread = null,
    pub fn deinit(self: *Completion, gpa: Allocator) void {
        gpa.free(self.run_id);
        gpa.free(self.parent_id);
        gpa.free(self.session);
        gpa.free(self.name);
        gpa.free(self.task);
        gpa.free(self.cwd);
        gpa.free(self.result);
        gpa.free(self.err_msg);
        self.* = undefined;
    }
};

const Job = struct {
    dispatcher: *Dispatcher,
    run_id: []u8,
    parent_id: []u8,
    session: []u8,
    name: []u8,
    task: []u8,
    cwd: []u8,
    kind: run_module.TaskKind,
    role: run_module.Role,
    created_ms: i64,

    target_name: []u8,
    target_kind: targets.TransportKind,
    host: []u8,
    url: []u8,
    socket: []u8,
    user: []u8,
    port: ?u16,
    workdir: []u8,
    command: [][]u8,
    timeout_ms: u64,

    payload_json: []u8,
    auth_token: []u8,
    env: [][]u8,

    fn deinit(self: *Job, gpa: Allocator) void {
        gpa.free(self.run_id);
        gpa.free(self.parent_id);
        gpa.free(self.session);
        gpa.free(self.name);
        gpa.free(self.task);
        gpa.free(self.cwd);
        gpa.free(self.target_name);
        gpa.free(self.host);
        gpa.free(self.url);
        gpa.free(self.socket);
        gpa.free(self.user);
        gpa.free(self.workdir);
        for (self.command) |arg| gpa.free(arg);
        gpa.free(self.command);
        gpa.free(self.payload_json);
        gpa.free(self.auth_token);
        for (self.env) |kv| gpa.free(kv);
        gpa.free(self.env);
        gpa.destroy(self);
    }
};

const ActiveRun = struct {
    run_id: []u8,
    parent_id: []u8,
    session: []u8,
    name: []u8,
    task: []u8,
    cwd: []u8,
    kind: run_module.TaskKind,
    role: run_module.Role,
    created_ms: i64,

    fn deinit(self: *ActiveRun, gpa: Allocator) void {
        gpa.free(self.run_id);
        gpa.free(self.parent_id);
        gpa.free(self.session);
        gpa.free(self.name);
        gpa.free(self.task);
        gpa.free(self.cwd);
        self.* = undefined;
    }
};

const TransportOutcome = struct {
    ok: bool,
    stopped: bool = false,
    result: []const u8 = "",
    err_msg: []const u8 = "",
};

/// Owns background remote-execution worker threads and a thread-safe completion queue.
const WorkerEntry = struct {
    run_id: []u8,
    thread: std.Thread,
};

pub const Dispatcher = struct {
    gpa: Allocator,
    io: Io,
    clock: Clock,
    mutex: Io.Mutex = .init,
    stop: std.atomic.Value(bool) = .init(false),
    in_flight: std.ArrayList(ActiveRun) = .empty,
    completed: std.ArrayList(Completion) = .empty,
    workers: std.ArrayList(WorkerEntry) = .empty,
    on_complete: ?NotifyFn = null,
    on_complete_ctx: ?*anyopaque = null,

    pub fn init(
        gpa: Allocator,
        io: Io,
        clock: Clock,
        on_complete: ?NotifyFn,
        on_complete_ctx: ?*anyopaque,
    ) Dispatcher {
        return .{
            .gpa = gpa,
            .io = io,
            .clock = clock,
            .on_complete = on_complete,
            .on_complete_ctx = on_complete_ctx,
        };
    }

    /// Signals active workers to stop, joins all remaining worker threads, persists any pending or
    /// remaining in-flight remote runs as terminal in `db` when provided, and frees all memory.
    pub fn deinit(self: *Dispatcher, db: ?db_module.Db) void {
        self.stop.store(true, .release);

        self.mutex.lockUncancelable(self.io);
        var remaining_workers = self.workers;
        self.workers = .empty;
        self.mutex.unlock(self.io);
        defer remaining_workers.deinit(self.gpa);

        for (remaining_workers.items) |entry| {
            entry.thread.join();
            self.gpa.free(entry.run_id);
        }

        self.mutex.lockUncancelable(self.io);
        var pending_completed = self.completed;
        self.completed = .empty;
        var remaining_active = self.in_flight;
        self.in_flight = .empty;
        self.mutex.unlock(self.io);

        defer pending_completed.deinit(self.gpa);
        defer remaining_active.deinit(self.gpa);

        for (pending_completed.items) |*item| {
            defer item.deinit(self.gpa);
            if (db) |d| persist_completion(self.gpa, d, item);
        }
        const ended_ms = self.clock.wall_ms();
        for (remaining_active.items) |*active| {
            defer active.deinit(self.gpa);
            if (db) |d| persist_cancelled_active(self.gpa, d, active, ended_ms);
        }
    }

    pub fn pending_completions(self: *Dispatcher) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.completed.items.len;
    }

    /// Returns true while `run_id` is currently executing on a remote worker thread or awaiting
    /// completion drain on the host thread.
    pub fn is_active(self: *Dispatcher, run_id: []const u8) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.in_flight.items) |item| {
            if (std.mem.eql(u8, item.run_id, run_id)) return true;
        }
        for (self.completed.items) |item| {
            if (std.mem.eql(u8, item.run_id, run_id)) return true;
        }
        return false;
    }
    /// Validates `target_name`, records the initial `.running` row in `opts.db`, and dispatches
    /// execution asynchronously on a worker thread.
    pub fn dispatch(
        self: *Dispatcher,
        arena: Allocator,
        opts: DispatchOptions,
        target_name: []const u8,
        spec: workflow_runtime.RemoteSpec,
    ) workflow_runtime.CallbackError!workflow_runtime.StartResult {
        const target = switch (try targets.lookup(
            arena,
            self.io,
            opts.project_root,
            opts.home,
            target_name,
        )) {
            .ok => |t| t,
            .refused => |why| return .{ .refused = why },
        };

        const auth_token = switch (try targets.resolve_auth_token(arena, target, opts.env)) {
            .ok => |tok| tok,
            .refused => |why| return .{ .refused = why },
        };

        const meta = extract_meta(spec, target.name);
        const payload_json = try encode_spec_payload(arena, target.name, spec);
        const now_ms = self.clock.wall_ms();
        const effective_cwd = if (target.workdir.len > 0) target.workdir else opts.project_root;

        var active = try build_active_run(self.gpa, opts, meta, effective_cwd, now_ms);
        var active_owned = true;
        defer if (active_owned) active.deinit(self.gpa);

        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.stop.load(.acquire)) {
                return .{ .refused = "remote dispatch: dispatcher is stopping" };
            }
            if (self.in_flight.items.len >= MAX_CONCURRENT_REMOTE) {
                const msg = try std.fmt.allocPrint(
                    arena,
                    "remote target \"{s}\": concurrency limit ({d}) reached",
                    .{ target.name, MAX_CONCURRENT_REMOTE },
                );
                return .{ .refused = msg };
            }
            try self.in_flight.append(self.gpa, active);
            active_owned = false;
        }
        var registered_in_flight = true;
        errdefer if (registered_in_flight) self.remove_in_flight(meta.id);

        const initial_run: run_module.Run = .{
            .id = meta.id,
            .parent = opts.parent_id,
            .name = meta.name,
            .cwd = effective_cwd,
            .task = meta.task,
            .kind = meta.kind,
            .role = meta.role,
            .restart = .temporary,
            .state = .running,
            .created_ms = now_ms,
            .started_ms = now_ms,
        };
        db_module.run_put(opts.db, self.gpa, &initial_run, opts.session, null) catch |err| {
            std.log.warn(
                "workflow remote_dispatch: initial run_put failed for {s}: {t}",
                .{ meta.id, err },
            );
            return error.Failed;
        };

        const job = self.build_job(
            target,
            opts,
            meta,
            effective_cwd,
            now_ms,
            payload_json,
            auth_token,
        ) catch return error.OutOfMemory;

        const thread = std.Thread.spawn(.{}, worker_main, .{job}) catch |err| {
            job.deinit(self.gpa);
            self.remove_in_flight(meta.id);
            registered_in_flight = false;
            const fail_msg = try std.fmt.allocPrint(
                arena,
                "remote target \"{s}\": failed to spawn worker thread: {t}",
                .{ target.name, err },
            );
            const failed_run: run_module.Run = .{
                .id = meta.id,
                .parent = opts.parent_id,
                .name = meta.name,
                .cwd = effective_cwd,
                .task = meta.task,
                .kind = meta.kind,
                .role = meta.role,
                .restart = .temporary,
                .state = .failed,
                .report = .issues,
                .cause = .other,
                .created_ms = now_ms,
                .started_ms = now_ms,
                .ended_ms = self.clock.wall_ms(),
                .@"error" = fail_msg,
            };
            db_module.run_put(opts.db, self.gpa, &failed_run, opts.session, null) catch |put_err| {
                std.log.warn(
                    "workflow remote_dispatch: spawn-fail run_put failed for {s}: {t}",
                    .{ meta.id, put_err },
                );
            };
            return .{ .refused = fail_msg };
        };
        registered_in_flight = false;

        const worker_run_id = self.gpa.dupe(u8, meta.id) catch {
            self.stop.store(true, .release);
            thread.join();
            return error.OutOfMemory;
        };
        self.mutex.lockUncancelable(self.io);
        self.workers.append(self.gpa, .{
            .run_id = worker_run_id,
            .thread = thread,
        }) catch {
            self.mutex.unlock(self.io);
            self.gpa.free(worker_run_id);
            // Thread is already running; join it on failure to track so it never leaks.
            self.stop.store(true, .release);
            thread.join();
            return error.OutOfMemory;
        };
        self.mutex.unlock(self.io);

        return .{ .ok = try arena.dupe(u8, meta.id) };
    }

    fn remove_in_flight(self: *Dispatcher, run_id: []const u8) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.remove_in_flight_locked(run_id);
    }

    fn remove_in_flight_locked(self: *Dispatcher, run_id: []const u8) void {
        for (self.in_flight.items, 0..) |*item, i| {
            if (std.mem.eql(u8, item.run_id, run_id)) {
                var removed = self.in_flight.swapRemove(i);
                removed.deinit(self.gpa);
                return;
            }
        }
    }

    fn take_worker_locked(self: *Dispatcher, run_id: []const u8) ?std.Thread {
        for (self.workers.items, 0..) |entry, i| {
            if (std.mem.eql(u8, entry.run_id, run_id)) {
                const removed = self.workers.swapRemove(i);
                self.gpa.free(removed.run_id);
                return removed.thread;
            }
        }
        return null;
    }

    /// Drains all finished remote executions on the host thread, joins their finished worker
    /// threads, persists their terminal state to `db`, and wakes any sleeping parent workflow in
    /// `scheduler`.
    pub fn drain(self: *Dispatcher, db: db_module.Db, scheduler: ?*Scheduler) usize {
        var batch: std.ArrayList(Completion) = .empty;
        self.mutex.lockUncancelable(self.io);
        batch = self.completed;
        self.completed = .empty;
        for (batch.items) |*item| {
            item.worker = self.take_worker_locked(item.run_id);
        }
        self.mutex.unlock(self.io);
        defer batch.deinit(self.gpa);

        for (batch.items) |*item| {
            if (item.worker) |thread| {
                thread.join();
                item.worker = null;
            }
            defer item.deinit(self.gpa);
            persist_completion(self.gpa, db, item);
            if (scheduler) |sched| {
                wake_parent_workflow(sched, item.parent_id);
            }
        }
        return batch.items.len;
    }
    fn build_job(
        self: *Dispatcher,
        target: targets.Target,
        opts: DispatchOptions,
        meta: SpecMeta,
        effective_cwd: []const u8,
        created_ms: i64,
        payload_json: []const u8,
        auth_token: []const u8,
    ) Allocator.Error!*Job {
        const gpa = self.gpa;
        const job = try gpa.create(Job);
        errdefer gpa.destroy(job);

        const cmd_copy = try dup_slice(gpa, target.command);
        errdefer free_slice(gpa, cmd_copy);
        const env_copy = try dup_slice(gpa, opts.env);
        errdefer free_slice(gpa, env_copy);

        job.* = .{
            .dispatcher = self,
            .run_id = try gpa.dupe(u8, meta.id),
            .parent_id = try gpa.dupe(u8, opts.parent_id),
            .session = try gpa.dupe(u8, opts.session),
            .name = try gpa.dupe(u8, meta.name),
            .task = try gpa.dupe(u8, meta.task),
            .cwd = try gpa.dupe(u8, effective_cwd),
            .kind = meta.kind,
            .role = meta.role,
            .created_ms = created_ms,
            .target_name = try gpa.dupe(u8, target.name),
            .target_kind = target.kind,
            .host = try gpa.dupe(u8, target.host),
            .url = try gpa.dupe(u8, target.url),
            .socket = try gpa.dupe(u8, target.socket),
            .user = try gpa.dupe(u8, target.user),
            .port = target.port,
            .workdir = try gpa.dupe(u8, target.workdir),
            .command = cmd_copy,
            .timeout_ms = target.timeout_ms,
            .payload_json = try gpa.dupe(u8, payload_json),
            .auth_token = try gpa.dupe(u8, auth_token),
            .env = env_copy,
        };
        return job;
    }
};

/// Resolves the currently running workflow in `scheduler` that initiated `spec`.
/// Matches deterministically via `request_run_id(owner, request_id)` first, falling back to
/// the active `.workflow` run in `.running` state.
pub fn resolve_parent_workflow(
    scheduler: *Scheduler,
    spec: workflow_runtime.RemoteSpec,
) ?ParentWorkflow {
    const spec_id = switch (spec) {
        .child => |c| c.id,
        .workflow => |w| w.id,
    };
    const req_id = switch (spec) {
        .child => |c| c.request_id,
        .workflow => |w| w.request_id,
    };

    var fallback: ?ParentWorkflow = null;
    for (scheduler.actor.entries.items, 0..) |entry, i| {
        if (entry.gone) continue;
        if (entry.run.role != .workflow or entry.run.state != .running) continue;
        const idx: u32 = @intCast(i);
        const candidate: ParentWorkflow = .{
            .id = entry.run.id,
            .session = scheduler.actor.session_of(idx),
        };
        if (req_id.len > 0) {
            var id_buf: [19]u8 = undefined;
            const expected = run_module.request_run_id(&id_buf, entry.run.id, req_id);
            if (std.mem.eql(u8, expected, spec_id)) return candidate;
        }
        if (fallback == null) fallback = candidate;
    }
    return fallback;
}

fn wake_parent_workflow(scheduler: *Scheduler, parent_id: []const u8) void {
    const parent_idx = scheduler.actor.find(parent_id) orelse return;
    const parent = scheduler.actor.get(parent_idx);
    if (parent.role != .workflow or parent.state != .sleeping) return;
    if (parent.wait_kind != .subagent and parent.wait_kind != .children) return;
    scheduler.send(.{ .@"resume" = .{ .run = parent_idx, .text = "" } }) catch |err| {
        std.log.warn(
            "workflow remote_dispatch: failed to wake parent workflow {s}: {t}",
            .{ parent_id, err },
        );
    };
}

const SpecMeta = struct {
    id: []const u8,
    name: []const u8,
    task: []const u8,
    kind: run_module.TaskKind,
    role: run_module.Role,
};

fn extract_meta(spec: workflow_runtime.RemoteSpec, target_name: []const u8) SpecMeta {
    return switch (spec) {
        .child => |c| .{
            .id = c.id,
            .name = if (c.name.len > 0) c.name else target_name,
            .task = c.task,
            .kind = c.kind,
            .role = .subagent,
        },
        .workflow => |w| .{
            .id = w.id,
            .name = if (w.name.len > 0) w.name else target_name,
            .task = if (w.name.len > 0) w.name else w.path,
            .kind = .code,
            .role = .workflow,
        },
    };
}

fn encode_spec_payload(
    arena: Allocator,
    target_name: []const u8,
    spec: workflow_runtime.RemoteSpec,
) Allocator.Error![]const u8 {
    return switch (spec) {
        .child => |c| std.json.Stringify.valueAlloc(arena, .{
            .kind = "child",
            .target = target_name,
            .id = c.id,
            .request_id = c.request_id,
            .name = c.name,
            .task = c.task,
            .role = @tagName(c.kind),
            .model = c.model,
            .base_branch = c.base_branch,
            .worktree = c.worktree,
            .specialization = c.specialization,
            .instructions = c.instructions,
            .commands = c.commands,
            .skills = c.skills,
        }, .{}),
        .workflow => |w| std.json.Stringify.valueAlloc(arena, .{
            .kind = "workflow",
            .target = target_name,
            .id = w.id,
            .request_id = w.request_id,
            .name = w.name,
            .path = w.path,
            .code = w.code,
            .args_json = w.args_json,
            .call_json = w.call_json,
            .depth = w.depth,
        }, .{}),
    };
}

fn dup_slice(gpa: Allocator, src: []const []const u8) Allocator.Error![][]u8 {
    const out = try gpa.alloc([]u8, src.len);
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |s| gpa.free(s);
        gpa.free(out);
    }
    for (src) |s| {
        out[filled] = try gpa.dupe(u8, s);
        filled += 1;
    }
    return out;
}

fn free_slice(gpa: Allocator, slice: [][]u8) void {
    for (slice) |s| gpa.free(s);
    gpa.free(slice);
}

fn build_active_run(
    gpa: Allocator,
    opts: DispatchOptions,
    meta: SpecMeta,
    effective_cwd: []const u8,
    created_ms: i64,
) Allocator.Error!ActiveRun {
    const run_id = try gpa.dupe(u8, meta.id);
    errdefer gpa.free(run_id);
    const parent_id = try gpa.dupe(u8, opts.parent_id);
    errdefer gpa.free(parent_id);
    const session = try gpa.dupe(u8, opts.session);
    errdefer gpa.free(session);
    const name = try gpa.dupe(u8, meta.name);
    errdefer gpa.free(name);
    const task = try gpa.dupe(u8, meta.task);
    errdefer gpa.free(task);
    const cwd = try gpa.dupe(u8, effective_cwd);
    errdefer gpa.free(cwd);
    return .{
        .run_id = run_id,
        .parent_id = parent_id,
        .session = session,
        .name = name,
        .task = task,
        .cwd = cwd,
        .kind = meta.kind,
        .role = meta.role,
        .created_ms = created_ms,
    };
}

fn persist_completion(gpa: Allocator, db: db_module.Db, item: *const Completion) void {
    const terminal: run_module.Run = .{
        .id = item.run_id,
        .parent = item.parent_id,
        .name = item.name,
        .cwd = item.cwd,
        .task = item.task,
        .kind = item.kind,
        .role = item.role,
        .restart = .temporary,
        .state = if (item.ok) .done else if (item.cancelled) .cancelled else .failed,
        .report = if (item.ok) .pass else .issues,
        .cause = if (item.ok) .none else if (item.cancelled) .cancelled else .other,
        .created_ms = item.created_ms,
        .started_ms = item.created_ms,
        .ended_ms = item.ended_ms,
        .result = item.result,
        .@"error" = item.err_msg,
    };
    const answer: ?[]const u8 = if (item.result.len > 0) item.result else null;
    db_module.run_put(db, gpa, &terminal, item.session, answer) catch |err| {
        std.log.warn(
            "workflow remote_dispatch: terminal run_put failed for {s}: {t}",
            .{ item.run_id, err },
        );
    };
}

fn persist_cancelled_active(
    gpa: Allocator,
    db: db_module.Db,
    active: *const ActiveRun,
    ended_ms: i64,
) void {
    const terminal: run_module.Run = .{
        .id = active.run_id,
        .parent = active.parent_id,
        .name = active.name,
        .cwd = active.cwd,
        .task = active.task,
        .kind = active.kind,
        .role = active.role,
        .restart = .temporary,
        .state = .cancelled,
        .report = .issues,
        .cause = .cancelled,
        .created_ms = active.created_ms,
        .started_ms = active.created_ms,
        .ended_ms = ended_ms,
        .@"error" = "remote target cancelled (dispatcher stopping)",
    };
    db_module.run_put(db, gpa, &terminal, active.session, null) catch |err| {
        std.log.warn(
            "workflow remote_dispatch: cancel run_put failed for {s}: {t}",
            .{ active.run_id, err },
        );
    };
}

fn worker_main(job: *Job) void {
    const dispatcher = job.dispatcher;
    const gpa = dispatcher.gpa;
    defer job.deinit(gpa);

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const outcome = execute_transport(arena, job);
    const ended_ms = dispatcher.clock.wall_ms();
    const cancelled = !outcome.ok and (outcome.stopped or dispatcher.stop.load(.acquire));

    const res_cap = cap_result(arena, outcome.result, RESULT_BYTES_MAX);
    const err_raw = if (cancelled and outcome.err_msg.len == 0)
        "remote target cancelled (dispatcher stopping)"
    else
        outcome.err_msg;
    const err_cap = cap_slice(err_raw, ERROR_BYTES_MAX);
    const run_id = gpa.dupe(u8, job.run_id) catch return;
    errdefer gpa.free(run_id);
    const parent_id = gpa.dupe(u8, job.parent_id) catch return;
    errdefer gpa.free(parent_id);
    const session = gpa.dupe(u8, job.session) catch return;
    errdefer gpa.free(session);
    const name = gpa.dupe(u8, job.name) catch return;
    errdefer gpa.free(name);
    const task = gpa.dupe(u8, job.task) catch return;
    errdefer gpa.free(task);
    const cwd = gpa.dupe(u8, job.cwd) catch return;
    errdefer gpa.free(cwd);
    const result = gpa.dupe(u8, res_cap) catch return;
    errdefer gpa.free(result);
    const err_msg = gpa.dupe(u8, err_cap) catch return;
    errdefer gpa.free(err_msg);

    const completion: Completion = .{
        .run_id = run_id,
        .parent_id = parent_id,
        .session = session,
        .name = name,
        .task = task,
        .cwd = cwd,
        .kind = job.kind,
        .role = job.role,
        .created_ms = job.created_ms,
        .ended_ms = ended_ms,
        .ok = outcome.ok,
        .cancelled = cancelled,
        .result = result,
        .err_msg = err_msg,
    };

    dispatcher.mutex.lockUncancelable(dispatcher.io);
    dispatcher.completed.append(gpa, completion) catch {
        dispatcher.mutex.unlock(dispatcher.io);
        var dropped = completion;
        dropped.deinit(gpa);
        return;
    };
    dispatcher.remove_in_flight_locked(job.run_id);
    dispatcher.mutex.unlock(dispatcher.io);

    if (!dispatcher.stop.load(.acquire)) {
        if (dispatcher.on_complete) |notify| {
            notify(dispatcher.on_complete_ctx);
        }
    }
}
fn cap_slice(s: []const u8, max_len: usize) []const u8 {
    return if (s.len <= max_len) s else s[0..max_len];
}

fn cap_result(arena: Allocator, s: []const u8, max_len: usize) []const u8 {
    if (s.len <= max_len) return s;
    if (max_len <= TRUNCATED_SUFFIX.len) return s[0..max_len];
    const keep = max_len - TRUNCATED_SUFFIX.len;
    const out = arena.alloc(u8, max_len) catch return s[0..max_len];
    @memcpy(out[0..keep], s[0..keep]);
    @memcpy(out[keep..], TRUNCATED_SUFFIX);
    return out;
}
fn execute_transport(arena: Allocator, job: *const Job) TransportOutcome {
    return switch (job.target_kind) {
        .local => execute_local(arena, job),
        .ssh => execute_ssh(arena, job),
        .http => execute_http(arena, job),
        .unix => execute_unix(arena, job),
    };
}

fn execute_local(arena: Allocator, job: *const Job) TransportOutcome {
    const argv = arena.alloc([]const u8, job.command.len) catch return .{
        .ok = false,
        .err_msg = "out of memory preparing local target argv",
    };
    for (job.command, 0..) |arg, i| argv[i] = arg;

    const env = build_subprocess_env(arena, job) catch return .{
        .ok = false,
        .err_msg = "out of memory preparing local target environment",
    };

    const timeout_ns = job.timeout_ms * std.time.ns_per_ms;
    return run_subprocess(arena, job, argv, job.cwd, env, timeout_ns);
}

fn execute_ssh(arena: Allocator, job: *const Job) TransportOutcome {
    var argv: std.ArrayList([]const u8) = .empty;
    argv.appendSlice(arena, &.{
        "ssh",
        "-o",
        "BatchMode=yes",
        "-o",
        "ConnectTimeout=15",
    }) catch return .{ .ok = false, .err_msg = "out of memory building ssh argv" };

    if (job.port) |p| {
        const port_str = std.fmt.allocPrint(arena, "{d}", .{p}) catch return .{
            .ok = false,
            .err_msg = "out of memory formatting ssh port",
        };
        argv.appendSlice(arena, &.{ "-p", port_str }) catch return .{
            .ok = false,
            .err_msg = "out of memory building ssh port args",
        };
    }

    const dest = if (job.user.len > 0)
        std.fmt.allocPrint(arena, "{s}@{s}", .{ job.user, job.host }) catch return .{
            .ok = false,
            .err_msg = "out of memory formatting ssh destination",
        }
    else
        job.host;

    const remote_cmd = build_ssh_remote_cmd(arena, job) catch return .{
        .ok = false,
        .err_msg = "out of memory building ssh remote command",
    };

    argv.appendSlice(arena, &.{ dest, "--", remote_cmd }) catch return .{
        .ok = false,
        .err_msg = "out of memory finalizing ssh argv",
    };

    const env = arena.alloc([]const u8, job.env.len) catch return .{
        .ok = false,
        .err_msg = "out of memory copying ssh env",
    };
    for (job.env, 0..) |kv, i| env[i] = kv;

    const timeout_ns = job.timeout_ms * std.time.ns_per_ms;
    return run_subprocess(arena, job, argv.items, "", env, timeout_ns);
}

fn build_ssh_remote_cmd(arena: Allocator, job: *const Job) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    if (job.workdir.len > 0) {
        try out.appendSlice(arena, "cd ");
        try append_shell_quoted(arena, &out, job.workdir);
        try out.appendSlice(arena, " && ");
    }
    try out.appendSlice(arena, "YMIR_REMOTE_RUN_ID=");
    try append_shell_quoted(arena, &out, job.run_id);
    try out.appendSlice(arena, " YMIR_REMOTE_TARGET=");
    try append_shell_quoted(arena, &out, job.target_name);
    try out.appendSlice(arena, " YMIR_REMOTE_PAYLOAD=");
    try append_shell_quoted(arena, &out, job.payload_json);
    try out.append(arena, ' ');

    if (job.command.len > 0) {
        for (job.command, 0..) |arg, i| {
            if (i > 0) try out.append(arena, ' ');
            try append_shell_quoted(arena, &out, arg);
        }
    } else {
        try out.appendSlice(arena, "ymir-runner");
    }
    return out.items;
}

fn append_shell_quoted(
    arena: Allocator,
    out: *std.ArrayList(u8),
    text: []const u8,
) Allocator.Error!void {
    try out.append(arena, '\'');
    for (text) |c| {
        if (c == '\'') {
            try out.appendSlice(arena, "'\\''");
        } else {
            try out.append(arena, c);
        }
    }
    try out.append(arena, '\'');
}

fn build_subprocess_env(arena: Allocator, job: *const Job) Allocator.Error![]const []const u8 {
    var env: std.ArrayList([]const u8) = .empty;
    for (job.env) |kv| try env.append(arena, kv);
    try env.append(arena, try std.fmt.allocPrint(arena, "YMIR_REMOTE_RUN_ID={s}", .{job.run_id}));
    try env.append(
        arena,
        try std.fmt.allocPrint(arena, "YMIR_REMOTE_TARGET={s}", .{job.target_name}),
    );
    try env.append(
        arena,
        try std.fmt.allocPrint(arena, "YMIR_REMOTE_PAYLOAD={s}", .{job.payload_json}),
    );
    return env.items;
}

fn run_subprocess(
    arena: Allocator,
    job: *const Job,
    argv: []const []const u8,
    cwd: []const u8,
    env: []const []const u8,
    timeout_ns: u64,
) TransportOutcome {
    const out = Child.run_controlled(
        arena,
        job.dispatcher.io,
        job.dispatcher.clock,
        .{
            .argv = argv,
            .cwd = cwd,
            .env = env,
            .capture_max = OUTPUT_BYTES_MAX,
        },
        timeout_ns,
        &job.dispatcher.stop,
    ) catch |err| {
        const msg = std.fmt.allocPrint(
            arena,
            "remote target \"{s}\": subprocess failed: {t}",
            .{ job.target_name, err },
        ) catch "remote target subprocess failed";
        return .{ .ok = false, .err_msg = msg };
    };

    if (out.timed_out) {
        return .{
            .ok = false,
            .err_msg = std.fmt.allocPrint(
                arena,
                "remote target \"{s}\": timed out after {d} ms",
                .{ job.target_name, job.timeout_ms },
            ) catch "remote target timed out",
        };
    }

    switch (out.end) {
        .exited => |code| {
            if (code != 0) {
                const raw_out = if (out.stderr.len > 0) out.stderr else out.stdout;
                const detail = std.mem.trim(u8, raw_out, " \t\r\n");
                const msg = if (detail.len > 0)
                    std.fmt.allocPrint(
                        arena,
                        "remote target \"{s}\" exited {d}: {s}",
                        .{ job.target_name, code, detail },
                    ) catch detail
                else
                    std.fmt.allocPrint(
                        arena,
                        "remote target \"{s}\" exited {d}",
                        .{ job.target_name, code },
                    ) catch "remote target failed";
                return .{ .ok = false, .err_msg = msg };
            }
            return parse_transport_output(arena, out.stdout, .permissive);
        },
        .signaled => |sig| {
            return .{
                .ok = false,
                .err_msg = std.fmt.allocPrint(
                    arena,
                    "remote target \"{s}\" killed by signal {d}",
                    .{ job.target_name, sig },
                ) catch "remote target killed by signal",
            };
        },
        .crashed => |code| {
            return .{
                .ok = false,
                .err_msg = std.fmt.allocPrint(
                    arena,
                    "remote target \"{s}\" crashed with code 0x{x}",
                    .{ job.target_name, code },
                ) catch "remote target crashed",
            };
        },
        .failed_start => |why| {
            return .{
                .ok = false,
                .err_msg = std.fmt.allocPrint(
                    arena,
                    "remote target \"{s}\" failed to start: {t}",
                    .{ job.target_name, why.reason },
                ) catch "remote target failed to start",
            };
        },
    }
}

const WatchReason = enum(u8) {
    none = 0,
    timed_out = 1,
    stopped = 2,
};

const CancelableTask = struct {
    done: std.atomic.Value(bool) = .init(false),
    event: Io.Event = .unset,

    fn finish(self: *@This(), io: Io) void {
        self.done.store(true, .release);
        self.event.set(io);
    }
};

fn watch_outcome(arena: Allocator, job: *const Job, why: WatchReason) ?TransportOutcome {
    return switch (why) {
        .none => null,
        .stopped => .{
            .ok = false,
            .stopped = true,
            .err_msg = std.fmt.allocPrint(
                arena,
                "remote target \"{s}\": cancelled (dispatcher stopping)",
                .{job.target_name},
            ) catch "remote target cancelled",
        },
        .timed_out => .{
            .ok = false,
            .err_msg = std.fmt.allocPrint(
                arena,
                "remote target \"{s}\": timed out after {d} ms",
                .{ job.target_name, job.timeout_ms },
            ) catch "remote target timed out",
        },
    };
}

/// Runs an entire network/socket transport (`inner_fn`, covering connect, handshake, send, and
/// bounded read) as a cancelable `io.concurrent` task and cancels its `Future` when
/// `job.timeout_ms` elapses or `job.dispatcher.stop` becomes true. Fails closed if
/// `io.concurrent` cannot start.
fn run_cancelable_transport(
    arena: Allocator,
    job: *const Job,
    comptime inner_fn: fn (Allocator, *const Job, *CancelableTask) TransportOutcome,
) TransportOutcome {
    const io = job.dispatcher.io;
    if (job.dispatcher.stop.load(.acquire)) {
        return watch_outcome(arena, job, .stopped).?;
    }

    const timeout_ms: u64 = if (job.timeout_ms == 0) 1 else job.timeout_ms;
    const clamped: i64 = @intCast(@min(timeout_ms, @as(u64, std.math.maxInt(i64) / 2)));
    const deadline_ms: i64 = job.dispatcher.clock.wall_ms() + clamped;

    var task: CancelableTask = .{};
    var future = io.concurrent(inner_fn, .{ arena, job, &task }) catch |err| {
        const msg = std.fmt.allocPrint(
            arena,
            "remote target \"{s}\": failed to start cancelable transport task: {t}",
            .{ job.target_name, err },
        ) catch "failed to start cancelable transport task";
        return .{ .ok = false, .err_msg = msg };
    };

    while (!task.done.load(.acquire)) {
        if (job.dispatcher.stop.load(.acquire)) {
            _ = future.cancel(io);
            return watch_outcome(arena, job, .stopped).?;
        }
        const rem = deadline_ms - job.dispatcher.clock.wall_ms();
        if (rem <= 0) {
            _ = future.cancel(io);
            return watch_outcome(arena, job, .timed_out).?;
        }
        const slice_ms: i64 = @min(rem, WATCH_POLL_MS);
        task.event.waitTimeout(io, .{
            .duration = .{ .raw = .fromMilliseconds(slice_ms), .clock = .awake },
        }) catch |err| switch (err) {
            error.Timeout => {},
            error.Canceled => {
                _ = future.cancel(io);
                return watch_outcome(arena, job, .stopped).?;
            },
        };
    }

    return future.await(io);
}

fn append_bounded(
    arena: Allocator,
    buf: *std.ArrayList(u8),
    chunk: []const u8,
    max_bytes: usize,
) Allocator.Error!void {
    if (buf.items.len >= max_bytes or chunk.len == 0) return;
    const take = @min(chunk.len, max_bytes - buf.items.len);
    const needed = buf.items.len + take;
    if (needed > buf.capacity) {
        const grown = @min(max_bytes, @max(buf.capacity * 2, needed));
        try buf.ensureTotalCapacityPrecise(arena, grown);
    }
    buf.appendSliceAssumeCapacity(chunk[0..take]);
}

fn execute_http(arena: Allocator, job: *const Job) TransportOutcome {
    return run_cancelable_transport(arena, job, execute_http_inner);
}

fn execute_http_inner(arena: Allocator, job: *const Job, task: *CancelableTask) TransportOutcome {
    const io = job.dispatcher.io;
    defer task.finish(io);

    if (job.dispatcher.stop.load(.acquire)) {
        return watch_outcome(arena, job, .stopped).?;
    }

    const uri = std.Uri.parse(job.url) catch |err| {
        const msg = std.fmt.allocPrint(
            arena,
            "remote target \"{s}\": invalid http url: {t}",
            .{ job.target_name, err },
        ) catch "invalid http url";
        return .{ .ok = false, .err_msg = msg };
    };

    var client: std.http.Client = .{ .allocator = arena, .io = io };
    defer client.deinit();

    var extra_headers: [2]std.http.Header = .{
        .{ .name = "X-Ymir-Run-Id", .value = job.run_id },
        .{ .name = "X-Ymir-Target", .value = job.target_name },
    };
    const bearer: ?[]const u8 = if (job.auth_token.len > 0)
        std.fmt.allocPrint(arena, "Bearer {s}", .{job.auth_token}) catch return .{
            .ok = false,
            .err_msg = "out of memory formatting auth header",
        }
    else
        null;

    var req = client.request(.POST, uri, .{
        .redirect_behavior = .not_allowed,
        .keep_alive = false,
        .headers = .{
            .content_type = .{ .override = "application/json" },
            .authorization = if (bearer) |b| .{ .override = b } else .omit,
            .accept_encoding = .{ .override = "identity" },
        },
        .extra_headers = &extra_headers,
    }) catch |err| {
        const msg = std.fmt.allocPrint(
            arena,
            "remote target \"{s}\": http request failed: {t}",
            .{ job.target_name, err },
        ) catch "http request failed";
        return .{ .ok = false, .err_msg = msg };
    };
    defer {
        if (req.connection) |conn| conn.closing = true;
        req.deinit();
    }

    req.accept_encoding = @splat(false);
    req.accept_encoding[@backingInt(std.http.ContentEncoding.identity)] = true;

    const payload_mut = arena.dupe(u8, job.payload_json) catch return .{
        .ok = false,
        .err_msg = "out of memory copying http payload",
    };
    req.sendBodyComplete(payload_mut) catch |err| {
        const msg = std.fmt.allocPrint(
            arena,
            "remote target \"{s}\": http send failed: {t}",
            .{ job.target_name, err },
        ) catch "http send failed";
        return .{ .ok = false, .err_msg = msg };
    };

    var redirect_buf: [0]u8 = undefined;
    var response = req.receiveHead(&redirect_buf) catch |err| {
        const msg = std.fmt.allocPrint(
            arena,
            "remote target \"{s}\": http response head failed: {t}",
            .{ job.target_name, err },
        ) catch "http response head failed";
        return .{ .ok = false, .err_msg = msg };
    };

    const status_code = @backingInt(response.head.status);
    const is_error_status = status_code < 200 or status_code >= 300;
    const max_body: usize = if (is_error_status) 512 else OUTPUT_BYTES_MAX;

    var transfer_buf: [4096]u8 = undefined;
    const reader = response.reader(&transfer_buf);
    var body_buf: std.ArrayList(u8) = .empty;
    while (true) {
        var chunk: [4096]u8 = undefined;
        const limit = @min(chunk.len, (max_body + 1) - body_buf.items.len);
        const n = reader.readSliceShort(chunk[0..limit]) catch |err| {
            const msg = std.fmt.allocPrint(
                arena,
                "remote target \"{s}\": http body read failed: {t}",
                .{ job.target_name, err },
            ) catch "http body read failed";
            return .{ .ok = false, .err_msg = msg };
        };
        if (n == 0) break;
        if (body_buf.items.len + n > max_body) {
            if (is_error_status) {
                append_bounded(arena, &body_buf, chunk[0..n], max_body) catch |err| {
                    std.log.debug("workflow remote_dispatch: error body snippet OOM: {t}", .{err});
                };
                break;
            }
            const msg = std.fmt.allocPrint(
                arena,
                "remote target \"{s}\": http response truncated (exceeded {d} byte limit)",
                .{ job.target_name, OUTPUT_BYTES_MAX },
            ) catch "http response truncated";
            return .{ .ok = false, .err_msg = msg };
        }
        append_bounded(arena, &body_buf, chunk[0..n], max_body) catch {
            return .{
                .ok = false,
                .err_msg = "out of memory reading http response body",
            };
        };
    }

    const body = body_buf.items;
    if (is_error_status) {
        const snippet = std.mem.trim(u8, cap_slice(body, 512), " \t\r\n");
        const msg = if (snippet.len > 0)
            std.fmt.allocPrint(
                arena,
                "remote target \"{s}\": HTTP {d}: {s}",
                .{ job.target_name, status_code, snippet },
            ) catch snippet
        else
            std.fmt.allocPrint(
                arena,
                "remote target \"{s}\": HTTP {d}",
                .{ job.target_name, status_code },
            ) catch "remote target HTTP error";
        return .{ .ok = false, .err_msg = msg };
    }
    return parse_transport_output(arena, body, .strict_json);
}

fn execute_unix(arena: Allocator, job: *const Job) TransportOutcome {
    return run_cancelable_transport(arena, job, execute_unix_inner);
}

fn execute_unix_inner(arena: Allocator, job: *const Job, task: *CancelableTask) TransportOutcome {
    const io = job.dispatcher.io;
    defer task.finish(io);

    if (job.dispatcher.stop.load(.acquire)) {
        return watch_outcome(arena, job, .stopped).?;
    }

    const addr = Io.net.UnixAddress.init(job.socket) catch |err| {
        const msg = std.fmt.allocPrint(
            arena,
            "remote target \"{s}\": invalid unix socket path: {t}",
            .{ job.target_name, err },
        ) catch "invalid unix socket path";
        return .{ .ok = false, .err_msg = msg };
    };

    const stream = addr.connect(io) catch |err| {
        const msg = std.fmt.allocPrint(
            arena,
            "remote target \"{s}\": unix connect failed: {t}",
            .{ job.target_name, err },
        ) catch "unix connect failed";
        return .{ .ok = false, .err_msg = msg };
    };
    defer stream.close(io);

    var write_buf: [4096]u8 = undefined;
    var writer = stream.writer(io, &write_buf);
    writer.interface.writeAll(job.payload_json) catch |err| {
        const msg = std.fmt.allocPrint(
            arena,
            "remote target \"{s}\": unix write failed: {t}",
            .{ job.target_name, err },
        ) catch "unix write failed";
        return .{ .ok = false, .err_msg = msg };
    };
    writer.interface.writeByte('\n') catch |err| {
        const msg = std.fmt.allocPrint(
            arena,
            "remote target \"{s}\": unix newline write failed: {t}",
            .{ job.target_name, err },
        ) catch "unix newline write failed";
        return .{ .ok = false, .err_msg = msg };
    };
    writer.interface.flush() catch |err| {
        const msg = std.fmt.allocPrint(
            arena,
            "remote target \"{s}\": unix flush failed: {t}",
            .{ job.target_name, err },
        ) catch "unix flush failed";
        return .{ .ok = false, .err_msg = msg };
    };
    stream.shutdown(io, .send) catch |err| switch (err) {
        error.Canceled => return watch_outcome(arena, job, .stopped).?,
        else => std.log.warn(
            "workflow remote_dispatch: unix shutdown(send) for {s} failed: {t}",
            .{ job.target_name, err },
        ),
    };

    var read_buf: [4096]u8 = undefined;
    var reader = stream.reader(io, &read_buf);
    var response: std.ArrayList(u8) = .empty;
    while (true) {
        var chunk: [4096]u8 = undefined;
        const limit = @min(chunk.len, (OUTPUT_BYTES_MAX + 1) - response.items.len);
        const n = reader.interface.readSliceShort(chunk[0..limit]) catch |err| {
            const msg = std.fmt.allocPrint(
                arena,
                "remote target \"{s}\": unix read failed: {t}",
                .{ job.target_name, err },
            ) catch "unix read failed";
            return .{ .ok = false, .err_msg = msg };
        };
        if (n == 0) break;
        if (response.items.len + n > OUTPUT_BYTES_MAX) {
            const msg = std.fmt.allocPrint(
                arena,
                "remote target \"{s}\": unix response truncated (exceeded {d} byte limit)",
                .{ job.target_name, OUTPUT_BYTES_MAX },
            ) catch "unix response truncated";
            return .{ .ok = false, .err_msg = msg };
        }
        append_bounded(arena, &response, chunk[0..n], OUTPUT_BYTES_MAX) catch {
            return .{
                .ok = false,
                .err_msg = "out of memory reading unix response",
            };
        };
    }

    return parse_transport_output(arena, response.items, .strict_json);
}

const OutputMode = enum {
    permissive,
    strict_json,
};

fn parse_transport_output(
    arena: Allocator,
    raw: []const u8,
    mode: OutputMode,
) TransportOutcome {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) {
        return switch (mode) {
            .permissive => .{ .ok = true, .result = "" },
            .strict_json => .{
                .ok = false,
                .err_msg = "remote target returned empty response",
            },
        };
    }

    const parsed = std.json.parseFromSlice(std.json.Value, arena, trimmed, .{}) catch {
        return switch (mode) {
            .permissive => .{ .ok = true, .result = trimmed },
            .strict_json => .{
                .ok = false,
                .err_msg = "remote target returned invalid JSON response",
            },
        };
    };
    if (parsed.value != .object) {
        return switch (mode) {
            .permissive => .{ .ok = true, .result = trimmed },
            .strict_json => .{
                .ok = false,
                .err_msg = "remote target returned non-object JSON response",
            },
        };
    }
    const obj = parsed.value.object;

    var ok = true;
    if (obj.get("ok")) |v| {
        if (v == .bool) ok = v.bool;
    }
    const err_str: []const u8 = if (obj.get("error")) |v|
        (if (v == .string) v.string else "")
    else if (obj.get("message")) |v|
        (if (v == .string and !ok) v.string else "")
    else
        "";

    if (!ok or (err_str.len > 0 and obj.get("ok") == null)) {
        return .{
            .ok = false,
            .err_msg = if (err_str.len > 0) err_str else trimmed,
        };
    }

    if (obj.get("result")) |v| {
        if (v == .string) return .{ .ok = true, .result = v.string };
    }
    if (obj.get("answer")) |v| {
        if (v == .string) return .{ .ok = true, .result = v.string };
    }
    return .{ .ok = true, .result = trimmed };
}
