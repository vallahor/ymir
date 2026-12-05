//! Event-driven host driver for durable Petri nets (`server/src/nets/`).
//!
//! Runs on the host `Loop` thread with zero background threads and zero busy-waiting.
//! Discovers active (`running` or `paused`) net runs in each open `project.db` and wakes on:
//! (a) worker terminal state events, (b) net start/poke signals (host bell / slice), and
//! (c) the earliest pending timer deadline armed on `Loop`.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const host = @import("host.zig");
const Host = host.Host;
const loop_root = @import("../loop/root.zig");
const Loop = loop_root.Loop;
const Token = loop_root.Token;
const Clock = @import("../clock.zig").Clock;
const store_module = @import("../store/store.zig");
const Db = store_module.Db;
const workers_db = @import("../workers/db.zig");
const run_module = @import("../workers/run.zig");
const credential_pool = @import("../providers/credential_pool.zig");
const thinking_module = @import("../agent/thinking.zig");
const protocol = @import("../wire/protocol.zig");
const nets = @import("../nets/root.zig");
const engine = nets.engine;
const handlers = nets.handlers;
const net_store = nets.store;

/// Bounded rounds per run per wake pass.
const DRIVE_ROUNDS_MAX: u32 = 64;
const PURE_ROUNDS_MAX: u32 = 64;
const OP_STEPS_MAX: u32 = 64;
/// Backoff when a due timer could not settle immediately (for example, SQLite contention).
const RETRY_BACKOFF_NS: u64 = 50 * std.time.ns_per_ms;
const BELL_PORTS_MAX: usize = 32;
const NOTICE_KEY_MAX: usize = 96;
const NOTICE_TEXT_MAX: usize = 512;

/// Wakes a session or worker through the project's bell when a net emits mail or ends.
pub const RingSink = struct {
    context: *anyopaque,
    ring_fn: *const fn (context: *anyopaque, project_index: u32, who: []const u8) void,

    pub fn ring(self: RingSink, project_index: u32, who: []const u8) void {
        self.ring_fn(self.context, project_index, who);
    }
};

/// Broadcasts `x-ymir/net.updated` to subscribed clients when a net run advances.
pub const UpdatedSink = struct {
    context: *anyopaque,
    updated_fn: *const fn (
        context: *anyopaque,
        project_index: u32,
        data: *const protocol.XNetUpdatedData,
    ) void,

    pub fn notify(
        self: UpdatedSink,
        project_index: u32,
        data: *const protocol.XNetUpdatedData,
    ) void {
        self.updated_fn(self.context, project_index, data);
    }
};

/// Asks the owning session runner to drive runner-scoped ops (`.bash`, `.check`) through its
/// policy, sandbox, and tool catalog. Returns true when a dispatch was queued.
pub const DriveRunnerSink = struct {
    context: *anyopaque,
    drive_fn: *const fn (
        context: *anyopaque,
        project_index: u32,
        owner: []const u8,
        run_id: []const u8,
    ) bool,

    pub fn drive(
        self: DriveRunnerSink,
        project_index: u32,
        owner: []const u8,
        run_id: []const u8,
    ) bool {
        return self.drive_fn(self.context, project_index, owner, run_id);
    }
};

/// One open project database watched by `Driver`.
pub const ProjectDb = struct {
    index: u32,
    db: Db,
    /// Sessions of this project with an open interactive turn and a live drive client.
    interactive_sessions: []const []const u8 = &.{},
};

/// Summary of one drive pass, used for timer re-arming and test assertions.
pub const DriveStats = struct {
    settled: u32 = 0,
    finished: u32 = 0,
    earliest_deadline_ms: ?i64 = null,
    open_runs: u32 = 0,
};

const RunDriveResult = struct {
    settled: u32 = 0,
    finished: bool = false,
    op_in_flight: bool = false,
    next_deadline_ms: ?i64 = null,
};

const OpDriveResult = enum { settled, left_open, failed_settle };

