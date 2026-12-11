//! Typed commitments in project.db: every user request, decision, mandate, review note and
//! blocked lane gets an owner and a typed state, plus optional typed parts.

const std = @import("std");
const Allocator = std.mem.Allocator;
const sqlite = @import("../store/sqlite.zig");
const store = @import("../store/store.zig");
const schema = @import("../store/schema.zig");
const paths = @import("../platform/paths.zig");
const codec = @import("../wire/codec.zig");
const backlog = @import("backlog.zig");
const git_exec = @import("git_exec.zig");

pub const Db = sqlite.Db;
pub const Error = store.OpenError || Allocator.Error || error{Mismatch};
pub const Actor = backlog.Actor;

pub const TEXT_BYTES_MAX: usize = 4096;
pub const FIELD_BYTES_MAX: usize = 512;
pub const FILE_MAX: usize = 200;
pub const LIST_MAX: u32 = 500;
pub const QUEUE_FILE_BYTES_MAX: usize = 1024 * 1024;
pub const MERGE_UNOWNED_PREVIEW_MAX: usize = 3;
pub const MERGE_UNOWNED_TEXT_MAX: usize = 60;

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

/// Result of importing a queue file into project.db without adding duplicates.
pub const ImportReport = struct {
    added_ids: []const i64 = &.{},
    existing_ids: []const i64 = &.{},
};

/// Result of closing commitments, parts and request rows after a lane merges.
pub const LaneMergeReport = struct {
    merged_parts: []const Part = &.{},
    merged_commitments: []const i64 = &.{},
    kept_open_commitments: []const i64 = &.{},
    closed_requests: []const i64 = &.{},
    kept_open_requests: []const i64 = &.{},
    unowned_open: []const Item = &.{},
};

/// Result of verifying merged commitments, parts and request rows against green gate tags.
pub const GreenGateReport = struct {
    verified_parts: []const Part = &.{},
    verified_commitments: []const i64 = &.{},
    closed_requests: []const i64 = &.{},
};

/// Whether a commitment or part state is closed (`merged`, `verified` or `dropped`).
pub fn is_closed_state(tag: StateTag) bool {
    return switch (tag) {
        .merged, .verified, .dropped => true,
        .open, .owned, .in_lane => false,
    };
}

fn has_open_parts(parts: []const Part) bool {
    for (parts) |part| {
        if (!is_closed_state(std.meta.activeTag(part.state))) return true;
    }
    return false;
}

fn all_parts_dropped(parts: []const Part) bool {
    if (parts.len == 0) return false;
    for (parts) |part| {
        if (std.meta.activeTag(part.state) != .dropped) return false;
    }
    return true;
}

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

const QueueKeyword = struct {
    word: []const u8,
    kind: Kind,
};

const QUEUE_KEYWORDS = [_]QueueKeyword{
    .{ .word = "fix", .kind = .fix },
    .{ .word = "fixes", .kind = .fix },
    .{ .word = "bug", .kind = .fix },
    .{ .word = "bugs", .kind = .fix },
    .{ .word = "crash", .kind = .fix },
    .{ .word = "defect", .kind = .fix },
    .{ .word = "flake", .kind = .fix },
    .{ .word = "broken", .kind = .fix },
    .{ .word = "rework", .kind = .fix },
    .{ .word = "bench", .kind = .bench },
    .{ .word = "benchmark", .kind = .bench },
    .{ .word = "benchmarks", .kind = .bench },
    .{ .word = "measure", .kind = .bench },
    .{ .word = "tune", .kind = .tuning },
    .{ .word = "tuning", .kind = .tuning },
    .{ .word = "prompt", .kind = .tuning },
    .{ .word = "prompts", .kind = .tuning },
    .{ .word = "clean", .kind = .cleanup },
    .{ .word = "cleanup", .kind = .cleanup },
    .{ .word = "prune", .kind = .cleanup },
    .{ .word = "bloat", .kind = .cleanup },
    .{ .word = "delete", .kind = .cleanup },
    .{ .word = "remove", .kind = .cleanup },
    .{ .word = "removal", .kind = .cleanup },
    .{ .word = "dead", .kind = .cleanup },
    .{ .word = "orphan", .kind = .cleanup },
    .{ .word = "orphans", .kind = .cleanup },
    .{ .word = "doc", .kind = .text },
    .{ .word = "docs", .kind = .text },
    .{ .word = "readme", .kind = .text },
    .{ .word = "wording", .kind = .text },
    .{ .word = "guide", .kind = .text },
    .{ .word = "architecture", .kind = .text },
};

/// Classifies a queue item's text into a typed `Kind` enum using the first matching keyword token.
pub fn classify_queue_kind(text: []const u8) Kind {
    var i: usize = 0;
    while (i < text.len) {
        while (i < text.len and !std.ascii.isAlphanumeric(text[i])) : (i += 1) {}
        const start = i;
        while (i < text.len and std.ascii.isAlphanumeric(text[i])) : (i += 1) {}
        if (i == start) break;
        const token = text[start..i];
        for (QUEUE_KEYWORDS) |kw| {
            if (std.ascii.eqlIgnoreCase(token, kw.word)) return kw.kind;
        }
    }
    return .feature;
}

const Heading = struct {
    level: u8,
    title: []const u8,
};

fn parse_heading(line: []const u8) ?Heading {
    const trimmed = std.mem.trimStart(u8, line, " \t");
    var level: u8 = 0;
    while (level < 6 and level < trimmed.len and trimmed[level] == '#') : (level += 1) {}
    if (level == 0 or level >= trimmed.len or (trimmed[level] != ' ' and trimmed[level] != '\t')) {
        return null;
    }
    return .{ .level = level, .title = trim(trimmed[level..]) };
}

fn is_queue_section_heading(h: Heading) bool {
    if (h.level < 2) return false;
    if (h.title.len < "queue".len) return false;
    if (!std.ascii.eqlIgnoreCase(h.title[0.."queue".len], "queue")) return false;
    if (h.title.len == "queue".len) return true;
    return !std.ascii.isAlphanumeric(h.title["queue".len]);
}

fn is_fence_line(line: []const u8) ?u8 {
    const trimmed = std.mem.trimStart(u8, line, " \t");
    if (trimmed.len >= 3 and trimmed[0] == '`' and trimmed[1] == '`' and trimmed[2] == '`') {
        return '`';
    }
    if (trimmed.len >= 3 and trimmed[0] == '~' and trimmed[1] == '~' and trimmed[2] == '~') {
        return '~';
    }
    return null;
}

const ListItemStart = union(enum) {
    none,
    skip,
    item: []const u8,
};

fn parse_list_item_start(line: []const u8) ListItemStart {
    const trimmed = std.mem.trimStart(u8, line, " \t");
    if (trimmed.len < 2) return .none;
    var rest: []const u8 = "";
    if ((trimmed[0] == '-' or trimmed[0] == '*') and (trimmed[1] == ' ' or trimmed[1] == '\t')) {
        rest = std.mem.trimStart(u8, trimmed[2..], " \t");
    } else if (std.ascii.isDigit(trimmed[0])) {
        var idx: usize = 0;
        while (idx < trimmed.len and std.ascii.isAlphanumeric(trimmed[idx])) : (idx += 1) {}
        if (idx >= trimmed.len or (trimmed[idx] != '.' and trimmed[idx] != ')')) return .none;
        idx += 1;
        if (idx >= trimmed.len or (trimmed[idx] != ' ' and trimmed[idx] != '\t')) return .none;
        rest = std.mem.trimStart(u8, trimmed[idx..], " \t");
    } else {
        return .none;
    }
    if (rest.len >= 4 and rest[0] == '[' and rest[2] == ']' and (rest[3] == ' ' or rest[3] == '\t')) {
        if (rest[1] == 'x' or rest[1] == 'X') return .skip;
        if (rest[1] == ' ') rest = std.mem.trimStart(u8, rest[4..], " \t");
    }
    const clean = trim(rest);
    if (clean.len == 0) return .skip;
    return .{ .item = clean };
}

