//! The project's backlog in planner.db: the user's questions and the work to do, with the
//! user's answers, so an answer outlives folds and sessions. Each fold summary ends with the
//! approved items and the open questions (`block_lines`), and ask_user on an answered item gives
//! its answer without a card (`answered_in`). Only the user answers, approves or removes an item
//! (the x-ymir/backlog wire methods); the agent adds items and marks them done or blocked. The
//! policy check never reads the backlog: an answer grants no tool permission.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const sqlite = @import("../store/sqlite.zig");
const store = @import("../store/store.zig");
const schema = @import("../store/schema.zig");
const protocol = @import("../wire/protocol.zig");

pub const Db = sqlite.Db;
pub const Item = protocol.BacklogItem;
pub const Kind = protocol.BacklogKind;
pub const State = protocol.BacklogState;
pub const AnswerBy = protocol.BacklogAnswerBy;
pub const Filter = protocol.BacklogFilter;
pub const Verdict = protocol.BacklogVerdict;

pub const Error = store.OpenError || Allocator.Error || error{Mismatch};

/// The most bytes of an item's text and of a `blocked` need.
pub const TEXT_BYTES_MAX = 4096;
pub const ANSWER_BYTES_MAX = 16 << 10;
/// The most bytes of an answer ref, a done ref and a source.
pub const REF_BYTES_MAX = 512;
/// The most items one list gives.
pub const LIST_MAX: u32 = 500;
/// The fold block's caps: items, bytes, and bytes of one item line.
pub const BLOCK_ITEMS_MAX: u32 = 20;
pub const BLOCK_BYTES_MAX: usize = 2048;
pub const BLOCK_LINE_BYTES_MAX: usize = 300;
/// The head line of the host-written fold ledger block.
pub const BLOCK_HEAD = "Open user requests (verbatim, from the project db):";
/// Maximum trimmed length of a `said` row eligible for whole-row `ack` triage.
pub const ACK_MAX_BYTES: usize = 64;
/// The `#N` ids one ask_user question is read for.
pub const IDS_SCAN_MAX: u32 = 8;

/// Who performs a state change: the user (wire) or the model (codemode).
pub const Actor = enum { user, model };

pub const Refusal = enum {
    no_item,
    /// Empty text, or a `blocked` without its need.
    empty_text,
    too_long,
    /// Model tried to drop/reject without a decision quoting a user message id.
    drop_requires_decision,
    /// Model tried to set a user-only state (approved or open).
    user_only,
    /// Model tried to add a `said` row (written only by the host from user messages).
    said_host_only,

    pub fn text(refusal: Refusal) []const u8 {
        return switch (refusal) {
            .no_item => "no such backlog item",
            .empty_text => "the text is empty",
            .too_long => "the text is too long",
            .drop_requires_decision => "dropping or rejecting requires a decision quoting a " ++
                "user message id",
            .user_only => "only the user may set this state",
            .said_host_only => "kind said is written only by the host from user messages",
        };
    }
};

pub fn Result(comptime T: type) type {
    return union(enum) { ok: T, refused: Refusal };
}

/// Whether `kind` is one of the user-request ledger kinds (`request`, `said`, `constraint`).
pub fn is_request_kind(kind: Kind) bool {
    return switch (kind) {
        .request, .said, .constraint => true,
        .question, .task => false,
    };
}

/// Whether `state` is a closed backlog state (`done`, `rejected` or `dropped`).
pub fn is_closed_state(state: State) bool {
    return switch (state) {
        .done, .rejected, .dropped => true,
        .open, .approved, .blocked, .queued, .in_lane => false,
    };
}

fn table_exists(db: Db, name: []const u8) Error!bool {
    var stmt = try db.prepare(
        "SELECT 1 FROM sqlite_schema WHERE type = 'table' AND name = ?1 LIMIT 1",
    );
    defer stmt.finalize();
    try stmt.bind_text(1, name);
    return try stmt.step();
}

const NOTICE_CLIENT = "ymir";

fn is_parent_mail_text(text: []const u8) bool {
    var s = std.mem.trimStart(u8, text, " \t\r\n");
    if (std.mem.startsWith(u8, s, "---")) {
        s = std.mem.trimStart(u8, s[3..], " \t\r\n");
    }
    return std.mem.startsWith(u8, s, "[ymir mail]");
}

fn item_row_is_real_user(stmt: *sqlite.Statement) bool {
    const client = stmt.column_text(0);
    const notice_flag = stmt.column_int(1);
    const via = stmt.column_text(2);
    const body = stmt.column_text(3);
    if (std.mem.eql(u8, client, NOTICE_CLIENT)) return false;
    if (notice_flag != 0) return false;
    if (protocol.Author.is_agent_via(via)) return false;
    if (is_parent_mail_text(body)) return false;
    return true;
}

fn has_matching_real_user_item(db: Db, body: []const u8) Error!bool {
    if (body.len == 0) return false;
    if (!try table_exists(db, "item")) return false;
    var stmt = try db.prepare(
        "SELECT COALESCE(json_extract(data, '$.data.client'), " ++
            "json_extract(data, '$.client'), ''), " ++
            "COALESCE(json_extract(data, '$.data.\"x-ymir/notice\"'), " ++
            "json_extract(data, '$.\"x-ymir/notice\"'), 0), " ++
            "COALESCE(json_extract(data, '$.author.via'), ''), " ++
            "COALESCE(json_extract(data, '$.data.text'), " ++
            "json_extract(data, '$.text'), '') " ++
            "FROM item WHERE kind = 'user_message' AND json_valid(data) " ++
            "AND COALESCE(json_extract(data, '$.data.text'), " ++
            "json_extract(data, '$.text'), '') = ?1",
    );
    defer stmt.finalize();
    try stmt.bind_text(1, body);
    while (try stmt.step()) {
        if (item_row_is_real_user(&stmt)) return true;
    }
    return false;
}

fn is_user_message_number(db: Db, num: i64) Error!bool {
    if (num <= 0) return false;
    if (try table_exists(db, "agent_message")) {
        var stmt = try db.prepare(
            "SELECT COALESCE(json_extract(data, '$.ymirNotice'), 0), " ++
                "COALESCE(CASE WHEN json_type(data, '$.content') = 'text' " ++
                "THEN json_extract(data, '$.content') " ++
                "WHEN json_type(data, '$.content') = 'array' " ++
                "THEN json_extract(data, '$.content[0].text') ELSE '' END, '') " ++
                "FROM agent_message WHERE n = ?1 AND json_valid(data) " ++
                "AND json_extract(data, '$.role') = 'user' LIMIT 1",
        );
        defer stmt.finalize();
        try stmt.bind_int(1, num);
        if (try stmt.step()) {
            const notice_flag = stmt.column_int(0);
            const body = stmt.column_text(1);
            if (notice_flag == 0 and
                !is_parent_mail_text(body) and
                try has_matching_real_user_item(db, body))
            {
                return true;
            }
        }
    }
    if (try table_exists(db, "item")) {
        var stmt = try db.prepare(
            "SELECT COALESCE(json_extract(data, '$.data.client'), " ++
                "json_extract(data, '$.client'), ''), " ++
                "COALESCE(json_extract(data, '$.data.\"x-ymir/notice\"'), " ++
                "json_extract(data, '$.\"x-ymir/notice\"'), 0), " ++
                "COALESCE(json_extract(data, '$.author.via'), ''), " ++
                "COALESCE(json_extract(data, '$.data.text'), " ++
                "json_extract(data, '$.text'), '') " ++
                "FROM item WHERE seq = ?1 AND kind = 'user_message' " ++
                "AND json_valid(data) LIMIT 1",
        );
        defer stmt.finalize();
        try stmt.bind_int(1, num);
        if (try stmt.step() and item_row_is_real_user(&stmt)) return true;
    }
    return false;
}

fn is_user_message_id(db: Db, id: []const u8) Error!bool {
    if (id.len == 0) return false;
    if (!try table_exists(db, "item")) return false;
    var stmt = try db.prepare(
        "SELECT COALESCE(json_extract(data, '$.data.client'), " ++
            "json_extract(data, '$.client'), ''), " ++
            "COALESCE(json_extract(data, '$.data.\"x-ymir/notice\"'), " ++
            "json_extract(data, '$.\"x-ymir/notice\"'), 0), " ++
            "COALESCE(json_extract(data, '$.author.via'), ''), " ++
            "COALESCE(json_extract(data, '$.data.text'), " ++
            "json_extract(data, '$.text'), '') " ++
            "FROM item WHERE id = ?1 AND kind = 'user_message' " ++
            "AND json_valid(data) LIMIT 1",
    );
    defer stmt.finalize();
    try stmt.bind_text(1, id);
    return try stmt.step() and item_row_is_real_user(&stmt);
}

fn is_id_char(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-';
}

/// Whether `decision` quotes a message id (`#123`, `msg_...`, `item_...`, `m_...`, `u_...`,
/// `seq=123`, or `n=123`) that resolves to a real user message in `session_db`.
pub fn has_verified_user_message(session_db: ?Db, decision: []const u8) Error!bool {
    const sdb = session_db orelse return false;
    const trimmed = std.mem.trim(u8, decision, " \t\r\n");
    if (trimmed.len == 0) return false;
    var i: usize = 0;
    while (i < trimmed.len) : (i += 1) {
        if (trimmed[i] == '#' and i + 1 < trimmed.len and std.ascii.isDigit(trimmed[i + 1])) {
            var end = i + 1;
            while (end < trimmed.len and std.ascii.isDigit(trimmed[end])) : (end += 1) {}
            if (std.fmt.parseInt(i64, trimmed[i + 1 .. end], 10)) |num| {
                if (try is_user_message_number(sdb, num)) return true;
            } else |_| {}
            continue;
        }
        const prefixes = [_][]const u8{ "msg_", "item_", "m_", "u_" };
        for (prefixes) |prefix| {
            if (std.mem.startsWith(u8, trimmed[i..], prefix)) {
                const after = i + prefix.len;
                if (after < trimmed.len and std.ascii.isAlphanumeric(trimmed[after]) and
                    (i == 0 or !is_id_char(trimmed[i - 1])))
                {
                    var end = after;
                    while (end < trimmed.len and is_id_char(trimmed[end])) : (end += 1) {}
                    if (try is_user_message_id(sdb, trimmed[i..end])) return true;
                }
            }
        }
        const eq_prefixes = [_][]const u8{ "seq=", "n=" };
        for (eq_prefixes) |prefix| {
            if (std.mem.startsWith(u8, trimmed[i..], prefix)) {
                const after = i + prefix.len;
                if (after < trimmed.len and std.ascii.isDigit(trimmed[after]) and
                    (i == 0 or !std.ascii.isAlphanumeric(trimmed[i - 1])))
                {
                    var end = after;
                    while (end < trimmed.len and std.ascii.isDigit(trimmed[end])) : (end += 1) {}
                    if (std.fmt.parseInt(i64, trimmed[after..end], 10)) |num| {
                        if (try is_user_message_number(sdb, num)) return true;
                    } else |_| {}
                }
            }
        }
    }
    return false;
}

