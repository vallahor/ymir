//! The lesson store: project.db's `lesson` table level with the Markdown files under the
//! lessons folder (sync, by content hash), the queries lessons{} serves (find, get) and the
//! write behind lesson{}. A lesson's staleness comes from its citations: a cited path that is
//! gone, a cited symbol the definition finder no longer finds in its file.
//!
//! Every call takes one arena: the store's texts (rows, the seen paths) live in it.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const assert = std.debug.assert;
const lesson = @import("lesson.zig");
const Lesson = lesson.Lesson;
const sqlite = @import("../store/sqlite.zig");
const store_module = @import("../store/store.zig");
const schema = @import("../store/schema.zig");
const search = @import("../search/search.zig");
const finder_module = @import("../scout/finder.zig");
const line_finder = @import("../scout/line_finder.zig");

const Db = sqlite.Db;
const Def = finder_module.Def;
pub const Finder = finder_module;
pub const Error = search.Error;

pub const LIMIT_DEFAULT = 5;
pub const LIMIT_MAX = 20;
/// Search hits looked at for an about= query.
const SEARCH_HITS = 60;
pub const TOPIC_MAX = 40;
/// lessons{about=}: bytes at most.
pub const ABOUT_MAX = 512;
pub const REFRESH_BUDGET_MS = 300;
const WALK_DEPTH = 8;
const FOLDERS_MAX = 1024;
const FILES_MAX = 4096;
/// A bigger file is no lesson, and a bigger cited file is not read.
pub const FILE_MAX = 4 << 20;
const ROWS_MAX = 1 << 16;
const TOPS_MAX = 1024;
/// The words of one lesson file a query's coverage looks at.
const FILE_WORDS_MAX = 1 << 16;
/// Files of one slug tried for a new lesson ("slug", "slug-2", ...).
const SLUG_TRIES_MAX = 1000;
const GIT_ARGS_MAX = 16;
const GIT_TIMEOUT_MS = 10_000;
const GIT_LOG_MAX = 8 << 20;
const GIT_OUT_MAX = 256;
const MS_PER_DAY = 86_400_000;
const NS_PER_MS = 1_000_000;
const SPACE = " \t\r\n";

/// One project's lessons as one tree sees them: the table in `db`, the Markdown files under
/// `top`/`dir`. A value for one request; `seen` lives in the request's arena.
pub const Store = struct {
    db: Db,
    /// Null: no search index to feed (about= queries find nothing).
    index: ?search.Index,
    io: Io,
    /// The tree's root, absolute.
    top: []const u8,
    /// The lessons folder, relative to `top`; "": lessons are off.
    dir: []const u8,
    /// Checks cited symbols; null: the line finder.
    finder: ?Finder = null,
    /// The lesson files of this tree, after `sync`.
    seen: std.StringHashMapUnmanaged(void) = .empty,
    synced: bool = false,
};

/// The store of `db`; makes the `lesson` table when it is missing.
pub fn open(
    db: Db,
    index: ?search.Index,
    io: Io,
    top: []const u8,
    dir: []const u8,
    finder: ?Finder,
) Error!Store {
    var refusal: store_module.Refusal = .{};
    try store_module.ensure(db, schema.in_place.lesson, &refusal);
    return .{ .db = db, .index = index, .io = io, .top = top, .dir = dir, .finder = finder };
}

// ---- files --------------------------------------------------------------------------------

const File = struct { rel: []const u8, stamp: []const u8, mtime_ms: i64 };

fn full_path(arena: Allocator, top: []const u8, rel: []const u8) Allocator.Error![]const u8 {
    return arena.print("{s}/{s}", .{ top, rel });
}

fn exists(io: Io, path: []const u8) bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

/// The bytes of a file up to FILE_MAX; null when it cannot be read.
fn read_file(arena: Allocator, io: Io, path: []const u8) Allocator.Error!?[]u8 {
    return std.Io.Dir.cwd().readFileAlloc(
        io,
        path,
        arena,
        .limited(FILE_MAX),
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
}

fn stamp_of(arena: Allocator, stat: std.Io.File.Stat) Allocator.Error![]const u8 {
    return arena.print("{d}:{d}", .{ stat.mtime.nanoseconds, stat.size });
}

fn ms_of(stamp: std.Io.Timestamp) i64 {
    return @intCast(@divFloor(stamp.nanoseconds, NS_PER_MS));
}

fn file_less(_: void, a: File, b: File) bool {
    return std.mem.lessThan(u8, a.rel, b.rel);
}

/// The lesson files under the lessons folder (README.md, hidden names and big files left
/// out), by path.
fn walk(arena: Allocator, s: *const Store) Allocator.Error![]File {
    const Folder = struct { rel: []const u8, depth: u32 };
    var out: std.ArrayList(File) = .empty;
    var queue: std.ArrayList(Folder) = .empty;
    try queue.append(arena, .{ .rel = s.dir, .depth = 0 });
    var index: usize = 0;
    while (index < queue.items.len and index < FOLDERS_MAX) : (index += 1) {
        const folder = queue.items[index];
        var dir = std.Io.Dir.cwd().openDir(
            s.io,
            try full_path(arena, s.top, folder.rel),
            .{ .iterate = true },
        ) catch continue;
        defer dir.close(s.io);
        var entries = dir.iterate();
        while (out.items.len < FILES_MAX) {
            const entry = (entries.next(s.io) catch break) orelse break;
            if (std.mem.startsWith(u8, entry.name, ".")) continue;
            const rel = try arena.print("{s}/{s}", .{ folder.rel, entry.name });
            if (entry.kind == .directory) {
                if (folder.depth < WALK_DEPTH)
                    try queue.append(arena, .{ .rel = rel, .depth = folder.depth + 1 });
                continue;
            }
            if (!std.mem.endsWith(
                u8,
                entry.name,
                ".md",
            ) or std.mem.eql(u8, entry.name, "README.md"))
                continue;
            const stat = dir.statFile(s.io, entry.name, .{}) catch continue;
            if (stat.size > FILE_MAX) continue;
            try out.append(
                arena,
                .{ .rel = rel, .stamp = try stamp_of(arena, stat), .mtime_ms = ms_of(stat.mtime) },
            );
        }
    }
    std.mem.sort(File, out.items, {}, file_less);
    return out.items;
}

/// The top-level folders of the tree (what a cited path starts with).
fn top_dirs(arena: Allocator, s: *const Store) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var dir = std.Io.Dir.cwd().openDir(s.io, s.top, .{ .iterate = true }) catch return out.items;
    defer dir.close(s.io);
    var entries = dir.iterate();
    while (out.items.len < TOPS_MAX) {
        const entry = (entries.next(s.io) catch break) orelse break;
        if (entry.kind != .directory or std.mem.startsWith(u8, entry.name, ".")) continue;
        try out.append(arena, try arena.dupe(u8, entry.name));
    }
    return out.items;
}

