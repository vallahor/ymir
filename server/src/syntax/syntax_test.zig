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
        .{ .name = "Run", .kind = .method, .first = 3, .last = 4 },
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
        .{ .name = "run", .kind = .method, .first = 2, .last = 3 },
    );
}

test "syntax builtin csharp: a method inside its class" {
    try expect_def(
        .csharp,
        "class Point {\n  void Run() {\n  }\n}\n",
        .{ .name = "Run", .kind = .method, .first = 2, .last = 3 },
    );
}

test "syntax builtin ruby: a method inside its class" {
    try expect_def(
        .ruby,
        "class Point\n  def run\n  end\nend\n",
        .{ .name = "run", .kind = .method, .first = 2, .last = 3 },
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
        .{ .name = "sum", .kind = .method, .first = 3, .last = 5 },
    );
}

test "syntax builtin zig: a struct constant is a struct" {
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
        .{ .name = "port", .kind = .section, .first = 2, .last = 2 },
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
    try testing.expectEqual(2, ts_defs.len);
    try testing.expectEqualStrings("TsName", ts_defs[0].name);
    try testing.expectEqual(.interface, ts_defs[0].kind);
    try testing.expectEqualStrings("value", ts_defs[1].name);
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

/// A network that serves the test copy of the json grammar (testdata/json), or other bytes.
const FakeNetwork = struct {
    fetches: u32 = 0,
    /// Serve these bytes for parser.c instead of the right ones.
    parser_override: ?[]const u8 = null,
    /// The file the first download was written to.
    first_path: []const u8 = "",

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
        _ = bytes_max;
        const fake: *FakeNetwork = @ptrCast(@alignCast(context));
        fake.fetches += 1;
        if (fake.fetches == 1) fake.first_path = try testing.allocator.dupe(u8, path);
        const data = (try serve(fake, url)) orelse return tool_failed(diagnostics, "404");
        _ = arena;
        Io.Dir.cwd().writeFile(
            testing.io,
            .{ .sub_path = path, .data = data },
        ) catch return tool_failed(diagnostics, "cannot write");
    }

    fn deinit(fake: *FakeNetwork) void {
        if (fake.first_path.len > 0) testing.allocator.free(fake.first_path);
    }

    fn serve(fake: *FakeNetwork, url: []const u8) Allocator.Error!?[]const u8 {
        const files = [_]struct { []const u8, []const u8 }{
            .{
                "/src/parser.c",
                fake.parser_override orelse @embedFile("testdata/json/src/parser.c"),
            },
            .{ "/src/tree_sitter/parser.h", @embedFile("testdata/json/src/tree_sitter/parser.h") },
            .{ "/src/tree_sitter/alloc.h", @embedFile("testdata/json/src/tree_sitter/alloc.h") },
            .{ "/src/tree_sitter/array.h", @embedFile("testdata/json/src/tree_sitter/array.h") },
            .{ "/queries/highlights.scm", @embedFile("testdata/json/queries/highlights.scm") },
            .{ "/LICENSE", @embedFile("testdata/json/LICENSE") },
            .{ "/queries/highlights.scm", @embedFile("testdata/json/queries/highlights.scm") },
        };
        for (files) |file| {
            if (std.mem.endsWith(u8, url, file[0])) return file[1];
        }
        return null;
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
        const result = std.process.run(
            arena,
            testing.io,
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

test "syntax store: auto_download is off by default; off, nothing starts and no folder is made; on, the install runs" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    // Off by default: the setting and the store option.
    try testing.expectEqualStrings(
        "\"off\"",
        @import("../settings/table.zig").find("auto_download").?.default,
    );
    try testing.expect(!(Store.Options{
        .gpa = testing.allocator,
        .io = testing.io,
        .root = "",
        .network = undefined,
        .compiler = undefined,
    }).auto_download);
    var network: FakeNetwork = .{};
    defer network.deinit();
    var compiler: FakeCompiler = .{ .mode = .failing };
    var fixture: StoreFixture = undefined;
    try fixture.init_with(arena, network.network(), compiler.compiler(), false);
    defer fixture.deinit();
    // Off: no download and no compile start, and no folder is made.
    try testing.expectEqual(@as(?grammars.Grammar, null), fixture.store.download_grammar(.json));
    _ = try fixture.finder.finder().defs(arena, "a.json", "{}\n");
    try testing.expectEqual(@as(u32, 0), network.fetches);
    try testing.expectEqual(@as(u32, 0), compiler.runs);
    try testing.expect(!try fixture.exists(arena, &.{"json"}));
    // The grammar shows as not installed: no coverage, and the Odin hint.
    try testing.expect(!fixture.store.has_installed("json"));
    try testing.expectEqualStrings(
        "json grammar is not installed; fix: ask the user to press Install for json on the " ++
            "grammar notice above the composer; line-based guesses do not establish symbol absence",
        fixture.finder.finder().note("a.json").?,
    );
    // The Install notice names it once, with its pinned version and extensions.
    const missing = try fixture.store.take_missing(arena);
    try testing.expectEqual(@as(usize, 1), missing.len);
    try testing.expectEqualStrings("json", missing[0].id);
    try testing.expectEqualStrings(grammars.DOWNLOADS.get(.json).rev, missing[0].version);
    try testing.expectEqualStrings("json", missing[0].extensions[0]);
    _ = try fixture.finder.finder().defs(arena, "b.json", "{}\n");
    try testing.expectEqual(@as(usize, 0), (try fixture.store.take_missing(arena)).len);
    // On: the install runs (the fake download, then the failing compile).
    fixture.store.set_auto_download(true);
    try testing.expectEqual(@as(?grammars.Grammar, null), fixture.store.download_grammar(.json));
    try testing.expect(network.fetches > 0);
    try testing.expectEqual(@as(u32, 1), compiler.runs);
}

test "syntax store: a download with a bad sha256 is refused and nothing is installed" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var network: FakeNetwork = .{ .parser_override = "int x;\n" };
    defer network.deinit();
    var compiler: FakeCompiler = .{ .mode = .failing };
    var fixture: StoreFixture = undefined;
    try fixture.init(arena, network.network(), compiler.compiler());
    defer fixture.deinit();
    try testing.expectEqual(@as(?grammars.Grammar, null), fixture.store.download_grammar(.json));
    try testing.expectEqualStrings(
        "grammar json: src/parser.c does not match its sha256; it is not installed; the line " ++
            "finder reads its files",
        fixture.finder.finder().note("a.json").?,
    );
    // The files were fetched into <rev>.download first.
    const rev = grammars.DOWNLOADS.get(.json).rev;
    const download = try std.fs.path.join(
        arena,
        &.{ fixture.root, "json", try std.mem.concat(arena, u8, &.{ rev, ".download" }) },
    );
    try testing.expect(std.mem.startsWith(u8, network.first_path, download));
    // Nothing compiled; no <rev> folder, and no .download or .tmp folder is left.
    try testing.expectEqual(@as(u32, 0), compiler.runs);
    try testing.expect(!try fixture.exists(arena, &.{ "json", rev }));
    try testing.expect(
        !try fixture.exists(
            arena,
            &.{ "json", try std.mem.concat(arena, u8, &.{ rev, ".download" }) },
        ),
    );
    try testing.expect(
        !try fixture.exists(arena, &.{ "json", try std.mem.concat(arena, u8, &.{ rev, ".tmp" }) }),
    );
}

test "syntax store: a cut download is refused; the grammar is not available" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const parser = @embedFile("testdata/json/src/parser.c");
    var network: FakeNetwork = .{ .parser_override = parser[0 .. parser.len / 2] };
    defer network.deinit();
    var compiler: FakeCompiler = .{ .mode = .failing };
    var fixture: StoreFixture = undefined;
    try fixture.init(arena, network.network(), compiler.compiler());
    defer fixture.deinit();
    try testing.expectEqual(@as(?grammars.Grammar, null), fixture.store.download_grammar(.json));
    try testing.expectEqual(@as(u32, 0), compiler.runs);
    try testing.expect(!fixture.store.has_installed("json"));
}

