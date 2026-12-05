//! The net log in project.db (docs/workers.md, "The net log"): one `net_run` row per run and its
//! events in `net_event`, `seq` from 1 with no gap. Each append is one transaction: the event
//! row and the run's state go in together, so a crash keeps a whole commit or none of it.
const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const store = @import("../store/store.zig");
const schema = store.schema;
const Db = store.Db;

pub const Error = store.OpenError || Allocator.Error || error{TooManyRuns};

/// The live runs of one project at one time (docs/workers.md, lesson 138).
pub const LIVE_RUNS_MAX: u32 = 16;
/// Default lease duration of one driver's exclusive claim on a net run (5 minutes).
pub const CLAIM_LEASE_MS: i64 = 5 * 60 * std.time.ms_per_s;
/// Maximum length in bytes of a run id or holder token stored in `net_claim`.
pub const CLAIM_ID_MAX: usize = 128;

var claim_seq: std.atomic.Value(u64) = .init(1);
/// The events one load takes: a checkpoint comes before `history` events.
pub const EVENTS_MAX: u32 = 100_000 + 2;
/// The default and maximum rows that `list_runs` returns.
pub const LIST_LIMIT_DEFAULT: u32 = 100;
pub const LIST_LIMIT_MAX: u32 = 500;
/// The default and maximum log entries that `recent_events` returns.
pub const LOG_LIMIT_DEFAULT: u32 = 100;
pub const LOG_LIMIT_MAX: u32 = 1000;

pub const RunState = enum { running, paused, failed, stopped, ended };

pub const RunSummary = struct {
    run: []const u8,
    name: []const u8,
    owner: []const u8,
    state: RunState,
    started: i64,
    updated: i64,
};

pub const EventKind = enum {
    started,
    fired,
    settled,
    failed,
    edited,
    paused,
    resumed,
    stopped,
    ended,
    checkpoint,
    /// A msg put a token on an inbox place.
    messaged,
};

pub const Event = struct {
    seq: u32,
    at_ms: i64,
    kind: EventKind,
    /// The event data as JSON, in the arena of the load.
    data: []const u8,
};

/// Makes the tables on first use; the version of project.db stays.
pub fn ensure(db: Db) store.OpenError!void {
    var refusal: store.Refusal = .{};
    try store.ensure(db, schema.in_place.net_run, &refusal);
    try store.ensure(db, schema.in_place.net_event, &refusal);
    try store.ensure(db, schema.in_place.net_claim, &refusal);
}

/// The runs that are `running` or `paused`, or `failed`: they still hold a marking.
pub fn live_count(db: Db) Error!u32 {
    try ensure(db);
    var statement = try db.prepare("SELECT count(*) FROM net_run " ++
        "WHERE state IN ('running','paused','failed')");
    defer statement.finalize();
    if (!try statement.step()) return 0;
    return std.math.lossyCast(u32, statement.column_int(0));
}

/// The ids of the runs that recovery folds: `running` or `paused`, oldest first.
pub fn recoverable(db: Db, arena: Allocator) Error![]const []const u8 {
    try ensure(db);
    var statement = try db.prepare("SELECT id FROM net_run WHERE state IN ('running','paused') " ++
        "ORDER BY started, id");
    defer statement.finalize();
    var ids: std.ArrayList([]const u8) = .empty;
    var rows: u32 = 0;
    while (rows < LIVE_RUNS_MAX) : (rows += 1) {
        if (!try statement.step()) break;
        try ids.append(arena, try arena.dupe(u8, statement.column_text(0)));
    }
    if (rows == LIVE_RUNS_MAX and try statement.step()) return error.TooManyRuns;
    return ids.items;
}

pub const Append = struct {
    run: []const u8,
    seq: u32,
    at_ms: i64,
    kind: EventKind,
    data: []const u8,
    /// The state of the run after the event.
    state: RunState,
    /// For `started` only: the net name and the owner session.
    name: []const u8 = "",
    owner: []const u8 = "",
};