/// The output of one git command in `cwd`; null when it fails, does not start or takes too long.
fn git(
    arena: Allocator,
    io: Io,
    cwd: []const u8,
    args: []const []const u8,
    output_max: usize,
) Allocator.Error!?[]const u8 {
    var argv: [GIT_ARGS_MAX][]const u8 = undefined;
    const head = [_][]const u8{ "git", "-C", cwd };
    assert(head.len + args.len <= GIT_ARGS_MAX);
    @memcpy(argv[0..head.len], &head);
    @memcpy(argv[head.len..][0..args.len], args);
    const timeout: Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(
        GIT_TIMEOUT_MS,
    ), .clock = .awake } };
    const result = std.process.run(arena, io, .{
        .argv = argv[0 .. head.len + args.len],
        .stdout_limit = .limited(output_max),
        .stderr_limit = .limited(GIT_OUT_MAX),
        .timeout = timeout.toDeadline(io),
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    return if (result.term.eql(.success)) result.stdout else null;
}

const Dates = struct {
    created: std.StringHashMapUnmanaged(i64) = .empty,
    updated: std.StringHashMapUnmanaged(i64) = .empty,
};

/// Each lesson file's first and last commit time (ms), from one git log of the folder; a file
/// git does not know has none (the caller takes its change time).
fn git_dates(arena: Allocator, s: *const Store) Allocator.Error!Dates {
    var dates: Dates = .{};
    const log = try git(
        arena,
        s.io,
        s.top,
        &.{ "log", "--format=%x01%ct", "--name-only", "--no-renames", "--", s.dir },
        GIT_LOG_MAX,
    ) orelse return dates;
    var at: i64 = 0;
    var lines = std.mem.splitScalar(u8, log, '\n');
    while (lines.next()) |line| {
        if (std.mem.cutPrefix(u8, line, "\x01")) |seconds| {
            at = (std.fmt.parseInt(i64, std.mem.trim(u8, seconds, SPACE), 10) catch 0) * 1000;
            continue;
        }
        const path = std.mem.trim(u8, line, SPACE);
        if (path.len == 0) continue;
        // The log is newest first: the first time is the update, the last the creation.
        const updated = try dates.updated.getOrPut(arena, path);
        if (!updated.found_existing) updated.value_ptr.* = at;
        try dates.created.put(arena, path, at);
    }
    return dates;
}

/// The definitions of a file: the store's finder, else the line finder.
fn defs_of(
    arena: Allocator,
    s: *const Store,
    path: []const u8,
    data: []const u8,
) Allocator.Error![]const Def {
    if (s.finder) |finder| {
        if (try finder.defs(arena, path, data)) |list| return list;
    }
    const syntax = line_finder.syntax_of(path) orelse return &.{};
    return line_finder.defs(arena, syntax, data);
}

/// The names in backticks of `text` that a cited code file defines (by its lines):
/// "path#?Name", candidates that `refresh` checks with the finder.
fn cited_symbols(
    arena: Allocator,
    s: *const Store,
    text: []const u8,
    paths: []const []const u8,
) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const words = try lesson.backtick_words(arena, text);
    if (words.count() == 0) return out.items;
    for (paths) |p| {
        if (out.items.len >= lesson.SYMBOLS_MAX) break;
        if (std.mem.endsWith(u8, p, ".md")) continue;
        const syntax = line_finder.syntax_of(p) orelse continue;
        const data = try read_file(arena, s.io, try full_path(arena, s.top, p)) orelse continue;
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        for (try line_finder.defs(arena, syntax, data)) |d| {
            if (out.items.len >= lesson.SYMBOLS_MAX) break;
            if (!words.contains(d.name) or seen.contains(d.name)) continue;
            try seen.put(arena, d.name, {});
            try out.append(arena, try arena.print("{s}#?{s}", .{ p, d.name }));
        }
    }
    return out.items;
}

// ---- rows ---------------------------------------------------------------------------------

fn json_list(arena: Allocator, list: []const []const u8) Allocator.Error![]const u8 {
    if (list.len == 0) return "[]";
    return std.json.Stringify.valueAlloc(arena, list, .{});
}

/// A JSON list of texts; empty when it is not one.
fn list_of(arena: Allocator, raw: []const u8) Allocator.Error![]const []const u8 {
    return std.json.parseFromSliceLeaky(
        []const []const u8,
        arena,
        raw,
        .{ .allocate = .alloc_always },
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return &.{},
    };
}

const UPSERT_SQL =
    \\INSERT INTO lesson (topic, slug, title, symptom, cause, fix, body, paths, symbols, created, updated,
    \\ verified_commit, md_path, md_hash, md_stamp, md_size, written, needs_trim, check_stamp)
    \\ VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17, ?18, '')
    \\ ON CONFLICT(md_path) DO UPDATE SET topic = excluded.topic, slug = excluded.slug, title = excluded.title,
    \\ symptom = excluded.symptom, cause = excluded.cause, fix = excluded.fix, body = excluded.body,
    \\ paths = excluded.paths, symbols = excluded.symbols, created = excluded.created, updated = excluded.updated,
    \\ verified_commit = excluded.verified_commit, md_hash = excluded.md_hash, md_stamp = excluded.md_stamp,
    \\ md_size = excluded.md_size, written = max(lesson.written, excluded.written),
    \\ needs_trim = excluded.needs_trim, check_stamp = ''
;

/// Writes `l` by its md_path (a new row or the same id again); `written`: lesson{}'s time, 0
/// keeps the row's. Returns its id.
fn upsert(arena: Allocator, db: Db, l: Lesson, stamp: []const u8, written: i64) Error!i64 {
    {
        var statement = try db.prepare(UPSERT_SQL);
        defer statement.finalize();
        const texts = [_][]const u8{
            l.topic,
            l.slug,
            l.title,
            l.symptom,
            l.cause,
            l.fix,
            l.body,
            try json_list(arena, l.paths),
            try json_list(arena, l.symbols),
        };
        for (texts, 1..) |text, i| try statement.bind_text(@intCast(i), text);
        try statement.bind_int(10, l.created);
        try statement.bind_int(11, l.updated);
        try statement.bind_text(12, l.verified);
        try statement.bind_text(13, l.md_path);
        try statement.bind_text(14, l.md_hash);
        try statement.bind_text(15, stamp);
        try statement.bind_int(16, l.md_size);
        try statement.bind_int(17, written);
        try statement.bind_int(18, @intFromBool(l.needs_trim));
        _ = try statement.step();
    }
    var statement = try db.prepare("SELECT id FROM lesson WHERE md_path = ?1");
    defer statement.finalize();
    try statement.bind_text(1, l.md_path);
    if (!try statement.step()) return 0;
    return statement.column_int(0);
}

/// Sets a row's file stamp, and its content hash when given.
fn set_stamp(db: Db, id: i64, stamp: []const u8, hash: ?[]const u8) Error!void {
    var statement = try db.prepare(
        "UPDATE lesson SET md_stamp = ?1, md_hash = coalesce(?2, md_hash) WHERE id = ?3",
    );
    defer statement.finalize();
    try statement.bind_text(1, stamp);
    if (hash) |h| try statement.bind_text(2, h) else try statement.bind_null(2);
    try statement.bind_int(3, id);
    _ = try statement.step();
}

const COLUMNS =
    "id, topic, slug, title, symptom, cause, fix, body, paths, symbols, created, updated, " ++
    "verified_commit, md_path, md_hash, md_size, written, needs_trim, missing_paths, " ++
    "missing_symbols";

/// Which rows `load` reads.
pub const Where = union(enum) {
    all,
    id: i64,
    md_path: []const u8,
};

