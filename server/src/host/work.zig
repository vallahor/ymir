//! The host's work off the loop, on the pool: subscribe reads (snapshot or replay, one
//! read-only transaction each) and session forks (VACUUM INTO). The loop owns every job field
//! except `result` and `outcome`, which a pool thread writes before its token comes back, and
//! `cancelled`, which the loop sets while a replay runs.
//!
//! A subscribe read has a live bridge: events of its session that arrive while the read runs
//! wait in the job, at most `LIVE_BYTES` and `LIVE_LINES` for all jobs together, and go out
//! after the reply. A bridge that does not join the read's cutoff, or a runner that changed,
//! fails the subscribe with overloaded: the client subscribes again.

const std = @import("std");
const builtin = @import("builtin");
const host = @import("host.zig");
const runners = @import("runners.zig");
const Host = host.Host;
const Ref = host.Ref;
const Member = host.Member;
const members_module = host.members_module;
const frame = host.frame;
const session_module = host.session_module;
const store = @import("../store/store.zig");
const sqlite = @import("../store/sqlite.zig");
const schema = @import("../store/schema.zig");
const oracle_seed = @import("../runner/oracle_seed.zig");
const paths = host.paths;

pub const SNAPSHOT_JOBS = 8;
pub const FORK_JOBS = 4;
/// The live bridges of all jobs together.
pub const LIVE_BYTES: usize = frame.OUTPUT_BYTES_MAX;
pub const LIVE_LINES: usize = 4096;
pub const RETRY_MS = 200;
/// Shutdown waits at most this many rounds of `WAIT_ROUND_NS` for jobs in flight.
const WAIT_ROUNDS = 6000;
const WAIT_ROUND_NS: u64 = 10 * std.time.ns_per_ms;
const DONE_BATCH = 16;

pub const State = enum { free, waiting_ready, running };

/// `seq`: null for a non-durable event.
pub const LiveEvent = struct { seq: ?i64, line: []u8 };

pub const SnapshotJob = struct {
    state: State = .free,
    /// A client waits for the reply; false: cancelled, the result is dropped.
    pending: bool = false,
    cancelled: std.atomic.Value(bool) = .init(false),
    gpa: std.mem.Allocator = undefined,
    client: Ref = .{ .slot = 0, .gen = 0 },
    runner: ?Ref = null,
    ready: bool = false,
    observed: i64 = 0,
    db_path: [:0]u8 = undefined,
    db_path_set: bool = false,
    session: []u8 = &.{},
    project_id: []u8 = &.{},
    id: []u8 = &.{},
    after: ?i64 = null,
    full: bool = false,
    result: session_module.SubscribeResult = .{},
    has_result: bool = false,
    live: std.ArrayList(LiveEvent) = .empty,
    live_bytes: usize = 0,
};

/// The kind of session a fork makes. The id's prefix says it, so a session list hides /btw and
/// oracle sessions without opening them.
pub const Side = enum {
    /// A fork the user sees in the session list.
    fork,
    /// A /btw side chat beside its parent.
    btw,
    /// An oracle that answers its parent's workers.
    oracle,

    pub fn prefix(side: Side) []const u8 {
        return switch (side) {
            .fork => "s_",
            .btw => "b_",
            .oracle => "o_",
        };
    }

    /// The side of a session id: a fork for an id with no side prefix.
    pub fn of_id(id: []const u8) Side {
        if (std.mem.startsWith(u8, id, Side.btw.prefix())) return .btw;
        if (std.mem.startsWith(u8, id, Side.oracle.prefix())) return .oracle;
        return .fork;
    }
};

/// Why a fork was not written: a refusal before any file, or a failed step.
pub const ForkError = store.OpenError || oracle_seed.WriteError || std.Io.Writer.Error ||
    std.Io.Dir.CreateDirPathError || std.Io.Dir.CreateDirError ||
    error{ NoSource, TargetExists, FolderExists, BadPathName };

/// The end of a fork job on the pool.
pub const ForkOutcome = union(enum) { written, failed: ForkError };

/// The `side` words of session/fork; no `side` is a fork.
const SIDE_BY_WORD = std.StaticStringMap(Side).initComptime(.{ .{ "btw", .btw }, .{ "oracle", .oracle } });