/// Commits one event and the run's state in one transaction. A `seq` that is not the next one
/// fails (the primary key), and nothing changes.
pub fn append(db: Db, event: Append) Error!void {
    assert(event.seq >= 1);
    if (event.seq == 1) assert(event.kind == .started);
    try ensure(db);
    try db.begin_immediate();
    errdefer db.rollback();
    if (event.kind == .started) {
        if (event.state == .running or event.state == .paused or event.state == .failed) {
            var count_stmt = try db.prepare("SELECT count(*) FROM net_run " ++
                "WHERE state IN ('running','paused','failed')");
            defer count_stmt.finalize();
            if (try count_stmt.step()) {
                if (std.math.lossyCast(u32, count_stmt.column_int(0)) >= LIVE_RUNS_MAX) {
                    return error.TooManyRuns;
                }
            }
        }
        var insert = try db.prepare("INSERT INTO net_run (id, name, owner, state, started, " ++
            "updated) VALUES (?1, ?2, ?3, ?4, ?5, ?5)");
        defer insert.finalize();
        try insert.bind_text(1, event.run);
        try insert.bind_text(2, event.name);
        try insert.bind_text(3, event.owner);
        try insert.bind_text(4, @tagName(event.state));
        try insert.bind_int(5, event.at_ms);
        _ = try insert.step();
    } else {
        var update = try db.prepare("UPDATE net_run SET state = ?2, updated = ?3 WHERE id = ?1");
        defer update.finalize();
        try update.bind_text(1, event.run);
        try update.bind_text(2, @tagName(event.state));
        try update.bind_int(3, event.at_ms);
        _ = try update.step();
    }
    var statement = try db.prepare("INSERT INTO net_event (run, seq, at, kind, data) " ++
        "VALUES (?1, ?2, ?3, ?4, ?5)");
    defer statement.finalize();
    try statement.bind_text(1, event.run);
    try statement.bind_int(2, event.seq);
    try statement.bind_int(3, event.at_ms);
    try statement.bind_text(4, @tagName(event.kind));
    try statement.bind_text(5, event.data);
    _ = try statement.step();
    try db.commit();
}

pub const Loaded = struct {
    /// The events from the last checkpoint (or from `started`), in seq order.
    events: []const Event,
    /// The last seq of the run; 0: no run.
    last_seq: u32,
};

/// The events that a fold of `run` needs: from its last checkpoint, else from seq 1.
pub fn load(db: Db, arena: Allocator, run: []const u8) Error!Loaded {
    try ensure(db);
    var statement = try db.prepare("SELECT seq, at, kind, data FROM net_event WHERE run = ?1 " ++
        "AND seq >= coalesce((SELECT max(seq) FROM net_event WHERE run = ?1 " ++
        "AND kind = 'checkpoint'), 1) ORDER BY seq");
    defer statement.finalize();
    try statement.bind_text(1, run);
    var events: std.ArrayList(Event) = .empty;
    var rows: u32 = 0;
    var last_seq: u32 = 0;
    while (rows < EVENTS_MAX) : (rows += 1) {
        if (!try statement.step()) break;
        const seq = std.math.cast(u32, statement.column_int(0)) orelse return error.Mismatch;
        // A gap is a broken log: the fold would skip a commit.
        if (last_seq != 0 and seq != last_seq + 1) return error.Mismatch;
        const kind = std.meta.stringToEnum(EventKind, statement.column_text(2)) orelse
            return error.Mismatch;
        try events.append(arena, .{
            .seq = seq,
            .at_ms = statement.column_int(1),
            .kind = kind,
            .data = try arena.dupe(u8, statement.column_text(3)),
        });
        last_seq = seq;
    } else return error.Mismatch;
    return .{ .events = events.items, .last_seq = last_seq };
}

/// Lists net runs in project.db, most recently updated first, optionally filtered by `state`.
pub fn list_runs(
    db: Db,
    arena: Allocator,
    state: ?RunState,
    limit: u32,
) Error![]const RunSummary {
    assert(limit >= 1 and limit <= LIST_LIMIT_MAX);
    try ensure(db);
    var statement = if (state != null)
        try db.prepare("SELECT id, name, owner, state, started, updated FROM net_run " ++
            "WHERE state = ?1 ORDER BY updated DESC, id DESC LIMIT ?2")
    else
        try db.prepare("SELECT id, name, owner, state, started, updated FROM net_run " ++
            "ORDER BY updated DESC, id DESC LIMIT ?1");
    defer statement.finalize();
    if (state) |wanted| {
        try statement.bind_text(1, @tagName(wanted));
        try statement.bind_int(2, limit);
    } else {
        try statement.bind_int(1, limit);
    }
    var runs: std.ArrayList(RunSummary) = .empty;
    var rows: u32 = 0;
    while (rows < limit) : (rows += 1) {
        if (!try statement.step()) break;
        const parsed_state = std.meta.stringToEnum(RunState, statement.column_text(3)) orelse
            return error.Mismatch;
        try runs.append(arena, .{
            .run = try arena.dupe(u8, statement.column_text(0)),
            .name = try arena.dupe(u8, statement.column_text(1)),
            .owner = try arena.dupe(u8, statement.column_text(2)),
            .state = parsed_state,
            .started = statement.column_int(4),
            .updated = statement.column_int(5),
        });
    }
    return runs.items;
}

