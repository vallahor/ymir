const std = @import("std");
const builtin = @import("builtin");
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

test "file_query: a folder outside the project takes its own ignore rules, not the project's" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var outside = testing.tmpDir(.{});
    defer outside.cleanup();
    try write_file(io, tmp.dir, ".ignore", "drop.json\n");
    try write_file(io, tmp.dir, "cfg/.ignore", "/sub/skip.json\n");
    try write_file(io, outside.dir, "cfg/.ignore", "skip.json\n");
    for ([_][]const u8{ "drop", "keep", "skip" }) |name| {
        const inner = try testing.allocator.print("cfg/sub/{s}.json", .{name});
        defer testing.allocator.free(inner);
        try write_file(io, tmp.dir, inner, "{\"a\": 1}");
        const outer = try testing.allocator.print("cfg/{s}.json", .{name});
        defer testing.allocator.free(outer);
        try write_file(io, outside.dir, outer, "{\"a\": 1}");
    }

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const Case = struct { path: []const u8, names: []const []const u8 };
    for ([_]Case{
        // Only the rules of the outside folder apply.
        .{
            .path = try outside.dir.realPathFileAlloc(io, "cfg", arena),
            .names = &.{ "drop.json", "keep.json" },
        },
        // An absolute path in the project keeps the rules of the project.
        .{
            .path = try tmp.dir.realPathFileAlloc(io, "cfg/sub", arena),
            .names = &.{"keep.json"},
        },
        // An empty part of a path names no folder.
        .{ .path = "cfg//sub", .names = &.{"keep.json"} },
    }) |case| {
        const found = try file_query.discover_files(
            io,
            arena,
            tmp.dir,
            case.path,
            &.{},
            .json,
            "",
            .{},
        );
        try testing.expectEqualStrings("", found.error_text);
        try testing.expectEqual(case.names.len, found.files.len);
        for (case.names, found.files) |name, file| {
            try testing.expectEqualStrings(name, std.fs.path.basename(file.path));
        }
    }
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

test "file_query: unconfined reads, bounds truncation, and execute_json" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try write_file(io, tmp.dir, "a.json", "{\"a\": 1}");
    try write_file(io, tmp.dir, "b.json", "{\"b\": 2}");
    try write_file(io, tmp.dir, "c.json", "{\"c\": 3}");

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // NUL byte rejected
    const nul_res = try file_query.execute(io, arena, tmp.dir, .{
        .table = .json,
        .path = "a\x00.json",
    }, .{});
    try testing.expect(nul_res.failed);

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

    // Single-file Mode 2 respects files_max == 0 and total_bytes_max cap
    const zero_files = try file_query.execute(io, arena, tmp.dir, .{
        .table = .json,
        .path = "a.json",
    }, .{ .files_max = 0 });
    try testing.expect(!zero_files.failed);
    try testing.expectEqual(@as(usize, 0), zero_files.files_scanned);
    try testing.expect(zero_files.truncated);

    const tiny_total = try file_query.execute(io, arena, tmp.dir, .{
        .table = .json,
        .path = "a.json",
    }, .{ .total_bytes_max = 2 });
    try testing.expect(!tiny_total.failed);
    try testing.expectEqual(@as(usize, 0), tiny_total.files_scanned);
    try testing.expect(tiny_total.truncated);
}

