//! The audit log: one `policy_event` row in the session database for every deny and every
//! ask, never for an allow. Best effort: a failed insert loses the row and nothing else. The
//! `action` and `rule` texts go through a redaction pass first (key prefixes and `Bearer`
//! tokens), so a secret in a command does not land in the log.

const std = @import("std");
const assert = std.debug.assert;
const sqlite = @import("../store/sqlite.zig");
const vault = @import("../vault/root.zig");
const shell_hygiene = @import("shell_hygiene.zig");
const shell_redirect = @import("shell_redirect.zig");
pub const TEXT_BYTES_MAX: u32 = 2048;
/// `session/policy_log` reads 100 rows by default and at most 1000.
pub const READ_LIMIT_DEFAULT: u32 = 100;
pub const READ_LIMIT_MAX: u32 = 1000;

/// The `call_id` of a mention read is this and the id of the user item that has the mention.
pub const ITEM_MENTION_PREFIX = "mention:";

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
    /// The subagent id; empty for the main agent.
    run: []const u8 = "",
    call_id: []const u8,
    tool: []const u8,
    /// `<kind> <target>`.
    action: []const u8,
    decision: Decision,
    rule: []const u8 = "",
    /// floor, global, project, project_local, session, subagent, role, mode, inline_code, sandbox.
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

/// Input for writing one redacted `policy_event` row for a vault credential egress evaluation
/// or human-approval settlement. Never carries or persists raw secret bytes.
pub const CredentialEgressAudit = struct {
    at_ms: i64,
    run: []const u8 = "",
    call_id: []const u8 = "",
    card: vault.ApprovalCard,
    /// `.ask` for an approval settlement row, `.deny` for a fail-closed egress denial.
    decision: Decision = .deny,
    answer: Answer = .none,
    answered_by: []const u8 = "",
    answered_at_ms: i64 = 0,
    note: []const u8 = "",
    /// Optional active Layer 1/2 redactor to scrub any free-text note before persisting.
    redactor: ?*const vault.Redactor = null,
};

pub const CredentialAuditError = sqlite.Error || std.mem.Allocator.Error || std.Io.Writer.Error;

/// Writes one redacted `policy_event` row for a credential egress evaluation or settlement.
/// Formats the action from `vault.egress.audit_summary_alloc` and scrubs `summary`, `answered_by`,
/// and `note` with both any supplied `vault.Redactor` and `audit.redact`.
pub fn write_credential_egress(
    db: sqlite.Db,
    gpa: std.mem.Allocator,
    input: CredentialEgressAudit,
) CredentialAuditError!i64 {
    const summary = try vault.egress.audit_summary_alloc(gpa, input.card);
    defer {
        std.crypto.secureZero(u8, summary);
        gpa.free(summary);
    }

    var summary_owned: ?[]u8 = null;
    defer if (summary_owned) |buf| {
        std.crypto.secureZero(u8, buf);
        gpa.free(buf);
    };
    const summary_pre = if (input.redactor) |red| blk: {
        const scrubbed = try vault.redact_slice(gpa, red, summary);
        summary_owned = scrubbed;
        break :blk scrubbed;
    } else summary;

    var answered_by_owned: ?[]u8 = null;
    defer if (answered_by_owned) |buf| {
        std.crypto.secureZero(u8, buf);
        gpa.free(buf);
    };
    const answered_by_pre = if (input.redactor) |red| blk: {
        const scrubbed = try vault.redact_slice(gpa, red, input.answered_by);
        answered_by_owned = scrubbed;
        break :blk scrubbed;
    } else input.answered_by;

    var note_owned: ?[]u8 = null;
    defer if (note_owned) |buf| {
        std.crypto.secureZero(u8, buf);
        gpa.free(buf);
    };
    const note_pre = if (input.redactor) |red| blk: {
        const scrubbed = try vault.redact_slice(gpa, red, input.note);
        note_owned = scrubbed;
        break :blk scrubbed;
    } else input.note;

    var summary_buf: [TEXT_BYTES_MAX]u8 = undefined;
    const summary_clean = redact(summary_pre, &summary_buf);

    var answered_by_buf: [TEXT_BYTES_MAX]u8 = undefined;
    const answered_by_clean = redact(answered_by_pre, &answered_by_buf);

    var note_buf: [TEXT_BYTES_MAX]u8 = undefined;
    const note_clean = redact(note_pre, &note_buf);

    return write(db, .{
        .at_ms = input.at_ms,
        .run = input.run,
        .call_id = input.call_id,
        .tool = "vault_egress",
        .action = summary_clean,
        .decision = input.decision,
        .rule = @tagName(input.card.decision),
        .layer = "vault",
        .answer = input.answer,
        .answered_by = answered_by_clean,
        .answered_at_ms = input.answered_at_ms,
        .note = note_clean,
    });
}

