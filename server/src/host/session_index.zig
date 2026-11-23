//! The session index of a project: the `session` rows of project.db. The host writes them and
//! serves `project/sessions` from them, newest activity first, so a session list opens no
//! session.db.
//!
//! When the host writes a row:
//! - created: one row when session/create or session/fork made the session (`created` and
//!   `last_active` are the same time; the title of the request, else a fork takes its
//!   parent's; a fork takes its parent's backend);
//! - activity: `last_active` and `last_seq` at each turn.started and turn.completed event
//!   of the session's runner, two writes a turn at most, never per event;
//! - title: at each session.updated event that carries a title; and session.db's title when
//!   the title of session/create or session/fork did not reach it (title_lost);
//! - end: `last_seq` when the runner ends, when it moved since the last write; the end is no
//!   activity, so `last_active` stays.
//! Times are Unix milliseconds. Both columns only move forward.
//!
//! The list holds `user` rows only, and no side session (/btw `b_`, oracle `o_`). Its pages
//! go back in time: `next` is the cursor of the last row of a page, `<last_active>:<id>`, and
//! `before` takes it back.

const std = @import("std");
const assert = std.debug.assert;
const sqlite = @import("../store/sqlite.zig");
const store = @import("../store/store.zig");
const paths = @import("../platform/paths.zig");
const ids = @import("../wire/ids.zig");
const Backend = @import("../runner/claude.zig").Backend;
const Executor = @import("../workers/prep.zig").Executor;

pub const Db = sqlite.Db;
pub const Error = sqlite.Error || error{OutOfMemory};

/// The `kind` values of the table's CHECK.
pub const Kind = enum { user, run };

/// The rows of a page when the request names no limit.
pub const LIMIT_DEFAULT: u32 = 50;
/// The most rows of one page; a larger limit gets this many.
pub const LIMIT_MAX: u32 = 200;
/// The longest cursor: 20 digits, the colon and an id.
pub const CURSOR_BYTES_MAX: u32 = 20 + 1 + ID_BYTES_MAX;
/// The longest session id a cursor holds and a list returns: the host's longest id.
pub const ID_BYTES_MAX = ids.SESSION_ID_BYTES_MAX;

/// A new row. `parent` empty: no parent. `backend` null: the parent's, else `ymir`. `title`
/// null: the parent's, else empty.
pub const New = struct {
    id: []const u8,
    kind: Kind = .user,
    parent: []const u8 = "",
    backend: ?Backend = null,
    title: ?[]const u8 = null,
    at_ms: i64,
};

/// Adds the row of a new session; a row with its id stays as it is.
pub fn add(db: Db, row: New) Error!void {
    assert(row.id.len > 0);
    var statement = try db.prepare(
        \\INSERT OR IGNORE INTO session (id, kind, title, parent, backend, created, last_active)
        \\ VALUES (?1, ?2, COALESCE(?6, (SELECT title FROM session WHERE id = ?3), ''), ?3,
        \\ COALESCE(?4, (SELECT backend FROM session WHERE id = ?3), 'ymir'), ?5, ?5)
    );
    defer statement.finalize();
    try statement.bind_text(1, row.id);
    try statement.bind_text(2, @tagName(row.kind));
    try statement.bind_text(3, row.parent);
    if (row.backend) |backend|
        try statement.bind_text(4, @tagName(backend))
    else
        try statement.bind_null(4);
    try statement.bind_int(5, row.at_ms);
    if (row.title) |title| try statement.bind_text(6, title) else try statement.bind_null(6);
    _ = try statement.step();
}

const SideLastError = paths.Error || std.Io.Dir.OpenError ||
    std.Io.Dir.Iterator.Error || error{TooManySessions};

/// Read the session files, not the list index: a fork can exist without an index row.
pub fn side_last(
    gpa: std.mem.Allocator,
    io: std.Io,
    root: []const u8,
    buffer: *[ID_BYTES_MAX]u8,
    parent: []const u8,
    side: Side,
) SideLastError!?[]const u8 {
    assert(parent.len > 0);
    const state = try paths.project_file(gpa, .native, root, .state);
    defer gpa.free(state);
    const folder_path = try paths.join(gpa, .native, &.{ state, "sessions" });
    defer gpa.free(folder_path);
    var folder = std.Io.Dir.cwd().openDir(
        io,
        folder_path,
        .{ .iterate = true },
    ) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => |other| return other,
    };
    defer folder.close(io);
    var iterator = folder.iterate();
    var best: ?[]const u8 = null;
    var newest: i64 = 0;
    for (0..BACKFILL_MAX + 1) |i| {
        const entry = try iterator.next(io) orelse return best;
        if (i == BACKFILL_MAX) return error.TooManySessions;
        if (entry.kind != .directory or !ids.valid_session_id(entry.name)) continue;
        if (!std.mem.startsWith(u8, entry.name, side.prefix())) continue;
        const path = try session_module.db_path(gpa, root, entry.name);
        defer gpa.free(path);
        const at = (side_created(path, entry.name, parent) catch continue) orelse continue;
        if (best) |id| {
            if (at < newest) continue;
            // Equal timestamps: the greater id wins regardless of directory order.
            if (at == newest and !std.mem.lessThan(u8, id, entry.name)) continue;
        }
        newest = at;
        @memcpy(buffer[0..entry.name.len], entry.name);
        best = buffer[0..entry.name.len];
    }
    unreachable;
}

