//! The project session list combines the index of project.db with the sessions found on disk. A
//! session that has no index row is read from its own database, and the list adds its row.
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
/// The longest text of a search.
pub const QUERY_BYTES_MAX: u32 = 256;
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

const SideLastError = paths.Error || std.Io.Dir.OpenError || std.Io.Dir.Iterator.Error;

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
    while (try iterator.next(io)) |entry| {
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
    return best;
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
    created: i64 = 0,
    last_active: i64,
    last_seq: i64 = 0,
};

pub const Page = struct {
    rows: []const Listed,
    /// Older rows follow the last one.
    more: bool,
};

/// The listed rows before `before` (all when null), newest first, at most `limit`.
pub fn list(db: Db, arena: std.mem.Allocator, before: ?Cursor, limit: u32) Error!Page {
    return find(db, arena, "", before, limit);
}

/// `list`, only the rows whose title or id has `query` in it, in any ASCII case.
fn find(
    db: Db,
    arena: std.mem.Allocator,
    query: []const u8,
    before: ?Cursor,
    limit: u32,
) Error!Page {
    assert(limit >= 1);
    assert(limit <= LIMIT_MAX + 1);
    // A row that no cursor can name (a negative time, a longer id) is not listed.
    var statement = try db.prepare(std.fmt.comptimePrint(
        \\SELECT id, title, parent, created, last_active, last_seq FROM session
        \\ WHERE kind = 'user' AND substr(id, 1, 2) NOT IN ('b_', 'o_')
        \\ AND length(id) <= {d} AND last_active >= 0
        \\ AND (?1 IS NULL OR last_active < ?1 OR (last_active = ?1 AND id < ?2))
        \\ AND (?4 = '%' OR title LIKE ?4 ESCAPE '\' OR id LIKE ?4 ESCAPE '\')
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
    try statement.bind_text(4, try like_pattern(arena, query));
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
            .created = @max(0, statement.column_int(3)),
            .last_active = statement.column_int(4),
            .last_seq = @max(0, statement.column_int(5)),
        });
    }
    return .{ .rows = rows.items, .more = more };
}

/// `%query%` with the wildcards of `query` escaped; `%` for no query.
fn like_pattern(arena: std.mem.Allocator, query: []const u8) error{OutOfMemory}![]const u8 {
    if (query.len == 0) return "%";
    var pattern: std.ArrayList(u8) = try .initCapacity(arena, 2 * query.len + 2);
    pattern.appendAssumeCapacity('%');
    for (query) |byte| {
        if (byte == '%' or byte == '_' or byte == '\\') pattern.appendAssumeCapacity('\\');
        pattern.appendAssumeCapacity(byte);
    }
    pattern.appendAssumeCapacity('%');
    return pattern.items;
}

/// The user session `id` of the index.
fn row_of(db: Db, arena: std.mem.Allocator, id: []const u8) Error!?Listed {
    var statement = try db.prepare(
        \\SELECT title, parent, created, last_active, last_seq FROM session
        \\ WHERE id = ?1 AND kind = 'user' AND last_active >= 0
    );
    defer statement.finalize();
    try statement.bind_text(1, id);
    if (!try statement.step()) return null;
    return .{
        .id = try arena.dupe(u8, id),
        .title = try arena.dupe(u8, statement.column_text(0)),
        .parent = try arena.dupe(u8, statement.column_text(1)),
        .created = @max(0, statement.column_int(2)),
        .last_active = statement.column_int(3),
        .last_seq = @max(0, statement.column_int(4)),
    };
}

fn is_side(id: []const u8) bool {
    return std.mem.startsWith(u8, id, "b_") or std.mem.startsWith(u8, id, "o_");
}

fn has_id(rows: []const Listed, id: []const u8) bool {
    for (rows) |row| if (std.mem.eql(u8, row.id, id)) return true;
    return false;
}

const USER_TEXT_CHARS_MAX = 1024;
const TITLE_BYTES_MAX = 80;
const TitleError = Error || store.OpenError || paths.Error;
const ListError = TitleError || std.Io.Dir.OpenError || std.Io.Dir.Iterator.Error ||
    error{Canceled};
/// Set by the loop thread when nobody waits for the page: the walk then ends at the next session.
pub const Canceled = std.atomic.Value(bool);

