//! Tests of the syntax finder: the built-in grammars, the reference kinds, the line finder
//! fallback and the grammar store (download checks, compile failures, a user grammar).
const std = @import("std");
const metric = @import("../metric.zig");
const builtin = @import("builtin");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const grammars = @import("grammars.zig");
const ts = @import("ts.zig");
const TreeFinder = @import("tree_finder.zig");
const Store = @import("installer.zig");
const highlight = @import("highlight.zig");
const census = @import("census.zig");
const harness_files = @import("../harness/files.zig");
const finder_module = @import("../scout/finder.zig");
const line_finder = @import("../scout/line_finder.zig");

const Def = finder_module.Def;
const DefKind = finder_module.DefKind;

/// The definition of `name` in `source`, read by a built-in grammar.
fn def_named(
    arena: Allocator,
    builtin_grammar: grammars.Builtin,
    source: []const u8,
    name: []const u8,
) !Def {
    var finder_state: TreeFinder = .{ .io = testing.io };
    defer finder_state.deinit();
    const found = (try finder_state.grammar_defs(
        arena,
        grammars.builtin_grammar(builtin_grammar),
        source,
    )) orelse return error.ParseFailed;
    for (found) |d| {
        if (std.mem.eql(u8, d.name, name)) return d;
    }
    std.debug.print("no {s} in {any}\n", .{ name, found });
    return error.NotFound;
}

fn expect_def(builtin_grammar: grammars.Builtin, source: []const u8, expected: Def) !void {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    try testing.expectEqualDeep(
        expected,
        try def_named(state.allocator(), builtin_grammar, source, expected.name),
    );
}

test "syntax builtin lua: a function and its lines" {
    try expect_def(
        .lua,
        "local x = 1\nfunction M.greet(name)\n  return name\nend\n",
        .{ .name = "M.greet", .kind = .function, .first = 2, .last = 4 },
    );
}

test "syntax builtin go: a method" {
    try expect_def(
        .go,
        "package main\n\nfunc (s *S) Run() {\n}\n",
        .{ .name = "Run", .kind = .method, .first = 3, .last = 4, .parent = "S" },
    );
    try expect_def(
        .go,
        "package main\n\nfunc (b Box[T]) Size() {\n}\n",
        .{ .name = "Size", .kind = .method, .first = 3, .last = 4, .parent = "Box" },
    );
}

test "syntax builtin rust: a struct" {
    try expect_def(
        .rust,
        "fn run() {}\n\nstruct Point {\n    x: u32,\n}\n",
        .{ .name = "Point", .kind = .@"struct", .first = 3, .last = 5 },
    );
}

test "syntax builtin cpp: a class" {
    try expect_def(
        .cpp,
        "int run() { return 0; }\nclass Point {\n  int x;\n};\n",
        .{ .name = "Point", .kind = .class, .first = 2, .last = 4 },
    );
}

test "syntax builtin java: a method inside its class" {
    try expect_def(
        .java,
        "class Point {\n  void run() {\n  }\n}\n",
        .{ .name = "run", .kind = .method, .first = 2, .last = 3, .depth = 1, .parent = "Point" },
    );
}

test "syntax builtin csharp: a method inside its class" {
    try expect_def(
        .csharp,
        "class Point {\n  void Run() {\n  }\n}\n",
        .{ .name = "Run", .kind = .method, .first = 2, .last = 3, .depth = 1, .parent = "Point" },
    );
    try expect_def(
        .csharp,
        "class Point {\n  const int Max = 3;\n}\n",
        .{ .name = "Max", .kind = .constant, .first = 2, .last = 2, .depth = 1, .parent = "Point" },
    );
}

test "syntax builtin ruby: a method inside its class" {
    try expect_def(
        .ruby,
        "class Point\n  def run\n  end\nend\n",
        .{ .name = "run", .kind = .method, .first = 2, .last = 3, .depth = 1, .parent = "Point" },
    );
}

test "syntax builtin php: a function" {
    try expect_def(
        .php,
        "<?php\nfunction run() {\n}\nclass Point {}\n",
        .{ .name = "run", .kind = .function, .first = 2, .last = 3 },
    );
}

test "syntax builtin zig: a struct constant and its method" {
    try expect_def(
        .zig,
        "const Point = struct " ++
            "{\n    x: u32,\n    pub fn sum(p: Point) u32 {\n        return p.x;\n    }\n};\n",
        .{ .name = "sum", .kind = .method, .first = 3, .last = 5, .depth = 1, .parent = "Point" },
    );
}

test "syntax builtin zig: a struct constant is a struct, as its value says" {
    try expect_def(
        .zig,
        "const Point = struct {\n    x: u32,\n};\n",
        .{ .name = "Point", .kind = .@"struct", .first = 1, .last = 3 },
    );
}

test "syntax builtin odin: a procedure" {
    try expect_def(.odin, "package x\nfoo :: proc() {}\n", .{
        .name = "foo",
        .kind = .function,
        .first = 2,
        .last = 2,
    });
}

test "syntax builtin yaml: a key" {
    try expect_def(
        .yaml,
        "server:\n  port: 8080\n",
        .{
            .name = "port",
            .kind = .section,
            .first = 2,
            .last = 2,
            .depth = 1,
            .parent = "server",
        },
    );
}

test "syntax refs: a call, a use, a comment; strings, longer words and the definition left out" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const source =
        \\fn run() void {}
        \\// run it once
        \\const x = run();
        \\const running = 1;
        \\const s = "run";
        \\const f = run;
        \\
    ;
    var finder_state: TreeFinder = .{ .io = testing.io };
    defer finder_state.deinit();
    const found = (try finder_state.grammar_refs(
        state.allocator(),
        grammars.builtin_grammar(.zig),
        source,
        "run",
    )).?;
    const expected = [_]finder_module.Ref{
        .{ .line = 2, .kind = .comment },
        .{ .line = 3, .kind = .call },
        .{ .line = 6, .kind = .ref },
    };
    try testing.expectEqualSlices(finder_module.Ref, &expected, found);
}

test "syntax refs: many names come from one walk, each list as one name's own" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const source = "fn run() void {}\nfn stop() void {}\nconst x = run();\nconst y = stop;\n// " ++
        "run, then stop\n";
    var finder_state: TreeFinder = .{ .io = testing.io };
    defer finder_state.deinit();
    const finder = finder_state.finder();
    const many = (try finder.refs_many(arena, "a.zig", source, &.{ "run", "S.stop", "none" })).?;
    try testing.expectEqual(@as(usize, 3), many.len);
    try testing.expectEqualSlices(
        finder_module.Ref,
        (try finder.refs(arena, "a.zig", source, "run")).?,
        many[0],
    );
    try testing.expectEqualSlices(
        finder_module.Ref,
        (try finder.refs(arena, "a.zig", source, "stop")).?,
        many[1],
    );
    try testing.expectEqual(@as(usize, 0), many[2].len);
}

test "syntax finder: the outline query compiles once per grammar and the parsers are reused" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var finder_state: TreeFinder = .{ .io = testing.io };
    defer finder_state.deinit();
    const finder = finder_state.finder();
    _ = try finder.defs(arena, "a.zig", "fn a() void {}\n");
    _ = try finder.defs(arena, "b.zig", "fn b() void {}\n");
    _ = try finder.refs(arena, "c.zig", "fn c() void {}\n", "c");
    try testing.expectEqual(@as(u32, 1), finder_state.compiles);
    _ = try finder.defs(arena, "d.lua", "function d() end\n");
    try testing.expectEqual(@as(u32, 2), finder_state.compiles);
    // Each call ended: its parser waits for the next one.
    try testing.expectEqual(@as(u32, 1), finder_state.idle_count);
}

