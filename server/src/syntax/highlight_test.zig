const std = @import("std");
const metric = @import("../metric.zig");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const highlight = @import("highlight.zig");
const lua_display_wire = @import("lua_display_wire.zig");
const grammars = @import("grammars.zig");
const ts = @import("ts.zig");

const Highlighter = highlight.Highlighter;
const Role = highlight.Role;
const Span = highlight.Span;

/// The role of the first byte of `needle`'s first place in `source` (plain: no span).
fn role_at(found: []const Span, source: []const u8, needle: []const u8) Role {
    const at = std.mem.find(u8, source, needle) orelse unreachable;
    for (found) |span| {
        if (span.start <= at and at < span.start + span.len) return span.role;
    }
    return .plain;
}

fn spans_of(
    arena: Allocator,
    highlighter: *Highlighter,
    path: []const u8,
    source: []const u8,
) ![]const Span {
    const grammar = highlighter.grammar_of_path(path) orelse return error.NoGrammar;
    var budget: highlight.Budget = .{};
    return highlighter.spans(arena, grammar, source, &budget);
}

fn expect_sorted(found: []const Span) !void {
    for (found[0..found.len -| 1], found[@min(found.len, 1)..]) |a, b| {
        try testing.expect(a.start + a.len <= b.start);
    }
}

test "syntax highlight cache matches the query on real and seeded source" {
    var highlighter: Highlighter = .init(testing.allocator, testing.io, null);
    defer highlighter.deinit();
    const grammar = highlighter.grammar_of_path("source.zig") orelse return error.NoGrammar;
    var generator = std.Random.DefaultPrng.init(0x57a9);
    var bytes: [256]u8 = undefined;
    for (0..24) |index| {
        var state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer state.deinit();
        const arena = state.allocator();
        generator.random().bytes(&bytes);
        const source = if (index == 0) @embedFile("highlight.zig") else bytes[0..];
        var budget: highlight.Budget = .{};
        const reference = try highlighter.spans(arena, grammar, source, &budget);
        for (0..2) |_| {
            var remaining: highlight.Budget = .{};
            const found = try highlighter.cached_spans(arena, grammar, source, &remaining);
            try testing.expectEqualSlices(Span, reference, found);
            try testing.expectEqual(budget, remaining);
        }
    }
}

test "highlight lua: keywords, a string, a number, a comment and a builtin" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var highlighter: Highlighter = .init(testing.allocator, testing.io, null);
    defer highlighter.deinit();
    const source =
        "local name = \"hi\\n\" -- note\nif name then return 42 end\n" ++
        "local ok = true\nprint(self)\n";
    const found = try spans_of(arena, &highlighter, "a.lua", source);
    try expect_sorted(found);
    try testing.expectEqual(Role.keyword, role_at(found, source, "local"));
    try testing.expectEqual(Role.string, role_at(found, source, "\"hi"));
    try testing.expectEqual(Role.string_escape, role_at(found, source, "\\n"));
    try testing.expectEqual(Role.comment, role_at(found, source, "-- note"));
    try testing.expectEqual(Role.keyword_control, role_at(found, source, "if"));
    try testing.expectEqual(Role.number, role_at(found, source, "42"));
    try testing.expectEqual(Role.boolean, role_at(found, source, "true"));
    try testing.expectEqual(Role.plain, role_at(found, source, "name ="));
}

/// Each byte of `needle`'s first place in `source` has role `want`.
fn expect_role_over(
    found: []const Span,
    source: []const u8,
    needle: []const u8,
    want: Role,
) !void {
    const at = std.mem.find(u8, source, needle) orelse return error.NoNeedle;
    for (at..at + needle.len) |byte| {
        var role: Role = .plain;
        for (found) |span| {
            if (span.start <= byte and byte < span.start + span.len) role = span.role;
        }
        try testing.expectEqual(want, role);
    }
}

test "highlight lua: a long string or comment over lines is one token at its level" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var highlighter: Highlighter = .init(testing.allocator, testing.io, null);
    defer highlighter.deinit();
    const level_one = "[=[\nif x then\n  return 1\nend ]] ]==] still\n]=]";
    const comment = "--[[ if\nreturn ]]";
    const comment_two = "--[==[ then\n]] return\n]==]";
    // A script that streams, or one whose closer has the wrong level: the string runs to the
    // end, as Lua reads it, and no `]=]` or `]]` closes a level-2 string.
    const open = "[==[\nif (y) then\n  return 2 ]=] ]] ]===]\nend\n";
    const source = "local s = " ++ level_one ++ "\n" ++ comment ++ "\n" ++ comment_two ++
        "\nlocal n = 1\nlocal q = '[[' .. \"--[[\" -- line\nlocal t = " ++ open;
    const found = try spans_of(arena, &highlighter, "a.lua", source);
    try expect_sorted(found);
    try expect_role_over(found, source, level_one, .string);
    try expect_role_over(found, source, comment, .comment);
    try expect_role_over(found, source, comment_two, .comment);
    try testing.expectEqual(Role.keyword, role_at(found, source, "local n"));
    // A bracket in a short string or a line comment opens nothing.
    try testing.expectEqual(Role.keyword, role_at(found, source, "local t"));
    try expect_role_over(found, source, open, .string);
    // The script path colors its source the same way.
    const wire = try highlight.script_spans(&highlighter, arena, source);
    const at = std.mem.find(u8, source, "return 2") orelse return error.NoNeedle;
    for (wire) |span| {
        if (span[0] <= at and at < span[0] + span[1]) {
            try testing.expectEqual(@backingInt(Role.string), span[2]);
        }
    }
}
test "highlight lua: tagged long brackets and codemode escapes color cleanly without leaking" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var highlighter: Highlighter = .init(testing.allocator, testing.io, null);
    defer highlighter.deinit();

    const edit_lit = "[=edit[const x = true and local in table\nlocal y = [=[inner]=]]=edit]";
    const msg_lit = "[=msg[Decode and surface error in model_text.CleanScanner]=msg]";
    const note_lit = "--[=note[if return and end]=note]";
    const conflict_lit = "[=a[has ]==] and trailing ]==]=a]";
    const open_lit = "[=tail[streaming if local and end";
    const source = "edit{ replace = " ++ edit_lit ++ " }\n" ++
        note_lit ++ "\n" ++
        "local p = \"a\\.b\"\n" ++
        "local msg = " ++ msg_lit ++ "\n" ++
        "local c = " ++ conflict_lit ++ "\n" ++
        "local tail = " ++ open_lit;

    const args = try std.json.Stringify.valueAlloc(arena, .{ .code = source }, .{});
    const entries = try highlight.tool_highlights(&highlighter, arena, .{
        .tool = "codemode",
        .args = args,
    });
    try testing.expectEqual(@as(usize, 1), entries.len);
    const wire = entries[0].spans;
    try testing.expectEqual(Role.keyword, wire_role_at(wire, source, "local p"));
    try testing.expectEqual(Role.keyword, wire_role_at(wire, source, "local msg"));
    try testing.expectEqual(Role.keyword, wire_role_at(wire, source, "local c"));
    try testing.expectEqual(Role.keyword, wire_role_at(wire, source, "local tail"));

    for ([_][]const u8{ edit_lit, msg_lit, conflict_lit, open_lit }) |lit| {
        const at = std.mem.find(u8, source, lit) orelse return error.NoNeedle;
        for (at..at + lit.len) |byte| {
            var got: Role = .plain;
            for (wire) |span| {
                if (span[0] <= byte and byte < span[0] + span[1]) {
                    got = @fromBackingInt(@as(u8, @intCast(span[2])));
                    break;
                }
            }
            try testing.expectEqual(Role.string, got);
        }
    }
    const note_at = std.mem.find(u8, source, note_lit) orelse return error.NoNeedle;
    for (note_at..note_at + note_lit.len) |byte| {
        var got: Role = .plain;
        for (wire) |span| {
            if (span[0] <= byte and byte < span[0] + span[1]) {
                got = @fromBackingInt(@as(u8, @intCast(span[2])));
                break;
            }
        }
        try testing.expectEqual(Role.comment, got);
    }
}