fn has_queue_section(content: []const u8) bool {
    var fence: ?u8 = null;
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (is_fence_line(line)) |ch| {
            if (fence == null) {
                fence = ch;
            } else if (fence.? == ch) {
                fence = null;
            }
            continue;
        }
        if (fence != null) continue;
        if (parse_heading(line)) |h| {
            if (is_queue_section_heading(h)) return true;
        }
    }
    return false;
}

/// Parses queue items from markdown `content` into typed `New` entries (`Kind` and `Source` enums).
/// When a `## Queue` section exists, only items inside that section are imported; otherwise all
/// list items outside fenced code blocks are imported. Checked tasks (`- [x]`) are skipped.
pub fn parse_queue_markdown(
    arena: Allocator,
    content: []const u8,
    source_path: []const u8,
    kind_override: ?Kind,
    source_override: ?Source,
) Allocator.Error![]const New {
    const scoped = has_queue_section(content);
    var in_scope = !scoped;
    var scope_level: u8 = 0;
    var fence: ?u8 = null;

    var entries: std.ArrayList(New) = .empty;
    var current: std.ArrayList(u8) = .empty;
    var has_current = false;

    const effective_source: Source = source_override orelse .{ .decision = source_path };

    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (is_fence_line(line)) |ch| {
            if (has_current) {
                const text = try arena.dupe(u8, trim(current.items));
                try entries.append(arena, .{
                    .text = text,
                    .kind = kind_override orelse classify_queue_kind(text),
                    .source = effective_source,
                });
                current.clearRetainingCapacity();
                has_current = false;
            }
            if (fence == null) {
                fence = ch;
            } else if (fence.? == ch) {
                fence = null;
            }
            continue;
        }
        if (fence != null) continue;

        if (parse_heading(line)) |h| {
            if (has_current) {
                const text = try arena.dupe(u8, trim(current.items));
                try entries.append(arena, .{
                    .text = text,
                    .kind = kind_override orelse classify_queue_kind(text),
                    .source = effective_source,
                });
                current.clearRetainingCapacity();
                has_current = false;
            }
            if (scoped) {
                if (is_queue_section_heading(h)) {
                    in_scope = true;
                    scope_level = h.level;
                } else if (in_scope and h.level <= scope_level) {
                    in_scope = false;
                }
            }
            continue;
        }
        if (!in_scope) continue;

        const trimmed = trim(line);
        if (trimmed.len == 0) {
            if (has_current) {
                const text = try arena.dupe(u8, trim(current.items));
                try entries.append(arena, .{
                    .text = text,
                    .kind = kind_override orelse classify_queue_kind(text),
                    .source = effective_source,
                });
                current.clearRetainingCapacity();
                has_current = false;
            }
            continue;
        }

        switch (parse_list_item_start(line)) {
            .item => |item_text| {
                if (has_current) {
                    const text = try arena.dupe(u8, trim(current.items));
                    try entries.append(arena, .{
                        .text = text,
                        .kind = kind_override orelse classify_queue_kind(text),
                        .source = effective_source,
                    });
                    current.clearRetainingCapacity();
                }
                try current.appendSlice(arena, item_text);
                has_current = true;
            },
            .skip => {
                if (has_current) {
                    const text = try arena.dupe(u8, trim(current.items));
                    try entries.append(arena, .{
                        .text = text,
                        .kind = kind_override orelse classify_queue_kind(text),
                        .source = effective_source,
                    });
                    current.clearRetainingCapacity();
                    has_current = false;
                }
            },
            .none => {
                if (has_current and (line[0] == ' ' or line[0] == '\t')) {
                    try current.append(arena, ' ');
                    try current.appendSlice(arena, trimmed);
                } else if (has_current) {
                    const text = try arena.dupe(u8, trim(current.items));
                    try entries.append(arena, .{
                        .text = text,
                        .kind = kind_override orelse classify_queue_kind(text),
                        .source = effective_source,
                    });
                    current.clearRetainingCapacity();
                    has_current = false;
                }
            },
        }
    }

    if (has_current) {
        const text = try arena.dupe(u8, trim(current.items));
        try entries.append(arena, .{
            .text = text,
            .kind = kind_override orelse classify_queue_kind(text),
            .source = effective_source,
        });
    }

    return entries.toOwnedSlice(arena);
}

fn find_existing_import(db: Db, source: Source, text: []const u8) Error!?i64 {
    const src = source_cols(source);
    var stmt = try db.prepare(
        "SELECT id FROM commitment WHERE source_tag = ?1 AND source_text = ?2 " ++
            "AND source_id = ?3 AND text = ?4 ORDER BY id ASC LIMIT 1",
    );
    defer stmt.finalize();
    try stmt.bind_text(1, src.tag);
    try stmt.bind_text(2, src.text);
    try stmt.bind_int(3, src.id);
    try stmt.bind_text(4, text);
    if (!try stmt.step()) return null;
    return stmt.column_int(0);
}

/// Imports open commitments atomically, skipping any item whose stable key
/// `(source, text)` already exists in `project.db` (in any state).
pub fn import_entries(
    db: Db,
    arena: Allocator,
    entries: []const New,
    now_ms: i64,
) Error!Result(ImportReport) {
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
    var committed = false;
    defer if (!committed) {
        db.exec("ROLLBACK") catch |err| {
            std.log.warn("commitments: rollback failed in import_entries: {t}", .{err});
        };
    };
    var added_ids: std.ArrayList(i64) = .empty;
    var existing_ids: std.ArrayList(i64) = .empty;
    for (cleaned) |entry| {
        if (try find_existing_import(db, entry.source, entry.text)) |existing| {
            try append_unique_id(arena, &existing_ids, existing);
            continue;
        }
        const id = try insert_one(db, entry, now_ms);
        try added_ids.append(arena, id);
    }
    try db.exec("COMMIT");
    committed = true;
    return .{ .ok = .{
        .added_ids = try added_ids.toOwnedSlice(arena),
        .existing_ids = try existing_ids.toOwnedSlice(arena),
    } };
}

fn append_short_text(
    arena: Allocator,
    out: *std.ArrayList(u8),
    raw: []const u8,
    max_bytes: usize,
) Allocator.Error!void {
    const trimmed = trim(raw);
    var clean: std.ArrayList(u8) = .empty;
    var prev_space = false;
    for (trimmed) |b| {
        const is_ws = b == ' ' or b == '\t' or b == '\n' or b == '\r';
        if (is_ws) {
            if (!prev_space) {
                try clean.append(arena, ' ');
                prev_space = true;
            }
        } else {
            try clean.append(arena, b);
            prev_space = false;
        }
    }
    const line = clean.items;
    if (line.len <= max_bytes) {
        try out.appendSlice(arena, line);
        return;
    }
    var end = max_bytes;
    while (end > 0 and (line[end] & 0xc0) == 0x80) : (end -= 1) {}
    try out.appendSlice(arena, std.mem.trimEnd(u8, line[0..end], " "));
    try out.appendSlice(arena, "...");
}

/// Formats a short, model-visible summary of open unowned commitments for merge result text.
/// Returns `""` when `items` is empty so merge text stays unchanged when none exist.
pub fn format_unowned_open_summary(
    arena: Allocator,
    items: []const Item,
) Allocator.Error![]const u8 {
    if (items.len == 0) return "";
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "open unowned commitments ({d}): ", .{items.len});
    const shown = @min(items.len, MERGE_UNOWNED_PREVIEW_MAX);
    for (items[0..shown], 0..) |item, i| {
        if (i > 0) try out.appendSlice(arena, ", ");
        try out.print(arena, "#{d} ", .{item.id});
        try append_short_text(arena, &out, item.text, MERGE_UNOWNED_TEXT_MAX);
    }
    if (items.len > shown) {
        try out.print(arena, " (+{d} more)", .{items.len - shown});
    }
    return out.items;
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