/// The `net_run` summary row for `run`, or null if no such run exists.
pub fn get_run(db: Db, arena: Allocator, run: []const u8) Error!?RunSummary {
    try ensure(db);
    var statement = try db.prepare("SELECT id, name, owner, state, started, updated " ++
        "FROM net_run WHERE id = ?1");
    defer statement.finalize();
    try statement.bind_text(1, run);
    if (!try statement.step()) return null;
    const parsed_state = std.meta.stringToEnum(RunState, statement.column_text(3)) orelse
        return error.Mismatch;
    return .{
        .run = try arena.dupe(u8, statement.column_text(0)),
        .name = try arena.dupe(u8, statement.column_text(1)),
        .owner = try arena.dupe(u8, statement.column_text(2)),
        .state = parsed_state,
        .started = statement.column_int(4),
        .updated = statement.column_int(5),
    };
}

/// The most recent `limit` log events of `run`, in ascending `seq` order for history and replay.
pub fn recent_events(db: Db, arena: Allocator, run: []const u8, limit: u32) Error![]const Event {
    assert(limit >= 1 and limit <= LOG_LIMIT_MAX);
    try ensure(db);
    var statement = try db.prepare(
        "SELECT seq, at, kind, data FROM (" ++
            "SELECT seq, at, kind, data FROM net_event WHERE run = ?1 ORDER BY seq DESC LIMIT ?2" ++
            ") ORDER BY seq ASC",
    );
    defer statement.finalize();
    try statement.bind_text(1, run);
    try statement.bind_int(2, limit);
    var events: std.ArrayList(Event) = .empty;
    var rows: u32 = 0;
    while (rows < limit) : (rows += 1) {
        if (!try statement.step()) break;
        const seq = std.math.cast(u32, statement.column_int(0)) orelse return error.Mismatch;
        const kind = std.meta.stringToEnum(EventKind, statement.column_text(2)) orelse
            return error.Mismatch;
        try events.append(arena, .{
            .seq = seq,
            .at_ms = statement.column_int(1),
            .kind = kind,
            .data = try arena.dupe(u8, statement.column_text(3)),
        });
    }
    return events.items;
}

/// Exclusive cross-process driver claim backed by the `net_claim` table in `project.db`.
pub const Claim = struct {
    db: Db,
    run_buf: [CLAIM_ID_MAX]u8 = undefined,
    run_len: u8 = 0,
    holder_buf: [CLAIM_ID_MAX]u8 = undefined,
    holder_len: u8 = 0,

    pub fn run_id(self: *const Claim) []const u8 {
        return self.run_buf[0..self.run_len];
    }

    pub fn holder(self: *const Claim) []const u8 {
        return self.holder_buf[0..self.holder_len];
    }

    /// Releases this claim only if the row is still held by this holder token.
    pub fn release(self: Claim) void {
        const run = self.run_buf[0..self.run_len];
        const owner = self.holder_buf[0..self.holder_len];
        release_claim_inner(self.db, run, owner) catch |err| {
            std.log.warn("net: claim release for {s} failed: {t}", .{ run, err });
        };
    }
};

fn process_id() u32 {
    if (builtin.os.tag == .windows) return std.os.windows.GetCurrentProcessId();
    return @intCast(std.c.getpid());
}

fn next_holder_id(buf: *[CLAIM_ID_MAX]u8, now_ms: i64) []const u8 {
    const seq = claim_seq.fetchAdd(1, .monotonic);
    // "p{u32}:{i64}:{u64}" is at most 1 + 10 + 1 + 20 + 1 + 20 = 53 bytes (<= CLAIM_ID_MAX).
    return std.mem.print(buf, "p{d}:{d}:{d}", .{ process_id(), now_ms, seq }) catch unreachable;
}

/// Acquires an exclusive cross-process claim for `run_id` using a generated holder token and
/// `CLAIM_LEASE_MS`. Returns null when another driver holds a live lease.
pub fn claim_run(db: Db, run_id: []const u8, now_ms: i64) Error!?Claim {
    var holder_buf: [CLAIM_ID_MAX]u8 = undefined;
    const holder_id = next_holder_id(&holder_buf, now_ms);
    return claim_run_with(db, run_id, holder_id, now_ms, CLAIM_LEASE_MS);
}

