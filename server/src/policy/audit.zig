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

pub const Answer = enum { none, allow_once, allow_session, allow_project, deny, timeout, unattended };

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
pub fn write_answer(db: sqlite.Db, id: i64, given: Answer, by: []const u8, at_ms: i64) sqlite.Error!void {
    var statement = try db.prepare("UPDATE policy_event SET answer = ?1, answered_by = ?2, answered_at = ?3 WHERE id = ?4");
    defer statement.finalize();
    try statement.bind_text(1, answer_text(given));
    try statement.bind_text(2, cut(by));
    try statement.bind_int(3, at_ms);
    try statement.bind_int(4, id);
    _ = try statement.step();
}

/// One `!!` shell line of the user: it ran with no policy check, so it gets its own row.
pub const BypassRow = struct {
    at_ms: i64,
    item: []const u8,
    command: []const u8,
    author: []const u8,
    via: []const u8,
    /// Null: the command did not exit by itself.
    exit: ?i64,
};

/// Writes one `user_bypass` row (the table `schema.in_place.user_bypass`); the command is
/// redacted first.
pub fn write_bypass(db: sqlite.Db, row: BypassRow) sqlite.Error!void {
    var statement = try db.prepare("INSERT INTO user_bypass (at, item, command, author, via, exit) VALUES (?1, ?2, ?3, ?4, ?5, ?6)");
    defer statement.finalize();
    var command_buffer: [TEXT_BYTES_MAX]u8 = undefined;
    try statement.bind_int(1, row.at_ms);
    try statement.bind_text(2, cut(row.item));
    try statement.bind_text(3, redact(row.command, &command_buffer));
    try statement.bind_text(4, cut(row.author));
    try statement.bind_text(5, cut(row.via));
    if (row.exit) |code| try statement.bind_int(6, code) else try statement.bind_null(6);
    _ = try statement.step();
}

fn cut(text: []const u8) []const u8 {
    return text[0..@min(text.len, TEXT_BYTES_MAX)];
}

/// Key prefixes whose rest is a secret.
const SECRET_PREFIXES = [_][]const u8{ "sk-", "ghp_", "gho_", "ghs_", "github_pat_", "xoxb-", "xoxp-", "AKIA", "glpat-" };

fn token_byte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '_' or byte == '.' or byte == '/' or byte == '+' or byte == '=';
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
    _ = try write(db, .{ .at_ms = 11, .run = "w1", .call_id = "c2", .tool = "write", .action = "file.write /h/.ymir/project.db", .decision = .deny, .rule = "deny file.write @ymir_state", .layer = "floor" });
    try write_answer(db, id, .allow_once, "user", 12);
    var statement = try db.prepare("SELECT action, decision, answer, answered_by, layer, run FROM policy_event ORDER BY id");
    defer statement.finalize();
    try testing.expect(try statement.step());
    try testing.expectEqualStrings("exec curl -H Authorization: Bearer *** https://x", statement.column_text(0));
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
    _ = try write(db, .{ .at_ms = 1, .call_id = "c", .tool = "bash", .action = "exec env OPENAI=sk-proj-XYZ make", .decision = .sandbox_deny, .layer = "sandbox" });
    var statement = try db.prepare("SELECT action, decision FROM policy_event");
    defer statement.finalize();
    try testing.expect(try statement.step());
    try testing.expectEqualStrings("exec env OPENAI=sk-*** make", statement.column_text(0));
    try testing.expectEqualStrings("sandbox_deny", statement.column_text(1));
}

test "redact keeps plain text" {
    var buffer: [TEXT_BYTES_MAX]u8 = undefined;
    try testing.expectEqualStrings("exec git push origin task-sk-1", redact("exec git push origin task-sk-1", &buffer));
    try testing.expectEqualStrings("bearer", redact("bearer", &buffer));
}