pub const Driver = struct {
    gpa: Allocator,
    io: std.Io,
    loop: *Loop,
    clock: Clock,
    timer_token: Token,
    ring: ?RingSink = null,
    updated: ?UpdatedSink = null,
    drive_runner: ?DriveRunnerSink = null,
    timer_id: ?Loop.TimerId = null,
    armed_deadline_ms: ?i64 = null,
    /// Single-flight guard per net run ID: prevents re-entrant double-driving of the same run.
    in_flight: std.StringHashMapUnmanaged(void) = .empty,
    /// Last run `seq` dispatched to `drive_runner`, preventing duplicate host/net.drive notes.
    dispatched_seq: std.StringHashMapUnmanaged(Dispatched) = .empty,
    stopped: bool = false,

    const Dispatched = struct {
        seq: i64,
        owner: []u8,
    };

    pub fn init(
        gpa: Allocator,
        io: std.Io,
        loop: *Loop,
        clock: Clock,
        timer_token: Token,
        ring: ?RingSink,
    ) Driver {
        return .{
            .gpa = gpa,
            .io = io,
            .loop = loop,
            .clock = clock,
            .timer_token = timer_token,
            .ring = ring,
        };
    }

    /// Cancels any armed loop timer and prevents future timer arms during shutdown.
    pub fn stop(self: *Driver) void {
        self.stopped = true;
        self.cancel_timer();
    }

    /// Releases all driver state and cancels any pending timer.
    pub fn deinit(self: *Driver) void {
        self.stop();
        var keys = self.in_flight.keyIterator();
        while (keys.next()) |key| self.gpa.free(key.*);
        self.in_flight.deinit(self.gpa);
        var dit = self.dispatched_seq.iterator();
        while (dit.next()) |entry| {
            self.gpa.free(entry.key_ptr.*);
            self.gpa.free(entry.value_ptr.owner);
        }
        self.dispatched_seq.deinit(self.gpa);
    }

    /// Drives every active (`running` or `paused`) net run in `db`.
    pub fn drive_db(self: *Driver, db: Db, project_index: u32) DriveStats {
        return self.drive_db_sessions(db, project_index, &.{});
    }

    fn drive_db_sessions(
        self: *Driver,
        db: Db,
        project_index: u32,
        interactive_sessions: []const []const u8,
    ) DriveStats {
        if (self.stopped) return .{};
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const run_ids = net_store.recoverable(db, arena) catch |err| {
            std.log.warn("net_driver: recoverable scan failed: {t}", .{err});
            return .{};
        };

        var stats: DriveStats = .{};
        for (run_ids) |run_id| {
            if (self.stopped) break;
            const res = self.drive_run_sessions(db, project_index, run_id, interactive_sessions);
            stats.settled += res.settled;
            if (res.op_in_flight) stats.open_runs += 1;
            if (res.finished) stats.finished += 1;
            if (res.next_deadline_ms) |deadline| {
                if (stats.earliest_deadline_ms == null or deadline < stats.earliest_deadline_ms.?) {
                    stats.earliest_deadline_ms = deadline;
                }
            }
        }
        return stats;
    }

    /// Drives all open projects and arms the loop timer for the earliest pending timer deadline.
    pub fn drive_and_rearm(self: *Driver, projects: []const ProjectDb) DriveStats {
        if (self.stopped) return .{};
        var total: DriveStats = .{};
        for (projects) |entry| {
            if (self.stopped) break;
            const stats = self.drive_db_sessions(
                entry.db,
                entry.index,
                entry.interactive_sessions,
            );
            total.settled += stats.settled;
            total.open_runs += stats.open_runs;
            total.finished += stats.finished;
            if (stats.earliest_deadline_ms) |deadline| {
                if (total.earliest_deadline_ms == null or
                    deadline < total.earliest_deadline_ms.?)
                {
                    total.earliest_deadline_ms = deadline;
                }
            }
        }
        self.rearm(total.earliest_deadline_ms);
        return total;
    }

    /// Handles the armed loop timer firing: clears the timer slot, drives all projects, rearms.
    pub fn on_timer_projects(self: *Driver, projects: []const ProjectDb) DriveStats {
        self.timer_id = null;
        self.armed_deadline_ms = null;
        return self.drive_and_rearm(projects);
    }

    /// Arms or cancels the single host loop timer to wake at `earliest_deadline_ms`.
    pub fn rearm(self: *Driver, earliest_deadline_ms: ?i64) void {
        if (self.stopped) {
            self.cancel_timer();
            return;
        }
        const deadline_ms = earliest_deadline_ms orelse {
            self.cancel_timer();
            return;
        };
        if (self.timer_id != null and self.armed_deadline_ms == deadline_ms) return;
        self.cancel_timer();

        const now_ms = self.clock.wall_ms();
        const delay_ns: u64 = if (deadline_ms <= now_ms)
            RETRY_BACKOFF_NS
        else blk: {
            const diff_ms: u64 = @intCast(deadline_ms - now_ms);
            break :blk diff_ms *| std.time.ns_per_ms;
        };
        self.timer_id = self.loop.timer_after(delay_ns, self.timer_token) catch |err| {
            std.log.warn("net_driver: timer arm failed: {t}", .{err});
            return;
        };
        self.armed_deadline_ms = deadline_ms;
    }

    fn cancel_timer(self: *Driver) void {
        if (self.timer_id) |id| {
            _ = self.loop.timer_cancel(id) catch |err| {
                std.log.warn("net_driver: timer cancel failed: {t}", .{err});
            };
        }
        self.timer_id = null;
        self.armed_deadline_ms = null;
    }

    /// Drives one net run under the per-run single-flight and cross-process claim guards.
    pub fn drive_run(self: *Driver, db: Db, project_index: u32, run_id: []const u8) RunDriveResult {
        return self.drive_run_sessions(db, project_index, run_id, &.{});
    }

    fn drive_run_sessions(
        self: *Driver,
        db: Db,
        project_index: u32,
        run_id: []const u8,
        interactive_sessions: []const []const u8,
    ) RunDriveResult {
        if (self.stopped) return .{};
        if (self.in_flight.contains(run_id)) return .{};

        const owned_key = self.gpa.dupe(u8, run_id) catch return .{};
        self.in_flight.put(self.gpa, owned_key, {}) catch {
            self.gpa.free(owned_key);
            return .{};
        };
        defer {
            if (self.in_flight.fetchRemove(run_id)) |kv| {
                self.gpa.free(kv.key);
            }
        }

        const claim = (net_store.claim_run(db, run_id, self.clock.wall_ms()) catch |err| {
            std.log.warn("net_driver: claim {s} failed: {t}", .{ run_id, err });
            return .{};
        }) orelse return .{};
        var claim_held = true;
        defer if (claim_held) claim.release();

        var run = engine.recover(self.gpa, db, run_id) catch |err| {
            std.log.warn("net_driver: recover {s} failed: {t}", .{ run_id, err });
            return .{};
        };
        defer run.deinit(self.gpa);

        var meta_arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer meta_arena_state.deinit();
        const summary = net_store.get_run(db, meta_arena_state.allocator(), run_id) catch null;
        const owner: []const u8 = if (summary) |s| s.owner else "";
        const net_name: []const u8 = if (summary) |s| s.name else run.net.name;

        const initial_state = run.state;
        const initial_seq = run.seq;
        var settled_total: u32 = 0;
        var attempted: std.ArrayList(u32) = .empty;
        defer attempted.deinit(self.gpa);
        var began: std.ArrayList(u32) = .empty;
        defer began.deinit(self.gpa);

        var round_index: u32 = 0;
        while (round_index < DRIVE_ROUNDS_MAX) : (round_index += 1) {
            if (self.stopped) break;
            const now_ms = self.clock.wall_ms();
            const kept = net_store.renew_claim(
                &claim,
                now_ms,
                net_store.CLAIM_LEASE_MS,
            ) catch |err| {
                std.log.warn("net_driver: renew {s} failed: {t}", .{ run_id, err });
                break;
            };
            if (!kept) break;

            const ticked = engine.tick(&run, self.gpa, db, now_ms) catch |err| {
                // Concurrent `net{drive=...}` can advance `seq` or hold the write lock: yield.
                if (is_contention_error(err)) break;
                std.log.warn("net_driver: tick {s} failed: {t}", .{ run_id, err });
                break;
            };
            settled_total += ticked;

            if (run.state == .running) {
                var pure_rounds: u32 = 0;
                while (pure_rounds < PURE_ROUNDS_MAX) : (pure_rounds += 1) {
                    began.clearRetainingCapacity();
                    const progress = engine.round(&run, self.gpa, db, now_ms, &began) catch |err| {
                        if (is_contention_error(err)) break;
                        std.log.warn("net_driver: round {s} failed: {t}", .{ run_id, err });
                        break;
                    };
                    if (progress != .fired) break;
                }
            }

            if (run.state != .running and run.state != .paused) break;

            var settled_here: u32 = ticked;
            var op_pos: usize = 0;
            var op_steps: u32 = 0;
            while (op_pos < run.ops.items.len and op_steps < OP_STEPS_MAX) : (op_steps += 1) {
                if (self.stopped) break;
                const op = run.ops.items[op_pos];
                if (op.res.len > 0 or contains_u32(attempted.items, op.number)) {
                    op_pos += 1;
                    continue;
                }
                const driven = self.drive_one_op(
                    &run,
                    db,
                    project_index,
                    owner,
                    op,
                    now_ms,
                    interactive_sessions,
                ) catch |err| {
                    if (err == error.OutOfMemory) return .{};
                    break;
                };
                switch (driven) {
                    .settled => {
                        settled_here += 1;
                        settled_total += 1;
                        // `engine.settle` removed `op_pos`, so keep `op_pos` at the next op.
                    },
                    .left_open => {
                        attempted.append(self.gpa, op.number) catch return .{};
                        op_pos += 1;
                    },
                    .failed_settle => {
                        attempted.append(self.gpa, op.number) catch return .{};
                        break;
                    },
                }
            }
            if (settled_here == 0) break;
        }

        // Release the DB claim before dispatching `host/net.drive` or waking listeners so the
        // runner process can acquire it immediately without hitting `RunBusy`.
        claim.release();
        claim_held = false;

        const was_active = initial_state == .running or initial_state == .paused;
        const now_finished = run.state == .ended or run.state == .failed;
        const finished = was_active and now_finished;
        if (run.seq > initial_seq) {
            if (self.updated) |sink| {
                const ev: protocol.XNetUpdatedData = .{
                    .run = run_id,
                    .name = net_name,
                    .kind = update_kind(run.state, settled_total > 0),
                    .state = wire_state(run.state),
                    .digest = &run.digest,
                    .net_seq = run.seq,
                    .firings = run.firings,
                    .@"error" = run.failure,
                };
                sink.notify(project_index, &ev);
            }
        }
        if (finished and owner.len > 0) {
            self.notify_finished(
                db,
                project_index,
                owner,
                run_id,
                net_name,
                run.state,
                run.failure,
                self.clock.wall_ms(),
            );
        }

        const runner_op = has_open_runner_op(meta_arena_state.allocator(), db, &run, owner);
        if (run.state == .running and owner.len > 0 and runner_op) {
            self.maybe_dispatch_runner(project_index, owner, run_id, run.seq);
        } else {
            self.clear_dispatched(run_id);
        }

        const next_deadline_ms: ?i64 = if (run.state == .running or run.state == .paused)
            engine.next_deadline(&run)
        else
            null;

        return .{
            .settled = settled_total,
            .finished = finished,
            .op_in_flight = !now_finished and for (run.ops.items) |op| {
                if (op.res.len == 0) break true;
            } else false,
            .next_deadline_ms = next_deadline_ms,
        };
    }

    fn drive_one_op(
        self: *Driver,
        run: *engine.Run,
        db: Db,
        project_index: u32,
        owner: []const u8,
        op: engine.Op,
        now_ms: i64,
        interactive_sessions: []const []const u8,
    ) Allocator.Error!OpDriveResult {
        const handler = run.handler_of(op);
        assert(handler != .lua);
        assert(op.number >= 1);
        // Timers settle through `engine.tick` once their deadline passes.
        if (handler == .timer) return .left_open;

        var scratch_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch_state.deinit();
        const scratch = scratch_state.allocator();

        const op_id = try run.op_id(scratch, op.number);
        const driven: ?handlers.Result = switch (handler) {
            .wait => try self.resolve_wait(scratch, db, op.args),
            .worker => try self.resolve_worker(scratch, db, owner, op_id),
            .msg => try self.resolve_msg(
                scratch,
                db,
                project_index,
                owner,
                run.id,
                op_id,
                op.args,
                now_ms,
            ),
            .ask_user => try self.resolve_ask_user(scratch, owner, op.args, interactive_sessions),
            // Runner-scoped handlers need policy/approval/catalog context; leave open.
            .bash, .check => null,
            .timer, .lua => unreachable,
        };

        const result = driven orelse return .left_open;
        const res = try engine.res_of(scratch, result);
        const settled = engine.settle(run, self.gpa, db, op.number, res, now_ms) catch |err|
            switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return .failed_settle,
            };
        return switch (settled) {
            .settled => .settled,
            .failed => .failed_settle,
            .unknown => .left_open,
        };
    }

    fn resolve_wait(
        self: *Driver,
        scratch: Allocator,
        db: Db,
        op_args: []const u8,
    ) Allocator.Error!?handlers.Result {
        const args = switch (try engine.parse_op_args(self.gpa, scratch, .wait, op_args)) {
            .args => |parsed| parsed.wait,
            .refused => |why| return .{ .wait = .{
                .outcome = .refused,
                .tail = try why.text(scratch, .wait),
            } },
        };
        if (args.runs.len == 0) {
            return .{ .wait = .{ .outcome = .ok, .ended = &.{} } };
        }
        var ended: std.ArrayList(handlers.WaitEntry) = .empty;
        for (args.runs) |watched_id| {
            const row = workers_db.run_get(db, scratch, watched_id) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return null,
            };
            const found = row orelse return null;
            if (!found.state.terminal()) return null;
            try ended.append(scratch, .{
                .run = found.id,
                .status = handlers.worker_status_of_run(found),
            });
        }
        return .{ .wait = .{ .outcome = .ok, .ended = ended.items } };
    }

    fn resolve_worker(
        self: *Driver,
        scratch: Allocator,
        db: Db,
        owner: []const u8,
        op_id: []const u8,
    ) Allocator.Error!?handlers.Result {
        if (owner.len == 0) return null;
        var id_buf: [19]u8 = undefined;
        const expected_run_id = run_module.request_run_id(&id_buf, owner, op_id);
        const existing = workers_db.run_get(db, scratch, expected_run_id) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        const row = existing orelse return null;
        if (!row.state.terminal()) return null;
        return .{ .record = try handlers.worker_end(scratch, self.io, row) };
    }

    fn resolve_msg(
        self: *Driver,
        scratch: Allocator,
        db: Db,
        project_index: u32,
        owner: []const u8,
        run_id: []const u8,
        op_id: []const u8,
        op_args: []const u8,
        now_ms: i64,
    ) Allocator.Error!?handlers.Result {
        const args = switch (try engine.parse_op_args(self.gpa, scratch, .msg, op_args)) {
            .args => |parsed| parsed.msg,
            .refused => |why| return .{ .msg = .{
                .outcome = .refused,
                .tail = try why.text(scratch, .msg),
            } },
        };
        const DefaultTarget = enum { parent };
        const recipient = if (args.to.len == 0 or
            std.meta.stringToEnum(DefaultTarget, args.to) != null)
            owner
        else
            args.to;
        if (recipient.len == 0) return null;

        const sent = workers_db.mail_send_once(db, .{
            .event_kind = .message,
            .sender = run_id,
            .recipient = recipient,
            .text = args.text,
        }, op_id, now_ms) catch |err| {
            std.log.warn("net_driver: mail_send_once for {s} failed: {t}", .{ op_id, err });
            return null;
        };
        if (self.ring) |sink| sink.ring(project_index, recipient);
        return .{ .msg = .{
            .outcome = .ok,
            .id = sent.id,
            .state = .queued,
        } };
    }

    fn resolve_ask_user(
        self: *Driver,
        scratch: Allocator,
        owner: []const u8,
        op_args: []const u8,
        interactive_sessions: []const []const u8,
    ) Allocator.Error!?handlers.Result {
        if (owner_is_interactive(owner, interactive_sessions)) return null;
        return switch (try engine.parse_op_args(self.gpa, scratch, .ask_user, op_args)) {
            .args => .{ .ask_user = .{
                .outcome = .refused,
                .tail = handlers.ASK_NO_CARD,
            } },
            .refused => |why| .{ .ask_user = .{
                .outcome = .refused,
                .tail = try why.text(scratch, .ask_user),
            } },
        };
    }

    fn notify_finished(
        self: *Driver,
        db: Db,
        project_index: u32,
        owner: []const u8,
        run_id: []const u8,
        net_name: []const u8,
        state: net_store.RunState,
        failure: []const u8,
        now_ms: i64,
    ) void {
        var key_buf: [NOTICE_KEY_MAX]u8 = undefined;
        const key = std.mem.print(&key_buf, "net_end:{s}", .{run_id}) catch return;
        var text_buf: [NOTICE_TEXT_MAX]u8 = undefined;
        const body = if (failure.len > 0)
            std.mem.print(
                &text_buf,
                "net {s} ({s}) {s}: {s}",
                .{ net_name, run_id, @tagName(state), failure },
            ) catch "net finished"
        else
            std.mem.print(
                &text_buf,
                "net {s} ({s}) {s}",
                .{ net_name, run_id, @tagName(state) },
            ) catch "net finished";
        _ = workers_db.mail_send_once(db, .{
            .event_kind = .notice,
            .sender = "ymir",
            .recipient = owner,
            .text = body,
        }, key, now_ms) catch |err| {
            std.log.warn("net_driver: finish notice for {s} failed: {t}", .{ run_id, err });
            return;
        };
        if (self.ring) |sink| sink.ring(project_index, owner);
    }

    fn maybe_dispatch_runner(
        self: *Driver,
        project_index: u32,
        owner: []const u8,
        run_id: []const u8,
        seq: i64,
    ) void {
        const sink = self.drive_runner orelse return;
        if (self.dispatched_seq.get(run_id)) |last| {
            if (last.seq == seq) return;
        }
        if (!sink.drive(project_index, owner, run_id)) return;
        if (self.dispatched_seq.getPtr(run_id)) |ptr| {
            ptr.seq = seq;
            if (!std.mem.eql(u8, ptr.owner, owner)) {
                const owned = self.gpa.dupe(u8, owner) catch return;
                self.gpa.free(ptr.owner);
                ptr.owner = owned;
            }
            return;
        }
        const key = self.gpa.dupe(u8, run_id) catch return;
        const owned_owner = self.gpa.dupe(u8, owner) catch {
            self.gpa.free(key);
            return;
        };
        self.dispatched_seq.put(self.gpa, key, .{ .seq = seq, .owner = owned_owner }) catch {
            self.gpa.free(key);
            self.gpa.free(owned_owner);
        };
    }

    fn clear_dispatched(self: *Driver, run_id: []const u8) void {
        if (self.dispatched_seq.fetchRemove(run_id)) |kv| {
            self.gpa.free(kv.key);
            self.gpa.free(kv.value.owner);
        }
    }

    /// Clears recorded `dispatched_seq` entries belonging to `session` so a runner that just
    /// finished a turn or restarted receives open runner-scoped ops again.
    pub fn clear_owner_dispatched(self: *Driver, session: []const u8) void {
        if (session.len == 0) return;
        const max_steps = self.dispatched_seq.count();
        var step: usize = 0;
        while (step < max_steps) : (step += 1) {
            var matched: ?[]const u8 = null;
            var it = self.dispatched_seq.iterator();
            while (it.next()) |entry| {
                const raw_owner = entry.value_ptr.owner;
                const owner_session = if (std.mem.startsWith(u8, raw_owner, "sup:"))
                    raw_owner[4..]
                else
                    raw_owner;
                if (std.mem.eql(u8, owner_session, session)) {
                    matched = entry.key_ptr.*;
                    break;
                }
            }
            const key = matched orelse break;
            self.clear_dispatched(key);
        }
    }
};

