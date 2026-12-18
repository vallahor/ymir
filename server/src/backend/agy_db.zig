//! Read-only end-of-turn verifier for local conversation SQLite databases.
//! Inspects only the latest conversation step status in
//! `<session_folder>/antigravity-cli/conversations/<session_id>.db` to distinguish
//! a normal completed planner turn from a silent abort (quota, aborted, error, or empty).
//! Strictly fail-open: missing files, lock errors, or unknown schemas return `.unavailable`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const sqlite = @import("../store/sqlite.zig");

const BUSY_TIMEOUT_MS: u31 = 250;
const MAX_VALUE_BYTES: u31 = 256 * 1024;
const CONVERSATIONS_REL_DIR = "antigravity-cli/conversations";
/// Integer `step_type` written by `agy` 1.5.27+ for error steps in conversation SQLite DBs.
const STEP_TYPE_ERROR: i64 = 17;

pub const AbortReason = enum {
    quota,
    media_budget_exceeded,
    transport_error,
    planner_aborted,
    error_step,
    empty,
};

pub const TurnVerification = union(enum) {
    verified_final,
    silent_abort: AbortReason,
    unavailable,
};

const KnownTable = enum {
    steps,
    trajectory_steps,
    conversation_steps,
    turn_steps,
};

const ColumnRole = enum {
    step_type,
    status,
    error_info,
    payload,
    order_key,
};

const COLUMN_ROLE_MAP = std.StaticStringMap(ColumnRole).initComptime(.{
    .{ "type", .step_type },
    .{ "step_type", .step_type },
    .{ "steptype", .step_type },
    .{ "kind", .step_type },
    .{ "step_kind", .step_type },
    .{ "status", .status },
    .{ "state", .status },
    .{ "step_status", .status },
    .{ "outcome", .status },
    .{ "error", .error_info },
    .{ "error_message", .error_info },
    .{ "error_code", .error_info },
    .{ "abort_reason", .error_info },
    .{ "reason", .error_info },
    .{ "payload", .payload },
    .{ "data", .payload },
    .{ "content", .payload },
    .{ "json", .payload },
    .{ "body", .payload },
    .{ "text", .payload },
    .{ "message", .payload },
    .{ "metadata", .payload },
    .{ "id", .order_key },
    .{ "step_id", .order_key },
    .{ "seq", .order_key },
    .{ "sequence", .order_key },
    .{ "step_index", .order_key },
    .{ "idx", .order_key },
});

const JsonFieldRole = enum {
    step_type,
    status,
    error_info,
    final_text,
};

const JSON_FIELD_MAP = std.StaticStringMap(JsonFieldRole).initComptime(.{
    .{ "type", .step_type },
    .{ "stepType", .step_type },
    .{ "step_type", .step_type },
    .{ "kind", .step_type },
    .{ "status", .status },
    .{ "state", .status },
    .{ "outcome", .status },
    .{ "error", .error_info },
    .{ "errorMessage", .error_info },
    .{ "error_message", .error_info },
    .{ "errorCode", .error_info },
    .{ "error_code", .error_info },
    .{ "abortReason", .error_info },
    .{ "abort_reason", .error_info },
    .{ "reason", .error_info },
    .{ "text", .final_text },
    .{ "content", .final_text },
    .{ "response", .final_text },
    .{ "output", .final_text },
});

const StepSignal = enum {
    none,
    planner_final,
    completed,
    error_step,
    transport_error,
    media_budget_exceeded,
    planner_aborted,
    quota,
};

