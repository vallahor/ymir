//! The Markdown form of a net: the round trip of canonical text, the canonical text of accepted
//! non-canonical input, and the refusals with their md lines.
const std = @import("std");
const testing = std.testing;
const markdown = @import("markdown.zig");

/// The skeleton of a net file, byte for byte from docs/nets.md lines 80 to 126.
const SKELETON =
    \\# net retry-once
    \\
    \\## Purpose
    \\
    \\Run a command. When it fails, wait 10 seconds and run it one more time.
    \\
    \\## Places
    \\
    \\| place | capacity | note |
    \\|---|---|---|
    \\| job | 1 | the command and the try count |
    \\| tried | 1 | the result of one try |
    \\| done | - | the last result |
    \\
    \\## Transitions
    \\
    \\| transition | in | out | handler | note |
    \\|---|---|---|---|---|
    \\| attempt | job | tried | bash | run the command |
    \\| again | tried | job | timer | the first try failed |
    \\| finish | tried | done | lua | it passed, or it was the second try |
    \\
    \\## Code
    \\
    \\```lua attempt.run
    \\return {cmd = tok.job.cmd, timeout = 60}
    \\```
    \\
    \\```lua attempt.done
    \\return {tried = {{cmd = tok.job.cmd, tries = tok.job.tries + 1, exit = res.exit}}}
    \\```
    \\
    \\```lua again.when
    \\return tok.tried.exit ~= 0 and tok.tried.tries < 2
    \\```
    \\
    \\```lua again.run
    \\return {seconds = 10}
    \\```
    \\
    \\```lua again.done
    \\return {job = {{cmd = tok.tried.cmd, tries = tok.tried.tries}}}
    \\```
    \\
    \\```lua finish.when
    \\return tok.tried.exit == 0 or tok.tried.tries >= 2
    \\```
    \\
;

fn printed(arena: std.mem.Allocator, net: *const markdown.Net) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    try markdown.print(net, &out.writer);
    return out.written();
}