// ---- Host integration

pub fn init_host(h: *Host) Driver {
    var driver = Driver.init(
        h.gpa,
        h.io,
        h.loop,
        h.config.clock,
        host.token(.net_timer, 0, 0, 0),
        .{ .context = h, .ring_fn = host_ring },
    );
    driver.updated = .{ .context = h, .updated_fn = host_net_updated };
    driver.drive_runner = .{ .context = h, .drive_fn = host_drive_runner };
    return driver;
}

pub fn on_project_open(h: *Host, project_index: u32) void {
    _ = project_index;
    drive_host(h, false);
}

pub fn on_worker_terminal(h: *Host, project_index: u32) void {
    _ = project_index;
    drive_host(h, false);
}

pub fn on_poke(h: *Host) void {
    drive_host(h, false);
}

/// Clears any pending dispatch record for `session` and drives open nets now that the runner is
/// ready or its turn has completed.
pub fn on_runner_idle(h: *Host, session: []const u8) void {
    const driver = if (h.net_driver) |*d| d else return;
    if (h.stopping or driver.stopped) return;
    driver.clear_owner_dispatched(session);
    drive_host(h, false);
}

pub fn on_timer(h: *Host) void {
    drive_host(h, true);
}

/// High-level Net routing spec inputs (no raw API keys or credential slot IDs).
pub const NetRoutingSpec = struct {
    profile: []const u8 = "",
    batch: []const u8 = "",
    target_specs: []const []const u8 = &.{},
    max_effort: ?thinking_module.Level = null,
    clamp_effort: bool = false,
};

