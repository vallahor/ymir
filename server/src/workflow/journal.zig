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
/// Maximum bounded retries when a workflow journal write hits transient `SQLITE_BUSY`.
pub const BUSY_RETRY_MAX: u32 = 4;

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
    inspect_tree,
    gate,
    cleanup,
    integrate,
    handoff,
    decide,
    workflow,
    msg,
    cancel,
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
    failed_after_side_effect,
    source_revision_changed,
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

pub const SideEffectKind = enum {
    none,
    child_started,
    mail_sent,
    git_mutation,
    cleanup_mutation,
    external_verb,

    pub fn to_sql(kind: SideEffectKind) []const u8 {
        return switch (kind) {
            .none => "",
            else => @tagName(kind),
        };
    }

    pub fn from_sql(text: []const u8) error{BadRow}!SideEffectKind {
        if (text.len == 0) return .none;
        return std.meta.stringToEnum(SideEffectKind, text) orelse error.BadRow;
    }
};

pub const RetryDecision = enum {
    retry,
    fail_after_side_effect,
    exhausted,
};

pub const SourceRevision = enum {
    latest,
    pinned,

    pub fn parse(text: []const u8) error{InvalidSourceRevision}!SourceRevision {
        if (text.len == 0) return .latest;
        return std.meta.stringToEnum(SourceRevision, text) orelse error.InvalidSourceRevision;
    }

    pub fn to_sql(rev: SourceRevision) []const u8 {
        return @tagName(rev);
    }

    pub fn from_sql(text: []const u8) error{BadRow}!SourceRevision {
        return std.meta.stringToEnum(SourceRevision, text) orelse error.BadRow;
    }
};

pub const StepRef = struct {
    run: []const u8,
    n: u32,
};

pub const StepGuard = struct {
    safe_to_repeat: bool = false,
    side_effect: SideEffectKind = .none,
    side_effect_detail: []const u8 = "",
    side_effect_at: i64 = 0,

    pub fn has_side_effect(guard: StepGuard) bool {
        return switch (guard.side_effect) {
            .none => false,
            .child_started,
            .mail_sent,
            .git_mutation,
            .cleanup_mutation,
            .external_verb,
            => true,
        };
    }
};

/// What a `check` step found. A project with no check command skips the step.
pub const CheckStatus = enum { passed, failed, skipped };

/// Maximum bytes of the check output that `check_note` shows.
pub const CHECK_NOTE_BYTES_MAX: usize = 240;

/// One line about the `check` step `n` that did not pass, from its stored `result`; "" when it
/// passed. A result of an older server has no `status`: its `ok` decides.
pub fn check_note(arena: Allocator, n: u32, result: []const u8) Allocator.Error![]const u8 {
    if (result.len == 0) return "";
    const parsed = std.json.parseFromSliceLeaky(
        struct {
            ok: bool = false,
            status: ?CheckStatus = null,
            summary: []const u8 = "",
            exit: ?i32 = null,
        },
        arena,
        result,
        .{ .ignore_unknown_fields = true },
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return "",
    };
    const trimmed = std.mem.trim(u8, parsed.summary, &std.ascii.whitespace);
    const line_end = std.mem.findScalar(u8, trimmed, '\n') orelse trimmed.len;
    var end = @min(line_end, CHECK_NOTE_BYTES_MAX);
    while (end > 0 and end < trimmed.len and trimmed[end] & 0xC0 == 0x80) end -= 1;
    const line = std.mem.trimEnd(u8, trimmed[0..end], &std.ascii.whitespace);
    return switch (parsed.status orelse if (parsed.ok) CheckStatus.passed else .failed) {
        .passed => "",
        .skipped => arena.print("check step {d} skipped: {s}", .{ n, line }),
        .failed => if (parsed.exit) |exit|
            arena.print("check step {d} failed (exit {d}): {s}", .{ n, exit, line })
        else
            arena.print("check step {d} failed: {s}", .{ n, line }),
    };
}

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
    safe_to_repeat: bool = false,
    side_effect: SideEffectKind = .none,
    side_effect_detail: []const u8 = "",
    side_effect_at: i64 = 0,

    pub fn has_side_effect(step: Step) bool {
        return switch (step.side_effect) {
            .none => false,
            .child_started,
            .mail_sent,
            .git_mutation,
            .cleanup_mutation,
            .external_verb,
            => true,
        };
    }

    pub fn retry_decision(step: Step, max_attempts: u32) RetryDecision {
        return decide_retry(step.attempt, step.safe_to_repeat, step.side_effect, max_attempts);
    }
};