fn side_created(path: [:0]const u8, id: []const u8, parent: []const u8) store.OpenError!?i64 {
    var refusal: store.Refusal = .{};
    var db = try store.open(.session, path, .read_only, &refusal);
    defer db.close();
    var meta = try db.prepare("SELECT created FROM meta WHERE k = 0 AND id = ?1 AND parent = ?2");
    defer meta.finalize();
    try meta.bind_text(1, id);
    try meta.bind_text(2, parent);
    return if (try meta.step()) meta.column_int(0) else null;
}

/// Moves `last_seq` and, with `at_ms`, `last_active` forward; an older value changes nothing.
pub fn touch(db: Db, id: []const u8, last_seq: i64, at_ms: ?i64) Error!void {
    var statement = try db.prepare(
        \\UPDATE session SET last_seq = MAX(last_seq, ?2), last_active = MAX(last_active, COALESCE(?3, 0))
        \\ WHERE id = ?1
    );
    defer statement.finalize();
    try statement.bind_text(1, id);
    try statement.bind_int(2, last_seq);
    if (at_ms) |at| try statement.bind_int(3, at) else try statement.bind_null(3);
    _ = try statement.step();
}

pub fn set_title(db: Db, id: []const u8, title: []const u8) Error!void {
    var statement = try db.prepare("UPDATE session SET title = ?2 WHERE id = ?1");
    defer statement.finalize();
    try statement.bind_text(1, id);
    try statement.bind_text(2, title);
    _ = try statement.step();
}

/// Where a page starts: the rows older than this one.
pub const Cursor = struct {
    last_active: i64,
    id: []const u8,

    /// `<last_active>:<id>`; null: not a cursor of `format`.
    pub fn parse(text: []const u8) ?Cursor {
        if (text.len > CURSOR_BYTES_MAX) return null;
        const time_text, const id = std.mem.cutScalar(u8, text, ':') orelse return null;
        if (time_text.len == 0 or id.len == 0) return null;
        for (time_text) |byte| {
            if (byte < '0' or byte > '9') return null;
        }
        const last_active = std.fmt.parseInt(i64, time_text, 10) catch |err| switch (err) {
            error.Overflow => return null,
            error.InvalidCharacter => unreachable,
        };
        if (id.len > ID_BYTES_MAX) return null;
        return .{ .last_active = last_active, .id = id };
    }

    pub fn format(cursor: Cursor, buffer: *[CURSOR_BYTES_MAX]u8) []const u8 {
        assert(cursor.id.len <= ID_BYTES_MAX);
        assert(cursor.last_active >= 0);
        return std.mem.print(
            buffer,
            "{d}:{s}",
            .{ cursor.last_active, cursor.id },
        ) catch unreachable;
    }
};

/// One listed row; the strings live in the caller's arena.
pub const Listed = struct {
    id: []const u8,
    title: []const u8,
    parent: []const u8,
    last_active: i64,
};

pub const Page = struct {
    rows: []const Listed,
    /// Older rows follow the last one.
    more: bool,
};

/// The listed rows before `before` (all when null), newest first, at most `limit`.
pub fn list(db: Db, arena: std.mem.Allocator, before: ?Cursor, limit: u32) Error!Page {
    assert(limit >= 1);
    assert(limit <= LIMIT_MAX);
    // A row that no cursor can name (a negative time, a longer id) is not listed.
    var statement = try db.prepare(std.fmt.comptimePrint(
        \\SELECT id, title, parent, last_active FROM session
        \\ WHERE kind = 'user' AND substr(id, 1, 2) NOT IN ('b_', 'o_') AND length(id) <= {d} AND last_active >= 0
        \\ AND (?1 IS NULL OR last_active < ?1 OR (last_active = ?1 AND id < ?2))
        \\ ORDER BY last_active DESC, id DESC LIMIT ?3
    , .{ID_BYTES_MAX}));
    defer statement.finalize();
    if (before) |cursor| {
        try statement.bind_int(1, cursor.last_active);
        try statement.bind_text(2, cursor.id);
    } else {
        try statement.bind_null(1);
        try statement.bind_text(2, "");
    }
    // One row past the page says whether another page follows.
    try statement.bind_int(3, limit + 1);
    var rows: std.ArrayList(Listed) = try .initCapacity(arena, limit);
    var more = false;
    var count: u32 = 0;
    while (count <= limit) : (count += 1) {
        if (!try statement.step()) break;
        if (count == limit) {
            more = true;
            break;
        }
        rows.appendAssumeCapacity(.{
            .id = try arena.dupe(u8, statement.column_text(0)),
            .title = try arena.dupe(u8, statement.column_text(1)),
            .parent = try arena.dupe(u8, statement.column_text(2)),
            .last_active = statement.column_int(3),
        });
    }
    return .{ .rows = rows.items, .more = more };
}

