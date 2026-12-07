//! Typed commitments in project.db: every user request, decision, mandate, review note and
//! blocked lane gets an owner and a typed state, plus optional typed parts.

const std = @import("std");
const Allocator = std.mem.Allocator;
const sqlite = @import("../store/sqlite.zig");
const store = @import("../store/store.zig");
const schema = @import("../store/schema.zig");
const backlog = @import("backlog.zig");

pub const Db = sqlite.Db;
pub const Error = store.OpenError || Allocator.Error || error{Mismatch};
pub const Actor = backlog.Actor;

pub const TEXT_BYTES_MAX: usize = 4096;
pub const FIELD_BYTES_MAX: usize = 512;
pub const FILE_MAX: usize = 200;
pub const LIST_MAX: u32 = 500;

pub const Kind = enum {
    feature,
    fix,
    bench,
    tuning,
    text,
    cleanup,
};

pub const SourceTag = enum {
    decision,
    user_message,
    mandate,
    review,
    blocked_lane,
};

pub const Source = union(SourceTag) {
    decision: []const u8,
    user_message: i64,
    mandate: []const u8,
    review: []const u8,
    blocked_lane: []const u8,
};

pub const StateTag = enum {
    open,
    owned,
    in_lane,
    merged,
    verified,
    dropped,
};

pub const InLane = struct {
    run: []const u8,
    branch: []const u8,
};

pub const Merged = struct {
    commit: []const u8,
    gate: []const u8 = "",
};

pub const Verified = struct {
    commit: []const u8,
    @"test": []const u8,
};

pub const Dropped = struct {
    reason: []const u8,
    by_user: bool = false,
};

pub const State = union(StateTag) {
    open,
    owned: []const u8,
    in_lane: InLane,
    merged: Merged,
    verified: Verified,
    dropped: Dropped,
};

pub const PartKind = enum {
    code,
    wiring,
    bench,
};

pub const Part = struct {
    commitment: i64,
    kind: PartKind,
    state: State,
    created: i64,
    updated: i64,
};

pub const Item = struct {
    id: i64,
    text: []const u8,
    kind: Kind,
    source: Source,
    state: State,
    parts: []const Part = &.{},
    created: i64,
    updated: i64,
};

pub const MergedPart = struct {
    commitment: i64,
    commitment_text: []const u8,
    commitment_kind: Kind,
    part: Part,
};

pub const CheckReport = struct {
    unowned_open: []const Item,
    merged_unverified: []const Item,
    merged_unverified_parts: []const MergedPart,
};

/// A request row in planner.db that is still open while its commitment is closed.
pub const OpenRequest = struct {
    commitment: i64,
    commitment_state: StateTag,
    request: i64,
    request_state: backlog.State,
    request_text: []const u8,
};

/// What closing the linked request row did.
pub const RequestClose = union(enum) {
    /// The commitment has no linked request row, its state does not close one, or the row
    /// is already closed.
    none,
    /// The row is now done or dropped.
    closed: struct { request: i64, state: backlog.State },
    /// The row stays open: backlog refused the change.
    refused: struct { request: i64, refusal: backlog.Refusal },
};

pub const CloseError = Error || backlog.Error;

pub const New = struct {
    text: []const u8,
    kind: Kind,
    source: Source,
    parts: []const PartKind = &.{},
    run: []const u8 = "",
};

pub const Refusal = union(enum) {
    no_commitment,
    no_part: PartKind,
    empty_text,
    too_long,
    too_many_entries,
    duplicate_part: PartKind,
    invalid_source,
    missing_field: []const u8,
    drop_requires_user_message,
    open_parts: []const Part,
    parent_dropped,
    file_open_only,
};

pub fn Result(comptime T: type) type {
    return union(enum) { ok: T, refused: Refusal };
}

/// Comptime valid-value list for edge refusals,
/// e.g. "feature, fix, bench, tuning, text or cleanup".
pub fn enum_list(comptime E: type) []const u8 {
    comptime {
        const names = @typeInfo(E).@"enum".field_names;
        var out: []const u8 = "";
        for (names, 0..) |name, i| {
            if (i > 0) {
                out = out ++ (if (i + 1 == names.len) " or " else ", ");
            }
            out = out ++ name;
        }
        return out;
    }
}

pub fn ensure(db: Db) store.OpenError!void {
    var refusal: store.Refusal = .{};
    try store.ensure(db, schema.in_place.commitment, &refusal);
    try store.ensure(db, schema.in_place.commitment_state, &refusal);
    try store.ensure(db, schema.in_place.commitment_part, &refusal);
}