test "syntax finder: JavaScript and TypeScript outlines use the built-in parsers" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var finder_state: TreeFinder = .{ .io = testing.io };
    defer finder_state.deinit();
    const finder = finder_state.finder();
    const js = "export function jsName(value) { return value; }\n";
    const typed = "export interface TsName { value: number; }\n";
    const js_defs = (try finder.defs(arena, "src/main.js", js)).?;
    const ts_defs = (try finder.defs(arena, "src/main.ts", typed)).?;
    try testing.expectEqual(2, finder_state.compiles);
    try testing.expectEqual(1, js_defs.len);
    try testing.expectEqualStrings("jsName", js_defs[0].name);
    try testing.expectEqual(.function, js_defs[0].kind);
    // The outline query lists the interface, not its property signatures.
    try testing.expectEqual(1, ts_defs.len);
    try testing.expectEqualStrings("TsName", ts_defs[0].name);
    try testing.expectEqual(.interface, ts_defs[0].kind);
}

test "syntax finder: Markdown sections come from the built-in grammar; bash has no outline" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var finder_state: TreeFinder = .{ .io = testing.io };
    defer finder_state.deinit();
    const finder = finder_state.finder();
    const Want = struct { name: []const u8, first: u32, last: u32 };
    const small = "# Title\n\nText.\n\n## One\n\nBody.\n\n## Two\nMore.\n";
    // ATX headings of each level, with their section ranges. Setext headings, a heading in a
    // fence or in indented code and `#Not` are not sections.
    const levels = "---\ntitle: x\n---\n\nTitle\n=====\n\nIntro.\n\nSub *one*\n---------\n\n" ++
        "# H1 `code` name\n\n## H2 [link](http://x) text\n\n### H3 ###\n\n" ++
        "#### H4 [ref][r] and ![img](a.png)\n\n##### H5 **bold** `a::b`\n\n###### H6\n\n" ++
        "#Not a heading\n\n    # indented code\n\n```\n# in fence\n```\n\nMulti\n" ++
        "line setext\n===========\n\n[r]: http://y\n";
    const cases = [_]struct { source: []const u8, want: []const Want }{
        .{ .source = small, .want = &.{
            .{ .name = "Title", .first = 1, .last = 10 },
            .{ .name = "One", .first = 5, .last = 8 },
            .{ .name = "Two", .first = 9, .last = 10 },
        } },
        .{ .source = levels, .want = &.{
            .{ .name = "H1 `code` name", .first = 13, .last = 37 },
            .{ .name = "H2 [link](http://x) text", .first = 15, .last = 37 },
            .{ .name = "H3 ###", .first = 17, .last = 37 },
            .{ .name = "H4 [ref][r] and ![img](a.png)", .first = 19, .last = 37 },
            .{ .name = "H5 **bold** `a::b`", .first = 21, .last = 37 },
            .{ .name = "H6", .first = 23, .last = 37 },
        } },
    };
    for (cases) |case| {
        const found = (try finder.defs(arena, "doc/a.md", case.source)).?;
        try testing.expectEqual(case.want.len, found.len);
        for (case.want, found) |want, got| {
            try testing.expectEqualStrings(want.name, got.name);
            try testing.expectEqual(DefKind.section, got.kind);
            try testing.expectEqual(want.first, got.first);
            try testing.expectEqual(want.last, got.last);
        }
    }
    try testing.expectEqualStrings("markdown", finder.language("doc/a.md").?);
    // Bash is built in for highlights only: the line finder gives its definitions.
    const script = "set -e\n# say hi\nhi() {\n\techo hi\n}\n";
    var lines: line_finder.LineFinder = .{};
    const from_lines = (try lines.finder().defs(arena, "a.sh", script)).?;
    try testing.expectEqual(1, from_lines.len);
    try testing.expectEqualDeep(from_lines, (try finder.defs(arena, "a.sh", script)).?);
    try testing.expectEqual(@as(?[]const u8, null), finder.language("a.sh"));
    try testing.expect(grammars.builtin_grammar(.bash).highlights.len > 0);
}

test "syntax finder: a language with no grammar gets the line finder's definitions" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const source = "def target():\n    return 1\n";
    var finder_state: TreeFinder = .{ .io = testing.io };
    defer finder_state.deinit();
    var lines: line_finder.LineFinder = .{};
    const from_tree = (try finder_state.finder().defs(arena, "a/p.py", source)).?;
    const from_lines = (try lines.finder().defs(arena, "a/p.py", source)).?;
    try testing.expect(from_lines.len > 0);
    try testing.expectEqualDeep(from_lines, from_tree);
}

/// The downloader: each fetch is refused and counted. No grammar is pinned for download, so a
/// read never fetches.
const RefusedNetwork = struct {
    fetches: u32 = 0,

    fn network(refused: *RefusedNetwork) Store.Network {
        return .{ .context = refused, .fetch = fetch };
    }

    fn fetch(
        context: *anyopaque,
        arena: Allocator,
        url: []const u8,
        path: []const u8,
        bytes_max: u32,
        diagnostics: ?*Store.ToolDiagnostics,
    ) Store.ToolCallError!void {
        _ = arena;
        _ = url;
        _ = path;
        _ = bytes_max;
        const refused: *RefusedNetwork = @ptrCast(@alignCast(context));
        refused.fetches += 1;
        return tool_failed(diagnostics, "refused");
    }
};

/// One file a fake network serves: its path in the grammar repository and its bytes.
const Served = struct { []const u8, []const u8 };

/// Tiny test grammar copy (testdata/json) served in place of the large pinned swift sources.
const PINNED_TEST_FILES = [_]Served{
    .{ "src/parser.c", @embedFile("testdata/json/src/parser.c") },
    .{ "src/tree_sitter/parser.h", @embedFile("testdata/json/src/tree_sitter/parser.h") },
    .{ "src/tree_sitter/alloc.h", @embedFile("testdata/json/src/tree_sitter/alloc.h") },
    .{ "src/tree_sitter/array.h", @embedFile("testdata/json/src/tree_sitter/array.h") },
    .{ "LICENSE", @embedFile("testdata/json/LICENSE") },
    .{ "queries/highlights.scm", @embedFile("testdata/json/queries/highlights.scm") },
};

const TEST_DOWNLOADS: grammars.DownloadTable = blk: {
    var table = grammars.DOWNLOADS;
    var swift = table.get(.swift);
    swift.grammar = "json";
    swift.outline = @embedFile("queries/json/outline.scm");
    swift.files = &.{
        .{
            .path = "src/parser.c",
            .sha256 = "9a266ae4a0305b8a2769bee90a14ac06914bdc83a509f16428311eac2845637e",
        },
        .{
            .path = "src/tree_sitter/parser.h",
            .sha256 = "a1f6ef161fbaf48a0e10fca90ef5290a062462b307b3898aa562993853b9f80a",
        },
        .{
            .path = "src/tree_sitter/alloc.h",
            .sha256 = "b29c1c9fb7cc82f58c84b376df1297d6e2737a1d655fd356db0859e3c29c2fea",
        },
        .{
            .path = "src/tree_sitter/array.h",
            .sha256 = "4ff743903dc46f5db6aa54f31c6b4d160a8a9779e5b2ab1ee59ae7ebcd850ea1",
        },
        .{
            .path = "LICENSE",
            .sha256 = "2e0110e07abef7c2548b26ec9d6969775617ca539a0dc8dbeeb14d6452c711d1",
        },
    };
    swift.queries = &.{
        .{
            .path = grammars.HIGHLIGHTS_PATH,
            .sha256 = "0511524465b56aed122580792254e68b6abbbfde7119f1d02b135acbe278233f",
        },
    };
    table.set(.swift, swift);
    break :blk table;
};

