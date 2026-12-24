//! The host side of the session runners: one runner per active session, on one end of a
//! socket pair. The host forwards client requests under ids of its own, routes the replies
//! back, fans the runner's events out raw, and passes the runner's requests (asks) to the
//! drive clients of its session: the first answer wins, a later one gets conflict.
//!
//! Life cycle: started -> (backlog until runner/ready) -> ready -> gone. A runner that is not
//! ready after the ready timeout is killed. A ready runner idle for the idle limit is ended.
//! When the socket ends the runner is gone: its waiting requests fail, its subscribers get
//! `status.updated` (with `x-ymir/exit` when it ended by itself) and its process is reaped,
//! killed with its group after the reap grace.

const std = @import("std");
const paths = @import("../platform/paths.zig");
const builtin = @import("builtin");
const c = std.c;
const host = @import("host.zig");
const Host = host.Host;
const Ref = host.Ref;
const Fd = host.Fd;
const Member = host.Member;
const EventType = @import("../wire/protocol.zig").EventType;
const members_module = host.members_module;
const frame = host.frame;
const process = host.process;
const work = @import("work.zig");
const oracle_seed = @import("../runner/oracle_seed.zig");
const HostNote = @import("../runner/runner.zig").HostNote;
const protocol = @import("../wire/protocol.zig");
const codec = @import("../wire/codec.zig");
const records = @import("records.zig");
const session_module = host.session_module;
const transport = host.transport;
const fd_module = host.fd_module;
const TimerId = @import("../loop/timers.zig").TimerId;

pub const READY_TIMEOUT_NS: u64 = 60 * std.time.ns_per_s;
pub const IDLE_EXIT_NS: u64 = 10 * std.time.ns_per_min;
pub const REAP_GRACE_NS: u64 = 5 * std.time.ns_per_s;
/// How long a gone runner's exit may take to arrive before its status goes out without it.
pub const EXIT_WAIT_NS: u64 = 200 * std.time.ns_per_ms;
/// Client messages kept while a runner starts; past it a request gets overloaded.
pub const BACKLOG_MAX: u32 = 1024;
pub const BACKLOG_BYTES_MAX: u32 = 2 * frame.OUTPUT_BYTES_MAX;
/// Bytes queued for one runner; past it a request gets overloaded.
pub const RUNNER_OUT_BYTES: u32 = 2 * frame.OUTPUT_BYTES_MAX;

const READS_PER_EVENT = 16;
const WRITES_PER_FLUSH = 64;

pub const PART_READY: u4 = 0;
pub const PART_EXIT_WAIT: u4 = 1;
pub const PART_REAP: u4 = 2;

pub const State = enum { free, launching, live, ending };

pub const Backlog = struct { client: Ref, line: []u8 };

pub const Runner = struct {
    state: State = .free,
    gen: u32 = 0,
    fd: Fd = host.FD_NONE,
    stream: transport.Stream = if (transport.is_windows) .{} else {},
    session: []u8 = &.{},
    project: u32 = 0,
    reader: frame.LineReader = undefined,
    outbox: frame.Outbox = undefined,
    write_watched: bool = false,
    ready: bool = false,
    /// A new session has no history DB until its first runner initializes it.
    creates_db: bool = false,
    /// The greatest durable seq received; fences deltas a snapshot covered.
    observed: i64 = 0,
    /// The last seq written to the session's index row.
    indexed_seq: i64 = 0,
    /// A turn.started came and its turn.completed not yet: the listed status is `running`.
    turn_open: bool = false,
    /// The count of its last inbox.updated: the mail it holds for the user; null: it told none.
    held_mail: ?u32 = null,
    command_active: bool = false,
    /// The runner reads `before` of `turn/start`. A runner that is older than the host ignores it.
    queue_update: bool = false,
    started_ns: u64 = 0,
    /// The last request or answer sent to it.
    active_ns: u64 = 0,
    /// The host's session/update of the title of session/create or session/fork went out,
    /// and no session.updated with a title came back yet (session_index.title_lost).
    title_pending: bool = false,
    /// runner/failed's message: why it ends instead of becoming ready.
    failed: []u8 = &.{},
    backlog: std.ArrayList(Backlog) = .empty,
    backlog_bytes: u32 = 0,
    record: ?records.groups.Record = null,
    launch: ?Launch = null,
    has_process: bool = false,
    child: process.Child = undefined,
    ready_timer: ?TimerId = null,
    exit_timer: ?TimerId = null,
    reap_timer: ?TimerId = null,
    /// A gone runner's status line waits for its exit: the why text.
    pending_why: []u8 = &.{},
    /// The newest oracle generation that this main session asked for, and the newest one
    /// that its end cancelled: an ask at or below either is dropped.
    oracle_asked: u32 = 0,
    oracle_cancelled: u32 = 0,
    /// The capture of the asked generation while it is current: the path of its seed file,
    /// the one seed that session/fork side oracle takes, and its row in main's history (0: no
    /// current capture).
    oracle_seed: [oracle_seed.SEED_PATH_BYTES_MAX]u8 = undefined,
    oracle_seed_len: u16 = 0,
    oracle_row: i64 = 0,
    /// The oracle session whose runner the host started for this main, and its generation:
    /// the end of that generation stops it.
    oracle_session: [18]u8 = undefined,
    oracle_session_len: u8 = 0,
    oracle_generation: u32 = 0,
};

pub fn runner_of(h: *Host, session: []const u8) ?u32 {
    for (h.runners, 0..) |*entry, slot| {
        if (entry.state == .live and std.mem.eql(u8, entry.session, session)) return @intCast(slot);
    }
    return null;
}

/// The mail that the ready runner of `session` holds for the user; null: it has none. Unread mail
/// that a runner does not hold goes to its next model call.
pub fn held_mail_of(h: *Host, session: []const u8) ?u32 {
    const entry = &h.runners[runner_of(h, session) orelse return null];
    return if (entry.ready) entry.held_mail orelse 0 else null;
}

pub fn runner_ref(h: *Host, slot: u32) Ref {
    return .{ .slot = slot, .gen = h.runners[slot].gen };
}

pub fn live_runner(h: *Host, ref: Ref) ?*Runner {
    if (ref.slot >= h.runners.len) return null;
    const entry = &h.runners[ref.slot];
    if (entry.state != .live or entry.gen != ref.gen) return null;
    return entry;
}

/// The runner of `session` in project `index`: the live one, else a new one. Null: it did not
/// start. `cwd`: a new session's working folder.
pub fn runner_for(
    h: *Host,
    index: u32,
    session: []const u8,
    cwd: []const u8,
    after: AfterLaunch,
) ?u32 {
    if (runner_of(h, session)) |slot| return slot;
    return start_session(h, index, session, cwd, after);
}

pub const START_FAILED = "the session runner did not start";

pub const AfterLaunch = union(enum) {
    request,
    create: Create,
    fork: u32,

    pub const Create = struct {
        client: Ref,
        id: []const u8,
        title: []const u8,
    };
};

/// The pool task owns `result` until take_done. It has no host, slot or loop pointer.
const Launch = struct {
    memory: std.heap.ArenaAllocator,
    io: std.Io,
    starter: host.Starter,
    request: host.StartRequest,
    after: AfterLaunch,
    open_project: bool = false,
    result: Result = .{},

    const Result = struct {
        db: ?@import("../subagent/db.zig").Db = null,
        child: ?host.Started = null,
    };

    fn run(context: *anyopaque) void {
        const job: *Launch = @ptrCast(@alignCast(context));
        const db = if (job.open_project)
            host.subagents.open_project_db(job.request.gpa, job.io, job.request.root, true)
        else
            null;
        job.result = .{
            .db = db,
            .child = job.starter.vtable.start(job.starter.context, job.request),
        };
    }
};

pub fn launching(h: *const Host, session: []const u8) ?u32 {
    for (h.runners, 0..) |*entry, slot| {
        if (entry.state != .launching) continue;
        if (std.mem.eql(u8, entry.session, session)) return @intCast(slot);
    }
    return null;
}

/// The fork's new store can be found by a reader between its write and its completion.
/// If that reader already queued a launch, finish the fork on that launch as well.
pub fn join_fork_launch(h: *Host, slot: u32, fork: u32) void {
    const entry = &h.runners[slot];
    std.debug.assert(entry.state == .launching);
    const job = &entry.launch.?;
    std.debug.assert(job.after == .request);
    // The pool task neither reads nor writes the continuation.
    job.after = .{ .fork = fork };
}

/// Reserves a session slot and queues one launch. The existing runner slots bound the queue.
pub fn start_session(
    h: *Host,
    index: u32,
    session: []const u8,
    cwd: []const u8,
    after: AfterLaunch,
) ?u32 {
    if (h.stopping) return null;
    const slot = for (h.runners, 0..) |*entry, position| {
        if (entry.state == .free) break @as(u32, @intCast(position));
    } else return null;
    const entry = &h.runners[slot];
    const session_copy = h.gpa.dupe(u8, session) catch return null;
    const reader = frame.LineReader.init(h.gpa, frame.MESSAGE_BYTES_MAX) catch {
        h.gpa.free(session_copy);
        return null;
    };
    const job = make_launch(h, index, session, cwd, after) catch {
        var unused = reader;
        unused.deinit(h.gpa);
        h.gpa.free(session_copy);
        return null;
    };
    entry.* = .{
        .state = .launching,
        .creates_db = after == .create,
        .gen = host.next_gen(entry.gen),
        .project = index,
        .session = session_copy,
        .reader = reader,
        .launch = job,
    };
    h.launch_queue.pushBack(h.gpa, slot) catch {
        var memory = job.memory;
        memory.deinit();
        drop_launch_slot(h, slot);
        return null;
    };
    return slot;
}

