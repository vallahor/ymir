const std = @import("std");
const testing = std.testing;
const ast_rules = @import("ast_rules.zig");

const NO_UNREACHABLE_RULE =
    \\.{
    \\    .id = "no-bare-unreachable",
    \\    .lang = .zig,
    \\    .query = "\"unreachable\" @hit",
    \\    .severity = .err,
    \\    .message = "Avoid bare unreachable in production paths.",
    \\    .replace = "Return a typed error value or assert an explicit invariant.",
    \\    .not_inside = .{"test_declaration"},
    \\}
;
const MULTI_RULES_PACK =
    \\.{
    \\    .{
    \\        .id = "no-todo-ident",
    \\        .lang = .zig,
    \\        .query = "((identifier) @id (#eq? @id \"placeholder_stub\"))",
    \\        .severity = .err,
    \\        .message = "Stub helper must not remain in code.",
    \\        .replace = "Implement the real operation instead of placeholder_stub.",
    \\        .ban_shortcuts = .{
    \\            "((identifier) @id (#eq? @id \"placeholder_alt\"))",
    \\        },
    \\    },
    \\    .{
    \\        .id = "warn-debug-var",
    \\        .lang = .zig,
    \\        .query = "((identifier) @id (#eq? @id \"debug_scratch\"))",
    \\        .severity = .warn,
    \\        .message = "Remove temporary debug_scratch variable.",
    \\        .replace = "Delete debug_scratch or pass structured diagnostics.",
    \\        .inside = .{"function_declaration"},
    \\    },
    \\}
;

test "ast_rules: load single and multi-rule ZON files from .ymir/rules" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try tmp.dir.createDirPath(testing.io, ".ymir/rules");
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = ".ymir/rules/01_unreachable.zon",
        .data = NO_UNREACHABLE_RULE,
    });
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = ".ymir/rules/02_pack.zon",
        .data = MULTI_RULES_PACK,
    });
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = ".ymir/rules/README.md",
        .data = "non-zon files are ignored\n",
    });

    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const outcome = try ast_rules.load_from_root(arena, testing.io, root);
    var set = switch (outcome) {
        .ok => |s| s,
        .failed => |issue| {
            std.debug.print("unexpected load failure: {s}\n", .{issue.message});
            return error.TestUnexpectedResult;
        },
    };
    defer set.deinit();

    try testing.expect(!set.is_empty());
    try testing.expectEqual(@as(usize, 3), set.rules.len);
    try testing.expect(set.has_language(.zig));
    try testing.expect(!set.has_language(.python));
    try testing.expectEqualStrings("no-bare-unreachable", set.rules[0].id);
    try testing.expectEqualStrings("no-todo-ident", set.rules[1].id);
    try testing.expectEqualStrings("warn-debug-var", set.rules[2].id);
    try testing.expectEqual(@as(usize, 1), set.rules[1].shortcuts.len);
}

test "ast_rules: clean no-op when .ymir/rules is missing, empty, or other language" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);

    // 1. Missing .ymir/rules directory
    const missing = try ast_rules.load_from_root(arena, testing.io, root);
    var missing_set = switch (missing) {
        .ok => |s| s,
        .failed => return error.TestUnexpectedResult,
    };
    defer missing_set.deinit();
    try testing.expect(missing_set.is_empty());
    const none_missing = try ast_rules.evaluate_source(
        arena,
        &missing_set,
        .zig,
        "src/a.zig",
        "pub fn main() void { unreachable; }\n",
    );
    try testing.expectEqual(@as(usize, 0), none_missing.len);

    // 2. Empty .ymir/rules directory
    try tmp.dir.createDirPath(testing.io, ".ymir/rules");
    const empty = try ast_rules.load_from_root(arena, testing.io, root);
    var empty_set = switch (empty) {
        .ok => |s| s,
        .failed => return error.TestUnexpectedResult,
    };
    defer empty_set.deinit();
    try testing.expect(empty_set.is_empty());

    // 3. Rule for another language skips .zig files without violations
    const py_only =
        \\.{
        \\    .id = "py-pass",
        \\    .lang = .python,
        \\    .query = "(pass_statement) @hit",
        \\    .severity = .err,
        \\    .message = "Avoid empty pass blocks.",
        \\    .replace = "Implement the body or raise NotImplementedError.",
        \\}
    ;
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = ".ymir/rules/py.zon",
        .data = py_only,
    });
    const py_loaded = try ast_rules.load_from_root(arena, testing.io, root);
    var py_set = switch (py_loaded) {
        .ok => |s| s,
        .failed => return error.TestUnexpectedResult,
    };
    defer py_set.deinit();
    try testing.expect(py_set.has_language(.python));
    try testing.expect(!py_set.has_language(.zig));

    const zig_hits = try ast_rules.evaluate_source(
        arena,
        &py_set,
        .zig,
        "src/a.zig",
        "pub fn main() void {}\n",
    );
    try testing.expectEqual(@as(usize, 0), zig_hits.len);
}

