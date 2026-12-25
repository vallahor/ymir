const std = @import("std");
const ts = @import("ts.zig");
const universal = @import("universal.zig");
const Finder = @import("../scout/finder.zig");
const TreeFinder = @import("tree_finder.zig");
const import_config = @import("import_config.zig");
const grammars = @import("grammars.zig");
const TestBlocks = @import("test_blocks.zig");

test "universal: Zig code entities (calls, strings, comments, imports, refs)" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const src =
        \\/// Doc comment on module
        \\const std = @import("std");
        \\const util = @import("util.zig");
        \\
        \\pub fn greet(name: []const u8) void {
        \\    // regular comment
        \\    const msg = "hello world";
        \\    util.say(msg, name);
        \\}
    ;
    const tree = universal.parse_tree(.zig, src) orelse return error.TestUnexpectedResult;
    defer ts.ts_tree_delete(tree);

    const defs = [_]Finder.Def{.{ .name = "greet", .kind = .function, .first = 5, .last = 9 }};

    const calls = try universal.extract_calls(arena, "a.zig", src, tree, &defs);
    try std.testing.expect(calls.len >= 1);
    var saw_say = false;
    for (calls) |c| {
        if (std.mem.eql(u8, c.callee, "util.say")) {
            saw_say = true;
            try std.testing.expectEqualStrings("greet", c.enclosing);
            try std.testing.expectEqual(@as(u32, 8), c.line);
        }
    }
    try std.testing.expect(saw_say);

    const strings = try universal.extract_strings(arena, "a.zig", src, tree, &defs);
    var saw_hello = false;
    for (strings) |s| {
        if (std.mem.eql(u8, s.value, "hello world")) {
            saw_hello = true;
            try std.testing.expectEqualStrings("\"hello world\"", s.text);
            try std.testing.expectEqualStrings("greet", s.enclosing);
        }
    }
    try std.testing.expect(saw_hello);

    const comments = try universal.extract_comments(arena, "a.zig", src, tree, &defs);
    try std.testing.expectEqual(@as(usize, 2), comments.len);
    try std.testing.expectEqual(universal.CommentKind.doc, comments[0].kind);
    try std.testing.expectEqual(universal.CommentKind.line, comments[1].kind);

    const imports = try universal.extract_imports(arena, "a.zig", src, tree, .zig);
    try std.testing.expectEqual(@as(usize, 2), imports.len);
    try std.testing.expectEqualStrings("std", imports[0].target);
    try std.testing.expectEqualStrings("std", imports[0].alias);
    try std.testing.expectEqualStrings("util.zig", imports[1].target);
    try std.testing.expectEqualStrings("util", imports[1].alias);

    const refs = try universal.extract_refs(arena, "a.zig", src, tree, &defs);
    var saw_greet_def = false;
    var saw_msg_use = false;
    for (refs) |r| {
        if (std.mem.eql(u8, r.name, "greet") and r.kind == .definition) saw_greet_def = true;
        if (std.mem.eql(u8, r.name, "msg") and
            std.mem.eql(u8, r.enclosing, "greet")) saw_msg_use = true;
    }
    try std.testing.expect(saw_greet_def);
    try std.testing.expect(saw_msg_use);
}

test "universal: Markdown headings, code_blocks, links" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const md =
        \\# Guide
        \\See [Ymir](https://example.com/ymir).
        \\## Install
        \\```zig
        \\const x = 1;
        \\```
        \\Check <https://ziglang.org>.
    ;
    const data = try universal.extract_markdown(arena, "README.md", md);
    try std.testing.expectEqual(@as(usize, 2), data.headings.len);
    try std.testing.expectEqual(@as(u32, 1), data.headings[0].level);
    try std.testing.expectEqualStrings("Guide", data.headings[0].text);
    try std.testing.expectEqualStrings("", data.headings[0].parent);
    try std.testing.expectEqual(@as(u32, 2), data.headings[1].level);
    try std.testing.expectEqualStrings("Install", data.headings[1].text);
    try std.testing.expectEqualStrings("Guide", data.headings[1].parent);

    try std.testing.expectEqual(@as(usize, 1), data.code_blocks.len);
    try std.testing.expectEqualStrings("zig", data.code_blocks[0].lang);
    try std.testing.expectEqualStrings("const x = 1;", data.code_blocks[0].text);
    try std.testing.expectEqualStrings("Install", data.code_blocks[0].heading);

    try std.testing.expectEqual(@as(usize, 2), data.links.len);
    try std.testing.expectEqualStrings("Ymir", data.links[0].text);
    try std.testing.expectEqualStrings("https://example.com/ymir", data.links[0].target);
    try std.testing.expectEqualStrings("Guide", data.links[0].heading);
    try std.testing.expectEqualStrings("https://ziglang.org", data.links[1].target);
    try std.testing.expectEqualStrings("Install", data.links[1].heading);
}

test "universal: pairs across JSON, YAML, TOML, and Zig ZON" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // JSON
    {
        const src = "{\"server\": {\"port\": 8080, \"tls\": true}}";
        const tree = universal.parse_tree(.json, src) orelse return error.TestUnexpectedResult;
        defer ts.ts_tree_delete(tree);
        const pairs = try universal.extract_pairs(
            arena,
            "cfg.json",
            src,
            tree,
            universal.language_for_path("cfg.json"),
        );
        var found_port = false;
        for (pairs) |p| {
            if (std.mem.eql(u8, p.key_path, "server.port")) {
                found_port = true;
                try std.testing.expectEqualStrings("8080", p.value);
                try std.testing.expectEqual(universal.PairKind.number, p.kind);
            }
        }
        try std.testing.expect(found_port);
    }

    // YAML
    {
        const src = "server:\n  port: 9090\n  host: localhost\n";
        const tree = universal.parse_tree(.yaml, src) orelse return error.TestUnexpectedResult;
        defer ts.ts_tree_delete(tree);
        const pairs = try universal.extract_pairs(
            arena,
            "cfg.yaml",
            src,
            tree,
            universal.language_for_path("cfg.yaml"),
        );
        var found_port = false;
        var found_host = false;
        for (pairs) |p| {
            if (std.mem.eql(u8, p.key_path, "server.port")) {
                found_port = true;
                try std.testing.expectEqualStrings("9090", p.value);
                try std.testing.expectEqual(universal.PairKind.number, p.kind);
            }
            if (std.mem.eql(u8, p.key_path, "server.host")) {
                found_host = true;
                try std.testing.expectEqualStrings("localhost", p.value);
                try std.testing.expectEqual(universal.PairKind.string, p.kind);
            }
        }
        try std.testing.expect(found_port);
        try std.testing.expect(found_host);
    }

    // TOML
    {
        const src = "[server]\nport = 7070\nenabled = true\n";
        const tree = universal.parse_tree(.toml, src) orelse return error.TestUnexpectedResult;
        defer ts.ts_tree_delete(tree);
        const pairs = try universal.extract_pairs(
            arena,
            "cfg.toml",
            src,
            tree,
            universal.language_for_path("cfg.toml"),
        );
        var found_port = false;
        for (pairs) |p| {
            if (std.mem.eql(u8, p.key_path, "server.port")) {
                found_port = true;
                try std.testing.expectEqualStrings("7070", p.value);
                try std.testing.expectEqual(universal.PairKind.number, p.kind);
            }
        }
        try std.testing.expect(found_port);
    }

    // Zig ZON
    {
        const src =
            ".{\n    .server = .{\n        .port = 6060,\n        .name = \"ymir\",\n    },\n}\n";
        const tree = universal.parse_tree(.zig, src) orelse return error.TestUnexpectedResult;
        defer ts.ts_tree_delete(tree);
        const pairs = try universal.extract_pairs(
            arena,
            "build.zig.zon",
            src,
            tree,
            universal.language_for_path("build.zig.zon"),
        );
        var found_port = false;
        var found_name = false;
        for (pairs) |p| {
            if (std.mem.eql(u8, p.key_path, "server.port")) {
                found_port = true;
                try std.testing.expectEqualStrings("6060", p.value);
                try std.testing.expectEqual(universal.PairKind.number, p.kind);
            }
            if (std.mem.eql(u8, p.key_path, "server.name")) {
                found_name = true;
                try std.testing.expectEqualStrings("ymir", p.value);
                try std.testing.expectEqual(universal.PairKind.string, p.kind);
            }
        }
        try std.testing.expect(found_port);
        try std.testing.expect(found_name);
    }
}

test "universal: imports across Zig, TS/JS, Python, Rust, Go, and C/C++ (tree-sitter)" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Zig
    {
        const src = "const std = @import(\"std\");\nconst u = @import(\"./util.zig\");\n";
        const rows = try universal.extract_imports_with_fallback(arena, "src/main.zig", src, null);
        try std.testing.expectEqual(@as(usize, 2), rows.len);
        try std.testing.expectEqualStrings("std", rows[0].target);
        try std.testing.expectEqualStrings("std", rows[0].alias);
        try std.testing.expectEqual(universal.ImportKind.zig_import, rows[0].kind);
        try std.testing.expectEqualStrings("./util.zig", rows[1].target);
        try std.testing.expectEqualStrings("u", rows[1].alias);
    }

    // TypeScript / JavaScript: import, export ... from, require
    {
        const src =
            \\import { foo } from "./foo";
            \\export { bar } from "./bar";
            \\export * from "./baz";
            \\const fs = require("fs");
            \\const zip = async () => (await import("jszip")).default;
            \\
        ;
        const rows = try universal.extract_imports_with_fallback(arena, "src/index.ts", src, null);
        try std.testing.expectEqual(@as(usize, 5), rows.len);
        try std.testing.expectEqualStrings("jszip", rows[4].target);
        try std.testing.expectEqualStrings("dynamic", @tagName(rows[4].kind));
        try std.testing.expectEqualStrings("./foo", rows[0].target);
        try std.testing.expectEqual(universal.ImportKind.import, rows[0].kind);
        try std.testing.expectEqualStrings("./bar", rows[1].target);
        try std.testing.expectEqual(universal.ImportKind.export_from, rows[1].kind);
        try std.testing.expectEqualStrings("./baz", rows[2].target);
        try std.testing.expectEqual(universal.ImportKind.export_from, rows[2].kind);
        try std.testing.expectEqualStrings("fs", rows[3].target);
        try std.testing.expectEqual(universal.ImportKind.require, rows[3].kind);
    }

    // Python
    {
        const src = "import os\nfrom pkg.sub import helper\n";
        const rows = try universal.extract_imports_with_fallback(arena, "app.py", src, null);
        try std.testing.expectEqual(@as(usize, 2), rows.len);
        try std.testing.expectEqualStrings("os", rows[0].target);
        try std.testing.expectEqualStrings("pkg.sub", rows[1].target);
    }

    // Rust
    {
        const src = "use std::collections::HashMap;\npub use crate::engine::Runner;\n";
        const rows = try universal.extract_imports_with_fallback(arena, "lib.rs", src, null);
        try std.testing.expectEqual(@as(usize, 2), rows.len);
        try std.testing.expectEqualStrings("std::collections::HashMap", rows[0].target);
        try std.testing.expectEqual(universal.ImportKind.use, rows[0].kind);
        try std.testing.expectEqualStrings("crate::engine::Runner", rows[1].target);
    }

    // Go
    {
        const src = "package main\nimport (\n\t\"fmt\"\n\tm \"math\"\n)\n";
        const rows = try universal.extract_imports_with_fallback(arena, "main.go", src, null);
        try std.testing.expectEqual(@as(usize, 2), rows.len);
        try std.testing.expectEqualStrings("fmt", rows[0].target);
        try std.testing.expectEqualStrings("math", rows[1].target);
        try std.testing.expectEqualStrings("m", rows[1].alias);
    }

    // C/C++
    {
        const src = "#include <stdio.h>\n#include \"local.h\"\n";
        const rows = try universal.extract_imports_with_fallback(arena, "main.c", src, null);
        try std.testing.expectEqual(@as(usize, 2), rows.len);
        try std.testing.expectEqualStrings("stdio.h", rows[0].target);
        try std.testing.expectEqual(universal.ImportKind.include, rows[0].kind);
        try std.testing.expectEqualStrings("local.h", rows[1].target);
    }
}