pub const RoutingIntentError = Allocator.Error || error{ InvalidPolicy, TooManyTargets };

/// Parses a Net's high-level routing spec into a `NetRoutingIntent` for `resolve_routing`.
pub fn routing_intent_from_spec(
    arena: Allocator,
    spec: NetRoutingSpec,
) RoutingIntentError!credential_pool.NetRoutingIntent {
    if (spec.target_specs.len > credential_pool.FAILOVER_TARGETS_MAX) {
        return error.TooManyTargets;
    }
    const prefs = try arena.alloc(credential_pool.NetTargetPreference, spec.target_specs.len);
    for (spec.target_specs, 0..) |raw, i| {
        var pref = try credential_pool.parse_net_target_spec(raw);
        if (pref.batch.len == 0) pref.batch = spec.batch;
        prefs[i] = pref;
    }
    return .{
        .profile = spec.profile,
        .batch = spec.batch,
        .preferred_targets = prefs,
        .max_effort = spec.max_effort,
        .clamp_effort = spec.clamp_effort,
    };
}

fn drive_host(h: *Host, from_timer: bool) void {
    const driver = if (h.net_driver) |*d| d else return;
    if (h.stopping or driver.stopped) return;
    var projects_buf: [host.PROJECTS_MAX]ProjectDb = undefined;
    var sessions_buf: [host.RUNNERS_MAX][]const u8 = undefined;
    const projects = collect_open_projects(h, &projects_buf, &sessions_buf);
    const stats = if (from_timer)
        driver.on_timer_projects(projects)
    else
        driver.drive_and_rearm(projects);
    h.open_net_runs = stats.open_runs;
}