pub const ForkJob = struct {
    state: State = .free,
    pending: bool = false,
    gpa: std.mem.Allocator = undefined,
    io: std.Io = undefined,
    client: Ref = .{ .slot = 0, .gen = 0 },
    project: u32 = 0,
    side: Side = .fork,
    /// Every string below is one allocation: `buffer`.
    buffer: []u8 = &.{},
    id: []const u8 = "",
    parent: []const u8 = "",
    session: []const u8 = "",
    seed: []const u8 = "",
    cwd: []const u8 = "",
    /// The request's title; empty: the parent's.
    title: []const u8 = "",
    dir: []const u8 = "",
    from: [:0]const u8 = "",
    to: [:0]const u8 = "",
    now_ms: i64 = 0,
    /// Null: the pool has not run the job yet.
    outcome: ?ForkOutcome = null,
    /// The oracle generation of the seed of an oracle fork, and the row of its capture in
    /// main's history.
    generation: u32 = 0,
    row: i64 = 0,
};

fn same_client(job_client: Ref, ref: Ref) bool {
    return job_client.slot == ref.slot and job_client.gen == ref.gen;
}

fn live_clear(h: *Host, job: *SnapshotJob) void {
    h.live_bytes -= job.live_bytes;
    h.live_lines -= job.live.items.len;
    for (job.live.items) |event| h.gpa.free(event.line);
    job.live.clearAndFree(h.gpa);
    job.live_bytes = 0;
}

/// Frees a job's inputs and result; only when no pool thread holds it.
fn job_free(h: *Host, job: *SnapshotJob) void {
    std.debug.assert(job.state != .running);
    live_clear(h, job);
    if (job.db_path_set) h.gpa.free(job.db_path);
    h.gpa.free(job.session);
    h.gpa.free(job.project_id);
    h.gpa.free(job.id);
    if (job.has_result) job.result.deinit(h.gpa);
    job.* = .{};
}

/// Stops a job: its result is dropped. A waiting one is freed now; a running one when its
/// token comes back.
fn job_cancel(h: *Host, job: *SnapshotJob) void {
    job.pending = false;
    job.cancelled.store(true, .release);
    live_clear(h, job);
    if (job.state == .waiting_ready) job_free(h, job);
}

fn overloaded(h: *Host, ref: Ref, id: []const u8, message: []const u8) void {
    host.reply_overloaded(h, ref, id, message);
}

/// Ends the client's subscribe reads in flight (of `session`; null: all). `reply`: each gets
/// conflict.
pub fn snapshot_cancel(h: *Host, ref: Ref, session: ?[]const u8, reply: bool) void {
    for (&h.jobs) |*job| {
        if (!job.pending or !same_client(job.client, ref)) continue;
        if (session) |name| {
            if (!std.mem.eql(u8, job.session, name)) continue;
        }
        if (reply) host.reply_error(h, ref, job.id, .conflict, "subscription cancelled");
        job_cancel(h, job);
    }
}

/// The session's runner changed (started, ended, closed): its fences go, and its reads in
/// flight fail: with `failure` as internal, else overloaded (subscribe again).
pub fn snapshot_invalidate(h: *Host, session: []const u8, failure: ?[]const u8) void {
    for (h.clients, 0..) |*entry, slot| {
        if (!entry.live) continue;
        if (host.find_sub(h, @intCast(slot), session)) |sub| sub.fence = null;
    }
    for (&h.jobs) |*job| {
        if (!job.pending or !std.mem.eql(u8, job.session, session)) continue;
        if (h.client(job.client) != null) {
            if (failure) |text| {
                host.reply_error(h, job.client, job.id, .internal, text);
            } else {
                overloaded(h, job.client, job.id, "session changed; subscribe again");
            }
            host.flush(h, job.client.slot);
        }
        job_cancel(h, job);
    }
}