/// Makes the table on first use and upgrades an older backlog table in place; planner.db's
/// version stays.
pub fn ensure(db: Db) store.OpenError!void {
    try migrate_if_old(db);
    var refusal: store.Refusal = .{};
    try store.ensure(db, schema.in_place.backlog, &refusal);
    try store.ensure(db, schema.in_place.backlog_project, &refusal);
}

const MigrationKind = enum { none, pre_request_ledger, pre_keeper_triage };

fn migrate_if_old(db: Db) store.OpenError!void {
    const kind: MigrationKind = blk: {
        var stmt = try db.prepare(
            "SELECT sql FROM sqlite_schema WHERE type = 'table' AND name = 'backlog'",
        );
        defer stmt.finalize();
        if (!try stmt.step()) break :blk .none;
        const ddl = stmt.column_text(0);
        if (std.mem.find(u8, ddl, "'in_lane'") == null) break :blk .pre_request_ledger;
        if (std.mem.find(u8, ddl, "triaged") == null) break :blk .pre_keeper_triage;
        break :blk .none;
    };
    if (kind == .none) return;
    try db.exec("BEGIN IMMEDIATE");
    errdefer db.exec("ROLLBACK") catch |err| {
        std.log.warn("backlog: rollback failed during migration: {t}", .{err});
    };
    try db.exec("DROP INDEX IF EXISTS backlog_project");
    try db.exec("ALTER TABLE backlog RENAME TO backlog_old");
    try db.exec(schema.in_place.backlog.sql);
    const copy_sql = switch (kind) {
        .pre_request_ledger =>
        \\INSERT INTO backlog (id, project, kind, text, state, answer, answer_ref, answer_by,
        \\ need, done_ref, source, created, updated)
        \\SELECT id, project, kind, text, state, answer, answer_ref, answer_by,
        \\ need, done_ref, source, created, updated FROM backlog_old
        ,
        .pre_keeper_triage =>
        \\INSERT INTO backlog (id, project, kind, text, state, answer, answer_ref, answer_by,
        \\ need, done_ref, source, run, rank, session, decision, created, updated)
        \\SELECT id, project, kind, text, state, answer, answer_ref, answer_by,
        \\ need, done_ref, source, run, rank, session, decision, created, updated
        \\FROM backlog_old
        ,
        .none => unreachable,
    };
    try db.exec(copy_sql);
    try db.exec("DROP TABLE backlog_old");
    try db.exec(schema.in_place.backlog_project.sql);
    try db.exec("COMMIT");
}

pub const New = struct {
    kind: Kind = .task,
    text: []const u8,
    state: State = .open,
    /// The session or run that adds it.
    source: []const u8 = "",
    run: []const u8 = "",
    rank: i64 = 0,
    session: []const u8 = "",
    decision: []const u8 = "",
    said_id: i64 = 0,
    actor: Actor,
    /// Caller's session.db used to verify quoted user message ids for model drops/rejects.
    session_db: ?Db = null,
};

/// A new item; its id. Request/said/constraint rows keep `new.text` verbatim.
pub fn add(db: Db, project: []const u8, new: New, now_ms: i64) Error!Result(i64) {
    if (new.actor == .model and new.kind == .said) return .{ .refused = .said_host_only };
    const trimmed = std.mem.trim(u8, new.text, " \t\r\n");
    if (trimmed.len == 0) return .{ .refused = .empty_text };
    const stored_text = if (is_request_kind(new.kind)) new.text else trimmed;
    const uncapped_said = new.kind == .said and new.actor == .user;
    if ((!uncapped_said and stored_text.len > TEXT_BYTES_MAX) or
        new.source.len > REF_BYTES_MAX or
        new.run.len > REF_BYTES_MAX or
        new.session.len > REF_BYTES_MAX or
        new.decision.len > TEXT_BYTES_MAX) return .{ .refused = .too_long };
    if (new.actor == .model) switch (new.state) {
        .approved => return .{ .refused = .user_only },
        .dropped, .rejected => if (!try has_verified_user_message(new.session_db, new.decision))
            return .{ .refused = .drop_requires_decision },
        .open, .queued, .in_lane, .done, .blocked => {},
    };
    try ensure(db);
    var statement = try db.prepare(
        "INSERT INTO backlog (project, kind, text, state, source, run, rank, session, " ++
            "decision, said_id, created, updated) VALUES " ++
            "(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?11)",
    );
    defer statement.finalize();
    try statement.bind_text(1, project);
    try statement.bind_text(2, @tagName(new.kind));
    try statement.bind_text(3, stored_text);
    try statement.bind_text(4, @tagName(new.state));
    try statement.bind_text(5, new.source);
    try statement.bind_text(6, new.run);
    try statement.bind_int(7, new.rank);
    try statement.bind_text(8, new.session);
    try statement.bind_text(9, new.decision);
    try statement.bind_int(10, new.said_id);
    try statement.bind_int(11, now_ms);
    _ = try statement.step();
    return .{ .ok = db.last_insert_rowid() };
}

pub const Answer = struct {
    verdict: Verdict,
    /// The answer verbatim; may be empty (an approve with no text).
    text: []const u8 = "",
    ref: []const u8 = "",
    by: AnswerBy = .user,
};

/// The user's answer: the item becomes approved or rejected with the answer.
pub fn answer(db: Db, project: []const u8, id: i64, given: Answer, now_ms: i64) Error!Result(void) {
    if (given.text.len > ANSWER_BYTES_MAX or
        given.ref.len > REF_BYTES_MAX) return .{ .refused = .too_long };
    try ensure(db);
    var statement = try db.prepare("UPDATE backlog SET state = ?1, answer = ?2, answer_ref = " ++
        "?3, answer_by = ?4, updated = ?5 WHERE id = ?6 AND project = ?7");
    defer statement.finalize();
    try statement.bind_text(1, @tagName(given.verdict));
    try statement.bind_text(2, given.text);
    try statement.bind_text(3, given.ref);
    try statement.bind_text(4, @tagName(given.by));
    try statement.bind_int(5, now_ms);
    try statement.bind_int(6, id);
    try statement.bind_text(7, project);
    _ = try statement.step();
    if (db.changes() == 0) return .{ .refused = .no_item };
    return .{ .ok = {} };
}

pub const Lane = struct {
    run: []const u8 = "",
    rank: ?i64 = null,
    decision: []const u8 = "",
};

pub const Drop = struct {
    decision: []const u8 = "",
    actor: Actor = .user,
    /// Caller's session.db used to verify quoted user message ids for model drops/rejects.
    session_db: ?Db = null,
};

pub const Change = union(enum) {
    /// The new text.
    edit: []const u8,
    /// The commit, step or run that did it; may be empty for user, required for model request{}.
    done: []const u8,
    /// What outside input is missing.
    blocked: []const u8,
    /// Open again: the answer, the need and the done ref go.
    open,
    /// Queued for a lane, with optional run/rank/decision.
    queued: Lane,
    /// Assigned to a running lane, with optional run/rank/decision.
    in_lane: Lane,
    /// Dropped (user over wire, or model with decision quoting a user message id).
    dropped: Drop,
    /// Rejected (user over wire, or model with decision quoting a user message id).
    rejected: Drop,
};

