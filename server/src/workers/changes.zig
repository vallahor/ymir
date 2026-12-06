//! Deterministic "what changed since I last looked" feed for an orchestrator or main session.
//! Collects commits, ended child runs (with typed Result), mail to the reader, and recorded
//! checks in the reader's own subtree, ordered oldest-first with lossless cursor pagination.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Value = std.json.Value;
const sqlite = @import("../store/sqlite.zig");
const store = @import("../store/store.zig");
const db_module = @import("db.zig");
const git_facts = @import("git_facts.zig");
const red_green = @import("red_green.zig");
const result_module = @import("result.zig");
const run_module = @import("run.zig");
const Caller = @import("tools.zig").Caller;

/// Maximum items returned by one changes{} call; limit= clamps to this ceiling.
pub const ITEMS_MAX: u32 = 50;
/// Maximum commits scanned per checkout branch.
const COMMITS_PER_BRANCH_MAX: u32 = 64;
const SCHEDULER_ENDPOINT = "scheduler";

pub const Kind = enum {
    commit,
    run,
    mail,
    check,
};

pub const Args = struct {
    since: ?Value = null,
    limit: ?Value = null,
};

pub const Place = struct {
    project: sqlite.Db,
    caller: Caller,
    io: ?Io = null,
    now_ms: i64 = 0,
};

pub const Result = struct {
    text: []const u8,
    details_json: []const u8 = "",
    failed: bool = false,
};

const Cursor = union(enum) {
    none,
    time: i64,
    item: struct {
        at: i64,
        kind: Kind,
        id: []const u8,
    },
};

const CommitEvidence = struct {
    sha: []const u8,
    branch: []const u8,
    run: []const u8,
};

const RunEvidence = struct {
    run: []const u8,
    state: []const u8,
    cause: []const u8,
    result: ?result_module.Result = null,
};

const MailEvidence = struct {
    id: i64,
    from: []const u8,
    kind: []const u8,
};

const CheckEvidence = struct {
    run: []const u8,
    kind: []const u8,
    cmd: []const u8,
    exit: i64,
    ok: bool,
    log: []const u8,
};

const Evidence = union(Kind) {
    commit: CommitEvidence,
    run: RunEvidence,
    mail: MailEvidence,
    check: CheckEvidence,

    pub fn jsonStringify(self: Evidence, jw: *std.json.Stringify) Io.Writer.Error!void {
        switch (self) {
            .commit => |v| try jw.write(v),
            .run => |v| try jw.write(v),
            .mail => |v| try jw.write(v),
            .check => |v| try jw.write(v),
        }
    }
};

const Item = struct {
    kind: Kind,
    id: []const u8,
    at: i64,
    text: []const u8,
    evidence: Evidence,
};

const Payload = struct {
    items: []const Item,
    cursor: []const u8,
    cut: bool,
};

pub fn reader_id(caller: Caller) []const u8 {
    if (caller.role == .main and caller.session.len > 0) return caller.session;
    return if (caller.id.len > 0) caller.id else caller.session;
}