test "universal: fallback_extract_imports covers all supported languages and skips comments" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Zig fallback
    {
        const src = "// const nope = @import(\"nope\");\nconst std = @import(\"std\");\n";
        const rows = try universal.fallback_extract_imports(arena, "a.zig", src);
        try std.testing.expectEqual(@as(usize, 1), rows.len);
        try std.testing.expectEqualStrings("std", rows[0].target);
        try std.testing.expectEqualStrings("std", rows[0].alias);
        try std.testing.expectEqual(universal.ImportKind.zig_import, rows[0].kind);
    }

    // TS/JS fallback
    {
        const src =
            \\// import { ignored } from "./ignored";
            \\import { a } from "./a";
            \\export { b } from './b';
            \\const c = require("./c");
            \\export const load = () => import('./d');
            \\
        ;
        const rows = try universal.fallback_extract_imports(arena, "a.ts", src);
        try std.testing.expectEqual(@as(usize, 4), rows.len);
        try std.testing.expectEqualStrings("./d", rows[3].target);
        try std.testing.expectEqualStrings("dynamic", @tagName(rows[3].kind));
        try std.testing.expectEqualStrings("./a", rows[0].target);
        try std.testing.expectEqual(universal.ImportKind.import, rows[0].kind);
        try std.testing.expectEqualStrings("./b", rows[1].target);
        try std.testing.expectEqual(universal.ImportKind.export_from, rows[1].kind);
        try std.testing.expectEqualStrings("./c", rows[2].target);
        try std.testing.expectEqual(universal.ImportKind.require, rows[2].kind);
    }
    // Multi-line ES brace import in fallback language (e.g. .svelte)
    {
        const src =
            \\<script lang="ts">
            \\import {
            \\  alpha,
            \\  beta,
            \\} from "./utils";
            \\import type {
            \\  Gamma,
            \\} from "../types";
            \\</script>
            \\
        ;
        const rows = try universal.fallback_extract_imports(arena, "App.svelte", src);
        try std.testing.expectEqual(@as(usize, 2), rows.len);
        try std.testing.expectEqualStrings("./utils", rows[0].target);
        try std.testing.expectEqualStrings("../types", rows[1].target);
    }

    // Python fallback
    {
        const src = "# import ignored\nimport sys as s\nfrom mypkg.mod import fn_a\n";
        const rows = try universal.fallback_extract_imports(arena, "a.py", src);
        try std.testing.expectEqual(@as(usize, 2), rows.len);
        try std.testing.expectEqualStrings("sys", rows[0].target);
        try std.testing.expectEqualStrings("mypkg.mod", rows[1].target);
    }

    // Rust fallback
    {
        const src = "use std::io;\npub(crate) use crate::net::Tcp;\n";
        const rows = try universal.fallback_extract_imports(arena, "a.rs", src);
        try std.testing.expectEqual(@as(usize, 2), rows.len);
        try std.testing.expectEqualStrings("std::io", rows[0].target);
        try std.testing.expectEqualStrings("crate::net::Tcp", rows[1].target);
    }

    // Go fallback
    {
        const src = "import (\n\t\"os\"\n\tf \"fmt\"\n)\n";
        const rows = try universal.fallback_extract_imports(arena, "a.go", src);
        try std.testing.expectEqual(@as(usize, 2), rows.len);
        try std.testing.expectEqualStrings("os", rows[0].target);
        try std.testing.expectEqualStrings("fmt", rows[1].target);
        try std.testing.expectEqualStrings("f", rows[1].alias);
    }

    // C/C++ fallback
    {
        const src = "#include <stdlib.h>\n#include \"util.hpp\"\n";
        const rows = try universal.fallback_extract_imports(arena, "a.cpp", src);
        try std.testing.expectEqual(@as(usize, 2), rows.len);
        try std.testing.expectEqualStrings("stdlib.h", rows[0].target);
        try std.testing.expectEqualStrings("util.hpp", rows[1].target);
    }
}

test "universal: one reused parser gives the trees of fresh parsers across languages" {
    const Case = struct { builtin: @import("grammars.zig").Builtin, data: []const u8 };
    const cases = [_]Case{
        .{ .builtin = .zig, .data = "pub fn a() void {}\nconst b = 1;\n" },
        .{ .builtin = .python, .data = "def f():\n    return 1\n" },
        .{ .builtin = .zig, .data = "fn c(x: u32) u32 {\n    return x;\n}\n" },
        .{ .builtin = .json, .data = "{\"a\": [1, 2, {\"b\": null}]}" },
        .{ .builtin = .json, .data = "[true, false]" },
    };
    var reused: universal.ReusedParser = .{};
    defer reused.deinit();
    for (cases) |case| {
        const fresh = universal.parse_tree(case.builtin, case.data) orelse return error.NoTree;
        defer ts.ts_tree_delete(fresh);
        const again = reused.parse(case.builtin, case.data, null) orelse return error.NoTree;
        defer ts.ts_tree_delete(again);
        const want = ts.ts_tree_root_node(fresh);
        const got = ts.ts_tree_root_node(again);
        try std.testing.expectEqual(ts.ts_node_end_byte(want), ts.ts_node_end_byte(got));
        try std.testing.expectEqual(ts.ts_node_child_count(want), ts.ts_node_child_count(got));
    }
}

test "universal: grammar-less fallback covers modifiers, spans, enclosing, and text-grep" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Language ids and aliases for grammar-less extensions.
    try std.testing.expectEqualStrings("elixir", universal.language_for_path("lib/app.ex").id);
    try std.testing.expectEqualStrings("haskell", universal.language_for_path("src/Main.hs").id);
    try std.testing.expectEqualStrings("kotlin", universal.language_for_path("src/App.kt").id);
    try std.testing.expectEqualStrings("elixir", universal.fallback_lang_for_name("ex").?);
    try std.testing.expectEqualStrings("clojure", universal.fallback_lang_for_name("cljc").?);
    try std.testing.expectEqualStrings("", universal.language_for_path("notes.txt").id);
    try std.testing.expectEqualStrings("", universal.language_for_path("shader.fs").id);

    // Kotlin: one-line decl before braced nested-generic def, plus top-level call after close.
    const kt_src =
        \\data class Config(val id: Int)
        \\internal suspend fun <T : Comparable<T>> fetchData(id: Int): T {
        \\    val raw = loadRaw(id)
        \\    return decode(raw)
        \\}
        \\topLevelCall(1)
        \\
    ;
    const kt_defs = try universal.fallback_extract_symbols(arena, "src/App.kt", kt_src);
    try std.testing.expectEqual(@as(usize, 2), kt_defs.len);
    try std.testing.expectEqualStrings("Config", kt_defs[0].name);
    try std.testing.expectEqual(@as(u32, 1), kt_defs[0].line);
    try std.testing.expectEqual(@as(u32, 1), kt_defs[0].end_line);
    try std.testing.expectEqualStrings("fetchData", kt_defs[1].name);
    try std.testing.expectEqual(@as(u32, 2), kt_defs[1].line);
    try std.testing.expectEqual(@as(u32, 5), kt_defs[1].end_line);

    const kt_calls = try universal.fallback_extract_calls_filtered(
        arena,
        "src/App.kt",
        kt_src,
        .{ .names = &.{ "loadRaw", "topLevelCall" } },
    );
    try std.testing.expectEqual(@as(usize, 2), kt_calls.len);
    try std.testing.expectEqualStrings("fetchData", kt_calls[0].enclosing);
    try std.testing.expectEqualStrings("", kt_calls[1].enclosing);

    // Elixir with public `def` + `defp` + `defmodule` + `?` suffix (guess_defs must not shadow).
    const ex_src =
        \\defmodule Worker do
        \\  def start(x) do
        \\    valid?(x)
        \\  end
        \\  defp valid?(x) do
        \\    process_item(x)
        \\  end
        \\end
        \\
    ;
    const ex_defs = try universal.fallback_extract_symbols(arena, "lib/worker.ex", ex_src);
    try std.testing.expectEqual(@as(usize, 3), ex_defs.len);
    try std.testing.expectEqualStrings("Worker", ex_defs[0].name);
    try std.testing.expectEqual(@as(u32, 8), ex_defs[0].end_line);
    try std.testing.expectEqualStrings("start", ex_defs[1].name);
    try std.testing.expectEqual(@as(u32, 4), ex_defs[1].end_line);
    try std.testing.expectEqualStrings("valid?", ex_defs[2].name);
    try std.testing.expectEqual(@as(u32, 7), ex_defs[2].end_line);

    const ex_refs = try universal.fallback_extract_refs_filtered(
        arena,
        "lib/worker.ex",
        ex_src,
        .{ .names = &.{"process_item"} },
    );
    try std.testing.expectEqual(@as(usize, 1), ex_refs.len);
    try std.testing.expectEqualStrings("valid?", ex_refs[0].enclosing);

    // Clojure kebab-case identifier and `;` comment skipping.
    const clj_src =
        \\; (defn skipped-fn [x] x)
        \\(defn process-item [x]
        \\  (+ x 1))
        \\
    ;
    const clj_defs = try universal.fallback_extract_symbols(arena, "src/core.clj", clj_src);
    try std.testing.expectEqual(@as(usize, 1), clj_defs.len);
    try std.testing.expectEqualStrings("process-item", clj_defs[0].name);

    // Haskell: `data` type def works; text/grep fallback ranks column-0 over call sites.
    const hs_src =
        \\-- solvePuzzle comment should be skipped
        \\data Result a = Ok a | Err
        \\solvePuzzle x = x + 1
        \\helper y = solvePuzzle(y)
        \\
    ;
    const hs_defs = try universal.fallback_extract_symbols(arena, "src/Main.hs", hs_src);
    try std.testing.expectEqual(@as(usize, 1), hs_defs.len);
    try std.testing.expectEqualStrings("Result", hs_defs[0].name);
    const hs_grep = try universal.fallback_grep_symbols(
        arena,
        "src/Main.hs",
        hs_src,
        .{ .names = &.{"solvePuzzle"} },
    );
    try std.testing.expectEqual(@as(usize, 1), hs_grep.len);
    try std.testing.expectEqual(@as(u32, 3), hs_grep[0].line);
    try std.testing.expectEqualStrings("solvePuzzle", hs_grep[0].name);

    // Definition longer than 80 lines keeps its real end_line instead of collapsing to 1 line.
    var long_buf: std.Io.Writer.Allocating = .init(arena);
    const lw = &long_buf.writer;
    try lw.writeAll("fun longFunc() {\n");
    for (0..90) |_| try lw.writeAll("    step()\n");
    try lw.writeAll("}\n");
    const long_defs = try universal.fallback_extract_symbols(
        arena,
        "src/Long.kt",
        long_buf.written(),
    );
    try std.testing.expectEqual(@as(usize, 1), long_defs.len);
    try std.testing.expectEqual(@as(u32, 1), long_defs[0].line);
    try std.testing.expectEqual(@as(u32, 92), long_defs[0].end_line);
    // B1: Elixir dotted module + tuple head, and Kotlin multi-line header + inline `{}` default.
    const ex_tuple =
        \\defmodule MyApp.Worker do
        \\  def handle_call({:get, k}, _from, state) do
        \\    {:reply, k, state}
        \\  end
        \\end
        \\
    ;
    const ex_tdefs = try universal.fallback_extract_symbols(arena, "lib/t.ex", ex_tuple);
    try std.testing.expectEqual(@as(usize, 2), ex_tdefs.len);
    try std.testing.expectEqualStrings("MyApp.Worker", ex_tdefs[0].name);
    try std.testing.expectEqual(@as(u32, 5), ex_tdefs[0].end_line);
    try std.testing.expectEqualStrings("handle_call", ex_tdefs[1].name);
    try std.testing.expectEqual(@as(u32, 4), ex_tdefs[1].end_line);

    const kt_multi =
        \\class Multi(
        \\    val a: Int,
        \\) {
        \\    fun runCb(cb: () -> Unit = {}) {
        \\        if (!isValid(user)) {
        \\            val n = user?.name
        \\            val f = user!!
        \\            if (user != null) cb()
        \\        }
        \\    }
        \\}
        \\
    ;
    const kt_mdefs = try universal.fallback_extract_symbols(arena, "src/Multi.kt", kt_multi);
    try std.testing.expectEqual(@as(usize, 2), kt_mdefs.len);
    try std.testing.expectEqualStrings("Multi", kt_mdefs[0].name);
    try std.testing.expectEqual(@as(u32, 11), kt_mdefs[0].end_line);
    try std.testing.expectEqualStrings("runCb", kt_mdefs[1].name);
    try std.testing.expectEqual(@as(u32, 10), kt_mdefs[1].end_line);

    // B2: `!isValid(user)` must extract callee `isValid`, never `!isValid`.
    const neg_calls = try universal.fallback_extract_calls_filtered(
        arena,
        "src/Multi.kt",
        kt_multi,
        .{ .names = &.{"isValid"} },
    );
    try std.testing.expectEqual(@as(usize, 1), neg_calls.len);
    try std.testing.expectEqualStrings("isValid", neg_calls[0].callee);
    try std.testing.expectEqualStrings("runCb", neg_calls[0].enclosing);

    // B3: Kotlin `user?.name`, `user!!`, `user != null` must all match name="user".
    const user_refs = try universal.fallback_extract_refs_filtered(
        arena,
        "src/Multi.kt",
        kt_multi,
        .{ .names = &.{"user"} },
    );
    try std.testing.expectEqual(@as(usize, 4), user_refs.len);
}