pub fn set(db: Db, project: []const u8, id: i64, change: Change, now_ms: i64) Error!Result(void) {
    try ensure(db);
    switch (change) {
        .edit, .done, .blocked, .open => {
            const value = switch (change) {
                .edit, .blocked => |text| std.mem.trim(u8, text, " \t\r\n"),
                .done => |ref| ref,
                .open => "",
                else => unreachable,
            };
            switch (change) {
                .edit, .blocked => {
                    if (value.len == 0) return .{ .refused = .empty_text };
                    if (value.len > TEXT_BYTES_MAX) return .{ .refused = .too_long };
                },
                .done => if (value.len > REF_BYTES_MAX) return .{ .refused = .too_long },
                .open => {},
                else => unreachable,
            }
            const sql = switch (change) {
                .edit => "UPDATE backlog SET text = ?1, updated = ?2 " ++
                    "WHERE id = ?3 AND project = ?4",
                .done => "UPDATE backlog SET state = 'done', done_ref = ?1, need = '', " ++
                    "updated = ?2 WHERE id = ?3 AND project = ?4",
                .blocked => "UPDATE backlog SET state = 'blocked', need = ?1, updated = ?2 " ++
                    "WHERE id = ?3 AND project = ?4",
                .open => "UPDATE backlog SET state = 'open', answer = ?1, answer_ref = ?1, " ++
                    "answer_by = ?1, need = ?1, done_ref = ?1, updated = ?2 " ++
                    "WHERE id = ?3 AND project = ?4",
                else => unreachable,
            };
            var statement = try db.prepare(sql);
            defer statement.finalize();
            try statement.bind_text(1, value);
            try statement.bind_int(2, now_ms);
            try statement.bind_int(3, id);
            try statement.bind_text(4, project);
            _ = try statement.step();
        },
        .queued, .in_lane => |lane| {
            if (lane.run.len > REF_BYTES_MAX or
                lane.decision.len > TEXT_BYTES_MAX) return .{ .refused = .too_long };
            const state_name: []const u8 = if (change == .queued) "queued" else "in_lane";
            var statement = try db.prepare(
                "UPDATE backlog SET state = ?1, " ++
                    "run = CASE WHEN ?2 != '' THEN ?2 ELSE run END, " ++
                    "rank = COALESCE(?3, rank), " ++
                    "decision = CASE WHEN ?4 != '' THEN ?4 ELSE decision END, " ++
                    "updated = ?5 WHERE id = ?6 AND project = ?7",
            );
            defer statement.finalize();
            try statement.bind_text(1, state_name);
            try statement.bind_text(2, lane.run);
            if (lane.rank) |r| try statement.bind_int(3, r) else try statement.bind_null(3);
            try statement.bind_text(4, lane.decision);
            try statement.bind_int(5, now_ms);
            try statement.bind_int(6, id);
            try statement.bind_text(7, project);
            _ = try statement.step();
        },
        .dropped, .rejected => |drop| {
            if (drop.decision.len > TEXT_BYTES_MAX) return .{ .refused = .too_long };
            if (drop.actor == .model and
                !try has_verified_user_message(drop.session_db, drop.decision))
            {
                return .{ .refused = .drop_requires_decision };
            }
            const state_name: []const u8 = if (change == .dropped) "dropped" else "rejected";
            var statement = try db.prepare(
                "UPDATE backlog SET state = ?1, " ++
                    "decision = CASE WHEN ?2 != '' THEN ?2 ELSE decision END, " ++
                    "updated = ?3 WHERE id = ?4 AND project = ?5",
            );
            defer statement.finalize();
            try statement.bind_text(1, state_name);
            try statement.bind_text(2, drop.decision);
            try statement.bind_int(3, now_ms);
            try statement.bind_int(4, id);
            try statement.bind_text(5, project);
            _ = try statement.step();
        },
    }
    if (db.changes() == 0) return .{ .refused = .no_item };
    return .{ .ok = {} };
}

pub const Clear = union(enum) {
    /// The `done` and `rejected` items.
    finished,
    state: State,
    id: i64,
    /// Every item of the project; the caller asks the user to confirm first.
    all,
};

/// Removes items; the count removed. A removed id is never given again (AUTOINCREMENT).
pub fn clear(db: Db, project: []const u8, what: Clear) Error!i64 {
    try ensure(db);
    const sql = switch (what) {
        .finished => "DELETE FROM backlog WHERE project = ?1 " ++
            "AND state IN ('done', 'rejected', 'dropped')",
        .state => "DELETE FROM backlog WHERE project = ?1 AND state = ?2",
        .id => "DELETE FROM backlog WHERE project = ?1 AND id = ?2",
        .all => "DELETE FROM backlog WHERE project = ?1",
    };
    var statement = try db.prepare(sql);
    defer statement.finalize();
    try statement.bind_text(1, project);
    switch (what) {
        .state => |state| try statement.bind_text(2, @tagName(state)),
        .id => |id| try statement.bind_int(2, id),
        .finished, .all => {},
    }
    _ = try statement.step();
    return db.changes();
}

const COLUMNS = "id, kind, text, state, answer, answer_ref, answer_by, need, done_ref, " ++
    "source, run, rank, session, decision, triaged, said_id, created, updated";

fn item_of(arena: Allocator, statement: sqlite.Statement) Error!Item {
    const by = statement.column_text(6);
    return .{
        .id = statement.column_int(0),
        .kind = std.meta.stringToEnum(Kind, statement.column_text(1)) orelse return error.Mismatch,
        .text = try arena.dupe(u8, statement.column_text(2)),
        .state = std.meta.stringToEnum(
            State,
            statement.column_text(3),
        ) orelse return error.Mismatch,
        .answer = try arena.dupe(u8, statement.column_text(4)),
        .answer_ref = try arena.dupe(u8, statement.column_text(5)),
        .answer_by = if (by.len == 0)
            null
        else
            std.meta.stringToEnum(AnswerBy, by) orelse return error.Mismatch,
        .need = try arena.dupe(u8, statement.column_text(7)),
        .done_ref = try arena.dupe(u8, statement.column_text(8)),
        .source = try arena.dupe(u8, statement.column_text(9)),
        .run = try arena.dupe(u8, statement.column_text(10)),
        .rank = statement.column_int(11),
        .session = try arena.dupe(u8, statement.column_text(12)),
        .decision = try arena.dupe(u8, statement.column_text(13)),
        .triaged = statement.column_int(14) != 0,
        .said_id = statement.column_int(15),
        .created = statement.column_int(16),
        .updated = statement.column_int(17),
    };
}

/// Closed set of keeper triage classifications for an untriaged `said` row.
pub const TriageClass = enum { request, constraint, ack };

/// One validated keeper triage classification referencing an untriaged `said` row.
pub const TriageEntry = struct {
    said_id: i64,
    class: TriageClass,
    span: []const u8,
};

/// Untriaged open `said` rows for `project`, oldest first, capped at `limit`.
pub fn untriaged_said(
    db: Db,
    arena: Allocator,
    project: []const u8,
    limit: u32,
) Error![]Item {
    return untriaged_said_for_session(db, arena, project, "", limit);
}

/// Untriaged open `said` rows for `project` scoped to `session` when non-empty.
pub fn untriaged_said_for_session(
    db: Db,
    arena: Allocator,
    project: []const u8,
    session: []const u8,
    limit: u32,
) Error![]Item {
    assert(limit <= LIST_MAX);
    try ensure(db);
    var statement = try db.prepare(
        "SELECT " ++ COLUMNS ++ " FROM backlog WHERE project = ?1 " ++
            "AND kind = 'said' AND state = 'open' AND triaged = 0 " ++
            "AND (?2 = '' OR session = '' OR session = ?2) ORDER BY id ASC LIMIT ?3",
    );
    defer statement.finalize();
    try statement.bind_text(1, project);
    try statement.bind_text(2, session);
    try statement.bind_int(3, limit);
    var items: std.ArrayList(Item) = .empty;
    while (try statement.step()) try items.append(arena, try item_of(arena, statement));
    return items.items;
}

/// Count of untriaged open `said` rows for `project`.
pub fn untriaged_said_count(db: Db, project: []const u8) Error!u32 {
    return untriaged_said_count_for_session(db, project, "");
}

/// Count of untriaged open `said` rows for `project` scoped to `session` when non-empty.
pub fn untriaged_said_count_for_session(
    db: Db,
    project: []const u8,
    session: []const u8,
) Error!u32 {
    try ensure(db);
    var statement = try db.prepare(
        "SELECT count(*) FROM backlog WHERE project = ?1 " ++
            "AND kind = 'said' AND state = 'open' AND triaged = 0 " ++
            "AND (?2 = '' OR session = '' OR session = ?2)",
    );
    defer statement.finalize();
    try statement.bind_text(1, project);
    try statement.bind_text(2, session);
    _ = try statement.step();
    return @intCast(@max(statement.column_int(0), 0));
}

/// Applies validated keeper triage classifications atomically: inserts new `request` or
/// `constraint` rows linked via `said_id` with verbatim `span`, and marks the source `said` rows
/// triaged without altering their kind, text, or state. A `said` row is marked only when its
/// spans satisfy full non-whitespace coverage (or whole-row short `ack` <= `ACK_MAX_BYTES`) and
/// the row is still open and untriaged; otherwise the row is skipped whole.
pub fn apply_triage(
    db: Db,
    project: []const u8,
    rows: []const Item,
    entries: []const TriageEntry,
    now_ms: i64,
) Error!usize {
    if (entries.len == 0) return 0;
    for (entries) |entry| {
        const source = find_row(rows, entry.said_id) orelse return error.Mismatch;
        assert(std.mem.find(u8, source.text, entry.span) != null);
    }
    try ensure(db);
    try db.exec("BEGIN IMMEDIATE");
    errdefer db.exec("ROLLBACK") catch |err| {
        std.log.warn("backlog: rollback failed during triage: {t}", .{err});
    };
    var insert_stmt = try db.prepare(
        "INSERT INTO backlog (project, kind, text, state, source, run, rank, session, " ++
            "decision, triaged, said_id, created, updated) VALUES " ++
            "(?1, ?2, ?3, 'open', ?4, ?5, 0, ?6, '', 0, ?7, ?8, ?8)",
    );
    defer insert_stmt.finalize();
    var mark_stmt = try db.prepare(
        "UPDATE backlog SET triaged = 1, updated = ?1 " ++
            "WHERE id = ?2 AND project = ?3 AND kind = 'said' AND triaged = 0 AND state = 'open'",
    );
    defer mark_stmt.finalize();

    var marked: usize = 0;
    for (rows) |source| {
        if (!row_covered(source.text, source.id, entries)) continue;
        mark_stmt.reset();
        try mark_stmt.bind_int(1, now_ms);
        try mark_stmt.bind_int(2, source.id);
        try mark_stmt.bind_text(3, project);
        _ = try mark_stmt.step();
        if (db.changes() != 1) continue;
        marked += 1;

        for (entries) |entry| {
            if (entry.said_id != source.id) continue;
            const new_kind: Kind = switch (entry.class) {
                .request => .request,
                .constraint => .constraint,
                .ack => continue,
            };
            insert_stmt.reset();
            try insert_stmt.bind_text(1, project);
            try insert_stmt.bind_text(2, @tagName(new_kind));
            try insert_stmt.bind_text(3, entry.span);
            try insert_stmt.bind_text(4, source.source);
            try insert_stmt.bind_text(5, source.run);
            try insert_stmt.bind_text(6, source.session);
            try insert_stmt.bind_int(7, source.id);
            try insert_stmt.bind_int(8, now_ms);
            _ = try insert_stmt.step();
        }
    }
    try db.exec("COMMIT");
    return marked;
}

fn trim_ascii_ws(text: []const u8) []const u8 {
    return std.mem.trim(u8, text, " \t\r\n\x0b\x0c");
}