/// Release the last reservation before it has a backlog or enters the pool.
pub fn cancel_last_reservation(h: *Host, slot: u32) void {
    const entry = &h.runners[slot];
    std.debug.assert(entry.state == .launching);
    std.debug.assert(entry.backlog.items.len == 0);
    const queued = h.launch_queue.popBack();
    std.debug.assert(queued == slot);
    entry.launch.?.memory.deinit();
    drop_launch_slot(h, slot);
}

fn make_launch(
    h: *Host,
    index: u32,
    session: []const u8,
    cwd: []const u8,
    after: AfterLaunch,
) error{OutOfMemory}!Launch {
    const gpa = std.heap.smp_allocator;
    var memory: std.heap.ArenaAllocator = .init(gpa);
    errdefer memory.deinit();
    const arena = memory.allocator();
    const request: host.StartRequest = .{
        .gpa = gpa,
        .io = h.io,
        .root = try arena.dupe(u8, h.projects.items[index].root),
        .session = try arena.dupe(u8, session),
        .cwd = try arena.dupe(u8, cwd),
    };
    var continuation = after;
    if (continuation == .create) {
        continuation.create.id = try arena.dupe(u8, after.create.id);
        continuation.create.title = try arena.dupe(u8, after.create.title);
    }
    return .{
        .memory = memory,
        .io = h.io,
        .starter = h.config.starter,
        .request = request,
        .after = continuation,
    };
}

/// At most one launch runs at a time. The next launch sees the scheduler installed by
/// the previous one, so two session starts do not open the same project store in parallel.
pub fn submit_launches(h: *Host) void {
    if (h.launch_active) return;
    for (0..h.runners.len) |_| {
        const slot = h.launch_queue.popFront() orelse return;
        const entry = &h.runners[slot];
        std.debug.assert(entry.state == .launching);
        const job = &entry.launch.?;
        if (launch_allowed(h, job.after)) {
            job.open_project = entry.project < h.subagents.len and !h.subagents[entry.project].open;
            h.pool.submit(.{
                .run = Launch.run,
                .context = job,
                .token = host.token(.runner_launch, slot, entry.gen, 0),
                .class = .launch,
            }) catch {
                finish_launch(h, slot);
                continue;
            };
            h.launch_active = true;
            return;
        }
        finish_launch(h, slot);
    }
}

pub fn launch_done(h: *Host, slot: u32, gen: u32) void {
    std.debug.assert(h.launch_active);
    std.debug.assert(h.runners[slot].gen == gen);
    finish_launch(h, slot);
    h.launch_active = false;
    submit_launches(h);
}

fn finish_launch(h: *Host, slot: u32) void {
    const entry = &h.runners[slot];
    var job = entry.launch.?;
    entry.launch = null;
    defer job.memory.deinit();
    var backlog = take_backlog(entry);
    defer {
        for (backlog.items) |item| h.gpa.free(item.line);
        backlog.deinit(h.gpa);
    }
    if (job.result.db) |db| {
        if (h.stopping) {
            var unused = db;
            unused.close();
        } else {
            _ = host.subagents.attach(h, entry.project, .create, db);
        }
    }
    const started = if (job.result.child) |child| started: {
        if (launch_allowed(h, job.after)) break :started publish_launch(h, slot, child);
        discard_launch(h, slot, child);
        break :started false;
    } else false;
    if (entry.state == .launching) drop_launch_slot(h, slot);
    switch (job.after) {
        .request => {},
        .create => |create| if (!h.stopping) host.finish_create(
            h,
            create,
            if (started) slot else null,
        ),
        .fork => |fork| work.fork_launched(h, fork, if (started) slot else null),
    }
    if (h.stopping) return;
    for (backlog.items) |item| {
        if (h.client(item.client) == null) continue;
        if (started) {
            host.handle(h, item.client, item.line);
        } else {
            host.handle_after_failed_launch(h, item.client, item.line);
        }
    }
}

fn launch_allowed(h: *Host, after: AfterLaunch) bool {
    if (h.stopping) return false;
    return switch (after) {
        .request, .create => true,
        .fork => |fork| work.fork_launch_allowed(h, fork),
    };
}

fn drop_launch_slot(h: *Host, slot: u32) void {
    const entry = &h.runners[slot];
    std.debug.assert(entry.state == .launching);
    entry.reader.deinit(h.gpa);
    h.gpa.free(entry.session);
    entry.* = .{ .gen = entry.gen };
}

fn discard_launch(h: *Host, slot: u32, started: host.Started) void {
    if (transport.is_windows) {
        const entry = &h.runners[slot];
        const key = host.token(.runner_child, slot, entry.gen, 0);
        process.Child.discard_redirected(h.gpa, h.loop, key, started);
        return;
    }
    fd_module.close(started.fd);
    if (started.pid) |pid| {
        const entry = &h.runners[slot];
        entry.child.adopt_stdio(h.gpa, h.loop, host.token(.runner_child, slot, entry.gen, 0), pid);
        entry.child.deinit();
    }
}

fn publish_launch(h: *Host, slot: u32, started: host.Started) bool {
    const entry = &h.runners[slot];
    const gen = entry.gen;
    if (transport.is_windows) {
        if (!attach_redirected(h, slot, started)) return false;
    } else {
        h.loop.watch_fd(started.fd, .{ .read = true }, host.token(.runner_fd, slot, gen, 0)) catch {
            discard_launch(h, slot, started);
            return false;
        };
        if (started.pid) |pid| {
            entry.child.adopt_stdio(h.gpa, h.loop, host.token(.runner_child, slot, gen, 0), pid);
            if (entry.child.end != null) {
                entry.child.deinit();
                h.loop.unwatch_fd(started.fd) catch |err| std.log.warn(
                    "host: a runner unwatch failed: {t}",
                    .{err},
                );
                fd_module.close(started.fd);
                return false;
            }
            entry.has_process = true;
            if (h.config.records_dir.len != 0) {
                entry.record = records.groups.session(
                    h.io,
                    h.config.records_dir,
                    @intCast(pid),
                ) catch null;
            }
        }
        entry.fd = started.fd;
    }
    const now = h.loop.now_ns();
    entry.state = .live;
    entry.outbox = .init(RUNNER_OUT_BYTES);
    entry.started_ns = now;
    entry.active_ns = now;
    entry.ready_timer = timer_or_null(
        h,
        h.config.ready_timeout_ns,
        host.token(.runner_timer, slot, gen, PART_READY),
    );
    work.snapshot_started(h, slot);
    return true;
}

fn attach_redirected(h: *Host, slot: u32, started: host.Started) bool {
    const entry = &h.runners[slot];
    const key = host.token(.runner_fd, slot, entry.gen, 0);
    const space = entry.reader.writable(h.gpa) catch {
        discard_launch(h, slot, started);
        return false;
    };
    entry.stream.open(h.loop, started.output, started.input, key, .associate) catch {
        discard_launch(h, slot, started);
        return false;
    };
    const child_key = host.token(.runner_child, slot, entry.gen, 0);
    entry.child.adopt_redirected(h.gpa, h.loop, child_key, started);
    if (entry.child.end != null) {
        entry.stream.close();
        entry.child.deinit();
        return false;
    }
    entry.stream.read(space) catch {
        entry.stream.close();
        entry.child.deinit();
        return false;
    };
    entry.has_process = true;
    return true;
}

pub fn on_fd(h: *Host, slot: u32, gen: u32, ev: host.Event) void {
    if (slot >= h.runners.len) return;
    const entry = &h.runners[slot];
    if (entry.state != .live or entry.gen != gen) return;
    if (transport.is_windows) {
        if (ev.kind == .completion) completion(h, slot, ev);
        return;
    }
    switch (ev.kind) {
        .readable => readable(h, slot),
        .writable => flush(h, slot),
        else => {},
    }
}

fn completion(h: *Host, slot: u32, ev: host.Event) void {
    const entry = &h.runners[slot];
    if (entry.stream.read_op.finish(ev)) {
        if (ev.status != 0 or ev.bytes == 0)
            return gone(h, slot, "the session runner exited", true);
        if (!runner_bytes(h, slot, ev.bytes)) return;
        const space = entry.reader.writable(h.gpa) catch {
            gone(h, slot, "the host is out of memory", true);
            return;
        };
        entry.stream.read(space) catch return gone(h, slot, "the session runner exited", true);
    } else if (entry.stream.write_op.finish(ev)) {
        if (ev.status != 0 or ev.bytes == 0) {
            entry.stream.close_write();
            return;
        }
        entry.outbox.consume(ev.bytes);
    }
    flush(h, slot);
}