test "universal: callee_of normalizes fluent chains and pointer-type calls" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const src =
        \\fn render(cx: *elements.Cx(TitleBar)) void {
        \\    const node = div()
        \\        .flex_row()
        \\        .gap(.sm)
        \\        .child(titan.Button.wide("ok"));
        \\    _ = node;
        \\    _ = cx;
        \\}
    ;
    const tree = universal.parse_tree(.zig, src) orelse return error.TestUnexpectedResult;
    defer ts.ts_tree_delete(tree);

    const defs = [_]Finder.Def{.{ .name = "render", .kind = .function, .first = 1, .last = 8 }};
    const calls = try universal.extract_calls(arena, "ui.zig", src, tree, &defs);

    var saw_cx = false;
    var saw_div = false;
    var saw_flex = false;
    var saw_gap = false;
    var saw_child = false;
    var saw_wide = false;
    for (calls) |c| {
        try std.testing.expect(std.mem.findAny(u8, c.callee, "(\r\n") == null);
        try std.testing.expect(!std.mem.startsWith(u8, c.callee, "*"));
        if (std.mem.eql(u8, c.callee, "elements.Cx")) saw_cx = true;
        if (std.mem.eql(u8, c.callee, "div")) saw_div = true;
        if (std.mem.eql(u8, c.callee, ".flex_row")) saw_flex = true;
        if (std.mem.eql(u8, c.callee, ".gap")) saw_gap = true;
        if (std.mem.eql(u8, c.callee, ".child")) saw_child = true;
        if (std.mem.eql(u8, c.callee, "titan.Button.wide")) saw_wide = true;
    }
    try std.testing.expect(saw_cx);
    try std.testing.expect(saw_div);
    try std.testing.expect(saw_flex);
    try std.testing.expect(saw_gap);
    try std.testing.expect(saw_child);
    try std.testing.expect(saw_wide);
}

test "universal: classify_ref marks only binding identifier as definition on alias lines" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const src =
        \\const SettingsRow = titan.components.SettingsRow;
        \\const Maker = ns.Maker();
    ;
    const tree = universal.parse_tree(.zig, src) orelse return error.TestUnexpectedResult;
    defer ts.ts_tree_delete(tree);

    const defs = [_]Finder.Def{
        .{ .name = "SettingsRow", .kind = .constant, .first = 1, .last = 1 },
        .{ .name = "Maker", .kind = .constant, .first = 2, .last = 2 },
    };
    const refs = try universal.extract_refs(arena, "alias.zig", src, tree, &defs);

    var sr_defs: usize = 0;
    var sr_uses: usize = 0;
    var mk_defs: usize = 0;
    var mk_calls: usize = 0;
    for (refs) |r| {
        if (std.mem.eql(u8, r.name, "SettingsRow")) {
            if (r.kind == .definition) sr_defs += 1;
            if (r.kind == .use) sr_uses += 1;
        }
        if (std.mem.eql(u8, r.name, "Maker")) {
            if (r.kind == .definition) mk_defs += 1;
            if (r.kind == .call) mk_calls += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), sr_defs);
    try std.testing.expectEqual(@as(usize, 1), sr_uses);
    try std.testing.expectEqual(@as(usize, 1), mk_defs);
    try std.testing.expectEqual(@as(usize, 1), mk_calls);
}

test "universal: classify_ref keeps C++ out-of-line qualified method definitions" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const src =
        \\void Foo::bar() {
        \\    bar();
        \\}
        \\void ns::Foo::baz() {
        \\    baz();
        \\}
    ;
    const tree = universal.parse_tree(.cpp, src) orelse return error.TestUnexpectedResult;
    defer ts.ts_tree_delete(tree);

    const defs = [_]Finder.Def{
        .{ .name = "bar", .kind = .method, .first = 1, .last = 3 },
        .{ .name = "baz", .kind = .method, .first = 4, .last = 6 },
    };
    const refs = try universal.extract_refs(arena, "foo.cpp", src, tree, &defs);

    var bar_defs: usize = 0;
    var bar_calls: usize = 0;
    var baz_defs: usize = 0;
    var baz_calls: usize = 0;
    var scope_defs: usize = 0;
    for (refs) |r| {
        if (std.mem.eql(u8, r.name, "bar")) {
            if (r.kind == .definition) bar_defs += 1;
            if (r.kind == .call) bar_calls += 1;
        } else if (std.mem.eql(u8, r.name, "baz")) {
            if (r.kind == .definition) baz_defs += 1;
            if (r.kind == .call) baz_calls += 1;
        } else if (std.mem.eql(u8, r.name, "ns") or std.mem.eql(u8, r.name, "Foo")) {
            if (r.kind == .definition) scope_defs += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), bar_defs);
    try std.testing.expectEqual(@as(usize, 1), bar_calls);
    try std.testing.expectEqual(@as(usize, 1), baz_defs);
    try std.testing.expectEqual(@as(usize, 1), baz_calls);
    try std.testing.expectEqual(@as(usize, 0), scope_defs);
}

test "universal: extract_calls strips unary operators and keywords from callee" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const src =
        \\pub fn check_all(v: anytype) !bool {
        \\    if (!value.truthy(v)) return false;
        \\    const ok = !std.mem.eql(u8, "a", "b");
        \\    const x = try foo.bar(v);
        \\    const p = &baz();
        \\    _ = comptime make();
        \\    return ok and x and p != null;
        \\}
    ;
    const tree = universal.parse_tree(.zig, src) orelse return error.TestUnexpectedResult;
    defer ts.ts_tree_delete(tree);

    const defs = [_]Finder.Def{
        .{ .name = "check_all", .kind = .function, .first = 1, .last = 8 },
    };
    const calls = try universal.extract_calls(arena, "src/check.zig", src, tree, &defs);
    var saw_truthy = false;
    var saw_eql = false;
    var saw_bar = false;
    var saw_baz = false;
    var saw_make = false;
    for (calls) |c| {
        try std.testing.expect(!std.mem.startsWith(u8, c.callee, "!"));
        try std.testing.expect(!std.mem.startsWith(u8, c.callee, "&"));
        try std.testing.expect(!std.mem.startsWith(u8, c.callee, "try "));
        if (std.mem.eql(u8, c.callee, "value.truthy")) saw_truthy = true;
        if (std.mem.eql(u8, c.callee, "std.mem.eql")) saw_eql = true;
        if (std.mem.eql(u8, c.callee, "foo.bar")) saw_bar = true;
        if (std.mem.eql(u8, c.callee, "baz")) saw_baz = true;
        if (std.mem.eql(u8, c.callee, "make")) saw_make = true;
    }
    try std.testing.expect(saw_truthy);
    try std.testing.expect(saw_eql);
    try std.testing.expect(saw_bar);
    try std.testing.expect(saw_baz);
    try std.testing.expect(saw_make);
}