/// The most session folders that one backfill reads.
pub const BACKFILL_MAX: u32 = 4096;

pub const BackfillError = Error || store.OpenError || paths.Error;

/// Adds a row for each session folder of `root` that has none: the sessions made before the
/// host wrote rows, or by a server that writes none. The row comes from the folder's
/// session.db: `meta` (created, title, parent) and its last event (seq and time). At most
/// BACKFILL_MAX folders; a folder that does not read is skipped. Each row is written at once,
/// so a list on another connection sees the rows written so far. `stop` set: it ends before
/// the next folder. Returns the rows added.
pub fn backfill(
    gpa: std.mem.Allocator,
    io: std.Io,
    db: Db,
    root: []const u8,
    stop: *const std.atomic.Value(bool),
) u32 {
    const state = paths.project_file(gpa, .native, root, .state) catch return 0;
    defer gpa.free(state);
    const folder_path = paths.join(gpa, .native, &.{ state, "sessions" }) catch return 0;
    defer gpa.free(folder_path);
    var folder = std.Io.Dir.cwd().openDir(io, folder_path, .{ .iterate = true }) catch return 0;
    defer folder.close(io);
    var iterator = folder.iterate();
    var added: u32 = 0;
    var count: u32 = 0;
    while (count < BACKFILL_MAX) : (count += 1) {
        if (stop.load(.acquire)) return added;
        const entry = (iterator.next(io) catch return added) orelse return added;
        if (entry.kind != .directory) continue;
        if (!std.mem.startsWith(u8, entry.name, "s_") or entry.name.len > ID_BYTES_MAX) continue;
        const done = backfill_one(gpa, db, folder_path, entry.name) catch |err| {
            std.log.warn("host: the session row of {s} was not filled: {t}", .{ entry.name, err });
            continue;
        };
        if (done) added += 1;
    }
    return added;
}

/// The row of session folder `id`; false when it has a row, or no session.db yet.
fn backfill_one(
    gpa: std.mem.Allocator,
    db: Db,
    folder: []const u8,
    id: []const u8,
) BackfillError!bool {
    {
        var statement = try db.prepare("SELECT 1 FROM session WHERE id = ?1");
        defer statement.finalize();
        try statement.bind_text(1, id);
        if (try statement.step()) return false;
    }
    const path = try paths.join(gpa, .native, &.{ folder, id, "session.db" });
    defer gpa.free(path);
    const path_z = try gpa.dupeSentinel(u8, path, 0);
    defer gpa.free(path_z);
    var refusal: store.Refusal = undefined;
    var session_db = store.open(.session, path_z, .read_only, &refusal) catch |err| switch (err) {
        error.CantOpen => return false,
        else => |other| return other,
    };
    defer session_db.close();
    // The last event by its key: no scan of the events.
    var meta = try session_db.prepare(
        \\SELECT created, title, parent, COALESCE(MAX(seq), 0), COALESCE(MAX(at), 0) FROM meta
        \\ LEFT JOIN (SELECT seq, at FROM event ORDER BY seq DESC LIMIT 1) WHERE k = 0
    );
    defer meta.finalize();
    if (!try meta.step()) return false;
    const created_ms = meta.column_int(0);
    var insert = try db.prepare(
        \\INSERT OR IGNORE INTO session (id, kind, title, parent, created, last_seq, last_active)
        \\ VALUES (?1, 'user', ?2, ?3, ?4, ?5, ?6)
    );
    defer insert.finalize();
    try insert.bind_text(1, id);
    try insert.bind_text(2, meta.column_text(1));
    try insert.bind_text(3, meta.column_text(2));
    try insert.bind_int(4, created_ms);
    try insert.bind_int(5, meta.column_int(3));
    try insert.bind_int(6, @max(created_ms, meta.column_int(4)));
    _ = try insert.step();
    return true;
}

/// The longest project root a backfill job holds.
pub const BACKFILL_ROOT_MAX = 4096;