const EXACT_SIGNAL_MAP = std.StaticStringMap(StepSignal).initComptime(.{
    .{ "plannerfinal", .planner_final },
    .{ "planner_final", .planner_final },
    .{ "planner-final", .planner_final },
    .{ "step_planner_final", .planner_final },
    .{ "final_response", .planner_final },
    .{ "finalresponse", .planner_final },
    .{ "task_complete", .planner_final },
    .{ "turn_complete", .planner_final },
    .{ "completed", .completed },
    .{ "complete", .completed },
    .{ "done", .completed },
    .{ "succeeded", .completed },
    .{ "success", .completed },
    .{ "ok", .completed },
    .{ "quota", .quota },
    .{ "quota_exceeded", .quota },
    .{ "quota-exceeded", .quota },
    .{ "rate_limit", .quota },
    .{ "rate_limited", .quota },
    .{ "ratelimit", .quota },
    .{ "quota_exhausted", .quota },
    .{ "resource_exhausted", .quota },
    .{ "too_many_requests", .quota },
    .{ "planneraborted", .planner_aborted },
    .{ "planner_aborted", .planner_aborted },
    .{ "planner-aborted", .planner_aborted },
    .{ "aborted", .planner_aborted },
    .{ "abort", .planner_aborted },
    .{ "cancelled", .planner_aborted },
    .{ "canceled", .planner_aborted },
    .{ "interrupted", .planner_aborted },
    .{ "stopped", .planner_aborted },
    .{ "error", .error_step },
    .{ "error_step", .error_step },
    .{ "step_error", .error_step },
    .{ "failed", .error_step },
    .{ "failure", .error_step },
    .{ "exception", .error_step },
    .{ "timeout", .error_step },
    .{ "timed_out", .error_step },
    .{ "crash", .error_step },
});

const QUOTA_SUBSTRINGS = [_][]const u8{
    "quota",
    "rate_limit",
    "rate limit",
    "ratelimit",
    "resource_exhausted",
    "quota_exhausted",
    "resource exhausted",
    "too_many_requests",
    "too many requests",
    "http 429",
    "status 429",
    "code 429",
};

const ABORT_SUBSTRINGS = [_][]const u8{
    "planner_aborted",
    "planneraborted",
    "planner-aborted",
    "aborted",
    "cancelled",
    "canceled",
    "interrupted",
};

const MEDIA_BUDGET_SUBSTRINGS = [_][]const u8{
    "request inline media budget exceeded",
};

const TRANSPORT_ERROR_SUBSTRINGS = [_][]const u8{
    "there was a network issue connecting to the server",
    "unexpected eof",
    "stream idle timeout",
    "stream_idle_timeout",
    "context deadline exceeded",
    "stream reading error",
    ": eof",
};

const ERROR_SUBSTRINGS = [_][]const u8{
    "error",
    "failed",
    "failure",
    "exception",
    "timeout",
    "timed_out",
};

const TableColumn = struct {
    name: []const u8,
    role: ColumnRole,
};

const TableCandidate = struct {
    name: []const u8,
    priority: u8,
    columns: []TableColumn,
};

/// Verifies whether the latest step in
/// `<session_folder>/antigravity-cli/conversations/<session_id>.db` finished normally.
/// Rejects path traversal in `session_id` and fails open to `.unavailable`.
pub fn verify_turn_completion(
    gpa: Allocator,
    session_folder: []const u8,
    session_id: []const u8,
) TurnVerification {
    if (session_folder.len == 0 or !is_safe_session_id(session_id)) {
        return .unavailable;
    }

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const db_name = std.fmt.allocPrint(arena, "{s}.db", .{session_id}) catch return .unavailable;
    const db_path = std.fs.path.join(
        arena,
        &.{ session_folder, CONVERSATIONS_REL_DIR, db_name },
    ) catch return .unavailable;

    return verify_db_path(gpa, db_path);
}

/// Directly inspects a local conversation SQLite database file read-only and classifies
pub fn verify_db_path(gpa: Allocator, db_path: []const u8) TurnVerification {
    if (db_path.len == 0 or std.mem.findScalar(u8, db_path, 0) != null) {
        return .unavailable;
    }

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const path_z = arena.dupeSentinel(u8, db_path, 0) catch return .unavailable;
    var db = sqlite.Db.open(path_z, .read_only) catch return .unavailable;
    defer db.close();

    db.busy_timeout(BUSY_TIMEOUT_MS) catch return .unavailable;
    db.limit_value_bytes(MAX_VALUE_BYTES);

    const candidate = locate_steps_table(arena, db) orelse return .unavailable;
    return inspect_latest_step(arena, db, candidate);
}

fn is_safe_session_id(session_id: []const u8) bool {
    if (session_id.len == 0) return false;
    if (std.mem.eql(u8, session_id, ".") or std.mem.eql(u8, session_id, "..")) return false;
    if (std.mem.find(u8, session_id, "..") != null) return false;
    for (session_id) |ch| {
        if (ch == '/' or ch == '\\' or ch == 0) return false;
    }
    return true;
}

