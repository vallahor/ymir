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
/// Maximum unseen commits emitted per checkout branch in one call.
const COMMITS_PER_BRANCH_MAX: u32 = 64;
/// Bounded window of commits scanned oldest-first per branch (`git log --reverse`).
const COMMITS_SCAN_MAX: u32 = 512;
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

pub const Scope = union(enum) {
    caller,
    run_subtree: []const u8,
    session,
    project,
};

pub const Collected = struct {
    items: []const Item = &.{},
    cursor: []const u8 = "",
    cut: bool = false,
    text: []const u8 = "",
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

pub const CommitEvidence = struct {
    sha: []const u8,
    branch: []const u8,
    run: []const u8,
};

pub const RunEvidence = struct {
    run: []const u8,
    state: []const u8,
    cause: []const u8,
    result: ?result_module.Result = null,
};

pub const MailEvidence = struct {
    id: i64,
    from: []const u8,
    kind: []const u8,
};

pub const CheckEvidence = struct {
    run: []const u8,
    kind: []const u8,
    cmd: []const u8,
    exit: i64,
    ok: bool,
    log: []const u8,
};

pub const Evidence = union(Kind) {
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

pub const Item = struct {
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

/// Scoped reader key for summarize{} so scoped summaries never overwrite the caller's
/// changes{} cursor or sibling summaries.
pub fn summarize_reader_id(
    arena: Allocator,
    caller: Caller,
    scope: Scope,
) Allocator.Error![]const u8 {
    const base = reader_id(caller);
    return switch (scope) {
        .caller => arena.print("summarize:{s}:caller", .{base}),
        .run_subtree => |of| arena.print("summarize:{s}:run:{s}", .{ base, of }),
        .session => arena.print("summarize:{s}:session", .{base}),
        .project => arena.print("summarize:{s}:project", .{base}),
    };
}

/// True when `next_cursor` is strictly after `current_cursor` in changes{} item order.
pub fn cursor_is_after(next_cursor: []const u8, current_cursor: []const u8) bool {
    const next = parse_cursor_str(next_cursor) catch return false;
    if (next == .none) return false;
    const cur = parse_cursor_str(current_cursor) catch Cursor.none;
    return switch (cur) {
        .none => true,
        .time => |ct| switch (next) {
            .none => false,
            .time => |nt| nt > ct,
            .item => |ni| ni.at > ct,
        },
        .item => |ci| switch (next) {
            .none => false,
            .time => |nt| nt > ci.at,
            .item => |ni| blk: {
                if (ni.at != ci.at) break :blk ni.at > ci.at;
                const nk = @backingInt(ni.kind);
                const ck = @backingInt(ci.kind);
                if (nk != ck) break :blk nk > ck;
                break :blk compare_ids(ni.kind, ni.id, ci.id) == .gt;
            },
        },
    };
}

const SourceBound = struct {
    cut: bool = false,
    last_at: i64 = 0,
};

const BoundMode = enum(i64) {
    none = 0,
    gt_at = 1,
    ge_at = 2,
    after_id = 3,
};

const CursorBound = struct {
    mode: BoundMode = .none,
    at: i64 = 0,
    id_text: []const u8 = "",
    id_int: i64 = 0,
};

pub fn run(place: Place, arena: Allocator, args: Args) Allocator.Error!Result {
    const is_peek = if (args.since) |v| v != .null else false;
    const out = try collect(place, arena, args, .caller, null, !is_peek);
    return .{ .text = out.text, .details_json = out.details_json, .failed = out.failed };
}

pub fn collect(
    place: Place,
    arena: Allocator,
    args: Args,
    scope: Scope,
    reader_override: ?[]const u8,
    mutate: bool,
) Allocator.Error!Collected {
    const limit = parse_limit(args.limit) catch |err| switch (err) {
        error.BadLimit => return fail_collected(try arena.print(
            "changes{{}}: limit must be a positive integer (max {d})",
            .{ITEMS_MAX},
        )),
    };
    const reader = reader_override orelse reader_id(place.caller);
    const is_peek = if (args.since) |v| v != .null else false;
    var effective_cursor_text: []const u8 = "";
    const cursor = if (args.since) |since_val| blk: {
        const parsed = parse_since(arena, since_val) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.BadCursor => return fail_collected(
                "changes{}: since must be \"<at>:<kind>:<id>\" or a non-negative ms integer",
            ),
        };
        effective_cursor_text = parsed.raw;
        break :blk parsed.cursor;
    } else blk: {
        const stored = db_module.changes_cursor_get(place.project, arena, reader) catch |err|
            switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return fail_collected(try arena.print(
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

    // Capture commit stamp before the DB reads of this call so a commit page
    // cannot move the cursor past DB items written during or after the reads.
    const db_read_ms = place.now_ms;
    var all: std.ArrayList(Item) = .empty;
    const run_bound = collect_runs(place, arena, scope, cursor, limit, &all) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return fail_collected(try arena.print(
                "changes{{}}: failed to read runs: {t}",
                .{err},
            )),
        };
    const mail_bound = collect_mail(place, arena, scope, cursor, limit, &all) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return fail_collected(try arena.print(
                "changes{{}}: failed to read mail: {t}",
                .{err},
            )),
        };
    const check_bound = collect_checks(place, arena, scope, cursor, limit, &all) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return fail_collected(try arena.print(
                "changes{{}}: failed to read checks: {t}",
                .{err},
            )),
        };
    var unseen_commits: std.ArrayList(Item) = .empty;
    const commit_bound = collect_commits(
        place,
        arena,
        scope,
        reader,
        db_read_ms,
        is_peek,
        &all,
        &unseen_commits,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return fail_collected(try arena.print(
            "changes{{}}: failed to read commits: {t}",
            .{err},
        )),
    };

    var filtered: std.ArrayList(Item) = .empty;
    for (all.items) |item| {
        if (after_cursor(item, cursor)) {
            try filtered.append(arena, item);
        }
    }
    // Unseen commits are gated by changes_seen (not cursor) so stamping them with
    // db_read_ms never drops them and never forces cursor past unread same-ms DB items.
    for (unseen_commits.items) |item| {
        if (is_peek and !after_cursor(item, cursor)) continue;
        try filtered.append(arena, item);
    }
    std.mem.sort(Item, filtered.items, {}, item_less_than);

    var cut = false;
    var ceil_at: ?i64 = null;
    for ([_]SourceBound{ commit_bound, run_bound, mail_bound, check_bound }) |b| {
        if (b.cut) {
            cut = true;
            if (ceil_at) |cur| {
                if (b.last_at < cur) ceil_at = b.last_at;
            } else {
                ceil_at = b.last_at;
            }
        }
    }

    var avail = filtered.items;
    if (ceil_at) |max_at| {
        var kept: usize = 0;
        while (kept < avail.len and avail[kept].at <= max_at) : (kept += 1) {}
        if (kept < avail.len) cut = true;
        avail = avail[0..kept];
    }
    if (avail.len > limit) {
        cut = true;
        avail = avail[0..limit];
    }
    const page = avail;

    const out_cursor = if (page.len > 0) blk: {
        const last = page[page.len - 1];
        if (!is_peek and !after_cursor(last, cursor)) {
            break :blk effective_cursor_text;
        }
        break :blk try arena.print("{d}:{t}:{s}", .{ last.at, last.kind, last.id });
    } else effective_cursor_text;

    const payload: Payload = .{
        .items = page,
        .cursor = out_cursor,
        .cut = cut,
    };
    const details_json = try std.json.Stringify.valueAlloc(arena, payload, .{});
    const text = try format_text(arena, page, out_cursor, cut);

    if (mutate and !is_peek) {
        for (page) |item| {
            if (item.kind != .commit) continue;
            db_module.changes_seen_put(
                place.project,
                reader,
                item.id,
                item.at,
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return fail_collected(try arena.print(
                    "changes{{}}: failed to save seen commit: {t}",
                    .{err},
                )),
            };
        }
        if (page.len > 0) {
            db_module.changes_cursor_set(
                place.project,
                reader,
                out_cursor,
                place.now_ms,
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return fail_collected(try arena.print(
                    "changes{{}}: failed to save cursor: {t}",
                    .{err},
                )),
            };
        }
    }
    return .{
        .items = page,
        .cursor = out_cursor,
        .cut = cut,
        .text = text,
        .details_json = details_json,
    };
}

fn fail_collected(text: []const u8) Collected {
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

fn parse_check_rowid(id: []const u8) ?i64 {
    const colon = std.mem.findScalarLast(u8, id, ':') orelse return null;
    if (colon + 1 >= id.len) return null;
    return std.fmt.parseInt(i64, id[colon + 1 ..], 10) catch return null;
}

fn compare_ids(kind: Kind, a: []const u8, b: []const u8) std.math.Order {
    return switch (kind) {
        .mail => blk: {
            const ai = std.fmt.parseInt(i64, a, 10) catch break :blk std.mem.order(u8, a, b);
            const bi = std.fmt.parseInt(i64, b, 10) catch break :blk std.mem.order(u8, a, b);
            break :blk std.math.order(ai, bi);
        },
        .check => blk: {
            const ai = parse_check_rowid(a) orelse break :blk std.mem.order(u8, a, b);
            const bi = parse_check_rowid(b) orelse break :blk std.mem.order(u8, a, b);
            const ord = std.math.order(ai, bi);
            break :blk if (ord != .eq) ord else std.mem.order(u8, a, b);
        },
        .commit, .run => std.mem.order(u8, a, b),
    };
}

fn bound_for(cursor: Cursor, kind: Kind) CursorBound {
    return switch (cursor) {
        .none => .{},
        .time => |t| .{ .mode = .gt_at, .at = t },
        .item => |c| {
            const sk = @backingInt(kind);
            const ck = @backingInt(c.kind);
            if (sk > ck) return .{ .mode = .ge_at, .at = c.at };
            if (sk < ck) return .{ .mode = .gt_at, .at = c.at };
            return switch (kind) {
                .run => .{ .mode = .after_id, .at = c.at, .id_text = c.id },
                .mail => blk: {
                    const n = std.fmt.parseInt(i64, c.id, 10) catch
                        break :blk .{ .mode = .ge_at, .at = c.at };
                    break :blk .{ .mode = .after_id, .at = c.at, .id_int = n };
                },
                .check => blk: {
                    const n = parse_check_rowid(c.id) orelse
                        break :blk .{ .mode = .ge_at, .at = c.at };
                    break :blk .{ .mode = .after_id, .at = c.at, .id_int = n };
                },
                .commit => .{ .mode = .ge_at, .at = c.at },
            };
        },
    };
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
            return compare_ids(item.kind, item.id, c.id) == .gt;
        },
    };
}

fn item_less_than(_: void, a: Item, b: Item) bool {
    if (a.at != b.at) return a.at < b.at;
    const ak = @backingInt(a.kind);
    const bk = @backingInt(b.kind);
    if (ak != bk) return ak < bk;
    return compare_ids(a.kind, a.id, b.id) == .lt;
}

fn main_sup_id(place: Place, arena: Allocator) Allocator.Error![]const u8 {
    if (place.caller.id.len > 0) return place.caller.id;
    return arena.print("sup:{s}", .{place.caller.session});
}

fn collect_commits(
    place: Place,
    arena: Allocator,
    scope: Scope,
    reader: []const u8,
    unseen_at: i64,
    is_peek: bool,
    seen_out: *std.ArrayList(Item),
    unseen_out: *std.ArrayList(Item),
) (db_module.Error || store.OpenError)!SourceBound {
    const io = place.io orelse return .{};
    var refusal: store.Refusal = .{};
    try store.ensure(place.project, store.schema.in_place.changes_seen, &refusal);

    var seen_stmt = try place.project.prepare(
        "SELECT first_seen_ms FROM changes_seen WHERE reader = ?1 AND sha = ?2",
    );
    defer seen_stmt.finalize();

    var seen_sha: std.StringHashMapUnmanaged(void) = .empty;
    var seen_cwd: std.StringHashMapUnmanaged(void) = .empty;
    var bound: SourceBound = .{};

    if (scope != .run_subtree and place.caller.cwd.len > 0) {
        try seen_cwd.put(arena, place.caller.cwd, {});
        var own_base: []const u8 = "";
        if (place.caller.role != .main and place.caller.id.len > 0) {
            if (try db_module.run_get(place.project, arena, place.caller.id)) |own_run| {
                own_base = own_run.wt_base;
            }
        }
        const commits = try git_facts.commits_oldest(
            arena,
            io,
            place.caller.cwd,
            own_base,
            COMMITS_SCAN_MAX,
        );
        const more = try append_commits(
            arena,
            &seen_stmt,
            reader,
            commits,
            reader,
            unseen_at,
            is_peek,
            &seen_sha,
            seen_out,
            unseen_out,
        );
        if (more) {
            bound = .{ .cut = true, .last_at = unseen_at };
        }
    }

    const use_session = scope == .session or (scope == .caller and place.caller.role == .main);
    var stmt = switch (scope) {
        .project => try place.project.prepare(
            \\SELECT r.data FROM run r
            \\ORDER BY (r.ended = 0) DESC, r.ended DESC, r.created DESC
            \\LIMIT ?1
        ),
        .run_subtree => try place.project.prepare(
            \\WITH RECURSIVE sub(id) AS (
            \\  SELECT ?1 WHERE ?1 <> ''
            \\  UNION
            \\  SELECT r.id FROM run r JOIN sub s ON r.parent = s.id
            \\)
            \\SELECT r.data FROM run r JOIN sub s ON r.id = s.id
            \\ORDER BY (r.ended = 0) DESC, r.ended DESC, r.created DESC
            \\LIMIT ?2
        ),
        .session, .caller => if (use_session)
            try place.project.prepare(
                \\WITH RECURSIVE sub(id) AS (
                \\  SELECT id FROM run
                \\  WHERE supervisor = ?1 OR session = ?1 OR parent = ?1 OR parent = ?2
                \\  UNION
                \\  SELECT r.id FROM run r JOIN sub s ON r.parent = s.id
                \\)
                \\SELECT r.data FROM run r JOIN sub s ON r.id = s.id
                \\WHERE r.id <> ?3
                \\ORDER BY (r.ended = 0) DESC, r.ended DESC, r.created DESC
                \\LIMIT ?4
            )
        else
            try place.project.prepare(
                \\WITH RECURSIVE sub(id) AS (
                \\  SELECT ?1 WHERE ?1 <> ''
                \\  UNION
                \\  SELECT r.id FROM run r JOIN sub s ON r.parent = s.id
                \\)
                \\SELECT r.data FROM run r JOIN sub s ON r.id = s.id
                \\WHERE r.id <> ?1
                \\ORDER BY (r.ended = 0) DESC, r.ended DESC, r.created DESC
                \\LIMIT ?2
            ),
    };
    defer stmt.finalize();

    switch (scope) {
        .project => try stmt.bind_int(1, db_module.ROWS_MAX),
        .run_subtree => |root_id| {
            try stmt.bind_text(1, root_id);
            try stmt.bind_int(2, db_module.ROWS_MAX);
        },
        .session, .caller => if (use_session) {
            try stmt.bind_text(1, place.caller.session);
            try stmt.bind_text(2, try main_sup_id(place, arena));
            try stmt.bind_text(3, place.caller.id);
            try stmt.bind_int(4, db_module.ROWS_MAX);
        } else {
            try stmt.bind_text(1, place.caller.id);
            try stmt.bind_int(2, db_module.ROWS_MAX);
        },
    }

    while (try stmt.step()) {
        const r = run_module.Run.decode(arena, stmt.column_text(0)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        const path = if (r.wt_path.len > 0) r.wt_path else r.cwd;
        if (path.len == 0 or seen_cwd.contains(path)) continue;
        try seen_cwd.put(arena, path, {});
        const commits = try git_facts.commits_oldest(
            arena,
            io,
            path,
            r.wt_base,
            COMMITS_SCAN_MAX,
        );
        const more = try append_commits(
            arena,
            &seen_stmt,
            reader,
            commits,
            r.id,
            unseen_at,
            is_peek,
            &seen_sha,
            seen_out,
            unseen_out,
        );
        if (more) {
            if (!bound.cut or unseen_at < bound.last_at) {
                bound = .{ .cut = true, .last_at = unseen_at };
            }
        }
    }
    return bound;
}

fn append_commits(
    arena: Allocator,
    seen_stmt: *sqlite.Statement,
    reader: []const u8,
    commits: []const git_facts.Commit,
    owner: []const u8,
    unseen_at: i64,
    is_peek: bool,
    seen_sha: *std.StringHashMapUnmanaged(void),
    seen_out: *std.ArrayList(Item),
    unseen_out: *std.ArrayList(Item),
) db_module.Error!bool {
    var unseen_count: u32 = 0;
    for (commits) |c| {
        if (seen_sha.contains(c.sha)) continue;
        try seen_sha.put(arena, c.sha, {});

        seen_stmt.reset();
        try seen_stmt.bind_text(1, reader);
        try seen_stmt.bind_text(2, c.sha);
        const first_seen: ?i64 = if (try seen_stmt.step()) seen_stmt.column_int(0) else null;

        if (first_seen) |ts| {
            if (!is_peek) continue;
            try seen_out.append(arena, .{
                .kind = .commit,
                .id = c.sha,
                .at = ts,
                .text = c.subject,
                .evidence = .{ .commit = .{
                    .sha = c.sha,
                    .branch = c.branch,
                    .run = owner,
                } },
            });
            continue;
        }
        if (unseen_count >= COMMITS_PER_BRANCH_MAX) return true;
        unseen_count += 1;
        try unseen_out.append(arena, .{
            .kind = .commit,
            .id = c.sha,
            .at = unseen_at,
            .text = c.subject,
            .evidence = .{ .commit = .{
                .sha = c.sha,
                .branch = c.branch,
                .run = owner,
            } },
        });
    }
    return false;
}

fn collect_runs(
    place: Place,
    arena: Allocator,
    scope: Scope,
    cursor: Cursor,
    limit: u32,
    out: *std.ArrayList(Item),
) (db_module.Error || store.OpenError)!SourceBound {
    const b = bound_for(cursor, .run);
    const fetch_limit: i64 = @as(i64, limit) + 1;
    const use_session = scope == .session or (scope == .caller and place.caller.role == .main);

    var stmt = switch (scope) {
        .project => try place.project.prepare(
            \\SELECT r.data FROM run r
            \\WHERE r.ended > 0
            \\  AND r.state IN ('done', 'failed', 'cancelled', 'died')
            \\  AND (
            \\    ?1 = 0
            \\    OR (?1 = 1 AND r.ended > ?2)
            \\    OR (?1 = 2 AND r.ended >= ?2)
            \\    OR (?1 = 3 AND (r.ended > ?2 OR (r.ended = ?2 AND r.id > ?3)))
            \\  )
            \\ORDER BY r.ended ASC, r.id ASC
            \\LIMIT ?4
        ),
        .run_subtree => try place.project.prepare(
            \\WITH RECURSIVE sub(id) AS (
            \\  SELECT ?1 WHERE ?1 <> ''
            \\  UNION
            \\  SELECT r.id FROM run r JOIN sub s ON r.parent = s.id
            \\)
            \\SELECT r.data FROM run r JOIN sub s ON r.id = s.id
            \\WHERE r.ended > 0
            \\  AND r.state IN ('done', 'failed', 'cancelled', 'died')
            \\  AND (
            \\    ?2 = 0
            \\    OR (?2 = 1 AND r.ended > ?3)
            \\    OR (?2 = 2 AND r.ended >= ?3)
            \\    OR (?2 = 3 AND (r.ended > ?3 OR (r.ended = ?3 AND r.id > ?4)))
            \\  )
            \\ORDER BY r.ended ASC, r.id ASC
            \\LIMIT ?5
        ),
        .session, .caller => if (use_session)
            try place.project.prepare(
                \\WITH RECURSIVE sub(id) AS (
                \\  SELECT id FROM run
                \\  WHERE supervisor = ?1 OR session = ?1 OR parent = ?1 OR parent = ?2
                \\  UNION
                \\  SELECT r.id FROM run r JOIN sub s ON r.parent = s.id
                \\)
                \\SELECT r.data FROM run r JOIN sub s ON r.id = s.id
                \\WHERE r.id <> ?3
                \\  AND r.ended > 0
                \\  AND r.state IN ('done', 'failed', 'cancelled', 'died')
                \\  AND (
                \\    ?4 = 0
                \\    OR (?4 = 1 AND r.ended > ?5)
                \\    OR (?4 = 2 AND r.ended >= ?5)
                \\    OR (?4 = 3 AND (r.ended > ?5 OR (r.ended = ?5 AND r.id > ?6)))
                \\  )
                \\ORDER BY r.ended ASC, r.id ASC
                \\LIMIT ?7
            )
        else
            try place.project.prepare(
                \\WITH RECURSIVE sub(id) AS (
                \\  SELECT ?1 WHERE ?1 <> ''
                \\  UNION
                \\  SELECT r.id FROM run r JOIN sub s ON r.parent = s.id
                \\)
                \\SELECT r.data FROM run r JOIN sub s ON r.id = s.id
                \\WHERE r.id <> ?1
                \\  AND r.ended > 0
                \\  AND r.state IN ('done', 'failed', 'cancelled', 'died')
                \\  AND (
                \\    ?2 = 0
                \\    OR (?2 = 1 AND r.ended > ?3)
                \\    OR (?2 = 2 AND r.ended >= ?3)
                \\    OR (?2 = 3 AND (r.ended > ?3 OR (r.ended = ?3 AND r.id > ?4)))
                \\  )
                \\ORDER BY r.ended ASC, r.id ASC
                \\LIMIT ?5
            ),
    };
    defer stmt.finalize();

    switch (scope) {
        .project => {
            try stmt.bind_int(1, @backingInt(b.mode));
            try stmt.bind_int(2, b.at);
            try stmt.bind_text(3, b.id_text);
            try stmt.bind_int(4, fetch_limit);
        },
        .run_subtree => |root_id| {
            try stmt.bind_text(1, root_id);
            try stmt.bind_int(2, @backingInt(b.mode));
            try stmt.bind_int(3, b.at);
            try stmt.bind_text(4, b.id_text);
            try stmt.bind_int(5, fetch_limit);
        },
        .session, .caller => if (use_session) {
            try stmt.bind_text(1, place.caller.session);
            try stmt.bind_text(2, try main_sup_id(place, arena));
            try stmt.bind_text(3, place.caller.id);
            try stmt.bind_int(4, @backingInt(b.mode));
            try stmt.bind_int(5, b.at);
            try stmt.bind_text(6, b.id_text);
            try stmt.bind_int(7, fetch_limit);
        } else {
            try stmt.bind_text(1, place.caller.id);
            try stmt.bind_int(2, @backingInt(b.mode));
            try stmt.bind_int(3, b.at);
            try stmt.bind_text(4, b.id_text);
            try stmt.bind_int(5, fetch_limit);
        },
    }

    var rows: i64 = 0;
    var last_at: i64 = 0;
    while (try stmt.step()) {
        rows += 1;
        const r = run_module.Run.decode(arena, stmt.column_text(0)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        last_at = r.ended_ms;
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
    if (rows >= fetch_limit) {
        return .{ .cut = true, .last_at = last_at };
    }
    return .{};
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
    scope: Scope,
    cursor: Cursor,
    limit: u32,
    out: *std.ArrayList(Item),
) db_module.Error!SourceBound {
    const b = bound_for(cursor, .mail);
    const fetch_limit: i64 = @as(i64, limit) + 1;
    const r1 = place.caller.id;
    const r2 = if (scope == .session or place.caller.role == .main) place.caller.session else "";
    if (scope == .caller and r1.len == 0 and r2.len == 0) return .{};

    var stmt = switch (scope) {
        .project => try place.project.prepare(
            \\SELECT id, at, sender, text, coalesce(kind, '')
            \\FROM mail
            \\WHERE sender <> ?1 AND recipient <> ?1
            \\  AND (
            \\    ?2 = 0
            \\    OR (?2 = 1 AND at > ?3)
            \\    OR (?2 = 2 AND at >= ?3)
            \\    OR (?2 = 3 AND (at > ?3 OR (at = ?3 AND id > ?4)))
            \\  )
            \\ORDER BY at ASC, id ASC
            \\LIMIT ?5
        ),
        .run_subtree => try place.project.prepare(
            \\WITH RECURSIVE sub(id) AS (
            \\  SELECT ?1 WHERE ?1 <> ''
            \\  UNION
            \\  SELECT r.id FROM run r JOIN sub s ON r.parent = s.id
            \\)
            \\SELECT id, at, sender, text, coalesce(kind, '')
            \\FROM mail
            \\WHERE (recipient IN (SELECT id FROM sub) OR sender IN (SELECT id FROM sub))
            \\  AND sender <> ?2 AND recipient <> ?2
            \\  AND (
            \\    ?3 = 0
            \\    OR (?3 = 1 AND at > ?4)
            \\    OR (?3 = 2 AND at >= ?4)
            \\    OR (?3 = 3 AND (at > ?4 OR (at = ?4 AND id > ?5)))
            \\  )
            \\ORDER BY at ASC, id ASC
            \\LIMIT ?6
        ),
        .session, .caller => try place.project.prepare(
            \\SELECT id, at, sender, text, coalesce(kind, '')
            \\FROM mail
            \\WHERE (recipient = ?1 OR (?2 <> '' AND recipient = ?2))
            \\  AND sender <> ?3 AND recipient <> ?3
            \\  AND (
            \\    ?4 = 0
            \\    OR (?4 = 1 AND at > ?5)
            \\    OR (?4 = 2 AND at >= ?5)
            \\    OR (?4 = 3 AND (at > ?5 OR (at = ?5 AND id > ?6)))
            \\  )
            \\ORDER BY at ASC, id ASC
            \\LIMIT ?7
        ),
    };
    defer stmt.finalize();
    switch (scope) {
        .project => {
            try stmt.bind_text(1, SCHEDULER_ENDPOINT);
            try stmt.bind_int(2, @backingInt(b.mode));
            try stmt.bind_int(3, b.at);
            try stmt.bind_int(4, b.id_int);
            try stmt.bind_int(5, fetch_limit);
        },
        .run_subtree => |root_id| {
            try stmt.bind_text(1, root_id);
            try stmt.bind_text(2, SCHEDULER_ENDPOINT);
            try stmt.bind_int(3, @backingInt(b.mode));
            try stmt.bind_int(4, b.at);
            try stmt.bind_int(5, b.id_int);
            try stmt.bind_int(6, fetch_limit);
        },
        .session, .caller => {
            try stmt.bind_text(1, r1);
            try stmt.bind_text(2, r2);
            try stmt.bind_text(3, SCHEDULER_ENDPOINT);
            try stmt.bind_int(4, @backingInt(b.mode));
            try stmt.bind_int(5, b.at);
            try stmt.bind_int(6, b.id_int);
            try stmt.bind_int(7, fetch_limit);
        },
    }

    var rows: i64 = 0;
    var last_at: i64 = 0;
    while (try stmt.step()) {
        rows += 1;
        const id = stmt.column_int(0);
        const at = stmt.column_int(1);
        last_at = at;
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
    if (rows >= fetch_limit) {
        return .{ .cut = true, .last_at = last_at };
    }
    return .{};
}

fn collect_checks(
    place: Place,
    arena: Allocator,
    scope: Scope,
    cursor: Cursor,
    limit: u32,
    out: *std.ArrayList(Item),
) (db_module.Error || store.OpenError)!SourceBound {
    if (scope == .caller and place.caller.id.len == 0 and place.caller.session.len == 0) return .{};
    var refusal: store.Refusal = .{};
    try store.ensure(place.project, store.schema.in_place.run_test, &refusal);
    try store.ensure(place.project, store.schema.in_place.run_test_run, &refusal);

    const b = bound_for(cursor, .check);
    const fetch_limit: i64 = db_module.ROWS_MAX;
    const use_session = scope == .session or (scope == .caller and place.caller.role == .main);

    var stmt = switch (scope) {
        .project => try place.project.prepare(
            \\SELECT rt.rowid, rt.run, rt.at, rt.data
            \\FROM run_test rt
            \\WHERE coalesce(json_extract(rt.data, '$.ran'), 1) != 0
            \\  AND (
            \\    ?1 = 0
            \\    OR (?1 = 1 AND rt.at > ?2)
            \\    OR (?1 = 2 AND rt.at >= ?2)
            \\    OR (?1 = 3 AND (rt.at > ?2 OR (rt.at = ?2 AND rt.rowid > ?3)))
            \\  )
            \\ORDER BY rt.at ASC, rt.rowid ASC
            \\LIMIT ?4
        ),
        .run_subtree => try place.project.prepare(
            \\WITH RECURSIVE sub(id) AS (
            \\  SELECT ?1 WHERE ?1 <> ''
            \\  UNION
            \\  SELECT r.id FROM run r JOIN sub s ON r.parent = s.id
            \\)
            \\SELECT rt.rowid, rt.run, rt.at, rt.data
            \\FROM run_test rt JOIN sub s ON rt.run = s.id
            \\WHERE coalesce(json_extract(rt.data, '$.ran'), 1) != 0
            \\  AND (
            \\    ?2 = 0
            \\    OR (?2 = 1 AND rt.at > ?3)
            \\    OR (?2 = 2 AND rt.at >= ?3)
            \\    OR (?2 = 3 AND (rt.at > ?3 OR (rt.at = ?3 AND rt.rowid > ?4)))
            \\  )
            \\ORDER BY rt.at ASC, rt.rowid ASC
            \\LIMIT ?5
        ),
        .session, .caller => if (use_session)
            try place.project.prepare(
                \\WITH RECURSIVE sub(id) AS (
                \\  SELECT ?1 WHERE ?1 <> ''
                \\  UNION
                \\  SELECT ?2 WHERE ?2 <> ''
                \\  UNION
                \\  SELECT id FROM run
                \\  WHERE supervisor = ?1 OR session = ?1 OR parent = ?1 OR parent = ?2
                \\  UNION
                \\  SELECT r.id FROM run r JOIN sub s ON r.parent = s.id
                \\)
                \\SELECT rt.rowid, rt.run, rt.at, rt.data
                \\FROM run_test rt JOIN sub s ON rt.run = s.id
                \\WHERE coalesce(json_extract(rt.data, '$.ran'), 1) != 0
                \\  AND (
                \\    ?3 = 0
                \\    OR (?3 = 1 AND rt.at > ?4)
                \\    OR (?3 = 2 AND rt.at >= ?4)
                \\    OR (?3 = 3 AND (rt.at > ?4 OR (rt.at = ?4 AND rt.rowid > ?5)))
                \\  )
                \\ORDER BY rt.at ASC, rt.rowid ASC
                \\LIMIT ?6
            )
        else
            try place.project.prepare(
                \\WITH RECURSIVE sub(id) AS (
                \\  SELECT ?1 WHERE ?1 <> ''
                \\  UNION
                \\  SELECT r.id FROM run r JOIN sub s ON r.parent = s.id
                \\)
                \\SELECT rt.rowid, rt.run, rt.at, rt.data
                \\FROM run_test rt JOIN sub s ON rt.run = s.id
                \\WHERE coalesce(json_extract(rt.data, '$.ran'), 1) != 0
                \\  AND (
                \\    ?2 = 0
                \\    OR (?2 = 1 AND rt.at > ?3)
                \\    OR (?2 = 2 AND rt.at >= ?3)
                \\    OR (?2 = 3 AND (rt.at > ?3 OR (rt.at = ?3 AND rt.rowid > ?4)))
                \\  )
                \\ORDER BY rt.at ASC, rt.rowid ASC
                \\LIMIT ?5
            ),
    };
    defer stmt.finalize();

    switch (scope) {
        .project => {
            try stmt.bind_int(1, @backingInt(b.mode));
            try stmt.bind_int(2, b.at);
            try stmt.bind_int(3, b.id_int);
            try stmt.bind_int(4, fetch_limit);
        },
        .run_subtree => |root_id| {
            try stmt.bind_text(1, root_id);
            try stmt.bind_int(2, @backingInt(b.mode));
            try stmt.bind_int(3, b.at);
            try stmt.bind_int(4, b.id_int);
            try stmt.bind_int(5, fetch_limit);
        },
        .session, .caller => if (use_session) {
            try stmt.bind_text(1, place.caller.session);
            try stmt.bind_text(2, try main_sup_id(place, arena));
            try stmt.bind_int(3, @backingInt(b.mode));
            try stmt.bind_int(4, b.at);
            try stmt.bind_int(5, b.id_int);
            try stmt.bind_int(6, fetch_limit);
        } else {
            try stmt.bind_text(1, place.caller.id);
            try stmt.bind_int(2, @backingInt(b.mode));
            try stmt.bind_int(3, b.at);
            try stmt.bind_int(4, b.id_int);
            try stmt.bind_int(5, fetch_limit);
        },
    }

    var rows: i64 = 0;
    var emitted: u32 = 0;
    var last_at: i64 = 0;
    while (try stmt.step()) {
        rows += 1;
        const rowid = stmt.column_int(0);
        const rid = try arena.dupe(u8, stmt.column_text(1));
        const at = stmt.column_int(2);
        last_at = at;
        const record = std.json.parseFromSliceLeaky(
            red_green.Record,
            arena,
            stmt.column_text(3),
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
        emitted += 1;
        if (emitted > limit) {
            return .{ .cut = true, .last_at = at };
        }
    }
    if (rows >= fetch_limit) {
        return .{ .cut = true, .last_at = last_at };
    }
    return .{};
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
        if (cut) {
            w.writeAll("\n(cut: call changes{} again)") catch return error.OutOfMemory;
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

test "workers changes: mail beyond ROWS_MAX is not lost after cursor advances" {
    var tdb: db_module.TestDb = try .init();
    defer tdb.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const old_count: i64 = db_module.ROWS_MAX + 6;
    var last_old_id: i64 = 0;
    var i: i64 = 1;
    while (i <= old_count) : (i += 1) {
        last_old_id = try db_module.mail_send(tdb.db, .{
            .event_kind = .message,
            .sender = "yw_a",
            .recipient = "yw_orch",
            .text = "old mail",
        }, i);
    }
    const old_cursor = try arena.print("{d}:mail:{d}", .{ old_count, last_old_id });
    try db_module.changes_cursor_set(tdb.db, "yw_orch", old_cursor, old_count);

    const new_id = try db_module.mail_send(tdb.db, .{
        .event_kind = .message,
        .sender = "yw_a",
        .recipient = "yw_orch",
        .text = "after limit",
    }, old_count + 1);

    const place: Place = .{
        .project = tdb.db,
        .caller = .{ .id = "yw_orch", .session = "s1", .cwd = "", .role = .orchestrator },
        .io = testing.io,
        .now_ms = old_count + 10,
    };
    const res = try run(place, arena, .{});
    try testing.expect(!res.failed);
    const expected = try arena.print(
        "mail #{d} from yw_a: after limit\ncursor {d}:mail:{d}",
        .{ new_id, old_count + 1, new_id },
    );
    try testing.expectEqualStrings(expected, res.text);
}

test "workers changes: run ending after cursor in subtree larger than ROWS_MAX is listed" {
    var tdb: db_module.TestDb = try .init();
    defer tdb.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const old_count: i64 = db_module.ROWS_MAX + 6;
    var i: i64 = 1;
    while (i <= old_count) : (i += 1) {
        const rid = try arena.print("yw_old_{d}", .{i});
        var old_run: run_module.Run = .{
            .id = rid,
            .parent = "sup:s1",
            .state = .done,
            .created_ms = i,
            .ended_ms = i,
            .cause = .none,
        };
        try db_module.run_put(tdb.db, testing.allocator, &old_run, "s1", null);
    }
    const old_cursor = try arena.print("{d}:run:yw_old_{d}", .{ old_count, old_count });
    try db_module.changes_cursor_set(tdb.db, "s1", old_cursor, old_count);

    var fresh: run_module.Run = .{
        .id = "yw_fresh",
        .parent = "sup:s1",
        .state = .done,
        .created_ms = old_count + 5,
        .ended_ms = old_count + 10,
        .cause = .none,
    };
    try db_module.run_put(tdb.db, testing.allocator, &fresh, "s1", null);

    const place: Place = .{
        .project = tdb.db,
        .caller = .{ .id = "sup:s1", .session = "s1", .cwd = "", .role = .main },
        .io = testing.io,
        .now_ms = old_count + 20,
    };
    const res = try run(place, arena, .{});
    try testing.expect(!res.failed);
    const expected = try arena.print(
        "run yw_fresh done\ncursor {d}:run:yw_fresh",
        .{old_count + 10},
    );
    try testing.expectEqualStrings(expected, res.text);
}

test "workers changes: commit with git time older than cursor is listed once via seen set" {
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

    // Advance reader cursor to 5500 via a mail item.
    const mid = try db_module.mail_send(tdb.db, .{
        .event_kind = .message,
        .sender = "yw_c1",
        .recipient = "yw_orch",
        .text = "before commit",
    }, 5500);
    const base_place: Place = .{
        .project = tdb.db,
        .caller = .{ .id = "yw_orch", .session = "s1", .cwd = "", .role = .orchestrator },
        .io = io,
        .now_ms = 5600,
    };
    const first = try run(base_place, arena, .{});
    try testing.expect(!first.failed);
    const exp_first = try arena.print(
        "mail #{d} from yw_c1: before commit\ncursor 5500:mail:{d}",
        .{ mid, mid },
    );
    try testing.expectEqualStrings(exp_first, first.text);

    // Child commits with committer timestamp 5 (5000 ms < cursor 5500).
    const wt = try std.fs.path.join(arena, &.{ root, "wt_child" });
    try git_cmd(io, root, &.{ "worktree", "add", "-q", "-b", "ymir/yw_c1", wt, "HEAD" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/wt_child/b.txt", .data = "child\n" });
    try git_cmd(io, wt, &.{ "add", "." });
    const c_out = try std.process.run(testing.allocator, io, .{
        .argv = &.{
            "/usr/bin/env",
            "GIT_AUTHOR_DATE=1970-01-01T00:00:05Z",
            "GIT_COMMITTER_DATE=1970-01-01T00:00:05Z",
            "git",
            "-c",
            "user.name=Test",
            "-c",
            "user.email=test@example.com",
            "commit",
            "-q",
            "-m",
            "old timestamp commit",
        },
        .cwd = .{ .path = wt },
    });
    defer testing.allocator.free(c_out.stdout);
    defer testing.allocator.free(c_out.stderr);
    try testing.expect(c_out.term == .exited and c_out.term.exited == 0);
    var child: run_module.Run = .{
        .id = "yw_c1",
        .parent = "yw_orch",
        .state = .running,
        .created_ms = 5000,
        .wt_path = wt,
        .wt_branch = "ymir/yw_c1",
        .wt_base = "main",
    };
    try db_module.run_put(tdb.db, testing.allocator, &child, "s1", null);

    var next_place = base_place;
    next_place.now_ms = 5800;
    const second = try run(next_place, arena, .{});
    try testing.expect(!second.failed);
    try testing.expect(std.mem.find(u8, second.text, "old timestamp commit") != null);

    next_place.now_ms = 5900;
    const third = try run(next_place, arena, .{});
    try testing.expect(!third.failed);
    try testing.expect(std.mem.startsWith(u8, third.text, "no changes\ncursor "));
}

test "workers changes: since= peeks without moving stored cursor" {
    var tdb: db_module.TestDb = try .init();
    defer tdb.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const m1 = try db_module.mail_send(tdb.db, .{
        .event_kind = .message,
        .sender = "yw_a",
        .recipient = "yw_orch",
        .text = "one",
    }, 1000);
    const place: Place = .{
        .project = tdb.db,
        .caller = .{ .id = "yw_orch", .session = "s1", .cwd = "", .role = .orchestrator },
        .io = testing.io,
        .now_ms = 2000,
    };
    const r1 = try run(place, arena, .{});
    try testing.expect(!r1.failed);
    const stored1 = (try db_module.changes_cursor_get(tdb.db, arena, "yw_orch")).?;
    const expected_cur = try arena.print("1000:mail:{d}", .{m1});
    try testing.expectEqualStrings(expected_cur, stored1);

    // Peek into the future does not overwrite stored cursor.
    const peek_future = try run(place, arena, .{ .since = .{ .integer = 999999 } });
    try testing.expect(!peek_future.failed);
    try testing.expectEqualStrings("no changes\ncursor 999999", peek_future.text);
    const stored2 = (try db_module.changes_cursor_get(tdb.db, arena, "yw_orch")).?;
    try testing.expectEqualStrings(expected_cur, stored2);

    // Peek with since=0 replays without moving stored cursor.
    const m2 = try db_module.mail_send(tdb.db, .{
        .event_kind = .message,
        .sender = "yw_a",
        .recipient = "yw_orch",
        .text = "two",
    }, 3000);
    const peek_zero = try run(place, arena, .{ .since = .{ .integer = 0 } });
    try testing.expect(!peek_zero.failed);
    try testing.expect(std.mem.find(u8, peek_zero.text, "one") != null);
    try testing.expect(std.mem.find(u8, peek_zero.text, "two") != null);
    const stored3 = (try db_module.changes_cursor_get(tdb.db, arena, "yw_orch")).?;
    try testing.expectEqualStrings(expected_cur, stored3);

    // Default call still sees mail #2 because stored cursor stayed at mail #1.
    const r2 = try run(place, arena, .{});
    try testing.expect(!r2.failed);
    const exp2 = try arena.print("mail #{d} from yw_a: two\ncursor 3000:mail:{d}", .{ m2, m2 });
    try testing.expectEqualStrings(exp2, r2.text);
}

test "workers changes: worker reader uses its own wt_base for commits" {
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
    try git_cmd(io, root, &.{ "commit", "-q", "-m", "main base commit" });

    const wt = try std.fs.path.join(arena, &.{ root, "wt_orch" });
    try git_cmd(io, root, &.{ "worktree", "add", "-q", "-b", "ymir/yw_orch", wt, "HEAD" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/wt_orch/b.txt", .data = "orch\n" });
    try git_cmd(io, wt, &.{ "add", "." });
    try git_cmd(io, wt, &.{ "commit", "-q", "-m", "orch own commit" });

    var orch: run_module.Run = .{
        .id = "yw_orch",
        .parent = "sup:s1",
        .state = .running,
        .created_ms = 100,
        .wt_path = wt,
        .wt_branch = "ymir/yw_orch",
        .wt_base = "main",
    };
    try db_module.run_put(tdb.db, testing.allocator, &orch, "s1", null);

    const place: Place = .{
        .project = tdb.db,
        .caller = .{ .id = "yw_orch", .session = "s1", .cwd = wt, .role = .orchestrator },
        .io = io,
        .now_ms = 5000,
    };
    const res = try run(place, arena, .{});
    try testing.expect(!res.failed);
    try testing.expect(std.mem.find(u8, res.text, "orch own commit") != null);
    try testing.expect(std.mem.find(u8, res.text, "main base commit") == null);
}

test "workers changes: mail and check ids sort numerically on same-ms ties" {
    var tdb: db_module.TestDb = try .init();
    defer tdb.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var i: usize = 1;
    while (i <= 10) : (i += 1) {
        const msg = try arena.print("m{d}", .{i});
        _ = try db_module.mail_send(tdb.db, .{
            .event_kind = .message,
            .sender = "yw_a",
            .recipient = "yw_orch",
            .text = msg,
        }, 1000);
    }

    const place: Place = .{
        .project = tdb.db,
        .caller = .{ .id = "yw_orch", .session = "s1", .cwd = "", .role = .orchestrator },
        .io = testing.io,
        .now_ms = 2000,
    };
    const p1 = try run(place, arena, .{ .limit = .{ .integer = 9 } });
    try testing.expect(!p1.failed);
    try testing.expect(std.mem.find(u8, p1.text, "cursor 1000:mail:9\n") != null);

    const p2 = try run(place, arena, .{ .limit = .{ .integer = 9 } });
    try testing.expect(!p2.failed);
    try testing.expectEqualStrings("mail #10 from yw_a: m10\ncursor 1000:mail:10", p2.text);

    // Same-ms check ties also sort numerically by rowid (9 before 10).
    var j: usize = 1;
    while (j <= 10) : (j += 1) {
        const cmd = try arena.print("cmd{d}", .{j});
        try red_green.save(tdb.db, arena, "yw_orch", 2000, .{
            .kind = .check,
            .cmd = cmd,
            .ok = true,
            .exit = 0,
        });
    }
    const c1 = try run(place, arena, .{ .limit = .{ .integer = 9 } });
    try testing.expect(!c1.failed);
    try testing.expect(std.mem.find(u8, c1.text, "cursor 2000:check:yw_orch:9\n") != null);

    const c2 = try run(place, arena, .{ .limit = .{ .integer = 9 } });
    try testing.expect(!c2.failed);
    try testing.expectEqualStrings("check cmd10 exit 0\ncursor 2000:check:yw_orch:10", c2.text);
}

test "workers changes: n1 pages past 64 unseen commits without losing older ones" {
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
    var i: usize = 1;
    while (i <= 70) : (i += 1) {
        const msg = try arena.print("commit {d:0>2}", .{i});
        try git_cmd(io, root, &.{ "commit", "--allow-empty", "-q", "-m", msg });
    }

    const place: Place = .{
        .project = tdb.db,
        .caller = .{ .id = "yw_orch", .session = "s1", .cwd = root, .role = .orchestrator },
        .io = io,
        .now_ms = 10000,
    };

    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var saw_oldest = false;
    var pages: usize = 0;
    while (pages < 5) : (pages += 1) {
        var next_place = place;
        next_place.now_ms = 10000 + @as(i64, @intCast(pages * 100));
        const res = try run(next_place, arena, .{});
        try testing.expect(!res.failed);
        const parsed = try std.json.parseFromSliceLeaky(Value, arena, res.details_json, .{});
        const items = parsed.object.get("items").?.array.items;
        for (items) |it| {
            const id = it.object.get("id").?.string;
            const txt = it.object.get("text").?.string;
            try testing.expect(!seen.contains(id));
            try seen.put(arena, id, {});
            if (std.mem.eql(u8, txt, "commit 01")) saw_oldest = true;
        }
        if (!parsed.object.get("cut").?.bool) break;
    }
    try testing.expectEqual(@as(usize, 70), seen.count());
    try testing.expect(saw_oldest);
}

test "workers changes: n3 commit page does not move cursor past unread db items" {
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
    try git_cmd(io, root, &.{ "commit", "--allow-empty", "-q", "-m", "c1" });

    // Advance cursor to 5000:mail:1.
    const m1 = try db_module.mail_send(tdb.db, .{
        .event_kind = .message,
        .sender = "yw_a",
        .recipient = "yw_orch",
        .text = "m1",
    }, 5000);
    const place_no_git: Place = .{
        .project = tdb.db,
        .caller = .{ .id = "yw_orch", .session = "s1", .cwd = "", .role = .orchestrator },
        .io = io,
        .now_ms = 5000,
    };
    const r0 = try run(place_no_git, arena, .{});
    try testing.expect(!r0.failed);
    const cur0 = try arena.print("5000:mail:{d}", .{m1});
    try testing.expectEqualStrings(cur0, (try db_module.changes_cursor_get(
        tdb.db,
        arena,
        "yw_orch",
    )).?);

    // Call 1 at now_ms=5000 sees the unseen commit; cursor must stay <= 5000:mail:1,
    // not jump to 5001:commit:<sha> past a check arriving at 5000.
    const place_git: Place = .{
        .project = tdb.db,
        .caller = .{ .id = "yw_orch", .session = "s1", .cwd = root, .role = .orchestrator },
        .io = io,
        .now_ms = 5000,
    };
    const r1 = try run(place_git, arena, .{});
    try testing.expect(!r1.failed);
    try testing.expect(std.mem.find(u8, r1.text, "c1") != null);

    // Now a check at 5000 (not yet read during Call 1) exists in the DB.
    try red_green.save(tdb.db, arena, "yw_orch", 5000, .{
        .kind = .check,
        .cmd = "zig build check",
        .ok = true,
        .exit = 0,
    });
    const r2 = try run(place_git, arena, .{});
    try testing.expect(!r2.failed);
    try testing.expect(std.mem.find(u8, r2.text, "check zig build check exit 0") != null);
}