/// Older sessions have no index row. Read their head and title, and add them to `project.db`
/// when it takes writes, so that the next call does not open their `session.db` again. The walk
/// has no limit: every session must be reachable. `query` empty: all sessions.
pub fn discover(
    io: std.Io,
    arena: std.mem.Allocator,
    root: []const u8,
    db: ?Db,
    query: []const u8,
    before: ?Cursor,
    limit: u32,
    canceled: ?*const Canceled,
) ListError!Page {
    // The scan is first: a session that it adds to the index is then in the page.
    var extra: std.ArrayList(Listed) = .empty;
    try scan_unindexed(io, arena, &extra, root, db, canceled);
    if (query.len > 0) {
        if (db) |index| try read_titles(arena, &extra, root, index, canceled);
    }
    const page = if (db) |index| try find(index, arena, query, before, limit + 1) else Page{
        .rows = &.{},
        .more = false,
    };
    var rows: std.ArrayList(Listed) = try .initCapacity(arena, page.rows.len);
    for (page.rows) |stored| {
        var row = stored;
        if (row.title.len == 0) {
            if (try read_head(arena, root, row.id)) |head| {
                row.title = head.title;
                if (db) |index| _ = keep_title(index, head);
            }
        }
        rows.appendAssumeCapacity(row);
    }
    for (extra.items) |row| {
        if (before) |cursor| {
            const at: Listed = .{
                .id = cursor.id,
                .title = "",
                .parent = "",
                .last_active = cursor.last_active,
            };
            if (!newer({}, at, row)) continue;
        }
        if (std.ascii.findIgnoreCase(row.title, query) == null and
            std.ascii.findIgnoreCase(row.id, query) == null) continue;
        if (has_id(page.rows, row.id)) continue;
        try rows.append(arena, row);
    }
    std.mem.sort(Listed, rows.items, {}, newer);
    return .{ .rows = rows.items[0..@min(limit, rows.items.len)], .more = rows.items.len > limit };
}

/// Adds the sessions on disk that have no row to the index; to `extra` when that fails.
fn scan_unindexed(
    io: std.Io,
    arena: std.mem.Allocator,
    extra: *std.ArrayList(Listed),
    root: []const u8,
    db: ?Db,
    canceled: ?*const Canceled,
) ListError!void {
    const state = try paths.project_file(arena, .native, root, .state);
    const folder_path = try paths.join(arena, .native, &.{ state, "sessions" });
    var folder = std.Io.Dir.cwd().openDir(io, folder_path, .{ .iterate = true }) catch |err|
        switch (err) {
            error.FileNotFound => return,
            else => |other| return other,
        };
    defer folder.close(io);
    var indexed = if (db) |index|
        try index.prepare("SELECT 1 FROM session WHERE id = ?1")
    else
        null;
    defer if (indexed) |*check| check.finalize();
    var iterator = folder.iterate();
    while (try iterator.next(io)) |entry| {
        try check_canceled(canceled);
        if (entry.kind != .directory or !ids.valid_session_id(entry.name)) continue;
        if (is_side(entry.name)) continue;
        if (indexed) |*check| {
            try check.bind_text(1, entry.name);
            const found = try check.step();
            check.reset();
            if (found) continue;
        }
        const row = (try read_head(arena, root, entry.name)) orelse continue;
        if (db) |index| {
            if (backfill(index, row)) continue;
        }
        try extra.append(arena, row);
    }
}

/// A search needs the title of each session. A row that has events and no title takes the
/// title of its session.db; `extra` gets the row when the index does not take it.
fn read_titles(
    arena: std.mem.Allocator,
    extra: *std.ArrayList(Listed),
    root: []const u8,
    db: Db,
    canceled: ?*const Canceled,
) ListError!void {
    var untitled: std.ArrayList([]const u8) = .empty;
    {
        var statement = try db.prepare(
            \\SELECT id FROM session WHERE kind = 'user' AND title = '' AND last_seq > 0
        );
        defer statement.finalize();
        while (try statement.step())
            try untitled.append(arena, try arena.dupe(u8, statement.column_text(0)));
    }
    for (untitled.items) |id| {
        try check_canceled(canceled);
        if (!ids.valid_session_id(id) or is_side(id)) continue;
        const head = (try read_head(arena, root, id)) orelse continue;
        if (head.title.len > 0 and !keep_title(db, head)) try extra.append(arena, head);
    }
}
fn check_canceled(canceled: ?*const Canceled) error{Canceled}!void {
    if (canceled) |flag| if (flag.load(.acquire)) return error.Canceled;
}