fn is_safe_sql_ident(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |ch| {
        if (ch == '"' or ch == 0) return false;
    }
    return true;
}

fn lower_into(buf: []u8, text: []const u8) []const u8 {
    const n = @min(buf.len, text.len);
    for (0..n) |i| {
        buf[i] = std.ascii.toLower(text[i]);
    }
    return buf[0..n];
}

fn locate_steps_table(arena: Allocator, db: sqlite.Db) ?TableCandidate {
    var stmt = db.prepare(
        "SELECT name FROM sqlite_master " ++
            "WHERE type = 'table' AND name NOT LIKE 'sqlite_%'",
    ) catch return null;
    defer stmt.finalize();

    var best: ?TableCandidate = null;
    while (stmt.step() catch return null) {
        const raw_name = stmt.column_text(0);
        if (!is_safe_sql_ident(raw_name)) continue;

        const table_name = arena.dupe(u8, raw_name) catch return null;
        const cols = inspect_table_columns(arena, db, table_name) orelse continue;

        var has_classification_col = false;
        for (cols) |col| {
            if (col.role != .order_key) {
                has_classification_col = true;
                break;
            }
        }
        if (!has_classification_col) continue;

        var lower_buf: [64]u8 = undefined;
        const lower_name = lower_into(&lower_buf, table_name);
        const priority: u8 = if (std.meta.stringToEnum(KnownTable, lower_name) != null) 2 else 1;

        if (best == null or priority > best.?.priority) {
            best = .{
                .name = table_name,
                .priority = priority,
                .columns = cols,
            };
        }
    }
    return best;
}

fn inspect_table_columns(
    arena: Allocator,
    db: sqlite.Db,
    table_name: []const u8,
) ?[]TableColumn {
    const pragma_sql = std.fmt.allocPrint(
        arena,
        "PRAGMA table_info(\"{s}\")",
        .{table_name},
    ) catch return null;

    var stmt = db.prepare(pragma_sql) catch return null;
    defer stmt.finalize();

    var cols: std.ArrayList(TableColumn) = .empty;
    while (stmt.step() catch return null) {
        if (stmt.column_count() < 2) continue;
        const raw_col = stmt.column_text(1);
        if (!is_safe_sql_ident(raw_col)) continue;

        var lower_buf: [64]u8 = undefined;
        const lower_col = lower_into(&lower_buf, raw_col);
        const role = COLUMN_ROLE_MAP.get(lower_col) orelse continue;

        const col_name = arena.dupe(u8, raw_col) catch return null;
        cols.append(arena, .{ .name = col_name, .role = role }) catch return null;
    }
    if (cols.items.len == 0) return null;
    return cols.items;
}

