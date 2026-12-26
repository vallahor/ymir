const std = @import("std");
const Allocator = std.mem.Allocator;
const JsonValue = std.json.Value;
const repo_query = @import("repo_query.zig");
const run_repo_query = repo_query.run_repo_query;
const run_repo_query_with_options = repo_query.run_repo_query_with_options;
const Searcher = @import("../search/backends.zig");
const context_budget = @import("../codemode/context_budget.zig");
const test_options = @import("test_options");
const clone_handle = repo_query.clone_handle;
const glob_match = repo_query.glob_match;
const CellValue = repo_query.CellValue;
const compare_cells = repo_query.compare_cells;
const ast_query = @import("../syntax/ast_query.zig");
const Scout = @import("tool.zig").Scout;
const Source = @import("query.zig").Source;
const Store = @import("store.zig");
// ---------------------------------------------------------------------------
// Comprehensive Unit & Contract Tests
// ---------------------------------------------------------------------------

const tree_module = @import("tree.zig");
const TreeFinder = @import("../syntax/tree_finder.zig");

const TestFixture = struct {
    tmp: std.testing.TmpDir,
    root_path: []const u8,
    disk: tree_module.DiskTree,
    tf: TreeFinder,
    store: Store,
    scout: Scout,

    fn init(arena: Allocator) !*TestFixture {
        const self = try arena.create(TestFixture);
        self.tmp = std.testing.tmpDir(.{});
        self.root_path = try self.tmp.dir.realPathFileAlloc(std.testing.io, ".", arena);

        // Populate a realistic mini-repo covering Zig, Markdown, YAML, JSON, TOML, ZON
        try write_file(self.tmp.dir, "src/main.zig",
            \\/// Entry module doc comment
            \\const std = @import("std");
            \\const cfg = @import("config.zig");
            \\
            \\pub fn start_server(port: u16) void {
            \\    // start listener
            \\    const banner = "ymir-ready";
            \\    cfg.listen(port, banner);
            \\}
            \\
            \\fn helper() u32 {
            \\    return 42;
            \\}
        );
        try write_file(self.tmp.dir, "src/config.zig",
            \\pub fn listen(port: u16, msg: []const u8) void {
            \\    _ = port;
            \\    _ = msg;
            \\}
        );
        try write_file(self.tmp.dir, "docs/README.md",
            \\# Ymir
            \\See [Architecture](docs/arch.md) for details.
            \\## Quick Start
            \\```zig
            \\const x = 1;
            \\```
            \\Visit <https://example.org/docs>.
        );
        try write_file(self.tmp.dir, "config/app.yaml",
            \\server:
            \\  port: 8080
            \\  host: localhost
        );
        try write_file(self.tmp.dir, "config/app.json",
            \\{"server": {"port": 9090, "tls": true}}
        );
        try write_file(self.tmp.dir, "config/app.toml",
            \\[server]
            \\port = 7070
            \\mode = "fast"
        );
        try write_file(self.tmp.dir, "build.zig.zon",
            \\.{
            \\    .name = "ymir",
            \\    .server = .{
            \\        .port = 6060,
            \\    },
            \\}
        );

        self.disk = .{ .io = std.testing.io, .root = self.tmp.dir };
        self.tf = .{ .io = std.testing.io };
        self.store = Store.init(std.testing.allocator, "rq".*);
        self.store.root = self.root_path;
        var t = self.disk.tree();
        t.checkout = self.root_path;
        self.scout = .{
            .io = std.testing.io,
            .tree = t,
            .finder = self.tf.finder(),
            .store = &self.store,
            .session = "sess-1",
        };
        return self;
    }

    fn deinit(self: *TestFixture) void {
        self.store.deinit();
        self.tf.deinit();
        self.tmp.cleanup();
    }

    fn write_file(dir: std.Io.Dir, sub_path: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(sub_path)) |parent| {
            try dir.createDirPath(std.testing.io, parent);
        }
        try dir.writeFile(std.testing.io, .{ .sub_path = sub_path, .data = data });
    }
};

test "repo_query: all 11 universal entities across Zig, Markdown, YAML, JSON, TOML, ZON" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fx = try TestFixture.init(arena);
    defer fx.deinit();

    // 1. files
    {
        const r = try run_repo_query(&fx.scout, arena,
            \\{"from":"files","glob":"*.zig","order":"path"}
        , true);
        try std.testing.expect(!r.failed);
        try std.testing.expect(std.mem.find(u8, r.details_json, "src/config.zig") != null);
        try std.testing.expect(std.mem.find(u8, r.details_json, "src/main.zig") != null);
    }

    // 2. symbols
    {
        const r = try run_repo_query(&fx.scout, arena,
            \\{"from":"symbols","where":{"name":"start_server"}}
        , true);
        try std.testing.expect(!r.failed);
        try std.testing.expect(
            std.mem.find(u8, r.details_json, "\"name\":\"start_server\"") != null,
        );
        try std.testing.expect(std.mem.find(u8, r.details_json, "\"kind\":\"function\"") != null);
    }

    // 3. calls
    {
        const r = try run_repo_query(&fx.scout, arena,
            \\{"from":"calls","where":{"callee":{"contains":"listen"}}}
        , true);
        try std.testing.expect(!r.failed);
        try std.testing.expect(std.mem.find(u8, r.details_json, "cfg.listen") != null);
        try std.testing.expect(
            std.mem.find(u8, r.details_json, "\"enclosing\":\"start_server\"") != null,
        );
    }

    // 4. strings
    {
        const r = try run_repo_query(&fx.scout, arena,
            \\{"from":"strings","where":{"value":"ymir-ready"}}
        , true);
        try std.testing.expect(!r.failed);
        try std.testing.expect(
            std.mem.find(u8, r.details_json, "\"value\":\"ymir-ready\"") != null,
        );
    }

    // 5. comments
    {
        const r = try run_repo_query(&fx.scout, arena,
            \\{"from":"comments","where":{"kind":"doc"}}
        , true);
        try std.testing.expect(!r.failed);
        try std.testing.expect(
            std.mem.find(u8, r.details_json, "Entry module doc comment") != null,
        );
    }

    // 6. imports
    {
        const r = try run_repo_query(&fx.scout, arena,
            \\{"from":"imports","where":{"target":"config.zig"}}
        , true);
        try std.testing.expect(!r.failed);
        try std.testing.expect(std.mem.find(u8, r.details_json, "\"alias\":\"cfg\"") != null);
    }

    // 7. refs
    {
        const r = try run_repo_query(&fx.scout, arena,
            \\{"from":"refs","where":{"name":"banner","enclosing":"start_server"}}
        , true);
        try std.testing.expect(!r.failed);
        try std.testing.expect(std.mem.find(u8, r.details_json, "\"name\":\"banner\"") != null);
    }

    // 8. headings
    {
        const r = try run_repo_query(&fx.scout, arena,
            \\{"from":"headings","where":{"level":2}}
        , true);
        try std.testing.expect(!r.failed);
        try std.testing.expect(
            std.mem.find(u8, r.details_json, "\"text\":\"Quick Start\"") != null,
        );
        try std.testing.expect(std.mem.find(u8, r.details_json, "\"parent\":\"Ymir\"") != null);
    }

    // 9. code_blocks
    {
        const r = try run_repo_query(&fx.scout, arena,
            \\{"from":"code_blocks","where":{"lang":"zig"}}
        , true);
        try std.testing.expect(!r.failed);
        try std.testing.expect(
            std.mem.find(u8, r.details_json, "\"heading\":\"Quick Start\"") != null,
        );
    }

    // 10. links
    {
        const r = try run_repo_query(&fx.scout, arena,
            \\{"from":"links","where":{"target":{"prefix":"docs/"}}}
        , true);
        try std.testing.expect(!r.failed);
        try std.testing.expect(
            std.mem.find(u8, r.details_json, "\"text\":\"Architecture\"") != null,
        );
    }

    // 11. pairs across YAML, JSON, TOML, ZON
    {
        const r = try run_repo_query(&fx.scout, arena,
            \\{"from":"pairs","where":{"key_path":"server.port"},"order":"value"}
        , true);
        try std.testing.expect(!r.failed);
        try std.testing.expect(std.mem.find(u8, r.details_json, "6060") != null);
        try std.testing.expect(std.mem.find(u8, r.details_json, "7070") != null);
        try std.testing.expect(std.mem.find(u8, r.details_json, "8080") != null);
        try std.testing.expect(std.mem.find(u8, r.details_json, "9090") != null);
    }
}

test "repo_query: Level 2 from=ast captures, inside, pre-filter, did_you_mean" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fx = try TestFixture.init(arena);
    defer fx.deinit();

    // Capture filter + inside filter + literal pre-filter
    {
        const r = try run_repo_query(&fx.scout, arena,
            \\{"from":"ast","lang":"zig",
            \\"match":"(call_expression function: (_) @fn)",
            \\"where":{"fn":{"contains":"listen"}},"inside":"start_server"}
        , true);
        try std.testing.expect(!r.failed);
        try std.testing.expect(std.mem.find(u8, r.details_json, "cfg.listen") != null);
        // Test prefilter explicitly with a unique literal present in only one file.
    }

    // Explicit literal pre-filter skips non-matching files without parsing them
    {
        const r = try run_repo_query(&fx.scout, arena,
            \\{"from":"ast","lang":"zig","match":"(string) @s",
            \\"contains":"ymir-ready","where":{"s":{"contains":"ymir-ready"}}}
        , true);
        try std.testing.expect(!r.failed);
        const parsed = try std.json.parseFromSliceLeaky(JsonValue, arena, r.details_json, .{});
        try std.testing.expect(parsed.object.get("files_skipped_prefilter").?.integer >= 1);
        try std.testing.expectEqual(@as(i64, 1), parsed.object.get("files_parsed").?.integer);
        try std.testing.expectEqual(@as(i64, 1), parsed.object.get("count").?.integer);
    }

    // not_inside excludes matches inside `start_server`
    {
        const r = try run_repo_query(&fx.scout, arena,
            \\{"from":"ast","lang":"zig",
            \\"match":"(function_declaration name: (identifier) @fn)",
            \\"not_inside":"start_server"}
        , true);
        try std.testing.expect(!r.failed);
        try std.testing.expect(std.mem.find(u8, r.details_json, "helper") != null);
    }

    // Unknown node kind -> runtime did_you_mean recovery
    {
        const r = try run_repo_query(&fx.scout, arena,
            \\{"from":"ast","lang":"zig","match":"(function_decl name: (identifier) @fn)"}
        , true);
        try std.testing.expect(r.failed);
        try std.testing.expect(std.mem.find(u8, r.text, "did you mean") != null);
        try std.testing.expect(std.mem.find(u8, r.details_json, "function_declaration") != null);
    }
}

test "repo_query: bounded scans, continue, from=<qid> refinement, recall, clone" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fx = try TestFixture.init(arena);
    defer fx.deinit();

    // Tighten parses_max to 1 to force a bounded partial scan
    fx.scout.bounds.parses_max = 1;
    const first = try run_repo_query(&fx.scout, arena,
        \\{"from":"symbols","lang":"zig"}
    , true);
    try std.testing.expect(!first.failed);
    const p1 = try std.json.parseFromSliceLeaky(JsonValue, arena, first.details_json, .{});
    try std.testing.expect(p1.object.get("partial").?.bool);
    try std.testing.expectEqualStrings("parses_max", p1.object.get("partial_reason").?.string);
    const reason_text = "partial=true, partial_reason=parses_max";
    try std.testing.expect(std.mem.find(u8, first.text, reason_text) != null);
    try std.testing.expect(p1.object.get("next_file") != null);
    const qid = p1.object.get("qid").?.string;
    try std.testing.expect(qid.len > 0);

    // Continue from the bounded scan handle
    const cont_req = try std.fmt.allocPrint(arena, "{{\"continue\":\"{s}\"}}", .{qid});
    const second = try run_repo_query(&fx.scout, arena, cont_req, true);
    try std.testing.expect(!second.failed);

    // Restore parses_max and test `from="<qid>"` refinement + `recall` + `clone_handle`
    fx.scout.bounds.parses_max = 64;
    const all_pairs = try run_repo_query(&fx.scout, arena,
        \\{"from":"pairs"}
    , true);
    const pp = try std.json.parseFromSliceLeaky(JsonValue, arena, all_pairs.details_json, .{});
    const pairs_qid = pp.object.get("qid").?.string;

    // Refine stored rows via `from="<qid>"` without rescanning
    const refine_req = try std.fmt.allocPrint(
        arena,
        "{{\"from\":\"{s}\",\"where\":{{\"key\":\"port\",\"value\":{{\"gt\":7000}}}}}}",
        .{pairs_qid},
    );
    const refined = try run_repo_query(&fx.scout, arena, refine_req, true);
    try std.testing.expect(!refined.failed);
    try std.testing.expect(std.mem.find(u8, refined.details_json, "8080") != null);
    try std.testing.expect(std.mem.find(u8, refined.details_json, "9090") != null);
    try std.testing.expect(std.mem.find(u8, refined.details_json, "6060") == null);

    // Recall stored handle
    const recall_req = try std.fmt.allocPrint(arena, "{{\"recall\":\"{s}\"}}", .{pairs_qid});
    const recalled = try run_repo_query(&fx.scout, arena, recall_req, false);
    try std.testing.expect(!recalled.failed);
    try std.testing.expect(std.mem.find(u8, recalled.text, "recalled") != null);

    // Clone handle to a child subagent store
    var child_store = Store.init(std.testing.allocator, "ch".*);
    defer child_store.deinit();
    child_store.root = fx.root_path;
    var child_scout = fx.scout;
    child_scout.store = &child_store;
    child_scout.session = "child-sess";
    const cloned_id = (try clone_handle(
        &fx.scout,
        &child_scout,
        arena,
        pairs_qid,
    )) orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.endsWith(u8, cloned_id, "-ch"));
    const child_recall_req = try std.fmt.allocPrint(arena, "{{\"recall\":\"{s}\"}}", .{cloned_id});
    const child_recalled = try run_repo_query(&child_scout, arena, child_recall_req, false);
    try std.testing.expect(!child_recalled.failed);
    try std.testing.expect(std.mem.find(u8, child_recalled.text, "clone of") != null);
}

test "repo_query: agg, having, formats, where operators, and queries batching" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fx = try TestFixture.init(arena);
    defer fx.deinit();

    // group + agg + having + order
    {
        const r = try run_repo_query(&fx.scout, arena,
            \\{"from":"files","group":"lang",
            \\"agg":{"n":"count","total_bytes":{"sum":"bytes"}},
            \\"having":{"n":{"ge":1}},"order":"-n"}
        , true);
        try std.testing.expect(!r.failed);
        try std.testing.expect(std.mem.find(u8, r.details_json, "\"lang\":\"zig\"") != null);
        try std.testing.expect(std.mem.find(u8, r.details_json, "\"n\":2") != null);
    }

    // format=map with by=
    {
        const r = try run_repo_query(&fx.scout, arena,
            \\{"from":"pairs","where":{"key_path":"server.port"},
            \\"format":"map","by":"path","value":"value"}
        , false);
        try std.testing.expect(!r.failed);
        try std.testing.expect(std.mem.find(u8, r.text, "\"config/app.yaml\":\"8080\"") != null);
    }

    // format=values + select
    {
        const r = try run_repo_query(&fx.scout, arena,
            \\{"from":"symbols","lang":"zig","select":["name"],"order":"name","format":"values"}
        , false);
        try std.testing.expect(!r.failed);
        try std.testing.expect(std.mem.find(u8, r.text, "\"start_server\"") != null);
    }

    // format=grouped + format=summary
    {
        const g = try run_repo_query(&fx.scout, arena,
            \\{"from":"files","format":"grouped","by":"lang"}
        , false);
        try std.testing.expect(!g.failed);
        try std.testing.expect(std.mem.find(u8, g.text, "\"zig\":[") != null);

        const s = try run_repo_query(&fx.scout, arena,
            \\{"from":"files","format":"summary"}
        , false);
        try std.testing.expect(!s.failed);
        try std.testing.expect(std.mem.find(u8, s.text, "entity=files") != null);
    }

    // queries batching with `from="<earlier_id>"`
    {
        const r = try run_repo_query(&fx.scout, arena,
            \\{"queries":[{"id":"all_p","from":"pairs"},
            \\{"id":"ports","from":"all_p",
            \\"where":{"key":"port","value":{"between":[7000,9000]}}}]}
        , true);
        try std.testing.expect(!r.failed);
        try std.testing.expect(std.mem.find(u8, r.text, "=== ports ===") != null);
        try std.testing.expect(std.mem.find(u8, r.details_json, "8080") != null);
    }

    // Mistyped entity -> did_you_mean
    {
        const r = try run_repo_query(&fx.scout, arena,
            \\{"from":"symbolz"}
        , true);
        try std.testing.expect(r.failed);
        try std.testing.expect(std.mem.find(u8, r.text, "symbols") != null);
    }
}

test "repo_query: a guessed row obeys where, a computed count and a row count" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fx = try TestFixture.init(arena);
    defer fx.deinit();
    try TestFixture.write_file(fx.tmp.dir, "ios/App.swift",
        \\public func bootApp() {
        \\    launchEngine(1)
        \\}
        \\public func stopApp() {
        \\    launchEngine(2)
        \\}
    );
    const kept = try run_repo_query(&fx.scout, arena,
        \\{"from":"symbols","path":"ios","where":{"name":"bootApp"}}
    , true);
    try std.testing.expect(std.mem.find(u8, kept.details_json, "bootApp") != null);
    try std.testing.expect(std.mem.find(u8, kept.details_json, "stopApp") == null);
    const calls = try run_repo_query(&fx.scout, arena,
        \\{"from":"calls","path":"ios","where":{"callee":"absent"}}
    , true);
    errdefer std.debug.print("{s}\n", .{calls.details_json});
    try std.testing.expect(std.mem.find(u8, calls.details_json, "\"rows\":[]") != null);
}

test "repo_query: a call names the function that holds it, for each grammar" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fx = try TestFixture.init(arena);
    defer fx.deinit();
    const files = [_][2][]const u8{
        .{ "poly/a.c", "void holder(struct buf *b) { b->go(1); }\n" },
        .{
            "poly/b.cpp",
            "struct S { int n; };\nint holder(S *s) { int t = 0; t += s->go(); return t; }\n",
        },
        .{ "poly/c.cs", "class C {\n  int holder() { int x = go(); return x; }\n}\n" },
        .{ "poly/d.php", "<?php\nclass C { function holder() { return $this->go(); } }\n" },
        .{ "poly/e.js", "const o = 1;\nfunction holder() {\n  const x = go();\n  return x;\n}\n" },
        .{ "poly/f.java", "class C {\n  int holder() { int x = go(); return x; }\n}\n" },
        .{ "poly/g.lua", "local M = {}\nM.holder = function()\n  return go()\nend\n" },
    };
    for (files) |file| try TestFixture.write_file(fx.tmp.dir, file[0], file[1]);
    const calls = try run_repo_query(&fx.scout, arena,
        \\{"from":"calls","path":"poly","where":{"leaf":"go"},"select":["path","enclosing"]}
    , true);
    errdefer std.debug.print("{s}\n", .{calls.details_json});
    var held: u32 = 0;
    var at: usize = 0;
    while (std.mem.findPos(u8, calls.details_json, at, "holder\"")) |found| {
        at = found + 1;
        held += 1;
    }
    try std.testing.expectEqual(files.len, held);
}

test "repo_query: grammar-less and uninstalled-grammar fallback and install hint" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fx = try TestFixture.init(arena);
    defer fx.deinit();

    // Add a Swift file (downloadable grammar) and a custom DSL file (no grammar)
    try TestFixture.write_file(fx.tmp.dir, "ios/App.swift",
        \\/// App entry point
        \\import Foundation
        \\public func bootApp() {
        \\    let msg = "swift-ready"
        \\    launchEngine(msg)
        \\}
    );
    try TestFixture.write_file(fx.tmp.dir, "scripts/custom.dsl",
        \\// Custom DSL comment
        \\def runTask()
        \\  notify("dsl-ok")
    );

    // Symbols on grammar-less + Swift files return results with fallback coverage + install hint
    {
        const r = try run_repo_query(&fx.scout, arena,
            \\{"from":"symbols","path":"ios"}
        , true);
        try std.testing.expect(!r.failed);
        try std.testing.expect(std.mem.find(u8, r.details_json, "\"name\":\"bootApp\"") != null);
        try std.testing.expect(
            std.mem.find(u8, r.details_json, "\"coverage\":\"fallback\"") != null,
        );
        try std.testing.expect(std.mem.find(u8, r.details_json, "\"fallback_files\":1") != null);
        try std.testing.expect(std.mem.find(u8, r.details_json, "fallback_notes") != null);
        try std.testing.expect(std.mem.find(u8, r.text, "coverage=fallback") != null);
    }

    // Calls + strings + imports on fallback files
    {
        const calls = try run_repo_query(&fx.scout, arena,
            \\{"from":"calls","path":"ios"}
        , true);
        try std.testing.expect(!calls.failed);
        try std.testing.expect(
            std.mem.find(u8, calls.details_json, "\"callee\":\"launchEngine\"") != null,
        );
        try std.testing.expect(
            std.mem.find(u8, calls.details_json, "\"coverage\":\"fallback\"") != null,
        );

        const strs = try run_repo_query(&fx.scout, arena,
            \\{"from":"strings","path":"scripts"}
        , true);
        try std.testing.expect(!strs.failed);
        try std.testing.expect(std.mem.find(u8, strs.details_json, "\"value\":\"dsl-ok\"") != null);
        try std.testing.expect(
            std.mem.find(u8, strs.details_json, "\"coverage\":\"fallback\"") != null,
        );

        const imps = try run_repo_query(&fx.scout, arena,
            \\{"from":"imports","path":"ios"}
        , true);
        try std.testing.expect(!imps.failed);
        try std.testing.expect(
            std.mem.find(u8, imps.details_json, "\"target\":\"Foundation\"") != null,
        );
    }

    // Mixed repo (Zig + Swift) reports coverage="mixed"
    {
        const mixed = try run_repo_query(&fx.scout, arena,
            \\{"from":"symbols","paths":["src","ios"]}
        , true);
        try std.testing.expect(!mixed.failed);
        try std.testing.expect(
            std.mem.find(u8, mixed.details_json, "\"coverage\":\"mixed\"") != null,
        );
        try std.testing.expect(std.mem.find(u8, mixed.details_json, "start_server") != null);
        try std.testing.expect(std.mem.find(u8, mixed.details_json, "bootApp") != null);
    }
}

test "repo_query: recursive glob_match (** followed by *)" {
    try std.testing.expect(glob_match("**/*.zig", "main.zig"));
    try std.testing.expect(glob_match("**/*.zig", "src/main.zig"));
    try std.testing.expect(glob_match("**/*.zig", "src/a/b/main.zig"));
    try std.testing.expect(!glob_match("**/*.zig", "src/main.rs"));
    try std.testing.expect(glob_match("src/**/*.zig", "src/main.zig"));
    try std.testing.expect(glob_match("src/**/*.zig", "src/sub/main.zig"));
    try std.testing.expect(glob_match("src/**/*.zig", "src/a/b/c.zig"));
    try std.testing.expect(!glob_match("src/**/*.zig", "src_other/main.zig"));
    try std.testing.expect(!glob_match("src/*.zig", "src/sub/main.zig"));

    // Segment boundary checks for `**/` (must not match mid-segment suffixes)
    try std.testing.expect(glob_match("**/main.zig", "main.zig"));
    try std.testing.expect(glob_match("**/main.zig", "src/main.zig"));
    try std.testing.expect(glob_match("**/main.zig", "a/b/main.zig"));
    try std.testing.expect(!glob_match("**/main.zig", "src/not_main.zig"));
    try std.testing.expect(!glob_match("src/**/foo.zig", "src/bar_foo.zig"));
    try std.testing.expect(!glob_match("a/**/b.zig", "a/xb.zig"));
    try std.testing.expect(glob_match("src/**/foo.zig", "src/foo.zig"));
    try std.testing.expect(glob_match("src/**/foo.zig", "src/bar/foo.zig"));
}

test "repo_query: glob_match expands {a,b} groups within the limits" {
    try std.testing.expect(glob_match("src/{a,b}/*.zig", "src/a/main.zig"));
    try std.testing.expect(glob_match("src/{a,b}/*.zig", "src/b/main.zig"));
    try std.testing.expect(!glob_match("src/{a,b}/*.zig", "src/c/main.zig"));
    try std.testing.expect(glob_match("*.{zig,zon}", "build.zig.zon"));
    try std.testing.expect(glob_match("**/*.{zig,md}", "docs/a/readme.md"));
    try std.testing.expect(!glob_match("**/*.{zig,md}", "docs/a/readme.txt"));
    try std.testing.expect(glob_match("{src,docs}/{a,b}.zig", "docs/b.zig"));
    try std.testing.expect(!glob_match("{src,docs}/{a,b}.zig", "docs/c.zig"));
    // A `{` with no `}` is a literal byte.
    try std.testing.expect(glob_match("a{b.zig", "a{b.zig"));
    try std.testing.expectEqual(null, repo_query.glob_brace_error("src/{a,b}/*.zig"));

    // A group inside a group, and more patterns than the limit, are errors and match no path.
    const nested = repo_query.glob_brace_error("src/{a,{b,c}}/*.zig") orelse
        return error.TestExpectedError;
    try std.testing.expect(std.mem.find(u8, nested, "inside a {a,b} group") != null);
    try std.testing.expect(!glob_match("src/{a,{b,c}}/*.zig", "src/a/main.zig"));
    const wide = "{a,b,c,d,e}{a,b,c,d,e}{a,b,c,d,e}";
    const many = repo_query.glob_brace_error(wide) orelse return error.TestExpectedError;
    try std.testing.expect(std.mem.find(u8, many, "more than 64 patterns") != null);
    try std.testing.expect(!glob_match(wide, "aaa"));
}

test "repo_query: negated slash-less glob excludes matching directory segments" {
    const rooted = repo_query.glob_match_rooted;
    try std.testing.expect(!glob_match("!*test*,!*Test*", "tests/regression.rs"));
    try std.testing.expect(!glob_match("!*test*,!*Test*", "crates/matcher/tests/util.rs"));
    try std.testing.expect(!glob_match("!*test*,!*Test*", "server/src/runner/testdata/a.txt"));
    try std.testing.expect(glob_match("!*test*,!*Test*", "crates/core/main.rs"));
    try std.testing.expect(!rooted("!*test*", "/tmp/test_ws", "/tmp/test_ws/tests/a.rs"));
    try std.testing.expect(rooted("!*test*", "/tmp/test_ws", "/tmp/test_ws/src/main.rs"));
    // Positive slash-less globs remain basename/path only.
    try std.testing.expect(!glob_match("main*", "maintenance/app.zig"));
}