fn row_covered(text: []const u8, said_id: i64, entries: []const TriageEntry) bool {
    var ack_count: usize = 0;
    var item_count: usize = 0;
    for (entries) |entry| {
        if (entry.said_id != said_id) continue;
        switch (entry.class) {
            .ack => ack_count += 1,
            .request, .constraint => item_count += 1,
        }
    }
    if (ack_count == 0 and item_count == 0) return false;
    if (ack_count > 0) {
        // Mixed or long rows are never acked; ack must cover the whole trimmed row.
        if (item_count > 0) return false;
        const trimmed = trim_ascii_ws(text);
        if (trimmed.len == 0 or trimmed.len > ACK_MAX_BYTES) return false;
        for (entries) |entry| {
            if (entry.said_id != said_id) continue;
            if (!std.mem.eql(u8, trim_ascii_ws(entry.span), trimmed)) return false;
        }
        return true;
    }
    if (text.len > TEXT_BYTES_MAX) return false;
    var covered: [TEXT_BYTES_MAX]bool = @splat(false);
    for (entries) |entry| {
        if (entry.said_id != said_id) continue;
        var pos: usize = 0;
        while (std.mem.findPos(u8, text, pos, entry.span)) |at| {
            @memset(covered[at .. at + entry.span.len], true);
            pos = at + 1;
        }
    }
    for (text, 0..) |b, i| {
        if (!std.ascii.isWhitespace(b) and !covered[i]) return false;
    }
    return true;
}

fn find_row(rows: []const Item, id: i64) ?Item {
    for (rows) |row| {
        if (row.id == id) return row;
    }
    return null;
}

/// One item in full; null: the project has no such item.
pub fn get(db: Db, arena: Allocator, project: []const u8, id: i64) Error!?Item {
    try ensure(db);
    var statement = try db.prepare("SELECT " ++ COLUMNS ++
        " FROM backlog WHERE id = ?1 AND project = ?2");
    defer statement.finalize();
    try statement.bind_int(1, id);
    try statement.bind_text(2, project);
    if (!try statement.step()) return null;
    return try item_of(arena, statement);
}

/// Open request rows (`request`, `said`, `constraint`) owned by `run_id`, oldest first.
pub fn list_open_for_run(
    db: Db,
    arena: Allocator,
    project: []const u8,
    run_id: []const u8,
) Error![]const Item {
    if (project.len == 0 or run_id.len == 0) return &.{};
    if (!try table_exists(db, "backlog")) return &.{};
    try ensure(db);
    var statement = try db.prepare(
        "SELECT " ++ COLUMNS ++ " FROM backlog WHERE project = ?1 AND run = ?2 " ++
            "AND kind IN ('request', 'said', 'constraint') " ++
            "AND state NOT IN ('done', 'rejected', 'dropped') ORDER BY id ASC LIMIT ?3",
    );
    defer statement.finalize();
    try statement.bind_text(1, project);
    try statement.bind_text(2, run_id);
    try statement.bind_int(3, LIST_MAX);
    var items: std.ArrayList(Item) = .empty;
    while (try statement.step()) try items.append(arena, try item_of(arena, statement));
    return items.toOwnedSlice(arena);
}

/// The items of one state, or all; null: the `open` and `approved` ones. Newest first.
pub fn list(
    db: Db,
    arena: Allocator,
    project: []const u8,
    filter: ?Filter,
    limit: u32,
) Error![]Item {
    assert(limit <= LIST_MAX);
    try ensure(db);
    // The states as ",a,b,"; empty: every state.
    const states = if (filter) |one| switch (one) {
        .all => "",
        inline else => |tag| "," ++ @tagName(tag) ++ ",",
    } else ",open,queued,in_lane,approved,";
    var statement = try db.prepare("SELECT " ++ COLUMNS ++ " FROM backlog WHERE project = ?1 " ++
        "AND (?2 = '' OR instr(?2, ',' || state || ',') > 0) ORDER BY id DESC LIMIT ?3");
    defer statement.finalize();
    try statement.bind_text(1, project);
    try statement.bind_text(2, states);
    try statement.bind_int(3, limit);
    var items: std.ArrayList(Item) = .empty;
    while (try statement.step()) try items.append(arena, try item_of(arena, statement));
    return items.items;
}

/// The first `#N` of `text` whose item has the user's verdict (approved or rejected); null:
/// none. At most IDS_SCAN_MAX ids are read.
pub fn answered_in(db: Db, arena: Allocator, project: []const u8, text: []const u8) Error!?Item {
    var scanned: u32 = 0;
    var at: usize = 0;
    while (scanned < IDS_SCAN_MAX) {
        const hash = std.mem.findScalarPos(u8, text, at, '#') orelse return null;
        var end = hash + 1;
        while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
        at = end;
        if (end == hash + 1) continue;
        scanned += 1;
        const id = std.fmt.parseInt(i64, text[hash + 1 .. end], 10) catch continue;
        const item = try get(db, arena, project, id) orelse continue;
        switch (item.state) {
            .approved, .rejected => return item,
            .open, .done, .blocked, .queued, .in_lane, .dropped => {},
        }
    }
    return null;
}

/// The lines a fold summary ends with: each `approved` item with its answer, then each `open`
/// question, at most BLOCK_ITEMS_MAX lines or BLOCK_BYTES_MAX bytes; the rest of the open and
/// approved items is one "N more" line. "" when the project has no open or approved item.
pub fn block_lines(db: Db, arena: Allocator, project: []const u8) Error![]const u8 {
    return block_lines_for_session(db, arena, project, "");
}

/// Like `block_lines`, but when `session` is non-empty, auto-captured `said` rows from older
/// sessions are omitted so folds carry only explicit backlog/request items and this session's
/// untriaged rows.
pub fn block_lines_for_session(
    db: Db,
    arena: Allocator,
    project: []const u8,
    session: []const u8,
) Error![]const u8 {
    try ensure(db);
    const pending: i64 = pending: {
        var statement = try db.prepare(
            "SELECT count(*) FROM backlog WHERE project = ?1 " ++
                "AND state IN ('open', 'queued', 'in_lane', 'approved') " ++
                "AND NOT (kind = 'said' AND triaged != 0) " ++
                "AND (?2 = '' OR (kind != 'said' AND said_id = 0) " ++
                "OR session = '' OR session = ?2)",
        );
        defer statement.finalize();
        try statement.bind_text(1, project);
        try statement.bind_text(2, session);
        _ = try statement.step();
        break :pending statement.column_int(0);
    };
    if (pending == 0) return "";
    var statement = try db.prepare(
        "SELECT " ++ COLUMNS ++ " FROM backlog WHERE project = ?1 " ++
            "AND NOT (kind = 'said' AND triaged != 0) " ++
            "AND (?2 = '' OR (kind != 'said' AND said_id = 0) " ++
            "OR session = '' OR session = ?2) " ++
            "AND (state IN ('approved', 'queued', 'in_lane') " ++
            "OR (state = 'open' AND kind IN ('question', 'request', 'said', 'constraint'))) " ++
            "ORDER BY CASE " ++
            "WHEN kind = 'question' AND state = 'open' THEN 0 " ++
            "WHEN kind = 'constraint' AND state = 'open' THEN 1 " ++
            "WHEN kind = 'said' AND state = 'open' THEN 2 " ++
            "WHEN kind = 'request' AND state = 'open' THEN 3 " ++
            "WHEN kind = 'request' AND state = 'queued' THEN 4 " ++
            "WHEN kind = 'request' AND state = 'in_lane' THEN 5 " ++
            "WHEN state = 'queued' THEN 6 " ++
            "WHEN state = 'in_lane' THEN 7 " ++
            "WHEN state = 'approved' THEN 8 ELSE 9 END, rank DESC, id ASC LIMIT ?3",
    );
    defer statement.finalize();
    try statement.bind_text(1, project);
    try statement.bind_text(2, session);
    try statement.bind_int(3, BLOCK_ITEMS_MAX);
    var items: std.ArrayList(Item) = .empty;
    while (try statement.step()) try items.append(arena, try item_of(arena, statement));
    return format_block(arena, items.items, @intCast(pending));
}

/// The block's lines of `items` (open first, then queued, in_lane, approved); `pending` counts
/// the active items, shown or not.
pub fn format_block(
    arena: Allocator,
    items: []const Item,
    pending: u32,
) Allocator.Error![]const u8 {
    assert(items.len <= pending);
    if (pending == 0) return "";
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, BLOCK_HEAD);
    var line: std.ArrayList(u8) = .empty;
    var shown: u32 = 0;
    for (items[0..@min(items.len, BLOCK_ITEMS_MAX)]) |item| {
        line.clearRetainingCapacity();
        try line.print(arena, "#{d} ", .{item.id});
        if (is_request_kind(item.kind)) {
            switch (item.kind) {
                .constraint => if (item.state == .open)
                    try line.appendSlice(arena, "[constraint]")
                else
                    try line.print(arena, "[{t}]", .{item.state}),
                .said => if (item.state == .open)
                    try line.appendSlice(arena, "[said]")
                else
                    try line.print(arena, "[{t}]", .{item.state}),
                .request => try line.print(arena, "[{t}]", .{item.state}),
                .question, .task => unreachable,
            }
            if (item.run.len > 0) try line.print(arena, " run={s}", .{item.run});
            try line.appendSlice(arena, ": ");
            try line.appendSlice(arena, item.text);
        } else switch (item.state) {
            .approved => {
                try line.appendSlice(arena, "approved: ");
                try append_flat(arena, &line, item.text);
                if (item.answer.len > 0) {
                    try line.appendSlice(arena, "; answer: ");
                    try append_flat(arena, &line, item.answer);
                }
            },
            .queued, .in_lane => {
                try line.print(arena, "[{t}]", .{item.state});
                if (item.run.len > 0) try line.print(arena, " run={s}", .{item.run});
                try line.appendSlice(arena, ": ");
                try append_flat(arena, &line, item.text);
            },
            else => {
                try line.appendSlice(arena, "open question: ");
                try append_flat(arena, &line, item.text);
            },
        }
        const cut = cut_line(line.items);
        if (out.items.len + cut.len + 1 > BLOCK_BYTES_MAX) break;
        try out.append(arena, '\n');
        try out.appendSlice(arena, cut);
        if (cut.len < line.items.len) try out.appendSlice(arena, "…");
        shown += 1;
    }
    if (pending > shown) {
        try out.append(arena, '\n');
        try out.print(arena, "{d} more: query{{from=\"backlog\"}}", .{pending - shown});
    }
    return out.items;
}