fn inspect_latest_step(
    arena: Allocator,
    db: sqlite.Db,
    candidate: TableCandidate,
) TurnVerification {
    var select_cols: std.ArrayList(TableColumn) = .empty;
    var order_col: ?[]const u8 = null;

    for (candidate.columns) |col| {
        if (col.role == .order_key) {
            if (order_col == null) order_col = col.name;
        } else {
            select_cols.append(arena, col) catch return .unavailable;
        }
    }
    if (select_cols.items.len == 0) return .unavailable;

    var stmt = prepare_latest_query(
        arena,
        db,
        candidate.name,
        select_cols.items,
        null,
    ) orelse blk: {
        const fallback_order = order_col orelse return .unavailable;
        break :blk prepare_latest_query(
            arena,
            db,
            candidate.name,
            select_cols.items,
            fallback_order,
        ) orelse return .unavailable;
    };
    defer stmt.finalize();

    const has_row = stmt.step() catch return .unavailable;
    if (!has_row) return .{ .silent_abort = .empty };

    var step_type_sig: StepSignal = .none;
    var status_sig: StepSignal = .none;
    var error_sig: StepSignal = .none;
    var payload_sig: StepSignal = .none;
    var raw_payload_sig: StepSignal = .none;
    var has_error_text = false;
    var has_payload_text = false;

    for (select_cols.items, 0..) |col, idx| {
        const col_idx: u32 = @intCast(idx);
        if (col.role == .step_type and stmt.column_type(col_idx) == .integer) {
            if (stmt.column_int(col_idx) == STEP_TYPE_ERROR) {
                step_type_sig = merge_signal(step_type_sig, .error_step);
            }
            continue;
        }
        const value = read_column_bytes(stmt, col_idx);
        const trimmed = std.mem.trim(u8, value, " \t\r\n");
        if (trimmed.len == 0) continue;

        switch (col.role) {
            .step_type => {
                step_type_sig = merge_signal(step_type_sig, classify_token(trimmed));
            },
            .status => {
                status_sig = merge_signal(status_sig, classify_token(trimmed));
            },
            .error_info => {
                has_error_text = true;
                error_sig = merge_signal(error_sig, classify_error_text(trimmed));
            },
            .payload => {
                has_payload_text = true;
                payload_sig = merge_signal(payload_sig, classify_payload(arena, trimmed));
                raw_payload_sig = merge_signal(raw_payload_sig, classify_raw_error_blob(value));
            },
            .order_key => {},
        }
    }

    return resolve_signals(
        step_type_sig,
        status_sig,
        error_sig,
        payload_sig,
        raw_payload_sig,
        has_error_text,
        has_payload_text,
    );
}
fn prepare_latest_query(
    arena: Allocator,
    db: sqlite.Db,
    table_name: []const u8,
    cols: []const TableColumn,
    order_col: ?[]const u8,
) ?sqlite.Statement {
    var sql: std.ArrayList(u8) = .empty;
    sql.appendSlice(arena, "SELECT ") catch return null;
    for (cols, 0..) |col, i| {
        if (i > 0) sql.appendSlice(arena, ", ") catch return null;
        sql.append(arena, '"') catch return null;
        sql.appendSlice(arena, col.name) catch return null;
        sql.append(arena, '"') catch return null;
    }
    sql.appendSlice(arena, " FROM \"") catch return null;
    sql.appendSlice(arena, table_name) catch return null;
    sql.appendSlice(arena, "\" ORDER BY ") catch return null;
    if (order_col) |col_name| {
        sql.append(arena, '"') catch return null;
        sql.appendSlice(arena, col_name) catch return null;
        sql.append(arena, '"') catch return null;
    } else {
        sql.appendSlice(arena, "rowid") catch return null;
    }
    sql.appendSlice(arena, " DESC LIMIT 1") catch return null;

    return db.prepare(sql.items) catch null;
}

fn read_column_bytes(stmt: sqlite.Statement, col_idx: u32) []const u8 {
    return switch (stmt.column_type(col_idx)) {
        .text => stmt.column_text(col_idx),
        .blob => stmt.column_blob(col_idx),
        else => "",
    };
}