/// session/subscribe {session, after_seq?, snapshot?}: the reply comes from a pool read.
pub fn subscribe(h: *Host, ref: Ref, session: []const u8, id: []const u8, params: []const Member, known: ?u32) void {
    snapshot_cancel(h, ref, session, true);
    const job = for (&h.jobs) |*entry| {
        if (entry.state == .free) break entry;
    } else {
        overloaded(h, ref, id, "snapshot executor is full");
        return;
    };
    const runner_slot = runners.runner_of(h, session);
    const index = if (runner_slot) |slot| h.runners[slot].project else host.session_project(h, session, params, known) orelse {
        host.reply_error(h, ref, id, .not_found, "no such session");
        return;
    };
    const root = h.projects.items[index].root;
    if (root.len + session.len + id.len > frame.MESSAGE_BYTES_MAX) {
        overloaded(h, ref, id, "snapshot request is too large");
        return;
    }
    // The reply must not be overtaken by events, asks or presence of an older subscription.
    if (host.remove_sub(h, ref.slot, session)) host.presence_changed(h, session);
    const mode = host.string_member(h, params, "snapshot") orelse "";
    const after = host.int_member(params, "after_seq");
    const db_path = session_module.db_path(h.gpa, root, session) catch return;
    const session_copy = h.gpa.dupe(u8, session) catch {
        h.gpa.free(db_path);
        return;
    };
    const project_copy = h.gpa.dupe(u8, h.projects.items[index].id) catch {
        h.gpa.free(db_path);
        h.gpa.free(session_copy);
        return;
    };
    const id_copy = h.gpa.dupe(u8, id) catch {
        h.gpa.free(db_path);
        h.gpa.free(session_copy);
        h.gpa.free(project_copy);
        return;
    };
    job.* = .{
        .pending = true,
        .gpa = h.gpa,
        .client = ref,
        .db_path = db_path,
        .db_path_set = true,
        .session = session_copy,
        .project_id = project_copy,
        .id = id_copy,
        .after = after,
        .full = std.mem.eql(u8, mode, "full"),
    };
    if (runner_slot) |slot| {
        const runner = &h.runners[slot];
        job.runner = runners.runner_ref(h, slot);
        job.ready = runner.ready;
        job.observed = runner.observed;
        if (!runner.ready) {
            job.state = .waiting_ready;
            return;
        }
    }
    submit(h, job);
}

fn job_index(h: *Host, job: *SnapshotJob) u32 {
    return @intCast((@intFromPtr(job) - @intFromPtr(&h.jobs[0])) / @sizeOf(SnapshotJob));
}

fn submit(h: *Host, job: *SnapshotJob) void {
    job.state = .running;
    h.pool.submit(.{ .run = snapshot_run, .context = job, .token = host.token(.snapshot_job, job_index(h, job), 0, 0) }) catch {
        job.state = .free;
        if (h.client(job.client) != null) overloaded(h, job.client, job.id, "snapshot executor is full");
        job.pending = false;
        job_free(h, job);
    };
}

/// The runner of a session became ready: its waiting reads start.
pub fn on_runner_ready(h: *Host, slot: u32) void {
    const ref = runners.runner_ref(h, slot);
    for (&h.jobs) |*job| {
        if (job.state != .waiting_ready) continue;
        const runner = job.runner orelse continue;
        if (runner.slot != ref.slot or runner.gen != ref.gen) continue;
        job.ready = true;
        job.observed = h.runners[slot].observed;
        submit(h, job);
    }
}

/// Runs on a pool thread: touches only the job.
fn snapshot_run(context: *anyopaque) void {
    const job: *SnapshotJob = @ptrCast(@alignCast(context));
    if (job.cancelled.load(.acquire)) return;
    job.result = session_module.read_subscribe(job.gpa, .{
        .db_path = job.db_path,
        .session = job.session,
        .project_id = job.project_id,
        .after_seq = job.after,
        .full = job.full,
        .runner_ready = job.ready,
        .reply_id_bytes = @intCast(job.id.len),
        .cancelled = &job.cancelled,
    }) catch .{};
    job.has_result = true;
}

/// An event for a client with a read in flight on the session: kept in the bridge. True: the
/// event is handled (kept, or the read failed on a full bridge).
pub fn snapshot_buffer(h: *Host, slot: u32, session: []const u8, line: []const u8, seq: ?i64) bool {
    const ref = h.client_ref(slot);
    for (&h.jobs) |*job| {
        if (!job.pending or !same_client(job.client, ref) or !std.mem.eql(u8, job.session, session)) continue;
        if (line.len + 1 > LIVE_BYTES - h.live_bytes or h.live_lines >= LIVE_LINES) {
            overloaded(h, ref, job.id, "snapshot live bridge is full; subscribe again");
            job_cancel(h, job);
            return true;
        }
        const copy = h.gpa.dupe(u8, line) catch {
            overloaded(h, ref, job.id, "snapshot live bridge is full; subscribe again");
            job_cancel(h, job);
            return true;
        };
        job.live.append(h.gpa, .{ .seq = seq, .line = copy }) catch {
            h.gpa.free(copy);
            overloaded(h, ref, job.id, "snapshot live bridge is full; subscribe again");
            job_cancel(h, job);
            return true;
        };
        job.live_bytes += line.len + 1;
        h.live_bytes += line.len + 1;
        h.live_lines += 1;
        return true;
    }
    return false;
}

