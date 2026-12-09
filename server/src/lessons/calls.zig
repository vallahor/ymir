//! The answers of the codemode helpers search{}, lessons{} and lesson{}: their arguments as
//! JSON in, a text and its details (JSON) out. The runner's coordination serves them over the
//! project's project.db, so a subagent and its session see the same lessons and index.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const lesson = @import("lesson.zig");
const quote_write = @import("../subagent/link.zig").quote_write;
const quote_alloc = @import("../subagent/link.zig").quote_alloc;
const store = @import("store.zig");
const search = @import("../search/search.zig");
const sources = @import("../search/sources.zig");
const sqlite = @import("../store/sqlite.zig");
const project = @import("../platform/project.zig");

const Db = sqlite.Db;
const ObjectMap = std.json.ObjectMap;

/// search{query=}: bytes at most.
pub const QUERY_MAX = 512;
const SPACE = " \t\r\n";

pub const Answer = struct {
    text: []const u8,
    /// JSON; "": none.
    details_json: []const u8 = "",
    failed: bool = false,
};

/// Where the answers read and write.
pub const Place = struct {
    gpa: Allocator,
    io: Io,
    /// The project's project.db: the lesson table, the search index and the run rows.
    db: Db,
    /// planner.db: the plan entries and decisions search{} indexes; null: none.
    planner_db: ?Db = null,
    /// The project root, absolute: the lessons folder is under it.
    top: []const u8,
    /// The caller's checkout when it is another tree (a worktree); "": the root.
    checkout: []const u8 = "",
    now_ms: i64,
};

fn refused(arena: Allocator, comptime format: []const u8, args: anytype) Allocator.Error!Answer {
    return .{ .text = try arena.print(format, args), .failed = true };
}

/// The answer of a failed store or index call.
fn broken(arena: Allocator, name: []const u8, err: search.Error) Allocator.Error!Answer {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.NoFts5 => refused(arena, "{s}: {s}", .{ name, search.NO_FTS5_TEXT }),
        else => refused(arena, "{s}: the project database failed ({t})", .{ name, err }),
    };
}

/// The argument object; null: the text is no JSON object.
fn object_of(arena: Allocator, args_json: []const u8) Allocator.Error!?ObjectMap {
    const parsed = std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        args_json,
        .{},
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    return switch (parsed) {
        .object => |object| object,
        else => null,
    };
}

fn text_of(args: ObjectMap, key: []const u8) ?[]const u8 {
    const given = args.get(key) orelse return null;
    return switch (given) {
        .string => |s| s,
        else => null,
    };
}

fn int_of(args: ObjectMap, key: []const u8) i64 {
    const given = args.get(key) orelse return 0;
    return switch (given) {
        .integer => |n| n,
        else => 0,
    };
}

fn bool_of(args: ObjectMap, key: []const u8) bool {
    const given = args.get(key) orelse return false;
    return switch (given) {
        .bool => |b| b,
        else => false,
    };
}

/// A positive `limit` up to `max`; else `default`.
fn limit_of(args: ObjectMap, default: u32, max: u32) u32 {
    assert(default <= max);
    assert(max > 0);
    const n = int_of(args, "limit");
    if (n <= 0) return default;
    return @intCast(@min(n, max));
}

// ---- search{} -----------------------------------------------------------------------------

/// search{query, in?, limit?}: the best hits of the project's index over its lessons, plan
/// entries and subagent reports; each asked source is brought level first. Details:
/// {items=[{source, path, line, title, snippet, score}], text}.
pub fn search_answer(arena: Allocator, place: Place, args_json: []const u8) Allocator.Error!Answer {
    const args = try object_of(
        arena,
        args_json,
    ) orelse return .{ .text = "search: the arguments are no JSON object", .failed = true };
    const query = std.mem.trim(u8, text_of(args, "query") orelse "", SPACE);
    if (query.len == 0 or query.len > QUERY_MAX)
        return refused(arena, "search: query is required (at most {d} bytes)", .{QUERY_MAX});
    var in: search.Sources = .empty;
    if (args.get("in")) |given| switch (given) {
        .string => |name| if (name.len != 0) in.insert(
            search.Source.parse(name) orelse return unknown_source(arena, name),
        ),
        .array => |list| for (list.items) |item| {
            const name = if (item == .string) item.string else "";
            in.insert(search.Source.parse(name) orelse return unknown_source(arena, name));
        },
        else => {},
    };
    const limit = limit_of(args, search.LIMIT_DEFAULT, search.LIMIT_MAX);
    const hits = search_run(
        arena,
        place,
        query,
        in,
        limit,
    ) catch |err| return broken(arena, "search", err);
    var text: std.Io.Writer.Allocating = .init(arena);
    var details: std.Io.Writer.Allocating = .init(arena);
    write_hits(&text.writer, &details.writer, hits, query) catch return error.OutOfMemory;
    return .{ .text = text.written(), .details_json = details.written() };
}