fn resolve_signals(
    step_type_sig: StepSignal,
    status_sig: StepSignal,
    error_sig: StepSignal,
    payload_sig: StepSignal,
    raw_payload_sig: StepSignal,
    has_error_text: bool,
    has_payload_text: bool,
) TurnVerification {
    // Explicit error, transport drop, or quota in dedicated columns wins first.
    if (step_type_sig == .quota or status_sig == .quota or error_sig == .quota) {
        return .{ .silent_abort = .quota };
    }
    if (step_type_sig == .planner_aborted or
        status_sig == .planner_aborted or
        error_sig == .planner_aborted)
    {
        return .{ .silent_abort = .planner_aborted };
    }
    if (step_type_sig == .media_budget_exceeded or
        status_sig == .media_budget_exceeded or
        error_sig == .media_budget_exceeded)
    {
        return .{ .silent_abort = .media_budget_exceeded };
    }
    if (step_type_sig == .transport_error or
        status_sig == .transport_error or
        error_sig == .transport_error)
    {
        return .{ .silent_abort = .transport_error };
    }
    if (step_type_sig == .error_step or
        status_sig == .error_step or
        error_sig == .error_step or
        has_error_text)
    {
        const detail = merge_signal(payload_sig, raw_payload_sig);
        if (detail == .quota) return .{ .silent_abort = .quota };
        if (detail == .planner_aborted) return .{ .silent_abort = .planner_aborted };
        if (detail == .media_budget_exceeded) return .{ .silent_abort = .media_budget_exceeded };
        if (detail == .transport_error) return .{ .silent_abort = .transport_error };
        return .{ .silent_abort = .error_step };
    }

    // Explicit plannerFinal in structured columns (without error/abort above) is verified final.
    if (step_type_sig == .planner_final or status_sig == .planner_final) {
        return .verified_final;
    }

    // Completed status with payload text (and no structured error/abort).
    if (status_sig == .completed) {
        if (payload_sig == .quota) return .{ .silent_abort = .quota };
        if (payload_sig == .planner_aborted) return .{ .silent_abort = .planner_aborted };
        if (payload_sig == .media_budget_exceeded) {
            return .{ .silent_abort = .media_budget_exceeded };
        }
        if (payload_sig == .transport_error) return .{ .silent_abort = .transport_error };
        if (payload_sig == .error_step) return .{ .silent_abort = .error_step };
        if (has_payload_text or step_type_sig == .completed or payload_sig == .planner_final) {
            return .verified_final;
        }
    }

    // Fall back to structured JSON payload signal when columns are generic.
    return switch (payload_sig) {
        .quota => .{ .silent_abort = .quota },
        .planner_aborted => .{ .silent_abort = .planner_aborted },
        .media_budget_exceeded => .{ .silent_abort = .media_budget_exceeded },
        .transport_error => .{ .silent_abort = .transport_error },
        .error_step => .{ .silent_abort = .error_step },
        .planner_final => .verified_final,
        .completed => if (has_payload_text) .verified_final else .unavailable,
        .none => .unavailable,
    };
}

fn signal_rank(sig: StepSignal) u8 {
    return switch (sig) {
        .none => 0,
        .completed => 1,
        .planner_final => 2,
        .error_step => 3,
        .transport_error => 4,
        .media_budget_exceeded => 5,
        .planner_aborted => 6,
        .quota => 7,
    };
}

fn merge_signal(a: StepSignal, b: StepSignal) StepSignal {
    return if (signal_rank(b) > signal_rank(a)) b else a;
}

fn classify_token(raw: []const u8) StepSignal {
    var lower_buf: [128]u8 = undefined;
    const lower = lower_into(&lower_buf, raw);

    if (EXACT_SIGNAL_MAP.get(lower)) |sig| return sig;
    if (contains_any_ci(raw, &QUOTA_SUBSTRINGS)) return .quota;
    if (contains_any_ci(raw, &ABORT_SUBSTRINGS)) return .planner_aborted;
    if (contains_any_ci(raw, &MEDIA_BUDGET_SUBSTRINGS)) return .media_budget_exceeded;
    if (contains_any_ci(raw, &TRANSPORT_ERROR_SUBSTRINGS)) return .transport_error;
    if (contains_any_ci(raw, &ERROR_SUBSTRINGS)) return .error_step;
    if (contains_ci(raw, "plannerfinal") or contains_ci(raw, "planner_final")) {
        return .planner_final;
    }
    return .none;
}

/// Scans an opaque (e.g. protobuf) payload belonging to a known error step for specific failure
/// classes. Only consulted when structured columns already mark the step as an error.
fn classify_raw_error_blob(raw: []const u8) StepSignal {
    if (contains_any_ci(raw, &QUOTA_SUBSTRINGS)) return .quota;
    if (contains_any_ci(raw, &MEDIA_BUDGET_SUBSTRINGS)) return .media_budget_exceeded;
    if (contains_any_ci(raw, &TRANSPORT_ERROR_SUBSTRINGS)) return .transport_error;
    return .none;
}

fn classify_error_text(raw: []const u8) StepSignal {
    const token_sig = classify_token(raw);
    if (token_sig != .none) return token_sig;
    return .error_step;
}

fn classify_payload(arena: Allocator, raw: []const u8) StepSignal {
    if (raw.len > 0 and raw[0] == '{') {
        const parsed = std.json.parseFromSlice(std.json.Value, arena, raw, .{}) catch {
            return .none;
        };
        if (parsed.value == .object) {
            return classify_json_object(parsed.value.object);
        }
    }
    return .none;
}