fn collect_open_projects(
    h: *Host,
    out: *[host.PROJECTS_MAX]ProjectDb,
    sessions_buf: *[host.RUNNERS_MAX][]const u8,
) []const ProjectDb {
    var count: usize = 0;
    var used_sessions: usize = 0;
    for (h.workers) |*project| {
        if (!project.open) continue;
        if (count >= out.len) break;
        const start = used_sessions;
        for (h.runners) |entry| {
            if (used_sessions >= sessions_buf.len) break;
            if (entry.state != .live or !entry.turn_open) continue;
            if (entry.project != project.index) continue;
            if (!session_has_drive_client(h, entry.session)) continue;
            sessions_buf[used_sessions] = entry.session;
            used_sessions += 1;
        }
        out[count] = .{
            .index = project.index,
            .db = project.db,
            .interactive_sessions = sessions_buf[start..used_sessions],
        };
        count += 1;
    }
    return out[0..count];
}

fn session_has_drive_client(h: *Host, session: []const u8) bool {
    if (session.len == 0) return false;
    for (h.clients, 0..) |*client_entry, client_slot| {
        if (!client_entry.live) continue;
        if (@backingInt(client_entry.level) < @backingInt(host.Level.drive)) continue;
        if (host.find_sub(h, @intCast(client_slot), session) != null) return true;
    }
    return false;
}