test "file_query: env masks quoted/multiline/url secrets and blocks non-env bypass" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try write_file(io, tmp.dir, ".env",
        \\CUSTOM_QUOTED="sk-live-secret-comment" # prod
        \\SINGLE_QUOTED='ghp_inline_secret_xyz' # dev
        \\MULTILINE_BLOB="-----BEGIN RSA PRIVATE KEY-----
        \\MIIEowIBAAKCAQEA==
        \\FAKE_KEY=raw-multiline-leak
        \\-----END RSA PRIVATE KEY-----" # trailing comment
        \\KEY=exact-key-secret
        \\PASS=exact-pass-secret
        \\DB_PASS=db-pass-secret
        \\SSH_PASSPHRASE=phrase-secret
        \\MYSQL_PWD=pwd-secret
        \\GIT_URL=https://ghp_url_token@github.com/org/repo
        \\EMBEDDED_TOK="Bearer SK-LIVE-UPPER-123"
        \\SAFE_LABEL="hello world" # harmless
        \\
    );
    try write_file(io, tmp.dir, "sub/.env.local", "SECRET_TOKEN=sub-dir-secret\n");

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const res = try file_query.execute(io, arena, tmp.dir, .{
        .table = .env,
        .path = ".env",
    }, .{});
    try testing.expect(!res.failed);
    try testing.expectEqual(@as(usize, 11), res.total);

    const secrets = [_][]const u8{
        "sk-live-secret-comment",
        "ghp_inline_secret_xyz",
        "MIIEowIBAAKCAQEA",
        "FAKE_KEY",
        "raw-multiline-leak",
        "exact-key-secret",
        "exact-pass-secret",
        "db-pass-secret",
        "phrase-secret",
        "pwd-secret",
        "ghp_url_token",
        "SK-LIVE-UPPER-123",
    };
    for (secrets) |sec| {
        try testing.expect(std.mem.find(u8, res.text, sec) == null);
    }

    for (res.rows) |r| {
        const k = r.get("key").?.string;
        const mv = r.get("masked_value").?.string;
        if (std.mem.eql(u8, k, "SAFE_LABEL")) {
            try testing.expectEqualStrings("hello world", mv);
        } else {
            try testing.expectEqualStrings(file_query.REDACTED_VALUE, mv);
        }
    }

    // Non-env table bypasses must be rejected in Mode 1 (explicit_files) and Mode 2 (single-file)
    const bypass_mode1_root = try file_query.execute(io, arena, tmp.dir, .{
        .table = .toml,
        .files = &.{".env"},
    }, .{});
    try testing.expect(bypass_mode1_root.failed);
    try testing.expectEqual(@as(usize, 0), bypass_mode1_root.total);

    const bypass_mode1_sub = try file_query.execute(io, arena, tmp.dir, .{
        .table = .sections,
        .files = &.{"sub/.env.local"},
    }, .{});
    try testing.expect(bypass_mode1_sub.failed);
    try testing.expectEqual(@as(usize, 0), bypass_mode1_sub.total);

    const bypass_mode2_root = try file_query.execute(io, arena, tmp.dir, .{
        .table = .csv,
        .path = ".env",
    }, .{});
    try testing.expect(bypass_mode2_root.failed);
    try testing.expectEqual(@as(usize, 0), bypass_mode2_root.total);

    const bypass_mode2_sub = try file_query.execute(io, arena, tmp.dir, .{
        .table = .json,
        .path = "sub/.env.local",
    }, .{});
    try testing.expect(bypass_mode2_sub.failed);
    try testing.expectEqual(@as(usize, 0), bypass_mode2_sub.total);
}

test "file_query: zon parses tuples/arrays of structs and guards non-finite floats" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try write_file(io, tmp.dir, "items.zon",
        \\.{
        \\    .items = .{
        \\        .{ .a = 1, .name = "first" },
        \\        .{ .b = 2, .name = "second" },
        \\    },
        \\    .nan_val = nan,
        \\}
    );

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const res = try file_query.execute(io, arena, tmp.dir, .{
        .table = .zon,
        .path = "items.zon",
    }, .{});
    try testing.expect(!res.failed);
    try testing.expectEqual(@as(usize, 5), res.total);

    var found_a = false;
    var found_b = false;
    var found_nan = false;
    for (res.rows) |r| {
        const k = r.get("key").?.string;
        if (std.mem.eql(u8, k, "items[0].a")) {
            found_a = true;
            try testing.expectEqual(@as(i64, 1), r.get("value").?.int);
        } else if (std.mem.eql(u8, k, "items[1].b")) {
            found_b = true;
            try testing.expectEqual(@as(i64, 2), r.get("value").?.int);
        } else if (std.mem.eql(u8, k, "nan_val")) {
            found_nan = true;
            try testing.expectEqualStrings("string", r.get("type").?.string);
            try testing.expectEqualStrings("nan", r.get("value").?.string);
        }
    }
    try testing.expect(found_a);
    try testing.expect(found_b);
    try testing.expect(found_nan);
}