/// The pool's signal: finished jobs come back.
pub fn on_pool(h: *Host) void {
    var tokens: [DONE_BATCH]host.Token = undefined;
    var rounds: u32 = 0;
    while (rounds < SNAPSHOT_JOBS + FORK_JOBS) : (rounds += 1) {
        const done = h.pool.take_done(&tokens);
        if (done.len == 0) return;
        for (done) |token| {
            const d = host.decode(token);
            switch (d.kind) {
                .snapshot_job => if (d.slot < SNAPSHOT_JOBS) snapshot_done(h, &h.jobs[d.slot]),
                .fork_job => if (d.slot < FORK_JOBS) fork_done(h, &h.forks[d.slot]),
                .worker_prep => host.workers.prepared(h, d.slot, token),
                .worker_clean => host.workers.cleaned(h, d.slot, token),
                .worker_head => host.workers.head_read(h, d.slot, token),
                .session_backfill => host.workers.backfilled(h, d.slot),
                else => {},
            }
        }
    }
}

fn bridge_valid(job: *const SnapshotJob) bool {
    var last = job.result.last_seq;
    for (job.live.items) |event| {
        const seq = event.seq orelse continue;
        if (seq <= last) continue;
        if (seq != last + 1) return false;
        last = seq;
    }
    return true;
}

fn snapshot_done(h: *Host, job: *SnapshotJob) void {
    job.state = .free;
    defer job_free(h, job);
    if (!job.pending or h.client(job.client) == null or !job.has_result) return;
    const current = runners.runner_of(h, job.session);
    const identity = if (current) |slot| blk: {
        const runner = job.runner orelse break :blk false;
        const ref = runners.runner_ref(h, slot);
        break :blk runner.slot == ref.slot and runner.gen == ref.gen and h.runners[slot].ready == job.ready;
    } else job.runner == null;
    if (!identity or (!job.result.more and !bridge_valid(job))) {
        overloaded(h, job.client, job.id, "snapshot changed; subscribe again");
    } else if (job.result.failure != .none) {
        host.reply_error(h, job.client, job.id, .internal, "snapshot read failed or exceeds limits");
    } else {
        publish(h, job);
    }
    host.flush(h, job.client.slot);
}

fn publish(h: *Host, job: *SnapshotJob) void {
    const slot = job.client.slot;
    const result = &job.result;
    const snapshot = result.snapshot.len > 0;
    if (!host.set_sub(h, slot, job.session, if (snapshot) result.last_seq else job.after orelse 0)) {
        overloaded(h, job.client, job.id, "too many subscriptions");
        return;
    }
    const w = h.begin();
    if (snapshot) {
        w.print("{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"last_seq\":{d},\"snapshot\":{s}}}}}", .{ job.id, result.last_seq, result.snapshot }) catch return;
        host.push_line(h, job.client, h.written());
    } else {
        w.print("{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"last_seq\":{d}}}}}", .{ job.id, result.last_seq }) catch return;
        host.push_line(h, job.client, h.written());
        for (result.events) |event| {
            if (!host.queue_event(h, slot, job.session, event.line, event.seq)) return;
        }
        if (result.more) {
            host.resync(h, slot, job.session);
            return;
        }
        if (host.find_sub(h, slot, job.session)) |sub| sub.last = result.last_seq;
    }
    var observed = job.observed;
    for (job.live.items) |event| {
        if (h.client(job.client) == null) return;
        if (event.seq) |seq| observed = @max(observed, seq);
        // Partial output before the durable cutoff: the snapshot has it.
        if (event.seq == null and observed < result.last_seq) continue;
        const sub = host.find_sub(h, slot, job.session) orelse return;
        if (event.seq) |seq| {
            if (seq <= sub.last) continue;
        }
        if (!host.queue_event(h, slot, job.session, event.line, event.seq)) return;
    }
    if (h.client(job.client) == null) return;
    if (job.runner != null and observed < result.last_seq) {
        if (host.find_sub(h, slot, job.session)) |sub| sub.fence = result.last_seq;
    }
    runners.open_asks(h, slot, job.session);
    host.presence_changed(h, job.session);
}

// Forks.

