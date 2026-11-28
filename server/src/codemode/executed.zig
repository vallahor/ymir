//! The executed structure of a run: the script's top-level statements as they ran, as plain
//! top-level Lua. A group is the statements whose first call started between two waits for a
//! call's result; a statement without calls joins the group open when it starts. A blank line
//! separates the groups, and a group with two calls or more starts with a comment that names
//! them ("-- parallel: read a.zig, read b.zig"). The result details keep the text as `executed`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const TopSpan = @import("../lua/ast.zig").TopSpan;
const failure = @import("failure.zig");

/// The statement runs a record keeps; the runs past it are counted.
pub const RUNS_MAX: u32 = 1 << 16;
/// The bytes of the text, the cut comment included.
pub const TEXT_MAX: usize = 128 * 1024;
/// The parallel comment names this many calls, then counts the others.
pub const PARALLEL_SHOWN: usize = 8;
/// Room for the cut comments at the end of the text.
const MARK: usize = 96;

const HEAD =
    "-- executed structure (native engine): the statements as they ran, " ++
    "a blank line between groups\n" ++
    "-- a group: the statements whose calls started between two waits for a result " ++
    "(approximate start times)\n";

/// A top-level statement that ran: its source bytes and its group.
pub const Stmt = struct { span: TopSpan, group: u32 };

/// A call: its group and what the parallel comment names.
pub const Call = struct { group: u32, name: []const u8, path: []const u8 };

pub const Record = struct {
    /// The statements in the order they ran; the groups do not decrease.
    stmts: []const Stmt,
    /// The calls in the order they started; the groups do not decrease.
    calls: []const Call,
    /// The runs past `stmts` (a record keeps at most RUNS_MAX).
    unrecorded: u32 = 0,
    /// The script's top-level statements that did not run.
    not_run: u32 = 0,
    /// A call path in this folder is shown relative to it; "": as given.
    root: []const u8 = "",
};

/// Each synchronous call ends its group. A streamed write whose result Lua discards keeps the
/// group open through intervening Lua statements: the next call starts after that write.
/// `spans` indexes the source by statement; `ran` lists the statements in the order they ran.
/// `calls[i].run` indexes the run of a statement, not its position in the source.
pub fn sequential(
    arena: Allocator,
    spans: []const TopSpan,
    ran: []const u32,
    started: u32,
    calls: []const failure.Call,
    root: []const u8,
) Allocator.Error!Record {
    assert(ran.len <= started);
    const stmts = try arena.alloc(Stmt, ran.len);
    const seen = try arena.alloc(bool, spans.len);
    @memset(seen, false);
    var count: usize = 0;
    var call_at: usize = 0;
    for (ran, 0..) |index, run| {
        assert(index < spans.len);
        seen[index] = true;
        while (call_at < calls.len and calls[call_at].run < run) call_at += 1;
        const span = spans[index];
        // The statement nodes of one label share its span: shown once.
        if (count > 0 and stmts[count - 1].span.start == span.start) continue;
        // A call-free statement does not take a discarded result. The write is a barrier
        // for the next call, not for a Lua statement that does not start one.
        const starts_call = call_at < calls.len and calls[call_at].run == run;
        const open_write = call_at > 0 and calls[call_at - 1].discarded_write;
        const group = if (open_write and !starts_call) call_at - 1 else call_at;
        stmts[count] = .{ .span = span, .group = @intCast(group) };
        count += 1;
    }
    const groups = try arena.alloc(Call, calls.len);
    for (calls, groups, 0..) |call, *out, i| {
        out.* = .{ .group = @intCast(i), .name = call.name, .path = call.path };
    }
    var not_run: u32 = 0;
    var i: usize = 0;
    while (i < spans.len) {
        var j = i;
        var any = false;
        while (j < spans.len and spans[j].start == spans[i].start) : (j += 1) any = any or seen[j];
        if (!any) not_run += 1;
        i = j;
    }
    return .{
        .stmts = stmts[0..count],
        .calls = groups,
        .unrecorded = started - @as(u32, @intCast(ran.len)),
        .not_run = not_run,
        .root = root,
    };
}

