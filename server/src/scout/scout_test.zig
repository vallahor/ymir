//! Scout tests over a file tree in memory and the tree-sitter finder (the line finder for the
//! files no grammar reads).
const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const tree_module = @import("tree.zig");
const query = @import("query.zig");
const render = @import("render.zig");
const packet_module = @import("packet.zig");
const TreeFinder = @import("../syntax/tree_finder.zig");

const File = struct { path: []const u8, data: []const u8 };

/// A tree of files in memory; folders are the path prefixes of the files.
const MemoryTree = struct {
    files: []const File,

    const VTABLE: tree_module.Tree.VTable = .{ .kind = kind, .list = list, .read = read };

    fn tree(memory: *MemoryTree) tree_module.Tree {
        return .{ .context = memory, .vtable = &VTABLE };
    }

    fn inside(path: []const u8, dir: []const u8) ?[]const u8 {
        if (std.mem.eql(u8, dir, ".")) return path;
        if (path.len > dir.len and std.mem.startsWith(
            u8,
            path,
            dir,
        ) and path[dir.len] == '/') return path[dir.len + 1 ..];
        return null;
    }

    fn kind(context: *anyopaque, path: []const u8) ?tree_module.Kind {
        const memory: *MemoryTree = @ptrCast(@alignCast(context));
        if (std.mem.eql(u8, path, ".")) return .directory;
        for (memory.files) |f| {
            if (std.mem.eql(u8, f.path, path)) return .file;
            if (inside(f.path, path) != null) return .directory;
        }
        return null;
    }

    fn list(
        context: *anyopaque,
        arena: Allocator,
        path: []const u8,
    ) Allocator.Error![]const tree_module.Entry {
        const memory: *MemoryTree = @ptrCast(@alignCast(context));
        var out: std.ArrayList(tree_module.Entry) = .empty;
        for (memory.files) |f| {
            const rest = inside(f.path, path) orelse continue;
            const cut = std.mem.findScalar(u8, rest, '/');
            const name = if (cut) |c| rest[0..c] else rest;
            const entry_kind: tree_module.Kind = if (cut == null) .file else .directory;
            var seen = false;
            for (out.items) |e| seen = seen or std.mem.eql(u8, e.name, name);
            if (!seen) try out.append(arena, .{ .name = name, .kind = entry_kind });
        }
        return out.items;
    }

    fn read(
        context: *anyopaque,
        arena: Allocator,
        path: []const u8,
        bytes_max: u32,
    ) Allocator.Error!tree_module.Read {
        _ = arena;
        const memory: *MemoryTree = @ptrCast(@alignCast(context));
        for (memory.files) |f| {
            if (!std.mem.eql(u8, f.path, path)) continue;
            if (f.data.len > bytes_max) return .{ .too_big = true };
            return .{ .data = f.data };
        }
        return .{ .missing = true };
    }
};

const FILES = [_]File{
    .{ .path = "README.md", .data = "# Demo\n\nA small project.\n" },
    .{ .path = "src/main.zig", .data =
    \\const std = @import("std");
    \\
    \\pub fn main() void {
    \\    helper(1);
    \\}
    \\
    \\fn helper(n: u32) void {
    \\    // helper is called by main
    \\    _ = n;
    \\}
    \\
    },
    .{ .path = "src/util.zig", .data =
    \\pub fn twice(n: u32) u32 {
    \\    return n * 2;
    \\}
    \\
    \\pub fn use() u32 {
    \\    return twice(3);
    \\}
    \\
    },
    .{ .path = "src/util_test.zig", .data = "test \"twice\" {\n    _ = twice(1);\n}\n" },
    .{ .path = ".git/config", .data = "twice\n" },
};

const Run = struct {
    text: []const u8,
    result: query.Result,
};