pub fn run(place: Place, arena: Allocator, args: Args) Allocator.Error!Result {
    const limit = parse_limit(args.limit) catch |err| switch (err) {
        error.BadLimit => return fail_text(try arena.print(
            "changes{{}}: limit must be a positive integer (max {d})",
            .{ITEMS_MAX},
        )),
    };
    const reader = reader_id(place.caller);
    var effective_cursor_text: []const u8 = "";
    const cursor = if (args.since) |since_val| blk: {
        const parsed = parse_since(arena, since_val) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.BadCursor => return fail_text(
                "changes{}: since must be \"<at>:<kind>:<id>\" or a non-negative ms integer",
            ),
        };
        effective_cursor_text = parsed.raw;
        break :blk parsed.cursor;
    } else blk: {
        const stored = db_module.changes_cursor_get(place.project, arena, reader) catch |err|
            switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return fail_text(try arena.print(
                    "changes{{}}: failed to read cursor: {t}",
                    .{err},
                )),
            };
        if (stored) |text_val| {
            effective_cursor_text = text_val;
            const parsed = parse_cursor_str(text_val) catch |err| switch (err) {
                error.BadCursor => Cursor.none,
            };
            break :blk parsed;
        }
        break :blk Cursor.none;
    };

    const subtree = load_subtree(place, arena) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return fail_text(try arena.print(
            "changes{{}}: failed to read subtree: {t}",
            .{err},
        )),
    };

    var all: std.ArrayList(Item) = .empty;
    collect_commits(place, arena, subtree, &all) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
    };
    collect_runs(place, arena, subtree, &all) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return fail_text(try arena.print(
            "changes{{}}: failed to read runs: {t}",
            .{err},
        )),
    };
    collect_mail(place, arena, &all) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return fail_text(try arena.print(
            "changes{{}}: failed to read mail: {t}",
            .{err},
        )),
    };
    collect_checks(place, arena, subtree, &all) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return fail_text(try arena.print(
            "changes{{}}: failed to read checks: {t}",
            .{err},
        )),
    };

    var filtered: std.ArrayList(Item) = .empty;
    for (all.items) |item| {
        if (after_cursor(item, cursor)) {
            try filtered.append(arena, item);
        }
    }
    std.mem.sort(Item, filtered.items, {}, item_less_than);

    const cut = filtered.items.len > limit;
    const page = if (cut) filtered.items[0..limit] else filtered.items;

    const out_cursor = if (page.len > 0) blk: {
        const last = page[page.len - 1];
        break :blk try arena.print("{d}:{t}:{s}", .{ last.at, last.kind, last.id });
    } else effective_cursor_text;

    const payload: Payload = .{
        .items = page,
        .cursor = out_cursor,
        .cut = cut,
    };
    const details_json = try std.json.Stringify.valueAlloc(arena, payload, .{});
    const text = try format_text(arena, page, out_cursor, cut);

    if (page.len > 0) {
        db_module.changes_cursor_set(
            place.project,
            reader,
            out_cursor,
            place.now_ms,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return fail_text(try arena.print(
                "changes{{}}: failed to save cursor: {t}",
                .{err},
            )),
        };
    }
    return .{ .text = text, .details_json = details_json };
}

fn fail_text(text: []const u8) Result {
    return .{ .text = text, .failed = true };
}

fn parse_limit(val: ?Value) error{BadLimit}!u32 {
    const v = val orelse return ITEMS_MAX;
    return switch (v) {
        .null => ITEMS_MAX,
        .integer => |n| {
            if (n <= 0) return error.BadLimit;
            return @intCast(@min(n, @as(i64, ITEMS_MAX)));
        },
        else => error.BadLimit,
    };
}

const ParsedSince = struct {
    cursor: Cursor,
    raw: []const u8,
};

fn parse_since(arena: Allocator, val: Value) (Allocator.Error || error{BadCursor})!ParsedSince {
    return switch (val) {
        .null => .{ .cursor = .none, .raw = "" },
        .integer => |n| {
            if (n < 0) return error.BadCursor;
            return .{
                .cursor = .{ .time = n },
                .raw = try arena.print("{d}", .{n}),
            };
        },
        .string => |s| .{
            .cursor = try parse_cursor_str(s),
            .raw = s,
        },
        else => error.BadCursor,
    };
}

fn parse_cursor_str(s: []const u8) error{BadCursor}!Cursor {
    if (s.len == 0) return .none;
    if (std.mem.findScalar(u8, s, ':')) |first_colon| {
        const at_str = s[0..first_colon];
        const rest = s[first_colon + 1 ..];
        const second_colon = std.mem.findScalar(u8, rest, ':') orelse return error.BadCursor;
        const kind_str = rest[0..second_colon];
        const id = rest[second_colon + 1 ..];
        if (id.len == 0) return error.BadCursor;
        const at = std.fmt.parseInt(i64, at_str, 10) catch return error.BadCursor;
        if (at < 0) return error.BadCursor;
        const kind = std.meta.stringToEnum(Kind, kind_str) orelse return error.BadCursor;
        return .{ .item = .{ .at = at, .kind = kind, .id = id } };
    }
    const at = std.fmt.parseInt(i64, s, 10) catch return error.BadCursor;
    if (at < 0) return error.BadCursor;
    return .{ .time = at };
}