/// The executed structure as Lua: each statement's source bytes at top level, in the order it
/// ran, under `limit` bytes; the statements past the limit are cut and a comment counts them.
pub fn text(
    arena: Allocator,
    source: []const u8,
    record: Record,
    limit: usize,
) Allocator.Error![]const u8 {
    assert(limit > HEAD.len + MARK);
    var w: std.ArrayList(u8) = .empty;
    try w.appendSlice(arena, HEAD);
    const stmts = record.stmts;
    const calls = record.calls;
    var cut = stmts.len;
    var call_at: usize = 0;
    var i: usize = 0;
    groups: while (i < stmts.len) {
        const group = stmts[i].group;
        var j = i;
        while (j < stmts.len and stmts[j].group == group) j += 1;
        if (j < stmts.len) assert(stmts[j].group > group);
        while (call_at < calls.len and calls[call_at].group < group) call_at += 1;
        var last = call_at;
        while (last < calls.len and calls[last].group == group) last += 1;
        const head = try group_head(arena, calls[call_at..last], record.root, i > 0);
        for (i..j) |k| {
            const span = stmts[k].span;
            assert(span.start <= span.end and span.end <= source.len);
            const slice = source[span.start..span.end];
            // A statement that starts with "(" would continue the one before it as a call.
            const sep: []const u8 = if (std.mem.startsWith(u8, slice, "(")) ";" else "";
            var need = sep.len + slice.len + 1 + MARK;
            if (k == i) need += head.len;
            if (w.items.len + need > limit) {
                cut = k;
                break :groups;
            }
            if (k == i) try w.appendSlice(arena, head);
            try w.appendSlice(arena, sep);
            try w.appendSlice(arena, slice);
            try w.append(arena, '\n');
        }
        i = j;
    }
    const more = (stmts.len - cut) + record.unrecorded;
    if (more > 0) try w.print(arena, "-- truncated: {d} more statements ran\n", .{more});
    if (record.not_run > 0) try w.print(arena, "-- not run: {d} statements\n", .{record.not_run});
    return w.items;
}

/// The lines before a group: a blank line after the first group, and the parallel comment
/// when two calls or more started in it.
fn group_head(
    arena: Allocator,
    calls: []const Call,
    root: []const u8,
    blank: bool,
) Allocator.Error![]const u8 {
    var w: std.ArrayList(u8) = .empty;
    if (blank) try w.append(arena, '\n');
    if (calls.len < 2) return w.items;
    try w.appendSlice(arena, "-- parallel: ");
    for (calls[0..@min(calls.len, PARALLEL_SHOWN)], 0..) |call, n| {
        if (n > 0) try w.appendSlice(arena, ", ");
        try w.appendSlice(arena, call.name);
        if (call.path.len > 0 and std.mem.findAny(u8, call.path, "\r\n") == null) {
            try w.print(arena, " {s}", .{shown_path(call.path, root)});
        }
    }
    if (calls.len > PARALLEL_SHOWN) try w.print(
        arena,
        " and {d} more",
        .{calls.len - PARALLEL_SHOWN},
    );
    try w.append(arena, '\n');
    return w.items;
}

/// A path in `root` relative to it; any other path as given.
fn shown_path(path: []const u8, root: []const u8) []const u8 {
    const folder = std.mem.trimEnd(u8, root, "/");
    if (folder.len == 0 or !std.mem.startsWith(u8, path, folder)) return path;
    if (path.len <= folder.len + 1 or path[folder.len] != '/') return path;
    return path[folder.len + 1 ..];
}

const testing = std.testing;
const Parser = @import("../lua/parser.zig");

fn expect_lua(text_value: []const u8) !void {
    var p: Parser = undefined;
    p.init(testing.allocator);
    defer p.deinit();
    try testing.expect(try p.parse(text_value, .{}));
}

/// The spans of one statement per line.
fn line_spans(arena: Allocator, source: []const u8) ![]const TopSpan {
    var spans: std.ArrayList(TopSpan) = .empty;
    var at: u32 = 0;
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| {
        try spans.append(arena, .{ .start = at, .end = at + @as(u32, @intCast(line.len)) });
        at += @as(u32, @intCast(line.len)) + 1;
    }
    return spans.items;
}