fn table_exists(db: Db, name: []const u8) Error!bool {
    var stmt = try db.prepare(
        "SELECT 1 FROM sqlite_schema WHERE type = 'table' AND name = ?1 LIMIT 1",
    );
    defer stmt.finalize();
    try stmt.bind_text(1, name);
    return try stmt.step();
}

const StateCols = struct {
    tag: []const u8,
    run: []const u8 = "",
    branch: []const u8 = "",
    commit: []const u8 = "",
    gate: []const u8 = "",
    @"test": []const u8 = "",
    reason: []const u8 = "",
    by_user: i64 = 0,
};

fn state_cols(state: State) StateCols {
    return switch (state) {
        .open => .{ .tag = "open" },
        .owned => |run| .{ .tag = "owned", .run = run },
        .in_lane => |v| .{ .tag = "in_lane", .run = v.run, .branch = v.branch },
        .merged => |v| .{ .tag = "merged", .commit = v.commit, .gate = v.gate },
        .verified => |v| .{ .tag = "verified", .commit = v.commit, .@"test" = v.@"test" },
        .dropped => |v| .{
            .tag = "dropped",
            .reason = v.reason,
            .by_user = if (v.by_user) 1 else 0,
        },
    };
}

fn decode_state(
    arena: Allocator,
    tag_raw: []const u8,
    run_raw: []const u8,
    branch_raw: []const u8,
    commit_raw: []const u8,
    gate_raw: []const u8,
    test_raw: []const u8,
    reason_raw: []const u8,
    by_user_raw: i64,
) Error!State {
    const tag = std.meta.stringToEnum(StateTag, tag_raw) orelse return error.Mismatch;
    return switch (tag) {
        .open => .open,
        .owned => .{ .owned = try arena.dupe(u8, run_raw) },
        .in_lane => .{ .in_lane = .{
            .run = try arena.dupe(u8, run_raw),
            .branch = try arena.dupe(u8, branch_raw),
        } },
        .merged => .{ .merged = .{
            .commit = try arena.dupe(u8, commit_raw),
            .gate = try arena.dupe(u8, gate_raw),
        } },
        .verified => .{ .verified = .{
            .commit = try arena.dupe(u8, commit_raw),
            .@"test" = try arena.dupe(u8, test_raw),
        } },
        .dropped => .{ .dropped = .{
            .reason = try arena.dupe(u8, reason_raw),
            .by_user = by_user_raw != 0,
        } },
    };
}

const SourceCols = struct {
    tag: []const u8,
    text: []const u8 = "",
    id: i64 = 0,
};

fn source_cols(source: Source) SourceCols {
    return switch (source) {
        .decision => |v| .{ .tag = "decision", .text = v },
        .user_message => |v| .{ .tag = "user_message", .id = v },
        .mandate => |v| .{ .tag = "mandate", .text = v },
        .review => |v| .{ .tag = "review", .text = v },
        .blocked_lane => |v| .{ .tag = "blocked_lane", .text = v },
    };
}

fn decode_source(
    arena: Allocator,
    tag_raw: []const u8,
    text_raw: []const u8,
    id_raw: i64,
) Error!Source {
    const tag = std.meta.stringToEnum(SourceTag, tag_raw) orelse return error.Mismatch;
    return switch (tag) {
        .decision => .{ .decision = try arena.dupe(u8, text_raw) },
        .user_message => .{ .user_message = id_raw },
        .mandate => .{ .mandate = try arena.dupe(u8, text_raw) },
        .review => .{ .review = try arena.dupe(u8, text_raw) },
        .blocked_lane => .{ .blocked_lane = try arena.dupe(u8, text_raw) },
    };
}

fn trim(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n");
}

fn validate_new(new: New) Result(New) {
    const text_t = trim(new.text);
    if (text_t.len == 0) return .{ .refused = .empty_text };
    if (text_t.len > TEXT_BYTES_MAX) return .{ .refused = .too_long };

    const clean_source: Source = switch (new.source) {
        .decision => |v| blk: {
            const t = trim(v);
            if (t.len == 0) return .{ .refused = .invalid_source };
            if (t.len > FIELD_BYTES_MAX) return .{ .refused = .too_long };
            break :blk .{ .decision = t };
        },
        .user_message => |id| blk: {
            if (id <= 0) return .{ .refused = .invalid_source };
            break :blk .{ .user_message = id };
        },
        .mandate => |v| blk: {
            const t = trim(v);
            if (t.len == 0) return .{ .refused = .invalid_source };
            if (t.len > FIELD_BYTES_MAX) return .{ .refused = .too_long };
            break :blk .{ .mandate = t };
        },
        .review => |v| blk: {
            const t = trim(v);
            if (t.len == 0) return .{ .refused = .invalid_source };
            if (t.len > FIELD_BYTES_MAX) return .{ .refused = .too_long };
            break :blk .{ .review = t };
        },
        .blocked_lane => |v| blk: {
            const t = trim(v);
            if (t.len == 0) return .{ .refused = .invalid_source };
            if (t.len > FIELD_BYTES_MAX) return .{ .refused = .too_long };
            break :blk .{ .blocked_lane = t };
        },
    };

    var seen: std.EnumSet(PartKind) = .init(.{});
    for (new.parts) |p| {
        if (seen.contains(p)) return .{ .refused = .{ .duplicate_part = p } };
        seen.insert(p);
    }

    const run_t = trim(new.run);
    if (run_t.len > FIELD_BYTES_MAX) return .{ .refused = .too_long };

    return .{ .ok = .{
        .text = text_t,
        .kind = new.kind,
        .source = clean_source,
        .parts = new.parts,
        .run = run_t,
    } };
}