/// Parses `request`, runs it over the tree and renders it; a parse or run failure fails the
/// test with its text.
fn run(arena: Allocator, files: []const File, request: []const u8, bounds: query.Bounds) !Run {
    var memory: MemoryTree = .{ .files = files };
    var finder_state: TreeFinder = .{ .io = testing.io };
    defer finder_state.deinit();
    const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, request, .{});
    const parsed = switch (try query.parse(arena, value)) {
        .request => |r| r,
        .failure => |f| {
            std.debug.print("parse failure: {s}\n", .{f});
            return error.TestUnexpectedResult;
        },
    };
    const result = switch (try query.run(
        arena,
        memory.tree(),
        finder_state.finder(),
        parsed,
        bounds,
        null,
    )) {
        .packet => |p| p,
        .failure => |f| {
            std.debug.print("run failure: {s}\n", .{f});
            return error.TestUnexpectedResult;
        },
    };
    return .{ .text = try render.render(arena, &result.packet, value), .result = result };
}

fn parse_failure(arena: Allocator, request: []const u8) ![]const u8 {
    const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, request, .{});
    return switch (try query.parse(arena, value)) {
        .request => error.TestUnexpectedResult,
        .failure => |f| f,
    };
}

test "scout query: the request is checked before any file is read" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    try testing.expectEqualStrings(
        "composed scout requires explicit path or paths",
        try parse_failure(arena,
            \\{"queries":[{"id":"a","op":"orient"}]}
        ),
    );
    try testing.expectEqualStrings("queries must contain 1..8 objects", try parse_failure(arena,
        \\{"path":".","queries":[{"id":"1","op":"orient"},{"id":"2","op":"orient"},{"id":"3","op":"orient"},{"id":"4","op":"orient"},{"id":"5","op":"orient"},{"id":"6","op":"orient"},{"id":"7","op":"orient"},{"id":"8","op":"orient"},{"id":"9","op":"orient"}]}
    ));
    try testing.expectEqualStrings("paths must contain 1..4 roots", try parse_failure(arena,
        \\{"paths":["a","b","c","d","e"],"queries":[{"id":"a","op":"orient"}]}
    ));
    try testing.expectEqualStrings("scout path must be inside the project", try parse_failure(arena,
        \\{"path":"../x","queries":[{"id":"a","op":"orient"}]}
    ));
    try testing.expectStringStartsWith(try parse_failure(arena,
        \\{"path":".","queries":[{"id":"a","op":"nope"}]}
    ), "unknown query op \"nope\"");
    try testing.expectStringStartsWith(try parse_failure(arena,
        \\{"path":".","queries":[{"id":"b","op":"body","from":"a"}]}
    ), "from=\"a\" names no earlier query");
    try testing.expectStringStartsWith(try parse_failure(arena,
        \\{"path":".","queries":[{"id":"a","op":"occurrences","pattern":"x","glob":"*.zig"}]}
    ), "query field \"glob\" is unsupported");
    try testing.expectEqualStrings("query path exceeds explicit roots", try parse_failure(arena,
        \\{"path":"src","queries":[{"id":"a","op":"files","path":"docs"}]}
    ));
    try testing.expectEqualStrings("operation requires symbol or from", try parse_failure(arena,
        \\{"path":".","queries":[{"id":"a","op":"body"}]}
    ));
    try testing.expectEqualStrings("duplicate query id", try parse_failure(arena,
        \\{"path":".","queries":[{"id":"a","op":"orient"},{"id":"a","op":"files"}]}
    ));
}

test "scout query: symbols list identities and a full body is numbered source" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const out = try run(arena, &FILES,
        \\{"path":"src","view":"full","queries":[{"id":"s","op":"symbols","path":"src/util.zig"},{"id":"b","op":"body","symbol":"helper"}]}
    , .{});
    try testing.expectStringStartsWith(out.text, "s (symbols): ok\n");
    try testing.expect(
        std.mem.find(
            u8,
            out.text,
            "  \"src/util.zig\"[2]{lines,kind,name}:\n    1-3,function,twice\n    " ++
                "5-7,function,use\n",
        ) != null,
    );
    try testing.expect(std.mem.find(u8, out.text, "b (body): ok\n") != null);
    try testing.expect(std.mem.find(u8, out.text, "function helper:7-10\n") != null);
    try testing.expect(std.mem.find(u8, out.text, "7: fn helper(n: u32) void {\n") != null);
    try testing.expectEqual(@as(usize, 2), out.result.files.len);
}