test "syntax store: a failed compile leaves no version folder; the compile writes only <rev>.tmp" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var network: FakeNetwork = .{};
    defer network.deinit();
    var compiler: FakeCompiler = .{ .mode = .failing };
    var fixture: StoreFixture = undefined;
    try fixture.init(arena, network.network(), compiler.compiler());
    defer fixture.deinit();
    try testing.expectEqual(@as(?grammars.Grammar, null), fixture.store.download_grammar(.json));
    const rev = grammars.DOWNLOADS.get(.json).rev;
    const temporary = try std.mem.concat(arena, u8, &.{ rev, ".tmp" });
    // The compile's one writable folder is <rev>.tmp, and its output is in it.
    try testing.expectEqualStrings(
        try std.fs.path.join(arena, &.{ fixture.root, "json", temporary }),
        compiler.writable[0..compiler.writable_len],
    );
    try testing.expect(compiler.output_in_writable);
    // No <rev> folder, no .tmp and no .download folder.
    try testing.expect(!try fixture.exists(arena, &.{ "json", rev }));
    try testing.expect(!try fixture.exists(arena, &.{ "json", temporary }));
    try testing.expect(
        !try fixture.exists(
            arena,
            &.{ "json", try std.mem.concat(arena, u8, &.{ rev, ".download" }) },
        ),
    );
    // A later install starts clean: it runs the compile again.
    var again: Store = undefined;
    try again.init(
        .{
            .gpa = testing.allocator,
            .io = testing.io,
            .root = fixture.root,
            .network = network.network(),
            .compiler = compiler.compiler(),
            .auto_download = true,
        },
    );
    defer again.deinit();
    try testing.expectEqual(@as(?grammars.Grammar, null), again.download_grammar(.json));
    try testing.expectEqual(@as(u32, 2), compiler.runs);
}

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