/// The backfill of one project, as a job on the host's pool. It opens its own project.db
/// connection: the loop's connection stays on the loop thread. While it runs, project/sessions
/// lists the rows written so far, with no mark; a later request sees the rest. One job per
/// project at once.
pub const BackfillJob = struct {
    state: enum { idle, running, done } = .idle,
    gpa: std.mem.Allocator = undefined,
    io: std.Io = undefined,
    root_buffer: [BACKFILL_ROOT_MAX]u8 = undefined,
    root_len: u32 = 0,
    /// Set on the loop thread at the host's stop: the job ends before its next folder.
    stop: std.atomic.Value(bool) = .init(false),
    /// The rows added; read after the token came back.
    added: u32 = 0,

    /// Submits the backfill of `root` on the loop thread. False: it did not start (a root
    /// over BACKFILL_ROOT_MAX, a full or stopping executor).
    pub fn begin(
        job: *BackfillJob,
        gpa: std.mem.Allocator,
        io: std.Io,
        executor: Executor,
        root: []const u8,
        token: host.Token,
    ) bool {
        assert(job.state != .running);
        if (root.len > BACKFILL_ROOT_MAX) return false;
        job.* = .{ .state = .running, .gpa = gpa, .io = io, .root_len = @intCast(root.len) };
        @memcpy(job.root_buffer[0..root.len], root);
        const submitted = executor.submit(.{ .run = backfill_run, .context = job, .token = token });
        submitted catch |err| switch (err) {
            error.QueueFull, error.Stopping => {
                job.state = .idle;
                return false;
            },
        };
        return true;
    }

    /// On the loop thread, after the executor gave the token back.
    pub fn finish(job: *BackfillJob) void {
        assert(job.state == .running);
        job.state = .done;
    }

    fn root_path(job: *const BackfillJob) []const u8 {
        return job.root_buffer[0..job.root_len];
    }
};

/// Runs on the executor's thread: touches only its job, its own connection and the files.
fn backfill_run(context: *anyopaque) void {
    const job: *BackfillJob = @ptrCast(@alignCast(context));
    job.added = 0;
    var db = backfill_open(job.gpa, job.root_path()) catch |err| {
        const text = "host: the session rows were not filled: project.db did not open: {t}";
        std.log.warn(text, .{err});
        return;
    };
    defer db.close();
    job.added = backfill(job.gpa, job.io, db, job.root_path(), &job.stop);
}

const BackfillOpenError = paths.Error || store.OpenError || error{OutOfMemory};

fn backfill_open(gpa: std.mem.Allocator, root: []const u8) BackfillOpenError!Db {
    const path = try paths.project_file(gpa, .native, root, .project_db);
    defer gpa.free(path);
    const path_z = try gpa.dupeSentinel(u8, path, 0);
    defer gpa.free(path_z);
    var refusal: store.Refusal = undefined;
    return store.open(.project, path_z, .read_write, &refusal);
}

// ---- the host side ---------------------------------------------------------------------
// The host's loop thread writes and reads the rows on the project's open project.db, the
// workers' connection. A failed write leaves the row as it was and logs: the list then shows
// older facts, nothing breaks.

const host = @import("host.zig");
const Host = host.Host;
const Ref = host.Ref;
const Member = host.Member;
const members_module = host.members_module;
const runners = @import("runners.zig");
const protocol = @import("../wire/protocol.zig");
const codec = @import("../wire/codec.zig");
const session_module = @import("../session/session.zig");
const Side = @import("work.zig").Side;

comptime {
    assert(ID_BYTES_MAX == host.SESSION_ID_MAX);
}

/// The project.db of project `index` while its workers are open; null: missing or closed.
fn project_db(h: *Host, index: u32) ?Db {
    if (index >= h.workers.len) return null;
    const project = &h.workers[index];
    if (!project.open) return null;
    return project.db;
}

/// The row of a session that the host made in project `index`.
pub fn created(h: *Host, index: u32, row: New) void {
    const db = project_db(h, index) orelse return;
    add(db, row) catch |err| std.log.warn(
        "host: the session row of {s} was not written: {t}",
        .{ row.id, err },
    );
}

/// An event of runner `slot`, after its seq counted: activity at a turn's start and end, the
/// title at session.updated. Other events write nothing.
pub fn on_event(h: *Host, slot: u32, kind: protocol.EventType, line: []const u8) void {
    const entry = &h.runners[slot];
    switch (kind) {
        .@"turn.started", .@"turn.completed" => {
            entry.turn_open = kind == .@"turn.started";
            const db = project_db(h, entry.project) orelse return;
            touch(db, entry.session, entry.observed, h.now_ms()) catch |err| {
                std.log.warn(
                    "host: the activity of {s} was not written: {t}",
                    .{ entry.session, err },
                );
                return;
            };
            entry.indexed_seq = entry.observed;
        },
        .@"session.updated" => {
            const title = event_title(h, line) orelse return;
            entry.title_pending = false;
            const db = project_db(h, entry.project) orelse return;
            set_title(db, entry.session, title) catch |err|
                std.log.warn(
                    "host: the title of {s} was not written: {t}",
                    .{ entry.session, err },
                );
        },
        else => {},
    }
}