test "scout query: occurrences hide test files and hidden folders, and name the enclosing definition" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const out = try run(arena, &FILES,
        \\{"path":".","queries":[{"id":"h","op":"occurrences","pattern":"twice"}]}
    , .{});
    const q = out.result.packet.queries.items[0];
    try testing.expectEqual(@as(u32, 2), q.hits);
    try testing.expectEqual(@as(usize, 1), q.tests.items.len);
    try testing.expectEqualStrings("src/util_test.zig", q.tests.items[0].path);
    try testing.expect(
        std.mem.find(
            u8,
            out.text,
            "h (occurrences): ok; 2 hits in 1 file; +2 in test files\n",
        ) != null,
    );
    try testing.expect(
        std.mem.find(
            u8,
            out.text,
            "{line,enclosing,text:raw}:\n    1,twice,pub fn twice(n: u32) u32 " ++
                "{\n    6,use,return twice(3);\n",
        ) != null,
    );
    try testing.expect(
        std.mem.find(
            u8,
            out.text,
            "test files (rows hidden; path= one to see them): src/util_test.zig 2\n",
        ) != null,
    );
    // A pattern that names a test shows the test rows.
    const named = try run(arena, &FILES,
        \\{"path":".","queries":[{"id":"h","op":"occurrences","pattern":"test"}]}
    , .{});
    try testing.expectEqual(@as(usize, 0), named.result.packet.queries.items[0].tests.items.len);
}

test "scout query: a literal hit in a doc comment names the declaration below it" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const out = try run(state.allocator(), &.{.{ .path = "main.go", .data =
        \\package main
        \\
        \\// parse_args reads the flags.
        \\func parse_args() int { return 0 }
    }},
        \\{"path":".","queries":[{"id":"h","op":"occurrences","pattern":"parse_args"}]}
    , .{});
    const query_result = out.result.packet.queries.items[0];
    try testing.expectEqual(@as(u32, 2), query_result.hits);
    try testing.expect(std.mem.find(
        u8,
        out.text,
        "    3,parse_args,// parse_args reads the flags.\n" ++
            "    4,,func parse_args() int { return 0 }\n",
    ) != null);
}

test "scout query: a body from occurrences takes the enclosing definitions of the hits" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const out = try run(arena, &FILES,
        \\{"path":"src","view":"full","queries":[{"id":"h","op":"occurrences","pattern":"helper(1)"},{"id":"b","op":"body","from":"h"}]}
    , .{});
    const b = out.result.packet.queries.items[1];
    try testing.expectEqual(packet_module.Status.ok, b.status);
    try testing.expectEqualStrings("main", b.groups.items[0].symbols.items[0].name);
    try testing.expect(std.mem.find(u8, out.text, "4:     helper(1);\n") != null);
}

test "scout query: a grammar the line finder does not know gives the symbols of its files" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const files = [_]File{
        .{
            .path = "src/Point.java",
            .data = "class Point {\n  int sum() {\n    return 1;\n  }\n}\n",
        },
    };
    const out = try run(arena, &files,
        \\{"path":"src","queries":[{"id":"s","op":"symbols","path":"src/Point.java"}]}
    , .{});
    try testing.expect(std.mem.find(u8, out.text, "1-5,class,Point\n") != null);
    try testing.expect(std.mem.find(u8, out.text, "2-4,method,sum\n") != null);
}

test "scout query: references list the uses of one definition, comments left out" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const out = try run(arena, &FILES,
        \\{"path":"src","queries":[{"id":"r","op":"references","symbol":"helper"}]}
    , .{});
    const r = out.result.packet.queries.items[0];
    try testing.expectEqual(packet_module.Status.ok, r.status);
    try testing.expectEqualStrings("helper", r.seed.?.name);
    try testing.expectEqual(@as(usize, 1), r.groups.items[0].ranges.items.len);
    try testing.expectEqual(@as(u32, 4), r.groups.items[0].ranges.items[0].first);
    try testing.expect(
        std.mem.find(u8, out.text, "  Uses of function helper (src/main.zig:7-10).\n") != null,
    );
    // No language server seam: the unavailable row.
    try testing.expect(
        std.mem.find(
            u8,
            out.text,
            "  [LSP src/main.zig: unavailable; no native LSP callback; lexical evidence only; ",
        ) != null,
    );
    // Two definitions with one name are ambiguous.
    const twin = [_]File{
        .{ .path = "a.zig", .data = "fn same() void {}\n" },
        .{ .path = "b.zig", .data = "fn same() void {}\n" },
    };
    const ambiguous = try run(arena, &twin,
        \\{"path":".","queries":[{"id":"r","op":"references","symbol":"same"}]}
    , .{});
    try testing.expectEqual(
        packet_module.Status.ambiguous,
        ambiguous.result.packet.queries.items[0].status,
    );
}

