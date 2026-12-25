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
const session_read = @import("session_read.zig");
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
const MessageLog = @import("../runner/message_log.zig");
const audit = @import("../policy/audit.zig");
const protocol = @import("../wire/protocol.zig");
const codec = @import("../wire/codec.zig");
const paths = host.paths;
pub const SNAPSHOT_JOBS = 8;
pub const FORK_JOBS = 4;
/// The live bridges of all jobs together.
pub const LIVE_BYTES: u32 = frame.OUTPUT_BYTES_MAX;
pub const LIVE_LINES: u32 = 4096;
pub const RETRY_MS = 200;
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
    io: std.Io = undefined,
    client: Ref = .{ .slot = 0, .gen = 0 },
    runner: ?Ref = null,
    ready: bool = false,
    observed: i64 = 0,
    db_path: [:0]u8 = undefined,
    db_path_set: bool = false,
    project_root: ?[]u8 = null,
    global_settings: ?[]const u8 = null,
    subagent_env: []const []const u8 = &.{},
    project_db_path: ?[:0]u8 = null,
    planner_db_path: ?[:0]u8 = null,
    highlighter: ?*host.highlight_module.Highlighter = null,
    session: []u8 = &.{},
    project_id: []u8 = &.{},
    id: []u8 = &.{},
    after: ?i64 = null,
    full: bool = false,
    result: session_module.SubscribeResult = .{},
    extras: session_read.OffLoopExtras = .{},
    has_result: bool = false,
    live: std.ArrayList(LiveEvent) = .empty,
    live_bytes: u32 = 0,
};

/// The kind of session a fork makes. The id's prefix says it, so a session list hides /btw and
/// oracle sessions without opening them.
pub const Side = enum {
    /// A fork the user sees in the session list.
    fork,
    /// A /btw side chat beside its parent.
    btw,
    /// An oracle that answers its parent's subagents.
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
    error{
        NoSource,
        TargetExists,
        FolderExists,
        BadPathName,
        SettingsCopyFailed,
        BeforeItemNotFound,
    };
/// The end of a fork job on the pool.
pub const ForkOutcome = union(enum) { written, failed: ForkError };

/// The `side` words of session/fork; no `side` is a fork.
const SIDE_BY_WORD = std.StaticStringMap(Side).initComptime(.{
    .{ "btw", .btw },
    .{ "oracle", .oracle },
});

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
    /// Empty: whole history; non-empty: truncate at the earliest event of this item.
    before_item: []const u8 = "",
    dir: []const u8 = "",
    from: [:0]const u8 = "",
    to: [:0]const u8 = "",
    now_ms: i64 = 0,
    /// Null: the pool has not run the job yet.
    outcome: ?ForkOutcome = null,
    /// `fork_write` made `dir`: only then may a failure remove it. A folder that was there
    /// before can belong to another session.
    dir_made: bool = false,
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
    std.debug.assert(job.live.items.len <= h.live_lines);
    h.live_lines -= @intCast(job.live.items.len);
    for (job.live.items) |event| h.gpa.free(event.line);
    job.live.clearAndFree(h.gpa);
    job.live_bytes = 0;
}

/// Frees a job's inputs and result; only when no pool thread holds it.
fn job_free(h: *Host, job: *SnapshotJob) void {
    std.debug.assert(job.state != .running);
    live_clear(h, job);
    if (job.db_path_set) h.gpa.free(job.db_path);
    if (job.project_root) |p| h.gpa.free(p);
    if (job.project_db_path) |p| h.gpa.free(p);
    if (job.planner_db_path) |p| h.gpa.free(p);
    h.gpa.free(job.session);
    h.gpa.free(job.project_id);
    h.gpa.free(job.id);
    if (job.has_result) job.result.deinit(h.gpa);
    job.extras.deinit(h.gpa);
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
    change_runner(h, session, failure, null);
}

pub fn snapshot_started(h: *Host, slot: u32) void {
    change_runner(h, h.runners[slot].session, null, runners.runner_ref(h, slot));
}