/// The end of runner `slot`: its last seq, when it moved since the last write.
pub fn on_end(h: *Host, slot: u32) void {
    const entry = &h.runners[slot];
    if (entry.title_pending) title_lost(h, slot);
    if (entry.observed <= entry.indexed_seq) return;
    const db = project_db(h, entry.project) orelse return;
    touch(db, entry.session, entry.observed, null) catch |err| {
        std.log.warn("host: the last seq of {s} was not written: {t}", .{ entry.session, err });
        return;
    };
    entry.indexed_seq = entry.observed;
}

/// The title of session/create or session/fork did not reach session.db through runner
/// `slot`: it did not go out, or the runner ended before its session.updated came. The row
/// takes session.db's title (none when the runner made no session.db), so the list and a
/// snapshot show the same title.
pub fn title_lost(h: *Host, slot: u32) void {
    const entry = &h.runners[slot];
    entry.title_pending = false;
    const db = project_db(h, entry.project) orelse return;
    title_from_store(h.gpa, db, h.projects.items[entry.project].root, entry.session) catch |err|
        std.log.warn("host: the title of {s} was not checked: {t}", .{ entry.session, err });
}

fn title_from_store(
    gpa: std.mem.Allocator,
    db: Db,
    root: []const u8,
    id: []const u8,
) BackfillError!void {
    const path = try session_module.db_path(gpa, root, id);
    defer gpa.free(path);
    var refusal: store.Refusal = undefined;
    var session_db = store.open(.session, path, .read_only, &refusal) catch |err| switch (err) {
        error.CantOpen => return set_title(db, id, ""),
        else => |other| return other,
    };
    defer session_db.close();
    var meta = try session_db.prepare("SELECT title FROM meta WHERE k = 0");
    defer meta.finalize();
    const title = if (try meta.step()) meta.column_text(0) else "";
    try set_title(db, id, title);
}

/// data.title of an event line; null when the event has none.
fn event_title(h: *Host, line: []const u8) ?[]const u8 {
    var list_buffer: [host.MEMBERS_MAX]Member = undefined;
    const message = members_module.members(line, &list_buffer) catch return null;
    var params_buffer: [host.MEMBERS_MAX]Member = undefined;
    const params = host.object_members(message, "params", &params_buffer);
    var data_buffer: [host.MEMBERS_MAX]Member = undefined;
    const data = host.object_members(params, "data", &data_buffer);
    return host.string_member(h, data, "title");
}

/// `running` while a turn of the session's live runner is open, else `idle`.
fn status_of(h: *Host, session: []const u8) protocol.SessionStatus {
    const slot = runners.runner_of(h, session) orelse return .idle;
    return if (h.runners[slot].turn_open) .running else .idle;
}

/// project/sessions {project, limit?, before?}: a page of the project's sessions, newest
/// activity first. `known`: the project the client named with `root`.
pub fn serve(h: *Host, ref: Ref, id: []const u8, params: []const Member, known: ?u32) void {
    const want = host.string_member(h, params, "project") orelse "";
    const index: u32 = known orelse for (h.projects.items, 0..) |entry, position| {
        if (std.mem.eql(u8, entry.id, want)) break @intCast(position);
    } else {
        host.reply_error(h, ref, id, .not_found, "no such project");
        return;
    };
    var limit = LIMIT_DEFAULT;
    if (members_module.find(params, "limit")) |member| {
        if (member.kind != .null) {
            const wanted = host.int_member(params, "limit") orelse 0;
            if (wanted < 1) {
                host.reply_error(h, ref, id, .invalid_params, "limit: an integer of at least 1");
                return;
            }
            limit = @intCast(@min(wanted, LIMIT_MAX));
        }
    }
    var before: ?Cursor = null;
    if (members_module.find(params, "before")) |member| {
        if (member.kind != .null) {
            const text = host.string_member(h, params, "before") orelse "";
            before = Cursor.parse(text);
            const valid = if (before) |cursor| host.valid_session_id(cursor.id) else false;
            if (!valid) {
                host.reply_error(h, ref, id, .invalid_params, "before: the next cursor of a page");
                return;
            }
        }
    }
    const arena = h.arena.allocator();
    // No project.db yet: the project has no session yet.
    const value = if (project_db(h, index)) |db|
        page_json(h, arena, db, before, limit)
    else
        page_json_of(arena, .{});
    const json = value catch |err| {
        std.log.warn("host: the session index was not read: {t}", .{err});
        host.reply_error(h, ref, id, .internal, "the session index was not read");
        return;
    };
    host.reply_raw(h, ref, id, .result, json);
}