/// Typed audit payload for a runtime or parse-time shell shadow attempt.
pub const ShellShadowAudit = struct {
    at_ms: i64,
    run: []const u8 = "",
    call_id: []const u8 = "",
    tool: []const u8 = "bash",
    action: []const u8,
    reason: shell_hygiene.ShadowReason,
};

/// Writes one `policy_event` row for a shell shadow attempt using closed `ShadowReason` tags.
pub fn write_shell_shadow(db: sqlite.Db, input: ShellShadowAudit) sqlite.Error!i64 {
    return write(db, .{
        .at_ms = input.at_ms,
        .run = input.run,
        .call_id = input.call_id,
        .tool = input.tool,
        .action = input.action,
        .decision = .deny,
        .rule = shell_hygiene.rule(input.reason),
        .layer = "floor",
        .note = shell_hygiene.audit_note(input.reason),
    });
}

/// Typed audit payload for an always-on `~/.ymir/env` pre-run security floor lock refusal.
pub const EnvLockAudit = struct {
    at_ms: i64,
    run: []const u8 = "",
    call_id: []const u8 = "",
    tool: []const u8 = "bash",
    action: []const u8,
    reason: shell_redirect.EnvLockReason,
};

/// Writes one `policy_event` row for a `~/.ymir/env` pre-run floor lock refusal.
pub fn write_env_lock(db: sqlite.Db, input: EnvLockAudit) sqlite.Error!i64 {
    return write(db, .{
        .at_ms = input.at_ms,
        .run = input.run,
        .call_id = input.call_id,
        .tool = input.tool,
        .action = input.action,
        .decision = .deny,
        .rule = shell_redirect.env_lock_rule(input.reason),
        .layer = "floor",
        .note = shell_redirect.env_lock_audit_note(input.reason),
    });
}

/// The decision of a log row.
pub const LogDecision = enum { deny, ask, sandbox_deny };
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
    \\SELECT id, at, run, call_id, tool, action, decision, rule, layer, answer, answered_by,
    \\ answered_at, note FROM policy_event ORDER BY id DESC LIMIT ?1
;

/// Reads `policy_event` rows newest insertion first, even if the clock went backwards.
pub fn read_log(
    arena: std.mem.Allocator,
    db: sqlite.Db,
    limit: u32,
) (sqlite.Error || error{OutOfMemory})![]LogRow {
    assert(limit <= READ_LIMIT_MAX);
    const count = if (limit == 0) READ_LIMIT_DEFAULT else limit;
    var policy = try db.prepare(LOG_POLICY);
    defer policy.finalize();
    try policy.bind_int(1, count);
    var rows: std.ArrayList(LogRow) = .empty;
    while (rows.items.len < count and try policy.step()) {
        if (try log_row(arena, policy)) |row| try rows.append(arena, row);
    }
    return rows.items;
}

fn log_row(
    arena: std.mem.Allocator,
    statement: sqlite.Statement,
) std.mem.Allocator.Error!?LogRow {
    const decision: LogDecision = decision_of(
        std.meta.stringToEnum(Decision, statement.column_text(6)) orelse {
            std.log.warn("audit: a policy_event row has an unknown decision", .{});
            return null;
        },
    );
    return .{
        .id = statement.column_int(0),
        .at = statement.column_int(1),
        .run = try arena.dupe(u8, statement.column_text(2)),
        .call_id = try arena.dupe(u8, statement.column_text(3)),
        .tool = try arena.dupe(u8, statement.column_text(4)),
        .action = try arena.dupe(u8, statement.column_text(5)),
        .decision = decision,
        .rule = try arena.dupe(u8, statement.column_text(7)),
        .layer = try arena.dupe(u8, statement.column_text(8)),
        .answer = try arena.dupe(u8, statement.column_text(9)),
        .answered_by = try arena.dupe(u8, statement.column_text(10)),
        .answered_at = statement.column_int(11),
        .note = try arena.dupe(u8, statement.column_text(12)),
    };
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

/// The key characters after a prefix that make a key; a shorter run stays.
const REDACT_KEY_MIN: u32 = 16;
const BEARER = "Bearer ";
/// Key prefixes whose rest is a secret. `Bearer ` needs no word start before it.
const SECRET_PREFIXES = [_][]const u8{
    "sk-",    "sk_",  "ghp_", "gho_", "ghs_", "github_pat_", "xoxb-", "xoxp-", "AKIA", BEARER,
    "glpat-", "AIza",
};

fn key_byte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-';
}