fn change_runner(h: *Host, session: []const u8, failure: ?[]const u8, started: ?Ref) void {
    for (h.clients, 0..) |*entry, slot| {
        if (!entry.live) continue;
        if (host.find_sub(h, @intCast(slot), session)) |sub| sub.fence = null;
    }
    for (&h.jobs) |*job| {
        if (!job.pending or !std.mem.eql(u8, job.session, session)) continue;
        // The new runner has not delivered a single line yet. Keep the DB cutoff and
        // bridge its first events, including when launch finished during the pool read.
        if (started) |ref| if (job.full and job.runner == null) {
            job.runner = ref;
            continue;
        };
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

const ItemsReply = struct {
    items: []const codec.Raw = &.{},
    next: ?[]const u8 = null,
    pub const omit_empty = .{"items"};
};

pub const ItemsSource = enum { session, run };

/// `session/items` for a session or subagent run without a live ready runner: the host reads
/// the page from the read-only database using the same bounds and errors as a runner.
pub fn serve_items(
    h: *Host,
    ref: Ref,
    id: []const u8,
    raw_params: []const u8,
    project_index: u32,
    session_id: []const u8,
    source: ItemsSource,
) void {
    const arena = h.arena.allocator();
    const params = codec.decode(protocol.ItemsParams, arena, raw_params, null) catch {
        return host.reply_error(h, ref, id, .invalid_params, "invalid session/items params");
    };
    var before: ?i64 = null;
    if (params.before) |text| {
        const seq = std.fmt.parseInt(i64, text, 10) catch 0;
        if (seq <= 0) {
            const why = "before: a history_cursor or next value";
            return host.reply_error(h, ref, id, .invalid_params, why);
        }
        before = seq;
    }
    const asked = params.limit orelse session_module.SNAPSHOT_ITEMS;
    if (asked < 1 or asked > session_module.SNAPSHOT_ITEMS) {
        return host.reply_error(h, ref, id, .invalid_params, "limit: 1 to 200");
    }
    const root = h.projects.items[project_index].root;
    const db_path = switch (source) {
        .session => session_module.db_path(arena, root, session_id),
        .run => session_module.run_db_path(arena, root, session_id),
    } catch {
        return host.reply_error(h, ref, id, .internal, "out of memory");
    };
    var refusal: store.Refusal = .{};
    var db = store.open(.session, db_path, .read_only, &refusal) catch {
        return host.reply_error(h, ref, id, .internal, "the session items did not read");
    };
    defer db.close();
    const page = (session_module.read_items(
        arena,
        db,
        before,
        @intCast(asked),
        params.kinds,
        h.highlighter,
    ) catch {
        return host.reply_error(h, ref, id, .internal, "the session items did not read");
    }) orelse {
        return host.reply_error(h, ref, id, .internal, "an item does not fit in one message");
    };
    const items = arena.alloc(codec.Raw, page.items.len) catch {
        return host.reply_error(h, ref, id, .internal, "out of memory");
    };
    for (page.items, items) |data, *out| out.* = .{ .json = data };
    const next: ?[]const u8 = if (page.next > 0)
        arena.print("{d}", .{page.next}) catch {
            return host.reply_error(h, ref, id, .internal, "out of memory");
        }
    else
        null;
    var out: std.Io.Writer.Allocating = .init(arena);
    codec.encode(&out.writer, ItemsReply{ .items = items, .next = next }) catch {
        return host.reply_error(h, ref, id, .internal, "out of memory");
    };
    host.reply_raw(h, ref, id, .result, out.written());
}

/// session/subscribe {session, after_seq?, snapshot?}: the reply comes from a pool read.
pub fn subscribe(
    h: *Host,
    ref: Ref,
    session: []const u8,
    id: []const u8,
    params: []const Member,
    known: ?u32,
) void {
    snapshot_cancel(h, ref, session, true);
    const job = for (&h.jobs) |*entry| {
        if (entry.state == .free) break entry;
    } else {
        overloaded(h, ref, id, "snapshot executor is full");
        return;
    };
    const runner_slot = runners.runner_of(h, session);
    // A subagent run has no session folder: its transcript is in its run folder.
    var in_run_folder = false;
    const index = if (runner_slot) |slot|
        h.runners[slot].project
    else if (host.session_project(h, session, params, known)) |found|
        found
    else if (host.run_project(h, session, params, known)) |found| run: {
        in_run_folder = true;
        break :run found;
    } else {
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
    const snapshot = host.string_member(h, params, "snapshot") orelse "";
    const mode = std.meta.stringToEnum(protocol.SnapshotMode, snapshot);
    const after = host.int_member(params, "after_seq");
    const db_path = if (in_run_folder)
        session_module.run_db_path(h.gpa, root, session) catch return
    else
        session_module.db_path(h.gpa, root, session) catch return;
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
    const project_db_path: ?[:0]u8 = blk: {
        const file = paths.project_file(h.gpa, .native, root, .project_db) catch break :blk null;
        defer h.gpa.free(file);
        break :blk h.gpa.dupeSentinel(u8, file, 0) catch null;
    };
    const planner_db_path: ?[:0]u8 = blk: {
        if (h.config.state_root.len == 0) break :blk null;
        const file = paths.join(h.gpa, .native, &.{ h.config.state_root, "planner.db" }) catch break :blk null;
        defer h.gpa.free(file);
        break :blk h.gpa.dupeSentinel(u8, file, 0) catch null;
    };
    const project_root: ?[]u8 = if (in_run_folder)
        null
    else
        h.gpa.dupe(u8, root) catch null;
    job.* = .{
        .pending = true,
        .gpa = h.gpa,
        .io = h.io,
        .client = ref,
        .db_path = db_path,
        .db_path_set = true,
        .project_root = project_root,
        .global_settings = if (h.config.settings_file.len == 0) null else h.config.settings_file,
        .subagent_env = h.config.subagent_env,
        .project_db_path = project_db_path,
        .planner_db_path = planner_db_path,
        .highlighter = h.highlighter,
        .session = session_copy,
        .project_id = project_copy,
        .id = id_copy,
        .after = after,
        .full = mode == .full,
    };
    const now = snapshot_now(h, params);
    if (runner_slot) |slot| {
        const runner = &h.runners[slot];
        job.runner = runners.runner_ref(h, slot);
        job.ready = runner.ready;
        job.observed = runner.observed;
        if (!runner.ready and (!now or runner.creates_db)) {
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
    h.pool.submit(.{
        .run = snapshot_run,
        .context = job,
        .token = host.token(.snapshot_job, job_index(h, job), 0, 0),
    }) catch {
        job.state = .free;
        if (h.client(job.client) != null)
            overloaded(h, job.client, job.id, "snapshot executor is full");
        job.pending = false;
        job_free(h, job);
    };
}

/// True when a subscribe gives a snapshot (`full`, or `auto` with no cursor): its read does
/// not wait for a starting runner. A replay from a cursor waits for the runner's cursor.
pub fn snapshot_now(h: *Host, params: []const Member) bool {
    const text = host.string_member(h, params, "snapshot") orelse "auto";
    const mode = std.meta.stringToEnum(protocol.SnapshotMode, text) orelse return false;
    return switch (mode) {
        .full => true,
        .auto => host.int_member(params, "after_seq") == null,
        .none => false,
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
    const interrupt: sqlite.Interrupt = .{ .flag = &job.cancelled };
    var refusal: store.Refusal = .{};
    var db = store.open_with_timeout(
        .session,
        job.db_path,
        .read_only,
        store.BUSY_TIMEOUT_MS,
        &refusal,
    ) catch {
        job.result = .{};
        job.has_result = true;
        return;
    };
    defer db.close();
    db.interrupt_with(&interrupt);
    job.result = session_module.read_subscribe_on(job.gpa, db, .{
        .db_path = job.db_path,
        .session = job.session,
        .project_id = job.project_id,
        .after_seq = job.after,
        .full = job.full,
        .runner_ready = job.ready,
        .reply_id_bytes = @intCast(job.id.len),
        .project_db_path = job.project_db_path,
        .planner_db_path = job.planner_db_path,
        .highlighter = job.highlighter,
        .cancelled = &job.cancelled,
    }) catch .{};
    if (job.result.failure == .none and job.result.snapshot.len > 0 and
        !job.cancelled.load(.acquire))
    {
        if (job.project_root) |root| {
            job.extras = session_read.read_snapshot_extras_on_db(job.gpa, db, .{
                .io = job.io,
                .root = root,
                .session = job.session,
                .global_settings = job.global_settings,
                .subagent_env = job.subagent_env,
            }) catch .{};
        }
    }
    job.has_result = true;
}

/// An event for a client with a read in flight on the session: kept in the bridge. True: the
/// event is handled (kept, or the read failed on a full bridge).
pub fn snapshot_buffer(h: *Host, slot: u32, session: []const u8, line: []const u8, seq: ?i64) bool {
    const ref = h.client_ref(slot);
    for (&h.jobs) |*job| {
        if (!job.pending or !same_client(job.client, ref) or
            !std.mem.eql(u8, job.session, session)) continue;
        if (line.len + 1 > LIVE_BYTES - h.live_bytes or h.live_lines >= LIVE_LINES) {
            overloaded(h, ref, job.id, "snapshot live bridge is full; subscribe again");
            job_cancel(h, job);
            return true;
        }
        const added_bytes: u32 = @intCast(line.len + 1);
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
        job.live_bytes += added_bytes;
        h.live_bytes += added_bytes;
        h.live_lines += 1;
        return true;
    }
    return false;
}

/// The pool's signal: finished jobs come back.
pub fn on_pool(h: *Host) void {
    var tokens: [DONE_BATCH]host.Token = undefined;
    var rounds: u32 = 0;
    const rounds_max = SNAPSHOT_JOBS + FORK_JOBS + host.vcs_ops.OPS_JOBS + host.wal_fold.JOBS +
        host.peer.JOBS;
    while (rounds < rounds_max) : (rounds += 1) {
        const done = h.pool.take_done(&tokens);
        if (done.len == 0) return;
        for (done) |token| {
            const d = host.decode(token);
            switch (d.kind) {
                .snapshot_job => if (d.slot < SNAPSHOT_JOBS) snapshot_done(h, &h.jobs[d.slot]),
                .fork_job => if (d.slot < FORK_JOBS) fork_done(h, d.slot),
                .runner_launch => runners.launch_done(h, d.slot, d.gen),
                .subagent_prep => host.subagents.prepared(h, d.slot, token),
                .subagent_clean => host.subagents.cleaned(h, d.slot, token),
                .subagent_delete => host.subagents.delete_ready(h, d.slot),
                .model_catalog => switch (d.slot) {
                    host.model_catalog.READ_SLOT => host.model_catalog.complete(h),
                    host.model_catalog.REFRESH_SLOT => host.model_catalog.complete_refresh(h),
                    else => {},
                },
                .provider_settings => host.provider_settings.complete(h),
                .pool_settings => host.pool_settings.complete(h),
                .plugin_settings => host.plugin_settings.complete(h),
                .vcs_op => host.vcs_ops.complete(h, d.slot, d.gen),
                .wal_fold => host.wal_fold.complete(h, d.slot, d.gen),
                .peer_lookup => host.peer.complete(h, d.slot, d.gen),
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
        break :blk runner.slot == ref.slot and runner.gen == ref.gen and
            (job.full or h.runners[slot].ready == job.ready);
    } else job.runner == null;
    if (!identity or (!job.result.more and !bridge_valid(job))) {
        overloaded(h, job.client, job.id, "snapshot changed; subscribe again");
    } else if (job.result.failure != .none) {
        host.reply_error(
            h,
            job.client,
            job.id,
            .internal,
            "snapshot read failed or exceeds limits",
        );
    } else {
        publish(h, job);
    }
    host.flush(h, job.client.slot);
}

fn build_snapshot_extras_tail(
    h: *Host,
    arena: std.mem.Allocator,
    job: *const SnapshotJob,
) []const u8 {
    return session_read.encode_snapshot_extras_tail(h, arena, job.session, &job.extras);
}

fn publish(h: *Host, job: *SnapshotJob) void {
    const slot = job.client.slot;
    const result = &job.result;
    const snapshot = result.snapshot.len > 0;
    if (!host.set_sub(h, slot, job.session, if (snapshot)
        result.last_seq
    else
        job.after orelse 0))
    {
        overloaded(h, job.client, job.id, "too many subscriptions");
        return;
    }
    const w = h.begin();
    if (snapshot) {
        var extras_arena: std.heap.ArenaAllocator = .init(h.gpa);
        defer extras_arena.deinit();
        const extras_tail = build_snapshot_extras_tail(h, extras_arena.allocator(), job);
        const can_splice = extras_tail.len > 0 and result.snapshot.len >= 2 and
            result.snapshot[result.snapshot.len - 1] == '}';
        const reply_head_bytes =
            "{\"jsonrpc\":\"2.0\",\"id\":,\"result\":{\"last_seq\":,\"snapshot\":}}".len +
            job.id.len + 20;
        const total_bytes = reply_head_bytes + result.snapshot.len + extras_tail.len;
        if (can_splice and total_bytes <= frame.MESSAGE_BYTES_MAX) {
            const snap_body = result.snapshot[0 .. result.snapshot.len - 1];
            w.print(
                "{{\"jsonrpc\":\"2.0\",\"id\":{s}," ++
                    "\"result\":{{\"last_seq\":{d},\"snapshot\":{s}{s}}}}}}}",
                .{ job.id, result.last_seq, snap_body, extras_tail },
            ) catch return;
        } else {
            w.print(
                "{{\"jsonrpc\":\"2.0\",\"id\":{s}," ++
                    "\"result\":{{\"last_seq\":{d},\"snapshot\":{s}}}}}",
                .{ job.id, result.last_seq, result.snapshot },
            ) catch return;
        }
        host.push_line(h, job.client, h.written());
    } else {
        w.print(
            "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"last_seq\":{d}}}}}",
            .{ job.id, result.last_seq },
        ) catch return;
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

/// session/fork {session, root?, side?, seed?, before_item?, cwd?, title?}: a new session from
/// the history of `session` (fork, btw), or for side oracle one whose history is the capture with
/// id `seed` (main's current one), written off the loop before its runner starts. `before_item`
/// "" is the whole history, as no `before_item`; a non-empty `before_item` truncates the forked
/// history before that item. `through_turn` is not served yet.
pub fn fork(
    h: *Host,
    ref: Ref,
    id: []const u8,
    parent: []const u8,
    params: []const Member,
    known: ?u32,
) void {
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
    const before_item: []const u8 = if (members_module.find(params, "before_item")) |member| blk: {
        if (member.kind == .null) break :blk "";
        if (member.kind != .string) {
            host.reply_error(h, ref, id, .invalid_params, "before_item: expected a string");
            return;
        }
        break :blk host.string_member(h, params, "before_item") orelse "";
    } else "";
    if (side == .oracle and before_item.len > 0) {
        host.reply_error(h, ref, id, .invalid_params, "before_item: not valid with side oracle");
        return;
    }
    if (members_module.find(params, "through_turn") != null) {
        host.reply_error(h, ref, id, .invalid_params, "through_turn: not served yet");
        return;
    }
    // named one.
    const from_index = host.session_project(
        h,
        parent,
        params,
        known,
    ) orelse host.session_project(h, parent, &.{}, null) orelse {
        host.reply_error(h, ref, id, .not_found, "no such session");
        return;
    };
    const index = known orelse from_index;
    const capture: oracle_seed.Capture = if (side == .oracle)
        runners.oracle_capture(h, parent, seed) orelse {
            host.reply_error(
                h,
                ref,
                id,
                .invalid_params,
                "seed: not the current capture of the session",
            );
            return;
        }
    else
        .{ .generation = 0, .row = 0 };
    fork_submit(h, ref, id, .{
        .parent = parent,
        .side = side,
        .seed = seed,
        .index = index,
        .from_index = from_index,
        .cwd = host.work_dir(h, params, h.projects.items[index].root),
        .title = host.string_member(h, params, "title") orelse "",
        .before_item = before_item,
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
    /// Empty: whole history.
    before_item: []const u8 = "",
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
    const from = session_module.db_path(
        h.gpa,
        h.projects.items[order.from_index].root,
        parent,
    ) catch return;
    defer h.gpa.free(from);
    const to = session_module.db_path(h.gpa, root, session) catch return;
    defer h.gpa.free(to);
    const dir = std.fs.path.dirname(to) orelse return;
    const cwd = order.cwd;
    const parts = [_][]const u8{
        id,
        parent,
        session,
        seed,
        cwd,
        order.title,
        order.before_item,
        dir,
        from,
        to,
    };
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
        if (position >= 8) {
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
        .before_item = views[6],
        .dir = views[7],
        .from = buffer[views[8].ptr - buffer.ptr ..][0..views[8].len :0],
        .to = buffer[views[9].ptr - buffer.ptr ..][0..views[9].len :0],
        .now_ms = h.now_ms(),
    };
    const job_slot: u32 = @intCast((@intFromPtr(job) - @intFromPtr(&h.forks[0])) /
        @sizeOf(ForkJob));
    h.pool.submit(.{
        .run = fork_run,
        .context = job,
        .token = host.token(.fork_job, job_slot, 0, 0),
        .class = .background,
    }) catch {
        h.gpa.free(job.buffer);
        job.* = .{};
        overloaded(h, ref, id, "fork executor is full");
    };
}

fn free_fork(h: *Host, job: *ForkJob) void {
    h.gpa.free(job.buffer);
    job.* = .{};
}

fn fork_done(h: *Host, index: u32) void {
    const job = &h.forks[index];
    const live = !h.stopping and h.client(job.client) != null;
    switch (job.outcome.?) {
        .written => {},
        .failed => |err| {
            // Removed here, on the loop thread: a pool task that the stop interrupted keeps
            // its cancelation armed, so its own delete fails.
            if (job.dir_made) drop_dir(h.io, job.dir);
            std.log.debug("host: the fork {s} was not written: {t}", .{ job.session, err });
            if (live) {
                if (err == error.BeforeItemNotFound) {
                    host.reply_error(
                        h,
                        job.client,
                        job.id,
                        .not_found,
                        "before_item: no such item",
                    );
                } else {}
            }
            free_fork(h, job);
        },
    }
    if (fork_launch_allowed(h, index)) {
        if (runners.runner_of(h, job.session)) |slot| return fork_launched(h, index, slot);
        if (runners.launching(h, job.session)) |slot|
            return runners.join_fork_launch(h, slot, index);
        const after: runners.AfterLaunch = .{ .fork = index };
        if (runners.runner_for(h, job.project, job.session, job.cwd, after)) |_| {
            runners.submit_launches(h);
            return;
        }
    }
    fork_launched(h, index, null);
}

/// The requester and the oracle generation must still be current when the child starts.
pub fn fork_launch_allowed(h: *Host, index: u32) bool {
    const job = &h.forks[index];
    if (h.stopping or h.client(job.client) == null) return false;
    return job.side != .oracle or runners.oracle_wanted(h, job.parent, job.generation);
}

pub fn fork_launched(h: *Host, index: u32, started: ?u32) void {
    const job = &h.forks[index];
    defer free_fork(h, job);
    const live = !h.stopping and h.client(job.client) != null;
    // An end or newer ask during either job makes this oracle generation stale.
    if (job.side == .oracle and !runners.oracle_wanted(h, job.parent, job.generation)) {
        drop_dir(h.io, job.dir);
        if (live) host.reply_error(
            h,
            job.client,
            job.id,
            .invalid_params,
            "seed: not the current capture of the session",
        );
        return;
    }
    const slot = started orelse {
        // No id went out: nobody can open it.
        drop_dir(h.io, job.dir);
        if (live)
            host.reply_error(h, job.client, job.id, .internal, runners.START_FAILED);
        return;
    };
    const title: ?[]const u8 = if (job.title.len > 0) job.title else null;
    host.session_index.created(
        h,
        job.project,
        .{ .id = job.session, .parent = job.parent, .title = title, .at_ms = h.now_ms() },
    );
    if (title) |text| runners.send_title(h, slot, text);
    if (job.side == .oracle) runners.oracle_started(h, job.parent, job.session, job.generation);
    host.reply_session(h, job.client, job.id, job.session);
}

/// Runs on a pool thread: touches only the job and the files.
fn fork_run(context: *anyopaque) void {
    const job: *ForkJob = @ptrCast(@alignCast(context));
    fork_write(job) catch |err| {
        // `fork_done` removes the folder.
        job.outcome = .{ .failed = err };
        return;
    };
    job.outcome = .written;
}

/// Removes a fork's folder; a failure leaves it and logs.
fn drop_dir(io: std.Io, dir: []const u8) void {
    std.Io.Dir.cwd().deleteTree(io, dir) catch |err| std.log.warn(
        "host: the fork folder {s} was not removed: {t}",
        .{ dir, err },
    );
}

/// The new session.db:
/// - full `.fork` (no `before_item`): a consistent copy of the parent's (`VACUUM INTO`, safe while
///   the parent's runner writes) with the child's meta and no queued prompts, inbox or peers.
/// - selective `.fork` (`before_item.len > 0`): a fresh DB populated only with parent rows before
///   the cutoff item, avoiding full-DB `VACUUM INTO` + `DELETE`.
/// - `.btw`: a fresh DB with parent's `settings.json`, non-runtime `setting` rows (excluding
///   parent live state such as `x-ymir/state` and usage totals), `meta` (`parent`, `title`,
///   `fork_seq`), and only the active model context via `oracle_seed.write_context`; parent
///   history stays readable via `check_peer_read`.
/// - `.oracle`: a fresh DB with the seed capture's `agent_message` rows, main's `backend` row,
///   and `x-ymir/oracle`.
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
    job.dir_made = true;
    errdefer drop_dir(job.io, job.dir);
    // The host's stop cancels this pool task; a long copy or write then stops too.
    const interrupt: sqlite.Interrupt = .{ .io = job.io };
    switch (job.side) {
        .btw => try fork_write_btw(job, &interrupt),
        .oracle => try fork_write_oracle(job, &interrupt),
        .fork => if (job.before_item.len > 0)
            try fork_write_before_item(job, &interrupt)
        else
            try fork_write_full(job, &interrupt),
    }
}

fn has_table(db: sqlite.Db, name: []const u8) sqlite.Error!bool {
    var stmt = try db.prepare(
        "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?",
    );
    defer stmt.finalize();
    try stmt.bind_text(1, name);
    return stmt.step();
}

fn copy_settings_excluding_usage(source: sqlite.Db, target: sqlite.Db) sqlite.Error!void {
    var select = try source.prepare(
        "SELECT key, value, author, at FROM setting WHERE key != ?",
    );
    defer select.finalize();
    try select.bind_text(1, MessageLog.USAGE_TOTALS_KEY);
    try copy_settings_rows(select, target);
}

/// Copies parent session configuration settings for a `/btw` side fork while excluding parent
/// runtime state (`x-ymir/state`, `x-ymir/usage_totals`, `x-ymir/oracle`, and other `x-ymir/*`
/// runtime keys) except workspace path bindings (`x-ymir/work_dir`, `x-ymir/project_root`).
fn copy_btw_settings(source: sqlite.Db, target: sqlite.Db) sqlite.Error!void {
    var select = try source.prepare(
        "SELECT key, value, author, at FROM setting " ++
            "WHERE key NOT LIKE 'x-ymir/%' " ++
            "OR key IN ('x-ymir/work_dir', 'x-ymir/project_root')",
    );
    defer select.finalize();
    try copy_settings_rows(select, target);
}

fn copy_settings_rows(select: sqlite.Statement, target: sqlite.Db) sqlite.Error!void {
    var insert = try target.prepare(
        "INSERT OR REPLACE INTO setting (key, value, author, at) VALUES (?, ?, ?, ?)",
    );
    defer insert.finalize();
    while (try select.step()) {
        try insert.bind_text(1, select.column_text(0));
        try insert.bind_text(2, select.column_text(1));
        try insert.bind_text(3, select.column_text(2));
        try insert.bind_int(4, select.column_int(3));
        _ = try insert.step();
        insert.reset();
    }
}

fn read_parent_title(arena: std.mem.Allocator, source: sqlite.Db) ![]const u8 {
    var stmt = try source.prepare("SELECT title FROM meta WHERE k = 0");
    defer stmt.finalize();
    if (!try stmt.step()) return "";
    return arena.dupe(u8, stmt.column_text(0));
}

fn fork_write_btw(job: *ForkJob, interrupt: *const sqlite.Interrupt) ForkError!void {
    try copy_parent_settings(job);
    var refusal: store.Refusal = .{};
    var db = try store.open(.session, job.to, .read_write, &refusal);
    defer db.close();
    db.interrupt_with(interrupt);
    try store.ensure(db, schema.in_place.agent_message, &refusal);

    var source = try sqlite.Db.open(job.from, .read_only);
    defer source.close();
    source.interrupt_with(interrupt);
    try source.busy_timeout(store.BUSY_TIMEOUT_MS);
    var arena_state: std.heap.ArenaAllocator = .init(job.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const parent_title = try read_parent_title(arena, source);
    var parent_fork_seq: i64 = 0;
    {
        var seq_stmt = try source.prepare("SELECT COALESCE(MAX(seq), 0) FROM event");
        defer seq_stmt.finalize();
        if (try seq_stmt.step()) parent_fork_seq = seq_stmt.column_int(0);
    }
    const source_has_messages = try has_table(source, "agent_message");

    try db.begin_immediate();
    errdefer db.rollback();
    try copy_btw_settings(source, db);
    {
        var insert = try db.prepare(
            "INSERT OR REPLACE INTO meta (k, id, parent, fork_seq, fork_item, created, title) " ++
                "VALUES (0, ?, ?, ?, '', ?, ?)",
        );
        defer insert.finalize();
        try insert.bind_text(1, job.session);
        try insert.bind_text(2, job.parent);
        try insert.bind_int(3, parent_fork_seq);
        try insert.bind_int(4, job.now_ms);
        try insert.bind_text(5, parent_title);
        _ = try insert.step();
    }
    if (source_has_messages) {
        _ = try oracle_seed.write_context(arena, source, db, job.now_ms);
    }
    try db.commit();
}

/// `n` is above each row when the history has no hidden input.
const HiddenInput = struct { n: i64, is_before_item: bool };

/// The first history row with an input that the transcript before `seq` does not show: its item
/// comes later, or the input is still in the queue. The agent saves an input before its item, so
/// the times of the two do not give their order.
fn first_hidden_input(db: sqlite.Db, seq: i64, before_item: []const u8) sqlite.Error!HiddenInput {
    var find = try db.prepare(
        "SELECT min(n), id = ?2 FROM (SELECT n, CASE WHEN instr(data, '\"ymirUserItem\":') > 0 " ++
            "AND json_valid(data) THEN json_extract(data, '$.ymirUserItem.id') END AS id " ++
            "FROM agent_message) AS input WHERE id IS NOT NULL AND CASE WHEN EXISTS " ++
            "(SELECT 1 FROM item WHERE item.id = input.id) THEN EXISTS " ++
            "(SELECT 1 FROM item WHERE item.id = input.id AND item.seq >= ?1) " ++
            "ELSE EXISTS (SELECT 1 FROM queue WHERE CASE WHEN json_valid(author) " ++
            "THEN json_extract(author, '$.item') END = input.id) END",
    );
    defer find.finalize();
    try find.bind_int(1, seq);
    try find.bind_text(2, before_item);
    const none: HiddenInput = .{ .n = std.math.maxInt(i64), .is_before_item = false };
    if (!try find.step()) return none;
    const n = find.column_int(0);
    return if (n > 0) .{ .n = n, .is_before_item = find.column_int(1) != 0 } else none;
}

fn fork_write_before_item(job: *ForkJob, interrupt: *const sqlite.Interrupt) ForkError!void {
    var source = try sqlite.Db.open(job.from, .read_only);
    defer source.close();
    source.interrupt_with(interrupt);

    var cutoff_seq: ?i64 = null;
    var cutoff_at: i64 = 0;
    {
        var find = try source.prepare(
            "SELECT seq, at FROM event WHERE item = ? ORDER BY seq ASC LIMIT 1",
        );
        defer find.finalize();
        try find.bind_text(1, job.before_item);
        if (try find.step()) {
            cutoff_seq = find.column_int(0);
            cutoff_at = find.column_int(1);
        }
    }
    if (cutoff_seq == null) {
        var find_item = try source.prepare("SELECT seq FROM item WHERE id = ?");
        defer find_item.finalize();
        try find_item.bind_text(1, job.before_item);
        if (try find_item.step()) {
            cutoff_seq = find_item.column_int(0);
        }
    }
    const seq = cutoff_seq orelse return error.BeforeItemNotFound;
    const source_has_messages = try has_table(source, "agent_message");

    var arena_state: std.heap.ArenaAllocator = .init(job.gpa);
    defer arena_state.deinit();
    const parent_title = try read_parent_title(arena_state.allocator(), source);

    try copy_parent_settings(job);
    var refusal: store.Refusal = .{};
    var db = try store.open(.session, job.to, .read_write, &refusal);
    defer db.close();
    db.interrupt_with(interrupt);
    if (source_has_messages) try store.ensure(db, schema.in_place.agent_message, &refusal);

    try db.begin_immediate();
    errdefer db.rollback();

    // Copy events strictly before cutoff_seq.
    {
        var select = try source.prepare(
            "SELECT seq, type, turn, item, author, at, data FROM event WHERE seq < ? ORDER BY seq",
        );
        defer select.finalize();
        try select.bind_int(1, seq);
        var insert = try db.prepare(
            "INSERT INTO event (seq, type, turn, item, author, at, data) " ++
                "VALUES (?, ?, ?, ?, ?, ?, ?)",
        );
        defer insert.finalize();
        while (try select.step()) {
            try insert.bind_text(2, select.column_text(1));
            try insert.bind_text(3, select.column_text(2));
            try insert.bind_text(4, select.column_text(3));
            try insert.bind_text(5, select.column_text(4));
            try insert.bind_int(6, select.column_int(5));
            try insert.bind_text(7, select.column_text(6));
            _ = try insert.step();
            insert.reset();
        }
    }
    // Copy items strictly before cutoff_seq.
    {
        var select = try source.prepare(
            "SELECT id, seq, kind, data FROM item WHERE seq < ? ORDER BY seq",
        );
        defer select.finalize();
        try select.bind_int(1, seq);
        var insert = try db.prepare(
            "INSERT INTO item (id, seq, kind, data) VALUES (?, ?, ?, ?)",
        );
        defer insert.finalize();
        while (try select.step()) {
            try insert.bind_text(1, select.column_text(0));
            try insert.bind_int(2, select.column_int(1));
            try insert.bind_text(3, select.column_text(2));
            try insert.bind_text(4, select.column_text(3));
            _ = try insert.step();
            insert.reset();
        }
    }
    // Copy the agent_message rows before the input of the cutoff item, else before cutoff_at.
    if (source_has_messages) {
        const hidden = try first_hidden_input(source, seq, job.before_item);
        const all = hidden.is_before_item or cutoff_at == 0;
        var select = try source.prepare(
            "SELECT n, at, data, ctx_window FROM agent_message WHERE n < ? AND at < ? ORDER BY n",
        );
        defer select.finalize();
        try select.bind_int(1, hidden.n);
        try select.bind_int(2, if (all) std.math.maxInt(i64) else cutoff_at);
        var insert = try db.prepare(
            "INSERT INTO agent_message (n, at, data, ctx_window) VALUES (?, ?, ?, ?)",
        );
        defer insert.finalize();
        while (try select.step()) {
            try insert.bind_int(1, select.column_int(0));
            try insert.bind_int(2, select.column_int(1));
            try insert.bind_text(3, select.column_text(2));
            try insert.bind_int(4, select.column_int(3));
            _ = try insert.step();
            insert.reset();
        }
    }
    // Copy policy_event rows before cutoff_at (or all when cutoff_at == 0). The agent reads the
    // mentions of an input after the message before it: a read after the last message of the fork
    // is of an input that the fork does not have.
    {
        const last_message_at = if (source_has_messages) last: {
            var last = try db.prepare("SELECT coalesce(max(at), 0) FROM agent_message");
            defer last.finalize();
            break :last if (try last.step()) last.column_int(0) else 0;
        } else std.math.maxInt(i64);
        var select = try source.prepare(
            "SELECT id, at, run, call_id, tool, action, decision, rule, layer, answer, " ++
                "answered_by, answered_at, note FROM policy_event WHERE at < ?1 AND NOT " ++
                "(call_id = ?2 AND run = '' AND at > ?3) ORDER BY id",
        );
        defer select.finalize();
        try select.bind_int(1, if (cutoff_at > 0) cutoff_at else std.math.maxInt(i64));
        try select.bind_text(2, audit.MENTION_CALL_ID);
        try select.bind_int(3, last_message_at);
        var insert = try db.prepare(
            "INSERT INTO policy_event (id, at, run, call_id, tool, action, decision, rule, " ++
                "layer, answer, answered_by, answered_at, note) " ++
                "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
        );
        defer insert.finalize();
        while (try select.step()) {
            try insert.bind_int(1, select.column_int(0));
            try insert.bind_int(2, select.column_int(1));
            try insert.bind_text(3, select.column_text(2));
            try insert.bind_text(4, select.column_text(3));
            try insert.bind_text(5, select.column_text(4));
            try insert.bind_text(6, select.column_text(5));
            try insert.bind_text(7, select.column_text(6));
            try insert.bind_text(8, select.column_text(7));
            try insert.bind_text(9, select.column_text(8));
            try insert.bind_text(10, select.column_text(9));
            try insert.bind_text(11, select.column_text(10));
            try insert.bind_int(12, select.column_int(11));
            try insert.bind_text(13, select.column_text(12));
            _ = try insert.step();
            insert.reset();
        }
    }
    // Exclude usage totals so the truncated fork recomputes usage accurately.
    try copy_settings_excluding_usage(source, db);
    {
        var insert = try db.prepare(
            "INSERT OR REPLACE INTO meta (k, id, parent, fork_seq, fork_item, created, title) " ++
                "VALUES (0, ?, ?, (SELECT COALESCE(MAX(seq), 0) FROM event), ?, ?, ?)",
        );
        defer insert.finalize();
        try insert.bind_text(1, job.session);
        try insert.bind_text(2, job.parent);
        try insert.bind_text(3, job.before_item);
        try insert.bind_int(4, job.now_ms);
        try insert.bind_text(5, parent_title);
        _ = try insert.step();
    }
    try db.commit();
}

fn fork_write_full(job: *ForkJob, interrupt: *const sqlite.Interrupt) ForkError!void {
    {
        var source = try sqlite.Db.open(job.from, .read_only);
        defer source.close();
        source.interrupt_with(interrupt);
        var statement = try source.prepare("VACUUM INTO ?");
        defer statement.finalize();
        try statement.bind_text(1, job.to);
        _ = try statement.step();
        try copy_parent_settings(job);
    }
    var refusal: store.Refusal = .{};
    var db = try store.open(.session, job.to, .read_write, &refusal);
    defer db.close();
    db.interrupt_with(interrupt);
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
        var update = try db.prepare("UPDATE meta SET id = ?, parent = ?, created = ?, fork_seq " ++
            "= (SELECT COALESCE(MAX(seq), 0) FROM event), fork_item = '' WHERE k = 0");
        defer update.finalize();
        try update.bind_text(1, job.session);
        try update.bind_text(2, job.parent);
        try update.bind_int(3, job.now_ms);
        _ = try update.step();
    }
    if (try has_table(db, "agent_message")) {
        const hidden = try first_hidden_input(db, std.math.maxInt(i64), "");
        var delete = try db.prepare("DELETE FROM agent_message WHERE n >= ?");
        defer delete.finalize();
        try delete.bind_int(1, hidden.n);
        _ = try delete.step();
    }
    try db.exec("DELETE FROM queue; DELETE FROM inbox; DELETE FROM peer;");
    try db.commit();
}

fn fork_write_oracle(job: *ForkJob, interrupt: *const sqlite.Interrupt) ForkError!void {
    var refusal: store.Refusal = .{};
    var db = try store.open(.session, job.to, .read_write, &refusal);
    defer db.close();
    db.interrupt_with(interrupt);
    try store.ensure(db, schema.in_place.agent_message, &refusal);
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
        var update = try db.prepare("UPDATE meta SET id = ?, parent = ?, created = ?, fork_seq " ++
            "= (SELECT COALESCE(MAX(seq), 0) FROM event), fork_item = ? WHERE k = 0");
        defer update.finalize();
        try update.bind_text(1, job.session);
        try update.bind_text(2, job.parent);
        try update.bind_int(3, job.now_ms);
        try update.bind_text(4, job.before_item);
        _ = try update.step();
    }
    try db.exec("DELETE FROM queue; DELETE FROM inbox; DELETE FROM peer;");
    // The oracle runs on main's agent backend (the runner's `backend` row).
    var source = try sqlite.Db.open(job.from, .read_only);
    defer source.close();
    source.interrupt_with(interrupt);
    var backend = try source.prepare("SELECT value, at FROM setting WHERE key = 'backend'");
    defer backend.finalize();
    if (try backend.step()) {
        var insert = try db.prepare(
            "INSERT OR REPLACE INTO setting (key, value, at) VALUES ('backend', ?, ?)",
        );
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
    var insert = try db.prepare(
        "INSERT OR REPLACE INTO setting (key, value, at) VALUES (?, ?, ?)",
    );
    defer insert.finalize();
    try insert.bind_text(1, "x-ymir/oracle");
    try insert.bind_text(2, value.written());
    try insert.bind_int(3, job.now_ms);
    _ = try insert.step();
    try db.commit();
}

/// Copies the parent session's `settings.zon` and `settings.json` (model, thinking, access mode,
/// tools mode) into the fork's folder when present.
fn copy_parent_settings(job: *const ForkJob) ForkError!void {
    const from_dir = std.fs.path.dirname(job.from) orelse return;
    const cwd = std.Io.Dir.cwd();
    var src = cwd.openDir(job.io, from_dir, .{}) catch return error.SettingsCopyFailed;
    defer src.close(job.io);
    var dst = cwd.openDir(job.io, job.dir, .{}) catch return error.SettingsCopyFailed;
    defer dst.close(job.io);
    const names = [_][]const u8{ "settings.zon", paths.SETTINGS_FILE };
    for (names) |name| {
        src.copyFile(name, dst, name, job.io, .{}) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return error.SettingsCopyFailed,
        };
    }
}

// Shutdown.

/// Every read's result is dropped; waiting ones are freed now.
pub fn cancel_all(h: *Host) void {
    for (&h.jobs) |*job| {
        if (job.state == .free) continue;
        job_cancel(h, job);
    }
}

/// The time the pool's running jobs get to end after their cancelation at the host's stop.
pub const POOL_STOP_TIMEOUT_MS = 5_000;

/// Cancels the jobs that pool threads still hold, waits for them up to
/// POOL_STOP_TIMEOUT_MS, then frees every job. On error a pool task can still use its job:
/// the caller frees nothing the pool can reach.
pub fn wait_all(h: *Host) host.Pool.StopError!void {
    try h.pool.stop_timeout(.{ .duration = .{
        .clock = .awake,
        .raw = .fromMilliseconds(POOL_STOP_TIMEOUT_MS),
    } });
    on_pool(h);
    host.model_catalog.release(h);
    host.provider_settings.release(h);
    host.pool_settings.release(h);
    host.plugin_settings.release(h);
    host.vcs_ops.release_all(h);
    host.wal_fold.release_all(h);
    host.peer.release_all(h);
    for (&h.jobs) |*job| {
        if (job.state != .free) job_free(h, job);
    }
}
const testing = std.testing;
const c = std.c;
const FakeClock = @import("../clock.zig").FakeClock;

/// A host with two client slots and two runner slots and no listener: the tests call the
/// loop-side functions as the loop does, and read each client's lines at its socket peer.
const TestHost = struct {
    clock: FakeClock = .{},
    loop: host.Loop,
    pool: host.Pool,
    h: Host,
    clients: [2]host.Client = @splat(.{}),
    runner_list: [2]runners.Runner = @splat(.{}),
    client_peers: [2]c.fd_t = @splat(-1),
    runner_peers: [2]c.fd_t = @splat(-1),
    session_names: [2][2]u8 = @splat("s1".*),
    out: std.ArrayList(u8) = .empty,

    const no_starter = struct {
        fn start(context: *anyopaque, request: host.StartRequest) ?host.Started {
            _ = context;
            _ = request;
            return null;
        }
        const vtable: host.Starter.VTable = .{ .start = start };
    };

    fn create() !*TestHost {
        const gpa = testing.allocator;
        const t = try gpa.create(TestHost);
        errdefer gpa.destroy(t);
        t.* = .{ .loop = undefined, .pool = undefined, .h = undefined };
        t.loop = try host.Loop.init(gpa, testing.io, t.clock.clock(), .{});
        errdefer t.loop.deinit();
        t.pool = try host.Pool.init(
            gpa,
            testing.io,
            &t.loop,
            host.token(.pool_signal, 0, 0, 0),
            .{ .threads = 1, .jobs_max = SNAPSHOT_JOBS },
        );
        t.h = .{
            .gpa = gpa,
            .io = testing.io,
            .loop = &t.loop,
            .pool = &t.pool,
            .config = .{
                .listen_dir = "",
                .starter = .{ .context = t, .vtable = &no_starter.vtable },
                .clock = t.clock.clock(),
                .build = "",
            },
            .out = .init(gpa),
            .arena = .init(gpa),
            .clients = &t.clients,
            .runners = &t.runner_list,
        };
        return t;
    }

    fn destroy(t: *TestHost) void {
        const gpa = testing.allocator;
        // Join the real reads before releasing their inputs. The loop does not need to
        // publish replies during fixture cleanup.
        t.pool.deinit();
        for (&t.h.jobs) |*job| {
            if (job.state == .free) continue;
            job.state = .free;
            job_free(&t.h, job);
        }
        for (&t.clients, &t.client_peers) |*entry, peer| {
            if (entry.live) fd_close(entry.fd);
            if (peer >= 0) fd_close(peer);
            for (entry.subs.items) |sub| gpa.free(sub.session);
            entry.subs.deinit(gpa);
            if (entry.held) {
                entry.reader.deinit(gpa);
                entry.outbox.deinit(gpa);
            }
            entry.device.deinit(gpa);
        }
        for (&t.runner_list, &t.runner_peers) |*entry, peer| {
            if (peer < 0) continue;
            fd_close(entry.fd);
            fd_close(peer);
            entry.reader.deinit(gpa);
            entry.outbox.deinit(gpa);
        }
        var asks = t.h.asks.valueIterator();
        while (asks.next()) |entry| host.ask_free(&t.h, entry);
        t.h.asks.deinit(gpa);
        for (t.h.projects.items) |entry| {
            gpa.free(entry.id);
            gpa.free(entry.root);
        }
        t.h.projects.deinit(gpa);
        host.model_catalog.release(&t.h);
        host.model_catalog.deinit_cache(&t.h);
        host.vcs_ops.release_all(&t.h);
        host.wal_fold.release_all(&t.h);
        host.peer.release_all(&t.h);
        t.h.out.deinit();
        t.h.arena.deinit();
        t.out.deinit(gpa);
        t.loop.deinit();
        gpa.destroy(t);
    }

    fn fd_close(fd: c.fd_t) void {
        _ = c.close(fd);
    }

    /// A drive client that sent initialize and initialized, in `slot`.
    fn open_client(t: *TestHost, slot: u32) !Ref {
        const gpa = testing.allocator;
        var pair: [2]c.fd_t = undefined;
        if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &pair) != 0) return error.SystemResources;
        if (t.client_peers[slot] >= 0) fd_close(t.client_peers[slot]);
        t.client_peers[slot] = pair[1];
        const entry = &t.clients[slot];
        if (!entry.held) {
            entry.reader = try frame.LineReader.init(gpa, frame.MESSAGE_BYTES_MAX);
            entry.outbox = .init(2 * frame.OUTPUT_BYTES_MAX);
            entry.held = true;
        }
        entry.live = true;
        entry.gen = host.next_gen(entry.gen);
        entry.fd = pair[0];
        entry.answered = true;
        entry.initialized = true;
        try t.loop.watch_fd(pair[0], .{ .read = true }, host.token(.client, slot, entry.gen, 0));
        return t.h.client_ref(slot);
    }

    /// A live runner of s1 in `slot` for project 0.
    fn open_runner(t: *TestHost, slot: u32, ready: bool) !void {
        const gpa = testing.allocator;
        var pair: [2]c.fd_t = undefined;
        if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &pair) != 0) return error.SystemResources;
        errdefer host.fd_module.close_pair(pair);
        try host.fd_module.set_nonblock(pair[0]);
        const entry = &t.runner_list[slot];
        entry.* = .{
            .state = .live,
            .gen = 1,
            .fd = pair[0],
            .session = &t.session_names[slot],
            .ready = ready,
            .reader = try frame.LineReader.init(gpa, frame.MESSAGE_BYTES_MAX),
            .outbox = .init(frame.OUTPUT_BYTES_MAX),
        };
        t.runner_peers[slot] = pair[1];
    }

    /// The runner of `slot` sends `line`; the host reads it as on a readable event.
    fn runner_says(t: *TestHost, slot: u32, line: []const u8) !void {
        const written = c.write(t.runner_peers[slot], line.ptr, line.len);
        if (written != @as(isize, @intCast(line.len))) return error.WriteFailed;
        runners.on_fd(&t.h, slot, t.runner_list[slot].gen, .{ .token = 0, .kind = .readable });
    }

    /// What the client of `slot` got since the last `clear`.
    fn wire(t: *TestHost, slot: u32) ![]const u8 {
        const gpa = testing.allocator;
        host.flush(&t.h, slot);
        var chunk: [4096]u8 = undefined;
        var reads: u32 = 0;
        while (reads < 1024) : (reads += 1) {
            var poll_fd = [1]c.pollfd{.{
                .fd = t.client_peers[slot],
                .events = c.POLL.IN,
                .revents = 0,
            }};
            if (c.poll(&poll_fd, 1, 0) <= 0) break;
            const n = c.read(t.client_peers[slot], &chunk, chunk.len);
            if (n <= 0) break;
            try t.out.appendSlice(gpa, chunk[0..@intCast(n)]);
        }
        return t.out.items;
    }

    fn clear(t: *TestHost, slot: u32) !void {
        _ = try t.wire(slot);
        t.out.clearRetainingCapacity();
    }

    /// A subscribe read of s1 for `ref` that a pool thread holds.
    fn running_job(t: *TestHost, index: u32, ref: Ref, id: []const u8) !*SnapshotJob {
        const gpa = testing.allocator;
        const job = &t.h.jobs[index];
        const session = try gpa.dupe(u8, "s1");
        errdefer gpa.free(session);
        job.* = .{
            .state = .running,
            .pending = true,
            .gpa = gpa,
            .client = ref,
            .session = session,
            .id = try gpa.dupe(u8, id),
        };
        return job;
    }

    fn result(job: *SnapshotJob, last: i64, snapshot: []const u8) !void {
        job.result = .{
            .failure = .none,
            .last_seq = last,
            .cursor = last,
            .snapshot = try testing.allocator.dupe(u8, snapshot),
        };
        job.has_result = true;
    }
};

fn has(text: []const u8, part: []const u8) bool {
    return std.mem.find(u8, text, part) != null;
}

/// The count of the first column of `sql`'s first row.
fn test_count(db: store.Db, sql: []const u8) !i64 {
    var statement = try db.prepare(sql);
    defer statement.finalize();
    try testing.expect(try statement.step());
    return statement.column_int(0);
}

test "fork subagent: copies parent history without queue/inbox, no overwrite, missing parent" {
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
        try store.ensure(db, schema.in_place.agent_message, &refusal);
        try db.exec("INSERT INTO meta (k, id, created, title) " ++
            "VALUES (0, 's_parent', 1, 'the title');" ++
            "INSERT INTO event (type, at, data) VALUES ('turn.started', 1, '{}'), " ++
            "('turn.completed', 2, '{}');" ++
            "INSERT INTO item (id, seq, kind, data) VALUES ('i1', 1, 'user_message', '{}');" ++
            "INSERT INTO setting (key, value, at) VALUES " ++
            "('backend', '\"ymir\"', 1), " ++
            "('x-ymir/usage_totals', '{\"last_n\":3,\"input\":99}', 1);" ++
            "INSERT INTO queue (pos, text, at) VALUES (0, 'queued', 1);" ++
            "INSERT INTO inbox (at, sender, text) VALUES (1, 'x', 'mail');" ++
            "INSERT INTO agent_message (at, data, ctx_window) VALUES " ++
            "(1, '{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"old\"}]}', 100)," ++
            "(2, '{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"fold\"}]," ++
            "\"ymirFoldKeep\":3}', 100)," ++
            "(3, '{\"role\":\"assistant\",\"content\":[{\"type\":\"text\"," ++
            "\"text\":\"recent\"}]}', 100);");
    }

    // Regular `.fork`: full history copy without queue/inbox.
    const fork_path = try session_module.db_path(gpa, root, "s_fork");
    defer gpa.free(fork_path);
    var full_job: ForkJob = .{
        .gpa = gpa,
        .io = io,
        .side = .fork,
        .parent = "s_parent",
        .session = "s_fork",
        .dir = std.fs.path.dirname(fork_path).?,
        .from = parent_path,
        .to = fork_path,
        .now_ms = 4,
    };
    fork_run(&full_job);
    try testing.expect(full_job.outcome.? == .written);
    {
        var db = try store.open(.session, fork_path, .read_only, &refusal);
        defer db.close();
        try testing.expectEqual(@as(i64, 2), try test_count(db, "SELECT count(*) FROM event"));
        try testing.expectEqual(@as(i64, 1), try test_count(db, "SELECT count(*) FROM item"));
        try testing.expectEqual(@as(i64, 0), try test_count(db, "SELECT count(*) FROM queue"));
        try testing.expectEqual(@as(i64, 0), try test_count(db, "SELECT count(*) FROM inbox"));
        try testing.expectEqual(@as(
            i64,
            2,
        ), try test_count(db, "SELECT fork_seq FROM meta WHERE id = 's_fork' " ++
            "AND parent = 's_parent' AND title = 'the title' AND created = 4"));
    }

    // `.btw` side fork: context-only (0 event/item, active messages after fold,
    // settings without usage_totals).
    const side_path = try session_module.db_path(gpa, root, "b_side");
    defer gpa.free(side_path);
    var job: ForkJob = .{
        .gpa = gpa,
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
        try testing.expectEqual(@as(i64, 0), try test_count(db, "SELECT count(*) FROM event"));
        try testing.expectEqual(@as(i64, 0), try test_count(db, "SELECT count(*) FROM item"));
        try testing.expectEqual(@as(i64, 0), try test_count(db, "SELECT count(*) FROM inbox"));
        try testing.expectEqual(
            @as(i64, 2),
            try test_count(db, "SELECT count(*) FROM agent_message"),
        );
        try testing.expectEqual(
            @as(i64, 1),
            try test_count(db, "SELECT count(*) FROM setting WHERE key = 'backend'"),
        );
        try testing.expectEqual(
            @as(i64, 0),
            try test_count(db, "SELECT count(*) FROM setting WHERE key = 'x-ymir/usage_totals'"),
        );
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
    try testing.expectEqualStrings(
        "s_fork",
        (try index.side_last(gpa, io, root, &id_buffer, "s_parent", .fork)).?,
    );

    // A missing parent: refused, and no folder for the new session.
    const none_path = try session_module.db_path(gpa, root, "s_none");
    defer gpa.free(none_path);
    const lost_path = try session_module.db_path(gpa, root, "s_x");
    defer gpa.free(lost_path);
    var lost: ForkJob = .{
        .gpa = gpa,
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

test "fork btw: excludes x-ymir/state and runtime settings while main is busy" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const parent_path = try session_module.db_path(gpa, root, "s_busy");
    defer gpa.free(parent_path);
    try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(parent_path).?);
    var refusal: store.Refusal = .{};
    // Keep the parent DB open read-write to simulate an active main runner while /btw forks.
    var live_parent = try store.open(.session, parent_path, .read_write, &refusal);
    defer live_parent.close();
    try store.ensure(live_parent, schema.in_place.agent_message, &refusal);
    try live_parent.exec(
        "INSERT INTO meta (k, id, created, title) VALUES (0, 's_busy', 1, 'Busy main');" ++
            "INSERT INTO event (type, at, data) VALUES ('turn.started', 1, '{}');" ++
            "INSERT INTO setting (key, value, at) VALUES " ++
            "('backend', '\"ymir\"', 1)," ++
            "('mode', '\"full\"', 1)," ++
            "('x-ymir/work_dir', '\"/repo\"', 1)," ++
            "('x-ymir/project_root', '\"/repo\"', 1)," ++
            "('x-ymir/state', '{\"isStreaming\":true,\"subagents\":[\"r_1\"]}', 1)," ++
            "('x-ymir/usage_totals', '{\"last_n\":2,\"input\":50}', 1)," ++
            "('x-ymir/oracle', '{\"seed\":\"o_1\"}', 1)," ++
            "('x-ymir/start', '{\"effort\":\"high\"}', 1);" ++
            "INSERT INTO agent_message (at, data, ctx_window) VALUES " ++
            "(1, '{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"hi\"}]}', 100)," ++
            "(2, '{\"role\":\"assistant\",\"content\":[{\"type\":\"text\"," ++
            "\"text\":\"ok\"}]}', 100)," ++
            "(3, '{\"role\":\"assistant\",\"content\":[{\"type\":\"toolCall\",\"id\":\"c1\"," ++
            "\"name\":\"read\",\"arguments\":{}}]}', 100);",
    );

    const side_path = try session_module.db_path(gpa, root, "b_isolated");
    defer gpa.free(side_path);
    var job: ForkJob = .{
        .gpa = gpa,
        .io = io,
        .side = .btw,
        .parent = "s_busy",
        .session = "b_isolated",
        .dir = std.fs.path.dirname(side_path).?,
        .from = parent_path,
        .to = side_path,
        .now_ms = 10,
    };
    fork_run(&job);
    try testing.expect(job.outcome.? == .written);

    var db = try store.open(.session, side_path, .read_only, &refusal);
    defer db.close();
    // Parent runtime state keys are excluded from the /btw fork.
    try testing.expectEqual(
        @as(i64, 0),
        try test_count(db, "SELECT count(*) FROM setting WHERE key = 'x-ymir/state'"),
    );
    try testing.expectEqual(
        @as(i64, 0),
        try test_count(db, "SELECT count(*) FROM setting WHERE key = 'x-ymir/usage_totals'"),
    );
    try testing.expectEqual(
        @as(i64, 0),
        try test_count(db, "SELECT count(*) FROM setting WHERE key = 'x-ymir/oracle'"),
    );
    try testing.expectEqual(
        @as(i64, 0),
        try test_count(db, "SELECT count(*) FROM setting WHERE key = 'x-ymir/start'"),
    );
    // Configuration and workspace path settings stay intact.
    try testing.expectEqual(
        @as(i64, 1),
        try test_count(db, "SELECT count(*) FROM setting WHERE key = 'backend'"),
    );
    try testing.expectEqual(
        @as(i64, 1),
        try test_count(db, "SELECT count(*) FROM setting WHERE key = 'mode'"),
    );
    try testing.expectEqual(
        @as(i64, 1),
        try test_count(db, "SELECT count(*) FROM setting WHERE key = 'x-ymir/work_dir'"),
    );
    try testing.expectEqual(
        @as(i64, 1),
        try test_count(db, "SELECT count(*) FROM setting WHERE key = 'x-ymir/project_root'"),
    );
    // Trailing unpaired tool_call from busy main is omitted so /btw starts with paired context.
    try testing.expectEqual(
        @as(i64, 2),
        try test_count(db, "SELECT count(*) FROM agent_message"),
    );
}

// A fork does not take the queue, but it copies the queue.updated events of the running turn. The
// agent saves an input in its history before the runner writes the user item, with an earlier time.
test "fork: a fork of a running parent has no queue row and no input that the transcript lacks" {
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
        try store.ensure(db, schema.in_place.agent_message, &refusal);
        try db.exec(
            "INSERT INTO meta (k, id, created, title) VALUES (0, 's_parent', 1, 'main');" ++
                "INSERT INTO event (seq, type, item, at, data) VALUES " ++
                "(1, 'turn.started', '', 10, '{\"data\":{\"id\":\"t_1\"}}'), " ++
                "(2, 'item.completed', 'i1', 10, '{}'), " ++
                "(3, 'queue.updated', '', 20, '{\"data\":[{\"id\":\"q_1\"}]}'), " ++
                "(4, 'item.completed', 'i2', 30, '{}'), " ++
                // The runner published this steer after the agent's next answer.
                "(5, 'item.completed', 'i3', 45, '{}');" ++
                "INSERT INTO item (id, seq, kind, data) VALUES " ++
                "('i1', 2, 'user_message', '{}'), ('i2', 4, 'user_message', '{}'), " ++
                "('i3', 5, 'user_message', '{}');" ++
                "INSERT INTO queue (pos, author, text, at) VALUES (1, " ++
                "'{\"item\":\"q_1\",\"author\":" ++
                "{\"id\":\"u\",\"name\":\"\",\"via\":\"local\"}}', " ++
                "'queued', 20);" ++
                "INSERT INTO agent_message (at, data) VALUES " ++
                "(9, '{\"ymirUserItem\":{\"session\":\"s_old\",\"id\":\"i1\"}}'), (29, '{}'), " ++
                "(29, '{\"ymirUserItem\":{\"session\":\"s_parent\",\"id\":\"i2\"}}'), " ++
                "(40, '{}'), " ++
                "(40, '{\"ymirUserItem\":{\"session\":\"s_parent\",\"id\":\"i3\"}}'), " ++
                "(41, '{}'), " ++
                "(41, '{\"ymirUserItem\":{\"session\":\"s_parent\",\"id\":\"q_1\"}}'), " ++
                "(42, '{}');",
        );
    }
    const forks = [_]struct { id: []const u8, before_item: []const u8, last_row: i64 }{
        .{ .id = "s_full", .before_item = "", .last_row = 6 },
        .{ .id = "s_late", .before_item = "i3", .last_row = 4 },
        .{ .id = "s_cut", .before_item = "i2", .last_row = 2 },
    };
    for (forks) |fork_case| {
        const path = try session_module.db_path(gpa, root, fork_case.id);
        defer gpa.free(path);
        var job: ForkJob = .{
            .gpa = gpa,
            .io = io,
            .parent = "s_parent",
            .session = fork_case.id,
            .before_item = fork_case.before_item,
            .dir = std.fs.path.dirname(path).?,
            .from = parent_path,
            .to = path,
            .now_ms = 50,
        };
        fork_run(&job);
        try testing.expect(job.outcome.? == .written);
        {
            var db = try store.open(.session, path, .read_only, &refusal);
            defer db.close();
            try testing.expectEqual(1, try test_count(
                db,
                "SELECT count(*) FROM event WHERE type = 'queue.updated'",
            ));
            const last_row = "SELECT max(n) FROM agent_message";
            try testing.expectEqual(fork_case.last_row, try test_count(db, last_row));
        }
        for ([_]bool{ false, true }) |runner_ready| {
            var read = try session_module.read_subscribe(gpa, .{
                .db_path = path,
                .session = fork_case.id,
                .project_id = "",
                .runner_ready = runner_ready,
            });
            defer read.deinit(gpa);
            try testing.expectEqual(session_module.Failure.none, read.failure);
            try testing.expect(std.mem.find(u8, read.snapshot, "\"queue\"") == null);
        }
    }
}

test "fork before_item: selective copy truncates history and recomputes usage" {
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
        try store.ensure(db, schema.in_place.agent_message, &refusal);
        try db.exec(
            "INSERT INTO meta (k, id, created, title) VALUES (0, 's_parent', 1, 'cut title');" ++
                "INSERT INTO event (seq, type, item, at, data) VALUES " ++
                "(1, 'item.created', 'i1', 10, '{}'), " ++
                "(2, 'item.created', 'i2', 20, '{}'), " ++
                "(3, 'item.created', 'i3', 30, '{}');" ++
                "INSERT INTO item (id, seq, kind, data) VALUES " ++
                "('i1', 1, 'user_message', '{}'), " ++
                "('i2', 2, 'user_message', '{}'), " ++
                "('i3', 3, 'user_message', '{}');" ++
                "INSERT INTO agent_message (at, data, ctx_window) VALUES " ++
                "(10, '{\"role\":\"assistant\",\"content\":[],\"usage\":{\"input\":12," ++
                "\"output\":3,\"cost\":{\"total\":0.1}}}', 100), " ++
                "(25, '{\"role\":\"assistant\",\"content\":[],\"usage\":{\"input\":50," ++
                "\"output\":9,\"cost\":{\"total\":0.5}}}', 100);" ++
                "INSERT INTO policy_event (at, call_id, tool, action, decision) VALUES " ++
                "(10, 'c1', 'read', 'read', 'deny'), (25, 'c2', 'edit', 'write', 'deny'), " ++
                // The agent reads the mentions of an input before the item of that input.
                "(9, 'mention', 'read', 'read', 'deny'), " ++
                "(15, 'mention', 'read', 'read', 'deny');" ++
                "INSERT INTO setting (key, value, at) VALUES " ++
                "('backend', '\"ymir\"', 1), " ++
                "('x-ymir/usage_totals', '{\"last_n\":2,\"input\":62,\"output\":12," ++
                "\"has_answers\":true}', 25);",
        );
    }

    const cut_path = try session_module.db_path(gpa, root, "s_cut");
    defer gpa.free(cut_path);
    var job: ForkJob = .{
        .gpa = gpa,
        .io = io,
        .side = .fork,
        .parent = "s_parent",
        .session = "s_cut",
        .before_item = "i2",
        .dir = std.fs.path.dirname(cut_path).?,
        .from = parent_path,
        .to = cut_path,
        .now_ms = 50,
    };
    fork_run(&job);
    try testing.expect(job.outcome.? == .written);
    var db = try store.open(.session, cut_path, .read_only, &refusal);
    defer db.close();
    try testing.expectEqual(@as(i64, 1), try test_count(db, "SELECT count(*) FROM event"));
    try testing.expectEqual(@as(i64, 1), try test_count(db, "SELECT count(*) FROM item"));
    try testing.expectEqual(
        @as(i64, 1),
        try test_count(db, "SELECT count(*) FROM agent_message"),
    );
    try testing.expectEqual(2, try test_count(db, "SELECT count(*) FROM policy_event"));
    try testing.expectEqual(2, try test_count(
        db,
        "SELECT count(*) FROM policy_event WHERE at IN (9, 10)",
    ));
    try testing.expectEqual(
        @as(i64, 1),
        try test_count(db, "SELECT count(*) FROM setting WHERE key = 'backend'"),
    );
    try testing.expectEqual(
        @as(i64, 0),
        try test_count(db, "SELECT count(*) FROM setting WHERE key = 'x-ymir/usage_totals'"),
    );
    try testing.expectEqual(
        @as(i64, 1),
        try test_count(
            db,
            "SELECT fork_seq FROM meta WHERE id = 's_cut' AND parent = 's_parent' " ++
                "AND fork_item = 'i2' AND title = 'cut title' AND created = 50",
        ),
    );
    const saved = try MessageLog.restore_usage(gpa, db);
    try testing.expectEqual(@as(i64, 12), saved.input);
    try testing.expectEqual(@as(i64, 3), saved.output);
}

test "host work: a client token resolves only its live generation, even after other slots fill" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const t = try TestHost.create();
    defer t.destroy();
    const first = try t.open_client(0);
    const second = try t.open_client(1);
    t.clients[0].id = 1;
    t.clients[1].id = 2;
    const table = try testing.allocator.alloc(host.Client, 1002);
    defer testing.allocator.free(table);
    @memcpy(table[0..2], &t.clients);
    {
        t.h.clients = table;
        defer t.h.clients = &t.clients;
        const first_client = t.h.client(first) orelse return error.NoClient;
        try testing.expectEqual(first, t.h.client_ref(first.slot));
        try testing.expectEqual(1, first_client.id);
        for (table[2..], 10..) |*slot, id| slot.* = .{ .live = true, .gen = 1, .id = id };
        try testing.expect(t.h.client(first) == first_client);
        try testing.expectEqual(2, t.h.client(second).?.id);
    }
    host.client_close(&t.h, first.slot);
    try testing.expect(t.h.client(first) == null);
    const fresh = try t.open_client(first.slot);
    t.clients[fresh.slot].id = 3;
    try testing.expectEqual(first.slot, fresh.slot);
    try testing.expect(first.gen != fresh.gen);
    try testing.expect(t.h.client(first) == null);
    try testing.expectEqual(3, t.h.client(fresh).?.id);
    try testing.expect(t.h.client(.{ .slot = 0, .gen = 0 }) == null);
    const event = host.decode(host.token(.client, fresh.slot, fresh.gen, 0));
    try testing.expectEqual(host.Kind.client, event.kind);
    const from_event: Ref = .{ .slot = event.slot, .gen = event.gen };
    try testing.expect(t.h.client(from_event) == t.h.client(fresh));
    host.client_close(&t.h, fresh.slot);
    try testing.expect(t.h.client(from_event) == null);
}

test "host work: a runner token survives other starts; a stale generation and its session never reach the replacement" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const t = try TestHost.create();
    defer t.destroy();
    const table = try testing.allocator.alloc(runners.Runner, 1001);
    defer testing.allocator.free(table);
    @memset(table, .{});
    t.h.runners = table;
    defer t.h.runners = &t.runner_list;
    var old_name = "s1".*;
    table[0] = .{ .state = .live, .gen = 1, .session = &old_name };
    const slot = runners.runner_of(&t.h, "s1") orelse return error.NoRunner;
    const first = runners.runner_ref(&t.h, slot);
    const original = runners.live_runner(&t.h, first) orelse return error.NoRunner;
    try testing.expect(original == &table[0]);
    for (table[1..]) |*other| other.* = .{ .state = .live, .gen = 1 };
    try testing.expect(runners.live_runner(&t.h, first) == original);
    table[slot].state = .free;
    try testing.expect(runners.runner_of(&t.h, "s1") == null);
    var new_name = "s2".*;
    table[slot] = .{ .state = .live, .gen = host.next_gen(first.gen), .session = &new_name };
    const fresh = runners.runner_ref(&t.h, runners.runner_of(&t.h, "s2").?);
    try testing.expectEqual(first.slot, fresh.slot);
    try testing.expect(runners.live_runner(&t.h, first) == null);
    try testing.expect(runners.runner_of(&t.h, "s1") == null);
    try testing.expect(runners.runner_of(&t.h, "nope") == null);
    const event = host.decode(host.token(.runner_fd, fresh.slot, fresh.gen, 0));
    try testing.expectEqual(host.Kind.runner_fd, event.kind);
    try testing.expectEqual(fresh, Ref{ .slot = event.slot, .gen = event.gen });
}

// no reference test: git grep -inE 'usage|runner.*full' a0301b53d -- src/host
test "host: usage reports no such session when the runner table is full" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const t = try TestHost.create();
    defer t.destroy();
    t.h.config.provider_usage = true;
    try t.h.projects.ensureUnusedCapacity(gpa, 1);
    {
        const path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(path);
        const root = try gpa.dupe(u8, path);
        errdefer gpa.free(root);
        const id = try gpa.dupe(u8, "p");
        t.h.projects.appendAssumeCapacity(.{ .id = id, .root = root });
    }
    const path = try session_module.db_path(gpa, t.h.projects.items[0].root, "s1");
    defer gpa.free(path);
    var writer = try session_module.Writer.open(gpa, io, path, "s1", 1);
    writer.close();

    const table = try gpa.alloc(runners.Runner, host.RUNNERS_MAX);
    defer gpa.free(table);
    var names: [host.RUNNERS_MAX][16]u8 = undefined;
    for (table, &names, 0..) |*slot, *name, index| {
        slot.* = .{
            .state = .live,
            .session = try std.mem.print(name, "s_other_{d}", .{index}),
        };
    }
    t.h.runners = table;
    defer t.h.runners = &t.runner_list;

    const ref = try t.open_client(0);
    host.handle(&t.h, ref, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"x-ymir/usage\"," ++
        "\"params\":{\"session\":\"s1\",\"project\":7}}");
    try testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"error\":{\"code\":-32008," ++
            "\"message\":\"no such session\",\"data\":{\"kind\":\"not_found\"}}}\n",
        try t.wire(0),
    );
}