test "universal: extract_calls preserves keyword-named identifiers and member receivers" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const go_src =
        \\package p
        \\func f() {
        \\    try_foo()
        \\    try()
        \\    try.run()
        \\    catch.handle()
        \\    await.poll()
        \\    comptime.eval()
        \\}
    ;
    const tree = universal.parse_tree(.go, go_src) orelse
        return error.TestUnexpectedResult;
    defer ts.ts_tree_delete(tree);

    const defs = [_]Finder.Def{
        .{ .name = "f", .kind = .function, .first = 2, .last = 9 },
    };
    const calls = try universal.extract_calls(arena, "src/f.go", go_src, tree, &defs);
    var saw_try_foo = false;
    var saw_try_bare = false;
    var saw_try_run = false;
    var saw_catch_handle = false;
    var saw_await_poll = false;
    var saw_comptime_eval = false;
    for (calls) |c| {
        try std.testing.expect(!std.mem.startsWith(u8, c.callee, "."));
        if (std.mem.eql(u8, c.callee, "try_foo")) saw_try_foo = true;
        if (std.mem.eql(u8, c.callee, "try")) saw_try_bare = true;
        if (std.mem.eql(u8, c.callee, "try.run")) saw_try_run = true;
        if (std.mem.eql(u8, c.callee, "catch.handle")) saw_catch_handle = true;
        if (std.mem.eql(u8, c.callee, "await.poll")) saw_await_poll = true;
        if (std.mem.eql(u8, c.callee, "comptime.eval")) saw_comptime_eval = true;
    }
    try std.testing.expect(saw_try_foo);
    try std.testing.expect(saw_try_bare);
    try std.testing.expect(saw_try_run);
    try std.testing.expect(saw_catch_handle);
    try std.testing.expect(saw_await_poll);
    try std.testing.expect(saw_comptime_eval);
}

test "universal: extract_imports populates alias across Rust, Python, TS/JS, Go, and PHP" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Rust
    {
        const src =
            "use crate::kit::pack as p;\nuse crate::kit::other;\nuse crate::kit::{a as b};\n";
        const rows = try universal.extract_imports_with_fallback(arena, "src/main.rs", src, null);
        try std.testing.expectEqual(@as(usize, 3), rows.len);
        try std.testing.expectEqualStrings("crate::kit::pack", rows[0].target);
        try std.testing.expectEqualStrings("p", rows[0].alias);
        try std.testing.expectEqualStrings("crate::kit::other", rows[1].target);
        try std.testing.expectEqualStrings("", rows[1].alias);
        try std.testing.expectEqualStrings("", rows[2].alias);
    }

    // Python
    {
        const src = "import pkg.util as u\nfrom pkg.mod import fn_a as fa\n";
        const rows = try universal.extract_imports_with_fallback(arena, "app.py", src, null);
        try std.testing.expectEqual(@as(usize, 2), rows.len);
        try std.testing.expectEqualStrings("pkg.util", rows[0].target);
        try std.testing.expectEqualStrings("u", rows[0].alias);
        try std.testing.expectEqualStrings("pkg.mod", rows[1].target);
        try std.testing.expectEqualStrings("", rows[1].alias);
    }

    // TS/JS
    {
        const src =
            \\import * as kit from "./kit";
            \\import { alpha as beta } from "./alpha";
            \\export * as ns from "./ns";
            \\
        ;
        const rows = try universal.extract_imports_with_fallback(arena, "app.ts", src, null);
        try std.testing.expectEqual(@as(usize, 3), rows.len);
        try std.testing.expectEqualStrings("./kit", rows[0].target);
        try std.testing.expectEqualStrings("kit", rows[0].alias);
        try std.testing.expectEqualStrings("./alpha", rows[1].target);
        try std.testing.expectEqualStrings("", rows[1].alias);
        try std.testing.expectEqualStrings("./ns", rows[2].target);
        try std.testing.expectEqualStrings("ns", rows[2].alias);
    }

    // Go
    {
        const src = "package main\nimport k \"example.com/app/kit\"\n";
        const rows = try universal.extract_imports_with_fallback(arena, "main.go", src, null);
        try std.testing.expectEqual(@as(usize, 1), rows.len);
        try std.testing.expectEqualStrings("example.com/app/kit", rows[0].target);
        try std.testing.expectEqualStrings("k", rows[0].alias);
    }

    // PHP
    {
        const src = "<?php\nuse App\\Http\\Controller as Ctrl;\nuse App\\Http\\{A, B};\n";
        const rows = try universal.extract_imports_with_fallback(arena, "index.php", src, null);
        try std.testing.expectEqual(@as(usize, 2), rows.len);
        try std.testing.expectEqualStrings("App\\Http\\Controller", rows[0].target);
        try std.testing.expectEqualStrings("Ctrl", rows[0].alias);
        try std.testing.expect(std.mem.find(u8, rows[1].target, "App\\Http") != null);
        try std.testing.expectEqualStrings("", rows[1].alias);
    }
}
fn test_defs_of(arena: std.mem.Allocator, path: []const u8, src: []const u8) ![]const Finder.Def {
    var tf: TreeFinder = .{ .io = std.testing.io };
    defer tf.deinit();
    return (try tf.finder().defs(arena, path, src)) orelse &.{};
}

test "universal: enclosing_type on calls and refs for struct/impl/receiver methods and top-level" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Zig struct method + top-level function
    {
        const src =
            \\const Frame = struct {
            \\    pub fn draw(self: *Frame) void {
            \\        render(self);
            \\    }
            \\};
            \\pub fn helper() void {
            \\    render(null);
            \\}
            \\
        ;
        const tree = universal.parse_tree(.zig, src) orelse return error.TestUnexpectedResult;
        defer ts.ts_tree_delete(tree);
        const defs = try test_defs_of(arena, "src/frame.zig", src);
        const calls = try universal.extract_calls(arena, "src/frame.zig", src, tree, defs);
        try std.testing.expectEqual(@as(usize, 2), calls.len);
        try std.testing.expectEqualStrings("draw", calls[0].enclosing);
        try std.testing.expectEqualStrings("Frame", calls[0].enclosing_type);
        try std.testing.expectEqualStrings("helper", calls[1].enclosing);
        try std.testing.expectEqualStrings("", calls[1].enclosing_type);

        const refs = try universal.extract_refs(arena, "src/frame.zig", src, tree, defs);
        var found_draw = false;
        var found_helper = false;
        for (refs) |r| {
            if (std.mem.eql(u8, r.name, "render") and std.mem.eql(u8, r.enclosing, "draw")) {
                try std.testing.expectEqualStrings("Frame", r.enclosing_type);
                found_draw = true;
            }
            if (std.mem.eql(u8, r.name, "render") and std.mem.eql(u8, r.enclosing, "helper")) {
                try std.testing.expectEqualStrings("", r.enclosing_type);
                found_helper = true;
            }
        }
        try std.testing.expect(found_draw and found_helper);
    }

    // Go receiver method (struct does not lexically span the method)
    {
        const src =
            \\package main
            \\type Box struct{}
            \\func (b *Box) Size() int {
            \\    return calc()
            \\}
            \\
        ;
        const tree = universal.parse_tree(.go, src) orelse return error.TestUnexpectedResult;
        defer ts.ts_tree_delete(tree);
        const defs = try test_defs_of(arena, "box.go", src);
        const calls = try universal.extract_calls(arena, "box.go", src, tree, defs);
        try std.testing.expectEqual(@as(usize, 1), calls.len);
        try std.testing.expectEqualStrings("Size", calls[0].enclosing);
        try std.testing.expectEqualStrings("Box", calls[0].enclosing_type);
    }
}

test "universal: D9/D53 strips import keywords and semicolons for Java, PHP, and C#" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const java_rows = try universal.extract_imports_with_fallback(
        arena,
        "App.java",
        "import java.util.List;\nimport static java.lang.Math.max;\n",
        null,
    );
    try std.testing.expectEqual(@as(usize, 2), java_rows.len);
    try std.testing.expectEqualStrings("java.util.List", java_rows[0].target);
    try std.testing.expectEqualStrings("java.lang.Math.max", java_rows[1].target);

    const php_rows = try universal.extract_imports_with_fallback(
        arena,
        "app.php",
        "<?php\nuse App\\Models\\User;\n",
        null,
    );
    try std.testing.expectEqual(@as(usize, 1), php_rows.len);
    try std.testing.expectEqualStrings("App\\Models\\User", php_rows[0].target);

    const cs_rows = try universal.extract_imports_with_fallback(
        arena,
        "App.cs",
        "using System.Collections.Generic;\nusing static System.Math;\n",
        null,
    );
    try std.testing.expectEqual(@as(usize, 2), cs_rows.len);
    try std.testing.expectEqualStrings("System.Collections.Generic", cs_rows[0].target);
    try std.testing.expectEqualStrings("System.Math", cs_rows[1].target);
}

test "universal: D10/D52 preserves receiver on PHP, Java, Odin, and Ruby calls" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // PHP member and scoped calls
    {
        const src = "<?php\nfunction f($u) { $u->save(); Auth::check(); }\n";
        const tree = universal.parse_tree(.php, src) orelse return error.TestUnexpectedResult;
        defer ts.ts_tree_delete(tree);
        const calls = try universal.extract_calls(arena, "a.php", src, tree, &.{});
        try std.testing.expectEqual(@as(usize, 2), calls.len);
        const p0 = universal.split_callee_parts(calls[0].callee);
        try std.testing.expectEqualStrings("$u", p0.receiver);
        try std.testing.expectEqualStrings("save", p0.leaf);
        const p1 = universal.split_callee_parts(calls[1].callee);
        try std.testing.expectEqualStrings("Auth", p1.receiver);
        try std.testing.expectEqualStrings("check", p1.leaf);
    }

    // Java method invocation
    {
        const src = "class A { void f() { svc.run(); } }\n";
        const tree = universal.parse_tree(.java, src) orelse return error.TestUnexpectedResult;
        defer ts.ts_tree_delete(tree);
        const calls = try universal.extract_calls(arena, "A.java", src, tree, &.{});
        try std.testing.expectEqual(@as(usize, 1), calls.len);
        const p0 = universal.split_callee_parts(calls[0].callee);
        try std.testing.expectEqualStrings("svc", p0.receiver);
        try std.testing.expectEqualStrings("run", p0.leaf);
    }

    // Member-wrapped scoped call
    {
        const src = "package main\nmain :: proc() { fmt.println(1) }\n";
        const tree = universal.parse_tree(.odin, src) orelse return error.TestUnexpectedResult;
        defer ts.ts_tree_delete(tree);
        const calls = try universal.extract_calls(arena, "main.odin", src, tree, &.{});
        try std.testing.expectEqual(@as(usize, 1), calls.len);
        const p0 = universal.split_callee_parts(calls[0].callee);
        try std.testing.expectEqualStrings("fmt", p0.receiver);
        try std.testing.expectEqualStrings("println", p0.leaf);
    }

    // Ruby receiver call
    {
        const src = "def f\n  client.fetch(1)\nend\n";
        const tree = universal.parse_tree(.ruby, src) orelse return error.TestUnexpectedResult;
        defer ts.ts_tree_delete(tree);
        const calls = try universal.extract_calls(arena, "a.rb", src, tree, &.{});
        try std.testing.expectEqual(@as(usize, 1), calls.len);
        const p0 = universal.split_callee_parts(calls[0].callee);
        try std.testing.expectEqualStrings("client", p0.receiver);
        try std.testing.expectEqualStrings("fetch", p0.leaf);
    }
}