fn unknown_source(arena: Allocator, name: []const u8) Allocator.Error!Answer {
    return refused(
        arena,
        "search: unknown source {s} (lessons, plans, reports)",
        .{try quote_alloc(arena, name)},
    );
}

fn search_run(
    arena: Allocator,
    place: Place,
    query: []const u8,
    in: search.Sources,
    limit: u32,
) search.Error![]search.Hit {
    const index = try search.prepare(place.gpa, place.db);
    const want = if (in.count() == 0) search.ALL_SOURCES else in;
    if (want.contains(.lessons)) {
        var s = try store.open(place.db, index, place.io, place.top, lesson.DEFAULT_DIR, null);
        _ = try store.sync(place.gpa, arena, &s);
    }
    if (want.contains(.plans)) {
        if (place.planner_db) |planner_db| {
            if (try project_id(place)) |id| {
                var filter: sources.ProjectFilter = .init(place.gpa, place.io, id);
                defer filter.deinit();
                _ = try sources.sync_plans(place.gpa, index, planner_db, &filter);
            }
        }
    }
    if (want.contains(.reports)) _ = try sources.sync_reports(place.gpa, index);
    return search.query(arena, index, .{ .text = query, .in = in, .limit = limit });
}

/// The id of the project at `place.top`; null: it has none.
fn project_id(place: Place) Allocator.Error!?[project.ID_LEN]u8 {
    var resolved = project.resolve(place.gpa, place.io, place.top, false) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer resolved.deinit(place.gpa);
    return resolved.id;
}

/// One text line and one item per hit; "No hit for "q"." without one.
fn write_hits(
    text: *std.Io.Writer,
    details: *std.Io.Writer,
    hits: []const search.Hit,
    query: []const u8,
) std.Io.Writer.Error!void {
    assert(text != details);
    try details.writeAll("{\"items\":[");
    for (hits, 0..) |hit, i| {
        if (i > 0) try details.writeByte(',');
        try details.print("{{\"source\":\"{s}\",\"path\":{f},\"line\":{d},\"title\":{f}," ++
            "\"snippet\":{f},\"score\":{d:.2}}}", .{
            hit.source.name(),
            std.json.fmt(hit.path, .{}),
            hit.line,
            std.json.fmt(hit.title, .{}),
            std.json.fmt(hit.snippet, .{}),
            hit.score,
        });
        try text.print(
            "{s} {s}:{d} {s} ({d:.2})\n  {s}\n",
            .{ hit.source.name(), hit.path, hit.line, hit.title, hit.score, hit.snippet },
        );
    }
    if (hits.len == 0) {
        try text.writeAll("No hit for ");
        try quote_write(text, query);
        try text.writeAll(".\n");
    }
    // The index cannot open without FTS5. Every successful search used it.
    try details.print("],\"fts\":true,\"text\":{f}}}", .{std.json.fmt(text.buffered(), .{})});
}

// ---- lessons{} and lesson{} ---------------------------------------------------------------

/// The store of the project, synced with its lesson files.
fn open_store(arena: Allocator, place: Place) search.Error!store.Store {
    const index = try search.prepare(place.gpa, place.db);
    var s = try store.open(place.db, index, place.io, place.top, lesson.DEFAULT_DIR, null);
    _ = try store.sync(place.gpa, arena, &s);
    return s;
}