fn readable(h: *Host, slot: u32) void {
    var reads: u32 = 0;
    while (reads < READS_PER_EVENT) : (reads += 1) {
        const entry = &h.runners[slot];
        const space = entry.reader.writable(h.gpa) catch {
            gone(h, slot, "the host is out of memory", true);
            return;
        };
        const count = c.read(entry.fd, space.ptr, space.len);
        if (count < 0) {
            switch (c.errno(count)) {
                .AGAIN => break,
                .INTR => continue,
                else => {
                    gone(h, slot, "the session runner exited", true);
                    return;
                },
            }
        }
        if (count == 0) {
            gone(h, slot, "the session runner exited", true);
            return;
        }
        if (!runner_bytes(h, slot, @intCast(count))) return;
    }
    flush(h, slot);
}

fn runner_bytes(h: *Host, slot: u32, count: u32) bool {
    const ref = runner_ref(h, slot);
    h.runners[slot].reader.commit(count);
    var lines: u32 = 0;
    while (lines <= frame.MESSAGE_BYTES_MAX) : (lines += 1) {
        const next = h.runners[slot].reader.next();
        switch (next.status) {
            .more => break,
            // The runner is trusted; an oversized line is dropped.
            .too_long => continue,
            .line => {
                runner_line(h, slot, next.line);
                // The line may have ended the runner: its buffers are gone.
                if (live_runner(h, ref) == null) return false;
            },
        }
    }
    return true;
}

/// Sends what the runner's outbox holds; the rest waits for writable.
pub fn flush(h: *Host, slot: u32) void {
    const entry = &h.runners[slot];
    if (entry.state != .live) return;
    if (transport.is_windows) {
        if (entry.stream.write_op.pending or entry.stream.write_pipe == null) return;
        const pending = entry.outbox.pending();
        if (pending.len > 0) entry.stream.write(pending) catch entry.stream.close_write();
        return;
    }
    var writes: u32 = 0;
    while (entry.outbox.pending_bytes() > 0 and writes < WRITES_PER_FLUSH) : (writes += 1) {
        const pending = entry.outbox.pending();
        const count = c.write(entry.fd, pending.ptr, pending.len);
        if (count < 0) {
            switch (c.errno(count)) {
                .AGAIN => break,
                .INTR => continue,
                // The read side sees the end too; one report.
                else => return,
            }
        }
        entry.outbox.consume(@intCast(count));
    }
    const want_write = entry.outbox.pending_bytes() > 0;
    if (want_write != entry.write_watched) {
        h.loop.watch_fd(
            entry.fd,
            .{ .read = true, .write = want_write },
            host.token(.runner_fd, slot, entry.gen, 0),
        ) catch return;
        entry.write_watched = want_write;
    }
}

/// Queues one line for the runner. False: its queue is full.
fn send(h: *Host, slot: u32, line: []const u8) bool {
    const entry = &h.runners[slot];
    entry.active_ns = h.loop.now_ns();
    entry.outbox.push(h.gpa, line) catch |err| switch (err) {
        error.MessageTooLarge, error.OutputFull, error.OutOfMemory => return false,
    };
    flush(h, slot);
    return true;
}

/// The notifications a runner sends to the host.
const RunnerNote = enum {
    @"runner/ready",
    @"runner/failed",
    @"runner/commands",
    @"runner/oracle",
    event,
};

comptime {
    std.debug.assert(std.mem.eql(
        u8,
        @tagName(RunnerNote.@"runner/oracle"),
        oracle_seed.NOTE_METHOD,
    ));
}

/// One line of the runner: an event, runner/ready, runner/failed, a reply to a forwarded
/// request, or a request for the clients.
fn runner_line(h: *Host, slot: u32, line: []const u8) void {
    const entry = &h.runners[slot];
    if (std.mem.startsWith(u8, line, host.EVENT_PREFIX)) {
        const kind = event_line_type(h, line);
        if (kind == .@"request.resolved") ask_resolved(h, entry.session, line);
        if (kind == .@"x-ymir/oracle") oracle_event(h, slot, line);
        const seq = event_seq(line[host.EVENT_PREFIX.len..]);
        if (seq) |durable| entry.observed = @max(entry.observed, durable);
        host.fan_out(h, entry.session, line, seq);
        if (kind) |known| host.session_index.on_event(h, slot, known, line);
        return;
    }
    _ = h.arena.reset(.retain_capacity);
    var list_buffer: [host.MEMBERS_MAX]Member = undefined;
    const list = members_module.members(line, &list_buffer) catch return;
    const method = host.string_member(h, list, "method") orelse {
        const n = host.int_member(list, "id") orelse return;
        if (n < 0) return;
        reply_call(h, slot, @intCast(n), list);
        return;
    };
    var params_buffer: [host.MEMBERS_MAX]Member = undefined;
    const note = std.meta.stringToEnum(RunnerNote, method) orelse {
        // Not a runner note: a request for the clients.
        const id_member = members_module.find(list, "id") orelse return;
        const params = members_module.find(list, "params");
        ask(h, slot, id_member.value, method, if (params) |found| found.value else "null");
        return;
    };
    switch (note) {
        .@"runner/ready" => {
            if (entry.ready) return;
            const params = host.object_members(list, "params", &params_buffer);
            const queue_update = members_module.find(params, "queue_update");
            entry.queue_update = queue_update != null and queue_update.?.kind == .true;
            runner_ready(h, slot);
        },
        .@"runner/commands" => {
            const params = host.object_members(list, "params", &params_buffer);
            const bit = members_module.find(params, "active") orelse return;
            entry.command_active = bit.kind == .true;
        },
        .@"runner/failed" => {
            if (entry.ready) return;
            // The open failed (another process writes the session): the waiting requests and
            // the subscribers get this message when the runner ends.
            const params = host.object_members(list, "params", &params_buffer);
            if (host.string_member(h, params, "message")) |message| {
                if (entry.failed.len == 0) entry.failed = h.gpa.dupe(u8, message) catch &.{};
            }
        },
        .@"runner/oracle" => {
            oracle_note(h, slot, host.object_members(list, "params", &params_buffer));
        },
        .event => {
            const params = host.object_members(list, "params", &params_buffer);
            // A negative seq is no seq: the event is not durable.
            const seq: ?i64 = if (host.int_member(params, "seq")) |n| (if (n >= 0)
                n
            else
                null) else null;
            const kind = event_type(h, params);
            if (kind == .@"request.resolved") ask_resolved(h, entry.session, line);
            if (kind == .@"x-ymir/oracle") oracle_event(h, slot, line);
            if (seq) |durable| entry.observed = @max(entry.observed, durable);
            host.fan_out(h, entry.session, line, seq);
            if (kind) |known| host.session_index.on_event(h, slot, known, line);
        },
    }
}

/// `runner/oracle {seed, generation, row}` of a main session (runner `slot`): the capture of
/// an ask of a new generation is the current one, which the app forks with session/fork side
/// oracle. It replaces the capture of an older ask. An ask at or below an earlier ask or end
/// is dropped.
fn oracle_note(h: *Host, slot: u32, params: []const Member) void {
    const seed = host.string_member(h, params, "seed") orelse return;
    if (seed.len == 0 or seed.len > oracle_seed.SEED_PATH_BYTES_MAX) return;
    const generation_value = host.int_member(params, "generation") orelse return;
    if (generation_value < 1 or generation_value > std.math.maxInt(u32)) return;
    const generation: u32 = @intCast(generation_value);
    const row = host.int_member(params, "row") orelse return;
    if (row < 1) return;
    const entry = &h.runners[slot];
    if (generation <= entry.oracle_asked or generation <= entry.oracle_cancelled) return;
    entry.oracle_asked = generation;
    @memcpy(entry.oracle_seed[0..seed.len], seed);
    entry.oracle_seed_len = @intCast(seed.len);
    entry.oracle_row = row;
}

/// `x-ymir/oracle` of a main session (runner `slot`): an end cancels its generation and stops
/// its oracle. An ask (`end: false`) changes nothing here: its capture came in the note before
/// it. The clients get the event.
fn oracle_event(h: *Host, slot: u32, line: []const u8) void {
    var list_buffer: [host.MEMBERS_MAX]Member = undefined;
    const list = members_module.members(line, &list_buffer) catch return;
    var params_buffer: [host.MEMBERS_MAX]Member = undefined;
    const params = host.object_members(list, "params", &params_buffer);
    var data_buffer: [host.MEMBERS_MAX]Member = undefined;
    const data = host.object_members(params, "data", &data_buffer);
    const end = members_module.find(data, "end") orelse return;
    if (end.kind != .true) return;
    const generation_value = host.int_member(data, "generation") orelse return;
    if (generation_value < 1 or generation_value > std.math.maxInt(u32)) return;
    const generation: u32 = @intCast(generation_value);
    const entry = &h.runners[slot];
    entry.oracle_cancelled = @max(entry.oracle_cancelled, generation);
    if (entry.oracle_asked <= entry.oracle_cancelled) entry.oracle_row = 0;
    // Main's runner gave the unanswered calls back before this event: the oracle stops now,
    // not at the idle check.
    if (entry.oracle_session_len == 0 or entry.oracle_generation > generation) return;
    const oracle = entry.oracle_session[0..entry.oracle_session_len];
    entry.oracle_session_len = 0;
    if (runner_of(h, oracle)) |oracle_slot| gone(h, oracle_slot, "the oracle ended", false);
}

