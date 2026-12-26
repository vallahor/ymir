const std = @import("std");
const testing = std.testing;
const dep_graph = @import("dep_graph.zig");
const file_query = @import("file_query.zig");
const import_config = @import("../syntax/import_config.zig");
const tree_module = @import("tree.zig");
const repo_query = @import("repo_query.zig");
const Store = @import("store.zig");
const Scout = @import("tool.zig").Scout;
const TreeFinder = @import("../syntax/tree_finder.zig");

fn write_file(io: std.Io, dir: std.Io.Dir, rel: []const u8, content: []const u8) !void {
    if (std.mem.lastIndexOfScalar(u8, rel, '/')) |slash| {
        try dir.createDirPath(io, rel[0..slash]);
    }
    try dir.writeFile(io, .{ .sub_path = rel, .data = content });
}

fn parse_json(arena: std.mem.Allocator, text: []const u8) !std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});
}

test "dep_graph: imports resolves paths and supports reverse deps, fan-in, fan-out" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try write_file(io, tmp.dir, "src/util.zig",
        \\const std = @import("std");
        \\pub fn helper() void {}
        \\
    );
    try write_file(io, tmp.dir, "src/main.zig",
        \\const std = @import("std");
        \\const util = @import("util.zig");
        \\const escape = @import("../../../etc/passwd");
        \\pub fn main() void { util.helper(); }
        \\
    );
    try write_file(io, tmp.dir, "web/lib.ts",
        \\export function greet() { return "hi"; }
        \\
    );
    try write_file(io, tmp.dir, "web/app.ts",
        \\import { greet } from "./lib";
        \\export * from "./lib";
        \\const fs = require("fs");
        \\greet();
        \\
    );
    try write_file(io, tmp.dir, "py/pkg/helpers.py", "def run(): pass\n");
    try write_file(io, tmp.dir, "py/pkg/main.py",
        \\import os
        \\from .helpers import run
        \\
    );
    try write_file(io, tmp.dir, "native/local.h", "#pragma once\n");
    try write_file(io, tmp.dir, "native/mod.c",
        \\#include <stdio.h>
        \\#include "local.h"
        \\
    );

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. All imports with resolved_path check
    const all = try dep_graph.execute(io, arena, tmp.dir, .{
        .table = .imports,
        .path = ".",
    }, .{});
    try testing.expect(!all.failed);
    try testing.expect(all.total >= 10);

    var resolved_zig = false;
    var resolved_ts = false;
    var resolved_py = false;
    var resolved_c = false;
    var escaped_blocked = false;
    for (all.rows) |r| {
        const target = r.get("target").?.string;
        const resolved = r.get("resolved_path").?.string;
        const path = r.get("path").?.string;
        if (std.mem.eql(u8, path, "src/main.zig") and std.mem.eql(u8, target, "util.zig")) {
            try testing.expectEqualStrings("src/util.zig", resolved);
            resolved_zig = true;
        }
        if (std.mem.eql(u8, path, "src/main.zig") and
            std.mem.eql(u8, target, "../../../etc/passwd"))
        {
            try testing.expectEqualStrings("", resolved);
            escaped_blocked = true;
        }
        if (std.mem.eql(u8, path, "web/app.ts") and std.mem.eql(u8, target, "./lib")) {
            try testing.expectEqualStrings("web/lib.ts", resolved);
            resolved_ts = true;
        }
        if (std.mem.eql(u8, path, "py/pkg/main.py") and std.mem.eql(u8, target, ".helpers")) {
            try testing.expectEqualStrings("py/pkg/helpers.py", resolved);
            resolved_py = true;
        }
        if (std.mem.eql(u8, path, "native/mod.c") and std.mem.eql(u8, target, "local.h")) {
            try testing.expectEqualStrings("native/local.h", resolved);
            resolved_c = true;
        }
    }
    try testing.expect(resolved_zig);
    try testing.expect(resolved_ts);
    try testing.expect(resolved_py);
    try testing.expect(resolved_c);
    try testing.expect(escaped_blocked);

    // 2. Reverse deps: who imports `src/util.zig`?
    const rev_where = try parse_json(arena,
        \\{ "resolved_path": "src/util.zig" }
    );
    const rev = try dep_graph.execute(io, arena, tmp.dir, .{
        .table = .imports,
        .path = "src/*.zig",
        .where = rev_where,
    }, .{});
    try testing.expectEqual(@as(usize, 1), rev.total);
    try testing.expectEqualStrings("src/main.zig", rev.rows[0].get("path").?.string);

    // 3. Fan-in by target (`std` is imported by both util.zig and main.zig)
    const fan_in = try dep_graph.execute(io, arena, tmp.dir, .{
        .table = .imports,
        .path = "src/*.zig",
        .group = &.{"target"},
        .agg = try parse_json(arena, "{\"count\": \"*\"}"),
        .order = &.{"-count"},
    }, .{});
    try testing.expectEqualStrings("std", fan_in.rows[0].get("target").?.string);
    try testing.expectEqual(@as(i64, 2), fan_in.rows[0].get("count").?.int);

    // 4. Fan-out by path (`src/main.zig` has 3 imports, `src/util.zig` has 1)
    const fan_out = try dep_graph.execute(io, arena, tmp.dir, .{
        .table = .imports,
        .path = "src/*.zig",
        .group = &.{"path"},
        .agg = try parse_json(arena, "{\"count\": \"*\"}"),
        .order = &.{"-count"},
    }, .{});
    try testing.expectEqualStrings("src/main.zig", fan_out.rows[0].get("path").?.string);
    try testing.expectEqual(@as(i64, 3), fan_out.rows[0].get("count").?.int);
}

test "dep_graph: callers supports glob, explicit files slice, and TOON fx2 grouped formatting" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try write_file(io, tmp.dir, "src/a.zig",
        \\pub fn run_a() void {
        \\    target_fn(1);
        \\    other_fn();
        \\}
        \\
    );
    try write_file(io, tmp.dir, "src/b.zig",
        \\pub fn run_b() void {
        \\    mod.target_fn(2);
        \\}
        \\
    );
    try write_file(io, tmp.dir, "src/c.zig",
        \\pub fn run_c() void {
        \\    target_fn(3);
        \\}
        \\
    );

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. Glob caller search with TOON/fx2 grouped header `"path"[n]{line,enclosing,snippet:raw}:`
    const res = try dep_graph.execute(io, arena, tmp.dir, .{
        .table = .callers,
        .path = "src/*.zig",
        .callee = "target_fn",
    }, .{});
    try testing.expect(!res.failed);
    try testing.expectEqual(@as(usize, 3), res.total);
    try testing.expect(std.mem.find(u8, res.text, "summary: 3 callers rows in 3 files") != null);
    const expected_hdr = "\"src/a.zig\"[1]{line,enclosing,snippet:raw}:";
    try testing.expect(std.mem.find(u8, res.text, expected_hdr) != null);
    try testing.expect(std.mem.find(u8, res.text, "\"src/b.zig\"[1]:") != null);
    try testing.expect(std.mem.find(u8, res.text, "run_a") != null);
    try testing.expect(std.mem.find(u8, res.text, "run_b") != null);

    // 2. Explicit `files` slice (qid pipelining) scans ONLY specified files
    const piped = try dep_graph.execute(io, arena, tmp.dir, .{
        .table = .callers,
        .files = &.{ "src/a.zig", "src/b.zig" },
        .callee = "target_fn",
    }, .{});
    try testing.expect(!piped.failed);
    try testing.expectEqual(@as(usize, 2), piped.files_scanned);
    try testing.expectEqual(@as(usize, 2), piped.total);

    // 3. JSON entry point + path traversal rejection
    const json_req = try parse_json(arena,
        \\{
        \\  "from": "callers",
        \\  "path": "src/*.zig",
        \\  "callee": "other_fn"
        \\}
    );
    const jres = try dep_graph.execute_json(io, arena, tmp.dir, null, json_req, .{});
    try testing.expect(!jres.failed);
    try testing.expectEqual(@as(usize, 1), jres.total);
    try testing.expectEqualStrings("other_fn", jres.rows[0].get("callee").?.string);
}

test "dep_graph: callers prefilter scans past files_max unrelated files" {
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "src");
    // Write 6 unrelated files that would exhaust files_max=3 without prefiltering.
    for (0..6) |i| {
        const name = try std.fmt.allocPrint(arena, "src/a_{d}.zig", .{i});
        try write_file(io, tmp.dir, name, "pub fn unrelated() void {}\n");
    }
    try write_file(io, tmp.dir, "src/z_caller.zig",
        \\const mod = @import("mod.zig");
        \\pub fn run() void {
        \\    mod.needle_fn();
        \\}
        \\
    );

    const res = try dep_graph.execute(io, arena, tmp.dir, .{
        .table = .callers,
        .path = "src",
        .callee = "needle_fn",
    }, .{ .files_max = 3 });
    try testing.expect(!res.failed);
    try testing.expectEqual(@as(usize, 1), res.total);
    try testing.expectEqualStrings("mod.needle_fn", res.rows[0].get("callee").?.string);
}

test "dep_graph: callers multi-callee prefilter and where contains without over-filtering" {
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "src");
    for (0..5) |i| {
        const name = try std.fmt.allocPrint(arena, "src/u_{d}.zig", .{i});
        try write_file(io, tmp.dir, name, "pub fn noise() void {}\n");
    }
    try write_file(io, tmp.dir, "src/x.zig",
        \\pub fn run() void {
        \\    mod.alpha_fn();
        \\    beta_fn();
        \\    gamma_prefix_call();
        \\}
        \\
    );

    const multi = try dep_graph.execute(io, arena, tmp.dir, .{
        .table = .callers,
        .path = "src",
        .callees = &.{ "alpha_fn", "beta_fn" },
    }, .{ .files_max = 3 });
    try testing.expect(!multi.failed);
    try testing.expectEqual(@as(usize, 2), multi.total);

    // where={callee={contains="gamma_prefix"}} must not be over-filtered by exact AST pushdown.
    const json_req = try std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        \\{
        \\  "from": "callers",
        \\  "path": "src",
        \\  "where": { "callee": { "contains": "gamma_prefix" } }
        \\}
    ,
        .{},
    );
    const sub = try dep_graph.execute_json(io, arena, tmp.dir, null, json_req, .{ .files_max = 3 });
    try testing.expect(!sub.failed);
    try testing.expectEqual(@as(usize, 1), sub.total);
    try testing.expectEqualStrings("gamma_prefix_call", sub.rows[0].get("callee").?.string);
}

test "dep_graph: a path list reads each root once and nothing else" {
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "a", "b/sub", "c" }) |dir| {
        try tmp.dir.createDirPath(io, dir);
        const name = try std.fmt.allocPrint(arena, "{s}/m.zig", .{dir});
        try write_file(io, tmp.dir, name, "const std = @import(\"std\");\n");
    }

    const Case = struct { []const u8, usize };
    for ([_]Case{
        .{ "{\"from\":\"imports\",\"path\":[\"a\",\"b\"]}", 2 },
        .{ "{\"from\":\"imports\",\"path\":[\"a\",\"b/sub/m.zig\"],\"glob\":\"*.zig\"}", 2 },
        .{ "{\"from\":\"imports\",\"path\":[\"b\",\"b/sub\"]}", 1 },
        .{ "{\"from\":\"imports\",\"path\":[\"a\",\"b\",\"c\"]}", 3 },
    }) |case| {
        errdefer std.debug.print("request: {s}\n", .{case[0]});
        const request = try std.json.parseFromSliceLeaky(std.json.Value, arena, case[0], .{});
        const res = try dep_graph.execute_json(io, arena, tmp.dir, null, request, .{});
        try testing.expect(!res.failed);
        try testing.expectEqual(case[1], res.total);
    }
}

test "dep_graph: a test_block filter on files with no test form drops no row and gives no error" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try write_file(io, tmp.dir, "m.go", "package m\n\nfunc TestMark() {\n\tmark()\n}\n");
    try write_file(io, tmp.dir, "m.kt", "fun run() {\n    mark()\n}\n");
    const Case = struct { []const u8, []const u8, usize };
    for ([_]Case{
        .{ "*.go", "false", 1 },
        .{ "*.go", "true", 0 },
        .{ "*.kt", "false", 1 },
        .{ "*.kt", "true", 0 },
    }) |case| {
        const text = try arena.print(
            \\{{"from":"callers","callee":"mark","glob":"{s}","where":{{"test_block":{s}}}}}
        , .{ case[0], case[1] });
        errdefer std.debug.print("request: {s}\n", .{text});
        const request = try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});
        const res = try dep_graph.execute_json(io, arena, tmp.dir, null, request, .{});
        errdefer std.debug.print("{s}\n", .{res.text});
        try testing.expect(!res.failed);
        try testing.expectEqual(case[2], res.total);
        try testing.expect(std.mem.find(u8, res.text, "test_block is false for") != null);
    }
}

test "dep_graph: callers and imports on grammar-less language report enclosing and fallback" {
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.createDirPath(io, "exact");
    try tmp.dir.writeFile(io, .{
        .sub_path = "src/App.kt",
        .data =
        \\import kotlin.io.println
        \\
        \\internal fun callerFn() {
        \\    targetFn(42)
        \\}
        \\
        ,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "exact/main.zig",
        .data =
        \\const std = @import("std");
        \\pub fn main() void {}
        \\
        ,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "exact/notes.txt",
        .data = "plain text file without imports\n",
    });

    const callers_res = try dep_graph.execute(io, arena, tmp.dir, .{
        .table = .callers,
        .path = "src",
        .callee = "targetFn",
    }, .{});
    try testing.expect(!callers_res.failed);
    try testing.expectEqual(@as(usize, 1), callers_res.total);
    try testing.expectEqualStrings("callerFn", callers_res.rows[0].get("enclosing").?.string);
    try testing.expect(std.mem.find(u8, callers_res.text, "fallback: 1 file used") != null);
    const block_note = "test_block is false for their rows";
    try testing.expect(std.mem.find(u8, callers_res.text, block_note) != null);
    try testing.expectEqual(false, callers_res.rows[0].get("test_block").?.boolean);

    const imp_res = try dep_graph.execute(io, arena, tmp.dir, .{
        .table = .imports,
        .path = "src",
    }, .{});
    try testing.expect(!imp_res.failed);
    try testing.expectEqual(@as(usize, 1), imp_res.total);
    try testing.expectEqualStrings("kotlin.io.println", imp_res.rows[0].get("target").?.string);
    try testing.expect(std.mem.find(u8, imp_res.text, "fallback: 1 file used") != null);

    // Grammar-less files that produce 0 rows must NOT mark tree-sitter results as approximate.
    const exact_imp = try dep_graph.execute(io, arena, tmp.dir, .{
        .table = .imports,
        .path = "exact",
    }, .{});
    try testing.expect(!exact_imp.failed);
    try testing.expectEqual(@as(usize, 1), exact_imp.total);
    try testing.expect(std.mem.find(u8, exact_imp.text, "fallback:") == null);
}

test "dep_graph: each pattern of a glob is read from path" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const source = "const core = @import(\"core\");\n";
    for ([_][]const u8{ "src/git", "src/log", "log" }) |folder| {
        try tmp.dir.createDirPath(io, folder);
        const file = try std.fmt.allocPrint(arena, "{s}/a.zig", .{folder});
        try tmp.dir.writeFile(io, .{ .sub_path = file, .data = source });
    }
    const cases = [_]struct { glob: []const u8, total: usize }{
        .{ .glob = "git/*.zig", .total = 1 },
        .{ .glob = "src/git/*.zig", .total = 1 },
        .{ .glob = "git/*.zig,log/*.zig", .total = 2 },
        .{ .glob = "*.zig,!git/*", .total = 1 },
        .{ .glob = "!git/*", .total = 1 },
    };
    for (cases) |case| {
        const args = try std.fmt.allocPrint(
            arena,
            "{{\"from\":\"imports\",\"path\":\"src\",\"glob\":\"{s}\"}}",
            .{case.glob},
        );
        const request = try std.json.parseFromSliceLeaky(std.json.Value, arena, args, .{});
        const res = try dep_graph.execute_json(io, arena, tmp.dir, null, request, .{});
        try testing.expect(!res.failed);
        try testing.expectEqual(case.total, res.total);
    }
}
test "dep_graph: glob, lang, full, and imports target prefilter" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.writeFile(io, .{
        .sub_path = "src/a.zig",
        .data =
        \\const core = @import("core");
        \\pub fn useCore() void { core.run(); }
        \\
        ,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "src/b.py",
        .data =
        \\import core
        \\def use_py():
        \\    core.run()
        \\
        ,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "src/other.zig",
        .data =
        \\const std = @import("std");
        \\pub fn nop() void {}
        \\
        ,
    });

    const json_val = try std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        "{\"from\":\"imports\",\"path\":\"src\",\"lang\":\"zig\"," ++
            "\"where\":{\"target\":\"core\"},\"full\":true}",
        .{},
    );
    const res = try dep_graph.execute_json(io, arena, tmp.dir, null, json_val, .{ .files_max = 2 });
    try testing.expect(!res.failed);
    try testing.expectEqual(@as(usize, 1), res.total);
    try testing.expectEqualStrings("src/a.zig", res.rows[0].get("path").?.string);

    const glob_val = try std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        "{\"from\":\"imports\",\"path\":\"src\",\"glob\":\"*.py\"}",
        .{},
    );
    const py_res = try dep_graph.execute_json(io, arena, tmp.dir, null, glob_val, .{});
    try testing.expect(!py_res.failed);
    try testing.expectEqual(@as(usize, 1), py_res.total);
    try testing.expectEqualStrings("src/b.py", py_res.rows[0].get("path").?.string);
}

