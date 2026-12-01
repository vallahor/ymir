//! The net log in project.db (docs/nets.md, "The net log"): one `net_run` row per run and its
//! events in `net_event`, `seq` from 1 with no gap. Each append is one transaction: the event
//! row and the run's state go in together, so a crash keeps a whole commit or none of it.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const store = @import("../store/store.zig");
const schema = store.schema;
const Db = store.Db;

pub const Error = store.OpenError || Allocator.Error;

/// The live runs of one project at one time (docs/nets.md, lesson 138).
pub const LIVE_RUNS_MAX: u32 = 16;
/// The events one load takes: a checkpoint comes before `history` events.
pub const EVENTS_MAX: u32 = 100_000 + 2;

pub const RunState = enum { running, paused, failed, stopped, ended };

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