/// The capture of `seed` when it is main's current one: main's runner is live, its last ask
/// named `seed`, no end cancelled it and no oracle of it started. Null: the fork gets
/// `invalid_params`.
pub fn oracle_capture(h: *Host, main: []const u8, seed: []const u8) ?oracle_seed.Capture {
    const slot = runner_of(h, main) orelse return null;
    const entry = &h.runners[slot];
    if (entry.oracle_row == 0 or
        !std.mem.eql(u8, entry.oracle_seed[0..entry.oracle_seed_len], seed)) return null;
    if (!oracle_wanted(h, main, entry.oracle_asked)) return null;
    return .{ .generation = entry.oracle_asked, .row = entry.oracle_row };
}

/// The oracle fork of `generation` may start: main's runner is live, `generation` is its
/// newest ask, no end cancelled it while the fork was written and no oracle of it started.
pub fn oracle_wanted(h: *Host, main: []const u8, generation: u32) bool {
    const slot = runner_of(h, main) orelse return false;
    const entry = &h.runners[slot];
    if (generation != entry.oracle_asked or generation <= entry.oracle_cancelled) return false;
    return entry.oracle_session_len == 0 or entry.oracle_generation < generation;
}

/// The runner of oracle `oracle` (generation `generation`) of main session `main` started.
pub fn oracle_started(h: *Host, main: []const u8, oracle: []const u8, generation: u32) void {
    const slot = runner_of(h, main) orelse return;
    const entry = &h.runners[slot];
    if (oracle.len > entry.oracle_session.len) return;
    @memcpy(entry.oracle_session[0..oracle.len], oracle);
    entry.oracle_session_len = @intCast(oracle.len);
    entry.oracle_generation = generation;
}

/// The type of an event's params; null: no type, or one the protocol does not know.
fn event_type(h: *Host, params: []const Member) ?EventType {
    const kind = host.string_member(h, params, "type") orelse return null;
    return std.meta.stringToEnum(EventType, kind);
}

/// The type of an event line; null when the line does not parse. The text lives in the host
/// arena, which this resets.
fn event_line_type(h: *Host, line: []const u8) ?EventType {
    _ = h.arena.reset(.retain_capacity);
    var list_buffer: [host.MEMBERS_MAX]Member = undefined;
    const list = members_module.members(line, &list_buffer) catch return null;
    var params_buffer: [host.MEMBERS_MAX]Member = undefined;
    return event_type(h, host.object_members(list, "params", &params_buffer));
}

/// The seq at the start of an event's params; null for a non-durable event.
pub fn event_seq(params: []const u8) ?i64 {
    const key = "{\"seq\":";
    if (!std.mem.startsWith(u8, params, key)) return null;
    const rest = params[key.len..];
    var end: usize = 0;
    while (end < rest.len and end < 20 and rest[end] >= '0' and rest[end] <= '9') end += 1;
    if (end == 0) return null;
    return std.fmt.parseInt(i64, rest[0..end], 10) catch |err| switch (err) {
        // Over the greatest i64: no seq a session writes, so not durable.
        error.Overflow => null,
        // Only digits were taken.
        error.InvalidCharacter => unreachable,
    };
}

fn runner_ready(h: *Host, slot: u32) void {
    const entry = &h.runners[slot];
    entry.ready = true;
    cancel_timer(h, &entry.ready_timer);
    work.on_runner_ready(h, slot);
    var backlog = take_backlog(entry);
    defer backlog.deinit(h.gpa);
    for (backlog.items) |item| {
        defer h.gpa.free(item.line);
        if (h.client(item.client) != null) host.handle(h, item.client, item.line);
    }
}

fn take_backlog(entry: *Runner) std.ArrayList(Backlog) {
    const backlog = entry.backlog;
    entry.backlog = .empty;
    entry.backlog_bytes = 0;
    return backlog;
}

/// Keeps a client message until the runner starts or is ready.
pub fn backlog_add(h: *Host, slot: u32, ref: Ref, line: []const u8) void {
    const entry = &h.runners[slot];
    if (entry.backlog.items.len >= BACKLOG_MAX or
        entry.backlog_bytes + line.len > BACKLOG_BYTES_MAX)
    {
        reply_overloaded_line(h, ref, line, "the session runner is starting; try again");
        return;
    }
    const added_bytes: u32 = @intCast(line.len);
    const copy = h.gpa.dupe(u8, line) catch return;
    entry.backlog.append(h.gpa, .{ .client = ref, .line = copy }) catch {
        h.gpa.free(copy);
        return;
    };
    entry.backlog_bytes += added_bytes;
}

fn reply_overloaded_line(h: *Host, ref: Ref, line: []const u8, message: []const u8) void {
    var list_buffer: [host.MEMBERS_MAX]Member = undefined;
    const list = members_module.members(line, &list_buffer) catch return;
    const id = members_module.find(list, "id") orelse return;
    host.reply_overloaded(h, ref, id.value, message);
}

/// The author of a client's request as a JSON object: the runner trusts it, so the host sets it.
fn write_tail(h: *Host, w: *std.Io.Writer, level: host.Level) std.Io.Writer.Error!void {
    try w.writeAll("\"author\":");
    try host.write_author(h, w);
    try w.print(",\"level\":\"{s}\"}}}}", .{@tagName(level)});
}

/// Forwards a client request to the runner under a host id: its params as they came without a
/// client's author and level, then the host's. A mutation with a client_request_id already
/// answered gets that answer again; one whose first request has no answer yet is a conflict.
pub fn forward(
    h: *Host,
    ref: Ref,
    slot: u32,
    id: []const u8,
    method: []const u8,
    params: []const Member,
    chunked: bool,
) void {
    const entry = &h.runners[slot];
    const client_entry = h.client(ref) orelse return;
    var retry: []u8 = &.{};
    if (host.string_member(h, params, "client_request_id")) |crid| {
        retry = std.mem.concat(h.gpa, u8, &.{ entry.session, "\n", crid }) catch return;
        if (h.retries.get(retry)) |first| {
            h.gpa.free(retry);
            host.reply_raw(h, ref, id, .result, first);
            return;
        }
        var calls = h.calls.valueIterator();
        while (calls.next()) |call| if (std.mem.eql(u8, call.retry, retry)) {
            h.gpa.free(retry);
            const message = "the first request with this client_request_id has no answer yet";
            host.reply_error(h, ref, id, .conflict, message);
            return;
        };
    }
    if (h.calls.count() >= host.CALLS_MAX) {
        h.gpa.free(retry);
        host.reply_overloaded(h, ref, id, "too many requests in flight");
        return;
    }
    h.next_call += 1;
    const n = h.next_call;
    const w = h.begin();
    (struct {
        fn build(
            host_ptr: *Host,
            out: *std.Io.Writer,
            number: u64,
            name: []const u8,
            list: []const Member,
            level: host.Level,
        ) std.Io.Writer.Error!void {
            try out.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":", .{number});
            try host.quote(out, name);
            try out.writeAll(",\"params\":{");
            if (try members_module.write_members(out, list, &.{ "author", "level" }))
                try out.writeByte(',');
            try write_tail(host_ptr, out, level);
        }
    }).build(h, w, n, method, params, client_entry.level) catch {
        h.gpa.free(retry);
        return;
    };
    if (h.written().len > frame.MESSAGE_BYTES_MAX) {
        h.gpa.free(retry);
        host.reply_error(h, ref, id, .invalid_request, "message too large");
        return;
    }
    const id_copy = h.gpa.dupe(u8, id) catch {
        h.gpa.free(retry);
        return;
    };
    h.calls.put(
        h.gpa,
        n,
        .{
            .client = ref,
            .runner = runner_ref(h, slot),
            .id = id_copy,
            .retry = retry,
            .chunked = chunked,
        },
    ) catch {
        h.gpa.free(id_copy);
        h.gpa.free(retry);
        return;
    };
    if (!send(h, slot, h.written())) {
        if (h.calls.fetchRemove(n)) |removed| host.call_free(h, removed.value);
        host.reply_overloaded(h, ref, id, "the session runner is busy");
    }
}

/// Gives the new session of runner `slot` the title of session/create or session/fork: a
/// session/update of the host, which the runner serves as a client's (session.db's meta and
/// the session.updated event). The runner reads its input only after runner/ready, so this
/// line comes before any client request. Its id is in no call: the reply is dropped.
pub fn send_title(h: *Host, slot: u32, title: []const u8) void {
    std.debug.assert(title.len > 0);
    const entry = &h.runners[slot];
    std.debug.assert(entry.state == .live);
    h.next_call += 1;
    const w = h.begin();
    (struct {
        fn build(
            host_ptr: *Host,
            out: *std.Io.Writer,
            number: u64,
            session: []const u8,
            text: []const u8,
        ) std.Io.Writer.Error!void {
            try out.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"session/update\",\"para" ++
                "ms\":{{\"session\":", .{number});
            try host.quote(out, session);
            try out.writeAll(",\"title\":");
            try host.quote(out, text);
            try out.writeByte(',');
            try write_tail(host_ptr, out, .admin);
        }
    }).build(h, w, h.next_call, entry.session, title) catch {
        std.log.warn("host: the title of {s} was not sent: too long", .{entry.session});
        host.session_index.title_lost(h, slot);
        return;
    };
    if (h.written().len > frame.MESSAGE_BYTES_MAX or !send(h, slot, h.written())) {
        std.log.warn("host: the title of {s} was not sent", .{entry.session});
        host.session_index.title_lost(h, slot);
        return;
    }
    entry.title_pending = true;
}