fn after_cursor(item: Item, cursor: Cursor) bool {
    return switch (cursor) {
        .none => true,
        .time => |t| item.at > t,
        .item => |c| {
            if (item.at != c.at) return item.at > c.at;
            const ik = @backingInt(item.kind);
            const ck = @backingInt(c.kind);
            if (ik != ck) return ik > ck;
            return std.mem.order(u8, item.id, c.id) == .gt;
        },
    };
}

fn item_less_than(_: void, a: Item, b: Item) bool {
    if (a.at != b.at) return a.at < b.at;
    const ak = @backingInt(a.kind);
    const bk = @backingInt(b.kind);
    if (ak != bk) return ak < bk;
    return std.mem.order(u8, a.id, b.id) == .lt;
}

const Subtree = struct {
    /// All runs in the reader's subtree (excluding main session pseudo-id).
    runs: []const run_module.Run,
    /// Run ids that own checks/commits in this subtree (reader id + all descendant run ids).
    ids: []const []const u8,
};

fn load_subtree(place: Place, arena: Allocator) (db_module.Error || error{OutOfMemory})!Subtree {
    var runs: std.ArrayList(run_module.Run) = .empty;
    var ids: std.ArrayList([]const u8) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;

    const self_id = place.caller.id;
    if (self_id.len > 0) {
        try seen.put(arena, self_id, {});
        try ids.append(arena, self_id);
    }
    if (place.caller.role == .main and place.caller.session.len > 0 and
        !seen.contains(place.caller.session))
    {
        try seen.put(arena, place.caller.session, {});
        try ids.append(arena, place.caller.session);
    }

    var stmt = if (place.caller.role == .main)
        try place.project.prepare(
            \\WITH RECURSIVE sub(id) AS (
            \\  SELECT id FROM run
            \\  WHERE supervisor = ?1 OR session = ?1 OR parent = ?1 OR parent = ?2
            \\  UNION
            \\  SELECT r.id FROM run r JOIN sub s ON r.parent = s.id
            \\)
            \\SELECT r.data FROM run r JOIN sub s ON r.id = s.id
            \\ORDER BY r.created, r.id LIMIT ?3
        )
    else
        try place.project.prepare(
            \\WITH RECURSIVE sub(id) AS (
            \\  SELECT ?1 WHERE ?1 <> ''
            \\  UNION
            \\  SELECT r.id FROM run r JOIN sub s ON r.parent = s.id
            \\)
            \\SELECT r.data FROM run r JOIN sub s ON r.id = s.id
            \\ORDER BY r.created, r.id LIMIT ?2
        );
    defer stmt.finalize();

    if (place.caller.role == .main) {
        const sup_id = if (place.caller.id.len > 0)
            place.caller.id
        else
            try arena.print("sup:{s}", .{place.caller.session});
        try stmt.bind_text(1, place.caller.session);
        try stmt.bind_text(2, sup_id);
        try stmt.bind_int(3, db_module.ROWS_MAX);
    } else {
        try stmt.bind_text(1, place.caller.id);
        try stmt.bind_int(2, db_module.ROWS_MAX);
    }

    while (try stmt.step()) {
        const decoded = run_module.Run.decode(arena, stmt.column_text(0)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        try runs.append(arena, decoded);
        if (!seen.contains(decoded.id)) {
            try seen.put(arena, decoded.id, {});
            try ids.append(arena, decoded.id);
        }
    }
    return .{ .runs = runs.items, .ids = ids.items };
}

fn collect_commits(
    place: Place,
    arena: Allocator,
    subtree: Subtree,
    out: *std.ArrayList(Item),
) Allocator.Error!void {
    const io = place.io orelse return;
    var seen_sha: std.StringHashMapUnmanaged(void) = .empty;
    var seen_cwd: std.StringHashMapUnmanaged(void) = .empty;

    const reader = reader_id(place.caller);
    if (place.caller.cwd.len > 0) {
        try seen_cwd.put(arena, place.caller.cwd, {});
        const commits = try git_facts.commits_on(
            arena,
            io,
            place.caller.cwd,
            "",
            COMMITS_PER_BRANCH_MAX,
        );
        try append_commits(arena, commits, reader, &seen_sha, out);
    }

    for (subtree.runs) |r| {
        if (std.mem.eql(u8, r.id, place.caller.id)) continue;
        const path = if (r.wt_path.len > 0) r.wt_path else r.cwd;
        if (path.len == 0 or seen_cwd.contains(path)) continue;
        try seen_cwd.put(arena, path, {});
        const commits = try git_facts.commits_on(
            arena,
            io,
            path,
            r.wt_base,
            COMMITS_PER_BRANCH_MAX,
        );
        try append_commits(arena, commits, r.id, &seen_sha, out);
    }
}

fn append_commits(
    arena: Allocator,
    commits: []const git_facts.Commit,
    owner: []const u8,
    seen_sha: *std.StringHashMapUnmanaged(void),
    out: *std.ArrayList(Item),
) Allocator.Error!void {
    for (commits) |c| {
        if (seen_sha.contains(c.sha)) continue;
        try seen_sha.put(arena, c.sha, {});
        try out.append(arena, .{
            .kind = .commit,
            .id = c.sha,
            .at = c.at_ms,
            .text = c.subject,
            .evidence = .{ .commit = .{
                .sha = c.sha,
                .branch = c.branch,
                .run = owner,
            } },
        });
    }
}

fn collect_runs(
    place: Place,
    arena: Allocator,
    subtree: Subtree,
    out: *std.ArrayList(Item),
) (db_module.Error || store.OpenError)!void {
    for (subtree.runs) |r| {
        if (std.mem.eql(u8, r.id, place.caller.id)) continue;
        if (r.state.live() or r.ended_ms <= 0) continue;

        var line: []const u8 = "";
        var typed: ?result_module.Result = null;
        if (try db_module.result_get(place.project, arena, &r)) |raw| {
            const parsed = extract_run_result(arena, r.kind, raw) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
            };
            line = parsed.line;
            typed = parsed.typed;
        }
        const cause = if (r.cause == .none) "" else @tagName(r.cause);
        try out.append(arena, .{
            .kind = .run,
            .id = r.id,
            .at = r.ended_ms,
            .text = line,
            .evidence = .{ .run = .{
                .run = r.id,
                .state = @tagName(r.state),
                .cause = cause,
                .result = typed,
            } },
        });
    }
}

