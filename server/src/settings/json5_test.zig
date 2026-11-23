//! Tests of the JSON5 reader: one per form, one per error, the limits, and seeded random
//! plain JSON against `std.json` (the reference).

const std = @import("std");
const json5 = @import("json5.zig");
const testing = std.testing;
const Value = std.json.Value;

fn stringify(gpa: std.mem.Allocator, value: Value) ![]u8 {
    return std.json.Stringify.valueAlloc(gpa, value, .{});
}

/// `text` (JSON5) reads as the value of `strict` (plain JSON read by std.json).
fn expect_same(text: []const u8, strict: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const want = try std.json.parseFromSliceLeaky(Value, arena.allocator(), strict, .{});
    const got = json5.parse(arena.allocator(), text, .{}, null) catch |err| {
        std.debug.print("text {f}: {t}\n", .{ std.zig.fmtString(text), err });
        return err;
    };
    const want_text = try stringify(arena.allocator(), want);
    const got_text = try stringify(arena.allocator(), got);
    testing.expectEqualStrings(want_text, got_text) catch |err| {
        std.debug.print("text {f}\n", .{std.zig.fmtString(text)});
        return err;
    };
    try testing.expectEqual(std.meta.activeTag(want), std.meta.activeTag(got));
}

fn expect_error(want: json5.Error, text: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const result = json5.parse(arena.allocator(), text, .{}, null);
    testing.expectError(want, result) catch |err| {
        std.debug.print("text {f}\n", .{std.zig.fmtString(text)});
        return err;
    };
}

test "json5: comments" {
    try expect_same("// c\n{\"a\":1}", "{\"a\":1}");
    try expect_same("/* c\n */{\"a\":1}", "{\"a\":1}");
    try expect_same("// c\r{\"a\":1}", "{\"a\":1}");
    try expect_same("[1 /* x */, // y\n 2]", "[1,2]");
    try expect_same("1 // end", "1");
}

test "json5: trailing commas" {
    try expect_same("{\"a\":1,}", "{\"a\":1}");
    try expect_same("[1,2,]", "[1,2]");
}

test "json5: unquoted keys" {
    try expect_same("{a_$1:1}", "{\"a_$1\":1}");
    try expect_same("{$b:1, _c: 2}", "{\"$b\":1,\"_c\":2}");
    try expect_same(
        "{null:1,true:2,false:3,NaN:4,Infinity:5}",
        "{\"null\":1,\"true\":2,\"false\":3,\"NaN\":4,\"Infinity\":5}",
    );
}

test "json5: single-quoted strings" {
    try expect_same("'a'", "\"a\"");
    try expect_same("'a\"b\\''", "\"a\\\"b'\"");
    try expect_same("{'k':'v'}", "{\"k\":\"v\"}");
}

test "json5: hexadecimal integers" {
    try expect_same("0x1F", "31");
    try expect_same("-0x1f", "-31");
    try expect_same("+0XaB", "171");
    try expect_same("0x7FFFFFFFFFFFFFFF", "9223372036854775807");
    try expect_same("-0x8000000000000000", "-9223372036854775808");
}

test "json5: decimal points and plus signs" {
    try expect_same(".5", "0.5");
    try expect_same("5.", "5.0");
    try expect_same("-.5", "-0.5");
    try expect_same("+.5", "0.5");
    try expect_same("5.e2", "5.0e2");
    try expect_same(".5e1", "0.5e1");
    try expect_same("+1", "1");
    try expect_same("+1.5", "1.5");
    try expect_same("+0", "0");
    try expect_same("1.0", "1.0");
    try expect_same("1E2", "1E2");
}

test "json5: numbers as std.json reads them" {
    try expect_same("99999999999999999999999", "99999999999999999999999");
    try expect_same("9223372036854775808", "9223372036854775808");
    try expect_same("-0", "-0");
    try expect_same("-0.0", "-0.0");
    try expect_same("1e-400", "1e-400");
    try expect_same("1e400", "1e400");
}