test "scout query: orient shows folders, files and the head of a readme; files match a path part" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const out = try run(arena, &FILES,
        \\{"path":".","queries":[{"id":"o","op":"orient"},{"id":"f","op":"files","pattern":"util"}]}
    , .{});
    const o = out.result.packet.queries.items[0];
    try testing.expectEqualStrings("README.md", o.groups.items[0].path);
    try testing.expectEqualStrings(
        "# Demo\n\nA small project.",
        o.groups.items[0].ranges.items[0].text,
    );
    for (o.groups.items) |g| try testing.expect(!std.mem.startsWith(u8, g.path, ".git"));
    const f = out.result.packet.queries.items[1];
    try testing.expectEqual(@as(usize, 2), f.groups.items.len);
    try testing.expectEqual(@as(u32, 4), f.searched);
}

test "scout query: bounds stop a scan, mark it partial and name the bound" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const entries = try run(arena, &FILES,
        \\{"path":".","queries":[{"id":"h","op":"occurrences","pattern":"nothing here"}]}
    , .{ .entries_max = 2 });
    const q = entries.result.packet.queries.items[0];
    try testing.expect(q.partial);
    try testing.expect(q.stop.entries);
    try testing.expect(std.mem.find(u8, entries.text, "  Stopped: entry bound;") != null);
    const size = try run(arena, &FILES,
        \\{"path":"src","queries":[{"id":"s","op":"symbols","symbol":"twice"}]}
    , .{ .file_bytes_max = 40 });
    try testing.expect(size.result.packet.queries.items[0].stop.source_size);
    const parses = try run(arena, &FILES,
        \\{"path":"src","queries":[{"id":"s","op":"symbols"}]}
    , .{ .parses_max = 1 });
    try testing.expect(parses.result.packet.queries.items[0].stop.parses);
}

test "scout query: hits past the byte share page with a runnable continuation" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var data: std.ArrayList(u8) = .empty;
    for (0..200) |i| try data.print(arena, "const value_{d} = 1; // marker\n", .{i});
    const files = [_]File{.{ .path = "big.zig", .data = data.items }};
    const out = try run(arena, &files,
        \\{"path":".","queries":[{"id":"h","op":"occurrences","pattern":"marker","limit":128}]}
    , .{ .packet_bytes_max = 4096 });
    const q = out.result.packet.queries.items[0];
    try testing.expect(q.more);
    try testing.expect(q.next > 0 and q.next < 128);
    try testing.expectEqual(@as(u32, 200), q.hits);
    try testing.expect(
        std.mem.find(
            u8,
            out.text,
            "  Continuation: tools.scout{path=\".\",queries={{id=\"h\",limit=128,offset=",
        ) != null,
    );
}

test "scout render: labels are quoted only when they need it" {
    var buffer: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try render.label(&w, "plain/path.zig");
    try render.label(&w, " a\"b");
    try testing.expectEqualStrings("plain/path.zig\" a\\\"b\"", w.buffered());
}

const tool = @import("tool.zig");
const Store = @import("store.zig");
const catalog_module = @import("../codemode/catalog.zig");
const codemode = @import("../codemode/codemode.zig");

/// A catalog with no tools: the scout catalog adds the only one.
const EmptyCatalog = struct {
    const VTABLE: catalog_module.Catalog.VTable = .{ .list = list, .start = start, .wait = wait };

    fn catalog(empty: *EmptyCatalog) catalog_module.Catalog {
        return .{ .context = empty, .vtable = &VTABLE };
    }

    fn list(_: *anyopaque) []const catalog_module.Tool {
        return &.{};
    }

    fn start(
        _: *anyopaque,
        _: []const u8,
        _: []const u8,
        _: bool,
        _: *const std.atomic.Value(bool),
    ) catalog_module.StartError!catalog_module.CallId {
        return error.UnknownTool;
    }

    fn wait(_: *anyopaque, _: catalog_module.CallId, _: Allocator) error{
        OutOfMemory,
    }!catalog_module.Result {
        unreachable;
    }
};

