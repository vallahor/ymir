//! The required literals of a pattern: a set of ASCII strings, one of which is in the text of
//! every match. A text with none of them cannot match, so a search skips it without a run of
//! the engine. The analysis reads the syntax tree and gives up (null) on what it cannot bound.
const std = @import("std");
const pike = @import("pike.zig");
const prefilter = @import("prefilter.zig");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;

/// The strings that one node can match, or that one of is in every match of it.
const Set = []const []const u8;

const SET_MAX = 256;
const CROSS_MAX = 32;
const LITERAL_BYTES_MAX = 32;
/// A shorter literal is on most lines: its test costs more than it saves.
const LITERAL_BYTES_MIN = 2;
const DEPTH_MAX = 200;

const LONG_S = "\u{17F}";
const KELVIN = "\u{212A}";

pub const Required = struct {
    literals: prefilter.MultiLiteral = .{},
    /// A literal has a `k` or an `s` that also matches KELVIN SIGN or LONG S (case folding).
    wide: bool = false,

    /// True when a match in `text` is possible; false is a proof that there is none.
    pub fn may_match(required: *const Required, text: []const u8) bool {
        if (!required.literals.enabled) return true;
        if (required.literals.contains_any(text)) return true;
        if (!required.wide) return false;
        return std.mem.find(u8, text, LONG_S) != null or std.mem.find(u8, text, KELVIN) != null;
    }
};

/// What is known of one node. `exact`: the node matches one of these strings and nothing else.
/// `need`: each match of the node contains one of these.
const Facts = struct {
    exact: ?Set = null,
    need: ?Set = null,
};

const EMPTY_TEXT: Set = &.{""};

const Analysis = struct {
    arena: Allocator,
    tree: pike.Tree,
    folded: bool = false,
    wide: bool = false,

    /// Recursion: bounded by DEPTH_MAX.
    fn facts_of(s: *Analysis, node: u32, depth: u32) Allocator.Error!Facts {
        if (depth > DEPTH_MAX) return .{};
        switch (s.tree.view(node)) {
            .empty => return .{ .exact = EMPTY_TEXT },
            .byte => |byte| return .{ .exact = try s.one(byte) },
            .letter => |letter| {
                s.folded = true;
                s.wide = s.wide or letter.wide;
                return .{ .exact = try s.one(letter.lower) };
            },
            .inner => |inner| return s.facts_of(inner, depth + 1),
            .repeated => |inner| {
                const facts = try s.facts_of(inner, depth + 1);
                return .{ .need = better(facts.need, facts.exact) };
            },
            .concat => |items| return s.concat(items, depth),
            .alternation => |sides| {
                const left = try s.facts_of(sides[0], depth + 1);
                const right = try s.facts_of(sides[1], depth + 1);
                return .{
                    .exact = try s.either(left.exact, right.exact),
                    .need = try s.either(
                        better(left.need, left.exact),
                        better(right.need, right.exact),
                    ),
                };
            },
            .other => return .{},
        }
    }

    fn concat(s: *Analysis, items: []const u32, depth: u32) Allocator.Error!Facts {
        var need: ?Set = null;
        var run: Set = EMPTY_TEXT;
        var exact = true;
        for (items) |item| {
            const facts = try s.facts_of(item, depth + 1);
            need = better(need, facts.need);
            if (facts.exact) |tail| {
                if (try s.cross(run, tail)) |joined| {
                    run = joined;
                    continue;
                }
            }
            exact = false;
            need = better(need, run);
            run = facts.exact orelse EMPTY_TEXT;
        }
        return .{ .exact = if (exact) run else null, .need = better(need, run) };
    }

    fn one(s: *Analysis, byte: u8) Allocator.Error!Set {
        const text = try s.arena.dupe(u8, &.{byte});
        return s.arena.dupe([]const u8, &.{text});
    }

    fn either(s: *Analysis, left: ?Set, right: ?Set) Allocator.Error!?Set {
        const a = left orelse return null;
        const b = right orelse return null;
        if (a.len + b.len > SET_MAX) return null;
        return try std.mem.concat(s.arena, []const u8, &.{ a, b });
    }

    /// Each string of `heads` followed by each of `tails`; null over the limits.
    fn cross(s: *Analysis, heads: Set, tails: Set) Allocator.Error!?Set {
        if (heads.len * tails.len > @max(CROSS_MAX, heads.len, tails.len)) return null;
        const joined = try s.arena.alloc([]const u8, heads.len * tails.len);
        for (heads, 0..) |head, i| {
            for (tails, 0..) |tail, j| {
                if (head.len + tail.len > LITERAL_BYTES_MAX) return null;
                joined[i * tails.len + j] = try std.mem.concat(s.arena, u8, &.{ head, tail });
            }
        }
        return joined;
    }
};

/// The more selective of two sets: the longer shortest literal, then fewer literals.
fn better(left: ?Set, right: ?Set) ?Set {
    const a = left orelse return right;
    const b = right orelse return a;
    const a_len = shortest(a);
    const b_len = shortest(b);
    if (a_len == b_len) return if (b.len < a.len) b else a;
    return if (b_len > a_len) b else a;
}

fn shortest(set: Set) usize {
    assert(set.len > 0);
    var len: usize = std.math.maxInt(usize);
    for (set) |text| len = @min(len, text.len);
    return len;
}

/// The required literals of `pattern`, in `arena`; none (every text may match) when the
/// pattern has no useful ones or does not parse.
pub fn of_pattern(
    arena: Allocator,
    pattern: []const u8,
    flags: pike.Flags,
) Allocator.Error!Required {
    // A run in byte mode takes these characters of the pattern as separate bytes.
    if (std.mem.find(u8, pattern, LONG_S) != null) return .{};
    if (std.mem.find(u8, pattern, KELVIN) != null) return .{};
    const tree = try pike.Tree.init(arena, pattern, flags) orelse return .{};
    var analysis: Analysis = .{ .arena = arena, .tree = tree };
    const facts = try analysis.facts_of(tree.root, 0);
    const set = better(facts.need, facts.exact) orelse return .{};
    if (shortest(set) < LITERAL_BYTES_MIN) return .{};
    return .{
        .literals = try .init_alloc(arena, set, analysis.folded),
        .wide = analysis.wide,
    };
}
