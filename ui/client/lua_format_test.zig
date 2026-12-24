//! The layout of a script changes white space only, keeps its lines while the source grows, and
//! finds the statement of a line in both forms.

const std = @import("std");
const testing = std.testing;
const lua_format = @import("lua_format.zig");
const CodeSpan = @import("timeline.zig").CodeSpan;
const Lexer = lua_format.Lexer;
const Script = lua_format.Script;

/// The bytes of each token of `source`, with an end mark after each one.
fn token_bytes(source: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(testing.allocator);
    var lexer: Lexer = .{ .source = source };
    while (try lexer.next()) |token| {
        try out.appendSlice(testing.allocator, source[token.start..token.end]);
        try out.append(testing.allocator, 0);
    }
    return out.toOwnedSlice(testing.allocator);
}

/// `text` with no white space: a check that does not use the lexer of the layout.
fn dense(text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(testing.allocator);
    for (text) |byte| {
        if (!std.ascii.isWhitespace(byte)) try out.append(testing.allocator, byte);
    }
    return out.toOwnedSlice(testing.allocator);
}

fn expect_same_tokens(source: []const u8, text: []const u8) !void {
    const before = try token_bytes(source);
    defer testing.allocator.free(before);
    const after = try token_bytes(text);
    defer testing.allocator.free(after);
    try testing.expectEqualStrings(before, after);
    const dense_before = try dense(source);
    defer testing.allocator.free(dense_before);
    const dense_after = try dense(text);
    defer testing.allocator.free(dense_after);
    try testing.expectEqualStrings(dense_before, dense_after);
}

fn expect_layout(source: []const u8, expected: []const u8) !void {
    var script: Script = try .init(testing.allocator, source, &.{});
    defer script.deinit(testing.allocator);
    try testing.expect(script.has_layout(false));
    try testing.expectEqualStrings(expected, script.text);
    try expect_same_tokens(source, script.text);
    // The layout of a layout is the same text.
    var again: Script = try .init(testing.allocator, script.text, &.{});
    defer again.deinit(testing.allocator);
    try testing.expectEqualStrings(expected, again.text);
}

test "lua format: one statement on each line, a table that fits on one line" {
    try expect_layout(
        "local a={1,b=2;['c']=f(3,-x)} if a then text(git{}) else return end",
        \\local a = {1, b = 2; ['c'] = f(3, -x)}
        \\if a then
        \\  text(git{})
        \\else
        \\  return
        \\end
        ,
    );
    // regression: each number of `lines` had a line of its own (2026-12-24).
    try expect_layout(LONG_TABLES,
        \\return {
        \\  brief = read{
        \\    path = "server/src/runner/coordination.zig",
        \\    lines = {{5085, 5175}}
        \\  }.text,
        \\  led = read{path = "a.zig", lines = {{385, 430}}}.text
        \\}
    );
    // A table on one line ends at column LINE_COLUMNS_MAX at most.
    const fits = "t = {'" ++ @as([64]u8, @splat('x')) ++ "'}";
    try testing.expectEqual(lua_format.LINE_COLUMNS_MAX, fits.len);
    try expect_layout(fits, fits);
    const long = @as([65]u8, @splat('x'));
    try expect_layout("t = {'" ++ long ++ "'}", "t = {\n  '" ++ long ++ "'\n}");
    try expect_layout(
        "for i,v in pairs(t) do while v do break end end repeat x.y[1]=2;n+=1 until not x",
        \\for i, v in pairs(t) do
        \\  while v do
        \\    break
        \\  end
        \\end
        \\repeat
        \\  x.y[1] = 2;
        \\  n += 1
        \\until not x
        ,
    );
    try expect_layout(
        "local function f(a,...) return a,... end local x<const> =function() end goto z ::z::",
        \\local function f(a, ...)
        \\  return a, ...
        \\end
        \\local x <const> = function() end
        \\goto z
        \\::z::
        ,
    );
}