test "syntax store: only an installed grammar with an outline query counts as installed" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var network: FakeNetwork = .{};
    defer network.deinit();
    var compiler: FakeCompiler = .{ .mode = .none };
    var fixture: StoreFixture = undefined;
    try fixture.init(arena, network.network(), compiler.compiler());
    defer fixture.deinit();
    // Downloadable, not installed: no.
    try testing.expect(!fixture.store.has_installed("json"));
    // Its library in the store: yes, with nothing downloaded or loaded.
    const entry = grammars.DOWNLOADS.get(.json);
    const library = try std.fs.path.join(arena, &.{
        fixture.root,
        "json",
        entry.rev,
        Store.library_name(builtin.os.tag),
    });
    try Io.Dir.cwd().createDirPath(testing.io, std.fs.path.dirname(library).?);
    try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = library, .data = "" });
    try testing.expect(fixture.store.has_installed("json"));
    try testing.expectEqual(@as(u32, 0), network.fetches);
    // No grammar at all: no.
    try testing.expect(!fixture.store.has_installed("nim"));
}

test "syntax census: the status of each language: built in, installed, a user grammar, missing, unknown" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var network: FakeNetwork = .{};
    defer network.deinit();
    var compiler: FakeCompiler = .{ .mode = .none };
    var fixture: StoreFixture = undefined;
    try fixture.init_with(arena, network.network(), compiler.compiler(), false);
    defer fixture.deinit();
    // The json library is in the store; the user brings a nim grammar with its own query.
    const library = try std.fs.path.join(arena, &.{
        fixture.root,
        "json",
        grammars.DOWNLOADS.get(.json).rev,
        Store.library_name(builtin.os.tag),
    });
    try Io.Dir.cwd().createDirPath(testing.io, std.fs.path.dirname(library).?);
    try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = library, .data = "" });
    const local = try std.fs.path.join(arena, &.{ fixture.root, "nim", "local" });
    try Io.Dir.cwd().createDirPath(testing.io, try std.fs.path.join(arena, &.{ local, "queries" }));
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
        &.{ "a.zig", "b.json", "c.json", "d.c", "e.h", "f.nim", "g.md" },
    );
    census.classify(counted.languages, &fixture.store);
    const expected = [_]struct { []const u8, census.Status, u32 }{
        .{ "c", .missing, 2 },
        .{ "json", .installed, 2 },
        .{ "zig", .builtin, 1 },
        .{ "md", .unknown, 1 },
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
    try testing.expect(census.has_missing(counted.languages));
}