test "json5: Infinity and NaN" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const words = [_][]const u8{ "Infinity", "+Infinity", "-Infinity", "NaN", "+NaN", "-NaN" };
    const signs = [_]f64{ 1, 1, -1, 0, 0, 0 };
    for (words, signs) |word, sign| {
        const value = try json5.parse(arena.allocator(), word, .{}, null);
        if (sign == 0) {
            try testing.expect(std.math.isNan(value.float));
        } else {
            try testing.expect(std.math.isInf(value.float));
            try testing.expectEqual(sign < 0, value.float < 0);
        }
    }
}

test "json5: non_finite false refuses Infinity and NaN" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const options: json5.Options = .{ .non_finite = false };
    try testing.expectError(
        error.InvalidNumber,
        json5.parse(arena.allocator(), "[Infinity]", options, null),
    );
    try testing.expectError(
        error.InvalidNumber,
        json5.parse(arena.allocator(), "{a: -NaN}", options, null),
    );
    _ = try json5.parse(arena.allocator(), "{NaN: 1.5}", options, null);
}

test "json5: escapes" {
    try expect_same("\"\\x41\"", "\"A\"");
    try expect_same("\"\\v\"", "\"\\u000b\"");
    try expect_same("\"\\0\"", "\"\\u0000\"");
    try expect_same("\"\\q\"", "\"q\"");
    try expect_same("'\\''", "\"'\"");
    try expect_same("\"\\b\\f\\n\\r\\t\\/\\\\\"", "\"\\b\\f\\n\\r\\t/\\\\\"");
    try expect_same("\"\\uD83D\\uDE00\"", "\"\\uD83D\\uDE00\"");
    try expect_same("\"\\uD800\"", "\"\\uFFFD\"");
    try expect_same("\"\\uDC00x\"", "\"\\uFFFDx\"");
    try expect_same("\"\\\u{e9}\"", "\"\u{e9}\"");
}

test "json5: escaped line breaks" {
    try expect_same("\"a\\\nb\"", "\"ab\"");
    try expect_same("\"a\\\r\nb\"", "\"ab\"");
    try expect_same("\"a\\\rb\"", "\"ab\"");
    try expect_same("\"a\\\u{2028}b\"", "\"ab\"");
    try expect_same("\"a\\\u{2029}b\"", "\"ab\"");
}

test "json5: raw characters in strings" {
    try expect_same("\"a\tb\"", "\"a\\tb\"");
    try expect_same("\"a\u{2028}b\"", "\"a\u{2028}b\"");
}

test "json5: white space" {
    try expect_same(
        "\u{a0}\u{1680}\u{2000}\u{200a}\u{2028}\u{2029}\u{202f}\u{205f}\u{3000}\u{feff}\x0b\x0c1",
        "1",
    );
    try expect_same("\u{feff}{}", "{}");
}

test "json5: document level" {
    try expect_same("{}\x00\x00", "{}");
    try expect_same("'x'", "\"x\"");
    try expect_same(" [ ] ", "[]");
    try expect_same("[[],{}]", "[[],{}]");
}