test "repo_query: a glob with a slash is read from path" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const cases = [_][3][]const u8{
        .{ "src", "git/*.zig", "src/git/*.zig" },
        .{ "src", "src/git/*.zig", "src/git/*.zig" },
        .{ "src/", "/git/*.zig", "src/git/*.zig" },
        .{ "src", "*.zig,!git/{a,b}.zig", "*.zig,!src/git/{a,b}.zig" },
        .{ "src", "srcs/*.zig", "src/srcs/*.zig" },
        .{ ".", "git/*.zig", "git/*.zig" },
        .{ "/opt/lib", "a/*.md", "/opt/lib/a/*.md" },
    };
    for (cases) |case| {
        const scoped = try repo_query.scope_glob(arena, &.{case[0]}, case[1]);
        try std.testing.expectEqualStrings(case[2], scoped);
    }
    const two = try repo_query.scope_glob(arena, &.{ "a", "b" }, "x/*.zig,*.md");
    try std.testing.expectEqualStrings("a/x/*.zig,b/x/*.zig,*.md", two);
    const plain = try repo_query.expand_glob(arena, "src/{a,b}.zig");
    try std.testing.expectEqual(@as(usize, 2), plain.len);
    try std.testing.expectEqualStrings("src/a.zig", plain[0]);
    try std.testing.expectEqualStrings("src/b.zig", plain[1]);

    const fx = try TestFixture.init(arena);
    defer fx.deinit();
    try TestFixture.write_file(fx.tmp.dir, "lib/git/a.txt", "a\n");
    try TestFixture.write_file(fx.tmp.dir, "lib/log/b.txt", "b\n");
    const requests = [_]struct { args: []const u8, path: []const u8 }{
        .{
            .args = "{\"from\":\"files\",\"path\":\"lib\",\"glob\":\"git/*.txt\"}",
            .path = "lib/git/a.txt",
        },
        .{
            .args = "{\"from\":\"files\",\"path\":\"lib\",\"glob\":\"*.txt,!git/*\"}",
            .path = "lib/log/b.txt",
        },
        // A root that is a file is matched with its whole path.
        .{
            .args = "{\"from\":\"files\",\"path\":\"lib/git/a.txt\",\"glob\":\"lib/**/*.txt\"}",
            .path = "lib/git/a.txt",
        },
    };
    for (requests) |request| {
        const res = try run_repo_query(&fx.scout, arena, request.args, true);
        try std.testing.expect(!res.failed);
        const parsed = try std.json.parseFromSliceLeaky(JsonValue, arena, res.details_json, .{});
        const rows = parsed.object.get("rows").?.array.items;
        try std.testing.expectEqual(@as(usize, 1), rows.len);
        try std.testing.expectEqualStrings(request.path, rows[0].object.get("path").?.string);
    }
}
test "repo_query: path_depth counts from an absolute root as from a relative one" {
    try std.testing.expectEqual(1, repo_query.path_depth("docs", "docs/a.md"));
    try std.testing.expectEqual(2, repo_query.path_depth("docs/", "docs/api/a.md"));
    try std.testing.expectEqual(1, repo_query.path_depth(".", "a.md"));
    // A root outside the project is absolute, and so are the paths under it.
    try std.testing.expectEqual(1, repo_query.path_depth("/opt/lib", "/opt/lib/a.md"));
    try std.testing.expectEqual(2, repo_query.path_depth("/opt/lib/", "/opt/lib/api/a.md"));
    try std.testing.expectEqual(1, repo_query.path_depth("/", "/opt"));
}

test "repo_query: from=files reports non-zero bytes and lines for where, order, and agg" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fx = try TestFixture.init(arena);
    defer fx.deinit();

    const r = try run_repo_query(&fx.scout, arena,
        \\{"from":"files","where":{"bytes":{"gt":0},"lines":{"gt":0}},"order":"-bytes"}
    , true);
    try std.testing.expect(!r.failed);
    const parsed = try std.json.parseFromSliceLeaky(JsonValue, arena, r.details_json, .{});
    const rows = parsed.object.get("rows").?.array.items;
    try std.testing.expect(rows.len >= 5);
    for (rows) |row| {
        try std.testing.expect(row.object.get("bytes").?.integer > 0);
        try std.testing.expect(row.object.get("lines").?.integer > 0);
    }

    const agg = try run_repo_query(&fx.scout, arena,
        \\{"from":"files","group":"lang","agg":{"total_bytes":{"sum":"bytes"}}}
    , true);
    try std.testing.expect(!agg.failed);
    const agg_p = try std.json.parseFromSliceLeaky(JsonValue, arena, agg.details_json, .{});
    var saw_nonzero = false;
    for (agg_p.object.get("rows").?.array.items) |row| {
        const tb = row.object.get("total_bytes").?;
        const val: f64 = switch (tb) {
            .integer => |i| @floatFromInt(i),
            .float => |f| f,
            else => 0,
        };
        if (val > 0) saw_nonzero = true;
    }
    try std.testing.expect(saw_nonzero);
}

test "repo_query: from=files measures a file over the load bound and stays complete" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fx = try TestFixture.init(arena);
    defer fx.deinit();
    // src/main.zig is larger than this bound, so the scan does not load its content.
    fx.scout.bounds.file_bytes_max = 64;

    const data = try fx.tmp.dir.readFileAlloc(
        std.testing.io,
        "src/main.zig",
        arena,
        .limited(4096),
    );
    try std.testing.expect(data.len > 64);
    const expected_lines: i64 = @intCast(std.mem.count(u8, data, "\n") + 1);

    const r = try run_repo_query(&fx.scout, arena,
        \\{"from":"files","where":{"bytes":{"gt":64}},"order":"-bytes"}
    , true);
    try std.testing.expect(!r.failed);
    try std.testing.expect(std.mem.find(u8, r.text, "partial") == null);
    const parsed = try std.json.parseFromSliceLeaky(JsonValue, arena, r.details_json, .{});
    try std.testing.expect(!parsed.object.get("partial").?.bool);
    var saw_main = false;
    for (parsed.object.get("rows").?.array.items) |row| {
        if (!std.mem.eql(u8, row.object.get("path").?.string, "src/main.zig")) continue;
        saw_main = true;
        const bytes = row.object.get("bytes").?.integer;
        try std.testing.expectEqual(@as(i64, @intCast(data.len)), bytes);
        try std.testing.expectEqual(expected_lines, row.object.get("lines").?.integer);
    }
    try std.testing.expect(saw_main);
}

test "repo_query: read_scope denial on recall, from=<qid> refinement, and clone_handle" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fx = try TestFixture.init(arena);
    defer fx.deinit();

    const first = try run_repo_query(&fx.scout, arena,
        \\{"from":"pairs","path":"config"}
    , true);
    try std.testing.expect(!first.failed);
    const p1 = try std.json.parseFromSliceLeaky(JsonValue, arena, first.details_json, .{});
    const qid = p1.object.get("qid").?.string;

    // Restrict read_scope so any "config" path is denied.
    const DenyConfig = struct {
        fn check(_: *anyopaque, _: Allocator, path: []const u8) Allocator.Error![]const u8 {
            if (std.mem.find(u8, path, "/config") != null or
                std.mem.startsWith(u8, path, "config"))
            {
                return "denied by read_scope";
            }
            return "";
        }
    };
    var deny_ctx: u8 = 0;
    var restricted = fx.scout;
    restricted.tree.read_scope = .{
        .context = @ptrCast(&deny_ctx),
        .check = DenyConfig.check,
    };

    // 1. recall must be blocked
    const recall_req = try std.fmt.allocPrint(arena, "{{\"recall\":\"{s}\"}}", .{qid});
    const rec = try run_repo_query(&restricted, arena, recall_req, false);
    try std.testing.expect(rec.failed);
    try std.testing.expect(std.mem.find(u8, rec.text, "blocked") != null);

    // 2. from="<qid>" refinement must be blocked
    const refine_req = try std.fmt.allocPrint(arena, "{{\"from\":\"{s}\"}}", .{qid});
    const refined = try run_repo_query(&restricted, arena, refine_req, false);
    try std.testing.expect(refined.failed);
    try std.testing.expect(std.mem.find(u8, refined.text, "blocked") != null);

    // 3. clone_handle into restricted child must return null
    var child_store = Store.init(std.testing.allocator, "ch".*);
    defer child_store.deinit();
    child_store.root = fx.root_path;
    var child_scout = restricted;
    child_scout.store = &child_store;
    child_scout.session = "child-denied";
    const cloned = try clone_handle(&fx.scout, &child_scout, arena, qid);
    try std.testing.expect(cloned == null);
}

test "repo_query: parses_max preserves fallback coverage, notes, and accurate files_scanned" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fx = try TestFixture.init(arena);
    defer fx.deinit();

    try TestFixture.write_file(fx.tmp.dir, "a_first.swift",
        \\func swift_one() {
        \\    log("hi")
        \\}
    );
    try TestFixture.write_file(fx.tmp.dir, "z_second.swift",
        \\func swift_two() {
        \\    log("bye")
        \\}
    );

    fx.scout.bounds.parses_max = 1;
    const r = try run_repo_query(&fx.scout, arena,
        \\{"from":"symbols","glob":"*.swift"}
    , true);
    try std.testing.expect(!r.failed);
    const parsed = try std.json.parseFromSliceLeaky(JsonValue, arena, r.details_json, .{});
    try std.testing.expect(parsed.object.get("partial").?.bool);
    try std.testing.expectEqual(@as(i64, 1), parsed.object.get("files_scanned").?.integer);
    try std.testing.expectEqual(@as(i64, 1), parsed.object.get("fallback_files").?.integer);
    try std.testing.expectEqualStrings("fallback", parsed.object.get("coverage").?.string);
    const notes = parsed.object.get("fallback_notes").?.array.items;
    try std.testing.expect(notes.len >= 1);
    // Plain text output must also render fallback notes.
    try std.testing.expect(std.mem.find(u8, r.text, "fallback:") != null);
}

test "repo_query: NaN, Inf, mixed-type comparisons, and fail-closed unknown WhereOp/Format/AggOp" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Non-finite floats must be rejected by as_number() and ordered safely by compare_cells().
    const nan_cell: CellValue = .{ .float = std.math.nan(f64) };
    const inf_cell: CellValue = .{ .float = std.math.inf(f64) };
    const str_nan: CellValue = .{ .string = "NaN" };
    try std.testing.expect(nan_cell.as_number() == null);
    try std.testing.expect(inf_cell.as_number() == null);
    try std.testing.expect(str_nan.as_number() == null);

    // Transitivity of compare_cells across mixed types: null < bool < number < string
    const cells = [_]CellValue{
        .null,
        nan_cell,
        .{ .boolean = false },
        .{ .boolean = true },
        .{ .int = 2 },
        .{ .float = 3.5 },
        .{ .int = 10 },
        .{ .string = "10" },
        .{ .string = "2" },
    };
    for (cells, 0..) |a, i| {
        for (cells, 0..) |b, j| {
            const ab = compare_cells(a, b);
            const ba = compare_cells(b, a);
            try std.testing.expectEqual(ab.invert(), ba);
            for (cells) |c| {
                const bc = compare_cells(b, c);
                const ac = compare_cells(a, c);
                if (ab == .lt and bc == .lt) try std.testing.expectEqual(std.math.Order.lt, ac);
                if (ab == .eq and bc == .eq) try std.testing.expectEqual(std.math.Order.eq, ac);
            }
            _ = i;
            _ = j;
        }
    }

    const fx = try TestFixture.init(arena);
    defer fx.deinit();

    // Unknown WhereOp must fail closed.
    const bad_op = try run_repo_query(&fx.scout, arena,
        \\{"from":"files","where":{"bytes":{"bogus_op":1}}}
    , true);
    try std.testing.expect(bad_op.failed);
    try std.testing.expect(std.mem.find(u8, bad_op.text, "unknown_operator") != null);

    // Unknown Format must fail closed.
    const bad_fmt = try run_repo_query(&fx.scout, arena,
        \\{"from":"files","format":"xml_bogus"}
    , true);
    try std.testing.expect(bad_fmt.failed);
    try std.testing.expect(std.mem.find(u8, bad_fmt.text, "unknown format") != null);

    // Unknown AggOp must fail closed.
    const bad_agg = try run_repo_query(&fx.scout, arena,
        \\{"from":"files","group":"lang","agg":{"x":{"median_bogus":"bytes"}}}
    , true);
    try std.testing.expect(bad_agg.failed);
    try std.testing.expect(std.mem.find(u8, bad_agg.text, "unknown_agg") != null);

    // Ordered predicate on incomparable type (string vs int) returns 0 rows, not false positive.
    const mixed = try run_repo_query(&fx.scout, arena,
        \\{"from":"files","where":{"path":{"gt":100}}}
    , true);
    try std.testing.expect(!mixed.failed);
    const mp = try std.json.parseFromSliceLeaky(JsonValue, arena, mixed.details_json, .{});
    try std.testing.expectEqual(@as(usize, 0), mp.object.get("rows").?.array.items.len);
}

test "repo_query: continue drains next_offset before advancing next_file_index without row loss" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fx = try TestFixture.init(arena);
    defer fx.deinit();

    // Get full baseline of zig symbols (start_server, helper in main.zig; listen in config.zig)
    const full = try run_repo_query(&fx.scout, arena,
        \\{"from":"symbols","lang":"zig"}
    , true);
    try std.testing.expect(!full.failed);
    const full_p = try std.json.parseFromSliceLeaky(JsonValue, arena, full.details_json, .{});
    const expected_total = full_p.object.get("rows").?.array.items.len;
    try std.testing.expect(expected_total >= 3);

    // Now scan with parses_max=1 AND limit=1 so file 0 has multiple rows AND more files remain.
    fx.scout.bounds.parses_max = 1;
    var collected: usize = 0;
    var res = try run_repo_query(&fx.scout, arena,
        \\{"from":"symbols","lang":"zig","limit":1}
    , true);
    var pages: usize = 0;
    while (pages < 10) : (pages += 1) {
        try std.testing.expect(!res.failed);
        const p = try std.json.parseFromSliceLeaky(JsonValue, arena, res.details_json, .{});
        collected += p.object.get("rows").?.array.items.len;
        if (!p.object.get("more").?.bool) break;
        const qid = p.object.get("qid").?.string;
        const cont_req = try std.fmt.allocPrint(arena, "{{\"continue\":\"{s}\"}}", .{qid});
        res = try run_repo_query(&fx.scout, arena, cont_req, true);
    }
    try std.testing.expectEqual(expected_total, collected);
}

test "ast_query: extract_literals soundness on multi-pattern, nested brackets, optional groups" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Multi-pattern top-level query -> must return empty
    const multi = try ast_query.extract_literals(arena, "(a \"foo\") (b \"bar\")");
    try std.testing.expectEqual(@as(usize, 0), multi.len);

    // Nested brackets `[ ... [...] "z" ]` -> `"z"` is still inside alternation -> empty
    const nested = try ast_query.extract_literals(arena, "[(a [\"xx\" \"yy\"]) \"zz\"]");
    try std.testing.expectEqual(@as(usize, 0), nested.len);

    // Optional parenthesized group `((a "opt")?)` -> `"opt"` dropped
    const opt_grp = try ast_query.extract_literals(arena, "(root (child \"opt\")?)");
    try std.testing.expectEqual(@as(usize, 0), opt_grp.len);

    // Multi-arg positive predicate -> must not require both
    const multi_arg = try ast_query.extract_literals(
        arena,
        "(fn name: (id) @n (#eq? @n \"alpha\" \"beta\"))",
    );
    try std.testing.expectEqual(@as(usize, 0), multi_arg.len);

    // Single unconditional pattern with single-arg #eq? -> extracts literal
    const single = try ast_query.extract_literals(
        arena,
        "(fn name: (id) @n (#eq? @n \"start_server\"))",
    );
    try std.testing.expectEqual(@as(usize, 1), single.len);
    try std.testing.expectEqualStrings("start_server", single[0]);
}

test "repo_query: walk skips symlinks pointing outside root" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fx = try TestFixture.init(arena);
    defer fx.deinit();

    var outside = std.testing.tmpDir(.{});
    defer outside.cleanup();
    try TestFixture.write_file(outside.dir, "secret.zig",
        \\pub fn leaked_outside_secret() void {
        \\    const token = "TOP_SECRET_OUTSIDE_TOKEN";
        \\    _ = token;
        \\}
    );
    const outside_file = try outside.dir.realPathFileAlloc(std.testing.io, "secret.zig", arena);
    const outside_dir = try outside.dir.realPathFileAlloc(std.testing.io, ".", arena);

    // Create file and directory symlinks inside the workspace pointing outside root
    try fx.tmp.dir.symLink(std.testing.io, outside_file, "src/escape.zig", .{});
    try fx.tmp.dir.symLink(
        std.testing.io,
        outside_dir,
        "linked_outside",
        .{ .is_directory = true },
    );

    // Scanning files, symbols, and strings must not traverse or leak outside content
    for ([_][]const u8{
        "{\"from\":\"files\"}",
        "{\"from\":\"symbols\"}",
        "{\"from\":\"strings\"}",
    }) |req| {
        const r = try run_repo_query(&fx.scout, arena, req, true);
        try std.testing.expect(!r.failed);
        try std.testing.expect(std.mem.find(u8, r.details_json, "leaked_outside_secret") == null);
        try std.testing.expect(
            std.mem.find(u8, r.details_json, "TOP_SECRET_OUTSIDE_TOKEN") == null,
        );
        try std.testing.expect(std.mem.find(u8, r.details_json, "secret.zig") == null);
    }
}

test "repo_query: a folder outside the project takes its own ignore rules, not the project's" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fx = try TestFixture.init(arena);
    defer fx.deinit();
    try TestFixture.write_file(fx.tmp.dir, ".ignore", "*.txt\n");
    var outside = std.testing.tmpDir(.{});
    defer outside.cleanup();
    try TestFixture.write_file(outside.dir, "shots/.ignore", "drop.md\n");
    for ([_][]const u8{ "shots/a.txt", "shots/drop.md", "shots/keep.md" }) |path| {
        try TestFixture.write_file(outside.dir, path, "text\n");
    }
    const folder = try outside.dir.realPathFileAlloc(std.testing.io, "shots", arena);

    const Case = struct { path: []const u8, glob: []const u8, names: []const []const u8 };
    for ([_]Case{
        .{ .path = folder, .glob = "*", .names = &.{ "a.txt", "keep.md" } },
        .{ .path = folder, .glob = "*.txt", .names = &.{"a.txt"} },
        // A file outside the project is not under the project's rules too.
        .{
            .path = try std.fs.path.join(arena, &.{ folder, "a.txt" }),
            .glob = "*",
            .names = &.{"a.txt"},
        },
    }) |case| {
        const request = try std.json.Stringify.valueAlloc(arena, .{
            .from = "files",
            .path = case.path,
            .glob = case.glob,
            .order = "path",
        }, .{});
        const r = try run_repo_query(&fx.scout, arena, request, true);
        try std.testing.expect(!r.failed);
        const parsed = try std.json.parseFromSliceLeaky(JsonValue, arena, r.details_json, .{});
        const rows = (parsed.object.get("rows") orelse return error.MissingRows).array.items;
        try std.testing.expectEqual(case.names.len, rows.len);
        for (case.names, rows) |name, row| {
            const path = row.object.get("path") orelse return error.MissingPath;
            try std.testing.expectEqualStrings(name, std.fs.path.basename(path.string));
        }
    }
}

test "repo_query: from=files target names a link's target only when it is asked for" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fx = try TestFixture.init(arena);
    defer fx.deinit();
    var outside = std.testing.tmpDir(.{});
    defer outside.cleanup();
    try TestFixture.write_file(outside.dir, "secret.zig", "const x = 1;\n");
    const outside_file = try outside.dir.realPathFileAlloc(std.testing.io, "secret.zig", arena);
    try fx.tmp.dir.symLink(std.testing.io, "main.zig", "src/inside.zig", .{});
    try fx.tmp.dir.symLink(std.testing.io, outside_file, "src/escape.zig", .{});

    const plain = try run_repo_query(&fx.scout, arena, "{\"from\":\"files\"}", true);
    try std.testing.expect(!plain.failed);
    try std.testing.expect(std.mem.find(u8, plain.details_json, "inside.zig") == null);
    try std.testing.expect(std.mem.find(u8, plain.details_json, "\"target\"") == null);

    const r = try run_repo_query(&fx.scout, arena,
        \\{"from":"files","select":["path","target"],"where":{"target":{"ne":null}},
        \\"order":"path"}
    , true);
    try std.testing.expect(!r.failed);
    try std.testing.expect(std.mem.find(u8, r.details_json, "secret.zig") == null);
    const parsed = try std.json.parseFromSliceLeaky(JsonValue, arena, r.details_json, .{});
    const rows = parsed.object.get("rows").?.array.items;
    try std.testing.expectEqual(2, rows.len);
    try std.testing.expectEqualStrings("src/escape.zig", rows[0].object.get("path").?.string);
    try std.testing.expectEqualStrings(
        "(outside the project)",
        rows[0].object.get("target").?.string,
    );
    try std.testing.expectEqualStrings("src/inside.zig", rows[1].object.get("path").?.string);
    try std.testing.expectEqualStrings("src/main.zig", rows[1].object.get("target").?.string);

    // A link row's kind is link, next to the file and folder rows of the wide view.
    const kinds = try run_repo_query(&fx.scout, arena,
        \\{"from":"files","select":["path","kind","target"],"where":{"kind":"link"},
        \\"order":"path"}
    , true);
    try std.testing.expect(!kinds.failed);
    const kind_json = try std.json.parseFromSliceLeaky(JsonValue, arena, kinds.details_json, .{});
    const kind_rows = kind_json.object.get("rows").?.array.items;
    try std.testing.expectEqual(2, kind_rows.len);
    try std.testing.expectEqualStrings("src/escape.zig", kind_rows[0].object.get("path").?.string);
    try std.testing.expectEqualStrings("link", kind_rows[1].object.get("kind").?.string);
}

test "repo_query: binary files with NUL bytes are handled safely without corrupting results" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fx = try TestFixture.init(arena);
    defer fx.deinit();

    const bin_payload = "\x7fELF\x00\x00pub fn ghost_binary_fn() void { " ++
        "const s = \"BINARY_SENTINEL\"; }\x00\xff\xfe";
    try TestFixture.write_file(fx.tmp.dir, "assets/blob.bin", bin_payload);
    try TestFixture.write_file(fx.tmp.dir, "src/binary_named.zig", bin_payload);

    // 1. from=files succeeds and produces valid JSON with normal text files intact
    {
        const r = try run_repo_query(
            &fx.scout,
            arena,
            "{\"from\":\"files\",\"order\":\"path\"}",
            true,
        );
        try std.testing.expect(!r.failed);
        _ = try std.json.parseFromSliceLeaky(JsonValue, arena, r.details_json, .{});
        try std.testing.expect(std.mem.find(u8, r.details_json, "src/main.zig") != null);
        try std.testing.expect(std.mem.findScalar(u8, r.details_json, 0) == null);
    }

    // 2. Code/text entities skip binary content without crashing or leaking NUL/binary sentinels
    for ([_][]const u8{
        "{\"from\":\"symbols\"}",
        "{\"from\":\"strings\"}",
        "{\"from\":\"calls\"}",
        "{\"from\":\"ast\",\"lang\":\"zig\",\"match\":\"(identifier) @id\"}",
    }) |req| {
        const r = try run_repo_query(&fx.scout, arena, req, true);
        try std.testing.expect(!r.failed);
        _ = try std.json.parseFromSliceLeaky(JsonValue, arena, r.details_json, .{});
        try std.testing.expect(std.mem.findScalar(u8, r.details_json, 0) == null);
        try std.testing.expect(std.mem.find(u8, r.details_json, "ghost_binary_fn") == null);
        try std.testing.expect(std.mem.find(u8, r.details_json, "BINARY_SENTINEL") == null);
    }

    // 3. Normal text symbols remain unaffected
    {
        const r = try run_repo_query(
            &fx.scout,
            arena,
            "{\"from\":\"symbols\",\"where\":{\"name\":\"start_server\"}}",
            true,
        );
        try std.testing.expect(!r.failed);
        try std.testing.expect(
            std.mem.find(u8, r.details_json, "\"name\":\"start_server\"") != null,
        );
    }
}