test "dep_graph: imports exposes alias, flat negative ops, count_distinct, and scans >512 files" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "a_pad");
    try tmp.dir.createDirPath(io, "z_mod");
    try tmp.dir.createDirPath(io, "z_use");
    // Write 520 padding files alphabetically before z_use/ so default 512 cap would miss z_use/.
    var i: usize = 0;
    while (i < 520) : (i += 1) {
        const sub = try std.fmt.allocPrint(arena, "a_pad/f_{d:0>3}.zig", .{i});
        try tmp.dir.writeFile(io, .{ .sub_path = sub, .data = "pub fn n() void {}\n" });
    }
    try tmp.dir.writeFile(io, .{
        .sub_path = "z_mod/target.zig",
        .data = "pub fn run() void {}\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "z_use/prod.zig",
        .data = "const lua_t = @import(\"../z_mod/target.zig\");\n" ++
            "pub fn go() void { lua_t.run(); }\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "z_use/prod_test.zig",
        .data = "const t = @import(\"../z_mod/target.zig\");\ntest \"t\" { t.run(); }\n",
    });

    // 1. where on resolved_path scans past 512 files, excludes *_test.zig, and exposes alias.
    const imp_req = try std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        "{\"from\":\"imports\",\"path\":\".\",\"where\":{" ++
            "\"resolved_path\":{\"contains\":\"z_mod/target.zig\"}," ++
            "\"path\":{\"not_suffix\":\"_test.zig\",\"not_prefix\":\"z_mod/\"}" ++
            "},\"limit\":50}",
        .{},
    );
    const imp_res = try dep_graph.execute_json(io, arena, tmp.dir, null, imp_req, .{});
    try testing.expect(!imp_res.failed);
    try testing.expectEqual(@as(usize, 1), imp_res.total);
    try testing.expectEqualStrings("z_use/prod.zig", imp_res.rows[0].get("path").?.string);
    try testing.expectEqualStrings("lua_t", imp_res.rows[0].get("alias").?.string);

    // 2. group + count_distinct(path) works on imports.
    const agg_req = try std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        "{\"from\":\"imports\",\"path\":\"z_use\",\"group\":\"resolved_path\"," ++
            "\"agg\":{\"edges\":\"count\",\"files\":\"count_distinct(path)\"}}",
        .{},
    );
    const agg_res = try dep_graph.execute_json(io, arena, tmp.dir, null, agg_req, .{});
    try testing.expect(!agg_res.failed);
    try testing.expectEqual(@as(usize, 1), agg_res.rows.len);
    try testing.expectEqual(@as(i64, 2), agg_res.rows[0].get("edges").?.int);
    try testing.expectEqual(@as(i64, 2), agg_res.rows[0].get("files").?.int);
}

test "dep_graph: bash command callers via AST" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "lib");
    try tmp.dir.createDirPath(io, "bin");
    try tmp.dir.writeFile(io, .{
        .sub_path = "lib/retry.sh",
        .data = "#!/bin/sh\ncompute_backoff() {\n  echo \"$1\"\n}\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "bin/deploy.sh",
        .data = "#!/bin/sh\ndeploy_wait() {\n  compute_backoff \"$1\" 3\n}\n",
    });

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const res = try dep_graph.execute(io, arena, tmp.dir, .{
        .table = .callers,
        .path = ".",
        .callee = "compute_backoff",
    }, .{});
    try testing.expect(!res.failed);
    try testing.expectEqual(@as(usize, 1), res.total);
    try testing.expectEqualStrings("bin/deploy.sh", res.rows[0].get("path").?.string);
    try testing.expectEqual(@as(i64, 3), res.rows[0].get("line").?.int);
}

test "dep_graph: a module name resolves to the root file that build.zig gives" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try write_file(io, tmp.dir, "build.zig",
        \\pub fn build(b: *std.Build) void {
        \\    const ymui = b.createModule(.{ .root_source_file = b.path("ui/ymui/root.zig") });
        \\    app.addImport("ymui", ymui);
        \\    const gone = b.createModule(.{ .root_source_file = b.path("ui/gone.zig") });
        \\    app.addImport("gone", gone);
        \\}
        \\
    );
    try write_file(io, tmp.dir, "ui/ymui/root.zig", "pub fn draw() void {}\n");
    try write_file(io, tmp.dir, "ui/app/main.zig",
        \\const std = @import("std");
        \\const ymui = @import("ymui");
        \\const gone = @import("gone");
        \\
    );
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const res = try dep_graph.execute(io, arena_state.allocator(), tmp.dir, .{
        .table = .imports,
        .path = "ui/app",
    }, .{});
    try testing.expect(!res.failed);
    try testing.expectEqual(3, res.rows.len);
    for (res.rows) |row| {
        const target = row.get("target").?.string;
        const wanted = if (std.mem.eql(u8, target, "ymui")) "ui/ymui/root.zig" else "";
        try testing.expectEqualStrings(wanted, row.get("resolved_path").?.string);
    }
}

test "dep_graph: a module root outside the project does not resolve" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The file exists, so only the confinement can refuse it.
    try write_file(io, tmp.dir, "outside.zig", "pub fn leak() void {}\n");
    const outside = try tmp.dir.realPathFileAlloc(io, "outside.zig", arena);
    try write_file(io, tmp.dir, "repo/build.zig", try arena.print(
        \\pub fn build(b: *std.Build) void {{
        \\    app.addImport("up", b.createModule(.{{
        \\        .root_source_file = b.path("../outside.zig"),
        \\    }}));
        \\    app.addImport("full", b.createModule(.{{ .root_source_file = b.path("{s}") }}));
        \\}}
        \\
    , .{outside}));
    try write_file(io, tmp.dir, "repo/src/main.zig",
        \\const up = @import("up");
        \\const full = @import("full");
        \\
    );
    var repo = try tmp.dir.openDir(io, "repo", .{ .iterate = true });
    defer repo.close(io);
    const res = try dep_graph.execute(io, arena, repo, .{ .table = .imports, .path = "src" }, .{});
    try testing.expect(!res.failed);
    try testing.expectEqual(2, res.rows.len);
    for (res.rows) |row| {
        try testing.expectEqualStrings("", row.get("resolved_path").?.string);
    }
}

test "dep_graph: imports emit module + totals, callers emit test_block, calls resolve Lua aliases" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.writeFile(io, .{
        .sub_path = "src/helper.zig",
        .data = "pub fn work() void {}\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "src/main.zig",
        .data =
        \\const std = @import("std");
        \\const helper = @import("helper.zig");
        \\pub fn run() void {
        \\    helper.work();
        \\}
        \\
        ,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "src/main_test.zig",
        .data =
        \\const helper = @import("helper.zig");
        \\test "helper" {
        \\    helper.work();
        \\}
        \\
        ,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "src/init.lua",
        .data =
        \\local map = vim.keymap.set
        \\local api = vim.api
        \\map("n", "<leader>x", function()
        \\  api.nvim_create_autocmd("BufEnter", {})
        \\  buf:set_lines(0, 1)
        \\end)
        \\
        ,
    });

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const imp_res = try dep_graph.execute(io, arena, tmp.dir, .{
        .table = .imports,
        .path = "src",
        .group = &.{"module"},
        .agg = null,
        .limit = 1,
    }, .{});
    try testing.expect(!imp_res.failed);
    try testing.expectEqual(@as(usize, 3), imp_res.totals_rows);
    try testing.expectEqual(@as(usize, 2), imp_res.totals_files);
    try testing.expect(!imp_res.scan_truncated);
    try testing.expect(std.mem.find(u8, imp_res.text, "(truncated)") == null);

    const callers_res = try dep_graph.execute(io, arena, tmp.dir, .{
        .table = .callers,
        .path = "src",
        .callee = "work",
    }, .{});
    try testing.expect(!callers_res.failed);
    try testing.expectEqual(@as(usize, 2), callers_res.totals_rows);
    try testing.expectEqual(@as(usize, 2), callers_res.totals_files);
    var saw_prod = false;
    var saw_test = false;
    for (callers_res.rows) |row| {
        if (std.mem.eql(u8, row.get("path").?.string, "src/main.zig")) {
            try testing.expect(!row.get("test_block").?.boolean);
            saw_prod = true;
        }
        if (std.mem.eql(u8, row.get("path").?.string, "src/main_test.zig")) {
            try testing.expect(row.get("test_block").?.boolean);
            saw_test = true;
        }
    }
    try testing.expect(saw_prod and saw_test);

    const universal = @import("../syntax/universal.zig");
    const parts = universal.split_callee_parts("buf:set_lines");
    try testing.expectEqualStrings("buf", parts.receiver);
    try testing.expectEqualStrings("set_lines", parts.leaf);

    const lua_src =
        \\local map = vim.keymap.set
        \\local api = vim.api
        \\local autocmd = api.nvim_create_autocmd
        \\map("n", "a", "b")
        \\autocmd("BufEnter", {})
    ;
    var parser: universal.ReusedParser = .{};
    defer parser.deinit();
    const tree = parser.parse(.lua, lua_src, null).?;
    defer @import("../syntax/ts.zig").ts_tree_delete(tree);
    const calls = try universal.extract_calls(arena, "src/init.lua", lua_src, tree, &.{});
    try testing.expectEqual(@as(usize, 2), calls.len);
    try testing.expectEqualStrings("vim.keymap.set", calls[0].resolved_callee);
    try testing.expectEqualStrings("vim.api.nvim_create_autocmd", calls[1].resolved_callee);
}
fn into_summary(arena: std.mem.Allocator, dir: std.Io.Dir, request: []const u8) !struct {
    failed: bool,
    text: []const u8,
    rows_text: []const u8,
    note: []const u8,
    rows: []const dep_graph.Row,
} {
    const json = try parse_json(arena, request);
    const result = try dep_graph.execute_json(testing.io, arena, dir, null, json, .{});
    if (result.failed) {
        return .{ .failed = true, .text = result.text, .rows_text = "", .note = "", .rows = &.{} };
    }
    var out: std.ArrayList(u8) = .empty;
    for (result.rows) |row| {
        if (row.get("name")) |name| {
            const via = row.get("via").?.string;
            const target = row.get("target").?;
            try out.print(arena, "{s} {d} {s} {s}\n", .{
                name.string,
                row.get("line").?.int,
                via,
                if (target == .string) target.string else "nil",
            });
        } else if (row.get("via")) |via| {
            const target = row.get("target").?;
            try out.print(arena, "{s} {s}\n", .{
                via.string,
                if (target == .string) target.string else "nil",
            });
        } else {
            try out.print(arena, "{s}\n", .{row.get("resolved_path").?.string});
        }
    }
    return .{
        .failed = false,
        .text = result.text,
        .rows_text = out.items,
        .note = result.test_note,
        .rows = result.rows,
    };
}