test "json5: errors" {
    try expect_error(error.UnexpectedToken, "[1 /* x");
    try expect_error(error.UnexpectedToken, "[1,,]");
    try expect_error(error.UnexpectedToken, "[,]");
    try expect_error(error.UnexpectedToken, "[1 2]");
    try expect_error(error.UnexpectedToken, "-");
    try expect_error(error.UnexpectedToken, "-x");
    try expect_error(error.UnexpectedToken, "{} x");
    try expect_error(error.UnexpectedToken, "{}{}");
    try expect_error(error.UnexpectedToken, "{}\x00x");
    try expect_error(error.UnexpectedToken, "");
    try expect_error(error.UnexpectedToken, " \n// c\n");
    try expect_error(error.UnexpectedToken, "{\"a\":1");
    try expect_error(error.UnexpectedToken, "[1");
    try expect_error(error.UnexpectedToken, "[abc]");
    try expect_error(error.UnexpectedToken, "[#]");
    try expect_error(error.UnexpectedToken, "/* open");
    try expect_error(error.ExpectedKey, "{1:2}");
    try expect_error(error.ExpectedKey, "{-a:1}");
    try expect_error(error.ExpectedKey, "{+a:1}");
    try expect_error(error.ExpectedKey, "{-Infinity:1}");
    try expect_error(error.ExpectedKey, "{\x00}");
    try expect_error(error.ExpectedKey, "{,}");
    try expect_error(error.ExpectedColon, "{a 1}");
    try expect_error(error.ExpectedColon, "{a=1}");
    try expect_error(error.DuplicateKey, "{\"a\":1,a:2}");
    try expect_error(error.InvalidNumber, "0x");
    try expect_error(error.InvalidNumber, ".");
    try expect_error(error.InvalidNumber, ".e5");
    try expect_error(error.InvalidNumber, "01");
    try expect_error(error.InvalidNumber, "1e");
    try expect_error(error.InvalidNumber, "{a:-01}");
    // A hexadecimal integer outside i64 is out of range.
    try expect_error(error.NumberOutOfRange, "0x8000000000000000");
    try expect_error(error.NumberOutOfRange, "-0x8000000000000001");
    try expect_error(error.NumberOutOfRange, "0x10000000000000000");
    try expect_error(error.InvalidString, "\"\\xZ1\"");
    try expect_error(error.InvalidString, "\"\\01\"");
    try expect_error(error.InvalidString, "\"\\1\"");
    try expect_error(error.InvalidString, "\"\\u12G4\"");
    try expect_error(error.InvalidString, "\"a\rb\"");
    try expect_error(error.InvalidString, "\"a\nb\"");
    try expect_error(error.InvalidString, "\"abc");
    try expect_error(error.InvalidString, "'abc\\");
    try expect_error(error.InvalidString, "{'a\nb':1}");
}

test "json5: invalid UTF-8 is refused, with its place" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var diagnostics: json5.Diagnostics = .{};
    // In a string.
    try testing.expectError(
        error.InvalidUtf8,
        json5.parse(arena.allocator(), "{a:\n 'x\xff'}", .{}, &diagnostics),
    );
    try testing.expectEqual(@as(u32, 2), diagnostics.line);
    try testing.expectEqual(@as(u32, 4), diagnostics.column);
    // In a comment, a cut sequence at the end, and an encoded surrogate half.
    try expect_error(error.InvalidUtf8, "// \xc3\n1");
    try expect_error(error.InvalidUtf8, "'\xe2\x80'");
    try expect_error(error.InvalidUtf8, "'\xed\xa0\x80'");
}

// The JSON5 1.0.0 cases of the 2026-11-21 compiler update notes: one assertion per case.

test "json5: README cases that read" {
    var many: std.ArrayList(u8) = .empty;
    defer many.deinit(testing.allocator);
    for (0..250) |_| try many.appendSlice(testing.allocator, "/* c */// c\n");
    try many.append(testing.allocator, '1');
    // 500 comments in a row.
    try expect_same(many.items, "1");
    // Identifier member names.
    try expect_same("{name: 1, _x$9: 2}", "{\"name\":1,\"_x$9\":2}");
    // Single- and double-quoted strings with a line continuation and a \x escape.
    try expect_same("'a\\\nb\\x41'", "\"abA\"");
    try expect_same("\"a\\\nb\\x41\"", "\"abA\"");
    // Numbers.
    try expect_same("+1", "1");
    try expect_same(".5", "0.5");
    try expect_same("1.", "1.0");
    try expect_same("1.e5", "1.0e5");
    try expect_same("0x1f", "31");
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expect(
        std.math.isPositiveInf((try json5.parse(arena.allocator(), "Infinity", .{}, null)).float),
    );
    try testing.expect(
        std.math.isNegativeInf((try json5.parse(arena.allocator(), "-Infinity", .{}, null)).float),
    );
    try testing.expect(
        std.math.isNan((try json5.parse(arena.allocator(), "NaN", .{}, null)).float),
    );
    try testing.expect(
        std.math.isNan((try json5.parse(arena.allocator(), "-NaN", .{}, null)).float),
    );
    // One trailing comma in an object and in an array.
    try expect_same("{a: 1,}", "{\"a\":1}");
    try expect_same("[1,]", "[1]");
}