test "repo_query: forgiving ops, order, partial select, fallback, and TOON fx2" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fx = try TestFixture.init(arena);
    defer fx.deinit();

    // 1. Plain array implicit `in`, `one_of`, `any_of`, `starts_with`, `ends_with`, `ne`, `not_in`
    {
        const r = try run_repo_query(
            &fx.scout,
            arena,
            "{\"from\":\"symbols\",\"path\":\"src\"," ++
                "\"where\":{\"kind\":[\"function\",\"method\"]," ++
                "\"name\":{\"starts_with\":\"start_\",\"ends_with\":\"server\"}}," ++
                "\"order\":\"line Desc\"}",
            true,
        );
        try std.testing.expect(!r.failed);
        try std.testing.expect(std.mem.startsWith(u8, r.text, "summary: symbols ("));
        try std.testing.expect(std.mem.find(u8, r.text, "shown: all") != null);
        // Grouped by path with rawtail on text:raw
        try std.testing.expect(std.mem.find(u8, r.text, "\"src/main.zig\"[") != null);
        try std.testing.expect(std.mem.find(u8, r.text, "text:raw") != null);
    }
    {
        const r = try run_repo_query(
            &fx.scout,
            arena,
            "{\"from\":\"symbols\",\"path\":\"src\"," ++
                "\"where\":{\"kind\":{\"one_of\":[\"function\"]}," ++
                "\"name\":{\"any_of\":[\"start_server\"],\"ne\":\"other\"," ++
                "\"not_in\":[\"missing\"]}}," ++
                "\"order\":\"line ASC\"}",
            true,
        );
        try std.testing.expect(!r.failed);
        try std.testing.expect(std.mem.find(u8, r.details_json, "start_server") != null);
    }

    // 2. Partial select degradation: valid + unknown -> usable rows + note
    {
        const r = try run_repo_query(
            &fx.scout,
            arena,
            "{\"from\":\"symbols\",\"path\":\"src\",\"select\":[\"name\",\"line\",\"namme\"]}",
            true,
        );
        try std.testing.expect(!r.failed);
        try std.testing.expect(std.mem.find(u8, r.text, "note: ignored") != null);
        try std.testing.expect(std.mem.find(u8, r.text, "did you mean: name") != null);
        try std.testing.expect(std.mem.find(u8, r.text, "start_server") != null);
    }

    // 3. All-unknown select -> Error-as-prompt
    {
        const r = try run_repo_query(
            &fx.scout,
            arena,
            "{\"from\":\"symbols\",\"path\":\"src\",\"select\":[\"totally_unknown_field\"]}",
            true,
        );
        try std.testing.expect(r.failed);
        try std.testing.expect(std.mem.find(u8, r.text, "Error:") != null);
        try std.testing.expect(std.mem.find(u8, r.text, "Next step:") != null);
    }

    // 4. Zero exact hits -> fallback in text/fallback_rows while exact rows/count stay 0
    {
        const r = try run_repo_query(
            &fx.scout,
            arena,
            "{\"from\":\"symbols\",\"path\":\"src\",\"where\":{\"name\":\"START_SERVER\"}}",
            true,
        );
        try std.testing.expect(!r.failed);
        try std.testing.expect(std.mem.startsWith(u8, r.text, "summary: symbols (0 rows"));
        try std.testing.expect(std.mem.find(u8, r.text, "shown: none") != null);
        try std.testing.expect(std.mem.find(u8, r.text, "fallback:") != null);
        try std.testing.expect(std.mem.find(u8, r.text, "start_server") != null);
        const parsed = try std.json.parseFromSliceLeaky(
            std.json.Value,
            arena,
            r.details_json,
            .{ .allocate = .alloc_always },
        );
        try std.testing.expectEqual(@as(i64, 0), parsed.object.get("count").?.integer);
        try std.testing.expectEqual(@as(i64, 0), parsed.object.get("total").?.integer);
        try std.testing.expectEqual(@as(usize, 0), parsed.object.get("rows").?.array.items.len);
        const fb_rows = parsed.object.get("fallback_rows").?.array.items;
        try std.testing.expect(fb_rows.len > 0);
        // Stored qid handle must also contain 0 exact rows so pipelines are not polluted.
        if (parsed.object.get("qid")) |qv| {
            const chain_req = try std.fmt.allocPrint(
                arena,
                "{{\"from\":\"{s}\"}}",
                .{qv.string},
            );
            const r_chain = try run_repo_query(&fx.scout, arena, chain_req, true);
            try std.testing.expect(!r_chain.failed);
            const parsed_chain = try std.json.parseFromSliceLeaky(
                std.json.Value,
                arena,
                r_chain.details_json,
                .{ .allocate = .alloc_always },
            );
            try std.testing.expectEqual(@as(i64, 0), parsed_chain.object.get("total").?.integer);
        }
    }

    // 5. Aggregate 0-hit query skips fallback and keeps aggregate count at 0
    {
        const r = try run_repo_query(
            &fx.scout,
            arena,
            "{\"from\":\"symbols\",\"path\":\"src\"," ++
                "\"where\":{\"name\":\"START_SERVER\"}," ++
                "\"group\":\"kind\",\"agg\":{\"n\":{\"count\":\"*\"}}}",
            true,
        );
        try std.testing.expect(!r.failed);
        try std.testing.expect(std.mem.find(u8, r.text, "fallback:") == null);
        const parsed = try std.json.parseFromSliceLeaky(
            std.json.Value,
            arena,
            r.details_json,
            .{ .allocate = .alloc_always },
        );
        try std.testing.expectEqual(@as(i64, 0), parsed.object.get("count").?.integer);
        try std.testing.expectEqual(@as(i64, 0), parsed.object.get("total").?.integer);
        try std.testing.expectEqual(@as(usize, 0), parsed.object.get("rows").?.array.items.len);
        try std.testing.expect(parsed.object.get("fallback_rows") == null);
    }

    // 6. Negated where terms (`ne`, `not_in`, `not`) are not collected for zero-hit fallback
    {
        const r_ne = try run_repo_query(
            &fx.scout,
            arena,
            "{\"from\":\"symbols\",\"path\":\"src/main.zig\"," ++
                "\"where\":{\"name\":{\"ne\":\"start_server\"}," ++
                "\"kind\":{\"not_in\":[\"function\",\"struct\"]}}}",
            true,
        );
        try std.testing.expect(!r_ne.failed);
        try std.testing.expect(std.mem.find(u8, r_ne.text, "fallback:") == null);
        const parsed_ne = try std.json.parseFromSliceLeaky(
            std.json.Value,
            arena,
            r_ne.details_json,
            .{ .allocate = .alloc_always },
        );
        try std.testing.expect(parsed_ne.object.get("fallback_rows") == null);

        // Mixed positive + negative where: fallback must still respect negative predicates.
        const r_mix = try run_repo_query(
            &fx.scout,
            arena,
            "{\"from\":\"symbols\",\"path\":\"src/main.zig\"," ++
                "\"where\":{\"name\":\"start_server\",\"kind\":\"function\"," ++
                "\"path\":{\"ne\":\"src/main.zig\"}}}",
            true,
        );
        try std.testing.expect(!r_mix.failed);
        const parsed_mix = try std.json.parseFromSliceLeaky(
            std.json.Value,
            arena,
            r_mix.details_json,
            .{ .allocate = .alloc_always },
        );
        try std.testing.expect(parsed_mix.object.get("fallback_rows") == null);
        const r_not = try run_repo_query(
            &fx.scout,
            arena,
            "{\"from\":\"symbols\",\"path\":\"src/main.zig\"," ++
                "\"where\":{\"not\":{\"path\":\"src/main.zig\"}}}",
            true,
        );
        try std.testing.expect(!r_not.failed);
        try std.testing.expect(std.mem.find(u8, r_not.text, "fallback:") == null);
    }
}

test "repo_query: ContextBudget tier scaling (compact vs huge) and explicit limit override" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fx = try TestFixture.init(arena);
    defer fx.deinit();

    // Generate 60 functions plus one with a very long line to exercise row, inline, and body caps.
    var src_buf: std.Io.Writer.Allocating = .init(arena);
    const sw = &src_buf.writer;
    for (0..60) |i| {
        try sw.print(
            "pub fn generated_fn_{d:0>3}(a: u64, b: u64) u64 {{ return a + b + {d}; }}\n",
            .{ i, i },
        );
    }
    try sw.writeAll("pub const LONG_BANNER = \"");
    for (0..4000) |_| try sw.writeByte('x');
    try sw.writeAll("\";\n");
    try TestFixture.write_file(fx.tmp.dir, "src/many.zig", src_buf.written());

    // Compact tier (<= 64K): default rows = 30, inline cap = 10KB, body cap = 3KB.
    {
        const guard = context_budget.WindowGuard.enter(32_768);
        defer guard.exit();

        const r_default = try run_repo_query(
            &fx.scout,
            arena,
            "{\"from\":\"symbols\",\"path\":\"src/many.zig\"}",
            true,
        );
        try std.testing.expect(!r_default.failed);
        const parsed = try std.json.parseFromSliceLeaky(
            JsonValue,
            arena,
            r_default.details_json,
            .{},
        );
        try std.testing.expectEqual(@as(i64, 30), parsed.object.get("count").?.integer);
        try std.testing.expect(parsed.object.get("total").?.integer >= 60);
        try std.testing.expect(r_default.text.len <= 10 * 1024);
        try std.testing.expect(std.mem.find(u8, r_default.text, "limit=30") != null);

        // Explicit limit is respected even under compact tier.
        const r_explicit = try run_repo_query(
            &fx.scout,
            arena,
            "{\"from\":\"symbols\",\"path\":\"src/many.zig\",\"limit\":5}",
            true,
        );
        try std.testing.expect(!r_explicit.failed);
        const parsed_exp = try std.json.parseFromSliceLeaky(
            JsonValue,
            arena,
            r_explicit.details_json,
            .{},
        );
        try std.testing.expectEqual(@as(i64, 5), parsed_exp.object.get("count").?.integer);

        // full=true body cap under compact tier is 3KB.
        const r_long = try run_repo_query(
            &fx.scout,
            arena,
            "{\"from\":\"strings\",\"path\":\"src/many.zig\",\"full\":true,\"select\":[\"value\"]}",
            true,
        );
        try std.testing.expect(!r_long.failed);
        const p_long = try std.json.parseFromSliceLeaky(JsonValue, arena, r_long.details_json, .{});
        const val_len = p_long.object.get("rows").?.array.items[0].object.get("value").?.string.len;
        try std.testing.expectEqual(@as(usize, 3 * 1024), val_len);
    }

    // Huge tier (> 500K): default rows = 200, inline cap = 48KB, body cap = 16KB.
    {
        const guard = context_budget.WindowGuard.enter(1_048_576);
        defer guard.exit();

        const r_huge = try run_repo_query(
            &fx.scout,
            arena,
            "{\"from\":\"symbols\",\"path\":\"src/many.zig\"}",
            true,
        );
        try std.testing.expect(!r_huge.failed);
        const parsed = try std.json.parseFromSliceLeaky(JsonValue, arena, r_huge.details_json, .{});
        try std.testing.expect(parsed.object.get("count").?.integer >= 60);
        try std.testing.expect(std.mem.find(u8, r_huge.text, "shown: all") != null);

        // full=true preserves the full 4000-byte string under huge tier (16KB body cap).
        const r_long = try run_repo_query(
            &fx.scout,
            arena,
            "{\"from\":\"strings\",\"path\":\"src/many.zig\",\"full\":true,\"select\":[\"value\"]}",
            true,
        );
        try std.testing.expect(!r_long.failed);
        const p_long = try std.json.parseFromSliceLeaky(JsonValue, arena, r_long.details_json, .{});
        const val_len = p_long.object.get("rows").?.array.items[0].object.get("value").?.string.len;
        try std.testing.expectEqual(@as(usize, 4000), val_len);
    }
}

test "repo_query: Error-as-prompt recovery with fuzzy suggestions on every error path" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fx = try TestFixture.init(arena);
    defer fx.deinit();

    const cases = [_]struct { req: []const u8, expect_sub: []const u8 }{
        .{ .req = "{invalid json", .expect_sub = "valid JSON object" },
        .{ .req = "{}", .expect_sub = "requires \"from\"" },
        .{ .req = "{\"from\":\"\"}", .expect_sub = "nonempty string" },
        .{ .req = "{\"from\":\"symbls\"}", .expect_sub = "symbols" },
        .{
            .req = "{\"from\":\"symbols\",\"where\":{\"name\":{\"containz\":\"start\"}}}",
            .expect_sub = "contains",
        },
        .{ .req = "{\"from\":\"symbols\",\"format\":\"tabl\"}", .expect_sub = "table" },
        .{
            .req = "{\"from\":\"symbols\",\"group\":\"kind\",\"agg\":{\"n\":{\"cont\":\"*\"}}}",
            .expect_sub = "count",
        },
        .{ .req = "{\"from\":\"ast\",\"path\":\"src\"}", .expect_sub = "match" },
        .{ .req = "{\"queries\":[]}", .expect_sub = "empty" },
    };

    for (cases) |c| {
        const r = try run_repo_query(&fx.scout, arena, c.req, true);
        try std.testing.expect(r.failed);
        try std.testing.expect(std.mem.find(u8, r.text, "Error:") != null);
        try std.testing.expect(std.mem.find(u8, r.text, "Next step: ") != null);
        try std.testing.expect(std.mem.find(u8, r.text, c.expect_sub) != null);
    }
}

test "repo_query: graceful fallback with fake_fff when libfff_c fails to open" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fx = try TestFixture.init(arena);
    defer fx.deinit();

    var searcher: Searcher = .init(std.testing.allocator, std.testing.io, fx.root_path);
    defer searcher.deinit();
    try searcher.configure(.{
        .order = .fff,
        .rg = "",
        .fff = .{ .override = test_options.fake_fff },
    });

    const opts: repo_query.RunOptions = .{ .searcher = &searcher };
    const rf = try run_repo_query_with_options(
        &fx.scout,
        arena,
        "{\"from\":\"files\",\"glob\":\"*.zig\"}",
        true,
        opts,
    );
    try std.testing.expect(!rf.failed);
    try std.testing.expect(std.mem.find(u8, rf.details_json, "src/main.zig") != null);

    const rs = try run_repo_query_with_options(
        &fx.scout,
        arena,
        "{\"from\":\"symbols\",\"path\":\"src\",\"where\":{\"name\":\"start_server\"}}",
        true,
        opts,
    );
    try std.testing.expect(!rs.failed);
    try std.testing.expect(std.mem.find(u8, rs.details_json, "start_server") != null);

    const rfb = try run_repo_query_with_options(
        &fx.scout,
        arena,
        "{\"from\":\"symbols\",\"path\":\"src\",\"where\":{\"name\":\"START_SERVER\"}}",
        true,
        opts,
    );
    try std.testing.expect(!rfb.failed);
    try std.testing.expect(std.mem.find(u8, rfb.text, "fallback:") != null);
}

test "repo_query: fff 0.11.0 files, prefilter, and 0-hit fuzzy fallback (YMIR_FFF_LIB)" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const lib_path = std.testing.environ.getAlloc(arena, "YMIR_FFF_LIB") catch |err| switch (err) {
        // skip: missing YMIR_FFF_LIB shared library.
        error.EnvironmentVariableMissing => return error.SkipZigTest,
        else => return err,
    };

    const fx = try TestFixture.init(arena);
    defer fx.deinit();

    var searcher: Searcher = .init(std.testing.allocator, std.testing.io, fx.root_path);
    defer searcher.deinit();
    try searcher.configure(.{
        .order = .fff,
        .rg = "",
        .fff = .{ .override = lib_path },
    });
    const opts: repo_query.RunOptions = .{ .searcher = &searcher };

    // 1. from="files" served via fff_search with frecency column and tabular TOON output.
    {
        const r = try run_repo_query_with_options(
            &fx.scout,
            arena,
            "{\"from\":\"files\",\"glob\":\"*.zig\",\"select\":[\"path\",\"bytes\",\"frecency\"]}",
            true,
            opts,
        );
        try std.testing.expect(!r.failed);
        try std.testing.expect(std.mem.find(u8, r.text, "{path,bytes,frecency}:") != null);
        try std.testing.expect(std.mem.find(u8, r.details_json, "src/main.zig") != null);
        try std.testing.expect(std.mem.find(u8, r.details_json, "src/config.zig") != null);
    }

    // 2. from="symbols" with literal where uses fff live_grep_ex + classify pre-filter.
    {
        const r = try run_repo_query_with_options(
            &fx.scout,
            arena,
            "{\"from\":\"symbols\",\"path\":\"src\",\"where\":{\"name\":\"start_server\"}}",
            true,
            opts,
        );
        try std.testing.expect(!r.failed);
        try std.testing.expect(std.mem.find(u8, r.details_json, "start_server") != null);
        try std.testing.expect(std.mem.find(u8, r.text, "\"src/main.zig\"[1]{") != null);
    }

    // 3. 0 exact hits on typo -> fast fff fuzzy/frecency fallback with clear TOON `fallback:` line.
    {
        const r = try run_repo_query_with_options(
            &fx.scout,
            arena,
            "{\"from\":\"symbols\",\"path\":\"src\",\"where\":{\"name\":\"start_servr\"}}",
            true,
            opts,
        );
        try std.testing.expect(!r.failed);
        try std.testing.expect(std.mem.startsWith(u8, r.text, "summary: symbols (0 rows"));
        try std.testing.expect(std.mem.find(u8, r.text, "shown: none") != null);
        const fb_prefix = "fallback: 0 exact hits; showing ";
        try std.testing.expect(std.mem.find(u8, r.text, fb_prefix) != null);
        try std.testing.expect(std.mem.find(u8, r.text, "fuzzy/frecency ") != null);
        try std.testing.expect(std.mem.find(u8, r.text, "via fff") != null);
        try std.testing.expect(std.mem.find(u8, r.text, "start_server") != null);
        const parsed = try std.json.parseFromSliceLeaky(JsonValue, arena, r.details_json, .{});
        try std.testing.expectEqual(@as(i64, 0), parsed.object.get("count").?.integer);
        try std.testing.expectEqual(@as(i64, 0), parsed.object.get("total").?.integer);
        try std.testing.expect(parsed.object.get("fallback_rows").?.array.items.len > 0);
    }

    // 3b. Verify fallback row extracts matched identifier (not misspelled query term) and
    // prioritizes `name` over metadata column `kind`.
    {
        const r = try run_repo_query_with_options(
            &fx.scout,
            arena,
            "{\"from\":\"symbols\",\"path\":\"src\"," ++
                "\"where\":{\"kind\":\"function\",\"name\":\"start_servr\"}}",
            true,
            opts,
        );
        try std.testing.expect(!r.failed);
        const parsed = try std.json.parseFromSliceLeaky(JsonValue, arena, r.details_json, .{});
        const fb_rows = parsed.object.get("fallback_rows").?.array.items;
        try std.testing.expect(fb_rows.len > 0);
        for (fb_rows) |row| {
            const name_val = row.object.get("name").?.string;
            try std.testing.expect(!std.mem.eql(u8, name_val, "start_servr"));
        }
    }

    // 4. 0 exact hits on from="files" typo -> fff fuzzy file fallback.
    {
        const r = try run_repo_query_with_options(
            &fx.scout,
            arena,
            "{\"from\":\"files\",\"where\":{\"path\":\"main_zg\"}}",
            true,
            opts,
        );
        try std.testing.expect(!r.failed);
        const fb_prefix = "fallback: 0 exact hits; showing ";
        try std.testing.expect(std.mem.find(u8, r.text, fb_prefix) != null);
        try std.testing.expect(std.mem.find(u8, r.text, "via fff") != null);
    }

    // 5. from="files" with default columns (select omitted) or explicit "lines" never returns null.
    {
        const r_def = try run_repo_query_with_options(
            &fx.scout,
            arena,
            "{\"from\":\"files\",\"path\":\"src\",\"glob\":\"*.zig\"}",
            true,
            opts,
        );
        try std.testing.expect(!r_def.failed);
        const p_def = try std.json.parseFromSliceLeaky(JsonValue, arena, r_def.details_json, .{});
        const rows_def = p_def.object.get("rows").?.array.items;
        try std.testing.expect(rows_def.len >= 2);
        for (rows_def) |row| {
            const lv = row.object.get("lines").?;
            try std.testing.expect(lv == .integer and lv.integer > 0);
        }
    }

    // 6. Dotted, hyphenated, and braced literals under scope.len > 0 with ai_mode=true.
    {
        try TestFixture.write_file(
            fx.tmp.dir,
            "src/literals.zig",
            "const a = std.mem.eql;\n" ++
                "pub const DOT = \"literal.dot\";\n" ++
                "pub const FLAG = \"--flag\";\n" ++
                "pub const BRACE = \"{a,b}\";\n",
        );
        searcher.note_change();

        for ([_][]const u8{ "literal.dot", "--flag", "{a,b}" }) |lit| {
            const req = try std.fmt.allocPrint(
                arena,
                "{{\"from\":\"strings\",\"path\":\"src\",\"where\":{{\"value\":{f}}}}}",
                .{std.json.fmt(lit, .{})},
            );
            const r = try run_repo_query_with_options(&fx.scout, arena, req, true, opts);
            try std.testing.expect(!r.failed);
            const parsed = try std.json.parseFromSliceLeaky(JsonValue, arena, r.details_json, .{});
            try std.testing.expectEqual(@as(i64, 1), parsed.object.get("count").?.integer);
            try std.testing.expect(std.mem.find(u8, r.details_json, lit) != null);
        }
        const r_mem = try run_repo_query_with_options(
            &fx.scout,
            arena,
            "{\"from\":\"symbols\",\"path\":\"src\",\"contains\":\"std.mem\"}",
            true,
            opts,
        );
        try std.testing.expect(!r_mem.failed);
        try std.testing.expect(std.mem.find(u8, r_mem.details_json, "literals.zig") != null);
    }

    // 7. Scout.searcher explicit field resolution (no global registry).
    {
        fx.scout.searcher = &searcher;
        defer fx.scout.searcher = null;
        const r = try run_repo_query(
            &fx.scout,
            arena,
            "{\"from\":\"files\",\"path\":\"src\",\"select\":[\"path\",\"bytes\",\"frecency\"]}",
            true,
        );
        try std.testing.expect(!r.failed);
        try std.testing.expect(std.mem.find(u8, r.details_json, "src/main.zig") != null);
    }
}

test "repo_query: dotted, hyphenated, and braced literals under scope and files lines non-null" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fx = try TestFixture.init(arena);
    defer fx.deinit();

    try TestFixture.write_file(
        fx.tmp.dir,
        "src/literals.zig",
        "const a = std.mem.eql;\n" ++
            "pub const DOT = \"literal.dot\";\n" ++
            "pub const FLAG = \"--flag\";\n" ++
            "pub const BRACE = \"{a,b}\";\n",
    );
    try TestFixture.write_file(fx.tmp.dir, "src/-flag-file.txt", "line1\nline2\n");

    for ([_][]const u8{ "literal.dot", "--flag", "{a,b}" }) |lit| {
        const req = try std.fmt.allocPrint(
            arena,
            "{{\"from\":\"strings\",\"path\":\"src\",\"where\":{{\"value\":{f}}}}}",
            .{std.json.fmt(lit, .{})},
        );
        const r = try run_repo_query(&fx.scout, arena, req, true);
        try std.testing.expect(!r.failed);
        const parsed = try std.json.parseFromSliceLeaky(JsonValue, arena, r.details_json, .{});
        try std.testing.expectEqual(@as(i64, 1), parsed.object.get("count").?.integer);
    }

    // `from="files"` with omitted select or explicit lines must always produce integer `lines`.
    const r_files = try run_repo_query(
        &fx.scout,
        arena,
        "{\"from\":\"files\",\"path\":\"src\"}",
        true,
    );
    try std.testing.expect(!r_files.failed);
    const p_files = try std.json.parseFromSliceLeaky(JsonValue, arena, r_files.details_json, .{});
    for (p_files.object.get("rows").?.array.items) |row| {
        const lv = row.object.get("lines").?;
        try std.testing.expect(lv == .integer and lv.integer > 0);
    }

    // Path hint containing fff grammar byte `-` falls back cleanly and matches `-flag-file.txt`.
    const r_dash = try run_repo_query(
        &fx.scout,
        arena,
        "{\"from\":\"files\",\"path\":\"src\",\"where\":{\"path\":{\"contains\":\"-flag\"}}}",
        true,
    );
    try std.testing.expect(!r_dash.failed);
    try std.testing.expect(std.mem.find(u8, r_dash.details_json, "-flag-file.txt") != null);
}

test "repo_query: UTF-8 safe truncation in maybe_slice and trim_to_inline_cap" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fx = try TestFixture.init(arena);
    defer fx.deinit();

    // Build a string packed with 2-, 3-, and 4-byte UTF-8 sequences crossing 120B, 160B, and 2KB.
    var src: std.Io.Writer.Allocating = .init(arena);
    const w = &src.writer;
    try w.writeAll("pub const UTF8_VAL = \"");
    for (0..800) |_| {
        try w.writeAll("é中🚀");
    }
    try w.writeAll("\";\n");
    try TestFixture.write_file(fx.tmp.dir, "src/utf8.zig", src.written());

    // Compact tier exercises 120B slice cap, 2KB body cap, and 8KB inline cap.
    const guard = context_budget.WindowGuard.enter(32_768);
    defer guard.exit();

    const r_sliced = try run_repo_query(
        &fx.scout,
        arena,
        "{\"from\":\"strings\",\"path\":\"src/utf8.zig\",\"select\":[\"value\"]}",
        true,
    );
    try std.testing.expect(!r_sliced.failed);
    try std.testing.expect(std.unicode.utf8ValidateSlice(r_sliced.text));
    try std.testing.expect(std.unicode.utf8ValidateSlice(r_sliced.details_json));
    const p_sliced = try std.json.parseFromSliceLeaky(JsonValue, arena, r_sliced.details_json, .{});
    const s_val = p_sliced.object.get("rows").?.array.items[0].object.get("value").?.string;
    try std.testing.expect(std.unicode.utf8ValidateSlice(s_val));
    try std.testing.expect(s_val.len <= 120);

    const r_full = try run_repo_query(
        &fx.scout,
        arena,
        "{\"from\":\"strings\",\"path\":\"src/utf8.zig\",\"full\":true,\"select\":[\"value\"]}",
        true,
    );
    try std.testing.expect(!r_full.failed);
    try std.testing.expect(std.unicode.utf8ValidateSlice(r_full.text));
    try std.testing.expect(std.unicode.utf8ValidateSlice(r_full.details_json));
    const p_full = try std.json.parseFromSliceLeaky(JsonValue, arena, r_full.details_json, .{});
    const f_val = p_full.object.get("rows").?.array.items[0].object.get("value").?.string;
    try std.testing.expect(std.unicode.utf8ValidateSlice(f_val));
    try std.testing.expect(f_val.len <= 3 * 1024);

    // Trigger trim_to_inline_cap directly on a single >10KB multi-byte UTF-8 row (`format="rows"`).
    const r_trim = try run_repo_query(
        &fx.scout,
        arena,
        "{\"from\":\"ast\",\"path\":\"src/utf8.zig\",\"full\":true,\"format\":\"rows\"," ++
            "\"match\":\"(variable_declaration (string (string_content) @sc) @s) @decl\"," ++
            "\"limit\":1}",
        true,
    );
    try std.testing.expect(!r_trim.failed);
    const p_trim = try std.json.parseFromSliceLeaky(JsonValue, arena, r_trim.details_json, .{});
    try std.testing.expectEqual(@as(i64, 1), p_trim.object.get("count").?.integer);
    try std.testing.expect(r_trim.text.len <= 10 * 1024);
    try std.testing.expect(std.unicode.utf8ValidateSlice(r_trim.text));
    try std.testing.expect(std.mem.find(u8, r_trim.text, "inline budget cap reached") != null);
}