test "ast_rules: rejects invalid ZON, unknown fields, empty guidance, bad query, duplicate id" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. ZON syntax error
    switch (try ast_rules.parse_zon(arena, "bad_syntax.zon", ".{ .id = ")) {
        .ok => return error.TestUnexpectedResult,
        .failed => |issue| try testing.expectEqual(ast_rules.LoadErrorKind.zon_parse, issue.kind),
    }

    // 2. Unknown field rejected
    const unknown_field =
        \\.{
        \\    .id = "r1",
        \\    .lang = .zig,
        \\    .query = "\"unreachable\" @hit",
        \\    .severity = .err,
        \\    .message = "msg",
        \\    .replace = "fix",
        \\    .allow_inline_suppress = true,
        \\}
    ;
    switch (try ast_rules.parse_zon(arena, "unknown.zon", unknown_field)) {
        .ok => return error.TestUnexpectedResult,
        .failed => |issue| try testing.expectEqual(ast_rules.LoadErrorKind.zon_parse, issue.kind),
    }

    // 3. Invalid closed severity enum rejected
    const bad_sev =
        \\.{
        \\    .id = "r1",
        \\    .lang = .zig,
        \\    .query = "\"unreachable\" @hit",
        \\    .severity = .info,
        \\    .message = "msg",
        \\    .replace = "fix",
        \\}
    ;
    switch (try ast_rules.parse_zon(arena, "bad_sev.zon", bad_sev)) {
        .ok => return error.TestUnexpectedResult,
        .failed => |issue| try testing.expectEqual(ast_rules.LoadErrorKind.zon_parse, issue.kind),
    }

    // 4. Missing actionable replacement guidance rejected
    const empty_replace =
        \\.{
        \\    .id = "r1",
        \\    .lang = .zig,
        \\    .query = "\"unreachable\" @hit",
        \\    .severity = .err,
        \\    .message = "msg",
        \\    .replace = "   ",
        \\}
    ;
    switch (try ast_rules.parse_zon(arena, "empty_replace.zon", empty_replace)) {
        .ok => return error.TestUnexpectedResult,
        .failed => |issue| try testing.expectEqual(
            ast_rules.LoadErrorKind.invalid_field,
            issue.kind,
        ),
    }

    // 5. Query without @capture rejected
    const no_capture =
        \\.{
        \\    .id = "r1",
        \\    .lang = .zig,
        \\    .query = "\"unreachable\"",
        \\    .severity = .err,
        \\    .message = "msg",
        \\    .replace = "fix",
        \\}
    ;
    switch (try ast_rules.parse_zon(arena, "no_cap.zon", no_capture)) {
        .ok => return error.TestUnexpectedResult,
        .failed => |issue| try testing.expectEqual(
            ast_rules.LoadErrorKind.no_captures,
            issue.kind,
        ),
    }

    // 6. Invalid Tree-sitter node kind surfaces did_you_mean diagnostic
    const bad_node =
        \\.{
        \\    .id = "r1",
        \\    .lang = .zig,
        \\    .query = "(function_decl) @hit",
        \\    .severity = .err,
        \\    .message = "msg",
        \\    .replace = "fix",
        \\}
    ;
    switch (try ast_rules.parse_zon(arena, "bad_node.zon", bad_node)) {
        .ok => return error.TestUnexpectedResult,
        .failed => |issue| {
            try testing.expectEqual(ast_rules.LoadErrorKind.query_compile, issue.kind);
            try testing.expect(std.mem.find(u8, issue.message, "did you mean") != null);
        },
    }

    // 7. Duplicate rule id across entries in one pack rejected (cleans up compiled rule #1)
    const dup_ids =
        \\.{
        \\    .{
        \\        .id = "dup-rule",
        \\        .lang = .zig,
        \\        .query = "\"unreachable\" @hit",
        \\        .severity = .err,
        \\        .message = "first",
        \\        .replace = "fix first",
        \\    },
        \\    .{
        \\        .id = "dup-rule",
        \\        .lang = .zig,
        \\        .query = "\"unreachable\" @hit",
        \\        .severity = .warn,
        \\        .message = "second",
        \\        .replace = "fix second",
        \\    },
        \\}
    ;
    switch (try ast_rules.parse_zon(arena, "dup.zon", dup_ids)) {
        .ok => return error.TestUnexpectedResult,
        .failed => |issue| {
            try testing.expectEqual(ast_rules.LoadErrorKind.duplicate_id, issue.kind);
            try testing.expectEqualStrings("dup-rule", issue.rule_id);
        },
    }

    // 8. Invalid ban_shortcuts S-expression rejected without leaking primary query
    const bad_shortcut =
        \\.{
        \\    .id = "r-shortcut",
        \\    .lang = .zig,
        \\    .query = "\"unreachable\" @hit",
        \\    .severity = .err,
        \\    .message = "msg",
        \\    .replace = "fix",
        \\    .ban_shortcuts = .{"(not_a_real_node_xyz) @hit"},
        \\}
    ;
    switch (try ast_rules.parse_zon(arena, "bad_shortcut.zon", bad_shortcut)) {
        .ok => return error.TestUnexpectedResult,
        .failed => |issue| try testing.expectEqual(
            ast_rules.LoadErrorKind.query_compile,
            issue.kind,
        ),
    }
}