test "json5: README cases that are refused" {
    try expect_error(error.InvalidNumber, "[1e]");
    try expect_error(error.InvalidNumber, "[01]");
    try expect_error(error.InvalidString, "[\"\\uZZZZ\"]");
    try expect_error(error.InvalidString, "\"abc");
    try expect_error(error.UnexpectedToken, "[1] 2");
    var deep: [2 * 129]u8 = undefined;
    @memset(deep[0..129], '[');
    @memset(deep[129..], ']');
    try expect_error(error.TooDeep, &deep);
    try expect_error(error.InvalidUtf8, "[\"\xff\"]");
}

test "json5: the depth limit" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const deep = 129;
    var text: [2 * deep]u8 = undefined;
    @memset(text[0..deep], '[');
    @memset(text[deep..], ']');
    // 128 levels: the default limit.
    const value = try json5.parse(arena.allocator(), text[1 .. 2 * deep - 1], .{}, null);
    try testing.expectEqual(@as(usize, 1), value.array.items.len);
    var diagnostics: json5.Diagnostics = .{};
    try testing.expectError(
        error.TooDeep,
        json5.parse(arena.allocator(), &text, .{}, &diagnostics),
    );
    try testing.expectEqual(@as(u32, deep), diagnostics.column);
    try testing.expectError(
        error.TooDeep,
        json5.parse(arena.allocator(), "{a:[{}]}", .{ .depth_max = 2 }, null),
    );
    _ = try json5.parse(arena.allocator(), "{a:[]}", .{ .depth_max = 2 }, null);
}

test "json5: the byte limit" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(
        error.TooLarge,
        json5.parse(arena.allocator(), "[1,2]", .{ .bytes_max = 4 }, null),
    );
    _ = try json5.parse(arena.allocator(), "[12]", .{ .bytes_max = 4 }, null);
}

test "json5: diagnostics" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var diagnostics: json5.Diagnostics = .{};
    const text = "{\n  a: 1,\n  // c\n  'a': 2,\n}";
    try testing.expectError(
        error.DuplicateKey,
        json5.parse(arena.allocator(), text, .{}, &diagnostics),
    );
    try testing.expectEqual(@as(u32, 4), diagnostics.line);
    try testing.expectEqual(@as(u32, 3), diagnostics.column);
    try testing.expectEqualStrings("a", diagnostics.key);
    try testing.expectError(
        error.ExpectedColon,
        json5.parse(arena.allocator(), "{a\n  b}", .{}, &diagnostics),
    );
    try testing.expectEqual(@as(u32, 2), diagnostics.line);
    try testing.expectEqual(@as(u32, 3), diagnostics.column);
}

fn parse_in_arena(gpa: std.mem.Allocator, text: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    _ = try json5.parse(arena.allocator(), text, .{}, null);
}

test "json5: out of memory" {
    try testing.checkAllAllocationFailures(testing.allocator, parse_in_arena, .{
        "{a: [1, 'x\\ty', {b: .5}], 'c': \"\\uD83D\\uDE00\", d: +1,}",
    });
}

