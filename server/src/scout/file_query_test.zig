const std = @import("std");
const testing = std.testing;
const file_query = @import("file_query.zig");

fn write_file(io: std.Io, dir: std.Io.Dir, rel: []const u8, content: []const u8) !void {
    if (std.mem.lastIndexOfScalar(u8, rel, '/')) |slash| {
        try dir.createDirPath(io, rel[0..slash]);
    }
    try dir.writeFile(io, .{ .sub_path = rel, .data = content });
}

fn parse_json(arena: std.mem.Allocator, text: []const u8) !std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});
}

test "file_query: json flattening, where operators, ordering, and malformed input" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try write_file(io, tmp.dir, "cfg/app.json",
        \\{
        \\  "server": { "host": "localhost", "port": 8080, "tls": true },
        \\  "tags": ["alpha", "beta"],
        \\  "empty_obj": {},
        \\  "none": null
        \\}
    );
    try write_file(io, tmp.dir, "cfg/broken.json", "{ not valid json");

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Full scan via glob
    const all = try file_query.execute(io, arena, tmp.dir, .{
        .table = .json,
        .path = "cfg/*.json",
    }, .{});
    try testing.expect(!all.failed);
    try testing.expectEqual(@as(usize, 2), all.files_scanned);
    try testing.expectEqual(@as(usize, 7), all.total);
    try testing.expect(std.mem.find(u8, all.text, "summary: 7 json rows in 2 files") != null);
    try testing.expect(std.mem.find(u8, all.text, "shown: all") != null);
    try testing.expect(std.mem.find(u8, all.text, "rows[7]{path,key,type,value,depth}:") != null);

    // Where operators: starts_with + gte + in + ne
    const where_val = try parse_json(arena,
        \\{
        \\  "key": { "starts_with": "server." },
        \\  "type": { "one_of": ["number", "boolean"] },
        \\  "depth": { "gte": 2, "lte": 2 }
        \\}
    );
    const filtered = try file_query.execute(io, arena, tmp.dir, .{
        .table = .json,
        .path = "cfg/app.json",
        .where = where_val,
        .order = &.{"-key"},
        .select = &.{ "key", "type", "value" },
    }, .{});
    try testing.expect(!filtered.failed);
    try testing.expectEqual(@as(usize, 2), filtered.total);
    try testing.expectEqualStrings("server.tls", filtered.rows[0].get("key").?.string);
    try testing.expectEqualStrings("server.port", filtered.rows[1].get("key").?.string);
    try testing.expectEqual(@as(i64, 8080), filtered.rows[1].get("value").?.int);

    // Array shorthand for `in` and `ends_with` + `not_in`
    const w2 = try parse_json(arena,
        \\{
        \\  "key": ["tags[0]", "tags[1]", "server.host"],
        \\  "value": { "not_in": ["beta"] },
        \\  "type": { "ne": "number" }
        \\}
    );
    const r2 = try file_query.execute(io, arena, tmp.dir, .{
        .table = .json,
        .path = "cfg/app.json",
        .where = w2,
        .order = &.{"key asc"},
    }, .{});
    try testing.expectEqual(@as(usize, 2), r2.total);
    try testing.expectEqualStrings("server.host", r2.rows[0].get("key").?.string);
    try testing.expectEqualStrings("tags[0]", r2.rows[1].get("key").?.string);
}

test "file_query: jsonl records, group and agg (count, sum, min, max)" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try write_file(io, tmp.dir, "logs/runs.jsonl",
        \\{"id": "r1", "status": "ok", "ms": 100}
        \\not-json-line
        \\{"id": "r2", "status": "ok", "ms": 250}
        \\{"id": "r3", "status": "fail", "ms": 50}
        \\
    );

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const agg = try parse_json(arena,
        \\{
        \\  "count": "*",
        \\  "total_ms": { "sum": "ms" },
        \\  "min_ms": { "min": "ms" },
        \\  "max_ms": { "max": "ms" }
        \\}
    );
    const res = try file_query.execute(io, arena, tmp.dir, .{
        .table = .jsonl,
        .path = "logs/*.jsonl",
        .group = &.{"status"},
        .agg = agg,
        .order = &.{"total_ms desc"},
    }, .{});
    try testing.expect(!res.failed);
    try testing.expectEqual(@as(usize, 2), res.total);
    try testing.expectEqualStrings("ok", res.rows[0].get("status").?.string);
    try testing.expectEqual(@as(i64, 2), res.rows[0].get("count").?.int);
    try testing.expectEqual(@as(i64, 350), res.rows[0].get("total_ms").?.int);
    try testing.expectEqual(@as(i64, 100), res.rows[0].get("min_ms").?.int);
    try testing.expectEqual(@as(i64, 250), res.rows[0].get("max_ms").?.int);
    try testing.expectEqualStrings("fail", res.rows[1].get("status").?.string);
    try testing.expectEqual(@as(i64, 50), res.rows[1].get("total_ms").?.int);
}