test "dep_graph: symbols into covers all via kinds, refs, imports, where, agg, errors" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. TypeScript: import, type (param & local), chain, unproved, refs, imports, where/agg.
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try write_file(testing.io, tmp.dir, "kit/box.ts",
            \\export class Box {
            \\  static make(): Box { return new Box(); }
            \\  pack() {}
            \\}
            \\export function helper() {}
            \\export function shared() {}
            \\export function unique_fn() {}
            \\
        );
        try write_file(testing.io, tmp.dir, "other.ts", "export function shared() {}\n");
        try write_file(testing.io, tmp.dir, "app.ts",
            \\import { helper as h, Box } from "./kit/box";
            \\import * as kit from "./kit/box";
            \\import { extFn } from "external_pkg";
            \\function run(box: Box, other: kit.Box, anyVal, obj) {
            \\  h();
            \\  kit.helper();
            \\  Box.make().pack();
            \\  box.pack();
            \\  other.pack();
            \\  anyVal.pack();
            \\  anyVal.shared();
            \\  extFn();
            \\  const local: Box = anyVal;
            \\  local.pack();
            \\  obj.h = 1;
            \\  return h;
            \\}
            \\
        );

        const calls = try into_summary(
            arena,
            tmp.dir,
            "{\"from\":\"calls\",\"path\":\"app.ts\",\"into\":\"kit\"}",
        );
        try testing.expect(!calls.failed);
        try testing.expect(std.mem.find(u8, calls.rows_text, "import kit/box.helper\n") != null);
        try testing.expect(std.mem.find(u8, calls.rows_text, "import Box.make\n") != null);
        try testing.expect(std.mem.find(u8, calls.rows_text, "chain Box.pack\n") != null);
        try testing.expect(std.mem.find(u8, calls.rows_text, "type Box.pack\n") != null);
        // `anyVal.shared()` is ambiguous (kit/box.ts & other.ts): no row, reported in footer.
        try testing.expect(std.mem.find(u8, calls.rows_text, "shared") == null);
        try testing.expect(std.mem.find(u8, calls.note, "into: calls with no row") != null);
        try testing.expect(std.mem.find(u8, calls.note, "shared") != null);

        // Pushdown where on `via` and `target`.
        const via_chain = try into_summary(
            arena,
            tmp.dir,
            "{\"from\":\"calls\",\"path\":\"app.ts\",\"into\":\"kit\"," ++
                "\"where\":{\"via\":\"chain\"}}",
        );
        try testing.expect(!via_chain.failed);
        try testing.expectEqualStrings("chain Box.pack\n", via_chain.rows_text);

        const by_target = try into_summary(
            arena,
            tmp.dir,
            "{\"from\":\"calls\",\"path\":\"app.ts\",\"into\":\"kit\"," ++
                "\"where\":{\"target\":\"kit/box.helper\"}}",
        );
        try testing.expect(!by_target.failed);
        try testing.expectEqual(@as(usize, 2), by_target.rows.len);

        // Pushdown agg on `target`.
        const agg_json = try parse_json(
            arena,
            "{\"from\":\"calls\",\"path\":\"app.ts\",\"into\":\"kit\"," ++
                "\"group\":[\"target\"],\"agg\":{\"n\":\"count\"}}",
        );
        const agg_res = try dep_graph.execute_json(testing.io, arena, tmp.dir, null, agg_json, .{});
        try testing.expect(!agg_res.failed);
        try testing.expect(agg_res.rows.len >= 3);

        // `imports` with `into`.
        const imps = try into_summary(arena, tmp.dir, "{\"from\":\"imports\",\"into\":\"kit\"}");
        try testing.expect(!imps.failed);
        try testing.expectEqualStrings("kit/box.ts\nkit/box.ts\n", imps.rows_text);

        // `refs` with `into`: `h` in `return h` is included, `obj.h` member access is excluded.
        const refs = try into_summary(
            arena,
            tmp.dir,
            "{\"from\":\"refs\",\"path\":\"app.ts\",\"into\":\"kit\"}",
        );
        try testing.expect(!refs.failed);
        try testing.expect(
            std.mem.find(u8, refs.rows_text, "h 16 import kit/box.helper\n") != null,
        );
        try testing.expect(std.mem.find(u8, refs.rows_text, "h 15 ") == null);

        // Unknown `into` path returns error naming it.
        const bad = try into_summary(
            arena,
            tmp.dir,
            "{\"from\":\"calls\",\"into\":\"no_such_dir\"}",
        );
        try testing.expect(bad.failed);
        try testing.expect(std.mem.find(u8, bad.text, "no_such_dir") != null);

        // Plain `imports` without `into` has no `via` column.
        const plain_json = try parse_json(arena, "{\"from\":\"imports\",\"path\":\"app.ts\"}");
        const plain = try dep_graph.execute_json(testing.io, arena, tmp.dir, null, plain_json, .{});
        try testing.expect(!plain.failed);
        try testing.expect(plain.rows.len >= 2);
        try testing.expectEqual(@as(?dep_graph.CellValue, null), plain.rows[0].get("via"));
    }

    // 2. Zig: import, type, chain, test_block, glob, and single-file `into`.
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try write_file(testing.io, tmp.dir, "kit/box.zig",
            \\pub const Box = struct {
            \\    pub fn make() Box { return .{}; }
            \\    pub fn pack(_: Box) void {}
            \\};
            \\pub fn helper() void {}
            \\
        );
        try write_file(testing.io, tmp.dir, "app.zig",
            \\const kit = @import("kit/box.zig");
            \\const Box = kit.Box;
            \\pub fn run(box: *const kit.Box) void {
            \\    kit.helper();
            \\    Box.make().pack();
            \\    box.pack();
            \\}
            \\test "in test" {
            \\    kit.helper();
            \\}
            \\
        );
        const res = try into_summary(
            arena,
            tmp.dir,
            "{\"from\":\"calls\",\"path\":\"app.zig\",\"into\":\"kit/box.zig\"}",
        );
        try testing.expect(!res.failed);
        try testing.expect(std.mem.find(u8, res.rows_text, "import kit/box.helper\n") != null);
        try testing.expect(std.mem.find(u8, res.rows_text, "chain Box.pack\n") != null);
        try testing.expect(std.mem.find(u8, res.rows_text, "type Box.pack\n") != null);
        var saw_prod = false;
        var saw_test = false;
        for (res.rows) |row| {
            const tb = row.get("test_block").?.boolean;
            if (tb) saw_test = true else saw_prod = true;
        }
        try testing.expect(saw_prod and saw_test);
    }

    // 3. Python: import, type, chain.
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try write_file(testing.io, tmp.dir, "kit/box.py",
            \\class Box:
            \\    def pack(self):
            \\        pass
            \\def helper():
            \\    pass
            \\
        );
        try write_file(testing.io, tmp.dir, "app.py",
            \\from .kit.box import helper as h, Box
            \\def run(item: Box):
            \\    h()
            \\    Box().pack()
            \\    item.pack()
            \\
        );
        const py = try into_summary(
            arena,
            tmp.dir,
            "{\"from\":\"calls\",\"path\":\"app.py\",\"into\":\"kit\"}",
        );
        try testing.expect(!py.failed);
        try testing.expect(std.mem.find(u8, py.rows_text, "import kit/box.helper\n") != null);
        try testing.expect(std.mem.find(u8, py.rows_text, "chain Box.pack\n") != null);
        try testing.expect(std.mem.find(u8, py.rows_text, "type Box.pack\n") != null);
    }

    // 4. TSX refs (JSX tag + value ref).
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try write_file(testing.io, tmp.dir, "kit/ui.tsx",
            \\export function Widget() { return null; }
            \\export function click_only() {}
            \\
        );
        try write_file(testing.io, tmp.dir, "page.tsx",
            \\import { Widget, click_only } from "./kit/ui";
            \\export const Page = () => <Widget onClick={click_only} />;
            \\
        );
        const refs = try into_summary(
            arena,
            tmp.dir,
            "{\"from\":\"refs\",\"path\":\"page.tsx\",\"into\":\"kit\"}",
        );
        try testing.expect(!refs.failed);
        try testing.expect(
            std.mem.find(u8, refs.rows_text, "Widget 2 import kit/ui.Widget\n") != null,
        );
        try testing.expect(
            std.mem.find(u8, refs.rows_text, "click_only 2 import kit/ui.click_only\n") != null,
        );
    }

    // 5. via=name (sole def in repo) and via=text (no grammar).
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try write_file(testing.io, tmp.dir, "kit/box.go",
            \\package kit
            \\func SoleFn() {}
            \\func SharedFn() {}
            \\
        );
        try write_file(
            testing.io,
            tmp.dir,
            "other/other.go",
            "package other\nfunc SharedFn() {}\n",
        );
        try write_file(testing.io, tmp.dir, "app.go",
            \\package main
            \\import "example.com/app/kit"
            \\func main() {
            \\    kit.SoleFn()
            \\    kit.SharedFn()
            \\}
            \\
        );
        const sole_res = try into_summary(
            arena,
            tmp.dir,
            "{\"from\":\"calls\",\"path\":\".\",\"into\":\"kit\"}",
        );
        try testing.expect(!sole_res.failed);
        try testing.expect(std.mem.find(u8, sole_res.rows_text, "name kit/box.SoleFn\n") != null);
        try testing.expect(std.mem.find(u8, sole_res.rows_text, "SharedFn") == null);
        try testing.expect(std.mem.find(u8, sole_res.note, "SharedFn") != null);
        // Narrowed path does not scan the whole repository, so via=name is not claimed.
        const narrow_res = try into_summary(
            arena,
            tmp.dir,
            "{\"from\":\"calls\",\"path\":\"app.go\",\"into\":\"kit\"}",
        );
        try testing.expect(!narrow_res.failed);
        try testing.expect(std.mem.find(u8, narrow_res.rows_text, "SoleFn") == null);
        try testing.expect(std.mem.find(u8, narrow_res.note, "SoleFn") != null);
    }

    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try write_file(
            testing.io,
            tmp.dir,
            "kit/box.kt",
            "fun sole_kt() {}\nfun shared_kt() {}\n",
        );
        try write_file(testing.io, tmp.dir, "other.kt", "fun shared_kt() {}\n");
        try write_file(
            testing.io,
            tmp.dir,
            "app.kt",
            "fun run() {\n    sole_kt()\n    shared_kt()\n}\n",
        );
        const kt = try into_summary(
            arena,
            tmp.dir,
            "{\"from\":\"calls\",\"path\":\".\",\"into\":\"kit\"}",
        );
        try testing.expect(!kt.failed);
        try testing.expect(std.mem.find(u8, kt.rows_text, "text kit/box.sole_kt\n") != null);
        try testing.expect(std.mem.find(u8, kt.rows_text, "text nil\n") != null);
        try testing.expect(
            std.mem.find(u8, kt.note, "via=\"text\", not proved, no grammar:") != null,
        );
        try testing.expect(std.mem.find(u8, kt.note, "kotlin") != null);
    }
    // Unproved receiver object and side-effect imports must not produce via=import guesses.
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try write_file(testing.io, tmp.dir, "kit/store.ts",
            \\export class Store {
            \\  save() {}
            \\}
            \\export const api = {};
            \\
        );
        try write_file(testing.io, tmp.dir, "kit/setup.ts",
            \\export function boot() {}
            \\export function ping() {}
            \\
        );
        try write_file(
            testing.io,
            tmp.dir,
            "ext.ts",
            "export function boot() {}\n",
        );
        try write_file(testing.io, tmp.dir, "app.ts",
            \\import { api } from "./kit/store";
            \\import "./kit/setup";
            \\import { boot } from "./ext";
            \\export function run() {
            \\  api.save();
            \\  boot();
            \\  ping();
            \\}
            \\
        );
        const res = try into_summary(
            arena,
            tmp.dir,
            "{\"from\":\"calls\",\"path\":\"app.ts\",\"into\":\"kit\"}",
        );
        try testing.expect(!res.failed);
        try testing.expectEqual(@as(usize, 0), res.rows_text.len);
        try testing.expect(std.mem.find(u8, res.note, "save") != null);
    }
    // Container types, call args, 3-link chains, same-file calls, and execute_json into= validation.
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try write_file(testing.io, tmp.dir, "kit/store.ts",
            \\export class Store {
            \\  static make() { return new Store(); }
            \\  items() { return []; }
            \\  pack() {}
            \\  find() {}
            \\}
            \\export function local_helper() {}
            \\export function run_inside() {
            \\  local_helper();
            \\}
            \\
        );
        try write_file(testing.io, tmp.dir, "other.ts",
            \\export function local_helper() {}
            \\export function pack() {}
            \\export function find() {}
            \\
        );
        try write_file(testing.io, tmp.dir, "app.ts",
            \\import { Store } from "./kit/store";
            \\declare function take(x: unknown, y: unknown): void;
            \\export function run(stores: Store[], single: Store, raw: unknown) {
            \\  stores.find();
            \\  single.find();
            \\  take(raw, Store);
            \\  (raw as any).find();
            \\  Store.make().pack();
            \\  Store.make().items().pack();
            \\}
            \\
        );
        const app_res = try into_summary(
            arena,
            tmp.dir,
            "{\"from\":\"calls\",\"path\":\"app.ts\",\"into\":\"kit\"}",
        );
        try testing.expect(!app_res.failed);
        // Only single.find() (via=type), two Store.make() (via=import), Store.make().pack() (via=chain),
        // and Store.make().items() (via=chain) are proved; stores.find() and 3-link .pack() are omitted.
        try testing.expect(std.mem.find(u8, app_res.rows_text, "type Store.find\n") != null);
        try testing.expect(std.mem.find(u8, app_res.rows_text, "chain Store.pack\n") != null);
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, app_res.rows_text, "Store.find\n"));
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, app_res.rows_text, "Store.pack\n"));
        try testing.expect(std.mem.find(u8, app_res.note, "find") != null);
        try testing.expect(std.mem.find(u8, app_res.note, "pack") != null);

        // Same-file bare call inside into resolves with via=import even when another file defines the name.
        const inside_res = try into_summary(
            arena,
            tmp.dir,
            "{\"from\":\"calls\",\"path\":\"kit/store.ts\",\"into\":\"kit\"}",
        );
        try testing.expect(!inside_res.failed);
        try testing.expect(std.mem.find(u8, inside_res.rows_text, "import kit/store.local_helper\n") != null);

        // execute_json rejects invalid into= types and unsupported from kinds.
        const bad_kind = try into_summary(
            arena,
            tmp.dir,
            "{\"from\":\"defs\",\"path\":\".\",\"into\":\"kit\"}",
        );
        try testing.expect(bad_kind.failed);
        const bad_type = try into_summary(
            arena,
            tmp.dir,
            "{\"from\":\"calls\",\"path\":\".\",\"into\":123}",
        );
        try testing.expect(bad_type.failed);
    }
    // Go slice and map container types must not type the variable as the element type.
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try write_file(testing.io, tmp.dir, "kit/box.go",
            \\package kit
            \\type Box struct{}
            \\func (b *Box) Pack() {}
            \\func run(boxes []Box, by_key map[string]Box, one *Box, raw any) {
            \\    _ = raw.(Box)
            \\    raw.Pack()
            \\    boxes.Pack()
            \\    by_key.Pack()
            \\    one.Pack()
            \\}
            \\
        );
        try write_file(testing.io, tmp.dir, "other/other.go",
            \\package other
            \\type Other struct{}
            \\func (o *Other) Pack() {}
            \\
        );
        const go_res = try into_summary(
            arena,
            tmp.dir,
            "{\"from\":\"calls\",\"path\":\"kit/box.go\",\"into\":\"kit\"}",
        );
        try testing.expect(!go_res.failed);
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, go_res.rows_text, "type Box.Pack\n"));
        try testing.expect(std.mem.find(u8, go_res.note, "Pack") != null);
    }
    // Nested function and lambda parameter types must not leak to outer untyped variables.
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try write_file(testing.io, tmp.dir, "kit/box.ts",
            \\export class Box {
            \\  pack() {}
            \\}
            \\
        );
        try write_file(testing.io, tmp.dir, "other.ts",
            \\export class Other {
            \\  pack() {}
            \\}
            \\
        );
        try write_file(testing.io, tmp.dir, "app.ts",
            \\import { Box } from "./kit/box";
            \\export function outer(x, items) {
            \\  function inner(x: Box) {
            \\    x.pack();
            \\  }
            \\  items.forEach((x: Box) => {
            \\    x.pack();
            \\  });
            \\  items.forEach(item => {
            \\    const x: Box = item.box;
            \\    x.pack();
            \\  });
            \\  x.pack();
            \\}
            \\
        );
        const res = try into_summary(
            arena,
            tmp.dir,
            "{\"from\":\"calls\",\"path\":\"app.ts\",\"into\":\"kit\"}",
        );
        try testing.expect(!res.failed);
        // Only the three inner typed calls (`inner`, parenthesized arrow, and
        // bare-parameter arrow callback) resolve; outer `x.pack()` stays unproved.
        try testing.expectEqual(@as(usize, 3), std.mem.count(u8, res.rows_text, "type Box.pack\n"));
        try testing.expect(std.mem.find(u8, res.note, "pack") != null);
    }
    // Class field type must not leak to an untyped same-name method parameter.
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try write_file(testing.io, tmp.dir, "kit/box.ts",
            \\export class Box {
            \\  pack() {}
            \\}
            \\
        );
        try write_file(testing.io, tmp.dir, "app.ts",
            \\import { Box } from "./kit/box";
            \\export class Job {
            \\  box: Box;
            \\  run(box) {
            \\    box.pack();
            \\  }
            \\}
            \\
        );
        const res = try into_summary(
            arena,
            tmp.dir,
            "{\"from\":\"calls\",\"path\":\"app.ts\",\"into\":\"kit\"}",
        );
        try testing.expect(!res.failed);
        try testing.expectEqual(@as(usize, 0), std.mem.count(u8, res.rows_text, "type Box.pack\n"));
        try testing.expect(std.mem.find(u8, res.note, "pack") != null);
    }
    // Barrel re-export must not match a different file's definition via=import or via=name.
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try write_file(testing.io, tmp.dir, "kit/index.ts",
            \\export { ping } from "./real";
            \\
        );
        try write_file(testing.io, tmp.dir, "kit/other.ts",
            \\export function ping() {}
            \\
        );
        try write_file(testing.io, tmp.dir, "app.ts",
            \\import { ping } from "./kit/index";
            \\export function run() {
            \\  ping();
            \\}
            \\
        );
        const narrow = try into_summary(
            arena,
            tmp.dir,
            "{\"from\":\"calls\",\"path\":\"app.ts\",\"into\":\"kit\"}",
        );
        try testing.expect(!narrow.failed);
        try testing.expectEqual(@as(usize, 0), narrow.rows_text.len);
        try testing.expect(std.mem.find(u8, narrow.note, "ping") != null);

        const whole = try into_summary(
            arena,
            tmp.dir,
            "{\"from\":\"calls\",\"path\":\".\",\"into\":\"kit\"}",
        );
        try testing.expect(!whole.failed);
        try testing.expectEqual(@as(usize, 0), whole.rows_text.len);
        try testing.expect(std.mem.find(u8, whole.note, "ping") != null);
    }
}