test "repo_query: inline-cap shrink keeps continue=qid cursor in sync and preserves notes" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fx = try TestFixture.init(arena);
    defer fx.deinit();

    // Generate 30 long strings (~600B each) so a 30-row page (~18KB) triggers 10KB inline shrink.
    var src: std.Io.Writer.Allocating = .init(arena);
    const w = &src.writer;
    for (0..30) |i| {
        try w.print("pub const ITEM_{d:0>2} = \"row_{d:0>2}_", .{ i, i });
        for (0..550) |_| try w.writeByte('a');
        try w.writeAll("\";\n");
    }
    try TestFixture.write_file(fx.tmp.dir, "src/big_strings.zig", src.written());

    const guard = context_budget.WindowGuard.enter(32_768);
    defer guard.exit();

    // Include an unknown top-level field to verify `note: ignored ...` survives inline shrinking.
    const r1 = try run_repo_query(
        &fx.scout,
        arena,
        "{\"from\":\"strings\",\"path\":\"src/big_strings.zig\"," ++
            "\"full\":true,\"select\":[\"line\",\"value\"],\"bogus_opt\":1}",
        true,
    );
    try std.testing.expect(!r1.failed);
    try std.testing.expect(r1.text.len <= 10 * 1024);
    try std.testing.expect(std.mem.find(u8, r1.text, "inline_cap=10240B") != null);
    const note_sub = "note: ignored unknown query field \"bogus_opt\"";
    try std.testing.expect(std.mem.find(u8, r1.text, note_sub) != null);

    const p1 = try std.json.parseFromSliceLeaky(JsonValue, arena, r1.details_json, .{});
    const qid = p1.object.get("qid").?.string;
    const page1_count: usize = @intCast(p1.object.get("count").?.integer);
    const next_offset: usize = @intCast(p1.object.get("next").?.integer);
    try std.testing.expect(page1_count >= 1 and page1_count < 20);
    try std.testing.expectEqual(page1_count, next_offset);

    const expected_next_prefix = try std.fmt.allocPrint(arena, "row_{d:0>2}_", .{page1_count});
    const cont_req = try std.fmt.allocPrint(
        arena,
        "{{\"continue\":{f}}}",
        .{std.json.fmt(qid, .{})},
    );
    const r2 = try run_repo_query(&fx.scout, arena, cont_req, true);
    try std.testing.expect(!r2.failed);
    const p2 = try std.json.parseFromSliceLeaky(JsonValue, arena, r2.details_json, .{});
    const rows2 = p2.object.get("rows").?.array.items;
    try std.testing.expect(rows2.len >= 1);
    const first_row2_val = rows2[0].object.get("value").?.string;
    try std.testing.expect(std.mem.startsWith(u8, first_row2_val, expected_next_prefix));
}

test "repo_query: error prompts for AST compile, recall/continue, entity name, and explicit col" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fx = try TestFixture.init(arena);
    defer fx.deinit();

    // 1. AST compile error uses format_issue_error (Error + Next step for from="ast").
    {
        const r = try run_repo_query(
            &fx.scout,
            arena,
            "{\"from\":\"ast\",\"path\":\"src/main.zig\",\"match\":\"(nonexistent_node_xyz) @n\"}",
            true,
        );
        try std.testing.expect(r.failed);
        try std.testing.expect(std.mem.find(u8, r.text, "Error:") != null);
        try std.testing.expect(std.mem.find(u8, r.text, "Next step: db{from=\"ast\"") != null);
    }

    // 2. Recall and continue errors use Error: ... / Next step: ...
    {
        const r_rec = try run_repo_query(&fx.scout, arena, "{\"recall\":\"rq999-zz\"}", true);
        try std.testing.expect(r_rec.failed);
        try std.testing.expect(std.mem.find(u8, r_rec.text, "Error:") != null);
        try std.testing.expect(std.mem.find(u8, r_rec.text, "Next step: ") != null);

        const r_cont = try run_repo_query(&fx.scout, arena, "{\"continue\":\"rq999-zz\"}", true);
        try std.testing.expect(r_cont.failed);
        try std.testing.expect(std.mem.find(u8, r_cont.text, "Error:") != null);
        try std.testing.expect(std.mem.find(u8, r_cont.text, "Next step: ") != null);
    }

    // 3. Target entity name is preserved in format_issue_error (not hardcoded to "symbols").
    {
        const r = try run_repo_query(
            &fx.scout,
            arena,
            "{\"from\":\"files\",\"where\":{\"path\":{\"containz\":\"main\"}}}",
            true,
        );
        try std.testing.expect(r.failed);
        try std.testing.expect(std.mem.find(u8, r.text, "Error:") != null);
        try std.testing.expect(std.mem.find(u8, r.text, "Next step: db{from=\"files\"") != null);
    }

    // 4. `col` is suppressed for default columns but kept when explicitly listed in `select`.
    {
        const r_default = try run_repo_query(
            &fx.scout,
            arena,
            "{\"from\":\"symbols\",\"path\":\"src\",\"group\":\"kind\"," ++
                "\"agg\":{\"col\":{\"count\":\"*\"}}}",
            true,
        );
        try std.testing.expect(!r_default.failed);
        try std.testing.expect(std.mem.find(u8, r_default.text, "{kind}:") != null);

        const r_explicit = try run_repo_query(
            &fx.scout,
            arena,
            "{\"from\":\"symbols\",\"path\":\"src\",\"group\":\"kind\"," ++
                "\"agg\":{\"col\":{\"count\":\"*\"}},\"select\":[\"kind\",\"col\"]}",
            true,
        );
        try std.testing.expect(!r_explicit.failed);
        try std.testing.expect(std.mem.find(u8, r_explicit.text, "{kind,col}:") != null);
    }

    // 5. Cancellation and timeout propagate cleanly as fatal abort errors.
    {
        var canceled: std.atomic.Value(bool) = .init(true);
        const r_cancel = try run_repo_query_with_options(
            &fx.scout,
            arena,
            "{\"from\":\"symbols\",\"path\":\"src\",\"where\":{\"name\":\"start_server\"}}",
            true,
            .{ .stop = &canceled },
        );
        try std.testing.expect(r_cancel.failed);
        try std.testing.expectEqualStrings("query: interrupted", r_cancel.text);

        const r_timeout = try run_repo_query_with_options(
            &fx.scout,
            arena,
            "{\"from\":\"symbols\",\"path\":\"src\",\"where\":{\"name\":\"start_server\"}}",
            true,
            .{ .deadline_ms = 0 },
        );
        try std.testing.expect(r_timeout.failed);
        try std.testing.expectEqualStrings("query: deadline exceeded", r_timeout.text);
    }
}

test "repo_query: empirical ergonomics — ext leading dot, ast pattern/where.kind, agg shorthand" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fx = try TestFixture.init(arena);
    defer fx.deinit();

    const count_of = struct {
        fn run(a: std.mem.Allocator, details_json: []const u8) !i64 {
            const p = try std.json.parseFromSlice(std.json.Value, a, details_json, .{});
            return p.value.object.get("count").?.integer;
        }
    }.run;

    // 1. where={ext=".zig"} and where={ext=[".zig"]} normalize leading dot identically to "zig".
    {
        const r_plain = try run_repo_query(
            &fx.scout,
            arena,
            "{\"from\":\"files\",\"path\":\"src\",\"where\":{\"ext\":\"zig\"}}",
            true,
        );
        const r_dot = try run_repo_query(
            &fx.scout,
            arena,
            "{\"from\":\"files\",\"path\":\"src\",\"where\":{\"ext\":\".zig\"}}",
            true,
        );
        const r_arr = try run_repo_query(
            &fx.scout,
            arena,
            "{\"from\":\"files\",\"path\":\"src\",\"where\":{\"ext\":[\".zig\"]}}",
            true,
        );
        try std.testing.expect(!r_plain.failed);
        try std.testing.expect(!r_dot.failed);
        try std.testing.expect(!r_arr.failed);
        const n_plain = try count_of(arena, r_plain.details_json);
        try std.testing.expect(n_plain > 0);
        try std.testing.expectEqual(n_plain, try count_of(arena, r_dot.details_json));
        try std.testing.expectEqual(n_plain, try count_of(arena, r_arr.details_json));
    }

    // 2. from="ast" accepts pattern= alias and where={kind="function_declaration"} shorthand.
    {
        const r_pat = try run_repo_query(
            &fx.scout,
            arena,
            "{\"from\":\"ast\",\"path\":\"src/main.zig\",\"lang\":\"zig\"," ++
                "\"pattern\":\"(function_declaration) @fn\"}",
            true,
        );
        try std.testing.expect(!r_pat.failed);
        const n_pat = try count_of(arena, r_pat.details_json);
        try std.testing.expect(n_pat > 0);
        try std.testing.expect(std.mem.find(u8, r_pat.text, "unknown query field") == null);

        const r_kind = try run_repo_query(
            &fx.scout,
            arena,
            "{\"from\":\"ast\",\"path\":\"src/main.zig\"," ++
                "\"where\":{\"kind\":\"function_declaration\"}}",
            true,
        );
        try std.testing.expect(!r_kind.failed);
        try std.testing.expectEqual(n_pat, try count_of(arena, r_kind.details_json));
        try std.testing.expect(std.mem.find(u8, r_kind.text, "unknown_column") == null);

        // Negative case: invalid node identifier in where.kind still fails with Error/Next step.
        const r_bad = try run_repo_query(
            &fx.scout,
            arena,
            "{\"from\":\"ast\",\"path\":\"src/main.zig\",\"where\":{\"kind\":\"bad()\"}}",
            true,
        );
        try std.testing.expect(r_bad.failed);
        try std.testing.expect(std.mem.find(u8, r_bad.text, "Error:") != null);
        try std.testing.expect(std.mem.find(u8, r_bad.text, "Next step:") != null);
    }

    // 3. agg accepts string ("count", "count(*)") and array (["count(*)"]) shorthands.
    {
        const r_str = try run_repo_query(
            &fx.scout,
            arena,
            "{\"from\":\"symbols\",\"path\":\"src\",\"group\":\"kind\",\"agg\":\"count\"}",
            true,
        );
        const r_arr = try run_repo_query(
            &fx.scout,
            arena,
            "{\"from\":\"symbols\",\"path\":\"src\",\"group\":[\"kind\"],\"agg\":[\"count(*)\"]}",
            true,
        );
        try std.testing.expect(!r_str.failed);
        try std.testing.expect(!r_arr.failed);
        const n_str = try count_of(arena, r_str.details_json);
        try std.testing.expect(n_str > 0);
        try std.testing.expectEqual(n_str, try count_of(arena, r_arr.details_json));

        const r_flat = try run_repo_query(
            &fx.scout,
            arena,
            "{\"from\":\"symbols\",\"path\":\"src\"," ++
                "\"group\":[\"kind\"],\"agg\":{\"count\":\"*\"}}",
            true,
        );
        try std.testing.expect(!r_flat.failed);
        try std.testing.expectEqual(n_str, try count_of(arena, r_flat.details_json));

        const r_bool = try run_repo_query(
            &fx.scout,
            arena,
            "{\"from\":\"symbols\",\"path\":\"src\",\"group\":\"kind\",\"agg\":{\"count\":true}}",
            true,
        );
        try std.testing.expect(!r_bool.failed);
        try std.testing.expectEqual(n_str, try count_of(arena, r_bool.details_json));

        const r_bad = try run_repo_query(
            &fx.scout,
            arena,
            "{\"from\":\"symbols\",\"path\":\"src\",\"group\":\"kind\",\"agg\":{\"n\":\"bogus\"}}",
            true,
        );
        try std.testing.expect(r_bad.failed);

        // Reject bare non-count ops, non-count "*"/empty targets, non-string array items,
        // empty agg containers, and non-table agg values.
        const bad_aggs = [_][]const u8{
            "\"sum\"",
            "[\"avg(*)\"]",
            "\"sum()\"",
            "{\"total\":\"sum\"}",
            "{\"x\":{}}",
            "{\"x\":{\"sum\":\"*\"}}",
            "{\"x\":{\"sum\":\"\"}}",
            "{\"x\":{\"sum\":123}}",
            "{\"x\":{\"count\":123}}",
            "{\"x\":{\"sum\":true}}",
            "{\"x\":{\"count\":false}}",
            "{\"x\":{\"count\":\"*\",\"sum\":\"line\"}}",
            "[123]",
            "[]",
            "{}",
            "42",
        };
        for (bad_aggs) |bad_agg| {
            const req = try std.fmt.allocPrint(
                arena,
                "{{\"from\":\"symbols\",\"path\":\"src\",\"group\":\"kind\",\"agg\":{s}}}",
                .{bad_agg},
            );
            const r_inv = try run_repo_query(&fx.scout, arena, req, true);
            try std.testing.expect(r_inv.failed);
        }

        // Non-AST entities reject unknown `pattern` field via issues without self-suggesting it;
        // AST names `pattern` on error.
        const r_sym_pat = try run_repo_query(
            &fx.scout,
            arena,
            "{\"from\":\"symbols\",\"path\":\"src\",\"pattern\":\"foo\"}",
            true,
        );
        try std.testing.expect(
            std.mem.find(u8, r_sym_pat.text, "unknown query field \"pattern\"") != null,
        );
        try std.testing.expect(
            std.mem.find(u8, r_sym_pat.text, "did you mean: pattern") == null,
        );
        const r_ast_pat = try run_repo_query(
            &fx.scout,
            arena,
            "{\"from\":\"ast\",\"path\":\"src\",\"pattern\":123}",
            true,
        );
        try std.testing.expect(r_ast_pat.failed);
        try std.testing.expect(std.mem.find(u8, r_ast_pat.text, "\"pattern\"") != null);
    }
}

test "query: files lines equals the read total for a file that ends in a newline" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fx = try TestFixture.init(arena);
    defer fx.deinit();
    // 2 * 64 KiB of 64-byte lines: the measure path ends on a chunk boundary.
    const big = try arena.alloc(u8, 2 * 64 * 1024);
    @memset(big, 'x');
    for (0..big.len / 64) |i| big[i * 64 + 63] = '\n';
    try TestFixture.write_file(fx.tmp.dir, "lines/nl.txt", "a\nb\n");
    try TestFixture.write_file(fx.tmp.dir, "lines/no_nl.txt", "a\nb");
    try TestFixture.write_file(fx.tmp.dir, "lines/big.txt", big);
    try TestFixture.write_file(fx.tmp.dir, "lines/empty.txt", "");
    // A binary probe leaves the data empty: the scan measures the file itself.
    try TestFixture.write_file(fx.tmp.dir, "lines/bin.dat", "\x00\x01\nz\n");

    const r = try run_repo_query(
        &fx.scout,
        arena,
        "{\"from\":\"files\",\"path\":\"lines\"," ++
            "\"select\":[\"path\",\"lines\"],\"order\":\"path\"}",
        true,
    );
    try std.testing.expect(!r.failed);
    const want = [_][]const u8{
        "\n  lines/big.txt,2048\n",
        "\n  lines/bin.dat,2\n",
        "\n  lines/empty.txt,0\n",
        "\n  lines/nl.txt,2\n",
        "\n  lines/no_nl.txt,2\n",
    };
    for (want) |row| {
        if (std.mem.find(u8, r.text, row) == null) {
            std.debug.print("files text:\n{s}\n", .{r.text});
            return error.TestUnexpectedResult;
        }
    }
}

test "query: symbols line is the declaration line, after attributes and decorators" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fx = try TestFixture.init(arena);
    defer fx.deinit();
    try TestFixture.write_file(fx.tmp.dir, "src/a.odin",
        \\package a
        \\
        \\@(private)
        \\hidden :: proc() {
        \\}
        \\
    );
    try TestFixture.write_file(fx.tmp.dir, "src/b.py",
        \\@cache
        \\@other(1)
        \\def wrapped():
        \\    return 1
        \\
    );

    const cases = [_]struct { path: []const u8, name: []const u8, row: []const u8 }{
        .{ .path = "src/a.odin", .name = "hidden", .row = "\n  hidden,4,5\n" },
        .{ .path = "src/b.py", .name = "wrapped", .row = "\n  wrapped,3,4\n" },
    };
    for (cases) |case| {
        const r = try run_repo_query(&fx.scout, arena, try std.fmt.allocPrint(
            arena,
            "{{\"from\":\"symbols\",\"path\":\"{s}\",\"where\":{{\"name\":\"{s}\"}}," ++
                "\"select\":[\"name\",\"line\",\"end_line\"]}}",
            .{ case.path, case.name },
        ), true);
        try std.testing.expect(!r.failed);
        if (std.mem.find(u8, r.text, case.row) == null) {
            std.debug.print("symbols text:\n{s}\n", .{r.text});
            return error.TestUnexpectedResult;
        }
    }
}
test "repo_query: from=files path prefix pushdown covers prefix, like, sibling prefix, and dir" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fx = try TestFixture.init(arena);
    defer fx.deinit();

    try TestFixture.write_file(fx.tmp.dir, "src/runner/a.zig", "pub fn a() void {}\n");
    try TestFixture.write_file(
        fx.tmp.dir,
        "src/runner/sub/b.zig",
        "pub fn b() void {\n    return;\n}\n",
    );
    try TestFixture.write_file(fx.tmp.dir, "src/runner.zig", "pub const root = 1;\n");
    try TestFixture.write_file(fx.tmp.dir, "src/runner_extra/c.zig", "pub const c = 2;\n");
    try TestFixture.write_file(fx.tmp.dir, "src/agent/api_events.zig", "pub const e = 1;\n");
    try TestFixture.write_file(
        fx.tmp.dir,
        "src/agent/api_events_test.zig",
        "test \"e\" {}\n// line 2\n",
    );
    try TestFixture.write_file(fx.tmp.dir, "src/agent/api-events.zig", "pub const dash = 1;\n");
    try TestFixture.write_file(fx.tmp.dir, "src/agent/other.zig", "pub const other = 1;\n");
    try TestFixture.write_file(fx.tmp.dir, "src_extra/d.zig", "pub const d = 3;\n");

    // 1. prefix without trailing slash includes exact dir, file, and sibling prefix matches
    {
        const r = try run_repo_query(
            &fx.scout,
            arena,
            "{\"from\":\"files\",\"where\":{\"path\":{\"prefix\":\"src/runner\"}}," ++
                "\"order\":\"path\"}",
            true,
        );
        try std.testing.expect(!r.failed);
        const parsed = try std.json.parseFromSliceLeaky(JsonValue, arena, r.details_json, .{});
        try std.testing.expect(!parsed.object.get("partial").?.bool);
        const rows = parsed.object.get("rows").?.array.items;
        try std.testing.expectEqual(@as(usize, 4), rows.len);
        const expected = [_]struct { path: []const u8, lines: i64 }{
            .{ .path = "src/runner.zig", .lines = 1 },
            .{ .path = "src/runner/a.zig", .lines = 1 },
            .{ .path = "src/runner/sub/b.zig", .lines = 3 },
            .{ .path = "src/runner_extra/c.zig", .lines = 1 },
        };
        for (expected, rows) |exp, row| {
            try std.testing.expectEqualStrings(exp.path, row.object.get("path").?.string);
            try std.testing.expectEqual(exp.lines, row.object.get("lines").?.integer);
        }
        try std.testing.expectEqual(@as(i64, 4), parsed.object.get("files_scanned").?.integer);
    }

    // 2. prefix WITH trailing slash excludes sibling prefix and sibling file
    {
        const r = try run_repo_query(
            &fx.scout,
            arena,
            "{\"from\":\"files\",\"where\":{\"path\":{\"prefix\":\"src/runner/\"}}," ++
                "\"order\":\"path\"}",
            true,
        );
        try std.testing.expect(!r.failed);
        const parsed = try std.json.parseFromSliceLeaky(JsonValue, arena, r.details_json, .{});
        const rows = parsed.object.get("rows").?.array.items;
        try std.testing.expectEqual(@as(usize, 2), rows.len);
        try std.testing.expectEqualStrings("src/runner/a.zig", rows[0].object.get("path").?.string);
        try std.testing.expectEqualStrings(
            "src/runner/sub/b.zig",
            rows[1].object.get("path").?.string,
        );
    }

    // 3. like with static directory prefix and `_` wildcard preserves wildcard semantics
    {
        const r = try run_repo_query(
            &fx.scout,
            arena,
            "{\"from\":\"files\",\"where\":{\"path\":{\"like\":\"src/agent/api_events%\"}}," ++
                "\"order\":\"path\"}",
            true,
        );
        try std.testing.expect(!r.failed);
        const parsed = try std.json.parseFromSliceLeaky(JsonValue, arena, r.details_json, .{});
        const rows = parsed.object.get("rows").?.array.items;
        try std.testing.expectEqual(@as(usize, 3), rows.len);
        try std.testing.expectEqualStrings(
            "src/agent/api-events.zig",
            rows[0].object.get("path").?.string,
        );
        try std.testing.expectEqual(@as(i64, 1), rows[0].object.get("lines").?.integer);
        try std.testing.expectEqualStrings(
            "src/agent/api_events.zig",
            rows[1].object.get("path").?.string,
        );
        try std.testing.expectEqual(@as(i64, 1), rows[1].object.get("lines").?.integer);
        try std.testing.expectEqualStrings(
            "src/agent/api_events_test.zig",
            rows[2].object.get("path").?.string,
        );
        try std.testing.expectEqual(@as(i64, 2), rows[2].object.get("lines").?.integer);
        try std.testing.expectEqual(@as(i64, 3), parsed.object.get("files_scanned").?.integer);
    }

    // 4. kind="dir" with path prefix still includes `"src"`, nested dirs, and `"src_extra"`
    {
        const r = try run_repo_query(
            &fx.scout,
            arena,
            "{\"from\":\"files\",\"where\":{\"kind\":\"dir\",\"path\":{\"prefix\":\"src\"}}," ++
                "\"order\":\"path\"}",
            true,
        );
        try std.testing.expect(!r.failed);
        const parsed = try std.json.parseFromSliceLeaky(JsonValue, arena, r.details_json, .{});
        const rows = parsed.object.get("rows").?.array.items;
        const expected_dirs = [_][]const u8{
            "src",
            "src/agent",
            "src/runner",
            "src/runner/sub",
            "src/runner_extra",
            "src_extra",
        };
        try std.testing.expectEqual(expected_dirs.len, rows.len);
        for (expected_dirs, rows) |exp, row| {
            try std.testing.expectEqualStrings(exp, row.object.get("path").?.string);
            try std.testing.expectEqualStrings("dir", row.object.get("kind").?.string);
        }
        // Regular files must not be measured when `where` restricts `kind="dir"`.
        try std.testing.expectEqual(@as(i64, 0), parsed.object.get("files_scanned").?.integer);
    }

    // 5. symlink target with path prefix still finds links inside ancestor directory
    {
        try fx.tmp.dir.symLink(std.testing.io, "main.zig", "src/inside.zig", .{});
        const r = try run_repo_query(
            &fx.scout,
            arena,
            "{\"from\":\"files\",\"select\":[\"path\",\"target\"]," ++
                "\"where\":{\"path\":{\"prefix\":\"src/inside\"},\"target\":{\"ne\":null}}}",
            true,
        );
        try std.testing.expect(!r.failed);
        const parsed = try std.json.parseFromSliceLeaky(JsonValue, arena, r.details_json, .{});
        const rows = parsed.object.get("rows").?.array.items;
        try std.testing.expectEqual(@as(usize, 1), rows.len);
        try std.testing.expectEqualStrings("src/inside.zig", rows[0].object.get("path").?.string);
        try std.testing.expectEqualStrings("src/main.zig", rows[0].object.get("target").?.string);
    }
}

const CountingTree = struct {
    inner: tree_module.Tree,
    listed: std.ArrayList([]const u8) = .empty,
    read_files: std.ArrayList([]const u8) = .empty,
    log_arena: Allocator,

    const VTABLE: tree_module.Tree.VTable = .{
        .kind = kind,
        .list = list,
        .read = read,
    };

    fn tree(self: *CountingTree) tree_module.Tree {
        return .{
            .context = self,
            .vtable = &VTABLE,
            .checkout = self.inner.checkout,
            .read_scope = self.inner.read_scope,
        };
    }

    fn kind(context: *anyopaque, path: []const u8) ?tree_module.Kind {
        const self: *CountingTree = @ptrCast(@alignCast(context));
        return self.inner.kind(path);
    }

    fn list(
        context: *anyopaque,
        arena: Allocator,
        path: []const u8,
        entries_max: u32,
    ) Allocator.Error!tree_module.Listing {
        const self: *CountingTree = @ptrCast(@alignCast(context));
        try self.listed.append(self.log_arena, try self.log_arena.dupe(u8, path));
        return self.inner.list(arena, path, entries_max);
    }

    fn read(
        context: *anyopaque,
        arena: Allocator,
        path: []const u8,
        bytes_max: u32,
    ) Allocator.Error!tree_module.Read {
        const self: *CountingTree = @ptrCast(@alignCast(context));
        // Ignore dot-files read for ignore rules (`.gitignore`, `.ignore`, `.git/...`).
        const base = std.fs.path.basename(path);
        if (base.len == 0 or base[0] != '.') {
            try self.read_files.append(self.log_arena, try self.log_arena.dupe(u8, path));
        }
        return self.inner.read(arena, path, bytes_max);
    }

    fn saw(paths: []const []const u8, target: []const u8) bool {
        for (paths) |p| {
            if (std.mem.eql(u8, p, target)) return true;
        }
        return false;
    }
};