pub const RetryResult = union(enum) {
    retried: u32,
    failed_after_side_effect: SideEffectKind,
    exhausted: u32,
};

pub const RunMeta = struct {
    run: []const u8,
    owner_session: []const u8 = "",
    idempotency_key: []const u8 = "",
    enqueued_commit: []const u8 = "",
    source_revision: SourceRevision = .latest,
    created: i64 = 0,
};

pub const RegisterResult = union(enum) {
    created: RunMeta,
    existing: RunMeta,
};

pub const Outcome = union(enum) {
    done: []const u8,
    failed: struct {
        cause: Cause,
        result: []const u8,
    },
};

const workflow_step_guard_table: schema.Object = .{
    .name = "workflow_step_guard",
    .sql =
    \\CREATE TABLE workflow_step_guard (
    \\ run TEXT NOT NULL,
    \\ n INTEGER NOT NULL,
    \\ safe_to_repeat INTEGER NOT NULL DEFAULT 0 CHECK(safe_to_repeat IN (0, 1)),
    \\ side_effect TEXT NOT NULL DEFAULT '' CHECK(side_effect IN (
    \\  '','child_started','mail_sent','git_mutation','cleanup_mutation','external_verb')),
    \\ side_effect_detail TEXT NOT NULL DEFAULT '',
    \\ side_effect_at INTEGER NOT NULL DEFAULT 0,
    \\ PRIMARY KEY (run, n)) WITHOUT ROWID
    ,
};

const workflow_run_meta_table: schema.Object = .{
    .name = "workflow_run_meta",
    .sql =
    \\CREATE TABLE workflow_run_meta (
    \\ run TEXT PRIMARY KEY,
    \\ owner_session TEXT NOT NULL DEFAULT '',
    \\ idempotency_key TEXT NOT NULL DEFAULT '',
    \\ enqueued_commit TEXT NOT NULL DEFAULT '',
    \\ source_revision TEXT NOT NULL DEFAULT 'latest'
    \\  CHECK(source_revision IN ('latest','pinned')),
    \\ created INTEGER NOT NULL) WITHOUT ROWID
    ,
};

const workflow_run_meta_idem_index: schema.Object = .{
    .name = "workflow_run_meta_idem",
    .sql =
    \\CREATE UNIQUE INDEX workflow_run_meta_idem
    \\ ON workflow_run_meta (owner_session, idempotency_key)
    \\ WHERE idempotency_key != ''
    ,
};

fn decide_retry(
    attempt: u32,
    safe_to_repeat: bool,
    side_effect: SideEffectKind,
    max_attempts: u32,
) RetryDecision {
    const recorded = switch (side_effect) {
        .none => false,
        .child_started,
        .mail_sent,
        .git_mutation,
        .cleanup_mutation,
        .external_verb,
        => true,
    };
    if (recorded and !safe_to_repeat) return .fail_after_side_effect;
    if (attempt >= max_attempts) return .exhausted;
    return .retry;
}

/// Applies the project SQLite busy timeout to `db` so every workflow journal connection
/// waits out transient writer contention instead of failing immediately with `SQLITE_BUSY`.
pub fn configure_busy(db: Db) Error!void {
    try db.busy_timeout(store.BUSY_TIMEOUT_MS);
}

fn ensure_once(db: Db) Error!void {
    var refusal: store.Refusal = .{};
    try store.ensure(db, schema.in_place.workflow_step, &refusal);
    try store.ensure(db, workflow_step_guard_table, &refusal);
    try store.ensure(db, workflow_run_meta_table, &refusal);
    try store.ensure(db, workflow_run_meta_idem_index, &refusal);
}

pub fn ensure(db: Db) Error!void {
    try configure_busy(db);
    var attempt: u32 = 0;
    while (true) : (attempt += 1) {
        ensure_once(db) catch |err| {
            if (err == error.Busy and attempt + 1 < BUSY_RETRY_MAX) continue;
            return err;
        };
        return;
    }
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
    return journal_begin_with_policy(db, owner, verb, input_json, false, now_ms);
}

