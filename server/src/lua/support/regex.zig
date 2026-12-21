//! re.find, re.match, string.find and string.match: one regex/call.zig request a call. The calls
//! work on engine-neutral arguments (PatternArg) and results (PatternResult); pattern.zig gives
//! them from its values.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const call = @import("../../regex/call.zig");
const match = @import("../../regex/match.zig");
const pike = @import("../../regex/pike.zig");
const text = @import("text.zig");

pub const ArgKind = enum(u8) { nil, bool, int, float, string, array, other };

/// One argument of a pattern call.
pub const PatternArg = struct {
    kind: ArgKind = .nil,
    /// string: the text (a slice that lives for the call); other: Lua's type name.
    s: []const u8 = "",
    i: i64 = 0, // int; bool: 0 or 1
    f: f64 = 0, // float
};

/// A result value: a string (a slice of the subject), an integer, or nil.
pub const PatternOut = union(enum) { nil, str: []const u8, int: i64 };

/// The call's results: v[0..n].
pub const PatternResult = struct {
    /// At most v.len.
    n: u32 = 0,
    v: [match.CAPTURES_MAX + 2]PatternOut = @splat(.nil),
};
comptime {
    assert(pike.CAPTURE_GROUPS_MAX - 1 <= match.CAPTURES_MAX);
}

pub const PatternOp = enum(u8) { re_find, re_match, string_find, string_match };

/// A call's results, or an error for the script; at_caller: the error takes the caller's line.
pub const Called = struct {
    r: PatternResult = .{},
    err: ?[]const u8 = null,
    at_caller: bool = false,
};

const MIB: usize = 1 << 20;

/// The limit of one pattern call's subject.
pub const CALL_BYTES_MAX = 1048000;

/// Lua's type(v).
fn arg_type(a: PatternArg) []const u8 {
    return switch (a.kind) {
        .nil => "nil",
        .bool => "boolean",
        .int, .float => "number",
        .string => "string",
        .other => a.s,
        .array => "table",
    };
}

/// tostring(v) (a table: its type). In scratch.
fn arg_text(scratch: Allocator, a: PatternArg) Allocator.Error![]const u8 {
    switch (a.kind) {
        .nil => return "nil",
        .bool => return if (a.i != 0) "true" else "false",
        .int => return scratch.print("{d}", .{a.i}),
        .float => {
            var buf: [text.NUMBER_TEXT_MAX]u8 = undefined;
            return scratch.dupe(u8, text.float_text(&buf, a.f));
        },
        .string => return a.s,
        else => return arg_type(a),
    }
}

fn text_like(a: PatternArg) bool {
    return a.kind == .string or a.kind == .int or a.kind == .float;
}

/// Lua truth: neither nil nor false.
fn truthy(a: PatternArg) bool {
    return a.kind != .nil and !(a.kind == .bool and a.i == 0);
}

/// One pattern call on its four arguments (s, pattern, init, then flags or plain).
pub fn pattern_call(scratch: Allocator, op: PatternOp, args: [4]PatternArg) Allocator.Error!Called {
    return switch (op) {
        .re_find => regex_call(scratch, "re.find: ", false, false, args, true),
        .re_match => regex_call(scratch, "re.match: ", false, true, args, true),
        .string_match => regex_call(scratch, "string.match: ", true, true, args, true),
        // string.find(s, p, init, plain): plain text with plain, else a Lua pattern (no flags)
        .string_find => if (truthy(args[3]))
            plain_find(scratch, args[0], args[1], args[2])
        else
            regex_call(scratch, "string.find: ", true, false, args, false),
    };
}

/// \w \d \s \b in a Lua pattern: a regex habit that silently matches a backslash and a letter.
pub fn regex_escape(s: []const u8) ?[]const u8 {
    if (std.mem.findScalar(u8, s, '\\') == null) return null;
    if (s.len < 2) return null;
    for (0..s.len - 1) |i| {
        if (s[i] == '\\' and (i == 0 or s[i - 1] != '%')) {
            if (std.mem.findScalar(u8, "wdsbWDSB", s[i + 1]) != null) return s[i .. i + 2];
        }
    }
    return null;
}