/// Gives a change of a subagent to runner `slot` of the subagent's root session, as the note
/// `host/subagent.updated`: the runner stores the `subagent.updated` event, so it gets a seq and
/// goes to the subscribers on the runner's path. False: the line did not go out.
pub fn send_subagent_update(h: *Host, slot: u32, data: *const protocol.SubagentUpdatedData) bool {
    std.debug.assert(h.runners[slot].state == .live);
    const w = h.begin();
    (struct {
        fn build(
            out: *std.Io.Writer,
            update: *const protocol.SubagentUpdatedData,
        ) codec.EncodeError!void {
            const method = @tagName(HostNote.@"host/subagent.updated");
            try out.writeAll("{\"jsonrpc\":\"2.0\",\"method\":\"" ++ method ++
                "\",\"params\":{\"data\":");
            try codec.encode(out, update.*);
            try out.writeAll("}}");
        }
    }).build(w, data) catch return false;
    if (h.written().len > frame.MESSAGE_BYTES_MAX) return false;
    return send(h, slot, h.written());
}

/// The runner's reply to a forwarded request, to the client that sent it, as it came.
fn reply_call(h: *Host, slot: u32, n: u64, list: []const Member) void {
    const pending = h.calls.get(n) orelse return;
    const source = runner_ref(h, slot);
    if (pending.runner.slot != source.slot or pending.runner.gen != source.gen) return;
    if (pending.chunked and members_module.find(list, "error") == null) {
        var buffer: [3]Member = undefined;
        const result = host.object_members(list, "result", &buffer);
        if (members_module.find(result, "more")) |more| {
            if (more.kind == .true) {
                const raw = members_module.find(list, "result").?.value;
                host.reply_raw(h, pending.client, pending.id, .result, raw);
                return;
            }
        }
    }
    const removed = h.calls.fetchRemove(n) orelse return;
    const call = removed.value;
    defer host.call_free(h, call);
    var kind: host.ReplyKind = .result;
    var value: []const u8 = "null";
    if (members_module.find(list, "error")) |failure| {
        kind = .@"error";
        value = failure.value;
    } else {
        if (members_module.find(list, "result")) |result| value = result.value;
        if (call.retry.len > 0 and !h.retries.contains(call.retry) and
            h.retries.count() < host.RETRIES_MAX)
        {
            keep_retry(h, call.retry, value);
        }
    }
    host.reply_raw(h, call.client, call.id, kind, value);
}

fn keep_retry(h: *Host, key: []const u8, value: []const u8) void {
    const key_copy = h.gpa.dupe(u8, key) catch return;
    const value_copy = h.gpa.dupe(u8, value) catch {
        h.gpa.free(key_copy);
        return;
    };
    h.retries.put(h.gpa, key_copy, value_copy) catch {
        h.gpa.free(key_copy);
        h.gpa.free(value_copy);
    };
}

fn ask_close(h: *Host, entry: *host.Ask) void {
    entry.resolved = true;
    h.gpa.free(entry.line);
    entry.line = &.{};
    entry.sent.clearAndFree(h.gpa);
}

fn ask_send(h: *Host, client_slot: u32, entry: *host.Ask) void {
    const ref = h.client_ref(client_slot);
    for (entry.sent.items) |sent| {
        if (sent.slot == ref.slot and sent.gen == ref.gen) return;
    }
    entry.sent.append(h.gpa, ref) catch return;
    host.push_line(h, ref, entry.line);
}

/// Drops resolved asks once the table is full, so it stays bounded.
fn asks_prune(h: *Host) void {
    if (h.asks.count() < host.ASKS_MAX) return;
    var dropped: std.ArrayList(u64) = .empty;
    defer dropped.deinit(h.gpa);
    var iterator = h.asks.iterator();
    while (iterator.next()) |item| {
        if (item.value_ptr.resolved) dropped.append(h.gpa, item.key_ptr.*) catch break;
    }
    for (dropped.items) |key| {
        if (h.asks.fetchRemove(key)) |removed| {
            var value = removed.value;
            host.ask_free(h, &value);
        }
    }
}

/// A request of the runner: to every drive subscriber of its session, under a host id.
fn ask(h: *Host, slot: u32, id: []const u8, method: []const u8, params: []const u8) void {
    asks_prune(h);
    if (h.asks.count() >= host.ASKS_MAX) return;
    const session = h.runners[slot].session;
    h.next_ask += 1;
    const key = h.next_ask;
    const w = h.begin();
    (struct {
        fn build(
            out: *std.Io.Writer,
            number: u64,
            name: []const u8,
            value: []const u8,
        ) std.Io.Writer.Error!void {
            try out.print("{{\"jsonrpc\":\"2.0\",\"id\":\"h{d}\",\"method\":", .{number});
            try host.quote(out, name);
            try out.print(",\"params\":{s}}}", .{value});
        }
    }).build(w, key, method, params) catch return;
    const line = h.gpa.dupe(u8, h.written()) catch return;
    const session_copy = h.gpa.dupe(u8, session) catch {
        h.gpa.free(line);
        return;
    };
    const id_copy = h.gpa.dupe(u8, id) catch {
        h.gpa.free(line);
        h.gpa.free(session_copy);
        return;
    };
    h.asks.put(h.gpa, key, .{ .session = session_copy, .id = id_copy, .line = line }) catch {
        h.gpa.free(line);
        h.gpa.free(session_copy);
        h.gpa.free(id_copy);
        return;
    };
    const entry = h.asks.getPtr(key).?;
    for (h.clients, 0..) |*client_entry, client_slot| {
        if (!client_entry.live or
            @backingInt(client_entry.level) < @backingInt(host.Level.drive)) continue;
        if (host.find_sub(h, @intCast(client_slot), session) == null) continue;
        ask_send(h, @intCast(client_slot), entry);
    }
}

/// A drive client that subscribes gets the session's open requests: the client that had them
/// may have left, and another must be able to answer.
pub fn open_asks(h: *Host, client_slot: u32, session: []const u8) void {
    const client_entry = &h.clients[client_slot];
    if (@backingInt(client_entry.level) < @backingInt(host.Level.drive)) return;
    if (host.find_sub(h, client_slot, session) == null) return;
    var iterator = h.asks.valueIterator();
    while (iterator.next()) |entry| {
        if (!entry.resolved and
            std.mem.eql(u8, entry.session, session)) ask_send(h, client_slot, entry);
    }
}

/// request.resolved from the runner: the request is not open any more; a late reply gets
/// conflict.
fn ask_resolved(h: *Host, session: []const u8, line: []const u8) void {
    var list_buffer: [host.MEMBERS_MAX]Member = undefined;
    const list = members_module.members(line, &list_buffer) catch return;
    var params_buffer: [host.MEMBERS_MAX]Member = undefined;
    const params = host.object_members(list, "params", &params_buffer);
    var data_buffer: [host.MEMBERS_MAX]Member = undefined;
    const data = host.object_members(params, "data", &data_buffer);
    const request = members_module.find(data, "request") orelse return;
    var iterator = h.asks.valueIterator();
    while (iterator.next()) |entry| {
        if (entry.resolved or !std.mem.eql(u8, entry.session, session)) continue;
        if (!std.mem.eql(u8, entry.id, request.value)) continue;
        ask_close(h, entry);
    }
}

/// A client's reply to an ask: the first goes to the runner, a later one gets conflict. The
/// answer passes as it came, with the host's author in its result.
pub fn answer(h: *Host, ref: Ref, key: []const u8, list: []const Member) void {
    if (key.len < 2 or key[0] != 'h') return;
    const n = std.fmt.parseInt(u64, key[1..], 10) catch return;
    const entry = h.asks.getPtr(n) orelse return;
    const client_entry = h.client(ref) orelse return;
    var id_buffer: [32]u8 = undefined;
    const id_text = std.mem.print(&id_buffer, "\"h{d}\"", .{n}) catch return;
    if (@backingInt(client_entry.level) < @backingInt(host.Level.drive)) {
        host.reply_forbidden(h, ref, id_text, .drive);
        return;
    }
    if (entry.resolved) {
        host.reply_error(h, ref, id_text, .conflict, "the request is resolved");
        return;
    }
    ask_close(h, entry);
    const slot = runner_of(h, entry.session) orelse return;
    const w = h.begin();
    (struct {
        fn build(
            host_ptr: *Host,
            out: *std.Io.Writer,
            runner_id: []const u8,
            items: []const Member,
        ) std.Io.Writer.Error!void {
            if (members_module.find(items, "error")) |failure| {
                try out.print(
                    "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"error\":{s}}}",
                    .{ runner_id, failure.value },
                );
                return;
            }
            try out.print("{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{", .{runner_id});
            var result_buffer: [host.MEMBERS_MAX]Member = undefined;
            const result = host.object_members(items, "result", &result_buffer);
            if (try members_module.write_members(out, result, &.{"author"})) try out.writeByte(',');
            try out.writeAll("\"author\":");
            try host.write_author(host_ptr, out);
            try out.writeAll("}}");
        }
    }).build(h, w, entry.id, list) catch return;
    _ = send(h, slot, h.written());
}