test "file_query: sections parses frontmatter, headings, code fences, and rawtail" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try write_file(io, tmp.dir, "docs/guide.md",
        \\---
        \\title: Ymir Guide
        \\owner: core
        \\---
        \\# Overview
        \\Intro paragraph here.
        \\```sh
        \\# not a heading inside code fence
        \\echo hi
        \\```
        \\## Setup
        \\Run zig build.
        \\
    );

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const res = try file_query.execute(io, arena, tmp.dir, .{
        .table = .sections,
        .path = "docs/*.md",
    }, .{});
    try testing.expect(!res.failed);
    try testing.expectEqual(@as(usize, 4), res.total);

    // Frontmatter rows
    try testing.expectEqualStrings("title", res.rows[0].get("frontmatter_key").?.string);
    try testing.expectEqualStrings("Ymir Guide", res.rows[0].get("snippet").?.string);
    try testing.expectEqual(@as(i64, 0), res.rows[0].get("level").?.int);
    try testing.expectEqualStrings("owner", res.rows[1].get("frontmatter_key").?.string);

    // Heading rows (code fence `# not a heading` must be skipped)
    try testing.expectEqualStrings("Overview", res.rows[2].get("heading").?.string);
    try testing.expectEqual(@as(i64, 1), res.rows[2].get("level").?.int);
    try testing.expectEqualStrings("Setup", res.rows[3].get("heading").?.string);
    try testing.expectEqual(@as(i64, 2), res.rows[3].get("level").?.int);
    try testing.expect(std.mem.find(u8, res.text, "snippet:raw") != null);
}

test "file_query: zon parses nested structs, quoted keys, arrays, enums, and comments" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try write_file(io, tmp.dir, "build.zig.zon",
        \\.{
        \\    // Package metadata
        \\    .name = .ymir,
        \\    .version = "0.1.0",
        \\    .enabled = true,
        \\    .dependencies = .{
        \\        .@"tree-sitter" = .{
        \\            .url = "https://example.invalid/ts.tar.gz",
        \\            .port = 9000,
        \\        },
        \\    },
        \\    .paths = .{ "src", "build.zig" },
        \\}
    );

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const res = try file_query.execute(io, arena, tmp.dir, .{
        .table = .zon,
        .path = "build.zig.zon",
    }, .{});
    try testing.expect(!res.failed);
    try testing.expectEqual(@as(usize, 7), res.total);

    var found_enum = false;
    var found_quoted = false;
    var found_tuple = false;
    for (res.rows) |r| {
        const k = r.get("key").?.string;
        if (std.mem.eql(u8, k, "name")) {
            found_enum = true;
            try testing.expectEqualStrings("ymir", r.get("value").?.string);
            try testing.expectEqualStrings("enum", r.get("type").?.string);
        } else if (std.mem.eql(u8, k, "dependencies.tree-sitter.port")) {
            found_quoted = true;
            try testing.expectEqual(@as(i64, 9000), r.get("value").?.int);
        } else if (std.mem.eql(u8, k, "paths[1]")) {
            found_tuple = true;
            try testing.expectEqualStrings("build.zig", r.get("value").?.string);
        }
    }
    try testing.expect(found_enum);
    try testing.expect(found_quoted);
    try testing.expect(found_tuple);
}

test "file_query: toml parses sections, array tables, inline comments, and types" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try write_file(io, tmp.dir, "Cargo.toml",
        \\[package]
        \\name = "demo" # inline comment
        \\edition = 2024
        \\publish = false
        \\
        \\[[bin]]
        \\name = "cli"
        \\[[bin]]
        \\name = "daemon"
        \\
    );

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const where = try parse_json(arena,
        \\{ "section": { "starts_with": "bin[" } }
    );
    const res = try file_query.execute(io, arena, tmp.dir, .{
        .table = .toml,
        .path = "*.toml",
        .where = where,
    }, .{});
    try testing.expect(!res.failed);
    try testing.expectEqual(@as(usize, 2), res.total);
    try testing.expectEqualStrings("bin[0]", res.rows[0].get("section").?.string);
    try testing.expectEqualStrings("cli", res.rows[0].get("value").?.string);
    try testing.expectEqualStrings("bin[1]", res.rows[1].get("section").?.string);
    try testing.expectEqualStrings("daemon", res.rows[1].get("value").?.string);
}

test "file_query: csv RFC-4180 quotes, escaped quotes, embedded commas and newlines" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try write_file(
        io,
        tmp.dir,
        "data/items.csv",
        "name,qty,note\r\n" ++
            "\"Widget, A\",10,\"He said \"\"hi\"\"\"\r\n" ++
            "\"Multi\nLine\",5,plain\r\n",
    );

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const res = try file_query.execute(io, arena, tmp.dir, .{
        .table = .csv,
        .path = "data/items.csv",
    }, .{});
    try testing.expect(!res.failed);
    try testing.expectEqual(@as(usize, 2), res.total);
    try testing.expectEqualStrings("Widget, A", res.rows[0].get("name").?.string);
    try testing.expectEqual(@as(i64, 10), res.rows[0].get("qty").?.int);
    try testing.expectEqualStrings("He said \"hi\"", res.rows[0].get("note").?.string);
    try testing.expectEqualStrings("Multi\nLine", res.rows[1].get("name").?.string);
    try testing.expectEqual(@as(i64, 5), res.rows[1].get("qty").?.int);
}