/// The regex-escape guard's error: prefix is "string.NAME: ".
pub fn regex_escape_text(
    scratch: Allocator,
    prefix: []const u8,
    esc: []const u8,
) Allocator.Error![]const u8 {
    const name = prefix[7 .. prefix.len - 2];
    return scratch.print(
        "{s}the pattern has {s}, a regex escape: Lua patterns write %{s} (%f[%w] for a word " ++
            "edge) and re.{s} takes regex; a literal backslash is %\\",
        .{ prefix, esc, esc[1..], name },
    );
}

pub fn size_text(scratch: Allocator, n: usize) Allocator.Error![]const u8 {
    if (n < MIB) return scratch.print("{d} bytes", .{n});
    const f: f64 = @as(f64, @floatFromInt(n)) / @as(f64, @floatFromInt(MIB));
    return scratch.print("{d:.1} MiB", .{f});
}

pub fn parts_hint(scratch: Allocator, n: usize) Allocator.Error![]const u8 {
    return scratch.print(
        "s:sub(1, {d}), s:sub({d}, {d}), ... ({d} parts)",
        .{ MIB, MIB + 1, 2 * MIB, (n + MIB - 1) / MIB },
    );
}

/// The error of a pattern call over CALL_BYTES_MAX.
pub fn too_long_text(scratch: Allocator, prefix: []const u8, n: usize) Allocator.Error![]const u8 {
    return scratch.print(
        "{s}the text is {s}, over the 1 MiB of one pattern call: match per line (for l in " ++
            "string.lines(s) do ... end; a file: for l in lines(path) do ... end) or on parts: {s}",
        .{ prefix, try size_text(scratch, n), try parts_hint(scratch, n) },
    );
}

/// find: the positions of the first match, then its captures; match: the captures (the whole
/// match when there is no group); nil when nothing matches.
fn regex_call(
    scratch: Allocator,
    prefix: []const u8,
    lua: bool,
    is_match: bool,
    args: [4]PatternArg,
    flags_arg: bool,
) Allocator.Error!Called {
    const s = args[0];
    const p = args[1];
    const init = args[2];
    const flags: PatternArg = if (flags_arg) args[3] else .{};
    if (lua and p.kind == .string) {
        if (regex_escape(p.s)) |esc| return .{
            .err = try regex_escape_text(scratch, prefix, esc),
            .at_caller = true,
        };
    }
    if (!text_like(s) or !text_like(p)) {
        return .{
            .err = try scratch.print(
                "{s}subject and pattern must be strings, got {s} and {s}",
                .{ prefix, arg_type(s), arg_type(p) },
            ),
            .at_caller = true,
        };
    }
    if (flags.kind != .nil and flags.kind != .string) {
        return .{
            .err = try std.mem.concat(
                scratch,
                u8,
                &.{
                    prefix,
                    "flags must be a string of i (ignore case), m (per line), x (ignore spaces)",
                },
            ),
            .at_caller = true,
        };
    }
    const subject = try arg_text(scratch, s);
    const pattern = try arg_text(scratch, p);
    if (subject.len + pattern.len > CALL_BYTES_MAX) {
        return .{ .err = try too_long_text(scratch, prefix, subject.len), .at_caller = true };
    }
    var res: call.Result = .{};
    defer res.deinit(scratch);
    const req: call.Request = .{
        .op = 'f',
        .lua = lua,
        .flags = if (flags.kind == .string) flags.s else "",
        .init = if (init.kind != .nil) try arg_text(scratch, init) else "",
        .pattern = pattern,
        .s = subject,
    };
    var diagnostics: call.Diagnostics = .{};
    call.run(scratch, req, &res, &diagnostics) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => |e| return .{
            .err = try std.mem.concat(
                scratch,
                u8,
                &.{ prefix, try call.describe_with_pattern(scratch, e, diagnostics, pattern) },
            ),
            .at_caller = true,
        },
    };
    var c: Called = .{};
    const ints = res.ints.items;
    if (ints.len == 0) {
        c.r.n = 1;
        return c;
    }
    const g = res.groups;
    assert(ints.len >= 2 * g);
    if (!is_match) {
        c.r.v[0] = .{ .int = ints[0] + 1 };
        c.r.v[1] = .{ .int = ints[1] };
        c.r.n = 2;
        if (g == 1) return c;
    } else if (g == 1) {
        c.r.v[0] = .{ .str = sub_text(subject, ints[0], ints[1]) };
        c.r.n = 1;
        return c;
    }
    for (1..g) |i| {
        const a = ints[2 * i];
        const b = ints[2 * i + 1];
        if (b == -2) {
            c.r.v[c.r.n] = .{ .int = a + 1 }; // a position capture ()
        } else if (b == -3) {
            return .{
                .err = try std.mem.concat(scratch, u8, &.{ prefix, "unfinished capture" }),
                .at_caller = true,
            };
        } else if (a >= 0) {
            c.r.v[c.r.n] = .{ .str = sub_text(subject, a, b) };
        }
        c.r.n += 1;
    }
    return c;
}