test "syntax store: no compiler gives one line and the line finder" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var network: FakeNetwork = .{};
    defer network.deinit();
    var compiler: FakeCompiler = .{ .mode = .none };
    var fixture: StoreFixture = undefined;
    try fixture.init(arena, network.network(), compiler.compiler());
    defer fixture.deinit();
    const source = "int add(int a, int b)\n{\n  return a + b;\n}\n";
    var lines: line_finder.LineFinder = .{};
    try testing.expectEqualDeep(
        (try lines.finder().defs(arena, "a.json", source)),
        try fixture.finder.finder().defs(arena, "a.json", source),
    );
    const name = if (builtin.os.tag == .windows) "zig cc, clang" else "zig cc, clang, cc";
    const expected = try arena.print(
        "grammar json: no C compiler found ({s}); install one to read these files with the " ++
            "grammar; the line finder reads its files",
        .{name},
    );
    try testing.expectEqualStrings(expected, fixture.finder.finder().note("b.json").?);
}

test "syntax store: a failed compile gives its first line and the line finder" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var network: FakeNetwork = .{};
    defer network.deinit();
    var compiler: FakeCompiler = .{ .mode = .failing };
    var fixture: StoreFixture = undefined;
    try fixture.init(arena, network.network(), compiler.compiler());
    defer fixture.deinit();
    _ = try fixture.finder.finder().defs(arena, "a.json", "{\"a\": 1}\n");
    try testing.expectEqualStrings(
        "grammar json: compile with zig failed: parser.c:1:1: error: expected identifier; the " ++
            "line finder reads its files",
        fixture.finder.finder().note("a.json").?,
    );
}

test "syntax store: a failure is kept, so the next file starts no second install" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var network: FakeNetwork = .{};
    defer network.deinit();
    var compiler: FakeCompiler = .{ .mode = .failing };
    var fixture: StoreFixture = undefined;
    try fixture.init(arena, network.network(), compiler.compiler());
    defer fixture.deinit();
    _ = try fixture.finder.finder().defs(arena, "a.json", "{}\n");
    _ = try fixture.finder.finder().defs(arena, "b.json", "{}\n");
    try testing.expectEqual(@as(u32, 1), compiler.runs);
}

test "syntax install_now: a user install with a good file, a bad sha and no compiler" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var network: FakeNetwork = .{ .parser_override = "int x;\n" };
    defer network.deinit();
    var compiler: FakeCompiler = .{ .mode = .none };
    var fixture: StoreFixture = undefined;
    // auto_download off: the user's install runs all the same.
    try fixture.init_with(arena, network.network(), compiler.compiler(), false);
    defer fixture.deinit();
    const rev = grammars.DOWNLOADS.get(.json).rev;
    // A bad sha: refused, with its one line; nothing compiles and no version folder stays.
    const bad = fixture.store.install_now(.json);
    try testing.expectEqualStrings(
        "grammar json: src/parser.c does not match its sha256; it is not installed; " ++
            "the line finder reads its files",
        bad.failed,
    );
    try testing.expectEqual(@as(u32, 0), compiler.runs);
    try testing.expect(!try fixture.exists(arena, &.{ "json", rev }));
    // No compiler: the earlier failure is tried again and gives its own line.
    network.parser_override = null;
    const fetches = network.fetches;
    const none = fixture.store.install_now(.json);
    try testing.expect(network.fetches > fetches);
    const name = if (builtin.os.tag == .windows) "zig cc, clang" else "zig cc, clang, cc";
    const expected = try arena.print(
        "grammar json: no C compiler found ({s}); install one to read these files with the " ++
            "grammar; the line finder reads its files",
        .{name},
    );
    try testing.expectEqualStrings(expected, none.failed);
    try testing.expect(!fixture.store.has_installed("json"));
    // Good files and a compiler: installed with its query files, and the store says so.
    if (!have_zig(arena)) return error.SkipZigTest;
    compiler.mode = .real;
    try testing.expect(fixture.store.install_now(.json) == .installed);
    const library_parts = [_][]const u8{ "json", rev, Store.library_name(builtin.os.tag) };
    try testing.expect(try fixture.exists(arena, &library_parts));
    try testing.expect(try fixture.exists(arena, &.{ "json", rev, "queries", "highlights.scm" }));
    try testing.expect(fixture.store.has_installed("json"));
    // Installed: a second install is the loaded grammar, with no fetch.
    const installed_fetches = network.fetches;
    try testing.expect(fixture.store.install_now(.json) == .installed);
    try testing.expectEqual(installed_fetches, network.fetches);
}