fn validate_state(state: State, actor: Actor, session_db: ?Db) Error!Result(State) {
    return switch (state) {
        .open => .{ .ok = .open },
        .owned => |run| blk: {
            const t = trim(run);
            if (t.len == 0) break :blk .{ .refused = .{ .missing_field = "run" } };
            if (t.len > FIELD_BYTES_MAX) break :blk .{ .refused = .too_long };
            break :blk .{ .ok = .{ .owned = t } };
        },
        .in_lane => |v| blk: {
            const run_t = trim(v.run);
            if (run_t.len == 0) break :blk .{ .refused = .{ .missing_field = "run" } };
            const branch_t = trim(v.branch);
            if (branch_t.len == 0) break :blk .{ .refused = .{ .missing_field = "branch" } };
            if (run_t.len > FIELD_BYTES_MAX or branch_t.len > FIELD_BYTES_MAX) {
                break :blk .{ .refused = .too_long };
            }
            break :blk .{ .ok = .{ .in_lane = .{ .run = run_t, .branch = branch_t } } };
        },
        .merged => |v| blk: {
            const commit_t = trim(v.commit);
            if (commit_t.len == 0) break :blk .{ .refused = .{ .missing_field = "commit" } };
            const gate_t = trim(v.gate);
            if (commit_t.len > FIELD_BYTES_MAX or gate_t.len > FIELD_BYTES_MAX) {
                break :blk .{ .refused = .too_long };
            }
            break :blk .{ .ok = .{ .merged = .{ .commit = commit_t, .gate = gate_t } } };
        },
        .verified => |v| blk: {
            const commit_t = trim(v.commit);
            if (commit_t.len == 0) break :blk .{ .refused = .{ .missing_field = "commit" } };
            const test_t = trim(v.@"test");
            if (test_t.len == 0) break :blk .{ .refused = .{ .missing_field = "test" } };
            if (commit_t.len > FIELD_BYTES_MAX or test_t.len > FIELD_BYTES_MAX) {
                break :blk .{ .refused = .too_long };
            }
            break :blk .{ .ok = .{ .verified = .{ .commit = commit_t, .@"test" = test_t } } };
        },
        .dropped => |v| blk: {
            const reason_t = trim(v.reason);
            if (reason_t.len == 0) break :blk .{ .refused = .{ .missing_field = "reason" } };
            if (reason_t.len > TEXT_BYTES_MAX) break :blk .{ .refused = .too_long };
            const by_user = switch (actor) {
                .user => true,
                .model => blk_u: {
                    const verified = try backlog.has_verified_user_message(session_db, reason_t);
                    if (!verified) break :blk .{ .refused = .drop_requires_user_message };
                    break :blk_u true;
                },
            };
            break :blk .{ .ok = .{ .dropped = .{ .reason = reason_t, .by_user = by_user } } };
        },
    };
}