test "repo_query: from=files skips walking and reading files eliminated by prefix or metadata" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fx = try TestFixture.init(arena);
    defer fx.deinit();

    try TestFixture.write_file(fx.tmp.dir, "src/runner/job.zig", "pub fn job() void {}\n");
    try TestFixture.write_file(fx.tmp.dir, "src/runner/notes.md", "# notes\nline 2\nline 3\n");
    try TestFixture.write_file(fx.tmp.dir, "unrelated/huge.txt", "a\nb\nc\nd\ne\n");

    var counting: CountingTree = .{
        .inner = fx.scout.tree,
        .log_arena = arena,
    };
    var scout = fx.scout;
    scout.tree = counting.tree();

    // 1. Path prefix prunes unrelated folders and ext filter skips reading non-zig files.
    {
        const r = try run_repo_query(
            &scout,
            arena,
            "{\"from\":\"files\",\"where\":{\"path\":{\"prefix\":\"src/runner\"}," ++
                "\"ext\":\"zig\"}}",
            true,
        );
        try std.testing.expect(!r.failed);
        const parsed = try std.json.parseFromSliceLeaky(JsonValue, arena, r.details_json, .{});
        const rows = parsed.object.get("rows").?.array.items;
        try std.testing.expectEqual(@as(usize, 1), rows.len);
        try std.testing.expectEqualStrings(
            "src/runner/job.zig",
            rows[0].object.get("path").?.string,
        );
        try std.testing.expectEqual(@as(i64, 1), rows[0].object.get("lines").?.integer);

        // Unrelated directories must never be listed.
        try std.testing.expect(!CountingTree.saw(counting.listed.items, "docs"));
        try std.testing.expect(!CountingTree.saw(counting.listed.items, "config"));
        try std.testing.expect(!CountingTree.saw(counting.listed.items, "unrelated"));
        // Only the matched file is read; rejected sibling and outside files are never read.
        try std.testing.expectEqual(@as(usize, 1), counting.read_files.items.len);
        try std.testing.expectEqualStrings("src/runner/job.zig", counting.read_files.items[0]);
    }

    // 2. Three-valued partial evaluation preserves `any` mixing cheap `ext` with deferred `lines`.
    {
        counting.listed.clearRetainingCapacity();
        counting.read_files.clearRetainingCapacity();
        const r = try run_repo_query(
            &scout,
            arena,
            "{\"from\":\"files\",\"where\":{\"path\":{\"prefix\":\"src/runner/\"}," ++
                "\"any\":[{\"ext\":\"zig\"},{\"lines\":{\"gt\":2}}]},\"order\":\"path\"}",
            true,
        );
        try std.testing.expect(!r.failed);
        const parsed = try std.json.parseFromSliceLeaky(JsonValue, arena, r.details_json, .{});
        const rows = parsed.object.get("rows").?.array.items;
        try std.testing.expectEqual(@as(usize, 2), rows.len);
        try std.testing.expectEqualStrings(
            "src/runner/job.zig",
            rows[0].object.get("path").?.string,
        );
        try std.testing.expectEqualStrings(
            "src/runner/notes.md",
            rows[1].object.get("path").?.string,
        );
        try std.testing.expect(!CountingTree.saw(counting.read_files.items, "unrelated/huge.txt"));
    }

    // 3. On DiskTree, an oversized/denied path outside the prefix is untouched and stays complete.
    {
        const DenyOutside = struct {
            fn check(_: *anyopaque, _: Allocator, p: []const u8) Allocator.Error![]const u8 {
                if (std.mem.find(u8, p, "unrelated") != null) return "denied unrelated";
                return "";
            }
        };
        var dummy: u8 = 0;
        var disk_scout = fx.scout;
        disk_scout.bounds.file_bytes_max = 8;
        disk_scout.tree.read_scope = .{ .context = &dummy, .check = DenyOutside.check };
        const r = try run_repo_query(
            &disk_scout,
            arena,
            "{\"from\":\"files\",\"where\":{\"path\":{\"prefix\":\"src/runner/\"}}}",
            true,
        );
        try std.testing.expect(!r.failed);
        const parsed = try std.json.parseFromSliceLeaky(JsonValue, arena, r.details_json, .{});
        try std.testing.expect(!parsed.object.get("partial").?.bool);
        try std.testing.expectEqual(@as(i64, 2), parsed.object.get("files_scanned").?.integer);
    }
}

test "repo_query: files supports where={name=...}, select name, and top-level kind/depth" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fx = try TestFixture.init(arena);
    defer fx.deinit();
    try TestFixture.write_file(fx.tmp.dir, "root.txt", "top\n");
    try TestFixture.write_file(fx.tmp.dir, "src/main.zig", "pub fn main() void {}\n");
    try TestFixture.write_file(fx.tmp.dir, "src/sub/deep.zig", "pub const x = 1;\n");
    try TestFixture.write_file(fx.tmp.dir, "docs/guide.md", "# guide\n");
    const by_name = try run_repo_query(
        &fx.scout,
        arena,
        "{\"from\":\"files\",\"where\":{\"name\":\"deep.zig\"},\"select\":[\"path\",\"name\"]}",
        true,
    );
    try std.testing.expect(!by_name.failed);
    const p_name = try std.json.parseFromSliceLeaky(JsonValue, arena, by_name.details_json, .{});
    const name_rows = p_name.object.get("rows").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), name_rows.len);
    try std.testing.expectEqualStrings(
        "src/sub/deep.zig",
        name_rows[0].object.get("path").?.string,
    );
    try std.testing.expectEqualStrings("deep.zig", name_rows[0].object.get("name").?.string);

    // 2. Top-level kind="dir", depth=1 normalizes into where and activates wide files view.
    const dirs_d1 = try run_repo_query(
        &fx.scout,
        arena,
        "{\"from\":\"files\",\"kind\":\"dir\",\"depth\":1,\"order\":[\"path\"]}",
        true,
    );
    try std.testing.expect(!dirs_d1.failed);
    const p_dirs = try std.json.parseFromSliceLeaky(JsonValue, arena, dirs_d1.details_json, .{});
    const dir_rows = p_dirs.object.get("rows").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), dir_rows.len);
    try std.testing.expectEqualStrings("config", dir_rows[0].object.get("path").?.string);
    try std.testing.expectEqualStrings("dir", dir_rows[0].object.get("kind").?.string);
    try std.testing.expectEqual(@as(i64, 1), dir_rows[0].object.get("depth").?.integer);
    try std.testing.expectEqualStrings("docs", dir_rows[1].object.get("path").?.string);
    try std.testing.expectEqualStrings("src", dir_rows[2].object.get("path").?.string);

    // 3. Explicit where={kind=...} is preserved when top-level kind is also provided.
    const merged = try run_repo_query(
        &fx.scout,
        arena,
        "{\"from\":\"files\",\"kind\":\"dir\",\"depth\":1," ++
            "\"where\":{\"kind\":\"file\"},\"order\":[\"path\"],\"select\":[\"path\",\"name\"]}",
        true,
    );
    try std.testing.expect(!merged.failed);
    const p_merged = try std.json.parseFromSliceLeaky(JsonValue, arena, merged.details_json, .{});
    const merged_rows = p_merged.object.get("rows").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), merged_rows.len);
    try std.testing.expectEqualStrings("build.zig.zon", merged_rows[0].object.get("name").?.string);
    try std.testing.expectEqualStrings("root.txt", merged_rows[1].object.get("path").?.string);
    try std.testing.expectEqualStrings("root.txt", merged_rows[1].object.get("name").?.string);
    // 4. Top-level depth=3 acts as an upper bound (depths 1..=3), not exact depth==3.
    const up_to_3 = try run_repo_query(
        &fx.scout,
        arena,
        "{\"from\":\"files\",\"depth\":3,\"order\":[\"path\"]}",
        true,
    );
    try std.testing.expect(!up_to_3.failed);
    const p_up3 = try std.json.parseFromSliceLeaky(JsonValue, arena, up_to_3.details_json, .{});
    const up3_rows = p_up3.object.get("rows").?.array.items;
    var saw_d1 = false;
    var saw_d2 = false;
    var saw_d3 = false;
    for (up3_rows) |row| {
        const d = row.object.get("depth").?.integer;
        try std.testing.expect(d >= 1 and d <= 3);
        if (d == 1) saw_d1 = true;
        if (d == 2) saw_d2 = true;
        if (d == 3) saw_d3 = true;
    }
    try std.testing.expect(saw_d1 and saw_d2 and saw_d3);
}

test "repo_query: files depth=1 emits no unknown-field note and prunes recursion" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fx = try TestFixture.init(arena);
    defer fx.deinit();
    try TestFixture.write_file(fx.tmp.dir, "top.txt", "top\n");
    // Create a large deep subtree under `big/` that would exhaust a small budget if descended.
    for (0..40) |i| {
        const sub = try std.fmt.allocPrint(arena, "big/nested/f_{d}.txt", .{i});
        try TestFixture.write_file(fx.tmp.dir, sub, "x\n");
    }
    fx.scout.bounds.entries_max = 15;
    const res = try run_repo_query(
        &fx.scout,
        arena,
        "{\"from\":\"files\",\"path\":\".\",\"depth\":1,\"order\":[\"path\"]}",
        true,
    );
    try std.testing.expect(!res.failed);
    try std.testing.expect(std.mem.find(u8, res.text, "unknown query field") == null);
    const parsed = try std.json.parseFromSliceLeaky(JsonValue, arena, res.details_json, .{});
    const rows = parsed.object.get("rows").?.array.items;
    try std.testing.expect(rows.len >= 2);
    for (rows) |row| {
        const p = row.object.get("path").?.string;
        try std.testing.expect(std.mem.findScalar(u8, p, '/') == null);
    }
    // Budget was not exhausted because depth=1 did not descend into `big/nested/`.
    try std.testing.expect(!parsed.object.get("partial").?.bool);
}

test "repo_query: files glob=*/log/* prunes deep sibling trees without exhausting budget" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fx = try TestFixture.init(arena);
    defer fx.deinit();
    // Create a deep sibling tree `a/huge/...` with 50 files, plus `a/log/hit.txt`.
    for (0..50) |i| {
        const sub = try std.fmt.allocPrint(arena, "a/huge/deep/item_{d}.txt", .{i});
        try TestFixture.write_file(fx.tmp.dir, sub, "noise\n");
    }
    try TestFixture.write_file(fx.tmp.dir, "a/log/hit.txt", "found\n");
    fx.scout.bounds.entries_max = 25;
    const res = try run_repo_query(
        &fx.scout,
        arena,
        "{\"from\":\"files\",\"path\":\".\",\"glob\":\"*/log/*\",\"order\":[\"path\"]}",
        true,
    );
    try std.testing.expect(!res.failed);
    const parsed = try std.json.parseFromSliceLeaky(JsonValue, arena, res.details_json, .{});
    const rows = parsed.object.get("rows").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), rows.len);
    try std.testing.expectEqualStrings("a/log/hit.txt", rows[0].object.get("path").?.string);
    try std.testing.expect(!parsed.object.get("partial").?.bool);
}

test "repo_query: plain wildcard in where returns matching fallback rows and operator hint" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fx = try TestFixture.init(arena);
    defer fx.deinit();
    try TestFixture.write_file(fx.tmp.dir, "src/agent/activity.zig", "pub fn a() void {}\n");
    try TestFixture.write_file(fx.tmp.dir, "src/agent/adapter.zig", "pub fn b() void {}\n");
    try TestFixture.write_file(fx.tmp.dir, "src/agent/api_events_test.zig", "pub fn c() void {}\n");

    // 1. SQL LIKE guess where={name="%api%"} yields 0 exact rows, returns api_events_test.zig
    //    in fallback, and teaches the exact where operator syntax.
    const r_like = try run_repo_query(
        &fx.scout,
        arena,
        "{\"from\":\"files\",\"path\":\"src/agent\",\"where\":{\"name\":\"%api%\"}}",
        true,
    );
    try std.testing.expect(!r_like.failed);
    try std.testing.expect(std.mem.find(u8, r_like.text, "api_events_test.zig") != null);
    try std.testing.expect(std.mem.find(u8, r_like.text, "not SQL LIKE") != null);
    try std.testing.expect(
        std.mem.find(u8, r_like.text, "where={name={like=\"%api%\"}}") != null,
    );
    try std.testing.expect(
        std.mem.find(u8, r_like.text, "where={name={contains=\"api\"}}") != null,
    );

    // 2. Glob guess where={path="*api*"} returns api_events_test.zig and teaches glob/contains.
    const r_glob = try run_repo_query(
        &fx.scout,
        arena,
        "{\"from\":\"files\",\"path\":\"src/agent\",\"where\":{\"path\":\"*api*\"}}",
        true,
    );
    try std.testing.expect(!r_glob.failed);
    try std.testing.expect(std.mem.find(u8, r_glob.text, "api_events_test.zig") != null);
    try std.testing.expect(std.mem.find(u8, r_glob.text, "not glob") != null);
    try std.testing.expect(std.mem.find(u8, r_glob.text, "glob=\"*api*\"") != null);
}

/// `text` with each handle `s<digits>-rq` written as `s#-rq`.
fn without_handle_numbers(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(arena, text.len);
    var index: usize = 0;
    while (index < text.len) {
        if (text[index] == 's' and index + 1 < text.len and std.ascii.isDigit(text[index + 1])) {
            var end = index + 1;
            while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
            if (std.mem.startsWith(u8, text[end..], "-rq")) {
                out.appendSliceAssumeCapacity("s#");
                index = end;
                continue;
            }
        }
        out.appendAssumeCapacity(text[index]);
        index += 1;
    }
    return out.items;
}

test "repo_query: parallel scan output equals the serial scan for each parsed entity" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fx = try TestFixture.init(arena);
    defer fx.deinit();
    // More files than one prefetch window holds, so the scan crosses windows.
    for (0..150) |index| {
        const sub_path = try std.fmt.allocPrint(arena, "src/gen/m{d:0>3}.zig", .{index});
        const data = try std.fmt.allocPrint(arena,
            \\/// Module {d} doc
            \\const std = @import("std");
            \\
            \\pub fn run_{d}(x: u32) u32 {{
            \\    // step {d}
            \\    const label = "gen-{d}";
            \\    std.debug.print("{{s}}", .{{label}});
            \\    return helper_{d}(x) + {d};
            \\}}
            \\
            \\fn helper_{d}(x: u32) u32 {{
            \\    return x * 2;
            \\}}
            \\
        , .{ index, index, index, index, index, index, index });
        try TestFixture.write_file(fx.tmp.dir, sub_path, data);
    }

    const queries = [_][]const u8{
        \\{"from":"calls","path":"src","limit":5000}
        ,
        \\{"from":"calls","path":"src","where":{"callee":{"contains":"helper_1"}},"limit":7}
        ,
        \\{"from":"refs","path":"src","limit":5000}
        ,
        \\{"from":"refs","path":"src","where":{"enclosing":{"prefix":"run_"}},"limit":40}
        ,
        \\{"from":"strings","path":"src","where":{"value":{"suffix":"7"}},"limit":5000}
        ,
        \\{"from":"comments","path":"src","limit":5000}
        ,
        \\{"from":"comments","path":"src","where":{"kind":"doc"},"limit":11}
        ,
        \\{"from":"imports","path":"src","limit":5000}
        ,
        \\{"from":"ast","path":"src","match":"(call_expression) @call","limit":5000}
        ,
        \\{"from":"ast","path":"src","match":"(string) @s","limit":9}
        ,
        \\{"from":"calls","path":"src","where":{"callee":"no_such_callee"}}
        ,
    };
    for (queries) |query| {
        const serial = try run_repo_query_with_options(&fx.scout, arena, query, true, .{
            .scan_workers = 1,
        });
        const parallel = try run_repo_query_with_options(&fx.scout, arena, query, true, .{
            .scan_workers = 8,
        });
        try std.testing.expect(!serial.failed);
        try std.testing.expectEqual(serial.failed, parallel.failed);
        // Each run stores a new handle, so only the handle number may differ.
        try std.testing.expectEqualStrings(
            try without_handle_numbers(arena, serial.details_json),
            try without_handle_numbers(arena, parallel.details_json),
        );
        try std.testing.expectEqualStrings(
            try without_handle_numbers(arena, serial.text),
            try without_handle_numbers(arena, parallel.text),
        );
    }

    // The row gate keeps every row that `where` keeps: the filtered count is the count of
    // matching rows that an unfiltered scan finds.
    const all = try run_repo_query(&fx.scout, arena,
        \\{"from":"calls","path":"src/gen","limit":5000,"select":["callee"]}
    , true);
    const some = try run_repo_query(&fx.scout, arena,
        \\{"from":"calls","path":"src/gen","where":{"callee":{"prefix":"helper_"}},
        \\"limit":5000,"select":["callee"]}
    , true);
    try std.testing.expect(!all.failed and !some.failed);
    try std.testing.expect(std.mem.count(u8, some.details_json, "helper_") > 0);
    try std.testing.expectEqual(
        std.mem.count(u8, all.details_json, "helper_"),
        std.mem.count(u8, some.details_json, "helper_"),
    );
}
test "repo_query: a scan that the parse time cuts says so with a test_block filter" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fx = try TestFixture.init(arena);
    defer fx.deinit();

    const cut = try run_repo_query_with_options(&fx.scout, arena,
        \\{"from":"calls","path":"src","where":{"test_block":false},"group":"path"}
    , true, .{ .parse_ms_max = 0 });
    try std.testing.expect(!cut.failed);
    const said = "partial=true, partial_reason=deadline";
    try std.testing.expect(std.mem.find(u8, cut.text, said) != null);
}

test "repo_query: where one_of prefilters files so multi-name symbols/refs scan past parses_max" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fx = try TestFixture.init(arena);
    defer fx.deinit();

    // Write 80 unrelated files (> parses_max = 64) plus 2 files holding the target symbols.
    for (0..80) |i| {
        const sub = try std.fmt.allocPrint(arena, "many/f_{d:0>3}.zig", .{i});
        const body = try std.fmt.allocPrint(arena, "pub fn filler_{d}() void {{}}\n", .{i});
        try TestFixture.write_file(fx.tmp.dir, sub, body);
    }
    try TestFixture.write_file(
        fx.tmp.dir,
        "many/zzz_a.zig",
        "pub fn needle_alpha() u32 {\n    return 1;\n}\n",
    );
    try TestFixture.write_file(
        fx.tmp.dir,
        "many/zzz_b.zig",
        "pub fn needle_beta() u32 {\n    return needle_alpha();\n}\n",
    );

    const defs_res = try run_repo_query(
        &fx.scout,
        arena,
        "{\"from\":\"symbols\",\"path\":\"many\"," ++
            "\"where\":{\"name\":{\"one_of\":[\"needle_alpha\",\"needle_beta\"]}}}",
        true,
    );
    try std.testing.expect(!defs_res.failed);
    try std.testing.expect(std.mem.find(u8, defs_res.text, "partial=true") == null);
    try std.testing.expect(std.mem.find(u8, defs_res.details_json, "\"needle_alpha\"") != null);
    try std.testing.expect(std.mem.find(u8, defs_res.details_json, "\"needle_beta\"") != null);

    const refs_res = try run_repo_query(
        &fx.scout,
        arena,
        "{\"from\":\"refs\",\"path\":\"many\"," ++
            "\"where\":{\"name\":{\"one_of\":[\"needle_alpha\",\"needle_beta\"]}}}",
        true,
    );
    try std.testing.expect(!refs_res.failed);
    try std.testing.expect(std.mem.find(u8, refs_res.text, "partial=true") == null);
    try std.testing.expect(std.mem.find(u8, refs_res.details_json, "\"needle_alpha\"") != null);
}

test "repo_query: grammar-less symbols defs/refs/calls fall back with lang filter and grep" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fx = try TestFixture.init(arena);
    defer fx.deinit();

    try TestFixture.write_file(
        fx.tmp.dir,
        "lib/worker.ex",
        "defmodule Worker do\n" ++
            "  def start(x) do\n" ++
            "    run_job(x)\n" ++
            "  end\n" ++
            "  defp run_job(x) do\n" ++
            "    helper_step(x)\n" ++
            "  end\n" ++
            "end\n",
    );
    try TestFixture.write_file(
        fx.tmp.dir,
        "lib/caller.kt",
        "fun invoke(x: Int) {\n" ++
            "    run_job(x)\n" ++
            "}\n",
    );
    try TestFixture.write_file(
        fx.tmp.dir,
        "src/Main.hs",
        "-- solve_puzzle comment\n" ++
            "solve_puzzle x = helper_step x\n",
    );
    try TestFixture.write_file(
        fx.tmp.dir,
        "docs/notes.txt",
        "solve_puzzle and run_job are mentioned in plain text\n",
    );

    // 1. lang="ex" alias matches .ex files and extracts Elixir `defp` even with `def` present.
    const ex_defs = try run_repo_query(
        &fx.scout,
        arena,
        "{\"from\":\"symbols\",\"path\":\"lib\",\"lang\":\"ex\"," ++
            "\"where\":{\"name\":\"run_job\"}}",
        true,
    );
    try std.testing.expect(!ex_defs.failed);
    try std.testing.expect(std.mem.find(u8, ex_defs.details_json, "\"run_job\"") != null);
    try std.testing.expect(std.mem.find(u8, ex_defs.details_json, "\"end_line\":7") != null);
    try std.testing.expect(
        std.mem.find(u8, ex_defs.details_json, "\"coverage\":\"fallback\"") != null,
    );

    // 2. Real def exists: repo-wide name= must NOT return Kotlin call sites or .txt mentions.
    const exact_defs = try run_repo_query(
        &fx.scout,
        arena,
        "{\"from\":\"symbols\",\"path\":\".\",\"where\":{\"name\":\"run_job\"}}",
        true,
    );
    try std.testing.expect(!exact_defs.failed);
    const exact_json = try std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        exact_defs.details_json,
        .{},
    );
    const exact_rows = exact_json.object.get("rows").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), exact_rows.len);
    try std.testing.expectEqualStrings(
        "lib/worker.ex",
        exact_rows[0].object.get("path").?.string,
    );

    // 3. Grammar-less calls populate enclosing in fallback mode.
    const ex_calls = try run_repo_query(
        &fx.scout,
        arena,
        "{\"from\":\"calls\",\"path\":\"lib\",\"lang\":\"elixir\"," ++
            "\"where\":{\"callee\":\"helper_step\"}}",
        true,
    );
    try std.testing.expect(!ex_calls.failed);
    try std.testing.expect(
        std.mem.find(u8, ex_calls.details_json, "\"enclosing\":\"run_job\"") != null,
    );

    // 4. Haskell has no heuristic def prefix; repo-wide name= triggers text/grep fallback on
    // recognized code files only (never matching plain .txt files).
    const hs_defs = try run_repo_query(
        &fx.scout,
        arena,
        "{\"from\":\"symbols\",\"path\":\".\",\"where\":{\"name\":\"solve_puzzle\"}}",
        true,
    );
    try std.testing.expect(!hs_defs.failed);
    const hs_json = try std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        hs_defs.details_json,
        .{},
    );
    const hs_rows = hs_json.object.get("rows").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), hs_rows.len);
    try std.testing.expectEqualStrings("src/Main.hs", hs_rows[0].object.get("path").?.string);
    try std.testing.expect(std.mem.find(u8, hs_defs.text, "text/grep fallback") != null);

    // 5. Paged outcome emits backend "offset" key in details JSON.
    const paged = try run_repo_query(
        &fx.scout,
        arena,
        "{\"from\":\"symbols\",\"path\":\"lib\",\"offset\":1,\"limit\":1}",
        true,
    );
    try std.testing.expect(!paged.failed);
    try std.testing.expect(std.mem.find(u8, paged.details_json, "\"offset\":1") != null);
}
test "repo_query: >64 files scan budget, like/any_of prefilter, all_paths, and FILE_PATHS_MAX" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fx = try TestFixture.init(arena);
    defer fx.deinit();

    const file_count: usize = 70;
    for (0..file_count) |i| {
        const rel = try arena.print("many/m_{d:0>3}.zig", .{i});
        const body = if (i % 2 == 0)
            try arena.print("pub fn f_{d}() void {{ alphaTarget(); }}\n", .{i})
        else
            try arena.print("pub fn f_{d}() void {{ betaTarget(); }}\n", .{i});
        try TestFixture.write_file(fx.tmp.dir, rel, body);
    }

    // 1. Default repo_query budget (>64 files) scans all 70 files without parses_max truncation.
    const all_calls = try run_repo_query(
        &fx.scout,
        arena,
        "{\"from\":\"calls\",\"path\":\"many\",\"group\":\"callee\"}",
        true,
    );
    try std.testing.expect(!all_calls.failed);
    const parsed_all = try std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        all_calls.details_json,
        .{},
    );
    try std.testing.expectEqual(false, parsed_all.object.get("partial").?.bool);
    try std.testing.expectEqual(
        @as(i64, file_count),
        parsed_all.object.get("files_parsed").?.integer,
    );

    // 2. `like` and `any_of` prefilter literals skip non-matching files before parsing.
    const like_res = try run_repo_query(
        &fx.scout,
        arena,
        "{\"from\":\"calls\",\"path\":\"many\"," ++
            "\"where\":{\"callee\":{\"like\":\"alphaTarget%\"}}}",
        true,
    );
    try std.testing.expect(!like_res.failed);
    const parsed_like = try std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        like_res.details_json,
        .{},
    );
    try std.testing.expectEqual(@as(i64, 35), parsed_like.object.get("total").?.integer);
    try std.testing.expectEqual(
        @as(i64, 35),
        parsed_like.object.get("files_skipped_prefilter").?.integer,
    );

    const any_skip_res = try run_repo_query(
        &fx.scout,
        arena,
        "{\"from\":\"calls\",\"path\":\"many\"," ++
            "\"where\":{\"callee\":{\"any_of\":[\"alphaTarget\",\"gammaTarget\"]}}}",
        true,
    );
    try std.testing.expect(!any_skip_res.failed);
    const parsed_any_skip = try std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        any_skip_res.details_json,
        .{},
    );
    try std.testing.expectEqual(@as(i64, 35), parsed_any_skip.object.get("total").?.integer);
    try std.testing.expectEqual(
        @as(i64, 35),
        parsed_any_skip.object.get("files_skipped_prefilter").?.integer,
    );

    const any_res = try run_repo_query(
        &fx.scout,
        arena,
        "{\"from\":\"calls\",\"path\":\"many\"," ++
            "\"where\":{\"callee\":{\"any_of\":[\"alphaTarget\",\"betaTarget\"]}},\"limit\":2}",
        true,
    );
    try std.testing.expect(!any_res.failed);
    const parsed_any = try std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        any_res.details_json,
        .{},
    );
    try std.testing.expectEqual(@as(i64, file_count), parsed_any.object.get("total").?.integer);
    // 3. Paged query emits deduplicated `all_paths` covering all 70 files despite limit=2.
    const all_paths = parsed_any.object.get("all_paths").?.array.items;
    try std.testing.expectEqual(file_count, all_paths.len);
    // 4. Concrete paths > 4 (e.g. 8 files) succeed, while > FILE_PATHS_MAX (513) fails cleanly.
    var eight_buf: std.Io.Writer.Allocating = .init(arena);
    try eight_buf.writer.writeAll("{\"from\":\"symbols\",\"paths\":[");
    for (0..8) |i| {
        if (i > 0) try eight_buf.writer.writeAll(",");
        try eight_buf.writer.print("\"many/m_{d:0>3}.zig\"", .{i});
    }
    try eight_buf.writer.writeAll("]}");
    const eight_res = try run_repo_query(&fx.scout, arena, eight_buf.written(), true);
    try std.testing.expect(!eight_res.failed);
    try std.testing.expect(std.mem.find(u8, eight_res.text, "f_7") != null);

    var over_buf: std.Io.Writer.Allocating = .init(arena);
    try over_buf.writer.writeAll("{\"from\":\"symbols\",\"paths\":[");
    for (0..513) |i| {
        if (i > 0) try over_buf.writer.writeAll(",");
        try over_buf.writer.print("\"many/f_{d}.zig\"", .{i});
    }
    try over_buf.writer.writeAll("]}");
    const over_res = try run_repo_query(&fx.scout, arena, over_buf.written(), true);
    try std.testing.expect(over_res.failed);
    try std.testing.expect(std.mem.find(u8, over_res.text, "512") != null);
}