const ExtractedRunResult = struct {
    line: []const u8 = "",
    typed: ?result_module.Result = null,
};

fn extract_run_result(
    arena: Allocator,
    kind: run_module.TaskKind,
    raw: []const u8,
) Allocator.Error!ExtractedRunResult {
    const val = std.json.parseFromSliceLeaky(Value, arena, raw, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{},
    };
    if (val != .object) return .{};
    const obj = val.object;

    var line: []const u8 = "";
    if (obj.get("line")) |lv| {
        if (lv == .string) line = first_line(lv.string);
    }

    var effective_kind = kind;
    if (obj.get("kind")) |kv| {
        if (kv == .string) {
            if (std.meta.stringToEnum(run_module.TaskKind, kv.string)) |k| {
                effective_kind = k;
            }
        }
    }

    var typed: ?result_module.Result = null;
    if (obj.get("result")) |rv| {
        if (rv == .object) {
            const sub_json = try std.json.Stringify.valueAlloc(arena, rv, .{});
            typed = result_module.decode(arena, effective_kind, sub_json) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => null,
            };
        }
    }

    if (line.len == 0) {
        var buf: Io.Writer.Allocating = .init(arena);
        const w = &buf.writer;
        if (obj.get("status")) |sv| {
            if (sv == .string) w.writeAll(sv.string) catch return error.OutOfMemory;
        }
        if (typed) |tr| {
            result_module.write_line_segment(w, tr) catch return error.OutOfMemory;
        }
        if (buf.written().len == 0) {
            if (obj.get("summary")) |sum| {
                if (sum == .string) w.writeAll(first_line(sum.string)) catch
                    return error.OutOfMemory;
            }
        }
        line = buf.written();
    }
    return .{ .line = line, .typed = typed };
}

