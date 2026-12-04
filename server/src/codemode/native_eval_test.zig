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

test "projected response table from the documented recipe" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const doc = try std.Io.Dir.cwd().readFileAlloc(
        testing.io,
        "docs/design/round-table.md",
        arena,
        .limited(16 * 1024),
    );
    const open = std.mem.cut(u8, doc, "```lua\n") orelse return error.MissingRecipe;
    const close = std.mem.cut(u8, open[1], "\n```") orelse return error.UnclosedRecipe;
    const fake =
        \\local function query(args)
        \\  assert(args.from == 'messages' and args.of == 'RUN' and args.order == 'n')
        \\  if args.where.n.gt == 0 then return {more=true,rows={
        \\    {n=1,at=1,role='user'},
        \\    {n=2,at=60001,role='assistant',stop='toolUse',input=1,output=2,cache_read=3,
        \\     request_start_ms=10,first_token_ms=20,request_end_ms=30010}}} end
        \\  assert(args.where.n.gt == 2)
        \\  return {more=false,rows={
        \\    {n=3,at=62000,role='toolResult',tool='codemode',ops={{tool='read'},{tool='ls'}}},
        \\    {n=4,at=92000,role='assistant',stop='toolUse',input=4,output=5,cache_read=6},
        \\    {n=5,at=93000,role='toolResult',tool='codemode',ops={{tool='read'},{tool='edit'}}},
        \\    {n=6,at=153000,role='assistant',stop='toolUse',input=7,output=8,cache_read=9},
        \\    {n=7,at=154000,role='toolResult',tool='codemode',ops={{tool='read'}},ops_dropped=1},
        \\    {n=8,at=214000,role='assistant',stop='stop',input=1,output=1,cache_read=0}}}
        \\end
        \\
    ;
    const script = try std.mem.concat(arena, u8, &.{ fake, close[0] });
    const result = try run(arena, script);
    try testing.expectEqualStrings("class | rounds | share % | input | output | cache read" ++
        " | model min | timed | time % | gap min\n" ++
        \\read / explore | 1 | 25.0 | 1 | 2 | 3 | 0.50 | 1 | 100.0 | 1.00
        \\report / answer | 1 | 25.0 | 1 | 1 | 0 | - | 0 | - | 1.00
        \\unresolved / mixed | 2 | 50.0 | 11 | 13 | 15 | - | 0 | - | 1.50
        \\total | 4 | 100.0 | 13 | 16 | 18 | 0.50 | 1 | 100.0 | 3.50
    , result.text);
    try testing.expect(!result.failed);
}

// reference: src/native_eval/cm_lua_match_test.odin:167
test "lua:86 match corpus agrees with stock Lua 5.4.8" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const script = try fixture(arena.allocator(), "match_corpus.lua");
    const result = try run(arena.allocator(), script);
    try testing.expect(!result.failed);
    const stock = try fixture(arena.allocator(), "match_corpus.stock-5.4.8.expected");
    const rows = 1 + std.mem.count(u8, stock, "\n");
    try testing.expect(rows > 150);
    try testing.expectEqual(rows, 1 + std.mem.count(u8, result.text, "\n"));
    var expected = std.mem.splitScalar(u8, stock, '\n');
    var actual = std.mem.splitScalar(u8, result.text, '\n');
    var different: usize = 0;
    for (0..rows) |index| {
        const left = expected.next() orelse return error.MissingOracleRow;
        const right = actual.next() orelse return error.MissingResultRow;
        if (std.mem.eql(u8, left, right)) continue;
        // The reference only ignores error prose when both calls reject the same input.
        const left_error = std.mem.cut(u8, left, ") -> ERR ");
        const right_error = std.mem.cut(u8, right, ") -> ERR ");
        if (left_error) |left_parts| {
            if (right_error) |right_parts| {
                if (std.mem.eql(u8, left_parts[0], right_parts[0])) continue;
            }
        }
        std.debug.print("case {d}:\n  stock: {s}\n  native: {s}\n", .{ index + 1, left, right });
        different += 1;
    }
    try testing.expectEqual(0, different);
}