/// Acquires an exclusive cross-process claim for `run_id` under `holder_id` for `lease_ms`.
/// Returns null when another driver holds an unexpired lease or `run_id` exceeds `CLAIM_ID_MAX`.
pub fn claim_run_with(
    db: Db,
    run_id: []const u8,
    holder_id: []const u8,
    now_ms: i64,
    lease_ms: i64,
) Error!?Claim {
    assert(holder_id.len > 0 and holder_id.len <= CLAIM_ID_MAX);
    assert(lease_ms > 0);
    if (run_id.len == 0 or run_id.len > CLAIM_ID_MAX) return null;
    try ensure(db);
    const expires_ms = now_ms +| lease_ms;
    try db.begin_immediate();
    errdefer db.rollback();
    {
        var insert = try db.prepare(
            "INSERT OR IGNORE INTO net_claim (run, holder, claimed, expires) " ++
                "VALUES (?1, ?2, ?3, ?4)",
        );
        defer insert.finalize();
        try insert.bind_text(1, run_id);
        try insert.bind_text(2, holder_id);
        try insert.bind_int(3, now_ms);
        try insert.bind_int(4, expires_ms);
        _ = try insert.step();
    }
    var won = db.changes() == 1;
    if (!won) {
        var update = try db.prepare(
            "UPDATE net_claim SET holder = ?2, claimed = ?3, expires = ?4 " ++
                "WHERE run = ?1 AND expires <= ?3",
        );
        defer update.finalize();
        try update.bind_text(1, run_id);
        try update.bind_text(2, holder_id);
        try update.bind_int(3, now_ms);
        try update.bind_int(4, expires_ms);
        _ = try update.step();
        won = db.changes() == 1;
    }
    try db.commit();
    if (!won) return null;
    var claim: Claim = .{
        .db = db,
        .run_len = @intCast(run_id.len),
        .holder_len = @intCast(holder_id.len),
    };
    @memcpy(claim.run_buf[0..run_id.len], run_id);
    @memcpy(claim.holder_buf[0..holder_id.len], holder_id);
    return claim;
}

/// Extends an active claim's lease if still owned by `claim.holder()`. Returns false if lost.
pub fn renew_claim(claim: *const Claim, now_ms: i64, lease_ms: i64) Error!bool {
    assert(lease_ms > 0);
    try ensure(claim.db);
    const expires_ms = now_ms +| lease_ms;
    try claim.db.begin_immediate();
    errdefer claim.db.rollback();
    var stmt = try claim.db.prepare(
        "UPDATE net_claim SET expires = ?3 WHERE run = ?1 AND holder = ?2",
    );
    defer stmt.finalize();
    try stmt.bind_text(1, claim.run_id());
    try stmt.bind_text(2, claim.holder());
    try stmt.bind_int(3, expires_ms);
    _ = try stmt.step();
    const kept = claim.db.changes() == 1;
    try claim.db.commit();
    return kept;
}

fn release_claim_inner(db: Db, run_id: []const u8, holder_id: []const u8) store.OpenError!void {
    try db.begin_immediate();
    errdefer db.rollback();
    var stmt = try db.prepare("DELETE FROM net_claim WHERE run = ?1 AND holder = ?2");
    defer stmt.finalize();
    try stmt.bind_text(1, run_id);
    try stmt.bind_text(2, holder_id);
    _ = try stmt.step();
    try db.commit();
}

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "nets store: list_runs, get_run and recent_events order and filter rows" {
    const testing = std.testing;
    var refusal: store.Refusal = .{};
    var db = try store.open(.project, ":memory:", .read_write, &refusal);
    defer db.close();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqual(@as(usize, 0), (try list_runs(db, arena, null, 10)).len);
    try testing.expect((try get_run(db, arena, "missing")) == null);

    try append(db, .{
        .run = "net_a",
        .seq = 1,
        .at_ms = 100,
        .kind = .started,
        .data = "{}",
        .state = .running,
        .name = "alpha",
        .owner = "s_1",
    });
    try append(db, .{
        .run = "net_b",
        .seq = 1,
        .at_ms = 200,
        .kind = .started,
        .data = "{}",
        .state = .running,
        .name = "beta",
        .owner = "s_2",
    });
    try append(db, .{
        .run = "net_a",
        .seq = 2,
        .at_ms = 300,
        .kind = .paused,
        .data = "{\"author\":\"u\"}",
        .state = .paused,
    });
    try append(db, .{
        .run = "net_a",
        .seq = 3,
        .at_ms = 400,
        .kind = .fired,
        .data = "{\"transition\":\"t1\"}",
        .state = .paused,
    });

    const all = try list_runs(db, arena, null, 10);
    try testing.expectEqual(@as(usize, 2), all.len);
    try testing.expectEqualStrings("net_a", all[0].run);
    try testing.expectEqual(RunState.paused, all[0].state);
    try testing.expectEqual(@as(i64, 100), all[0].started);
    try testing.expectEqual(@as(i64, 400), all[0].updated);
    try testing.expectEqualStrings("net_b", all[1].run);

    const paused = try list_runs(db, arena, .paused, 10);
    try testing.expectEqual(@as(usize, 1), paused.len);
    try testing.expectEqualStrings("net_a", paused[0].run);

    const one = (try get_run(db, arena, "net_b")).?;
    try testing.expectEqualStrings("beta", one.name);
    try testing.expectEqualStrings("s_2", one.owner);

    const recent = try recent_events(db, arena, "net_a", 2);
    try testing.expectEqual(@as(usize, 2), recent.len);
    try testing.expectEqual(@as(u32, 2), recent[0].seq);
    try testing.expectEqual(EventKind.paused, recent[0].kind);
    try testing.expectEqual(@as(u32, 3), recent[1].seq);
    try testing.expectEqual(EventKind.fired, recent[1].kind);
}