test "universal: D15 multi-call lines keep all nested, sibling, and chained calls" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const odin_src =
        \\package main
        \\main :: proc() {
        \\    fmt.println(get_a(), get_b())
        \\    x := f(1) + g(2)
        \\    a, b, ok := multi_ret(1, 2)
        \\    make().finish()
        \\}
        \\
    ;
    const tree = universal.parse_tree(.odin, odin_src) orelse return error.TestUnexpectedResult;
    defer ts.ts_tree_delete(tree);
    const calls = try universal.extract_calls(arena, "main.odin", odin_src, tree, &.{});
    try std.testing.expectEqual(@as(usize, 8), calls.len);
    try std.testing.expectEqualStrings("fmt.println", calls[0].callee);
    try std.testing.expectEqualStrings("get_a", calls[1].callee);
    try std.testing.expectEqualStrings("get_b", calls[2].callee);
    try std.testing.expectEqualStrings("f", calls[3].callee);
    try std.testing.expectEqualStrings("g", calls[4].callee);
    try std.testing.expectEqualStrings("multi_ret", calls[5].callee);
    try std.testing.expectEqualStrings("make", calls[6].callee);
    try std.testing.expectEqualStrings(".finish", calls[7].callee);
}

test "universal: D17 extracts Odin imports and PHP/Bash refs" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Import declarations with optional alias
    const odin_imp = try universal.extract_imports_with_fallback(
        arena,
        "main.odin",
        "package main\nimport \"core:fmt\"\nimport s \"core:strings\"\n",
        null,
    );
    try std.testing.expectEqual(@as(usize, 2), odin_imp.len);
    try std.testing.expectEqualStrings("core:fmt", odin_imp[0].target);
    try std.testing.expectEqualStrings("", odin_imp[0].alias);
    try std.testing.expectEqualStrings("core:strings", odin_imp[1].target);
    try std.testing.expectEqualStrings("s", odin_imp[1].alias);

    // PHP refs
    {
        const php_src = "<?php\nfunction greet($name) { return helper($name); }\n";
        const tree = universal.parse_tree(.php, php_src) orelse return error.TestUnexpectedResult;
        defer ts.ts_tree_delete(tree);
        const refs = try universal.extract_refs(arena, "a.php", php_src, tree, &.{});
        try std.testing.expect(refs.len > 0);
        var saw_helper = false;
        for (refs) |r| {
            if (std.mem.eql(u8, r.name, "helper")) saw_helper = true;
        }
        try std.testing.expect(saw_helper);
    }

    // Bash refs
    {
        const sh_src = "FOO=1\necho $FOO\n";
        const tree = universal.parse_tree(.bash, sh_src) orelse return error.TestUnexpectedResult;
        defer ts.ts_tree_delete(tree);
        const refs = try universal.extract_refs(arena, "run.sh", sh_src, tree, &.{});
        try std.testing.expect(refs.len > 0);
        var saw_foo = false;
        for (refs) |r| {
            if (std.mem.eql(u8, r.name, "FOO")) saw_foo = true;
        }
        try std.testing.expect(saw_foo);
    }
}

test "universal: D39 classifies Odin declarations as definition and keeps return/rhs types as use" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Declared names are .definition; return type (`-> Point`) and RHS (`ALIAS :: MAX`) stay .use.
    {
        const src =
            \\package main
            \\Point :: struct { x: int }
            \\MAX :: 10
            \\ALIAS :: MAX
            \\make_point :: proc() -> Point {
            \\    return Point{x = ALIAS}
            \\}
            \\
        ;
        const tree = universal.parse_tree(.odin, src) orelse return error.TestUnexpectedResult;
        defer ts.ts_tree_delete(tree);
        const defs = try test_defs_of(arena, "point.odin", src);
        const refs = try universal.extract_refs(arena, "point.odin", src, tree, defs);
        var saw_point_def = false;
        var saw_max_def = false;
        var saw_alias_def = false;
        var saw_max_rhs_use = false;
        var saw_proc_def = false;
        var saw_return_type_use = false;
        for (refs) |r| {
            if (std.mem.eql(u8, r.name, "Point") and r.line == 2) {
                try std.testing.expectEqual(universal.RefKind.definition, r.kind);
                saw_point_def = true;
            }
            if (std.mem.eql(u8, r.name, "MAX") and r.line == 3) {
                try std.testing.expectEqual(universal.RefKind.definition, r.kind);
                saw_max_def = true;
            }
            if (std.mem.eql(u8, r.name, "ALIAS") and r.line == 4) {
                try std.testing.expectEqual(universal.RefKind.definition, r.kind);
                saw_alias_def = true;
            }
            if (std.mem.eql(u8, r.name, "MAX") and r.line == 4) {
                try std.testing.expectEqual(universal.RefKind.use, r.kind);
                saw_max_rhs_use = true;
            }
            if (std.mem.eql(u8, r.name, "make_point") and r.line == 5) {
                try std.testing.expectEqual(universal.RefKind.definition, r.kind);
                saw_proc_def = true;
            }
            if (std.mem.eql(u8, r.name, "Point") and r.line == 5) {
                try std.testing.expectEqual(universal.RefKind.use, r.kind);
                saw_return_type_use = true;
            }
        }
        try std.testing.expect(saw_point_def and saw_max_def and saw_alias_def);
        try std.testing.expect(saw_max_rhs_use and saw_proc_def and saw_return_type_use);
    }

    // C++: return type on function_definition stays .use while function name is .definition.
    {
        const cpp_src =
            \\struct Widget {};
            \\Widget build() { return Widget{}; }
            \\
        ;
        const tree = universal.parse_tree(.cpp, cpp_src) orelse return error.TestUnexpectedResult;
        defer ts.ts_tree_delete(tree);
        const defs = try test_defs_of(arena, "w.cpp", cpp_src);
        const refs = try universal.extract_refs(arena, "w.cpp", cpp_src, tree, defs);
        var saw_ret_use = false;
        var saw_build_def = false;
        for (refs) |r| {
            if (std.mem.eql(u8, r.name, "Widget") and r.line == 2) {
                try std.testing.expectEqual(universal.RefKind.use, r.kind);
                saw_ret_use = true;
            }
            if (std.mem.eql(u8, r.name, "build") and r.line == 2) {
                try std.testing.expectEqual(universal.RefKind.definition, r.kind);
                saw_build_def = true;
            }
        }
        try std.testing.expect(saw_ret_use and saw_build_def);
    }
}

test "universal: runtime ImportConfig overrides import rule and prefilter" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Default embedded config: bash has refs config but no import rule.
    try std.testing.expect(!universal.has_import_rule(.bash, null));
    try std.testing.expect(!universal.has_possible_imports(.bash, "source \"lib.sh\"\n", null));

    // Runtime override adds import_nodes + prefilter_tokens for bash.
    var cfg = try import_config.ImportConfig.load_default(arena);
    try cfg.rules.put(arena, "bash", .{
        .lang = "bash",
        .import_nodes = &.{"command"},
        .prefilter_tokens = &.{"source"},
    });
    try std.testing.expect(universal.has_import_rule(.bash, &cfg));
    try std.testing.expect(universal.has_possible_imports(.bash, "source \"lib.sh\"\n", &cfg));
    try std.testing.expect(!universal.has_possible_imports(.bash, "echo hi\n", &cfg));

    // Runtime override on an existing language prefilter_tokens is respected.
    const lang_id = @tagName(grammars.Builtin.odin);
    try cfg.rules.put(arena, lang_id, .{
        .lang = lang_id,
        .import_nodes = &.{"import_declaration"},
        .prefilter_tokens = &.{"custom_tok"},
    });
    try std.testing.expect(!universal.has_possible_imports(.odin, "import \"core:fmt\"\n", &cfg));
    try std.testing.expect(universal.has_possible_imports(.odin, "custom_tok\n", &cfg));
}

test "universal: generic AST alias expansion resolves Lua, Python, JS/TS, Go, and Zig aliases" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Lua: chained and direct local aliases.
    {
        const src =
            \\local api = vim.api
            \\local hl = vim.api.nvim_set_hl
            \\api.nvim_buf_set_lines(0, 0, -1)
            \\hl(0, "Normal", {})
            \\
        ;
        const tree = universal.parse_tree(.lua, src) orelse return error.TestUnexpectedResult;
        defer ts.ts_tree_delete(tree);
        const calls = try universal.extract_calls_filtered(arena, "init.lua", src, tree, &.{}, .{});
        var saw_buf = false;
        var saw_hl = false;
        for (calls) |c| {
            if (std.mem.eql(u8, c.resolved_callee, "vim.api.nvim_buf_set_lines")) saw_buf = true;
            if (std.mem.eql(u8, c.resolved_callee, "vim.api.nvim_set_hl")) saw_hl = true;
        }
        try std.testing.expect(saw_buf and saw_hl);
    }

    // Python: plain assignment alias.
    {
        const src =
            \\api = mod.api
            \\api.run()
            \\
        ;
        const tree = universal.parse_tree(.python, src) orelse return error.TestUnexpectedResult;
        defer ts.ts_tree_delete(tree);
        const calls = try universal.extract_calls_filtered(arena, "app.py", src, tree, &.{}, .{});
        try std.testing.expectEqual(@as(usize, 1), calls.len);
        try std.testing.expectEqualStrings("mod.api.run", calls[0].resolved_callee);
    }

    // JS/TS: const and let aliases.
    {
        const src =
            \\const fn = mod.fn;
            \\let f2 = api.run;
            \\fn();
            \\f2();
            \\
        ;
        const tree = universal.parse_tree(.typescript, src) orelse
            return error.TestUnexpectedResult;
        defer ts.ts_tree_delete(tree);
        const calls = try universal.extract_calls_filtered(arena, "app.ts", src, tree, &.{}, .{});
        try std.testing.expectEqual(@as(usize, 2), calls.len);
        try std.testing.expectEqualStrings("mod.fn", calls[0].resolved_callee);
        try std.testing.expectEqualStrings("api.run", calls[1].resolved_callee);
    }

    // Go: short variable declaration alias.
    {
        const src =
            \\package main
            \\func main() {
            \\    fn := mod.Run
            \\    fn()
            \\}
            \\
        ;
        const tree = universal.parse_tree(.go, src) orelse return error.TestUnexpectedResult;
        defer ts.ts_tree_delete(tree);
        const calls = try universal.extract_calls_filtered(arena, "main.go", src, tree, &.{}, .{});
        try std.testing.expectEqual(@as(usize, 1), calls.len);
        try std.testing.expectEqualStrings("mod.Run", calls[0].resolved_callee);
    }

    // Zig: @import alias with resolved_path.
    {
        const src =
            \\const m = @import("m.zig");
            \\pub fn run() void {
            \\    m.work();
            \\}
            \\
        ;
        const tree = universal.parse_tree(.zig, src) orelse return error.TestUnexpectedResult;
        defer ts.ts_tree_delete(tree);
        const calls = try universal.extract_calls_filtered(
            arena,
            "kit/app.zig",
            src,
            tree,
            &.{},
            .{},
        );
        var saw_work = false;
        for (calls) |c| {
            if (std.mem.eql(u8, c.callee, "m.work")) {
                try std.testing.expectEqualStrings("kit/m.work", c.resolved_callee);
                try std.testing.expectEqualStrings("kit/m.zig", c.resolved_path);
                saw_work = true;
            }
        }
        try std.testing.expect(saw_work);
    }
}
test "universal: destructuring and range clauses are not recorded as whole-rhs aliases" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // JS/TS object and array destructuring must keep bare callee names.
    {
        const src =
            \\const { readFile } = require("fs");
            \\const { helper } = require("./lib/util");
            \\const [first] = mod.items;
            \\readFile(p);
            \\helper();
            \\first();
            \\
        ;
        const tree = universal.parse_tree(.typescript, src) orelse
            return error.TestUnexpectedResult;
        defer ts.ts_tree_delete(tree);
        const calls = try universal.extract_calls_filtered(arena, "app.ts", src, tree, &.{}, .{});
        var saw_read = false;
        var saw_helper = false;
        var saw_first = false;
        for (calls) |c| {
            if (std.mem.eql(u8, c.callee, "readFile")) {
                try std.testing.expectEqualStrings("readFile", c.resolved_callee);
                try std.testing.expectEqualStrings("", c.resolved_path);
                saw_read = true;
            } else if (std.mem.eql(u8, c.callee, "helper")) {
                try std.testing.expectEqualStrings("helper", c.resolved_callee);
                try std.testing.expectEqualStrings("", c.resolved_path);
                saw_helper = true;
            } else if (std.mem.eql(u8, c.callee, "first")) {
                try std.testing.expectEqualStrings("first", c.resolved_callee);
                saw_first = true;
            }
        }
        try std.testing.expect(saw_read and saw_helper and saw_first);
    }

    // Go `for v := range a.b` must not alias `v` to `a.b`.
    {
        const src =
            \\package main
            \\func main() {
            \\    for v := range a.b {
            \\        v()
            \\    }
            \\}
            \\
        ;
        const tree = universal.parse_tree(.go, src) orelse return error.TestUnexpectedResult;
        defer ts.ts_tree_delete(tree);
        const calls = try universal.extract_calls_filtered(arena, "main.go", src, tree, &.{}, .{});
        try std.testing.expectEqual(@as(usize, 1), calls.len);
        try std.testing.expectEqualStrings("v", calls[0].resolved_callee);
    }

    // Self-referential and mutually cyclic assignments must not corrupt resolved_callee.
    {
        const src =
            \\def walk(cur, a, b):
            \\    cur = cur.next
            \\    cur.visit()
            \\    a = b.x
            \\    b = a.y
            \\    a.go()
            \\
        ;
        const tree = universal.parse_tree(.python, src) orelse return error.TestUnexpectedResult;
        defer ts.ts_tree_delete(tree);
        const calls = try universal.extract_calls_filtered(arena, "walk.py", src, tree, &.{}, .{});
        var saw_visit = false;
        var saw_go = false;
        for (calls) |c| {
            if (std.mem.eql(u8, c.callee, "cur.visit")) {
                try std.testing.expectEqualStrings("cur.visit", c.resolved_callee);
                saw_visit = true;
            } else if (std.mem.eql(u8, c.callee, "a.go")) {
                try std.testing.expectEqualStrings("a.go", c.resolved_callee);
                saw_go = true;
            }
        }
        try std.testing.expect(saw_visit and saw_go);
    }
}

