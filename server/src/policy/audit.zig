//! The audit log: one `policy_event` row in the session database for every deny and every
//! ask, never for an allow. Best effort: a failed insert loses the row and nothing else. The
//! `action` and `rule` texts go through a redaction pass first (key prefixes and `Bearer`
//! tokens), so a secret in a command does not land in the log.

const std = @import("std");
const assert = std.debug.assert;
const sqlite = @import("../store/sqlite.zig");

/// The longest text of one column; a longer one is cut.
pub const TEXT_BYTES_MAX: u32 = 2048;
/// `session/policy_log` reads 100 rows by default and at most 1000.
pub const READ_LIMIT_DEFAULT: u32 = 100;
pub const READ_LIMIT_MAX: u32 = 1000;

pub const Decision = enum { deny, ask, sandbox_deny };

pub const Answer =
    enum { none, allow_once, allow_session, allow_project, deny, timeout, unattended };

pub fn answer_text(given: Answer) []const u8 {
    return switch (given) {
        .none => "",
        else => @tagName(given),
    };
}

pub const Row = struct {
    at_ms: i64,
    /// The worker id; empty for the main agent.
    run: []const u8 = "",
    call_id: []const u8,
    tool: []const u8,
    /// `<kind> <target>`.
    action: []const u8,
    decision: Decision,
    rule: []const u8 = "",
    /// floor, global, project, project_local, session, worker, role, mode, inline_code, sandbox.
    layer: []const u8 = "",
    answer: Answer = .none,
    answered_by: []const u8 = "",
    answered_at_ms: i64 = 0,
    note: []const u8 = "",
};

const INSERT =
    \\INSERT INTO policy_event (at, run, call_id, tool, action, decision, rule, layer, answer,
    \\ answered_by, answered_at, note) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12)
;

/// Writes one row; the id of the row.
pub fn write(db: sqlite.Db, row: Row) sqlite.Error!i64 {
    var statement = try db.prepare(INSERT);
    defer statement.finalize();
    var action_buffer: [TEXT_BYTES_MAX]u8 = undefined;
    var rule_buffer: [TEXT_BYTES_MAX]u8 = undefined;
    try statement.bind_int(1, row.at_ms);
    try statement.bind_text(2, cut(row.run));
    try statement.bind_text(3, cut(row.call_id));
    try statement.bind_text(4, cut(row.tool));
    try statement.bind_text(5, redact(row.action, &action_buffer));
    try statement.bind_text(6, @tagName(row.decision));
    try statement.bind_text(7, redact(row.rule, &rule_buffer));
    try statement.bind_text(8, cut(row.layer));
    try statement.bind_text(9, answer_text(row.answer));
    try statement.bind_text(10, cut(row.answered_by));
    try statement.bind_int(11, row.answered_at_ms);
    try statement.bind_text(12, cut(row.note));
    const has_row = try statement.step();
    assert(!has_row);
    return db.last_insert_rowid();
}

/// Records the answer to an ask row.
pub fn write_answer(
    db: sqlite.Db,
    id: i64,
    given: Answer,
    by: []const u8,
    at_ms: i64,
) sqlite.Error!void {
    var statement = try db.prepare(
        "UPDATE policy_event SET answer = ?1, answered_by = ?2, answered_at = ?3 WHERE id = ?4",
    );
    defer statement.finalize();
    try statement.bind_text(1, answer_text(given));
    try statement.bind_text(2, cut(by));
    try statement.bind_int(3, at_ms);
    try statement.bind_int(4, id);
    _ = try statement.step();
}

/// One `!!` shell line of the user, written before it starts: it runs with no policy check,
/// so it gets its own row in `user_bypass` (the table `schema.in_place.user_bypass`).
pub const BypassRow = struct {
    at_ms: i64,
    item: []const u8,
    /// The author's id.
    author: []const u8,
    /// How the author came: the author's `via` (`local`).
    client: []const u8,
    /// The folder the line runs in.
    cwd: []const u8,
    command: []const u8,
};