pub fn journal_begin_with_policy(
    db: Db,
    owner: []const u8,
    verb: Verb,
    input_json: []const u8,
    safe_to_repeat: bool,
    now_ms: i64,
) Error!StepRef {
    assert(owner.len > 0);
    try ensure(db);
    var hash_buf: [16]u8 = undefined;
    const args_hash = hash_args(input_json, &hash_buf);

    var attempt: u32 = 0;
    while (true) : (attempt += 1) {
        return journal_begin_once(
            db,
            owner,
            verb,
            args_hash,
            input_json,
            safe_to_repeat,
            now_ms,
        ) catch |err| {
            if (err == error.Busy and attempt + 1 < BUSY_RETRY_MAX) continue;
            return err;
        };
    }
}

fn journal_begin_once(
    db: Db,
    owner: []const u8,
    verb: Verb,
    args_hash: []const u8,
    input_json: []const u8,
    safe_to_repeat: bool,
    now_ms: i64,
) Error!StepRef {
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
    if (safe_to_repeat) {
        var guard_ins = try db.prepare(
            "INSERT INTO workflow_step_guard (run, n, safe_to_repeat, side_effect, " ++
                "side_effect_detail, side_effect_at) VALUES (?1, ?2, 1, '', '', 0)",
        );
        defer guard_ins.finalize();
        try guard_ins.bind_text(1, owner);
        try guard_ins.bind_int(2, next_n);
        _ = try guard_ins.step();
    }
    try db.commit();
    return .{ .run = owner, .n = next_n };
}

pub fn journal_record_side_effect(
    db: Db,
    ref: StepRef,
    kind: SideEffectKind,
    detail: []const u8,
    now_ms: i64,
) Error!void {
    assert(ref.run.len > 0 and ref.n >= 1);
    assert(kind != .none);
    try ensure(db);
    var attempt: u32 = 0;
    while (true) : (attempt += 1) {
        journal_record_side_effect_once(db, ref, kind, detail, now_ms) catch |err| {
            if (err == error.Busy and attempt + 1 < BUSY_RETRY_MAX) continue;
            return err;
        };
        return;
    }
}

fn journal_record_side_effect_once(
    db: Db,
    ref: StepRef,
    kind: SideEffectKind,
    detail: []const u8,
    now_ms: i64,
) Error!void {
    var stmt = try db.prepare(
        "INSERT INTO workflow_step_guard " ++
            "(run, n, safe_to_repeat, side_effect, side_effect_detail, side_effect_at) " ++
            "VALUES (?1, ?2, 0, ?3, ?4, ?5) " ++
            "ON CONFLICT(run, n) DO UPDATE SET " ++
            "side_effect = excluded.side_effect, " ++
            "side_effect_detail = excluded.side_effect_detail, " ++
            "side_effect_at = excluded.side_effect_at",
    );
    defer stmt.finalize();
    try stmt.bind_text(1, ref.run);
    try stmt.bind_int(2, ref.n);
    try stmt.bind_text(3, kind.to_sql());
    try stmt.bind_text(4, detail);
    try stmt.bind_int(5, now_ms);
    _ = try stmt.step();
}

pub fn journal_step_guard(db: Db, arena: Allocator, ref: StepRef) Error!StepGuard {
    assert(ref.run.len > 0 and ref.n >= 1);
    try ensure(db);
    var stmt = try db.prepare(
        "SELECT safe_to_repeat, side_effect, side_effect_detail, side_effect_at " ++
            "FROM workflow_step_guard WHERE run = ?1 AND n = ?2",
    );
    defer stmt.finalize();
    try stmt.bind_text(1, ref.run);
    try stmt.bind_int(2, ref.n);
    if (!try stmt.step()) return .{};
    const safe_raw = stmt.column_int(0);
    if (safe_raw != 0 and safe_raw != 1) return error.BadRow;
    const kind = try SideEffectKind.from_sql(stmt.column_text(1));
    return .{
        .safe_to_repeat = safe_raw == 1,
        .side_effect = kind,
        .side_effect_detail = try arena.dupe(u8, stmt.column_text(2)),
        .side_effect_at = stmt.column_int(3),
    };
}

pub fn journal_child(db: Db, ref: StepRef, child: []const u8) Error!void {
    assert(ref.run.len > 0 and ref.n >= 1);
    try ensure(db);
    var attempt: u32 = 0;
    while (true) : (attempt += 1) {
        journal_child_once(db, ref, child) catch |err| {
            if (err == error.Busy and attempt + 1 < BUSY_RETRY_MAX) continue;
            return err;
        };
        return;
    }
}