/// A network that serves the test copy of one pinned grammar, or other bytes for parser.c.
const FakeNetwork = struct {
    files: []const Served = &PINNED_TEST_FILES,
    fetches: u32 = 0,
    /// Serve these bytes for parser.c instead of the right ones.
    parser_override: ?[]const u8 = null,

    fn network(fake: *FakeNetwork) Store.Network {
        return .{ .context = fake, .fetch = fetch };
    }

    fn fetch(
        context: *anyopaque,
        arena: Allocator,
        url: []const u8,
        path: []const u8,
        bytes_max: u32,
        diagnostics: ?*Store.ToolDiagnostics,
    ) Store.ToolCallError!void {
        _ = arena;
        _ = bytes_max;
        const fake: *FakeNetwork = @ptrCast(@alignCast(context));
        fake.fetches += 1;
        const data = for (fake.files) |file| {
            if (!std.mem.endsWith(u8, url, file[0])) continue;
            if (url.len == file[0].len or url[url.len - file[0].len - 1] != '/') continue;
            const is_parser = std.mem.eql(u8, file[0], "src/parser.c");
            break if (is_parser) fake.parser_override orelse file[1] else file[1];
        } else return tool_failed(diagnostics, "404");
        Io.Dir.cwd().writeFile(
            testing.io,
            .{ .sub_path = path, .data = data },
        ) catch return tool_failed(diagnostics, "cannot write");
    }
};

/// A compiler: none found, one that always fails, or the real `zig cc` run as a process.
const FakeCompiler = struct {
    mode: enum { none, failing, real },
    runs: u32 = 0,
    /// The folder the last compile was allowed to write, and its output.
    writable: [Io.Dir.max_path_bytes]u8 = undefined,
    writable_len: usize = 0,
    output_in_writable: bool = false,

    const VTABLE: Store.Compiler.VTable = .{ .found = found, .run = run };

    fn compiler(fake: *FakeCompiler) Store.Compiler {
        return .{ .context = fake, .vtable = &VTABLE };
    }

    fn found(context: *anyopaque, _: Allocator, program: []const u8) Allocator.Error!bool {
        const fake: *FakeCompiler = @ptrCast(@alignCast(context));
        return switch (fake.mode) {
            .none => false,
            .failing => true,
            .real => std.mem.eql(u8, program, "zig"),
        };
    }

    fn run(
        context: *anyopaque,
        arena: Allocator,
        argv: []const []const u8,
        writable: []const u8,
        diagnostics: ?*Store.ToolDiagnostics,
    ) Store.ToolCallError!void {
        const fake: *FakeCompiler = @ptrCast(@alignCast(context));
        fake.runs += 1;
        @memcpy(fake.writable[0..writable.len], writable);
        fake.writable_len = writable.len;
        for (argv[0 .. argv.len - 1], argv[1..]) |flag, value| {
            if (std.mem.eql(u8, flag, "-o")) fake.output_in_writable = std.mem.startsWith(
                u8,
                value,
                writable,
            );
        }
        switch (fake.mode) {
            .none => unreachable,
            .failing => return tool_failed(
                diagnostics,
                "parser.c:1:1: error: expected identifier\nparser.c:2:1: error: more",
            ),
            .real => {},
        }
        const safe_root = @import("safe_root");
        var iso = safe_root.IsolatedRoot.create(testing.allocator, testing.io) catch |err|
            return tool_failed(diagnostics, try arena.print("{t}", .{err}));
        defer iso.deinit(testing.allocator, testing.io);
        var env_cfg = iso.env();
        var extra_buf: [1]safe_root.EnvPair = undefined;
        var extra_len: usize = 0;
        if (testing.environ.createMap(arena)) |parent_env| {
            if (parent_env.get("PATH")) |p| env_cfg.path = p;
            const zig_cache = parent_env.get("ZIG_GLOBAL_CACHE_DIR") orelse blk: {
                if (parent_env.get("HOME")) |h| {
                    if (h.len > 0) {
                        break :blk std.fs.path.join(arena, &.{ h, ".cache", "zig" }) catch null;
                    }
                }
                break :blk null;
            };
            if (zig_cache) |dir| {
                extra_buf[extra_len] = .{ .name = "ZIG_GLOBAL_CACHE_DIR", .value = dir };
                extra_len += 1;
            }
        } else |err| std.log.debug("syntax test env: {t}", .{err});
        env_cfg.extra_env = extra_buf[0..extra_len];
        const result = safe_root.run_isolated(
            arena,
            testing.io,
            env_cfg,
            .{ .argv = argv },
        ) catch |err| return tool_failed(diagnostics, try arena.print("{t}", .{err}));
        switch (result.term) {
            .exited => |code| if (code != 0) return tool_failed(diagnostics, result.stderr),
            else => return tool_failed(diagnostics, "the compiler did not end normally"),
        }
    }
};

fn tool_failed(diagnostics: ?*Store.ToolDiagnostics, line: []const u8) Store.ToolError {
    if (diagnostics) |detail| detail.line = line;
    return error.Failed;
}

const StoreFixture = struct {
    tmp: std.testing.TmpDir,
    root: []const u8,
    store: Store = undefined,
    finder: TreeFinder = undefined,

    /// The store installs (`auto_download` on).
    fn init(
        fixture: *StoreFixture,
        arena: Allocator,
        network: Store.Network,
        compiler: Store.Compiler,
    ) !void {
        return fixture.init_with(arena, network, compiler, true);
    }

    fn init_with(
        fixture: *StoreFixture,
        arena: Allocator,
        network: Store.Network,
        compiler: Store.Compiler,
        auto_download: bool,
    ) !void {
        fixture.tmp = testing.tmpDir(.{});
        const base = try fixture.tmp.dir.realPathFileAlloc(testing.io, ".", arena);
        fixture.root = try std.fs.path.join(arena, &.{ base, "grammars" });
        try fixture.store.init(
            .{
                .gpa = testing.allocator,
                .io = testing.io,
                .root = fixture.root,
                .network = network,
                .compiler = compiler,
                .downloads = &TEST_DOWNLOADS,
                .auto_download = auto_download,
            },
        );
        fixture.finder = .{ .io = testing.io, .store = &fixture.store };
    }

    fn deinit(fixture: *StoreFixture) void {
        fixture.finder.deinit();
        fixture.store.deinit();
        fixture.tmp.cleanup();
    }

    /// A user grammar of id nim (the json test sources, for files *.nim) and no library, so
    /// its first use compiles. The store reads the user grammars at its start, so it starts
    /// again.
    fn put_user_grammar(fixture: *StoreFixture, arena: Allocator) !void {
        const local = try std.fs.path.join(arena, &.{ fixture.root, "nim", "local" });
        const sources = [_]struct { []const u8, []const u8 }{
            .{ "meta.json", "{\"grammar\":\"json\",\"extensions\":[\"nim\"]}" },
            .{ "src/parser.c", @embedFile("testdata/json/src/parser.c") },
            .{ "src/tree_sitter/parser.h", @embedFile("testdata/json/src/tree_sitter/parser.h") },
        };
        for (sources) |file| {
            const path = try std.fs.path.join(arena, &.{ local, file[0] });
            try Io.Dir.cwd().createDirPath(testing.io, std.fs.path.dirname(path).?);
            try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = file[1] });
        }
        const options: Store.Options = .{
            .gpa = testing.allocator,
            .io = testing.io,
            .root = fixture.root,
            .network = fixture.store.network,
            .compiler = fixture.store.compiler,
            .auto_download = fixture.store.auto_download.load(.monotonic),
        };
        fixture.store.deinit();
        try fixture.store.init(options);
    }

    fn exists(fixture: *StoreFixture, arena: Allocator, parts: []const []const u8) !bool {
        var all: std.ArrayList([]const u8) = .empty;
        try all.append(arena, fixture.root);
        try all.appendSlice(arena, parts);
        Io.Dir.cwd().access(
            testing.io,
            try std.fs.path.join(arena, all.items),
            .{},
        ) catch return false;
        return true;
    }
};