/// `zig` on the PATH, for the tests that compile a real grammar.
fn have_zig(arena: Allocator) bool {
    const result = std.process.run(
        arena,
        testing.io,
        .{ .argv = &.{ "zig", "version" } },
    ) catch return false;
    return result.term == .exited and result.term.exited == 0;
}

test "syntax store: a pinned grammar downloads, compiles with zig cc and loads" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    if (!have_zig(arena)) return error.SkipZigTest;
    var network: FakeNetwork = .{};
    defer network.deinit();
    var compiler: FakeCompiler = .{ .mode = .real };
    var fixture: StoreFixture = undefined;
    try fixture.init(arena, network.network(), compiler.compiler());
    defer fixture.deinit();
    // Two older versions, the index naming one as the current and the other as the previous.
    for ([_][]const u8{ "older", "prev" }) |version| {
        const path = try std.fs.path.join(arena, &.{ fixture.root, "json", version, "x" });
        try Io.Dir.cwd().createDirPath(testing.io, std.fs.path.dirname(path).?);
        try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = "" });
    }
    const index_path = try std.fs.path.join(arena, &.{ fixture.root, Store.INDEX_FILE });
    try Io.Dir.cwd().writeFile(
        testing.io,
        .{
            .sub_path = index_path,
            .data = "{\"langs\":{\"json\":{\"version\":\"prev\",\"previous\":\"older\"}}}",
        },
    );
    const found = (try fixture.finder.finder().defs(arena, "a.json", "{\n  \"name\": 1\n}\n")).?;
    try testing.expectEqualDeep(
        @as([]const Def, &.{.{ .name = "name", .kind = .variable, .first = 2, .last = 2 }}),
        found,
    );
    const rev = grammars.DOWNLOADS.get(.json).rev;
    // The library is in <rev>, and no .tmp or .download folder is left.
    try testing.expect(try fixture.exists(arena, &.{
        "json",
        rev,
        Store.library_name(builtin.os.tag),
    }));
    try testing.expect(
        !try fixture.exists(arena, &.{ "json", try std.mem.concat(arena, u8, &.{ rev, ".tmp" }) }),
    );
    try testing.expect(
        !try fixture.exists(
            arena,
            &.{ "json", try std.mem.concat(arena, u8, &.{ rev, ".download" }) },
        ),
    );
    // The index names <rev> and keeps the old current version as the previous one.
    const index = try Io.Dir.cwd().readFileAlloc(testing.io, index_path, arena, .limited(1 << 16));
    const expected = try arena.print(
        "\"json\": {{\n      \"version\": \"{s}\",\n      \"previous\": \"prev\"\n    }}",
        .{rev},
    );
    try testing.expect(std.mem.find(u8, index, expected) != null);
    // The previous version stays; the older one is pruned.
    try testing.expect(try fixture.exists(arena, &.{ "json", "prev" }));
    try testing.expect(!try fixture.exists(arena, &.{ "json", "older" }));
    // The checked highlight query is in <rev>/queries; an installed grammar gets spans.
    try testing.expect(try fixture.exists(arena, &.{ "json", rev, "queries", "highlights.scm" }));
    var highlighter: highlight.Highlighter = .init(testing.allocator, testing.io, &fixture.store);
    defer highlighter.deinit();
    const source = "{\n  \"name\": 1\n}\n";
    var budget: highlight.Budget = .{};
    const spans = try highlighter.spans(
        arena,
        highlighter.grammar_of_path("a.json").?,
        source,
        &budget,
    );
    try testing.expect(spans.len > 0);
    const number = std.mem.findScalar(u8, source, '1').?;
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
    if (!have_zig(arena)) return error.SkipZigTest;
    var network: FakeNetwork = .{};
    defer network.deinit();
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

test "syntax metric: defs time on a 10k-line file, tree-sitter against the line finder" {
    if (!(testing.environ.containsUnempty(
        testing.allocator,
        "YMIR_SYNTAX_METRIC",
    ) catch false)) return error.SkipZigTest;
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