/// The one line a running agent gets after the user changed `item`.
pub fn notice_line(
    arena: Allocator,
    change: protocol.BacklogChange,
    item: Item,
) Allocator.Error![]const u8 {
    var line: std.ArrayList(u8) = .empty;
    switch (change) {
        .added => try line.print(
            arena,
            "[ymir backlog] The user added #{d} ({t}): ",
            .{ item.id, item.kind },
        ),
        .answered => try line.print(
            arena,
            "[ymir backlog] The user answered #{d} ({t}): ",
            .{ item.id, item.state },
        ),
        .set, .cleared => try line.print(
            arena,
            "[ymir backlog] The user set #{d} to {t}: ",
            .{ item.id, item.state },
        ),
    }
    try append_flat(arena, &line, item.text);
    if (change == .answered and item.answer.len > 0) {
        try line.appendSlice(arena, "; answer: ");
        try append_flat(arena, &line, item.answer);
    }
    return line.items;
}

/// `text` on one line: each run of line breaks and tabs is one space.
fn append_flat(arena: Allocator, line: *std.ArrayList(u8), text: []const u8) Allocator.Error!void {
    var words = std.mem.tokenizeAny(u8, text, "\r\n\t");
    var first = true;
    while (words.next()) |word| {
        if (!first) try line.append(arena, ' ');
        try line.appendSlice(arena, word);
        first = false;
    }
}

/// The line cut to BLOCK_LINE_BYTES_MAX bytes (with room for the cut mark), never inside a
/// UTF-8 sequence.
fn cut_line(line: []const u8) []const u8 {
    if (line.len <= BLOCK_LINE_BYTES_MAX) return line;
    var end: usize = BLOCK_LINE_BYTES_MAX - "…".len;
    var step: u8 = 0;
    while (step < 3 and end > 0 and line[end] & 0xC0 == 0x80) : (step += 1) end -= 1;
    return line[0..end];
}

const testing = std.testing;

const TestDb = struct {
    tmp: testing.TmpDir,
    db: Db,
    path_buffer: [256]u8 = undefined,

    fn init() !TestDb {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [256]u8 = undefined;
        const path = try std.mem.printSentinel(
            &buffer,
            ".zig-cache/tmp/{s}/planner.db",
            .{&tmp.sub_path},
            0,
        );
        var refusal: store.Refusal = .{};
        return .{ .tmp = tmp, .db = try store.open(.planner, path, .read_write, &refusal) };
    }

    /// A second connection to the same file, as another session or a restarted host opens it.
    fn reopen(t: *TestDb) !Db {
        const path = try std.mem.printSentinel(
            &t.path_buffer,
            ".zig-cache/tmp/{s}/planner.db",
            .{&t.tmp.sub_path},
            0,
        );
        var refusal: store.Refusal = .{};
        return store.open(.planner, path, .read_write, &refusal);
    }

    fn deinit(t: *TestDb) void {
        t.db.close();
        t.tmp.cleanup();
    }
};

test "backlog: backlog_project indexes project, state and id in order" {
    var t = try TestDb.init();
    defer t.deinit();
    try ensure(t.db);
    var object = try t.db.prepare(
        \\SELECT 1 FROM sqlite_master
        \\WHERE type='index' AND name='backlog_project' AND tbl_name='backlog'
    );
    defer object.finalize();
    try testing.expect(try object.step());
    var columns = try t.db.prepare(
        "SELECT name FROM pragma_index_info('backlog_project') ORDER BY seqno",
    );
    defer columns.finalize();
    for ([_][]const u8{ "project", "state", "id" }) |name| {
        try testing.expect(try columns.step());
        try testing.expectEqualStrings(name, columns.column_text(0));
    }
    try testing.expect(!try columns.step());
}

test "backlog: add, answer, done, blocked, edit and open; an unknown id and empty text are refused" {
    var t = try TestDb.init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const question = (try add(
        t.db,
        "p1",
        .{ .kind = .question, .text = " Use SQLite?\n", .source = "s_1", .actor = .user },
        100,
    )).ok;
    const task = (try add(t.db, "p1", .{ .text = "Write the docs", .actor = .user }, 101)).ok;
    try testing.expectEqual(
        Refusal.empty_text,
        (try add(t.db, "p1", .{ .text = " \n", .actor = .user }, 102)).refused,
    );
    // The answer: approved with its text, ref and author.
    try testing.expect((try answer(
        t.db,
        "p1",
        question,
        .{ .verdict = .approved, .text = "yes, do it", .ref = "s_1:4" },
        200,
    )) == .ok);
    const answered = (try get(t.db, arena, "p1", question)).?;
    try testing.expectEqualStrings("Use SQLite?", answered.text);
    try testing.expectEqual(State.approved, answered.state);
    try testing.expectEqualStrings("yes, do it", answered.answer);
    try testing.expectEqualStrings("s_1:4", answered.answer_ref);
    try testing.expectEqual(AnswerBy.user, answered.answer_by.?);
    try testing.expectEqualStrings("s_1", answered.source);
    try testing.expectEqual(@as(i64, 100), answered.created);
    try testing.expectEqual(@as(i64, 200), answered.updated);
    // Done with its ref, blocked with its need; blocked needs the need.
    try testing.expect((try set(t.db, "p1", task, .{ .done = "abc123" }, 300)) == .ok);
    try testing.expectEqualStrings("abc123", (try get(t.db, arena, "p1", task)).?.done_ref);
    try testing.expectEqual(
        Refusal.empty_text,
        (try set(t.db, "p1", task, .{ .blocked = "" }, 301)).refused,
    );
    try testing.expect((try set(t.db, "p1", task, .{ .blocked = "an API key" }, 302)) == .ok);
    const blocked = (try get(t.db, arena, "p1", task)).?;
    try testing.expectEqual(State.blocked, blocked.state);
    try testing.expectEqualStrings("an API key", blocked.need);
    try testing.expect((try set(t.db, "p1", task, .{ .edit = "Write the user docs" }, 303)) == .ok);
    try testing.expectEqualStrings(
        "Write the user docs",
        (try get(t.db, arena, "p1", task)).?.text,
    );
    // Open again clears the answer.
    try testing.expect((try set(t.db, "p1", question, .open, 400)) == .ok);
    const reopened = (try get(t.db, arena, "p1", question)).?;
    try testing.expectEqual(State.open, reopened.state);
    try testing.expectEqualStrings("", reopened.answer);
    try testing.expect(reopened.answer_by == null);
    // An unknown id, and an id of another project.
    try testing.expectEqual(
        Refusal.no_item,
        (try answer(t.db, "p1", 99, .{ .verdict = .rejected }, 500)).refused,
    );
    try testing.expectEqual(Refusal.no_item, (try set(t.db, "p2", task, .open, 500)).refused);
    try testing.expect(try get(t.db, arena, "p2", task) == null);
}

test "backlog: list filters, clear forms, ids are not reused, and a second connection sees the same rows" {
    var t = try TestDb.init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var ids: [5]i64 = undefined;
    for (&ids, 0..) |*id, n| id.* = (try add(
        t.db,
        "p1",
        .{ .text = try arena.print("item {d}", .{n}), .actor = .user },
        @intCast(n),
    )).ok;
    _ = try add(t.db, "p2", .{ .text = "other project", .actor = .user }, 9);
    _ = try answer(t.db, "p1", ids[1], .{ .verdict = .approved }, 10);
    _ = try answer(t.db, "p1", ids[2], .{ .verdict = .rejected, .text = "no" }, 10);
    _ = try set(t.db, "p1", ids[3], .{ .done = "" }, 10);
    _ = try set(t.db, "p1", ids[4], .{ .blocked = "a machine" }, 10);
    // The default list: open and approved, newest first.
    const pending = try list(t.db, arena, "p1", null, LIST_MAX);
    try testing.expectEqual(@as(usize, 2), pending.len);
    try testing.expectEqual(ids[1], pending[0].id);
    try testing.expectEqual(ids[0], pending[1].id);
    try testing.expectEqual(@as(usize, 5), (try list(t.db, arena, "p1", .all, LIST_MAX)).len);
    try testing.expectEqual(@as(usize, 1), (try list(t.db, arena, "p1", .blocked, LIST_MAX)).len);
    try testing.expectEqual(@as(usize, 2), (try list(t.db, arena, "p1", .all, 2)).len);
    // Two sessions of one project, or a restart: another connection reads the same rows.
    {
        var other = try t.reopen();
        defer other.close();
        try testing.expectEqual(@as(usize, 2), (try list(other, arena, "p1", null, LIST_MAX)).len);
    }
    // clear: done and rejected; then one state; then one id; then all.
    try testing.expectEqual(@as(i64, 2), try clear(t.db, "p1", .finished));
    try testing.expectEqual(@as(i64, 1), try clear(t.db, "p1", .{ .state = .blocked }));
    try testing.expectEqual(@as(i64, 1), try clear(t.db, "p1", .{ .id = ids[0] }));
    try testing.expectEqual(@as(i64, 0), try clear(t.db, "p1", .{ .id = ids[0] }));
    try testing.expectEqual(@as(i64, 1), try clear(t.db, "p1", .all));
    try testing.expectEqual(@as(usize, 1), (try list(t.db, arena, "p2", .all, LIST_MAX)).len);
    // A new item after a clear gets a new id.
    const next = (try add(t.db, "p1", .{ .text = "after the clear", .actor = .user }, 20)).ok;
    try testing.expect(next > ids[4]);
}