/// The rows of `where`, the newest first, that this tree has (after `sync`).
pub fn load(arena: Allocator, s: *const Store, where: Where) Error![]Lesson {
    const order = " ORDER BY updated DESC, id DESC LIMIT ?1";
    const sql = switch (where) {
        .all => "SELECT " ++ COLUMNS ++ " FROM lesson" ++ order,
        .id => "SELECT " ++ COLUMNS ++ " FROM lesson WHERE id = ?2" ++ order,
        .md_path => "SELECT " ++ COLUMNS ++ " FROM lesson WHERE md_path = ?2" ++ order,
    };
    var statement = try s.db.prepare(sql);
    defer statement.finalize();
    try statement.bind_int(1, ROWS_MAX);
    switch (where) {
        .all => {},
        .id => |id| try statement.bind_int(2, id),
        .md_path => |path| try statement.bind_text(2, path),
    }
    var out: std.ArrayList(Lesson) = .empty;
    while (try statement.step()) {
        const md_path = statement.column_text(13);
        if (s.synced and !s.seen.contains(md_path)) continue;
        try out.append(arena, .{
            .id = statement.column_int(0),
            .topic = try arena.dupe(u8, statement.column_text(1)),
            .slug = try arena.dupe(u8, statement.column_text(2)),
            .title = try arena.dupe(u8, statement.column_text(3)),
            .symptom = try arena.dupe(u8, statement.column_text(4)),
            .cause = try arena.dupe(u8, statement.column_text(5)),
            .fix = try arena.dupe(u8, statement.column_text(6)),
            .body = try arena.dupe(u8, statement.column_text(7)),
            .paths = try list_of(arena, statement.column_text(8)),
            .symbols = try list_of(arena, statement.column_text(9)),
            .created = statement.column_int(10),
            .updated = statement.column_int(11),
            .verified = try arena.dupe(u8, statement.column_text(12)),
            .md_path = try arena.dupe(u8, md_path),
            .md_hash = try arena.dupe(u8, statement.column_text(14)),
            .md_size = std.math.cast(u32, statement.column_int(15)) orelse 0,
            .written = statement.column_int(16),
            .needs_trim = statement.column_int(17) != 0,
            .missing_paths = try list_of(arena, statement.column_text(18)),
            .missing_symbols = try list_of(arena, statement.column_text(19)),
        });
    }
    return out.items;
}

// ---- sync and refresh ---------------------------------------------------------------------

/// Brings the table and the search index level with this tree's Markdown files: a file whose
/// content hash changed is imported again (a pull brought a colleague's lesson, a plain
/// edit); a row that lesson{} wrote after the file's last change keeps its fields. Rows of
/// files this tree lacks stay (another tree may have them) but are not served. Returns the
/// lessons imported.
///
/// One file at a time: its bytes, chunks and parsed fields live in a scratch arena on `gpa`
/// that is reset before the next file, so the peak is the biggest file's work, not the sum.
pub fn sync(gpa: Allocator, arena: Allocator, s: *Store) Error!u32 {
    s.synced = true;
    var units: search.Units = .empty;
    if (s.index) |index| units = try search.units(arena, index, .lessons);
    const files: []const File = if (s.dir.len > 0) try walk(arena, s) else &.{};
    const Head = struct { id: i64, stamp: []const u8, hash: []const u8, written: i64 };
    var heads: std.StringHashMapUnmanaged(Head) = .empty;
    {
        var statement = try s.db.prepare(
            "SELECT id, md_path, md_stamp, md_hash, written FROM lesson LIMIT ?1",
        );
        defer statement.finalize();
        try statement.bind_int(1, ROWS_MAX);
        while (try statement.step()) {
            try heads.put(arena, try arena.dupe(u8, statement.column_text(1)), .{
                .id = statement.column_int(0),
                .stamp = try arena.dupe(u8, statement.column_text(2)),
                .hash = try arena.dupe(u8, statement.column_text(3)),
                .written = statement.column_int(4),
            });
        }
    }
    // The git dates and the top folders, read once at the first import.
    const Context = struct { dates: Dates, tops: []const []const u8 };
    var context: ?Context = null;
    var scratch_state: std.heap.ArenaAllocator = .init(gpa);
    defer scratch_state.deinit();
    var imported: u32 = 0;
    for (files) |file| {
        _ = scratch_state.reset(.retain_capacity);
        const scratch = scratch_state.allocator();
        try s.seen.put(arena, file.rel, {});
        const head = heads.get(file.rel);
        const unit_stamp = units.get(file.rel);
        const indexed = s.index == null or (head != null and unit_stamp != null and
            std.mem.eql(u8, unit_stamp.?, head.?.hash));
        if (head) |h| {
            if (indexed and std.mem.eql(u8, h.stamp, file.stamp)) continue;
        }
        const data = try read_file(
            scratch,
            s.io,
            try full_path(scratch, s.top, file.rel),
        ) orelse continue;
        const sum = try lesson.hash_text(scratch, data);
        if (s.index) |index| {
            const same = if (unit_stamp) |u| std.mem.eql(u8, u, sum) else false;
            if (!same) try search.unit_put(
                scratch,
                index,
                .lessons,
                file.rel,
                sum,
                try search.chunk_markdown(scratch, data, file.rel, lesson.stem(file.rel)),
            );
        }
        if (head) |h| {
            if (std.mem.eql(u8, h.hash, sum)) {
                try set_stamp(s.db, h.id, file.stamp, null);
                continue;
            }
            // lesson{} wrote the row after this file's last change: the row wins.
            if (h.written > file.mtime_ms) {
                try set_stamp(s.db, h.id, file.stamp, sum);
                continue;
            }
        }
        if (context == null)
            context = .{ .dates = try git_dates(arena, s), .tops = try top_dirs(arena, s) };
        const dates = context.?.dates;
        var l = try lesson.parse(scratch, data, file.rel);
        l.paths = try lesson.cited_paths(scratch, data, context.?.tops, s.dir);
        l.symbols = try cited_symbols(scratch, s, data, l.paths);
        if (l.created == 0) l.created = dates.created.get(file.rel) orelse file.mtime_ms;
        if (l.updated == 0) l.updated = dates.updated.get(file.rel) orelse file.mtime_ms;
        if (try upsert(scratch, s.db, l, file.stamp, 0) > 0) imported += 1;
    }
    if (s.index) |index| {
        var it = units.keyIterator();
        while (it.next()) |unit| {
            if (!s.seen.contains(unit.*)) try search.unit_drop(index, .lessons, unit.*);
        }
    }
    return imported;
}