/// session/fork {session, root?, side?, seed?, cwd?, title?}: a new session from the history of
/// `session` (fork, btw), or for side oracle one whose history is the capture with id `seed`
/// (main's current one), written off the loop before its runner starts. `before_item` "" is the whole history, as no `before_item`; another
/// value and `through_turn` are not served yet.
pub fn fork(h: *Host, ref: Ref, id: []const u8, parent: []const u8, params: []const Member, known: ?u32) void {
    const side_name = host.string_member(h, params, "side") orelse "";
    const seed = host.string_member(h, params, "seed") orelse "";
    const side: Side = if (side_name.len == 0) .fork else SIDE_BY_WORD.get(side_name) orelse {
        host.reply_error(h, ref, id, .invalid_params, "side: btw or oracle");
        return;
    };
    if ((side == .oracle) != (seed.len > 0)) {
        host.reply_error(h, ref, id, .invalid_params, "seed: only and always with side oracle");
        return;
    }
    if (members_module.find(params, "before_item")) |member| {
        const empty = member.kind == .string and std.mem.eql(u8, member.value, "\"\"");
        if (!empty) {
            host.reply_error(h, ref, id, .invalid_params, "before_item: not served yet");
            return;
        }
    }
    if (members_module.find(params, "through_turn") != null) {
        host.reply_error(h, ref, id, .invalid_params, "through_turn: not served yet");
        return;
    }
    // The parent in the named project, else in any the host knows; the fork goes to the
    // named one.
    const from_index = host.session_project(h, parent, params, known) orelse host.session_project(h, parent, &.{}, null) orelse {
        host.reply_error(h, ref, id, .not_found, "no such session");
        return;
    };
    const index = known orelse from_index;
    const capture: oracle_seed.Capture = if (side == .oracle) runners.oracle_capture(h, parent, seed) orelse {
        host.reply_error(h, ref, id, .invalid_params, "seed: not the current capture of the session");
        return;
    } else .{ .generation = 0, .row = 0 };
    fork_submit(h, ref, id, .{
        .parent = parent,
        .side = side,
        .seed = seed,
        .index = index,
        .from_index = from_index,
        .cwd = host.work_dir(h, params, h.projects.items[index].root),
        .title = host.string_member(h, params, "title") orelse "",
        .generation = capture.generation,
        .row = capture.row,
    });
}

const ForkOrder = struct {
    parent: []const u8,
    side: Side,
    seed: []const u8,
    /// The project of the fork and the one of its parent.
    index: u32,
    from_index: u32,
    cwd: []const u8,
    /// Empty: the parent's title.
    title: []const u8,
    generation: u32 = 0,
    row: i64 = 0,
};

/// Starts the fork job of `order`.
fn fork_submit(h: *Host, ref: Ref, id: []const u8, order: ForkOrder) void {
    const side = order.side;
    const seed = order.seed;
    const parent = order.parent;
    const index = order.index;
    const job = for (&h.forks) |*entry| {
        if (entry.state == .free) break entry;
    } else {
        overloaded(h, ref, id, "fork executor is full");
        return;
    };
    var session_buffer: [18]u8 = undefined;
    const session = host.new_session_id(h, &session_buffer, side.prefix());
    const root = h.projects.items[index].root;
    const from = session_module.db_path(h.gpa, h.projects.items[order.from_index].root, parent) catch return;
    defer h.gpa.free(from);
    const to = session_module.db_path(h.gpa, root, session) catch return;
    defer h.gpa.free(to);
    const dir = std.fs.path.dirname(to) orelse return;
    const cwd = order.cwd;
    const parts = [_][]const u8{ id, parent, session, seed, cwd, order.title, dir, from, to };
    var size: usize = 2;
    for (parts) |part| size += part.len;
    const buffer = h.gpa.alloc(u8, size) catch return;
    var at: usize = 0;
    var views: [parts.len][]const u8 = undefined;
    for (parts, 0..) |part, position| {
        @memcpy(buffer[at..][0..part.len], part);
        views[position] = buffer[at..][0..part.len];
        at += part.len;
        // `from` and `to` end with a zero byte.
        if (position >= 7) {
            buffer[at] = 0;
            at += 1;
        }
    }
    job.* = .{
        .state = .running,
        .pending = true,
        .gpa = h.gpa,
        .io = h.io,
        .client = ref,
        .generation = order.generation,
        .row = order.row,
        .project = index,
        .side = side,
        .buffer = buffer,
        .id = views[0],
        .parent = views[1],
        .session = views[2],
        .seed = views[3],
        .cwd = views[4],
        .title = views[5],
        .dir = views[6],
        .from = buffer[views[7].ptr - buffer.ptr ..][0..views[7].len :0],
        .to = buffer[views[8].ptr - buffer.ptr ..][0..views[8].len :0],
        .now_ms = h.now_ms(),
    };
    const job_slot: u32 = @intCast((@intFromPtr(job) - @intFromPtr(&h.forks[0])) / @sizeOf(ForkJob));
    h.pool.submit(.{ .run = fork_run, .context = job, .token = host.token(.fork_job, job_slot, 0, 0) }) catch {
        h.gpa.free(job.buffer);
        job.* = .{};
        overloaded(h, ref, id, "fork executor is full");
    };
}