fn journal_child_once(db: Db, ref: StepRef, child: []const u8) Error!void {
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
    var attempt: u32 = 0;
    while (true) : (attempt += 1) {
        journal_end_once(db, ref, outcome, now_ms) catch |err| {
            if (err == error.Busy and attempt + 1 < BUSY_RETRY_MAX) continue;
            return err;
        };
        return;
    }
}

fn journal_end_once(db: Db, ref: StepRef, outcome: Outcome, now_ms: i64) Error!void {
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

/// Replaces a trailing non-done step that recorded no side effect so `workflow.patch` can fix
/// invalid arguments on the failed step without triggering replay divergence.
pub fn journal_reset_step(
    db: Db,
    ref: StepRef,
    verb: Verb,
    input_json: []const u8,
    safe_to_repeat: bool,
    now_ms: i64,
) Error!void {
    assert(ref.run.len > 0 and ref.n >= 1);
    try ensure(db);
    var hash_buf: [16]u8 = undefined;
    const args_hash = hash_args(input_json, &hash_buf);
    var attempt: u32 = 0;
    while (true) : (attempt += 1) {
        journal_reset_step_once(
            db,
            ref,
            verb,
            args_hash,
            input_json,
            safe_to_repeat,
            now_ms,
        ) catch |err| {
            if (err == error.Busy and attempt + 1 < BUSY_RETRY_MAX) continue;
            return err;
        };
        return;
    }
}

fn journal_reset_step_once(
    db: Db,
    ref: StepRef,
    verb: Verb,
    args_hash: []const u8,
    input_json: []const u8,
    safe_to_repeat: bool,
    now_ms: i64,
) Error!void {
    try db.begin_immediate();
    errdefer db.rollback();
    {
        var upd = try db.prepare(
            "UPDATE workflow_step SET verb = ?3, args_hash = ?4, input = ?5, " ++
                "state = 'pending', child = '', result = NULL, cause = '', attempt = 1, " ++
                "created = ?6, ended = 0 WHERE run = ?1 AND n = ?2",
        );
        defer upd.finalize();
        try upd.bind_text(1, ref.run);
        try upd.bind_int(2, ref.n);
        try upd.bind_text(3, @tagName(verb));
        try upd.bind_text(4, args_hash);
        try upd.bind_text(5, input_json);
        try upd.bind_int(6, now_ms);
        _ = try upd.step();
    }
    {
        var g_upd = try db.prepare(
            "INSERT INTO workflow_step_guard(run, n, safe_to_repeat) VALUES(?1, ?2, ?3) " ++
                "ON CONFLICT(run, n) DO UPDATE SET safe_to_repeat = excluded.safe_to_repeat",
        );
        defer g_upd.finalize();
        try g_upd.bind_text(1, ref.run);
        try g_upd.bind_int(2, ref.n);
        try g_upd.bind_int(3, if (safe_to_repeat) @as(i64, 1) else @as(i64, 0));
        _ = try g_upd.step();
    }
    try db.commit();
}

/// Marks a cut step for an in-place retry (attempt + 1, state running) and returns the new attempt.
pub fn journal_retry(db: Db, ref: StepRef, now_ms: i64) Error!u32 {
    assert(ref.run.len > 0 and ref.n >= 1);
    try ensure(db);
    var attempt: u32 = 0;
    while (true) : (attempt += 1) {
        return journal_retry_once(db, ref, now_ms) catch |err| {
            if (err == error.Busy and attempt + 1 < BUSY_RETRY_MAX) continue;
            return err;
        };
    }
}

fn journal_retry_once(db: Db, ref: StepRef, now_ms: i64) Error!u32 {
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

/// Checks `attempt`, `safe_to_repeat`, and recorded `side_effect` inside one write transaction
/// before incrementing `attempt`. Refuses retry when a side effect was recorded and
/// `safe_to_repeat` is false.
pub fn journal_retry_guarded(
    db: Db,
    ref: StepRef,
    max_attempts: u32,
    now_ms: i64,
) Error!RetryResult {
    assert(ref.run.len > 0 and ref.n >= 1);
    assert(max_attempts >= 1);
    try ensure(db);
    var attempt: u32 = 0;
    while (true) : (attempt += 1) {
        return journal_retry_guarded_once(db, ref, max_attempts, now_ms) catch |err| {
            if (err == error.Busy and attempt + 1 < BUSY_RETRY_MAX) continue;
            return err;
        };
    }
}

fn journal_retry_guarded_once(
    db: Db,
    ref: StepRef,
    max_attempts: u32,
    now_ms: i64,
) Error!RetryResult {
    try db.begin_immediate();
    errdefer db.rollback();

    const state = state: {
        var sel = try db.prepare(
            "SELECT s.attempt, coalesce(g.safe_to_repeat, 0), coalesce(g.side_effect, '') " ++
                "FROM workflow_step s " ++
                "LEFT JOIN workflow_step_guard g ON g.run = s.run AND g.n = s.n " ++
                "WHERE s.run = ?1 AND s.n = ?2",
        );
        defer sel.finalize();
        try sel.bind_text(1, ref.run);
        try sel.bind_int(2, ref.n);
        if (!try sel.step()) return error.BadRow;
        const attempt = std.math.cast(u32, sel.column_int(0)) orelse return error.BadRow;
        const safe_raw = sel.column_int(1);
        if (safe_raw != 0 and safe_raw != 1) return error.BadRow;
        const side_effect = try SideEffectKind.from_sql(sel.column_text(2));
        break :state .{
            .attempt = attempt,
            .safe_to_repeat = safe_raw == 1,
            .side_effect = side_effect,
        };
    };

    switch (decide_retry(state.attempt, state.safe_to_repeat, state.side_effect, max_attempts)) {
        .fail_after_side_effect => {
            try db.commit();
            return .{ .failed_after_side_effect = state.side_effect };
        },
        .exhausted => {
            try db.commit();
            return .{ .exhausted = state.attempt };
        },
        .retry => {},
    }

    const next_attempt = state.attempt + 1;
    {
        var upd = try db.prepare(
            "UPDATE workflow_step SET attempt = ?3, state = 'running', cause = '', " ++
                "result = NULL, ended = 0, created = ?4 WHERE run = ?1 AND n = ?2",
        );
        defer upd.finalize();
        try upd.bind_text(1, ref.run);
        try upd.bind_int(2, ref.n);
        try upd.bind_int(3, next_attempt);
        try upd.bind_int(4, now_ms);
        _ = try upd.step();
    }
    try db.commit();
    return .{ .retried = next_attempt };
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
    var attempt: u32 = 0;
    while (true) : (attempt += 1) {
        journal_mark_running_once(db, ref) catch |err| {
            if (err == error.Busy and attempt + 1 < BUSY_RETRY_MAX) continue;
            return err;
        };
        return;
    }
}

fn journal_mark_running_once(db: Db, ref: StepRef) Error!void {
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
    return journal_read(db, arena, owner);
}

/// Reads the steps of `owner` as `journal_load` does, from a `db` whose tables `ensure` made.
pub fn journal_read(db: Db, arena: Allocator, owner: []const u8) Error![]Step {
    var stmt = try db.prepare(
        "SELECT s.run, s.n, s.verb, s.args_hash, s.input, s.state, s.child, s.result, " ++
            "s.cause, s.log, s.attempt, s.created, s.ended, " ++
            "coalesce(g.safe_to_repeat, 0), coalesce(g.side_effect, ''), " ++
            "coalesce(g.side_effect_detail, ''), coalesce(g.side_effect_at, 0) " ++
            "FROM workflow_step s " ++
            "LEFT JOIN workflow_step_guard g ON g.run = s.run AND g.n = s.n " ++
            "WHERE s.run = ?1 ORDER BY s.n ASC",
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
        const safe_raw = stmt.column_int(13);
        if (safe_raw != 0 and safe_raw != 1) return error.BadRow;
        const side_effect = try SideEffectKind.from_sql(stmt.column_text(14));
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
            .safe_to_repeat = safe_raw == 1,
            .side_effect = side_effect,
            .side_effect_detail = try arena.dupe(u8, stmt.column_text(15)),
            .side_effect_at = stmt.column_int(16),
        });
    }
    return list.items;
}