/// Rechecks the citations of the lessons `ids`: a cited path that does not exist, a cited
/// symbol the finder no longer finds in its file. A lesson whose cited files have the same
/// stat stamp as at its last check is skipped, so this is a few stats per lesson; the
/// definitions are read only for changed files, within `budget_ms`.
pub fn refresh(
    arena: Allocator,
    s: *const Store,
    ids: []const i64,
    now_ms: i64,
    budget_ms: i64,
) Error!void {
    const start = Io.Timestamp.now(s.io, .awake);
    var defs: std.StringHashMapUnmanaged([]const Def) = .empty;
    for (ids) |id| {
        var paths: []const []const u8 = &.{};
        var symbols: []const []const u8 = &.{};
        var old: []const u8 = "";
        {
            var statement = try s.db.prepare(
                "SELECT paths, symbols, check_stamp FROM lesson WHERE id = ?1",
            );
            defer statement.finalize();
            try statement.bind_int(1, id);
            if (!try statement.step()) continue;
            paths = try list_of(arena, statement.column_text(0));
            symbols = try list_of(arena, statement.column_text(1));
            old = try arena.dupe(u8, statement.column_text(2));
        }
        var print: std.ArrayList(u8) = .empty;
        var gone: std.StringHashMapUnmanaged(void) = .empty;
        for (paths) |p| {
            const stat = std.Io.Dir.cwd().statFile(
                s.io,
                try full_path(arena, s.top, p),
                .{},
            ) catch {
                try gone.put(arena, p, {});
                try print.print(arena, "{s}:-;", .{p});
                continue;
            };
            try print.print(arena, "{s}:{d}:{d};", .{ p, stat.mtime.nanoseconds, stat.size });
        }
        const stamp = try lesson.hash_text(arena, print.items);
        if (std.mem.eql(u8, stamp, old)) continue;
        if (start.untilNow(s.io, .awake).toMilliseconds() > budget_ms) break;
        var missing: std.ArrayList([]const u8) = .empty;
        for (paths) |p| {
            if (gone.contains(p)) try missing.append(arena, p);
        }
        var lost: std.ArrayList([]const u8) = .empty;
        // The checked symbols; a candidate the finder does not find goes.
        var kept: std.ArrayList([]const u8) = .empty;
        for (symbols) |symbol| {
            const split = lesson.symbol_split(symbol);
            if (split.path.len == 0 or gone.contains(split.path)) {
                if (lesson.symbol_checked(symbol)) try kept.append(arena, symbol);
                continue;
            }
            const slot = try defs.getOrPut(arena, split.path);
            if (!slot.found_existing) {
                const data = try read_file(
                    arena,
                    s.io,
                    try full_path(arena, s.top, split.path),
                ) orelse "";
                slot.value_ptr.* = try defs_of(arena, s, split.path, data);
            }
            if (has_def(slot.value_ptr.*, split.name)) {
                try kept.append(arena, try arena.print("{s}#{s}", .{ split.path, split.name }));
            } else if (lesson.symbol_checked(symbol)) {
                try kept.append(arena, symbol);
                try lost.append(arena, symbol);
            }
        }
        var statement = try s.db.prepare("UPDATE lesson SET symbols = ?1, missing_paths = ?2, " ++
            "missing_symbols = ?3, check_stamp = ?4, checked = ?5 WHERE id = ?6");
        defer statement.finalize();
        try statement.bind_text(1, try json_list(arena, kept.items));
        try statement.bind_text(2, try json_list(arena, missing.items));
        try statement.bind_text(3, try json_list(arena, lost.items));
        try statement.bind_text(4, stamp);
        try statement.bind_int(5, now_ms);
        try statement.bind_int(6, id);
        _ = try statement.step();
    }
}

fn has_def(defs: []const Def, name: []const u8) bool {
    for (defs) |d| {
        if (std.mem.eql(u8, d.name, name)) return true;
    }
    return false;
}

// ---- queries ------------------------------------------------------------------------------

pub const Filter = struct {
    about: []const u8 = "",
    file: []const u8 = "",
    symbol: []const u8 = "",
    topic: []const u8 = "",
    /// Lessons updated since (ms); 0: any.
    since: i64 = 0,
    /// 0: LIMIT_DEFAULT.
    limit: u32 = 0,
};

/// The lessons that match `filter`, best first (about: ranked by the search index, at least
/// half of its words in the file; none: the newest first), their citations rechecked. Call
/// `sync` first.
pub fn find(arena: Allocator, s: *const Store, filter: Filter, now_ms: i64) Error![]Lesson {
    const limit: usize = if (filter.limit > 0) @min(filter.limit, LIMIT_MAX) else LIMIT_DEFAULT;
    var candidates: std.ArrayList(Lesson) = .empty;
    const about = std.mem.trim(u8, filter.about, SPACE);
    if (about.len > 0) {
        const index = s.index orelse return &.{};
        var by: std.StringHashMapUnmanaged(Lesson) = .empty;
        for (try load(arena, s, .all)) |l| try by.put(arena, l.md_path, l);
        const words = try search.query_words(arena, about);
        // A short query: all its words.
        const need = if (words.len <= 2) words.len else (words.len + 1) / 2;
        var done: std.StringHashMapUnmanaged(void) = .empty;
        const hits = try search.query(
            arena,
            index,
            .{ .text = about, .in = .initOne(.lessons), .limit = SEARCH_HITS },
        );
        for (hits) |hit| {
            const l = by.get(hit.path) orelse continue;
            if (done.contains(hit.path)) continue;
            try done.put(arena, hit.path, {});
            const raw = try read_file(
                arena,
                s.io,
                try full_path(arena, s.top, hit.path),
            ) orelse continue;
            var have: std.StringHashMapUnmanaged(void) = .empty;
            try search.add_words(arena, &have, raw, FILE_WORDS_MAX);
            if (coverage(have, words) >= need) try candidates.append(arena, l);
        }
    } else {
        try candidates.appendSlice(arena, try load(arena, s, .all));
    }
    var out: std.ArrayList(Lesson) = .empty;
    for (candidates.items) |l| {
        if (out.items.len >= limit) break;
        if (filter.topic.len > 0 and !std.ascii.eqlIgnoreCase(l.topic, filter.topic)) continue;
        if (filter.since > 0 and l.updated < filter.since) continue;
        if (filter.file.len > 0 and !cites_file(l, rel_of(s.top, filter.file))) continue;
        if (filter.symbol.len > 0 and !cites_symbol(l, filter.symbol)) continue;
        try out.append(arena, l);
    }
    if (out.items.len == 0) return &.{};
    const ids = try arena.alloc(i64, out.items.len);
    for (ids, out.items) |*id, l| id.* = l.id;
    try refresh(arena, s, ids, now_ms, REFRESH_BUDGET_MS);
    for (out.items) |*l| {
        const again = try load(arena, s, .{ .id = l.id });
        if (again.len == 1) l.* = again[0];
    }
    return out.items;
}

/// The query words a file holds, a word or a word it starts.
fn coverage(have: std.StringHashMapUnmanaged(void), words: []const []const u8) usize {
    var covered: usize = 0;
    for (words) |word| {
        if (have.contains(word)) {
            covered += 1;
            continue;
        }
        var it = have.keyIterator();
        while (it.next()) |key| {
            if (std.mem.startsWith(u8, key.*, word)) {
                covered += 1;
                break;
            }
        }
    }
    return covered;
}

/// One lesson by id (this tree's), its citations rechecked; null when there is none.
pub fn get(arena: Allocator, s: *const Store, id: i64, now_ms: i64) Error!?Lesson {
    try refresh(arena, s, &.{id}, now_ms, REFRESH_BUDGET_MS);
    const rows = try load(arena, s, .{ .id = id });
    if (rows.len != 1) return null;
    return rows[0];
}

/// A path as the tree's relative path (absolute under top, "./x", "x/"); a slice of `path`.
pub fn rel_of(top: []const u8, path: []const u8) []const u8 {
    var p = std.mem.trim(u8, path, SPACE);
    if (std.mem.cutPrefix(u8, p, top)) |rest| {
        if (rest.len == 0) {
            p = rest;
        } else if (rest[0] == '/') {
            p = rest[1..];
        }
    }
    if (std.mem.cutPrefix(u8, p, "./")) |rest| p = rest;
    return std.mem.trimEnd(u8, p, "/");
}

/// `l` cites `path`, a folder holding `path`, or a file inside the folder `path`.
pub fn cites_file(l: Lesson, path: []const u8) bool {
    if (path.len == 0) return false;
    for (l.paths) |p| {
        if (std.mem.eql(u8, p, path)) return true;
        if (std.mem.startsWith(u8, path, p) and path.len > p.len and path[p.len] == '/')
            return true;
        if (std.mem.startsWith(u8, p, path) and p.len > path.len and p[path.len] == '/')
            return true;
    }
    return false;
}