test "highlight odin: a procedure, a string and a comment" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    var highlighter: Highlighter = .init(testing.allocator, testing.io, null);
    defer highlighter.deinit();
    const source = "package x\n// hi\nfoo :: proc() -> int { return 42 }\n" ++
        "Greeting :: proc() -> string { return \"hi\" }\n";
    const found = try spans_of(state.allocator(), &highlighter, "a.odin", source);
    try expect_sorted(found);
    try testing.expectEqual(Role.keyword_import, role_at(found, source, "package"));
    try testing.expectEqual(Role.comment, role_at(found, source, "// hi"));
    try testing.expectEqual(Role.function, role_at(found, source, "foo"));
    try testing.expectEqual(Role.keyword, role_at(found, source, "proc"));
    try testing.expectEqual(Role.type, role_at(found, source, "int"));
    try testing.expectEqual(Role.keyword_control, role_at(found, source, "return"));
    try testing.expectEqual(Role.number, role_at(found, source, "42"));
    try testing.expectEqual(Role.function, role_at(found, source, "Greeting"));
    try testing.expectEqual(Role.string, role_at(found, source, "\"hi\""));
}

test "highlight zig: a declaration, a builtin call, a function and a type" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var highlighter: Highlighter = .init(testing.allocator, testing.io, null);
    defer highlighter.deinit();
    const source =
        "const std = @import(\"std\");\n/// Doc.\npub fn main() void {\n" ++
        "    const LIMIT: u32 = 7;\n    _ = LIMIT;\n}\n";
    const found = try spans_of(arena, &highlighter, "a.zig", source);
    try expect_sorted(found);
    try testing.expectEqual(Role.keyword, role_at(found, source, "const"));
    // `#any-of? "@import" "@cImport"` makes it an import, not a builtin function.
    try testing.expectEqual(Role.keyword_import, role_at(found, source, "@import"));
    try testing.expectEqual(Role.string, role_at(found, source, "\"std\""));
    try testing.expectEqual(Role.comment, role_at(found, source, "/// Doc."));
    try testing.expectEqual(Role.function, role_at(found, source, "main"));
    try testing.expectEqual(Role.type, role_at(found, source, "u32"));
    try testing.expectEqual(Role.number, role_at(found, source, "7"));
    try testing.expectEqual(Role.punct_bracket, role_at(found, source, "{"));
}

test "highlight rust: a match predicate, the first pattern wins for one node, and a macro" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var highlighter: Highlighter = .init(testing.allocator, testing.io, null);
    defer highlighter.deinit();
    const source =
        "// note\nfn main() {\n    let total: u64 = 42;\n    let v = Some(total);\n" ++
        "    println!(\"{}\", v);\n}\n";
    const found = try spans_of(arena, &highlighter, "a.rs", source);
    try expect_sorted(found);
    try testing.expectEqual(Role.comment, role_at(found, source, "// note"));
    try testing.expectEqual(Role.keyword, role_at(found, source, "fn"));
    try testing.expectEqual(Role.function, role_at(found, source, "main"));
    try testing.expectEqual(Role.keyword, role_at(found, source, "let"));
    try testing.expectEqual(Role.type, role_at(found, source, "u64"));
    // The grammar's query captures integer literals as `@constant.builtin`.
    try testing.expectEqual(Role.constant_builtin, role_at(found, source, "42"));
    // `^[A-Z]` makes a capitalised call a constructor (a type), not a function.
    try testing.expectEqual(Role.type, role_at(found, source, "Some"));
    try testing.expectEqual(Role.string, role_at(found, source, "\"{}\""));
    try testing.expectEqual(Role.plain, role_at(found, source, "total)"));
}

test "highlight caps: input past INPUT_BYTES_MAX gets no span; the spans stop at the budget" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var highlighter: Highlighter = .init(testing.allocator, testing.io, null);
    defer highlighter.deinit();
    const line = "local x = 1\n";
    var source: std.ArrayList(u8) = .empty;
    while (source.items.len <= highlight.INPUT_BYTES_MAX + line.len) {
        try source.appendSlice(arena, line);
    }
    const grammar = highlighter.grammar_of_path("a.lua").?;
    var budget: highlight.Budget = .{};
    const found = try highlighter.spans(arena, grammar, source.items, &budget);
    try testing.expect(found.len > 0);
    const last = found[found.len - 1];
    try testing.expect(last.start + last.len <= highlight.INPUT_BYTES_MAX);
    // The read prefix ends at a line end.
    try testing.expect(budget.bytes < line.len);
    // A second text of the item gets nothing: the budget is spent.
    try testing.expectEqual(
        0,
        (try highlighter.spans(arena, grammar, "local y = 2\n", &budget)).len,
    );
    // A span budget of 3: three spans, the first three.
    var small: highlight.Budget = .{ .spans = 3 };
    const three = try highlighter.spans(arena, grammar, "local a = 1\nlocal b = 2\n", &small);
    try testing.expectEqual(3, three.len);
    try testing.expectEqual(0, small.spans);
    try testing.expectEqual(0, three[0].start);
}

test "highlight: no grammar, or a grammar with no highlight query, gives no span" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var highlighter: Highlighter = .init(testing.allocator, testing.io, null);
    defer highlighter.deinit();
    try testing.expectEqual(null, highlighter.grammar_of_path("a.unknown"));
    try testing.expectEqual(null, highlighter.grammar_of_path("LICENSE"));
    var grammar = highlighter.grammar_of_path("a.lua").?;
    grammar.highlights = "";
    var budget: highlight.Budget = .{};
    try testing.expectEqual(
        0,
        (try highlighter.spans(arena, grammar, "local x = 1\n", &budget)).len,
    );
    // A query that does not compile gives no span, and it is not compiled again.
    grammar.highlights = "(no_such_node) @keyword";
    try testing.expectEqual(
        0,
        (try highlighter.spans(arena, grammar, "local x = 1\n", &budget)).len,
    );
    try testing.expectEqual(
        0,
        (try highlighter.spans(arena, grammar, "local x = 1\n", &budget)).len,
    );
    try testing.expectEqual(1, highlighter.compiled_count);
}

test "highlight built-ins: each grammar built into the binary parses and highlights a sample" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var highlighter: Highlighter = .init(testing.allocator, testing.io, null);
    defer highlighter.deinit();
    const Sample = struct { path: []const u8, source: []const u8, needle: []const u8, role: Role };
    const samples = [_]Sample{
        .{
            .path = "a.tsx",
            .source = "interface P { x: number }\nconst e = <div>{1}</div>;\n",
            .needle = "interface",
            .role = .keyword,
        },
        .{
            .path = "a.toml",
            .source = "[server]\nport = 1\n",
            .needle = "port",
            .role = .property,
        },
        .{
            .path = "a.html",
            .source = "<div class=\"a\">x</div>\n",
            .needle = "class",
            .role = .attribute,
        },
        .{ .path = "a.css", .source = "a { color: red; }\n", .needle = "color", .role = .property },
        .{
            .path = "Dockerfile",
            .source = "# c\nFROM alpine\n",
            .needle = "FROM",
            .role = .keyword,
        },
        .{
            .path = "Makefile",
            .source = "# c\nall:\n\techo hi\n",
            .needle = "# c",
            .role = .comment,
        },
        .{ .path = ".gitignore", .source = "# c\n*.o\n", .needle = "# c", .role = .comment },
        .{
            .path = ".gitattributes",
            .source = "# c\n*.txt text\n",
            .needle = "# c",
            .role = .comment,
        },
        .{
            .path = ".gitconfig",
            .source = "[user]\n\tname = x\n",
            .needle = "name",
            .role = .property,
        },
    };
    const parser = ts.ts_parser_new() orelse return error.NoParser;
    defer ts.ts_parser_delete(parser);
    for (samples) |sample| {
        errdefer std.debug.print("sample {s}\n", .{sample.path});
        const grammar = highlighter.grammar_of_path(sample.path) orelse return error.NoGrammar;
        try testing.expect(ts.ts_parser_set_language(parser, grammar.language));
        const length: u32 = @intCast(sample.source.len);
        const tree = ts.ts_parser_parse_string(parser, null, sample.source.ptr, length).?;
        defer ts.ts_tree_delete(tree);
        try testing.expect(!std.mem.eql(u8, "ERROR", ts.kind(ts.ts_tree_root_node(tree))));
        const found = try spans_of(arena, &highlighter, sample.path, sample.source);
        try testing.expectEqual(sample.role, role_at(found, sample.source, sample.needle));
    }
}

