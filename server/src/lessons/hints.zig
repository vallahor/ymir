//! The lesson hint after a result: a lesson whose symptom matches a failed bash, check or
//! codemode result joins that result as one line, at most once per lesson per session. A
//! lesson that only cites a file a call names gets no line: lessons{file=} finds those. The
//! lessons and their signatures are read at the first failure and again after an edit of a
//! lesson file.

const Hints = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const lesson = @import("lesson.zig");
const store = @import("store.zig");
const match = @import("match.zig");
const sqlite = @import("../store/sqlite.zig");
const Clock = @import("../clock.zig").Clock;

gpa: Allocator,
io: std.Io,
clock: Clock,
/// project.db: the lesson table; null: no lesson line.
db: ?sqlite.Db,
/// The project root, absolute: the lessons folder is under it.
top: []const u8,
/// The lessons and their signatures once read; their memory.
cache: std.heap.ArenaAllocator,
loaded: bool = false,
cites: []const Cite = &.{},
signatures: []const []const []const u8 = &.{},
/// The lessons cited in this session.
seen: std.AutoHashMapUnmanaged(i64, void) = .empty,

/// Lessons one session cites at most: past it no line comes.
pub const SEEN_MAX: u32 = 256;

/// The calls the hint reads: an edit of a lesson file, a failure of the others.
const Tool = enum { edit, write, bash, check, codemode };

const Cite = struct { id: i64, created: i64, title: []const u8 };

pub fn init(gpa: Allocator, io: std.Io, clock: Clock, db: ?sqlite.Db, top: []const u8) Hints {
    return .{ .gpa = gpa, .io = io, .clock = clock, .db = db, .top = top, .cache = .init(gpa) };
}

pub fn deinit(hints: *Hints) void {
    hints.cache.deinit();
    hints.seen.deinit(hints.gpa);
    hints.* = undefined;
}

/// The lesson line of call `name` and its result `text`; "" when none.
pub fn hint(
    hints: *Hints,
    arena: Allocator,
    name: []const u8,
    args_json: []const u8,
    text: []const u8,
    failed: bool,
) Allocator.Error![]const u8 {
    const db = hints.db orelse return "";
    const tool = std.meta.stringToEnum(Tool, name) orelse return "";
    switch (tool) {
        .edit, .write => {
            if (!failed and try edits_lesson(arena, hints.top, args_json)) hints.reset();
            return "";
        },
        .bash, .check, .codemode => {
            if (!failed) return "";
            return hints.error_line(arena, db, text) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => |other| {
                    std.log.debug("lesson hint: the lesson store failed: {t}", .{other});
                    return "";
                },
            };
        },
    }
}

/// The next failure reads the lessons again.
fn reset(hints: *Hints) void {
    _ = hints.cache.reset(.free_all);
    hints.loaded = false;
    hints.cites = &.{};
    hints.signatures = &.{};
}

/// The line of the lesson that `text` matches best, when it matches well enough, was not
/// cited in this session and is not stale (its cites are checked now).
fn error_line(
    hints: *Hints,
    arena: Allocator,
    db: sqlite.Db,
    text: []const u8,
) store.Error![]const u8 {
    if (hints.seen.count() >= SEEN_MAX) return "";
    if (!hints.loaded) try hints.load(db);
    const found = try match.error_match(arena, hints.signatures, text);
    if (!found.ok) return "";
    const cite = hints.cites[found.best.?];
    if (hints.seen.contains(cite.id)) return "";
    const s = try store.open(db, null, hints.io, hints.top, lesson.DEFAULT_DIR, null);
    try store.refresh(arena, &s, &.{cite.id}, hints.clock.wall_ms(), store.REFRESH_BUDGET_MS);
    const rows = try store.load(arena, &s, .{ .id = cite.id });
    if (rows.len != 1 or lesson.stale(rows[0])) return "";
    try hints.seen.put(hints.gpa, cite.id, {});
    return line(arena, rows[0].id, rows[0].created, rows[0].title);
}