/// `l` cites the definition `name` ("Name", "Parent.Name" by its last part, or "path#Name").
pub fn cites_symbol(l: Lesson, name: []const u8) bool {
    const want = if (std.mem.findScalarLast(u8, name, '.')) |dot| name[dot + 1 ..] else name;
    for (l.symbols) |symbol| {
        if (std.mem.eql(u8, symbol, name)) return true;
        if (std.mem.eql(u8, lesson.symbol_split(symbol).name, want)) return true;
    }
    return false;
}

/// The ms of lessons{since=}: a day ("2026-11-01") or an age in days ("7d"); null otherwise.
pub fn parse_since(text: []const u8, now_ms: i64) ?i64 {
    const t = std.mem.trim(u8, text, SPACE);
    const day = lesson.parse_day(t);
    if (day > 0) return day;
    const count = std.mem.cutSuffix(u8, t, "d") orelse return null;
    const days = std.fmt.parseInt(u32, count, 10) catch return null;
    if (days == 0) return null;
    return now_ms - @as(i64, days) * MS_PER_DAY;
}

/// The Markdown file of a lesson, cut at FULL_MAX (lessons{id=N, full=true}); "" when it
/// cannot be read.
pub fn full_text(arena: Allocator, s: *const Store, l: Lesson) Allocator.Error![]const u8 {
    const raw = try read_file(arena, s.io, try full_path(arena, s.top, l.md_path)) orelse return "";
    if (raw.len <= lesson.FULL_MAX) return raw;
    var end: usize = lesson.FULL_MAX;
    while (end > 0 and (raw[end] & 0xc0) == 0x80) end -= 1;
    return arena.print(
        "{s}\n… (cut at {d} bytes; the file is {s})",
        .{ raw[0..end], lesson.FULL_MAX, l.md_path },
    );
}

// ---- write --------------------------------------------------------------------------------

/// The fields lesson{} sets.
pub const InputField = enum { topic, title, symptom, cause, fix, body, cites };

/// What lesson{} writes: a new lesson (id 0) or the given fields of lesson `id`.
pub const Input = struct {
    id: i64 = 0,
    topic: []const u8 = "",
    title: []const u8 = "",
    symptom: []const u8 = "",
    cause: []const u8 = "",
    fix: []const u8 = "",
    body: []const u8 = "",
    /// "path", "path:Name" or "path#Name".
    cites: []const []const u8 = &.{},
    /// Stamp the tree's HEAD.
    verified: bool = false,
    /// The fields given.
    set: std.EnumSet(InputField) = .empty,
    /// The caller's checkout when it is another tree (a worktree): a cite may exist only
    /// there until its merge.
    checkout: []const u8 = "",
};

pub const Written = union(enum) {
    saved: struct { id: i64, text: []const u8 },
    /// The text that says why nothing was written.
    refused: []const u8,
};

fn refuse(arena: Allocator, comptime format: []const u8, args: anytype) Allocator.Error!Written {
    return .{ .refused = try arena.print(format, args) };
}

/// Writes the row and its Markdown file `dir/<topic>/<slug>.md` (the compact format;
/// `verified` alone on an existing lesson patches only its Verified line).
pub fn write(arena: Allocator, s: *Store, input: Input, now_ms: i64) Error!Written {
    if (s.dir.len == 0)
        return .{ .refused = "lesson: lessons are off in this project (setting \"lessons\")" };
    var l: Lesson = .{};
    if (input.id > 0) {
        const rows = try load(arena, s, .{ .id = input.id });
        if (rows.len != 1) return refuse(
            arena,
            "lesson: no lesson {d} in this tree (lessons{{}} lists them)",
            .{input.id},
        );
        l = rows[0];
    } else {
        l.created = now_ms;
        for ([_]InputField{ .topic, .symptom, .cause, .fix }) |field| {
            if (!input.set.contains(field)) return refuse(
                arena,
                "lesson: {t} is required (a new lesson: topic, title, symptom, cause, fix, cites)",
                .{field},
            );
        }
    }
    if (input.set.contains(.topic) and input.id == 0)
        l.topic = std.mem.trim(u8, input.topic, SPACE);
    if (input.set.contains(.title)) l.title = std.mem.trim(u8, input.title, SPACE);
    if (input.set.contains(.symptom)) l.symptom = std.mem.trim(u8, input.symptom, SPACE);
    if (input.set.contains(.cause)) l.cause = std.mem.trim(u8, input.cause, SPACE);
    if (input.set.contains(.fix)) l.fix = std.mem.trim(u8, input.fix, SPACE);
    if (input.set.contains(.body)) l.body = std.mem.trim(u8, input.body, SPACE);
    if (l.title.len == 0)
        l.title = (try lesson.clip(arena, first_line(l.symptom), lesson.TITLE_FROM_SYMPTOM)).text;
    if (input.verified) {
        const head = try git(
            arena,
            s.io,
            s.top,
            &.{ "rev-parse", "--short=8", "--verify", "-q", "HEAD" },
            GIT_OUT_MAX,
        ) orelse "";
        const commit = std.mem.trim(u8, head, SPACE);
        if (commit.len == 0)
            return .{ .refused = "lesson: verified=true needs a commit (no HEAD in this tree)" };
        l.verified = commit;
    }
    const only_stamp = input.id > 0 and input.set.count() == 0;
    if (!only_stamp) {
        if (try check_fields(arena, l)) |text| return .{ .refused = text };
        if (input.set.contains(.cites)) {
            if (try resolve_cites(arena, s, input, &l)) |text| return .{ .refused = text };
        }
        if (try lesson.check_caps(arena, l)) |text| return .{ .refused = text };
        l.updated = now_ms;
    }
    if (l.md_path.len == 0) {
        const slug = try lesson.slug_of(arena, l.title);
        var k: u32 = 1;
        while (k <= SLUG_TRIES_MAX) : (k += 1) {
            const name = if (k == 1) slug else try arena.print("{s}-{d}", .{ slug, k });
            const rel = try arena.print("{s}/{s}/{s}.md", .{ s.dir, l.topic, name });
            if (exists(s.io, try full_path(arena, s.top, rel))) continue;
            l.md_path = rel;
            l.slug = name;
            break;
        }
        if (l.md_path.len == 0) return refuse(
            arena,
            "lesson: {d} lessons are named {s} already: give another title",
            .{ SLUG_TRIES_MAX, slug },
        );
    }
    const full = try full_path(arena, s.top, l.md_path);
    var content: []const u8 = undefined;
    if (only_stamp) {
        const raw = try read_file(
            arena,
            s.io,
            full,
        ) orelse return refuse(arena, "lesson: {s} cannot be read", .{l.md_path});
        content = try lesson.stamp_verified(arena, raw, l.verified);
    } else {
        content = try lesson.render(arena, l);
    }
    write_file(
        s.io,
        full,
        content,
    ) catch return refuse(arena, "lesson: {s} cannot be written", .{l.md_path});
    const stamp: []const u8 = if (std.Io.Dir.cwd().statFile(s.io, full, .{})) |stat|
        try stamp_of(arena, stat)
    else |_|
        "";
    var row = try lesson.parse(arena, content, l.md_path);
    row.created = if (l.created > 0) l.created else now_ms;
    row.updated = if (l.updated > 0) l.updated else now_ms;
    row.verified = l.verified;
    if (only_stamp) {
        row.paths = try lesson.cited_paths(arena, content, try top_dirs(arena, s), s.dir);
        row.symbols = try cited_symbols(arena, s, content, row.paths);
    } else {
        row.paths = l.paths;
        row.symbols = l.symbols;
    }
    const id = try upsert(arena, s.db, row, stamp, now_ms);
    if (id == 0) return .{ .refused = "lesson: the row cannot be written (project.db)" };
    try s.seen.put(arena, l.md_path, {});
    if (s.index) |index| {
        try search.unit_put(
            arena,
            index,
            .lessons,
            l.md_path,
            row.md_hash,
            try search.chunk_markdown(arena, content, l.md_path, lesson.stem(l.md_path)),
        );
    }
    return .{ .saved = .{ .id = id, .text = try arena.print(
        "lesson {d} saved: {s}",
        .{ id, l.md_path },
    ) } };
}