test "universal: extract_calls_with_config applies runtime alias_rules override" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var cfg = try import_config.ImportConfig.load_default(arena);
    cfg.alias_rules.import_calls = &.{"load_mod"};
    const src =
        \\local util = load_mod("kit/util")
        \\util.run()
        \\
    ;
    const tree = universal.parse_tree(.lua, src) orelse return error.TestUnexpectedResult;
    defer ts.ts_tree_delete(tree);
    const calls = try universal.extract_calls_with_config(
        arena,
        "app.lua",
        src,
        tree,
        &.{},
        .{},
        &cfg,
    );
    var saw_run = false;
    for (calls.rows) |c| {
        if (std.mem.eql(u8, c.callee, "util.run")) {
            try std.testing.expectEqualStrings("kit/util.run", c.resolved_callee);
            try std.testing.expectEqualStrings("kit/util", c.resolved_path);
            saw_run = true;
        }
    }
    try std.testing.expect(saw_run);
}
test "universal: NameFilter extra_name_set and AST ref member qualifiers" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. NameFilter checks base name_set + small per-file extra_name_set without copying.
    var base: std.hash_map.String(void) = .empty;
    try base.put(arena, "Context", {});
    var extra: std.hash_map.String(void) = .empty;
    try extra.put(arena, "local_alias", {});
    const filter: universal.NameFilter = .{
        .names = &.{""},
        .name_set = &base,
        .extra_name_set = &extra,
    };
    try std.testing.expect(filter.matches("Context"));
    try std.testing.expect(filter.matches("local_alias"));
    try std.testing.expect(!filter.matches("unrelated"));

    // 2. Rust return type `-> Context` is bare; `kit::Context` is qualified; comment `.` ignored.
    {
        const src =
            \\use crate::kit::{Context, send};
            \\// Trailing period in comment.
            \\pub fn make() -> Context {
            \\    send(1);
            \\    let _ = kit::Context;
            \\    let _ = obj.inner.Context;
            \\    let _ = get_obj().Context;
            \\}
            \\
        ;
        const tree = universal.parse_tree(.rust, src) orelse return error.TestUnexpectedResult;
        defer ts.ts_tree_delete(tree);
        const res = try universal.extract_refs_filtered_status_with_config(
            arena,
            "app.rs",
            src,
            tree,
            &.{},
            .{},
            null,
        );
        var saw_return_ctx = false;
        var saw_comment_send = false;
        var saw_scoped_ctx = false;
        var saw_nested_ctx = false;
        var saw_call_ctx = false;
        for (res.rows) |r| {
            if (r.line == 3 and std.mem.eql(u8, r.name, "Context")) {
                try std.testing.expect(!r.is_member);
                try std.testing.expectEqualStrings("", r.qualifier);
                saw_return_ctx = true;
            } else if (r.line == 4 and std.mem.eql(u8, r.name, "send")) {
                try std.testing.expect(!r.is_member);
                try std.testing.expectEqualStrings("", r.qualifier);
                saw_comment_send = true;
            } else if (r.line == 5 and std.mem.eql(u8, r.name, "Context")) {
                try std.testing.expect(r.is_member);
                try std.testing.expectEqualStrings("kit", r.qualifier);
                saw_scoped_ctx = true;
            } else if (r.line == 6 and std.mem.eql(u8, r.name, "Context")) {
                try std.testing.expect(r.is_member);
                try std.testing.expectEqualStrings("obj.inner", r.qualifier);
                saw_nested_ctx = true;
            } else if (r.line == 7 and std.mem.eql(u8, r.name, "Context")) {
                try std.testing.expect(r.is_member);
                try std.testing.expectEqualStrings("", r.qualifier);
                saw_call_ctx = true;
            }
        }
        try std.testing.expect(
            saw_return_ctx and saw_comment_send and saw_scoped_ctx and
                saw_nested_ctx and saw_call_ctx,
        );
    }

    // 3. Python return annotation `-> Context:` is bare and comment `.` does not qualify `send`.
    {
        const src =
            \\from kit import Context, send
            \\# Call helper.
            \\def make() -> Context:
            \\    send(1)
            \\
        ;
        const tree = universal.parse_tree(.python, src) orelse return error.TestUnexpectedResult;
        defer ts.ts_tree_delete(tree);
        const res = try universal.extract_refs_filtered_status_with_config(
            arena,
            "app.py",
            src,
            tree,
            &.{},
            .{},
            null,
        );
        var saw_return_ctx = false;
        var saw_comment_send = false;
        for (res.rows) |r| {
            if (r.line == 3 and std.mem.eql(u8, r.name, "Context")) {
                try std.testing.expect(!r.is_member);
                try std.testing.expectEqualStrings("", r.qualifier);
                saw_return_ctx = true;
            } else if (r.line == 4 and std.mem.eql(u8, r.name, "send")) {
                try std.testing.expect(!r.is_member);
                try std.testing.expectEqualStrings("", r.qualifier);
                saw_comment_send = true;
            }
        }
        try std.testing.expect(saw_return_ctx and saw_comment_send);
    }
}
test "universal: walk_into_facts + extract_calls_with_aliases matches baseline" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const src =
        \\const kit = @import("kit.zig");
        \\const ui = kit;
        \\const draw_alias = ui.draw;
        \\pub fn run() void {
        \\    const draw_alias = kit.draw_inner;
        \\    draw_alias(); ui.open(); kit.close();
        \\}
        \\
    ;
    const tree = universal.parse_tree(.zig, src) orelse return error.TestUnexpectedResult;
    defer ts.ts_tree_delete(tree);

    const base_facts = try universal.extract_into_facts(
        arena,
        "app.zig",
        src,
        tree,
        .zig,
        &.{},
        null,
    );
    const base_calls = try universal.extract_calls_with_config(
        arena,
        "app.zig",
        src,
        tree,
        &.{},
        .{},
        null,
    );

    const walk = try universal.walk_into_facts(arena, "app.zig", src, tree, .zig, null);
    const reused_calls = try universal.extract_calls_with_aliases(
        arena,
        "app.zig",
        src,
        tree,
        &.{},
        .{},
        &walk.aliases,
    );
    const fused_facts = try universal.finish_into_facts(arena, src, &walk, &.{});

    try std.testing.expectEqual(base_facts.imports.len, fused_facts.imports.len);
    try std.testing.expectEqual(base_facts.bindings.len, fused_facts.bindings.len);
    try std.testing.expectEqual(base_facts.aliases.len, fused_facts.aliases.len);
    try std.testing.expectEqual(base_calls.rows.len, reused_calls.rows.len);
    for (base_calls.rows, reused_calls.rows) |expected, actual| {
        try std.testing.expectEqual(expected.line, actual.line);
        try std.testing.expectEqualStrings(expected.callee, actual.callee);
        try std.testing.expectEqualStrings(expected.resolved_callee, actual.resolved_callee);
    }
}

const RowFixture = struct { path: []const u8, source: []const u8 };