test "dep_graph: cross-language imports, D8 is_external, folders, and dynamic zon overrides" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. Go: go.mod module prefix -> package folder, resolved_dir == resolved_path, into=
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try write_file(io, tmp.dir, "go.mod", "module example.com/app\n\ngo 1.22\n");
        try write_file(io, tmp.dir, "pkg/kit/pack.go",
            \\package kit
            \\func Pack() int { return 1 }
            \\
        );
        try write_file(io, tmp.dir, "pkg/kit/sub/other.go",
            \\package sub
            \\func Pack() int { return 2 }
            \\
        );
        try write_file(io, tmp.dir, "cmd/main.go",
            \\package main
            \\import (
            \\    "fmt"
            \\    k "example.com/app/pkg/kit"
            \\)
            \\func main() { fmt.Println(k.Pack()) }
            \\
        );
        const res = try dep_graph.execute(io, arena, tmp.dir, .{
            .table = .imports,
            .path = "cmd/main.go",
        }, .{});
        try testing.expect(!res.failed);
        try testing.expectEqual(@as(usize, 2), res.total);
        var saw_kit = false;
        var saw_fmt = false;
        for (res.rows) |r| {
            const target = r.get("target").?.string;
            if (std.mem.eql(u8, target, "example.com/app/pkg/kit")) {
                try testing.expectEqualStrings("pkg/kit", r.get("resolved_path").?.string);
                try testing.expectEqualStrings("pkg/kit", r.get("resolved_dir").?.string);
                try testing.expectEqualStrings("k", r.get("alias").?.string);
                try testing.expect(!r.get("is_external").?.boolean);
                saw_kit = true;
            } else if (std.mem.eql(u8, target, "fmt")) {
                try testing.expectEqualStrings("", r.get("resolved_path").?.string);
                try testing.expect(r.get("is_external").?.boolean);
                saw_fmt = true;
            }
        }
        try testing.expect(saw_kit and saw_fmt);

        const into_res = try into_summary(
            arena,
            tmp.dir,
            "{\"from\":\"calls\",\"path\":\"cmd/main.go\",\"into\":\"pkg/kit\"}",
        );
        try testing.expect(!into_res.failed);
        const hit_pack = std.mem.find(u8, into_res.rows_text, "import pkg/kit/pack.Pack\n");
        try testing.expect(hit_pack != null);
        try testing.expect(std.mem.find(u8, into_res.rows_text, "sub/other") == null);
    }

    // 2. Rust: Cargo.toml + crate::/super::/self:: + use ... as alias + D8 + into=
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try write_file(io, tmp.dir, "Cargo.toml",
            \\[package]
            \\name = "demo-app"
            \\version = "0.1.0"
            \\
        );
        try write_file(io, tmp.dir, "src/lib.rs", "pub mod kit;\npub mod sub;\n");
        try write_file(io, tmp.dir, "src/kit.rs", "pub fn pack() -> i32 { 1 }\n");
        try write_file(io, tmp.dir, "src/sub/mod.rs",
            \\pub mod child;
            \\use crate::kit::pack as p;
            \\use self::child::work;
            \\use crate::missing::nope;
            \\pub fn entry() { p(); work(); }
            \\
        );
        try write_file(io, tmp.dir, "src/sub/child.rs",
            \\use super::entry;
            \\use demo_app::kit::pack;
            \\pub fn work() { entry(); pack(); }
            \\
        );
        const res = try dep_graph.execute(io, arena, tmp.dir, .{
            .table = .imports,
            .path = "src/sub",
        }, .{});
        try testing.expect(!res.failed);
        var saw_crate = false;
        var saw_self = false;
        var saw_super = false;
        var saw_pkg = false;
        var saw_missing = false;
        for (res.rows) |r| {
            const target = r.get("target").?.string;
            const resolved = r.get("resolved_path").?.string;
            const is_ext = r.get("is_external").?.boolean;
            if (std.mem.eql(u8, target, "crate::kit::pack")) {
                try testing.expectEqualStrings("src/kit.rs", resolved);
                try testing.expectEqualStrings("p", r.get("alias").?.string);
                try testing.expect(!is_ext);
                saw_crate = true;
            } else if (std.mem.eql(u8, target, "self::child::work")) {
                try testing.expectEqualStrings("src/sub/child.rs", resolved);
                try testing.expect(!is_ext);
                saw_self = true;
            } else if (std.mem.eql(u8, target, "super::entry")) {
                try testing.expectEqualStrings("src/sub/mod.rs", resolved);
                try testing.expect(!is_ext);
                saw_super = true;
            } else if (std.mem.eql(u8, target, "demo_app::kit::pack")) {
                try testing.expectEqualStrings("src/kit.rs", resolved);
                try testing.expect(!is_ext);
                saw_pkg = true;
            } else if (std.mem.eql(u8, target, "crate::missing::nope")) {
                try testing.expectEqualStrings("", resolved);
                try testing.expect(!is_ext);
                saw_missing = true;
            }
        }
        try testing.expect(saw_crate and saw_self and saw_super and saw_pkg and saw_missing);

        const into_res = try into_summary(
            arena,
            tmp.dir,
            "{\"from\":\"calls\",\"path\":\"src/sub/mod.rs\",\"into\":\"src/kit.rs\"}",
        );
        try testing.expect(!into_res.failed);
        try testing.expect(std.mem.find(u8, into_res.rows_text, "import src/kit.pack\n") != null);
    }

    // 3. Python: absolute dotted module + import x as y + missing relative import D8
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try write_file(io, tmp.dir, "pkg/__init__.py", "");
        try write_file(io, tmp.dir, "pkg/util.py", "def run(): pass\n");
        try write_file(io, tmp.dir, "pkg/app.py",
            \\import os
            \\import pkg.util as u
            \\from .missing import nope
            \\
        );
        const res = try dep_graph.execute(io, arena, tmp.dir, .{
            .table = .imports,
            .path = "pkg/app.py",
        }, .{});
        try testing.expect(!res.failed);
        var saw_os = false;
        var saw_util = false;
        var saw_missing = false;
        for (res.rows) |r| {
            const target = r.get("target").?.string;
            if (std.mem.eql(u8, target, "os")) {
                try testing.expectEqualStrings("", r.get("resolved_path").?.string);
                try testing.expect(r.get("is_external").?.boolean);
                saw_os = true;
            } else if (std.mem.eql(u8, target, "pkg.util")) {
                try testing.expectEqualStrings("pkg/util.py", r.get("resolved_path").?.string);
                try testing.expectEqualStrings("u", r.get("alias").?.string);
                try testing.expect(!r.get("is_external").?.boolean);
                saw_util = true;
            } else if (std.mem.eql(u8, target, ".missing")) {
                try testing.expectEqualStrings("", r.get("resolved_path").?.string);
                try testing.expect(!r.get("is_external").?.boolean);
                saw_missing = true;
            }
        }
        try testing.expect(saw_os and saw_util and saw_missing);
    }

    // 4. TS/JS: D8 missing relative + tsconfig.json paths + package.json imports + import * as x
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try write_file(io, tmp.dir, "tsconfig.json",
            \\{
            \\  "compilerOptions": {
            \\    "baseUrl": ".",
            \\    "paths": {
            \\      "@/*": ["src/*"]
            \\    }
            \\  }
            \\}
            \\
        );
        try write_file(io, tmp.dir, "package.json",
            \\{
            \\  "name": "web-demo",
            \\  "imports": {
            \\    "#cfg": "./src/cfg.js"
            \\  }
            \\}
            \\
        );
        try write_file(io, tmp.dir, "src/kit.ts", "export function go() {}\n");
        try write_file(io, tmp.dir, "src/cfg.js", "export const PORT = 8080;\n");
        try write_file(io, tmp.dir, "src/app.ts",
            \\import * as kit from "@/kit";
            \\import { PORT } from "#cfg";
            \\import { nope } from "./missing";
            \\import fs from "node:fs";
            \\
        );
        const res = try dep_graph.execute(io, arena, tmp.dir, .{
            .table = .imports,
            .path = "src/app.ts",
        }, .{});
        try testing.expect(!res.failed);
        var saw_kit = false;
        var saw_cfg = false;
        var saw_missing = false;
        var saw_fs = false;
        for (res.rows) |r| {
            const target = r.get("target").?.string;
            if (std.mem.eql(u8, target, "@/kit")) {
                try testing.expectEqualStrings("src/kit.ts", r.get("resolved_path").?.string);
                try testing.expectEqualStrings("kit", r.get("alias").?.string);
                try testing.expect(!r.get("is_external").?.boolean);
                saw_kit = true;
            } else if (std.mem.eql(u8, target, "#cfg")) {
                try testing.expectEqualStrings("src/cfg.js", r.get("resolved_path").?.string);
                try testing.expect(!r.get("is_external").?.boolean);
                saw_cfg = true;
            } else if (std.mem.eql(u8, target, "./missing")) {
                try testing.expectEqualStrings("", r.get("resolved_path").?.string);
                try testing.expect(!r.get("is_external").?.boolean);
                saw_missing = true;
            } else if (std.mem.eql(u8, target, "node:fs")) {
                try testing.expectEqualStrings("", r.get("resolved_path").?.string);
                try testing.expect(r.get("is_external").?.boolean);
                saw_fs = true;
            }
        }
        try testing.expect(saw_kit and saw_cfg and saw_missing and saw_fs);
    }

    // 5. Lua, Java, PHP, C#
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try write_file(io, tmp.dir, "a/b.lua", "return {}\n");
        try write_file(io, tmp.dir, "lua/c/d/init.lua", "return {}\n");
        try write_file(io, tmp.dir, "main.lua",
            \\local b = require("a.b")
            \\local d = require("c.d")
            \\
        );
        try write_file(io, tmp.dir, "src/main/java/com/example/Service.java",
            \\package com.example;
            \\public class Service {}
            \\
        );
        try write_file(io, tmp.dir, "src/main/java/com/example/App.java",
            \\package com.example;
            \\import com.example.Service;
            \\public class App {}
            \\
        );
        try write_file(io, tmp.dir, "composer.json",
            \\{
            \\  "autoload": {
            \\    "psr-4": {
            \\      "App\\": "src/"
            \\    }
            \\  }
            \\}
            \\
        );
        try write_file(
            io,
            tmp.dir,
            "src/Http/Controller.php",
            "<?php\nnamespace App\\Http;\nclass Controller {}\n",
        );
        try write_file(io, tmp.dir, "index.php", "<?php\nuse App\\Http\\Controller as Ctrl;\n");
        try write_file(io, tmp.dir, "Core.cs", "namespace MyApp.Core { public class X {} }\n");
        try write_file(io, tmp.dir, "Program.cs", "using MyApp.Core;\nclass Program {}\n");

        const res = try dep_graph.execute(io, arena, tmp.dir, .{
            .table = .imports,
            .path = ".",
        }, .{});
        try testing.expect(!res.failed);
        var saw_lua_b = false;
        var saw_lua_d = false;
        var saw_java = false;
        var saw_php = false;
        var saw_cs = false;
        for (res.rows) |r| {
            const path = r.get("path").?.string;
            const target = r.get("target").?.string;
            const resolved = r.get("resolved_path").?.string;
            if (std.mem.eql(u8, path, "main.lua") and std.mem.eql(u8, target, "a.b")) {
                try testing.expectEqualStrings("a/b.lua", resolved);
                saw_lua_b = true;
            } else if (std.mem.eql(u8, path, "main.lua") and std.mem.eql(u8, target, "c.d")) {
                try testing.expectEqualStrings("lua/c/d/init.lua", resolved);
                saw_lua_d = true;
            } else if (std.mem.eql(u8, path, "src/main/java/com/example/App.java")) {
                try testing.expectEqualStrings("src/main/java/com/example/Service.java", resolved);
                saw_java = true;
            } else if (std.mem.eql(u8, path, "index.php")) {
                try testing.expectEqualStrings("src/Http/Controller.php", resolved);
                try testing.expectEqualStrings("Ctrl", r.get("alias").?.string);
                saw_php = true;
            } else if (std.mem.eql(u8, path, "Program.cs")) {
                try testing.expectEqualStrings("", resolved);
                saw_cs = true;
            }
        }
        try testing.expect(saw_lua_b and saw_lua_d and saw_java and saw_php and saw_cs);
    }

    // 6. Dynamic .zon override: <repo>/.ymir/syntax/imports.zon changes resolution at runtime
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try write_file(io, tmp.dir, "vendor_lua/custom/mod.lua", "return {}\n");
        try write_file(io, tmp.dir, "app.lua", "local m = require(\"custom.mod\")\n");

        // Without override, vendor_lua/ is not in default search_roots.
        const before = try dep_graph.execute(io, arena, tmp.dir, .{
            .table = .imports,
            .path = "app.lua",
        }, .{});
        try testing.expect(!before.failed);
        try testing.expectEqual(@as(usize, 1), before.total);
        try testing.expectEqualStrings("", before.rows[0].get("resolved_path").?.string);

        // Add project override .ymir/syntax/imports.zon without recompiling.
        try write_file(io, tmp.dir, ".ymir/syntax/imports.zon",
            \\.{
            \\    .languages = .{
            \\        .{
            \\            .lang = "lua",
            \\            .styles = .{ .rooted_path },
            \\            .separator = ".",
            \\            .extensions = .{ ".lua" },
            \\            .search_roots = .{ "vendor_lua" },
            \\        },
            \\    },
            \\}
            \\
        );
        const after = try dep_graph.execute(io, arena, tmp.dir, .{
            .table = .imports,
            .path = "app.lua",
        }, .{});
        try testing.expect(!after.failed);
        try testing.expectEqual(@as(usize, 1), after.total);
        const after_rp = after.rows[0].get("resolved_path").?.string;
        try testing.expectEqualStrings("vendor_lua/custom/mod.lua", after_rp);
        try testing.expect(!after.rows[0].get("is_external").?.boolean);
    }
}
test "dep_graph: negative import guards (relative, confinement, workspace, baseUrl, user tier)" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. Blocker 1: relative imports never fall back to non-relative styles
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try write_file(io, tmp.dir, "missing.py", "X = 1\n");
        try write_file(io, tmp.dir, "pkg/a.py", "from .missing import X\n");
        try write_file(io, tmp.dir, "tsconfig.json",
            \\{ "compilerOptions": { "baseUrl": ".", "paths": { "*": ["src/*"] } } }
            \\
        );
        try write_file(io, tmp.dir, "src/missing.ts", "export const x = 1;\n");
        try write_file(io, tmp.dir, "rootmod.ts", "export const r = 2;\n");
        try write_file(io, tmp.dir, "src/sub/a.ts",
            \\import "./missing";
            \\import "rootmod";
            \\
        );

        const py_res = try dep_graph.execute(io, arena, tmp.dir, .{
            .table = .imports,
            .path = "pkg/a.py",
        }, .{});
        try testing.expect(!py_res.failed);
        try testing.expectEqual(@as(usize, 1), py_res.total);
        try testing.expectEqualStrings("", py_res.rows[0].get("resolved_path").?.string);
        try testing.expect(!py_res.rows[0].get("is_external").?.boolean);

        const ts_res = try dep_graph.execute(io, arena, tmp.dir, .{
            .table = .imports,
            .path = "src/sub/a.ts",
        }, .{});
        try testing.expect(!ts_res.failed);
        try testing.expectEqual(@as(usize, 2), ts_res.total);
        var saw_missing = false;
        var saw_rootmod = false;
        for (ts_res.rows) |r| {
            const t = r.get("target").?.string;
            const rp = r.get("resolved_path").?.string;
            if (std.mem.eql(u8, t, "./missing")) {
                try testing.expectEqualStrings("", rp);
                try testing.expect(!r.get("is_external").?.boolean);
                saw_missing = true;
            } else if (std.mem.eql(u8, t, "rootmod")) {
                // baseUrl "." resolves root-level module
                try testing.expectEqualStrings("rootmod.ts", rp);
                try testing.expect(!r.get("is_external").?.boolean);
                saw_rootmod = true;
            }
        }
        try testing.expect(saw_missing and saw_rootmod);
    }

    // 2. Blocker 2: malicious index_files/extensions in imports.zon cannot escape repo root
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try write_file(io, tmp.dir, "sub/keep.txt", "ok\n");
        try write_file(io, tmp.dir, "app.ts",
            \\import "./sub";
            \\import "./nope";
            \\
        );
        try write_file(io, tmp.dir, ".ymir/syntax/imports.zon",
            \\.{
            \\    .languages = .{
            \\        .{
            \\            .lang = "typescript",
            \\            .styles = .{ .relative_path },
            \\            .separator = "/",
            \\            .extensions = .{ "/../../../../etc/hosts", "../sub/keep.txt" },
            \\            .index_files = .{ "../../../../etc/hosts", "../app.ts" },
            \\            .relative_prefixes = .{ "./", "../" },
            \\        },
            \\    },
            \\}
            \\
        );

        const res = try dep_graph.execute(io, arena, tmp.dir, .{
            .table = .imports,
            .path = "app.ts",
        }, .{});
        try testing.expect(!res.failed);
        try testing.expectEqual(@as(usize, 2), res.total);
        for (res.rows) |r| {
            try testing.expectEqualStrings("", r.get("resolved_path").?.string);
        }
    }

    // 3. Blocker 4: Cargo workspace member crate::x does not fall back to repo-root src/x.rs
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try write_file(io, tmp.dir, "Cargo.toml",
            \\[workspace]
            \\members = ["crates/a"]
            \\
        );
        try write_file(io, tmp.dir, "src/shared.rs", "pub fn wrong() {}\n");
        try write_file(io, tmp.dir, "crates/a/Cargo.toml",
            \\[package]
            \\name = "crate_a"
            \\version = "0.1.0"
            \\
        );
        try write_file(io, tmp.dir, "crates/a/src/lib.rs", "use crate::shared::wrong;\n");

        const res = try dep_graph.execute(io, arena, tmp.dir, .{
            .table = .imports,
            .path = "crates/a/src/lib.rs",
        }, .{});
        try testing.expect(!res.failed);
        try testing.expectEqual(@as(usize, 1), res.total);
        try testing.expectEqualStrings("", res.rows[0].get("resolved_path").?.string);
        try testing.expect(!res.rows[0].get("is_external").?.boolean);
    }

    // 4. User-tier override (~/.ymir/syntax/imports.zon) applies and project-tier wins over it
    {
        var home_tmp = testing.tmpDir(.{});
        defer home_tmp.cleanup();
        var repo_tmp = testing.tmpDir(.{});
        defer repo_tmp.cleanup();

        try write_file(io, home_tmp.dir, ".ymir/syntax/imports.zon",
            \\.{
            \\    .languages = .{
            \\        .{
            \\            .lang = "lua",
            \\            .styles = .{ .rooted_path },
            \\            .separator = ".",
            \\            .extensions = .{ ".lua" },
            \\            .search_roots = .{ "user_lua" },
            \\        },
            \\    },
            \\}
            \\
        );

        var home_buf: [std.fs.max_path_bytes]u8 = undefined;
        const home_len = try home_tmp.dir.realPath(io, &home_buf);
        const home_path = home_buf[0..home_len];
        var disk: tree_module.DiskTree = .{ .io = io, .root = repo_tmp.dir };
        const tree = disk.tree();

        const user_only = try import_config.ImportConfig.load(io, arena, tree, home_path);
        const lua_user = user_only.get("lua").?;
        try testing.expectEqual(@as(usize, 1), lua_user.search_roots.len);
        try testing.expectEqualStrings("user_lua", lua_user.search_roots[0]);

        try write_file(io, repo_tmp.dir, ".ymir/syntax/imports.zon",
            \\.{
            \\    .languages = .{
            \\        .{
            \\            .lang = "lua",
            \\            .styles = .{ .rooted_path },
            \\            .separator = ".",
            \\            .extensions = .{ ".lua" },
            \\            .search_roots = .{ "project_lua" },
            \\        },
            \\    },
            \\}
            \\
        );

        const both = try import_config.ImportConfig.load(io, arena, tree, home_path);
        const lua_proj = both.get("lua").?;
        try testing.expectEqual(@as(usize, 1), lua_proj.search_roots.len);
        try testing.expectEqualStrings("project_lua", lua_proj.search_roots[0]);
    }
}
test "dep_graph: runtime alias override, file-first resolution, and malformed override note" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. Runtime-overridable alias rules via <repo>/.ymir/syntax/imports.zon
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try write_file(io, tmp.dir, "src/lib.ts", "export const x = 1;\n");
        try write_file(io, tmp.dir, "src/app.ts", "import * as ns from \"./lib\";\n");

        // Disable alias_nodes via project override: alias should become empty at runtime.
        try write_file(io, tmp.dir, ".ymir/syntax/imports.zon",
            \\.{
            \\    .languages = .{
            \\        .{
            \\            .lang = "typescript",
            \\            .styles = .{ .relative_path },
            \\            .separator = "/",
            \\            .extensions = .{ ".ts" },
            \\            .relative_prefixes = .{ "./", "../" },
            \\            .alias_nodes = .{},
            \\        },
            \\    },
            \\}
            \\
        );
        const disabled = try dep_graph.execute(io, arena, tmp.dir, .{
            .table = .imports,
            .path = "src/app.ts",
        }, .{});
        try testing.expect(!disabled.failed);
        try testing.expectEqual(@as(usize, 1), disabled.total);
        try testing.expectEqualStrings("", disabled.rows[0].get("alias").?.string);
        try testing.expectEqualStrings(
            "src/lib.ts",
            disabled.rows[0].get("resolved_path").?.string,
        );

        // Re-enable namespace_import via project override: alias should be "ns".
        try write_file(io, tmp.dir, ".ymir/syntax/imports.zon",
            \\.{
            \\    .languages = .{
            \\        .{
            \\            .lang = "typescript",
            \\            .styles = .{ .relative_path },
            \\            .separator = "/",
            \\            .extensions = .{ ".ts" },
            \\            .relative_prefixes = .{ "./", "../" },
            \\            .alias_nodes = .{ "namespace_import" },
            \\        },
            \\    },
            \\}
            \\
        );
        const enabled = try dep_graph.execute(io, arena, tmp.dir, .{
            .table = .imports,
            .path = "src/app.ts",
        }, .{});
        try testing.expect(!enabled.failed);
        try testing.expectEqual(@as(usize, 1), enabled.total);
        try testing.expectEqualStrings("ns", enabled.rows[0].get("alias").?.string);
    }

    // 2. File-first resolution: file+extension wins over directory index (TS and Lua)
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try write_file(io, tmp.dir, "src/utils.ts", "export const a = 1;\n");
        try write_file(io, tmp.dir, "src/utils/index.ts", "export const b = 2;\n");
        try write_file(io, tmp.dir, "src/app.ts", "import { a } from \"./utils\";\n");
        try write_file(io, tmp.dir, "lua/mod.lua", "return 1\n");
        try write_file(io, tmp.dir, "lua/mod/init.lua", "return 2\n");
        try write_file(io, tmp.dir, "main.lua", "local m = require(\"mod\")\n");

        const ts_res = try dep_graph.execute(io, arena, tmp.dir, .{
            .table = .imports,
            .path = "src/app.ts",
        }, .{});
        try testing.expect(!ts_res.failed);
        try testing.expectEqual(@as(usize, 1), ts_res.total);
        try testing.expectEqualStrings(
            "src/utils.ts",
            ts_res.rows[0].get("resolved_path").?.string,
        );

        const lua_res = try dep_graph.execute(io, arena, tmp.dir, .{
            .table = .imports,
            .path = "main.lua",
        }, .{});
        try testing.expect(!lua_res.failed);
        try testing.expectEqual(@as(usize, 1), lua_res.total);
        try testing.expectEqualStrings(
            "lua/mod.lua",
            lua_res.rows[0].get("resolved_path").?.string,
        );
    }

    // 3. Malformed project imports.zon surfaces fault in result note while defaults still apply
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try write_file(io, tmp.dir, ".ymir/syntax/imports.zon",
            \\.{
            \\    .languages = .{
            \\        .{
            \\            .lang = "typescript",
            \\            .bogus_field = true,
            \\        },
            \\    },
            \\}
            \\
        );
        try write_file(io, tmp.dir, "src/lib.ts", "export const x = 1;\n");
        try write_file(io, tmp.dir, "src/app.ts", "import { x } from \"./lib\";\n");

        const res = try dep_graph.execute(io, arena, tmp.dir, .{
            .table = .imports,
            .path = "src/app.ts",
        }, .{});
        try testing.expect(!res.failed);
        try testing.expectEqual(@as(usize, 1), res.total);
        try testing.expectEqualStrings("src/lib.ts", res.rows[0].get("resolved_path").?.string);
        const expected_note =
            "imports.zon: ignored invalid override .ymir/syntax/imports.zon:";
        try testing.expect(std.mem.find(u8, res.text, expected_note) != null);
        try testing.expect(std.mem.find(u8, res.test_note, "bogus_field") != null);
    }
}