fn keep_title(db: Db, head: Listed) bool {
    if (head.title.len == 0) return false;
    set_title(db, head.id, head.title) catch |err| {
        if (err != error.ReadOnly)
            std.log.warn("host: the title of {s} was not persisted: {t}", .{ head.id, err });
        return false;
    };
    return true;
}

/// False when the index did not take the row.
fn backfill(db: Db, row: Listed) bool {
    write_row(db, row) catch |err| {
        if (err != error.ReadOnly)
            std.log.warn("host: the session row of {s} was not added: {t}", .{ row.id, err });
        return false;
    };
    return true;
}

fn write_row(db: Db, row: Listed) Error!void {
    var statement = try db.prepare(
        \\INSERT OR IGNORE INTO session
        \\ (id, kind, title, parent, backend, created, last_seq, last_active)
        \\ VALUES (?1, 'user', ?2, ?3, 'ymir', ?4, ?5, ?6)
    );
    defer statement.finalize();
    try statement.bind_text(1, row.id);
    try statement.bind_text(2, row.title);
    try statement.bind_text(3, row.parent);
    try statement.bind_int(4, row.created);
    try statement.bind_int(5, row.last_seq);
    try statement.bind_int(6, row.last_active);
    _ = try statement.step();
}

fn newer(_: void, left: Listed, right: Listed) bool {
    if (left.last_active != right.last_active) return left.last_active > right.last_active;
    return std.mem.lessThan(u8, right.id, left.id);
}

fn read_head(arena: std.mem.Allocator, root: []const u8, id: []const u8) TitleError!?Listed {
    const file = try session_module.db_path(arena, root, id);
    var refusal: store.Refusal = .{};
    var db = store.open(.session, file, .read_only, &refusal) catch |err| switch (err) {
        error.NoMemory => return error.OutOfMemory,
        else => return null,
    };
    defer db.close();
    return session_head(db, arena, id) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
}

fn session_head(db: Db, arena: std.mem.Allocator, id: []const u8) Error!?Listed {
    var meta = try db.prepare(
        \\SELECT title, parent, created, MAX(created, COALESCE(
        \\  (SELECT at FROM event ORDER BY seq DESC LIMIT 1), 0)),
        \\  COALESCE((SELECT seq FROM event ORDER BY seq DESC LIMIT 1), 0) FROM meta WHERE k = 0
    );
    defer meta.finalize();
    if (!try meta.step()) return null;
    const title = title_line(meta.column_text(0));
    return .{
        .id = try arena.dupe(u8, id),
        .title = if (title.len > 0) try arena.dupe(u8, title) else try first_user(db, arena),
        .parent = try arena.dupe(u8, meta.column_text(1)),
        .created = @max(0, meta.column_int(2)),
        .last_active = @max(0, meta.column_int(3)),
        .last_seq = @max(0, meta.column_int(4)),
    };
}

fn first_user(db: Db, arena: std.mem.Allocator) Error![]const u8 {
    var items = try db.prepare(
        \\SELECT substr(json_extract(data, '$.data.text'), 1, ?1) FROM item
        \\ WHERE kind = 'user_message' AND json_valid(data) ORDER BY seq LIMIT 8
    );
    defer items.finalize();
    try items.bind_int(1, USER_TEXT_CHARS_MAX);
    for (0..8) |_| {
        if (!try items.step()) break;
        const title = title_line(items.column_text(0));
        if (title.len > 0) return arena.dupe(u8, title);
    }
    return "";
}

fn title_line(text: []const u8) []const u8 {
    const line = std.mem.sliceTo(text, '\n');
    const trimmed = std.mem.trim(u8, line, " \t\r");
    var len = @min(trimmed.len, TITLE_BYTES_MAX);
    if (len < trimmed.len) {
        for (0..3) |_| {
            if (trimmed[len] & 0xc0 != 0x80) break;
            len -= 1;
        }
    }
    return trimmed[0..len];
}

// ---- the host side ---------------------------------------------------------------------
// The host's loop thread writes and reads the rows on the project's open project.db, the
// subagents' connection. A failed write leaves the row as it was and logs: the list then shows
// older facts, nothing breaks.