/// Why session/close keeps a runner.
pub const Busy = enum {
    starting,
    answering,
    waiting,
    open_elsewhere,
    store_unreadable,
    turn_running,

    /// The conflict text of session/close.
    pub fn text(why: Busy) []const u8 {
        return switch (why) {
            .starting => "the session is starting",
            .answering => "the session is answering a request",
            .waiting => "the session waits for an answer",
            .open_elsewhere => "the session is open in another window",
            .store_unreadable => "the session store cannot be read",
            .turn_running => "a turn runs in the session",
        };
    }
};

/// Scope of the busy check when stopping a runner.
pub const BusyScope = enum {
    /// Closing or trashing a session: another subscribed client also blocks the action.
    close,
    /// Hot-reloading a session runner: subscriptions stay attached, so only active work
    /// (starting, in-flight request/command, open ask, running turn, unreadable store) blocks.
    reload,
};

/// Why session/close keeps the runner; null: idle. `closer`: the client that closes it; null
/// (the idle check): every subscribed client counts.
pub fn busy(h: *Host, closer: ?Ref, slot: u32) ?Busy {
    return busy_with(h, closer, slot, .close);
}

/// Why stopping a runner is blocked under `scope`; null: idle.
pub fn busy_with(h: *Host, closer: ?Ref, slot: u32, scope: BusyScope) ?Busy {
    const entry = &h.runners[slot];
    if (!entry.ready) return .starting;
    const ref = runner_ref(h, slot);
    var calls = h.calls.valueIterator();
    while (calls.next()) |call| {
        if (call.runner.slot == ref.slot and call.runner.gen == ref.gen) return .answering;
    }
    var asks = h.asks.valueIterator();
    while (asks.next()) |item| {
        if (!item.resolved and std.mem.eql(u8, item.session, entry.session)) return .waiting;
    }
    switch (scope) {
        .close => {
            for (h.clients, 0..) |*client_entry, client_slot| {
                if (!client_entry.live) continue;
                if (closer) |closing| {
                    if (closing.slot == client_slot) continue;
                }
                if (host.find_sub(h, @intCast(client_slot), entry.session) != null)
                    return .open_elsewhere;
            }
        },
        .reload => {},
    }
    const db_path = session_module.db_path(
        h.gpa,
        h.projects.items[entry.project].root,
        entry.session,
    ) catch return .store_unreadable;
    defer h.gpa.free(db_path);
    const running = session_module.last_turn_running(db_path) catch return .store_unreadable;
    if (running) return .turn_running;
    return null;
}

/// The runner ended (EOF, a socket error, close, idle, the ready timeout or the host's stop).
/// Its waiting requests and calls fail with why, its asks close, its subscribers get
/// status.updated (not durable) and its process is reaped. `exited`: it ended by itself, so
/// the event says how in x-ymir/exit ({code, signal}; {} when not known).
pub fn gone(h: *Host, slot: u32, why_default: []const u8, exited: bool) void {
    const entry = &h.runners[slot];
    if (entry.state != .live) return;
    host.session_index.on_end(h, slot);
    const report = !h.stopping;
    const why_text = if (entry.failed.len > 0) entry.failed else why_default;
    const why = h.gpa.dupe(u8, why_text) catch why_default;
    const why_owned = why.ptr != why_default.ptr;
    defer if (why_owned) h.gpa.free(why);
    const session = entry.session;
    const ref = runner_ref(h, slot);

    work.snapshot_invalidate(h, session, if (report) why else null);
    var backlog = entry.backlog;
    entry.backlog = .empty;
    defer {
        for (backlog.items) |item| h.gpa.free(item.line);
        backlog.deinit(h.gpa);
    }
    // The socket goes first: the runner reads EOF and ends in order.
    if (transport.is_windows) {
        entry.stream.close();
    } else {
        h.loop.unwatch_fd(entry.fd) catch |err| std.log.warn(
            "host: a runner unwatch failed: {t}",
            .{err},
        );
        fd_module.close(entry.fd);
        entry.fd = host.FD_NONE;
    }
    entry.reader.deinit(h.gpa);
    entry.outbox.deinit(h.gpa);
    h.gpa.free(entry.failed);
    entry.failed = &.{};
    cancel_timer(h, &entry.ready_timer);
    entry.state = .ending;

    if (report) {
        for (backlog.items) |item| {
            if (h.client(item.client) == null) continue;
            var list_buffer: [host.MEMBERS_MAX]Member = undefined;
            const list = members_module.members(item.line, &list_buffer) catch continue;
            const id = members_module.find(list, "id") orelse continue;
            host.reply_error(h, item.client, id.value, .internal, why);
        }
    }
    var failed_calls: std.ArrayList(u64) = .empty;
    defer failed_calls.deinit(h.gpa);
    var calls = h.calls.iterator();
    while (calls.next()) |item| {
        if (item.value_ptr.runner.slot == ref.slot and item.value_ptr.runner.gen == ref.gen) {
            failed_calls.append(h.gpa, item.key_ptr.*) catch break;
        }
    }
    for (failed_calls.items) |n| {
        const removed = h.calls.fetchRemove(n) orelse continue;
        if (report) host.reply_error(h, removed.value.client, removed.value.id, .internal, why);
        host.call_free(h, removed.value);
    }
    var asks = h.asks.valueIterator();
    while (asks.next()) |item| {
        if (!item.resolved and std.mem.eql(u8, item.session, session)) ask_close(h, item);
    }

    if (report) {
        if (exited and entry.has_process and entry.child.end == null) {
            // The exit arrives on the loop: the status waits for it, at most EXIT_WAIT_NS.
            entry.pending_why = h.gpa.dupe(u8, why) catch &.{};
            entry.exit_timer = timer_or_null(
                h,
                EXIT_WAIT_NS,
                host.token(.runner_timer, slot, entry.gen, PART_EXIT_WAIT),
            );
            if (entry.pending_why.len == 0 or entry.exit_timer == null) {
                send_status(h, slot, why, exit_of(h, slot, true));
                h.gpa.free(entry.pending_why);
                entry.pending_why = &.{};
            }
        } else {
            send_status(h, slot, why, if (exited) exit_of(h, slot, true) else null);
        }
    }
    if (entry.has_process and entry.child.end == null) {
        entry.reap_timer = timer_or_null(
            h,
            h.config.reap_grace_ns,
            host.token(.runner_timer, slot, entry.gen, PART_REAP),
        );
        if (entry.reap_timer == null) entry.child.kill();
    }
    maybe_free(h, slot);
}

const ExitText = struct { buffer: [EXIT_TEXT_BYTES]u8 = undefined, len: usize = 0 };

/// The longest exit member: two i64 at their widest ("-9223372036854775808", 20 bytes).
const EXIT_TEXT_BYTES = ",\"x-ymir/exit\":{\"code\":,\"signal\":}}".len + 2 * 20;

/// The `,"x-ymir/exit":...` member of a gone runner's status.
fn exit_of(h: *Host, slot: u32, known_wanted: bool) ExitText {
    var out: ExitText = .{};
    const entry = &h.runners[slot];
    var code: i64 = 0;
    var signal: i64 = 0;
    var known = false;
    if (known_wanted) {
        if (entry.has_process) {
            if (entry.child.end) |end| switch (end) {
                .exited => |value| {
                    code = value;
                    known = true;
                },
                .signaled => |value| {
                    signal = value;
                    known = true;
                },
                .crashed => |value| {
                    code = value;
                    known = true;
                },
                .failed_start => {},
            };
        } else if (h.config.starter.vtable.exit) |exit_fn| {
            if (exit_fn(h.config.starter.context, entry.session)) |value| {
                code = value.code;
                signal = value.signal;
                known = true;
            }
        }
    }
    const text = if (known)
        // The buffer holds the longest text (EXIT_TEXT_BYTES).
        std.mem.print(
            &out.buffer,
            ",\"x-ymir/exit\":{{\"code\":{d},\"signal\":{d}}}",
            .{ code, signal },
        ) catch unreachable
    else
        std.mem.print(&out.buffer, ",\"x-ymir/exit\":{{}}", .{}) catch unreachable;
    out.len = text.len;
    return out;
}

fn send_status(h: *Host, slot: u32, why: []const u8, exit: ?ExitText) void {
    const session = h.runners[slot].session;
    const exit_text: []const u8 = if (exit) |*value| value.buffer[0..value.len] else "";
    const w = h.begin();
    (struct {
        fn build(
            host_ptr: *Host,
            out: *std.Io.Writer,
            name: []const u8,
            text: []const u8,
            extra: []const u8,
        ) std.Io.Writer.Error!void {
            try out.writeAll(host.EVENT_PREFIX ++ "{\"session\":");
            try host.quote(out, name);
            try out.writeAll(",\"type\":\"status.updated\",\"at\":");
            try host.write_at(host_ptr, out);
            try out.writeAll(",\"data\":{\"busy\":false,\"status_line\":");
            try host.quote(out, text);
            try out.print("{s}}}}}}}", .{extra});
        }
    }).build(h, w, session, why, exit_text) catch return;
    const line = h.gpa.dupe(u8, h.written()) catch return;
    defer h.gpa.free(line);
    host.fan_out(h, session, line, null);
}

fn cancel_timer(h: *Host, timer: *?TimerId) void {
    if (timer.*) |id| {
        if (h.loop.timer_cancel(id)) |_| {} else |err| std.log.warn(
            "host: a timer cancel failed: {t}",
            .{err},
        );
        timer.* = null;
    }
}