test "codemode executed: a group of two calls names them, a path in the root is relative" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source = "local a = tools.read{path=\"/p/src/a.zig\"}\nlocal b = " ++
        "tools.read{path=\"/elsewhere/b.zig\"}\nprint(a, b)";
    const spans = try line_spans(arena, source);
    const record: Record = .{
        .stmts = &.{
            .{ .span = spans[0], .group = 0 },
            .{ .span = spans[1], .group = 0 },
            .{ .span = spans[2], .group = 2 },
        },
        .calls = &.{
            .{ .group = 0, .name = "read", .path = "/p/src/a.zig" },
            .{ .group = 0, .name = "read", .path = "/elsewhere/b.zig" },
        },
        .root = "/p/",
    };
    const t = try text(arena, source, record, TEXT_MAX);
    try testing.expectEqualStrings(
        HEAD ++ "-- parallel: read src/a.zig, read /elsewhere/b.zig\nlocal a = " ++
            "tools.read{path=\"/p/src/a.zig\"}\nlocal b = " ++
            "tools.read{path=\"/elsewhere/b.zig\"}\n\nprint(a, b)\n",
        t,
    );
    try expect_lua(t);
}

test "codemode executed: the parallel comment names 8 calls, then counts the others" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source = "x()";
    var calls: [10]Call = undefined;
    for (&calls) |*call| call.* = .{ .group = 0, .name = "bash", .path = "" };
    const t = try text(
        arena,
        source,
        .{ .stmts = &.{.{ .span = .{ .start = 0, .end = 3 }, .group = 0 }}, .calls = &calls },
        TEXT_MAX,
    );
    try testing.expectEqualStrings(
        HEAD ++ "-- parallel: bash, bash, bash, bash, bash, bash, bash, bash and 2 more\nx()\n",
        t,
    );
}

test "codemode executed: a statement that starts with ( gets a ;, the text stays Lua" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source = "local f = print\n(f)('x')";
    const spans = try line_spans(arena, source);
    const t = try text(
        arena,
        source,
        .{
            .stmts = &.{ .{ .span = spans[0], .group = 0 }, .{ .span = spans[1], .group = 0 } },
            .calls = &.{},
        },
        TEXT_MAX,
    );
    try testing.expectEqualStrings(HEAD ++ "local f = print\n;(f)('x')\n", t);
    try expect_lua(t);
}

test "codemode executed: over the limit the statements are cut and counted, with the ones not run" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source = "local x = select('#', ...)\nlocal y = 2\nlocal z = 3";
    const spans = try line_spans(arena, source);
    const record: Record = .{
        .stmts = &.{
            .{ .span = spans[0], .group = 0 },
            .{ .span = spans[1], .group = 1 },
            .{ .span = spans[2], .group = 1 },
        },
        .calls = &.{},
        .unrecorded = 4,
        .not_run = 1,
    };
    const whole = try text(arena, source, record, TEXT_MAX);
    try testing.expectEqualStrings(
        HEAD ++ "local x = select('#', ...)\n\nlocal y = 2\nlocal z = 3\n-- truncated: 4 more " ++
            "statements ran\n-- not run: 1 statements\n",
        whole,
    );
    try expect_lua(whole);
    const limit = HEAD.len + 27 + MARK;
    const small = try text(arena, source, record, limit);
    try testing.expectEqualStrings(
        HEAD ++ "local x = select('#', ...)\n-- truncated: 6 more statements ran\n-- not run: 1 " ++
            "statements\n",
        small,
    );
    try testing.expect(small.len <= limit);
    try expect_lua(small);
}

test "codemode executed: one call at a time, each call ends its group" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const spans: []const TopSpan = &.{
        .{ .start = 0, .end = 1 },
        .{ .start = 2, .end = 3 },
        .{ .start = 4, .end = 5 },
        .{ .start = 4, .end = 5 },
        .{ .start = 6, .end = 7 },
    };
    // Statements 0 and 1 call; 2 and 3 are one label; 4 never runs.
    const calls: []const failure.Call = &.{
        .{ .name = "read", .what = "", .failed = false, .run = 0 },
        .{ .name = "read", .what = "", .failed = false, .run = 1 },
        .{ .name = "write", .what = "", .failed = false, .run = 1 },
    };
    const record = try sequential(arena, spans, &.{ 0, 1, 2, 3 }, 5, calls, "");
    try testing.expectEqual(3, record.stmts.len);
    try testing.expectEqual(0, record.stmts[0].group);
    try testing.expectEqual(1, record.stmts[1].group);
    try testing.expectEqual(3, record.stmts[2].group);
    try testing.expectEqual(2, record.calls[2].group);
    try testing.expectEqual(1, record.unrecorded);
    try testing.expectEqual(1, record.not_run);
}