test "repo_query: calls derived leaf/receiver, flat negative ops, and count_distinct" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fx = try TestFixture.init(arena);
    defer fx.deinit();

    try TestFixture.write_file(
        fx.tmp.dir,
        "pkg/a.zig",
        \\pub fn work(ctx: anytype) void {
        \\    ctx.refresh();
        \\    if (!value.truthy(ctx)) ctx.refresh();
        \\}
        \\test "inline" {
        \\    testing.expect(true);
        \\}
        \\
        ,
    );
    try TestFixture.write_file(
        fx.tmp.dir,
        "pkg/b.zig",
        \\pub fn other(probe: anytype) void {
        \\    probe.ctx.refresh();
        \\}
        \\
        ,
    );
    try TestFixture.write_file(
        fx.tmp.dir,
        "pkg/a_test.zig",
        \\pub fn t(ctx: anytype) void {
        \\    ctx.refresh();
        \\    testing.expect(true);
        \\}
        \\
        ,
    );

    // 1. Prod-only calls grouped by derived leaf with count_distinct(path).
    const leaf_res = try run_repo_query(
        &fx.scout,
        arena,
        "{\"from\":\"calls\",\"path\":\"pkg\",\"where\":{" ++
            "\"path\":{\"not_suffix\":\"_test.zig\"}," ++
            "\"enclosing\":{\"not_prefix\":\"\\\"\"}" ++
            "},\"group\":\"leaf\"," ++
            "\"agg\":{\"calls\":\"count\",\"files\":\"count_distinct(path)\"}," ++
            "\"order\":\"-calls\"}",
        true,
    );
    try std.testing.expect(!leaf_res.failed);
    const parsed = try std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        leaf_res.details_json,
        .{},
    );
    const rows = parsed.object.get("rows").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), rows.len);
    try std.testing.expectEqualStrings("refresh", rows[0].object.get("leaf").?.string);
    try std.testing.expectEqual(@as(i64, 3), rows[0].object.get("calls").?.integer);
    try std.testing.expectEqual(@as(i64, 2), rows[0].object.get("files").?.integer);
    try std.testing.expectEqualStrings("truthy", rows[1].object.get("leaf").?.string);

    // 2. Derived receiver filter and select work cleanly.
    const recv_res = try run_repo_query(
        &fx.scout,
        arena,
        "{\"from\":\"calls\",\"path\":\"pkg\",\"where\":{" ++
            "\"receiver\":\"probe.ctx\",\"path\":{\"not_contains\":\"_test\"}" ++
            "},\"select\":[\"callee\",\"leaf\",\"receiver\"]}",
        true,
    );
    try std.testing.expect(!recv_res.failed);
    try std.testing.expect(std.mem.find(u8, recv_res.text, "probe.ctx.refresh") != null);
    try std.testing.expect(std.mem.find(u8, recv_res.text, "probe.ctx") != null);
}

test "repo_query: lean TOON drops duplicate signature, ext, zero frecency, formats mtime, and caches AST" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fx = try TestFixture.init(arena);
    defer fx.deinit();

    try TestFixture.write_file(
        fx.tmp.dir,
        "src/a.zig",
        \\const std = @import("std");
        \\pub fn alpha() u32 {
        \\    return 1;
        \\}
        \\pub fn beta() u32 {
        \\    return alpha();
        \\}
        \\
        ,
    );
    try TestFixture.write_file(
        fx.tmp.dir,
        "src/a_test.zig",
        \\test "alpha" {
        \\    _ = 1;
        \\}
        \\
        ,
    );

    // 1. Symbols default TOON drops duplicate signature column and all-empty enclosing column,
    //    and prints explicit continue="qid" pagination cue when truncated.
    const s1 = try run_repo_query(
        &fx.scout,
        arena,
        "{\"from\":\"symbols\",\"path\":\"src\",\"where\":{\"path\":{\"not_suffix\":\"_test.zig\"}},\"limit\":1}",
        true,
    );
    try std.testing.expect(!s1.failed);
    if (std.mem.find(u8, s1.text, ",signature,") != null or
        std.mem.find(u8, s1.text, ",enclosing,") != null or
        std.mem.find(u8, s1.text, "continue=\"") == null)
    {
        std.debug.print("s1.text:\n{s}\n", .{s1.text});
        return error.TestUnexpectedResult;
    }

    // 2. Repeat query hits Store.ast_cache and returns identical rows.
    const s2 = try run_repo_query(
        &fx.scout,
        arena,
        "{\"from\":\"symbols\",\"path\":\"src\",\"where\":{\"name\":{\"icontains\":\"ALPHA\"}}}",
        true,
    );
    try std.testing.expect(!s2.failed);
    if (std.mem.find(u8, s2.text, "alpha") == null) {
        std.debug.print("s2.text:\n{s}\n", .{s2.text});
        return error.TestUnexpectedResult;
    }

    // 3. Files default TOON drops redundant ext and all-zero frecency columns.
    const f1 = try run_repo_query(
        &fx.scout,
        arena,
        "{\"from\":\"files\",\"path\":\"src\",\"limit\":10}",
        true,
    );
    try std.testing.expect(!f1.failed);
    if (std.mem.find(u8, f1.text, ",ext,") != null or
        std.mem.find(u8, f1.text, ",frecency,") != null)
    {
        std.debug.print("f1.text:\n{s}\n", .{f1.text});
        return error.TestUnexpectedResult;
    }
}
test "repo_query: comma-separated group and empty paths error clarity" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fx = try TestFixture.init(arena);
    defer fx.deinit();
    try TestFixture.write_file(
        fx.tmp.dir,
        "src/a.lua",
        "vim.api.nvim_set_hl(0, 'A', {})\nvim.api.nvim_set_hl(0, 'B', {})\n",
    );
    try TestFixture.write_file(
        fx.tmp.dir,
        "src/b.lua",
        "vim.api.nvim_set_hl(0, 'C', {})\n",
    );
    const g_comma = try run_repo_query(
        &fx.scout,
        arena,
        "{\"from\":\"calls\",\"path\":\"src\",\"group\":\"path,callee\"," ++
            "\"agg\":{\"calls\":\"count\"},\"order\":\"-calls,path\"}",
        true,
    );
    try std.testing.expect(!g_comma.failed);
    try std.testing.expect(std.mem.find(u8, g_comma.text, "src/a.lua") != null);
    try std.testing.expect(std.mem.find(u8, g_comma.text, "src/b.lua") != null);

    const empty_paths = try run_repo_query(
        &fx.scout,
        arena,
        "{\"from\":\"calls\",\"paths\":[]}",
        true,
    );
    try std.testing.expect(empty_paths.failed);
    try std.testing.expect(std.mem.find(u8, empty_paths.text, "got 0") != null);
}

test "repo_query: calls receiver/leaf prefilter, non-code txt skip, array not_prefix, and negated glob" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fx = try TestFixture.init(arena);
    defer fx.deinit();

    try TestFixture.write_file(
        fx.tmp.dir,
        "ui/app/view.zig",
        \\const titan = @import("titan");
        \\pub fn draw() void {
        \\    titan.label("ok");
        \\    titan.Button.draw();
        \\}
        \\
        ,
    );
    try TestFixture.write_file(
        fx.tmp.dir,
        "ui/app/view_test.zig",
        \\const titan = @import("titan");
        \\test "draw" {
        \\    titan.label("test");
        \\}
        \\
        ,
    );
    try TestFixture.write_file(
        fx.tmp.dir,
        "ui/gui/main.zig",
        \\const titan = @import("titan");
        \\pub fn run() void {
        \\    titan.spacer();
        \\}
        \\
        ,
    );
    try TestFixture.write_file(
        fx.tmp.dir,
        "server/unrelated.zig",
        \\pub fn work() void {
        \\    helper();
        \\}
        \\
        ,
    );
    try TestFixture.write_file(
        fx.tmp.dir,
        "ui/app/testdata/frame_pixels.txt",
        \\draw_pixel(1, 2)
        \\
        ,
    );

    // 1. receiver prefilter skips server/unrelated.zig and skips .txt testdata fallback.
    const recv_res = try run_repo_query(
        &fx.scout,
        arena,
        "{\"from\":\"calls\",\"where\":{\"receiver\":\"titan\"},\"group\":\"callee\"," ++
            "\"agg\":{\"calls\":\"count\"},\"order\":\"-calls\"}",
        true,
    );
    try std.testing.expect(!recv_res.failed);
    const recv_json = try std.json.parseFromSliceLeaky(JsonValue, arena, recv_res.details_json, .{});
    try std.testing.expect(recv_json.object.get("files_skipped_prefilter").?.integer >= 1);
    try std.testing.expectEqual(@as(i64, 0), recv_json.object.get("fallback_files").?.integer);
    try std.testing.expectEqual(@as(usize, 2), recv_json.object.get("rows").?.array.items.len);

    // 2. receiver prefix matches both `titan` and `titan.Button`, and glob excludes `_test.zig`.
    const pref_res = try run_repo_query(
        &fx.scout,
        arena,
        "{\"from\":\"calls\",\"path\":\"ui\",\"glob\":\"*.zig,!*_test.zig\"," ++
            "\"where\":{\"receiver\":{\"prefix\":\"titan\"}},\"group\":\"callee\"," ++
            "\"agg\":{\"calls\":\"count\"},\"order\":\"callee\"}",
        true,
    );
    try std.testing.expect(!pref_res.failed);
    const pref_json = try std.json.parseFromSliceLeaky(JsonValue, arena, pref_res.details_json, .{});
    const pref_rows = pref_json.object.get("rows").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), pref_rows.len);
    try std.testing.expectEqualStrings("titan.Button.draw", pref_rows[0].object.get("callee").?.string);
    try std.testing.expectEqualStrings("titan.label", pref_rows[1].object.get("callee").?.string);
    try std.testing.expectEqual(@as(i64, 1), pref_rows[1].object.get("calls").?.integer);
    try std.testing.expectEqualStrings("titan.spacer", pref_rows[2].object.get("callee").?.string);

    // 3. Array not_prefix excludes multiple directory prefixes in one predicate.
    const arr_res = try run_repo_query(
        &fx.scout,
        arena,
        "{\"from\":\"calls\",\"where\":{\"callee\":{\"prefix\":\"titan.\"}," ++
            "\"path\":{\"not_prefix\":[\"ui/app/\",\"server/\"]}},\"group\":\"callee\"," ++
            "\"agg\":{\"calls\":\"count\"}}",
        true,
    );
    try std.testing.expect(!arr_res.failed);
    const arr_json = try std.json.parseFromSliceLeaky(JsonValue, arena, arr_res.details_json, .{});
    const arr_rows = arr_json.object.get("rows").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), arr_rows.len);
    try std.testing.expectEqualStrings("titan.spacer", arr_rows[0].object.get("callee").?.string);
}

test "repo_query: calls resolved_path is a file, filters by folder and is not a default column" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fx = try TestFixture.init(arena);
    defer fx.deinit();
    try TestFixture.write_file(fx.tmp.dir, "build.zig",
        \\pub fn build(b: *std.Build) void {
        \\    const ymui = b.createModule(.{ .root_source_file = b.path("ui/ymui/root.zig") });
        \\    app.addImport("ymui", ymui);
        \\}
        \\
    );
    try TestFixture.write_file(fx.tmp.dir, "ui/app/root.zig", "pub fn start() void {}\n");
    try TestFixture.write_file(fx.tmp.dir, "ui/app/view.zig",
        \\const ymui = @import("ymui");
        \\const app = @import("root.zig");
        \\pub fn show() void {
        \\    ymui.draw();
        \\    app.start();
        \\}
        \\
    );
    const by_folder = try run_repo_query(
        &fx.scout,
        arena,
        "{\"from\":\"calls\",\"path\":\"ui/app\"," ++
            "\"where\":{\"resolved_path\":{\"prefix\":\"ui/ymui/\"}}}",
        true,
    );
    try std.testing.expect(!by_folder.failed);
    try std.testing.expect(std.mem.find(u8, by_folder.text, "ymui.draw") != null);
    try std.testing.expect(std.mem.find(u8, by_folder.text, "app.start") == null);
    try std.testing.expect(std.mem.find(u8, by_folder.text, "resolved_path") == null);

    const grouped = try run_repo_query(
        &fx.scout,
        arena,
        "{\"from\":\"calls\",\"path\":\"ui/app\",\"group\":\"resolved_path\"," ++
            "\"agg\":{\"n\":\"count\"},\"order\":\"resolved_path\"}",
        true,
    );
    try std.testing.expect(!grouped.failed);
    const json = try std.json.parseFromSliceLeaky(JsonValue, arena, grouped.details_json, .{});
    const rows = json.object.get("rows").?.array.items;
    try std.testing.expectEqual(2, rows.len);
    const app_path = rows[0].object.get("resolved_path").?.string;
    try std.testing.expectEqualStrings("ui/app/root.zig", app_path);
    const module_path = rows[1].object.get("resolved_path").?.string;
    try std.testing.expectEqualStrings("ui/ymui/root.zig", module_path);
}

test "repo_query: calls resolved_path never leaves the project" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fx = try TestFixture.init(arena);
    defer fx.deinit();
    try TestFixture.write_file(fx.tmp.dir, "build.zig",
        \\pub fn build(b: *std.Build) void {
        \\    app.addImport("up", b.createModule(.{ .root_source_file = b.path("../up.zig") }));
        \\    app.addImport("full", b.createModule(.{
        \\        .root_source_file = b.path("/etc/full.zig"),
        \\    }));
        \\}
        \\
    );
    try TestFixture.write_file(fx.tmp.dir, "ui/app/view.zig",
        \\const up = @import("up");
        \\const full = @import("full");
        \\const beside = @import("../../../beside.zig");
        \\const root = @import("/etc/root.zig");
        \\pub fn show() void {
        \\    up.draw();
        \\    full.draw();
        \\    beside.draw();
        \\    root.draw();
        \\}
        \\
    );
    const res = try run_repo_query(
        &fx.scout,
        arena,
        "{\"from\":\"calls\",\"path\":\"ui/app\",\"group\":\"resolved_path\"," ++
            "\"agg\":{\"n\":\"count\"}}",
        true,
    );
    try std.testing.expect(!res.failed);
    const json = try std.json.parseFromSliceLeaky(JsonValue, arena, res.details_json, .{});
    const rows = json.object.get("rows").?.array.items;
    errdefer std.debug.print("{s}\n", .{res.details_json});
    try std.testing.expectEqual(1, rows.len);
    try std.testing.expectEqualStrings("", rows[0].object.get("resolved_path").?.string);
    try std.testing.expectEqual(4, rows[0].object.get("n").?.integer);
}

test "repo_query: structured explicit limit keeps all page_rows under tight inline_bytes" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fx = try TestFixture.init(arena);
    defer fx.deinit();

    var src: std.Io.Writer.Allocating = .init(arena);
    const w = &src.writer;
    for (0..30) |i| {
        try w.print("pub const ITEM_{d:0>2} = \"row_{d:0>2}_", .{ i, i });
        for (0..550) |_| try w.writeByte('a');
        try w.writeAll("\";\n");
    }
    try TestFixture.write_file(fx.tmp.dir, "src/big_strings.zig", src.written());

    const guard = context_budget.WindowGuard.enter(32_768);
    defer guard.exit();

    // Explicit `limit=100` in structured Lua mode returns all 30 rows in details_json while
    // keeping `.text` bounded by the 10 KiB inline cap.
    const r = try run_repo_query(
        &fx.scout,
        arena,
        "{\"from\":\"strings\",\"path\":\"src/big_strings.zig\"," ++
            "\"full\":true,\"select\":[\"line\",\"value\"],\"limit\":100}",
        true,
    );
    try std.testing.expect(!r.failed);
    try std.testing.expect(r.text.len <= 10 * 1024);
    const parsed = try std.json.parseFromSliceLeaky(JsonValue, arena, r.details_json, .{});
    try std.testing.expectEqual(@as(usize, 30), parsed.object.get("rows").?.array.items.len);
    try std.testing.expectEqual(@as(i64, 30), parsed.object.get("count").?.integer);
    try std.testing.expect(!parsed.object.get("more").?.bool);
}
test "repo_query: grouped query emits totals.rows and totals.files across all matches" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fx = try TestFixture.init(arena);
    defer fx.deinit();
    try TestFixture.write_file(fx.tmp.dir, "pkg/a.zig", "pub fn alpha() void {}\npub fn beta() void {}\n");
    try TestFixture.write_file(fx.tmp.dir, "pkg/b.zig", "pub fn gamma() void {}\n");

    const r = try run_repo_query(
        &fx.scout,
        arena,
        "{\"from\":\"symbols\",\"path\":\"pkg\",\"group\":\"kind\",\"agg\":{\"n\":\"count\"},\"limit\":1}",
        true,
    );
    try std.testing.expect(!r.failed);
    const parsed = try std.json.parseFromSliceLeaky(JsonValue, arena, r.details_json, .{});
    const totals = parsed.object.get("totals").?.object;
    try std.testing.expectEqual(@as(i64, 3), totals.get("rows").?.integer);
    try std.testing.expectEqual(@as(i64, 2), totals.get("files").?.integer);
}

test "repo_query: _rows_limit decouples Lua rows from text cap while keeping continue cursor on text" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fx = try TestFixture.init(arena);
    defer fx.deinit();

    var src: std.Io.Writer.Allocating = .init(arena);
    const w = &src.writer;
    for (0..50) |i| {
        try w.print("pub fn fn_{d:0>2}() void {{}}\n", .{i});
    }
    try TestFixture.write_file(fx.tmp.dir, "pkg/many.zig", src.written());

    // Compact tier caps default display rows to 30 and inline_bytes to 10 KiB.
    const guard = context_budget.WindowGuard.enter(32_768);
    defer guard.exit();

    const r1 = try run_repo_query(
        &fx.scout,
        arena,
        "{\"from\":\"symbols\",\"path\":\"pkg\",\"_rows_limit\":4096}",
        true,
    );
    try std.testing.expect(!r1.failed);
    try std.testing.expect(r1.text.len <= 10 * 1024);
    try std.testing.expect(std.mem.find(u8, r1.text, "shown: 30 of 50") != null);

    const p1 = try std.json.parseFromSliceLeaky(JsonValue, arena, r1.details_json, .{});
    try std.testing.expectEqual(@as(usize, 50), p1.object.get("rows").?.array.items.len);
    try std.testing.expectEqual(@as(i64, 50), p1.object.get("count").?.integer);
    try std.testing.expect(!p1.object.get("more").?.bool);

    // Model-driven continue=qid resumes at row 30 (matching `.text`), not 50.
    const qid = p1.object.get("qid").?.string;
    const cont_req = try std.fmt.allocPrint(arena, "{{\"continue\":{f}}}", .{std.json.fmt(qid, .{})});
    const r2 = try run_repo_query(&fx.scout, arena, cont_req, true);
    try std.testing.expect(!r2.failed);
    const p2 = try std.json.parseFromSliceLeaky(JsonValue, arena, r2.details_json, .{});
    const rows2 = p2.object.get("rows").?.array.items;
    try std.testing.expectEqual(@as(usize, 20), rows2.len);
    try std.testing.expectEqualStrings("fn_30", rows2[0].object.get("name").?.string);
}
test "repo_query: batch ScanCache reuses globbed/broader walks and AstCache serves complete filtered calls" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fx = try TestFixture.init(arena);
    defer fx.deinit();

    try TestFixture.write_file(
        fx.tmp.dir,
        "ui/ymui/core.zig",
        "pub fn draw() void { div(); open(); }\npub fn div() void {}\npub fn open() void {}\n",
    );
    try TestFixture.write_file(
        fx.tmp.dir,
        "ui/ymui/testing/helper.zig",
        "pub fn fake() void { div(); }\npub fn div() void {}\n",
    );
    try TestFixture.write_file(
        fx.tmp.dir,
        "ui/app/view.zig",
        "pub fn render() void { div(); label(); }\npub fn div() void {}\npub fn label() void {}\n",
    );
    try TestFixture.write_file(
        fx.tmp.dir,
        "ui/app/view_test.zig",
        "test \"x\" { div(); }\n",
    );

    // 1. Batched calls over overlapping roots (`ui/ymui` listed before `ui`) with glob + different where.path.
    const batch_req =
        \\{"queries":[
        \\  {"id":"ymui","from":"calls","path":"ui/ymui","glob":"*.zig,!*_test.zig",
        \\"where":{"test_block":false,"path":{"not_contains":"/testing/"}},"group":"callee",
        \\"agg":{"calls":"count"}},
        \\  {"id":"all","from":"calls","path":"ui","glob":"*.zig,!*_test.zig",
        \\"where":{"test_block":false,"path":{"not_contains":"/testing/"}},"group":"callee",
        \\"agg":{"calls":"count"},"order":"-calls"},
        \\  {"id":"ext","from":"calls","path":"ui","glob":"*.zig,!*_test.zig",
        \\"where":{"test_block":false,"path":{"not_prefix":"ui/ymui/","not_contains":"/testing/"}},
        \\"group":"callee","agg":{"calls":"count"}}
        \\]}
    ;
    const rb = try run_repo_query(&fx.scout, arena, batch_req, true);
    try std.testing.expect(!rb.failed);
    const pb = try std.json.parseFromSliceLeaky(JsonValue, arena, rb.details_json, .{});
    const qs = pb.object.get("queries").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), qs.len);
    // ymui: div(1), open(1); all: div(2), open(1), label(1); ext: div(1), label(1).
    try std.testing.expectEqual(@as(i64, 2), qs[0].object.get("totals").?.object.get("rows").?.integer);
    try std.testing.expectEqual(@as(i64, 4), qs[1].object.get("totals").?.object.get("rows").?.integer);
    try std.testing.expectEqual(@as(i64, 2), qs[2].object.get("totals").?.object.get("rows").?.integer);

    // 2. AstCache now holds complete unfiltered calls; a filtered leaf query reuses it cleanly.
    const store = fx.scout.store.?;
    try std.testing.expect(store.ast_cache.count() >= 2);
    const filtered_req =
        \\{"from":"calls","path":"ui","glob":"*.zig,!*_test.zig","where":{"test_block":false,
        \\"path":{"not_contains":"/testing/"},"leaf":{"one_of":["div","label"]}},"group":"leaf",
        \\"agg":{"calls":"count"},"order":"-calls"}
    ;
    const rf = try run_repo_query(&fx.scout, arena, filtered_req, true);
    try std.testing.expect(!rf.failed);
    const pf = try std.json.parseFromSliceLeaky(JsonValue, arena, rf.details_json, .{});
    const rows = pf.object.get("rows").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), rows.len);
    try std.testing.expectEqualStrings("div", rows[0].object.get("leaf").?.string);
    try std.testing.expectEqual(@as(i64, 2), rows[0].object.get("calls").?.integer);
    try std.testing.expectEqualStrings("label", rows[1].object.get("leaf").?.string);
    try std.testing.expectEqual(@as(i64, 1), rows[1].object.get("calls").?.integer);

    // 3. AstCache respects `complete = false` (incomplete entry must not answer filtered lookup).
    const key = Store.AstCache.make_key(.calls, "fake.zig", "fn a() void { foo(); }");
    try store.ast_cache.put(std.testing.io, key, .{ .calls = &.{} }, false);
    const got = (try store.ast_cache.get_copy(std.testing.io, arena, key)).?;
    try std.testing.expect(!got.complete);
}

test "repo_query: AstCache interns entry strings and copies every text field" {
    var store = Store.init(std.testing.allocator, "ac".*);
    defer store.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // The rows point into a work buffer that the scan reuses after the cache stores them.
    var work: [64]u8 = undefined;
    const line_text = "ymui.button(ymui.label)";
    @memcpy(work[0..line_text.len], line_text);
    const qualifier = "ymui";
    @memcpy(work[32..][0..qualifier.len], qualifier);
    const text = work[0..line_text.len];
    const rows = [_]@import("../syntax/universal.zig").RefRow{
        .{
            .path = "a.zig",
            .line = 1,
            .name = "button",
            .enclosing = "draw",
            .kind = .call,
            .text = text,
            .qualifier = work[32..][0..qualifier.len],
        },
        .{
            .path = "a.zig",
            .line = 1,
            .name = "label",
            .enclosing = "draw",
            .kind = .use,
            .text = text,
            .qualifier = work[32..][0..qualifier.len],
        },
    };
    const key = Store.AstCache.make_key(.refs, "a.zig", line_text);
    try store.ast_cache.put(std.testing.io, key, .{ .refs = &rows }, true);
    @memset(&work, 'x');

    const got = (try store.ast_cache.get_copy(std.testing.io, arena, key)).?;
    const refs = got.entry.refs;
    try std.testing.expectEqual(2, refs.len);
    try std.testing.expectEqualStrings("ymui", refs[0].qualifier);
    try std.testing.expectEqualStrings("ymui", refs[1].qualifier);
    try std.testing.expectEqualStrings(line_text, refs[1].text);
    try std.testing.expectEqualStrings("label", refs[1].name);
    // Each distinct string is stored once: "a.zig", "button", "label", "draw", the line, "ymui".
    const distinct_bytes = "a.zig".len + "button".len + "label".len + "draw".len +
        line_text.len + qualifier.len;
    try std.testing.expectEqual(distinct_bytes, got.slab.len);
    try std.testing.expect(refs[0].text.ptr == refs[1].text.ptr);
    const stats = store.ast_cache.stats(std.testing.io);
    try std.testing.expectEqual(1, stats.entries);
    try std.testing.expectEqual(distinct_bytes + 2 * @sizeOf(@TypeOf(rows[0])), stats.bytes);
}