/// lessons{about?, file?, symbol?, since?, topic?, limit?} finds lessons; lessons{id, full?}
/// gives one. Details: {items, text}.
pub fn lessons_answer(
    arena: Allocator,
    place: Place,
    args_json: []const u8,
) Allocator.Error!Answer {
    const args = try object_of(
        arena,
        args_json,
    ) orelse return .{ .text = "lessons: the arguments are no JSON object", .failed = true };
    var s = open_store(arena, place) catch |err| return broken(arena, "lessons", err);
    if (args.get("id") != null) {
        const id = int_of(args, "id");
        const got = store.get(
            arena,
            &s,
            id,
            place.now_ms,
        ) catch |err| return broken(arena, "lessons", err);
        const l = got orelse return refused(
            arena,
            "lessons: no lesson {d} in this tree (lessons{{}} lists them)",
            .{id},
        );
        const text = if (bool_of(args, "full")) try store.full_text(
            arena,
            &s,
            l,
        ) else try capped(arena, try lesson.block(arena, l, true), l.id);
        return lessons_json(arena, &.{l}, text);
    }
    var filter: store.Filter = .{
        .about = std.mem.trim(u8, text_of(args, "about") orelse "", SPACE),
        .file = text_of(args, "file") orelse "",
        .symbol = text_of(args, "symbol") orelse "",
        .topic = text_of(args, "topic") orelse "",
        .limit = limit_of(args, 0, store.LIMIT_MAX),
    };
    const since = std.mem.trim(u8, text_of(args, "since") orelse "", SPACE);
    if (since.len > 0) {
        filter.since = store.parse_since(since, place.now_ms) orelse {
            var quoted: Io.Writer.Allocating = .init(arena);
            quote_write(&quoted.writer, since) catch return error.OutOfMemory;
            return refused(arena, "lessons: since {s}: a day (2026-11-01) or an age (7d)", .{
                quoted.written(),
            });
        };
    }
    if (filter.about.len > store.ABOUT_MAX)
        return refused(arena, "lessons: about is at most {d} bytes", .{store.ABOUT_MAX});
    const found = store.find(
        arena,
        &s,
        filter,
        place.now_ms,
    ) catch |err| return broken(arena, "lessons", err);
    var text: std.ArrayList(u8) = .empty;
    for (found) |l| try text.appendSlice(arena, try lesson.block(arena, l, false));
    if (found.len == 0) {
        var what = filter.about;
        for ([_][]const u8{ filter.symbol, filter.file, filter.topic, "this project" }) |other| {
            if (what.len == 0) what = other;
        }
        try text.print(arena, "no lesson about {s}", .{what});
    }
    return lessons_json(arena, found, std.mem.trimEnd(u8, text.items, "\n"));
}

/// A whole block over twice lesson.CAP bytes, cut at lesson.CAP on a character boundary.
fn capped(arena: Allocator, text: []const u8, id: i64) Allocator.Error![]const u8 {
    if (text.len <= lesson.CAP * 2) return text;
    var end: usize = lesson.CAP;
    while (end > 0 and (text[end] & 0xc0) == 0x80) end -= 1;
    assert(end <= lesson.CAP);
    return arena.print(
        "{s}\n… (cut at {d} bytes; lessons{{id={d}, full=true}} gives the file)",
        .{ text[0..end], lesson.CAP, id },
    );
}

fn lessons_json(
    arena: Allocator,
    found: []const lesson.Lesson,
    text: []const u8,
) Allocator.Error!Answer {
    const items = try arena.alloc(lesson.Item, found.len);
    for (items, found) |*item, l| item.* = try lesson.item_of(arena, l);
    const details = try std.json.Stringify.valueAlloc(
        arena,
        .{ .items = items, .text = text },
        .{},
    );
    return .{ .text = text, .details_json = details };
}

/// lesson{topic, title?, symptom, cause, fix, cites?, body?} saves a new lesson; with id=N it
/// changes the given fields of lesson N; verified=true stamps the tree's HEAD. Details: {id, text}.
pub fn lesson_answer(arena: Allocator, place: Place, args_json: []const u8) Allocator.Error!Answer {
    const args = try object_of(
        arena,
        args_json,
    ) orelse return .{ .text = "lesson: the arguments are no JSON object", .failed = true };
    var input: store.Input = .{ .id = int_of(
        args,
        "id",
    ), .verified = bool_of(args, "verified"), .checkout = place.checkout };
    for ([_]store.InputField{ .topic, .title, .symptom, .cause, .fix, .body }) |field| {
        const given = text_of(args, @tagName(field)) orelse continue;
        switch (field) {
            .topic => input.topic = given,
            .title => input.title = given,
            .symptom => input.symptom = given,
            .cause => input.cause = given,
            .fix => input.fix = given,
            .body => input.body = given,
            .cites => unreachable,
        }
        input.set.insert(field);
    }
    if (args.get("cites")) |given| switch (given) {
        .array => |list| {
            if (list.items.len > lesson.PATHS_MAX)
                return refused(arena, "lesson: at most {d} cites", .{lesson.PATHS_MAX});
            var cites: std.ArrayList([]const u8) = .empty;
            for (list.items) |item| switch (item) {
                .string => |cite| if (cite.len > 0) try cites.append(arena, cite),
                else => {},
            };
            input.cites = cites.items;
            input.set.insert(.cites);
        },
        else => {},
    };
    if (input.id == 0 and !input.verified and input.set.count() == 0) return .{
        .text = "lesson: topic, title, symptom, cause, fix and cites are the fields (id=N " ++
            "updates one)",
        .failed = true,
    };
    var s = open_store(arena, place) catch |err| return broken(arena, "lesson", err);
    const written = store.write(
        arena,
        &s,
        input,
        place.now_ms,
    ) catch |err| return broken(arena, "lesson", err);
    return switch (written) {
        .saved => |saved| .{ .text = saved.text, .details_json = try arena.print(
            "{{\"id\":{d},\"text\":{f}}}",
            .{ saved.id, std.json.fmt(saved.text, .{}) },
        ) },
        .refused => |text| .{ .text = text, .failed = true },
    };
}