test "highlight names: a file name maps to its grammar before the extension" {
    const Case = struct { path: []const u8, id: []const u8 };
    const cases = [_]Case{
        .{ .path = "a/Cargo.lock", .id = "toml" },
        .{ .path = "Containerfile", .id = "dockerfile" },
        .{ .path = "x/GNUmakefile", .id = "make" },
        .{ .path = "rules.mk", .id = "make" },
        .{ .path = "sub/.gitignore", .id = "gitignore" },
        .{ .path = ".gitattributes", .id = "gitattributes" },
        .{ .path = ".gitmodules", .id = "gitconfig" },
        .{ .path = "a.tsx", .id = "tsx" },
    };
    for (cases) |case| {
        const known = grammars.known_of_path(case.path) orelse return error.NoGrammar;
        try testing.expectEqualStrings(case.id, grammars.id_of(known));
    }
    try testing.expectEqual(null, grammars.known_of_path("NOTES"));
    try testing.expectEqual(null, grammars.known_of_path("Makefile.unknown"));
}

test "highlight markdown: a fenced gitignore block gets spans" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    var highlighter: Highlighter = .init(testing.allocator, testing.io, null);
    defer highlighter.deinit();
    const text = "Ignore:\n```gitignore\n# build\n*.o\n```\n";
    var budget: highlight.Budget = .{};
    const found = try highlighter.markdown_spans(state.allocator(), text, &budget);
    try testing.expectEqual(Role.comment, role_at(found, text, "# build"));
    try testing.expectEqual(Role.plain, role_at(found, text, "Ignore"));
}

// reference: src/syntax_tree/syntax_tree_test.odin:54 (keyword.conditional maps to Keyword_Control)
test "highlight capture names: the table, a shorter name, and plain for the rest" {
    try testing.expectEqual(Role.keyword_control, highlight.role_of_capture("keyword.conditional"));
    try testing.expectEqual(Role.keyword_control, highlight.role_of_capture("repeat"));
    try testing.expectEqual(Role.keyword, highlight.role_of_capture("keyword.function"));
    try testing.expectEqual(Role.function, highlight.role_of_capture("function.method.builtin"));
    try testing.expectEqual(Role.constant_builtin, highlight.role_of_capture("constant.builtin"));
    try testing.expectEqual(Role.string_escape, highlight.role_of_capture("escape"));
    try testing.expectEqual(Role.property, highlight.role_of_capture("string.special.key"));
    try testing.expectEqual(Role.string_special, highlight.role_of_capture("string.special.regex"));
    try testing.expectEqual(Role.punct_bracket, highlight.role_of_capture("punctuation.bracket"));
    try testing.expectEqual(
        Role.punct_delimiter,
        highlight.role_of_capture("punctuation.delimiter"),
    );
    try testing.expectEqual(Role.plain, highlight.role_of_capture("variable"));
    try testing.expectEqual(Role.parameter, highlight.role_of_capture("variable.parameter"));
    try testing.expectEqual(Role.operator, highlight.role_of_capture("operator"));
    try testing.expectEqual(Role.label, highlight.role_of_capture("label"));
    try testing.expectEqual(Role.module, highlight.role_of_capture("module"));
    try testing.expectEqual(Role.plain, highlight.role_of_capture("unknown.capture"));
    try testing.expectEqual(Role.plain, highlight.role_of_capture(""));
}

test "highlight pieces: spans map back to each piece and none crosses a piece's end" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var highlighter: Highlighter = .init(testing.allocator, testing.io, null);
    defer highlighter.deinit();
    // A patch: the pieces are the lines after their mark.
    const patch = "@@ -1 +1 @@\n-local a = 1\n+local a = \"x\"\n";
    const first = std.mem.find(u8, patch, "-local").? + 1;
    const second = std.mem.find(u8, patch, "+local").? + 1;
    const pieces = [_]highlight.Piece{
        .{ .start = @intCast(first), .len = 11 },
        .{ .start = @intCast(second), .len = 13 },
    };
    var budget: highlight.Budget = .{};
    const found = try highlighter.piece_spans(
        arena,
        highlighter.grammar_of_path("a.lua").?,
        patch,
        &pieces,
        &budget,
        .standard,
    );
    try expect_sorted(found);
    try testing.expectEqual(Role.keyword, role_at(found, patch, "local a = 1"));
    try testing.expectEqual(Role.number, role_at(found, patch, "1\n"));
    try testing.expectEqual(Role.string, role_at(found, patch, "\"x\""));
    try testing.expectEqual(Role.plain, role_at(found, patch, "@@"));
    for (found) |span| try testing.expect(
        std.mem.findScalar(u8, patch[span.start..][0..span.len], '\n') == null,
    );
}

test "highlight markdown: a fence closes with its own mark and count, and with no text after it" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    var highlighter: Highlighter = .init(testing.allocator, testing.io, null);
    defer highlighter.deinit();
    for ([_][]const u8{
        "````zig\n```\nconst a = 1;\n````\nvar b = 2;",
        "```zig\n```zig\nconst a = 1;\n``` \nvar b = 2;",
        "```zig\n``` x\nconst a = 1;\n```\nvar b = 2;",
        "```zig\n``` {x}\nconst a = 1;\n```\nvar b = 2;",
        "~~~ zig\n```\nconst a = 1;\n~~~~\nvar b = 2;",
    }) |text| {
        errdefer std.debug.print("text: {s}\n", .{text});
        var budget: highlight.Budget = .{};
        const found = try highlighter.markdown_spans(state.allocator(), text, &budget);
        try testing.expectEqual(Role.keyword, role_at(found, text, "const"));
        try testing.expectEqual(Role.plain, role_at(found, text, "var"));
    }
}

test "highlight markdown: a fenced block with a known language gets spans; the prose and other blocks do not" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var highlighter: Highlighter = .init(testing.allocator, testing.io, null);
    defer highlighter.deinit();
    const text =
        "Use local here.\n```rust\nfn main() {}\n```\n```odin\nmain :: proc() {}\n```\n" ++
        "~~~\nlocal x\n~~~\n";
    var budget: highlight.Budget = .{};
    const found = try highlighter.markdown_spans(arena, text, &budget);
    try expect_sorted(found);
    try testing.expectEqual(Role.plain, role_at(found, text, "local here"));
    try testing.expectEqual(Role.keyword, role_at(found, text, "fn main"));
    try testing.expectEqual(Role.keyword, role_at(found, text, "proc"));
    try testing.expectEqual(Role.plain, role_at(found, text, "local x"));
    // A block with no closing fence (a message that streams) runs to the end of the text.
    const open = "```lua\nlocal x = 1\n";
    var open_budget: highlight.Budget = .{};
    try testing.expectEqual(
        Role.keyword,
        role_at(try highlighter.markdown_spans(arena, open, &open_budget), open, "local"),
    );
    try testing.expect(highlighter.grammar_of_language("C++") != null);
    try testing.expect(highlighter.grammar_of_language("py") != null);
    try testing.expect(highlighter.grammar_of_language("nim") == null);
}

/// The role of the first byte of `needle` in the text of `found`'s spans.
fn wire_role_at(
    found: []const @import("../wire/protocol.zig").HighlightSpan,
    source: []const u8,
    needle: []const u8,
) Role {
    return wire_role_of(found, std.mem.find(u8, source, needle) orelse unreachable);
}

/// The role of the byte at `at` (plain: no span).
fn wire_role_of(
    found: []const @import("../wire/protocol.zig").HighlightSpan,
    at: usize,
) Role {
    for (found) |span| {
        if (span[0] <= at and at < span[0] + span[1]) {
            return @fromBackingInt(@as(u8, @intCast(span[2])));
        }
    }
    return .plain;
}

/// The spans are sorted, do not overlap and stay in a text of `length` bytes.
fn expect_wire_sorted(
    found: []const @import("../wire/protocol.zig").HighlightSpan,
    length: usize,
) !void {
    var end: u64 = 0;
    for (found) |span| {
        try testing.expect(span[0] >= end);
        end = @as(u64, span[0]) + span[1];
    }
    try testing.expect(end <= length);
}