/// A new timer; null when the loop has none to give (the caller handles a missing timer).
fn timer_or_null(h: *Host, delay_ns: u64, token: host.Token) ?TimerId {
    return h.loop.timer_after(delay_ns, token) catch |err| {
        std.log.warn("host: a runner timer was not armed: {t}", .{err});
        return null;
    };
}

/// Frees an ending slot once its process is reaped and its status went out.
fn maybe_free(h: *Host, slot: u32) void {
    const entry = &h.runners[slot];
    if (entry.state != .ending) return;
    if (entry.pending_why.len > 0) return;
    if (entry.has_process) {
        if (!entry.child.done()) return;
        entry.child.deinit();
        if (entry.record) |record| record.remove(h.io, h.config.records_dir);
        h.reaper.soon(h.io, h.config.records_dir);
    }
    cancel_timer(h, &entry.exit_timer);
    cancel_timer(h, &entry.reap_timer);
    host.wal_fold.submit(h, entry.project, .sessions, entry.session);
    h.gpa.free(entry.session);
    const gen = entry.gen;
    entry.* = .{ .gen = gen };
}

pub fn on_child(h: *Host, slot: u32, gen: u32, ev: host.Event) void {
    if (slot >= h.runners.len) return;
    const entry = &h.runners[slot];
    if (entry.state == .free or entry.gen != gen or !entry.has_process) return;
    if (!entry.child.owns(ev.token)) return;
    entry.child.handle(ev);
    if (!entry.child.done() or entry.state != .ending) return;
    if (entry.pending_why.len > 0) {
        const why = entry.pending_why;
        entry.pending_why = &.{};
        defer h.gpa.free(why);
        send_status(h, slot, why, exit_of(h, slot, true));
    }
    maybe_free(h, slot);
}

pub fn on_timer(h: *Host, slot: u32, gen: u32, part: u4) void {
    if (slot >= h.runners.len) return;
    const entry = &h.runners[slot];
    if (entry.state == .free or entry.gen != gen) return;
    switch (part) {
        PART_READY => {
            entry.ready_timer = null;
            if (entry.state != .live or entry.ready) return;
            if (entry.has_process) entry.child.kill();
            var text_buffer: [96]u8 = undefined;
            var duration_buffer: [DURATION_BYTES]u8 = undefined;
            const text = std.mem.print(
                &text_buffer,
                "the session runner did not start in {s}",
                .{duration(&duration_buffer, h.config.ready_timeout_ns)},
            ) catch "the session runner did not start";
            gone(h, slot, text, false);
        },
        PART_EXIT_WAIT => {
            entry.exit_timer = null;
            if (entry.pending_why.len == 0) return;
            const why = entry.pending_why;
            entry.pending_why = &.{};
            defer h.gpa.free(why);
            send_status(h, slot, why, exit_of(h, slot, true));
            maybe_free(h, slot);
        },
        PART_REAP => {
            entry.reap_timer = null;
            if (entry.has_process) entry.child.kill();
        },
        else => {},
    }
}

/// The longest duration text: the hours of the greatest u64 of ns (7 digits), then "h59m59s".
const DURATION_BYTES = 32;

/// A duration in the Go duration form: "1m0s", "5s", "200ms". Each form fits DURATION_BYTES.
fn duration(buffer: *[DURATION_BYTES]u8, ns: u64) []const u8 {
    const ms = ns / std.time.ns_per_ms;
    if (ms < 1000) return std.mem.print(buffer, "{d}ms", .{ms}) catch unreachable;
    const seconds = ns / std.time.ns_per_s;
    if (seconds < 60) return std.mem.print(buffer, "{d}s", .{seconds}) catch unreachable;
    const minutes = seconds / 60;
    if (minutes < 60)
        return std.mem.print(buffer, "{d}m{d}s", .{ minutes, seconds % 60 }) catch unreachable;
    return std.mem.print(
        buffer,
        "{d}h{d}m{d}s",
        .{ minutes / 60, minutes % 60, seconds % 60 },
    ) catch unreachable;
}

pub fn arm_idle_check(h: *Host) void {
    const period = std.math.clamp(
        h.config.idle_exit_ns / 4,
        host.IDLE_CHECK_MIN_NS,
        host.IDLE_CHECK_MAX_NS,
    );
    if (h.loop.timer_after(period, host.token(.idle_check, 0, 0, 0))) |_| {} else |err| {
        std.log.warn("host: the idle check was not armed: {t}", .{err});
    }
}

/// Ends the runners idle for the idle limit: ready, nothing sent to them for that long, no
/// client subscribed, no call or ask in flight and no turn running. Events of the runner are
/// no activity. The next request for the session starts a new runner.
pub fn on_idle_check(h: *Host) void {
    const now = h.loop.now_ns();
    for (h.runners, 0..) |*entry, slot| {
        if (entry.state != .live or !entry.ready) continue;
        if (now -| entry.active_ns < h.config.idle_exit_ns) continue;
        if (busy(h, null, @intCast(slot)) != null) {
            // Busy: the idle time counts again from now, so the checks run once per limit.
            entry.active_ns = now;
            continue;
        }
        gone(h, @intCast(slot), "the session runner slept", false);
    }
    arm_idle_check(h);
}

pub fn any_process(h: *Host) bool {
    for (h.runners) |*entry| {
        if (entry.state != .free and entry.has_process and !entry.child.done()) return true;
    }
    return false;
}

/// Shutdown kills and reaps owned processes. Launching slots still belong to the pool.
pub fn release_owned(h: *Host) void {
    for (h.runners, 0..) |*entry, slot| {
        if (entry.state == .free or entry.state == .launching) continue;
        if (entry.state == .live) gone(h, @intCast(slot), "the host stopped", false);
        if (entry.state == .free) continue;
        h.gpa.free(entry.pending_why);
        entry.pending_why = &.{};
        if (entry.has_process) {
            entry.child.deinit();
            if (entry.record) |record| record.remove(h.io, h.config.records_dir);
            entry.has_process = false;
        }
        maybe_free(h, @intCast(slot));
    }
}

// The production starter: `<exe> --run --root R --session S [--backend B] [--cwd C]
// [--state DIR]` in its own session, with stdin and stdout on one end of a socket pair and
// stderr on `<log_dir>/runner-<id>.log`. With --state the environment also gets
// `YMIR_STATE_DIR=DIR`: the programs the runner starts (bash, scripts, checks) get its env.

pub const ResolvedExe = struct {
    path: []const u8,
    owned: bool,
    fell_back: bool = false,

    pub fn deinit(self: ResolvedExe, gpa: std.mem.Allocator) void {
        if (self.owned) gpa.free(self.path);
    }
};

/// Resolves the runner executable freshly for a single spawn.
/// When `configured` is empty, returns `fallback` unchanged.
/// When `configured` is set, resolves symlinks via `paths.real_path` and checks that the target is
/// an executable regular file. If missing or unusable (for example mid-swap during a rebuild), logs
/// a warning and falls back cleanly to `fallback`.
pub fn resolve_runner_exe(
    gpa: std.mem.Allocator,
    io: std.Io,
    configured: []const u8,
    fallback: []const u8,
) ResolvedExe {
    if (configured.len == 0) {
        return .{ .path = fallback, .owned = false, .fell_back = false };
    }
    const resolved = paths.real_path(gpa, io, configured) catch |err| {
        std.log.warn(
            "host: runner binary {s} is unavailable ({t}); falling back to {s}",
            .{ configured, err, fallback },
        );
        return .{ .path = fallback, .owned = false, .fell_back = true };
    };
    const stat = std.Io.Dir.cwd().statFile(io, resolved, .{}) catch |err| {
        gpa.free(resolved);
        std.log.warn(
            "host: runner binary {s} cannot be inspected ({t}); falling back to {s}",
            .{ configured, err, fallback },
        );
        return .{ .path = fallback, .owned = false, .fell_back = true };
    };
    if (stat.kind != .file) {
        gpa.free(resolved);
        std.log.warn(
            "host: runner binary {s} is not a regular file; falling back to {s}",
            .{ configured, fallback },
        );
        return .{ .path = fallback, .owned = false, .fell_back = true };
    }
    std.Io.Dir.cwd().access(io, resolved, .{ .execute = true }) catch |err| {
        gpa.free(resolved);
        std.log.warn(
            "host: runner binary {s} is not executable ({t}); falling back to {s}",
            .{ configured, err, fallback },
        );
        return .{ .path = fallback, .owned = false, .fell_back = true };
    };
    return .{ .path = resolved, .owned = true, .fell_back = false };
}