fn page_json(
    h: *Host,
    arena: std.mem.Allocator,
    db: Db,
    before: ?Cursor,
    limit: u32,
) (Error || codec.EncodeError)![]const u8 {
    const page = try list(db, arena, before, limit);
    const summaries = try arena.alloc(protocol.SessionSummary, page.rows.len);
    for (page.rows, summaries) |row, *summary| {
        const time = try arena.create([24]u8);
        summary.* = .{
            .id = row.id,
            .title = row.title,
            .parent = if (row.parent.len > 0) .{ .session = row.parent, .item = "" } else null,
            .last_active = session_module.rfc3339_ms(time, row.last_active),
            .status = status_of(h, row.id),
        };
    }
    var next: ?[]const u8 = null;
    if (page.more) {
        const last = page.rows[page.rows.len - 1];
        const buffer = try arena.create([CURSOR_BYTES_MAX]u8);
        next = (Cursor{ .last_active = last.last_active, .id = last.id }).format(buffer);
    }
    return page_json_of(arena, .{ .sessions = summaries, .next = next });
}

fn page_json_of(
    arena: std.mem.Allocator,
    result: protocol.ProjectSessionsResult,
) (Error || codec.EncodeError)![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    codec.encode(&out.writer, result) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        else => |other| return other,
    };
    return out.written();
}

const testing = std.testing;

fn open_test_db(tmp: *testing.TmpDir, buffer: *[std.fs.max_path_bytes]u8) !Db {
    const io = testing.io;
    const length = try tmp.dir.realPathFile(io, ".", buffer);
    const path = try std.mem.printSentinel(
        buffer[length..],
        "{s}/project.db",
        .{buffer[0..length]},
        0,
    );
    var refusal: store.Refusal = undefined;
    return store.open(.project, path, .read_write, &refusal);
}

test "session index: the side of an id" {
    try testing.expectEqual(Side.btw, Side.of_id("b_side"));
    try testing.expectEqual(Side.oracle, Side.of_id("o_or"));
    try testing.expectEqual(Side.fork, Side.of_id("s_parent"));
}

test "session index: rows newest first in pages; side and run rows are not listed" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var db = try open_test_db(&tmp, &path_buffer);
    defer db.close();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try add(db, .{ .id = "s_a", .at_ms = 100 });
    try add(db, .{ .id = "s_b", .at_ms = 300 });
    try add(db, .{ .id = "s_c", .at_ms = 300 });
    try add(db, .{ .id = "s_d", .at_ms = 200 });
    try add(db, .{ .id = "b_x", .parent = "s_a", .at_ms = 400 });
    try add(db, .{ .id = "o_x", .parent = "s_a", .at_ms = 400 });
    try add(db, .{ .id = "r_x", .kind = .run, .at_ms = 400 });

    // Newest first; the same time goes by id, greatest first.
    const first = try list(db, arena, null, 2);
    try testing.expectEqual(2, first.rows.len);
    try testing.expectEqualStrings("s_c", first.rows[0].id);
    try testing.expectEqualStrings("s_b", first.rows[1].id);
    try testing.expect(first.more);

    var cursor_buffer: [CURSOR_BYTES_MAX]u8 = undefined;
    const next = (Cursor{
        .last_active = first.rows[1].last_active,
        .id = first.rows[1].id,
    }).format(&cursor_buffer);
    try testing.expectEqualStrings("300:s_b", next);
    const second = try list(db, arena, Cursor.parse(next).?, 2);
    try testing.expectEqual(2, second.rows.len);
    try testing.expectEqualStrings("s_d", second.rows[0].id);
    try testing.expectEqualStrings("s_a", second.rows[1].id);
    // The last page: no row follows.
    try testing.expect(!second.more);
    const empty = try list(db, arena, Cursor.parse("100:s_a").?, 2);
    try testing.expectEqual(0, empty.rows.len);
    try testing.expect(!empty.more);
}

test "session index: activity moves forward only; a fork takes its parent's title and backend" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var db = try open_test_db(&tmp, &path_buffer);
    defer db.close();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try add(db, .{ .id = "s_p", .backend = .@"claude-code", .at_ms = 100 });
    try set_title(db, "s_p", "plan");
    try add(db, .{ .id = "s_f", .parent = "s_p", .at_ms = 150 });
    // A second add keeps the row.
    try add(db, .{ .id = "s_p", .at_ms = 999 });
    try touch(db, "s_p", 7, 500);
    try touch(db, "s_p", 3, 200);
    // The end: last_seq only.
    try touch(db, "s_p", 9, null);

    var statement = try db.prepare("SELECT id, kind, title, parent, backend, created, last_seq, " ++
        "last_active FROM session ORDER BY id");
    defer statement.finalize();
    try testing.expect(try statement.step());
    try testing.expectEqualStrings("s_f", statement.column_text(0));
    try testing.expectEqualStrings("user", statement.column_text(1));
    try testing.expectEqualStrings("plan", statement.column_text(2));
    try testing.expectEqualStrings("s_p", statement.column_text(3));
    try testing.expectEqualStrings("claude-code", statement.column_text(4));
    try testing.expectEqual(150, statement.column_int(5));
    try testing.expectEqual(0, statement.column_int(6));
    try testing.expectEqual(150, statement.column_int(7));
    try testing.expect(try statement.step());
    try testing.expectEqualStrings("s_p", statement.column_text(0));
    try testing.expectEqualStrings("", statement.column_text(3));
    try testing.expectEqualStrings("claude-code", statement.column_text(4));
    try testing.expectEqual(100, statement.column_int(5));
    try testing.expectEqual(9, statement.column_int(6));
    try testing.expectEqual(500, statement.column_int(7));
    try testing.expect(!try statement.step());

    const page = try list(db, arena, null, LIMIT_MAX);
    try testing.expectEqualStrings("s_p", page.rows[0].id);
    try testing.expectEqualStrings("plan", page.rows[0].title);
}