fn collect_mail(
    place: Place,
    arena: Allocator,
    out: *std.ArrayList(Item),
) db_module.Error!void {
    const r1 = place.caller.id;
    const r2 = if (place.caller.role == .main) place.caller.session else "";
    if (r1.len == 0 and r2.len == 0) return;

    var stmt = try place.project.prepare(
        \\SELECT id, at, sender, text, coalesce(kind, '')
        \\FROM mail
        \\WHERE (recipient = ?1 OR (?2 <> '' AND recipient = ?2))
        \\  AND sender <> ?3 AND recipient <> ?3
        \\ORDER BY at, id LIMIT ?4
    );
    defer stmt.finalize();
    try stmt.bind_text(1, r1);
    try stmt.bind_text(2, r2);
    try stmt.bind_text(3, SCHEDULER_ENDPOINT);
    try stmt.bind_int(4, db_module.ROWS_MAX);

    while (try stmt.step()) {
        const id = stmt.column_int(0);
        const at = stmt.column_int(1);
        const sender = try arena.dupe(u8, stmt.column_text(2));
        const body = stmt.column_text(3);
        const kind_str = try arena.dupe(u8, stmt.column_text(4));
        const line = try arena.dupe(u8, first_line(body));
        const id_str = try arena.print("{d}", .{id});
        try out.append(arena, .{
            .kind = .mail,
            .id = id_str,
            .at = at,
            .text = line,
            .evidence = .{ .mail = .{
                .id = id,
                .from = sender,
                .kind = kind_str,
            } },
        });
    }
}