fn write_file(io: Io, path: []const u8, content: []const u8) !void {
    if (std.fs.path.dirname(path)) |parent| try std.Io.Dir.cwd().createDirPath(io, parent);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = content });
}

fn first_line(text: []const u8) []const u8 {
    const t = std.mem.trim(u8, text, SPACE);
    const end = std.mem.findScalar(u8, t, '\n') orelse return t;
    return t[0..end];
}

/// The topic and the required fields of a lesson to write: null when they hold, else the text.
fn check_fields(arena: Allocator, l: Lesson) Allocator.Error!?[]const u8 {
    for (l.topic) |c| {
        if (std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '-') continue;
        return try arena.print("lesson: topic \"{s}\": lowercase letters, digits and '-' (an " ++
            "existing one: testing, codemode, ui, ...)", .{l.topic});
    }
    if (l.topic.len == 0 or l.topic.len > TOPIC_MAX)
        return "lesson: topic is required (a folder name: testing, codemode, ui, ...)";
    for ([_][]const u8{ l.symptom, l.cause, l.fix }) |text| {
        if (text.len == 0) return "lesson: symptom, cause and fix are required";
    }
    return null;
}

fn is_number(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |c| {
        if (!std.ascii.isDigit(c)) return false;
    }
    return true;
}

/// Sets `l`'s paths and symbols from the input's cites: each path exists in the tree (or in
/// the caller's checkout), each named symbol is a definition of its file. Null when they
/// hold, else the text.
fn resolve_cites(arena: Allocator, s: *const Store, input: Input, l: *Lesson) Error!?[]const u8 {
    var paths: std.ArrayList([]const u8) = .empty;
    var symbols: std.ArrayList([]const u8) = .empty;
    for (input.cites) |cite| {
        var p = std.mem.trim(u8, cite, SPACE);
        var name: []const u8 = "";
        if (std.mem.findLastAny(u8, p, ":#")) |at| {
            if (at > 0) {
                name = p[at + 1 ..];
                p = p[0..at];
            }
        }
        p = rel_of(s.top, p);
        if (p.len == 0 or std.mem.find(u8, p, "..") != null or std.fs.path.isAbsolute(p)) {
            return try arena.print("lesson: cite \"{s}\" is not a path of this tree", .{cite});
        }
        var full = try full_path(arena, s.top, p);
        if (!exists(
            s.io,
            full,
        ) and input.checkout.len > 0 and !std.mem.eql(u8, input.checkout, s.top)) {
            const own = try full_path(arena, input.checkout, p);
            if (exists(s.io, own)) full = own;
        }
        if (!exists(s.io, full))
            return try arena.print("lesson: cite {s} does not exist in this tree", .{p});
        if (!lesson.contains(paths.items, p)) {
            if (paths.items.len >= lesson.PATHS_MAX)
                return try arena.print("lesson: at most {d} cited paths", .{lesson.PATHS_MAX});
            try paths.append(arena, p);
        }
        if (name.len == 0 or is_number(name)) continue;
        const data = try read_file(arena, s.io, full) orelse "";
        if (!has_def(try defs_of(arena, s, p, data), name)) {
            return try arena.print(
                "lesson: {s} defines no {s}; cite the path alone or the name it has now",
                .{ p, name },
            );
        }
        if (symbols.items.len < lesson.SYMBOLS_MAX)
            try symbols.append(arena, try arena.print("{s}#{s}", .{ p, name }));
    }
    l.paths = paths.items;
    l.symbols = symbols.items;
    return null;
}

// ---- tests --------------------------------------------------------------------------------

const testing = std.testing;

const LESSON_MD =
    \\# Fold loses the brief
    \\
    \\> History: 2026-10-01 first seen.
    \\
    \\## Symptoms and cause
    \\
    \\After a fold the subagent forgets its task.
    \\The fold summary drops the brief: `fold_brief` in src/a.zig is not called.
    \\
    \\## Fix
    \\
    \\- Call `fold_brief` before the summary.
    \\
;

const A_ZIG =
    "const std = @import(\"std\");\n\npub fn fold_brief() void {}\npub fn other() void {}\n";

/// A tree with a source file and three files in the lessons folder, a project.db in memory
/// with its search index, and an arena.
const Fixture = struct {
    tmp: testing.TmpDir,
    top: []const u8,
    db: Db,
    arena_state: std.heap.ArenaAllocator,

    fn init(fixture: *Fixture) !void {
        fixture.tmp = testing.tmpDir(.{});
        errdefer fixture.tmp.cleanup();
        const dir = fixture.tmp.dir;
        const io = testing.io;
        try dir.createDirPath(io, "src");
        try dir.createDirPath(io, "docs/lessons/codemode");
        try dir.createDirPath(io, "docs/lessons/misc");
        try dir.writeFile(io, .{ .sub_path = "src/a.zig", .data = A_ZIG });
        try dir.writeFile(io, .{ .sub_path = "docs/lessons/codemode/fold.md", .data = LESSON_MD });
        try dir.writeFile(io, .{
            .sub_path = "docs/lessons/misc/loose.md",
            .data = "# Loose note\n\nSome words without sections about quokka.\n",
        });
        try dir.writeFile(io, .{ .sub_path = "docs/lessons/README.md", .data = "# Lessons\n" });
        fixture.arena_state = .init(testing.allocator);
        errdefer fixture.arena_state.deinit();
        fixture.top = try dir.realPathFileAlloc(io, ".", fixture.arena_state.allocator());
        var refusal: store_module.Refusal = .{};
        fixture.db = try store_module.open(.project, ":memory:", .read_write, &refusal);
    }

    fn deinit(fixture: *Fixture) void {
        fixture.db.close();
        fixture.arena_state.deinit();
        fixture.tmp.cleanup();
    }

    fn arena(fixture: *Fixture) Allocator {
        return fixture.arena_state.allocator();
    }

    /// A store of the tree, synced.
    fn store(fixture: *Fixture) !Store {
        const index = try search.prepare(fixture.arena(), fixture.db);
        var s = try open(fixture.db, index, testing.io, fixture.top, lesson.DEFAULT_DIR, null);
        _ = try sync(testing.allocator, fixture.arena(), &s);
        return s;
    }

    fn fold(fixture: *Fixture, s: *const Store) !Lesson {
        const rows = try load(fixture.arena(), s, .{ .md_path = "docs/lessons/codemode/fold.md" });
        try testing.expectEqual(1, rows.len);
        return rows[0];
    }
};

