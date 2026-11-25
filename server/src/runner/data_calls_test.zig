const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const Coordination = @import("coordination.zig");
const clock_module = @import("../clock.zig");
const codemode = @import("../codemode/codemode.zig");
const catalog_module = @import("../codemode/catalog.zig");

test {
    _ = @import("db_read.zig");
}

const Case = struct { source: []const u8, text: []const u8 };

fn expect_calls(cases: []const Case) !void {
    const gpa = testing.allocator;
    var clock: clock_module.FakeClock = .{};
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [256]u8 = undefined;
    const project_db = try std.mem.printSentinel(
        &path_buffer,
        ".zig-cache/tmp/{s}/project.db",
        .{&tmp.sub_path},
        0,
    );
    var coordination: Coordination = undefined;
    try coordination.open(gpa, testing.io, clock.clock(), .{
        .project_db = project_db,
        .planner_db = ":memory:",
        .caller = .{ .id = "yw_data", .session = "s_1", .cwd = "/p", .role = .worker },
    });
    defer coordination.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var empty: u8 = 0;
    const tools_catalog = try coordination.catalog(.{
        .context = &empty,
        .vtable = &.{ .list = Empty.list, .start = Empty.start, .wait = Empty.wait },
    });
    var stop: std.atomic.Value(bool) = .init(false);
    const options: codemode.Options = .{ .stop = &stop };
    for (cases) |case| {
        const result = try codemode.run(gpa, arena, tools_catalog, case.source, options);
        try testing.expectEqualStrings(case.text, result.text);
    }
}

const Empty = struct {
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
        _: Allocator,
    ) error{OutOfMemory}!catalog_module.Result {
        unreachable;
    }
};

test "db read: native query field defaults" {
    try expect_calls(&.{
        .{
            .source = "return select(2, pcall(tools.db_query, {sql=false}))",
            .text = "db: give sql, as in db{name=\"project\", sql=\"SELECT id, state FROM run " ++
                "LIMIT 5\"}, or schema=true",
        },
        .{
            .source = "return tools.db_query{name=false,sql='SELECT 1 AS n'," ++
                "args='bad',schema=1,limit='bad'}",
            .text = "{\"columns\":[\"n\"],\"rows\":[{\"n\":1}],\"count\":1,\"more\":false," ++
                "\"text\":\"n\\n1\\n(1 row)\"}",
        },
    });
}

test "db read: native bind types precede statement preparation" {
    for ([_][]const u8{ "SELECT ? AS n", "SELEC ?" }) |sql| {
        const source = try testing.allocator.print(
            "return select(2, pcall(tools.db_query, {{sql='{s}',args={{{{1}}}}}}))",
            .{sql},
        );
        defer testing.allocator.free(source);
        try expect_calls(&.{.{
            .source = source,
            .text = "db: args are strings, numbers or booleans",
        }});
    }
}

test "lessons: native search source item is not a name" {
    try expect_calls(&.{.{
        .source = "return select(2, pcall(tools.search_index, {query='q',['in']={1}}))",
        .text = "search: unknown source \"\" (lessons, plans, reports)",
    }});
}

test "lessons: native find quotes the rejected date" {
    try expect_calls(&.{.{
        .source = "return select(2, pcall(tools.lesson_store, " ++
            "{action='find',about=string.rep('a',513),since='x'..string.char(7)..'y'}))",
        .text = "lessons: since \"x\\ay\": a day (2026-11-01) or an age (7d)",
    }});
}

test "lessons: native find checks the date before the subject length" {
    try expect_calls(&.{.{
        .source = "return select(2, pcall(tools.lesson_store, " ++
            "{action='find',about=string.rep('a',513),since='x'}))",
        .text = "lessons: since \"x\": a day (2026-11-01) or an age (7d)",
    }});
}