fn insert_one(db: Db, clean: New, now_ms: i64) Error!i64 {
    const src = source_cols(clean.source);
    const init_state: State = if (clean.run.len > 0) .{ .owned = clean.run } else .open;
    const st = state_cols(init_state);

    var stmt = try db.prepare(
        "INSERT INTO commitment (text, kind, source_tag, source_text, source_id, " ++
            "state_tag, run, branch, \"commit\", gate, test, reason, by_user, created, updated) " ++
            "VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15) " ++
            "RETURNING id",
    );
    defer stmt.finalize();
    try stmt.bind_text(1, clean.text);
    try stmt.bind_text(2, @tagName(clean.kind));
    try stmt.bind_text(3, src.tag);
    try stmt.bind_text(4, src.text);
    try stmt.bind_int(5, src.id);
    try stmt.bind_text(6, st.tag);
    try stmt.bind_text(7, st.run);
    try stmt.bind_text(8, st.branch);
    try stmt.bind_text(9, st.commit);
    try stmt.bind_text(10, st.gate);
    try stmt.bind_text(11, st.@"test");
    try stmt.bind_text(12, st.reason);
    try stmt.bind_int(13, st.by_user);
    try stmt.bind_int(14, now_ms);
    try stmt.bind_int(15, now_ms);
    if (!try stmt.step()) return error.Sqlite;
    const id = stmt.column_int(0);

    if (clean.parts.len > 0) {
        var pstmt = try db.prepare(
            "INSERT INTO commitment_part (commitment, kind, state_tag, created, updated) " ++
                "VALUES (?1, ?2, 'open', ?3, ?4)",
        );
        defer pstmt.finalize();
        for (clean.parts) |pk| {
            pstmt.reset();
            try pstmt.bind_int(1, id);
            try pstmt.bind_text(2, @tagName(pk));
            try pstmt.bind_int(3, now_ms);
            try pstmt.bind_int(4, now_ms);
            _ = try pstmt.step();
        }
    }
    return id;
}

pub fn add(db: Db, new: New, now_ms: i64) Error!Result(i64) {
    const clean = switch (validate_new(new)) {
        .ok => |v| v,
        .refused => |r| return .{ .refused = r },
    };
    try ensure(db);
    try db.exec("BEGIN IMMEDIATE");
    errdefer db.exec("ROLLBACK") catch |err| {
        std.log.warn("commitments: rollback failed in add: {t}", .{err});
    };
    const id = try insert_one(db, clean, now_ms);
    try db.exec("COMMIT");
    return .{ .ok = id };
}

pub fn file(db: Db, arena: Allocator, entries: []const New, now_ms: i64) Error!Result([]const i64) {
    if (entries.len == 0) return .{ .refused = .empty_text };
    if (entries.len > FILE_MAX) return .{ .refused = .too_many_entries };
    var cleaned = try arena.alloc(New, entries.len);
    for (entries, 0..) |entry, i| {
        cleaned[i] = switch (validate_new(entry)) {
            .ok => |v| v,
            .refused => |r| return .{ .refused = r },
        };
        if (cleaned[i].run.len > 0) return .{ .refused = .file_open_only };
    }
    try ensure(db);
    try db.exec("BEGIN IMMEDIATE");
    errdefer db.exec("ROLLBACK") catch |err| {
        std.log.warn("commitments: rollback failed in file: {t}", .{err});
    };
    var ids = try arena.alloc(i64, cleaned.len);
    for (cleaned, 0..) |entry, i| {
        ids[i] = try insert_one(db, entry, now_ms);
    }
    try db.exec("COMMIT");
    return .{ .ok = ids };
}

const PARTS_ORDER_SQL =
    "ORDER BY CASE kind WHEN 'code' THEN 0 WHEN 'wiring' THEN 1 WHEN 'bench' THEN 2 ELSE 3 END";

fn list_parts(db: Db, arena: Allocator, commitment_id: i64) Error![]const Part {
    if (!try table_exists(db, "commitment_part")) return &.{};
    var stmt = try db.prepare(
        "SELECT commitment, kind, state_tag, run, branch, \"commit\", gate, test, " ++
            "reason, by_user, created, updated FROM commitment_part " ++
            "WHERE commitment = ?1 " ++ PARTS_ORDER_SQL,
    );
    defer stmt.finalize();
    try stmt.bind_int(1, commitment_id);
    var out: std.ArrayList(Part) = .empty;
    while (try stmt.step()) {
        const pk = std.meta.stringToEnum(PartKind, stmt.column_text(1)) orelse
            return error.Mismatch;
        const st = try decode_state(
            arena,
            stmt.column_text(2),
            stmt.column_text(3),
            stmt.column_text(4),
            stmt.column_text(5),
            stmt.column_text(6),
            stmt.column_text(7),
            stmt.column_text(8),
            stmt.column_int(9),
        );
        try out.append(arena, .{
            .commitment = stmt.column_int(0),
            .kind = pk,
            .state = st,
            .created = stmt.column_int(10),
            .updated = stmt.column_int(11),
        });
    }
    return out.toOwnedSlice(arena);
}

fn commitment_exists(db: Db, id: i64) Error!bool {
    var stmt = try db.prepare("SELECT 1 FROM commitment WHERE id = ?1 LIMIT 1");
    defer stmt.finalize();
    try stmt.bind_int(1, id);
    return try stmt.step();
}