fn expect_presentation(
    tool: []const u8,
    path: []const u8,
    output: []const u8,
    result: []const u8,
    expected: []const u8,
    status: []const u8,
    keyword_at: ?u32,
) !void {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var highlighter: Highlighter = .init(testing.allocator, testing.io, null);
    defer highlighter.deinit();
    const raw = try std.json.Stringify.valueAlloc(arena, .{
        .kind = "tool_call",
        .status = status,
        .data = .{
            .tool = tool,
            .args = .{ .path = path },
            .output = output,
            .result = try std.json.parseFromSliceLeaky(std.json.Value, arena, result, .{}),
        },
    }, .{});
    const enriched = try highlight.enrich_item_json(&highlighter, arena, raw);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, enriched, .{});
    const data = parsed.object.get("data") orelse return error.MissingData;
    const kind = data.object.get("x-ymir/presentation") orelse return error.MissingPresentation;
    try testing.expectEqualStrings(expected, kind.string);
    if (keyword_at) |start| {
        const entries = data.object.get("x-ymir/highlight") orelse return error.MissingHighlights;
        const entry = entries.array.items[0].object;
        const spans = entry.get("spans") orelse return error.MissingSpans;
        const keyword = spans.array.items[0].array.items;
        try testing.expectEqual(start, keyword[0].integer);
        try testing.expectEqual(5, keyword[1].integer);
        try testing.expectEqual(@backingInt(Role.keyword), keyword[2].integer);
    } else try testing.expect(data.object.get("x-ymir/highlight") == null);
}

test "output presentation server: source read" {
    try expect_presentation(
        "read",
        "a.zig",
        "  1\tconst x = 2;",
        "{}",
        "source",
        "completed",
        4,
    );
}

test "output presentation server: source plugin" {
    try expect_presentation(
        "plugin",
        "",
        "const x = 2;",
        "{\"source\":{\"path\":\"a.zig\"}}",
        "source",
        "completed",
        0,
    );
}

test "output presentation server: patch plugin" {
    try expect_presentation(
        "plugin",
        "a.zig",
        "edited",
        "{\"patch\":\"+const x = 2;\"}",
        "patch",
        "completed",
        1,
    );
}

test "output presentation server: stdout bash" {
    try expect_presentation(
        "bash",
        "a.zig",
        "const x = 2;",
        "{}",
        "stdout",
        "completed",
        null,
    );
}

test "output presentation server: stdout_ansi bash" {
    try expect_presentation(
        "bash",
        "",
        "\x1b[32mgreen\x1b[0m",
        "{}",
        "stdout_ansi",
        "completed",
        null,
    );
}

test "output presentation server: failed read" {
    try expect_presentation(
        "read",
        "a.zig",
        "\x1b[32mdenied\x1b[0m",
        "{}",
        "failed",
        "failed",
        null,
    );
}

test "output presentation server: source_unknown read" {
    try expect_presentation(
        "read",
        "a.unknown",
        "  1\tconst x = 2;",
        "{}",
        "source_unknown",
        "completed",
        null,
    );
}

test "output presentation server: source_cut read" {
    const large = try testing.allocator.alloc(u8, highlight.INPUT_BYTES_MAX + 8);
    defer testing.allocator.free(large);
    @memset(large, 'a');
    @memcpy(large[0..4], "  1\t");
    try expect_presentation(
        "read",
        "a.zig",
        large,
        "{}",
        "source_cut",
        "completed",
        null,
    );
}

// no reference test: git grep -n nestedCalls a0301b53d -- src/*highlight*_test.odin
test "highlight items: a script's code, a read's rows, an edit's patch and a script's nested patches" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var highlighter: Highlighter = .init(testing.allocator, testing.io, null);
    defer highlighter.deinit();

    const script = try highlight.tool_highlights(
        &highlighter,
        arena,
        .{ .tool = "codemode", .args = "{\"code\":\"local x = 1\"}" },
    );
    try testing.expectEqual(1, script.len);
    try testing.expectEqual(.@"args.code", script[0].field);
    try testing.expectEqual(Role.keyword, wire_role_at(script[0].spans, "local x = 1", "local"));

    const read_output =
        "path: a.rs\nlines: 1-2 of 2\ntext[2\t]{line\ttext:raw}:\n  1\tfn main() {\n  2\t}\n";
    const read = try highlight.tool_highlights(
        &highlighter,
        arena,
        .{ .tool = "read", .args = "{\"path\":\"src/a.rs\"}", .output = read_output },
    );
    try testing.expectEqual(1, read.len);
    try testing.expectEqual(.output, read[0].field);
    try testing.expectEqual(Role.keyword, wire_role_at(read[0].spans, read_output, "fn"));
    // A read of a script asks for raw text: its rows have no line numbers.
    const raw = try highlight.tool_highlights(&highlighter, arena, .{
        .tool = "read",
        .args = "{\"path\":\"a.zig\",\"raw\":true}",
        .output = "const a = 1;\n",
    });
    try testing.expectEqual(1, raw.len);
    try testing.expectEqual(.output, raw[0].field);
    try testing.expectEqual(Role.keyword, wire_role_at(raw[0].spans, "const a = 1;\n", "const"));
    // The header and the line numbers stay plain.
    try testing.expectEqual(Role.plain, wire_role_at(read[0].spans, read_output, "path:"));
    try testing.expectEqual(Role.plain, wire_role_at(read[0].spans, read_output, "1\tfn"));

    const patch = "@@ -1 +1 @@\n-foo :: proc() {}\n+bar :: proc() {}\n";
    const details = try std.json.Stringify.valueAlloc(arena, .{ .patch = patch }, .{});
    const edit = try highlight.tool_highlights(
        &highlighter,
        arena,
        .{ .tool = "edit", .args = "{\"path\":\"a.odin\"}", .details = details },
    );
    try testing.expectEqual(1, edit.len);
    try testing.expectEqual(.@"result.patch", edit[0].field);
    try testing.expectEqual(Role.function, wire_role_at(edit[0].spans, patch, "foo"));
    try testing.expectEqual(Role.function, wire_role_at(edit[0].spans, patch, "bar"));
    try testing.expectEqual(Role.plain, wire_role_at(edit[0].spans, patch, "+bar"));

    // Record 0 has no grammar (.unknown), record 1 failed; record 2 gets index 2.
    const nested =
        \\{"nestedCalls":{"calls":[
        \\{"status":"ok","arguments":{"path":"a.unknown"},"details":{"patch":"+x\n"}},
        \\{"status":"error","arguments":{"path":"a.lua"},"details":{"patch":"+local a\n"}},
        \\{"status":"ok","arguments":{"path":"b.lua"},"details":{"patch":"+local b\n"}}]}}
    ;
    const script_end = try highlight.tool_highlights(
        &highlighter,
        arena,
        .{ .tool = "codemode", .args = "{\"code\":\"\"}", .details = nested },
    );
    try testing.expectEqual(1, script_end.len);
    try testing.expectEqual(.@"x-ymir/nested", script_end[0].field);
    try testing.expectEqual(2, script_end[0].index);

    // No grammar, no tool with code, or bad JSON: no highlight.
    const no_grammar = try highlight.tool_highlights(&highlighter, arena, .{
        .tool = "read",
        .args = "{\"path\":\"a.unknown\"}",
        .output = read_output,
    });
    try testing.expectEqual(0, no_grammar.len);
    const other_tool = try highlight.tool_highlights(&highlighter, arena, .{
        .tool = "bash",
        .args = "{\"code\":\"local x\"}",
    });
    try testing.expectEqual(0, other_tool.len);
    const bad_args = try highlight.tool_highlights(&highlighter, arena, .{
        .tool = "codemode",
        .args = "{\"code\":",
    });
    try testing.expectEqual(0, bad_args.len);

    const message = try highlight.message_highlights(
        &highlighter,
        arena,
        "x\n```lua\nlocal y\n```\n",
    );
    try testing.expectEqual(1, message.len);
    try testing.expectEqual(.text, message[0].field);
    const no_code = try highlight.message_highlights(&highlighter, arena, "no code here");
    try testing.expectEqual(0, no_code.len);
}