fn classify_json_object(obj: std.json.ObjectMap) StepSignal {
    var type_sig: StepSignal = .none;
    var status_sig: StepSignal = .none;
    var error_sig: StepSignal = .none;
    var has_final_text = false;

    var it = obj.iterator();
    while (it.next()) |entry| {
        const role = JSON_FIELD_MAP.get(entry.key_ptr.*) orelse continue;
        switch (role) {
            .step_type => {
                switch (entry.value_ptr.*) {
                    .string => |s| {
                        type_sig = merge_signal(type_sig, classify_token(s));
                    },
                    .integer => |n| {
                        if (n == STEP_TYPE_ERROR) type_sig = merge_signal(type_sig, .error_step);
                    },
                    else => {},
                }
            },
            .status => {
                if (entry.value_ptr.* == .string) {
                    status_sig = merge_signal(status_sig, classify_token(entry.value_ptr.string));
                }
            },
            .error_info => {
                switch (entry.value_ptr.*) {
                    .string => |s| {
                        const t = std.mem.trim(u8, s, " \t\r\n");
                        if (t.len > 0) {
                            error_sig = merge_signal(error_sig, classify_error_text(t));
                        }
                    },
                    .object => |nested| {
                        error_sig = merge_signal(error_sig, classify_nested_error(nested));
                    },
                    .bool => |b| {
                        if (b) error_sig = merge_signal(error_sig, .error_step);
                    },
                    else => {},
                }
            },
            .final_text => {
                if (entry.value_ptr.* == .string and entry.value_ptr.string.len > 0) {
                    has_final_text = true;
                }
            },
        }
    }

    if (error_sig != .none) return error_sig;
    if (type_sig == .quota or status_sig == .quota) return .quota;
    if (type_sig == .planner_aborted or status_sig == .planner_aborted) return .planner_aborted;
    if (type_sig == .error_step or status_sig == .error_step) return .error_step;
    if (type_sig == .planner_final or status_sig == .planner_final) return .planner_final;
    if (status_sig == .completed and has_final_text) return .planner_final;
    return merge_signal(type_sig, status_sig);
}

fn classify_nested_error(obj: std.json.ObjectMap) StepSignal {
    var sig: StepSignal = .error_step;
    var it = obj.iterator();
    while (it.next()) |entry| {
        switch (entry.value_ptr.*) {
            .string => |s| {
                sig = merge_signal(sig, classify_error_text(s));
            },
            .integer => |n| {
                if (n == 429) sig = merge_signal(sig, .quota);
            },
            else => {},
        }
    }
    return sig;
}

fn contains_any_ci(haystack: []const u8, needles: []const []const u8) bool {
    for (needles) |needle| {
        if (contains_ci(haystack, needle)) return true;
    }
    return false;
}

fn contains_ci(haystack: []const u8, needle_lower: []const u8) bool {
    if (needle_lower.len == 0 or haystack.len < needle_lower.len) return false;
    const limit = haystack.len - needle_lower.len + 1;
    for (0..limit) |start| {
        var matched = true;
        for (needle_lower, 0..) |ch, i| {
            if (std.ascii.toLower(haystack[start + i]) != ch) {
                matched = false;
                break;
            }
        }
        if (matched) return true;
    }
    return false;
}

const testing = std.testing;

fn create_temp_db(
    allocator: Allocator,
    tmp: *testing.TmpDir,
    rel_name: []const u8,
    setup_sql: [:0]const u8,
) ![]u8 {
    const db_path = try std.fmt.allocPrint(
        allocator,
        ".zig-cache/tmp/{s}/{s}",
        .{ tmp.sub_path, rel_name },
    );
    const path_z = try allocator.dupeSentinel(u8, db_path, 0);
    defer allocator.free(path_z);
    var db = try sqlite.Db.open(path_z, .read_write_create);
    defer db.close();
    try db.exec(setup_sql);
    return db_path;
}