fn read_run_meta_row(arena: Allocator, stmt: *sqlite.Statement) Error!RunMeta {
    const rev = try SourceRevision.from_sql(stmt.column_text(4));
    return .{
        .run = try arena.dupe(u8, stmt.column_text(0)),
        .owner_session = try arena.dupe(u8, stmt.column_text(1)),
        .idempotency_key = try arena.dupe(u8, stmt.column_text(2)),
        .enqueued_commit = try arena.dupe(u8, stmt.column_text(3)),
        .source_revision = rev,
        .created = stmt.column_int(5),
    };
}

/// Atomically registers workflow run metadata and deduplicates by
/// `(owner_session, idempotency_key)` when `idempotency_key` is non-empty.
pub fn register_run(db: Db, arena: Allocator, meta: RunMeta) Error!RegisterResult {
    assert(meta.run.len > 0);
    try ensure(db);
    var attempt: u32 = 0;
    while (true) : (attempt += 1) {
        return register_run_once(db, arena, meta) catch |err| {
            if (err == error.Busy and attempt + 1 < BUSY_RETRY_MAX) continue;
            return err;
        };
    }
}

fn register_run_once(db: Db, arena: Allocator, meta: RunMeta) Error!RegisterResult {
    try db.begin_immediate();
    errdefer db.rollback();

    if (meta.idempotency_key.len > 0) {
        var sel = try db.prepare(
            "SELECT run, owner_session, idempotency_key, enqueued_commit, " ++
                "source_revision, created FROM workflow_run_meta " ++
                "WHERE owner_session = ?1 AND idempotency_key = ?2",
        );
        defer sel.finalize();
        try sel.bind_text(1, meta.owner_session);
        try sel.bind_text(2, meta.idempotency_key);
        if (try sel.step()) {
            const existing = try read_run_meta_row(arena, &sel);
            try db.commit();
            return .{ .existing = existing };
        }
    }

    {
        var ins = try db.prepare(
            "INSERT INTO workflow_run_meta " ++
                "(run, owner_session, idempotency_key, enqueued_commit, source_revision, " ++
                "created) VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
        );
        defer ins.finalize();
        try ins.bind_text(1, meta.run);
        try ins.bind_text(2, meta.owner_session);
        try ins.bind_text(3, meta.idempotency_key);
        try ins.bind_text(4, meta.enqueued_commit);
        try ins.bind_text(5, meta.source_revision.to_sql());
        try ins.bind_int(6, meta.created);
        _ = try ins.step();
    }
    const created: RunMeta = .{
        .run = try arena.dupe(u8, meta.run),
        .owner_session = try arena.dupe(u8, meta.owner_session),
        .idempotency_key = try arena.dupe(u8, meta.idempotency_key),
        .enqueued_commit = try arena.dupe(u8, meta.enqueued_commit),
        .source_revision = meta.source_revision,
        .created = meta.created,
    };
    try db.commit();
    return .{ .created = created };
}