// ---- tests --------------------------------------------------------------------------------

const testing = std.testing;

test {
    _ = @import("../runner/data_calls_test.zig");
}
const store_module = @import("../store/store.zig");

const FOLD_MD =
    \\# Fold drops the quokka brief
    \\
    \\**Symptom:** the quokka brief is gone after a fold.
    \\
    \\**Cause:** the fold keeps only the last turn.
    \\
    \\**Fix:** keep the brief in the summary.
    \\
;

/// A tree with one lesson file, a project.db in memory and an arena.
const Fixture = struct {
    tmp: testing.TmpDir,
    db: Db,
    arena_state: std.heap.ArenaAllocator,
    top: []const u8,

    fn init(fixture: *Fixture) !void {
        fixture.tmp = testing.tmpDir(.{});
        errdefer fixture.tmp.cleanup();
        try fixture.tmp.dir.createDirPath(testing.io, "docs/lessons/codemode");
        try fixture.tmp.dir.writeFile(
            testing.io,
            .{ .sub_path = "docs/lessons/codemode/fold.md", .data = FOLD_MD },
        );
        fixture.arena_state = .init(testing.allocator);
        errdefer fixture.arena_state.deinit();
        fixture.top = try fixture.tmp.dir.realPathFileAlloc(
            testing.io,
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

    fn arena(fixture: *Fixture) Allocator {
        return fixture.arena_state.allocator();
    }

    fn place(fixture: *Fixture) Place {
        return .{
            .gpa = testing.allocator,
            .io = testing.io,
            .db = fixture.db,
            .top = fixture.top,
            .now_ms = 1_800_000_000_000,
        };
    }
};

// reference: src/agent_core/search_index_test.odin:11
test "reference search: lesson index through the caller" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const io = testing.io;
    try tmp.dir.createDirPath(io, "repo/docs/lessons");
    const top = try tmp.dir.realPathFileAlloc(io, "repo", arena);
    const init = try std.process.run(arena, io, .{
        .argv = &.{ "git", "init", "-q" },
        .cwd = .{ .path = top },
    });
    // skip: missing git binary on PATH.
    if (init.term != .exited or init.term.exited != 0) return error.SkipZigTest;
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/docs/lessons/folds.md",
        .data = "# Fold brief\nA subagent keeps its task across a fold.\n",
    });
    try tmp.dir.createDirPath(io, "state");
    const state = try tmp.dir.realPathFileAlloc(io, "state", arena);
    const path = try arena.printSentinel("{s}{c}project.db", .{ state, std.fs.path.sep }, 0);
    var refusal: store_module.Refusal = .{};
    var db = try store_module.open(.project, path, .read_write, &refusal);
    defer db.close();
    const place: Place = .{ .gpa = testing.allocator, .io = io, .db = db, .top = top, .now_ms = 0 };
    const args = "{\"query\":\"fold brief\",\"in\":[\"lessons\"]}";
    const matched = try search_answer(arena, place, args);
    errdefer std.debug.print("search text: {s}\nsearch details: {s}\n", .{
        matched.text, matched.details_json,
    });
    try testing.expect(!matched.failed);
    const Response = struct { items: []const struct { path: []const u8, source: []const u8 } };
    const answer = try std.json.parseFromSliceLeaky(Response, arena, matched.details_json, .{
        .ignore_unknown_fields = true,
    });
    try testing.expectEqual(1, answer.items.len);
    try testing.expectEqualStrings("docs/lessons/folds.md", answer.items[0].path);
    try testing.expectEqualStrings("lessons", answer.items[0].source);
    for ([_][]const u8{
        "{\"query\":\"quokka ranking\",\"in\":\"vault\"}",
        "{\"query\":\"x\",\"in\":[\"nowhere\"]}",
        "{\"query\":\"  \"}",
    }) |invalid| {
        try testing.expect((try search_answer(arena, place, invalid)).failed);
    }
}