test "host work: a pending read: unsubscribe, a runner change and a client close each end it; a late result goes nowhere" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const t = try TestHost.create();
    defer t.destroy();
    const ref = try t.open_client(0);
    var job = try t.running_job(0, ref, "\"request\\u0020A\"");
    host.handle(
        &t.h,
        ref,
        "{\"id\":2,\"method\":\"session/unsubscribe\",\"params\":{\"session\":\"s1\"}}",
    );
    try testing.expect(!job.pending);
    try testing.expect(job.cancelled.load(.acquire));
    try testing.expect(has(try t.wire(0), "\"id\":\"request\\u0020A\",\"error\""));
    try testing.expect(has(try t.wire(0), "\"id\":2,\"result\""));
    // The cancel does not free a job a pool thread holds.
    try testing.expectEqual(State.running, job.state);
    try t.clear(0);
    snapshot_done(&t.h, job);
    try testing.expectEqual(0, (try t.wire(0)).len);
    try testing.expectEqual(State.free, job.state);

    // A runner that starts and ends while the read runs: the read fails, with no runner left.
    job = try t.running_job(0, ref, "3");
    snapshot_invalidate(&t.h, "s1", null);
    try testing.expect(!job.pending);
    try testing.expect(has(try t.wire(0), "\"id\":3,\"error\""));
    try testing.expect(has(try t.wire(0), "\"kind\":\"overloaded\""));
    try t.clear(0);
    snapshot_done(&t.h, job);
    try testing.expectEqual(0, (try t.wire(0)).len);

    // A client that leaves, and a new client in its slot: the late result does not reach it.
    job = try t.running_job(0, ref, "4");
    host.client_close(&t.h, 0);
    try testing.expect(!job.pending);
    const fresh = try t.open_client(0);
    try testing.expectEqual(ref.slot, fresh.slot);
    try testing.expect(ref.gen != fresh.gen);
    try TestHost.result(job, 0, "{}");
    snapshot_done(&t.h, job);
    try testing.expectEqual(0, (try t.wire(0)).len);
    try testing.expectEqual(State.free, job.state);
}