/// `text` with each key and `Bearer` token replaced by `[redacted]` after its prefix, cut to
/// the buffer. A key is a known prefix (at a word start, except `Bearer `) followed by
/// `REDACT_KEY_MIN` or more key characters with a digit among them; a run without a digit
/// (a long CSS class name) stays.
pub fn redact(text: []const u8, buffer: *[TEXT_BYTES_MAX]u8) []const u8 {
    var w: std.Io.Writer = .fixed(buffer);
    var at: usize = 0;
    var last: usize = 0;
    while (at < text.len) {
        const head = prefix_at(text, at);
        if (head == 0) {
            at += 1;
            continue;
        }
        var end = at + head;
        var digit = false;
        while (end < text.len and key_byte(text[end])) : (end += 1) {
            if (std.ascii.isDigit(text[end])) digit = true;
        }
        if (end - at - head >= REDACT_KEY_MIN and digit) {
            w.writeAll(text[last .. at + head]) catch return w.buffered();
            w.writeAll("[redacted]") catch return w.buffered();
            last = end;
        }
        at = end;
    }
    w.writeAll(text[last..]) catch return w.buffered();
    return w.buffered();
}

/// The length of the key prefix at `at`, or 0. Of two prefixes that match, the later one in
/// `SECRET_PREFIXES` counts.
fn prefix_at(text: []const u8, at: usize) usize {
    const word_start = at == 0 or !key_byte(text[at - 1]);
    var head: usize = 0;
    for (SECRET_PREFIXES) |prefix| {
        if (!std.mem.startsWith(u8, text[at..], prefix)) continue;
        if (word_start or std.mem.eql(u8, prefix, BEARER)) head = prefix.len;
    }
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
        .action = "exec curl -H Authorization: Bearer " ++ KEY_RUN ++ " https://x",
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
        "exec curl -H Authorization: Bearer [redacted] https://x",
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
        .action = "exec env OPENAI=sk" ++ "-" ++ KEY_RUN ++ " make",
        .decision = .sandbox_deny,
        .layer = "sandbox",
    });
    var statement = try db.prepare("SELECT action, decision FROM policy_event");
    defer statement.finalize();
    try testing.expect(try statement.step());
    try testing.expectEqualStrings(
        "exec env OPENAI=sk" ++ "-[redacted] make",
        statement.column_text(0),
    );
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
    try testing.expectEqual(3, (try read_log(arena, db, 0)).len);
    try db.exec("UPDATE policy_event SET at=2 WHERE call_id='c1'");
    try testing.expectEqualStrings("c3", (try read_log(arena, db, 1))[0].call_id);
    for (0..READ_LIMIT_DEFAULT) |_| {
        _ = try write(db, .{
            .at_ms = 1,
            .call_id = "more",
            .tool = "bash",
            .action = "exec x",
            .decision = .deny,
        });
    }
    try testing.expectEqual(READ_LIMIT_DEFAULT, (try read_log(arena, db, 0)).len);
}

test "redact keeps plain text" {
    var buffer: [TEXT_BYTES_MAX]u8 = undefined;
    try testing.expectEqualStrings(
        "exec git push origin task-sk-1",
        redact("exec git push origin task-sk-1", &buffer),
    );
    try testing.expectEqualStrings("bearer", redact("bearer", &buffer));
}

/// Key characters with a digit, longer than `REDACT_KEY_MIN`: built so the source holds no
/// key shape.
const KEY_RUN = "abcdefghijklmnop" ++ "1234";

test "policy_audit_redact: a key and a Bearer token lose their secret; a name stays" {
    var buffer: [TEXT_BYTES_MAX]u8 = undefined;
    // The reference text keeps a key-prefixed name with no digit.
    const css = "key [redacted] and Bearer [redacted] ok; sk" ++ "-some-long-css-class-name";
    const kept = redact(css, &buffer);
    try testing.expect(std.mem.find(u8, kept, "abcdefghijklmnop1234") == null);
    try testing.expect(std.mem.find(u8, kept, "qrs9") == null);
    try testing.expect(std.mem.find(u8, kept, "sk" ++ "-some-long-css-class-name") != null);
    try testing.expectEqualStrings(css, kept);
    // A key and a Bearer token with a digit lose their secret.
    const secret = "key sk" ++ "-" ++ KEY_RUN ++ " and Bearer abcdefghqrs9tuvwxyz ok";
    try testing.expectEqualStrings(
        "key sk" ++ "-[redacted] and Bearer [redacted] ok",
        redact(secret, &buffer),
    );
    // Fewer than 16 key characters, or no digit: kept.
    try testing.expectEqualStrings("Bearer abc.def-123", redact("Bearer abc.def-123", &buffer));
    try testing.expectEqualStrings(
        "ghp" ++ "_abcdefghijklmnopqrst",
        redact("ghp" ++ "_abcdefghijklmnopqrst", &buffer),
    );
    // A prefix inside a word is no key; `Bearer ` is one anywhere.
    const inside = "xsk" ++ "-" ++ KEY_RUN;
    try testing.expectEqualStrings(inside, redact(inside, &buffer));
    try testing.expectEqualStrings(
        "aBearer [redacted]",
        redact("aBearer " ++ KEY_RUN, &buffer),
    );
}