test "highlight patches: each side of an edit is read apart, for the edit and in a script" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var highlighter: Highlighter = .init(testing.allocator, testing.io, null);
    defer highlighter.deinit();
    // Both sides together are two declarations in sequence, and the first has no end.
    const patch = "@@ -1,2 +1,2 @@\n" ++
        "-const TEXT_CUT = std.fmt.comptimePrint(\"...\" ++\n" ++
        "+pub const TEXT_CUT = std.fmt.comptimePrint(\"...\" ++\n" ++
        "     \"{d} bytes\", .{1});\n";
    const calls = [_]struct {
        status: []const u8 = "ok",
        arguments: struct { path: []const u8 = "a.zig" } = .{},
        details: struct { patch: []const u8 } = .{ .patch = patch },
    }{.{}};
    const items = [_]highlight.ToolItem{
        .{
            .tool = "edit",
            .args = "{\"path\":\"a.zig\"}",
            .details = try std.json.Stringify.valueAlloc(arena, .{ .patch = patch }, .{}),
        },
        .{
            .tool = "codemode",
            .args = "{\"code\":\"\"}",
            .details = try std.json.Stringify.valueAlloc(
                arena,
                .{ .nestedCalls = .{ .calls = calls } },
                .{},
            ),
        },
    };
    for (items) |item| {
        const found = try highlight.tool_highlights(&highlighter, arena, item);
        try testing.expectEqual(1, found.len);
        const spans = found[0].spans;
        try expect_wire_sorted(spans, patch.len);
        try testing.expectEqual(Role.keyword, wire_role_at(spans, patch, "const TEXT_CUT"));
        const added = std.mem.find(u8, patch, "+pub const") orelse return error.NoAddedLine;
        try testing.expectEqual(Role.keyword, wire_role_of(spans, added + "+".len));
        try testing.expectEqual(Role.keyword, wire_role_of(spans, added + "+pub ".len));
        try testing.expectEqual(Role.constant, wire_role_of(spans, added + "+pub const ".len));
    }
}

test "highlight: after a repair the spans of a script are offsets in the code that ran" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var highlighter: Highlighter = .init(testing.allocator, testing.io, null);
    defer highlighter.deinit();
    const ran = "local s = \"\\n\\n\\n\\n\\n\\n\\n\\n\"\nreturn s";
    const found = try highlight.tool_highlights(&highlighter, arena, .{
        .tool = "codemode",
        .args = "{\"code\":\"local s = \\\"\\n\\n\\n\\n\\n\\n\\n\\n\\\"\\nreturn s\"}",
        .details = try std.json.Stringify.valueAlloc(arena, .{ .source = ran }, .{}),
    });
    try testing.expectEqual(1, found.len);
    try testing.expectEqual(.@"result.source", found[0].field);
    try expect_wire_sorted(found[0].spans, ran.len);
    try testing.expectEqual(Role.keyword_control, wire_role_at(found[0].spans, ran, "return"));
}
/// The role that the item of script `code` gives the first `needle`; its spans are checked too.
fn script_role(
    highlighter: *Highlighter,
    arena: Allocator,
    code: []const u8,
    needle: []const u8,
) !Role {
    const found = try highlight.tool_highlights(highlighter, arena, .{
        .tool = "codemode",
        .args = try std.json.Stringify.valueAlloc(arena, .{ .code = code }, .{}),
    });
    try testing.expectEqual(1, found.len);
    try testing.expectEqual(.@"args.code", found[0].field);
    try expect_wire_sorted(found[0].spans, code.len);
    if (std.mem.find(u8, code, needle) == null) return error.NoNeedle;
    return wire_role_at(found[0].spans, code, needle);
}

/// A hunk with the lines `[first, last)` of `complete`, each with `sign`, has on each byte the
/// role that `complete` has there.
fn expect_cut_colors(
    highlighter: *Highlighter,
    arena: Allocator,
    path: []const u8,
    complete: []const u8,
    range: [2]usize,
    sign: u8,
) !void {
    const grammar = highlighter.grammar_of_path(path) orelse return error.NoGrammar;
    var budget: highlight.Budget = .{};
    const whole = try highlighter.spans(arena, grammar, complete, &budget);
    var patch: std.ArrayList(u8) = .empty;
    try patch.appendSlice(arena, "@@ -1,9 +1,9 @@\n");
    // The byte of `complete` for each byte of the patch.
    var from: std.ArrayList(?usize) = .empty;
    try from.appendNTimes(arena, null, patch.items.len);
    var lines = std.mem.splitScalar(u8, complete, '\n');
    var number: usize = 0;
    while (lines.next()) |line| : (number += 1) {
        if (number < range[0] or number >= range[1]) continue;
        const start = line.ptr - complete.ptr;
        try patch.print(arena, "{c}{s}\n", .{ sign, line });
        try from.append(arena, null);
        for (0..line.len) |index| try from.append(arena, start + index);
        try from.append(arena, null);
    }
    const found = try highlight.tool_highlights(highlighter, arena, .{
        .tool = "edit",
        .args = try std.json.Stringify.valueAlloc(arena, .{ .path = path }, .{}),
        .details = try std.json.Stringify.valueAlloc(arena, .{ .patch = patch.items }, .{}),
    });
    // A hunk with no color has no highlight.
    const spans = if (found.len == 0) &.{} else found[0].spans;
    try expect_wire_sorted(spans, patch.items.len);
    for (from.items, 0..) |source, at| {
        const byte = source orelse continue;
        const expected: Role = for (whole) |span| {
            if (span.start <= byte and byte < span.start + span.len) break span.role;
        } else .plain;
        const actual = wire_role_of(spans, at);
        if (actual == expected) continue;
        std.debug.print("{s} {any}{c}: {t}, not {t}, at: {s}\n", .{
            path, range, sign, actual, expected, patch.items[at..@min(at + 30, patch.items.len)],
        });
        return error.TestExpectedEqual;
    }
}