const host = @import("host.zig");
const Host = host.Host;
const Ref = host.Ref;
const Member = host.Member;
const members_module = host.members_module;
const runners = @import("runners.zig");
const inbox = @import("inbox.zig");
const subagent_db = @import("../subagent/db.zig");
const vcs_ops = @import("vcs_ops.zig");
const protocol = @import("../wire/protocol.zig");
const codec = @import("../wire/codec.zig");
const session_module = @import("../session/session.zig");
const Side = @import("work.zig").Side;

comptime {
    assert(ID_BYTES_MAX == host.SESSION_ID_MAX);
}

/// The project.db of project `index` while its subagents are open; null: missing or closed.
pub fn project_db(h: *Host, index: u32) ?Db {
    if (index >= h.subagents.len) return null;
    const project = &h.subagents[index];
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
/// title at session.updated; the runner's own count of held mail. Other events write nothing.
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
        .@"inbox.updated" => {
            const count = event_held_mail(line) orelse return;
            entry.held_mail = count;
            inbox.runner_told(h, entry.project, entry.session, count);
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
) TitleError!void {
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

/// data.count of an inbox.updated line; null when the event has none.
fn event_held_mail(line: []const u8) ?u32 {
    var list_buffer: [host.MEMBERS_MAX]Member = undefined;
    const message = members_module.members(line, &list_buffer) catch return null;
    var params_buffer: [host.MEMBERS_MAX]Member = undefined;
    const params = host.object_members(message, "params", &params_buffer);
    var data_buffer: [host.MEMBERS_MAX]Member = undefined;
    const data = host.object_members(params, "data", &data_buffer);
    return std.math.cast(u32, host.int_member(data, "count") orelse return null);
}

/// `running` while a turn of the session's live runner is open, else `idle`.
pub fn status_of(h: *Host, session: []const u8) protocol.SessionStatus {
    const slot = runners.runner_of(h, session) orelse return .idle;
    return if (h.runners[slot].turn_open) .running else .idle;
}

/// project/sessions and x-ymir/sessions/find: a page of the project's sessions, newest
/// activity first, read by a pool job. `known`: the project the client named with `root`.
pub fn serve(
    h: *Host,
    ref: Ref,
    id: []const u8,
    params: []const Member,
    raw: []const u8,
    known: ?u32,
    kind: enum { list, find },
) void {
    const want = host.string_member(h, params, "project") orelse "";
    const index = known orelse host.project_of_id(h, want) orelse {
        host.reply_error(h, ref, id, .not_found, "no such project");
        return;
    };
    // The text of the search; the parameters are checked by the job.
    const query = switch (kind) {
        .list => "",
        .find => host.string_member(h, params, "query") orelse "",
    };
    if (query.len > 0) vcs_ops.cancel_searches(h, ref, query);
    vcs_ops.submit(h, ref, id, switch (kind) {
        .list => .session_list,
        .find => .session_find,
    }, index, query, raw);
}

/// What a list job read; `reply` adds the state of the live runners on the loop thread.
pub const Found = struct {
    rows: []const Listed,
    files: []const File,
    next: ?[]const u8 = null,
    /// Rows with no session.db and no runner are left out: their session was deleted.
    on_disk: bool = false,
};

const File = struct {
    size_bytes: ?u64 = null,
    /// Unread mail for the session in project.db; a live runner knows better what it holds.
    unread_mail: u32 = 0,
};

pub const Outcome = union(enum) {
    found: Found,
    /// The parameters are not valid; the text names the parameter.
    invalid: []const u8,
};

pub const Read = struct {
    root: []const u8,
    /// The JSON parameters of the request.
    params: []const u8,
    /// x-ymir/sessions/find; else project/sessions, which has no `query` and no `ids`.
    find: bool,
    canceled: ?*const Canceled = null,
};

pub const ReadError = ListError || codec.DecodeError;

/// The folder walk and the reads of one request, for a pool thread with its own connection.
pub fn read(arena: std.mem.Allocator, io: std.Io, job: Read) ReadError!Outcome {
    const params = codec.decode(
        protocol.XSessionsFindParams,
        arena,
        job.params,
        null,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .invalid = "limit, before, query or ids: a wrong type" },
    };
    const wanted = params.limit orelse LIMIT_DEFAULT;
    if (wanted < 1) return .{ .invalid = "limit: an integer of at least 1" };
    const limit: u32 = @intCast(@min(wanted, LIMIT_MAX));
    var before: ?Cursor = null;
    if (params.before) |text| {
        before = Cursor.parse(text);
        const valid = if (before) |cursor| host.valid_session_id(cursor.id) else false;
        if (!valid) return .{ .invalid = "before: the next cursor of a page" };
    }
    const query = if (job.find) std.mem.trim(u8, params.query orelse "", " \t\r\n") else "";
    const by_id: []const []const u8 = if (job.find) params.ids else &.{};
    if (query.len > QUERY_BYTES_MAX) return .{ .invalid = "query: too long" };
    if (by_id.len > LIMIT_MAX) return .{ .invalid = "ids: at most 200" };
    if (by_id.len > 0 and query.len > 0) return .{ .invalid = "ids: not with query" };

    var opened: ?Db = null;
    defer if (opened) |*db| db.close();
    opened = try open_index(arena, io, job.root);
    const page: Page = if (by_id.len > 0)
        .{ .rows = try rows_of(arena, job.root, opened, by_id), .more = false }
    else
        try discover(io, arena, job.root, opened, query, before, limit, job.canceled);

    const files = try arena.alloc(File, page.rows.len);
    for (page.rows, files) |row, *file| {
        file.* = .{};
        const db_file = try session_module.db_path(arena, job.root, row.id);
        if (std.Io.Dir.cwd().statFile(io, db_file, .{})) |stat| {
            file.size_bytes = stat.size;
        } else |_| {}
    }
    if (opened) |db| count_mail(db, page.rows, files) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => std.log.warn("host: the unread mail of {s} was not read: {t}", .{ job.root, err }),
    };
    var next: ?[]const u8 = null;
    if (page.more) {
        const last = page.rows[page.rows.len - 1];
        const buffer = try arena.create([CURSOR_BYTES_MAX]u8);
        next = (Cursor{ .last_active = last.last_active, .id = last.id }).format(buffer);
    }
    return .{ .found = .{
        .rows = page.rows,
        .files = files,
        .next = next,
        .on_disk = job.find,
    } };
}
fn count_mail(db: Db, rows: []const Listed, files: []File) subagent_db.Error!void {
    assert(rows.len == files.len);
    var buffer: [inbox.RECIPIENT_BYTES_MAX]u8 = undefined;
    for (rows, files) |row, *file| {
        file.unread_mail = try subagent_db.mail_unread(db, inbox.recipient_of(&buffer, row.id));
    }
}

