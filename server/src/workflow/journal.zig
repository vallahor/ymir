//! Durable workflow step journal (`workflow_step` in `project.db`).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const sqlite = @import("../store/sqlite.zig");
const store = @import("../store/store.zig");
const schema = @import("../store/schema.zig");

pub const Db = sqlite.Db;
pub const Error = sqlite.Error || store.OpenError || error{ OutOfMemory, BadRow };

/// Maximum steps loaded for one workflow run.
pub const STEPS_MAX: u32 = 4096;

pub const Verb = enum {
    code,
    fix,
    investigate,
    design,
    docs,
    review,
    eval,
    rework,
    specialist,
    start,
    wait,
    sleep,
    check,
    gate,
    cleanup,
    integrate,
    handoff,
    decide,
};

pub const State = enum {
    pending,
    running,
    done,
    failed,
};

pub const Cause = enum {
    none,
    host_restart,
    child_failed,
    refused,
    @"error",

    pub fn to_sql(cause: Cause) []const u8 {
        return switch (cause) {
            .none => "",
            else => @tagName(cause),
        };
    }

    pub fn from_sql(text: []const u8) error{BadRow}!Cause {
        if (text.len == 0) return .none;
        return std.meta.stringToEnum(Cause, text) orelse error.BadRow;
    }
};

pub const StepRef = struct {
    run: []const u8,
    n: u32,
};

pub const Step = struct {
    run: []const u8,
    n: u32,
    verb: Verb,
    args_hash: []const u8,
    input: []const u8,
    state: State,
    child: []const u8,
    result: ?[]const u8,
    cause: Cause,
    log: []const u8,
    attempt: u32,
    created: i64,
    ended: i64,
};

pub const Outcome = union(enum) {
    done: []const u8,
    failed: struct {
        cause: Cause,
        result: []const u8,
    },
};

pub fn ensure(db: Db) Error!void {
    var refusal: store.Refusal = .{};
    try store.ensure(db, schema.in_place.workflow_step, &refusal);
}

/// 16 lowercase hex digits of Wyhash over the canonical JSON input.
pub fn hash_args(input_json: []const u8, buf: *[16]u8) []const u8 {
    const h = std.hash.Wyhash.hash(0, input_json);
    const out = std.fmt.bufPrint(buf, "{x:0>16}", .{h}) catch unreachable;
    assert(out.len == 16);
    return out;
}

pub fn journal_begin(
    db: Db,
    owner: []const u8,
    verb: Verb,
    input_json: []const u8,
    now_ms: i64,
) Error!StepRef {
    assert(owner.len > 0);
    try ensure(db);
    var hash_buf: [16]u8 = undefined;
    const args_hash = hash_args(input_json, &hash_buf);

    // BEGIN IMMEDIATE takes the write lock first, so the busy timeout applies. A read
    // that a write upgrades gets SQLITE_BUSY at once when another connection writes.
    try db.begin_immediate();
    errdefer db.rollback();
    const next_n = next: {
        var next_stmt = try db.prepare(
            "SELECT coalesce(MAX(n), 0) + 1 FROM workflow_step WHERE run = ?1",
        );
        defer next_stmt.finalize();
        try next_stmt.bind_text(1, owner);
        if (!try next_stmt.step()) return error.BadRow;
        break :next std.math.cast(u32, next_stmt.column_int(0)) orelse return error.BadRow;
    };
    assert(next_n >= 1);
    {
        var ins = try db.prepare(
            "INSERT INTO workflow_step (run, n, verb, args_hash, input, state, child, result, " ++
                "cause, log, attempt, created, ended) " ++
                "VALUES (?1, ?2, ?3, ?4, ?5, 'running', '', NULL, '', '', 1, ?6, 0)",
        );
        defer ins.finalize();
        try ins.bind_text(1, owner);
        try ins.bind_int(2, next_n);
        try ins.bind_text(3, @tagName(verb));
        try ins.bind_text(4, args_hash);
        try ins.bind_text(5, input_json);
        try ins.bind_int(6, now_ms);
        _ = try ins.step();
    }
    try db.commit();
    return .{ .run = owner, .n = next_n };
}

pub fn journal_child(db: Db, ref: StepRef, child: []const u8) Error!void {
    assert(ref.run.len > 0 and ref.n >= 1);
    try ensure(db);
    var stmt = try db.prepare(
        "UPDATE workflow_step SET child = ?3 WHERE run = ?1 AND n = ?2",
    );
    defer stmt.finalize();
    try stmt.bind_text(1, ref.run);
    try stmt.bind_int(2, ref.n);
    try stmt.bind_text(3, child);
    _ = try stmt.step();
}