fn collect_checks(
    place: Place,
    arena: Allocator,
    subtree: Subtree,
    out: *std.ArrayList(Item),
) (db_module.Error || store.OpenError)!void {
    if (subtree.ids.len == 0) return;
    var refusal: store.Refusal = .{};
    try store.ensure(place.project, store.schema.in_place.run_test, &refusal);
    try store.ensure(place.project, store.schema.in_place.run_test_run, &refusal);

    var stmt = try place.project.prepare(
        \\SELECT rowid, at, data FROM run_test
        \\WHERE run = ?1 ORDER BY at, rowid LIMIT ?2
    );
    defer stmt.finalize();

    for (subtree.ids) |rid| {
        stmt.reset();
        try stmt.bind_text(1, rid);
        try stmt.bind_int(2, db_module.ROWS_MAX);
        while (try stmt.step()) {
            const rowid = stmt.column_int(0);
            const at = stmt.column_int(1);
            const record = std.json.parseFromSliceLeaky(
                red_green.Record,
                arena,
                stmt.column_text(2),
                .{ .allocate = .alloc_always, .ignore_unknown_fields = true },
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            if (!record.ran) continue;
            const raw_cmd = try red_green.record_cmd(arena, record);
            const cmd = if (raw_cmd.len > 0) raw_cmd else @tagName(record.kind);
            const id_str = try arena.print("{s}:{d}", .{ rid, rowid });
            try out.append(arena, .{
                .kind = .check,
                .id = id_str,
                .at = at,
                .text = cmd,
                .evidence = .{ .check = .{
                    .run = rid,
                    .kind = @tagName(record.kind),
                    .cmd = cmd,
                    .exit = record.exit,
                    .ok = record.ok,
                    .log = record.log,
                } },
            });
        }
    }
}

fn first_line(text: []const u8) []const u8 {
    const nl = std.mem.findScalar(u8, text, '\n') orelse text.len;
    return std.mem.trimEnd(u8, text[0..nl], "\r");
}

fn format_text(
    arena: Allocator,
    items: []const Item,
    cursor: []const u8,
    cut: bool,
) Allocator.Error![]const u8 {
    var buf: Io.Writer.Allocating = .init(arena);
    const w = &buf.writer;
    if (items.len == 0) {
        w.writeAll("no changes") catch return error.OutOfMemory;
        if (cursor.len > 0) {
            w.print("\ncursor {s}", .{cursor}) catch return error.OutOfMemory;
        }
        return buf.written();
    }
    for (items, 0..) |item, i| {
        if (i > 0) w.writeByte('\n') catch return error.OutOfMemory;
        switch (item.evidence) {
            .commit => |c| w.print("commit {s} {s}", .{
                git_facts.short(c.sha),
                item.text,
            }) catch return error.OutOfMemory,
            .run => |r| {
                if (item.text.len > 0) {
                    w.print("run {s} {s} · {s}", .{ r.run, r.state, item.text }) catch
                        return error.OutOfMemory;
                } else if (r.cause.len > 0) {
                    w.print("run {s} {s} ({s})", .{ r.run, r.state, r.cause }) catch
                        return error.OutOfMemory;
                } else {
                    w.print("run {s} {s}", .{ r.run, r.state }) catch return error.OutOfMemory;
                }
            },
            .mail => |m| w.print("mail #{d} from {s}: {s}", .{
                m.id,
                m.from,
                item.text,
            }) catch return error.OutOfMemory,
            .check => |ch| {
                if (ch.log.len > 0) {
                    w.print("check {s} exit {d} {s}", .{ ch.cmd, ch.exit, ch.log }) catch
                        return error.OutOfMemory;
                } else {
                    w.print("check {s} exit {d}", .{ ch.cmd, ch.exit }) catch
                        return error.OutOfMemory;
                }
            },
        }
    }
    if (cursor.len > 0) {
        w.print("\ncursor {s}", .{cursor}) catch return error.OutOfMemory;
    }
    if (cut) {
        w.writeAll("\n(cut: call changes{} again)") catch return error.OutOfMemory;
    }
    return buf.written();
}

const testing = std.testing;

test "workers changes: collects commit, run with typed result, mail, check in order and formats" {
    var tdb: db_module.TestDb = try .init();
    defer tdb.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Child run yw_c1 ended at 2000 with a typed fix result.
    var child: run_module.Run = .{
        .id = "yw_c1",
        .parent = "sup:s1",
        .name = "fix-one",
        .state = .done,
        .created_ms = 1000,
        .ended_ms = 2000,
        .cause = .none,
    };
    try db_module.run_put(tdb.db, testing.allocator, &child, "s1", null);
    try db_module.result_put(
        tdb.db,
        "yw_c1",
        2000,
        "{\"status\":\"pass\",\"summary\":\"fixed it\"," ++
            "\"line\":\"pass · fix: off by one\",\"kind\":\"fix\"," ++
            "\"result\":{\"cause\":\"off by one\",\"files\":[\"a.zig\"]," ++
            "\"tests\":[{\"name\":\"t1\",\"green\":true}]," ++
            "\"checks\":[{\"cmd\":\"zig build test\",\"exit\":0}]}}",
    );

    // Mail to reader at 3000 (multiline; only first line is shown).
    const mail_id = try db_module.mail_send(tdb.db, .{
        .event_kind = .message,
        .sender = "yw_c1",
        .recipient = "sup:s1",
        .text = "ready for review\nsecond line ignored",
    }, 3000);

    // Recorded check on child at 4000 with log path.
    try red_green.save(tdb.db, arena, "yw_c1", 4000, .{
        .kind = .tests,
        .cmd = "zig build test",
        .ok = true,
        .exit = 0,
        .passed = 3,
        .from_steps = true,
        .log = ".ymir/local/runs/yw_c1/tests.log",
    });

    const place: Place = .{
        .project = tdb.db,
        .caller = .{ .id = "sup:s1", .session = "s1", .cwd = "", .role = .main },
        .io = testing.io,
        .now_ms = 5000,
    };
    const res = try run(place, arena, .{});
    try testing.expect(!res.failed);

    const expected = try arena.print(
        "run yw_c1 done · pass · fix: off by one\n" ++
            "mail #{d} from yw_c1: ready for review\n" ++
            "check zig build test exit 0 .ymir/local/runs/yw_c1/tests.log\n" ++
            "cursor 4000:check:yw_c1:1",
        .{mail_id},
    );
    try testing.expectEqualStrings(expected, res.text);

    // Verify typed JSON structure including decoded Result inside run evidence.
    const parsed = try std.json.parseFromSliceLeaky(Value, arena, res.details_json, .{});
    const items = parsed.object.get("items").?.array.items;
    try testing.expectEqual(@as(usize, 3), items.len);
    const run_ev = items[0].object.get("evidence").?.object;
    const cause = run_ev.get("result").?.object.get("cause").?.string;
    try testing.expectEqualStrings("off by one", cause);
    try testing.expect(!parsed.object.get("cut").?.bool);

    // Calling again without new events returns no changes and keeps cursor.
    const again = try run(place, arena, .{});
    try testing.expect(!again.failed);
    try testing.expectEqualStrings("no changes\ncursor 4000:check:yw_c1:1", again.text);
}

test "workers changes: limit cuts losslessly and next call continues without losing same-ms items" {
    var tdb: db_module.TestDb = try .init();
    defer tdb.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Two mail items at the exact same timestamp 1000.
    const m1 = try db_module.mail_send(tdb.db, .{
        .event_kind = .message,
        .sender = "yw_a",
        .recipient = "yw_orch",
        .text = "first",
    }, 1000);
    const m2 = try db_module.mail_send(tdb.db, .{
        .event_kind = .message,
        .sender = "yw_a",
        .recipient = "yw_orch",
        .text = "second",
    }, 1000);

    const place: Place = .{
        .project = tdb.db,
        .caller = .{ .id = "yw_orch", .session = "s1", .cwd = "", .role = .orchestrator },
        .io = testing.io,
        .now_ms = 2000,
    };

    const page1 = try run(place, arena, .{ .limit = .{ .integer = 1 } });
    try testing.expect(!page1.failed);
    const exp1 = try arena.print(
        "mail #{d} from yw_a: first\ncursor 1000:mail:{d}\n(cut: call changes{{}} again)",
        .{ m1, m1 },
    );
    try testing.expectEqualStrings(exp1, page1.text);

    const page2 = try run(place, arena, .{ .limit = .{ .integer = 1 } });
    try testing.expect(!page2.failed);
    const exp2 = try arena.print(
        "mail #{d} from yw_a: second\ncursor 1000:mail:{d}",
        .{ m2, m2 },
    );
    try testing.expectEqualStrings(exp2, page2.text);
}

test "workers changes: scopes to reader subtree and rejects bad since without moving cursor" {
    var tdb: db_module.TestDb = try .init();
    defer tdb.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var orch: run_module.Run = .{
        .id = "yw_orch",
        .parent = "sup:s1",
        .state = .running,
        .created_ms = 100,
    };
    var child: run_module.Run = .{
        .id = "yw_child",
        .parent = "yw_orch",
        .state = .done,
        .created_ms = 200,
        .ended_ms = 1000,
        .cause = .none,
    };
    var sib: run_module.Run = .{
        .id = "yw_sib",
        .parent = "sup:s1",
        .state = .done,
        .created_ms = 200,
        .ended_ms = 1000,
        .cause = .none,
    };
    try db_module.run_put(tdb.db, testing.allocator, &orch, "s1", null);
    try db_module.run_put(tdb.db, testing.allocator, &child, "s1", null);
    try db_module.run_put(tdb.db, testing.allocator, &sib, "s1", null);

    // Mail to main must not appear to yw_orch.
    _ = try db_module.mail_send(tdb.db, .{
        .event_kind = .message,
        .sender = "yw_sib",
        .recipient = "sup:s1",
        .text = "for main only",
    }, 1100);
    // Check on sibling must not appear to yw_orch.
    try red_green.save(tdb.db, arena, "yw_sib", 1200, .{
        .kind = .check,
        .cmd = "sib check",
        .ok = true,
        .exit = 0,
    });

    const place: Place = .{
        .project = tdb.db,
        .caller = .{ .id = "yw_orch", .session = "s1", .cwd = "", .role = .orchestrator },
        .io = testing.io,
        .now_ms = 2000,
    };

    // Invalid since fails and does not advance cursor.
    const bad = try run(place, arena, .{ .since = .{ .string = "not-a-cursor" } });
    try testing.expect(bad.failed);
    try testing.expectEqual(@as(?[]const u8, null), try db_module.changes_cursor_get(
        tdb.db,
        arena,
        "yw_orch",
    ));

    // Valid call still sees yw_child (and NOT yw_sib).
    const ok = try run(place, arena, .{});
    try testing.expect(!ok.failed);
    try testing.expectEqualStrings(
        "run yw_child done\ncursor 1000:run:yw_child",
        ok.text,
    );

    // since=0 replays from the beginning.
    const replay = try run(place, arena, .{ .since = .{ .integer = 0 } });
    try testing.expect(!replay.failed);
    try testing.expectEqualStrings(
        "run yw_child done\ncursor 1000:run:yw_child",
        replay.text,
    );
}

fn git_cmd(io: Io, cwd: []const u8, args: []const []const u8) !void {
    var argv: [12][]const u8 = undefined;
    argv[0] = "git";
    for (args, 0..) |a, i| argv[i + 1] = a;
    const out = try std.process.run(testing.allocator, io, .{
        .argv = argv[0 .. args.len + 1],
        .cwd = .{ .path = cwd },
    });
    defer testing.allocator.free(out.stdout);
    defer testing.allocator.free(out.stderr);
    try testing.expect(out.term == .exited and out.term.exited == 0);
}

test "workers changes: collects commits from reader and child worktree branches" {
    var tdb: db_module.TestDb = try .init();
    defer tdb.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "repo");
    const root = try tmp.dir.realPathFileAlloc(io, "repo", arena);
    try git_cmd(io, root, &.{ "init", "-q", "-b", "main" });
    try git_cmd(io, root, &.{ "config", "user.email", "test@example.com" });
    try git_cmd(io, root, &.{ "config", "user.name", "Test" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/a.txt", .data = "base\n" });
    try git_cmd(io, root, &.{ "add", "." });
    try git_cmd(io, root, &.{ "commit", "-q", "-m", "base commit" });

    const wt = try std.fs.path.join(arena, &.{ root, "wt_child" });
    try git_cmd(io, root, &.{ "worktree", "add", "-q", "-b", "ymir/yw_c1", wt, "HEAD" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/wt_child/b.txt", .data = "child\n" });
    try git_cmd(io, wt, &.{ "add", "." });
    try git_cmd(io, wt, &.{ "commit", "-q", "-m", "child feature" });

    var child: run_module.Run = .{
        .id = "yw_c1",
        .parent = "sup:s1",
        .state = .running,
        .created_ms = 100,
        .wt_path = wt,
        .wt_branch = "ymir/yw_c1",
        .wt_base = "main",
    };
    try db_module.run_put(tdb.db, testing.allocator, &child, "s1", null);

    const place: Place = .{
        .project = tdb.db,
        .caller = .{ .id = "sup:s1", .session = "s1", .cwd = root, .role = .main },
        .io = io,
        .now_ms = 5000,
    };
    const res = try run(place, arena, .{});
    try testing.expect(!res.failed);
    try testing.expect(std.mem.find(u8, res.text, "base commit") != null);
    try testing.expect(std.mem.find(u8, res.text, "child feature") != null);

    const parsed = try std.json.parseFromSliceLeaky(Value, arena, res.details_json, .{});
    try testing.expectEqual(@as(usize, 2), parsed.object.get("items").?.array.items.len);
}