test "file_query: sum agg handles i64 overflow and compare_cell_json rejects non-finite nan" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try write_file(io, tmp.dir, "big.jsonl",
        \\{"grp": "a", "n": 9223372036854775807}
        \\{"grp": "a", "n": 1}
        \\
    );

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const agg = try parse_json(arena,
        \\{ "total": { "sum": "n" } }
    );
    const res = try file_query.execute(io, arena, tmp.dir, .{
        .table = .jsonl,
        .path = "big.jsonl",
        .group = &.{"grp"},
        .agg = agg,
    }, .{});
    try testing.expect(!res.failed);
    try testing.expectEqual(@as(usize, 1), res.total);
    try testing.expect(res.rows[0].get("total").? == .float);
    try testing.expect(res.rows[0].get("total").?.float > 9.0e18);

    // Non-finite "nan" comparison must not match finite rows
    const where_nan = try parse_json(arena,
        \\{ "n": { "lte": "nan" } }
    );
    const nan_res = try file_query.execute(io, arena, tmp.dir, .{
        .table = .jsonl,
        .path = "big.jsonl",
        .where = where_nan,
    }, .{});
    try testing.expect(!nan_res.failed);
    try testing.expectEqual(@as(usize, 0), nan_res.total);
}

test "file_query: csv caps columns per record and deduplicates headers" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var csv_buf: std.Io.Writer.Allocating = .init(arena);
    defer csv_buf.deinit();
    const num_cols: usize = 300;
    for (0..num_cols) |i| {
        if (i > 0) try csv_buf.writer.writeByte(',');
        try csv_buf.writer.print("c{d}", .{i});
    }
    try csv_buf.writer.writeByte('\n');
    for (0..num_cols) |i| {
        if (i > 0) try csv_buf.writer.writeByte(',');
        try csv_buf.writer.print("{d}", .{i});
    }
    try csv_buf.writer.writeByte('\n');
    for (0..num_cols) |i| {
        if (i > 0) try csv_buf.writer.writeByte(',');
        try csv_buf.writer.print("{d}", .{i + 1000});
    }
    try csv_buf.writer.writeByte('\n');

    try write_file(io, tmp.dir, "wide.csv", csv_buf.written());

    const res = try file_query.execute(io, arena, tmp.dir, .{
        .table = .csv,
        .path = "wide.csv",
    }, .{});
    try testing.expect(!res.failed);
    try testing.expectEqual(@as(usize, 2), res.total);
    // 256 capped data columns + path + line + raw = 259
    try testing.expectEqual(@as(usize, 259), res.columns.len);
    try testing.expectEqual(@as(i64, 0), res.rows[0].get("c0").?.int);
    try testing.expectEqual(@as(i64, 255), res.rows[0].get("c255").?.int);
    try testing.expect(res.rows[0].get("c256") == null);
    try testing.expectEqual(@as(i64, 1000), res.rows[1].get("c0").?.int);
}

test "file_query: sections trailing newline does not inflate final end_line" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try write_file(io, tmp.dir, "doc.md",
        \\# First
        \\line 2
        \\## Second
        \\line 4
        \\
    );

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const res = try file_query.execute(io, arena, tmp.dir, .{
        .table = .sections,
        .path = "doc.md",
    }, .{});
    try testing.expect(!res.failed);
    try testing.expectEqual(@as(usize, 2), res.total);
    try testing.expectEqual(@as(i64, 2), res.rows[0].get("end_line").?.int);
    try testing.expectEqual(@as(i64, 4), res.rows[1].get("end_line").?.int);
}