test "agy_db: plannerFinal latest step returns verified_final" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const db_path = try create_temp_db(
        gpa,
        &tmp,
        "final.db",
        "CREATE TABLE steps (type TEXT, status TEXT, payload TEXT);" ++
            "INSERT INTO steps VALUES ('toolCall', 'COMPLETED', '{\"tool\":\"codemode\"}');" ++
            "INSERT INTO steps VALUES ('plannerFinal', 'COMPLETED', " ++
            "'{\"text\":\"Fixed the quota error cleanly.\"}');",
    );
    defer gpa.free(db_path);

    try testing.expectEqual(TurnVerification.verified_final, verify_db_path(gpa, db_path));
}

test "agy_db: quota abort step returns silent_abort.quota" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const db_path = try create_temp_db(
        gpa,
        &tmp,
        "quota.db",
        "CREATE TABLE trajectory_steps (step_type TEXT, status TEXT, error_message TEXT);" ++
            "INSERT INTO trajectory_steps VALUES ('plannerFinal', 'COMPLETED', '');" ++
            "INSERT INTO trajectory_steps VALUES ('error', 'FAILED', " ++
            "'RESOURCE_EXHAUSTED: quota exceeded');",
    );
    defer gpa.free(db_path);

    try testing.expectEqual(
        TurnVerification{ .silent_abort = .quota },
        verify_db_path(gpa, db_path),
    );
}

test "agy_db: planner abort step returns silent_abort.planner_aborted" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const db_path = try create_temp_db(
        gpa,
        &tmp,
        "aborted.db",
        "CREATE TABLE steps (type TEXT, status TEXT, payload TEXT);" ++
            "INSERT INTO steps VALUES ('plannerAborted', 'ABORTED', '{}');",
    );
    defer gpa.free(db_path);

    try testing.expectEqual(
        TurnVerification{ .silent_abort = .planner_aborted },
        verify_db_path(gpa, db_path),
    );
}

test "agy_db: error step and empty table classify accurately" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const err_db = try create_temp_db(
        gpa,
        &tmp,
        "err.db",
        "CREATE TABLE steps (payload TEXT);" ++
            "INSERT INTO steps VALUES ('{\"type\":\"error\",\"error\":\"upstream crash\"}');",
    );
    defer gpa.free(err_db);
    try testing.expectEqual(
        TurnVerification{ .silent_abort = .error_step },
        verify_db_path(gpa, err_db),
    );

    const empty_db = try create_temp_db(
        gpa,
        &tmp,
        "empty.db",
        "CREATE TABLE steps (type TEXT, status TEXT, payload TEXT);",
    );
    defer gpa.free(empty_db);
    try testing.expectEqual(
        TurnVerification{ .silent_abort = .empty },
        verify_db_path(gpa, empty_db),
    );
}

test "agy_db: missing file, path traversal id, and unknown schema return unavailable" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try testing.expectEqual(
        TurnVerification.unavailable,
        verify_db_path(gpa, ".zig-cache/tmp/does-not-exist-agy-db.db"),
    );

    const session_root = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer gpa.free(session_root);

    try testing.expectEqual(
        TurnVerification.unavailable,
        verify_turn_completion(gpa, session_root, "../escape"),
    );
    try testing.expectEqual(
        TurnVerification.unavailable,
        verify_turn_completion(gpa, session_root, "sub/dir"),
    );
    try testing.expectEqual(
        TurnVerification.unavailable,
        verify_turn_completion(gpa, session_root, "sub\\dir"),
    );
    try testing.expectEqual(
        TurnVerification.unavailable,
        verify_turn_completion(gpa, session_root, ""),
    );

    const unknown_db = try create_temp_db(
        gpa,
        &tmp,
        "unknown.db",
        "CREATE TABLE opaque_meta (k TEXT, v INT);" ++
            "INSERT INTO opaque_meta VALUES ('schema', 99);",
    );
    defer gpa.free(unknown_db);
    try testing.expectEqual(TurnVerification.unavailable, verify_db_path(gpa, unknown_db));
}