fn has_open_parts_db(db: Db, commitment_id: i64) Error!bool {
    if (!try table_exists(db, "commitment_part")) return false;
    var stmt = try db.prepare(
        "SELECT 1 FROM commitment_part WHERE commitment = ?1 " ++
            "AND state_tag IN ('open', 'owned', 'in_lane') LIMIT 1",
    );
    defer stmt.finalize();
    try stmt.bind_int(1, commitment_id);
    return try stmt.step();
}

/// True when any commitment linked to `request_id` is still open or has an open part.
fn has_open_commitment_for_request(db: Db, request_id: i64) Error!bool {
    if (!try table_exists(db, "commitment")) return false;
    const has_parts_table = try table_exists(db, "commitment_part");
    const sql = if (has_parts_table)
        "SELECT 1 FROM commitment c WHERE c.source_tag = 'user_message' AND c.source_id = ?1 " ++
            "AND (c.state_tag IN ('open', 'owned', 'in_lane') " ++
            "OR (c.state_tag != 'dropped' AND EXISTS (SELECT 1 FROM commitment_part p " ++
            "WHERE p.commitment = c.id AND p.state_tag IN ('open', 'owned', 'in_lane')))) LIMIT 1"
    else
        "SELECT 1 FROM commitment c WHERE c.source_tag = 'user_message' AND c.source_id = ?1 " ++
            "AND c.state_tag IN ('open', 'owned', 'in_lane') LIMIT 1";
    var stmt = try db.prepare(sql);
    defer stmt.finalize();
    try stmt.bind_int(1, request_id);
    return try stmt.step();
}