test "resolve_import_target: cargo glob workspace members isolate crate:: root" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try write_file(io, tmp.dir, "Cargo.toml",
        \\[workspace]
        \\members = ["crates/*"]
        \\
    );
    try write_file(io, tmp.dir, "src/error.rs", "pub struct RootErr;\n");
    try write_file(io, tmp.dir, "src/only_root.rs", "pub struct RootOnly;\n");
    try write_file(io, tmp.dir, "crates/alpha/Cargo.toml",
        \\[package]
        \\name = "alpha"
        \\version = "0.1.0"
        \\
    );
    try write_file(io, tmp.dir, "crates/alpha/src/error.rs", "pub struct AlphaErr;\n");
    try write_file(io, tmp.dir, "crates/alpha/src/lib.rs",
        \\use crate::error::AlphaErr;
        \\use crate::only_root::RootOnly;
        \\
    );

    const res = try dep_graph.execute(io, arena, tmp.dir, .{
        .table = .imports,
        .path = "crates/alpha/src/lib.rs",
    }, .{});
    try testing.expect(!res.failed);
    try testing.expectEqual(@as(usize, 2), res.total);
    try testing.expectEqualStrings(
        "crates/alpha/src/error.rs",
        res.rows[0].get("resolved_path").?.string,
    );
    try testing.expectEqualStrings(
        "",
        res.rows[1].get("resolved_path").?.string,
    );
    try testing.expect(!res.rows[1].get("is_external").?.boolean);
}

test "dep_graph: into= calls and refs populate enclosing_type" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try write_file(io, tmp.dir, "kit/ops.zig",
        \\pub fn send() void {}
        \\
    );
    try write_file(io, tmp.dir, "app/worker.zig",
        \\const ops = @import("../kit/ops.zig");
        \\pub const Worker = struct {
        \\    pub fn run() void {
        \\        ops.send();
        \\    }
        \\};
        \\
    );

    const calls_res = try dep_graph.execute(io, arena, tmp.dir, .{
        .table = .callers,
        .path = "app",
        .into = "kit",
        .into_kind = .calls,
    }, .{});
    try testing.expect(!calls_res.failed);
    try testing.expectEqual(@as(usize, 1), calls_res.total);
    try testing.expectEqualStrings("run", calls_res.rows[0].get("enclosing").?.string);
    try testing.expectEqualStrings("Worker", calls_res.rows[0].get("enclosing_type").?.string);

    const refs_res = try dep_graph.execute(io, arena, tmp.dir, .{
        .table = .callers,
        .path = "app",
        .into = "kit",
        .into_kind = .refs,
    }, .{});
    try testing.expect(!refs_res.failed);
    try testing.expect(refs_res.total >= 1);
    var saw_worker_ref = false;
    for (refs_res.rows) |row| {
        if (std.mem.eql(u8, row.get("enclosing").?.string, "run")) {
            try testing.expectEqualStrings("Worker", row.get("enclosing_type").?.string);
            saw_worker_ref = true;
        }
    }
    try testing.expect(saw_worker_ref);
}

fn row_text(row: dep_graph.Row, key: []const u8) []const u8 {
    const value = row.get(key) orelse return "nil";
    return if (value == .string) value.string else "nil";
}

/// The rows of an `into=kit` calls query over `app`, one line each, read with CodeIr in
/// `mode` (`.off`: each file is parsed); `stats` gets the store's counts after the query.
fn into_calls_text(
    arena: std.mem.Allocator,
    dir: std.Io.Dir,
    root_path: []const u8,
    mode: Store.CodeIrMode,
    stats: *Store.AstCache.Stats,
) ![]const u8 {
    var disk: tree_module.DiskTree = .{ .io = testing.io, .root = dir };
    var tree_finder: TreeFinder = .{ .io = testing.io, .store = null };
    defer tree_finder.deinit();
    var store = Store.init(testing.allocator, "ci".*);
    defer store.deinit();
    store.root = root_path;
    store.ast_cache.code_ir_mode = mode;
    var tree = disk.tree();
    tree.checkout = root_path;
    var scout: Scout = .{
        .io = testing.io,
        .tree = tree,
        .finder = tree_finder.finder(),
        .store = &store,
        .session = "sess-ci",
    };
    var source = try repo_query.CodeIrSource.init(&scout, arena);
    defer if (source) |*ir| ir.deinit();
    const result = try dep_graph.execute(testing.io, arena, dir, .{
        .table = .callers,
        .path = "app",
        .into = "kit",
        .into_kind = .calls,
        .ir = if (source) |*ir| ir.source() else null,
    }, .{});
    try testing.expect(!result.failed);
    stats.* = store.ast_cache.stats(testing.io);
    var out: std.ArrayList(u8) = .empty;
    for (result.rows) |row| {
        try out.print(arena, "{d} {s} {s} {s} {s}\n", .{
            row.get("line").?.int,
            row_text(row, "callee"),
            row_text(row, "name"),
            row_text(row, "via"),
            row_text(row, "target"),
        });
    }
    return out.items;
}

test "dep_graph: into= calls from CodeIr place chained callees as the parse does" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try write_file(io, tmp.dir, "kit/ops.zig",
        \\pub const Counter = struct {
        \\    pub fn add(self: Counter, n: u32) Counter {
        \\        _ = n;
        \\        return self;
        \\    }
        \\    pub fn next(self: Counter) Counter {
        \\        return self;
        \\    }
        \\};
        \\pub fn add(n: u32) Counter {
        \\    _ = n;
        \\    return .{};
        \\}
        \\pub fn next() Counter {
        \\    return .{};
        \\}
        \\
    );
    try write_file(io, tmp.dir, "app/main.zig",
        \\const ops = @import("../kit/ops.zig");
        \\const next = ops.next;
        \\const add = ops.add;
        \\pub fn run() void {
        \\    _ = next().next();
        \\    _ = add(1).add(2);
        \\    _ = ops.add(1).add(2);
        \\    _ = ops.next().next().add(3);
        \\}
        \\
    );
    const root_path = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var stats: Store.AstCache.Stats = undefined;
    const parsed = try into_calls_text(arena, tmp.dir, root_path, .off, &stats);
    errdefer std.debug.print("parsed rows:\n{s}\n", .{parsed});
    try testing.expect(std.mem.find(u8, parsed, "7 ops.add ") != null);
    try testing.expect(std.mem.find(u8, parsed, "8 ops.next ") != null);

    const on = try into_calls_text(arena, tmp.dir, root_path, .on, &stats);
    try testing.expectEqualStrings(parsed, on);
    try testing.expect(stats.code_ir_lowerings > 0);

    const shadow = try into_calls_text(arena, tmp.dir, root_path, .shadow, &stats);
    try testing.expectEqualStrings(parsed, shadow);
    try testing.expect(stats.shadow_files > 0);
    try testing.expectEqual(0, stats.shadow_diffs);
    try testing.expectEqual(0, stats.shadow_fallbacks);
}

test "dep_graph: refs into= skips outside files with no import and reuses pass-one CodeIr" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try write_file(io, tmp.dir, "kit/ops.zig",
        \\pub fn send() void {}
        \\
    );
    try write_file(io, tmp.dir, "app/uses.zig",
        \\const ops = @import("../kit/ops.zig");
        \\pub fn run() void {
        \\    ops.send();
        \\}
        \\
    );
    try write_file(io, tmp.dir, "app/plain.zig",
        \\pub fn send() void {}
        \\pub fn other() void {
        \\    send();
        \\}
        \\
    );
    const root_path = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var disk: tree_module.DiskTree = .{ .io = io, .root = tmp.dir };
    var tree_finder: TreeFinder = .{ .io = io, .store = null };
    defer tree_finder.deinit();
    var store = Store.init(testing.allocator, "ci".*);
    defer store.deinit();
    store.root = root_path;
    store.ast_cache.code_ir_mode = .on;
    var tree = disk.tree();
    tree.checkout = root_path;
    var scout: Scout = .{
        .io = io,
        .tree = tree,
        .finder = tree_finder.finder(),
        .store = &store,
        .session = "sess-ci",
    };
    var source = (try repo_query.CodeIrSource.init(&scout, arena)) orelse
        return error.TestExpectedCodeIr;
    defer source.deinit();
    var stats: dep_graph.IntoStats = .{};
    const result = try dep_graph.execute(io, arena, tmp.dir, .{
        .table = .callers,
        .path = "app",
        .into = "kit",
        .into_kind = .refs,
        .ir = source.source(),
        .into_stats = &stats,
    }, .{});
    try testing.expect(!result.failed);
    var saw_run = false;
    for (result.rows) |row| {
        try testing.expectEqualStrings("app/uses.zig", row_text(row, "path"));
        if (std.mem.eql(u8, row_text(row, "enclosing"), "run")) saw_run = true;
    }
    try testing.expect(saw_run);
    try testing.expectEqual(1, stats.outside_skipped);
    try testing.expectEqual(1, stats.outside_reread);
    try testing.expectEqual(1, stats.ir_reused);
}

test "dep_graph: into= follows proven barrel re-exports and excludes external aliases" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. Zig root barrel re-exporting both a type and a function.
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try write_file(io, tmp.dir, "kit/ctx_mod.zig",
            \\pub const Context = struct {
            \\    pub fn refresh(_: *Context) void {}
            \\};
            \\
        );
        try write_file(io, tmp.dir, "kit/elem.zig",
            \\pub fn draw() void {}
            \\
        );
        try write_file(io, tmp.dir, "kit/root.zig",
            \\pub const ctx_mod = @import("ctx_mod.zig");
            \\const elem = @import("elem.zig");
            \\pub const Context = ctx_mod.Context;
            \\pub const draw = elem.draw;
            \\
        );
        try write_file(io, tmp.dir, "app.zig",
            \\const kit = @import("kit/root.zig");
            \\pub fn run(ctx: *kit.Context) void {
            \\    ctx.refresh();
            \\    kit.draw();
            \\}
            \\
        );
        const res = try into_summary(
            arena,
            tmp.dir,
            "{\"from\":\"calls\",\"path\":\"app.zig\",\"into\":\"kit\"}",
        );
        try testing.expect(!res.failed);
        try testing.expect(std.mem.find(u8, res.rows_text, "type Context.refresh\n") != null);
        try testing.expect(std.mem.find(u8, res.rows_text, "import kit/elem.draw\n") != null);
    }

    // 2. TS named barrel `export { Box, pack } from "./box"` and wildcard `export * from "./box"`.
    for ([_][]const u8{
        "export { Box, pack } from \"./box\";\n",
        "export * from \"./box\";\n",
    }) |barrel_src| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try write_file(io, tmp.dir, "kit/box.ts",
            \\export class Box {
            \\  pack() {}
            \\}
            \\export function pack() {}
            \\
        );
        try write_file(io, tmp.dir, "kit/other.ts",
            \\export function secret() {}
            \\
        );
        try write_file(io, tmp.dir, "kit/index.ts", barrel_src);
        try write_file(io, tmp.dir, "app.ts",
            \\import { Box, pack, secret } from "./kit/index";
            \\export function run(b: Box) {
            \\  b.pack();
            \\  pack();
            \\  secret();
            \\}
            \\
        );
        const res = try into_summary(
            arena,
            tmp.dir,
            "{\"from\":\"calls\",\"path\":\"app.ts\",\"into\":\"kit\"}",
        );
        try testing.expect(!res.failed);
        try testing.expect(std.mem.find(u8, res.rows_text, "type Box.pack\n") != null);
        try testing.expect(std.mem.find(u8, res.rows_text, "import kit/box.pack\n") != null);
        try testing.expect(std.mem.find(u8, res.rows_text, "secret") == null);
    }

    // 3. External alias exclusion: `const assert = std.debug.assert;` is not a target of `into`.
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try write_file(io, tmp.dir, "kit/ctx.zig",
            \\const std = @import("std");
            \\const assert = std.debug.assert;
            \\pub fn work(ok: bool) void {
            \\    assert(ok);
            \\}
            \\
        );
        const res = try into_summary(
            arena,
            tmp.dir,
            "{\"from\":\"calls\",\"path\":\"kit\",\"into\":\"kit\"}",
        );
        try testing.expect(!res.failed);
        try testing.expect(std.mem.find(u8, res.rows_text, "kit/ctx.assert") == null);
        try testing.expectEqual(@as(usize, 0), res.rows.len);
    }
}
test "dep_graph: into= follows require aliases, renamed re-exports, and wildcard cycles" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. JS CommonJS require + local alias inside `into` keeps the re-export edge.
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try write_file(io, tmp.dir, "kit/box.js",
            \\function pack() {}
            \\module.exports = { pack };
            \\
        );
        try write_file(io, tmp.dir, "kit/index.js",
            \\const box = require("./box");
            \\const pack = box.pack;
            \\module.exports = { pack };
            \\
        );
        try write_file(io, tmp.dir, "app.js",
            \\const kit = require("./kit/index");
            \\kit.pack();
            \\
        );
        const res = try into_summary(
            arena,
            tmp.dir,
            "{\"from\":\"calls\",\"path\":\"app.js\",\"into\":\"kit\"}",
        );
        try testing.expect(!res.failed);
        try testing.expect(std.mem.find(u8, res.rows_text, "import kit/box.pack\n") != null);
    }

    // 2. Lua require + local alias inside `into` keeps the re-export edge.
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try write_file(io, tmp.dir, "kit/box.lua",
            \\local M = {}
            \\function M.pack() end
            \\return M
            \\
        );
        try write_file(io, tmp.dir, "kit/init.lua",
            \\local box = require("kit.box")
            \\local pack = box.pack
            \\return { pack = pack }
            \\
        );
        try write_file(io, tmp.dir, "app.lua",
            \\local kit = require("kit")
            \\kit.pack()
            \\
        );
        const res = try into_summary(
            arena,
            tmp.dir,
            "{\"from\":\"calls\",\"path\":\"app.lua\",\"into\":\"kit\"}",
        );
        try testing.expect(!res.failed);
        try testing.expect(std.mem.find(u8, res.rows_text, "import kit/box.pack\n") != null);
    }

    // 3. TS renamed re-export `export { Box as Panel, pack as run_pack } from "./box"`.
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try write_file(io, tmp.dir, "kit/box.ts",
            \\export class Box {
            \\  pack() {}
            \\}
            \\export function pack() {}
            \\
        );
        try write_file(io, tmp.dir, "kit/index.ts",
            \\export { Box as Panel, pack as run_pack } from "./box";
            \\
        );
        try write_file(io, tmp.dir, "app.ts",
            \\import { Panel, run_pack } from "./kit/index";
            \\export function run(p: Panel) {
            \\  p.pack();
            \\  run_pack();
            \\}
            \\
        );
        const res = try into_summary(
            arena,
            tmp.dir,
            "{\"from\":\"calls\",\"path\":\"app.ts\",\"into\":\"kit\"}",
        );
        try testing.expect(!res.failed);
        try testing.expect(std.mem.find(u8, res.rows_text, "type Box.pack\n") != null);
        try testing.expect(std.mem.find(u8, res.rows_text, "import kit/box.pack\n") != null);
    }

    // 4. Cyclic wildcard re-export barrels terminate cleanly with 0 rows.
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try write_file(io, tmp.dir, "kit/a.ts", "export * from \"./b\";\n");
        try write_file(io, tmp.dir, "kit/b.ts", "export * from \"./a\";\n");
        try write_file(io, tmp.dir, "app.ts",
            \\import { missing } from "./kit/a";
            \\missing();
            \\
        );
        const res = try into_summary(
            arena,
            tmp.dir,
            "{\"from\":\"calls\",\"path\":\"app.ts\",\"into\":\"kit\"}",
        );
        try testing.expect(!res.failed);
        try testing.expectEqual(@as(usize, 0), res.rows.len);
    }

    // 5. Local alias call inside `into` keeps its row when path-scoped (is_complete=false).
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try write_file(io, tmp.dir, "other/extra.zig", "pub fn noop() void {}\n");
        try write_file(io, tmp.dir, "src/kit/elem.zig", "pub fn draw() void {}\n");
        try write_file(io, tmp.dir, "src/kit/root.zig",
            \\const elem = @import("elem.zig");
            \\pub const draw = elem.draw;
            \\pub fn run() void {
            \\    draw();
            \\}
            \\
        );
        const res = try into_summary(
            arena,
            tmp.dir,
            "{\"from\":\"calls\",\"path\":\"src\",\"into\":\"src/kit\"}",
        );
        try testing.expect(!res.failed);
        try testing.expect(std.mem.find(u8, res.rows_text, "import src/kit/elem.draw\n") != null);
    }
}