test "session index: a backfill adds the rows of older session folders once" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = path_buffer[0..try tmp.dir.realPathFile(io, ".", &path_buffer)];
    var db_path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_file = "{s}/.ymir/local/project.db";
    const db_path = try std.mem.printSentinel(&db_path_buffer, db_file, .{root}, 0);
    // Folders: two older sessions, one with a row, a side session and one with no session.db.
    const Folder = struct { id: []const u8, sql: [:0]const u8 };
    const folders = [_]Folder{
        .{
            .id = "s_old",
            .sql = "INSERT INTO meta (k, id, created, title) VALUES (0, 's_old', 100, 'old');" ++
                "INSERT INTO event (seq, type, at, data) VALUES " ++
                "(1, 'turn.started', 150, '{}'), (2, 'turn.completed', 250, '{}')",
        },
        .{
            .id = "s_fork",
            .sql = "INSERT INTO meta (k, id, parent, created) VALUES (0, 's_fork', 's_old', 300)",
        },
        .{
            .id = "s_kept",
            .sql = "INSERT INTO meta (k, id, created, title) VALUES (0, 's_kept', 50, 'other')",
        },
        .{ .id = "b_side", .sql = "INSERT INTO meta (k, id, created) VALUES (0, 'b_side', 400)" },
    };
    for (folders) |folder| {
        var session_path_buffer: [std.fs.max_path_bytes]u8 = undefined;
        try tmp.dir.createDirPath(
            io,
            try std.mem.print(&session_path_buffer, ".ymir/local/sessions/{s}", .{folder.id}),
        );
        const session_path = try std.mem.printSentinel(
            &session_path_buffer,
            "{s}/.ymir/local/sessions/{s}/session.db",
            .{ root, folder.id },
            0,
        );
        var refusal: store.Refusal = undefined;
        var session_db = try store.open(.session, session_path, .read_write, &refusal);
        defer session_db.close();
        try session_db.exec(folder.sql);
    }
    try tmp.dir.createDirPath(io, ".ymir/local/sessions/s_new");
    var refusal: store.Refusal = undefined;
    var db = try store.open(.project, db_path, .read_write, &refusal);
    defer db.close();
    try add(db, .{ .id = "s_kept", .at_ms = 999 });
    try set_title(db, "s_kept", "kept");

    var stop: std.atomic.Value(bool) = .init(false);
    try testing.expectEqual(2, backfill(gpa, io, db, root, &stop));
    // A second backfill finds a row for each session.
    try testing.expectEqual(0, backfill(gpa, io, db, root, &stop));

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const page = try list(db, arena_state.allocator(), null, LIMIT_MAX);
    try testing.expectEqual(3, page.rows.len);
    try testing.expectEqualStrings("s_kept", page.rows[0].id);
    try testing.expectEqualStrings("kept", page.rows[0].title);
    try testing.expectEqual(999, page.rows[0].last_active);
    // No event: the last activity is the creation.
    try testing.expectEqualStrings("s_fork", page.rows[1].id);
    try testing.expectEqualStrings("s_old", page.rows[1].parent);
    try testing.expectEqual(300, page.rows[1].last_active);
    // The last activity is the time of the last event.
    try testing.expectEqualStrings("s_old", page.rows[2].id);
    try testing.expectEqualStrings("old", page.rows[2].title);
    try testing.expectEqual(250, page.rows[2].last_active);
    var statement = try db.prepare("SELECT last_seq, created FROM session WHERE id = 's_old'");
    defer statement.finalize();
    try testing.expect(try statement.step());
    try testing.expectEqual(2, statement.column_int(0));
    try testing.expectEqual(100, statement.column_int(1));
}

/// An executor that holds its one job until the test runs it.
const HoldExecutor = struct {
    job: ?Pool.Job = null,

    fn executor(hold: *HoldExecutor) Executor {
        return .{ .context = hold, .submit_fn = submit };
    }

    fn submit(context: *anyopaque, job: Pool.Job) error{ QueueFull, Stopping }!void {
        const hold: *HoldExecutor = @ptrCast(@alignCast(context));
        if (hold.job != null) return error.QueueFull;
        hold.job = job;
    }

    fn run(job: Pool.Job) void {
        job.run(job.context);
    }
};