test "agy_db: verify_turn_completion resolves conversations/<id>.db" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(testing.io, CONVERSATIONS_REL_DIR);
    const db_path = try create_temp_db(
        gpa,
        &tmp,
        CONVERSATIONS_REL_DIR ++ "/conv-123.db",
        "CREATE TABLE steps (type TEXT, status TEXT, payload TEXT);" ++
            "INSERT INTO steps VALUES ('PLANNER_FINAL', 'COMPLETED', '{\"text\":\"done\"}');",
    );
    defer gpa.free(db_path);

    const session_root = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer gpa.free(session_root);

    try testing.expectEqual(
        TurnVerification.verified_final,
        verify_turn_completion(gpa, session_root, "conv-123"),
    );
}
test "agy_db: step_type 17 transport errors classify as transport_error without false positives" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // Protobuf-like blob with trailing field tag byte '2' (0x32) after EOF.
    const eof_db = try create_temp_db(
        gpa,
        &tmp,
        "transport-eof.db",
        "CREATE TABLE steps (step_type INTEGER, data BLOB);" ++
            "INSERT INTO steps VALUES (17, CAST('There was a network issue connecting to the " ++
            "server, please try again. request failed: Post \"https://example.invalid\": EOF2' " ++
            "AS BLOB));",
    );
    defer gpa.free(eof_db);
    try testing.expectEqual(
        TurnVerification{ .silent_abort = .transport_error },
        verify_db_path(gpa, eof_db),
    );

    const idle_db = try create_temp_db(
        gpa,
        &tmp,
        "transport-idle.db",
        "CREATE TABLE steps (step_type INTEGER, data BLOB);" ++
            "INSERT INTO steps VALUES (17, CAST('API error (attempt 1): request failed: " ++
            "stream idle timeout (5m0s): context deadline exceeded2' AS BLOB));",
    );
    defer gpa.free(idle_db);
    try testing.expectEqual(
        TurnVerification{ .silent_abort = .transport_error },
        verify_db_path(gpa, idle_db),
    );

    // Unrecognized step_type 17 stays generic error_step.
    const unknown_err_db = try create_temp_db(
        gpa,
        &tmp,
        "step17-unknown.db",
        "CREATE TABLE steps (step_type INTEGER, data BLOB);" ++
            "INSERT INTO steps VALUES (17, CAST('opaque server crash' AS BLOB));",
    );
    defer gpa.free(unknown_err_db);
    try testing.expectEqual(
        TurnVerification{ .silent_abort = .error_step },
        verify_db_path(gpa, unknown_err_db),
    );

    // A normal plannerFinal reply discussing unexpected EOF must NOT false-positive.
    const prose_db = try create_temp_db(
        gpa,
        &tmp,
        "final-prose.db",
        "CREATE TABLE steps (type TEXT, status TEXT, payload TEXT);" ++
            "INSERT INTO steps VALUES ('plannerFinal', 'completed', " ++
            "'The crash was caused by stream reading error: unexpected EOF.');",
    );
    defer gpa.free(prose_db);
    try testing.expectEqual(TurnVerification.verified_final, verify_db_path(gpa, prose_db));
}
test "agy_db: step_type 17 inline media budget exceeded classifies as media_budget_exceeded" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const db_path = try create_temp_db(
        gpa,
        &tmp,
        "media-budget.db",
        "CREATE TABLE steps (step_type INTEGER, data BLOB);" ++
            "INSERT INTO steps VALUES (17, CAST('mediaresolve: request inline media budget " ++
            "exceeded: request media exceeds limit 25165824' AS BLOB));",
    );
    defer gpa.free(db_path);
    try testing.expectEqual(
        TurnVerification{ .silent_abort = .media_budget_exceeded },
        verify_db_path(gpa, db_path),
    );
}

test "agy_db: step_type 17 STREAM_IDLE_TIMEOUT after PLANNER_RESPONSE is transport_error" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const db_path = try create_temp_db(
        gpa,
        &tmp,
        "planner-then-transport.db",
        "CREATE TABLE steps (id INTEGER PRIMARY KEY, step_type INTEGER, status TEXT, data BLOB);" ++
            "INSERT INTO steps VALUES (1, 15, 'PLANNER_RESPONSE', " ++
            "CAST('{\"text\":\"partial planner output\"}' AS BLOB));" ++
            "INSERT INTO steps VALUES (2, 17, 'ERROR', " ++
            "CAST('STREAM_IDLE_TIMEOUT while streaming response' AS BLOB));",
    );
    defer gpa.free(db_path);

    const verdict = verify_db_path(gpa, db_path);
    try testing.expectEqual(TurnVerification{ .silent_abort = .transport_error }, verdict);
}