test "dep_graph: into= rejects multi-level and hopped dotted aliases without guessing" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try write_file(io, tmp.dir, "kit/root.zig",
        \\pub const Box = struct {
        \\    pub fn init() void {}
        \\};
        \\pub const Options = struct {
        \\    pub fn parse() void {}
        \\};
        \\pub const sub = struct {
        \\    pub const Box = struct {
        \\        pub fn init() void {}
        \\    };
        \\};
        \\pub const net = struct {
        \\    pub const Options = struct {
        \\        pub fn parse() void {}
        \\    };
        \\};
        \\
    );
    try write_file(io, tmp.dir, "kit/api.zig",
        \\const root = @import("root.zig");
        \\pub const Box = root.sub.Box;
        \\const net = root.net;
        \\pub const Options = net.Options;
        \\
    );
    try write_file(io, tmp.dir, "app.zig",
        \\const api = @import("kit/api.zig");
        \\pub fn run() void {
        \\    api.Box.init();
        \\    api.Options.parse();
        \\}
        \\
    );
    const res = try into_summary(
        arena,
        tmp.dir,
        "{\"from\":\"calls\",\"path\":\"app.zig\",\"into\":\"kit\"}",
    );
    try testing.expect(!res.failed);
    try testing.expect(std.mem.find(u8, res.rows_text, "kit/root.Box") == null);
    try testing.expect(std.mem.find(u8, res.rows_text, "kit/root.Options") == null);
}

test "dep_graph: refs into= resolves member, alias, intra-module, and typed refs" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    // 1. Zig: qualified mod.Context, mod.CONST, mod.send, ctx.refresh, local alias, intra-module,
    // and negative guard for unrelated obj.Context / obj.CONST.
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try write_file(io, tmp.dir, "kit/context.zig",
            \\pub const CONST: u32 = 7;
            \\pub const Context = struct {
            \\    pub fn refresh(self: *const Context) void {
            \\        _ = self;
            \\    }
            \\};
            \\pub fn send(ctx: *const Context) void {
            \\    ctx.refresh();
            \\}
            \\
        );
        try write_file(io, tmp.dir, "kit/root.zig",
            \\const ctx_mod = @import("context.zig");
            \\pub const Context = ctx_mod.Context;
            \\pub const CONST = ctx_mod.CONST;
            \\pub const send = ctx_mod.send;
            \\
        );
        try write_file(io, tmp.dir, "app.zig",
            \\const mod = @import("kit/root.zig");
            \\const LocalCtx = mod.Context;
            \\pub fn run(ctx: *const mod.Context, obj: anytype) u32 {
            \\    ctx.refresh();
            \\    mod.send(ctx);
            \\    const c: *const LocalCtx = ctx;
            \\    _ = c;
            \\    _ = obj.Context;
            \\    _ = obj.CONST;
            \\    return mod.CONST;
            \\}
            \\
        );
        const app_refs = try into_summary(
            arena,
            tmp.dir,
            "{\"from\":\"refs\",\"path\":\"app.zig\",\"into\":\"kit\"}",
        );
        try testing.expect(!app_refs.failed);
        try testing.expect(
            std.mem.find(u8, app_refs.rows_text, "Context 2 import kit/context.Context\n") != null,
        );
        try testing.expect(
            std.mem.find(u8, app_refs.rows_text, "Context 3 import kit/context.Context\n") != null,
        );
        try testing.expect(
            std.mem.find(u8, app_refs.rows_text, "refresh 4 type Context.refresh\n") != null,
        );
        try testing.expect(
            std.mem.find(u8, app_refs.rows_text, "send 5 import kit/context.send\n") != null,
        );
        try testing.expect(
            std.mem.find(u8, app_refs.rows_text, "LocalCtx 6 import kit/context.Context\n") != null,
        );
        try testing.expect(
            std.mem.find(u8, app_refs.rows_text, "CONST 10 import kit/context.CONST\n") != null,
        );
        // Module binding `mod` itself targets the barrel file.
        try testing.expect(
            std.mem.find(u8, app_refs.rows_text, "mod 1 import kit/root.zig\n") != null,
        );
        // Unrelated `obj.Context` (line 8) and `obj.CONST` (line 9) must be excluded.
        try testing.expect(std.mem.find(u8, app_refs.rows_text, "Context 8 ") == null);
        try testing.expect(std.mem.find(u8, app_refs.rows_text, "CONST 9 ") == null);

        // Pushdown `where` on `target` and `via` works for refs + into=.
        const typed_only = try into_summary(
            arena,
            tmp.dir,
            "{\"from\":\"refs\",\"path\":\"app.zig\",\"into\":\"kit\"," ++
                "\"where\":{\"via\":\"type\",\"target\":\"Context.refresh\"}}",
        );
        try testing.expect(!typed_only.failed);
        try testing.expectEqualStrings("refresh 4 type Context.refresh\n", typed_only.rows_text);

        // Intra-module refs inside `kit/context.zig` resolve canonically.
        const intra_refs = try into_summary(
            arena,
            tmp.dir,
            "{\"from\":\"refs\",\"path\":\"kit/context.zig\",\"into\":\"kit\"," ++
                "\"where\":{\"name\":\"Context\"}}",
        );
        try testing.expect(!intra_refs.failed);
        try testing.expect(std.mem.find(
            u8,
            intra_refs.rows_text,
            "Context 2 import kit/context.Context\n",
        ) != null);
        try testing.expect(std.mem.find(
            u8,
            intra_refs.rows_text,
            "Context 7 import kit/context.Context\n",
        ) != null);
    }

    // 2. TypeScript: namespace + barrel re-exports, qualified member type/const/method refs,
    // negative guard on unrelated obj.Context / obj.h.
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try write_file(io, tmp.dir, "kit/context.ts",
            \\export const CONST = 42;
            \\export class Context {
            \\  refresh() {}
            \\}
            \\export function h() {}
            \\
        );
        try write_file(io, tmp.dir, "kit/index.ts",
            \\export { Context, CONST, h } from "./context";
            \\
        );
        try write_file(io, tmp.dir, "app.ts",
            \\import * as mod from "./kit/index";
            \\export function run(ctx: mod.Context, obj: any) {
            \\  ctx.refresh();
            \\  const x = obj.Context;
            \\  const y = obj.h;
            \\  return mod.CONST + (x ? 1 : 0) + (y ? 1 : 0);
            \\}
            \\
        );
        const ts_refs = try into_summary(
            arena,
            tmp.dir,
            "{\"from\":\"refs\",\"path\":\"app.ts\",\"into\":\"kit\"}",
        );
        try testing.expect(!ts_refs.failed);
        try testing.expect(
            std.mem.find(u8, ts_refs.rows_text, "Context 2 import kit/context.Context\n") != null,
        );
        try testing.expect(
            std.mem.find(u8, ts_refs.rows_text, "refresh 3 type Context.refresh\n") != null,
        );
        try testing.expect(
            std.mem.find(u8, ts_refs.rows_text, "CONST 6 import kit/context.CONST\n") != null,
        );
        try testing.expect(std.mem.find(u8, ts_refs.rows_text, "Context 4 ") == null);
        try testing.expect(std.mem.find(u8, ts_refs.rows_text, "h 5 ") == null);
    }
}

test "dep_graph: callers into= filters via barrels and emits zero-target hint" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try write_file(io, tmp.dir, "kit/ops.zig",
        \\pub fn send() void {}
        \\pub fn draw() void {}
        \\
    );
    try write_file(io, tmp.dir, "kit/root.zig",
        \\const ops = @import("ops.zig");
        \\pub const send = ops.send;
        \\pub const draw = ops.draw;
        \\
    );
    try write_file(io, tmp.dir, "other/ops.zig",
        \\pub fn send() void {}
        \\pub fn outside_only() void {}
        \\
    );
    try write_file(io, tmp.dir, "app/worker.zig",
        \\const kit = @import("../kit/root.zig");
        \\const other = @import("../other/ops.zig");
        \\pub const Worker = struct {
        \\    pub fn run() void {
        \\        kit.send();
        \\        kit.draw();
        \\        other.send();
        \\        other.outside_only();
        \\    }
        \\};
        \\
    );

    // 1. callers + into= + callee="send" keeps only kit.send, excludes other.send and kit.draw.
    const callers_res = try into_summary(
        arena,
        tmp.dir,
        "{\"from\":\"callers\",\"callee\":\"send\",\"path\":\".\",\"into\":\"kit\"}",
    );
    try testing.expect(!callers_res.failed);
    try testing.expectEqual(@as(usize, 1), callers_res.rows.len);
    const row = callers_res.rows[0];
    try testing.expectEqualStrings("app/worker.zig", row.get("path").?.string);
    try testing.expectEqual(@as(i64, 5), row.get("line").?.int);
    try testing.expectEqualStrings("run", row.get("enclosing").?.string);
    try testing.expectEqualStrings("Worker", row.get("enclosing_type").?.string);
    try testing.expectEqualStrings("kit.send", row.get("callee").?.string);
    try testing.expectEqualStrings("kit/ops.send", row.get("target").?.string);
    try testing.expectEqualStrings("import", row.get("via").?.string);
    try testing.expectEqualStrings("app", row.get("dir").?.string);

    // 2. Zero-target hint when symbol is defined outside `into` and not inside `into`.
    const callers_miss = try into_summary(
        arena,
        tmp.dir,
        "{\"from\":\"callers\",\"callee\":\"outside_only\",\"path\":\".\",\"into\":\"kit\"}",
    );
    try testing.expect(!callers_miss.failed);
    try testing.expectEqual(@as(usize, 0), callers_miss.rows.len);
    const expected_hint = "note: no definitions of \"outside_only\" under \"kit\"; " ++
        "definitions exist outside \"kit\"";
    try testing.expect(std.mem.find(u8, callers_miss.note, expected_hint) != null);

    const refs_miss = try into_summary(
        arena,
        tmp.dir,
        "{\"from\":\"refs\",\"path\":\".\",\"into\":\"kit\"," ++
            "\"where\":{\"name\":\"outside_only\"}}",
    );
    try testing.expect(!refs_miss.failed);
    try testing.expectEqual(@as(usize, 0), refs_miss.rows.len);
    try testing.expect(std.mem.find(u8, refs_miss.note, expected_hint) != null);

    // 3. No false hint when symbol does not exist outside `into` either.
    const nowhere = try into_summary(
        arena,
        tmp.dir,
        "{\"from\":\"callers\",\"callee\":\"never_defined\",\"path\":\".\",\"into\":\"kit\"}",
    );
    try testing.expect(!nowhere.failed);
    try testing.expectEqual(@as(usize, 0), nowhere.rows.len);
    try testing.expect(std.mem.find(u8, nowhere.note, "no definitions of") == null);
}

test "dep_graph: into= rows give the file, kind and line of the target" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try write_file(io, tmp.dir, "kit/shapes.zig",
        \\pub const Point = struct {
        \\    x: i32,
        \\};
        \\pub fn origin() Point {
        \\    return .{ .x = 0 };
        \\}
        \\
    );
    try write_file(io, tmp.dir, "app/main.zig",
        \\const shapes = @import("../kit/shapes.zig");
        \\pub fn main() void {
        \\    const p: shapes.Point = shapes.origin();
        \\    _ = p;
        \\}
        \\
    );

    const calls = try into_summary(
        arena,
        tmp.dir,
        "{\"from\":\"calls\",\"path\":\"app\",\"into\":\"kit\"}",
    );
    try testing.expect(!calls.failed);
    try testing.expectEqual(@as(usize, 1), calls.rows.len);
    const call = calls.rows[0];
    try testing.expectEqualStrings("kit/shapes.origin", call.get("target").?.string);
    try testing.expectEqualStrings("kit/shapes.zig", call.get("target_path").?.string);
    try testing.expectEqualStrings("function", call.get("target_kind").?.string);
    try testing.expectEqual(@as(i64, 4), call.get("target_line").?.int);

    const refs = try into_summary(
        arena,
        tmp.dir,
        "{\"from\":\"refs\",\"path\":\"app\",\"into\":\"kit\",\"where\":{\"name\":\"Point\"}}",
    );
    try testing.expect(!refs.failed);
    try testing.expect(refs.rows.len >= 1);
    const ref = refs.rows[0];
    try testing.expectEqualStrings("kit/shapes.zig", ref.get("target_path").?.string);
    try testing.expectEqualStrings("struct", ref.get("target_kind").?.string);
    try testing.expectEqual(@as(i64, 1), ref.get("target_line").?.int);
}
test "dep_graph: into= with no definitions ends at once and names code folders of its name" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try write_file(io, tmp.dir, "docs/codemode/guide.md",
        \\# send
        \\
    );
    try write_file(io, tmp.dir, "src/codemode/ops.zig",
        \\pub fn send() void {}
        \\
    );
    try write_file(io, tmp.dir, "app/main.zig",
        \\const ops = @import("../src/codemode/ops.zig");
        \\pub fn main() void {
        \\    ops.send();
        \\}
        \\
    );
    const kinds = [_][]const u8{ "calls", "callers", "refs" };
    for (kinds) |kind| {
        const query = try arena.print(
            "{{\"from\":\"{s}\",\"path\":\".\",\"into\":\"docs/codemode\"}}",
            .{kind},
        );
        const res = try into_summary(arena, tmp.dir, query);
        try testing.expect(!res.failed);
        try testing.expectEqual(@as(usize, 0), res.rows.len);
        const expected = "note: no definitions under \"docs/codemode\", so no row can " ++
            "target it; code folders named \"codemode\": \"src/codemode\"";
        try testing.expect(std.mem.find(u8, res.note, expected) != null);
    }
    // The code folder itself still gives its rows.
    const hit = try into_summary(
        arena,
        tmp.dir,
        "{\"from\":\"callers\",\"callee\":\"send\",\"path\":\".\",\"into\":\"src/codemode\"}",
    );
    try testing.expectEqual(@as(usize, 1), hit.rows.len);
}