fn write_state(db: Db, id: i64, cols: StateCols, now_ms: i64) Error!void {
    var stmt = try db.prepare(
        "UPDATE commitment SET state_tag = ?1, run = ?2, branch = ?3, \"commit\" = ?4, " ++
            "gate = ?5, test = ?6, reason = ?7, by_user = ?8, updated = ?9 WHERE id = ?10",
    );
    defer stmt.finalize();
    try stmt.bind_text(1, cols.tag);
    try stmt.bind_text(2, cols.run);
    try stmt.bind_text(3, cols.branch);
    try stmt.bind_text(4, cols.commit);
    try stmt.bind_text(5, cols.gate);
    try stmt.bind_text(6, cols.@"test");
    try stmt.bind_text(7, cols.reason);
    try stmt.bind_int(8, cols.by_user);
    try stmt.bind_int(9, now_ms);
    try stmt.bind_int(10, id);
    _ = try stmt.step();
}

/// The state an open commitment takes when one of its parts moves: the part's owner or
/// lane, or merged with the part's commit (a verified part leaves the commitment merged:
/// the commitment is verified only by its own call). Null: the commitment keeps its state.
fn derived_parent_state(parent_tag: StateTag, part_state: State) ?State {
    if (parent_tag != .open) return null;
    return switch (part_state) {
        .open, .dropped => null,
        .owned, .in_lane, .merged => part_state,
        .verified => |v| .{ .merged = .{ .commit = v.commit } },
    };
}

pub fn set_state(
    db: Db,
    arena: Allocator,
    id: i64,
    state: State,
    actor: Actor,
    session_db: ?Db,
    now_ms: i64,
) Error!Result(void) {
    try ensure(db);
    const clean = switch (try validate_state(state, actor, session_db)) {
        .ok => |v| v,
        .refused => |r| return .{ .refused = r },
    };
    try db.exec("BEGIN IMMEDIATE");
    var committed = false;
    defer if (!committed) {
        db.exec("ROLLBACK") catch |err| {
            std.log.warn("commitments: rollback failed in set_state: {t}", .{err});
        };
    };
    if (!try commitment_exists(db, id)) return .{ .refused = .no_commitment };
    if (clean == .verified) {
        const parts = try list_parts(db, arena, id);
        var open_list: std.ArrayList(Part) = .empty;
        for (parts) |part| {
            if (part.state != .verified) try open_list.append(arena, part);
        }
        if (open_list.items.len > 0) {
            return .{ .refused = .{ .open_parts = try open_list.toOwnedSlice(arena) } };
        }
    }
    const cols = state_cols(clean);
    try write_state(db, id, cols, now_ms);
    if (clean == .dropped) {
        var pdrop = try db.prepare(
            "UPDATE commitment_part SET state_tag = 'dropped', run = '', branch = '', " ++
                "\"commit\" = '', gate = '', test = '', reason = ?1, by_user = ?2, " ++
                "updated = ?3 WHERE commitment = ?4 AND state_tag != 'dropped'",
        );
        defer pdrop.finalize();
        try pdrop.bind_text(1, cols.reason);
        try pdrop.bind_int(2, cols.by_user);
        try pdrop.bind_int(3, now_ms);
        try pdrop.bind_int(4, id);
        _ = try pdrop.step();
    }
    try db.exec("COMMIT");
    committed = true;
    return .{ .ok = {} };
}