test "lua format: long strings, comments, nested tables and chains keep their bytes" {
    try expect_layout(
        "-- first\nedit{path='a',edits={{line=\"1#x\"," ++
            "replace=[=e[\n  keep   me ]] \n]=e]}}} -- end\n" ++
            "--[==[ long\n  note ]==] local t=x[ [[k]] ]",
        "-- first\nedit{\n  path = 'a',\n  edits = {\n    {\n      line = \"1#x\",\n" ++
            "      replace = [=e[\n  keep   me ]] \n]=e]\n    }\n  }\n} -- end\n" ++
            "--[==[ long\n  note ]==]\nlocal t = x[ [[k]]]",
    );
    try expect_layout(
        "local r=files{path='a'}\n  :where(function(f) return f.lines>9 end) -- big\n  :limit(3)",
        \\local r = files{path = 'a'}
        \\  :where(function(f)
        \\    return f.lines > 9
        \\  end) -- big
        \\  :limit(3)
        ,
    );
    try expect_layout(
        "t={ -- one\n -- two\n}\nx=- -1 y='a\\z  \n b' z=1 ..2",
        \\t = { -- one
        \\  -- two
        \\}
        \\x = - -1
        \\y = 'a\z  
        \\ b'
        \\z = 1 .. 2
        ,
    );
}

test "lua format: a source with a syntax error has no layout" {
    const wrong = [_][]const u8{
        "local x = = 1",        "if x text(1) end", "text(1))",  "x",
        "local s = 'a\nb'",     "return 1 text(2)", "a + b = 3", "end",
        "f{a = 1, b = }",       "goto 1",           "x = @",     "for i do end",
        "local t = {1 2}",      "function (a) end", "a.1 = 2",   "until x",
        "x = function(a,) end", "f() = 1",          "1 = 2",     "if a then until b",
    };
    for (wrong) |source| {
        errdefer std.debug.print("source: {s}\n", .{source});
        var script: Script = try .init(testing.allocator, source, &.{});
        defer script.deinit(testing.allocator);
        try testing.expect(!script.has_layout(false));
    }
    // It keeps the server's colors.
    const spans = [_]CodeSpan{.{ .start = 0, .len = 5, .role = .keyword }};
    var colored: Script = try .init(testing.allocator, "local x = = 1", &spans);
    defer colored.deinit(testing.allocator);
    try testing.expectEqualSlices(CodeSpan, &spans, colored.source_spans);
    // Over the limit of depth, and over the limit of bytes.
    const deep = "x = " ++ @as([400]u8, @splat('(')) ++ "1" ++ @as([400]u8, @splat(')'));
    var script: Script = try .init(testing.allocator, deep, &.{});
    defer script.deinit(testing.allocator);
    try testing.expect(!script.has_layout(true));
}

const SAMPLE =
    "local a = files{path='x'}:where{n={gt=1}} -- c\n" ++
    "if a and not b then text(a.b[1], [=x[ s ]] ]=x]) elseif c then d() else e = -1 end\n" ++
    "local f = function(p, ...) for i = 1, #p do f(i) end return p end\n" ++
    "repeat x += 1; --[[ y ]] until x >= 3 return { [f] = a .. 'q', g{1, {2}} }\n";

const LONG_TABLES =
    "return { brief=read{path=\"server/src/runner/coordination.zig\", " ++
    "lines={{5085,5175}}}.text,\n" ++
    "  led=read{path=\"a.zig\", lines={{385,430}}}.text }";

test "lua format: the lines of a script that grows stay, and only its last line changes" {
    const gpa = testing.allocator;
    for ([_][]const u8{ SAMPLE, LONG_TABLES }) |source| {
        var whole: Script = try .init(gpa, source, &.{});
        defer whole.deinit(gpa);
        try testing.expect(whole.has_layout(false));
        for (1..source.len) |len| {
            errdefer std.debug.print("start: {s}\n", .{source[0..len]});
            // A symbol of two bytes can be cut in the middle: the next byte repairs it.
            var part: Script = try .init(gpa, source[0..len], &.{});
            defer part.deinit(gpa);
            if (!part.has_layout(true)) continue;
            try expect_same_tokens(source[0..len], part.text);
            const kept = std.mem.findScalarLast(u8, part.text, '\n') orelse continue;
            try testing.expectStringStartsWith(whole.text, part.text[0..kept]);
        }
    }
    var part: Script = try .init(gpa, "text(git{'a',\n  'b", &.{});
    defer part.deinit(gpa);
    try testing.expect(part.has_layout(true));
    try testing.expect(!part.has_layout(false));
    try testing.expectEqualStrings("text(git{'a', 'b", part.text);
}