fn expect_refusals(source: []const u8, want: []const markdown.Refusal) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const parsed = try markdown.parse(arena_state.allocator(), source);
    const got = switch (parsed) {
        .net => return error.TestUnexpectedResult,
        .refused => |refusals| refusals,
    };
    for (want, 0..) |refusal, index| {
        if (index >= got.len) return error.TestExpectedEqual;
        try testing.expectEqualStrings(refusal.text, got[index].text);
        try testing.expectEqual(refusal.line, got[index].line);
        try testing.expectEqual(refusal.kind, got[index].kind);
    }
    try testing.expectEqual(want.len, got.len);
}

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "nets markdown: the skeleton parses and prints back byte for byte" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parsed = try markdown.parse(arena, SKELETON);
    const net = switch (parsed) {
        .net => |net| net,
        .refused => |refusals| {
            std.debug.print("{d}: {s}\n", .{ refusals[0].line, refusals[0].text });
            return error.TestUnexpectedResult;
        },
    };
    try testing.expectEqualStrings("retry-once", net.name);
    try testing.expectEqual(3, net.places.len);
    try testing.expectEqual(1, net.places[0].capacity);
    try testing.expectEqual(markdown.CAPACITY_NONE, net.places[2].capacity);
    try testing.expectEqual(3, net.transitions.len);
    try testing.expectEqual(.timer, net.transitions[1].handler);
    try testing.expectEqualStrings("return {seconds = 10}\n", net.transitions[1].run);
    try testing.expectEqualStrings("", net.transitions[2].run);
    try testing.expectEqualStrings(SKELETON, try printed(arena, &net));
}

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "nets markdown: accepted non-canonical text prints as the canonical text" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Extra spaces in cells, a `|:---|` separator, a limit row with its default value, CR LF
    // line ends, notes with trailing blank lines (docs/nets.md, "The canonical form").
    const source = "# net small\r\n\r\n## Purpose\r\n\r\nOne.\r\nTwo.\r\n\r\n## Limits\r\n\r\n" ++
        "| limit | value |\r\n|:---|---:|\r\n| tokens | 256 |\r\n| open | 4 |\r\n\r\n" ++
        "## Places\r\n\r\n|  place | capacity | note  |\r\n|:---|:---:|---|\r\n" ++
        "|  a  |  2 | - |\r\n| b | - |  last  |\r\n\r\n## Transitions\r\n\r\n" ++
        "| transition | in | out | handler | note |\r\n|---|---|---|---|---|\r\n" ++
        "| move | a*2 ,b | b,a | lua | - |\r\n\r\n## Code\r\n\r\n```lua move.run\r\n" ++
        "return {}\r\n```\r\n\r\n## Notes\r\n\r\n# not a heading\r\n\r\n\r\n";
    const canonical = "# net small\n\n## Purpose\n\nOne.\nTwo.\n\n## Limits\n\n" ++
        "| limit | value |\n|---|---|\n| open | 4 |\n\n## Places\n\n" ++
        "| place | capacity | note |\n|---|---|---|\n| a | 2 | - |\n| b | - | last |\n\n" ++
        "## Transitions\n\n| transition | in | out | handler | note |\n|---|---|---|---|---|\n" ++
        "| move | a*2, b | b, a | lua | - |\n\n## Code\n\n```lua move.run\nreturn {}\n```\n\n" ++
        "## Notes\n\n# not a heading\n";
    const net = switch (try markdown.parse(arena, source)) {
        .net => |net| net,
        .refused => return error.TestUnexpectedResult,
    };
    try testing.expectEqualStrings("One.\nTwo.", net.purpose);
    try testing.expectEqual(4, net.limits[@backingInt(markdown.Limit.open)]);
    try testing.expectEqual(2, net.transitions[0].input[0].weight);
    try testing.expectEqualStrings(canonical, try printed(arena, &net));
    // The canonical text is a fixed point.
    const again = switch (try markdown.parse(arena, canonical)) {
        .net => |parsed| parsed,
        .refused => return error.TestUnexpectedResult,
    };
    try testing.expectEqualStrings(canonical, try printed(arena, &again));
}

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "nets markdown: table refusals name their lines, in line order" {
    const source = "# net Bad\n\n## Purpose\n\nBad things.\n\n## Places\n\n" ++
        "| place | capacity | note |\n|---|---|---|\n" ++
        "| a | 0 | - |\n" ++ // line 11
        "| b | - | - |\n" ++ // line 12
        "| a | 1 | - |\n" ++ // line 13
        "| lonely | - | - |\n\n" ++ // line 14
        "## Transitions\n\n| transition | in | out | handler | note |\n|---|---|---|---|---|\n" ++
        "| go | a, a | c | bash | - |\n" ++ // line 20
        "| end | b | - | lua | - |\n" ++ // line 21
        "| move | b*65 | - | fly | - |\n"; // line 22
    try expect_refusals(source, &.{
        .{ .line = 1, .kind = .net_name, .text = "the net name must match [a-z][a-z0-9_-]* " ++
            "and have at most 64 bytes" },
        .{ .line = 11, .kind = .capacity, .text = "the capacity must be an integer 1 to 4096, " ++
            "or -" },
        .{ .line = 12, .kind = .place_unused, .text = "the place \"b\" is not used by any " ++
            "transition" },
        .{ .line = 13, .kind = .place_twice, .text = "the place \"a\" is defined twice" },
        .{ .line = 14, .kind = .place_unused, .text = "the place \"lonely\" is not used by any " ++
            "transition" },
        .{ .line = 20, .kind = .arc_twice, .text = "the place \"a\" is listed twice in one " ++
            "cell; use a weight (a*2)" },
        .{ .line = 20, .kind = .place_unknown, .text = "unknown place \"c\"" },
        .{ .line = 20, .kind = .run_needed, .text = "the transition \"go\" needs a block " ++
            "\"go.run\"" },
        .{ .line = 21, .kind = .name_keyword, .text = "the name \"end\" is a Lua keyword" },
        .{ .line = 22, .kind = .weight, .text = "the weight of \"b*65\" must be 2 to 64" },
        .{ .line = 22, .kind = .handler_unknown, .text = "unknown handler \"fly\"; use bash, " ++
            "check, worker, msg, ask_user, wait, timer or lua" },
    });
}

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "nets markdown: block refusals name their lines" {
    const source = "# net blocks\n\n## Purpose\n\nBlocks.\n\n## Places\n\n" ++
        "| place | capacity | note |\n|---|---|---|\n| p | - | - |\n\n" ++
        "## Transitions\n\n| transition | in | out | handler | note |\n|---|---|---|---|---|\n" ++
        "| t1 | p | p | bash | - |\n| t2 | p | - | lua | - |\n\n## Code\n\n" ++
        "```lua t1.done\nreturn {}\n```\n\n" ++ // line 22
        "```lua t1.run\nreturn {cmd = \"true\"}\n```\n\n" ++ // line 26
        "```lua t2.done\nreturn {}\n```\n\n" ++ // line 30
        "```lua zz.run\nreturn 1\n```\n\n" ++ // line 34
        "```lua t1.run\nreturn 2\n```\n\n" ++ // line 38
        "```lua t2.when\nreturn true\n"; // line 42
    try expect_refusals(source, &.{
        .{ .line = 26, .kind = .block_order, .text = "the block \"t1.run\" is out of order" },
        .{ .line = 30, .kind = .lua_done, .text = "a lua transition has no done block" },
        .{ .line = 34, .kind = .block_unknown, .text = "the block \"zz.run\" names no transition" },
        .{ .line = 38, .kind = .block_twice, .text = "the block \"t1.run\" is defined twice" },
        .{ .line = 42, .kind = .block_no_end, .text = "the Lua block has no end" },
    });
}

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "nets markdown: the title, the part order and the file limits are refused" {
    try expect_refusals("net x\n", &.{
        .{ .line = 1, .kind = .title, .text = "the first line must be \"# net NAME\"" },
    });
    try expect_refusals("# net x\n\n## Places\n", &.{.{
        .line = 3,
        .kind = .part_expected,
        .text = "expected \"## Purpose\", found \"## Places\"",
    }});
    try expect_refusals("# net x\n\n## Purpose\n\nx\n\n## Steps\n", &.{
        .{ .line = 7, .kind = .part_unknown, .text = "unknown part \"## Steps\"" },
    });
    try expect_refusals("# net x\n\xff\n", &.{
        .{ .line = 0, .kind = .not_utf8, .text = "the file is not UTF-8" },
    });
    const long: [markdown.FILE_BYTES_MAX + 1]u8 = @splat('a');
    try expect_refusals(&long, &.{
        .{ .line = 0, .kind = .file_long, .text = "the file has more than 65536 bytes" },
    });
}