pub fn set_part_state(
    db: Db,
    id: i64,
    part_kind: PartKind,
    state: State,
    actor: Actor,
    session_db: ?Db,
    now_ms: i64,
) Error!Result(void) {
    try ensure(db);
    const clean = switch (try validate_state(state, actor, session_db)) {
        .ok => |v| v,
        .refused => |r| return .{ .refused = r },
    };
    const cols = state_cols(clean);
    try db.exec("BEGIN IMMEDIATE");
    var committed = false;
    defer if (!committed) {
        db.exec("ROLLBACK") catch |err| {
            std.log.warn("commitments: rollback failed in set_part_state: {t}", .{err});
        };
    };
    const parent_tag: StateTag = blk: {
        var parent_stmt = try db.prepare(
            "SELECT state_tag FROM commitment WHERE id = ?1 LIMIT 1",
        );
        defer parent_stmt.finalize();
        try parent_stmt.bind_int(1, id);
        if (!try parent_stmt.step()) return .{ .refused = .no_commitment };
        break :blk std.meta.stringToEnum(StateTag, parent_stmt.column_text(0)) orelse
            return error.Mismatch;
    };
    if (parent_tag == .dropped) return .{ .refused = .parent_dropped };
    {
        var check_stmt = try db.prepare(
            "SELECT 1 FROM commitment_part WHERE commitment = ?1 AND kind = ?2 LIMIT 1",
        );
        defer check_stmt.finalize();
        try check_stmt.bind_int(1, id);
        try check_stmt.bind_text(2, @tagName(part_kind));
        if (!try check_stmt.step()) return .{ .refused = .{ .no_part = part_kind } };
    }
    {
        var stmt = try db.prepare(
            "UPDATE commitment_part SET state_tag = ?1, run = ?2, branch = ?3, \"commit\" = ?4, " ++
                "gate = ?5, test = ?6, reason = ?7, by_user = ?8, updated = ?9 " ++
                "WHERE commitment = ?10 AND kind = ?11",
        );
        defer stmt.finalize();
        try stmt.bind_text(1, cols.tag);
        try stmt.bind_text(2, cols.run);
        try stmt.bind_text(3, cols.branch);
        try stmt.bind_text(4, cols.commit);
        try stmt.bind_text(5, cols.gate);
        try stmt.bind_text(6, cols.@"test");
        try stmt.bind_text(7, cols.reason);
        try stmt.bind_int(8, cols.by_user);
        try stmt.bind_int(9, now_ms);
        try stmt.bind_int(10, id);
        try stmt.bind_text(11, @tagName(part_kind));
        _ = try stmt.step();
    }
    if (derived_parent_state(parent_tag, clean)) |derived| {
        try write_state(db, id, state_cols(derived), now_ms);
    } else if (parent_tag == .verified and clean != .verified) {
        var demote = try db.prepare(
            "UPDATE commitment SET state_tag = 'merged', run = '', branch = '', gate = '', " ++
                "test = '', reason = '', by_user = 0, updated = ?1 WHERE id = ?2",
        );
        defer demote.finalize();
        try demote.bind_int(1, now_ms);
        try demote.bind_int(2, id);
        _ = try demote.step();
    } else {
        var touch = try db.prepare("UPDATE commitment SET updated = ?1 WHERE id = ?2");
        defer touch.finalize();
        try touch.bind_int(1, now_ms);
        try touch.bind_int(2, id);
        _ = try touch.step();
    }
    try db.exec("COMMIT");
    committed = true;
    return .{ .ok = {} };
}

fn item_of(db: Db, arena: Allocator, stmt: sqlite.Statement) Error!Item {
    const id = stmt.column_int(0);
    const kind = std.meta.stringToEnum(Kind, stmt.column_text(2)) orelse return error.Mismatch;
    const source = try decode_source(
        arena,
        stmt.column_text(3),
        stmt.column_text(4),
        stmt.column_int(5),
    );
    const state = try decode_state(
        arena,
        stmt.column_text(6),
        stmt.column_text(7),
        stmt.column_text(8),
        stmt.column_text(9),
        stmt.column_text(10),
        stmt.column_text(11),
        stmt.column_text(12),
        stmt.column_int(13),
    );
    const parts = try list_parts(db, arena, id);
    return .{
        .id = id,
        .text = try arena.dupe(u8, stmt.column_text(1)),
        .kind = kind,
        .source = source,
        .state = state,
        .parts = parts,
        .created = stmt.column_int(14),
        .updated = stmt.column_int(15),
    };
}

const SELECT_ITEM_COLS =
    "id, text, kind, source_tag, source_text, source_id, state_tag, " ++
    "run, branch, \"commit\", gate, test, reason, by_user, created, updated";

pub fn get(db: Db, arena: Allocator, id: i64) Error!?Item {
    if (!try table_exists(db, "commitment")) return null;
    var stmt = try db.prepare(
        "SELECT " ++ SELECT_ITEM_COLS ++ " FROM commitment WHERE id = ?1 LIMIT 1",
    );
    defer stmt.finalize();
    try stmt.bind_int(1, id);
    if (!try stmt.step()) return null;
    return try item_of(db, arena, stmt);
}

fn list_by_state(db: Db, arena: Allocator, state_tag: StateTag) Error![]const Item {
    var stmt = try db.prepare(
        "SELECT " ++ SELECT_ITEM_COLS ++
            " FROM commitment WHERE state_tag = ?1 ORDER BY id ASC LIMIT ?2",
    );
    defer stmt.finalize();
    try stmt.bind_text(1, @tagName(state_tag));
    try stmt.bind_int(2, LIST_MAX);
    var out: std.ArrayList(Item) = .empty;
    while (try stmt.step()) {
        try out.append(arena, try item_of(db, arena, stmt));
    }
    return out.toOwnedSlice(arena);
}