test "backlog: the fold block is absent with no items, lists approved items and open questions, and caps at 20" {
    var t = try TestDb.init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("", try block_lines(t.db, arena, "p1"));
    // 3 items: an approved question, an open question, an open task (counted, not shown).
    const db_question = (try add(
        t.db,
        "p1",
        .{ .kind = .question, .text = "Use SQLite?", .actor = .user },
        1,
    )).ok;
    _ = try add(t.db, "p1", .{ .kind = .question, .text = "Ship on\nFriday?", .actor = .user }, 2);
    _ = try add(t.db, "p1", .{ .text = "Write the docs", .actor = .user }, 3);
    _ = try answer(
        t.db,
        "p1",
        db_question,
        .{ .verdict = .approved, .text = "yes, do it, do not ask" },
        4,
    );
    try testing.expectEqualStrings(
        \\Open user requests (verbatim, from the project db):
        \\#2 open question: Ship on Friday?
        \\#1 approved: Use SQLite?; answer: yes, do it, do not ask
        \\1 more: query{from="backlog"}
    , try block_lines(t.db, arena, "p1"));
    // A done or rejected item is not in the block; with only those the block is absent.
    const finished = (try add(
        t.db,
        "p2",
        .{ .kind = .question, .text = "Old?", .actor = .user },
        5,
    )).ok;
    _ = try answer(t.db, "p2", finished, .{ .verdict = .rejected, .text = "no" }, 6);
    _ = try add(t.db, "p2", .{ .text = "Old work", .actor = .user }, 7);
    _ = try set(t.db, "p2", finished + 1, .{ .done = "abc" }, 8);
    try testing.expectEqualStrings("", try block_lines(t.db, arena, "p2"));
    // 30 approved items: 20 lines and the cap line.
    for (0..30) |n| {
        const id = (try add(
            t.db,
            "p3",
            .{ .text = try arena.print("item {d}", .{n}), .actor = .user },
            10,
        )).ok;
        _ = try answer(t.db, "p3", id, .{ .verdict = .approved, .text = "yes" }, 11);
    }
    const capped = try block_lines(t.db, arena, "p3");
    try testing.expectEqual(@as(usize, 22), std.mem.count(u8, capped, "\n") + 1);
    try testing.expect(std.mem.endsWith(u8, capped, "\n10 more: query{from=\"backlog\"}"));
    // The byte cap: long lines are cut, and the block stays under 2 KiB.
    const long = try arena.alloc(u8, 1000);
    @memset(long, 'x');
    var items: [20]Item = undefined;
    for (&items, 0..) |*item, n| item.* = .{
        .id = @intCast(n + 1),
        .kind = .question,
        .text = long,
        .state = .open,
        .created = 0,
        .updated = 0,
    };
    const cut = try format_block(arena, &items, 25);
    try testing.expect(cut.len <= BLOCK_BYTES_MAX + "…".len * BLOCK_ITEMS_MAX + 40);
    try testing.expect(std.mem.endsWith(u8, cut, "more: query{from=\"backlog\"}"));
    try testing.expect(std.mem.find(u8, cut, "…") != null);

    // Exact-line goldens for open question, [constraint], [said], and [open] request order.
    const q4_new: New = .{ .kind = .question, .text = "Ship on Friday?", .actor = .user };
    const r4_new: New = .{ .kind = .request, .text = "Add CSV export.", .actor = .user };
    const s4_new: New = .{ .kind = .said, .text = "Check edge cases.", .actor = .user };
    const c4_new: New = .{ .kind = .constraint, .text = "Never drop rows.", .actor = .user };
    const q4 = (try add(t.db, "p4", q4_new, 20)).ok;
    const r4 = (try add(t.db, "p4", r4_new, 21)).ok;
    const s4 = (try add(t.db, "p4", s4_new, 22)).ok;
    const c4 = (try add(t.db, "p4", c4_new, 23)).ok;
    const want_p4 = try std.fmt.allocPrint(
        arena,
        "{s}\n#{d} open question: Ship on Friday?\n#{d} [constraint]: Never drop rows.\n" ++
            "#{d} [said]: Check edge cases.\n#{d} [open]: Add CSV export.",
        .{ BLOCK_HEAD, q4, c4, s4, r4 },
    );
    try testing.expectEqualStrings(want_p4, try block_lines(t.db, arena, "p4"));
}

test "backlog: answered_in finds the first #N with the user's verdict" {
    var t = try TestDb.init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const open = (try add(
        t.db,
        "p1",
        .{ .kind = .question, .text = "Use SQLite?", .actor = .user },
        1,
    )).ok;
    const approved = (try add(
        t.db,
        "p1",
        .{ .kind = .question, .text = "Ship it?", .actor = .user },
        2,
    )).ok;
    _ = try answer(t.db, "p1", approved, .{ .verdict = .approved, .text = "yes" }, 2);
    const text = try arena.print("About #{d} and #{d}: go on?", .{ open, approved });
    try testing.expectEqual(approved, (try answered_in(t.db, arena, "p1", text)).?.id);
    try testing.expect(try answered_in(t.db, arena, "p1", "no id # here #") == null);
    try testing.expect(try answered_in(t.db, arena, "p2", text) == null);
}

test "backlog: request kinds keep verbatim text, enforce drop rule, and migrate old table" {
    var t = try TestDb.init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Simulate an older planner.db table without run/rank/session/decision/in_lane.
    try t.db.exec(
        \\CREATE TABLE backlog (id INTEGER PRIMARY KEY AUTOINCREMENT, project TEXT NOT NULL,
        \\ kind TEXT NOT NULL CHECK(kind IN ('question','task')),
        \\ text TEXT NOT NULL CHECK(text!=''),
        \\ state TEXT NOT NULL DEFAULT 'open'
        \\ CHECK(state IN ('open','approved','rejected','done','blocked')),
        \\ answer TEXT NOT NULL DEFAULT '', answer_ref TEXT NOT NULL DEFAULT '',
        \\ answer_by TEXT NOT NULL DEFAULT '' CHECK(answer_by IN ('','user','fold')),
        \\ need TEXT NOT NULL DEFAULT '', done_ref TEXT NOT NULL DEFAULT '',
        \\ source TEXT NOT NULL DEFAULT '',
        \\ created INTEGER NOT NULL, updated INTEGER NOT NULL)
    );
    try t.db.exec(
        "INSERT INTO backlog (project, kind, text, state, created, updated) " ++
            "VALUES ('p1', 'task', 'old', 'approved', 1, 1)",
    );
    try ensure(t.db);

    // Old backlog row survives in-place migration with its text and state intact.
    const old = (try get(t.db, arena, "p1", 1)).?;
    try testing.expectEqual(Kind.task, old.kind);
    try testing.expectEqualStrings("old", old.text);
    try testing.expectEqual(State.approved, old.state);

    const verbatim = "  keep spaces and\nnewlines  ";
    const id = (try add(t.db, "p1", .{
        .kind = .request,
        .text = verbatim,
        .session = "s_1",
        .actor = .model,
    }, 2)).ok;
    const got = (try get(t.db, arena, "p1", id)).?;
    try testing.expectEqualStrings(verbatim, got.text);
    try testing.expectEqualStrings("s_1", got.session);

    // Seed a temp session.db with one user message (msg_42 / n=1) and one assistant message.
    var sess_tmp = testing.tmpDir(.{});
    defer sess_tmp.cleanup();
    var sess_buf: [256]u8 = undefined;
    const sess_path = try std.mem.printSentinel(
        &sess_buf,
        ".zig-cache/tmp/{s}/session.db",
        .{&sess_tmp.sub_path},
        0,
    );
    var sess_refusal: store.Refusal = .{};
    var sdb = try store.open(.session, sess_path, .read_write, &sess_refusal);
    defer sdb.close();
    try store.ensure(sdb, schema.in_place.agent_message, &sess_refusal);
    try sdb.exec(
        \\INSERT INTO agent_message (n, at, data) VALUES
        \\ (1, 10, '{"role":"user","content":"drop it"}'),
        \\ (2, 20, '{"role":"assistant","content":"ok"}');
        \\INSERT INTO item (id, seq, kind, data) VALUES
        \\ ('msg_42', 1, 'user_message', '{"text":"drop it"}'),
        \\ ('msg_asst', 2, 'agent_message', '{"text":"ok"}');
    );

    // Model drop without session_db, with made-up id, or with assistant id is refused.
    try testing.expectEqual(
        Result(void){ .refused = .drop_requires_decision },
        try set(t.db, "p1", id, .{ .dropped = .{ .decision = "not needed", .actor = .model } }, 3),
    );
    try testing.expectEqual(
        Result(void){ .refused = .drop_requires_decision },
        try set(t.db, "p1", id, .{
            .dropped = .{ .decision = "user canceled in msg_42", .actor = .model },
        }, 3),
    );
    try testing.expectEqual(
        Result(void){ .refused = .drop_requires_decision },
        try set(t.db, "p1", id, .{
            .dropped = .{
                .decision = "user canceled in msg_999",
                .actor = .model,
                .session_db = sdb,
            },
        }, 3),
    );
    try testing.expectEqual(
        Result(void){ .refused = .drop_requires_decision },
        try set(t.db, "p1", id, .{
            .dropped = .{
                .decision = "canceled in msg_asst",
                .actor = .model,
                .session_db = sdb,
            },
        }, 3),
    );
    try testing.expectEqual(
        Result(void){ .refused = .drop_requires_decision },
        try set(t.db, "p1", id, .{
            .rejected = .{
                .decision = "rejected in n=2",
                .actor = .model,
                .session_db = sdb,
            },
        }, 3),
    );
    // Real user message id in session.db is accepted; user drop without session_db is allowed.
    try testing.expectEqual(
        Result(void){ .ok = {} },
        try set(t.db, "p1", id, .{
            .dropped = .{
                .decision = "user canceled in msg_42",
                .actor = .model,
                .session_db = sdb,
            },
        }, 4),
    );
    const id2 = (try add(
        t.db,
        "p1",
        .{ .kind = .constraint, .text = "No raw px", .actor = .user },
        5,
    )).ok;
    try testing.expectEqual(
        Result(void){ .ok = {} },
        try set(t.db, "p1", id2, .{ .dropped = .{ .actor = .user } }, 6),
    );

    // Oversize text is refused; uncapped length applies only to host-captured said rows.
    const too_big = try arena.alloc(u8, TEXT_BYTES_MAX + 1);
    @memset(too_big, 'a');
    try testing.expectEqual(
        Result(i64){ .refused = .too_long },
        try add(t.db, "p1", .{ .kind = .request, .text = too_big, .actor = .user }, 7),
    );
    try testing.expectEqual(
        Result(i64){ .refused = .said_host_only },
        try add(t.db, "p1", .{ .kind = .said, .text = too_big, .actor = .model }, 7),
    );
    const host_said = try add(t.db, "p1", .{ .kind = .said, .text = too_big, .actor = .user }, 7);
    try testing.expect(host_said == .ok);
}

