//! The Markdown form of a net: the round trip of canonical text, the canonical text of accepted
//! non-canonical input, and the refusals with their md lines.
const std = @import("std");
const testing = std.testing;
const markdown = @import("markdown.zig");

/// The skeleton of a net file, byte for byte from docs/workers.md lines 164 to 210.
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
    // line ends, notes with trailing blank lines (docs/workers.md, "The canonical form").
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

fn check_refusal(
    covered: *[std.enums.values(markdown.RefusalKind).len]bool,
    source: []const u8,
    want: []const markdown.Refusal,
) !void {
    try expect_refusals(source, want);
    for (want) |refusal| covered[@backingInt(refusal.kind)] = true;
}

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "nets markdown: every refusal row of docs/workers.md reports its exact text and line" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var covered: [std.enums.values(markdown.RefusalKind).len]bool = @splat(false);

    // 1. title
    try check_refusal(&covered, "bad title\n", &.{
        .{ .line = 1, .kind = .title, .text = "the first line must be \"# net NAME\"" },
    });
    // 2. net_name (bad character, and over 64 bytes)
    try check_refusal(&covered, "# net Bad\n\n## Purpose\n\nOk.\n\n## Places\n\n" ++
        "| place | capacity | note |\n|---|---|---|\n| a | - | - |\n\n" ++
        "## Transitions\n\n| transition | in | out | handler | note |\n|---|---|---|---|---|\n" ++
        "| go | a | a | lua | - |\n", &.{
        .{ .line = 1, .kind = .net_name, .text = "the net name must match [a-z][a-z0-9_-]* " ++
            "and have at most 64 bytes" },
    });
    const long_name: [markdown.NET_NAME_BYTES_MAX + 1]u8 = @splat('a');
    try check_refusal(&covered, try arena.print(
        "# net {s}\n\n## Purpose\n\nOk.\n\n## Places\n\n" ++
            "| place | capacity | note |\n|---|---|---|\n| a | - | - |\n\n" ++
            "## Transitions\n\n| transition | in | out | handler | note |\n|---|---|---|---|---|\n" ++
            "| go | a | a | lua | - |\n",
        .{&long_name},
    ), &.{
        .{ .line = 1, .kind = .net_name, .text = "the net name must match [a-z][a-z0-9_-]* " ++
            "and have at most 64 bytes" },
    });
    // 3. part_expected & 4. part_unknown
    try check_refusal(&covered, "# net x\n\n## Places\n", &.{.{
        .line = 3,
        .kind = .part_expected,
        .text = "expected \"## Purpose\", found \"## Places\"",
    }});
    try check_refusal(&covered, "# net x\n\n## Purpose\n\nOk.\n\n## Extra\n", &.{
        .{ .line = 7, .kind = .part_unknown, .text = "unknown part \"## Extra\"" },
    });
    // 5. purpose (empty, two paragraphs, over 1024 bytes)
    try check_refusal(&covered, "# net x\n\n## Purpose\n\n\n## Places\n\n" ++
        "| place | capacity | note |\n|---|---|---|\n| a | - | - |\n\n" ++
        "## Transitions\n\n| transition | in | out | handler | note |\n|---|---|---|---|---|\n" ++
        "| go | a | a | lua | - |\n", &.{.{
        .line = 3,
        .kind = .purpose,
        .text = "the purpose must be one paragraph of at most 1024 bytes",
    }});
    try check_refusal(&covered, "# net x\n\n## Purpose\n\nOne.\n\nTwo.\n\n## Places\n\n" ++
        "| place | capacity | note |\n|---|---|---|\n| a | - | - |\n\n" ++
        "## Transitions\n\n| transition | in | out | handler | note |\n|---|---|---|---|---|\n" ++
        "| go | a | a | lua | - |\n", &.{.{
        .line = 3,
        .kind = .purpose,
        .text = "the purpose must be one paragraph of at most 1024 bytes",
    }});
    const long_purpose: [markdown.PURPOSE_BYTES_MAX + 1]u8 = @splat('x');
    try check_refusal(&covered, try arena.print(
        "# net x\n\n## Purpose\n\n{s}\n\n## Places\n\n" ++
            "| place | capacity | note |\n|---|---|---|\n| a | - | - |\n\n" ++
            "## Transitions\n\n| transition | in | out | handler | note |\n|---|---|---|---|---|\n" ++
            "| go | a | a | lua | - |\n",
        .{&long_purpose},
    ), &.{.{
        .line = 3,
        .kind = .purpose,
        .text = "the purpose must be one paragraph of at most 1024 bytes",
    }});
    // 6. header, 7. cell_count, 8. cell_bar
    try check_refusal(&covered, "# net x\n\n## Purpose\n\nOk.\n\n## Limits\n\n" ++
        "| lim | value |\n|---|---|\n| open | 4 |\n\n## Places\n\n" ++
        "| place | capacity | note |\n|---|---|---|\n| a | - | - |\n\n" ++
        "## Transitions\n\n| transition | in | out | handler | note |\n|---|---|---|---|---|\n" ++
        "| go | a | - | lua | - |\n", &.{
        .{ .line = 9, .kind = .header, .text = "the header must be \"| limit | value |\"" },
    });
    try check_refusal(&covered, "# net x\n\n## Purpose\n\nOk.\n\n## Places\n\n" ++
        "| place | capacity | note |\n|---|---|---|\n| a | - |\n| b | - | a \\| b |\n| c | - | - |\n\n" ++
        "## Transitions\n\n| transition | in | out | handler | note |\n|---|---|---|---|---|\n" ++
        "| go | c | c | lua | - |\n", &.{
        .{ .line = 11, .kind = .cell_count, .text = "a row must have 3 cells, found 2" },
        .{ .line = 12, .kind = .cell_bar, .text = "a cell cannot hold \"|\"" },
    });
    // 9..19. name_bad, name_keyword, place_twice, transition_twice, capacity, place_unknown,
    // arc_twice, weight, input_none, place_unused, handler_unknown
    try check_refusal(&covered, "# net x\n\n## Purpose\n\nOk.\n\n## Places\n\n" ++
        "| place | capacity | note |\n|---|---|---|\n" ++
        "| Bad | - | - |\n" ++ // 11: name_bad
        "| end | - | - |\n" ++ // 12: name_keyword
        "| a | 0 | - |\n" ++ // 13: capacity
        "| a | 1 | - |\n" ++ // 14: place_twice
        "| u | - | - |\n\n" ++ // 15: place_unused
        "## Transitions\n\n| transition | in | out | handler | note |\n|---|---|---|---|---|\n" ++
        "| t1 | a, a | z | lua | - |\n" ++ // 21: arc_twice, place_unknown
        "| t1 | a | - | lua | - |\n" ++ // 22: transition_twice
        "| t2 | - | a | lua | - |\n" ++ // 23: input_none, lua_run_needed
        "| t3 | a*1 | - | fly | - |\n", &.{ // 24: weight, handler_unknown
        .{ .line = 11, .kind = .name_bad, .text = "the name \"Bad\" must match " ++
            "[a-z][a-z0-9_]* and have at most 32 bytes" },
        .{ .line = 12, .kind = .name_keyword, .text = "the name \"end\" is a Lua keyword" },
        .{ .line = 13, .kind = .capacity, .text = "the capacity must be an integer 1 to 4096, or -" },
        .{ .line = 14, .kind = .place_twice, .text = "the place \"a\" is defined twice" },
        .{ .line = 15, .kind = .place_unused, .text = "the place \"u\" is not used by any transition" },
        .{ .line = 21, .kind = .arc_twice, .text = "the place \"a\" is listed twice in one cell; " ++
            "use a weight (a*2)" },
        .{ .line = 21, .kind = .place_unknown, .text = "unknown place \"z\"" },
        .{ .line = 22, .kind = .transition_twice, .text = "the transition \"t1\" is defined twice" },
        .{ .line = 23, .kind = .input_none, .text = "a transition needs at least one input place" },
        .{ .line = 23, .kind = .lua_run_needed, .text = "the lua transition \"t2\" needs a run block" },
        .{ .line = 24, .kind = .weight, .text = "the weight of \"a*1\" must be 2 to 64" },
        .{ .line = 24, .kind = .handler_unknown, .text = "unknown handler \"fly\"; use bash, " ++
            "check, worker, msg, ask_user, wait, timer or lua" },
    });
    // 20..28. block_unknown, block_twice, block_order, run_needed, lua_done, lua_run_needed,
    // block_empty, block_long, block_no_end
    const long_a: [markdown.BLOCK_BYTES_MAX]u8 = @splat('a');
    const blocks_src = try arena.print(
        "# net b\n\n## Purpose\n\nOk.\n\n## Places\n\n" ++
            "| place | capacity | note |\n|---|---|---|\n| p | - | - |\n\n" ++
            "## Transitions\n\n| transition | in | out | handler | note |\n|---|---|---|---|---|\n" ++
            "| t1 | p | p | bash | - |\n" ++ // 17: run_needed
            "| t2 | p*2 | p | lua | - |\n" ++ // 18: lua_run_needed
            "| t3 | p | p | timer | - |\n\n" ++ // 19
            "## Code\n\n" ++
            "```lua ghost.run\nreturn {{}}\n```\n\n" ++ // 23: block_unknown
            "```lua t1.when\n```\n\n" ++ // 27: block_empty
            "```lua t2.done\nreturn {{}}\n```\n\n" ++ // 30: lua_done
            "```lua t3.run\nreturn {{seconds = 1}}\n```\n\n" ++ // 34: valid, sets order
            "```lua t3.when\nreturn true\n```\n\n" ++ // 38: block_order
            "```lua t3.when\nreturn true\n```\n\n" ++ // 42: block_twice
            "```lua t3.done\n-- {s}\n```\n\n" ++ // 46: block_long
            "```lua t1.done\nreturn {{}}\n", // 50: block_no_end
        .{&long_a},
    );
    try check_refusal(&covered, blocks_src, &.{
        .{ .line = 17, .kind = .run_needed, .text = "the transition \"t1\" needs a block \"t1.run\"" },
        .{ .line = 18, .kind = .lua_run_needed, .text = "the lua transition \"t2\" needs a run block" },
        .{ .line = 23, .kind = .block_unknown, .text = "the block \"ghost.run\" names no transition" },
        .{ .line = 27, .kind = .block_empty, .text = "the block \"t1.when\" is empty" },
        .{ .line = 30, .kind = .lua_done, .text = "a lua transition has no done block" },
        .{ .line = 38, .kind = .block_order, .text = "the block \"t3.when\" is out of order" },
        .{ .line = 42, .kind = .block_twice, .text = "the block \"t3.when\" is defined twice" },
        .{ .line = 46, .kind = .block_long, .text = "the block \"t3.done\" has more than 8192 bytes" },
        .{ .line = 50, .kind = .block_no_end, .text = "the Lua block has no end" },
    });
    // 29. block_syntax
    const syntax_src =
        "# net syn\n\n## Purpose\n\nOk.\n\n## Places\n\n" ++
        "| place | capacity | note |\n|---|---|---|\n| p | - | - |\n\n" ++
        "## Transitions\n\n| transition | in | out | handler | note |\n|---|---|---|---|---|\n" ++
        "| go | p | p | bash | - |\n\n" ++
        "## Code\n\n" ++
        "```lua go.run\n" ++ // line 20
        "local x = 1\n" ++ // line 21
        "local y = 2\n" ++ // line 22
        "return {cmd = }\n" ++ // line 23: syntax error on md line 23
        "```\n";
    {
        const parsed = try markdown.parse(arena, syntax_src);
        const got = parsed.refused;
        try testing.expectEqual(1, got.len);
        try testing.expectEqual(24, got[0].line);
        try testing.expectEqual(markdown.RefusalKind.block_syntax, got[0].kind);
        try testing.expectStringStartsWith(got[0].text, "the block \"go.run\" does not compile: ");
        covered[@backingInt(markdown.RefusalKind.block_syntax)] = true;
    }
    // 30. limit_unknown, 31. limit_range
    try check_refusal(&covered, "# net lim\n\n## Purpose\n\nOk.\n\n## Limits\n\n" ++
        "| limit | value |\n|---|---|\n" ++
        "| mystery | 5 |\n" ++ // 11
        "| open | 0 |\n" ++ // 12
        "| open | 33 |\n\n" ++ // 13
        "## Places\n\n| place | capacity | note |\n|---|---|---|\n| p | - | - |\n\n" ++
        "## Transitions\n\n| transition | in | out | handler | note |\n|---|---|---|---|---|\n" ++
        "| go | p | p | lua | - |\n", &.{
        .{ .line = 11, .kind = .limit_unknown, .text = "unknown limit \"mystery\"" },
        .{ .line = 12, .kind = .limit_range, .text = "the limit \"open\" must be 1 to 32" },
        .{ .line = 13, .kind = .limit_range, .text = "the limit \"open\" must be 1 to 32" },
    });
    // 32. places_many (65 places)
    {
        var out: std.Io.Writer.Allocating = .init(arena);
        try out.writer.writeAll("# net many_p\n\n## Purpose\n\nOk.\n\n## Places\n\n" ++
            "| place | capacity | note |\n|---|---|---|\n");
        for (0..markdown.PLACES_MAX + 1) |idx| {
            try out.writer.print("| p{d} | - | - |\n", .{idx});
        }
        try out.writer.writeAll("\n## Transitions\n\n" ++
            "| transition | in | out | handler | note |\n|---|---|---|---|---|\n");
        for (0..markdown.PLACES_MAX) |idx| {
            try out.writer.print("| t{d} | p{d} | p{d} | lua | - |\n", .{ idx, idx, idx });
        }
        try check_refusal(&covered, out.written(), &.{.{
            .line = 7,
            .kind = .places_many,
            .text = "too many places: 65 (at most 64)",
        }});
    }
    // 33. transitions_many (65 transitions)
    {
        var out: std.Io.Writer.Allocating = .init(arena);
        try out.writer.writeAll("# net many_t\n\n## Purpose\n\nOk.\n\n## Places\n\n" ++
            "| place | capacity | note |\n|---|---|---|\n| p | - | - |\n\n" ++
            "## Transitions\n\n| transition | in | out | handler | note |\n|---|---|---|---|---|\n");
        for (0..markdown.TRANSITIONS_MAX + 1) |idx| {
            try out.writer.print("| t{d} | p | p | lua | - |\n", .{idx});
        }
        try check_refusal(&covered, out.written(), &.{.{
            .line = 13,
            .kind = .transitions_many,
            .text = "too many transitions: 65 (at most 64)",
        }});
    }
    // 34. tab
    try check_refusal(&covered, "# net x\t\n\n## Purpose\n\nOk.\t\n\n## Places\n\n" ++
        "| place | capacity | note |\n|---|---|---|\n| a | - | -\t|\n\n" ++
        "## Transitions\n\n| transition | in | out | handler | note |\n|---|---|---|---|---|\n" ++
        "| go | a | a | lua | - |\n", &.{
        .{ .line = 1, .kind = .tab, .text = "a tab is not allowed here" },
        .{ .line = 1, .kind = .net_name, .text = "the net name must match [a-z][a-z0-9_-]* " ++
            "and have at most 64 bytes" },
        .{ .line = 5, .kind = .tab, .text = "a tab is not allowed here" },
        .{ .line = 11, .kind = .tab, .text = "a tab is not allowed here" },
    });
    // 35. not_utf8
    try check_refusal(&covered, "# net x\n\xff\n", &.{
        .{ .line = 0, .kind = .not_utf8, .text = "the file is not UTF-8" },
    });
    // inbox_twice, and an inbox row that names no place
    try check_refusal(&covered, "# net x\n\n## Purpose\n\nOk.\n\n## Places\n\n" ++
        "| place | capacity | note |\n|---|---|---|\n| a | - | - |\n\n" ++
        "## Inbox\n\n| place | note |\n|---|---|\n" ++
        "| nope | - |\n" ++ // 17: place_unknown
        "| a | - |\n" ++ // 18
        "| a | jobs |\n\n" ++ // 19: inbox_twice
        "## Transitions\n\n| transition | in | out | handler | note |\n|---|---|---|---|---|\n" ++
        "| go | a | a | lua | - |\n", &.{
        .{ .line = 17, .kind = .place_unknown, .text = "unknown place \"nope\"" },
        .{ .line = 19, .kind = .inbox_twice, .text = "the place \"a\" is in the inbox twice" },
    });
    // 36. file_long
    const long_file: [markdown.FILE_BYTES_MAX + 1]u8 = @splat('a');
    try check_refusal(&covered, &long_file, &.{
        .{ .line = 0, .kind = .file_long, .text = "the file has more than 65536 bytes" },
    });

    for (covered, 0..) |hit, index| {
        if (!hit) {
            const kind: markdown.RefusalKind = @fromBackingInt(@intCast(index));
            std.debug.print("uncovered RefusalKind: {t}\n", .{kind});
            return error.TestUnexpectedResult;
        }
    }
}