/// One fixture for each arm of the import rules and each call node kind in `imports.zon`.
const ROW_FIXTURES = [_]RowFixture{
    .{ .path = "src/main.zig", .source =
    \\const std = @import("std");
    \\const u = @import("./util.zig");
    \\const markdown = @import("titan").markdown;
    \\pub fn clip(s: []const u8) []const u8 {
    \\    const clipped = @import("titan").markdown.clip_utf8(s, 8);
    \\    return u.cut(clipped);
    \\}
    \\
    },
    .{ .path = "src/index.ts", .source =
    \\import { foo } from "./foo";
    \\export { bar } from "./bar";
    \\export * from "./baz";
    \\import * as kit from "./kit";
    \\import { alpha as beta } from "./alpha";
    \\export * as ns from "./ns";
    \\export const z = 1;
    \\const fs = require("fs");
    \\const zip = async () => (await import("jszip")).default;
    \\const box = new Box(fs.read(1));
    \\
    },
    .{ .path = "app.js", .source =
    \\const a = require("./a");
    \\import("b");
    \\require_relative("c");
    \\a.run();
    \\
    },
    .{ .path = "app.tsx", .source =
    \\import React from "react";
    \\export function App() { return render(<div />); }
    \\
    },
    .{ .path = "app.py", .source =
    \\import os
    \\from pkg.sub import helper
    \\import pkg.util as u
    \\from pkg.mod import fn_a as fa
    \\from . import sibling
    \\os.path.join(u.x, helper())
    \\
    },
    .{ .path = "src/lib.rs", .source =
    \\use std::collections::HashMap;
    \\pub use crate::engine::Runner;
    \\use crate::kit::pack as p;
    \\use crate::kit::{a as b};
    \\fn f() { println!("x"); let m = HashMap::new(); p::go(m); }
    \\
    },
    .{
        .path = "main.go",
        .source = "package main\nimport (\n\t\"fmt\"\n\tm \"math\"\n)\n" ++
            "import k \"example.com/app/kit\"\nfunc main() { fmt.Println(m.Pi, k.Run()) }\n",
    },
    .{ .path = "main.c", .source =
    \\#include <stdio.h>
    \\#include "local.h"
    \\int main() { printf("x"); return run(); }
    \\
    },
    .{ .path = "main.cpp", .source =
    \\#include <vector>
    \\#include "kit.hpp"
    \\int f() { auto p = new Foo(1); return kit::g(p); }
    \\
    },
    .{ .path = "init.lua", .source =
    \\local m = require("mod.sub")
    \\local n = require "plain"
    \\print(m.go(n))
    \\
    },
    .{ .path = "App.java", .source =
    \\import java.util.List;
    \\import static java.lang.Math.max;
    \\class A { void f() { svc.run(); new B(); } }
    \\
    },
    .{ .path = "index.php", .source =
    \\<?php
    \\use App\Http\Controller as Ctrl;
    \\use App\Http\{A, B};
    \\use function App\helper;
    \\function g($u) { $u->save(); Auth::check(); helper(); new Ctrl(); }
    \\
    },
    .{ .path = "App.cs", .source =
    \\using System.Collections.Generic;
    \\using static System.Math;
    \\class A { void F() { Console.WriteLine(1); var b = new B(); } }
    \\
    },
    .{ .path = "a.rb", .source =
    \\require 'json'
    \\require_relative 'lib/x'
    \\import 'y'
    \\def f
    \\  client.fetch(1)
    \\end
    \\
    },
    .{ .path = "main.odin", .source =
    \\package main
    \\import "core:fmt"
    \\import s "core:strings"
    \\main :: proc() { fmt.println(s.trim(" a ")) }
    \\
    },
    .{ .path = "run.sh", .source =
    \\source ./lib.sh
    \\echo "$(date)"
    \\
    },
};

fn import_rows_text(arena: std.mem.Allocator, fixture: RowFixture) ![]const u8 {
    const rows = try universal.extract_imports_with_fallback(
        arena,
        fixture.path,
        fixture.source,
        null,
    );
    var out: std.Io.Writer.Allocating = .init(arena);
    for (rows) |row| {
        try out.writer.print("{d}|{t}|{s}|{s}\n", .{ row.line, row.kind, row.target, row.alias });
    }
    return out.written();
}

fn call_rows_text(arena: std.mem.Allocator, fixture: RowFixture) ![]const u8 {
    const builtin = universal.language_for_path(fixture.path).builtin orelse
        return error.TestUnexpectedResult;
    const tree = universal.parse_tree(builtin, fixture.source) orelse
        return error.TestUnexpectedResult;
    defer ts.ts_tree_delete(tree);
    const calls = try universal.extract_calls(arena, fixture.path, fixture.source, tree, &.{});
    var out: std.Io.Writer.Allocating = .init(arena);
    for (calls) |call| try out.writer.print("{d}|{s}\n", .{ call.line, call.callee });
    return out.written();
}

/// Rows that the per-language `switch` gave for `ROW_FIXTURES` before the `.zon` rules.
const ROW_GOLDEN = [_]struct { imports: []const u8, calls: []const u8 }{
    .{
        .imports =
        \\1|zig_import|std|std
        \\2|zig_import|./util.zig|u
        \\3|zig_import|titan|markdown
        \\5|zig_import|titan|
        \\
        ,
        .calls =
        \\5|.clip_utf8
        \\6|u.cut
        \\
        ,
    },
    .{
        .imports =
        \\1|import|./foo|
        \\2|export_from|./bar|
        \\3|export_from|./baz|
        \\4|import|./kit|kit
        \\5|import|./alpha|
        \\6|export_from|./ns|ns
        \\8|require|fs|
        \\9|dynamic|jszip|
        \\
        ,
        .calls =
        \\8|require
        \\9|import
        \\10|Box
        \\10|fs.read
        \\
        ,
    },
    .{
        .imports =
        \\1|require|./a|
        \\2|dynamic|b|
        \\
        ,
        .calls =
        \\1|require
        \\2|import
        \\3|require_relative
        \\4|a.run
        \\
        ,
    },
    .{
        .imports =
        \\1|import|react|
        \\
        ,
        .calls =
        \\2|render
        \\
        ,
    },
    .{
        .imports =
        \\1|import|os|
        \\2|import|pkg.sub|
        \\3|import|pkg.util|u
        \\4|import|pkg.mod|
        \\5|import|.|
        \\
        ,
        .calls =
        \\6|os.path.join
        \\6|helper
        \\
        ,
    },
    .{
        .imports =
        \\1|use|std::collections::HashMap|
        \\2|use|crate::engine::Runner|
        \\3|use|crate::kit::pack|p
        \\4|use|crate::kit::{a as b}|
        \\
        ,
        .calls =
        \\5|println
        \\5|HashMap::new
        \\5|p::go
        \\
        ,
    },
    .{
        .imports =
        \\3|import|fmt|
        \\4|import|math|m
        \\6|import|example.com/app/kit|k
        \\
        ,
        .calls =
        \\7|fmt.Println
        \\7|k.Run
        \\
        ,
    },
    .{
        .imports =
        \\1|include|stdio.h|
        \\2|include|local.h|
        \\
        ,
        .calls =
        \\3|printf
        \\3|run
        \\
        ,
    },
    .{
        .imports =
        \\1|include|vector|
        \\2|include|kit.hpp|
        \\
        ,
        .calls =
        \\3|kit::g
        \\
        ,
    },
    .{
        .imports =
        \\1|require|mod.sub|
        \\2|require|plain|
        \\
        ,
        .calls =
        \\1|require
        \\2|require
        \\3|print
        \\3|m.go
        \\
        ,
    },
    .{
        .imports =
        \\1|import|java.util.List|
        \\2|import|java.lang.Math.max|
        \\
        ,
        .calls =
        \\3|svc.run
        \\
        ,
    },
    .{
        .imports =
        \\2|use|App\Http\Controller|Ctrl
        \\3|use|App\Http\{A, B}|
        \\4|use|App\helper|
        \\
        ,
        .calls =
        \\5|$u->save
        \\5|Auth::check
        \\5|helper
        \\
        ,
    },
    .{
        .imports =
        \\1|using|System.Collections.Generic|
        \\2|using|System.Math|
        \\
        ,
        .calls =
        \\3|Console.WriteLine
        \\
        ,
    },
    .{
        .imports =
        \\1|require|json|
        \\2|require|lib/x|
        \\
        ,
        .calls =
        \\1|require
        \\2|require_relative
        \\3|import
        \\5|client.fetch
        \\
        ,
    },
    .{
        .imports =
        \\2|import|core:fmt|
        \\3|import|core:strings|s
        \\
        ,
        .calls =
        \\4|fmt.println
        \\4|s.trim
        \\
        ,
    },
    .{
        .imports = "",
        .calls =
        \\1|source
        \\2|echo
        \\2|date
        \\
        ,
    },
};

test "universal: import and call rows from imports.zon rules match the rows of the old switch" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    comptime std.debug.assert(ROW_FIXTURES.len == ROW_GOLDEN.len);
    for (ROW_FIXTURES, ROW_GOLDEN) |fixture, golden| {
        try std.testing.expectEqualStrings(golden.imports, try import_rows_text(arena, fixture));
        try std.testing.expectEqualStrings(golden.calls, try call_rows_text(arena, fixture));
    }
}

test "universal: imports.zon override of one lower field keeps every other default field" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cfg = try import_config.ImportConfig.load_default(arena);
    var faults: std.ArrayList(import_config.Fault) = .empty;
    // A project override: one changed default field, one changed field of `go`, a new language.
    const override: [:0]const u8 =
        \\.{
        \\    .defaults = .{ .call_nodes = .{ "call_expression", "apply" } },
        \\    .languages = .{
        \\        .{ .lang = "go", .lower = .{ .import_rules = .{.{
        \\            .node = "package_clause",
        \\            .target = .node_text,
        \\        }} } },
        \\        .{ .lang = "haskell", .prefilter_tokens = .{"import"}, .lower = .{
        \\            .import_rules = .{.{
        \\                .node = "import",
        \\                .target = .field,
        \\                .target_field = "module",
        \\            }},
        \\        } },
        \\    },
        \\}
    ;
    try cfg.merge_zon(arena, import_config.OVERRIDE_REL_PATH, override, &faults);
    try std.testing.expectEqual(0, faults.items.len);

    const go_default = import_config.ImportConfig.default_rule("go") orelse
        return error.TestUnexpectedResult;
    const go = cfg.get("go") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(1, go.lower.import_rules.len);
    try std.testing.expectEqualStrings("package_clause", go.lower.import_rules[0].node);
    try std.testing.expectEqualDeep(go_default.styles, go.styles);
    try std.testing.expectEqualDeep(go_default.manifests, go.manifests);
    try std.testing.expectEqualDeep(go_default.relative_prefixes, go.relative_prefixes);
    try std.testing.expectEqualDeep(go_default.prefilter_tokens, go.prefilter_tokens);
    try std.testing.expectEqual(go_default.allow_dir, go.allow_dir);
    try std.testing.expectEqualDeep(
        @as([]const []const u8, &.{ "call_expression", "apply" }),
        go.lower.call_nodes,
    );
    try std.testing.expectEqualDeep(go_default.lower.new_nodes, go.lower.new_nodes);

    const rust_default = import_config.ImportConfig.default_rule("rust") orelse
        return error.TestUnexpectedResult;
    const rust = cfg.get("rust") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualDeep(rust_default.lower.import_rules, rust.lower.import_rules);
    try std.testing.expectEqualDeep(rust_default.alias_fields, rust.alias_fields);

    const haskell = cfg.get("haskell") orelse return error.TestUnexpectedResult;
    try std.testing.expect(haskell.has_imports());
    try std.testing.expectEqualStrings("module", haskell.lower.import_rules[0].target_field);
    try std.testing.expectEqual(2, haskell.lower.call_nodes.len);

    // The merged rule drives extraction at run time, with no rebuild.
    const source = "package main\nimport \"fmt\"\n";
    const tree = universal.parse_tree(.go, source) orelse return error.TestUnexpectedResult;
    defer ts.ts_tree_delete(tree);
    const rows =
        try universal.extract_imports_with_config(arena, "main.go", source, tree, .go, &cfg);
    try std.testing.expectEqual(1, rows.len);
    try std.testing.expectEqual(1, rows[0].line);
    try std.testing.expectEqual(universal.ImportKind.import, rows[0].kind);
    try std.testing.expectEqualStrings("package main", rows[0].target);
}