/// Writes one `user_bypass` row with no end yet; the command is redacted first. The id of
/// the row. The caller makes the table first.
pub fn write_bypass(db: sqlite.Db, row: BypassRow) sqlite.Error!i64 {
    var statement = try db.prepare("INSERT INTO user_bypass (at, item, author, client, cwd, " ++
        "command) VALUES (?1, ?2, ?3, ?4, ?5, ?6)");
    defer statement.finalize();
    var command_buffer: [TEXT_BYTES_MAX]u8 = undefined;
    try statement.bind_int(1, row.at_ms);
    try statement.bind_text(2, cut(row.item));
    try statement.bind_text(3, cut(row.author));
    try statement.bind_text(4, cut(row.client));
    try statement.bind_text(5, cut(row.cwd));
    try statement.bind_text(6, redact(row.command, &command_buffer));
    const has_row = try statement.step();
    assert(!has_row);
    return db.last_insert_rowid();
}

/// Records the end of a `!!` line: `exit` null when the command did not exit by itself.
pub fn end_bypass(db: sqlite.Db, id: i64, exit: ?i64, ended_at_ms: i64) sqlite.Error!void {
    var statement = try db.prepare("UPDATE user_bypass SET exit = ?1, ended_at = ?2 WHERE id = ?3");
    defer statement.finalize();
    if (exit) |code| try statement.bind_int(1, code) else try statement.bind_null(1);
    try statement.bind_int(2, ended_at_ms);
    try statement.bind_int(3, id);
    _ = try statement.step();
}

/// The decision of a log row. `user_bypass` is never stored: it names a `user_bypass` row.
pub const LogDecision = enum { deny, ask, sandbox_deny, user_bypass };

/// One row of `session/policy_log`. A `user_bypass` row has the item in `call_id`, the
/// command in `action` and `{"author","exit"}` JSON in `note`.
pub const LogRow = struct {
    id: i64,
    at: i64,
    run: []const u8,
    call_id: []const u8,
    tool: []const u8,
    action: []const u8,
    decision: LogDecision,
    rule: []const u8,
    layer: []const u8,
    answer: []const u8,
    answered_by: []const u8,
    answered_at: i64,
    note: []const u8,
};

const LOG_POLICY =
    \\SELECT 0, id, at, run, call_id, tool, action, decision, rule, layer, answer, answered_by,
    \\ answered_at, note FROM policy_event
;
const LOG_BYPASS =
    \\ UNION ALL SELECT 1, id, at, '', item, '', command, '', '', '', '', author, 0, exit
    \\ FROM user_bypass
;
/// Newest first; at the same time, policy_event rows first, then the higher id.
const LOG_ORDER = " ORDER BY 3 DESC, 1, 2 DESC LIMIT ?1";

/// The newest `limit` rows of `policy_event` and of `user_bypass` (when the session has it),
/// merged by time, newest first. The texts are in `arena`.
pub fn read_log(
    arena: std.mem.Allocator,
    db: sqlite.Db,
    limit: u32,
) (sqlite.Error || error{OutOfMemory})![]LogRow {
    assert(limit <= READ_LIMIT_MAX);
    const has_bypass = has_table: {
        var statement = try db.prepare(
            "SELECT 1 FROM sqlite_schema WHERE type = 'table' AND name = 'user_bypass'",
        );
        defer statement.finalize();
        break :has_table try statement.step();
    };
    var statement = try db.prepare(if (has_bypass) LOG_POLICY ++ LOG_BYPASS ++
        LOG_ORDER else LOG_POLICY ++ LOG_ORDER);
    defer statement.finalize();
    try statement.bind_int(1, limit);
    var rows: std.ArrayList(LogRow) = .empty;
    while (rows.items.len < limit and try statement.step()) {
        const bypass = statement.column_int(0) == 1;
        const decision: LogDecision = if (bypass)
            .user_bypass
        else
            decision_of(std.meta.stringToEnum(Decision, statement.column_text(7)) orelse {
                std.log.warn("audit: a policy_event row has an unknown decision", .{});
                continue;
            });
        const note = if (bypass) try std.json.Stringify.valueAlloc(arena, .{
            .author = statement.column_text(11),
            .exit = if (statement.column_type(13) == .integer) statement.column_int(13) else null,
        }, .{}) else try arena.dupe(u8, statement.column_text(13));
        try rows.append(arena, .{
            .id = statement.column_int(1),
            .at = statement.column_int(2),
            .run = try arena.dupe(u8, statement.column_text(3)),
            .call_id = try arena.dupe(u8, statement.column_text(4)),
            .tool = try arena.dupe(u8, statement.column_text(5)),
            .action = try arena.dupe(u8, statement.column_text(6)),
            .decision = decision,
            .rule = try arena.dupe(u8, statement.column_text(8)),
            .layer = try arena.dupe(u8, statement.column_text(9)),
            .answer = try arena.dupe(u8, statement.column_text(10)),
            .answered_by = if (bypass) "" else try arena.dupe(u8, statement.column_text(11)),
            .answered_at = statement.column_int(12),
            .note = note,
        });
    }
    return rows.items;
}