const Pool = @import("../loop/pool.zig");

/// `count` older session folders `s_b<n>` under `root` and the project.db of `root`.
fn backfill_fixture(io: std.Io, tmp: *testing.TmpDir, root: []const u8, count: u32) !Db {
    for (0..count) |n| {
        var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const folder = try std.mem.print(&path_buffer, ".ymir/local/sessions/s_b{d}", .{n});
        try tmp.dir.createDirPath(io, folder);
        const session_file = "{s}/.ymir/local/sessions/s_b{d}/session.db";
        const session_path = try std.mem.printSentinel(&path_buffer, session_file, .{ root, n }, 0);
        var refusal: store.Refusal = undefined;
        var session_db = try store.open(.session, session_path, .read_write, &refusal);
        defer session_db.close();
        var sql_buffer: [128]u8 = undefined;
        const insert = "INSERT INTO meta (k, id, created) VALUES (0, 's_b{d}', {d})";
        try session_db.exec(try std.mem.printSentinel(&sql_buffer, insert, .{ n, 100 + n }, 0));
    }
    var db_path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_file = "{s}/.ymir/local/project.db";
    const db_path = try std.mem.printSentinel(&db_path_buffer, db_file, .{root}, 0);
    var refusal: store.Refusal = undefined;
    return store.open(.project, db_path, .read_write, &refusal);
}

test "session index: the backfill job runs off the loop on its own connection; the list has the rows written so far" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = path_buffer[0..try tmp.dir.realPathFile(io, ".", &path_buffer)];
    const folders = 40;
    var db = try backfill_fixture(io, &tmp, root, folders);
    defer db.close();
    try add(db, .{ .id = "s_kept", .at_ms = 999 });
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();

    var hold: HoldExecutor = .{};
    var job: BackfillJob = .{};
    try testing.expect(job.begin(gpa, io, hold.executor(), root, 7));
    try testing.expectEqual(7, hold.job.?.token);
    // The begin read no folder: the list has the rows that are ready.
    try testing.expectEqual(1, (try list(db, arena_state.allocator(), null, LIMIT_MAX)).rows.len);
    // The job runs on its own thread; the loop's connection lists meanwhile, and each list
    // reads (no lock error) at least the rows of the last one.
    const thread = try std.Thread.spawn(.{}, HoldExecutor.run, .{hold.job.?});
    var joined = false;
    defer if (!joined) thread.join();
    var seen: usize = 1;
    var rounds: u32 = 0;
    while (rounds < 5_000 and seen < folders + 1) : (rounds += 1) {
        _ = arena_state.reset(.retain_capacity);
        const rows = (try list(db, arena_state.allocator(), null, LIMIT_MAX)).rows.len;
        try testing.expect(rows >= seen);
        seen = rows;
        try io.sleep(.fromMilliseconds(1), .awake);
    }
    thread.join();
    joined = true;
    job.finish();
    try testing.expectEqual(folders, job.added);
    _ = arena_state.reset(.retain_capacity);
    const all = try list(db, arena_state.allocator(), null, LIMIT_MAX);
    try testing.expectEqual(folders + 1, all.rows.len);
}

test "session index: a stopped backfill job ends before its next folder" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = path_buffer[0..try tmp.dir.realPathFile(io, ".", &path_buffer)];
    var db = try backfill_fixture(io, &tmp, root, 3);
    defer db.close();
    var hold: HoldExecutor = .{};
    var job: BackfillJob = .{};
    try testing.expect(job.begin(gpa, io, hold.executor(), root, 7));
    // The host stops before the job runs.
    job.stop.store(true, .release);
    HoldExecutor.run(hold.job.?);
    job.finish();
    try testing.expectEqual(0, job.added);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    try testing.expectEqual(0, (try list(db, arena_state.allocator(), null, LIMIT_MAX)).rows.len);
    // A root that no job holds does not start.
    const long: [BACKFILL_ROOT_MAX + 1]u8 = @splat('a');
    try testing.expect(!job.begin(gpa, io, hold.executor(), &long, 8));
}

test "session index: a cursor is digits, a colon and an id" {
    const cursor = Cursor.parse("1700000000000:s_0123456789abcdef").?;
    try testing.expectEqual(1700000000000, cursor.last_active);
    try testing.expectEqualStrings("s_0123456789abcdef", cursor.id);
    for ([_][]const u8{
        "",
        ":",
        "12",
        "12:",
        ":s_a",
        "-1:s_a",
        "1x:s_a",
        "99999999999999999999:s_a",
    }) |text| {
        try testing.expect(Cursor.parse(text) == null);
    }
}