test "host work: the live bridge goes out after the reply in order, without the duplicate; an ask waits for the reply; a gap fails the read" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const t = try TestHost.create();
    defer t.destroy();
    const ref = try t.open_client(0);
    try t.open_runner(0, true);
    var job = try t.running_job(0, ref, "7");
    job.runner = runners.runner_ref(&t.h, 0);
    job.ready = true;
    try TestHost.result(job, 5, "{\"snapshot_seq\":5}");
    // These deltas follow the cutoff.
    job.observed = 5;
    const base = "{\"type\":\"item.delta\",\"data\":{\"offset\":0,\"delta\":\"é\"}}";
    const append = "{\"type\":\"item.delta\",\"data\":{\"offset\":2,\"delta\":\"🎉\"}}";
    const reset = "{\"type\":\"item.delta\",\"data\":{\"offset\":0,\"delta\":\"é\"}}";
    try testing.expect(snapshot_buffer(&t.h, 0, "s1", base, null));
    try testing.expect(snapshot_buffer(&t.h, 0, "s1", append, null));
    try testing.expect(snapshot_buffer(&t.h, 0, "s1", "duplicate5", 5));
    try testing.expect(snapshot_buffer(&t.h, 0, "s1", reset, null));
    try testing.expect(snapshot_buffer(&t.h, 0, "s1", "completed6", 6));
    // A pending client is not subscribed: an ask and presence do not overtake the reply.
    try t.runner_says(
        0,
        "{\"jsonrpc\":\"2.0\",\"id\":\"approval\",\"method\":\"request/approval\"," ++
            "\"params\":{\"session\":\"s1\"}}\n",
    );
    host.presence_changed(&t.h, "s1");
    try testing.expectEqual(0, (try t.wire(0)).len);
    try testing.expect(bridge_valid(job));
    snapshot_done(&t.h, job);
    const out = try t.wire(0);
    try testing.expect(has(out, base ++ "\n" ++ append ++ "\n" ++ reset ++ "\ncompleted6\n"));
    try testing.expect(!has(out, "duplicate5"));
    try testing.expect(std.mem.startsWith(u8, out, "{\"jsonrpc\":\"2.0\",\"id\":7,\"result\""));
    try testing.expectEqual(1, std.mem.count(u8, out, "\"method\":\"request/approval\""));
    try testing.expectEqual(6, host.find_sub(&t.h, 0, "s1").?.last);
    try testing.expectEqual(0, t.h.live_bytes);
    try testing.expectEqual(0, t.h.live_lines);

    // A gap in the durable events fails the read before any snapshot goes out.
    host.handle(
        &t.h,
        ref,
        "{\"id\":8,\"method\":\"session/unsubscribe\",\"params\":{\"session\":\"s1\"}}",
    );
    try t.clear(0);
    job = try t.running_job(0, ref, "9");
    job.runner = runners.runner_ref(&t.h, 0);
    job.ready = true;
    try TestHost.result(job, 6, "{\"snapshot_seq\":6}");
    try testing.expect(snapshot_buffer(&t.h, 0, "s1", "event8", 8));
    snapshot_done(&t.h, job);
    try testing.expect(!has(try t.wire(0), "\"snapshot\""));
    try testing.expect(has(try t.wire(0), "\"kind\":\"overloaded\""));
}