/// Reads the lessons of the tree (after a sync with its files) and their signatures. A
/// failed read is not tried again before the next lesson edit.
fn load(hints: *Hints, db: sqlite.Db) store.Error!void {
    hints.loaded = true;
    const cache = hints.cache.allocator();
    var s = try store.open(db, null, hints.io, hints.top, lesson.DEFAULT_DIR, null);
    _ = try store.sync(hints.gpa, cache, &s);
    const rows = try store.load(cache, &s, .all);
    const cites = try cache.alloc(Cite, rows.len);
    for (rows, cites) |row, *cite| cite.* = .{
        .id = row.id,
        .created = row.created,
        .title = row.title,
    };
    hints.signatures = try match.signatures(cache, rows);
    hints.cites = cites;
}

/// "lesson 3 (2026-11-09): Title · lessons{id=3}".
pub fn line(arena: Allocator, id: i64, created: i64, title: []const u8) Allocator.Error![]const u8 {
    return arena.print(
        "lesson {d} ({s}): {s} · lessons{{id={d}}}",
        .{ id, try lesson.day(arena, created), title, id },
    );
}

/// The call's `path` is a Markdown file in the lessons folder.
fn edits_lesson(arena: Allocator, top: []const u8, args_json: []const u8) Allocator.Error!bool {
    const value = std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        args_json,
        .{},
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    if (value != .object) return false;
    const path = value.object.get("path") orelse return false;
    if (path != .string) return false;
    const relative = store.rel_of(top, path.string);
    return std.mem.startsWith(
        u8,
        relative,
        lesson.DEFAULT_DIR ++ "/",
    ) and std.mem.endsWith(u8, relative, ".md");
}

// ---- tests --------------------------------------------------------------------------------

const testing = std.testing;
const store_module = @import("../store/store.zig");
const FakeClock = @import("../clock.zig").FakeClock;

const ATLAS: store.Input = .{
    .topic = "render",
    .title = "Atlas overflow",
    .symptom = "quokka renderer glyph atlas overflowed beyond texture bounds",
    .cause = "the atlas never grows",
    .fix = "grow the atlas",
    .cites = &.{"src/a.zig"},
    .set = .initMany(&.{ .topic, .title, .symptom, .cause, .fix, .cites }),
};
const ATLAS_FAILURE = "ok\nerror: quokka renderer glyph atlas overflowed texture\n";

const ORBIT: store.Input = .{
    .topic = "physics",
    .title = "Orbit drift",
    .symptom = "wombat integrator orbit drifted past perihelion tolerance window",
    .cause = "the step is too large",
    .fix = "halve the step",
    .cites = &.{"src/b.zig"},
    .set = .initMany(&.{ .topic, .title, .symptom, .cause, .fix, .cites }),
};
const ORBIT_FAILURE = "error: wombat integrator orbit drifted past perihelion\n";

/// A tree with two source files and a lessons folder, project.db in memory, an arena.
const Fixture = struct {
    tmp: testing.TmpDir,
    top: []const u8,
    db: sqlite.Db,
    arena_state: std.heap.ArenaAllocator,
    clock: FakeClock = .{ .wall = 1767323100000 },

    fn init(fixture: *Fixture) !void {
        fixture.* = .{
            .tmp = testing.tmpDir(.{}),
            .top = "",
            .db = undefined,
            .arena_state = .init(testing.allocator),
        };
        errdefer fixture.arena_state.deinit();
        errdefer fixture.tmp.cleanup();
        const io = testing.io;
        try fixture.tmp.dir.createDirPath(io, "src");
        try fixture.tmp.dir.writeFile(
            io,
            .{ .sub_path = "src/a.zig", .data = "pub fn a() void {}\n" },
        );
        try fixture.tmp.dir.writeFile(
            io,
            .{ .sub_path = "src/b.zig", .data = "pub fn b() void {}\n" },
        );
        fixture.top = try fixture.tmp.dir.realPathFileAlloc(
            io,
            ".",
            fixture.arena_state.allocator(),
        );
        var refusal: store_module.Refusal = .{};
        fixture.db = try store_module.open(.project, ":memory:", .read_write, &refusal);
    }

    fn deinit(fixture: *Fixture) void {
        fixture.db.close();
        fixture.arena_state.deinit();
        fixture.tmp.cleanup();
    }

    fn write(fixture: *Fixture, input: store.Input) !i64 {
        const arena = fixture.arena_state.allocator();
        var s = try store.open(fixture.db, null, testing.io, fixture.top, lesson.DEFAULT_DIR, null);
        return (try store.write(arena, &s, input, fixture.clock.wall)).saved.id;
    }
};