test "file_query: nested key segment fallback and agg string/array shorthands" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try write_file(io, tmp.dir, "build.zig.zon",
        \\.{
        \\    .name = .demo,
        \\    .dependencies = .{
        \\        .fff_darwin_arm64 = .{
        \\            .url = "https://example.invalid/fff.tgz",
        \\            .hash = "N-V-123",
        \\            .lazy = true,
        \\        },
        \\        .other = .{
        \\            .name = "nested_name",
        \\        },
        \\    },
        \\}
    );

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. Single-segment key matches nested ZON block when exact match has 0 rows.
    {
        const req = try parse_json(
            arena,
            "{\"from\":\"zon\",\"path\":\"build.zig.zon\"," ++
                "\"where\":{\"key\":\"fff_darwin_arm64\"}}",
        );
        const res = try file_query.execute_json(io, arena, tmp.dir, req, .{});
        try testing.expect(!res.failed);
        try testing.expectEqual(@as(usize, 3), res.total);
    }

    // 2. Exact top-level match still wins without pulling nested `dependencies.other.name`.
    {
        const req = try parse_json(
            arena,
            "{\"from\":\"zon\",\"path\":\"build.zig.zon\",\"where\":{\"key\":\"name\"}}",
        );
        const res = try file_query.execute_json(io, arena, tmp.dir, req, .{});
        try testing.expect(!res.failed);
        try testing.expectEqual(@as(usize, 1), res.total);
        try testing.expectEqualStrings("name", res.rows[0].get("key").?.string);
    }

    // 3. Nonexistent key segment still returns 0 rows.
    {
        const req = try parse_json(
            arena,
            "{\"from\":\"zon\",\"path\":\"build.zig.zon\",\"where\":{\"key\":\"missing_dep\"}}",
        );
        const res = try file_query.execute_json(io, arena, tmp.dir, req, .{});
        try testing.expect(!res.failed);
        try testing.expectEqual(@as(usize, 0), res.total);
    }

    // 4. agg string and array shorthands work cleanly on structured files.
    {
        const req_str = try parse_json(
            arena,
            "{\"from\":\"zon\",\"path\":\"build.zig.zon\",\"group\":\"type\",\"agg\":\"count\"}",
        );
        const res_str = try file_query.execute_json(io, arena, tmp.dir, req_str, .{});
        try testing.expect(!res_str.failed);
        try testing.expect(res_str.total > 0);

        const req_arr = try parse_json(
            arena,
            "{\"from\":\"zon\",\"path\":\"build.zig.zon\"," ++
                "\"group\":[\"type\"],\"agg\":[\"count(*)\"]}",
        );
        const res_arr = try file_query.execute_json(io, arena, tmp.dir, req_arr, .{});
        try testing.expect(!res_arr.failed);
        try testing.expectEqual(res_str.total, res_arr.total);

        // Non-count "*", empty containers, and invalid inner values fail closed across backends.
        const bad_aggs = [_][]const u8{
            "\"sum(*)\"",
            "\"sum()\"",
            "\"avg\"",
            "{\"x\":{}}",
            "{\"x\":{\"sum\":\"*\"}}",
            "{\"x\":{\"sum\":\"\"}}",
            "{\"x\":{\"sum\":123}}",
            "{\"x\":{\"count\":123}}",
            "{\"x\":{\"sum\":true}}",
            "{\"x\":{\"count\":false}}",
            "{\"x\":{\"count\":\"*\",\"sum\":\"depth\"}}",
        };
        for (bad_aggs) |bad_agg| {
            const raw = try std.fmt.allocPrint(
                arena,
                "{{\"from\":\"zon\",\"path\":\"build.zig.zon\",\"group\":\"type\",\"agg\":{s}}}",
                .{bad_agg},
            );
            const req_bad = try parse_json(arena, raw);
            const res_bad = try file_query.execute_json(io, arena, tmp.dir, req_bad, .{});
            try testing.expect(res_bad.failed);
        }
    }
}

test "file_query: a table with no path reads only its own file type and names that scope" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // Files of other types hold text that each parser would take as rows.
    try write_file(io, tmp.dir, "src/a.zig", "key = \"not toml\"\n# not a heading\nx,y\n1,2\n");
    try write_file(io, tmp.dir, "conf/app.toml", "[server]\nport = 8080\n");
    try write_file(io, tmp.dir, "docs/guide.md", "# Guide\ntext\n");
    try write_file(io, tmp.dir, "data/t.csv", "name,size\nalpha,3\n");

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const Case = struct { table: []const u8, path: []const u8, scope: []const u8 };
    const cases = [_]Case{
        .{ .table = "toml", .path = "conf/app.toml", .scope = "*.toml" },
        .{ .table = "sections", .path = "docs/guide.md", .scope = "*.md, *.markdown, *.mdx" },
        .{ .table = "csv", .path = "data/t.csv", .scope = "*.csv" },
    };
    for (cases) |case| {
        const req = try parse_json(
            arena,
            try std.fmt.allocPrint(arena, "{{\"from\":\"{s}\"}}", .{case.table}),
        );
        const res = try file_query.execute_json(io, arena, tmp.dir, req, .{});
        try testing.expect(!res.failed);
        try testing.expect(!res.truncated);
        try testing.expect(res.total > 0);
        try testing.expectEqual(@as(usize, 1), res.files_scanned);
        for (res.rows) |row| {
            try testing.expectEqualStrings(case.path, row.get("path").?.string);
        }
        const note = try std.fmt.allocPrint(
            arena,
            "\nnote: no path; read the {s} files under \".\"",
            .{case.scope},
        );
        try testing.expect(std.mem.endsWith(u8, res.text, note));
    }

    // A directory path takes the same filter, with no note.
    const req_dir = try parse_json(arena, "{\"from\":\"toml\",\"path\":\".\"}");
    const res_dir = try file_query.execute_json(io, arena, tmp.dir, req_dir, .{});
    try testing.expectEqual(@as(usize, 1), res_dir.files_scanned);
    try testing.expect(std.mem.find(u8, res_dir.text, "note: no path") == null);
}