test "host work: partial output older than the snapshot's cutoff is dropped until the runner's events reach it" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const t = try TestHost.create();
    defer t.destroy();
    const ref = try t.open_client(0);
    try t.open_runner(0, true);
    const job = try t.running_job(0, ref, "10");
    job.runner = runners.runner_ref(&t.h, 0);
    job.ready = true;
    try TestHost.result(job, 6, "{\"text\":\"part final\"}");
    try testing.expect(snapshot_buffer(&t.h, 0, "s1", "old partial", null));
    snapshot_done(&t.h, job);
    try testing.expect(has(try t.wire(0), "part final"));
    try testing.expect(!has(try t.wire(0), "old partial"));
    try t.clear(0);
    host.fan_out(&t.h, "s1", "late partial", null);
    try testing.expectEqual(0, (try t.wire(0)).len);
    host.fan_out(&t.h, "s1", "covered completion6", 6);
    host.fan_out(&t.h, "s1", "new offset0", null);
    host.fan_out(&t.h, "s1", "new offset2", null);
    try testing.expectEqualStrings("new offset0\nnew offset2\n", try t.wire(0));
    try testing.expect(host.find_sub(&t.h, 0, "s1").?.fence == null);
}

test "host work: a full live bridge fails the read; a full job table refuses a subscribe before it changes the subscription" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const t = try TestHost.create();
    defer t.destroy();
    const ref = try t.open_client(0);
    const job = try t.running_job(0, ref, "\"request\\u0020A\"");
    for (0..LIVE_LINES) |_| try testing.expect(snapshot_buffer(&t.h, 0, "s1", "", null));
    try testing.expectEqual(LIVE_LINES, t.h.live_lines);
    try testing.expect(snapshot_buffer(&t.h, 0, "s1", "", null));
    try testing.expect(!job.pending);
    try testing.expect(job.cancelled.load(.acquire));
    try testing.expectEqual(0, t.h.live_lines);
    try testing.expect(has(try t.wire(0), "\"retry_after_ms\":200"));

    // Every job is taken: the subscribe is refused before the session is looked up.
    for (&t.h.jobs) |*slot| slot.state = .running;
    try t.clear(0);
    try testing.expect(host.set_sub(&t.h, 0, "s1", 6));
    host.find_sub(&t.h, 0, "s1").?.fence = 6;
    subscribe(&t.h, ref, "s1", "\"B\"", &.{}, null);
    try testing.expect(has(try t.wire(0), "\"id\":\"B\",\"error\""));
    try testing.expect(has(try t.wire(0), "\"kind\":\"overloaded\""));
    try testing.expectEqual(6, host.find_sub(&t.h, 0, "s1").?.fence.?);
    try t.clear(0);
    host.fan_out(&t.h, "s1", "late stale partial", null);
    try testing.expectEqual(0, (try t.wire(0)).len);
}