test "syntax store: the outline query is checked against the built parser" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const zig_grammar = grammars.builtin_grammar(.zig);
    try Store.check_query(zig_grammar.language, zig_grammar.outline, null);
    var diagnostics: Store.Diagnostics = .{};
    try testing.expectError(error.QueryFailed, Store.check_query(
        zig_grammar.language,
        "(no_such_node) @item\n",
        &diagnostics,
    ));
    try testing.expectEqualStrings(
        "queries/outline.scm does not compile with the built parser (node_type error at " ++
            "byte 1); it is not installed",
        try Store.describe(arena, error.QueryFailed, diagnostics),
    );
}

test "syntax census: the status of each language: built in, a user grammar, unknown" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var network: RefusedNetwork = .{};
    var compiler: FakeCompiler = .{ .mode = .none };
    var fixture: StoreFixture = undefined;
    try fixture.init_with(arena, network.network(), compiler.compiler(), false);
    defer fixture.deinit();
    // The user brings a nim grammar with its own parser source and query.
    const local = try std.fs.path.join(arena, &.{ fixture.root, "nim", "local" });
    try Io.Dir.cwd().createDirPath(testing.io, try std.fs.path.join(arena, &.{ local, "queries" }));
    try Io.Dir.cwd().createDirPath(testing.io, try std.fs.path.join(arena, &.{ local, "src" }));
    try Io.Dir.cwd().writeFile(testing.io, .{
        .sub_path = try std.fs.path.join(arena, &.{ local, "src", "parser.c" }),
        .data = "",
    });
    try Io.Dir.cwd().writeFile(testing.io, .{
        .sub_path = try std.fs.path.join(arena, &.{ local, "meta.json" }),
        .data = "{\"extensions\":[\"nim\"]}",
    });
    try Io.Dir.cwd().writeFile(testing.io, .{
        .sub_path = try std.fs.path.join(arena, &.{ local, "queries", "outline.scm" }),
        .data = "",
    });
    // The store reads the user grammars at its start.
    fixture.store.deinit();
    try fixture.store.init(.{
        .gpa = testing.allocator,
        .io = testing.io,
        .root = fixture.root,
        .network = network.network(),
        .compiler = compiler.compiler(),
    });
    const counted = try census.count(
        arena,
        &.{ "a.zig", "b.json", "c.json", "d.c", "e.h", "f.nim", "g.md", "h.txt" },
    );
    census.classify(counted.languages, &fixture.store);
    const expected = [_]struct { []const u8, census.Status, u32 }{
        .{ "c", .builtin, 2 },
        .{ "json", .builtin, 2 },
        .{ "zig", .builtin, 1 },
        .{ "markdown", .builtin, 1 },
        .{ "txt", .unknown, 1 },
        .{ "nim", .installed, 1 },
    };
    try testing.expectEqual(expected.len, counted.languages.len);
    for (expected) |want| {
        const language = for (counted.languages) |language| {
            if (std.mem.eql(u8, language.name, want[0])) break language;
        } else return error.TestExpectedLanguage;
        try testing.expectEqual(want[1], language.status);
        try testing.expectEqual(want[2], language.files);
    }
    // Nothing was fetched or compiled to tell.
    try testing.expectEqual(@as(u32, 0), network.fetches);
    try testing.expect(!census.has_missing(counted.languages));
}

test "syntax store: no compiler gives one line and the line finder" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var network: RefusedNetwork = .{};
    var compiler: FakeCompiler = .{ .mode = .none };
    var fixture: StoreFixture = undefined;
    try fixture.init(arena, network.network(), compiler.compiler());
    defer fixture.deinit();
    try fixture.put_user_grammar(arena);
    const source = "int add(int a, int b)\n{\n  return a + b;\n}\n";
    var lines: line_finder.LineFinder = .{};
    try testing.expectEqualDeep(
        (try lines.finder().defs(arena, "a.nim", source)),
        try fixture.finder.finder().defs(arena, "a.nim", source),
    );
    const name = if (builtin.os.tag == .windows) "zig cc, clang" else "zig cc, clang, cc";
    const expected = try arena.print(
        "grammar nim: no C compiler found ({s}); install one to read these files with the " ++
            "grammar; the line finder reads its files",
        .{name},
    );
    try testing.expectEqualStrings(expected, fixture.finder.finder().note("b.nim").?);
}

test "syntax store: a failed compile gives its first line and the line finder" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var network: RefusedNetwork = .{};
    var compiler: FakeCompiler = .{ .mode = .failing };
    var fixture: StoreFixture = undefined;
    try fixture.init(arena, network.network(), compiler.compiler());
    defer fixture.deinit();
    try fixture.put_user_grammar(arena);
    _ = try fixture.finder.finder().defs(arena, "a.nim", "{\"a\": 1}\n");
    try testing.expectEqualStrings(
        "grammar nim: compile with zig failed: parser.c:1:1: error: expected identifier; the " ++
            "line finder reads its files",
        fixture.finder.finder().note("a.nim").?,
    );
}

test "syntax store: a failure is kept, so the next file starts no second install" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var network: RefusedNetwork = .{};
    var compiler: FakeCompiler = .{ .mode = .failing };
    var fixture: StoreFixture = undefined;
    try fixture.init(arena, network.network(), compiler.compiler());
    defer fixture.deinit();
    try fixture.put_user_grammar(arena);
    _ = try fixture.finder.finder().defs(arena, "a.nim", "{}\n");
    _ = try fixture.finder.finder().defs(arena, "b.nim", "{}\n");
    try testing.expectEqual(@as(u32, 1), compiler.runs);
}

test "syntax read: C, Python and JSON symbols come from built-in grammars; nothing downloads" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var network: RefusedNetwork = .{};
    var compiler: FakeCompiler = .{ .mode = .none };
    var fixture: StoreFixture = undefined;
    // auto_download on: a pinned download could start; none is pinned.
    try fixture.init(arena, network.network(), compiler.compiler());
    defer fixture.deinit();
    var project = testing.tmpDir(.{});
    defer project.cleanup();
    const sources = [_]struct { []const u8, []const u8 }{
        .{
            "a.c",
            "struct Point {\n  int x;\n};\n\nint add(int a, int b)\n{\n  return a + b;\n}\n",
        },
        .{ "p.py", "class Shape:\n    def area(self):\n        return 0\n" },
        .{ "d.json", "{\n  \"name\": 1,\n  \"version\": 2\n}\n" },
        .{
            "k.json",
            "{\n  \"defs\": {\n    \"kinds\": {\n      \"tool_call\": {\n" ++
                "        \"$ref\": \"x\"\n      },\n      \"n\": 1\n    }\n  }\n}\n",
        },
    };
    for (sources) |file| {
        try project.dir.writeFile(testing.io, .{ .sub_path = file[0], .data = file[1] });
    }
    const context: harness_files.Context = .{
        .io = testing.io,
        .root = try project.dir.realPathFileAlloc(testing.io, ".", arena),
        .finder = fixture.finder.finder(),
    };
    // The outline names the grammar; a struct field, a nested method and a JSON key are
    // definitions only a grammar gives.
    const cases = [_]struct { []const u8, []const u8 }{
        .{
            "{\"path\":\"a.c\",\"outline\":true}",
            \\summary: 3 definitions in a.c (8 lines, c)
            \\shown: all
            \\symbols[3]{lines,kind,name}:
            \\  1-3,struct,Point
            \\  2-2,variable,x
            \\  5-8,function,add
            \\
            ,
        },
        .{
            "{\"path\":\"a.c\",\"symbol\":\"x\"}",
            "Point.x · a.c:2-2 · 1 line\n     2#e5\t  int x;\n",
        },
        .{
            "{\"path\":\"p.py\",\"outline\":true}",
            \\summary: 2 definitions in p.py (3 lines, python)
            \\shown: all
            \\symbols[2]{lines,kind,name}:
            \\  1-3,class,Shape
            \\  2-3,method,area
            \\
            ,
        },
        .{
            "{\"path\":\"p.py\",\"symbol\":\"area\"}",
            "Shape.area · p.py:2-3 · 2 lines\n     2#d9\t    def area(self):\n" ++
                "     3#72\t        return 0\n",
        },
        .{
            "{\"path\":\"d.json\",\"outline\":true}",
            \\summary: 2 definitions in d.json (4 lines, json)
            \\shown: all
            \\symbols[2]{lines,kind,name}:
            \\  2-2,variable,name
            \\  3-3,variable,version
            \\
            ,
        },
        // A key that holds an object is a variable, as any other key.
        .{
            "{\"path\":\"k.json\",\"outline\":true}",
            \\summary: 5 definitions in k.json (10 lines, json)
            \\shown: all
            \\symbols[5]{lines,kind,name}:
            \\  2-9,variable,defs
            \\  3-8,variable,kinds
            \\  4-6,variable,tool_call
            \\  5-5,variable,$ref
            \\  7-7,variable,n
            \\
            ,
        },
        .{
            "{\"path\":\"d.json\",\"symbol\":\"version\"}",
            "version · d.json:3-3 · 1 line\n     3#16\t  \"version\": 2\n",
        },
    };
    for (cases) |case| {
        const args = harness_files.Args.parse(arena, case[0]);
        const result = try harness_files.read(arena, &context, args, false);
        try testing.expect(!result.failed);
        try testing.expectEqualStrings(case[1], result.text);
    }
    try testing.expectEqual(@as(u32, 0), network.fetches);
    try testing.expectEqual(@as(u32, 0), compiler.runs);
}

