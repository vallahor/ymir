//! The lesson hint after a result: up to two distinct lessons whose symptoms match a failed
//! bash, check or codemode result join that result as compact lines, at most once per lesson per
//! fold window. A lesson that only cites a file a call names gets no line: lessons{file=} finds
//! those. The lessons and their signatures are read at the first failure and again after an edit
//! of a lesson file.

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
/// The lessons cited in this fold window.
seen: std.AutoHashMapUnmanaged(i64, void) = .empty,

/// Lessons one fold window cites at most: past it no line comes.
pub const SEEN_MAX: u32 = 256;
/// Maximum bytes kept for a compact single-line fix preview (cut on a UTF-8 boundary).
pub const FIX_PREVIEW_MAX = 120;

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

/// Clears the seen set on context fold while keeping the loaded signature cache intact.
pub fn on_fold(hints: *Hints) void {
    hints.seen.clearRetainingCapacity();
}

/// The next failure reads the lessons again.
fn reset(hints: *Hints) void {
    _ = hints.cache.reset(.free_all);
    hints.loaded = false;
    hints.cites = &.{};
    hints.signatures = &.{};
}

/// Up to `match.TOP_N` distinct lines of lessons that `text` matches well enough, were not cited
/// in this fold window and are not stale (their cites are checked now), joined by "\n".
fn error_line(
    hints: *Hints,
    arena: Allocator,
    db: sqlite.Db,
    text: []const u8,
) store.Error![]const u8 {
    if (hints.seen.count() >= SEEN_MAX) return "";
    if (!hints.loaded) try hints.load(db);
    const found = try match.error_matches(
        arena,
        hints.signatures,
        text,
        .{ .limit = match.CANDIDATES_MAX },
    );
    if (found.len == 0) return "";
    const s = try store.open(db, null, hints.io, hints.top, lesson.DEFAULT_DIR, null);
    var lines: [match.TOP_N][]const u8 = undefined;
    var keys: [match.TOP_N][]const u8 = undefined;
    var count: u32 = 0;
    for (found.slice()) |candidate| {
        if (count >= match.TOP_N or hints.seen.count() >= SEEN_MAX) break;
        const cite = hints.cites[candidate.best.?];
        if (hints.seen.contains(cite.id)) continue;
        try store.refresh(arena, &s, &.{cite.id}, hints.clock.wall_ms(), store.REFRESH_BUDGET_MS);
        const rows = try store.load(arena, &s, .{ .id = cite.id });
        if (rows.len != 1 or lesson.stale(rows[0])) continue;
        const key = try dedupe_key(arena, rows[0].topic, rows[0].title);
        if (has_key(keys[0..count], key)) continue;
        try hints.seen.put(hints.gpa, rows[0].id, {});
        lines[count] = try line(arena, rows[0].id, rows[0].created, rows[0].title, rows[0].fix);
        keys[count] = key;
        count += 1;
    }
    if (count == 0) return "";
    if (count == 1) return lines[0];
    return std.mem.join(arena, "\n", lines[0..count]);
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

/// "lesson 3 (2026-11-09): Title — fix · lessons{id=3}" when `fix` has text;
/// "lesson 3 (2026-11-09): Title · lessons{id=3}" when `fix` is empty.
pub fn line(
    arena: Allocator,
    id: i64,
    created: i64,
    title: []const u8,
    fix: []const u8,
) Allocator.Error![]const u8 {
    const day = try lesson.day(arena, created);
    const preview = try fix_preview(arena, fix);
    if (preview.len == 0) {
        return arena.print("lesson {d} ({s}): {s} · lessons{{id={d}}}", .{ id, day, title, id });
    }
    return arena.print(
        "lesson {d} ({s}): {s} — {s} · lessons{{id={d}}}",
        .{ id, day, title, preview, id },
    );
}

/// First non-empty line of `fix`, trimmed, collapsed to a single line and capped at
/// `FIX_PREVIEW_MAX` bytes on a UTF-8 codepoint boundary.
pub fn fix_preview(arena: Allocator, fix: []const u8) Allocator.Error![]const u8 {
    const first = first_non_empty_line(fix);
    if (first.len == 0) return "";
    var out: std.ArrayList(u8) = .empty;
    var need_space = false;
    for (first) |c| {
        if (is_horizontal_space(c)) {
            need_space = out.items.len > 0;
            continue;
        }
        if (need_space) {
            try out.append(arena, ' ');
            need_space = false;
        }
        try out.append(arena, c);
    }
    const single = out.items;
    if (single.len <= FIX_PREVIEW_MAX) return single;
    const cut = utf8_floor(single, FIX_PREVIEW_MAX);
    return std.mem.trimEnd(u8, single[0..cut], " ");
}

fn first_non_empty_line(text: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const trimmed = std.mem.trim(u8, raw, " \t\r\x0b\x0c");
        if (trimmed.len > 0) return trimmed;
    }
    return "";
}