test "V2B: write_credential_egress scrubs secrets from summary, answered_by, and note" {
    const gpa = testing.allocator;
    const secret = "tok-v2b-audit-metadata-secret-987654";

    var db = try open_memory();
    defer db.close();

    const secret_inputs = [_]vault.SecretInput{try vault.redact.secret_input(secret)};
    var redactor = try vault.Redactor.init(gpa, &secret_inputs);
    defer redactor.deinit(gpa);

    const id = try write_credential_egress(db, gpa, .{
        .at_ms = 5_000,
        .run = "run_audit",
        .call_id = "call_1",
        .card = .{
            .credential_id = "cred_" ++ secret,
            .owner_kind = .run,
            .owner_id = "owner_" ++ secret,
            .scheme = .https,
            .host = secret ++ ".example.com",
            .port = 443,
            .placement = .headers_only,
            .caller_chain = &.{ "main", "caller_" ++ secret },
            .decision = .deny_host_not_allowed,
        },
        .decision = .deny,
        .answer = .deny,
        .answered_by = "actor_" ++ secret,
        .answered_at_ms = 5_001,
        .note = "note_" ++ secret,
        .redactor = &redactor,
    });
    try testing.expect(id > 0);

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const rows = try read_log(arena_state.allocator(), db, 10);
    try testing.expectEqual(@as(usize, 1), rows.len);

    const row = rows[0];
    try testing.expect(std.mem.indexOf(u8, row.action, secret) == null);
    try testing.expect(std.mem.indexOf(u8, row.answered_by, secret) == null);
    try testing.expect(std.mem.indexOf(u8, row.note, secret) == null);
    try testing.expect(std.mem.indexOf(u8, row.action, vault.REDACTED_MARKER) != null);
    try testing.expect(std.mem.indexOf(u8, row.answered_by, vault.REDACTED_MARKER) != null);
    try testing.expect(std.mem.indexOf(u8, row.note, vault.REDACTED_MARKER) != null);
}

test "audit: session db with legacy user_bypass table opens and queries policy_event" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [256]u8 = undefined;
    const path = try std.mem.printSentinel(
        &buffer,
        ".zig-cache/tmp/{s}/legacy_session.db",
        .{&tmp.sub_path},
        0,
    );
    var refusal: store.Refusal = .{};
    var db = try store.open(.session, path, .read_write, &refusal);
    try db.exec(
        \\CREATE TABLE user_bypass (id INTEGER PRIMARY KEY AUTOINCREMENT, at INTEGER NOT NULL,
        \\ item TEXT NOT NULL, author TEXT NOT NULL, client TEXT NOT NULL DEFAULT '',
        \\ cwd TEXT NOT NULL, command TEXT NOT NULL, exit INTEGER,
        \\ ended_at INTEGER NOT NULL DEFAULT 0)
    );
    try db.exec(
        \\INSERT INTO user_bypass (at, item, author, client, cwd, command, exit, ended_at)
        \\ VALUES (1000, 'c1', 'u_a', 'local', '/tmp', 'echo hi', 0, 1001)
    );
    _ = try write(db, .{
        .at_ms = 2000,
        .call_id = "p1",
        .tool = "bash",
        .action = "exec rm",
        .decision = .deny,
    });
    db.close();

    var reopened = try store.open(.session, path, .read_write, &refusal);
    defer reopened.close();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const rows = try read_log(arena_state.allocator(), reopened, READ_LIMIT_DEFAULT);
    try testing.expectEqual(@as(usize, 1), rows.len);
    try testing.expectEqualStrings("p1", rows[0].call_id);
    try testing.expectEqual(.deny, rows[0].decision);
}

test "audit: write_shell_shadow persists closed ShadowReason rule and note" {
    var db = try open_memory();
    defer db.close();
    _ = try write_shell_shadow(db, .{
        .at_ms = 500,
        .run = "r1",
        .call_id = "c_shadow",
        .action = "exec ls",
        .reason = .unsafe_path,
    });
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const rows = try read_log(arena_state.allocator(), db, 10);
    try testing.expectEqual(@as(usize, 1), rows.len);
    try testing.expectEqual(.deny, rows[0].decision);
    try testing.expectEqualStrings("floor", rows[0].layer);
    try testing.expectEqualStrings(shell_hygiene.rule(.unsafe_path), rows[0].rule);
    try testing.expectEqualStrings(shell_hygiene.audit_note(.unsafe_path), rows[0].note);
}