test "universal: universal.zig has no per-language import switch or call node table" {
    const source = @embedFile("universal.zig");
    const forbidden = [_][]const u8{
        "CALL_NODE_KINDS",
        "CallNodeKind",
        "ImportNodeKind",
        "RequireCallee",
        "ZIG_ALIAS_NODES",
    };
    for (forbidden) |name| try std.testing.expectEqual(null, std.mem.find(u8, source, name));
    // The one `switch (builtin)` left picks a data format (json, yaml, toml) in `extract_pairs`.
    try std.testing.expectEqual(1, std.mem.count(u8, source, "switch (builtin)"));
    const pairs_at = std.mem.find(u8, source, "fn extract_pairs(") orelse
        return error.TestUnexpectedResult;
    const pairs_end = std.mem.findPos(u8, source, pairs_at, "\n}\n") orelse
        return error.TestUnexpectedResult;
    const switch_at = std.mem.find(u8, source, "switch (builtin)") orelse
        return error.TestUnexpectedResult;
    try std.testing.expect(pairs_at < switch_at and switch_at < pairs_end);
}

test "universal: imports.zon override of call_nodes drives the call rows with no rebuild" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cfg = try import_config.ImportConfig.load_default(arena);
    var faults: std.ArrayList(import_config.Fault) = .empty;
    const override: [:0]const u8 =
        \\.{ .languages = .{
        \\    .{ .lang = "go", .lower = .{ .call_nodes = .{"composite_literal"} } },
        \\    .{ .prefilter_tokens = .{"x"} },
        \\} }
    ;
    try cfg.merge_zon(arena, import_config.OVERRIDE_REL_PATH, override, &faults);
    try std.testing.expectEqual(1, faults.items.len);

    const source = "package main\nfunc f() {\n\t_ = Box{1}\n\tg()\n}\n";
    const tree = universal.parse_tree(.go, source) orelse return error.TestUnexpectedResult;
    defer ts.ts_tree_delete(tree);
    const embedded = try universal.extract_calls(arena, "main.go", source, tree, &.{});
    try std.testing.expectEqual(1, embedded.len);
    try std.testing.expectEqualStrings("g", embedded[0].callee);

    const direct = try universal.extract_calls_with_config(
        arena,
        "main.go",
        source,
        tree,
        &.{},
        .{},
        &cfg,
    );
    try std.testing.expectEqual(1, direct.rows.len);
    try std.testing.expectEqual(3, direct.rows[0].line);

    const walk = try universal.walk_into_facts(arena, "main.go", source, tree, .go, &cfg);
    const walked = try universal.extract_calls_with_aliases(
        arena,
        "main.go",
        source,
        tree,
        &.{},
        .{},
        &walk.aliases,
    );
    try std.testing.expectEqual(1, walked.rows.len);
    try std.testing.expectEqual(3, walked.rows[0].line);
}

test "universal: call_nodes of a language with no built-in grammar drive its call and ref rows" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cfg = try import_config.ImportConfig.load_default(arena);
    var faults: std.ArrayList(import_config.Fault) = .empty;
    // `kotlin` is a downloaded grammar: its rule is keyed by the language id, not a builtin.
    const override: [:0]const u8 =
        \\.{ .languages = .{
        \\    .{ .lang = "kotlin", .lower = .{ .call_nodes = .{"composite_literal"} } },
        \\} }
    ;
    try cfg.merge_zon(arena, import_config.OVERRIDE_REL_PATH, override, &faults);
    try std.testing.expectEqual(0, faults.items.len);
    try std.testing.expectEqual(null, universal.language_for_path("Main.kt").builtin);

    // A Go tree stands in for a Kotlin tree: the walk reads only node kinds and the rule.
    const source = "package main\nfunc f() {\n\t_ = Box{1}\n\tg()\n}\n";
    const tree = universal.parse_tree(.go, source) orelse return error.TestUnexpectedResult;
    defer ts.ts_tree_delete(tree);
    const calls = try universal.extract_calls_with_config(
        arena,
        "Main.kt",
        source,
        tree,
        &.{},
        .{},
        &cfg,
    );
    try std.testing.expectEqual(1, calls.rows.len);
    try std.testing.expectEqual(3, calls.rows[0].line);

    const default_refs = try universal.extract_refs_filtered_status_with_config(
        arena,
        "Main.kt",
        source,
        tree,
        &.{},
        .{},
        null,
    );
    const override_refs = try universal.extract_refs_filtered_status_with_config(
        arena,
        "Main.kt",
        source,
        tree,
        &.{},
        .{},
        &cfg,
    );
    const default_g = find_ref(default_refs.rows, "g") orelse return error.TestUnexpectedResult;
    const override_g = find_ref(override_refs.rows, "g") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(universal.RefKind.call, default_g.kind);
    try std.testing.expect(override_g.kind != .call);
}

fn find_ref(rows: []const universal.RefRow, name: []const u8) ?universal.RefRow {
    for (rows) |row| {
        if (std.mem.eql(u8, row.name, name)) return row;
    }
    return null;
}
test "universal: tree_finder.zig and grammars.zig hold no per-language value or test table" {
    const finder_source = @embedFile("tree_finder.zig");
    const value_at = std.mem.find(u8, finder_source, "fn value_kinds(") orelse
        return error.TestUnexpectedResult;
    const value_end = std.mem.findPos(u8, finder_source, value_at, "\n}\n") orelse
        return error.TestUnexpectedResult;
    const value_body = finder_source[value_at..value_end];
    try std.testing.expectEqual(null, std.mem.find(u8, value_body, "switch ("));
    try std.testing.expectEqual(null, std.mem.find(u8, value_body, ".gitattributes"));
    const grammars_source = @embedFile("grammars.zig");
    try std.testing.expectEqual(null, std.mem.find(u8, grammars_source, ".tests ="));
    try std.testing.expectEqual(null, std.mem.find(u8, grammars_source, "TestBlocks"));
}

test "universal: imports.zon holds the value kinds and the test forms of the built-ins" {
    const value_langs = [_][]const u8{
        "toml", "html", "css", "dockerfile", "make", "gitignore", "gitattributes", "gitconfig",
    };
    for (value_langs) |lang| {
        const rule = import_config.ImportConfig.default_rule(lang) orelse
            return error.TestUnexpectedResult;
        try std.testing.expect(rule.lower.value_kinds);
        try std.testing.expectEqual(null, rule.lower.tests);
    }
    for ([_][]const u8{ "zig", "rust", "go", "python" }) |lang| {
        const rule = import_config.ImportConfig.default_rule(lang) orelse
            return error.TestUnexpectedResult;
        try std.testing.expect(!rule.lower.value_kinds);
    }
    const zig = TestBlocks.form_of(.zig) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("test", zig.word);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"test_declaration"}), zig.blocks);
    try std.testing.expectEqual(null, zig.attribute);
    const rust = TestBlocks.form_of(.rust) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("test", rust.word);
    try std.testing.expectEqual(0, rust.blocks.len);
    const attribute = rust.attribute orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualDeep(
        @as([]const []const u8, &.{"attribute_item"}),
        attribute.before,
    );
    try std.testing.expectEqualDeep(
        @as([]const []const u8, &.{"inner_attribute_item"}),
        attribute.inside,
    );
    try std.testing.expectEqualDeep(
        @as([]const []const u8, &.{ "line_comment", "block_comment" }),
        attribute.between,
    );
    try std.testing.expectEqualStrings("test", attribute.name);
    try std.testing.expectEqualStrings("::", attribute.separator);
    try std.testing.expectEqualStrings("cfg", attribute.condition);
    try std.testing.expectEqualStrings("all", attribute.condition_all);
    try std.testing.expectEqual(null, TestBlocks.form_of(.go));
}

test "universal: import_config override of tests and value_kinds keeps the default fields" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cfg = try import_config.ImportConfig.load_default(arena);
    var faults: std.ArrayList(import_config.Fault) = .empty;
    const override: [:0]const u8 =
        \\.{ .languages = .{
        \\    .{ .lang = "zig", .lower = .{
        \\        .tests = .{ .word = "fn", .blocks = .{"function_declaration"} },
        \\    } },
        \\    .{ .lang = "go", .lower = .{ .value_kinds = true } },
        \\    .{ .lang = "rust", .lower = .{ .import_rules = .{.{
        \\        .node = "mod_item",
        \\        .target = .node_text,
        \\    }} } },
        \\} }
    ;
    try cfg.merge_zon(arena, import_config.OVERRIDE_REL_PATH, override, &faults);
    try std.testing.expectEqual(0, faults.items.len);

    const zig_default = import_config.ImportConfig.default_rule("zig") orelse
        return error.TestUnexpectedResult;
    const zig = cfg.get("zig") orelse return error.TestUnexpectedResult;
    const zig_tests = zig.lower.tests orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("fn", zig_tests.word);
    try std.testing.expectEqualDeep(zig_default.lower.import_rules, zig.lower.import_rules);
    try std.testing.expectEqualDeep(zig_default.lower.call_nodes, zig.lower.call_nodes);
    try std.testing.expectEqualDeep(zig_default.styles, zig.styles);
    const go = cfg.get("go") orelse return error.TestUnexpectedResult;
    const go_default = import_config.ImportConfig.default_rule("go") orelse
        return error.TestUnexpectedResult;
    try std.testing.expect(go.lower.value_kinds);
    try std.testing.expect(!go_default.lower.value_kinds);
    try std.testing.expectEqualDeep(go_default.lower.import_rules, go.lower.import_rules);

    const rust_default = import_config.ImportConfig.default_rule("rust") orelse
        return error.TestUnexpectedResult;
    const rust = cfg.get("rust") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(1, rust.lower.import_rules.len);
    try std.testing.expectEqualStrings("mod_item", rust.lower.import_rules[0].node);
    try std.testing.expectEqualDeep(rust_default.lower.tests, rust.lower.tests);
    try std.testing.expectEqualDeep(rust_default.lower.call_nodes, rust.lower.call_nodes);
    try std.testing.expectEqualDeep(rust_default.styles, rust.styles);

    // The loaded form drives the test ranges at run time, with no rebuild.
    const source = "fn a() void {}\ntest \"b\" {}\n";
    const tree = universal.parse_tree(.zig, source) orelse return error.TestUnexpectedResult;
    defer ts.ts_tree_delete(tree);
    const embedded = try TestBlocks.find_with_config(arena, null, "zig", tree, source);
    try std.testing.expectEqual(1, embedded.ranges.len);
    try std.testing.expectEqual(2, embedded.ranges[0].first);
    const loaded = try TestBlocks.find_with_config(arena, &cfg, "zig", tree, source);
    try std.testing.expectEqual(1, loaded.ranges.len);
    try std.testing.expectEqual(1, loaded.ranges[0].first);
}