fn fork_done(h: *Host, job: *ForkJob) void {
    defer {
        h.gpa.free(job.buffer);
        job.* = .{};
    }
    const live = !h.stopping and h.client(job.client) != null;
    switch (job.outcome.?) {
        .written => {},
        .failed => |err| {
            std.log.debug("host: the fork {s} was not written: {t}", .{ job.session, err });
            if (live) host.reply_error(h, job.client, job.id, .internal, "the fork was not written");
            return;
        },
    }
    // An end or a newer ask while the oracle was written: its generation is stale.
    if (job.side == .oracle and !runners.oracle_wanted(h, job.parent, job.generation)) {
        drop_dir(h.io, job.dir);
        if (live) host.reply_error(h, job.client, job.id, .invalid_params, "seed: not the current capture of the session");
        return;
    }
    const slot = (if (live) runners.runner_for(h, job.project, job.session, null, job.cwd) else null) orelse {
        // No id went out: nobody can open it.
        drop_dir(h.io, job.dir);
        if (live) host.reply_error(h, job.client, job.id, .internal, "the session runner did not start");
        return;
    };
    const title: ?[]const u8 = if (job.title.len > 0) job.title else null;
    host.session_index.created(h, job.project, .{ .id = job.session, .parent = job.parent, .title = title, .at_ms = h.now_ms() });
    if (title) |text| runners.send_title(h, slot, text);
    if (job.side == .oracle) runners.oracle_started(h, job.parent, job.session, job.generation);
    host.reply_session(h, job.client, job.id, job.session);
}

/// Runs on a pool thread: touches only the job and the files.
fn fork_run(context: *anyopaque) void {
    const job: *ForkJob = @ptrCast(@alignCast(context));
    fork_write(job) catch |err| {
        job.outcome = .{ .failed = err };
        return;
    };
    job.outcome = .written;
}

/// Removes a fork's folder; a failure leaves it and logs.
fn drop_dir(io: std.Io, dir: []const u8) void {
    std.Io.Dir.cwd().deleteTree(io, dir) catch |err| std.log.warn("host: the fork folder {s} was not removed: {t}", .{ dir, err });
}