test "highlight patches: a hunk that is cut out of its file has the colors of the file" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var highlighter: Highlighter = .init(testing.allocator, testing.io, null);
    defer highlighter.deinit();

    const zig =
        \\const std = @import("std");
        \\fn cut(text: []const u8, len: u32) []const u8 {
        \\    // A short text ) stays whole.
        \\    if (text.len <= len) {
        \\        return text;
        \\    }
        \\    const mark = "}{(";
        \\    defer done(text, .{ .len = len });
        \\    return switch (len) {
        \\        0 => empty(text),
        \\        else => text[0..len],
        \\    };
        \\}
        \\
        \\pub const Ring = struct {
        \\    items: []u32,
        \\
        \\    pub fn push(
        \\        ring: *Ring,
        \\        value: u32,
        \\    ) void {
        \\        ring.set(value);
        \\        ring.head += 1;
        \\    }
        \\};
        \\const LIMITS: Limits = .{
        \\    // The most items.
        \\    .items = max(u32),
        \\    .names = 4,
        \\};
        \\fn pick(ring: *Ring) u32 {
        \\    if (ring.empty()) {
        \\        return first(ring);
        \\    } else {
        \\        return last(ring);
        \\    }
        \\}
    ;
    const Case = struct { path: []const u8, complete: []const u8, ranges: []const [2]usize };
    const cases = [_]Case{
        .{
            .path = "a.zig",
            .complete = zig,
            .ranges = &.{
                // Complete code.
                .{ 0, 25 },  .{ 0, 13 },  .{ 14, 25 },
                // Cut at its end: in the body, in a block, in the parameters.
                .{ 0, 2 },   .{ 1, 5 },   .{ 1, 6 },
                .{ 1, 10 },  .{ 14, 18 }, .{ 14, 19 },
                .{ 14, 22 },
                // Cut at its start, with and without a closing bracket after it.
                .{ 2, 13 },  .{ 4, 8 },
                .{ 6, 8 },   .{ 9, 13 },  .{ 9, 25 },
                .{ 18, 25 }, .{ 21, 24 }, .{ 21, 25 },
                // Cut at its start: the names of fields in a value, and an `else`.
                .{ 27, 29 }, .{ 27, 30 }, .{ 27, 34 },
                .{ 32, 34 }, .{ 33, 36 },
                // Cut at the two ends.
                .{ 10, 16 },
                .{ 23, 36 }, .{ 22, 33 }, .{ 4, 10 },
                .{ 7, 19 },  .{ 18, 22 },
            },
        },
        .{ .path = "a.go", .complete = "package a\nfunc cut(text string) {\n" ++
            "\tif ok(text) {\n\t\tdefer done(text)\n\t}\n\treturn\n}\n", .ranges = &.{
            .{ 0, 2 }, .{ 0, 4 }, .{ 3, 7 },
        } },
        .{ .path = "a.rs", .complete = "impl Ring {\n    fn push(&mut self, value: u32) {\n" ++
            "        if value > 0 {\n            self.set(value);\n        } else {\n" ++
            "            self.set(0);\n        }\n" ++
            "        let head = next(value);\n    }\n}\n", .ranges = &.{
            .{ 0, 2 }, .{ 0, 4 }, .{ 3, 10 }, .{ 7, 9 }, .{ 3, 6 },
        } },
        .{ .path = "a.c", .complete = "static int cut(char *text) {\n    if (text) {\n" ++
            "        return done(text);\n    }\n    return 0;\n}\n", .ranges = &.{
            .{ 0, 1 }, .{ 0, 3 }, .{ 2, 6 },
        } },
        .{ .path = "A.java", .complete = "class Ring {\n    void push(int value) {\n" ++
            "        if (value > 0) {\n            set(value);\n        }\n" ++
            "    }\n}\n", .ranges = &.{
            .{ 0, 2 }, .{ 0, 4 }, .{ 1, 6 }, .{ 3, 7 },
        } },
        .{ .path = "a.js", .complete = "class Ring {\n  push(value) {\n" ++
            "    if (value > 0) {\n      this.set(value);\n    }\n" ++
            "    return;\n  }\n}\n", .ranges = &.{
            .{ 0, 2 }, .{ 0, 4 }, .{ 1, 7 }, .{ 3, 8 },
        } },
        .{ .path = "a.cpp", .complete = "class Ring {\n    int push(int value) {\n" ++
            "        if (value > 0) {\n            return set(value);\n        }\n" ++
            "        return 0;\n    }\n};\n", .ranges = &.{
            .{ 0, 2 }, .{ 0, 4 }, .{ 2, 8 }, .{ 3, 8 },
        } },
        .{ .path = "a.cs", .complete = "class Ring {\n    void Push(int value) {\n" ++
            "        if (value > 0) {\n            Set(value);\n        }\n        return;\n" ++
            "    }\n}\n", .ranges = &.{
            .{ 0, 2 }, .{ 0, 4 }, .{ 1, 6 }, .{ 3, 8 },
        } },
        .{ .path = "a.odin", .complete = "package a\ncut :: proc(text: string) -> int {\n" ++
            "\tif ok(text) {\n\t\treturn done(text)\n\t}\n\treturn 0\n}\n", .ranges = &.{
            .{ 0, 2 }, .{ 0, 4 }, .{ 3, 7 },
        } },
        .{ .path = "a.ts", .complete = "class Ring {\n  push(value: number): void {\n" ++
            "    const head: string = next(value);\n    set(head as string);\n" ++
            "  }\n}\n", .ranges = &.{
            .{ 0, 2 }, .{ 0, 4 }, .{ 1, 5 }, .{ 2, 6 },
        } },
        .{ .path = "a.css", .complete = "@media print {\n  a.b {\n    color: red;\n" ++
            "    width: 10px;\n  }\n}\n", .ranges = &.{
            .{ 0, 2 }, .{ 0, 3 }, .{ 1, 3 }, .{ 2, 4 }, .{ 3, 6 },
        } },
        .{ .path = "a.json", .complete = "{\n  \"a\": {\n    \"b\": [1, true],\n" ++
            "    \"c\": null\n  }\n}\n", .ranges = &.{
            .{ 0, 2 }, .{ 0, 3 }, .{ 2, 4 }, .{ 3, 6 },
        } },
    };
    var failed: u32 = 0;
    for (cases) |case| for (case.ranges) |range| for (" +-") |sign| {
        expect_cut_colors(&highlighter, arena, case.path, case.complete, range, sign) catch |err| {
            if (err != error.TestExpectedEqual) return err;
            failed += 1;
        };
    };
    try testing.expectEqual(0, failed);
}

