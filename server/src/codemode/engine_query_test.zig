//! Tests of the counts that the query engines give to a script: groups and counts over more rows
//! than one result holds.
const std = @import("std");
const testing = std.testing;
const codemode = @import("codemode.zig");
const catalog_module = @import("catalog.zig");
const helpers = @import("helpers.zig");
const unified_grep = @import("unified_grep.zig");

/// A catalog with no tool: the scripts here call only the query helpers.
const NoTools = struct {
    fn catalog(context: *u8) catalog_module.Catalog {
        return .{ .context = context, .vtable = &.{ .list = list, .start = start, .wait = wait } };
    }

    fn list(_: *anyopaque) []const catalog_module.Tool {
        return &.{};
    }

    fn start(
        _: *anyopaque,
        _: []const u8,
        _: []const u8,
        _: catalog_module.StartOptions,
        _: *const std.atomic.Value(bool),
    ) catalog_module.StartError!catalog_module.CallId {
        return error.UnknownTool;
    }

    fn wait(
        _: *anyopaque,
        _: catalog_module.CallId,
        _: std.mem.Allocator,
    ) error{OutOfMemory}!catalog_module.Result {
        return .{ .text = "", .failed = true };
    }
};

/// Answers each query with the same result.
const FixedAnswer = struct {
    details: []const u8,

    fn call(
        context: *anyopaque,
        arena: std.mem.Allocator,
        _: helpers.Helper,
        _: []const u8,
        _: *const std.atomic.Value(bool),
        _: ?i64,
    ) std.mem.Allocator.Error!catalog_module.Result {
        const answer: *const FixedAnswer = @ptrCast(@alignCast(context));
        return .{ .text = "", .details_json = try arena.dupe(u8, answer.details) };
    }
};

fn run_script(arena: std.mem.Allocator, details: []const u8, script: []const u8) ![]const u8 {
    var answer: FixedAnswer = .{ .details = details };
    var no_context: u8 = 0;
    var stop: std.atomic.Value(bool) = .init(false);
    const result = try codemode.run(
        testing.allocator,
        arena,
        NoTools.catalog(&no_context),
        script,
        .{ .stop = &stop, .coordination = .{ .context = &answer, .call = FixedAnswer.call } },
    );
    if (result.failed) std.debug.print("{s}\n", .{result.text});
    try testing.expect(!result.failed);
    return result.text;
}

fn expect_has(text: []const u8, part: []const u8) !void {
    if (std.mem.find(u8, text, part) != null) return;
    std.debug.print("not found: {s}\nin: {s}\n", .{ part, text });
    return error.TextNotFound;
}

const CUT_GROUPS =
    \\{"count":2,"total":70000,"more":true,"rows":[{"path":"a","n":5},{"path":"b","n":3}]}
;
const ALL_GROUPS =
    \\{"count":2,"total":2,"more":false,"rows":[{"path":"a","n":5},{"path":"b","n":3}]}
;
const CUT_SCAN_GROUPS =
    \\{"count":2,"total":2,"more":true,"rows":[{"path":"a","n":5},{"path":"b","n":3}]}
;

test "lazy_collection: D51 a pushed agg over the row limit tells that it is cut" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const read_groups =
        \\local g = symbols{kind="calls", path="."}:agg("path", {n="count"})
        \\local seen = 0
        \\for _, r in ipairs(g) do seen = seen + r.n end
        \\return #g .. "|" .. g[1].path .. "|" .. seen
    ;
    const cut = try run_script(arena, CUT_GROUPS, read_groups);
    try expect_has(cut, "2|a|8");
    try expect_has(cut, "returned 2 of 70000 rows (more=true)");
    try testing.expectEqualStrings("2|a|8", try run_script(arena, ALL_GROUPS, read_groups));

    const names = "return symbols{path=\".\"}:pluck(\"path\"):join(\",\")";
    try expect_has(try run_script(arena, CUT_GROUPS, names), "returned 2 of 70000 rows");
}

test "lazy_collection: D51 counts of a scan that stopped at its row limit are partial" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const note = "note: partial scan: symbols stopped early (row limit of the scan";

    const groups = "return #symbols{path=\".\"}:agg(\"path\", {n=\"count\"})";
    try expect_has(try run_script(arena, CUT_SCAN_GROUPS, groups), note);
    const count = "return symbols{path=\".\"}:count()";
    const cut_count = "{\"count\":1,\"total\":1,\"more\":true,\"rows\":[{\"c\":50000}]}";
    const text = try run_script(arena, cut_count, count);
    try expect_has(text, "50000");
    try expect_has(text, note);
    const full_count = "{\"count\":1,\"total\":1,\"more\":false,\"rows\":[{\"c\":50000}]}";
    try testing.expectEqualStrings("50000", try run_script(arena, full_count, count));
}