fn decision_of(decision: Decision) LogDecision {
    return switch (decision) {
        .deny => .deny,
        .ask => .ask,
        .sandbox_deny => .sandbox_deny,
    };
}

fn cut(text: []const u8) []const u8 {
    return text[0..@min(text.len, TEXT_BYTES_MAX)];
}

/// Key prefixes whose rest is a secret.
const SECRET_PREFIXES = [_][]const u8{
    "sk-",
    "ghp_",
    "gho_",
    "ghs_",
    "github_pat_",
    "xoxb-",
    "xoxp-",
    "AKIA",
    "glpat-",
};

fn token_byte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '_' or byte == '.' or
        byte == '/' or byte == '+' or byte == '=';
}

/// `text` with the secret part of each key and each `Bearer` token replaced by `***`, cut to
/// the buffer.
pub fn redact(text: []const u8, buffer: *[TEXT_BYTES_MAX]u8) []const u8 {
    var w: std.Io.Writer = .fixed(buffer);
    var at: usize = 0;
    while (at < text.len) {
        const keep = secret_head(text, at);
        if (keep > 0) {
            w.writeAll(text[at..][0..keep]) catch break;
            w.writeAll("***") catch break;
            at += keep;
            while (at < text.len and token_byte(text[at])) at += 1;
            continue;
        }
        w.writeByte(text[at]) catch break;
        at += 1;
    }
    return w.buffered();
}

/// The length of the visible head of a secret that starts at `at`, or 0: `Bearer ` or a key
/// prefix at a word start, with token bytes after it.
fn secret_head(text: []const u8, at: usize) usize {
    if (at > 0) {
        const before = text[at - 1];
        if (std.ascii.isAlphanumeric(before) or before == '-' or before == '_') return 0;
    }
    const rest = text[at..];
    var head: usize = 0;
    if (std.ascii.startsWithIgnoreCase(rest, "bearer ")) head = "bearer ".len else {
        for (SECRET_PREFIXES) |prefix| {
            if (std.mem.startsWith(u8, rest, prefix)) {
                head = prefix.len;
                break;
            }
        }
    }
    if (head == 0 or head >= rest.len or !token_byte(rest[head])) return 0;
    return head;
}

const testing = std.testing;
const schema = @import("../store/schema.zig");
const store = @import("../store/store.zig");

fn open_memory() !sqlite.Db {
    var db = try sqlite.Db.open(":memory:", .read_write_create);
    errdefer db.close();
    for (schema.of(.run_session).objects) |object| {
        if (std.mem.eql(u8, object.name, "policy_event")) try db.exec(object.sql);
    }
    return db;
}