test "host work: a read that waits for its runner and overflows the bridge frees its slot at once" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const t = try TestHost.create();
    defer t.destroy();
    const ref = try t.open_client(0);
    for (&t.h.jobs) |*job| {
        job.* = .{
            .state = .waiting_ready,
            .pending = true,
            .gpa = testing.allocator,
            .client = ref,
            .session = try testing.allocator.dupe(u8, "s1"),
            .id = try testing.allocator.dupe(u8, "1"),
        };
        for (0..LIVE_LINES) |_| try testing.expect(snapshot_buffer(&t.h, 0, "s1", "", null));
        try testing.expect(snapshot_buffer(&t.h, 0, "s1", "", null));
        try testing.expectEqual(State.free, job.state);
        try testing.expect(!job.pending);
    }
    try testing.expectEqual(0, t.h.live_lines);
    try testing.expectEqual(0, t.h.live_bytes);
}

test "host work: stopping cancels a running and a queued snapshot before their storage is released" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const t = try TestHost.create();
    defer t.destroy();
    const ref: Ref = .{ .slot = 0, .gen = 1 };
    const Gate = struct {
        started: std.Io.Event = .unset,
        /// Never set by the test: only the stop's cancelation ends the wait.
        release: std.Io.Event = .unset,
        timed_out: std.atomic.Value(bool) = .init(false),
        job: *SnapshotJob,
        held_until_stop: bool = false,

        fn read(context: *anyopaque) void {
            const gate: *@This() = @ptrCast(@alignCast(context));
            gate.started.set(testing.io);
            gate.release.waitTimeout(testing.io, .{ .duration = .{
                .clock = .awake,
                .raw = .fromSeconds(5),
            } }) catch |err| switch (err) {
                error.Timeout => {
                    gate.timed_out.store(true, .release);
                    return;
                },
                error.Canceled => {
                    // The loop cancelled the slot before the pool's stop reached this task.
                    gate.held_until_stop = gate.job.cancelled.load(.acquire) and
                        std.mem.eql(u8, gate.job.session, "s1");
                },
            };
            snapshot_run(gate.job);
        }
    };
    var gate: Gate = .{ .job = &t.h.jobs[0] };
    // Before `t.destroy`: a failed check does not leave the task waiting.
    defer gate.release.set(testing.io);
    const first = try t.running_job(0, ref, "1");
    const second = try t.running_job(1, ref, "2");
    first.db_path = try t.h.gpa.dupeSentinel(u8, "missing", 0);
    first.db_path_set = true;
    second.db_path = try t.h.gpa.dupeSentinel(u8, "missing", 0);
    second.db_path_set = true;
    try t.pool.submit(.{
        .run = Gate.read,
        .context = &gate,
        .token = host.token(.snapshot_job, 0, 0, 0),
    });
    submit(&t.h, second);
    try gate.started.waitTimeout(testing.io, .{ .duration = .{
        .clock = .awake,
        .raw = .fromSeconds(5),
    } });
    // One reader owns its slot. The other waits in the single-thread pool.
    t.pool.mutex.lockUncancelable(testing.io);
    const running = t.pool.running;
    const queued = t.pool.jobs_count;
    t.pool.mutex.unlock(testing.io);
    try testing.expectEqual(1, running);
    try testing.expectEqual(1, queued);
    t.h.stopping = true;
    cancel_all(&t.h);
    for (t.h.jobs[0..2]) |*job| {
        try testing.expect(job.cancelled.load(.acquire));
        try testing.expectEqual(State.running, job.state);
        try testing.expectEqualStrings("s1", job.session);
    }
    // Both jobs were cancelled; draining their tokens cannot publish to the loop.
    try wait_all(&t.h);
    try testing.expect(!gate.timed_out.load(.acquire));
    try testing.expect(gate.held_until_stop);
    for (t.h.jobs) |job| try testing.expectEqual(State.free, job.state);
    try testing.expectEqual(0, t.pool.in_flight);
}