test "lazy_collection: D51 an agg in Lua over cut rows tells it; a limit of the script does not" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const in_lua = try run_script(arena, CUT_GROUPS,
        \\local g = symbols{path="."}:select{"path"}:where{path="a"}:agg("path", {n="count"})
        \\return #g
    );
    try expect_has(in_lua, "returned 2 of 70000 rows (more=true)");
    try testing.expectEqualStrings("2", try run_script(arena, CUT_GROUPS,
        \\local g = symbols{path="."}:agg("path", {n="count"}, "-n"):limit(2)
        \\return #g
    ));
}

test "unified_grep: a tally counts the rows past the cap of a row scan" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var noise: std.ArrayList(u8) = .empty;
    var line: [100]u8 = @splat(' ');
    for (0..50) |i| line[2 * i] = 'a';
    line[99] = '\n';
    for (0..unified_grep.AGG_SCAN_CAP / 50) |_| try noise.appendSlice(arena, &line);
    try tmp.dir.createDirPath(testing.io, "a");
    try tmp.dir.createDirPath(testing.io, "b");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a/noise.txt", .data = noise.items });
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "b/last.txt",
        .data = "slugify a\nslugify b\n",
    });
    const ctx: unified_grep.GrepContext = .{
        .io = testing.io,
        .root_path = try tmp.dir.realPathFileAlloc(testing.io, ".", arena),
    };

    const request: unified_grep.GrepRequest = .{
        .pattern = "\\w+",
        .extract = true,
        .scan_max = unified_grep.AGG_SCAN_CAP,
    };
    const cut = try unified_grep.execute(arena, &ctx, request);
    try testing.expect(cut.rows_truncated);
    for (cut.rows.content) |row| try testing.expect(!std.mem.eql(u8, row.match, "slugify"));

    var counted = request;
    counted.tally = .{ .group = &.{.match}, .distinct = &.{ .path, .dir } };
    const res = try unified_grep.execute(arena, &ctx, counted);
    try testing.expect(!res.rows_truncated);
    try testing.expectEqual(@as(usize, 0), res.rows.content.len);
    try testing.expectEqual(cut.total, res.total);
    try testing.expectEqual(unified_grep.AGG_SCAN_CAP + 4, res.total);
    try testing.expectEqual(@as(usize, 2), res.unique_paths.len);
    try testing.expectEqual(@as(usize, 3), res.tally.len);
    for (res.tally, [_]struct { []const u8, u64, u32 }{
        .{ "a", unified_grep.AGG_SCAN_CAP + 1, 2 },
        .{ "slugify", 2, 1 },
        .{ "b", 1, 1 },
    }) |group, want| {
        const match, const count, const files = want;
        try testing.expectEqualStrings(match, group.cells[0].?);
        try testing.expectEqual(count, group.count);
        for (group.distinct) |set| try testing.expectEqual(files, set.count());
    }

    // Two patterns share the groups; without a group column all rows are in one.
    const both = try unified_grep.execute(arena, &ctx, .{
        .patterns = &.{ "slugify", "last|slugify b" },
        .tally = .{},
    });
    try testing.expectEqual(@as(usize, 1), both.tally.len);
    try testing.expectEqual(@as(u64, both.total), both.tally[0].count);
    try testing.expectEqual(@as(u32, 3), both.total);
}

test "unified_grep: a tally at its limit of values says that it is cut" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var tally: unified_grep.Tally = .{
        .arena = arena_state.allocator(),
        .spec = .{ .group = &.{.symbol} },
        .values_max = 2,
    };
    var row: unified_grep.ContentRow = .{
        .path = "a",
        .line = 1,
        .col = 1,
        .text = "",
        .role = .ref,
    };
    // A null cell and an empty cell are two groups.
    for ([_]?[]const u8{ null, "", null, "" }) |symbol| {
        row.symbol = symbol;
        try tally.add(&row);
    }
    try testing.expectEqual(@as(usize, 2), tally.groups.count());
    try testing.expect(!tally.is_cut);
    row.symbol = "third";
    try tally.add(&row);
    try testing.expect(tally.is_cut);
    try testing.expectEqual(@as(usize, 2), tally.groups.count());
    for (tally.groups.values()) |group| try testing.expectEqual(@as(u64, 2), group.count);
}
