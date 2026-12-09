const std = @import("std");
const ts = @import("ts.zig");
const universal = @import("universal.zig");
const Finder = @import("../scout/finder.zig");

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