pub fn check(db: Db, arena: Allocator) Error!CheckReport {
    if (!try table_exists(db, "commitment")) {
        return .{
            .unowned_open = &.{},
            .merged_unverified = &.{},
            .merged_unverified_parts = &.{},
        };
    }
    const unowned_open = try list_by_state(db, arena, .open);
    const merged_unverified = try list_by_state(db, arena, .merged);
    var merged_parts: std.ArrayList(MergedPart) = .empty;
    if (try table_exists(db, "commitment_part")) {
        var stmt = try db.prepare(
            "SELECT p.commitment, p.kind, p.state_tag, p.run, p.branch, p.\"commit\", " ++
                "p.gate, p.test, p.reason, p.by_user, p.created, p.updated, c.text, c.kind " ++
                "FROM commitment_part p JOIN commitment c ON c.id = p.commitment " ++
                "WHERE p.state_tag = 'merged' AND c.state_tag != 'dropped' " ++
                "ORDER BY p.commitment ASC, " ++
                "CASE p.kind WHEN 'code' THEN 0 WHEN 'wiring' THEN 1 " ++
                "WHEN 'bench' THEN 2 ELSE 3 END LIMIT ?1",
        );
        defer stmt.finalize();
        try stmt.bind_int(1, LIST_MAX);
        while (try stmt.step()) {
            const pk = std.meta.stringToEnum(PartKind, stmt.column_text(1)) orelse
                return error.Mismatch;
            const st = try decode_state(
                arena,
                stmt.column_text(2),
                stmt.column_text(3),
                stmt.column_text(4),
                stmt.column_text(5),
                stmt.column_text(6),
                stmt.column_text(7),
                stmt.column_text(8),
                stmt.column_int(9),
            );
            const ck = std.meta.stringToEnum(Kind, stmt.column_text(13)) orelse
                return error.Mismatch;
            try merged_parts.append(arena, .{
                .commitment = stmt.column_int(0),
                .commitment_text = try arena.dupe(u8, stmt.column_text(12)),
                .commitment_kind = ck,
                .part = .{
                    .commitment = stmt.column_int(0),
                    .kind = pk,
                    .state = st,
                    .created = stmt.column_int(10),
                    .updated = stmt.column_int(11),
                },
            });
        }
    }
    return .{
        .unowned_open = unowned_open,
        .merged_unverified = merged_unverified,
        .merged_unverified_parts = try merged_parts.toOwnedSlice(arena),
    };
}

fn request_is_closed(state: backlog.State) bool {
    return switch (state) {
        .done, .rejected, .dropped => true,
        .open, .approved, .blocked, .queued, .in_lane => false,
    };
}

/// Closes the request row in planner.db that a closed commitment links to (source
/// user_message is the request row id). The caller changes the commitment in project.db
/// first; a row this leaves open shows in `open_requests`. Merged and verified make the row
/// done with the commit; dropped drops it with the commitment's reason.
pub fn close_request(
    planner_db: Db,
    arena: Allocator,
    project: []const u8,
    item: Item,
    actor: Actor,
    session_db: ?Db,
    now_ms: i64,
) CloseError!RequestClose {
    const request = switch (item.source) {
        .user_message => |n| n,
        .decision, .mandate, .review, .blocked_lane => return .none,
    };
    const change: backlog.Change = switch (item.state) {
        .open, .owned, .in_lane => return .none,
        .merged => |v| .{ .done = v.commit },
        .verified => |v| .{ .done = v.commit },
        .dropped => |v| .{ .dropped = .{
            .decision = v.reason,
            .actor = actor,
            .session_db = session_db,
        } },
    };
    const row = try backlog.get(planner_db, arena, project, request) orelse return .none;
    if (request_is_closed(row.state)) return .none;
    return switch (try backlog.set(planner_db, project, request, change, now_ms)) {
        .ok => .{ .closed = .{
            .request = request,
            .state = if (change == .dropped) .dropped else .done,
        } },
        .refused => |refusal| .{ .refused = .{ .request = request, .refusal = refusal } },
    };
}

/// Request rows that are still open while the commitment that links them is merged,
/// verified or dropped.
pub fn open_requests(
    db: Db,
    planner_db: Db,
    arena: Allocator,
    project: []const u8,
) CloseError![]const OpenRequest {
    if (!try table_exists(db, "commitment")) return &.{};
    var stmt = try db.prepare(
        "SELECT id, state_tag, source_id FROM commitment WHERE source_tag = 'user_message' " ++
            "AND state_tag IN ('merged', 'verified', 'dropped') ORDER BY id ASC LIMIT ?1",
    );
    defer stmt.finalize();
    try stmt.bind_int(1, LIST_MAX);
    var out: std.ArrayList(OpenRequest) = .empty;
    while (try stmt.step()) {
        const tag = std.meta.stringToEnum(StateTag, stmt.column_text(1)) orelse
            return error.Mismatch;
        const request = stmt.column_int(2);
        const row = try backlog.get(planner_db, arena, project, request) orelse continue;
        if (request_is_closed(row.state)) continue;
        try out.append(arena, .{
            .commitment = stmt.column_int(0),
            .commitment_state = tag,
            .request = request,
            .request_state = row.state,
            .request_text = row.text,
        });
    }
    return out.toOwnedSlice(arena);
}