test "nets store: LIVE_RUNS_MAX returns TooManyRuns instead of silently dropping" {
    const testing = std.testing;
    var refusal: store.Refusal = .{};
    var db = try store.open(.project, ":memory:", .read_write, &refusal);
    defer db.close();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var id_buf: [24]u8 = undefined;
    for (0..LIVE_RUNS_MAX) |index| {
        const run_id = try std.mem.print(&id_buf, "net_live_{d}", .{index});
        try append(db, .{
            .run = run_id,
            .seq = 1,
            .at_ms = @intCast(100 + index),
            .kind = .started,
            .data = "{}",
            .state = .running,
            .name = "alpha",
            .owner = "s_1",
        });
    }
    try testing.expectEqual(LIVE_RUNS_MAX, try live_count(db));
    try testing.expectEqual(@as(usize, LIVE_RUNS_MAX), (try recoverable(db, arena)).len);

    // A 17th live run through append must fail with TooManyRuns instead of silently inserting.
    try testing.expectError(error.TooManyRuns, append(db, .{
        .run = "net_live_over",
        .seq = 1,
        .at_ms = 999,
        .kind = .started,
        .data = "{}",
        .state = .running,
        .name = "alpha",
        .owner = "s_1",
    }));

    // If a 17th recoverable row exists in the table, recoverable must report TooManyRuns.
    try db.exec("INSERT INTO net_run (id, name, owner, state, started, updated) " ++
        "VALUES ('net_sql_over', 'alpha', 's_1', 'running', 999, 999)");
    try testing.expectError(error.TooManyRuns, recoverable(db, arena));
}

test "nets store: two db handles on one file claim the same run and one wins" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [256]u8 = undefined;
    const path = try std.mem.printSentinel(
        &path_buf,
        ".zig-cache/tmp/{s}/project.db",
        .{&tmp.sub_path},
        0,
    );
    var ref1: store.Refusal = .{};
    var db1 = try store.open(.project, path, .read_write, &ref1);
    defer db1.close();
    var ref2: store.Refusal = .{};
    var db2 = try store.open(.project, path, .read_write, &ref2);
    defer db2.close();

    // Handle 1 claims the run; handle 2 on the same file cannot claim it until released.
    const c1 = (try claim_run_with(db1, "nr_one", "proc_a", 1_000, 5_000)) orelse
        return error.TestUnexpectedResult;
    try testing.expect((try claim_run_with(db2, "nr_one", "proc_b", 2_000, 5_000)) == null);

    // Another run id is independent and can be claimed by handle 2.
    const other = (try claim_run_with(db2, "nr_two", "proc_b", 2_000, 5_000)) orelse
        return error.TestUnexpectedResult;
    other.release();

    // Releasing handle 1 lets handle 2 claim the run.
    c1.release();
    const c2 = (try claim_run_with(db2, "nr_one", "proc_b", 2_500, 5_000)) orelse
        return error.TestUnexpectedResult;
    try testing.expect((try claim_run_with(db1, "nr_one", "proc_a", 7_499, 5_000)) == null);

    // Once c2's lease expires (at 7_500), handle 1 takes over conditionally.
    const c3 = (try claim_run_with(db1, "nr_one", "proc_a2", 7_500, 5_000)) orelse
        return error.TestUnexpectedResult;
    defer c3.release();

    // Stale release by c2 must not remove c3's active claim.
    c2.release();
    try testing.expect((try claim_run_with(db2, "nr_one", "proc_b2", 8_000, 5_000)) == null);
    try testing.expect(try renew_claim(&c3, 8_000, 5_000));
}