test "lesson calls: search{} finds a lesson; its line names the source and the file" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const answer = try search_answer(
        fixture.arena(),
        fixture.place(),
        "{\"query\":\"quokka brief\"}",
    );
    try testing.expect(
        std.mem.startsWith(u8, answer.text, "lessons docs/lessons/codemode/fold.md:"),
    );
}

test "lesson calls: search{} details hold one item per hit" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const answer = try search_answer(
        fixture.arena(),
        fixture.place(),
        "{\"query\":\"quokka brief\",\"in\":[\"lessons\"]}",
    );
    try testing.expect(std.mem.startsWith(
        u8,
        answer.details_json,
        "{\"items\":[{\"source\":\"lessons\",\"path\":\"docs/lessons/codemode/fold.md\"",
    ));
}

test "lesson calls: search{} without a hit says so" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const answer = try search_answer(fixture.arena(), fixture.place(), "{\"query\":\"zebrafish\"}");
    try testing.expectEqualStrings("No hit for \"zebrafish\".\n", answer.text);
    try testing.expectEqualStrings(
        "{\"items\":[],\"fts\":true,\"text\":\"No hit for \\\"zebrafish\\\".\\n\"}",
        answer.details_json,
    );
}

test "lesson calls: search{} refuses an unknown source" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const answer = try search_answer(
        fixture.arena(),
        fixture.place(),
        "{\"query\":\"x\",\"in\":\"vault\"}",
    );
    try testing.expectEqualStrings(
        "search: unknown source \"vault\" (lessons, plans, reports)",
        answer.text,
    );
}

test "lesson calls: search{} refuses a blank query" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const answer = try search_answer(fixture.arena(), fixture.place(), "{\"query\":\"  \"}");
    try testing.expectEqualStrings("search: query is required (at most 512 bytes)", answer.text);
}

test "lesson calls: lessons{about=} gives the block of the lesson it finds" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const answer = try lessons_answer(
        fixture.arena(),
        fixture.place(),
        "{\"about\":\"quokka brief\"}",
    );
    try testing.expect(std.mem.find(u8, answer.text, "] Fold drops the quokka brief\n") != null);
}

test "lesson calls: lessons{} that finds nothing names what it looked for" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const answer = try lessons_answer(
        fixture.arena(),
        fixture.place(),
        "{\"about\":\"zebrafish\"}",
    );
    try testing.expectEqualStrings("no lesson about zebrafish", answer.text);
}

test "lesson calls: lessons{since=} that is no day and no age in days is refused" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const answer = try lessons_answer(fixture.arena(), fixture.place(), "{\"since\":\"1.5d\"}");
    try testing.expectEqualStrings(
        "lessons: since \"1.5d\": a day (2026-11-01) or an age (7d)",
        answer.text,
    );
}

test "lesson calls: lessons{id=} of no lesson is refused" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const answer = try lessons_answer(fixture.arena(), fixture.place(), "{\"id\":99}");
    try testing.expectEqualStrings(
        "lessons: no lesson 99 in this tree (lessons{} lists them)",
        answer.text,
    );
    try testing.expect(answer.failed);
    const zero = try lessons_answer(fixture.arena(), fixture.place(), "{\"id\":0}");
    try testing.expectEqualStrings("lessons: no lesson 0 in this tree (lessons{} lists them)", zero.text);
    try testing.expect(zero.failed);
}

test "lesson calls: lessons{id=} gives the lesson as one item" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const answer = try lessons_answer(fixture.arena(), fixture.place(), "{\"id\":1}");
    try testing.expect(std.mem.startsWith(u8, answer.details_json, "{\"items\":[{\"id\":1,"));
}

test "lesson calls: lesson{} saves a new lesson and names its file" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const answer = try lesson_answer(fixture.arena(), fixture.place(), "{\"topic\":\"testing\"," ++
        "\"title\":\"Pool leaks\",\"symptom\":\"the harness reports leaks\",\"cause\":\"pool_f" ++
        "ree is never called\",\"fix\":\"call pool_free in the teardown\"}");
    try testing.expectEqualStrings(
        "lesson 2 saved: docs/lessons/testing/pool-leaks.md",
        answer.text,
    );
}

test "lesson calls: lesson{} without a field is refused with the fields" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const answer = try lesson_answer(fixture.arena(), fixture.place(), "{}");
    try testing.expectEqualStrings(
        "lesson: topic, title, symptom, cause, fix and cites are the fields (id=N updates one)",
        answer.text,
    );
}