// reference: src/harness/read_tags_support_test.odin:29-33
test "syntax read: test_read_outline_support_and_misses keeps the product outline" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "grammars/odin/local/queries");
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "grammars/odin/local/queries/outline.scm",
        .data = "(not_an_odin_node) @item",
    });
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "a.odin",
        .data = "package a\nknown :: proc() {}\n",
    });
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    var network: RefusedNetwork = .{};
    var compiler: FakeCompiler = .{ .mode = .none };
    var store: Store = undefined;
    try store.init(.{
        .gpa = testing.allocator,
        .io = testing.io,
        .root = try std.fs.path.join(arena, &.{ root, "grammars" }),
        .network = network.network(),
        .compiler = compiler.compiler(),
    });
    defer store.deinit();
    var trees: TreeFinder = .{ .io = testing.io, .store = &store };
    defer trees.deinit();
    const context: harness_files.Context = .{
        .io = testing.io,
        .root = root,
        .finder = trees.finder(),
    };
    const args = harness_files.Args.parse(
        arena,
        "{\"path\":\"a.odin\",\"outline\":true,\"json\":true,\"kinds\":[\"class\"]}",
    );
    const empty = try harness_files.read(arena, &context, args, false);
    try testing.expectEqualStrings("[]", empty.text);
    try testing.expect(!empty.failed);
    try testing.expect(std.mem.find(u8, empty.details_json, "\"fallback\":true") != null);
    const outline_json = "{\"path\":\"a.odin\",\"outline\":true,\"json\":true}";
    const full = harness_files.Args.parse(arena, outline_json);
    const outline = try harness_files.read(arena, &context, full, false);
    try testing.expect(!outline.failed);
    try testing.expect(std.mem.find(u8, outline.text, "\"name\":\"known\"") != null);
    try testing.expectEqualStrings(
        "{\"outline\":{\"state\":\"invalid_custom_query\",\"fallback\":true," ++
            "\"hint\":\"invalid custom outline query; using the product/internal outline; " ++
            "fix the local SCM\"}}",
        outline.details_json,
    );
}

/// `zig` on the PATH, for the tests that compile a real grammar.
fn have_zig(arena: Allocator) bool {
    const safe_root = @import("safe_root");
    var iso = safe_root.IsolatedRoot.create(testing.allocator, testing.io) catch return false;
    defer iso.deinit(testing.allocator, testing.io);
    var env_cfg = iso.env();
    if (testing.environ.createMap(arena)) |parent_env| {
        if (parent_env.get("PATH")) |p| env_cfg.path = p;
    } else |err| std.log.debug("have_zig env: {t}", .{err});
    const result = safe_root.run_isolated(
        arena,
        testing.io,
        env_cfg,
        .{ .argv = &.{ "zig", "version" } },
    ) catch return false;
    return result.term == .exited and result.term.exited == 0;
}

test "syntax store: a user grammar of the same id wins over the built-in grammar" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    // skip: missing zig binary on PATH.
    if (!have_zig(arena)) return error.SkipZigTest;
    var network: RefusedNetwork = .{};
    var compiler: FakeCompiler = .{ .mode = .real };
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const root = try std.fs.path.join(arena, &.{ base, "grammars" });
    // The user's json grammar: its sources and its own query, which names the values.
    const local = try std.fs.path.join(arena, &.{ root, "json", "local" });
    const files = [_]struct { []const u8, []const u8 }{
        .{ "src/parser.c", @embedFile("testdata/json/src/parser.c") },
        .{ "src/tree_sitter/parser.h", @embedFile("testdata/json/src/tree_sitter/parser.h") },
        .{ "queries/outline.scm", "(pair value: (number) @name) @item\n" },
        .{ "queries/highlights.scm", "(number) @keyword\n" },
    };
    for (files) |file| {
        const path = try std.fs.path.join(arena, &.{ local, file[0] });
        try Io.Dir.cwd().createDirPath(testing.io, std.fs.path.dirname(path).?);
        try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = file[1] });
    }
    var store: Store = undefined;
    try store.init(
        .{
            .gpa = testing.allocator,
            .io = testing.io,
            .root = root,
            .network = network.network(),
            .compiler = compiler.compiler(),
        },
    );
    defer store.deinit();
    var finder_state: TreeFinder = .{ .io = testing.io, .store = &store };
    defer finder_state.deinit();
    const found = (try finder_state.finder().defs(arena, "a.json", "{\n  \"name\": 42\n}\n")).?;
    try testing.expectEqualDeep(
        @as([]const Def, &.{.{ .name = "42", .kind = .variable, .first = 2, .last = 2 }}),
        found,
    );
    // The highlight query comes from the user's <id>/local/queries folder.
    var highlighter: highlight.Highlighter = .init(testing.allocator, testing.io, &store);
    defer highlighter.deinit();
    var budget: highlight.Budget = .{};
    const spans = try highlighter.spans(
        arena,
        highlighter.grammar_of_path("a.json").?,
        "{\n  \"name\": 42\n}\n",
        &budget,
    );
    try testing.expectEqual(1, spans.len);
    try testing.expectEqual(highlight.Role.keyword, spans[0].role);
}