/// Random plain JSON text: white space, escapes, numbers of every std.json kind, nesting.
fn random_json(
    random: std.Random,
    out: *std.ArrayList(u8),
    gpa: std.mem.Allocator,
    depth: u32,
) !void {
    try random_space(random, out, gpa);
    const kind = random.uintLessThan(u32, if (depth == 0) 6 else 8);
    switch (kind) {
        0 => try out.appendSlice(gpa, "null"),
        1 => try out.appendSlice(gpa, if (random.boolean()) "true" else "false"),
        2 => try random_string(random, out, gpa),
        3 => try out.print(gpa, "{d}", .{random.int(i64)}),
        4 => {
            const numbers = [_][]const u8{
                "0",
                "-0",
                "1.5",
                "-2.25e-3",
                "3E+2",
                "0.0",
                "1e-400",
                "1e30",
                "-1e-7",
                "12.5E10",
                "123456789012345678901234",
                "-9223372036854775809",
            };
            try out.appendSlice(gpa, numbers[random.uintLessThan(usize, numbers.len)]);
        },
        5 => try out.print(gpa, "{d}", .{random.float(f64) * 1000 - 500}),
        6 => {
            try out.append(gpa, '[');
            const count = random.uintLessThan(u32, 4);
            for (0..count) |index| {
                if (index > 0) try out.append(gpa, ',');
                try random_json(random, out, gpa, depth - 1);
            }
            try random_space(random, out, gpa);
            try out.append(gpa, ']');
        },
        else => {
            try out.append(gpa, '{');
            const count = random.uintLessThan(u32, 4);
            for (0..count) |index| {
                if (index > 0) try out.append(gpa, ',');
                try random_space(random, out, gpa);
                // Unique keys: std.json rejects a duplicate key.
                try out.print(gpa, "\"k{d}\\u00e9\"", .{index});
                try random_space(random, out, gpa);
                try out.append(gpa, ':');
                try random_json(random, out, gpa, depth - 1);
            }
            try random_space(random, out, gpa);
            try out.append(gpa, '}');
        },
    }
    try random_space(random, out, gpa);
}

fn random_space(random: std.Random, out: *std.ArrayList(u8), gpa: std.mem.Allocator) !void {
    const spaces = " \t\n\r";
    for (0..random.uintLessThan(u32, 3)) |_|
        try out.append(gpa, spaces[random.uintLessThan(usize, spaces.len)]);
}

fn random_string(random: std.Random, out: *std.ArrayList(u8), gpa: std.mem.Allocator) !void {
    const pieces = [_][]const u8{
        "a",
        "Z",
        " ",
        "\\\"",
        "\\\\",
        "\\/",
        "\\b",
        "\\f",
        "\\n",
        "\\r",
        "\\t",
        "\\u0041",
        "\\u00e9",
        "\\u2028",
        "\\uD83D\\uDE00",
        "\u{e9}",
        "\u{4e2d}",
        "\u{1f600}",
        "'",
        "//",
        "/*",
        "0x1",
    };
    try out.append(gpa, '"');
    for (0..random.uintLessThan(u32, 6)) |_|
        try out.appendSlice(gpa, pieces[random.uintLessThan(usize, pieces.len)]);
    try out.append(gpa, '"');
}

test "json5: plain JSON reads as std.json reads it (seeded random)" {
    var prng: std.Random.DefaultPrng = .init(0x5eed_1505);
    const random = prng.random();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    for (0..500) |_| {
        text.clearRetainingCapacity();
        try random_json(random, &text, testing.allocator, 4);
        try expect_same(text.items, text.items);
    }
}

test "json5: random bytes give a value or an error" {
    var prng: std.Random.DefaultPrng = .init(0xb17e5);
    const random = prng.random();
    const alphabet = "{}[],:'\"\\/*\n\r xu0123456789abcdefe.+-ITNaf\x00\xff";
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var text: [24]u8 = undefined;
    for (0..20_000) |_| {
        const len = random.uintLessThan(usize, text.len + 1);
        for (text[0..len]) |*byte| byte.* = alphabet[random.uintLessThan(usize, alphabet.len)];
        _ = json5.parse(arena.allocator(), text[0..len], .{}, null) catch {};
        _ = arena.reset(.retain_capacity);
    }
}