test "dep_graph: refs into= with more names than the substring prefilter keeps exact rows" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try write_file(io, tmp.dir, "kit/ops.zig",
        \\pub fn send() void {}
        \\pub fn draw() void {}
        \\
    );
    try write_file(io, tmp.dir, "app/main.zig",
        \\const ops = @import("../kit/ops.zig");
        \\pub fn main() void {
        \\    ops.send();
        \\}
        \\
    );
    try write_file(io, tmp.dir, "app/idle.zig",
        \\pub fn idle() void {}
        \\
    );
    var names: std.ArrayList(u8) = .empty;
    try names.appendSlice(arena, "\"send\"");
    for (0..40) |index| try names.print(arena, ",\"name_{d}\"", .{index});
    const query = try arena.print(
        "{{\"from\":\"refs\",\"path\":\".\",\"into\":\"kit\"," ++
            "\"where\":{{\"name\":{{\"one_of\":[{s}]}}}}}}",
        .{names.items},
    );
    const res = try into_summary(arena, tmp.dir, query);
    try testing.expect(!res.failed);
    var calls: usize = 0;
    for (res.rows) |row| {
        try testing.expectEqualStrings("send", row.get("name").?.string);
        if (std.mem.eql(u8, row.get("path").?.string, "app/main.zig")) calls += 1;
    }
    try testing.expectEqual(@as(usize, 1), calls);
}

test "dep_graph: a word prefilter admits names next to UTF-8, operators and digits" {
    const gpa = testing.allocator;
    var words: std.hash_map.String(void) = .empty;
    defer words.deinit(gpa);
    try words.put(gpa, "send", {});
    try words.put(gpa, "b", {});
    try words.put(gpa, "x", {});
    try words.put(gpa, "ms", {});
    const needles: dep_graph.Needles = .{ .words = &words };
    try testing.expect(needles.admits("\xEF\xBB\xBFsend()"));
    try testing.expect(needles.admits("a\xE2\x89\xA0b"));
    try testing.expect(needles.admits("a\xC2\xA0b"));
    try testing.expect(needles.admits("2x"));
    try testing.expect(needles.admits("10_ms"));
    try testing.expect(needles.admits("10ms"));
    try testing.expect(!needles.admits("sender = resend; 2xs; _max"));
    try testing.expect(dep_graph.all_words(&.{ "send", "_x9" }));
    try testing.expect(!dep_graph.all_words(&.{ "send", "caf\xC3\xA9" }));
    try testing.expect(!dep_graph.all_words(&.{ "send", "2x" }));
    try testing.expect(!dep_graph.all_words(&.{ "send", "a.b" }));
    try testing.expect(!dep_graph.all_words(&.{""}));
}

test "dep_graph: refs into= with many names and one non-ASCII name keeps exact rows" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try write_file(io, tmp.dir, "kit/ops.zig",
        \\pub fn send() void {}
        \\
    );
    try write_file(io, tmp.dir, "app/main.zig",
        \\const ops = @import("../kit/ops.zig");
        \\pub fn main() void {
        \\    ops.send();
        \\}
        \\
    );
    var names: std.ArrayList(u8) = .empty;
    try names.appendSlice(arena, "\"send\",\"caf\xC3\xA9\"");
    for (0..40) |index| try names.print(arena, ",\"name_{d}\"", .{index});
    const query = try arena.print(
        "{{\"from\":\"refs\",\"path\":\".\",\"into\":\"kit\"," ++
            "\"where\":{{\"name\":{{\"one_of\":[{s}]}}}}}}",
        .{names.items},
    );
    const res = try into_summary(arena, tmp.dir, query);
    try testing.expect(!res.failed);
    var calls: usize = 0;
    for (res.rows) |row| {
        try testing.expectEqualStrings("send", row.get("name").?.string);
        if (std.mem.eql(u8, row.get("path").?.string, "app/main.zig")) calls += 1;
    }
    try testing.expectEqual(@as(usize, 1), calls);
}

test "dep_graph: refs into= AST return types, comment periods, nested guards, truncation" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    // 1. Rust: `fn f() -> Context` is NOT dropped, comment `.` before `send(x)` is NOT a
    // qualifier, and nested/chained unrelated member accesses are excluded.
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try write_file(io, tmp.dir, "src/lib.rs", "pub mod kit;\npub mod app;\n");
        try write_file(io, tmp.dir, "Cargo.toml",
            \\[package]
            \\name = "demo"
            \\version = "0.1.0"
            \\
        );
        try write_file(io, tmp.dir, "src/kit.rs",
            \\pub struct Context;
            \\pub fn send(_: i32) {}
            \\
        );
        try write_file(io, tmp.dir, "src/app.rs",
            \\use crate::kit::Context;
            \\use crate::kit::send;
            \\// Comment ending in a period.
            \\pub fn make(obj: i32) -> Context {
            \\    // Another trailing period.
            \\    send(obj);
            \\    let _ = obj.inner.Context;
            \\    let _ = get_obj().Context;
            \\    Context
            \\}
            \\
        );
        const rs = try into_summary(
            arena,
            tmp.dir,
            "{\"from\":\"refs\",\"path\":\"src/app.rs\",\"into\":\"src/kit.rs\"}",
        );
        try testing.expect(!rs.failed);
        try testing.expect(std.mem.find(
            u8,
            rs.rows_text,
            "Context 4 import src/kit.Context\n",
        ) != null);
        try testing.expect(std.mem.find(
            u8,
            rs.rows_text,
            "send 6 import src/kit.send\n",
        ) != null);
        try testing.expect(std.mem.find(u8, rs.rows_text, "Context 7 ") == null);
        try testing.expect(std.mem.find(u8, rs.rows_text, "Context 8 ") == null);
    }

    // 2. Python: `def f() -> Context:` is NOT dropped, comment `.` before `send(x)` is NOT a
    // qualifier, and nested member `obj.inner.Context` / `other.kit.send` are excluded.
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try write_file(io, tmp.dir, "kit/__init__.py", "");
        try write_file(io, tmp.dir, "kit/ctx.py",
            \\class Context:
            \\    pass
            \\def send(x):
            \\    return x
            \\
        );
        try write_file(io, tmp.dir, "app.py",
            \\from kit.ctx import Context, send
            \\# Comment ending with a dot.
            \\def make(obj) -> Context:
            \\    # Trigger call.
            \\    send(obj)
            \\    _ = obj.inner.Context
            \\    _ = other.kit.send
            \\    return Context()
            \\
        );
        const py = try into_summary(
            arena,
            tmp.dir,
            "{\"from\":\"refs\",\"path\":\"app.py\",\"into\":\"kit\"}",
        );
        try testing.expect(!py.failed);
        try testing.expect(std.mem.find(
            u8,
            py.rows_text,
            "Context 3 import kit/ctx.Context\n",
        ) != null);
        try testing.expect(std.mem.find(
            u8,
            py.rows_text,
            "send 5 import kit/ctx.send\n",
        ) != null);
        try testing.expect(std.mem.find(u8, py.rows_text, "Context 6 ") == null);
        try testing.expect(std.mem.find(u8, py.rows_text, "send 7 ") == null);
    }

    // 3. Truncated scan suppresses the zero-target footer hint.
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try write_file(io, tmp.dir, "kit/a.zig", "pub fn alpha() void {}\n");
        try write_file(io, tmp.dir, "kit/b.zig", "pub fn beta() void {}\n");
        try write_file(io, tmp.dir, "other.zig", "pub fn beta() void {}\n");
        const parsed = try parse_json(
            arena,
            "{\"from\":\"callers\",\"callee\":\"beta\",\"path\":\"other.zig\",\"into\":\"kit\"}",
        );
        const res = try dep_graph.execute_json(
            io,
            arena,
            tmp.dir,
            null,
            parsed,
            .{ .files_max = 1 },
        );
        try testing.expect(!res.failed);
        try testing.expect(res.truncated);
        try testing.expectEqual(@as(usize, 0), res.rows.len);
        try testing.expect(std.mem.find(u8, res.text, "no definitions of") == null);
    }
}

test "dep_graph: IntoCache reuses exact/superset scans and narrows refs by where.name" {
    const io = testing.io;
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try write_file(io, tmp.dir, "kit/ctx.zig",
        \\pub const Context = struct {
        \\    pub fn refresh(self: *Context) void {
        \\        _ = self;
        \\    }
        \\};
        \\pub const Rect = struct { w: u32 };
        \\
    );
    try write_file(io, tmp.dir, "app.zig",
        \\const kit = @import("kit/ctx.zig");
        \\pub fn use_both(ctx: *kit.Context, r: kit.Rect) void {
        \\    ctx.refresh();
        \\    _ = r;
        \\}
        \\
    );
    try write_file(io, tmp.dir, "other.zig",
        \\pub fn outside_only() void {}
        \\
    );

    var cache: dep_graph.IntoCache = .init(gpa);
    defer cache.deinit();

    // 1. Unfiltered refs scan populates cache; typed member `ctx.refresh` still resolves lazily.
    const all_req = try parse_json(
        arena,
        "{\"from\":\"refs\",\"into\":\"kit\",\"path\":\".\"}",
    );
    const all_res = try dep_graph.execute_json_cached(
        io,
        arena,
        tmp.dir,
        null,
        all_req,
        .{},
        &cache,
    );
    try testing.expect(!all_res.failed);
    try testing.expectEqual(@as(usize, 1), cache.count);
    var saw_refresh = false;
    var saw_context = false;
    for (all_res.rows) |row| {
        const name = if (row.get("name")) |v| (if (v == .string) v.string else "") else "";
        const target = if (row.get("target")) |v| (if (v == .string) v.string else "") else "";
        const via = if (row.get("via")) |v| (if (v == .string) v.string else "") else "";
        if (std.mem.eql(u8, name, "refresh") and
            std.mem.eql(u8, target, "Context.refresh") and
            std.mem.eql(u8, via, "type"))
        {
            saw_refresh = true;
        }
        if (std.mem.eql(u8, name, "Context")) saw_context = true;
    }
    try testing.expect(saw_refresh);
    try testing.expect(saw_context);

    // 2. Filtered branch (`where.name` one_of) hits the unfiltered superset cache (count stays 1).
    const filtered_req = try parse_json(
        arena,
        "{\"from\":\"refs\",\"into\":\"kit\",\"path\":\".\"," ++
            "\"where\":{\"name\":{\"one_of\":[\"Context\",\"Rect\"]}}}",
    );
    const filtered_res = try dep_graph.execute_json_cached(
        io,
        arena,
        tmp.dir,
        null,
        filtered_req,
        .{},
        &cache,
    );
    try testing.expect(!filtered_res.failed);
    try testing.expectEqual(@as(usize, 1), cache.count);
    try testing.expect(filtered_res.rows.len > 0);
    for (filtered_res.rows) |row| {
        const name = if (row.get("name")) |v| (if (v == .string) v.string else "") else "";
        try testing.expect(std.mem.eql(u8, name, "Context") or std.mem.eql(u8, name, "Rect"));
    }

    // 3. Clearing cache and running name-filtered query first caches the exact name-filter key,
    //    and a second agg branch over the same `one_of` hits it without growing cache.count.
    cache.clear();
    try testing.expectEqual(@as(usize, 0), cache.count);
    const agg1_req = try parse_json(
        arena,
        "{\"from\":\"refs\",\"into\":\"kit\",\"path\":\".\"," ++
            "\"where\":{\"name\":{\"one_of\":[\"Context\",\"Rect\"]}}," ++
            "\"group\":[\"name\"],\"agg\":{\"uses\":\"count\"}}",
    );
    const agg1 = try dep_graph.execute_json_cached(io, arena, tmp.dir, null, agg1_req, .{}, &cache);
    try testing.expect(!agg1.failed);
    try testing.expectEqual(@as(usize, 1), cache.count);
    try testing.expectEqual(@as(usize, 2), agg1.rows.len);

    const agg2_req = try parse_json(
        arena,
        "{\"from\":\"refs\",\"into\":\"kit\",\"path\":\".\"," ++
            "\"where\":{\"name\":{\"one_of\":[\"Rect\",\"Context\"]}}," ++
            "\"group\":[\"via\"],\"agg\":{\"n\":\"count\"}}",
    );
    const agg2 = try dep_graph.execute_json_cached(io, arena, tmp.dir, null, agg2_req, .{}, &cache);
    try testing.expect(!agg2.failed);
    try testing.expectEqual(@as(usize, 1), cache.count);
    try testing.expect(agg2.rows.len > 0);

    // 4. Zero-target hint still triggers with `where.name` needles prefilter for outside-only sym.
    const outside_req = try parse_json(
        arena,
        "{\"from\":\"refs\",\"into\":\"kit\",\"path\":\".\"," ++
            "\"where\":{\"name\":\"outside_only\"}}",
    );
    const outside_res = try dep_graph.execute_json_cached(
        io,
        arena,
        tmp.dir,
        null,
        outside_req,
        .{},
        &cache,
    );
    try testing.expect(!outside_res.failed);
    try testing.expectEqual(@as(usize, 0), outside_res.rows.len);
    try testing.expect(
        std.mem.find(u8, outside_res.text, "no definitions of \"outside_only\"") != null,
    );

    // 5. Duplicate needles in `one_of` must not cancel out or collide with another pair.
    cache.clear();
    const dup_ctx = try parse_json(
        arena,
        "{\"from\":\"refs\",\"into\":\"kit\",\"path\":\".\"," ++
            "\"where\":{\"name\":{\"one_of\":[\"Context\",\"Context\"]}}}",
    );
    const dup_ctx_res = try dep_graph.execute_json_cached(
        io,
        arena,
        tmp.dir,
        null,
        dup_ctx,
        .{},
        &cache,
    );
    try testing.expect(!dup_ctx_res.failed);
    try testing.expect(dup_ctx_res.rows.len > 0);
    const dup_rect = try parse_json(
        arena,
        "{\"from\":\"refs\",\"into\":\"kit\",\"path\":\".\"," ++
            "\"where\":{\"name\":{\"one_of\":[\"Rect\",\"Rect\"]}}}",
    );
    const dup_rect_res = try dep_graph.execute_json_cached(
        io,
        arena,
        tmp.dir,
        null,
        dup_rect,
        .{},
        &cache,
    );
    try testing.expect(!dup_rect_res.failed);
    try testing.expectEqual(@as(usize, 2), cache.count);
    try testing.expect(dup_rect_res.rows.len > 0);
    for (dup_rect_res.rows) |row| {
        const name = if (row.get("name")) |v| (if (v == .string) v.string else "") else "";
        try testing.expectEqualStrings("Rect", name);
    }

    // 6. Zero-target hints on callers must never leak across different missing symbols.
    cache.clear();
    try write_file(io, tmp.dir, "other2.zig", "pub fn second_outside() void {}\n");
    const c1 = try parse_json(
        arena,
        "{\"from\":\"callers\",\"into\":\"kit\",\"path\":\".\"," ++
            "\"callee\":\"outside_only\"}",
    );
    const c1_res = try dep_graph.execute_json_cached(io, arena, tmp.dir, null, c1, .{}, &cache);
    try testing.expect(!c1_res.failed);
    try testing.expect(
        std.mem.find(u8, c1_res.text, "no definitions of \"outside_only\"") != null,
    );
    const c2 = try parse_json(
        arena,
        "{\"from\":\"callers\",\"into\":\"kit\",\"path\":\".\"," ++
            "\"callee\":\"second_outside\"}",
    );
    const c2_res = try dep_graph.execute_json_cached(io, arena, tmp.dir, null, c2, .{}, &cache);
    try testing.expect(!c2_res.failed);
    try testing.expect(
        std.mem.find(u8, c2_res.text, "no definitions of \"outside_only\"") == null,
    );
    try testing.expect(
        std.mem.find(u8, c2_res.text, "no definitions of \"second_outside\"") != null,
    );
}

fn into_callers_where(
    io: std.Io,
    arena: std.mem.Allocator,
    dir: std.Io.Dir,
    cache: *dep_graph.IntoCache,
    callee: []const u8,
) !dep_graph.QueryResult {
    const json = try std.fmt.allocPrint(
        arena,
        "{{\"from\":\"callers\",\"into\":\"kit\",\"path\":\".\"," ++
            "\"where\":{{\"callee\":\"{s}\"}}}}",
        .{callee},
    );
    const res = try dep_graph.execute_json_cached(
        io,
        arena,
        dir,
        null,
        try parse_json(arena, json),
        .{},
        cache,
    );
    try testing.expect(!res.failed);
    return res;
}

fn has_outside_hint(res: dep_graph.QueryResult) bool {
    return std.mem.find(u8, res.text, "definitions exist outside") != null;
}