test "file_query: env masks all secrets via db_read anti-secret policy and never leaks raw values" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try write_file(io, tmp.dir, ".env",
        \\# Service config
        \\PORT=8080
        \\NODE_ENV="production"
        \\EMPTY_VAR=
        \\export API_KEY=super-secret-api-key-12345
        \\DB_PASSWORD=my-db-password-999
        \\AUTH_TOKEN=tok-very-secret
        \\PRIVATE_KEY="-----BEGIN RSA PRIVATE KEY-----"
        \\CUSTOM_VAR=sk-live-secret-prefix-xyz
        \\DATABASE_URL=postgres://admin:hunter2@db.internal/app
        \\
    );

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const res = try file_query.execute(io, arena, tmp.dir, .{
        .table = .env,
        .path = ".env*",
    }, .{});
    try testing.expect(!res.failed);
    try testing.expectEqual(@as(usize, 9), res.total);

    // Ensure ZERO secret substrings ever appear in rendered text or any row!
    const secrets = [_][]const u8{
        "super-secret-api-key-12345",
        "my-db-password-999",
        "tok-very-secret",
        "BEGIN RSA PRIVATE KEY",
        "sk-live-secret-prefix-xyz",
        "hunter2",
    };
    for (secrets) |sec| {
        try testing.expect(std.mem.find(u8, res.text, sec) == null);
    }

    for (res.rows) |r| {
        const k = r.get("key").?.string;
        const mv = r.get("masked_value").?.string;
        const is_set = r.get("is_set").?.boolean;
        for (secrets) |sec| {
            try testing.expect(std.mem.find(u8, mv, sec) == null);
        }
        if (std.mem.eql(u8, k, "PORT")) {
            try testing.expectEqualStrings("8080", mv);
            try testing.expect(is_set);
        } else if (std.mem.eql(u8, k, "EMPTY_VAR")) {
            try testing.expectEqualStrings("", mv);
            try testing.expect(!is_set);
        } else if (std.mem.eql(u8, k, "API_KEY") or
            std.mem.eql(u8, k, "DB_PASSWORD") or
            std.mem.eql(u8, k, "AUTH_TOKEN") or
            std.mem.eql(u8, k, "PRIVATE_KEY") or
            std.mem.eql(u8, k, "CUSTOM_VAR") or
            std.mem.eql(u8, k, "DATABASE_URL"))
        {
            try testing.expectEqualStrings(file_query.REDACTED_VALUE, mv);
            try testing.expect(is_set);
        }
    }
}

test "file_query: path containment, bounds truncation, and execute_json" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try write_file(io, tmp.dir, "a.json", "{\"a\": 1}");
    try write_file(io, tmp.dir, "b.json", "{\"b\": 2}");
    try write_file(io, tmp.dir, "c.json", "{\"c\": 3}");

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Parent traversal rejected
    const esc1 = try file_query.execute(io, arena, tmp.dir, .{
        .table = .json,
        .path = "../outside.json",
    }, .{});
    try testing.expect(esc1.failed);

    // Absolute path rejected
    const esc2 = try file_query.execute(io, arena, tmp.dir, .{
        .table = .json,
        .path = "/etc/passwd",
    }, .{});
    try testing.expect(esc2.failed);

    // Explicit files traversal rejected
    const esc3 = try file_query.execute(io, arena, tmp.dir, .{
        .table = .json,
        .files = &.{"../secret.json"},
    }, .{});
    try testing.expect(esc3.failed);

    // Bounded files_max
    const bounded = try file_query.execute(io, arena, tmp.dir, .{
        .table = .json,
        .path = "*.json",
    }, .{ .files_max = 2 });
    try testing.expect(!bounded.failed);
    try testing.expectEqual(@as(usize, 2), bounded.files_scanned);
    try testing.expect(bounded.truncated);

    // Pagination & TOON shown line + execute_json
    const req_json = try parse_json(arena,
        \\{
        \\  "from": "json",
        \\  "path": "*.json",
        \\  "limit": 1,
        \\  "order": ["key asc"]
        \\}
    );
    const paged = try file_query.execute_json(io, arena, tmp.dir, req_json, .{});
    try testing.expect(!paged.failed);
    try testing.expectEqual(@as(usize, 3), paged.total);
    try testing.expectEqual(@as(usize, 1), paged.shown);
    const expected_shown = "shown: 1 of 3 rows (limit=3 shows all)";
    try testing.expect(std.mem.find(u8, paged.text, expected_shown) != null);
}