fn is_horizontal_space(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r' or c == '\x0b' or c == '\x0c';
}

fn utf8_floor(text: []const u8, max_bytes: usize) usize {
    if (text.len <= max_bytes) return text.len;
    var end = max_bytes;
    while (end > 0 and (text[end] & 0xc0) == 0x80) end -= 1;
    return end;
}

/// Normalized `topic + title` key for slot deduplication: ASCII-lowercased, punctuation and
/// whitespace runs collapsed to single spaces, separated by NUL so fields cannot bleed.
fn dedupe_key(arena: Allocator, topic: []const u8, title: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try append_normalized(arena, &out, topic);
    try out.append(arena, 0);
    try append_normalized(arena, &out, title);
    return out.items;
}

fn append_normalized(
    arena: Allocator,
    out: *std.ArrayList(u8),
    text: []const u8,
) Allocator.Error!void {
    var need_space = false;
    var wrote_any = false;
    for (text) |c| {
        if (c >= 0x80 or std.ascii.isAlphanumeric(c)) {
            if (need_space and wrote_any) try out.append(arena, ' ');
            need_space = false;
            wrote_any = true;
            try out.append(arena, if (c < 0x80) std.ascii.toLower(c) else c);
        } else {
            need_space = true;
        }
    }
}

fn has_key(keys: []const []const u8, candidate: []const u8) bool {
    for (keys) |existing| {
        if (std.mem.eql(u8, existing, candidate)) return true;
    }
    return false;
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
    const want = try line(arena, id, fixture.clock.wall, "Atlas overflow", ATLAS.fix);
    try testing.expectEqualStrings(want, try hints.hint(arena, "bash", "{}", ATLAS_FAILURE, true));
    // Once per lesson per fold window.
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
        try line(arena, id, fixture.clock.wall, "Orbit drift", ORBIT.fix),
        try hints.hint(arena, "bash", "{}", ORBIT_FAILURE, true),
    );
}

test "lesson hints: on_fold clears seen and resurfaces while keeping signature cache" {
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
    const want = try line(arena, id, fixture.clock.wall, ATLAS.title, ATLAS.fix);
    // Pre-fold: fires once, repeat does not spam.
    try testing.expectEqualStrings(want, try hints.hint(arena, "bash", "{}", ATLAS_FAILURE, true));
    try testing.expectEqualStrings("", try hints.hint(arena, "bash", "{}", ATLAS_FAILURE, true));
    const sigs_ptr = hints.signatures.ptr;
    const sigs_len = hints.signatures.len;
    try testing.expect(hints.loaded);
    // Fold clears seen without discarding the loaded signature cache.
    hints.on_fold();
    try testing.expect(hints.loaded);
    try testing.expectEqual(sigs_ptr, hints.signatures.ptr);
    try testing.expectEqual(sigs_len, hints.signatures.len);
    // Post-fold: resurfaces once, then suppresses repeats again.
    try testing.expectEqualStrings(want, try hints.hint(arena, "bash", "{}", ATLAS_FAILURE, true));
    try testing.expectEqualStrings("", try hints.hint(arena, "bash", "{}", ATLAS_FAILURE, true));
}

test "lesson hints: top-2 distinct matching lessons surface in ranked order" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const atlas_id = try fixture.write(ATLAS);
    const orbit_id = try fixture.write(ORBIT);
    var hints: Hints = .init(
        testing.allocator,
        testing.io,
        fixture.clock.clock(),
        fixture.db,
        fixture.top,
    );
    defer hints.deinit();
    // ATLAS matches 6/7 (0.857); ORBIT matches 5/7 (0.714): ATLAS ranks first, ORBIT second.
    const combined =
        "error: quokka renderer glyph atlas overflowed beyond texture\n" ++
        "error: wombat integrator orbit drifted perihelion\n";
    const want = try std.mem.join(arena, "\n", &.{
        try line(arena, atlas_id, fixture.clock.wall, ATLAS.title, ATLAS.fix),
        try line(arena, orbit_id, fixture.clock.wall, ORBIT.title, ORBIT.fix),
    });
    try testing.expectEqualStrings(want, try hints.hint(arena, "bash", "{}", combined, true));
    // Both surfaced lessons are recorded in seen.
    try testing.expectEqualStrings("", try hints.hint(arena, "bash", "{}", combined, true));
    // After fold both resurface in the same ranked order.
    hints.on_fold();
    try testing.expectEqualStrings(want, try hints.hint(arena, "bash", "{}", combined, true));
}