/// The new session.db: a consistent copy of the parent's (VACUUM INTO, safe while the parent's
/// runner writes) with the child's meta (parent, fork_seq = the last event copied) and no
/// queued prompts, inbox or peers of the parent. An oracle's is a new one: the messages of
/// the seed's capture as its `agent_message` rows, main's backend row and the setting row
/// `x-ymir/oracle {seed, source, generation}`, in one transaction.
fn fork_write(job: *ForkJob) ForkError!void {
    const cwd = std.Io.Dir.cwd();
    // Any access failure means no readable parent: the fork is refused.
    cwd.access(job.io, job.from, .{}) catch return error.NoSource;
    if (cwd.access(job.io, job.to, .{})) |_| return error.TargetExists else |_| {}
    // The projects may differ. Create their shared ancestors, but claim the leaf exclusively.
    try cwd.createDirPath(job.io, std.fs.path.dirname(job.dir) orelse return error.BadPathName);
    cwd.createDir(job.io, job.dir, .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => return error.FolderExists,
        else => |other| return other,
    };
    errdefer drop_dir(job.io, job.dir);
    if (job.side != .oracle) {
        var source = try sqlite.Db.open(job.from, .read_only);
        defer source.close();
        var statement = try source.prepare("VACUUM INTO ?");
        defer statement.finalize();
        try statement.bind_text(1, job.to);
        _ = try statement.step();
    }
    var refusal: store.Refusal = .{};
    var db = try store.open(.session, job.to, .read_write, &refusal);
    defer db.close();
    if (job.side == .oracle) try store.ensure(db, schema.in_place.agent_message, &refusal);
    try db.begin_immediate();
    errdefer db.rollback();
    {
        var insert = try db.prepare("INSERT OR IGNORE INTO meta (k, id, created) VALUES (0, ?, ?)");
        defer insert.finalize();
        try insert.bind_text(1, job.session);
        try insert.bind_int(2, job.now_ms);
        _ = try insert.step();
    }
    {
        var update = try db.prepare("UPDATE meta SET id = ?, parent = ?, created = ?, fork_seq = (SELECT COALESCE(MAX(seq), 0) FROM event), fork_item = '' WHERE k = 0");
        defer update.finalize();
        try update.bind_text(1, job.session);
        try update.bind_text(2, job.parent);
        try update.bind_int(3, job.now_ms);
        _ = try update.step();
    }
    try db.exec("DELETE FROM queue; DELETE FROM inbox; DELETE FROM peer;");
    if (job.side == .oracle) {
        // The oracle runs on main's agent backend (the runner's `backend` row).
        var source = try sqlite.Db.open(job.from, .read_only);
        defer source.close();
        var backend = try source.prepare("SELECT value, at FROM setting WHERE key = 'backend'");
        defer backend.finalize();
        if (try backend.step()) {
            var insert = try db.prepare("INSERT OR REPLACE INTO setting (key, value, at) VALUES ('backend', ?, ?)");
            defer insert.finalize();
            try insert.bind_text(1, backend.column_text(0));
            try insert.bind_int(2, backend.column_int(1));
            _ = try insert.step();
        }
        // oracle_capture gave a row of main's history.
        std.debug.assert(job.row > 0);
        var arena_state: std.heap.ArenaAllocator = .init(job.gpa);
        defer arena_state.deinit();
        _ = try oracle_seed.write(arena_state.allocator(), source, db, job.row, job.now_ms);
        var value: std.Io.Writer.Allocating = .init(job.gpa);
        defer value.deinit();
        try oracle_seed.write_setting(&value.writer, job.seed, job.parent, job.generation);
        var insert = try db.prepare("INSERT OR REPLACE INTO setting (key, value, at) VALUES (?, ?, ?)");
        defer insert.finalize();
        try insert.bind_text(1, "x-ymir/oracle");
        try insert.bind_text(2, value.written());
        try insert.bind_int(3, job.now_ms);
        _ = try insert.step();
    }
    try db.commit();
}

// Shutdown.

/// Every read's result is dropped; waiting ones are freed now.
pub fn cancel_all(h: *Host) void {
    for (&h.jobs) |*job| {
        if (job.state == .free) continue;
        job_cancel(h, job);
    }
}

/// Waits for the jobs that pool threads still hold, then frees every job.
pub fn wait_all(h: *Host) void {
    var events: [16]host.Event = undefined;
    var rounds: u32 = 0;
    while (rounds < WAIT_ROUNDS and any_running(h)) : (rounds += 1) {
        const ready = h.loop.wait(&events, WAIT_ROUND_NS) catch break;
        for (ready) |ev| {
            if (host.decode(ev.token).kind == .pool_signal) on_pool(h);
        }
    }
    for (&h.jobs) |*job| {
        if (job.state != .running and job.state != .free) job_free(h, job);
    }
}

fn any_running(h: *Host) bool {
    for (&h.jobs) |*job| if (job.state == .running) return true;
    for (&h.forks) |*job| if (job.state == .running) return true;
    return host.workers.any_preparing(h);
}

const testing = std.testing;

/// The count of the first column of `sql`'s first row.
fn test_count(db: store.Db, sql: []const u8) !i64 {
    var statement = try db.prepare(sql);
    defer statement.finalize();
    try testing.expect(try statement.step());
    return statement.column_int(0);
}