test "repo_query: generated and grammar-less files give the same rows alone and in a batch" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fx = try TestFixture.init(arena);
    defer fx.deinit();
    const dir = fx.tmp.dir;
    try TestFixture.write_file(
        dir,
        "lib/a.ex",
        "defmodule A do\n  def run do\n    go()\n  end\nend\n",
    );
    try TestFixture.write_file(dir, "lib/b.go", "package b\n\nfunc Run() {}\n");
    try TestFixture.write_file(
        dir,
        "lib/c.go",
        "// Code generated by mock. DO NOT EDIT.\n\npackage b\n\nfunc Mock() {}\n",
    );
    for ([_][]const u8{ "*.ex", "*.go" }) |glob| {
        const query = try arena.print(
            "\"from\":\"symbols\",\"path\":\"lib\",\"glob\":\"{s}\"",
            .{glob},
        );
        const alone_args = try arena.print("{{{s}}}", .{query});
        const alone = try run_repo_query(&fx.scout, arena, alone_args, true);
        try std.testing.expect(!alone.failed);
        const single = try std.json.parseFromSliceLeaky(JsonValue, arena, alone.details_json, .{});
        try std.testing.expectEqual(2, single.object.get("rows").?.array.items.len);

        const batch = try run_repo_query(&fx.scout, arena, try arena.print(
            "{{\"queries\":[{{{s},\"agg\":{{\"n\":\"count\"}}}},{{{s},\"group\":\"path\"," ++
                "\"agg\":{{\"n\":\"count\"}}}},{{{s},\"select\":[\"name\"]}}]}}",
            .{ query, query, query },
        ), true);
        errdefer std.debug.print("{s}\n", .{batch.details_json});
        try std.testing.expect(!batch.failed);
        const parsed = try std.json.parseFromSliceLeaky(JsonValue, arena, batch.details_json, .{});
        const results = parsed.object.get("queries").?.array.items;
        const total = results[0].object.get("rows").?.array.items[0].object.get("n").?.integer;
        try std.testing.expectEqual(2, total);
        var grouped: i64 = 0;
        for (results[1].object.get("rows").?.array.items) |row| {
            grouped += row.object.get("n").?.integer;
        }
        try std.testing.expectEqual(2, grouped);
        try std.testing.expectEqual(2, results[2].object.get("rows").?.array.items.len);
    }
}

test "repo_query: a batch reads files up to the limit of the scoped budget" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fx = try TestFixture.init(arena);
    defer fx.deinit();
    var large: std.ArrayList(u8) = .empty;
    try large.appendSlice(arena, "pub fn target() void {}\nfn user() void {\n    target();\n}\n");
    while (large.items.len <= 300 * 1024) try large.appendSlice(arena, "// A line of text.\n");
    try TestFixture.write_file(fx.tmp.dir, "lib/large.zig", large.items);
    try TestFixture.write_file(fx.tmp.dir, "lib/small.zig", "fn other() void {}\n");
    const defs = "{\"from\":\"symbols\",\"path\":\"lib\",\"where\":{\"name\":\"target\"}}";
    const refs = "{\"from\":\"refs\",\"path\":\"lib\",\"where\":{\"name\":\"target\"}," ++
        "\"group\":\"path\",\"agg\":{\"n\":\"count\"}}";
    const calls = "{\"from\":\"calls\",\"path\":\"lib\",\"where\":{\"leaf\":\"target\"}}";
    // With a search library a worker of the batch, not its caller, reads the files.
    const library = std.testing.environ.getAlloc(arena, "YMIR_FFF_LIB") catch |err| switch (err) {
        error.EnvironmentVariableMissing => test_options.fake_fff,
        else => return err,
    };
    var searcher: Searcher = .init(std.testing.allocator, std.testing.io, fx.root_path);
    defer searcher.deinit();
    try searcher.configure(.{ .order = .fff, .rg = "", .fff = .{ .override = library } });
    const opts: repo_query.RunOptions = .{ .searcher = &searcher };
    // The limit with no budget is 256 KiB: the file is left out, and the result says so.
    const unfiltered = "{\"from\":\"symbols\",\"path\":\"lib\"}";
    const cut = try run_repo_query_with_options(&fx.scout, arena, unfiltered, true, opts);
    errdefer std.debug.print("{s}\n", .{cut.details_json});
    try std.testing.expect(std.mem.find(u8, cut.details_json, "\"files_unread\":1") != null);
    const guard = context_budget.WindowGuard.enter(1_048_576);
    defer guard.exit();
    const batch = try run_repo_query_with_options(
        &fx.scout,
        arena,
        "{\"queries\":[" ++ defs ++ "," ++ refs ++ "," ++ calls ++ "]}",
        true,
        opts,
    );
    errdefer std.debug.print("{s}\n", .{batch.details_json});
    try std.testing.expect(!batch.failed);
    const parsed = try std.json.parseFromSliceLeaky(JsonValue, arena, batch.details_json, .{});
    for ([_][]const u8{ defs, refs, calls }, 0..) |query, index| {
        const alone = try run_repo_query_with_options(&fx.scout, arena, query, true, opts);
        errdefer std.debug.print("{s}\n", .{alone.details_json});
        const single = try std.json.parseFromSliceLeaky(JsonValue, arena, alone.details_json, .{});
        try std.testing.expectEqual(1, single.object.get("rows").?.array.items.len);
        const got = parsed.object.get("queries").?.array.items[index];
        try std.testing.expectEqual(1, got.object.get("rows").?.array.items.len);
    }
}

test "repo_query: a warm batch reads files without rows in batches up to its total bound" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fx = try TestFixture.init(arena);
    defer fx.deinit();
    const module = "defmodule A do\n  def run do\n    go()\n  end\nend\n";
    try TestFixture.write_file(fx.tmp.dir, "lib/a.ex", module);
    try TestFixture.write_file(fx.tmp.dir, "lib/b.ex", module);
    try TestFixture.write_file(fx.tmp.dir, "lib/c.go", "package c\n\nfunc Run() {}\n");
    const query = "\"from\":\"symbols\",\"path\":\"lib\"";
    const batch = "{\"queries\":[{" ++ query ++ ",\"select\":[\"name\"]},{" ++ query ++
        ",\"select\":[\"path\"]},{" ++ query ++ ",\"select\":[\"line\"]}]}";
    const warm = try run_repo_query(&fx.scout, arena, batch, true);
    try std.testing.expect(!warm.failed);
    try std.testing.expect(std.mem.find(u8, warm.details_json, "\"files_unread\"") == null);

    // The stamps of the first batch let the next one start with no file read. A bound with room
    // for one of the two files that the pre-scan has no rows of gives two batches of one file.
    fx.scout.bounds.source_bytes_max = module.len + module.len / 2;
    const batched = try run_repo_query(&fx.scout, arena, batch, true);
    try std.testing.expect(!batched.failed);
    const one_pass = try std.json.parseFromSliceLeaky(JsonValue, arena, warm.details_json, .{});
    const in_batches =
        try std.json.parseFromSliceLeaky(JsonValue, arena, batched.details_json, .{});
    for (
        one_pass.object.get("queries").?.array.items,
        in_batches.object.get("queries").?.array.items,
    ) |expected, actual| {
        try std.testing.expectEqualStrings(
            try result_facts(arena, try arena.print("{f}", .{std.json.fmt(expected, .{})})),
            try result_facts(arena, try arena.print("{f}", .{std.json.fmt(actual, .{})})),
        );
    }

    // No batch has room for one of these two files: the result names both.
    fx.scout.bounds.source_bytes_max = module.len - 1;
    const bounded = try run_repo_query(&fx.scout, arena, batch, true);
    errdefer std.debug.print("{s}\n", .{bounded.details_json});
    try std.testing.expect(!bounded.failed);
    const parsed = try std.json.parseFromSliceLeaky(JsonValue, arena, bounded.details_json, .{});
    const results = parsed.object.get("queries").?.array.items;
    try std.testing.expectEqual(3, results.len);
    for (results) |result| {
        try std.testing.expectEqual(1, result.object.get("rows").?.array.items.len);
        const unread = result.object.get("files_unread") orelse return error.UnreadNotReported;
        try std.testing.expectEqual(2, unread.integer);
    }
}

test "repo_query: files whose stored rows went away stay within the bound of one batch" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fx = try TestFixture.init(arena);
    defer fx.deinit();
    const module = "fn run() void {\n    go();\n}\n";
    const paths = [_][]const u8{ "lib/a.zig", "lib/b.zig", "lib/c.zig" };
    var listed: [paths.len]Source = undefined;
    for (paths, &listed) |path, *source| {
        try TestFixture.write_file(fx.tmp.dir, path, module);
        source.* = .{
            .path = path,
            .kind = .file,
            .language = null,
            .root = "lib",
            .alone = false,
            .source_limit = true,
        };
    }
    const warm = try run_repo_query(&fx.scout, arena,
        \\{"from":"calls","path":"lib"}
    , true);
    try std.testing.expect(!warm.failed);

    fx.scout.bounds.source_bytes_max = module.len + module.len / 2;
    const filter: repo_query.ScanPlanFilter = .{
        .entity = .calls,
        .glob_pat = "",
        .lang_filter = "",
        .prefilter = .{},
        .compiled_ast = &.empty,
        .compile_failed = &.empty,
    };
    var late: repo_query.LateFiles = .init(fx.scout.bounds);
    defer late.deinit();
    var prefetch: repo_query.ScanPrefetch = .init(1);
    defer prefetch.deinit();
    _ = try late.open(&fx.scout, arena, &listed, 0, filter, false, &prefetch);
    // The stored rows of the other files let the batch leave them out.
    try std.testing.expectEqual(paths.len, late.end);
    fx.scout.store = null;
    for (0..paths.len) |index| {
        const source = try late.open(&fx.scout, arena, &listed, index, filter, false, &prefetch);
        try std.testing.expectEqualStrings(module, source.data);
        var held: usize = 0;
        for (late.sources[late.first..late.end]) |other| held += other.data.len;
        try std.testing.expect(held <= fx.scout.bounds.source_bytes_max);
    }
}

test "repo_query: a file that refuses the read is named, and the rest is complete" {
    if (!std.Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fx = try TestFixture.init(arena);
    defer fx.deinit();
    const io = std.testing.io;
    try TestFixture.write_file(fx.tmp.dir, "lib/a.zig", "fn run() void {}\n");
    try TestFixture.write_file(fx.tmp.dir, "lib/closed.zig", "fn run() void {}\n");
    try fx.tmp.dir.setFilePermissions(io, "lib/closed.zig", .fromMode(0), .{});
    // skip: a privileged process reads the file in spite of its mode.
    if (fx.tmp.dir.readFileAlloc(io, "lib/closed.zig", arena, .unlimited)) |_|
        return error.SkipZigTest
    else |_| {}
    const default = fx.scout.bounds.source_bytes_max;
    // The walk reads the files, or its bound is full and a batch reads them.
    for ([_]u32{ default, 20 }) |bound| {
        fx.scout.bounds.source_bytes_max = bound;
        for ([_][]const u8{
            \\{"from":"symbols","path":"lib"}
            ,
            \\{"from":"symbols","path":"lib","contains":"run"}
            ,
        }) |text| {
            const got = try run_repo_query(&fx.scout, arena, text, true);
            errdefer std.debug.print("{d} {s}\n{s}\n", .{ bound, text, got.details_json });
            try std.testing.expect(!got.failed);
            const facts = try std.json.parseFromSliceLeaky(JsonValue, arena, got.details_json, .{});
            try std.testing.expectEqual(1, facts.object.get("rows").?.array.items.len);
            if (facts.object.get("partial")) |partial| try std.testing.expect(!partial.bool);
            try std.testing.expect(std.mem.find(u8, got.details_json, "lib/closed.zig") != null);
            try std.testing.expect(std.mem.find(u8, got.text, "lib/closed.zig") != null);
        }
    }
}

/// The rows, totals and partial state of one query, as JSON.
fn result_facts(arena: Allocator, details_json: []const u8) ![]const u8 {
    const parsed = try std.json.parseFromSliceLeaky(JsonValue, arena, details_json, .{});
    var out: std.Io.Writer.Allocating = .init(arena);
    for ([_][]const u8{ "rows", "total", "totals", "partial", "files_unread" }) |key| {
        const cell = parsed.object.get(key) orelse continue;
        try out.writer.print("{s}={f}\n", .{ key, std.json.fmt(cell, .{}) });
    }
    return out.written();
}

test "repo_query: a scan in small batches gives the rows of one pass" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fx = try TestFixture.init(arena);
    defer fx.deinit();
    const MODULES = 24;
    var bytes: u32 = 0;
    var largest: u32 = 0;
    for (0..MODULES) |index| {
        const forms = [_]struct { ext: []const u8, text: []const u8 }{
            .{ .ext = "zig", .text = "const other = @import(\"m{d}.zig\");\n" ++
                "/// Doc.\npub fn run() void {{\n    other.draw(\"text\"); // note\n}}\n" },
            .{ .ext = "ex", .text = "defmodule M{d} do\n  def run do\n    go()\n  end\nend\n" },
            .{ .ext = "md", .text = "# Part {d}\n\nSee [a](b.md).\n\n```zig\nrun();\n```\n" },
            .{ .ext = "json", .text = "{{\"key{d}\": {{\"port\": 80}}}}\n" },
        };
        switch (index % forms.len) {
            inline 0...forms.len - 1 => |kind| {
                const text = try arena.print(forms[kind].text, .{index});
                const path = try arena.print("lib/m{d}.{s}", .{ index, forms[kind].ext });
                try TestFixture.write_file(fx.tmp.dir, path, text);
                bytes += @intCast(text.len);
                largest = @max(largest, @as(u32, @intCast(text.len)));
            },
            else => unreachable,
        }
    }
    try std.testing.expect(bytes > 4 * largest);
    const queries = [_][]const u8{
        \\{"from":"symbols","path":"lib","limit":100}
        ,
        \\{"from":"symbols","path":"lib","where":{"name":"run"},"limit":100}
        ,
        \\{"from":"symbols","path":"lib","contains":"other","limit":100}
        ,
        \\{"from":"calls","path":"lib","limit":100}
        ,
        \\{"from":"calls","path":"lib","where":{"leaf":"draw"},"group":"leaf","agg":{"n":"count"}}
        ,
        \\{"from":"calls","path":"lib","where":{"test_block":false},"group":["path","leaf"],
        \\"agg":{"n":"count"},"order":"-n","limit":100}
        ,
        \\{"from":"refs","path":"lib","where":{"name":"other"},"limit":100}
        ,
        \\{"from":"imports","path":"lib","limit":100}
        ,
        \\{"from":"strings","path":"lib","limit":100}
        ,
        \\{"from":"comments","path":"lib","limit":100}
        ,
        \\{"from":"headings","path":"lib","limit":100}
        ,
        \\{"from":"code_blocks","path":"lib","limit":100}
        ,
        \\{"from":"links","path":"lib","limit":100}
        ,
        \\{"from":"pairs","path":"lib","limit":100}
        ,
        \\{"from":"ast","path":"lib","match":"(function_declaration) @fn","limit":100}
        ,
        \\{"from":"files","path":"lib","contains":"run","limit":100}
        ,
    };
    const default: u32 = fx.scout.bounds.source_bytes_max;
    for (queries) |query| {
        errdefer std.debug.print("query: {s}\n", .{query});
        // Without a store no scan finds the rows of an earlier one.
        fx.scout.store = null;
        fx.scout.bounds.source_bytes_max = default;
        const whole = try run_repo_query(&fx.scout, arena, query, true);
        try std.testing.expect(!whole.failed);
        const expected = try result_facts(arena, whole.details_json);
        try std.testing.expect(std.mem.find(u8, expected, "\"path\"") != null or
            std.mem.find(u8, expected, "\"n\"") != null);
        try std.testing.expect(std.mem.find(u8, expected, "files_unread") == null);

        fx.scout.bounds.source_bytes_max = largest + 1;
        for ([_]?u32{ null, 1 }) |workers| {
            const batched = try run_repo_query_with_options(&fx.scout, arena, query, true, .{
                .scan_workers = workers,
            });
            try std.testing.expect(!batched.failed);
            const actual = try result_facts(arena, batched.details_json);
            try std.testing.expectEqualStrings(expected, actual);
        }
    }
}

test "repo_query: a second scan reads no file again, and the total bound names the rest" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fx = try TestFixture.init(arena);
    defer fx.deinit();
    const query =
        \\{"from":"calls","path":"src","group":"leaf","agg":{"n":"count"},"order":"leaf"}
    ;
    const first = try run_repo_query(&fx.scout, arena, query, true);
    try std.testing.expect(!first.failed);
    const expected = try result_facts(arena, first.details_json);
    try std.testing.expect(std.mem.find(u8, expected, "listen") != null);

    // With this bound a scan can read no file: the rows come from the first one.
    fx.scout.bounds.source_bytes_max = 1;
    const again = try run_repo_query(&fx.scout, arena, query, true);
    try std.testing.expectEqualStrings(expected, try result_facts(arena, again.details_json));

    fx.scout.store = null;
    const cut = try run_repo_query(&fx.scout, arena, query, true);
    const parsed = try std.json.parseFromSliceLeaky(JsonValue, arena, cut.details_json, .{});
    try std.testing.expect(parsed.object.get("partial").?.bool);
    const unread = parsed.object.get("files_unread") orelse return error.UnreadNotReported;
    try std.testing.expectEqual(2, unread.integer);

    // A scan that stops at its parse bound counts the files of its scope that are left.
    fx.scout.bounds.source_bytes_max = 1 << 20;
    const narrow =
        \\{"from":"calls","path":".","glob":"src/*.zig"}
    ;
    fx.scout.bounds.parses_max = 1;
    const stopped = try run_repo_query(&fx.scout, arena, narrow, true);
    const facts = try std.json.parseFromSliceLeaky(JsonValue, arena, stopped.details_json, .{});
    try std.testing.expectEqualStrings("parses_max", facts.object.get("partial_reason").?.string);
    const left = facts.object.get("files_unread") orelse return error.UnreadNotReported;
    try std.testing.expectEqual(1, left.integer);
}

test "repo_query: a grouped scan that the parse bound stops keeps the groups it has" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fx = try TestFixture.init(arena);
    defer fx.deinit();
    for ([_][]const u8{ "many/a.zig", "many/b.zig", "many/c.zig" }) |path| {
        try TestFixture.write_file(fx.tmp.dir, path, "pub fn run() void {\n    go();\n}\n");
    }
    fx.scout.bounds.parses_max = 1;
    const cut = try run_repo_query(&fx.scout, arena,
        \\{"from":"calls","path":"many","group":"leaf","agg":{"n":"count"}}
    , true);
    errdefer std.debug.print("{s}\n", .{cut.details_json});
    try std.testing.expect(!cut.failed);
    const parsed = try std.json.parseFromSliceLeaky(JsonValue, arena, cut.details_json, .{});
    const result = parsed.object;
    const reason = result.get("partial_reason") orelse return error.ReasonNotReported;
    try std.testing.expectEqualStrings("parses_max", reason.string);
    const unread = result.get("files_unread") orelse return error.UnreadNotReported;
    try std.testing.expectEqual(2, unread.integer);
    const rows = (result.get("rows") orelse return error.RowsNotReported).array.items;
    try std.testing.expectEqual(1, rows.len);
    try std.testing.expectEqual(1, rows[0].object.get("n").?.integer);
}

/// The tree of a fixture where `GONE` has its size in the walk and cannot be read after it.
const VanishingTree = struct {
    disk: tree_module.Tree,

    const GONE = "lib/b.zig";
    const VTABLE: tree_module.Tree.VTable = .{ .kind = kind, .list = list, .read = read };

    fn kind(context: *anyopaque, path: []const u8) ?tree_module.Kind {
        const vanishing: *VanishingTree = @ptrCast(@alignCast(context));
        return vanishing.disk.kind(path);
    }

    fn list(
        context: *anyopaque,
        arena: Allocator,
        path: []const u8,
        entries_max: u32,
    ) Allocator.Error!tree_module.Listing {
        const vanishing: *VanishingTree = @ptrCast(@alignCast(context));
        return vanishing.disk.list(arena, path, entries_max);
    }

    fn read(
        context: *anyopaque,
        arena: Allocator,
        path: []const u8,
        bytes_max: u32,
    ) Allocator.Error!tree_module.Read {
        const vanishing: *VanishingTree = @ptrCast(@alignCast(context));
        const got = try vanishing.disk.read(arena, path, bytes_max);
        if (got.too_big or !std.mem.eql(u8, path, GONE)) return got;
        return .{ .missing = true };
    }
};

test "repo_query: a file that is gone at the read of its batch makes the result partial" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fx = try TestFixture.init(arena);
    defer fx.deinit();
    const text = "pub fn run() void {\n    go();\n}\n";
    try TestFixture.write_file(fx.tmp.dir, "lib/a.zig", text);
    try TestFixture.write_file(fx.tmp.dir, VanishingTree.GONE, text);
    var vanishing: VanishingTree = .{ .disk = fx.scout.tree };
    fx.scout.tree.context = &vanishing;
    fx.scout.tree.vtable = &VanishingTree.VTABLE;
    // The walk has room for the first file only: a batch of the scan reads the second one.
    fx.scout.bounds.source_bytes_max = text.len + text.len / 2;
    const cut = try run_repo_query(&fx.scout, arena,
        \\{"from":"calls","path":"lib"}
    , true);
    errdefer std.debug.print("{s}\n", .{cut.details_json});
    try std.testing.expect(!cut.failed);
    const parsed = try std.json.parseFromSliceLeaky(JsonValue, arena, cut.details_json, .{});
    const reason = parsed.object.get("partial_reason") orelse return error.ReasonNotReported;
    try std.testing.expectEqualStrings("walk", reason.string);
    try std.testing.expectEqual(1, parsed.object.get("rows").?.array.items.len);
}

test "repo_query: the text of a def selects an exported TypeScript constant" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fx = try TestFixture.init(arena);
    defer fx.deinit();
    try TestFixture.write_file(
        fx.tmp.dir,
        "web/a.ts",
        "export const run = wrap(1);\nconst own = wrap(2);\n",
    );
    const found = try run_repo_query(
        &fx.scout,
        arena,
        \\{"from":"symbols","path":"web","select":["name"],
        \\"where":{"text":{"match":"^\\s*(pub|export)\\b"}}}
    ,
        true,
    );
    errdefer std.debug.print("{s}\n", .{found.details_json});
    try std.testing.expect(!found.failed);
    const parsed = try std.json.parseFromSliceLeaky(JsonValue, arena, found.details_json, .{});
    const rows = parsed.object.get("rows").?.array.items;
    try std.testing.expectEqual(1, rows.len);
    try std.testing.expectEqualStrings("run", rows[0].object.get("name").?.string);
}

test "repo_query: agg supports count_if (including negated methods and unquoted enum) and first" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fx = try TestFixture.init(arena);
    defer fx.deinit();

    try TestFixture.write_file(fx.tmp.dir, "ui/ymui/titan/button.zig", "pub fn draw() void { div(); }\n");
    try TestFixture.write_file(fx.tmp.dir, "ui/app/view.zig", "pub fn render() void { div(); label(); }\n");
    try TestFixture.write_file(fx.tmp.dir, "ui/gui/main.zig", "pub fn main() void { div(); }\n");

    const req =
        \\{"from":"calls","path":"ui","glob":"*.zig","where":{"test_block":false},"group":"leaf",
        \\"agg":{"calls":"count","ext":"count_if(!path:starts_with('ui/ymui/titan/'))",
        \\"intl":"count_if(path:starts_with('ui/ymui/titan/'))","is_div":"count_if(leaf==div)",
        \\"sample_path":"first(path)"},"order":"-calls"}
    ;
    const r = try run_repo_query(&fx.scout, arena, req, true);
    try std.testing.expect(!r.failed);
    const parsed = try std.json.parseFromSliceLeaky(JsonValue, arena, r.details_json, .{});
    const rows = parsed.object.get("rows").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), rows.len);
    try std.testing.expectEqualStrings("div", rows[0].object.get("leaf").?.string);
    try std.testing.expectEqual(@as(i64, 3), rows[0].object.get("calls").?.integer);
    try std.testing.expectEqual(@as(i64, 2), rows[0].object.get("ext").?.integer);
    try std.testing.expectEqual(@as(i64, 1), rows[0].object.get("intl").?.integer);
    try std.testing.expectEqual(@as(i64, 3), rows[0].object.get("is_div").?.integer);
    try std.testing.expect(rows[0].object.get("sample_path").?.string.len > 0);
}