test "scout tool: a result starts with its recall id; recall checks the session and the files" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var files = FILES;
    var memory: MemoryTree = .{ .files = &files };
    var finder_state: TreeFinder = .{ .io = testing.io };
    defer finder_state.deinit();
    var store: Store = .init(testing.allocator, "ab".*);
    defer store.deinit();
    var scout: tool.Scout = .{
        .io = testing.io,
        .tree = memory.tree(),
        .finder = finder_state.finder(),
        .store = &store,
        .session = "s1",
    };
    const first = try scout.call(arena,
        \\{"path":"src","view":"full","queries":[{"id":"b","op":"body","symbol":"use"}]}
    , false);
    try testing.expect(!first.failed);
    try testing.expectStringStartsWith(
        first.text,
        "Evidence s1-ab (src); recall: tools.scout{recall=\"s1-ab\"}\nb (body): ok\n",
    );
    const again = try scout.call(arena, "{\"recall\":\"s1-ab\"}", false);
    try testing.expectStringStartsWith(
        again.text,
        "Evidence s1-ab recalled, not rerun (scope: src; stored 0 min ago).\nSource: unchanged " ++
            "since (1 file checked).\nb (body): ok\n",
    );
    files[2].data = "pub fn twice(n: u32) u32 {\n    return n + n;\n}\n";
    const stale = try scout.call(arena, "{\"recall\":\"s1-ab\"}", false);
    try testing.expect(
        std.mem.find(
            u8,
            stale.text,
            "Source: changed or unreadable since: src/util.zig. Rerun the query",
        ) != null,
    );
    try testing.expect(std.mem.find(u8, stale.text, "return twice(3);") != null);
    scout.session = "s2";
    const other = try scout.call(arena, "{\"recall\":\"s1-ab\"}", false);
    try testing.expect(other.failed);
    try testing.expectEqualStrings("scout id belongs to another session or worktree", other.text);
    const mixed = try scout.call(arena, "{\"recall\":\"s1-ab\",\"path\":\"src\"}", false);
    try testing.expectStringStartsWith(mixed.text, "recall takes only recall=<id>");
    // json=true gives the packet as JSON and stores nothing.
    const raw = try scout.call(arena,
        \\{"path":"src","json":true,"queries":[{"id":"s","op":"symbols","symbol":"twice"}]}
    , false);
    try testing.expectStringStartsWith(
        raw.text,
        "{\"queries\":[{\"id\":\"s\",\"op\":\"symbols\",\"status\":\"ok\"",
    );
}

test "scout tool: codemode calls scout through the scout catalog, text and structured" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var memory: MemoryTree = .{ .files = &FILES };
    var finder_state: TreeFinder = .{ .io = testing.io };
    defer finder_state.deinit();
    var store: Store = .init(testing.allocator, "cd".*);
    defer store.deinit();
    var scout: tool.Scout = .{
        .io = testing.io,
        .tree = memory.tree(),
        .finder = finder_state.finder(),
        .store = &store,
        .session = "s1",
    };
    var empty: EmptyCatalog = .{};
    var scout_catalog = try tool.ScoutCatalog.init(testing.allocator, empty.catalog(), &scout);
    defer scout_catalog.deinit();
    var stop: std.atomic.Value(bool) = .init(false);
    const result = try codemode.run(testing.allocator, arena, scout_catalog.catalog(),
        \\local r = tools.scout({path="src",queries={{id="s",op="symbols",symbol="twice"}}},{structured=true})
        \\text(r.queries[1].status .. " " .. r.queries[1].groups[1].symbols[1].name .. " " .. r.recall)
        \\text(tools.scout{recall=r.recall})
    , .{ .stop = &stop });
    try testing.expect(!result.failed);
    try testing.expect(std.mem.find(u8, result.text, "ok twice s1-cd\n") != null);
    try testing.expect(
        std.mem.find(u8, result.text, "Evidence s1-cd recalled, not rerun (scope: src;") != null,
    );
}