// no reference test: the fork cases in src/host/host_test.odin:504-514 lack a folder collision.
test "host work: a fork whose folder already exists fails and keeps the folder and its files" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    const t = try TestHost.create();
    defer t.destroy();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "parent.db", .data = "" });
    // Folders of other sessions: one with a file, one with its session.db.
    try tmp.dir.createDirPath(io, "f1");
    try tmp.dir.writeFile(io, .{ .sub_path = "f1/keep.txt", .data = "theirs" });
    try tmp.dir.createDirPath(io, "f2");
    try tmp.dir.writeFile(io, .{ .sub_path = "f2/session.db", .data = "theirs" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const from = try std.fs.path.joinZ(gpa, &.{ root, "parent.db" });
    defer gpa.free(from);
    const Case = struct { folder: []const u8, file: []const u8, err: ForkError };
    const cases = [_]Case{
        .{ .folder = "f1", .file = "f1/keep.txt", .err = error.FolderExists },
        .{ .folder = "f2", .file = "f2/session.db", .err = error.TargetExists },
    };
    t.h.stopping = true;
    for (cases) |case| {
        const dir = try std.fs.path.join(gpa, &.{ root, case.folder });
        defer gpa.free(dir);
        const to = try std.fs.path.joinZ(gpa, &.{ dir, "session.db" });
        defer gpa.free(to);
        const job = &t.h.forks[0];
        // `fork_done` frees `buffer`; the paths belong to the test.
        job.* = .{
            .state = .running,
            .gpa = gpa,
            .io = io,
            .buffer = try gpa.alloc(u8, 1),
            .session = case.folder,
            .dir = dir,
            .from = from,
            .to = to,
        };
        fork_run(job);
        try testing.expectEqual(ForkOutcome{ .failed = case.err }, job.outcome.?);
        fork_done(&t.h, 0);
        var buffer: [16]u8 = undefined;
        try testing.expectEqualStrings("theirs", try tmp.dir.readFile(io, case.file, &buffer));
    }
}

test "host work: the host's stop interrupts a SQL statement that already runs" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const t = try TestHost.create();
    defer t.destroy();
    const Query = struct {
        started: std.Io.Event = .unset,
        /// Set by the test after its checks: a statement that the stop missed ends all the same.
        release: std.atomic.Value(bool) = .init(false),
        failure: ?sqlite.Error = null,

        fn run(context: *anyopaque) void {
            const query: *@This() = @ptrCast(@alignCast(context));
            const interrupt: sqlite.Interrupt = .{ .io = testing.io, .flag = &query.release };
            var db = sqlite.Db.open(":memory:", .read_write_create) catch |err| {
                query.failure = err;
                return;
            };
            defer db.close();
            db.interrupt_with(&interrupt);
            // No end of its own: only an interrupt stops it.
            const sql = "WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM n) " ++
                "SELECT count(*) FROM n";
            var statement = db.prepare(sql) catch |err| {
                query.failure = err;
                return;
            };
            defer statement.finalize();
            query.started.set(testing.io);
            _ = statement.step() catch |err| {
                query.failure = err;
            };
        }
    };
    var query: Query = .{};
    // Before `t.destroy`: a failed check does not leave the statement running.
    defer query.release.store(true, .release);
    // A token kind that `on_pool` does not take.
    try t.pool.submit(.{
        .run = Query.run,
        .context = &query,
        .token = host.token(.stop, 0, 0, 0),
    });
    try query.started.waitTimeout(testing.io, .{ .duration = .{
        .clock = .awake,
        .raw = .fromSeconds(5),
    } });
    t.h.stopping = true;
    try wait_all(&t.h);
    try testing.expect(!query.release.load(.acquire));
    try testing.expectEqual(@as(?sqlite.Error, error.Interrupted), query.failure);
    try testing.expectEqual(0, t.pool.in_flight);
}