fn owner_is_interactive(owner: []const u8, interactive_sessions: []const []const u8) bool {
    const session = if (std.mem.startsWith(u8, owner, "sup:")) owner[4..] else owner;
    if (session.len == 0) return false;
    for (interactive_sessions) |live_session| {
        if (std.mem.eql(u8, live_session, session)) return true;
    }
    return false;
}

fn host_ring(context: *anyopaque, project_index: u32, who: []const u8) void {
    const h: *Host = @ptrCast(@alignCast(context));
    if (project_index >= h.workers.len) return;
    const project = &h.workers[project_index];
    if (!project.open) return;
    const bell = if (h.bell) |*b| b else return;
    var ports_buffer: [BELL_PORTS_MAX]u16 = undefined;
    const ports = workers_db.bell_ports(project.db, who, &ports_buffer) catch return;
    for (ports) |port| {
        if (port != bell.port()) bell.ring(h.io, port);
    }
}

fn host_net_updated(
    context: *anyopaque,
    project_index: u32,
    data: *const protocol.XNetUpdatedData,
) void {
    const h: *Host = @ptrCast(@alignCast(context));
    host.net_updated(h, project_index, data);
}

fn host_drive_runner(
    context: *anyopaque,
    project_index: u32,
    owner: []const u8,
    run_id: []const u8,
) bool {
    const h: *Host = @ptrCast(@alignCast(context));
    const session = if (std.mem.startsWith(u8, owner, "sup:")) owner[4..] else owner;
    if (session.len == 0) return false;
    for (h.runners, 0..) |entry, slot| {
        if (entry.state != .live or !entry.ready or entry.turn_open) continue;
        if (entry.project != project_index) continue;
        if (std.mem.eql(u8, entry.session, session)) {
            return host.runners.send_net_drive(h, @intCast(slot), run_id);
        }
    }
    return false;
}