/// Deletes the `workflow_run_meta` row for `run_id`, if present.
pub fn delete_run_meta(db: Db, run_id: []const u8) Error!void {
    if (run_id.len == 0) return;
    try ensure(db);
    var attempt: u32 = 0;
    while (true) : (attempt += 1) {
        delete_run_meta_once(db, run_id) catch |err| {
            if (err == error.Busy and attempt + 1 < BUSY_RETRY_MAX) continue;
            return err;
        };
        return;
    }
}

fn delete_run_meta_once(db: Db, run_id: []const u8) Error!void {
    var stmt = try db.prepare("DELETE FROM workflow_run_meta WHERE run = ?1");
    defer stmt.finalize();
    try stmt.bind_text(1, run_id);
    _ = try stmt.step();
}

pub fn lookup_idempotency_key(
    db: Db,
    arena: Allocator,
    owner_session: []const u8,
    idempotency_key: []const u8,
) Error!?RunMeta {
    if (idempotency_key.len == 0) return null;
    try ensure(db);
    var stmt = try db.prepare(
        "SELECT run, owner_session, idempotency_key, enqueued_commit, " ++
            "source_revision, created FROM workflow_run_meta " ++
            "WHERE owner_session = ?1 AND idempotency_key = ?2",
    );
    defer stmt.finalize();
    try stmt.bind_text(1, owner_session);
    try stmt.bind_text(2, idempotency_key);
    if (!try stmt.step()) return null;
    return try read_run_meta_row(arena, &stmt);
}

pub fn load_run_meta(db: Db, arena: Allocator, run_id: []const u8) Error!?RunMeta {
    if (run_id.len == 0) return null;
    try ensure(db);
    var stmt = try db.prepare(
        "SELECT run, owner_session, idempotency_key, enqueued_commit, " ++
            "source_revision, created FROM workflow_run_meta WHERE run = ?1",
    );
    defer stmt.finalize();
    try stmt.bind_text(1, run_id);
    if (!try stmt.step()) return null;
    return try read_run_meta_row(arena, &stmt);
}