/// The index of a project, also of one that the host has not opened: without it each page and
/// each search would read every session again. A list does not migrate a file of an older
/// version, and makes no file in a project with no session. Null: the folders are the list.
pub fn open_index(
    arena: std.mem.Allocator,
    io: std.Io,
    root: []const u8,
) (paths.Error || error{OutOfMemory})!?Db {
    const db_path = try paths.project_file(arena, .native, root, .project_db);
    const path_z = try arena.dupeSentinel(u8, db_path, 0);
    var refusal: store.Refusal = .{};
    var reader: ?Db = store.open(.project, path_z, .read_only, &refusal) catch |err|
        switch (err) {
            error.NoMemory => return error.OutOfMemory,
            else => null,
        };
    if (reader != null and refusal.found > 0 and refusal.found < refusal.known) return reader;
    errdefer if (reader) |*db| db.close();
    if (reader == null) {
        const state = try paths.project_file(arena, .native, root, .state);
        const folder = try paths.join(arena, .native, &.{ state, "sessions" });
        std.Io.Dir.cwd().access(io, folder, .{}) catch return null;
    }
    const writer = store.open(.project, path_z, .read_write, &refusal) catch |err| switch (err) {
        error.NoMemory => return error.OutOfMemory,
        else => {
            std.log.warn("host: the session index of {s} takes no rows: {t}", .{ root, err });
            return reader;
        },
    };
    if (reader) |*db| db.close();
    return writer;
}