pub fn journal_end(db: Db, ref: StepRef, outcome: Outcome, now_ms: i64) Error!void {
    assert(ref.run.len > 0 and ref.n >= 1);
    try ensure(db);
    var stmt = try db.prepare(
        "UPDATE workflow_step SET state = ?3, result = ?4, cause = ?5, ended = ?6 " ++
            "WHERE run = ?1 AND n = ?2",
    );
    defer stmt.finalize();
    try stmt.bind_text(1, ref.run);
    try stmt.bind_int(2, ref.n);
    switch (outcome) {
        .done => |res| {
            try stmt.bind_text(3, @tagName(State.done));
            try stmt.bind_text(4, res);
            try stmt.bind_text(5, Cause.none.to_sql());
        },
        .failed => |f| {
            try stmt.bind_text(3, @tagName(State.failed));
            try stmt.bind_text(4, f.result);
            try stmt.bind_text(5, f.cause.to_sql());
        },
    }
    try stmt.bind_int(6, now_ms);
    _ = try stmt.step();
}

/// Marks a cut step for an in-place retry (attempt + 1, state running) and returns the new attempt.
pub fn journal_retry(db: Db, ref: StepRef, now_ms: i64) Error!u32 {
    assert(ref.run.len > 0 and ref.n >= 1);
    try ensure(db);
    // One write transaction: the read of the new attempt sees this update only.
    try db.begin_immediate();
    errdefer db.rollback();
    {
        var upd = try db.prepare(
            "UPDATE workflow_step SET attempt = attempt + 1, state = 'running', cause = '', " ++
                "result = NULL, ended = 0, created = ?3 WHERE run = ?1 AND n = ?2",
        );
        defer upd.finalize();
        try upd.bind_text(1, ref.run);
        try upd.bind_int(2, ref.n);
        try upd.bind_int(3, now_ms);
        _ = try upd.step();
    }
    const attempt = attempt: {
        var sel = try db.prepare("SELECT attempt FROM workflow_step WHERE run = ?1 AND n = ?2");
        defer sel.finalize();
        try sel.bind_text(1, ref.run);
        try sel.bind_int(2, ref.n);
        if (!try sel.step()) return error.BadRow;
        break :attempt std.math.cast(u32, sel.column_int(0)) orelse return error.BadRow;
    };
    try db.commit();
    return attempt;
}

pub fn journal_state(db: Db, ref: StepRef) Error!?State {
    if (ref.run.len == 0 or ref.n == 0) return null;
    try ensure(db);
    var stmt = try db.prepare(
        "SELECT state FROM workflow_step WHERE run = ?1 AND n = ?2",
    );
    defer stmt.finalize();
    try stmt.bind_text(1, ref.run);
    try stmt.bind_int(2, ref.n);
    if (!try stmt.step()) return null;
    return std.meta.stringToEnum(State, stmt.column_text(0)) orelse error.BadRow;
}

pub fn journal_mark_running(db: Db, ref: StepRef) Error!void {
    assert(ref.run.len > 0 and ref.n >= 1);
    try ensure(db);
    var stmt = try db.prepare(
        "UPDATE workflow_step SET state = ?3 WHERE run = ?1 AND n = ?2",
    );
    defer stmt.finalize();
    try stmt.bind_text(1, ref.run);
    try stmt.bind_int(2, ref.n);
    try stmt.bind_text(3, @tagName(State.running));
    _ = try stmt.step();
}

pub fn journal_load(db: Db, arena: Allocator, owner: []const u8) Error![]Step {
    try ensure(db);
    var stmt = try db.prepare(
        "SELECT run, n, verb, args_hash, input, state, child, result, cause, log, " ++
            "attempt, created, ended FROM workflow_step WHERE run = ?1 ORDER BY n ASC",
    );
    defer stmt.finalize();
    try stmt.bind_text(1, owner);

    var list: std.ArrayList(Step) = .empty;
    var count: u32 = 0;
    while (try stmt.step()) : (count += 1) {
        if (count >= STEPS_MAX) break;
        const n = std.math.cast(u32, stmt.column_int(1)) orelse return error.BadRow;
        const verb = std.meta.stringToEnum(Verb, stmt.column_text(2)) orelse return error.BadRow;
        const state = std.meta.stringToEnum(State, stmt.column_text(5)) orelse return error.BadRow;
        const result: ?[]const u8 = if (stmt.column_type(7) == .null)
            null
        else
            try arena.dupe(u8, stmt.column_text(7));
        const cause = try Cause.from_sql(stmt.column_text(8));
        const attempt = std.math.cast(u32, stmt.column_int(10)) orelse return error.BadRow;
        try list.append(arena, .{
            .run = try arena.dupe(u8, stmt.column_text(0)),
            .n = n,
            .verb = verb,
            .args_hash = try arena.dupe(u8, stmt.column_text(3)),
            .input = try arena.dupe(u8, stmt.column_text(4)),
            .state = state,
            .child = try arena.dupe(u8, stmt.column_text(6)),
            .result = result,
            .cause = cause,
            .log = try arena.dupe(u8, stmt.column_text(9)),
            .attempt = attempt,
            .created = stmt.column_int(11),
            .ended = stmt.column_int(12),
        });
    }
    return list.items;
}