/// True when an open op needs the owner's runner: a `bash` or `check`, or a `worker` with no run
/// yet (the runner loop starts it; docs/workers.md, the net log). A worker that runs settles here.
fn has_open_runner_op(scratch: Allocator, db: Db, run: *const engine.Run, owner: []const u8) bool {
    for (run.ops.items) |op| {
        if (op.res.len > 0) continue;
        switch (run.handler_of(op)) {
            .bash, .check => return true,
            .worker => {
                // A failed lookup dispatches: the runner's start finds the run by its request id.
                const op_id = run.op_id(scratch, op.number) catch return true;
                var id_buf: [19]u8 = undefined;
                const expected_run_id = run_module.request_run_id(&id_buf, owner, op_id);
                const row = workers_db.run_get(db, scratch, expected_run_id) catch return true;
                if (row == null) return true;
            },
            else => {},
        }
    }
    return false;
}

fn wire_state(state: net_store.RunState) protocol.XNetRunState {
    return switch (state) {
        .running => .running,
        .paused => .paused,
        .failed => .failed,
        .stopped => .stopped,
        .ended => .ended,
    };
}

fn update_kind(state: net_store.RunState, settled: bool) protocol.XNetEventKind {
    return switch (state) {
        .ended => .ended,
        .failed => .failed,
        .stopped => .stopped,
        .paused => .paused,
        .running => if (settled) .settled else .fired,
    };
}

fn contains_u32(slice: []const u32, wanted: u32) bool {
    for (slice) |item| {
        if (item == wanted) return true;
    }
    return false;
}

fn is_contention_error(err: engine.Error) bool {
    return switch (err) {
        error.Busy, error.Sqlite => true,
        else => false,
    };
}