test "dep_graph: IntoCache keeps one entry per key across repeated missing symbols" {
    const io = testing.io;
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try write_file(io, tmp.dir, "kit/a.zig", "pub fn alpha() void {}\n");
    try write_file(io, tmp.dir, "app.zig",
        \\const kit = @import("kit/a.zig");
        \\pub fn run() void {
        \\    kit.alpha();
        \\}
        \\
    );
    try write_file(io, tmp.dir, "other.zig", "pub fn outside_only() void {}\n");

    var cache: dep_graph.IntoCache = .init(gpa);
    defer cache.deinit();

    // 1. Missing symbols in any order share one key: the entry is reused, never duplicated.
    const syms = [_][]const u8{
        "missingA",     "missingB", "missingB", "outside_only", "missingA",
        "outside_only", "missingC", "missingD", "missingE",     "missingF",
        "missingG",     "missingH", "missingI", "missingA",     "outside_only",
    };
    for (syms) |sym| {
        const res = try into_callers_where(io, arena, tmp.dir, &cache, sym);
        try testing.expectEqual(@as(usize, 0), res.rows.len);
        try testing.expectEqual(@as(usize, 1), cache.count);
        try testing.expectEqual(std.mem.eql(u8, sym, "outside_only"), has_outside_hint(res));
    }

    // 2. A repeated missing symbol does not scan again: a definition added after the first
    //    miss stays unseen (a rescan would give the outside hint).
    try write_file(io, tmp.dir, "late.zig", "pub fn missingB() void {}\n");
    const again = try into_callers_where(io, arena, tmp.dir, &cache, "missingB");
    try testing.expectEqual(@as(usize, 0), again.rows.len);
    try testing.expect(!has_outside_hint(again));
    try testing.expectEqual(@as(usize, 1), cache.count);

    // 3. The warm superset survives: a hit query still answers from the same entry.
    const hit = try into_callers_where(io, arena, tmp.dir, &cache, "kit.alpha");
    try testing.expect(hit.rows.len > 0);
    try testing.expectEqual(@as(usize, 1), cache.count);

    // 4. Past ZERO_HINTS_MAX symbols the oldest drops first and scans again; the newest stays.
    cache.clear();
    const n = dep_graph.IntoCache.ZERO_HINTS_MAX + 1;
    for (0..n) |i| {
        const sym = try std.fmt.allocPrint(arena, "evict_{d}", .{i});
        const res = try into_callers_where(io, arena, tmp.dir, &cache, sym);
        try testing.expectEqual(@as(usize, 0), res.rows.len);
        try testing.expectEqual(@as(usize, 1), cache.count);
    }
    const last = try std.fmt.allocPrint(arena, "evict_{d}", .{n - 1});
    const late_src = try std.fmt.allocPrint(
        arena,
        "pub fn evict_0() void {{}}\npub fn {s}() void {{}}\n",
        .{last},
    );
    try write_file(io, tmp.dir, "late_evict.zig", late_src);
    const kept = try into_callers_where(io, arena, tmp.dir, &cache, last);
    try testing.expect(!has_outside_hint(kept));
    const evicted = try into_callers_where(io, arena, tmp.dir, &cache, "evict_0");
    try testing.expect(has_outside_hint(evicted));
    try testing.expectEqual(@as(usize, 1), cache.count);
}

test "dep_graph: records filter and count as the general pipeline does with their rows" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const base: dep_graph.IntoRecord = .{
        .path = "app/a.zig",
        .line = 9,
        .target = "kit/k.zig",
        .via = .import,
        .name = "kit.open",
        .enclosing = "run",
        .enclosing_type = "",
        .text = "kit.open(1)",
        .test_block = false,
        .resolved_callee = "kit.open",
        .resolved_path = "kit/k.zig",
    };
    var records: [5]dep_graph.IntoRecord = @splat(base);
    records[1].line = 100;
    records[1].test_block = true;
    records[2].path = "app/b.zig";
    records[2].name = "close";
    records[2].resolved_callee = "std.close";
    records[2].target = null;
    records[3].path = "z.zig";
    records[3].enclosing = "12";
    records[3].enclosing_type = "App";
    records[3].test_block = null;
    records[4].path = "app/b.zig";
    records[4].via = .text;
    records[4].name = "";

    const table: dep_graph.IntoTable = .of(.calls);
    const rows = try arena.alloc(dep_graph.Row, records.len);
    for (&records, rows) |*record, *row| row.* = try record.to_row(arena, table);

    const wheres = [_][]const u8{
        \\{}
        ,
        \\{"leaf":"open"}
        ,
        \\{"leaf":["open","close"],"test_block":false}
        ,
        \\{"target":{"ne":"kit/k.zig"}}
        ,
        \\{"target":{"not_in":["kit/k.zig"]},"path":{"contains":["","b."]}}
        ,
        \\{"target":{"not_contains":"kit"}}
        ,
        \\{"target":{"contains":"kit"},"path":{"not_prefix":"app/"}}
        ,
        \\{"callee":{"prefix":["kit.","clo"]},"path":{"suffix":"b.zig"}}
        ,
        \\{"callee":{"not_suffix":["open"]}}
        ,
        \\{"test_block":{"ne":true}}
        ,
        \\{"is_external":true}
        ,
        \\{"line":{"gt":9}}
        ,
        \\{"line":9,"leaf":"open"}
        ,
        \\{"enclosing":{"match":"^r"}}
        ,
        \\{"callee":{"one_of":[]}}
        ,
        \\{"leaf":"absent"}
        ,
        \\{"no_column":"x"}
        ,
        \\{"leaf":{"no_operator":"x"}}
        ,
    };
    const aggs = [_][]const u8{
        \\{}
        ,
        \\{"limit":2,"offset":1,"order":["-line","path"],"select":["path","line"]}
        ,
        \\{"group":["leaf"]}
        ,
        \\{"group":["target"],"agg":{"n":"count","t":"count(target)"},"order":["-n"]}
        ,
        \\{"group":["dir","test_block"],"agg":{"n":"count(*)"},"order":["-n","dir"],"limit":2}
        ,
        \\{"agg":{"n":"count","files":"count_distinct(path)","s":"sum(line)"}}
        ,
        \\{"agg":{"lo":"min(line)","hi":"max(line)","p":"max(path)","e":"sum(enclosing)"}}
        ,
        \\{"group":["path"],"agg":{"t":"count_if(test_block)","o":"count_if(leaf=='open')"}}
        ,
        \\{"group":["path"],"agg":{"n":"count"},"select":["n"],"order":["path"],"offset":1}
        ,
        \\{"group":["path"],"agg":{"mean":"avg(line)","one":"first(callee)"}}
        ,
        \\{"group":["path"],"agg":{"n":"collect_distinct(leaf)"}}
        ,
        \\{"group":["no_column"]}
        ,
        \\{"agg":{"n":"no_operator(line)"}}
        ,
        \\{"agg":{"n":"sum(no_column)"}}
        ,
        \\{"group":["path"],"order":["no_column"]}
        ,
    };
    for (wheres) |where_text| for (aggs) |agg_text| {
        errdefer std.debug.print("where {s}\nquery {s}\n", .{ where_text, agg_text });
        const where = try std.json.parseFromSliceLeaky(std.json.Value, arena, where_text, .{});
        const query = try std.json.parseFromSliceLeaky(std.json.Value, arena, agg_text, .{});
        const limit: ?u32 = if (query.object.get("limit")) |n| @intCast(n.integer) else null;
        const offset: u32 = if (query.object.get("offset")) |n| @intCast(n.integer) else 0;
        const req: dep_graph.QueryRequest = .{
            .table = .callers,
            .where = where,
            .select = try file_query.parse_string_array(arena, query.object.get("select")),
            .group = try file_query.parse_column_array(arena, query.object.get("group")),
            .agg = query.object.get("agg"),
            .order = try file_query.parse_column_array(arena, query.object.get("order")),
            .limit = limit,
            .offset = offset,
        };
        const filter: dep_graph.IntoFilter = try .init(arena, table, req.where);
        const got = try dep_graph.into_result(arena, &records, table, filter, 3, false, req, .{});
        const want = try file_query.run_pipeline(
            arena,
            try arena.dupe(dep_graph.Row, rows),
            table.names,
            table.label,
            3,
            false,
            .{
                .where = req.where,
                .select = req.select,
                .group = req.group,
                .agg = req.agg,
                .order = req.order,
                .limit = req.limit,
                .offset = req.offset,
                .grouped_output = req.group.len == 0,
            },
            .{},
        );
        try testing.expectEqual(want.failed, got.failed);
        try testing.expectEqualStrings(want.text, got.text);
        try testing.expectEqualDeep(want.columns, got.columns);
        try testing.expectEqual(want.totals_rows, got.totals_rows);
        try testing.expectEqual(want.totals_files, got.totals_files);
        try testing.expectEqual(want.rows.len, got.rows.len);
        for (want.rows, got.rows) |want_row, got_row| {
            try testing.expectEqualDeep(want_row.keys(), got_row.keys());
            try testing.expectEqualDeep(want_row.values(), got_row.values());
        }
    };
}

test "dep_graph: a word after digits is found up to the length of the longest name" {
    const gpa = std.testing.allocator;
    var words: std.hash_map.String(void) = .empty;
    defer words.deinit(gpa);
    try words.put(gpa, "x", {});
    try words.put(gpa, "abc", {});
    const needles: dep_graph.Needles = .{ .words = &words, .word_len_max = 3 };
    try std.testing.expect(needles.admits("1e3x"));
    try std.testing.expect(needles.admits("0f0abc"));
    try std.testing.expect(!needles.admits("1e3xy"));
    try std.testing.expect(!needles.admits("0abcd"));
}

test "dep_graph: into scan keeps where rows in one pass when the cache rows overflow" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const base: dep_graph.IntoRecord = .{
        .path = "app/a.zig",
        .line = 9,
        .target = "kit/k.zig",
        .via = .import,
        .name = "kit.open",
        .enclosing = "run",
        .enclosing_type = "",
        .text = "kit.open(1)",
        .test_block = false,
    };
    var records: [5]dep_graph.IntoRecord = @splat(base);
    records[1].test_block = true;
    records[3].test_block = true;
    records[4].test_block = true;
    const table: dep_graph.IntoTable = .of(.calls);
    const where = try parse_json(arena, "{\"test_block\":false}");
    const filter: dep_graph.IntoFilter = try .init(arena, table, where);
    const start: dep_graph.IntoCollect = .{
        .arena = arena,
        .table = table,
        .filter = filter,
        .where = where,
        .prechecks = true,
        .keeps_all = true,
        .cacheable = true,
    };

    // More records than the cache holds: the cache stops, and the kept rows stay whole.
    var overflow = start;
    overflow.rows_max = 3;
    for (records) |record| try testing.expect(try overflow.add(record, null));
    try testing.expect(!overflow.cacheable);
    try testing.expectEqual(@as(usize, 2), overflow.records.items.len);
    for (overflow.records.items) |record| {
        try testing.expectEqual(@as(?bool, false), record.test_block);
    }

    // Within the limit: one scan gives every record to the cache and the kept rows to the query.
    var fits = start;
    fits.rows_max = records.len;
    for (records) |record| try testing.expect(try fits.add(record, "zig"));
    try testing.expect(fits.cacheable);
    try testing.expectEqual(records.len, fits.cache_records().len);
    try testing.expectEqual(@as(usize, 2), fits.records.items.len);
    try testing.expectEqual(@as(usize, 2), fits.text.get("zig").?);
    try testing.expectEqual(records.len, fits.text_all.get("zig").?);

    // More kept rows than the limit: the scan stops, truncated.
    var full = start;
    full.rows_max = 1;
    try testing.expect(try full.add(records[0], null));
    try testing.expect(!try full.add(records[2], null));
    try testing.expect(!full.cacheable);
    try testing.expectEqual(@as(usize, 1), full.records.items.len);
}

test "dep_graph: refs into skip only the files that cannot reach into" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try write_file(io, tmp.dir, "kit/ctx.zig",
        \\pub const Context = struct { w: u32 };
        \\pub fn make() Context {
        \\    return .{ .w = 1 };
        \\}
        \\
    );
    try write_file(io, tmp.dir, "kit/use.zig",
        \\const ctx = @import("ctx.zig");
        \\pub fn area(c: ctx.Context) u32 {
        \\    return c.w;
        \\}
        \\
    );
    try write_file(io, tmp.dir, "kit/root.zig",
        \\pub const Context = @import("ctx.zig").Context;
        \\
    );
    try write_file(io, tmp.dir, "app.zig",
        \\const kit = @import("kit/ctx.zig");
        \\pub fn run(c: kit.Context) void {
        \\    _ = c;
        \\}
        \\
    );
    try write_file(io, tmp.dir, "app2.zig",
        \\const root = @import("kit/root.zig");
        \\pub fn run2(c: root.Context) void {
        \\    _ = c;
        \\}
        \\
    );
    try write_file(io, tmp.dir, "app3.zig",
        \\const Context = @import("kit/ctx.zig").Context;
        \\pub fn run3(c: Context) void {
        \\    _ = c;
        \\}
        \\
    );
    try write_file(io, tmp.dir, "far.zig",
        \\const Context = struct { w: u32 };
        \\pub fn far(c: Context) void {
        \\    _ = c;
        \\}
        \\
    );
    try write_file(io, tmp.dir, "notes.sse", "Context make Context\n");

    const req = try parse_json(arena, "{\"from\":\"refs\",\"into\":\"kit\",\"path\":\".\"}");
    const res = try dep_graph.execute_json(io, arena, tmp.dir, null, req, .{});
    try testing.expect(!res.failed);
    const wanted = [_][]const u8{ "kit/ctx.zig", "kit/use.zig", "app.zig", "app2.zig", "app3.zig" };
    var seen: [wanted.len]bool = @splat(false);
    for (res.rows) |row| {
        const path = if (row.get("path")) |v| (if (v == .string) v.string else "") else "";
        try testing.expect(!std.mem.eql(u8, path, "far.zig"));
        try testing.expect(!std.mem.eql(u8, path, "notes.sse"));
        for (wanted, &seen) |want, *hit| {
            if (std.mem.eql(u8, path, want)) hit.* = true;
        }
    }
    errdefer std.debug.print("{s}\n", .{res.text});
    for (seen) |hit| try testing.expect(hit);
}

test "dep_graph: into note skips configured builtins and names unresolved imports" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try write_file(io, tmp.dir, "kit/ctx.zig",
        \\const std = @import("std");
        \\const builtin = @import("builtin");
        \\pub const Context = struct { w: u32 };
        \\pub fn make() Context {
        \\    _ = std;
        \\    _ = builtin;
        \\    return .{ .w = 1 };
        \\}
        \\
    );
    try write_file(io, tmp.dir, "app.zig",
        \\const std = @import("std");
        \\const kit = @import("kit/ctx.zig");
        \\pub fn run(c: kit.Context) void {
        \\    _ = std;
        \\    _ = c;
        \\}
        \\
    );

    const req = try parse_json(arena, "{\"from\":\"refs\",\"into\":\"kit\",\"path\":\".\"}");
    const clean = try dep_graph.execute_json(io, arena, tmp.dir, null, req, .{});
    try testing.expect(!clean.failed);
    try testing.expect(std.mem.find(u8, clean.test_note, "imports with no file") == null);

    try write_file(io, tmp.dir, "ext.zig",
        \\const std = @import("std");
        \\const build_options = @import("build_options");
        \\const kit = @import("kit/ctx.zig");
        \\pub fn run2(c: kit.Context) void {
        \\    _ = std;
        \\    _ = build_options;
        \\    _ = c;
        \\}
        \\
    );
    const with_ext = try dep_graph.execute_json(io, arena, tmp.dir, null, req, .{});
    try testing.expect(!with_ext.failed);
    try testing.expect(std.mem.find(u8, with_ext.test_note, "zig 1 (build_options)") != null);
    try testing.expect(std.mem.find(u8, with_ext.test_note, "std") == null);
}

test "dep_graph: unknown-language relative imports are not marked external" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try write_file(io, tmp.dir, "App.svelte",
        \\<script lang="ts">
        \\import {
        \\    foo,
        \\    bar,
        \\} from "./utils";
        \\import pkg from "svelte";
        \\</script>
        \\
    );

    const req = try parse_json(arena, "{\"from\":\"imports\",\"path\":\".\"}");
    const res = try dep_graph.execute_json(io, arena, tmp.dir, null, req, .{});
    try testing.expect(!res.failed);
    try testing.expectEqual(@as(usize, 2), res.rows.len);
    var saw_utils = false;
    var saw_svelte = false;
    for (res.rows) |row| {
        const target = row.get("target").?.string;
        const is_ext = row.get("is_external").?.boolean;
        try testing.expect(!std.mem.eql(u8, target, "{"));
        if (std.mem.eql(u8, target, "./utils")) {
            saw_utils = true;
            try testing.expect(!is_ext);
        } else if (std.mem.eql(u8, target, "svelte")) {
            saw_svelte = true;
            try testing.expect(is_ext);
        }
    }
    try testing.expect(saw_utils and saw_svelte);
}