// no reference test: grep -Ei 'fork|interrupt' src/host/subscribe_work_test.odin.
// The reference fork runs inline in src/host/host.odin:438-466.
test "host work: a fork that the stop interrupted mid-statement leaves no session folder" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    const t = try TestHost.create();
    defer t.destroy();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // The folder and the part of session.db that the interrupted copy wrote.
    try tmp.dir.createDirPath(io, "f1");
    try tmp.dir.writeFile(io, .{ .sub_path = "f1/session.db", .data = "partial" });
    const real = try tmp.dir.realPathFileAlloc(io, "f1", gpa);
    defer gpa.free(real);
    // `fork_done` frees `buffer` as a plain slice.
    const dir = try gpa.dupe(u8, real);
    const job = &t.h.forks[0];
    // The fork made the folder before the stop interrupted it.
    job.* = .{
        .state = .running,
        .gpa = gpa,
        .io = io,
        .buffer = dir,
        .dir = dir,
        .session = "f1",
        .dir_made = true,
    };
    job.outcome = .{ .failed = error.Interrupted };
    t.h.stopping = true;
    fork_done(&t.h, 0);
    try testing.expectEqual(State.free, job.state);
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "f1", .{}));
}

test "host work: a full, auto or default subscribe publishes before ready; keeps the cursor" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    try expect_snapshot_before_ready(
        \\{"id":7,"method":"session/subscribe","params":{"session":"s1","snapshot":"full"}}
    );
    try expect_snapshot_before_ready(
        \\{"id":7,"method":"session/subscribe","params":{"session":"s1","snapshot":"auto"}}
    );
    try expect_snapshot_before_ready(
        \\{"id":7,"method":"session/subscribe","params":{"session":"s1"}}
    );
}

fn expect_snapshot_before_ready(request: []const u8) !void {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const t = try TestHost.create();
    defer t.destroy();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(root);
    try t.h.projects.append(gpa, .{ .id = try gpa.dupe(u8, "p"), .root = try gpa.dupe(u8, root) });
    const path = try session_module.db_path(gpa, root, "s1");
    defer gpa.free(path);
    try std.Io.Dir.cwd().createDirPath(testing.io, std.fs.path.dirname(path).?);
    var refusal: store.Refusal = .{};
    {
        var db = try store.open(.session, path, .read_write, &refusal);
        defer db.close();
        try db.exec("INSERT INTO meta (k,id,created,title) VALUES (0,'s1',1,'cold session');" ++
            "INSERT INTO event (type,at,data) VALUES ('turn.completed',1,'{}');");
    }
    const ref = try t.open_client(0);
    try t.open_runner(0, false);
    host.handle(&t.h, ref, request);
    try testing.expectEqual(State.running, t.h.jobs[0].state);
    var events: [8]host.Loop.Event = undefined;
    for (0..16) |_| {
        on_pool(&t.h);
        if (!t.h.jobs[0].pending) break;
        const got = try t.loop.wait(&events, 2 * std.time.ns_per_s);
        if (got.len == 0) return error.SnapshotTimeout;
    } else return error.SnapshotTimeout;
    const out = try t.wire(0);
    try testing.expect(has(out, "\"id\":7,\"result\":{\"last_seq\":1,\"snapshot\":"));
    try testing.expect(has(out, "cold session"));
    try t.runner_says(0, "{\"method\":\"runner/ready\"}\n");
    try t.clear(0);
    host.fan_out(&t.h, "s1", "duplicate", 1);
    host.fan_out(&t.h, "s1", "second", 2);
    host.fan_out(&t.h, "s1", "third", 3);
    try testing.expectEqualStrings("second\nthird\n", try t.wire(0));
}

test "host work: a new subscribe replaces the pending one; it waits for runner/ready and takes the runner's cursor; the runner's end fails it" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const t = try TestHost.create();
    defer t.destroy();
    try t.h.projects.append(gpa, .{
        .id = try gpa.dupe(u8, "p_1"),
        .root = try gpa.dupe(u8, "unused"),
    });
    const ref = try t.open_client(0);
    const old = try t.running_job(0, ref, "\"request\\u0020A\"");
    try t.open_runner(0, false);
    var buffer: [2]Member = undefined;
    const replay = try members_module.members("{\"after_seq\":3}", &buffer);
    subscribe(&t.h, ref, "s1", "\"replacement\"", replay, null);
    try testing.expect(!old.pending);
    try testing.expect(old.cancelled.load(.acquire));
    try testing.expect(has(try t.wire(0), "\"id\":\"request\\u0020A\",\"error\""));
    const job = &t.h.jobs[1];
    try testing.expectEqual(State.waiting_ready, job.state);
    try testing.expectEqualStrings("\"replacement\"", job.id);
    t.runner_list[0].observed = 4;
    t.runner_list[0].ready = true;
    on_runner_ready(&t.h, 0);
    try testing.expectEqual(State.running, job.state);
    try testing.expectEqual(4, job.observed);
    try testing.expect(job.ready);
    snapshot_invalidate(&t.h, "s1", "the session runner exited");
    try testing.expect(has(try t.wire(0), "\"id\":\"replacement\",\"error\":{\"code\":-32603"));
}

/// Runs the pool's done jobs until the model catalog read ends.
fn finish_catalog(t: *TestHost) !void {
    var events: [8]host.Loop.Event = undefined;
    for (0..32) |_| {
        on_pool(&t.h);
        if (t.h.catalog_job == null) return;
        _ = try t.loop.wait(&events, 2 * std.time.ns_per_s);
    }
    return error.CatalogTimeout;
}

test "host model catalog: a runnerless session list, joined reads, a change and the TTL" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const t = try TestHost.create();
    defer t.destroy();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try t.h.projects.append(gpa, .{ .id = try gpa.dupe(u8, "p"), .root = try gpa.dupe(u8, root) });
    const path = try session_module.db_path(gpa, root, "s1");
    defer gpa.free(path);
    var writer = try session_module.Writer.open(gpa, io, path, "s1", 1);
    writer.close();
    const ref = try t.open_client(0);

    // A session list with no runner reads the project list on the pool; no runner starts.
    host.handle(&t.h, ref, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"model/list\"," ++
        "\"params\":{\"session\":\"s1\"}}");
    try testing.expect(t.h.catalog_job != null);
    for (t.runner_list) |entry| try testing.expectEqual(runners.State.free, entry.state);
    // A project list of the same project joins the read.
    host.handle(&t.h, ref, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"model/list\"," ++
        "\"params\":{\"session\":\"\",\"project\":\"p\"}}");
    try testing.expectEqual(1, t.h.catalog_job.?.waiters.items.len);
    try finish_catalog(t);
    var out = try t.wire(0);
    try testing.expect(has(out, "\"id\":1,\"result\":{"));
    try testing.expect(has(out, "\"id\":2,\"result\":{"));
    try testing.expectEqual(1, t.h.catalog_cache.items.len);

    // The kept list answers at once, also while the session's runner starts.
    try t.clear(0);
    host.handle(&t.h, ref, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"model/list\"," ++
        "\"params\":{\"session\":\"s1\"}}");
    try testing.expect(t.h.catalog_job == null);
    try testing.expect(has(try t.wire(0), "\"id\":3,\"result\":{"));
    t.runner_list[0] = .{ .state = .launching, .session = &t.session_names[0], .project = 0 };
    try t.clear(0);
    host.handle(&t.h, ref, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"model/list\"," ++
        "\"params\":{\"session\":\"s1\"}}");
    try testing.expectEqual(0, t.runner_list[0].backlog.items.len);
    try testing.expect(has(try t.wire(0), "\"id\":4,\"result\":{"));
    t.runner_list[0] = .{};

    // A settings change drops the kept list.
    try testing.expect(host.model_catalog.changes_models(.@"x-ymir/providers/key"));
    try testing.expect(!host.model_catalog.changes_models(.@"turn/start"));
    host.handle(&t.h, ref, "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"settings/write\"," ++
        "\"params\":{\"session\":\"s9\",\"key\":\"mode\",\"value\":\"auto\"}}");
    try testing.expectEqual(0, t.h.catalog_cache.items.len);

    // A kept list older than the TTL is read again.
    try host.model_catalog.remember(&t.h, 0, "{\"models\":[]}");
    try testing.expect(host.model_catalog.serve_cached(&t.h, ref, "6", 0));
    t.clock.advance_ns(host.model_catalog.CACHE_TTL_NS);
    try testing.expect(!host.model_catalog.serve_cached(&t.h, ref, "7", 0));
    try t.clear(0);
    host.handle(&t.h, ref, "{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"model/list\"," ++
        "\"params\":{\"session\":\"s1\"}}");
    try testing.expect(t.h.catalog_job != null);
    try finish_catalog(t);
    out = try t.wire(0);
    try testing.expect(has(out, "\"id\":8,\"result\":{"));
}