test "fork worker: a fork copies the parent's history under its own meta without its queue or inbox; it never writes over a session; a missing parent makes nothing" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const parent_path = try session_module.db_path(gpa, root, "s_parent");
    defer gpa.free(parent_path);
    try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(parent_path).?);
    var refusal: store.Refusal = .{};
    {
        var db = try store.open(.session, parent_path, .read_write, &refusal);
        defer db.close();
        try db.exec("INSERT INTO meta (k, id, created, title) " ++
            "VALUES (0, 's_parent', 1, 'the title');" ++
            "INSERT INTO event (type, at, data) VALUES ('turn.started', 1, '{}'), " ++
            "('turn.completed', 2, '{}');" ++
            "INSERT INTO item (id, seq, kind, data) VALUES ('i1', 1, 'user_message', '{}');" ++
            "INSERT INTO queue (pos, text, at) VALUES (0, 'queued', 1);" ++
            "INSERT INTO inbox (at, sender, text) VALUES (1, 'x', 'mail');");
    }

    const side_path = try session_module.db_path(gpa, root, "b_side");
    defer gpa.free(side_path);
    var job: ForkJob = .{
        .io = io,
        .side = .btw,
        .parent = "s_parent",
        .session = "b_side",
        .dir = std.fs.path.dirname(side_path).?,
        .from = parent_path,
        .to = side_path,
        .now_ms = 5,
    };
    fork_run(&job);
    try testing.expect(job.outcome.? == .written);
    const cwd = std.Io.Dir.cwd();
    const before = try cwd.readFileAlloc(io, side_path, gpa, .limited(1024 * 1024));
    defer gpa.free(before);
    fork_run(&job);
    try testing.expectEqual(error.TargetExists, job.outcome.?.failed);
    const after = try cwd.readFileAlloc(io, side_path, gpa, .limited(1024 * 1024));
    defer gpa.free(after);
    try testing.expectEqualSlices(u8, before, after);
    {
        var db = try store.open(.session, side_path, .read_only, &refusal);
        defer db.close();
        try testing.expectEqual(@as(i64, 2), try test_count(db, "SELECT count(*) FROM event"));
        try testing.expectEqual(@as(i64, 1), try test_count(db, "SELECT count(*) FROM item"));
        try testing.expectEqual(@as(i64, 0), try test_count(db, "SELECT count(*) FROM queue"));
        try testing.expectEqual(@as(i64, 0), try test_count(db, "SELECT count(*) FROM inbox"));
        try testing.expectEqual(@as(
            i64,
            2,
        ), try test_count(db, "SELECT fork_seq FROM meta WHERE id = 'b_side' " ++
            "AND parent = 's_parent' AND title = 'the title' AND created = 5"));
    }

    // No project index exists. Read each fork's metadata from its own file.
    const index = host.session_index;
    var id_buffer: [index.ID_BYTES_MAX]u8 = undefined;
    const sessions = std.fs.path.dirname(job.dir).?;
    const longest = "b_" ++ @as([index.ID_BYTES_MAX - 2]u8, @splat('x'));
    const multibyte = "b_" ++ std.mem.asBytes(&@as([64][2]u8, @splat("é".*))).*;
    const candidates = [_][]const u8{
        longest,
        "b_equal",
        "b_old",
        multibyte,
        "b_bad.id",
        "b_wrong",
    };
    for (candidates, [_]i64{ 10, 10, 3, 20, 21, 22 }) |id, at| {
        const to = try gpa.printSentinel("{s}/{s}/session.db", .{ sessions, id }, 0);
        defer gpa.free(to);
        var other = job;
        other.dir = std.fs.path.dirname(to).?;
        other.to = to;
        other.session = if (at == 22) "b_mismatch" else id;
        other.now_ms = at;
        fork_run(&other);
        try testing.expect(other.outcome.? == .written);
    }
    try testing.expectEqualStrings(
        longest,
        (try index.side_last(gpa, io, root, &id_buffer, "s_parent", .btw)).?,
    );
    try testing.expectEqual(null, try index.side_last(gpa, io, root, &id_buffer, "s_other", .btw));
    try testing.expectEqual(
        null,
        try index.side_last(gpa, io, root, &id_buffer, "s_parent", .oracle),
    );
    try testing.expectEqual(
        null,
        try index.side_last(gpa, io, root, &id_buffer, "s_parent", .fork),
    );

    // A missing parent: refused, and no folder for the new session.
    const none_path = try session_module.db_path(gpa, root, "s_none");
    defer gpa.free(none_path);
    const lost_path = try session_module.db_path(gpa, root, "s_x");
    defer gpa.free(lost_path);
    var lost: ForkJob = .{
        .io = io,
        .parent = "s_none",
        .session = "s_x",
        .dir = std.fs.path.dirname(lost_path).?,
        .from = none_path,
        .to = lost_path,
    };
    try testing.expectError(error.NoSource, fork_write(&lost));
    try testing.expectError(
        error.FileNotFound,
        tmp.dir.statFile(io, ".ymir/local/sessions/s_x", .{}),
    );

    // The parent stays as it was.
    var parent = try store.open(.session, parent_path, .read_only, &refusal);
    defer parent.close();
    try testing.expectEqual(@as(i64, 1), try test_count(parent, "SELECT count(*) FROM queue"));
    try testing.expectEqual(@as(i64, 1), try test_count(parent, "SELECT count(*) FROM inbox"));
    try testing.expectEqual(
        @as(i64, 1),
        try test_count(
            parent,
            "SELECT count(*) FROM meta WHERE id = 's_parent' AND parent = '' AND fork_seq = 0",
        ),
    );
}