test "lesson hints: dedupe guard skips duplicate topic+title so distinct 3rd lesson takes slot 2" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const first_id = try fixture.write(.{
        .topic = "render",
        .title = "Atlas overflow",
        .symptom = "quokka renderer glyph atlas overflowed beyond texture bounds",
        .cause = "the atlas never grows",
        .fix = "grow the atlas",
        .cites = &.{"src/a.zig"},
        .set = .initMany(&.{ .topic, .title, .symptom, .cause, .fix, .cites }),
    });
    // Same normalized topic+title with different case/punctuation, higher score than ORBIT.
    _ = try fixture.write(.{
        .topic = "render",
        .title = "  atlas-overflow! ",
        .symptom = "quokka renderer glyph atlas overflowed beyond texture",
        .cause = "atlas cap too small",
        .fix = "double atlas cap",
        .cites = &.{"src/a.zig"},
        .set = .initMany(&.{ .topic, .title, .symptom, .cause, .fix, .cites }),
    });
    try testing.expectEqualStrings(
        try dedupe_key(arena, "render", "Atlas overflow"),
        try dedupe_key(arena, "Render ", "  atlas-overflow! "),
    );
    const third_id = try fixture.write(ORBIT);
    var hints: Hints = .init(
        testing.allocator,
        testing.io,
        fixture.clock.clock(),
        fixture.db,
        fixture.top,
    );
    defer hints.deinit();
    // Both Atlas lessons score >= 0.857; Orbit scores 0.714 (rank 3). Dedupe skips duplicate #2.
    const combined =
        "error: quokka renderer glyph atlas overflowed beyond texture bounds\n" ++
        "error: wombat integrator orbit drifted perihelion\n";
    const want = try std.mem.join(arena, "\n", &.{
        try line(arena, first_id, fixture.clock.wall, "Atlas overflow", "grow the atlas"),
        try line(arena, third_id, fixture.clock.wall, ORBIT.title, ORBIT.fix),
    });
    try testing.expectEqualStrings(want, try hints.hint(arena, "bash", "{}", combined, true));
}

test "lesson hints: compact 1-line fix preview trims, collapses, caps UTF-8, omits empty fix" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ts: i64 = 1767323100000;
    // Normal non-empty fix with leading blank line, extra horizontal whitespace and second line.
    const compact = try line(
        arena,
        7,
        ts,
        "Atlas overflow",
        "\n  grow\t  the   atlas \r\nsecond line ignored\n",
    );
    try testing.expectEqualStrings(
        "lesson 7 (2026-01-02): Atlas overflow — grow the atlas · lessons{id=7}",
        compact,
    );
    try testing.expect(std.mem.findScalar(u8, compact, '\n') == null);

    // Empty and whitespace-only fix omit " — ".
    const empty_fix = try line(arena, 7, ts, "Atlas overflow", "");
    try testing.expectEqualStrings(
        "lesson 7 (2026-01-02): Atlas overflow · lessons{id=7}",
        empty_fix,
    );
    const blank_fix = try line(arena, 7, ts, "Atlas overflow", "  \t\r\n   \n");
    try testing.expectEqualStrings(empty_fix, blank_fix);

    // Multi-byte UTF-8 boundary: 119 'a' + 3-byte '—' (bytes 119..121) + 'z' must cut at 119.
    const prefix: [119]u8 = @splat('a');
    const over = try std.mem.concat(arena, u8, &.{ &prefix, "—z\nignored" });
    const preview = try fix_preview(arena, over);
    try testing.expectEqual(119, preview.len);
    try testing.expectEqualStrings(&prefix, preview);
    try testing.expect(std.unicode.utf8ValidateSlice(preview));
    try testing.expect(std.mem.findScalar(u8, preview, '\n') == null);

    // 4-byte UTF-8 boundary: 1 'x' + 31 4-byte chars (125 bytes) cuts cleanly at 1 + 29*4 = 117.
    var emoji_buf: std.ArrayList(u8) = .empty;
    try emoji_buf.append(arena, 'x');
    for (0..31) |_| try emoji_buf.appendSlice(arena, "\xf0\x9f\x94\xa5");
    const emoji_preview = try fix_preview(arena, emoji_buf.items);
    try testing.expectEqual(117, emoji_preview.len);
    try testing.expect(std.unicode.utf8ValidateSlice(emoji_preview));
}