test "policy_audit_rows: one row per refusal, redacted, with its answer" {
    var db = try open_memory();
    defer db.close();
    const id = try write(db, .{
        .at_ms = 10,
        .call_id = "c1",
        .tool = "bash",
        .action = "exec curl -H Authorization: Bearer abc.def-123 https://x",
        .decision = .ask,
        .rule = "ask exec curl *",
        .layer = "global",
    });
    _ = try write(db, .{
        .at_ms = 11,
        .run = "w1",
        .call_id = "c2",
        .tool = "write",
        .action = "file.write /h/.ymir/project.db",
        .decision = .deny,
        .rule = "deny file.write @ymir_state",
        .layer = "floor",
    });
    try write_answer(db, id, .allow_once, "user", 12);
    var statement = try db.prepare(
        "SELECT action, decision, answer, answered_by, layer, run FROM policy_event ORDER BY id",
    );
    defer statement.finalize();
    try testing.expect(try statement.step());
    try testing.expectEqualStrings(
        "exec curl -H Authorization: Bearer *** https://x",
        statement.column_text(0),
    );
    try testing.expectEqualStrings("ask", statement.column_text(1));
    try testing.expectEqualStrings("allow_once", statement.column_text(2));
    try testing.expectEqualStrings("user", statement.column_text(3));
    try testing.expect(try statement.step());
    try testing.expectEqualStrings("deny", statement.column_text(1));
    try testing.expectEqualStrings("floor", statement.column_text(4));
    try testing.expectEqualStrings("w1", statement.column_text(5));
    try testing.expect(!try statement.step());
}

test "policy_audit_chain_action: sandbox rows and key prefixes" {
    var db = try open_memory();
    defer db.close();
    _ = try write(db, .{
        .at_ms = 1,
        .call_id = "c",
        .tool = "bash",
        .action = "exec env OPENAI=sk-proj-XYZ make",
        .decision = .sandbox_deny,
        .layer = "sandbox",
    });
    var statement = try db.prepare("SELECT action, decision FROM policy_event");
    defer statement.finalize();
    try testing.expect(try statement.step());
    try testing.expectEqualStrings("exec env OPENAI=sk-*** make", statement.column_text(0));
    try testing.expectEqualStrings("sandbox_deny", statement.column_text(1));
}

test "policy log: a new session file has the table; reads are newest first with a limit; allow rows are refused" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [256]u8 = undefined;
    const path = try std.mem.printSentinel(
        &buffer,
        ".zig-cache/tmp/{s}/session.db",
        .{&tmp.sub_path},
        0,
    );
    var refusal: store.Refusal = .{};
    var db = try store.open(.session, path, .read_write, &refusal);
    defer db.close();
    try testing.expectEqual(schema.of(.session).version, try db.user_version());
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqual(0, (try read_log(arena, db, READ_LIMIT_DEFAULT)).len);

    for ([_][]const u8{ "c1", "c2", "c3" }) |id| {
        _ = try write(db, .{
            .at_ms = 1,
            .call_id = id,
            .tool = "bash",
            .action = "exec x",
            .decision = .deny,
        });
    }
    // `Decision` has no allow; the table refuses one written by hand too.
    try testing.expectError(error.Constraint, db.exec("INSERT INTO policy_event " ++
        "(at, call_id, tool, action, decision) " ++
        "VALUES (1, 'c4', 'bash', 'exec x', 'allow')"));
    const newest = try read_log(arena, db, 2);
    try testing.expectEqual(2, newest.len);
    try testing.expectEqualStrings("c3", newest[0].call_id);
    try testing.expectEqualStrings("c2", newest[1].call_id);
    try testing.expectEqual(0, (try read_log(arena, db, 0)).len);
    try db.exec("UPDATE policy_event SET at=2 WHERE call_id='c1'");
    try testing.expectEqualStrings("c1", (try read_log(arena, db, 1))[0].call_id);
    // A read that names no limit gets the default.
    try testing.expectEqual(3, (try read_log(arena, db, READ_LIMIT_DEFAULT)).len);
}

test "redact keeps plain text" {
    var buffer: [TEXT_BYTES_MAX]u8 = undefined;
    try testing.expectEqualStrings(
        "exec git push origin task-sk-1",
        redact("exec git push origin task-sk-1", &buffer),
    );
    try testing.expectEqualStrings("bearer", redact("bearer", &buffer));
}