test "syntax install_now: a user install with a good file, a bad sha and no compiler" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var network: FakeNetwork = .{ .parser_override = "int x;\n" };
    var compiler: FakeCompiler = .{ .mode = .none };
    var fixture: StoreFixture = undefined;
    // auto_download off: the user's install runs all the same.
    try fixture.init_with(arena, network.network(), compiler.compiler(), false);
    defer fixture.deinit();
    const rev = grammars.DOWNLOADS.get(.swift).rev;
    // A bad sha: refused, with its one line; nothing compiles and no version folder stays.
    const bad = fixture.store.install_now(.swift);
    try testing.expectEqualStrings(
        "grammar swift: src/parser.c does not match its sha256; it is not installed; " ++
            "the line finder reads its files",
        bad.failed,
    );
    try testing.expectEqual(@as(u32, 0), compiler.runs);
    try testing.expect(!try fixture.exists(arena, &.{ "swift", rev }));
    // No compiler: the earlier failure is tried again and gives its own line.
    network.parser_override = null;
    const fetches = network.fetches;
    const none = fixture.store.install_now(.swift);
    try testing.expect(network.fetches > fetches);
    const name = if (builtin.os.tag == .windows) "zig cc, clang" else "zig cc, clang, cc";
    const expected = try arena.print(
        "grammar swift: no C compiler found ({s}); install one to read these files with the " ++
            "grammar; the line finder reads its files",
        .{name},
    );
    try testing.expectEqualStrings(expected, none.failed);
    try testing.expect(!fixture.store.has_installed("swift"));
    // Good files and a compiler: installed with its query files, and the store says so.
    if (!have_zig(arena)) return error.SkipZigTest;
    compiler.mode = .real;
    try testing.expect(fixture.store.install_now(.swift) == .installed);
    const library_parts = [_][]const u8{ "swift", rev, Store.library_name(builtin.os.tag) };
    try testing.expect(try fixture.exists(arena, &library_parts));
    try testing.expect(try fixture.exists(arena, &.{ "swift", rev, "queries", "highlights.scm" }));
    try testing.expect(fixture.store.has_installed("swift"));
    // Installed: a second install is the loaded grammar, with no fetch.
    const installed_fetches = network.fetches;
    try testing.expect(fixture.store.install_now(.swift) == .installed);
    try testing.expectEqual(installed_fetches, network.fetches);
}

test "syntax store: a pinned grammar downloads, compiles with zig cc and loads" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    // skip: missing zig binary on PATH.
    if (!have_zig(arena)) return error.SkipZigTest;
    var network: FakeNetwork = .{};
    var compiler: FakeCompiler = .{ .mode = .real };
    var fixture: StoreFixture = undefined;
    try fixture.init(arena, network.network(), compiler.compiler());
    defer fixture.deinit();
    // Two older versions, the index naming one as the current and the other as the previous.
    for ([_][]const u8{ "older", "prev" }) |version| {
        const path = try std.fs.path.join(arena, &.{ fixture.root, "swift", version, "x" });
        try Io.Dir.cwd().createDirPath(testing.io, std.fs.path.dirname(path).?);
        try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = "" });
    }
    const index_path = try std.fs.path.join(arena, &.{ fixture.root, Store.INDEX_FILE });
    try Io.Dir.cwd().writeFile(
        testing.io,
        .{
            .sub_path = index_path,
            .data = "{\"langs\":{\"swift\":{\"version\":\"prev\",\"previous\":\"older\"}}}",
        },
    );
    const source = "{\n  \"point\": {\n    \"run\": 1\n  }\n}\n";
    const found = (try fixture.finder.finder().defs(arena, "a.swift", source)).?;
    try testing.expectEqualDeep(@as([]const Def, &.{
        .{ .name = "point", .kind = .variable, .first = 2, .last = 4 },
        .{
            .name = "run",
            .kind = .variable,
            .first = 3,
            .last = 3,
            .depth = 1,
            .parent = "point",
        },
    }), found);
    const rev = grammars.DOWNLOADS.get(.swift).rev;
    // The library is in <rev>, and no .tmp or .download folder is left.
    try testing.expect(try fixture.exists(arena, &.{
        "swift",
        rev,
        Store.library_name(builtin.os.tag),
    }));
    try testing.expect(
        !try fixture.exists(arena, &.{ "swift", try std.mem.concat(arena, u8, &.{ rev, ".tmp" }) }),
    );
    try testing.expect(
        !try fixture.exists(
            arena,
            &.{ "swift", try std.mem.concat(arena, u8, &.{ rev, ".download" }) },
        ),
    );
    // The index names <rev> and keeps the old current version as the previous one.
    const index = try Io.Dir.cwd().readFileAlloc(testing.io, index_path, arena, .limited(1 << 16));
    const expected = try arena.print(
        "\"swift\": {{\n      \"version\": \"{s}\",\n      \"previous\": \"prev\"\n    }}",
        .{rev},
    );
    try testing.expect(std.mem.find(u8, index, expected) != null);
    // The previous version stays; the older one is pruned.
    try testing.expect(try fixture.exists(arena, &.{ "swift", "prev" }));
    try testing.expect(!try fixture.exists(arena, &.{ "swift", "older" }));
    // The checked highlight query is in <rev>/queries; an installed grammar gets spans.
    try testing.expect(try fixture.exists(arena, &.{ "swift", rev, "queries", "highlights.scm" }));
    var highlighter: highlight.Highlighter = .init(testing.allocator, testing.io, &fixture.store);
    defer highlighter.deinit();
    var budget: highlight.Budget = .{};
    const spans = try highlighter.spans(
        arena,
        highlighter.grammar_of_path("a.swift").?,
        source,
        &budget,
    );
    const number = std.mem.find(u8, source, "1").?;
    var number_role: highlight.Role = .plain;
    for (spans) |span| {
        if (span.start == number) number_role = span.role;
    }
    try testing.expectEqual(highlight.Role.number, number_role);
}

test "syntax store: a user grammar of the same id wins over the pinned download" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    // skip: missing zig binary on PATH.
    if (!have_zig(arena)) return error.SkipZigTest;
    var network: FakeNetwork = .{};
    var compiler: FakeCompiler = .{ .mode = .real };
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const root = try std.fs.path.join(arena, &.{ base, "grammars" });
    // The user's swift grammar: local sources and queries that win over the pinned download.
    const local = try std.fs.path.join(arena, &.{ root, "swift", "local" });
    for (PINNED_TEST_FILES) |file| {
        const path = try std.fs.path.join(arena, &.{ local, file[0] });
        try Io.Dir.cwd().createDirPath(testing.io, std.fs.path.dirname(path).?);
        try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = file[1] });
    }
    const overrides = [_]Served{
        .{ "meta.json", "{\"grammar\":\"json\"}" },
        .{ "queries/outline.scm", "(pair value: (number) @name) @item\n" },
        .{ "queries/highlights.scm", "(number) @keyword\n" },
    };
    for (overrides) |file| {
        const path = try std.fs.path.join(arena, &.{ local, file[0] });
        try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = file[1] });
    }
    var store: Store = undefined;
    try store.init(
        .{
            .gpa = testing.allocator,
            .io = testing.io,
            .root = root,
            .network = network.network(),
            .compiler = compiler.compiler(),
        },
    );
    defer store.deinit();
    var finder_state: TreeFinder = .{ .io = testing.io, .store = &store };
    defer finder_state.deinit();
    const source = "{\n  \"name\": 42\n}\n";
    const found = (try finder_state.finder().defs(arena, "a.swift", source)).?;
    try testing.expectEqualDeep(
        @as([]const Def, &.{.{ .name = "42", .kind = .variable, .first = 2, .last = 2 }}),
        found,
    );
    // Nothing of the pinned download was fetched.
    try testing.expectEqual(@as(u32, 0), network.fetches);
    // The highlight query comes from the user's <id>/local/queries folder.
    var highlighter: highlight.Highlighter = .init(testing.allocator, testing.io, &store);
    defer highlighter.deinit();
    var budget: highlight.Budget = .{};
    const spans = try highlighter.spans(
        arena,
        highlighter.grammar_of_path("a.swift").?,
        source,
        &budget,
    );
    try testing.expectEqual(1, spans.len);
    try testing.expectEqual(highlight.Role.keyword, spans[0].role);
}