const testing = std.testing;

test "commitments store: enum_list formats valid values at comptime" {
    try testing.expectEqualStrings(
        "feature, fix, bench, tuning, text or cleanup",
        comptime enum_list(Kind),
    );
    try testing.expectEqualStrings(
        "decision, user_message, mandate, review or blocked_lane",
        comptime enum_list(SourceTag),
    );
    try testing.expectEqualStrings(
        "open, owned, in_lane, merged, verified or dropped",
        comptime enum_list(StateTag),
    );
    try testing.expectEqualStrings(
        "code, wiring or bench",
        comptime enum_list(PartKind),
    );
}

test "commitments store: unknown stored tag decodes as error.Mismatch" {
    var refusal: store.Refusal = .{};
    var db = try store.open(.project, ":memory:", .read_write, &refusal);
    defer db.close();
    try ensure(db);
    // Bypass CHECK constraint on a scratch table to verify edge decode returns error.Mismatch.
    var raw = try sqlite.Db.open(":memory:", .read_write_create);
    defer raw.close();
    try raw.exec(
        \\CREATE TABLE commitment (id INTEGER PRIMARY KEY AUTOINCREMENT,
        \\ text TEXT NOT NULL, kind TEXT NOT NULL, source_tag TEXT NOT NULL,
        \\ source_text TEXT NOT NULL DEFAULT '', source_id INTEGER NOT NULL DEFAULT 0,
        \\ state_tag TEXT NOT NULL DEFAULT 'open', run TEXT NOT NULL DEFAULT '',
        \\ branch TEXT NOT NULL DEFAULT '', "commit" TEXT NOT NULL DEFAULT '',
        \\ gate TEXT NOT NULL DEFAULT '', test TEXT NOT NULL DEFAULT '',
        \\ reason TEXT NOT NULL DEFAULT '', by_user INTEGER NOT NULL DEFAULT 0,
        \\ created INTEGER NOT NULL, updated INTEGER NOT NULL);
        \\CREATE TABLE commitment_part (commitment INTEGER NOT NULL, kind TEXT NOT NULL,
        \\ state_tag TEXT NOT NULL DEFAULT 'open', run TEXT NOT NULL DEFAULT '',
        \\ branch TEXT NOT NULL DEFAULT '', "commit" TEXT NOT NULL DEFAULT '',
        \\ gate TEXT NOT NULL DEFAULT '', test TEXT NOT NULL DEFAULT '',
        \\ reason TEXT NOT NULL DEFAULT '', by_user INTEGER NOT NULL DEFAULT 0,
        \\ created INTEGER NOT NULL, updated INTEGER NOT NULL, PRIMARY KEY (commitment, kind));
        \\INSERT INTO commitment (text, kind, source_tag, state_tag, created, updated) VALUES
        \\ ('bad kind', 'bogus', 'decision', 'open', 1, 1),
        \\ ('bad source', 'fix', 'bogus', 'open', 1, 1),
        \\ ('bad state', 'fix', 'decision', 'bogus', 1, 1),
        \\ ('good row', 'fix', 'decision', 'open', 1, 1);
        \\INSERT INTO commitment_part (commitment, kind, state_tag, created, updated) VALUES
        \\ (4, 'bogus', 'open', 1, 1);
    );
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectError(error.Mismatch, get(raw, arena, 1));
    try testing.expectError(error.Mismatch, get(raw, arena, 2));
    try testing.expectError(error.Mismatch, get(raw, arena, 3));
    try testing.expectError(error.Mismatch, get(raw, arena, 4));
}

test "commitments store: check excludes merged parts of a dropped commitment" {
    var refusal: store.Refusal = .{};
    var db = try store.open(.project, ":memory:", .read_write, &refusal);
    defer db.close();
    try ensure(db);

    const added = try add(db, .{
        .text = "Dropped parent",
        .kind = .fix,
        .source = .{ .decision = "d.md" },
        .parts = &.{.code},
    }, 100);
    const id = added.ok;
    try db.exec("UPDATE commitment SET state_tag = 'dropped', reason = 'r', by_user = 1");
    try db.exec("UPDATE commitment_part SET state_tag = 'merged', \"commit\" = 'sha1'");

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const report = try check(db, arena_state.allocator());
    try testing.expectEqual(@as(usize, 0), report.unowned_open.len);
    try testing.expectEqual(@as(usize, 0), report.merged_unverified.len);
    try testing.expectEqual(@as(usize, 0), report.merged_unverified_parts.len);
    _ = id;
}