test "backlog: KEEP-SPOOF ymir notice, agent, and mail rows rejected" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var t = try TestDb.init();
    defer t.deinit();

    var sess_tmp = testing.tmpDir(.{});
    defer sess_tmp.cleanup();
    var sess_buf: [256]u8 = undefined;
    const sess_path = try std.mem.printSentinel(
        &sess_buf,
        ".zig-cache/tmp/{s}/session.db",
        .{&sess_tmp.sub_path},
        0,
    );
    var sess_refusal: store.Refusal = .{};
    var sdb = try store.open(.session, sess_path, .read_write, &sess_refusal);
    defer sdb.close();
    try store.ensure(sdb, schema.in_place.agent_message, &sess_refusal);
    try sdb.exec(
        "INSERT INTO agent_message (n, at, data) VALUES " ++
            "(1,10,'{\"role\":\"user\",\"content\":\"real drop\",\"ymirNotice\":false}')," ++
            "(2,20,'{\"role\":\"user\",\"content\":\"notice\",\"ymirNotice\":true}')," ++
            "(3,30,'{\"role\":\"user\",\"content\":\"[ymir mail] #1: drop\"," ++
            "\"ymirNotice\":false}')," ++
            "(4,40,'{\"role\":\"user\",\"content\":[{\"type\":\"text\"," ++
            "\"text\":\"[ymir mail] #2: drop\"}],\"ymirNotice\":false}');" ++
            "INSERT INTO item (id, seq, kind, data) VALUES " ++
            "('msg_real',10,'user_message','{\"author\":{\"via\":\"gui\"}," ++
            "\"data\":{\"text\":\"real drop\",\"client\":\"user\"}}')," ++
            "('msg_notice',11,'user_message','{\"data\":{\"text\":\"notice\"," ++
            "\"client\":\"ymir\",\"x-ymir/notice\":true}}')," ++
            "('msg_agent',12,'user_message','{\"author\":{\"via\":\"agent\"}," ++
            "\"data\":{\"text\":\"task\",\"client\":\"user\"}}')," ++
            "('msg_session',13,'user_message','{\"author\":{\"via\":\"session:s2\"}," ++
            "\"data\":{\"text\":\"peer\",\"client\":\"user\"}}')," ++
            "('msg_mail',14,'user_message','{\"data\":" ++
            "{\"text\":\"[ymir mail] #3: drop\",\"client\":\"user\"}}');",
    );

    const id = (try add(
        t.db,
        "p1",
        .{ .kind = .request, .text = "Keep feature", .actor = .user },
        1,
    )).ok;

    // Real user messages pass.
    try testing.expect(try has_verified_user_message(sdb, "user said in #1"));
    try testing.expect(try has_verified_user_message(sdb, "user said in n=1"));
    try testing.expect(try has_verified_user_message(sdb, "user said in msg_real"));
    try testing.expect(try has_verified_user_message(sdb, "user said in #10"));

    // Ymir notices, agent-authored prompts, and parent mail user turns must be refused.
    const spoofed = [_][]const u8{
        "notice in #2",
        "notice in n=2",
        "mail in #3",
        "mail in n=3",
        "mail array in #4",
        "notice item msg_notice",
        "notice seq #11",
        "agent item msg_agent",
        "agent seq #12",
        "session item msg_session",
        "session seq #13",
        "mail item msg_mail",
        "mail seq #14",
    };
    for (spoofed) |decision| {
        try testing.expect(!(try has_verified_user_message(sdb, decision)));
        try testing.expectEqual(
            Result(void){ .refused = .drop_requires_decision },
            try set(t.db, "p1", id, .{
                .dropped = .{ .decision = decision, .actor = .model, .session_db = sdb },
            }, 2),
        );
    }

    // Real user message id still allows model drop.
    try testing.expectEqual(
        Result(void){ .ok = {} },
        try set(t.db, "p1", id, .{
            .dropped = .{
                .decision = "user canceled in msg_real",
                .actor = .model,
                .session_db = sdb,
            },
        }, 3),
    );
    const items = try list(t.db, arena, "p1", .all, 10);
    try testing.expectEqual(@as(usize, 1), items.len);
    try testing.expectEqual(State.dropped, items[0].state);
}

test "backlog: KEEP-SPOOF B1 subagent task in agent_message refused for drop" {
    var t = try TestDb.init();
    defer t.deinit();

    var sess_tmp = testing.tmpDir(.{});
    defer sess_tmp.cleanup();
    var sess_buf: [256]u8 = undefined;
    const sess_path = try std.mem.printSentinel(
        &sess_buf,
        ".zig-cache/tmp/{s}/session.db",
        .{&sess_tmp.sub_path},
        0,
    );
    var sess_refusal: store.Refusal = .{};
    var sdb = try store.open(.session, sess_path, .read_write, &sess_refusal);
    defer sdb.close();
    try store.ensure(sdb, schema.in_place.agent_message, &sess_refusal);
    // Subagent session: n=1 is the parent-written task (no author in agent_message; agent via in
    // item), n=2 is an orphan agent_message with no item row, n=3 is a peer message (session:),
    // and n=4 is a real user message with a matching real-user item row.
    try sdb.exec(
        "INSERT INTO agent_message (n, at, data) VALUES " ++
            "(1,10,'{\"role\":\"user\",\"content\":\"subagent task prompt\"," ++
            "\"ymirNotice\":false}')," ++
            "(2,20,'{\"role\":\"user\",\"content\":\"orphan transcript turn\"," ++
            "\"ymirNotice\":false}')," ++
            "(3,30,'{\"role\":\"user\",\"content\":\"peer message\",\"ymirNotice\":false}')," ++
            "(4,40,'{\"role\":\"user\",\"content\":\"real user drop\",\"ymirNotice\":false}');" ++
            "INSERT INTO item (id, seq, kind, data) VALUES " ++
            "('u_task',10,'user_message','{\"author\":{\"via\":\"agent\"}," ++
            "\"data\":{\"text\":\"subagent task prompt\",\"client\":\"local\"}}')," ++
            "('u_peer',11,'user_message','{\"author\":{\"via\":\"session:s_other\"}," ++
            "\"data\":{\"text\":\"peer message\",\"client\":\"local\"}}')," ++
            "('u_real',12,'user_message','{\"author\":{\"via\":\"local\"}," ++
            "\"data\":{\"text\":\"real user drop\",\"client\":\"local\"}}');",
    );

    const id = (try add(
        t.db,
        "p1",
        .{ .kind = .request, .text = "Keep feature", .actor = .user },
        1,
    )).ok;

    for ([_][]const u8{
        "task row #1",
        "task row n=1",
        "orphan row #2",
        "orphan row n=2",
        "peer row #3",
        "peer row n=3",
    }) |decision| {
        try testing.expect(!(try has_verified_user_message(sdb, decision)));
        try testing.expectEqual(
            Result(void){ .refused = .drop_requires_decision },
            try set(t.db, "p1", id, .{
                .dropped = .{ .decision = decision, .actor = .model, .session_db = sdb },
            }, 2),
        );
    }

    // Real user message in agent_message backed by a real-user item row still works.
    try testing.expect(try has_verified_user_message(sdb, "user said in #4"));
    try testing.expect(try has_verified_user_message(sdb, "user said in n=4"));
    try testing.expectEqual(
        Result(void){ .ok = {} },
        try set(t.db, "p1", id, .{
            .dropped = .{ .decision = "user said in n=4", .actor = .model, .session_db = sdb },
        }, 3),
    );
}

test "keeper S9 B1a: partial ack span keeps said row untriaged and visible as [said]" {
    var t = try TestDb.init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text = "thanks, but never push to main";
    const id = (try add(t.db, "p1", .{ .kind = .said, .text = text, .actor = .user }, 1)).ok;
    const rows = try untriaged_said(t.db, arena, "p1", BLOCK_ITEMS_MAX);
    try testing.expectEqual(@as(usize, 0), try apply_triage(t.db, "p1", rows, &.{
        .{ .said_id = id, .class = .ack, .span = "thanks" },
    }, 2));
    const got = (try get(t.db, arena, "p1", id)).?;
    try testing.expect(!got.triaged);
    try testing.expectEqual(@as(usize, 1), (try list(t.db, arena, "p1", .all, LIST_MAX)).len);
    const block = try block_lines(t.db, arena, "p1");
    try testing.expectEqualStrings(
        BLOCK_HEAD ++ "\n#1 [said]: thanks, but never push to main",
        block,
    );

    // Mixed ack + request on the same said row is never acked and stays untriaged.
    try testing.expectEqual(@as(usize, 0), try apply_triage(t.db, "p1", rows, &.{
        .{ .said_id = id, .class = .ack, .span = "thanks," },
        .{ .said_id = id, .class = .request, .span = "but never push to main" },
    }, 3));
    try testing.expect(!(try get(t.db, arena, "p1", id)).?.triaged);
    try testing.expectEqual(@as(usize, 1), (try list(t.db, arena, "p1", .all, LIST_MAX)).len);
}