test "lua format: random sources do not crash and keep their tokens" {
    const gpa = testing.allocator;
    const parts = [_][]const u8{
        "local ", "x",      " ",     "\n",       "=",    "{",       "}",  "(",    ")",    "[",  "]",
        "[[",     "]]",     "-",     "--",       "'",    "a.b",     ":m", "()",   "1",    ",",  ";",
        "if ",    " then ", " end ", "function", " do ", "return ", "..", "[=x[", "]=x]", "\\",
    };
    var random_state: std.Random.DefaultPrng = .init(7);
    const random = random_state.random();
    var laid_out: u32 = 0;
    for (0..20_000) |_| {
        var buffer: [256]u8 = undefined;
        var source: std.ArrayList(u8) = .initBuffer(&buffer);
        for (0..random.intRangeAtMost(usize, 1, 14)) |_| {
            source.appendSliceAssumeCapacity(parts[random.uintLessThan(usize, parts.len)]);
        }
        errdefer std.debug.print("source: {s}\n", .{source.items});
        var script: Script = try .init(gpa, source.items, &.{});
        defer script.deinit(gpa);
        if (!script.has_layout(true)) continue;
        laid_out += 1;
        try expect_same_tokens(source.items, script.text);
    }
    try testing.expect(laid_out > 500);
}

fn expect_statement(source: []const u8, line: u32, form: lua_format.Form, want: ?[]const u8) !void {
    var script: Script = try .init(testing.allocator, source, &.{});
    defer script.deinit(testing.allocator);
    const range = script.statement_at(source, line, form) orelse
        return testing.expectEqual(null, want);
    const text = if (form == .formatted) script.text else source;
    try testing.expectEqualStrings(want orelse "", text[range.start..range.end]);
}

test "lua format: the statement of a line, in both forms" {
    const source = "local a = 1\nif a then\n  text(git{\n    'x'})\n  b()\nend\n\n-- c\nd() e()";
    try expect_statement(source, 1, .executed, "local a = 1");
    // Line 4 starts no statement: the innermost one around it is the call.
    try expect_statement(source, 4, .executed, "text(git{\n    'x'})");
    try expect_statement(source, 4, .formatted, "text(git{'x'})");
    try expect_statement(source, 5, .formatted, "b()");
    // Two statements on one line: the line does not tell which of them failed.
    try expect_statement(source, 9, .formatted, "d()\ne()");
    try expect_statement(source, 9, .executed, "d() e()");
    // No statement, no line, no such line.
    try expect_statement(source, 7, .executed, null);
    try expect_statement(source, 0, .executed, null);
    try expect_statement(source, 90, .formatted, null);
    // With no layout the line itself has the mark.
    try expect_statement("a()\nb( = 1\n", 2, .executed, "b( = 1");
    try expect_statement("a()\nb( = 1\n", 2, .formatted, null);
}

test "lua format: a range has the lines that it touches" {
    const range: lua_format.Range = .{ .start = 4, .end = 9 };
    try testing.expect(!range.has_line(0, 3));
    try testing.expect(range.has_line(2, 6));
    try testing.expect(range.has_line(6, 6));
    try testing.expect(range.has_line(8, 20));
    try testing.expect(!range.has_line(9, 9));
}

test "lua format: the server's colors move with their tokens, also inside a long string" {
    const gpa = testing.allocator;
    const source = "f{a=[=x[fn  y]=x],b=1}";
    const spans = [_]CodeSpan{
        .{ .start = 0, .len = 4, .role = .function }, // f { a =
        .{ .start = 8, .len = 2, .role = .keyword }, // fn, in the string
        .{ .start = 12, .len = 1, .role = .type }, // y, in the string
    };
    var script: Script = try .init(gpa, source, &spans);
    defer script.deinit(gpa);
    const Colored = struct { []const u8, @FieldType(CodeSpan, "role") };
    const expected = [_]Colored{
        .{ "f", .function }, .{ "{", .function }, .{ "a", .function },        .{ "=", .function },
        .{ "fn", .keyword }, .{ "y", .type },
        // After the last span of the server the kind of the token gives the color.
            .{ ",", .punct_delimiter }, .{ "b", .property },
        .{ "=", .operator }, .{ "1", .number },   .{ "}", .punct_bracket },
    };
    try testing.expectEqual(expected.len, script.text_spans.len);
    for (expected, script.text_spans) |want, span| {
        try testing.expectEqualStrings(want[0], script.text[span.start..][0..span.len]);
        try testing.expectEqual(want[1], span.role);
    }
    try testing.expectEqualSlices(CodeSpan, &spans, script.source_spans[0..spans.len]);
}

fn init_and_free(gpa: std.mem.Allocator) !void {
    var script: Script = try .init(gpa, SAMPLE, &.{.{ .start = 0, .len = 5, .role = .keyword }});
    script.deinit(gpa);
}

test "lua format: each failed allocation is an error and leaks nothing" {
    try testing.checkAllAllocationFailures(testing.allocator, init_and_free, .{});
}