test "lesson store: sync imports each lesson file; README is no lesson" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const index = try search.prepare(fixture.arena(), fixture.db);
    var s = try open(fixture.db, index, testing.io, fixture.top, lesson.DEFAULT_DIR, null);
    try testing.expectEqual(2, try sync(testing.allocator, fixture.arena(), &s));
}

/// Counts the live bytes of `parent` and keeps their peak.
const PeakAllocator = struct {
    parent: Allocator,
    live: usize = 0,
    peak: usize = 0,

    fn allocator(counter: *PeakAllocator) Allocator {
        return .{
            .ptr = counter,
            .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free },
        };
    }

    fn change(counter: *PeakAllocator, old_len: usize, new_len: usize) void {
        counter.live = counter.live - old_len + new_len;
        counter.peak = @max(counter.peak, counter.live);
    }

    fn alloc(
        context: *anyopaque,
        len: usize,
        alignment: std.mem.Alignment,
        ret_addr: usize,
    ) ?[*]u8 {
        const counter: *PeakAllocator = @ptrCast(@alignCast(context));
        const out = counter.parent.rawAlloc(len, alignment, ret_addr) orelse return null;
        counter.change(0, len);
        return out;
    }

    fn resize(
        context: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        ret_addr: usize,
    ) bool {
        const counter: *PeakAllocator = @ptrCast(@alignCast(context));
        if (!counter.parent.rawResize(memory, alignment, new_len, ret_addr)) return false;
        counter.change(memory.len, new_len);
        return true;
    }

    fn remap(
        context: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        ret_addr: usize,
    ) ?[*]u8 {
        const counter: *PeakAllocator = @ptrCast(@alignCast(context));
        const out = counter.parent.rawRemap(
            memory,
            alignment,
            new_len,
            ret_addr,
        ) orelse return null;
        counter.change(memory.len, new_len);
        return out;
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const counter: *PeakAllocator = @ptrCast(@alignCast(context));
        counter.parent.rawFree(memory, alignment, ret_addr);
        counter.change(memory.len, 0);
    }
};

test "lesson store: the first sync of many files holds one file's work at a time" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const files = 64;
    const file_bytes = 128 << 10;
    const line = "the quokka bulk lesson holds many words on every line of it\n";
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(testing.allocator);
    try fixture.tmp.dir.createDirPath(testing.io, "docs/lessons/bulk");
    for (0..files) |n| {
        data.clearRetainingCapacity();
        try data.print(testing.allocator, "# Bulk lesson {d}\n\n", .{n});
        while (data.items.len + line.len <= file_bytes)
            try data.appendSlice(testing.allocator, line);
        const name = try fixture.arena().print("docs/lessons/bulk/b{d}.md", .{n});
        try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = data.items });
    }
    var counter: PeakAllocator = .{ .parent = testing.allocator };
    const counted = counter.allocator();
    var arena_state: std.heap.ArenaAllocator = .init(counted);
    defer arena_state.deinit();
    const index = try search.prepare(counted, fixture.db);
    var s = try open(fixture.db, index, testing.io, fixture.top, lesson.DEFAULT_DIR, null);
    try testing.expectEqual(files + 2, try sync(counted, arena_state.allocator(), &s));
    // The files hold 8 MiB. Without the reset per file the peak grows with their count; with
    // it, the peak is one file's bytes, chunks, terms and fields (about 2 MiB here).
    try testing.expect(counter.peak < 24 * file_bytes);
}

test "lesson store: a sync of unchanged files imports nothing" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var s = try fixture.store();
    try testing.expectEqual(0, try sync(testing.allocator, fixture.arena(), &s));
}

test "lesson store: an imported lesson has its fields, dates and cited path" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const s = try fixture.store();
    const l = try fixture.fold(&s);
    try testing.expectEqualStrings("codemode", l.topic);
    try testing.expectEqualStrings("Call `fold_brief` before the summary.", l.fix);
    try testing.expect(l.created > 0 and l.updated > 0);
    try testing.expectEqual(1, l.paths.len);
    try testing.expectEqualStrings("src/a.zig", l.paths[0]);
}

test "lesson store: a symbol in backticks is a candidate until a refresh checks it" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const s = try fixture.store();
    const l = try fixture.fold(&s);
    try testing.expectEqualStrings("src/a.zig#?fold_brief", l.symbols[0]);
    const checked = (try get(fixture.arena(), &s, l.id, 1)).?;
    try testing.expectEqualStrings("src/a.zig#fold_brief", checked.symbols[0]);
}

test "lesson store: a file without sections needs trimming" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const s = try fixture.store();
    const rows = try load(fixture.arena(), &s, .{ .md_path = "docs/lessons/misc/loose.md" });
    try testing.expect(rows[0].needs_trim);
}

test "lesson store: about= finds a lesson by its words, and none for other words" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const s = try fixture.store();
    const hits = try find(fixture.arena(), &s, .{ .about = "fold brief" }, 1);
    try testing.expectEqual(1, hits.len);
    try testing.expectEqual(
        0,
        (try find(fixture.arena(), &s, .{ .about = "zebra giraffe" }, 1)).len,
    );
}

test "lesson store: the file, symbol and topic filters" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const s = try fixture.store();
    const arena = fixture.arena();
    try testing.expectEqual(1, (try find(arena, &s, .{ .file = "src/a.zig" }, 1)).len);
    try testing.expectEqual(1, (try find(arena, &s, .{ .file = "src" }, 1)).len);
    try testing.expectEqual(1, (try find(arena, &s, .{ .symbol = "fold_brief" }, 1)).len);
    try testing.expectEqual(1, (try find(arena, &s, .{ .topic = "misc" }, 1)).len);
    try testing.expectEqual(2, (try find(arena, &s, .{}, 1)).len);
}

test "lesson store: a removed symbol makes the lesson stale" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const s = try fixture.store();
    const arena = fixture.arena();
    const l = try fixture.fold(&s);
    _ = try get(arena, &s, l.id, 1);
    try fixture.tmp.dir.writeFile(
        testing.io,
        .{ .sub_path = "src/a.zig", .data = "pub fn other() void {}\n" },
    );
    const g = (try get(arena, &s, l.id, 2)).?;
    try testing.expectEqualStrings(
        "symbol fold_brief (src/a.zig) no longer exists; cites 1 file: src/a.zig",
        try lesson.cites_line(arena, g),
    );
}

test "lesson store: a removed file is a missing path" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const s = try fixture.store();
    const arena = fixture.arena();
    const l = try fixture.fold(&s);
    try fixture.tmp.dir.deleteFile(testing.io, "src/a.zig");
    const g = (try get(arena, &s, l.id, 2)).?;
    try testing.expect(lesson.stale(g));
    try testing.expectEqualStrings(
        "cites 1 file, 1 missing: src/a.zig",
        try lesson.cites_line(arena, g),
    );
}

test "lesson store: a write over the caps is refused with the field to cut" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var s = try fixture.store();
    const long: [400]u8 = @splat('x');
    const written = try write(fixture.arena(), &s, .{
        .topic = "testing",
        .symptom = &long,
        .cause = "c",
        .fix = "f",
        .set = .initMany(&.{ .topic, .symptom, .cause, .fix }),
    }, 5);
    try testing.expect(std.mem.startsWith(
        u8,
        written.refused,
        "lesson: symptom is 400 bytes, at most 300: cut symptom",
    ));
}