pub const ProcessStarter = struct {
    exe: []const u8,
    /// Dynamic runner executable path (un-resolved symlink or path) resolved freshly on every
    /// spawn; empty uses `exe` directly.
    runner_bin: []const u8 = "",
    env: []const []const u8,
    log_dir: []const u8,
    state: []const u8 = "",

    pub fn starter(self: *ProcessStarter) host.Starter {
        return .{ .context = self, .vtable = &.{ .start = start } };
    }

    fn start(context: *anyopaque, request: host.StartRequest) ?host.Started {
        const self: *ProcessStarter = @ptrCast(@alignCast(context));
        const resolved = resolve_runner_exe(request.gpa, request.io, self.runner_bin, self.exe);
        defer resolved.deinit(request.gpa);
        var argv_buffer: [16][]const u8 = undefined;
        var argc: usize = 0;
        for ([_][]const u8{
            resolved.path,
            "--run",
            "--root",
            request.root,
            "--session",
            request.session,
        }) |arg| {
            argv_buffer[argc] = arg;
            argc += 1;
        }
        if (request.cwd.len > 0) {
            argv_buffer[argc] = "--cwd";
            argv_buffer[argc + 1] = request.cwd;
            argc += 2;
        }
        if (self.state.len > 0) {
            argv_buffer[argc] = "--state";
            argv_buffer[argc + 1] = self.state;
            argc += 2;
        }
        const env = if (self.state.len > 0)
            env_with_state(request.gpa, self.env, self.state) catch return null
        else
            self.env;
        defer if (self.state.len > 0) {
            request.gpa.free(env[env.len - 1]);
            request.gpa.free(env);
        };
        if (transport.is_windows) {
            const log = if (self.log_dir.len > 0) request.gpa.print(
                "{s}\\runner-{s}.log",
                .{ self.log_dir, request.session },
            ) catch return null else null;
            defer if (log) |path| request.gpa.free(path);
            return process.Child.spawn_redirected(request.gpa, .{
                .argv = argv_buffer[0..argc],
                .env = env,
                .cwd = request.root,
            }, log);
        }
        const pair = socket_pair() orelse return null;
        // Without its log the runner still starts; its stderr then goes nowhere.
        const log_fd = open_log(self.log_dir, request.session) catch |err| no_log: {
            std.log.warn("host: the runner log did not open: {t}", .{err});
            break :no_log null;
        };
        defer if (log_fd) |fd| fd_module.close(fd);
        defer fd_module.close(pair[1]);
        const pid = process.Child.spawn_stdio(request.gpa, .{
            .argv = argv_buffer[0..argc],
            .env = env,
            .cwd = request.root,
            .stdio = .{ .in_out = pair[1], .err = log_fd },
        }) orelse {
            fd_module.close(pair[0]);
            return null;
        };
        return .{ .fd = pair[0], .pid = pid };
    }

    /// `env` without its YMIR_STATE_DIR, then `YMIR_STATE_DIR=<state>` last. The caller frees
    /// the slice and its last entry.
    fn env_with_state(
        gpa: std.mem.Allocator,
        env: []const []const u8,
        state: []const u8,
    ) error{OutOfMemory}![]const []const u8 {
        const entry = try gpa.print("{s}={s}", .{ paths.STATE_ENV, state });
        errdefer gpa.free(entry);
        const out = try gpa.alloc([]const u8, env.len + 1);
        var count: usize = 0;
        for (env) |item| {
            if (std.mem.startsWith(u8, item, paths.STATE_ENV ++ "=")) continue;
            out[count] = item;
            count += 1;
        }
        out[count] = entry;
        count += 1;
        if (count == out.len) return out;
        // A dropped entry leaves one slot: the shorter slice keeps the entry last.
        return gpa.realloc(out, count) catch |err| {
            gpa.free(out);
            return err;
        };
    }
};

/// A Unix socket pair: [0] the host's end (non-blocking, close-on-exec), [1] the child's.
pub fn socket_pair() ?[2]Fd {
    const pair = fd_module.stream_pair() catch return null;
    fd_module.set_nonblock(pair[0]) catch {
        fd_module.close_pair(pair);
        return null;
    };
    if (builtin.os.tag.isDarwin()) {
        const SO_NOSIGPIPE: c_int = 0x1022;
        const on: c_int = 1;
        _ = c.setsockopt(pair[0], c.SOL.SOCKET, SO_NOSIGPIPE, std.mem.asBytes(&on), @sizeOf(c_int));
    }
    return pair;
}

const OpenLogError = error{ NameTooLong, OpenFailed };

/// The runner's stderr log `<dir>/runner-<session>.log`; null: no log folder.
fn open_log(dir: []const u8, session: []const u8) OpenLogError!?Fd {
    if (dir.len == 0) return null;
    var buffer: [std.fs.max_path_bytes:0]u8 = undefined;
    const path = std.mem.printSentinel(
        &buffer,
        "{s}/runner-{s}.log",
        .{ dir, session },
        0,
    ) catch |err| switch (err) {
        error.NoSpaceLeft => return error.NameTooLong,
    };
    const fd = c.open(
        path,
        .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .CLOEXEC = true },
        @as(c.mode_t, 0o600),
    );
    if (fd < 0) return error.OpenFailed;
    return fd;
}
test "runners: resolve_runner_exe follows retargeted symlinks and falls back when missing" {
    const testing = std.testing;
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Empty configured path returns fallback untouched without allocation.
    const unchanged = resolve_runner_exe(testing.allocator, io, "", "/fallback/ymir-server");
    defer unchanged.deinit(testing.allocator);
    try testing.expectEqualStrings("/fallback/ymir-server", unchanged.path);
    try testing.expect(!unchanged.owned);
    try testing.expect(!unchanged.fell_back);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try paths.real_path(arena, io, try tmp.dir.realPathFileAlloc(io, ".", arena));
    const bin_a = try paths.join(arena, .native, &.{ base, "ymir-a" });
    const bin_b = try paths.join(arena, .native, &.{ base, "ymir-b" });
    const non_exec = try paths.join(arena, .native, &.{ base, "plain" });
    const missing = try paths.join(arena, .native, &.{ base, "missing" });
    const cwd = std.Io.Dir.cwd();
    try cwd.writeFile(io, .{ .sub_path = bin_a, .data = "#!/bin/sh\nexit 0\n" });
    try cwd.writeFile(io, .{ .sub_path = bin_b, .data = "#!/bin/sh\nexit 0\n" });
    try cwd.writeFile(io, .{ .sub_path = non_exec, .data = "not executable\n" });
    if (builtin.os.tag != .windows) {
        const bin_a_z = try arena.dupeSentinel(u8, bin_a, 0);
        const bin_b_z = try arena.dupeSentinel(u8, bin_b, 0);
        const non_exec_z = try arena.dupeSentinel(u8, non_exec, 0);
        try testing.expectEqual(@as(c_int, 0), c.chmod(bin_a_z, 0o755));
        try testing.expectEqual(@as(c_int, 0), c.chmod(bin_b_z, 0o755));
        try testing.expectEqual(@as(c_int, 0), c.chmod(non_exec_z, 0o644));
    }

    // Explicit executable path resolves cleanly.
    const explicit = resolve_runner_exe(testing.allocator, io, bin_a, "/fallback/ymir-server");
    defer explicit.deinit(testing.allocator);
    try testing.expectEqualStrings(bin_a, explicit.path);
    try testing.expect(explicit.owned);
    try testing.expect(!explicit.fell_back);

    // Missing path falls back to default without crashing.
    const missing_res = resolve_runner_exe(testing.allocator, io, missing, "/fallback/ymir-server");
    defer missing_res.deinit(testing.allocator);
    try testing.expectEqualStrings("/fallback/ymir-server", missing_res.path);
    try testing.expect(!missing_res.owned);
    try testing.expect(missing_res.fell_back);

    // Non-file directory path falls back cleanly.
    const dir_res = resolve_runner_exe(testing.allocator, io, base, "/fallback/ymir-server");
    defer dir_res.deinit(testing.allocator);
    try testing.expectEqualStrings("/fallback/ymir-server", dir_res.path);
    try testing.expect(dir_res.fell_back);

    if (builtin.os.tag != .windows) {
        // Non-executable file falls back cleanly.
        const non_exec_res = resolve_runner_exe(
            testing.allocator,
            io,
            non_exec,
            "/fallback/ymir-server",
        );
        defer non_exec_res.deinit(testing.allocator);
        try testing.expectEqualStrings("/fallback/ymir-server", non_exec_res.path);
        try testing.expect(non_exec_res.fell_back);

        // Symlink retargeted between two spawns resolves to the new target on the second call.
        const link = try paths.join(arena, .native, &.{ base, "current" });
        const link_next = try paths.join(arena, .native, &.{ base, "current.next" });
        try tmp.dir.symLink(io, bin_a, "current", .{});
        const first = resolve_runner_exe(testing.allocator, io, link, "/fallback/ymir-server");
        defer first.deinit(testing.allocator);
        try testing.expectEqualStrings(bin_a, first.path);
        try testing.expect(!first.fell_back);

        try tmp.dir.symLink(io, bin_b, "current.next", .{});
        try std.Io.Dir.rename(cwd, link_next, cwd, link, io);
        const second = resolve_runner_exe(testing.allocator, io, link, "/fallback/ymir-server");
        defer second.deinit(testing.allocator);
        try testing.expectEqualStrings(bin_b, second.path);
        try testing.expect(!second.fell_back);

        // Broken symlink falls back cleanly.
        try tmp.dir.symLink(io, missing, "current.next", .{});
        try std.Io.Dir.rename(cwd, link_next, cwd, link, io);
        const broken = resolve_runner_exe(testing.allocator, io, link, "/fallback/ymir-server");
        defer broken.deinit(testing.allocator);
        try testing.expectEqualStrings("/fallback/ymir-server", broken.path);
        try testing.expect(broken.fell_back);
    }
}