test "highlight patches: a function name keeps its color in a hunk that ends in the body" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var highlighter: Highlighter = .init(testing.allocator, testing.io, null);
    defer highlighter.deinit();
    const patch =
        \\@@ -4,3 +4,3 @@
        \\-const TEXT_CUT = std.fmt.comptimePrint("..." ++
        \\+pub const TEXT_CUT = std.fmt.comptimePrint("..." ++
        \\     "{d} bytes", .{1});
        \\@@ -20,4 +20,6 @@
        \\ fn cut(text: []const u8, len: u32) []const u8 {
        \\-    if (text.len < len) {
        \\+    // A short text stays whole.
        \\+    if (text.len <= len) {
        \\         return text;
        \\+    }
        \\@@ -40,3 +42,3 @@
        \\-fn old_name(text: []const u8) void {
        \\+fn new_name(text: []const u8) void {
        \\     if (text.len == 0) {
        \\
    ;
    const found = try highlight.tool_highlights(&highlighter, arena, .{
        .tool = "edit",
        .args = "{\"path\":\"a.zig\"}",
        .details = try std.json.Stringify.valueAlloc(arena, .{ .patch = patch }, .{}),
    });
    try testing.expectEqual(1, found.len);
    try expect_wire_sorted(found[0].spans, patch.len);
    for ([_][]const u8{ "cut(", "old_name", "new_name" }) |name| {
        errdefer std.debug.print("name: {s}\n", .{name});
        try testing.expectEqual(Role.function, wire_role_at(found[0].spans, patch, name));
    }
}

test "highlight script text: the text of an edit or a write has the colors of its file" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var highlighter: Highlighter = .init(testing.allocator, testing.io, null);
    defer highlighter.deinit();

    const one = "edit{path=\"a.zig\", line=1, replace=[=e[const a = 1;]=e]}";
    const plain = "edit{path=\"a.zig\", line=1}";
    const two = one ++ "\nwrite{path='b.lua', content=[[local b = 2]]}";
    // The path of the call comes after its list of edits.
    const list = "edit({edits={{line=1, before=[[const a = 1;]]}, " ++
        "{line=\"4#ab\", after=[[var b = 2;]]}}, path=[[a.zig]]})";
    const escapes = "edit{path=\"a.zig\", replace=[=e[const s = \"\\\"\\n\"; var b = 2;]=e]}";
    const crlf = "edit{path=\"a.zig\",\r\n replace=[=e[\r\nconst a = 1;\r\nvar b = 2;\r\n]=e]}\r\n";
    const utf8 = "local note = \"\u{e9}\u{20ac}\u{1f642}\" -- \u{96ea}\n" ++ one;
    const edit_role = try script_role(&highlighter, arena, plain, "edit");
    const cases = [_]struct { []const u8, []const u8, Role }{
        .{ one, "const", .keyword },
        // The call and the marks of the string keep their roles.
        .{ one, "edit", edit_role },
        .{ one, "[=e[", .string },
        .{ one, "]=e]", .string },
        .{ two, "const", .keyword },
        .{ two, "local b", .keyword },
        .{ list, "const", .keyword },
        .{ list, "var", .keyword },
        .{ escapes, "var", .keyword },
        .{ crlf, "const", .keyword },
        .{ crlf, "var", .keyword },
        .{ utf8, "const", .keyword },
        // A script that streams: a complete string has colors before its call is complete.
        .{ "edit{path=\"a.zig\", replace=[=e[const a = 1;]=e]", "const", .keyword },
        .{ "edit{path=\"a.zig\", replace=[=e[const a = 1;", "const", .string },
        .{ "edit{path=\"a.zig\", replace=[=e[const a = 1;]=e", "const", .string },
        .{ "edit{replace=[=e[const a = 1;]=e], path=\"a.zig\"", "const", .string },
    };
    for (cases) |case| {
        const code, const needle, const role = case;
        errdefer std.debug.print("script: {s}\n", .{code});
        try testing.expectEqual(role, try script_role(&highlighter, arena, code, needle));
    }
}

test "highlight script text: a text with no known file keeps the color of a string" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var highlighter: Highlighter = .init(testing.allocator, testing.io, null);
    defer highlighter.deinit();
    const text = "replace=[=e[const a = 1;]=e]";
    const scripts = [_][]const u8{
        "edit{path=name, " ++ text ++ "}",
        "edit{path=\"a\" .. \".zig\", " ++ text ++ "}",
        "edit{path=file(\"a.zig\"), " ++ text ++ "}",
        "edit{path=\"a\\.zig\", " ++ text ++ "}",
        "edit{path=\"a.unknown\", " ++ text ++ "}",
        "edit{" ++ text ++ "}",
        "edit{path=\"a.zig\", edits={{path=name, " ++ text ++ "}}}",
        "edit{path=\"a.zig\", find=[=e[const a = 1;]=e]}",
        "edit{path=\"a.zig\", replace=\"const a = 1;\"}",
        "edit{path=\"a.zig\", " ++ text ++ " .. tail}",
        "edit{path=\"a.zig\", line=pick{" ++ text ++ "}}",
        "other{path=\"a.zig\", " ++ text ++ "}",
        "rows:edit{path=\"a.zig\", " ++ text ++ "}",
        "-- edit{path=\"a.zig\",\nlocal t = {" ++ text ++ "}",
    };
    for (scripts) |code| {
        errdefer std.debug.print("script: {s}\n", .{code});
        try testing.expectEqual(
            Role.string,
            try script_role(&highlighter, arena, code, "const"),
        );
    }
}

test "highlight script text: a script over a limit has fewer colors and keeps its display" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var highlighter: Highlighter = .init(testing.allocator, testing.io, null);
    defer highlighter.deinit();
    var code: std.ArrayList(u8) = .empty;
    try code.appendSlice(arena, "write{path=\"a.zig\", content=[=e[\n");
    for (0..5000) |_| try code.appendSlice(arena, "const a = 1;\n");
    try code.appendSlice(arena, "var last = 2;\n]=e]}");
    const first = try script_role(&highlighter, arena, code.items, "const");
    try testing.expectEqual(Role.keyword, first);
    const last = try script_role(&highlighter, arena, code.items, "var last");
    try testing.expectEqual(Role.string, last);
    // A display has a lower limit of colors: over it the script has no display at all.
    code.clearRetainingCapacity();
    try code.appendSlice(arena, "write{path=\"a.zig\", content=[=e[\nconst a = 1");
    for (0..7000) |_| try code.appendSlice(arena, "+1");
    try code.appendSlice(arena, ";\n]=e]}");
    const all = try highlight.tool_highlights(&highlighter, arena, .{
        .tool = "codemode",
        .args = try std.json.Stringify.valueAlloc(arena, .{ .code = code.items }, .{}),
    });
    try testing.expect(all[0].spans.len > lua_display_wire.COLORS_MAX);
    const display = try lua_display_wire.encode(arena, &highlighter, code.items);
    try testing.expect(display != null);

    // Tables that nest too deep end the search for texts, not the highlight.
    code.clearRetainingCapacity();
    try code.appendSlice(arena, "edit{path=\"a.zig\", edits=");
    for (0..200) |_| try code.append(arena, '{');
    try code.appendSlice(arena, "replace=[[const a = 1;]]");
    const deep = try script_role(&highlighter, arena, code.items, "const");
    try testing.expectEqual(Role.string, deep);
}

test "highlight throttle: a streaming script is highlighted at most every 100 ms" {
    var throttle: highlight.Throttle = .{};
    const ms = std.time.ns_per_ms;
    try testing.expect(throttle.due(1000 * ms));
    try testing.expect(!throttle.due(1000 * ms + 1));
    try testing.expect(!throttle.due(1099 * ms));
    try testing.expect(throttle.due(1100 * ms));
    try testing.expect(!throttle.due(1150 * ms));
    try testing.expect(throttle.due(1300 * ms));
}

test "highlight metric: the time of one highlight of a 2000-line Zig file (Debug)" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var highlighter: Highlighter = .init(testing.allocator, testing.io, null);
    defer highlighter.deinit();
    var source: std.ArrayList(u8) = .empty;
    var line: u32 = 0;
    while (line < 2000) : (line += 4) {
        try source.print(
            arena,
            "/// Item {d}.\npub fn item_{d}(value: u32) u32 {{\n" ++
                "    return value + {d}; // add\n}}\n",
            .{ line, line, line },
        );
    }
    const grammar = highlighter.grammar_of_path("a.zig").?;
    // The first run compiles the query; the second is the cost of one item.
    var budget: highlight.Budget = .{};
    _ = try highlighter.spans(arena, grammar, "const a = 1;\n", &budget);
    budget = .{};
    const start = std.Io.Timestamp.now(testing.io, .awake);
    const found = try highlighter.spans(arena, grammar, source.items, &budget);
    const elapsed = start.untilNow(testing.io, .awake);
    try testing.expect(found.len > 2000);
    const micros = @divTrunc(elapsed.nanoseconds, std.time.ns_per_us);
    try metric.line("highlight metric: 2000 lines, {d} bytes, {d} spans, {d} us", .{
        source.items.len,
        found.len,
        micros,
    });
}

// no reference test: Zig server-side vcs/diff highlights and legacy snapshot item enrichment
test "highlight: attach_diff_highlights colours git diff hunk lines and skips headers" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var highlighter: Highlighter = .init(testing.allocator, testing.io, null);
    defer highlighter.deinit();

    const diff_text =
        "diff --git a/src/main.odin b/src/main.odin\n" ++
        "--- a/src/main.odin\n" ++
        "+++ b/src/main.odin\n" ++
        "@@ -1,2 +1,2 @@\n" ++
        "-package old\n" ++
        "+package main\n" ++
        " import \"core:fmt\"\n";
    const protocol = @import("../wire/protocol.zig");
    const parsed = [_]protocol.VcsDiffFile{.{
        .path = "src/main.odin",
        .status = .modified,
        .added = 1,
        .deleted = 1,
    }};
    const enriched = try highlight.attach_diff_highlights(&highlighter, arena, diff_text, &parsed);
    try testing.expectEqual(1, enriched.len);
    try testing.expect(enriched[0].spans.len >= 3);
    const hunk_start = std.mem.find(u8, diff_text, "-package old").?;
    for (enriched[0].spans) |sp| {
        try testing.expect(sp[0] > hunk_start);
        try testing.expect(sp[0] + sp[1] <= diff_text.len);
    }
}

test "highlight: a diff reads the old and new sides apart and each hunk apart" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var highlighter: Highlighter = .init(testing.allocator, testing.io, null);
    defer highlighter.deinit();

    const protocol = @import("../wire/protocol.zig");
    // The removed line opens a block comment that only the old file has; the next hunk
    // starts after a gap, so the comment its first hunk opens does not reach it either.
    const diff_text =
        "diff --git a/src/main.odin b/src/main.odin\n" ++
        "--- a/src/main.odin\n" ++
        "+++ b/src/main.odin\n" ++
        "@@ -1,2 +1,2 @@\n" ++
        "-/* old\n" ++
        "+x := 1\n" ++
        " y := 2\n" ++
        " */\n" ++
        "@@ -10,2 +10,2 @@\n" ++
        " /* open\n" ++
        "+a := 3\n" ++
        "@@ -30,1 +30,1 @@\n" ++
        " z := 4\n" ++
        " */\n";
    const parsed = [_]protocol.VcsDiffFile{.{ .path = "src/main.odin", .status = .modified }};
    const enriched = try highlight.attach_diff_highlights(&highlighter, arena, diff_text, &parsed);
    try testing.expectEqual(1, enriched.len);
    const old_comment = std.mem.find(u8, diff_text, "/* old").?;
    const y = std.mem.find(u8, diff_text, "y := 2").?;
    const z = std.mem.find(u8, diff_text, "z := 4").?;
    const comment = @backingInt(protocol.HighlightRole.comment);
    var removed_comment = false;
    var previous: u32 = 0;
    for (enriched[0].spans) |span| {
        try testing.expect(span[0] >= previous);
        previous = span[0];
        if (span[2] == comment and span[0] == old_comment) removed_comment = true;
        // The context line continues the new file, where no comment is open.
        if (span[0] <= y and y < span[0] + span[1]) try testing.expect(span[2] != comment);
        // The third hunk is after a gap: the second hunk's comment does not reach it.
        if (span[0] <= z and z < span[0] + span[1]) try testing.expect(span[2] != comment);
    }
    try testing.expect(removed_comment);
}