test "syntax metric: defs time on a 10k-line file, tree-sitter against the line finder" {
    if (!(testing.environ.containsUnempty(
        testing.allocator,
        "YMIR_SYNTAX_METRIC",
    ) catch false)) return error.SkipZigTest; // skip: YMIR_SYNTAX_METRIC env var not set.
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    // The source outlives the arena resets between runs.
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(testing.allocator);
    var index: u32 = 0;
    while (source.items.len == 0 or std.mem.count(u8, source.items, "\n") < 10_000) : (index += 1) {
        try source.print(
            testing.allocator,
            "pub fn f{d}(a: u32) u32 {{\n    // add one\n    const b = a + {d};\n    return " ++
                "b;\n}}\n\nconst S{d} = struct {{\n    x: u32,\n}};\n\n",
            .{ index, index, index },
        );
    }
    const runs = 5;
    var finder_state: TreeFinder = .{ .io = testing.io };
    defer finder_state.deinit();
    var tree_ns: u64 = std.math.maxInt(u64);
    var parse_ns: u64 = std.math.maxInt(u64);
    var match_ns: u64 = std.math.maxInt(u64);
    var line_ns: u64 = std.math.maxInt(u64);
    var tree_count: usize = 0;
    var line_count: usize = 0;
    for (0..runs) |_| {
        _ = state.reset(.retain_capacity);
        const begin = Io.Timestamp.now(testing.io, .awake);
        tree_count = (try finder_state.grammar_defs(
            state.allocator(),
            grammars.builtin_grammar(.zig),
            source.items,
        )).?.len;
        tree_ns = @min(
            tree_ns,
            @as(u64, @intCast(begin.untilNow(testing.io, .awake).toNanoseconds())),
        );
        // The parse alone: the rest of defs is the query matches and the nesting.
        const parse_begin = Io.Timestamp.now(testing.io, .awake);
        const parser = ts.ts_parser_new().?;
        _ = ts.ts_parser_set_language(parser, grammars.builtin_grammar(.zig).language);
        const tree = ts.ts_parser_parse_string(
            parser,
            null,
            source.items.ptr,
            @intCast(source.items.len),
        ).?;
        defer ts.ts_tree_delete(tree);
        ts.ts_parser_delete(parser);
        parse_ns = @min(
            parse_ns,
            @as(u64, @intCast(parse_begin.untilNow(testing.io, .awake).toNanoseconds())),
        );
        // The query matches alone, on that tree.
        const zig_grammar = grammars.builtin_grammar(.zig);
        var error_offset: u32 = 0;
        var error_type: ts.QueryError = .none;
        const query = ts.ts_query_new(
            zig_grammar.language,
            zig_grammar.outline.ptr,
            @intCast(zig_grammar.outline.len),
            &error_offset,
            &error_type,
        ).?;
        defer ts.ts_query_delete(query);
        const cursor = ts.ts_query_cursor_new().?;
        defer ts.ts_query_cursor_delete(cursor);
        const match_begin = Io.Timestamp.now(testing.io, .awake);
        ts.ts_query_cursor_exec(cursor, query, ts.ts_tree_root_node(tree));
        var match: ts.QueryMatch = undefined;
        while (ts.ts_query_cursor_next_match(cursor, &match)) {}
        match_ns = @min(
            match_ns,
            @as(u64, @intCast(match_begin.untilNow(testing.io, .awake).toNanoseconds())),
        );
        const middle = Io.Timestamp.now(testing.io, .awake);
        line_count = (try line_finder.defs(state.allocator(), .zig, source.items)).len;
        line_ns = @min(
            line_ns,
            @as(u64, @intCast(middle.untilNow(testing.io, .awake).toNanoseconds())),
        );
    }
    try metric.line("syntax metric: {d} lines; tree-sitter {d} defs in {d} us (parse alone {d} " ++
        "us, query matches alone {d} us); line finder {d} defs in {d} us (best of {d})", .{
        std.mem.count(u8, source.items, "\n"), tree_count, tree_ns / 1000, parse_ns / 1000,
        match_ns / 1000,                       line_count, line_ns / 1000, runs,
    });
    try testing.expect(tree_count >= line_count);
    // Per built-in grammar on its test sample: the outline query compile alone; the first defs
    // (parse, query compile, matches, nesting), on a new finder; and the best later defs, whose
    // query is cached.
    const SAMPLES = std.EnumArray(grammars.Builtin, []const u8).init(.{
        .lua = "local x = 1\nfunction M.greet(name)\n  return name\nend\n",
        .odin = "package x\nfoo :: proc() {}\n",
        .go = "package main\n\nfunc (s *S) Run() {\n}\n",
        .rust = "fn run() {}\n\nstruct Point {\n    x: u32,\n}\n",
        .cpp = "int run() { return 0; }\nclass Point {\n  int x;\n};\n",
        .java = "class Point {\n  void run() {\n  }\n}\n",
        .csharp = "class Point {\n  void Run() {\n  }\n}\n",
        .ruby = "class Point\n  def run\n  end\nend\n",
        .php = "<?php\nfunction run() {\n}\nclass Point {}\n",
        .zig = "const Point = struct {\n    x: u32,\n};\n",
        .yaml = "server:\n  port: 8080\n",
        .javascript = "function run() { return 1; }\n",
        .typescript = "function run(): number { return 1; }\n",
        .c = "struct Point {\n  int x;\n};\n",
        .python = "class Point:\n    def run(self):\n        pass\n",
        .json = "{\"name\": 1}\n",
        .markdown = "# Title\n\n## Part\n\nText.\n",
        .bash = "build() {\n  make\n}\n",
        .tsx = "function run() { return <div />; }\n",
        .toml = "[server]\nport = 1\n",
        .html = "<div><p>x</p></div>\n",
        .css = "a { color: red; }\n",
        .dockerfile = "FROM alpine\n",
        .make = "all:\n\techo hi\n",
        .gitignore = "*.o\n",
        .gitattributes = "*.txt text\n",
        .gitconfig = "[user]\n\tname = x\n",
    });
    inline for (comptime std.enums.values(grammars.Builtin)) |id| {
        const grammar = grammars.builtin_grammar(id);
        var query_ns: u64 = std.math.maxInt(u64);
        var best_ns: u64 = std.math.maxInt(u64);
        var first_ns: u64 = 0;
        var sample_finder: TreeFinder = .{ .io = testing.io };
        defer sample_finder.deinit();
        for (0..runs) |run| {
            const query_begin = Io.Timestamp.now(testing.io, .awake);
            var error_offset: u32 = 0;
            var error_type: ts.QueryError = .none;
            const query = ts.ts_query_new(
                grammar.language,
                grammar.outline.ptr,
                @intCast(grammar.outline.len),
                &error_offset,
                &error_type,
            ).?;
            ts.ts_query_delete(query);
            query_ns = @min(
                query_ns,
                @as(u64, @intCast(query_begin.untilNow(testing.io, .awake).toNanoseconds())),
            );
            _ = state.reset(.retain_capacity);
            const begin = Io.Timestamp.now(testing.io, .awake);
            _ = (try sample_finder.grammar_defs(state.allocator(), grammar, SAMPLES.get(id))).?;
            const elapsed: u64 = @intCast(begin.untilNow(testing.io, .awake).toNanoseconds());
            if (run == 0) first_ns = elapsed else best_ns = @min(best_ns, elapsed);
        }
        try metric.line(
            "syntax metric: {s} sample: first defs {d} us (query compile {d} us), later defs " ++
                "{d} us",
            .{ @tagName(id), first_ns / 1000, query_ns / 1000, best_ns / 1000 },
        );
    }
}

