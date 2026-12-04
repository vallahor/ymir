//! The net log in project.db (docs/workers.md, "The net log"): one `net_run` row per run and its
//! events in `net_event`, `seq` from 1 with no gap. Each append is one transaction: the event
//! row and the run's state go in together, so a crash keeps a whole commit or none of it.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const store = @import("../store/store.zig");
const schema = store.schema;
const Db = store.Db;

pub const Error = store.OpenError || Allocator.Error;

/// The live runs of one project at one time (docs/workers.md, lesson 138).
pub const LIVE_RUNS_MAX: u32 = 16;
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