/// The user sessions with these ids, newest first; an id with no session gives no row.
fn rows_of(
    arena: std.mem.Allocator,
    root: []const u8,
    db: ?Db,
    wanted: []const []const u8,
) ListError![]const Listed {
    assert(wanted.len <= LIMIT_MAX);
    var rows: std.ArrayList(Listed) = try .initCapacity(arena, wanted.len);
    for (wanted) |id| {
        if (!ids.valid_session_id(id) or is_side(id) or has_id(rows.items, id)) continue;
        var row = (if (db) |index| try row_of(index, arena, id) else null) orelse
            (try read_head(arena, root, id)) orelse continue;
        if (row.title.len == 0) {
            if (try read_head(arena, root, id)) |head| row.title = head.title;
        }
        rows.appendAssumeCapacity(row);
    }
    std.mem.sort(Listed, rows.items, {}, newer);
    return rows.items;
}

/// Replies with the page of a list job. On the loop thread, at most LIMIT_MAX rows: a lock probe
/// takes the lock for a moment, and must not run beside the launch of the session's own runner.
pub fn reply(
    h: *Host,
    arena: std.mem.Allocator,
    ref: Ref,
    id: []const u8,
    root: []const u8,
    found: *const Found,
) void {
    assert(found.rows.len <= LIMIT_MAX);
    const index: ?u32 = for (h.projects.items, 0..) |*known, i| {
        if (std.mem.eql(u8, known.root, root)) break @intCast(i);
    } else null;
    if (index) |known| {
        inbox.refresh(h, arena, known);
        h.clients[ref.slot].listed.set(known);
    }
    const json = page_json(h, arena, root, index, found) catch |err| {
        std.log.warn("host: the session page was not written: {t}", .{err});
        return host.reply_error(h, ref, id, .internal, "the session index was not read");
    };
    host.reply_raw(h, ref, id, .result, json);
}

fn page_json(
    h: *Host,
    arena: std.mem.Allocator,
    root: []const u8,
    index: ?u32,
    found: *const Found,
) (paths.Error || Error || codec.EncodeError)![]const u8 {
    var summaries: std.ArrayList(protocol.SessionSummary) =
        try .initCapacity(arena, found.rows.len);
    for (found.rows, found.files) |row, file| {
        const has_runner = runners.runner_of(h, row.id) != null;
        if (found.on_disk and file.size_bytes == null and !has_runner) continue;
        const db_file = try session_module.db_path(arena, root, row.id);
        // The pid in the lock file is best effort: a blank one does not say that the lock is free.
        const held_outside = !has_runner and
            (session_module.lock.probe_busy(arena, h.io, db_file) catch false);
        const time = try arena.create([24]u8);
        summaries.appendAssumeCapacity(.{
            .id = row.id,
            .title = row.title,
            .parent = if (row.parent.len > 0) .{ .session = row.parent, .item = "" } else null,
            .last_active = session_module.rfc3339_ms(time, row.last_active),
            .status = status_of(h, row.id),
            .held = has_runner or held_outside,
            .held_outside = held_outside,
            .lock = if (has_runner) .held else if (held_outside) .held_outside else null,
            .size_bytes = file.size_bytes,
            .events = row.last_seq,
            .held_mail = inbox.count_of(h, index, row.id) orelse
                runners.held_mail_of(h, row.id) orelse file.unread_mail,
        });
    }
    return page_json_of(arena, .{ .sessions = summaries.items, .next = found.next });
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

test "session index: read the session title without an index row" {
    var refusal: store.Refusal = .{};
    var db = try store.open(.session, ":memory:", .read_write, &refusal);
    defer db.close();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const id = "s_old";
    try testing.expectEqual(null, try session_head(db, arena, id));
    try db.exec(
        \\INSERT INTO meta (k, id, parent, created) VALUES (0, 's_old', 's_parent', 100);
        \\INSERT INTO event (seq, type, at, data) VALUES (1, 'turn.completed', 200, '{}');
        \\INSERT INTO item (id, seq, kind, data) VALUES
        \\ ('i1', 1, 'user_message', '{"data":{"text":"   "}}'),
        \\ ('i2', 2, 'user_message', '{"data":{"text":" First line \nMore text"}}');
    );
    const unnamed = (try session_head(db, arena, id)).?;
    try testing.expectEqualStrings("First line", unnamed.title);
    try testing.expectEqualStrings("s_parent", unnamed.parent);
    try testing.expectEqual(200, unnamed.last_active);
    try db.exec("UPDATE meta SET title = 'Saved title' WHERE k = 0");
    const named = (try session_head(db, arena, id)).?;
    try testing.expectEqualStrings("Saved title", named.title);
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