test "syntax census: the capability line tells the user's parser, outline query and rules" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var network: RefusedNetwork = .{};
    var compiler: FakeCompiler = .{ .mode = .none };
    var fixture: StoreFixture = undefined;
    try fixture.init_with(arena, network.network(), compiler.compiler(), false);
    defer fixture.deinit();
    const cwd = Io.Dir.cwd();
    // lua: only the user's outline query, so the built-in parser reads it.
    const lua = try std.fs.path.join(arena, &.{ fixture.root, "lua", "local" });
    try cwd.createDirPath(testing.io, try std.fs.path.join(arena, &.{ lua, "queries" }));
    try cwd.writeFile(testing.io, .{
        .sub_path = try std.fs.path.join(arena, &.{ lua, "queries", "outline.scm" }),
        .data = "",
    });
    // zig: an empty folder, so nothing of the user's reads it.
    const zig = try std.fs.path.join(arena, &.{ fixture.root, "zig", "local" });
    try cwd.createDirPath(testing.io, zig);
    // mylang: the user's parser source and outline query for .myl files.
    const mylang = try std.fs.path.join(arena, &.{ fixture.root, "mylang", "local" });
    try cwd.createDirPath(testing.io, try std.fs.path.join(arena, &.{ mylang, "queries" }));
    try cwd.createDirPath(testing.io, try std.fs.path.join(arena, &.{ mylang, "src" }));
    try cwd.writeFile(testing.io, .{
        .sub_path = try std.fs.path.join(arena, &.{ mylang, "meta.json" }),
        .data = "{\"extensions\":[\"myl\"]}",
    });
    try cwd.writeFile(testing.io, .{
        .sub_path = try std.fs.path.join(arena, &.{ mylang, "src", "parser.c" }),
        .data = "",
    });
    try cwd.writeFile(testing.io, .{
        .sub_path = try std.fs.path.join(arena, &.{ mylang, "queries", "outline.scm" }),
        .data = "",
    });
    fixture.store.deinit();
    try fixture.store.init(.{
        .gpa = testing.allocator,
        .io = testing.io,
        .root = fixture.root,
        .network = network.network(),
        .compiler = compiler.compiler(),
    });
    // The project's own import rule names the user's grammar.
    var project = testing.tmpDir(.{});
    defer project.cleanup();
    try project.dir.createDirPath(testing.io, ".ymir/syntax");
    try project.dir.writeFile(testing.io, .{
        .sub_path = ".ymir/syntax/imports.zon",
        .data = ".{ .languages = .{ .{ .lang = \"mylang\", .styles = .{.relative_path}, " ++
            ".separator = \"/\" } } }\n",
    });
    const project_root = try project.dir.realPathFileAlloc(testing.io, ".", arena);
    const taken = try census.count(arena, &.{
        "a.lua", "b.lua", "c.lua", "d.zig", "e.zig", "f.zig", "g.myl", "h.myl", "i.myl",
    });
    census.classify(taken.languages, &fixture.store);
    const config = try census.import_config_of(arena, testing.io, project_root);
    try testing.expect(config != null);
    census.mark_forms(taken.languages, &fixture.store, if (config) |*loaded| loaded else null);
    var buffer: [census.CAPABILITIES_BYTES_MAX]u8 = undefined;
    const line = census.format_capabilities(&buffer, taken);
    try testing.expect(std.mem.find(u8, line, "lua(custom outline)") != null);
    try testing.expect(std.mem.find(u8, line, "myl(local, custom outline)") != null);
    try testing.expect(std.mem.find(u8, line, "zig(") == null);
    try testing.expect(std.mem.find(u8, line, "myl") == std.mem.find(u8, line, "myl(local"));
    try testing.expect(std.mem.find(u8, line, "no imports") == null);
    try testing.expect(std.mem.find(u8, line, fixture.root) == null);
    try testing.expect(std.mem.find(u8, line, project_root) == null);
}

test "syntax census: a user grammar with no parser or a failed one is not installed" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var network: RefusedNetwork = .{};
    var compiler: FakeCompiler = .{ .mode = .failing };
    var fixture: StoreFixture = undefined;
    try fixture.init_with(arena, network.network(), compiler.compiler(), false);
    defer fixture.deinit();
    const cwd = Io.Dir.cwd();
    // swift: an empty user folder.
    const swift = try std.fs.path.join(arena, &.{ fixture.root, "swift", "local" });
    try cwd.createDirPath(testing.io, swift);
    // haskell: a meta.json and an outline query, but no parser.
    const haskell = try std.fs.path.join(arena, &.{ fixture.root, "haskell", "local" });
    try cwd.createDirPath(testing.io, try std.fs.path.join(arena, &.{ haskell, "queries" }));
    try cwd.writeFile(testing.io, .{
        .sub_path = try std.fs.path.join(arena, &.{ haskell, "meta.json" }),
        .data = "{\"extensions\":[\"hs\"]}",
    });
    try cwd.writeFile(testing.io, .{
        .sub_path = try std.fs.path.join(arena, &.{ haskell, "queries", "outline.scm" }),
        .data = "(function) @item\n",
    });
    fixture.store.deinit();
    try fixture.store.init(.{
        .gpa = testing.allocator,
        .io = testing.io,
        .root = fixture.root,
        .network = network.network(),
        .compiler = compiler.compiler(),
    });
    try testing.expect(!fixture.store.has_installed("swift"));
    try testing.expect(!fixture.store.has_installed("hs"));
    try testing.expect(!fixture.store.user_facts("hs").?.parser);
    try testing.expect(!fixture.store.user_facts("hs").?.custom_outline);
    const taken = try census.count(arena, &.{ "a.swift", "b.swift", "c.hs", "d.hs", "e.hs" });
    census.classify(taken.languages, &fixture.store);
    census.mark_forms(taken.languages, &fixture.store, null);
    var buffer: [census.CAPABILITIES_BYTES_MAX]u8 = undefined;
    const line = census.format_capabilities(&buffer, taken);
    try testing.expect(std.mem.find(u8, line, "AST:") == null);
    try testing.expect(std.mem.find(u8, line, "no outline") == null);
    try testing.expect(std.mem.find(u8, line, "hs") != null);
    // nim: the user's parser source fails to compile, so the slot fails and reads nothing.
    try fixture.put_user_grammar(arena);
    try testing.expect(fixture.store.user_facts("nim").?.parser);
    _ = try fixture.finder.finder().defs(arena, "a.nim", "{}\n");
    try testing.expect(!fixture.store.user_facts("nim").?.parser);
    try testing.expect(!fixture.store.has_installed("nim"));
}

test "syntax census: a refresh after a user grammar failed shows it no longer as AST" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var network: RefusedNetwork = .{};
    var compiler: FakeCompiler = .{ .mode = .failing };
    var fixture: StoreFixture = undefined;
    try fixture.init_with(arena, network.network(), compiler.compiler(), false);
    defer fixture.deinit();
    try fixture.put_user_grammar(arena);
    const nim_queries = try std.fs.path.join(arena, &.{ fixture.root, "nim", "local", "queries" });
    try Io.Dir.cwd().createDirPath(testing.io, nim_queries);
    try Io.Dir.cwd().writeFile(testing.io, .{
        .sub_path = try std.fs.path.join(arena, &.{ nim_queries, "outline.scm" }),
        .data = "(pair) @item\n",
    });
    var taken = try census.count(arena, &.{ "a.nim", "b.nim", "c.nim" });
    taken.refresh(&fixture.store);
    var buffer: [census.CAPABILITIES_BYTES_MAX]u8 = undefined;
    const before = census.format_capabilities(&buffer, taken);
    try testing.expectEqualStrings("AST: nim(local, custom outline); no imports: nim", before);
    // The compile fails at the first read: the slot is failed from now on.
    _ = try fixture.finder.finder().defs(arena, "a.nim", "{}\n");
    taken.refresh(&fixture.store);
    const after = census.format_capabilities(&buffer, taken);
    try testing.expect(std.mem.find(u8, after, "AST:") == null);
    try testing.expect(std.mem.find(u8, after, "no outline") == null);
    try testing.expectEqual(census.Status.unknown, taken.languages[0].status);
}