test "repo_query: parse_count_if_expr rejects compound expressions with embedded quotes" {
    const parse = repo_query.parse_count_if_expr;
    try std.testing.expect(parse("kind=='function'") != null);
    try std.testing.expect(parse("path:starts_with('ui/')") != null);
    try std.testing.expect(parse("kind=='function' or kind=='method'") == null);
    try std.testing.expect(parse("kind==\"function\" and kind!=\"test\"") == null);
    try std.testing.expect(parse("path:starts_with('a') or path:starts_with('b')") == null);
    try std.testing.expect(parse("not_prefix(path, 'ui/ymui/')") != null);
    try std.testing.expect(parse("prefix(path, 'ui/')") != null);
    try std.testing.expect(parse("not_contains(path, 'test')") != null);
}
test "repo_query: count_if infix text tests, falsy \"\" and 0, and no == nil" {
    const parse = repo_query.parse_count_if_expr;
    const infix = parse("path not_prefix 'server'").?;
    try std.testing.expectEqualStrings("path", infix.field);
    try std.testing.expectEqualStrings("server", infix.pred.not_starts_with);
    try std.testing.expectEqualStrings("x", parse("name suffix 'x'").?.pred.ends_with);
    try std.testing.expectEqualStrings("y", parse("!text contains \"y\"").?.pred.not_contains);
    try std.testing.expect(parse("path bogus 'x'") == null);
    try std.testing.expect(parse("path == nil") == null);
    try std.testing.expect(parse("path ~= null") == null);

    const falsy = parse("!enclosing").?.pred;
    const eval = repo_query.eval_count_if_cell;
    try std.testing.expect(eval(.{ .string = "" }, falsy));
    try std.testing.expect(eval(.{ .int = 0 }, falsy));
    try std.testing.expect(eval(.null, falsy));
    try std.testing.expect(!eval(.{ .string = "run" }, falsy));
    try std.testing.expect(!eval(.{ .int = 3 }, falsy));
}
test "repo_query: test_block selects by the syntax tree and notes where no file has a test form" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fx = try TestFixture.init(arena);
    defer fx.deinit();
    const zig_source = "pub fn run() void {}\ntest \"run\" {\n    run();\n}\n" ++
        "fn a() void {\n    run();\n}\n";
    try TestFixture.write_file(fx.tmp.dir, "mix/tests/run.zig", zig_source);
    try TestFixture.write_file(fx.tmp.dir, "mix/run_test.go", "package m\n\nfunc A() { run() }\n");

    const inside = try run_repo_query(
        &fx.scout,
        arena,
        \\{"from":"calls","path":"mix","where":{"test_block":true},"select":["path","line"]}
    ,
        true,
    );
    errdefer std.debug.print("inside: {s}\n", .{inside.text});
    try std.testing.expect(!inside.failed);
    const parsed = try std.json.parseFromSliceLeaky(JsonValue, arena, inside.details_json, .{});
    const rows = parsed.object.get("rows").?.array.items;
    try std.testing.expectEqual(1, rows.len);
    try std.testing.expectEqual(3, rows[0].object.get("line").?.integer);
    const note = "test_block is false for each Go row, also in a test file";
    try std.testing.expect(std.mem.find(u8, inside.text, note) != null);

    const only_go = try run_repo_query(
        &fx.scout,
        arena,
        \\{"from":"calls","path":"mix","glob":"*.go","where":{"test_block":false}}
    ,
        true,
    );
    errdefer std.debug.print("only_go: {s}\n", .{only_go.text});
    try std.testing.expect(!only_go.failed);
    const go = try std.json.parseFromSliceLeaky(JsonValue, arena, only_go.details_json, .{});
    try std.testing.expectEqual(1, go.object.get("rows").?.array.items.len);
    try std.testing.expect(std.mem.find(u8, only_go.text, note) != null);

    const removed = try run_repo_query(
        &fx.scout,
        arena,
        \\{"from":"calls","path":"mix","where":{"in_test":false}}
    ,
        true,
    );
    errdefer std.debug.print("removed: {s}\n", .{removed.text});
    try std.testing.expect(removed.failed);
    const next = "in_test is not a column. Test files: glob=";
    try std.testing.expect(std.mem.find(u8, removed.text, next) != null);
}
test "repo_query: streaming distinct count on refs where kind!=definition matches totals" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fx = try TestFixture.init(arena);
    defer fx.deinit();

    try TestFixture.write_file(fx.tmp.dir, "pkg/a.zig", "pub fn used_cb() void {}\npub fn dead_fn() void {}\n");
    try TestFixture.write_file(fx.tmp.dir, "pkg/b.zig", "const cb = used_cb;\npub fn main() void { cb(); }\n");

    const req =
        \\{"from":"refs","path":"pkg","glob":"*.zig","where":{"kind":{"ne":"definition"}},"group":"name","agg":{"_n":"count"}}
    ;
    const r = try run_repo_query(&fx.scout, arena, req, true);
    try std.testing.expect(!r.failed);
    const parsed = try std.json.parseFromSliceLeaky(JsonValue, arena, r.details_json, .{});
    const rows = parsed.object.get("rows").?.array.items;
    var saw_used_cb = false;
    var saw_dead_fn = false;
    for (rows) |row| {
        const nm = row.object.get("name").?.string;
        if (std.mem.eql(u8, nm, "used_cb")) saw_used_cb = true;
        if (std.mem.eql(u8, nm, "dead_fn")) saw_dead_fn = true;
    }
    try std.testing.expect(saw_used_cb);
    try std.testing.expect(!saw_dead_fn);
    const totals = parsed.object.get("totals").?.object;
    try std.testing.expect(totals.get("rows").?.integer >= 1);
    try std.testing.expect(totals.get("files").?.integer >= 1);
}

test "repo_query: CompiledWhere one_of and not_in string sets handle non-empty and empty arrays with streaming agg" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fx = try TestFixture.init(arena);
    defer fx.deinit();

    try TestFixture.write_file(
        fx.tmp.dir,
        "pkg/app.zig",
        "pub fn run() void { hot(); hot(); warm(); other(); }\n",
    );

    const r_in = try run_repo_query(
        &fx.scout,
        arena,
        \\{"from":"calls","path":"pkg","where":{"leaf":{"one_of":["hot","warm"]}},"group":"leaf","agg":{"c":"count"},"order":"-c"}
    ,
        true,
    );
    try std.testing.expect(!r_in.failed);
    const p_in = try std.json.parseFromSliceLeaky(JsonValue, arena, r_in.details_json, .{});
    const rows_in = p_in.object.get("rows").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), rows_in.len);
    try std.testing.expectEqualStrings("hot", rows_in[0].object.get("leaf").?.string);
    try std.testing.expectEqual(@as(i64, 2), rows_in[0].object.get("c").?.integer);

    const r_not = try run_repo_query(
        &fx.scout,
        arena,
        \\{"from":"calls","path":"pkg","where":{"leaf":{"not_in":["hot","warm"]}},"group":"leaf","agg":{"c":"count"}}
    ,
        true,
    );
    try std.testing.expect(!r_not.failed);
    const p_not = try std.json.parseFromSliceLeaky(JsonValue, arena, r_not.details_json, .{});
    const rows_not = p_not.object.get("rows").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), rows_not.len);
    try std.testing.expectEqualStrings("other", rows_not[0].object.get("leaf").?.string);

    const r_empty_in = try run_repo_query(
        &fx.scout,
        arena,
        \\{"from":"calls","path":"pkg","where":{"leaf":{"one_of":[]}},"agg":{"c":"count"}}
    ,
        true,
    );
    try std.testing.expect(!r_empty_in.failed);
    const p_ei = try std.json.parseFromSliceLeaky(JsonValue, arena, r_empty_in.details_json, .{});
    try std.testing.expectEqual(@as(i64, 0), p_ei.object.get("rows").?.array.items[0].object.get("c").?.integer);

    const r_empty_not = try run_repo_query(
        &fx.scout,
        arena,
        \\{"from":"calls","path":"pkg","where":{"leaf":{"not_in":[]}},"agg":{"c":"count"}}
    ,
        true,
    );
    try std.testing.expect(!r_empty_not.failed);
    const p_en = try std.json.parseFromSliceLeaky(JsonValue, arena, r_empty_not.details_json, .{});
    try std.testing.expectEqual(@as(i64, 4), p_en.object.get("rows").?.array.items[0].object.get("c").?.integer);
}

test "repo_query: files dir column and numeric count_if comparisons" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fx = try TestFixture.init(arena);
    defer fx.deinit();

    try TestFixture.write_file(fx.tmp.dir, "root.zig", "pub fn r() void {}\n");
    try TestFixture.write_file(fx.tmp.dir, "pkg/a.zig", "pub fn a() void {}\n// 2\n// 3\n// 4\n// 5\n");
    try TestFixture.write_file(fx.tmp.dir, "pkg/b.zig", "pub fn b() void {}\n");
    try TestFixture.write_file(fx.tmp.dir, "pkg/sub/c.zig", "pub fn c() void {}\n// 2\n// 3\n");
    const r = try run_repo_query(
        &fx.scout,
        arena,
        \\{"from":"files","path":"pkg","group":"dir","agg":{"files":"count","big":"count_if(lines >= 3)","total_lines":"sum(lines)"},"order":"-total_lines"}
    ,
        true,
    );
    try std.testing.expect(!r.failed);
    const parsed = try std.json.parseFromSliceLeaky(JsonValue, arena, r.details_json, .{});
    const rows = parsed.object.get("rows").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), rows.len);
    try std.testing.expectEqualStrings("pkg", rows[0].object.get("dir").?.string);
    try std.testing.expectEqual(@as(i64, 2), rows[0].object.get("files").?.integer);
    try std.testing.expectEqual(@as(i64, 1), rows[0].object.get("big").?.integer);
    try std.testing.expectEqual(@as(i64, 6), rows[0].object.get("total_lines").?.integer);

    const r_root = try run_repo_query(
        &fx.scout,
        arena,
        \\{"from":"files","where":{"dir":""},"select":["path","dir","name"]}
    ,
        true,
    );
    try std.testing.expect(!r_root.failed);
    const pr = try std.json.parseFromSliceLeaky(JsonValue, arena, r_root.details_json, .{});
    const rrows = pr.object.get("rows").?.array.items;
    var found_root = false;
    for (rrows) |rw| {
        try std.testing.expectEqualStrings("", rw.object.get("dir").?.string);
        if (std.mem.eql(u8, rw.object.get("name").?.string, "root.zig")) found_root = true;
    }
    try std.testing.expect(found_root);
}

test "repo_query collect, collect_distinct, and where.any with agg" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const fx = try TestFixture.init(a);
    defer fx.deinit();

    try TestFixture.write_file(fx.tmp.dir, "pkg/a.zig", "pub fn foo() void {}\n");
    try TestFixture.write_file(fx.tmp.dir, "pkg/b.zig", "pub fn bar() void {}\n");
    try TestFixture.write_file(fx.tmp.dir, "pkg/sub/c.zig", "pub fn baz() void {}\n");
    try TestFixture.write_file(fx.tmp.dir, "other/d.zig", "pub fn qux() void {}\n");

    const r = try run_repo_query(
        &fx.scout,
        a,
        \\{"from":"files","where":{"any":[{"dir":"pkg"},{"dir":"pkg/sub"}]},"group":"dir","agg":{"n":"count","names":"collect_distinct(name)","exts":"collect(ext)"},"order":"dir"}
    ,
        true,
    );
    try std.testing.expect(!r.failed);
    const parsed = try std.json.parseFromSliceLeaky(JsonValue, a, r.details_json, .{});
    const rows = parsed.object.get("rows").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), rows.len);
    try std.testing.expectEqualStrings("pkg", rows[0].object.get("dir").?.string);
    try std.testing.expectEqual(@as(i64, 2), rows[0].object.get("n").?.integer);
    const names0 = rows[0].object.get("names").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), names0.len);
    const exts0 = rows[0].object.get("exts").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), exts0.len);
    try std.testing.expectEqualStrings("zig", exts0[0].string);
    try std.testing.expectEqualStrings("pkg/sub", rows[1].object.get("dir").?.string);
}

test "repo_query match and not_match regex operators in where" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const fx = try TestFixture.init(a);
    defer fx.deinit();

    try TestFixture.write_file(fx.tmp.dir, "ui/app/a.zig",
        \\const titan = @import("titan");
        \\const std = @import("std");
        \\pub fn f() void {
        \\    titan.div();
        \\    std.debug.print("", .{});
        \\}
    );

    const r = try run_repo_query(
        &fx.scout,
        a,
        \\{"from":"calls","path":"ui","where":{"test_block":false,
        \\"resolved_callee":{"match":"^(titan|ymui)\\."}},"group":"resolved_callee",
        \\"agg":{"n":"count"}}
    ,
        true,
    );
    try std.testing.expect(!r.failed);
    const parsed = try std.json.parseFromSliceLeaky(JsonValue, a, r.details_json, .{});
    const rows = parsed.object.get("rows").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), rows.len);
    try std.testing.expectEqualStrings("titan.div", rows[0].object.get("resolved_callee").?.string);
}

test "repo_query enclosing_type on calls and refs with where, agg, and select" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const fx = try TestFixture.init(a);
    defer fx.deinit();

    try TestFixture.write_file(fx.tmp.dir, "src/panel.zig",
        \\const Panel = struct {
        \\    pub fn paint(self: *Panel) void {
        \\        draw(self);
        \\        draw(self);
        \\    }
        \\};
        \\pub fn free_fn() void {
        \\    draw(null);
        \\}
        \\
    );

    const r_where = try run_repo_query(
        &fx.scout,
        a,
        \\{"from":"calls","where":{"enclosing_type":"Panel"},
        \\"select":["enclosing","enclosing_type","callee"]}
    ,
        true,
    );
    try std.testing.expect(!r_where.failed);
    const pw = try std.json.parseFromSliceLeaky(JsonValue, a, r_where.details_json, .{});
    const wrows = pw.object.get("rows").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), wrows.len);
    try std.testing.expectEqualStrings("paint", wrows[0].object.get("enclosing").?.string);
    try std.testing.expectEqualStrings("Panel", wrows[0].object.get("enclosing_type").?.string);

    const r_agg = try run_repo_query(
        &fx.scout,
        a,
        \\{"from":"calls","path":"src/panel.zig",
        \\"group":"enclosing_type","agg":{"n":"count"},"order":"-n"}
    ,
        true,
    );
    try std.testing.expect(!r_agg.failed);
    const pa = try std.json.parseFromSliceLeaky(JsonValue, a, r_agg.details_json, .{});
    const arows = pa.object.get("rows").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), arows.len);
    try std.testing.expectEqualStrings("Panel", arows[0].object.get("enclosing_type").?.string);
    try std.testing.expectEqual(@as(i64, 2), arows[0].object.get("n").?.integer);

    const r_refs = try run_repo_query(
        &fx.scout,
        a,
        \\{"from":"refs","where":{"name":"draw","enclosing_type":"Panel"},
        \\"select":["name","enclosing","enclosing_type"]}
    ,
        true,
    );
    try std.testing.expect(!r_refs.failed);
    const pr = try std.json.parseFromSliceLeaky(JsonValue, a, r_refs.details_json, .{});
    const rrows = pr.object.get("rows").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), rrows.len);
    try std.testing.expectEqualStrings("Panel", rrows[0].object.get("enclosing_type").?.string);
}

test "repo_query D25 name prefilter scans files above 256 KiB default file_bytes_max" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const fx = try TestFixture.init(a);
    defer fx.deinit();

    var big: std.ArrayList(u8) = .empty;
    const line = "// padding comment line for large source file test\n";
    while (big.items.len < 270 * 1024) {
        try big.appendSlice(a, line);
    }
    try big.appendSlice(a, "pub fn needle_in_big_file() void {}\n");
    try TestFixture.write_file(fx.tmp.dir, "src/big.zig", big.items);

    const r = try run_repo_query(
        &fx.scout,
        a,
        \\{"from":"symbols","where":{"name":"needle_in_big_file"}}
    ,
        true,
    );
    try std.testing.expect(!r.failed);
    const parsed = try std.json.parseFromSliceLeaky(JsonValue, a, r.details_json, .{});
    const rows = parsed.object.get("rows").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), rows.len);
    try std.testing.expectEqualStrings("needle_in_big_file", rows[0].object.get("name").?.string);
}

test "repo_query D17 bash imports surfaces explicit note instead of silent 0 rows" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const fx = try TestFixture.init(a);
    defer fx.deinit();

    try TestFixture.write_file(fx.tmp.dir, "scripts/run.sh", "source ./env.sh\necho ok\n");

    const r = try run_repo_query(
        &fx.scout,
        a,
        \\{"from":"imports","path":"scripts"}
    ,
        true,
    );
    try std.testing.expect(!r.failed);
    try std.testing.expect(std.mem.find(u8, r.text, "no import extraction for grammar") != null);
}
test "repo_query: CodeIr zone pruning and pure count match off mode" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const fx = try TestFixture.init(a);
    defer fx.deinit();
    try TestFixture.write_file(fx.tmp.dir, "z/only_fn.zig", "pub fn alpha() void { beta(); }\n");
    try TestFixture.write_file(fx.tmp.dir, "z/only_struct.zig",
        \\pub const Box = struct { x: u32 };
        \\test "box" {
        \\    _ = Box{ .x = 1 };
        \\}
        \\
    );

    const queries = [_][]const u8{
        \\{"from":"symbols","path":"z","where":{"kind":"struct"}}
        ,
        \\{"from":"symbols","path":"z","where":{"kind":{"eq":"function"}}}
        ,
        \\{"from":"symbols","path":"z","where":{"kind":{"one_of":["struct","enum"]}}}
        ,
        \\{"from":"symbols","path":"z","where":{"test_block":true}}
        ,
        \\{"from":"symbols","path":"z","where":{"line":{"between":[2,4]}}}
        ,
        \\{"from":"calls","path":"z","agg":{"n":"count"}}
        ,
        \\{"from":"symbols","path":"z","agg":{"n":"count"}}
        ,
        \\{"from":"imports","path":"z","agg":{"n":"count"}}
    };
    for (queries) |q| {
        fx.scout.store.?.ast_cache.code_ir_mode = .off;
        const off_res = try run_repo_query(&fx.scout, a, q, true);
        try std.testing.expect(!off_res.failed);
        fx.scout.store.?.ast_cache.code_ir_mode = .on;
        // Run twice so both cold lowering and warm zero-read CodeIr paths match `.off`.
        const on_cold = try run_repo_query(&fx.scout, a, q, true);
        try std.testing.expect(!on_cold.failed);
        const on_warm = try run_repo_query(&fx.scout, a, q, true);
        try std.testing.expect(!on_warm.failed);
        try std.testing.expectEqualStrings(
            try result_facts(a, off_res.details_json),
            try result_facts(a, on_cold.details_json),
        );
        try std.testing.expectEqualStrings(
            try result_facts(a, off_res.details_json),
            try result_facts(a, on_warm.details_json),
        );
    }
}
test "repo_query: grammar-less language lowers through CodeIr approximate frontend and runtime zon override" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const fx = try TestFixture.init(a);
    defer fx.deinit();
    try TestFixture.write_file(fx.tmp.dir, "hs/App.hs",
        \\module App where
        \\import Data.List (sortBy)
        \\data Color = Red | Blue
        \\greet name = putStrLn (formatName name)
        \\
    );
    try TestFixture.write_file(fx.tmp.dir, ".ymir/syntax/imports.zon",
        \\.{
        \\    .languages = .{
        \\        .{
        \\            .lang = "mylang",
        \\            .extensions = .{".mylang"},
        \\            .lower = .{
        \\                .approx = .{
        \\                    .line_comments = .{"#"},
        \\                    .string_quotes = "\"",
        \\                },
        \\            },
        \\        },
        \\    },
        \\}
        \\
    );
    try TestFixture.write_file(fx.tmp.dir, "custom/sample.mylang",
        \\# def ignored_comment(x)
        \\def custom_entry(x)
        \\  helper_call(x)
        \\
    );

    const hs_imports = try run_repo_query(&fx.scout, a,
        \\{"from":"imports","path":"hs"}
    , true);
    try std.testing.expect(!hs_imports.failed);
    const hs_parsed = try std.json.parseFromSliceLeaky(JsonValue, a, hs_imports.details_json, .{});
    try std.testing.expectEqualStrings("fallback", hs_parsed.object.get("coverage").?.string);
    try std.testing.expect(std.mem.find(u8, hs_imports.text, "Data.List") != null);
    try std.testing.expect(std.mem.find(u8, hs_imports.text, "approximate fallback") != null);

    const hs_calls = try run_repo_query(&fx.scout, a,
        \\{"from":"calls","path":"hs"}
    , true);
    try std.testing.expect(!hs_calls.failed);
    try std.testing.expect(std.mem.find(u8, hs_calls.text, "formatName") != null);

    const custom_defs = try run_repo_query(&fx.scout, a,
        \\{"from":"symbols","path":"custom"}
    , true);
    try std.testing.expect(!custom_defs.failed);
    try std.testing.expect(std.mem.find(u8, custom_defs.text, "custom_entry") != null);
    try std.testing.expect(std.mem.find(u8, custom_defs.text, "ignored_comment") == null);
    try std.testing.expect(std.mem.find(u8, custom_defs.text, "approximate fallback") != null);
}

test "repo_query: CodeIr where pushdown and pinned buffers match off mode" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    for (pushdown_cases) |case| try expect_pushdown_parity(a, case.query, case.pushdown);
}

/// The CodeIr results of `query` equal `.off`, on a fresh fixture (no rows cached by an
/// earlier query), cold and warm; `pushdown` tells if the view dropped rows before the gate.
/// The queries with no name filter take the prescan, which makes and caches all rows.
fn expect_pushdown_parity(a: Allocator, query: []const u8, pushdown: bool) !void {
    const fx = try TestFixture.init(a);
    defer fx.deinit();
    try TestFixture.write_file(fx.tmp.dir, "z/fns.zig",
        \\const std = @import("std");
        \\pub fn alpha() void {
        \\    beta();
        \\}
        \\pub fn beta() void {}
        \\pub fn alphabet() u32 {
        \\    alpha();
        \\    return 1;
        \\}
        \\test "alpha" {
        \\    alpha();
        \\}
        \\
    );
    try TestFixture.write_file(fx.tmp.dir, "z/box.zig",
        \\const fns = @import("fns.zig");
        \\pub const Box = struct { x: u32 };
        \\pub fn make() Box {
        \\    fns.alpha();
        \\    return Box{ .x = 1 };
        \\}
        \\test "box" {
        \\    _ = Box{ .x = 1 };
        \\}
        \\
    );

    const cache = &fx.scout.store.?.ast_cache;
    cache.code_ir_mode = .off;
    const off_res = try run_repo_query(&fx.scout, a, query, true);
    try std.testing.expect(!off_res.failed);
    const off_facts = try result_facts(a, off_res.details_json);
    cache.code_ir_mode = .on;
    // Cold lowers each file; warm reads the pinned cache buffers in place.
    for (0..2) |_| {
        cache.code_ir_pre_dropped.store(0, .monotonic);
        const on_res = try run_repo_query(&fx.scout, a, query, true);
        try std.testing.expect(!on_res.failed);
        try std.testing.expectEqualStrings(off_facts, try result_facts(a, on_res.details_json));
        const pre_dropped = cache.code_ir_pre_dropped.load(.monotonic);
        if (pushdown != (pre_dropped > 0)) {
            const format = "pushdown={} pre_dropped={d}: {s}\n";
            std.debug.print(format, .{ pushdown, pre_dropped, query });
            return error.TestPushdownMismatch;
        }
    }
}

const PushdownCase = struct { query: []const u8, pushdown: bool };
const pushdown_cases = [_]PushdownCase{
    .{ .query =
    \\{"from":"symbols","path":"z","where":{"name":"alpha"},"agg":{"n":"count"}}
    , .pushdown = true },
    .{ .query =
    \\{"from":"symbols","path":"z","where":{"name":"alpha"},"group":"kind",
    ++
        \\"agg":{"n":"count","files":"count_distinct(path)"}}
    , .pushdown = true },
    .{ .query =
    \\{"from":"symbols","path":"z","where":{"name":"alpha"}}
    , .pushdown = false },
    .{ .query =
    \\{"from":"refs","path":"z","where":{"test_block":false,"kind":"use",
    ++
        \\"name":{"one_of":["Box","beta","alpha"]}},"group":"name",
    ++
        \\"agg":{"n":"count","files":"count_distinct(path)"}}
    , .pushdown = true },
    .{ .query =
    \\{"from":"symbols","path":"z","where":{"kind":"function","line":{"gt":2}},
    ++
        \\"agg":{"n":"count"}}
    , .pushdown = false },
    .{ .query =
    \\{"from":"symbols","path":"z","where":{"kind":"function","line":{"gt":2}}}
    , .pushdown = false },
    .{ .query =
    \\{"from":"symbols","path":"z","where":{"name":{"prefix":"al"}},"group":"kind",
    ++
        \\"agg":{"n":"count"}}
    , .pushdown = false },
    .{ .query =
    \\{"from":"symbols","path":"z","where":{"test_block":true},"agg":{"n":"count"}}
    , .pushdown = false },
    .{ .query =
    \\{"from":"imports","path":"z","where":{"target":"std"},"agg":{"n":"count"}}
    , .pushdown = false },
    .{ .query =
    \\{"from":"refs","path":"z","agg":{"n":"count"}}
    , .pushdown = false },
    .{ .query =
    \\{"from":"ast","path":"z","lang":"zig",
    ++
        \\"match":"(call_expression function: (identifier) @f (#eq? @f \"alpha\"))"}
    , .pushdown = false },
};

test "repo_query: CompiledWhere compiles array string-match ops with eval_where parity" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const Cases = [_]struct {
        where_json: []const u8,
        path: []const u8,
        expected: bool,
    }{
        .{
            .where_json = "{\"path\":{\"not_contains\":[\"/tests/\",\"_test.zig\",\"SpecTests.zig\"]}}",
            .path = "server/src/codemode/catalog.zig",
            .expected = true,
        },
        .{
            .where_json = "{\"path\":{\"not_contains\":[\"/tests/\",\"_test.zig\",\"SpecTests.zig\"]}}",
            .path = "server/src/codemode/SpecTests.zig",
            .expected = false,
        },
        .{
            .where_json = "{\"path\":{\"contains\":[\"ymui\",\"codemode\"]}}",
            .path = "ui/ymui/context.zig",
            .expected = true,
        },
        .{
            .where_json = "{\"path\":{\"contains\":[\"ymui\",\"codemode\"]}}",
            .path = "tools/gate.zig",
            .expected = false,
        },
        .{
            .where_json = "{\"path\":{\"prefix\":[\"ui/\",\"server/\"]}}",
            .path = "server/src/main.zig",
            .expected = true,
        },
        .{
            .where_json = "{\"path\":{\"not_prefix\":[\"ui/\",\"server/\"]}}",
            .path = "server/src/main.zig",
            .expected = false,
        },
        .{
            .where_json = "{\"path\":{\"suffix\":[\"_test.zig\",\"_bench.zig\"]}}",
            .path = "foo_bench.zig",
            .expected = true,
        },
        .{
            .where_json = "{\"path\":{\"not_suffix\":[\"_test.zig\",\"_bench.zig\"]}}",
            .path = "foo.zig",
            .expected = true,
        },
        .{
            .where_json = "{\"path\":{\"icontains\":[\"TEST\",\"SPEC\"]}}",
            .path = "server/src/SpecTests.zig",
            .expected = true,
        },
        .{
            .where_json = "{\"path\":{\"not_icontains\":[\"\"]}}",
            .path = "any.zig",
            .expected = true,
        },
        .{
            .where_json = "{\"path\":{\"not_contains\":[]}}",
            .path = "any.zig",
            .expected = true,
        },
        .{
            .where_json = "{\"path\":{\"contains\":[]}}",
            .path = "any.zig",
            .expected = false,
        },
    };

    for (Cases) |c| {
        const parsed = try std.json.parseFromSlice(JsonValue, arena, c.where_json, .{});
        const compiled = (try repo_query.CompiledWhere.compile(arena, .refs, parsed.value)) orelse {
            return error.ExpectedCompiledWhere;
        };
        const row = [_]CellValue{
            .{ .string = c.path },
            .{ .int = 1 },
            .{ .string = "Context" },
            .{ .string = "" },
            .{ .string = "" },
            .{ .string = "use" },
            .{ .string = "" },
            .{ .boolean = false },
        };
        try testing.expectEqual(c.expected, compiled.matches(&row));
    }
}