const INBOX_NET =
    \\# net inbox
    \\
    \\## Purpose
    \\
    \\Take jobs by message.
    \\
    \\## Places
    \\
    \\| place | capacity | note |
    \\|---|---|---|
    \\| job | 2 | a job text |
    \\| idle | - | - |
    \\| done | - | - |
    \\
    \\## Inbox
    \\
    \\| place | note |
    \\|---|---|
    \\| job | the job text |
    \\| idle | - |
    \\
    \\## Transitions
    \\
    \\| transition | in | out | handler | note |
    \\|---|---|---|---|---|
    \\| finish | job | done | lua | - |
    \\| rest | idle | done | lua | - |
    \\
;

// no reference test: git grep -n -i 'petri' a0301b53d -- src (0 hits)
// spec: docs/workers.md:150
test "nets markdown: an inbox table names the places that take messages, in canonical text" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const net = switch (try markdown.parse(arena, INBOX_NET)) {
        .net => |value| value,
        .refused => |refusals| {
            std.debug.print("refused: {s}\n", .{refusals[0].text});
            return error.TestUnexpectedResult;
        },
    };
    try testing.expectEqualStrings("the job text", net.places[0].inbox.?);
    try testing.expectEqualStrings("", net.places[1].inbox.?);
    try testing.expectEqual(null, net.places[2].inbox);
    var out: std.Io.Writer.Allocating = .init(arena);
    try markdown.print(&net, &out.writer);
    try testing.expectEqualStrings(INBOX_NET, out.written());
}

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "nets markdown: Lua syntax errors report exact md line across init, when, run and done" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source =
        "# net badlua\n\n" ++ // 1..2
        "## Purpose\n\nCheck syntax lines.\n\n" ++ // 3..6
        "## Places\n\n| place | capacity | note |\n|---|---|---|\n| p | - | - |\n\n" ++ // 7..12
        "## Transitions\n\n| transition | in | out | handler | note |\n" ++ // 13..15
        "|---|---|---|---|---|\n| go | p | p | bash | - |\n\n" ++ // 16..18
        "## Code\n\n" ++ // 19..20
        "```lua init\n" ++ // 21
        "return {\n" ++ // 22
        "  p = {\n" ++ // 23
        "  }\n" ++ // 24
        "}\n" ++ // 25
        "end\n" ++ // 26: stray end
        "```\n\n" ++ // 27..28
        "```lua go.when\n" ++ // 29
        "if tok.p then\n" ++ // 30
        "  return true\n" ++ // 31: missing end at eof (line 32)
        "```\n\n" ++ // 32..33
        "```lua go.run\n" ++ // 34
        "local cmd = )\n" ++ // 35: syntax error on first line of block
        "```\n\n" ++ // 36..37
        "```lua go.done\n" ++ // 38
        "local a = 1\n" ++ // 39
        "local b = +\n" ++ // 40: syntax error on second line
        "```\n"; // 41
    const parsed = try markdown.parse(arena, source);
    const got = parsed.refused;
    try testing.expectEqual(4, got.len);
    // init: line 26
    try testing.expectEqual(26, got[0].line);
    try testing.expectEqual(markdown.RefusalKind.block_syntax, got[0].kind);
    try testing.expectStringStartsWith(got[0].text, "the block \"init\" does not compile: ");
    // go.when: unclosed `if` at line 30 fails at line 32 and cites md line 30.
    try testing.expectEqual(32, got[1].line);
    try testing.expectEqual(markdown.RefusalKind.block_syntax, got[1].kind);
    try testing.expectStringStartsWith(got[1].text, "the block \"go.when\" does not compile: ");
    try testing.expect(std.mem.find(u8, got[1].text, "line 30") != null);
    // go.run: line 35 (and NO spurious run_needed refusal)
    try testing.expectEqual(35, got[2].line);
    try testing.expectEqual(markdown.RefusalKind.block_syntax, got[2].kind);
    try testing.expectStringStartsWith(got[2].text, "the block \"go.run\" does not compile: ");
    // go.done: line 40
    try testing.expectEqual(40, got[3].line);
    try testing.expectEqual(markdown.RefusalKind.block_syntax, got[3].kind);
    try testing.expectStringStartsWith(got[3].text, "the block \"go.done\" does not compile: ");
}

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "nets markdown: tabs are allowed inside Lua blocks and Notes, and refusals cap at 32" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tabbed =
        "# net tabs\n\n## Purpose\n\nTabs in code and notes.\n\n## Places\n\n" ++
        "| place | capacity | note |\n|---|---|---|\n| p | - | - |\n\n" ++
        "## Transitions\n\n| transition | in | out | handler | note |\n|---|---|---|---|---|\n" ++
        "| go | p | p | timer | - |\n\n## Code\n\n" ++
        "```lua go.run\n\treturn {seconds = 1}\n```\n\n" ++
        "## Notes\n\n\ta note with a tab\n";
    const net = switch (try markdown.parse(arena, tabbed)) {
        .net => |net| net,
        .refused => return error.TestUnexpectedResult,
    };
    try testing.expectEqualStrings("\treturn {seconds = 1}\n", net.transitions[0].run);
    try testing.expectEqualStrings("\ta note with a tab\n", net.notes);

    // More than 32 refusals cap at REFUSALS_MAX (32), sorted by line.
    var many: std.Io.Writer.Allocating = .init(arena);
    try many.writer.writeAll("# net cap\n\n## Purpose\n\nOk.\n\n## Places\n\n" ++
        "| place | capacity | note |\n|---|---|---|\n");
    for (0..40) |idx| {
        try many.writer.print("| p{d} | 0 | - |\n", .{idx});
    }
    try many.writer.writeAll("\n## Transitions\n\n" ++
        "| transition | in | out | handler | note |\n|---|---|---|---|---|\n" ++
        "| go | p0 | p0 | lua | - |\n");
    const parsed = try markdown.parse(arena, many.written());
    try testing.expectEqual(markdown.REFUSALS_MAX, parsed.refused.len);
    for (1..parsed.refused.len) |index| {
        try testing.expect(parsed.refused[index - 1].line <= parsed.refused[index].line);
    }
}

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "nets markdown: all 6 docs/orchestration/examples/*.md files parse cleanly and round-trip" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const examples = [_][]const u8{
        "bench-chain.md",
        "lane-gate-merge.md",
        "pr-until-green.md",
        "retry-with-backoff.md",
        "review-fan-out-fan-in.md",
        "wait-ci-then-report.md",
    };
    for (examples) |name| {
        const path = try std.fs.path.join(arena, &.{ "docs/orchestration/examples", name });
        const source = try std.Io.Dir.cwd().readFileAlloc(
            testing.io,
            path,
            arena,
            .limited(markdown.FILE_BYTES_MAX),
        );
        const parsed = try markdown.parse(arena, source);
        const net = switch (parsed) {
            .net => |net| net,
            .refused => |refusals| {
                std.debug.print("{s}:{d}: {s}\n", .{ name, refusals[0].line, refusals[0].text });
                return error.TestUnexpectedResult;
            },
        };
        try testing.expectEqualStrings(source, try printed(arena, &net));
    }
}