/// s[a..b] (0-based, b exclusive), or "" when b < a: Lua's string.sub(s, a+1, b).
fn sub_text(s: []const u8, a: i64, b: i64) []const u8 {
    if (a < b) return s[@intCast(a)..@intCast(b)];
    return "";
}

/// string.find(s, needle, init, true): plain text; one nil past the end or when needle is not
/// there (Lua's fail).
fn plain_find(
    scratch: Allocator,
    s: PatternArg,
    needle: PatternArg,
    init: PatternArg,
) Allocator.Error!Called {
    if (!text_like(s) or !text_like(needle)) {
        return .{
            .err = try scratch.print(
                "string.find(s, needle, init, true): s and needle must be strings, got {s} and {s}",
                .{ arg_type(s), arg_type(needle) },
            ),
        };
    }
    const str_s = try arg_text(scratch, s);
    const nd = try arg_text(scratch, needle);
    if (nd.len > MIB) return .{
        .err = try scratch.print(
            "string.find: the text to find is {s}, over 1 MiB",
            .{try size_text(scratch, nd.len)},
        ),
    };
    var start: i64 = 1;
    switch (init.kind) {
        .nil => {},
        .int => start = init.i,
        .float => {
            const t = float_to_int(init.f) orelse return .{
                .err = "string.find: init must be an integer",
                .at_caller = true,
            };
            start = t;
        },
        else => return .{ .err = "string.find: init must be an integer", .at_caller = true },
    }
    var c: Called = .{};
    const n: i64 = @intCast(str_s.len);
    if (start < 0) start = n + start + 1;
    start = @max(start, 1);
    if (start > n + 1) {
        c.r.n = 1;
        return c;
    }
    var pos = start;
    if (nd.len > 0) {
        const i = std.mem.find(u8, str_s[@intCast(start - 1)..], nd) orelse {
            c.r.n = 1;
            return c;
        };
        pos = start + @as(i64, @intCast(i));
    }
    c.r.v[0] = .{ .int = pos };
    c.r.v[1] = .{ .int = pos + @as(i64, @intCast(nd.len)) - 1 };
    c.r.n = 2;
    return c;
}

/// The integer when f is one (in range).
fn float_to_int(f: f64) ?i64 {
    if (!(f >= -9223372036854775808.0 and f < 9223372036854775808.0)) return null;
    const i: i64 = @intFromFloat(f);
    if (@as(f64, @floatFromInt(i)) != f) return null;
    return i;
}

const testing = std.testing;

test "pattern calls give Lua's results" {
    // Goal: find and match results; method: an arena, results compared.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s: PatternArg = .{ .kind = .string, .s = "hello" };
    const c = try pattern_call(
        a,
        .string_find,
        .{ s, .{ .kind = .string, .s = "(l)(l)" }, .{}, .{} },
    );
    try testing.expectEqual(@as(usize, 4), c.r.n);
    try testing.expectEqual(@as(i64, 3), c.r.v[0].int);
    try testing.expectEqualStrings("l", c.r.v[3].str);
    const e = try pattern_call(
        a,
        .string_match,
        .{ s, .{ .kind = .string, .s = "\\d" }, .{}, .{} },
    );
    try testing.expect(e.at_caller);
    try testing.expect(
        std.mem.startsWith(u8, e.err.?, "string.match: the pattern has \\d, a regex escape"),
    );
    const p = try pattern_call(
        a,
        .string_find,
        .{
            .{ .kind = .string, .s = "a.b.c" },
            .{ .kind = .string, .s = "." },
            .{ .kind = .int, .i = 1 },
            .{ .kind = .bool, .i = 1 },
        },
    );
    try testing.expectEqual(@as(i64, 2), p.r.v[0].int);
}