// no reference test: Zig server-side legacy snapshot highlight enrichment
test "highlight: enrich_item_json adds x-ymir/highlight to stored edit items missing it" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var highlighter: Highlighter = .init(testing.allocator, testing.io, null);
    defer highlighter.deinit();

    const raw =
        \\{"id":"i1","kind":"tool_call","status":"completed","data":{"tool":"edit","args":{"path":"src/a.odin"},"result":{"patch":"@@ -1,1 +1,1 @@\n-package old\n+package main\n"}}}
    ;
    const enriched = try highlight.enrich_item_json(&highlighter, arena, raw);
    try testing.expect(std.mem.find(u8, enriched, "\"x-ymir/highlight\":[") != null);
    try testing.expect(std.mem.find(u8, enriched, "\"field\":\"result.patch\"") != null);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, enriched, .{});
    const data = parsed.object.get("data").?.object;
    try testing.expect(data.get("x-ymir/highlight") != null);
    // Already-highlighted items return unchanged.
    try testing.expectEqualStrings(enriched, try highlight.enrich_item_json(&highlighter, arena, enriched));
}

// no reference test: user decision (lesson 164) docs/lessons/decisions/
// targino-syntax-and-line-number-colours-come-from-targino-nvi.md (targino.nvim init.lua:200)
test "syntax highlight: role_of_capture resolves longest dotted prefix and default" {
    // Exact captures from targino.nvim.
    try testing.expectEqual(Role.operator, highlight.role_of_capture("operator"));
    try testing.expectEqual(Role.operator, highlight.role_of_capture("@operator"));
    try testing.expectEqual(Role.keyword_operator, highlight.role_of_capture("keyword.operator"));
    try testing.expectEqual(Role.keyword_directive, highlight.role_of_capture("keyword.directive"));
    try testing.expectEqual(
        Role.punct_delimiter,
        highlight.role_of_capture("punctuation.delimiter"),
    );
    try testing.expectEqual(Role.punct_bracket, highlight.role_of_capture("punctuation.bracket"));
    try testing.expectEqual(Role.punct_special, highlight.role_of_capture("punctuation.special"));
    try testing.expectEqual(Role.string_special, highlight.role_of_capture("string.special"));
    try testing.expectEqual(Role.function_macro, highlight.role_of_capture("function.macro"));
    try testing.expectEqual(Role.namespace, highlight.role_of_capture("namespace"));
    try testing.expectEqual(Role.module, highlight.role_of_capture("module"));
    try testing.expectEqual(Role.label, highlight.role_of_capture("label"));
    try testing.expectEqual(Role.macro, highlight.role_of_capture("macro"));
    try testing.expectEqual(Role.todo, highlight.role_of_capture("todo"));
    try testing.expectEqual(Role.debug, highlight.role_of_capture("debug"));
    try testing.expectEqual(Role.lifetime, highlight.role_of_capture("storageclass.lifetime"));
    try testing.expectEqual(Role.text_literal, highlight.role_of_capture("text.literal"));
    try testing.expectEqual(Role.text_uri, highlight.role_of_capture("text.uri"));
    try testing.expectEqual(Role.parameter, highlight.role_of_capture("variable.parameter"));
    try testing.expectEqual(
        Role.parameter_reference,
        highlight.role_of_capture("variable.parameter.reference"),
    );
    try testing.expectEqual(Role.tag, highlight.role_of_capture("tag"));
    try testing.expectEqual(Role.tag_delimiter, highlight.role_of_capture("tag.delimiter"));
    try testing.expectEqual(Role.tag_attribute, highlight.role_of_capture("tag.attribute"));
    try testing.expectEqual(Role.tag_tsx, highlight.role_of_capture("tag.tsx"));
    // Longest dotted prefix fallback.
    try testing.expectEqual(
        Role.keyword_operator,
        highlight.role_of_capture("keyword.operator.lua"),
    );
    try testing.expectEqual(Role.keyword, highlight.role_of_capture("keyword.unknown.sub"));
    try testing.expectEqual(
        Role.punct_delimiter,
        highlight.role_of_capture("punctuation.delimiter.semi"),
    );
    try testing.expectEqual(Role.punctuation, highlight.role_of_capture("punctuation.unknown"));
    try testing.expectEqual(Role.string_special, highlight.role_of_capture("string.special.url"));
    // Default when no prefix matches.
    try testing.expectEqual(Role.plain, highlight.role_of_capture("unknown.capture.name"));
}

// no reference test: user decision (lesson 164) docs/lessons/decisions/
// targino-syntax-and-line-number-colours-come-from-targino-nvi.md (targino.nvim init.lua:212)
test "syntax highlight: lua operators, keyword.operator and delimiter resolve to exact roles" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var highlighter: Highlighter = .init(testing.allocator, testing.io, null);
    defer highlighter.deinit();

    const lua_src =
        "local x = 1;\n" ++
        "if not a and a ~= b and a == c then return x end\n";
    const found = try spans_of(arena, &highlighter, "init.lua", lua_src);
    try testing.expectEqual(Role.operator, role_at(found, lua_src, "="));
    try testing.expectEqual(Role.operator, role_at(found, lua_src, "=="));
    try testing.expectEqual(Role.operator, role_at(found, lua_src, "~="));
    try testing.expectEqual(Role.punct_delimiter, role_at(found, lua_src, ";"));
    try testing.expectEqual(Role.keyword_operator, role_at(found, lua_src, "not"));
}

// no reference test: user decision (lesson 164) docs/lessons/decisions/
// targino-syntax-and-line-number-colours-come-from-targino-nvi.md (targino.nvim init.lua:249)
test "syntax highlight: zig operator, keyword.operator and delimiter resolve to exact roles" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var highlighter: Highlighter = .init(testing.allocator, testing.io, null);
    defer highlighter.deinit();

    const zig_src = "const x = a orelse b;\n";
    const found = try spans_of(arena, &highlighter, "roles.zig", zig_src);
    try testing.expectEqual(Role.operator, role_at(found, zig_src, "="));
    try testing.expectEqual(Role.punct_delimiter, role_at(found, zig_src, ";"));
    try testing.expectEqual(Role.keyword_operator, role_at(found, zig_src, "orelse"));
}

test "syntax highlight: enrich_item_json fast-path skips already-enriched and non-fenced items" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var highlighter: Highlighter = .init(testing.allocator, testing.io, null);
    defer highlighter.deinit();

    const user_json =
        "{\"id\":\"i1\",\"kind\":\"user_message\"," ++
        "\"data\":{\"text\":\"```zig\\nconst x = 1;\\n```\"}}";
    const user_out = try highlight.enrich_item_json(&highlighter, arena, user_json);
    try testing.expectEqual(user_json.ptr, user_out.ptr);

    const plain_agent =
        "{\"id\":\"i2\",\"kind\":\"agent_message\",\"data\":{\"text\":\"plain answer\"}}";
    const plain_out = try highlight.enrich_item_json(&highlighter, arena, plain_agent);
    try testing.expectEqual(plain_agent.ptr, plain_out.ptr);

    const already_hl =
        "{\"id\":\"i3\",\"kind\":\"agent_message\"," ++
        "\"data\":{\"text\":\"```zig\\nconst x = 1;\\n```\",\"x-ymir/highlight\":[]}}";
    const already_out = try highlight.enrich_item_json(&highlighter, arena, already_hl);
    try testing.expectEqual(already_hl.ptr, already_out.ptr);

    const fenced_agent =
        "{\"id\":\"i4\",\"kind\":\"agent_message\"," ++
        "\"data\":{\"text\":\"```zig\\nconst x = 1;\\n```\"}}";
    const enriched = try highlight.enrich_item_json(&highlighter, arena, fenced_agent);
    try testing.expect(std.mem.find(u8, enriched, "\"x-ymir/highlight\"") != null);
}