test "query: sections where heading icontains matches any case" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try write_file(io, tmp.dir, "docs/decisions.md",
        \\# Query Decisions
        \\## Backend choice
        \\## query defaults
        \\## Other
        \\
    );

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const req = try parse_json(arena,
        \\{"from":"sections","path":"docs/decisions.md",
        \\ "where":{"heading":{"icontains":"QUERY"}},"select":["line","heading"]}
    );
    const res = try file_query.execute_json(io, arena, tmp.dir, req, .{});
    try testing.expect(!res.failed);
    try testing.expectEqual(@as(usize, 2), res.total);
    try testing.expect(std.mem.find(u8, res.text, "Query Decisions") != null);
    try testing.expect(std.mem.find(u8, res.text, "query defaults") != null);
    try testing.expect(std.mem.find(u8, res.text, "Backend choice") == null);

    // A value that is not a string matches nothing.
    const req_int = try parse_json(arena,
        \\{"from":"sections","path":"docs/decisions.md","where":{"heading":{"icontains":1}}}
    );
    const res_int = try file_query.execute_json(io, arena, tmp.dir, req_int, .{});
    try testing.expect(!res_int.failed);
    try testing.expectEqual(@as(usize, 0), res_int.total);
}

extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;

test "file_query: FIFO path fails as non-regular entry" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    var full_buf: [std.Io.Dir.max_path_bytes + 16]u8 = undefined;
    const full = try std.mem.print(&full_buf, "{s}/pipe.json", .{path_buf[0..dir_len]});
    const fifo = try std.posix.toPosixPath(full);
    try testing.expectEqual(@as(c_int, 0), mkfifo(&fifo, 0o600));

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const res = try file_query.execute(io, arena, tmp.dir, .{
        .table = .json,
        .path = "pipe.json",
    }, .{});
    try testing.expect(res.failed);
    try testing.expectEqualStrings("path is a non-regular entry: \"pipe.json\"", res.error_text);
}

test "file_query: NUL byte in path or explicit files fails with exact message" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const by_path = try file_query.execute(io, arena, tmp.dir, .{
        .table = .json,
        .path = "a\x00.json",
    }, .{});
    try testing.expect(by_path.failed);
    try testing.expectEqualStrings("path contains NUL byte", by_path.error_text);

    const by_files = try file_query.execute(io, arena, tmp.dir, .{
        .table = .json,
        .files = &.{"a\x00.json"},
    }, .{});
    try testing.expect(by_files.failed);
    try testing.expectEqualStrings("path contains NUL byte", by_files.error_text);
}

test "file_query: reads symlink inside root to regular file" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try write_file(io, tmp.dir, "real.json", "{\"answer\": 42}");
    try tmp.dir.symLink(io, "real.json", "link.json", .{});

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const res = try file_query.execute(io, arena, tmp.dir, .{
        .table = .json,
        .path = "link.json",
    }, .{});
    try testing.expect(!res.failed);
    try testing.expectEqual(@as(usize, 1), res.files_scanned);
    try testing.expectEqual(@as(usize, 1), res.rows.len);
    try testing.expectEqualStrings("answer", res.rows[0].get("key").?.string);
    try testing.expectEqual(@as(i64, 42), res.rows[0].get("value").?.int);
}