test "keeper S9 B1b: partial request span keeps said row untriaged and visible as [said]" {
    var t = try TestDb.init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text1 = "Please add CSV export.";
    const text2 = "Please add JSON export and never touch auth.zig.";
    const id1 = (try add(t.db, "p1", .{ .kind = .said, .text = text1, .actor = .user }, 1)).ok;
    const id2 = (try add(t.db, "p1", .{ .kind = .said, .text = text2, .actor = .user }, 2)).ok;
    const rows = try untriaged_said(t.db, arena, "p1", BLOCK_ITEMS_MAX);

    // Row 1 is fully covered; row 2 has only a partial request span.
    try testing.expectEqual(@as(usize, 1), try apply_triage(t.db, "p1", rows, &.{
        .{ .said_id = id1, .class = .request, .span = text1 },
        .{ .said_id = id2, .class = .request, .span = "Please add JSON export" },
    }, 3));

    try testing.expect((try get(t.db, arena, "p1", id1)).?.triaged);
    try testing.expect(!(try get(t.db, arena, "p1", id2)).?.triaged);
    // Only row 1 produced a linked row (2 said + 1 linked request = 3 rows total).
    const all = try list(t.db, arena, "p1", .all, LIST_MAX);
    try testing.expectEqual(@as(usize, 3), all.len);
    for (all) |item| {
        if (item.said_id != 0) try testing.expectEqual(id1, item.said_id);
    }
    const block = try block_lines(t.db, arena, "p1");
    try testing.expectEqualStrings(
        BLOCK_HEAD ++
            "\n#2 [said]: Please add JSON export and never touch auth.zig." ++
            "\n#3 [open]: Please add CSV export.",
        block,
    );
}

test "keeper S9 B1c: long row classified ack whole stays untriaged and visible as [said]" {
    var t = try TestDb.init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const long_buf: [ACK_MAX_BYTES + 1]u8 = @splat('x');
    const short_body: [ACK_MAX_BYTES]u8 = @splat('y');
    const short_text = try std.fmt.allocPrint(arena, "  {s}  ", .{&short_body});
    const id_long = (try add(
        t.db,
        "p1",
        .{ .kind = .said, .text = &long_buf, .actor = .user },
        1,
    )).ok;
    const id_short = (try add(
        t.db,
        "p1",
        .{ .kind = .said, .text = short_text, .actor = .user },
        2,
    )).ok;
    const rows = try untriaged_said(t.db, arena, "p1", BLOCK_ITEMS_MAX);

    try testing.expectEqual(@as(usize, 1), try apply_triage(t.db, "p1", rows, &.{
        .{ .said_id = id_long, .class = .ack, .span = &long_buf },
        .{ .said_id = id_short, .class = .ack, .span = &short_body },
    }, 3));

    try testing.expect(!(try get(t.db, arena, "p1", id_long)).?.triaged);
    try testing.expect((try get(t.db, arena, "p1", id_short)).?.triaged);
    try testing.expectEqual(@as(usize, 2), (try list(t.db, arena, "p1", .all, LIST_MAX)).len);
    const block = try block_lines(t.db, arena, "p1");
    const want = try std.fmt.allocPrint(arena, "{s}\n#1 [said]: {s}", .{ BLOCK_HEAD, &long_buf });
    try testing.expectEqualStrings(want, block);
}

test "keeper S9 N3: dropped or already-triaged said row inserts no linked rows" {
    var t = try TestDb.init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const id_drop = (try add(
        t.db,
        "p1",
        .{ .kind = .said, .text = "Please add CSV export.", .actor = .user },
        1,
    )).ok;
    const id_race = (try add(
        t.db,
        "p1",
        .{ .kind = .said, .text = "Keep tests green.", .actor = .user },
        2,
    )).ok;
    const rows = try untriaged_said(t.db, arena, "p1", BLOCK_ITEMS_MAX);

    // User drops id_drop between read and apply.
    try testing.expectEqual(
        Result(void){ .ok = {} },
        try set(t.db, "p1", id_drop, .{ .dropped = .{ .actor = .user } }, 3),
    );
    const entries = [_]TriageEntry{
        .{ .said_id = id_drop, .class = .request, .span = "Please add CSV export." },
        .{ .said_id = id_race, .class = .request, .span = "Keep tests green." },
    };
    try testing.expectEqual(@as(usize, 1), try apply_triage(t.db, "p1", rows, &entries, 4));
    // Second concurrent apply with the same stale rows must insert no duplicate.
    try testing.expectEqual(@as(usize, 0), try apply_triage(t.db, "p1", rows, &entries, 5));

    const all = try list(t.db, arena, "p1", .all, LIST_MAX);
    // 2 original said rows + 1 linked request for id_race = 3 rows total.
    try testing.expectEqual(@as(usize, 3), all.len);
    for (all) |item| {
        if (item.said_id != 0) try testing.expectEqual(id_race, item.said_id);
    }
}

test "backlog: is_closed_state and list_open_for_run filter request rows by lane and state" {
    try testing.expect(!is_closed_state(.open));
    try testing.expect(!is_closed_state(.approved));
    try testing.expect(!is_closed_state(.blocked));
    try testing.expect(!is_closed_state(.queued));
    try testing.expect(!is_closed_state(.in_lane));
    try testing.expect(is_closed_state(.done));
    try testing.expect(is_closed_state(.rejected));
    try testing.expect(is_closed_state(.dropped));

    var t = try TestDb.init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const r1 = (try add(t.db, "p1", .{
        .kind = .request,
        .text = "Own by lane1",
        .state = .in_lane,
        .run = "yw_lane1",
        .actor = .model,
    }, 1)).ok;
    const r2 = (try add(t.db, "p1", .{
        .kind = .said,
        .text = "Said on lane1",
        .state = .open,
        .run = "yw_lane1",
        .actor = .user,
    }, 2)).ok;
    _ = (try add(t.db, "p1", .{
        .kind = .task,
        .text = "Non-request task on lane1",
        .state = .in_lane,
        .run = "yw_lane1",
        .actor = .model,
    }, 3)).ok;
    const r_done = (try add(t.db, "p1", .{
        .kind = .request,
        .text = "Already done on lane1",
        .state = .in_lane,
        .run = "yw_lane1",
        .actor = .model,
    }, 4)).ok;
    _ = try set(t.db, "p1", r_done, .{ .done = "sha0" }, 5);
    _ = (try add(t.db, "p1", .{
        .kind = .request,
        .text = "Other lane",
        .state = .in_lane,
        .run = "yw_lane2",
        .actor = .model,
    }, 6)).ok;
    _ = (try add(t.db, "p2", .{
        .kind = .request,
        .text = "Other project",
        .state = .in_lane,
        .run = "yw_lane1",
        .actor = .model,
    }, 7)).ok;

    const rows = try list_open_for_run(t.db, arena, "p1", "yw_lane1");
    try testing.expectEqual(@as(usize, 2), rows.len);
    try testing.expectEqual(r1, rows[0].id);
    try testing.expectEqual(r2, rows[1].id);
}

test "backlog: block_lines_for_session omits stale said rows from older sessions" {
    var t = try TestDb.init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    _ = (try add(t.db, "p1", .{
        .kind = .said,
        .text = "Old session chat prompt",
        .state = .open,
        .session = "s_old",
        .actor = .user,
    }, 1)).ok;
    _ = (try add(t.db, "p1", .{
        .kind = .said,
        .text = "Current session chat prompt",
        .state = .open,
        .session = "s_now",
        .actor = .user,
    }, 2)).ok;
    _ = (try add(t.db, "p1", .{
        .kind = .request,
        .text = "Explicit project request",
        .state = .open,
        .session = "s_old",
        .actor = .model,
    }, 3)).ok;

    const scoped = try block_lines_for_session(t.db, arena, "p1", "s_now");
    try testing.expect(std.mem.find(u8, scoped, "Old session chat prompt") == null);
    try testing.expect(std.mem.find(u8, scoped, "Current session chat prompt") != null);
    try testing.expect(std.mem.find(u8, scoped, "Explicit project request") != null);

    // Unscoped block_lines still returns all untriaged said rows for project-wide callers.
    const unscoped = try block_lines(t.db, arena, "p1");
    try testing.expect(std.mem.find(u8, unscoped, "Old session chat prompt") != null);
}

test "backlog: steered said rows and their triaged children stay scoped to owning session" {
    var t = try TestDb.init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const main_a = (try add(t.db, "p1", .{
        .kind = .said,
        .text = "Main A steer only",
        .state = .open,
        .session = "s_main_a",
        .actor = .user,
    }, 1)).ok;
    _ = (try add(t.db, "p1", .{
        .kind = .said,
        .text = "Main B steer only",
        .state = .open,
        .session = "s_main_b",
        .actor = .user,
    }, 2)).ok;

    // Session-scoped keeper reads only the owning session's untriaged said rows.
    const count_a = try untriaged_said_count_for_session(t.db, "p1", "s_main_a");
    const count_sub = try untriaged_said_count_for_session(t.db, "p1", "yw_sub_1");
    try testing.expectEqual(@as(u32, 1), count_a);
    try testing.expectEqual(@as(u32, 0), count_sub);
    const rows_a = try untriaged_said_for_session(t.db, arena, "p1", "s_main_a", LIST_MAX);
    try testing.expectEqual(@as(usize, 1), rows_a.len);
    try testing.expectEqual(main_a, rows_a[0].id);

    // Triage Main A's said row into a linked request; other sessions and subagents must not see it.
    const triaged = try apply_triage(
        t.db,
        "p1",
        rows_a,
        &.{.{ .said_id = main_a, .class = .request, .span = "Main A steer only" }},
        3,
    );
    try testing.expectEqual(@as(usize, 1), triaged);

    const block_a = try block_lines_for_session(t.db, arena, "p1", "s_main_a");
    const block_b = try block_lines_for_session(t.db, arena, "p1", "s_main_b");
    const block_sub = try block_lines_for_session(t.db, arena, "p1", "yw_sub_1");
    try testing.expect(std.mem.find(u8, block_a, "Main A steer only") != null);
    try testing.expect(std.mem.find(u8, block_b, "Main A steer only") == null);
    try testing.expect(std.mem.find(u8, block_sub, "Main A steer only") == null);
    try testing.expect(std.mem.find(u8, block_b, "Main B steer only") != null);
}