test "ast_rules: inside and not_inside scope filters restrict matches accurately" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Test not_inside = .{"test_declaration"}
    var set_not_inside = switch (try ast_rules.parse_zon(arena, "r.zon", NO_UNREACHABLE_RULE)) {
        .ok => |s| s,
        .failed => return error.TestUnexpectedResult,
    };
    defer set_not_inside.deinit();

    const zig_src =
        \\pub fn prod_fn() void {
        \\    unreachable;
        \\}
        \\
        \\test "allowed inside test" {
        \\    unreachable;
        \\}
        \\
    ;
    const hits = try ast_rules.evaluate_source(arena, &set_not_inside, .zig, "src/a.zig", zig_src);
    try testing.expectEqual(@as(usize, 1), hits.len);
    try testing.expectEqual(@as(u32, 2), hits[0].line);
    try testing.expectEqualStrings("no-bare-unreachable", hits[0].rule_id);
    try testing.expectEqual(ast_rules.Severity.err, hits[0].severity);

    // Test inside = .{"function_declaration"}
    var set_inside = switch (try ast_rules.parse_zon(arena, "pack.zon", MULTI_RULES_PACK)) {
        .ok => |s| s,
        .failed => return error.TestUnexpectedResult,
    };
    defer set_inside.deinit();

    const scoped_src =
        \\const debug_scratch: u32 = 1;
        \\pub fn work() u32 {
        \\    const debug_scratch: u32 = 2;
        \\    return debug_scratch;
        \\}
        \\
    ;
    const scoped_hits = try ast_rules.evaluate_source(
        arena,
        &set_inside,
        .zig,
        "src/b.zig",
        scoped_src,
    );
    // Line 1 is top-level (not inside function_declaration), lines 3 and 4 are inside work().
    try testing.expectEqual(@as(usize, 2), scoped_hits.len);
    try testing.expectEqual(@as(u32, 3), scoped_hits[0].line);
    try testing.expectEqual(@as(u32, 4), scoped_hits[1].line);
    try testing.expectEqual(ast_rules.Severity.warn, scoped_hits[0].severity);
}

test "ast_rules: ban_shortcuts fire and inline suppression comments are ignored" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var set = switch (try ast_rules.parse_zon(arena, "pack.zon", MULTI_RULES_PACK)) {
        .ok => |s| s,
        .failed => return error.TestUnexpectedResult,
    };
    defer set.deinit();

    const src =
        \\// ymir-ignore: no-todo-ident
        \\pub fn first() void {
        \\    placeholder_stub(); // nolint
        \\    placeholder_alt(); // disable no-todo-ident
        \\}
        \\
    ;
    const hits = try ast_rules.evaluate_source(arena, &set, .zig, "src/c.zig", src);
    try testing.expectEqual(@as(usize, 2), hits.len);

    try testing.expectEqual(@as(u32, 3), hits[0].line);
    try testing.expectEqual(ast_rules.MatchKind.rule, hits[0].kind);
    try testing.expectEqualStrings("no-todo-ident", hits[0].rule_id);

    try testing.expectEqual(@as(u32, 4), hits[1].line);
    try testing.expectEqual(ast_rules.MatchKind.ban_shortcut, hits[1].kind);
    try testing.expectEqualStrings("no-todo-ident", hits[1].rule_id);
}

test "ast_rules: violation formatting includes file, line, id, severity, message, and replace" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const violations = [_]ast_rules.Violation{
        .{
            .path = "src/b.zig",
            .line = 12,
            .end_line = 12,
            .rule_id = "warn-rule",
            .severity = .warn,
            .kind = .rule,
            .message = "Avoid temporary var.",
            .replace = "Delete the temporary var.",
        },
        .{
            .path = "src/a.zig",
            .line = 4,
            .end_line = 4,
            .rule_id = "err-rule",
            .severity = .err,
            .kind = .ban_shortcut,
            .message = "Avoid shortcut.",
            .replace = "Use the real helper.",
        },
    };

    const report = try ast_rules.format_report(arena, ".ymir/rules", &violations);
    const expected =
        "ast_rules .ymir/rules: 1 errors, 1 warnings\n" ++
        "src/a.zig:4: error: [err-rule] Avoid shortcut. [banned shortcut] " ++
        "| replace: Use the real helper.\n" ++
        "src/b.zig:12: warning: [warn-rule] Avoid temporary var. " ++
        "| replace: Delete the temporary var.\n";
    try testing.expectEqualStrings(expected, report);
    const empty_report = try ast_rules.format_report(arena, ".ymir/rules", &.{});
    try testing.expectEqualStrings("", empty_report);
}
