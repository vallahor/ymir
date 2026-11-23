//! The order of a file finder's answer when fff does not rank it: the paths that hold the
//! query's characters in order, best first. A match in the file name counts more than one in
//! the folders, and so do matches at a word start and matches side by side.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

/// The longest query.
pub const QUERY_BYTES_MAX: u32 = 256;
/// The most paths one ranking reads.
pub const PATHS_MAX: u32 = 1_000_000;

const MATCH_SCORE: i32 = 16;
const NAME_BONUS: i32 = 64;
const WORD_BONUS: i32 = 12;
const NEXT_BONUS: i32 = 16;
const CASE_BONUS: i32 = 1;
const GAP_COST_MAX: i32 = 8;

/// The score of `path` for `query`, higher is better; null: the characters of `query` (without
/// spaces) are not in `path` in this order. The compare ignores ASCII case.
pub fn score(query: []const u8, path: []const u8) ?i32 {
    assert(query.len <= QUERY_BYTES_MAX);
    const name_start = if (std.mem.findScalarLast(u8, path, '/')) |cut| cut + 1 else 0;
    if (match(query, path, name_start)) |in_name| return in_name + NAME_BONUS;
    return match(query, path, 0);
}

/// The leftmost match of `query` in `path` from `from` on, and its score.
fn match(query: []const u8, path: []const u8, from: usize) ?i32 {
    var total: i32 = 0;
    var at = from;
    var previous: ?usize = null;
    for (query) |wanted| {
        if (wanted == ' ') continue;
        const lower = std.ascii.toLower(wanted);
        while (at < path.len and std.ascii.toLower(path[at]) != lower) at += 1;
        if (at == path.len) return null;
        total += MATCH_SCORE;
        if (previous) |last| {
            if (last + 1 == at) {
                total += NEXT_BONUS;
            } else {
                total -= @min(GAP_COST_MAX, @as(i32, @intCast(@min(at - last, GAP_COST_MAX))));
            }
        }
        if (at == 0 or word_end(path[at - 1])) total += WORD_BONUS;
        if (path[at] == wanted) total += CASE_BONUS;
        previous = at;
        at += 1;
    }
    return total;
}

fn word_end(byte: u8) bool {
    return switch (byte) {
        '/', '_', '-', '.', ' ' => true,
        else => false,
    };
}

const Scored = struct { score: i32, index: u32 };

/// The best `limit` of `paths` for `query`, best first. Equal scores: the shorter path first,
/// then name order.
pub fn best(
    arena: Allocator,
    query: []const u8,
    paths: []const []const u8,
    limit: u32,
) Allocator.Error![]const []const u8 {
    assert(limit >= 1);
    assert(paths.len <= PATHS_MAX);
    var scored: std.ArrayList(Scored) = try .initCapacity(arena, paths.len);
    for (paths, 0..) |path, index| {
        const value = score(query, path) orelse continue;
        scored.appendAssumeCapacity(.{ .score = value, .index = @intCast(index) });
    }
    const Order = struct {
        paths: []const []const u8,
        fn before(order: @This(), a: Scored, b: Scored) bool {
            if (a.score != b.score) return a.score > b.score;
            const a_path = order.paths[a.index];
            const b_path = order.paths[b.index];
            if (a_path.len != b_path.len) return a_path.len < b_path.len;
            return std.mem.order(u8, a_path, b_path) == .lt;
        }
    };
    std.mem.sort(Scored, scored.items, Order{ .paths = paths }, Order.before);
    const count = @min(scored.items.len, limit);
    const out = try arena.alloc([]const u8, count);
    for (out, scored.items[0..count]) |*to, item| to.* = paths[item.index];
    return out;
}

const testing = std.testing;

test "search rank: a match needs the query's characters in order, case aside" {
    try testing.expect(score("mz", "src/main.zig") != null);
    try testing.expect(score("MAIN", "src/main.zig") != null);
    try testing.expect(score("src main", "src/main.zig") != null);
    try testing.expectEqual(null, score("zm", "main.z"));
    try testing.expectEqual(null, score("x", "src/main.zig"));
    // The empty query matches each path with the same score.
    try testing.expectEqual(score("", "a"), score("", "b/c"));
}

test "search rank: the file name, word starts and neighbours rank first" {
    // In the file name before in a folder.
    try testing.expect(score("main", "src/main.zig").? > score("main", "main/other.zig").?);
    // At a word start before inside a word.
    try testing.expect(score("rz", "read_zone.txt").? > score("rz", "frozen.txt").?);
    // Side by side before apart.
    try testing.expect(score("ab", "ab.txt").? > score("ab", "a_b.txt").?);
}

test "search rank: best keeps the limit, and ties go to the shorter path, then name order" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const paths = [_][]const u8{
        "docs/main.md",
        "src/deep/main.zig",
        "src/main.zig",
        "README.md",
        "src/other.zig",
    };
    const found = try best(arena, "main", &paths, 3);
    try testing.expectEqual(3, found.len);
    // Equal scores and lengths: name order.
    try testing.expectEqualStrings("docs/main.md", found[0]);
    try testing.expectEqualStrings("src/main.zig", found[1]);
    try testing.expectEqualStrings("src/deep/main.zig", found[2]);
    const all = try best(arena, "", &paths, 10);
    try testing.expectEqual(5, all.len);
    try testing.expectEqualStrings("README.md", all[0]);
    try testing.expectEqualStrings("docs/main.md", all[1]);
    try testing.expectEqualStrings("src/main.zig", all[2]);
    const none = try best(arena, "qqq", &paths, 10);
    try testing.expectEqual(0, none.len);
}