test "lesson store: a write that cites a missing file is refused" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var s = try fixture.store();
    const written = try write(fixture.arena(), &s, .{
        .topic = "testing",
        .symptom = "s",
        .cause = "c",
        .fix = "f",
        .cites = &.{"src/nowhere.zig"},
        .set = .initMany(&.{ .topic, .symptom, .cause, .fix, .cites }),
    }, 5);
    try testing.expectEqualStrings(
        "lesson: cite src/nowhere.zig does not exist in this tree",
        written.refused,
    );
}

test "lesson store: a write that cites a name its file does not define is refused" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var s = try fixture.store();
    const written = try write(fixture.arena(), &s, .{
        .topic = "testing",
        .symptom = "s",
        .cause = "c",
        .fix = "f",
        .cites = &.{"src/a.zig:gone"},
        .set = .initMany(&.{ .topic, .symptom, .cause, .fix, .cites }),
    }, 5);
    try testing.expectEqualStrings(
        "lesson: src/a.zig defines no gone; cite the path alone or the name it has now",
        written.refused,
    );
}

test "lesson store: a new lesson needs its topic, symptom, cause and fix" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var s = try fixture.store();
    const written = try write(
        fixture.arena(),
        &s,
        .{ .topic = "testing", .set = .initMany(&.{.topic}) },
        5,
    );
    try testing.expectEqualStrings(
        "lesson: symptom is required (a new lesson: topic, title, symptom, cause, fix, cites)",
        written.refused,
    );
}

test "lesson store: a topic is lowercase letters, digits and dashes" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var s = try fixture.store();
    const written = try write(fixture.arena(), &s, .{
        .topic = "Bad Topic",
        .symptom = "s",
        .cause = "c",
        .fix = "f",
        .set = .initMany(&.{ .topic, .symptom, .cause, .fix }),
    }, 5);
    try testing.expect(
        std.mem.startsWith(u8, written.refused, "lesson: topic \"Bad Topic\": lowercase letters"),
    );
}

test "lesson store: verified=true stamps the tree's HEAD, and is refused without one" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var s = try fixture.store();
    const arena = fixture.arena();
    const l = try fixture.fold(&s);
    // The test tree lies in this repository's cache when the tests run in a checkout.
    const head = try git(
        arena,
        testing.io,
        fixture.top,
        &.{ "rev-parse", "--short=8", "--verify", "-q", "HEAD" },
        GIT_OUT_MAX,
    );
    const written = try write(arena, &s, .{ .id = l.id, .verified = true }, 5);
    if (head) |commit| {
        try testing.expectEqualStrings(
            std.mem.trim(u8, commit, SPACE),
            (try get(arena, &s, l.id, 6)).?.verified,
        );
    } else {
        try testing.expectEqualStrings(
            "lesson: verified=true needs a commit (no HEAD in this tree)",
            written.refused,
        );
    }
}

test "lesson store: lessons off refuse a write" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var s = try open(fixture.db, null, testing.io, fixture.top, "", null);
    const written = try write(fixture.arena(), &s, .{ .topic = "t" }, 5);
    try testing.expectEqualStrings(
        "lesson: lessons are off in this project (setting \"lessons\")",
        written.refused,
    );
}

const QUOKKA: Input = .{
    .topic = "testing",
    .title = "Quokka leaks",
    .symptom = "quokka test leaks 2 allocations",
    .cause = "the arena is not freed",
    .fix = "free the arena\ndefer it",
    .cites = &.{"src/a.zig:other"},
    .set = .initMany(&.{ .topic, .title, .symptom, .cause, .fix, .cites }),
};

test "lesson store: a write saves the compact file and its row" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var s = try fixture.store();
    const arena = fixture.arena();
    const saved = (try write(arena, &s, QUOKKA, 7)).saved;
    try testing.expectEqualStrings(
        try arena.print("lesson {d} saved: docs/lessons/testing/quokka-leaks.md", .{saved.id}),
        saved.text,
    );
    const md = try fixture.tmp.dir.readFileAlloc(
        testing.io,
        "docs/lessons/testing/quokka-leaks.md",
        arena,
        .limited(FILE_MAX),
    );
    try testing.expect(std.mem.find(u8, md, "- `src/a.zig`: `other`\n") != null);
    const w = (try get(arena, &s, saved.id, 8)).?;
    try testing.expectEqualStrings("free the arena\ndefer it", w.fix);
    try testing.expectEqualStrings("src/a.zig#other", w.symbols[0]);
}

test "lesson store: a written lesson is found by its words" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var s = try fixture.store();
    const arena = fixture.arena();
    _ = (try write(arena, &s, QUOKKA, 7)).saved;
    try testing.expectEqual(1, (try find(arena, &s, .{ .about = "quokka leaks" }, 9)).len);
}

test "lesson store: a second lesson of the same title gets the next file name" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var s = try fixture.store();
    const arena = fixture.arena();
    _ = (try write(arena, &s, QUOKKA, 7)).saved;
    const second = (try write(arena, &s, QUOKKA, 8)).saved;
    try testing.expect(std.mem.endsWith(u8, second.text, "docs/lessons/testing/quokka-leaks-2.md"));
}

test "lesson store: a plain edit of a written file is imported again" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var s = try fixture.store();
    const arena = fixture.arena();
    const saved = (try write(arena, &s, QUOKKA, 7)).saved;
    const path = "docs/lessons/testing/quokka-leaks.md";
    const md = try fixture.tmp.dir.readFileAlloc(testing.io, path, arena, .limited(FILE_MAX));
    const edited = try std.mem.replaceOwned(
        u8,
        arena,
        md,
        "the arena is not freed",
        "the pool is not freed",
    );
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = edited });
    var again = try open(fixture.db, s.index, testing.io, fixture.top, lesson.DEFAULT_DIR, null);
    _ = try sync(testing.allocator, arena, &again);
    const w = (try get(arena, &again, saved.id, 10)).?;
    try testing.expectEqualStrings("the pool is not freed", w.cause);
}

test "lesson store: a cite new in the caller's checkout is accepted there" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var s = try fixture.store();
    const arena = fixture.arena();
    const dir = fixture.tmp.dir;
    try dir.createDirPath(testing.io, "wt/src");
    try dir.writeFile(
        testing.io,
        .{ .sub_path = "wt/src/fresh.zig", .data = "pub fn fresh() void {}\n" },
    );
    var input: Input = .{
        .topic = "testing",
        .title = "Fresh cite",
        .symptom = "s",
        .cause = "c",
        .fix = "f",
        .cites = &.{"src/fresh.zig:fresh"},
        .set = .initMany(&.{ .topic, .title, .symptom, .cause, .fix, .cites }),
    };
    try testing.expect((try write(arena, &s, input, 11)) == .refused);
    input.checkout = try arena.print("{s}/wt", .{fixture.top});
    try testing.expect((try write(arena, &s, input, 11)) == .saved);
}

test "lesson store: since is a day or an age in days" {
    try testing.expectEqual(lesson.parse_day("2026-11-01"), parse_since("2026-11-01", 0));
    try testing.expectEqual(10 * MS_PER_DAY - 3 * MS_PER_DAY, parse_since("3d", 10 * MS_PER_DAY));
    try testing.expectEqual(null, parse_since("1.5d", 0));
    try testing.expectEqual(null, parse_since("soon", 0));
}

test "lesson store: a path is made relative to the tree" {
    try testing.expectEqualStrings("src/a.zig", rel_of("/t", "/t/src/a.zig"));
    try testing.expectEqualStrings("src", rel_of("/t", "./src/"));
    try testing.expectEqualStrings("/tx/a", rel_of("/t", "/tx/a"));
}