/// The state an open commitment takes when one of its parts moves: the part's owner or
/// lane, or merged with the part's commit only when no part remains open (a verified part
/// leaves the commitment merged: the commitment is verified only by its own call).
/// Null: the commitment keeps its state.
fn derived_parent_state(parent_tag: StateTag, part_state: State, has_open: bool) ?State {
    if (parent_tag != .open) return null;
    return switch (part_state) {
        .open, .dropped => null,
        .owned, .in_lane => part_state,
        .merged => if (has_open) null else part_state,
        .verified => |v| if (has_open) null else .{ .merged = .{ .commit = v.commit } },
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
    if (clean == .merged or clean == .verified) {
        const parts = try list_parts(db, arena, id);
        var open_list: std.ArrayList(Part) = .empty;
        for (parts) |part| {
            const blocked = switch (clean) {
                .merged => !is_closed_state(std.meta.activeTag(part.state)),
                .verified => std.meta.activeTag(part.state) != .verified,
                else => false,
            };
            if (blocked) try open_list.append(arena, part);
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
    const has_open = try has_open_parts_db(db, id);
    if (derived_parent_state(parent_tag, clean, has_open)) |derived| {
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

/// Closes the request row in planner.db that a closed commitment links to (source
/// user_message is the request row id). The caller changes the commitment in project.db
/// first; a row this leaves open shows in `open_requests`. Merged and verified make the row
/// done with the commit when no part remains open; dropped drops it with the commitment's reason.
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
        .merged => |v| blk: {
            if (has_open_parts(item.parts)) return .none;
            break :blk .{ .done = v.commit };
        },
        .verified => |v| blk: {
            if (has_open_parts(item.parts)) return .none;
            break :blk .{ .done = v.commit };
        },
        .dropped => |v| .{ .dropped = .{
            .decision = v.reason,
            .actor = actor,
            .session_db = session_db,
        } },
    };
    const row = try backlog.get(planner_db, arena, project, request) orelse return .none;
    if (backlog.is_closed_state(row.state)) return .none;
    return switch (try backlog.set(planner_db, project, request, change, now_ms)) {
        .ok => .{ .closed = .{
            .request = request,
            .state = if (change == .dropped) .dropped else .done,
        } },
        .refused => |refusal| .{ .refused = .{ .request = request, .refusal = refusal } },
    };
}

/// Closes an open, untriaged, unowned request row in planner.db when the model answers it
/// directly (`answer_ref` is the assistant message id). Rows already closed, assigned to a lane,
/// triaged, or linked to an open commitment stay untouched.
pub fn close_answered_request(
    db: Db,
    planner_db: Db,
    arena: Allocator,
    project: []const u8,
    request_id: i64,
    answer_ref: []const u8,
    now_ms: i64,
) CloseError!RequestClose {
    const clean_ref = trim(answer_ref);
    if (project.len == 0 or request_id <= 0 or clean_ref.len == 0) return .none;
    const row = try backlog.get(planner_db, arena, project, request_id) orelse return .none;
    if (!backlog.is_request_kind(row.kind)) return .none;
    if (row.state != .open or row.triaged or row.run.len > 0) return .none;
    if (try has_open_commitment_for_request(db, request_id)) return .none;
    const ref = if (clean_ref.len > backlog.REF_BYTES_MAX)
        clean_ref[0..backlog.REF_BYTES_MAX]
    else
        clean_ref;
    return switch (try backlog.set(planner_db, project, request_id, .{ .done = ref }, now_ms)) {
        .ok => .{ .closed = .{ .request = request_id, .state = .done } },
        .refused => |refusal| .{ .refused = .{ .request = request_id, .refusal = refusal } },
    };
}

fn append_unique_id(arena: Allocator, list: *std.ArrayList(i64), value: i64) Allocator.Error!void {
    for (list.items) |existing| {
        if (existing == value) return;
    }
    try list.append(arena, value);
}

/// Updates commitments, commitment parts, and request rows when lane `run_id` merges.
/// - Parts owned by `run_id` move to `merged`.
/// - A commitment with an open part stays open (and leaves `in_lane`/`owned` for `run_id` to
///   `open`); its linked request row stays open too.
/// - A commitment owned by `run_id` (or whose last open part just merged) with no open parts
///   moves to `merged` and closes its linked request row as `done`.
/// - Any remaining open request row directly owned by `run_id` closes as `done`, unless an open
///   commitment still links to it.
pub fn on_lane_merge(
    db: Db,
    planner_db: ?Db,
    arena: Allocator,
    project: []const u8,
    run_id: []const u8,
    commit_ref: []const u8,
    now_ms: i64,
) CloseError!LaneMergeReport {
    const clean_run = trim(run_id);
    if (clean_run.len == 0) return .{};
    const raw_commit = trim(commit_ref);
    const chosen = if (raw_commit.len > 0) raw_commit else clean_run;
    const max_len = @min(FIELD_BYTES_MAX, backlog.REF_BYTES_MAX);
    const effective_commit = if (chosen.len > max_len) chosen[0..max_len] else chosen;
    const merged_state: State = .{ .merged = .{ .commit = effective_commit } };
    const merged_cols = state_cols(merged_state);

    var merged_parts: std.ArrayList(Part) = .empty;
    var merged_commitments: std.ArrayList(i64) = .empty;
    var kept_open_commitments: std.ArrayList(i64) = .empty;
    var candidate_requests: std.ArrayList(i64) = .empty;
    var closed_requests: std.ArrayList(i64) = .empty;
    var kept_open_requests: std.ArrayList(i64) = .empty;

    const has_commitments = try table_exists(db, "commitment");
    if (has_commitments) {
        try db.exec("BEGIN IMMEDIATE");
        var committed = false;
        defer if (!committed) {
            db.exec("ROLLBACK") catch |err| {
                std.log.warn("commitments: rollback failed in on_lane_merge: {t}", .{err});
            };
        };

        var touched: std.ArrayList(i64) = .empty;

        if (try table_exists(db, "commitment_part")) {
            var pselect = try db.prepare(
                "SELECT p.commitment, p.kind, p.created FROM commitment_part p " ++
                    "JOIN commitment c ON c.id = p.commitment " ++
                    "WHERE p.run = ?1 AND p.state_tag IN ('owned', 'in_lane') " ++
                    "AND c.state_tag != 'dropped' ORDER BY p.commitment ASC, p.kind ASC",
            );
            defer pselect.finalize();
            try pselect.bind_text(1, clean_run);
            while (try pselect.step()) {
                const cid = pselect.column_int(0);
                const pk = std.meta.stringToEnum(PartKind, pselect.column_text(1)) orelse
                    return error.Mismatch;
                const created = pselect.column_int(2);
                try merged_parts.append(arena, .{
                    .commitment = cid,
                    .kind = pk,
                    .state = merged_state,
                    .created = created,
                    .updated = now_ms,
                });
                try append_unique_id(arena, &touched, cid);
            }
            for (merged_parts.items) |part| {
                var pupd = try db.prepare(
                    "UPDATE commitment_part SET state_tag = ?1, run = ?2, branch = ?3, " ++
                        "\"commit\" = ?4, gate = ?5, test = ?6, reason = ?7, by_user = ?8, " ++
                        "updated = ?9 WHERE commitment = ?10 AND kind = ?11",
                );
                defer pupd.finalize();
                try pupd.bind_text(1, merged_cols.tag);
                try pupd.bind_text(2, merged_cols.run);
                try pupd.bind_text(3, merged_cols.branch);
                try pupd.bind_text(4, merged_cols.commit);
                try pupd.bind_text(5, merged_cols.gate);
                try pupd.bind_text(6, merged_cols.@"test");
                try pupd.bind_text(7, merged_cols.reason);
                try pupd.bind_int(8, merged_cols.by_user);
                try pupd.bind_int(9, now_ms);
                try pupd.bind_int(10, part.commitment);
                try pupd.bind_text(11, @tagName(part.kind));
                _ = try pupd.step();
            }
        }

        {
            var cselect = try db.prepare(
                "SELECT id FROM commitment WHERE run = ?1 " ++
                    "AND state_tag IN ('owned', 'in_lane') ORDER BY id ASC",
            );
            defer cselect.finalize();
            try cselect.bind_text(1, clean_run);
            while (try cselect.step()) {
                try append_unique_id(arena, &touched, cselect.column_int(0));
            }
        }

        for (touched.items) |cid| {
            const item = (try get(db, arena, cid)) orelse continue;
            const current_tag = std.meta.activeTag(item.state);
            if (is_closed_state(current_tag)) continue;

            const current_run: []const u8 = switch (item.state) {
                .owned => |r| r,
                .in_lane => |v| v.run,
                else => "",
            };
            const owned_by_lane = std.mem.eql(u8, current_run, clean_run);
            const open_parts = has_open_parts(item.parts);
            if (item.parts.len > 0 and open_parts) {
                if (owned_by_lane) {
                    try write_state(db, cid, state_cols(.open), now_ms);
                } else {
                    var touch = try db.prepare(
                        "UPDATE commitment SET updated = ?1 WHERE id = ?2",
                    );
                    defer touch.finalize();
                    try touch.bind_int(1, now_ms);
                    try touch.bind_int(2, cid);
                    _ = try touch.step();
                }
                try append_unique_id(arena, &kept_open_commitments, cid);
                if (item.source == .user_message) {
                    try append_unique_id(arena, &kept_open_requests, item.source.user_message);
                }
            } else if (!all_parts_dropped(item.parts)) {
                try write_state(db, cid, merged_cols, now_ms);
                try append_unique_id(arena, &merged_commitments, cid);
                if (item.source == .user_message) {
                    try append_unique_id(arena, &candidate_requests, item.source.user_message);
                }
            }
        }

        try db.exec("COMMIT");
        committed = true;
    }

    if (planner_db) |pdb| {
        if (project.len > 0) {
            for (candidate_requests.items) |req_id| {
                if (try has_open_commitment_for_request(db, req_id)) {
                    try append_unique_id(arena, &kept_open_requests, req_id);
                    continue;
                }
                const row = try backlog.get(pdb, arena, project, req_id) orelse continue;
                if (backlog.is_closed_state(row.state)) continue;
                const done_change: backlog.Change = .{ .done = effective_commit };
                switch (try backlog.set(pdb, project, req_id, done_change, now_ms)) {
                    .ok => try append_unique_id(arena, &closed_requests, req_id),
                    .refused => {},
                }
            }

            const owned_rows = try backlog.list_open_for_run(pdb, arena, project, clean_run);
            for (owned_rows) |row| {
                if (try has_open_commitment_for_request(db, row.id)) {
                    try append_unique_id(arena, &kept_open_requests, row.id);
                    continue;
                }
                switch (try backlog.set(
                    pdb,
                    project,
                    row.id,
                    .{ .done = effective_commit },
                    now_ms,
                )) {
                    .ok => try append_unique_id(arena, &closed_requests, row.id),
                    .refused => {},
                }
            }
        }
    }

    const unowned_open: []const Item = if (has_commitments)
        try list_by_state(db, arena, .open)
    else
        &.{};

    return .{
        .merged_parts = try merged_parts.toOwnedSlice(arena),
        .merged_commitments = try merged_commitments.toOwnedSlice(arena),
        .kept_open_commitments = try kept_open_commitments.toOwnedSlice(arena),
        .closed_requests = try closed_requests.toOwnedSlice(arena),
        .kept_open_requests = try kept_open_requests.toOwnedSlice(arena),
        .unowned_open = unowned_open,
    };
}

const PROJECT_FILE_BYTES_MAX: usize = 64 * 1024;

fn resolve_backlog_project(
    arena: Allocator,
    io: std.Io,
    project_root: []const u8,
    project_id: []const u8,
) Allocator.Error![]const u8 {
    if (project_id.len > 0) return project_id;
    if (project_root.len == 0) return "";
    const state = paths.project_file(arena, paths.Os.native, project_root, .state) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return project_root,
        };
    const path = paths.join(arena, paths.Os.native, &.{ state, "project.json" }) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return project_root,
        };
    const text = std.Io.Dir.cwd().readFileAlloc(
        io,
        path,
        arena,
        .limited(PROJECT_FILE_BYTES_MAX),
    ) catch return project_root;
    const ProjectFile = struct { id: []const u8 = "" };
    const parsed = codec.decode(ProjectFile, arena, text, null) catch return project_root;
    return if (parsed.id.len > 0) parsed.id else project_root;
}

/// planner.db and the backlog project of a host that knows only its folders: the request rows
/// of a lane that a workflow starts. `on_lane_merge_from_roots` reads the same project.
pub const Ledger = struct {
    planner_db: Db,
    project: []const u8,

    /// Null: there is no `state_root`, or planner.db does not open.
    pub fn open(
        arena: Allocator,
        io: std.Io,
        state_root: []const u8,
        project_root: []const u8,
    ) Allocator.Error!?Ledger {
        if (state_root.len == 0) return null;
        const joined = try std.fs.path.join(arena, &.{ state_root, "planner.db" });
        var refusal: store.Refusal = .{};
        var planner_db = store.open(
            .planner,
            try arena.dupeSentinel(u8, joined, 0),
            .read_write,
            &refusal,
        ) catch |err| {
            std.log.warn("commitments: planner.db open failed on lane start: {t}", .{err});
            return null;
        };
        errdefer planner_db.close();
        return .{
            .planner_db = planner_db,
            .project = try resolve_backlog_project(arena, io, project_root, ""),
        };
    }

    pub fn close(ledger: *Ledger) void {
        ledger.planner_db.close();
        ledger.* = undefined;
    }
};

/// Best-effort hook for lane cleanup sites: opens `planner.db` from `state_root` when present,
/// reconciles commitments, parts, and request rows for merged lane `run_id`, and returns a short
/// summary of open unowned commitments (empty when none remain).
pub fn on_lane_merge_from_roots(
    db: Db,
    arena: Allocator,
    io: std.Io,
    state_root: []const u8,
    project_root: []const u8,
    project_id: []const u8,
    run_id: []const u8,
    commit_ref: []const u8,
    now_ms: i64,
) []const u8 {
    if (run_id.len == 0) return "";
    var scratch_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();

    var planner_db: ?Db = null;
    defer if (planner_db) |*pdb| pdb.close();
    if (state_root.len > 0) {
        if (std.fs.path.join(scratch, &.{ state_root, "planner.db" })) |joined| {
            if (scratch.dupeSentinel(u8, joined, 0)) |zpath| {
                var refusal: store.Refusal = .{};
                planner_db = store.open(.planner, zpath, .read_write, &refusal) catch |err| blk: {
                    std.log.warn("commitments: planner.db open failed on lane merge {s}: {t}", .{
                        run_id,
                        err,
                    });
                    break :blk null;
                };
            } else |err| {
                std.log.warn("commitments: path alloc failed on lane merge {s}: {t}", .{
                    run_id,
                    err,
                });
            }
        } else |err| {
            std.log.warn("commitments: path join failed on lane merge {s}: {t}", .{
                run_id,
                err,
            });
        }
    }

    const project = resolve_backlog_project(scratch, io, project_root, project_id) catch |err| blk: {
        std.log.warn("commitments: project resolve failed on lane merge {s}: {t}", .{
            run_id,
            err,
        });
        break :blk project_root;
    };

    const rep = on_lane_merge(db, planner_db, scratch, project, run_id, commit_ref, now_ms) catch |err| {
        std.log.warn("commitments: lane merge close failed for {s}: {t}", .{ run_id, err });
        return "";
    };
    return format_unowned_open_summary(arena, rep.unowned_open) catch |err| {
        std.log.warn("commitments: unowned summary alloc failed for {s}: {t}", .{ run_id, err });
        return "";
    };
}

/// Links request rows to a lane that starts. Each open row of `requests` goes to
/// `in_lane{run}`, and an `open` or `owned` commitment of source `user_message=N` goes to
/// `in_lane{run, branch}`; `on_lane_merge` closes both. Returns the rows it moved.
pub fn on_lane_start(
    db: Db,
    planner_db: Db,
    arena: Allocator,
    project: []const u8,
    run_id: []const u8,
    branch: []const u8,
    requests: []const i64,
    now_ms: i64,
) CloseError![]const i64 {
    std.debug.assert(run_id.len > 0);
    std.debug.assert(requests.len <= LIST_MAX);
    const has_commitments = try table_exists(db, "commitment");
    var moved: std.ArrayList(i64) = .empty;
    for (requests) |request| {
        const row = try backlog.get(planner_db, arena, project, request) orelse continue;
        if (backlog.is_closed_state(row.state)) continue;
        const lane: backlog.Change = .{ .in_lane = .{ .run = run_id } };
        switch (try backlog.set(planner_db, project, request, lane, now_ms)) {
            .ok => try moved.append(arena, request),
            .refused => continue,
        }
        if (!has_commitments) continue;
        var stmt = try db.prepare(
            "UPDATE commitment SET state_tag = 'in_lane', run = ?1, branch = ?2, updated = ?3 " ++
                "WHERE source_tag = 'user_message' AND source_id = ?4 " ++
                "AND state_tag IN ('open', 'owned')",
        );
        defer stmt.finalize();
        try stmt.bind_text(1, run_id);
        try stmt.bind_text(2, branch);
        try stmt.bind_int(3, now_ms);
        try stmt.bind_int(4, request);
        _ = try stmt.step();
    }
    return moved.toOwnedSlice(arena);
}

const GREEN_TAG_PREFIX = "green/";
const GREEN_REF_PREFIX = "refs/tags/green/";
const GREEN_TAG_FORMAT =
    "--format=%(refname:short)%09%(objecttype)%09%(*objecttype)%09%(*objectname)%09%(objectname)";

const GitObjectType = enum {
    commit,
    tag,
};

const GreenTag = struct {
    tag: []const u8,
    commit: []const u8,
};

const MergedPartCandidate = struct {
    commitment: i64,
    kind: PartKind,
    commit: []const u8,
    created: i64,
};

const MergedCommitmentCandidate = struct {
    id: i64,
    commit: []const u8,
};

const VerifiedPartPlan = struct {
    candidate: MergedPartCandidate,
    test_ref: []const u8,
};

const VerifiedCommitmentPlan = struct {
    id: i64,
    commit: []const u8,
    test_ref: []const u8,
};

const GreenResolver = union(enum) {
    specific: struct {
        commit: []const u8,
        test_ref: []const u8,
    },
    repo_tags,
};

fn is_valid_commit_arg(ref: []const u8) bool {
    return ref.len > 0 and ref.len <= FIELD_BYTES_MAX and ref[0] != '-';
}

fn parse_green_tag_line(raw_line: []const u8) ?GreenTag {
    const line = std.mem.trimEnd(u8, raw_line, "\r\n");
    if (line.len == 0) return null;
    var fields = std.mem.splitScalar(u8, line, '\t');
    const tag = fields.next() orelse return null;
    const obj_type_raw = fields.next() orelse return null;
    const deref_type_raw = fields.next() orelse return null;
    const deref_sha = fields.next() orelse return null;
    const obj_sha = fields.next() orelse return null;

    if (!std.mem.startsWith(u8, tag, GREEN_TAG_PREFIX)) return null;
    if (tag.len > FIELD_BYTES_MAX) return null;
    const suffix = tag[GREEN_TAG_PREFIX.len..];
    if (suffix.len < 4) return null;
    for (suffix) |c| {
        if (!std.ascii.isHex(c)) return null;
    }

    const obj_type = std.meta.stringToEnum(GitObjectType, obj_type_raw) orelse return null;
    const commit_sha: []const u8 = switch (obj_type) {
        .commit => obj_sha,
        .tag => blk: {
            const deref_type = std.meta.stringToEnum(GitObjectType, deref_type_raw) orelse
                return null;
            if (deref_type != .commit) return null;
            break :blk deref_sha;
        },
    };
    if (commit_sha.len < suffix.len) return null;
    if (!std.ascii.startsWithIgnoreCase(commit_sha, suffix)) return null;
    return .{ .tag = tag, .commit = commit_sha };
}

fn has_any_green_tag(
    arena: Allocator,
    io: std.Io,
    repo_root: []const u8,
) Allocator.Error!bool {
    const out = (try git_exec.git(
        arena,
        io,
        repo_root,
        &.{ "for-each-ref", "--count=1", "--format=%(refname:short)", GREEN_REF_PREFIX },
    )) orelse return false;
    return std.mem.trim(u8, out, " \t\r\n").len > 0;
}

fn is_ancestor(
    arena: Allocator,
    io: std.Io,
    repo_root: []const u8,
    ancestor_commit: []const u8,
    descendant_commit: []const u8,
) Allocator.Error!bool {
    if (!is_valid_commit_arg(ancestor_commit) or !is_valid_commit_arg(descendant_commit)) {
        return false;
    }
    return (try git_exec.git(
        arena,
        io,
        repo_root,
        &.{ "merge-base", "--is-ancestor", ancestor_commit, descendant_commit },
    )) != null;
}

fn find_green_tag_for_commit(
    arena: Allocator,
    io: std.Io,
    repo_root: []const u8,
    commit_c: []const u8,
) Allocator.Error!?[]const u8 {
    if (!is_valid_commit_arg(commit_c)) return null;
    const out = (try git_exec.git(arena, io, repo_root, &.{
        "for-each-ref",
        "--sort=-creatordate",
        "--contains",
        commit_c,
        GREEN_TAG_FORMAT,
        GREEN_REF_PREFIX,
    })) orelse return null;
    var lines = std.mem.splitScalar(u8, out, '\n');
    while (lines.next()) |line| {
        if (parse_green_tag_line(line)) |parsed| return parsed.tag;
    }
    return null;
}

fn has_unverified_parts_db(db: Db, commitment_id: i64) Error!bool {
    if (!try table_exists(db, "commitment_part")) return false;
    var stmt = try db.prepare(
        "SELECT 1 FROM commitment_part WHERE commitment = ?1 " ++
            "AND state_tag IN ('open', 'owned', 'in_lane', 'merged') LIMIT 1",
    );
    defer stmt.finalize();
    try stmt.bind_int(1, commitment_id);
    return try stmt.step();
}

fn resolve_green_test_ref(
    cache: *std.StringHashMapUnmanaged(?[]const u8),
    arena: Allocator,
    io: std.Io,
    repo_root: []const u8,
    resolver: GreenResolver,
    commit_c: []const u8,
) Allocator.Error!?[]const u8 {
    if (cache.get(commit_c)) |cached| return cached;
    const found: ?[]const u8 = switch (resolver) {
        .specific => |spec| if (try is_ancestor(arena, io, repo_root, commit_c, spec.commit))
            spec.test_ref
        else
            null,
        .repo_tags => try find_green_tag_for_commit(arena, io, repo_root, commit_c),
    };
    try cache.put(arena, commit_c, found);
    return found;
}

fn verify_merged_against_green(
    db: Db,
    planner_db: ?Db,
    arena: Allocator,
    io: std.Io,
    repo_root: []const u8,
    project: []const u8,
    resolver: GreenResolver,
    now_ms: i64,
) CloseError!GreenGateReport {
    if (repo_root.len == 0 or !try table_exists(db, "commitment")) return .{};

    var part_candidates: std.ArrayList(MergedPartCandidate) = .empty;
    if (try table_exists(db, "commitment_part")) {
        var pstmt = try db.prepare(
            "SELECT p.commitment, p.kind, p.\"commit\", p.created " ++
                "FROM commitment_part p JOIN commitment c ON c.id = p.commitment " ++
                "WHERE p.state_tag = 'merged' AND c.state_tag != 'dropped' " ++
                "ORDER BY p.commitment ASC, p.kind ASC LIMIT ?1",
        );
        defer pstmt.finalize();
        try pstmt.bind_int(1, LIST_MAX);
        while (try pstmt.step()) {
            const pk = std.meta.stringToEnum(PartKind, pstmt.column_text(1)) orelse
                return error.Mismatch;
            const sha = trim(pstmt.column_text(2));
            if (sha.len == 0) continue;
            try part_candidates.append(arena, .{
                .commitment = pstmt.column_int(0),
                .kind = pk,
                .commit = try arena.dupe(u8, sha),
                .created = pstmt.column_int(3),
            });
        }
    }

    var item_candidates: std.ArrayList(MergedCommitmentCandidate) = .empty;
    {
        var cstmt = try db.prepare(
            "SELECT id, \"commit\" FROM commitment WHERE state_tag = 'merged' " ++
                "ORDER BY id ASC LIMIT ?1",
        );
        defer cstmt.finalize();
        try cstmt.bind_int(1, LIST_MAX);
        while (try cstmt.step()) {
            const sha = trim(cstmt.column_text(1));
            if (sha.len == 0) continue;
            try item_candidates.append(arena, .{
                .id = cstmt.column_int(0),
                .commit = try arena.dupe(u8, sha),
            });
        }
    }

    if (part_candidates.items.len == 0 and item_candidates.items.len == 0) return .{};

    if (resolver == .repo_tags) {
        if (!try has_any_green_tag(arena, io, repo_root)) return .{};
    }

    // Resolve git ancestry outside any SQLite write transaction.
    var cache: std.StringHashMapUnmanaged(?[]const u8) = .empty;
    var part_plans: std.ArrayList(VerifiedPartPlan) = .empty;
    for (part_candidates.items) |cand| {
        if (try resolve_green_test_ref(&cache, arena, io, repo_root, resolver, cand.commit)) |ref| {
            try part_plans.append(arena, .{ .candidate = cand, .test_ref = ref });
        }
    }

    var item_plans: std.ArrayList(VerifiedCommitmentPlan) = .empty;
    for (item_candidates.items) |cand| {
        if (try resolve_green_test_ref(&cache, arena, io, repo_root, resolver, cand.commit)) |ref| {
            try item_plans.append(arena, .{
                .id = cand.id,
                .commit = cand.commit,
                .test_ref = ref,
            });
        }
    }

    if (part_plans.items.len == 0 and item_plans.items.len == 0) return .{};

    var verified_parts: std.ArrayList(Part) = .empty;
    var verified_commitments: std.ArrayList(i64) = .empty;
    var closed_requests: std.ArrayList(i64) = .empty;

    {
        try db.exec("BEGIN IMMEDIATE");
        var committed = false;
        defer if (!committed) {
            db.exec("ROLLBACK") catch |err| {
                std.log.warn("commitments: rollback failed in on_green_gate: {t}", .{err});
            };
        };

        for (part_plans.items) |plan| {
            const next: State = .{ .verified = .{
                .commit = plan.candidate.commit,
                .@"test" = plan.test_ref,
            } };
            const cols = state_cols(next);
            var pupd = try db.prepare(
                "UPDATE commitment_part SET state_tag = ?1, run = ?2, branch = ?3, " ++
                    "\"commit\" = ?4, gate = ?5, test = ?6, reason = ?7, by_user = ?8, " ++
                    "updated = ?9 WHERE commitment = ?10 AND kind = ?11 " ++
                    "AND state_tag = 'merged' AND \"commit\" = ?12",
            );
            defer pupd.finalize();
            try pupd.bind_text(1, cols.tag);
            try pupd.bind_text(2, cols.run);
            try pupd.bind_text(3, cols.branch);
            try pupd.bind_text(4, cols.commit);
            try pupd.bind_text(5, cols.gate);
            try pupd.bind_text(6, cols.@"test");
            try pupd.bind_text(7, cols.reason);
            try pupd.bind_int(8, cols.by_user);
            try pupd.bind_int(9, now_ms);
            try pupd.bind_int(10, plan.candidate.commitment);
            try pupd.bind_text(11, @tagName(plan.candidate.kind));
            try pupd.bind_text(12, plan.candidate.commit);
            _ = try pupd.step();
            if (db.changes() > 0) {
                try verified_parts.append(arena, .{
                    .commitment = plan.candidate.commitment,
                    .kind = plan.candidate.kind,
                    .state = next,
                    .created = plan.candidate.created,
                    .updated = now_ms,
                });
            }
        }

        for (item_plans.items) |plan| {
            if (try has_unverified_parts_db(db, plan.id)) continue;
            const next: State = .{ .verified = .{
                .commit = plan.commit,
                .@"test" = plan.test_ref,
            } };
            const cols = state_cols(next);
            var cupd = try db.prepare(
                "UPDATE commitment SET state_tag = ?1, run = ?2, branch = ?3, " ++
                    "\"commit\" = ?4, gate = ?5, test = ?6, reason = ?7, by_user = ?8, " ++
                    "updated = ?9 WHERE id = ?10 AND state_tag = 'merged' AND \"commit\" = ?11",
            );
            defer cupd.finalize();
            try cupd.bind_text(1, cols.tag);
            try cupd.bind_text(2, cols.run);
            try cupd.bind_text(3, cols.branch);
            try cupd.bind_text(4, cols.commit);
            try cupd.bind_text(5, cols.gate);
            try cupd.bind_text(6, cols.@"test");
            try cupd.bind_text(7, cols.reason);
            try cupd.bind_int(8, cols.by_user);
            try cupd.bind_int(9, now_ms);
            try cupd.bind_int(10, plan.id);
            try cupd.bind_text(11, plan.commit);
            _ = try cupd.step();
            if (db.changes() > 0) {
                try append_unique_id(arena, &verified_commitments, plan.id);
            }
        }

        try db.exec("COMMIT");
        committed = true;
    }

    if (planner_db) |pdb| {
        if (project.len > 0) {
            for (verified_commitments.items) |cid| {
                const item = (try get(db, arena, cid)) orelse continue;
                switch (try close_request(pdb, arena, project, item, .user, null, now_ms)) {
                    .closed => |closed| try append_unique_id(
                        arena,
                        &closed_requests,
                        closed.request,
                    ),
                    .none, .refused => {},
                }
            }
        }
    }

    return .{
        .verified_parts = try verified_parts.toOwnedSlice(arena),
        .verified_commitments = try verified_commitments.toOwnedSlice(arena),
        .closed_requests = try closed_requests.toOwnedSlice(arena),
    };
}

/// Moves each `merged{commit C}` commitment (and `merged{commit C}` part of a non-dropped
/// commitment) whose `C` is an ancestor of (or equal to) `green_commit` S to
/// `verified{commit C, test="green/S"}`, and closes the linked request row via `close_request`.
pub fn on_green_gate(
    db: Db,
    planner_db: ?Db,
    arena: Allocator,
    io: std.Io,
    repo_root: []const u8,
    project: []const u8,
    green_commit: []const u8,
    now_ms: i64,
) CloseError!GreenGateReport {
    const clean_commit = trim(green_commit);
    if (!is_valid_commit_arg(clean_commit)) return .{};
    if (GREEN_TAG_PREFIX.len + clean_commit.len > FIELD_BYTES_MAX) return .{};
    const test_ref = try arena.print("{s}{s}", .{ GREEN_TAG_PREFIX, clean_commit });
    return verify_merged_against_green(
        db,
        planner_db,
        arena,
        io,
        repo_root,
        project,
        .{ .specific = .{ .commit = clean_commit, .test_ref = test_ref } },
        now_ms,
    );
}

/// Reconciles `merged{commit C}` commitments and parts against local `green/<S>` git tags in
/// `repo_root`. Returns immediately without invoking git when no merged rows exist.
pub fn sync_green_gates(
    db: Db,
    planner_db: ?Db,
    arena: Allocator,
    io: std.Io,
    repo_root: []const u8,
    project: []const u8,
    now_ms: i64,
) CloseError!GreenGateReport {
    return verify_merged_against_green(
        db,
        planner_db,
        arena,
        io,
        repo_root,
        project,
        .repo_tags,
        now_ms,
    );
}

/// Request rows that are still open while the commitment that links them is merged,
/// verified or dropped (excluding commitments that still have open parts).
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
        const cid = stmt.column_int(0);
        const tag = std.meta.stringToEnum(StateTag, stmt.column_text(1)) orelse
            return error.Mismatch;
        if (tag != .dropped and try has_open_parts_db(db, cid)) continue;
        const request = stmt.column_int(2);
        const row = try backlog.get(planner_db, arena, project, request) orelse continue;
        if (backlog.is_closed_state(row.state)) continue;
        try out.append(arena, .{
            .commitment = cid,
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

test "commitments store: close_answered_request closes open request and keeps tracked" {
    var refusal: store.Refusal = .{};
    var pdb = try store.open(.project, ":memory:", .read_write, &refusal);
    defer pdb.close();
    try ensure(pdb);

    var planner = try store.open(.planner, ":memory:", .read_write, &refusal);
    defer planner.close();
    try backlog.ensure(planner);

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. Plain open said row closes on answer with answer_ref as done_ref.
    const r_qa = (try backlog.add(planner, "p1", .{
        .kind = .said,
        .text = "How does query work?",
        .actor = .user,
    }, 10)).ok;
    const res_qa = try close_answered_request(pdb, planner, arena, "p1", r_qa, "a_1", 20);
    try testing.expectEqual(RequestClose{ .closed = .{ .request = r_qa, .state = .done } }, res_qa);
    const got_qa = (try backlog.get(planner, arena, "p1", r_qa)).?;
    try testing.expectEqual(backlog.State.done, got_qa.state);
    try testing.expectEqualStrings("a_1", got_qa.done_ref);

    // 2. Request row linked to an open commitment stays open on answer.
    const r_work = (try backlog.add(planner, "p1", .{
        .kind = .said,
        .text = "Fix scroll overlap",
        .actor = .user,
    }, 30)).ok;
    _ = (try add(pdb, .{
        .text = "Fix scroll overlap",
        .kind = .fix,
        .source = .{ .user_message = r_work },
        .run = "yw_fix",
    }, 31)).ok;
    try testing.expectEqual(
        RequestClose.none,
        try close_answered_request(pdb, planner, arena, "p1", r_work, "a_2", 40),
    );
    try testing.expectEqual(
        backlog.State.open,
        (try backlog.get(planner, arena, "p1", r_work)).?.state,
    );

    // 3. Request row assigned to a lane stays in_lane on answer.
    const r_lane = (try backlog.add(planner, "p1", .{
        .kind = .request,
        .text = "Run in lane",
        .state = .in_lane,
        .run = "yw_l1",
        .actor = .model,
    }, 50)).ok;
    try testing.expectEqual(
        RequestClose.none,
        try close_answered_request(pdb, planner, arena, "p1", r_lane, "a_3", 60),
    );
    try testing.expectEqual(
        backlog.State.in_lane,
        (try backlog.get(planner, arena, "p1", r_lane)).?.state,
    );

    // 4. Non-request backlog task and already-rejected row are untouched.
    const t_task = (try backlog.add(planner, "p1", .{
        .kind = .task,
        .text = "Background task",
        .actor = .model,
    }, 70)).ok;
    try testing.expectEqual(
        RequestClose.none,
        try close_answered_request(pdb, planner, arena, "p1", t_task, "a_4", 80),
    );
    try testing.expectEqual(
        backlog.State.open,
        (try backlog.get(planner, arena, "p1", t_task)).?.state,
    );
}

test "commitments store: on_lane_merge closes owned requests and keeps parted commitments open" {
    var refusal: store.Refusal = .{};
    var pdb = try store.open(.project, ":memory:", .read_write, &refusal);
    defer pdb.close();
    try ensure(pdb);

    var planner = try store.open(.planner, ":memory:", .read_write, &refusal);
    defer planner.close();
    try backlog.ensure(planner);

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Direct request owned by yw_plain (no commitment).
    const r_plain = (try backlog.add(planner, "p1", .{
        .kind = .request,
        .text = "Plain lane request",
        .state = .in_lane,
        .run = "yw_plain",
        .actor = .model,
    }, 10)).ok;
    // Non-request task on the same lane must stay open.
    const t_plain = (try backlog.add(planner, "p1", .{
        .kind = .task,
        .text = "Non-request task",
        .state = .in_lane,
        .run = "yw_plain",
        .actor = .model,
    }, 11)).ok;
    // Request linked to a no-part commitment owned by yw_plain (request itself has no run).
    const r_linked = (try backlog.add(planner, "p1", .{
        .kind = .request,
        .text = "Linked commitment request",
        .actor = .model,
    }, 12)).ok;
    const c_linked = (try add(pdb, .{
        .text = "Linked commitment",
        .kind = .fix,
        .source = .{ .user_message = r_linked },
        .run = "yw_plain",
    }, 13)).ok;

    const rep1 = try on_lane_merge(pdb, planner, arena, "p1", "yw_plain", "sha_plain", 20);
    try testing.expectEqual(@as(usize, 1), rep1.merged_commitments.len);
    try testing.expectEqual(c_linked, rep1.merged_commitments[0]);
    try testing.expectEqual(@as(usize, 2), rep1.closed_requests.len);
    const got_plain = (try backlog.get(planner, arena, "p1", r_plain)).?;
    try testing.expectEqual(backlog.State.done, got_plain.state);
    try testing.expectEqualStrings("sha_plain", got_plain.done_ref);
    const got_linked = (try backlog.get(planner, arena, "p1", r_linked)).?;
    try testing.expectEqual(backlog.State.done, got_linked.state);
    const got_task = (try backlog.get(planner, arena, "p1", t_plain)).?;
    try testing.expectEqual(backlog.State.in_lane, got_task.state);
    const got_c = (try get(pdb, arena, c_linked)).?;
    try testing.expectEqual(StateTag.merged, std.meta.activeTag(got_c.state));

    // Parted commitment (code + wiring) linked to r_parted (even with r_parted.run = yw_code).
    const r_parted = (try backlog.add(planner, "p1", .{
        .kind = .request,
        .text = "Feature with code and wiring",
        .state = .in_lane,
        .run = "yw_code",
        .actor = .model,
    }, 30)).ok;
    const c_parted = (try add(pdb, .{
        .text = "Feature with parts",
        .kind = .feature,
        .source = .{ .user_message = r_parted },
        .parts = &.{ .code, .wiring },
    }, 31)).ok;
    _ = try set_part_state(
        pdb,
        c_parted,
        .code,
        .{ .in_lane = .{ .run = "yw_code", .branch = "ymir/yw_code" } },
        .model,
        null,
        32,
    );
    // Parent became in_lane(yw_code) via code part; wiring is still open.
    try testing.expectEqual(
        StateTag.in_lane,
        std.meta.activeTag((try get(pdb, arena, c_parted)).?.state),
    );

    // Code lane merges while wiring is still open -> commitment and request MUST stay open.
    const rep2 = try on_lane_merge(pdb, planner, arena, "p1", "yw_code", "sha_code", 40);
    try testing.expectEqual(@as(usize, 1), rep2.merged_parts.len);
    try testing.expectEqual(PartKind.code, rep2.merged_parts[0].kind);
    try testing.expectEqual(@as(usize, 0), rep2.merged_commitments.len);
    try testing.expectEqual(@as(usize, 1), rep2.kept_open_commitments.len);
    try testing.expectEqual(c_parted, rep2.kept_open_commitments[0]);
    try testing.expectEqual(@as(usize, 0), rep2.closed_requests.len);
    try testing.expectEqual(@as(usize, 1), rep2.kept_open_requests.len);
    try testing.expectEqual(r_parted, rep2.kept_open_requests[0]);

    const after_code = (try get(pdb, arena, c_parted)).?;
    try testing.expectEqual(StateTag.open, std.meta.activeTag(after_code.state));
    try testing.expectEqual(StateTag.merged, std.meta.activeTag(after_code.parts[0].state));
    try testing.expectEqual(StateTag.open, std.meta.activeTag(after_code.parts[1].state));
    try testing.expectEqual(
        backlog.State.in_lane,
        (try backlog.get(planner, arena, "p1", r_parted)).?.state,
    );

    // Wiring lane runs and merges -> all parts merged -> commitment merges and request closes.
    _ = try set_part_state(
        pdb,
        c_parted,
        .wiring,
        .{ .in_lane = .{ .run = "yw_wiring", .branch = "ymir/yw_wiring" } },
        .model,
        null,
        50,
    );
    const rep3 = try on_lane_merge(pdb, planner, arena, "p1", "yw_wiring", "sha_wiring", 60);
    try testing.expectEqual(@as(usize, 1), rep3.merged_parts.len);
    try testing.expectEqual(PartKind.wiring, rep3.merged_parts[0].kind);
    try testing.expectEqual(@as(usize, 1), rep3.merged_commitments.len);
    try testing.expectEqual(c_parted, rep3.merged_commitments[0]);
    try testing.expectEqual(@as(usize, 1), rep3.closed_requests.len);
    try testing.expectEqual(r_parted, rep3.closed_requests[0]);

    const after_wiring = (try get(pdb, arena, c_parted)).?;
    try testing.expectEqual(StateTag.merged, std.meta.activeTag(after_wiring.state));
    try testing.expectEqualStrings("sha_wiring", after_wiring.state.merged.commit);
    const req_done = (try backlog.get(planner, arena, "p1", r_parted)).?;
    try testing.expectEqual(backlog.State.done, req_done.state);
    try testing.expectEqualStrings("sha_wiring", req_done.done_ref);
}

test "commitments store: on_lane_merge lists unowned open items and stays empty when none" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var refusal: store.Refusal = .{};
    var pdb = try store.open(.project, ":memory:", .read_write, &refusal);
    defer pdb.close();

    // 1. Owned lane merges with no unowned open commitments -> unowned_open empty, summary "".
    const c_lane = (try add(pdb, .{
        .text = "Owned lane work",
        .kind = .feature,
        .source = .{ .decision = "docs/lane.md" },
        .run = "yw_m1",
    }, 10)).ok;
    const rep0 = try on_lane_merge(pdb, null, arena, "p1", "yw_m1", "sha1", 20);
    try testing.expectEqual(@as(usize, 1), rep0.merged_commitments.len);
    try testing.expectEqual(c_lane, rep0.merged_commitments[0]);
    try testing.expectEqual(@as(usize, 0), rep0.unowned_open.len);
    try testing.expectEqualStrings("", try format_unowned_open_summary(arena, rep0.unowned_open));

    // 2. Add 4 unowned open items (including one long text) and merge another lane.
    _ = (try add(pdb, .{
        .text = "Fix hook lock",
        .kind = .fix,
        .source = .{ .decision = "q.md" },
    }, 21)).ok;
    _ = (try add(pdb, .{
        .text = "Add bench suite",
        .kind = .bench,
        .source = .{ .decision = "q.md" },
    }, 22)).ok;
    _ = (try add(pdb, .{
        .text = "A very long commitment description that exceeds sixty bytes so truncation keeps it short",
        .kind = .feature,
        .source = .{ .decision = "q.md" },
    }, 23)).ok;
    _ = (try add(pdb, .{
        .text = "Fourth open item",
        .kind = .cleanup,
        .source = .{ .decision = "q.md" },
    }, 24)).ok;
    _ = (try add(pdb, .{
        .text = "Second lane work",
        .kind = .fix,
        .source = .{ .decision = "docs/lane2.md" },
        .run = "yw_m2",
    }, 25)).ok;

    const rep1 = try on_lane_merge(pdb, null, arena, "p1", "yw_m2", "sha2", 30);
    const chk = try check(pdb, arena);
    try testing.expectEqual(chk.unowned_open.len, rep1.unowned_open.len);
    try testing.expectEqual(@as(usize, 4), rep1.unowned_open.len);

    const summary = try format_unowned_open_summary(arena, rep1.unowned_open);
    try testing.expect(std.mem.startsWith(
        u8,
        summary,
        "open unowned commitments (4): #2 Fix hook lock, #3 Add bench suite, #4 ",
    ));
    try testing.expect(std.mem.endsWith(u8, summary, "... (+1 more)"));
    try testing.expect(std.mem.find(u8, summary, "Fourth open item") == null);
    try testing.expect(std.unicode.utf8ValidateSlice(summary));
}
