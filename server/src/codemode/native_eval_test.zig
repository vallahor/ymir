//! Run the native evaluator contracts on an empty catalog. No script needs a host tool.
const std = @import("std");
const testing = std.testing;
const catalog = @import("catalog.zig");
const codemode = @import("codemode.zig");

fn list(_: *anyopaque) []const catalog.Tool {
    return &.{};
}

fn start(
    _: *anyopaque,
    _: []const u8,
    _: []const u8,
    _: catalog.StartOptions,
    _: *const std.atomic.Value(bool),
) catalog.StartError!catalog.CallId {
    return error.UnknownTool;
}

fn wait(_: *anyopaque, _: catalog.CallId, _: std.mem.Allocator) error{OutOfMemory}!catalog.Result {
    unreachable; // start never issues a call ID.
}

const FIXTURE_BYTES_MAX = 8 * 1024;

fn fixture(arena: std.mem.Allocator, comptime name: []const u8) ![]const u8 {
    return std.Io.Dir.cwd().readFileAlloc(
        testing.io,
        "server/src/codemode/testdata/" ++ name,
        arena,
        .limited(FIXTURE_BYTES_MAX),
    );
}

fn run(arena: std.mem.Allocator, script: []const u8) !catalog.Result {
    var context: u8 = 0;
    const stop: std.atomic.Value(bool) = .init(false);
    return codemode.run(testing.allocator, arena, .{
        .context = &context,
        .vtable = &.{ .list = list, .start = start, .wait = wait },
    }, script, .{ .stop = &stop, .io = testing.io, .timeout_ms = 10000 });
}

test "lua:87 registry pilot bytes" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const script = try fixture(arena.allocator(), "registry_pilot.lua");
    const result = try run(arena.allocator(), script);
    try testing.expect(!result.failed);
    const expected = try fixture(arena.allocator(), "registry_pilot.expected");
    try testing.expectEqualStrings(expected, result.text);
}

test "lua:86 match corpus completes and returns every row" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const script = try fixture(arena.allocator(), "match_corpus.lua");
    const result = try run(arena.allocator(), script);
    try testing.expect(!result.failed);
    const rows = 1 + std.mem.count(u8, result.text, "\n");
    try testing.expect(rows > 150);
    try testing.expectEqual(166, rows);
    try testing.expectEqual(rows, std.mem.count(u8, result.text, ") -> "));
}