test "lesson hints: a failure that matches a lesson gets its line once per session" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const id = try fixture.write(ATLAS);
    var hints: Hints = .init(
        testing.allocator,
        testing.io,
        fixture.clock.clock(),
        fixture.db,
        fixture.top,
    );
    defer hints.deinit();
    const want = try line(arena, id, fixture.clock.wall, "Atlas overflow");
    try testing.expectEqualStrings(want, try hints.hint(arena, "bash", "{}", ATLAS_FAILURE, true));
    // Once per lesson per session.
    try testing.expectEqualStrings("", try hints.hint(arena, "bash", "{}", ATLAS_FAILURE, true));
}

test "lesson hints: a call that worked, a text with few signature words and no store get no line" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    _ = try fixture.write(ATLAS);
    var hints: Hints = .init(
        testing.allocator,
        testing.io,
        fixture.clock.clock(),
        fixture.db,
        fixture.top,
    );
    defer hints.deinit();
    try testing.expectEqualStrings("", try hints.hint(arena, "bash", "{}", ATLAS_FAILURE, false));
    try testing.expectEqualStrings(
        "",
        try hints.hint(arena, "codemode", "{}", "error: quokka atlas\n", true),
    );
    // A read names no failure.
    try testing.expectEqualStrings("", try hints.hint(arena, "read", "{}", ATLAS_FAILURE, true));
    var off: Hints = .init(testing.allocator, testing.io, fixture.clock.clock(), null, fixture.top);
    defer off.deinit();
    try testing.expectEqualStrings("", try off.hint(arena, "bash", "{}", ATLAS_FAILURE, true));
}

test "lesson hints: a lesson whose cited file is gone gets no line" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    _ = try fixture.write(ORBIT);
    try fixture.tmp.dir.deleteFile(testing.io, "src/b.zig");
    var hints: Hints = .init(
        testing.allocator,
        testing.io,
        fixture.clock.clock(),
        fixture.db,
        fixture.top,
    );
    defer hints.deinit();
    try testing.expectEqualStrings("", try hints.hint(arena, "check", "{}", ORBIT_FAILURE, true));
}

test "lesson hints: an edit of a lesson file reads the lessons again" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    _ = try fixture.write(ATLAS);
    var hints: Hints = .init(
        testing.allocator,
        testing.io,
        fixture.clock.clock(),
        fixture.db,
        fixture.top,
    );
    defer hints.deinit();
    try testing.expectEqualStrings("", try hints.hint(arena, "bash", "{}", ORBIT_FAILURE, true));
    const id = try fixture.write(ORBIT);
    // The lessons were read before the new lesson: no line yet.
    try testing.expectEqualStrings("", try hints.hint(arena, "bash", "{}", ORBIT_FAILURE, true));
    // An edit of a file outside the lessons folder keeps them.
    _ = try hints.hint(arena, "edit", "{\"path\":\"src/a.zig\"}", "ok", false);
    try testing.expectEqualStrings("", try hints.hint(arena, "bash", "{}", ORBIT_FAILURE, true));
    const path = try arena.print(
        "{{\"path\":\"{s}/" ++ lesson.DEFAULT_DIR ++ "/physics/orbit-drift.md\"}}",
        .{fixture.top},
    );
    _ = try hints.hint(arena, "edit", path, "ok", false);
    try testing.expectEqualStrings(
        try line(arena, id, fixture.clock.wall, "Orbit drift"),
        try hints.hint(arena, "bash", "{}", ORBIT_FAILURE, true),
    );
}
