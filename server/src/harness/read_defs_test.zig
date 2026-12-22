//! Tests for harness read_defs (extracted from read_defs.zig).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const read_defs = @import("read_defs.zig");
const catalog = @import("catalog.zig");
const files = @import("files.zig");
const finder_module = @import("../scout/finder.zig");
const TreeFinder = @import("../syntax/tree_finder.zig");

const Def = finder_module.Def;
const DefKind = finder_module.DefKind;
const Finder = finder_module;
const Result = catalog.Result;
const Args = files.Args;
const CANDIDATES_MAX = read_defs.CANDIDATES_MAX;
const OUTLINE_FILES_MAX = read_defs.OUTLINE_FILES_MAX;
const EAGER_FILE_BYTES_MAX = read_defs.EAGER_FILE_BYTES_MAX;
const signature = read_defs.signature;
const innermost = read_defs.innermost;
const read = read_defs.read;
const read_mention = read_defs.read_mention;
const REFS_FILE_BYTES_MAX = read_defs.REFS_FILE_BYTES_MAX;
const RefsSkip = read_defs.RefsSkip;
const refs_skip = read_defs.refs_skip;
const enclosing = read_defs.enclosing;

const testing = std.testing;

const Fixture = struct {
    tmp: testing.TmpDir,
    root_buffer: [Io.Dir.max_path_bytes]u8 = undefined,
    context: files.Context = undefined,
    trees: TreeFinder,
    arena_state: std.heap.ArenaAllocator,

    fn init(fixture: *Fixture) !void {
        fixture.* = .{
            .tmp = testing.tmpDir(.{}),
            .trees = .{ .io = testing.io },
            .arena_state = .init(testing.allocator),
        };
        const length = try fixture.tmp.dir.realPath(testing.io, &fixture.root_buffer);
        fixture.context = .{
            .io = testing.io,
            .root = fixture.root_buffer[0..length],
            .finder = fixture.trees.finder(),
        };
        try fixture.put("src/a.zig",
            \\const std = @import("std");
            \\
            \\pub fn run(a: u32) u32 {
            \\    return a + 1;
            \\}
            \\
            \\const S = struct {
            \\    fn go() u32 {
            \\        return run(1);
            \\    }
            \\};
            \\
        );
        try fixture.put("src/b.zig", "fn caller() void {\n    _ = run(2);\n}\n");
    }

    fn deinit(fixture: *Fixture) void {
        fixture.arena_state.deinit();
        fixture.trees.deinit();
        fixture.tmp.cleanup();
    }

    const Tool = fn (Allocator, *const files.Context, Args, bool) Allocator.Error!Result;

    fn call(
        fixture: *Fixture,
        comptime tool: Tool,
        args_json: []const u8,
        structured: bool,
    ) !Result {
        const arena = fixture.arena_state.allocator();
        return tool(arena, &fixture.context, Args.parse(arena, args_json), structured);
    }

    fn grep(fixture: *Fixture, args_json: []const u8, structured: bool) !Result {
        const arena = fixture.arena_state.allocator();
        const args = Args.parse(arena, args_json);
        // grep and find take a search: the walk alone here.
        const Search = @typeInfo(@TypeOf(files.grep)).@"fn".param_types[4].?;
        const search: Search = .{ .stop = .{ .io = testing.io } };
        return files.grep(arena, &fixture.context, args, structured, search);
    }

    fn put(fixture: *Fixture, path: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(path)) |parent|
            try fixture.tmp.dir.createDirPath(testing.io, parent);
        try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
    }
};

test "read defs: outline=true lists a file's definitions, a nested one at the same indent" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const result = try fixture.call(files.read, "{\"path\":\"src/a.zig\",\"outline\":true}", false);
    try testing.expectEqualStrings(
        \\summary: 4 definitions in src/a.zig (11 lines, zig)
        \\shown: all
        \\symbols[4]{lines,kind,name}:
        \\  1-1,variable,std
        \\  3-5,function,run
        \\  7-11,struct,S
        \\  8-10,method,go
        \\
    , result.text);
}

test "read defs: a missing file has the same spelling hint in an outline and a region" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    for ([_][]const u8{
        \\{"path":"src/a.odin","outline":true}
        ,
        \\{"path":"src/a.odin","region":4}
        ,
    }) |args| {
        const result = try fixture.call(files.read, args, false);
        try testing.expect(result.failed);
        try testing.expectEqualStrings("cannot read src/a.odin: Not_Exist\n" ++
            "Nearest folder that exists: src. Close names there: a.zig, b.zig.", result.text);
    }
}

test "read defs: kinds filters file and folder outlines" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    for ([_][]const u8{ "src/a.zig", "src" }) |path| {
        const args = try testing.allocator.print(
            "{{\"path\":\"{s}\",\"outline\":true,\"kinds\":[\"method\"]}}",
            .{path},
        );
        defer testing.allocator.free(args);
        const result = try fixture.call(files.read, args, true);
        try testing.expect(std.mem.find(u8, result.text, "method,go") != null);
        try testing.expect(std.mem.find(u8, result.text, "function,run") == null);
        try testing.expect(std.mem.find(u8, result.details_json, "\"name\":\"run\"") == null);
    }
}

test "read defs: outline=true on a folder groups the definitions per file" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const result = try fixture.call(files.read, "{\"path\":\"src\",\"outline\":true}", false);
    try testing.expectEqualStrings(
        \\summary: 5 definitions in 2 files under src
        \\shown: all
        \\"src/a.zig"[4]{lines,kind,name}:
        \\  1-1,variable,std
        \\  3-5,function,run
        \\  7-11,struct,S
        \\  8-10,method,go
        \\"src/b.zig"[1]:
        \\  1-3,function,caller
        \\
    , result.text);
    // A file with no definitions is read but has no group.
    try fixture.put("src/c.zig", "\n");
    const empty = try fixture.call(files.read, "{\"path\":\"src/c.zig\",\"outline\":true}", false);
    try testing.expectEqualStrings(
        "summary: 0 definitions in src/c.zig (1 lines, zig)\nshown: " ++
            "all\nsymbols[0]{lines,kind,name}:\n",
        empty.text,
    );
    // Past 20 code files: the files read of all the code files, and no group for a file the
    // finder does not read.
    for (0..22) |index| {
        var path_buffer: [32]u8 = undefined;
        try fixture.put(
            try std.mem.print(&path_buffer, "src/d{d:0>2}.zig", .{index}),
            "fn d() void {}\n",
        );
    }
    try fixture.put("src/notes.bin", "x\n");
    const capped = try fixture.call(files.read, "{\"path\":\"src\",\"outline\":true}", false);
    try testing.expect(std.mem.startsWith(u8, capped.text, "summary: 22 definitions in 19 files " ++
        "under src\nshown: 20 of 25 code files (path= a subfolder or a file narrows)\n\"src/a." ++
        "zig\"[4]{lines,kind,name}:\n"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, capped.text, "{lines,kind,name}"));
    // Files come in path order, not walk order: a file after a subfolder's files.
    try fixture.put("order/z.zig", "fn z() void {}\n");
    try fixture.put("order/lib/m.zig", "fn m() void {}\n");
    try fixture.put("order/a.zig", "fn a() void {}\n");
    const ordered = try fixture.call(files.read, "{\"path\":\"order\",\"outline\":true}", false);
    try testing.expectEqualStrings(
        \\summary: 3 definitions in 3 files under order
        \\shown: all
        \\"order/a.zig"[1]{lines,kind,name}:
        \\  1-1,function,a
        \\"order/lib/m.zig"[1]:
        \\  1-1,function,m
        \\"order/z.zig"[1]:
        \\  1-1,function,z
        \\
    , ordered.text);
}

test "read defs: symbol= shows the definition's numbered lines" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const result = try fixture.call(
        files.read,
        "{\"path\":\"src/a.zig\",\"symbol\":\"S.go\"}",
        false,
    );
    try testing.expectEqualStrings("S.go · src/a.zig:8-10 · 3 lines\n" ++
        "     8#ee\t    fn go() u32 {\n     9#72\t        return run(1);\n" ++
        "    10#6b\t    }\n", result.text);
}

// reference: src/agent_core/code_outline_test.odin:47
// Classify each point and keep the empty entries in their original positions.
test "reference code outline answer" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "a.odin",
        .data = "package a\n\n// helper doubles n.\nhelper :: proc(n: int) -> int {\n" ++
            "\treturn n * 2\n}\n\nuse :: proc() {\n\tx := helper(3) // helper here\n\t_ = x\n}\n",
    });
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(testing.io, &root_buffer);
    var trees: TreeFinder = .{ .io = testing.io };
    defer trees.deinit();
    const context: files.Context = .{
        .io = testing.io,
        .root = root_buffer[0..length],
        .finder = trees.finder(),
    };
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const items = "[{\"path\":\"a.odin\",\"line\":4,\"col\":1}," ++
        "{\"path\":\"a.odin\",\"line\":9,\"col\":7},{\"path\":\"a.odin\",\"line\":9,\"col\":20}," ++
        "{\"path\":\"a.odin\",\"line\":3,\"col\":4}," ++
        "{\"path\":\"missing.odin\",\"line\":1,\"col\":1}," ++
        "{\"path\":\"a.odin\",\"line\":99,\"col\":1}]";
    const result = try @import("code_outline.zig").run(
        arena_state.allocator(),
        &context,
        "{\"items\":" ++ items ++ "}",
    );
    try testing.expect(!result.failed);
    try testing.expectEqualStrings(
        "[{\"kind\":\"definition\",\"symbol\":\"helper\",\"symbol_kind\":\"function\"," ++
            "\"first\":4,\"last\":6}," ++
            "{\"kind\":\"call\",\"symbol\":\"use\",\"symbol_kind\":\"function\"," ++
            "\"first\":8,\"last\":11}," ++
            "{\"kind\":\"comment\",\"symbol\":\"use\",\"symbol_kind\":\"function\"," ++
            "\"first\":8,\"last\":11},{\"kind\":\"comment\"},{},{}]",
        result.text,
    );
}

test "read defs: a range read names the definition it starts in, a whole read names none" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const ranged = try fixture.call(
        files.read,
        "{\"path\":\"src/a.zig\",\"offset\":9,\"limit\":1}",
        false,
    );
    try testing.expectEqualStrings("[in S.go 8-10]", ranged.nav);
    const whole = try fixture.call(files.read, "{\"path\":\"src/a.zig\"}", false);
    try testing.expectEqualStrings("", whole.nav);
}

test "read defs: symbols= on a folder finds each name in the files that hold it" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const result = try fixture.call(
        files.read,
        "{\"path\":\"src\",\"symbols\":[\"caller\",\"S.go\"]}",
        true,
    );
    const want_json =
        "{\"items\":[{\"path\":\"src/b.zig\",\"name\":\"caller\",\"kind\":\"function\"," ++
        "\"first\":1,\"last\":3,\"line\":1,\"signature\":\"fn caller() void\"," ++
        "\"label\":\"fn caller\",\"depth\":0," ++
        "\"text\":\"fn caller() void {\\n    _ = run(2);\\n}\"}," ++
        "{\"path\":\"src/a.zig\",\"name\":\"go\",\"kind\":\"method\",\"first\":8," ++
        "\"last\":10,\"line\":8,\"signature\":\"fn go() u32\",\"label\":\"fn go\"," ++
        "\"parent\":\"S\",\"depth\":1," ++
        "\"text\":\"    fn go() u32 {\\n        return run(1);\\n    }\"}]}";
    try testing.expectEqualStrings(want_json, result.details_json);
}

test "read defs: json=true gives the details JSON as the text" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const args = "{\"path\":\"src/a.zig\",\"symbols\":[\"run\"],\"json\":true}";
    const result = try fixture.call(files.read, args, false);
    try testing.expect(!result.failed);
    const arena = fixture.arena_state.allocator();
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, result.text, .{});
    const items = parsed.object.get("items").?.array.items;
    try testing.expectEqual(1, items.len);
    try testing.expectEqualStrings("run", items[0].object.get("name").?.string);
    try testing.expectEqual(3, items[0].object.get("first").?.integer);
    try testing.expectEqual(5, items[0].object.get("last").?.integer);
}

test "read defs: body=true with kinds takes every definition of those kinds with its text" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    // A kind names what the declaration defines, whichever node its grammar declares it with.
    try fixture.put("src/d.odin", "package d\n\nS :: struct {\n    x: int,\n}\n");
    const args = "{\"path\":\"src\",\"kinds\":[\"struct\"],\"body\":true,\"json\":true}";
    const result = try fixture.call(files.read, args, false);
    try testing.expect(!result.failed);
    const arena = fixture.arena_state.allocator();
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, result.text, .{});
    const items = parsed.object.get("items").?.array.items;
    try testing.expectEqual(2, items.len);
    for (items) |item| try testing.expectEqualStrings("S", item.object.get("name").?.string);
    try testing.expectEqualStrings("src/a.zig", items[0].object.get("path").?.string);
    const body = items[1].object.get("text").?.string;
    try testing.expect(std.mem.startsWith(u8, body, "S :: struct {"));
    try testing.expect(std.mem.find(u8, body, "x: int,") != null);
    const zig = try fixture.call(
        files.read,
        "{\"path\":\"src/a.zig\",\"kinds\":[\"union\"],\"body\":true}",
        false,
    );
    try testing.expectEqualStrings(
        "src/a.zig: no definition of kind union (4 definitions; outline=true lists them)",
        zig.text,
    );
    // A kind union fails whole when a file in the path is binary.
    try fixture.put("src/c.zig", "\x00binary");
    const binary = try fixture.call(files.read, args, false);
    try testing.expect(binary.failed);
    try testing.expectEqualStrings("binary candidate src/c.zig; source not supplied", binary.text);
}

test "read defs: a missing symbol fails with the nearest names" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const result = try fixture.call(
        files.read,
        "{\"path\":\"src/a.zig\",\"symbol\":\"runner\"}",
        false,
    );
    try testing.expect(result.failed);
    try testing.expectEqualStrings(
        "no definition \"runner\" in src/a.zig (4 definitions); nearest:\nrun (function) " ++
            "src/a.zig:3-5\nhint: codemode grep{pattern=\"runner\", regex=false}: the definitions " ++
            "that hold it",
        result.text,
    );
}

test "read defs: region=N names the innermost definition that holds the line" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const result = try fixture.call(files.read, "{\"path\":\"src/a.zig\",\"region\":9}", false);
    try testing.expectEqualStrings(
        "S.go · src/a.zig:8-10 · 3 lines\n  fn go() u32",
        result.text,
    );
}

test "read defs: a skeleton keeps a declaration and elides child bodies" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const skeleton = try fixture.call(
        files.read,
        \\{"path":"src/a.zig","symbol":"S","skeleton":true}
    ,
        false,
    );
    try testing.expect(!skeleton.failed);
    try testing.expectEqualStrings(
        "S · src/a.zig:7-11 · 5 lines [skeleton: children by declaration, bodies elided]\n" ++
            "     7\tconst S = struct {\n     8\t    fn go() u32  … 9-10\n    11\t};\n",
        skeleton.text,
    );
    const leaf = try fixture.call(
        files.read,
        \\{"path":"src","symbol":"run","skeleton":true,"callees":true}
    ,
        false,
    );
    try testing.expect(!leaf.failed);
    try testing.expectEqualStrings(
        "run · src/a.zig:3-5 · 3 lines [skeleton: children by declaration, bodies elided]\n" ++
            "     3\tpub fn run(a: u32) u32 {\n\t… body elided (4-5)\n" ++
            "callees unavailable: outline queries do not provide call references\n",
        leaf.text,
    );
}

test "read defs: callees list definitions once in first-call order" {
    const Captures = struct {
        fn calls(
            _: *anyopaque,
            _: Allocator,
            _: []const u8,
            _: []const u8,
        ) Allocator.Error!?[]const finder_module.CallRef {
            return &.{
                .{ .line = 1, .byte = 0, .name = "unrelated" },
                .{ .line = 2, .byte = 25, .name = "go" },
                .{ .line = 2, .byte = 31, .name = "leaf" },
                .{ .line = 2, .byte = 39, .name = "go" },
                .{ .line = 2, .byte = 45, .name = "run" },
            };
        }
    };
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var vtable = fixture.context.finder.?.vtable.*;
    vtable.calls = Captures.calls;
    fixture.context.finder.?.vtable = &vtable;
    try fixture.put("src/c.zig",
        \\fn unrelated() void {}
        \\fn run() void { S.go(); leaf(); S.go(); run(); }
        \\fn leaf() void {}
        \\const S = struct {
        \\    fn go() void {
        \\        leaf();
        \\    }
        \\};
        \\
    );
    const result = try fixture.call(
        files.read,
        "{\"path\":\"src/c.zig\",\"symbol\":\"run\",\"callees\":true}",
        false,
    );
    try testing.expect(!result.failed);
    try testing.expectEqualStrings(
        "run · src/c.zig:2-2 · 1 line\n" ++
            "     2#88\tfn run() void { S.go(); leaf(); S.go(); run(); }\n" ++
            "calls in src/c.zig (2; symbols=[...] reads their bodies):\n" ++
            "  5-7  fn go() void  (in S)\n" ++
            "  3-3  fn leaf() void {}\n",
        result.text,
    );
}

test "read defs: full reads a long file as lines, and body reads definitions" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    var data: std.ArrayList(u8) = .empty;
    try data.appendSlice(arena, "fn run() u32 {\n    return 17;\n}\n");
    const comment = "// Use this line to make the source longer than the outline threshold.\n";
    for (0..512) |_| try data.appendSlice(arena, comment);
    try fixture.put("src/long.zig", data.items);
    const outline = try fixture.call(files.read, "{\"path\":\"src/long.zig\"}", false);
    try testing.expect(!outline.failed);
    try testing.expect(std.mem.startsWith(u8, outline.text, "[src/long.zig is "));
    try testing.expect(std.mem.find(u8, outline.text, "full=true reads it all") != null);
    const full = try fixture.call(files.read, "{\"path\":\"src/long.zig\",\"full\":true}", false);
    try testing.expect(!full.failed);
    try testing.expect(std.mem.find(u8, full.text, "return 17;") != null);
    try testing.expect(std.mem.find(u8, full.text, comment[0 .. comment.len - 1]) != null);
    const body = try fixture.call(files.read, "{\"path\":\"src/long.zig\",\"body\":true}", false);
    try testing.expect(!body.failed);
    try testing.expectEqualStrings(
        "run · src/long.zig:1-3 · 3 lines\n     1#d4\tfn run() u32 {\n" ++
            "     2#4c\t    return 17;\n     3#14\t}\n",
        body.text,
    );
    const page = try fixture.call(
        files.read,
        \\{"path":"src/long.zig","raw":true,"byte":15,"offset":2,"limit":1}
    ,
        true,
    );
    try testing.expect(!page.failed);
    try testing.expect(std.mem.find(u8, page.details_json, "return 17;") != null);
}

test "read defs: callers=true lists the definitions that call the symbol" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const result = try fixture.call(
        files.read,
        "{\"path\":\"src/a.zig\",\"symbol\":\"run\",\"callers\":true}",
        false,
    );
    try testing.expect(std.mem.endsWith(u8, result.text,
        \\callers of run: 2 calls in 2 definitions (by name, tree-sitter):
        \\  S.go (method) src/a.zig:8-10: line 9
        \\  caller (function) src/b.zig:1-3: line 2
        \\
    ));
}

test "read defs: callers=true covers top level, no call, caps, and partial search" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    // A call outside every definition counts under (top level).
    try fixture.put("src/c.zig", "comptime {\n    _ = run(3);\n    _ = run(4);\n}\n");
    const top = try fixture.call(
        files.read,
        "{\"path\":\"src/a.zig\",\"symbol\":\"run\",\"callers\":true}",
        false,
    );
    try testing.expect(
        std.mem.endsWith(u8, top.text, "  (top level) (file) src/c.zig:2-3: line 2, 3\n"),
    );
    // No call: the no-calls line, with the count of the files that hold the name.
    const none = try fixture.call(
        files.read,
        "{\"path\":\"src/b.zig\",\"symbol\":\"caller\",\"callers\":true}",
        false,
    );
    try testing.expect(
        std.mem.endsWith(
            u8,
            none.text,
            "no calls of caller found (by name, in 1 file holding it)\n",
        ),
    );
    // More than 30 calling definitions: 30 rows, then [K more].
    var many: std.ArrayList(u8) = .empty;
    defer many.deinit(testing.allocator);
    for (0..32) |index|
        try many.print(testing.allocator, "fn f{d}() void {{\n    caller();\n}}\n", .{index});
    try fixture.put("src/many.zig", many.items);
    const capped = try fixture.call(
        files.read,
        "{\"path\":\"src/b.zig\",\"symbol\":\"caller\",\"callers\":true}",
        false,
    );
    try testing.expect(std.mem.find(
        u8,
        capped.text,
        "callers of caller: 32 calls in 32 definitions (by name, tree-sitter):\n",
    ) != null);
    try testing.expect(
        std.mem.endsWith(
            u8,
            capped.text,
            "  f29 (function) src/many.zig:88-90: line 89\n[2 more]\n",
        ),
    );
    // More than 200 files hold the name: the first 200 are searched, and the partial line says so.
    for (0..CANDIDATES_MAX) |index| {
        var path_buffer: [32]u8 = undefined;
        try fixture.put(
            try std.mem.print(&path_buffer, "many/{d:0>4}.zig", .{index}),
            "fn w() void {\n    caller();\n}\n",
        );
    }
    const partial = try fixture.call(
        files.read,
        "{\"path\":\"src/b.zig\",\"symbol\":\"caller\",\"callers\":true}",
        false,
    );
    try testing.expect(std.mem.find(u8, partial.text, "caller search partial: 200 of 202 " ++
        "candidate files support call references; candidate/reference limits or missing call " ++
        "captures can hide callers; outlines alone cannot prove callers absent\n") != null);
}

test "read defs: grep body uses ignoreCase, removes repeats and keeps outside matches" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("src/bodies.zig",
        \\// needle outside
        \\
        \\const S = struct {
        \\    fn run() void {
        \\        // needle once
        \\        // needle again
        \\    }
        \\}; // needle outer
        \\
    );
    const arguments =
        \\{"path":"src/bodies.zig","pattern":"NEEDLE","ignoreCase":true,"body":true}
    ;
    const plain = try fixture.grep(arguments, false);
    try testing.expect(!plain.failed);
    try testing.expectEqualStrings(
        "S · src/bodies.zig:3-8 · 6 lines\n" ++
            "     3#09\tconst S = struct {\n     4#fa\t    fn run() void {\n" ++
            "     5#f2\t        // needle once\n     6#8e\t        // needle again\n" ++
            "     7#6b\t    }\n     8#70\t}; // needle outer\n\n" ++
            "[1 matches outside every definition]\nsrc/bodies.zig:1:// needle outside\n",
        plain.text,
    );
    const output = try fixture.grep(arguments, true);
    try testing.expect(!output.failed);
    const arena = fixture.arena_state.allocator();
    const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, output.details_json, .{});
    const items = value.object.get("items").?.array.items;
    try testing.expectEqual(1, items.len);
    try testing.expectEqualStrings("S", items[0].object.get("name").?.string);
    try testing.expectEqual(3, items[0].object.get("line").?.integer);
    try testing.expectEqualStrings("const S = struct", items[0].object.get("signature").?.string);
    try testing.expectEqualStrings(
        "src/bodies.zig:1:// needle outside",
        value.object.get("outside").?.array.items[0].string,
    );
    const off = try fixture.grep(
        \\{"path":"src/bodies.zig","pattern":"needle","body":true,"expand":"none","limit":1}
    , false);
    try testing.expect(!off.failed);
    try testing.expect(std.mem.find(u8, off.text, "1:// needle outside\n") != null);
    try testing.expect(std.mem.find(u8, off.text, "outside every definition") == null);
}

test "read defs: grep expand=definition ends each row with its enclosing definition" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const result = try fixture.grep(
        "{\"pattern\":\"run(\",\"literal\":true,\"expand\":\"definition\"}",
        true,
    );
    try testing.expectEqualStrings(
        \\src/a.zig:3:pub fn run(a: u32) u32 {  [in run 3-5: pub fn run(a: u32) u32]
        \\src/a.zig:9:        return run(1);  [in S.go 8-10: fn go() u32]
        \\src/b.zig:2:    _ = run(2);  [in caller 1-3: fn caller() void]
        \\
    , result.text);
    try testing.expect(std.mem.find(u8, result.details_json, "\"def\":{\"name\":\"S.go\"," ++
        "\"kind\":\"method\",\"first\":8,\"last\":10,\"signature\":\"fn go() u32\"}") != null);
}

test "read defs: grep expand=definition skips tag outside def; JSON lists 20" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    try text.appendSlice(testing.allocator, "fn inside() void {\n    // mark\n}\n");
    for (0..22) |_| try text.appendSlice(testing.allocator, "// mark\n");
    try fixture.put("src/m.zig", text.items);
    const result = try fixture.grep(
        "{\"pattern\":\"mark\",\"literal\":true,\"path\":\"src/m.zig\",\"expand\":\"definition\"}",
        true,
    );
    // One file: the lines carry no path; only the match inside a definition has a tag.
    try testing.expect(std.mem.startsWith(
        u8,
        result.text,
        "2:    // mark  [in inside 1-3: fn inside() void]\n4:// mark\n",
    ));
    try testing.expectEqual(@as(usize, 23), std.mem.count(u8, result.text, "// mark"));
    try testing.expect(std.mem.endsWith(u8, result.text, "\n25:// mark\n"));
    // JSON: an outside array of 20 next to items.
    try testing.expect(
        std.mem.find(u8, result.details_json, "\"outside\":[\"src/m.zig:4:// mark\",") != null,
    );
    try testing.expectEqual(@as(usize, 20), std.mem.count(u8, result.details_json, "\"src/m.zig:"));
}

/// A finder that knows the language of every file but whose parse always fails.
const RefusingFinder = struct {
    var state: u8 = 0;

    fn finder() Finder {
        return .{
            .context = &state,
            .vtable = &.{ .defs = defs, .refs = refs, .language = language, .parses = parses },
        };
    }

    fn defs(
        _: *anyopaque,
        _: Allocator,
        _: []const u8,
        _: []const u8,
    ) Allocator.Error!?[]const Def {
        return null;
    }

    fn refs(
        _: *anyopaque,
        _: Allocator,
        _: []const u8,
        _: []const u8,
        _: []const u8,
    ) Allocator.Error!?[]const finder_module.Ref {
        return null;
    }

    fn language(_: *anyopaque, _: []const u8) ?[]const u8 {
        return "zig";
    }

    fn parses(_: *anyopaque, _: []const u8, _: []const u8) bool {
        return false;
    }
};

fn skip_of(fixture: *Fixture, finder: Finder, path: []const u8) !?RefsSkip {
    const arena = fixture.arena_state.allocator();
    return refs_skip(
        arena,
        &fixture.context,
        finder,
        try std.fs.path.join(arena, &.{ fixture.context.root, path }),
    );
}

test "read defs: refs_skip is null for a file a grammar parses" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try testing.expectEqual(null, try skip_of(&fixture, fixture.context.finder.?, "src/a.zig"));
    // A NUL after the first 8192 bytes is not a binary file.
    const late = try fixture.arena_state.allocator().alloc(u8, files.BINARY_PROBE + 1);
    @memset(late, ' ');
    late[files.BINARY_PROBE] = 0;
    try fixture.put("late.zig", late);
    try testing.expectEqual(null, try skip_of(&fixture, fixture.context.finder.?, "late.zig"));
}

test "read defs: a missing file with symbols searches its folder, then the project" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.tmp.dir.createDirPath(testing.io, ".git");
    try fixture.put("src/local/real.odin", "package p\nLocal :: proc() -> int { return 11 }\n" ++
        "Shared :: proc() -> int { return 12 }\nRemote_helper :: proc() {}\n");
    try fixture.put("src/other/real.odin", "package p\nRemote :: proc() -> int { return 22 }\n" ++
        "Shared :: proc() -> int { return 23 }\n");
    try fixture.put(
        "src/other/duplicate.odin",
        "package p\nRemote :: proc() -> int { return 33 }\n",
    );
    try fixture.put("src/local/a.odin", "package p\nA :: proc() {\n\tFoo :: proc() {}\n}\n");
    try fixture.put("src/other/b.odin", "package p\nB :: proc() {\n\tFoo :: proc() {}\n}\n");
    try fixture.put(".ignore", "ignored/\n");
    try fixture.put("ignored/secret.odin", "package p\nHidden :: proc() -> int { return 44 }\n");
    try fixture.put(".hidden/secret.odin", "package p\nHidden :: proc() -> int { return 55 }\n");
    const Case = struct { args: []const u8, want: []const u8, absent: []const u8, failed: bool };
    const local = "{\"path\":\"src/local/guess.odin\",";
    const cases = [_]Case{
        .{
            .args = local ++ "\"symbol\":\"Local\"}",
            .want = "Local · src/local/real.odin:2",
            .absent = "then .",
            .failed = false,
        },
        .{
            .args = local ++ "\"symbol\":\"Shared\"}",
            .want = "return 12",
            .absent = "return 23",
            .failed = false,
        },
        .{
            .args = local ++ "\"symbol\":\"Remote\"}",
            .want = "2 definitions of \"Remote\"",
            .absent = "return 22",
            .failed = false,
        },
        .{
            .args = local ++ "\"symbols\":[\"Local\",\"Remote\",\"Absent\"]}",
            .want = "no definition \"Absent\"",
            .absent = "return 33",
            .failed = false,
        },
        .{
            .args = local ++ "\"symbol\":\"Absent\"}",
            .want = "no definition \"Absent\"",
            .absent = "resolved from",
            .failed = true,
        },
        .{
            .args = local ++ "\"symbols\":[\"Remote_helper\",\"Remote_missing\"]}",
            .want = "no definition \"Remote_missing\"",
            .absent = "no exact",
            .failed = false,
        },
        .{
            .args = local ++ "\"symbols\":[\"Remote_helper\",\"Rem\"]}",
            .want = "no definition \"Rem\"",
            .absent = "no exact",
            .failed = false,
        },
        .{
            .args = local ++ "\"symbols\":[\"Foo\",\"B.Foo\"]}",
            .want = "B.Foo · src/other/b.odin",
            .absent = "definitions of \"Foo\"",
            .failed = false,
        },
        .{
            .args = local ++ "\"symbol\":\"Hidden\"}",
            .want = "no definition \"Hidden\"",
            .absent = "return 44",
            .failed = true,
        },
        .{
            .args = "{\"path\":\"src/wrong/guess.odin\",\"symbol\":\"Local\"}",
            .want = "Local · src/local/real.odin:2",
            .absent = "resolved from",
            .failed = false,
        },
        .{
            .args = local ++ "\"symbol\":\"Local\",\"skeleton\":true}",
            .want = "[skeleton:",
            .absent = "then .",
            .failed = false,
        },
    };
    for (cases) |case| {
        const result = try fixture.call(files.read, case.args, false);
        errdefer std.debug.print("{s}\n{s}\n", .{ case.args, result.text });
        try testing.expectEqual(case.failed, result.failed);
        try testing.expect(std.mem.find(u8, result.text, "does not exist") != null);
        try testing.expect(std.mem.find(u8, result.text, case.want) != null);
        try testing.expect(std.mem.find(u8, result.text, case.absent) == null);
    }
    // The text names the scopes searched and the file limit.
    const note = try fixture.call(files.read, local ++ "\"symbol\":\"Remote\"}", false);
    try testing.expect(std.mem.startsWith(u8, note.text, "Requested file src/local/guess.odin " ++
        "does not exist; searched src/local then . for its symbols (up to 200 candidate files " ++
        "per scope).\n"));
    // Structured recovery keeps the body and the real path, with the missing path and scopes.
    const structured_args = local ++ "\"symbol\":\"Local\",\"json\":true}";
    const structured = try fixture.call(files.read, structured_args, false);
    try testing.expect(!structured.failed);
    const head = "{\"items\":[{\"path\":\"src/local/real.odin\"";
    try testing.expect(std.mem.startsWith(u8, structured.text, head));
    try testing.expect(std.mem.find(u8, structured.text, "return 11") != null);
    try testing.expect(std.mem.endsWith(u8, structured.text, ",\"recovery\":{\"missing_path\":" ++
        "\"src/local/guess.odin\",\"searched\":[\"src/local\"],\"file_limit\":200}}"));
    // No symbols: a missing file is not searched for. An existing file stays its own scope.
    const plain = try fixture.call(files.read, "{\"path\":\"src/wrong/real.odin\"}", false);
    try testing.expect(plain.failed);
    try testing.expect(std.mem.find(u8, plain.text, "return 22") == null);
    const existing_args = "{\"path\":\"src/local/real.odin\",\"symbol\":\"Remote\"}";
    const existing = try fixture.call(files.read, existing_args, false);
    try testing.expect(std.mem.find(u8, existing.text, "searched") == null);
    try testing.expect(std.mem.find(u8, existing.text, "return 22") == null);
    // An eager mention reads exact paths: it never widens a missing one.
    var left: u32 = 1 << 20;
    const arena = fixture.arena_state.allocator();
    const mention = try read_mention(arena, &fixture.context, Args.parse(arena, local ++
        "\"symbols\":[\"Local\"]}"), &left);
    try testing.expect(mention.failed);
    try testing.expect(std.mem.find(u8, mention.text, "return 11") == null);
    try testing.expect(std.mem.find(u8, mention.text, "searched") == null);
    // A cancelled search does not report absence.
    var stop: std.atomic.Value(bool) = .init(true);
    fixture.context.stop = &stop;
    const cancelled_read = try fixture.call(files.read, local ++ "\"symbol\":\"Local\"}", false);
    fixture.context.stop = null;
    try testing.expect(cancelled_read.failed);
    try testing.expectEqualStrings(
        "missing-file recovery cancelled for src/local/guess.odin",
        cancelled_read.text,
    );
    // A path outside the project, or a link out of it, is never widened.
    try fixture.tmp.dir.createDirPath(testing.io, "project/.git");
    try fixture.tmp.dir.createDirPath(testing.io, "outside");
    try fixture.tmp.dir.symLink(testing.io, "../outside", "project/link", .{
        .is_directory = true,
    });
    const outer_root = fixture.context.root;
    fixture.context.root = try std.fs.path.join(arena, &.{ outer_root, "project" });
    defer fixture.context.root = outer_root;
    const absolute = try std.fmt.allocPrint(arena, "{{\"path\":\"{s}/outside/missing.odin\"," ++
        "\"symbol\":\"Local\"}}", .{outer_root});
    const relative = "{\"path\":\"../outside/missing.odin\",\"symbol\":\"Local\"}";
    const linked = "{\"path\":\"link/missing.odin\",\"symbol\":\"Local\"}";
    for ([_][]const u8{ absolute, relative, linked }) |args| {
        const outside = try fixture.call(files.read, args, false);
        try testing.expect(outside.failed);
        try testing.expect(std.mem.find(u8, outside.text, "searched") == null);
    }
}

fn local_only(context: *anyopaque, arena: Allocator, path: []const u8) Allocator.Error![]const u8 {
    _ = context;
    _ = arena;
    return if (std.mem.endsWith(u8, path, "/local")) "" else "native read lock";
}

test "read defs: a missing file's project search and its callers search pass the read scope" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.tmp.dir.createDirPath(testing.io, ".git");
    try fixture.put("remote.odin", "package p\nRemote :: proc() -> int { return 9876 }\n");
    try fixture.put("local/real.odin", "package p\nLocal :: proc() {}\n");
    fixture.context.read_scope = .{ .context = &fixture, .check = local_only };
    const remote = "{\"path\":\"local/guess.odin\",\"symbol\":\"Remote\"}";
    const blocked = try fixture.call(files.read, remote, false);
    try testing.expect(blocked.failed);
    try testing.expectEqualStrings(
        "local/guess.odin does not exist; recovery search in . blocked: native read lock",
        blocked.text,
    );
    const callers = "{\"path\":\"local/guess.odin\",\"symbol\":\"Local\",\"callers\":true}";
    const callers_blocked = try fixture.call(files.read, callers, false);
    try testing.expect(callers_blocked.failed);
    try testing.expectEqualStrings(
        "local/guess.odin does not exist; recovery callers search blocked: native read lock",
        callers_blocked.text,
    );
}

test "read defs: a file read over line-based guesses names its outline state" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const HINT_BASH = "bash has no pinned upstream outline; use text search; " ++
        "line-based guesses do not establish symbol absence";
    const DETAILS_BASH = "{\"outline\":{\"state\":\"no_upstream_outline\",\"fallback\":false," ++
        "\"hint\":\"" ++ HINT_BASH ++ "\"}}";
    try fixture.put("run.sh", "#!/bin/sh\n\n# Build it.\nbuild() {\n  make all\n}\n\n" ++
        "function clean {\n  rm -rf out\n}\n");
    try fixture.put("b.kt", "fun known() {}\n");
    try fixture.put("notes.txt", "fn known() {}\n");
    try fixture.put("conf.toml", "[server]\nport = 8080\n");
    // The outline, then the hint; the comment above a guess is its doc.
    const outline = try fixture.call(files.read, "{\"path\":\"run.sh\",\"outline\":true}", false);
    try testing.expectEqualStrings(
        "summary: 2 definitions in run.sh (10 lines, no grammar: line-based guesses)\n" ++
            "shown: all\nsymbols[2]{lines,kind,name}:\n  4-6,function,build\n" ++
            "  8-10,function,clean\n\nhint: " ++ HINT_BASH ++ "\n",
        outline.text,
    );
    try testing.expectEqualStrings(DETAILS_BASH, outline.details_json);
    const bodies = try fixture.call(
        files.read,
        "{\"path\":\"run.sh\",\"kinds\":[\"function\"],\"body\":true}",
        false,
    );
    try testing.expectEqualStrings(
        "build · run.sh:4-6 · 3 lines + 1 doc line  [no grammar: a line-based guess]\n" ++
            "     3#73\t# Build it.\n     4#c1\tbuild() {\n" ++
            "     5#27\t  make all\n     6#14\t}\n\n" ++
            "clean · run.sh:8-10 · 3 lines  [no grammar: a line-based guess]\n" ++
            "     8#10\tfunction clean {\n     9#9c\t  rm -rf out\n    10#14\t}\n\nhint: " ++
            HINT_BASH ++ "\n",
        bodies.text,
    );
    // json=true keeps the list as the text; the details carry the state.
    const listed = try fixture.call(
        files.read,
        "{\"path\":\"run.sh\",\"outline\":true,\"json\":true}",
        false,
    );
    try testing.expect(!listed.failed);
    try testing.expect(std.mem.startsWith(u8, listed.text, "["));
    try testing.expectEqualStrings(DETAILS_BASH, listed.details_json);
    // A pinned grammar with an outline that is not installed: a miss is not an absence.
    const missed = try fixture.call(files.read, "{\"path\":\"b.kt\",\"symbol\":\"absent\"}", false);
    try testing.expect(missed.failed);
    try testing.expect(std.mem.find(u8, missed.text, "absence is not established") != null);
    try testing.expect(std.mem.endsWith(u8, missed.text, "\nhint: kotlin grammar is not " ++
        "installed; fix: ask the user to press Install for kotlin on the grammar notice above " ++
        "the composer; line-based guesses do not establish symbol absence\n"));
    try testing.expect(
        std.mem.find(u8, missed.details_json, "\"state\":\"missing_install\"") != null,
    );
    // symbol= that no guess resolves: one line, then the hint; symbols= lists the misses.
    // toml is built in with no outline query: the hint of a grammar with no upstream outline.
    const toml = try fixture.call(
        files.read,
        "{\"path\":\"conf.toml\",\"symbol\":\"server\"}",
        false,
    );
    try testing.expect(toml.failed);
    try testing.expectEqualStrings(
        "symbol \"server\" not resolved by line-based guesses in conf.toml; absence is not " ++
            "established; use text search\nhint: toml has no pinned upstream outline; " ++
            "use text search; line-based guesses do not establish symbol absence\n",
        toml.text,
    );
    const tomls = try fixture.call(
        files.read,
        "{\"path\":\"conf.toml\",\"symbols\":[\"server\"]}",
        false,
    );
    try testing.expect(std.mem.startsWith(u8, tomls.text, "symbol \"server\" not resolved by " ++
        "line-based guesses in conf.toml (0 guesses; absence is not established)"));
    // No pinned grammar at all.
    const plain = try fixture.call(files.read, "{\"path\":\"notes.txt\",\"outline\":true}", false);
    try testing.expect(std.mem.endsWith(u8, plain.text, "\nhint: no usable outline for this " ++
        "file; use text search; line-based guesses do not establish symbol absence\n"));
    try testing.expect(std.mem.find(u8, plain.details_json, "\"state\":\"unavailable\"") != null);
    // A file a grammar reads: a real miss, with no outline state.
    const real = try fixture.call(
        files.read,
        "{\"path\":\"src/a.zig\",\"symbol\":\"absent\"}",
        false,
    );
    try testing.expect(real.failed);
    try testing.expect(std.mem.startsWith(u8, real.text, "no definition"));
    try testing.expectEqualStrings("", real.details_json);
    // A structured read keeps its data shape; the text still has the hint.
    const shaped = try fixture.call(files.read, "{\"path\":\"run.sh\",\"outline\":true}", true);
    try testing.expect(std.mem.endsWith(u8, shaped.text, "\nhint: " ++ HINT_BASH ++ "\n"));
    try testing.expect(std.mem.startsWith(u8, shaped.details_json, "{\"path\":"));
}

test "read defs: kinds with no match in a file, and a kind union over line-based guesses" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("lib/m.swift", "func run() {\n    go()\n}\n");
    const grammar = try fixture.call(
        files.read,
        "{\"path\":\"src/a.zig\",\"kinds\":[\"enum\",\"union\"],\"body\":true}",
        false,
    );
    try testing.expect(!grammar.failed);
    try testing.expectEqualStrings(
        "src/a.zig: no definition of kind enum, union (4 definitions; outline=true lists them)",
        grammar.text,
    );
    const guessed = try fixture.call(
        files.read,
        "{\"path\":\"lib/m.swift\",\"kinds\":[\"class\"],\"body\":true}",
        false,
    );
    try testing.expect(!guessed.failed);
    try testing.expectEqualStrings(
        "lib/m.swift: no line-based guess of kind class; absence is not established\nhint: " ++
            "swift grammar is not installed; fix: ask the user to press Install for swift on " ++
            "the grammar notice above the composer; line-based guesses do not establish " ++
            "symbol absence\n",
        guessed.text,
    );
    // An eager mention is a kind union: a file with no grammar fails it with the hint.
    var left: u32 = 1 << 20;
    const arena = fixture.arena_state.allocator();
    const kind_args = "{\"path\":\"lib/m.swift\",\"kinds\":[\"function\"],\"body\":true}";
    const args = Args.parse(arena, kind_args);
    const union_result = try read_mention(arena, &fixture.context, args, &left);
    try testing.expect(union_result.failed);
    try testing.expectEqualStrings("unavailable structural kind scope at lib/m.swift: swift " ++
        "grammar is not installed; fix: ask the user to press Install for swift on the grammar " ++
        "notice above the composer; line-based guesses do not establish symbol absence; source " ++
        "not supplied", union_result.text);
}

test "read defs: kind union bounds: one copy, a file with no grammar, the code-file limit" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    try fixture.put("union/a.lua", "function first() -- UNION_SOURCE\n return 1\nend\n");
    try fixture.put("union/notes.txt", "not structurally indexed");
    // A name and a kind that select the same definition give it once; the text file is omitted.
    var budget: u32 = 4 * EAGER_FILE_BYTES_MAX;
    const both = try read_mention(arena, &fixture.context, Args.parse(
        arena,
        "{\"path\":\"union/\",\"symbols\":[\"first\"],\"kinds\":[\"functions\"],\"body\":true," ++
            "\"json\":true}",
    ), &budget);
    try testing.expect(!both.failed);
    try testing.expectEqual(1, std.mem.count(u8, both.text, "\"name\":\"first\""));
    try testing.expect(std.mem.find(u8, both.text, "UNION_SOURCE") != null);
    try testing.expect(std.mem.endsWith(u8, both.text, ",\"scope\":{\"code_files\":1," ++
        "\"omitted_unrecognized_files\":1,\"note\":\"Installed structural definitions only; " ++
        "unrecognized/non-code files omitted. Directory listing respects normal ignore " ++
        "rules.\"}}"));
    // A file of a known language with no grammar fails the union; no source is supplied.
    try fixture.put("union/missing.kt", "class Missing {}\n");
    var unlimited: u32 = std.math.maxInt(u32);
    const kotlin = try read_mention(arena, &fixture.context, Args.parse(
        arena,
        "{\"path\":\"union/\",\"kinds\":[\"function\"],\"body\":true,\"json\":true}",
    ), &unlimited);
    try testing.expect(kotlin.failed);
    try testing.expect(std.mem.find(u8, kotlin.text, "UNION_SOURCE") == null);
    try testing.expectEqualStrings("unavailable structural kind scope at union/missing.kt: " ++
        "kotlin grammar is not installed; fix: ask the user to press Install for kotlin on the " ++
        "grammar notice above the composer; line-based guesses do not establish symbol absence; " ++
        "source not supplied", kotlin.text);
    // More code files than a folder outline shows: the scope is incomplete.
    var name_buffer: [32]u8 = undefined;
    for (0..OUTLINE_FILES_MAX + 1) |index| {
        const name = try std.mem.print(&name_buffer, "many/f{d}.lua", .{index});
        try fixture.put(name, "function helper() end\n");
    }
    unlimited = std.math.maxInt(u32);
    const many = try read_mention(arena, &fixture.context, Args.parse(
        arena,
        "{\"path\":\"many/\",\"kinds\":[\"function\"],\"body\":true,\"json\":true}",
    ), &unlimited);
    try testing.expect(many.failed);
    try testing.expectEqualStrings("incomplete kind scope: more than 20 code files; narrow the " ++
        "directory; source not supplied", many.text);
    // A read that is not a mention takes the same union on a folder.
    const folder = try fixture.call(
        files.read,
        "{\"path\":\"many\",\"kinds\":[\"function\"],\"body\":true}",
        false,
    );
    try testing.expectEqualStrings(many.text, folder.text);
}

test "read defs: a missing file's recovery search over the candidate limit is incomplete" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var name_buffer: [32]u8 = undefined;
    for (0..CANDIDATES_MAX + 1) |index| {
        const name = try std.mem.print(&name_buffer, "many/{d:0>4}.odin", .{index});
        try fixture.put(name, "package p\nTarget :: proc() {}\n");
    }
    const args = "{\"path\":\"many/guess.odin\",\"symbol\":\"Target\"}";
    const result = try fixture.call(files.read, args, false);
    try testing.expect(result.failed);
    try testing.expect(std.mem.find(u8, result.text, "does not exist; recovery search failed: " ++
        "incomplete search") != null);
    try testing.expect(std.mem.find(u8, result.text, "Target ·") == null);
    // Enough references to fill the line limit before a declaration in a later file.
    const references = try fixture.arena_state.allocator().alloc(u8, 20 * 5001);
    for (0..5001) |index| @memcpy(references[index * 20 ..][0..20], "// Target reference\n");
    try fixture.put("lines/a.odin", references);
    try fixture.put("lines/z.odin", "package p\nTarget :: proc() {}\n");
    const lines_args = "{\"path\":\"lines/guess.odin\",\"symbol\":\"Target\"}";
    const lines = try fixture.call(files.read, lines_args, false);
    try testing.expect(lines.failed);
    const limit = "incomplete candidate search: matching-line limit reached; narrow the path " ++
        "or symbols";
    const lines_failure = "lines/guess.odin does not exist; recovery search failed: " ++ limit;
    try testing.expectEqualStrings(lines_failure, lines.text);
    // A folder's symbol search fails whole, as an incomplete search.
    const folder_args = "{\"path\":\"lines\",\"symbol\":\"Target\"}";
    const folder = try fixture.call(files.read, folder_args, false);
    try testing.expect(folder.failed);
    try testing.expectEqualStrings("incomplete symbol search: " ++ limit ++ "; absence is not " ++
        "established; narrow the path or use text search", folder.text);
    try fixture.put("lines/a.odin", references[0 .. 20 * 4999]);
    const complete = try fixture.call(files.read, lines_args, false);
    try testing.expect(!complete.failed);
    try testing.expect(std.mem.find(u8, complete.text, "Target · lines/z.odin:2") != null);
}

test "read defs: a candidate with only line-based guesses leaves a symbol search incomplete" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("g/a.foo", "Target here\n");
    try fixture.put("g/b.zig", "fn Target() void {}\n");
    try fixture.put("h/a.foo", "Target here\n");
    const guess = "only line-based guesses; symbol absence is not established; no usable " ++
        "outline for this file; use text search; line-based guesses do not establish " ++
        "symbol absence";
    const found = try fixture.call(files.read, "{\"path\":\"g\",\"symbol\":\"Target\"}", false);
    try testing.expect(!found.failed);
    try testing.expectEqualStrings("Target · g/b.zig:1-1 · 1 line\n" ++
        "     1#50\tfn Target() void {}\n(note: incomplete symbol search: candidate g/a.foo " ++
        "has " ++ guess ++ "; other definitions may be missed)", found.text);
    // json=true keeps the payload's shape.
    const json_args = "{\"path\":\"g\",\"symbols\":[\"Target\"],\"json\":true}";
    const json = try fixture.call(files.read, json_args, false);
    try testing.expect(!json.failed);
    try testing.expect(std.mem.find(u8, json.text, "(note:") == null);
    // Not found: the search is incomplete, not a miss.
    const absent = try fixture.call(files.read, "{\"path\":\"h\",\"symbol\":\"Target\"}", false);
    try testing.expect(absent.failed);
    try testing.expectEqualStrings("incomplete symbol search: candidate h/a.foo has " ++
        guess ++ "; absence is not established; narrow the path or use text search", absent.text);
    const missing_args = "{\"path\":\"h/gone.zig\",\"symbol\":\"Target\"}";
    const missing = try fixture.call(files.read, missing_args, false);
    try testing.expect(missing.failed);
    try testing.expectEqualStrings("h/gone.zig does not exist; recovery search failed: " ++
        "candidate h/a.foo has " ++ guess, missing.text);
}

test "read defs: refs_skip of a file with no grammar" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("notes.txt", "run\n");
    try testing.expectEqual(
        RefsSkip.no_grammar,
        (try skip_of(&fixture, fixture.context.finder.?, "notes.txt")).?,
    );
}

test "read defs: refs_skip of a file over 4 MiB" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const big = try fixture.arena_state.allocator().alloc(u8, REFS_FILE_BYTES_MAX + 1);
    @memset(big, 'a');
    try fixture.put("big.zig", big);
    try testing.expectEqual(
        RefsSkip.too_large,
        (try skip_of(&fixture, fixture.context.finder.?, "big.zig")).?,
    );
    // A file of exactly 4 MiB is read: its NUL is the next check.
    big[0] = 0;
    try fixture.put("limit.zig", big[0..REFS_FILE_BYTES_MAX]);
    try testing.expectEqual(
        RefsSkip.binary,
        (try skip_of(&fixture, fixture.context.finder.?, "limit.zig")).?,
    );
}

test "read defs: refs_skip of a file that cannot be read" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try testing.expectEqual(
        RefsSkip.unreadable,
        (try skip_of(&fixture, fixture.context.finder.?, "src/missing.zig")).?,
    );
    try fixture.tmp.dir.createDirPath(testing.io, "folder.zig");
    try testing.expectEqual(
        RefsSkip.unreadable,
        (try skip_of(&fixture, fixture.context.finder.?, "folder.zig")).?,
    );
}

test "read defs: refs_skip of a file with a NUL in its first 8192 bytes" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("bin.zig", "const a = 1;\x00");
    try testing.expectEqual(
        RefsSkip.binary,
        (try skip_of(&fixture, fixture.context.finder.?, "bin.zig")).?,
    );
}

test "read defs: refs_skip of a file the parser refuses" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try testing.expectEqual(
        RefsSkip.parse_refused,
        (try skip_of(&fixture, RefusingFinder.finder(), "src/a.zig")).?,
    );
}

test "read defs: grep expand=definition names the matched files refs cannot parse" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("src/notes.txt", "run here\n");
    const result = try fixture.grep(
        "{\"pattern\":\"run\",\"path\":\"src\",\"expand\":\"definition\"}",
        true,
    );
    try testing.expect(
        std.mem.find(u8, result.details_json, "\"unparsed\":[\"src/notes.txt\"]") != null,
    );
}
/// The files of the symbols and kinds reads: Odin, Python, TypeScript, C and a language with
/// no grammar, in the root, a sub folder and lib/.
fn put_lang_files(fixture: *Fixture) !void {
    try fixture.put("a.odin", "package p\n\n// Doc of helper.\nhelper :: proc(n: int) -> int {\n" ++
        "\treturn n * 2\n}\n\nThing :: struct {\n\tx: int,\n}\n");
    try fixture.put("sub/b.odin", "package p\n\nhelper_two :: proc() {\n\tinner :: proc() {}\n" ++
        "}\n\nThing :: struct {}\n");
    try fixture.put("lib/m.py", "import os\n\n# Doc of top.\ndef top(a):\n    return a\n\n\n" ++
        "class Box:\n    \"\"\"A box.\"\"\"\n\n    def get(self):\n        return 1\n\n" ++
        "    def put(self, x):\n        pass\n");
    try fixture.put("lib/m.ts", "// Doc of add.\nfunction add(a: number, b: number): number {\n" ++
        "  return a + b;\n}\n\nclass Shape {\n  area(): number {\n    return 0;\n  }\n}\n\n" ++
        "interface Named {\n  name: string;\n}\n");
    try fixture.put("lib/m.c", "#include <stdio.h>\n\n// Doc of sum.\nint sum(int a, int b) {\n" ++
        "\treturn a + b;\n}\n\nstruct point {\n\tint x;\n};\n\nstatic void helper(void) {}\n");
    try fixture.put("lib/m.swift", "// m\n\nfunc main() {\n\trun()\n}\n\nfunc run() {\n}\n");
}

test "read defs: json=true items and the nearest names match the reference" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try put_lang_files(&fixture);
    // One symbol: its matches as a bare list, the doc line first, the declaration line apart.
    const one = try fixture.call(
        files.read,
        "{\"path\":\"a.odin\",\"symbol\":\"helper\",\"json\":true}",
        false,
    );
    try testing.expect(!one.failed);
    try testing.expectEqualStrings(
        "[{\"path\":\"a.odin\",\"name\":\"helper\",\"kind\":\"function\",\"first\":3,\"last\":6," ++
            "\"line\":4,\"signature\":\"helper :: proc(n: int) -> int\"," ++
            "\"label\":\"helper proc\"," ++
            "\"depth\":0}]",
        one.text,
    );
    // A missing name keeps its nearest names by edit distance.
    const missing = try fixture.call(
        files.read,
        "{\"path\":\"a.odin\",\"symbols\":[\"helper\",\"helpr\"],\"json\":true}",
        false,
    );
    try testing.expect(!missing.failed);
    try testing.expect(std.mem.find(
        u8,
        missing.text,
        "\"missing\":[{\"name\":\"helpr\",\"nearest\":[{\"path\":\"a.odin\",\"name\":\"helper\"",
    ) != null);
    // The text form names them too, then the where hint.
    const text = try fixture.call(files.read, "{\"path\":\"a.odin\",\"symbol\":\"helpr\"}", false);
    try testing.expect(text.failed);
    try testing.expect(std.mem.find(u8, text.text, "no definition \"helpr\" in a.odin") != null);
    try testing.expect(std.mem.find(
        u8,
        text.text,
        "nearest:\nhelper (function) a.odin:4-6\nhint: codemode grep{pattern=\"helpr\", regex=false}",
    ) != null);
    // A missing symbol with json=true fails with the text, not an empty list.
    const json_missing = try fixture.call(
        files.read,
        "{\"path\":\"a.odin\",\"symbol\":\"helpr\",\"json\":true}",
        false,
    );
    try testing.expect(json_missing.failed);
    try testing.expect(std.mem.startsWith(u8, json_missing.text, "no definition \"helpr\""));
    // An outline is a bare list without paths; a region one item or none.
    const outline = try fixture.call(
        files.read,
        "{\"path\":\"a.odin\",\"outline\":true,\"json\":true}",
        false,
    );
    const outline_head = "[{\"name\":\"helper\",\"kind\":\"function\"";
    try testing.expect(std.mem.startsWith(u8, outline.text, outline_head));
    const region = try fixture.call(
        files.read,
        "{\"path\":\"a.odin\",\"region\":7,\"json\":true}",
        false,
    );
    try testing.expectEqualStrings("[]", region.text);
}

test "read defs: symbols, kinds, outline and body across languages, folders and JSON" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try put_lang_files(&fixture);
    // The cases of the reference: Odin, Python, TypeScript and C have built-in grammars; the
    // Swift file has none (line-based guesses).
    const Case = struct { args: []const u8, bad: bool, want: []const []const u8 };
    const cases = [_]Case{
        // case 1
        .{
            .args = "{\"path\":\"a.odin\",\"symbols\":[\"helper\",\"Thing\"]}",
            .bad = false,
            .want = &.{
                "helper · a.odin:4-6 · 3 lines + 1 doc line\n     3#38\t// Doc of helper." ++
                    "\n",
                "     6#14\t}\n\nThing · a.odin:8-10 · 3 lines\n     8#68\tThing :: struct {" ++
                    "\n",
            },
        },
        // case 5
        .{
            .args = "{\"path\":\"lib/m.ts\",\"symbols\":[\"add\",\"Shape.area\"]}",
            .bad = false,
            .want = &.{
                "add · lib/m.ts:2-4 · 3 lines + 1 doc line\n     1#22\t// Doc of add.\n",
                "Shape.area · lib/m.ts:7-9 · 3 lines\n     7#f0\t  area(): number {\n",
            },
        },
        // case 6
        .{
            .args = "{\"path\":\"lib/m.ts\",\"kinds\":[\"function\",\"class\"],\"body\":true}",
            .bad = false,
            .want = &.{
                "add · lib/m.ts:2-4",
                "Shape · lib/m.ts:6-10 · 5 lines\n     6#2d\tclass Shape {\n     7#f0\t  area" ++
                    "(): number {\n",
            },
        },
        // case 7
        .{
            .args = "{\"path\":\"lib/m.ts\",\"kinds\":[\"interface\"],\"outline\":true}",
            .bad = false,
            .want = &.{
                "summary: 1 definition in lib/m.ts (14 lines, typescript)\n",
                "  12-14,interface,Named\n",
            },
        },
        // case 9
        .{
            .args = "{\"path\":\"lib/m.c\",\"kinds\":[\"function\"],\"body\":true}",
            .bad = false,
            .want = &.{
                "sum · lib/m.c:4-6",
                "helper · lib/m.c:12-12",
            },
        },
        // case 13
        .{
            .args = "{\"path\":\"lib/m.swift\",\"symbols\":[\"run\",\"main\"]}",
            .bad = false,
            .want = &.{
                "run · lib/m.swift:7-8 · 2 lines  [no grammar: a line-based guess]\n" ++
                    "     7#78\tfunc run() {\n",
                "main · lib/m.swift:3-5",
            },
        },
        // case 14
        .{
            .args = "{\"path\":\"lib/m.swift\",\"kinds\":[\"function\"],\"outline\":true}",
            .bad = false,
            .want = &.{
                "summary: 2 definitions in lib/m.swift (8 lines, no grammar: line-based guesses)\n",
            },
        },
        // case 15
        .{
            .args = "{\"path\":\"lib\",\"symbols\":[\"nowhere\"]}",
            .bad = true,
            .want = &.{
                "no definition \"nowhere\" in lib (no file holds \"nowhere\")",
            },
        },
        // case 16
        .{
            .args = "{\"path\":\"a.odin\",\"kinds\":[\"widget\"],\"outline\":true}",
            .bad = true,
            .want = &.{
                "unknown kind \"widget\"; kinds: class, constant, enum, function, interfa" ++
                    "ce, macro, method, module, section, struct, type, union, variable",
            },
        },
        // case 17
        .{
            .args = "{\"path\":\"a.odin\",\"body\":true}",
            .bad = false,
            .want = &.{
                "helper · a.odin:4-6",
                "Thing · a.odin:8-10",
            },
        },
        // case 18
        .{
            .args = "{\"path\":\"lib/m.py\",\"body\":true}",
            .bad = false,
            .want = &.{
                "top · lib/m.py:4-5",
                "Box · lib/m.py:8-15",
            },
        },
        // case 19
        .{
            .args = "{\"path\":\"lib/m.c\",\"kinds\":[\"functions\"],\"outline\":true}",
            .bad = false,
            .want = &.{
                "summary: 2 definitions in lib/m.c",
            },
        },
        // case 20
        .{
            .args = "{\"path\":\"a.odin\",\"kinds\":[\"procs\"],\"outline\":true}",
            .bad = false,
            .want = &.{
                "summary: 1 definition in a.odin (10 lines, odin)\n",
                "  4-6,function,helper\n",
            },
        },
        // case 21
        .{
            .args = "{\"path\":\"lib/m.py\",\"kinds\":[\"Classes\"],\"outline\":true}",
            .bad = false,
            .want = &.{
                "  8-15,class,Box\n",
            },
        },
        // case 22
        .{
            .args = "{\"path\":\"a.odin\",\"symbols\":[\"nope\",\"zilch\"]}",
            .bad = true,
            .want = &.{
                "no definition \"nope\" in a.odin (3 definitions)",
                "no definition \"zilch\"",
            },
        },
        // case 24
        .{
            .args = "{\"path\":\"lib\",\"body\":true}",
            .bad = true,
            .want = &.{
                "is a folder",
            },
        },
        // case 26
        .{
            .args = "{\"path\":\".\",\"symbols\":[\"Thing\"],\"json\":true}",
            .bad = false,
            .want = &.{
                "{\"items\":[],\"ambiguous\":[{\"name\":\"Thing\",\"items\":[{\"path\":\"" ++
                    "a.odin\",\"name\":\"Thing\"",
            },
        },
        // The Python and C cases.
        .{
            .args = "{\"path\":\"lib/m.py\",\"symbols\":[\"top\",\"Box.put\",\"nope\"]}",
            .bad = false,
            .want = &.{
                "top · lib/m.py:4-5 · 2 lines + 1 doc line\n     3#93\t# Doc of top.\n",
                "Box.put · lib/m.py:14-15 · 2 lines\n    14#cd\t    def put(self, x):\n",
                "no definition \"nope\" in lib/m.py (4 definitions); nearest:\n" ++
                    "top (function) lib/m.py:4-5",
            },
        },
        .{
            .args = "{\"path\":\"lib/m.py\",\"kinds\":[\"class\"],\"outline\":true}",
            .bad = false,
            .want = &.{
                "summary: 1 definition in lib/m.py (15 lines, python)\nshown: all\n" ++
                    "symbols[1]{lines,kind,name}:\n  8-15,class,Box\n",
            },
        },
        .{
            .args = "{\"path\":\"lib/m.py\",\"kinds\":[\"method\"],\"body\":true}",
            .bad = false,
            .want = &.{
                "Box.get · lib/m.py:11-12 · 2 lines\n    11#59\t",
                "Box.put · lib/m.py:14-15 · 2 lines\n",
            },
        },
        .{
            .args = "{\"path\":\"lib/m.c\",\"symbols\":[\"sum\",\"helper\"]}",
            .bad = false,
            .want = &.{
                "sum · lib/m.c:4-6 · 3 lines + 1 doc line\n     3#b9\t// Doc of sum.\n",
                "helper · lib/m.c:12-12 · 1 line\n    12#ec\tstatic void helper(void) {}\n",
            },
        },
        .{
            .args = "{\"path\":\"lib/m.c\",\"kinds\":[\"struct\"],\"outline\":true}",
            .bad = false,
            .want = &.{
                "summary: 1 definition in lib/m.c (12 lines, c)\n",
                "  8-10,struct,point\n",
            },
        },
        .{
            .args = "{\"path\":\".\",\"symbols\":[\"helper\",\"sum\",\"Thing\"]}",
            .bad = false,
            .want = &.{
                "sum · lib/m.c:4-6 · 3 lines + 1 doc line\n",
                "2 definitions of \"helper\"; name one with Parent.Name or path=\n" ++
                    "helper (function) a.odin:4-6\nhelper (function) lib/m.c:12-12\n",
                "2 definitions of \"Thing\"",
            },
        },
        .{
            .args = "{\"path\":\"lib\",\"symbols\":[\"Box.get\",\"Shape\"]}",
            .bad = false,
            .want = &.{
                "Box.get · lib/m.py:11-12 · 2 lines\n",
                "Shape · lib/m.ts:6-10 · 5 lines\n",
            },
        },
        .{
            .args = "{\"path\":\"lib\",\"kinds\":[\"function\"],\"outline\":true}",
            .bad = false,
            .want = &.{
                "summary: 4 definitions in 3 files under lib\nshown: all\n",
                "\"lib/m.c\"[2]{lines,kind,name}:\n  4-6,function,sum\n" ++
                    "  12-12,function,helper\n",
                "\"lib/m.py\"[1]:\n  4-5,function,top\n",
            },
        },
        .{
            .args = "{\"path\":\"lib/m.py\",\"symbols\":[\"top\",\"nope\"],\"json\":true}",
            .bad = false,
            .want = &.{
                "{\"items\":[{\"path\":\"lib/m.py\",\"name\":\"top\",\"kind\":\"function\"," ++
                    "\"first\":3,\"last\":5,\"line\":4,\"signature\":\"def top(a):\"," ++
                    "\"label\":\"def top\",\"depth\":0,\"text\":\"# Doc of top.\\ndef top(a):" ++
                    "\\n    return a\"}],\"missing\":[{\"name\":\"nope\",\"nearest\":[{\"path\":" ++
                    "\"lib/m.py\",\"name\":\"top\"",
            },
        },
        .{
            .args = "{\"path\":\"lib/m.c\",\"kinds\":[\"function\"],\"body\":true,\"json\":true}",
            .bad = false,
            .want = &.{
                "\"name\":\"sum\"",
                "\"text\":\"// Doc of sum.\\nint sum(int a, int b) {\\n\\treturn a + b;\\n}\"",
                "\"name\":\"helper\"",
            },
        },
    };
    for (cases) |case| {
        const result = try fixture.call(files.read, case.args, false);
        errdefer std.debug.print("{s}\n<<{s}>>\n", .{ case.args, result.text });
        try testing.expectEqual(case.bad, result.failed);
        var at: usize = 0;
        for (case.want) |want| {
            const found = std.mem.find(u8, result.text[at..], want) orelse
                return error.TestUnexpectedResult;
            at += found + want.len;
        }
    }
}

// reference: src/harness/read_tags_support_test.odin:37
test "reference test_read_folder_incomplete_is_not_miss" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var name_buffer: [32]u8 = undefined;
    for (0..CANDIDATES_MAX + 1) |index| {
        const name = try std.mem.print(&name_buffer, "many/f{d:0>3}.odin", .{index});
        try fixture.put(name, "package a\nneedle :: proc() {}\n");
    }
    const many_args = [_][]const u8{
        "{\"path\":\"many\",\"symbol\":\"needle\"}",
        "{\"path\":\"many\",\"symbols\":[\"needle\"]}",
        "{\"path\":\"many\",\"symbol\":\"needle\",\"skeleton\":true}",
    };
    for (many_args) |args| {
        const many = try fixture.call(files.read, args, false);
        try testing.expect(many.failed);
        try testing.expect(std.mem.find(u8, many.text, "incomplete symbol search") != null);
        try testing.expect(std.mem.find(u8, many.details_json, "\"incomplete\":true") != null);
    }
    try fixture.put("fallback/a.swift", "// needle\n");
    const fallback = try fixture.call(
        files.read,
        "{\"path\":\"fallback\",\"symbol\":\"needle\"}",
        false,
    );
    try testing.expect(fallback.failed);
    try testing.expect(std.mem.find(u8, fallback.text, "absence is not established") != null);
    // A candidate with only line-based guesses beside the file that holds the definition.
    try fixture.put("guessed/a_test.swift", "// needle is used here\n");
    try fixture.put("guessed/b.swift", "func needle() {}\n");
    const guessed_args = [_][]const u8{
        "{\"path\":\"guessed\",\"symbol\":\"needle\"}",
        "{\"path\":\"guessed\",\"symbols\":[\"needle\"]}",
        "{\"path\":\"guessed\",\"symbol\":\"needle\",\"skeleton\":true}",
    };
    for (guessed_args) |args| {
        const guessed = try fixture.call(files.read, args, false);
        try testing.expect(!guessed.failed);
        try testing.expect(std.mem.find(u8, guessed.text, "func needle") != null);
        try testing.expect(std.mem.find(u8, guessed.text, "(note: incomplete symbol search: " ++
            "candidate guessed/a_test.swift has only line-based guesses") != null);
    }
    // A name a guessed candidate holds but none defines keeps the error.
    const here = try fixture.call(files.read, "{\"path\":\"guessed\",\"symbol\":\"here\"}", false);
    try testing.expect(here.failed);
    try testing.expect(std.mem.find(u8, here.text, "incomplete symbol search") != null);
    var stop: std.atomic.Value(bool) = .init(true);
    fixture.context.stop = &stop;
    const cancelled_read = try fixture.call(files.read, many_args[1], false);
    try testing.expect(cancelled_read.failed);
    try testing.expect(
        std.mem.find(u8, cancelled_read.details_json, "\"incomplete\":true") != null,
    );
}

test "read defs: a kinds body read over the read cap lists the rest with their ranges" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    // The reference's fixture: 40 procedures of about 2 KB each.
    var big: std.ArrayList(u8) = .empty;
    try big.appendSlice(arena, "package big\n");
    for (0..40) |index| {
        try big.print(arena, "\nbig_{d:0>2} :: proc() {{\n", .{index});
        for (0..40) |_| try big.appendSlice(
            arena,
            "\tx := \"padding padding padding padding padding\"\n",
        );
        try big.appendSlice(arena, "}\n");
    }
    try fixture.put("big.odin", big.items);
    const body_args = "{\"path\":\"big.odin\",\"kinds\":[\"function\"],\"body\":true}";
    const body = try fixture.call(files.read, body_args, false);
    try testing.expect(!body.failed);
    try testing.expect(body.text.len <= files.READ_TEXT_MAX + 4096);
    try testing.expect(
        std.mem.find(u8, body.text, "big_00 · big.odin:3-44 · 42 lines\n") != null,
    );
    const note = std.mem.find(u8, body.text, " more definitions over the 50 KB read cap: " ++
        "read them with symbols=[...] or offset/limit]\nbig_") orelse 0;
    try testing.expect(note > 0);
    try testing.expect(std.mem.endsWith(u8, body.text, "big_39 (function) big.odin:1680-1721\n"));
    const named_args = "{\"path\":\"big.odin\",\"symbols\":[\"big_00\",\"big_39\"],\"json\":true}";
    const named = try fixture.call(files.read, named_args, false);
    try testing.expect(std.mem.find(u8, named.text, "\"name\":\"big_39\"") != null);
    try testing.expect(std.mem.find(u8, named.text, "\"more\"") == null);
    const listed_args = "{\"path\":\"big.odin\",\"kinds\":[\"function\"],\"body\":true," ++
        "\"json\":true}";
    const listed = try fixture.call(files.read, listed_args, false);
    // JSON escapes add to the text.
    try testing.expect(std.mem.find(
        u8,
        listed.text,
        ",\"more\":[{\"path\":\"big.odin\",\"name\":\"big_",
    ) != null);
    try testing.expect(listed.text.len <= files.READ_TEXT_MAX * 5 / 4);
    // A file over the outline size with a grammar: the outline.
    const outline = try fixture.call(files.read, "{\"path\":\"big.odin\"}", false);
    try testing.expect(std.mem.startsWith(u8, outline.text, "[big.odin is "));
    try testing.expect(std.mem.find(u8, outline.text, " KB, 1721 lines: its outline; full=true " ++
        "reads it all, symbols=[...] the definitions, offset/limit a range]\nsummary: 40 " ++
        "definitions in big.odin (odin)\nshown: all\nsymbols[40]{lines,kind,name}:\n" ++
        "  3-44,function,big_00\n") != null);
    // full=true, an offset or a file with no grammar: the lines.
    try fixture.put("big.txt", big.items);
    const line_args = [_][]const u8{
        "{\"path\":\"big.odin\",\"full\":true}",
        "{\"path\":\"big.odin\",\"offset\":1}",
        "{\"path\":\"big.txt\"}",
    };
    for (line_args) |args| {
        const lines = try fixture.call(files.read, args, false);
        try testing.expect(
            std.mem.find(u8, lines.text, "{line\ttext:raw}:\n  1#a1\tpackage big\n") != null,
        );
    }
}

// reference: src/harness/read_tags_support_test.odin:10-28
test "reference test_read_outline_support_and_misses: receiver cases" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("a.odin", "package a\nknown :: proc() {}\n");
    try fixture.put("b.kt", "fun known() {}\n");
    try fixture.put("c.sh", "known() { :; }\n");
    const miss = try fixture.call(files.read, "{\"path\":\"a.odin\",\"symbol\":\"absent\"}", false);
    try testing.expect(miss.failed);
    try testing.expect(std.mem.startsWith(u8, miss.text, "no definition"));
    // A usable outline's real miss is not a capability failure.
    try testing.expectEqualStrings("", miss.details_json);
    const kotlin = try fixture.call(files.read, "{\"path\":\"b.kt\",\"symbol\":\"absent\"}", false);
    try testing.expect(kotlin.failed);
    try testing.expect(std.mem.find(u8, kotlin.text, "absence is not established") != null);
    try testing.expect(
        std.mem.find(u8, kotlin.details_json, "\"state\":\"missing_install\"") != null,
    );
    const shell_args = "{\"path\":\"c.sh\",\"outline\":true,\"json\":true}";
    const shell = try fixture.call(files.read, shell_args, false);
    try testing.expect(!shell.failed);
    try testing.expect(std.mem.startsWith(u8, shell.text, "["));
    try testing.expect(
        std.mem.find(u8, shell.details_json, "\"state\":\"no_upstream_outline\"") != null,
    );
}

test "read defs: a byte cut names the total and the next offset, a long line its length" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const lines = try arena.alloc(u8, 101 * 1000);
    for (0..1000) |index| {
        @memset(lines[index * 101 ..][0..100], 'y');
        lines[index * 101 + 100] = '\n';
    }
    try fixture.put("a", lines);
    const page = try fixture.call(files.read, "{\"path\":\"a\"}", false);
    try testing.expect(!page.failed);
    try testing.expect(std.mem.find(u8, page.text, " of 1000\ntext[") != null);
    try testing.expect(
        std.mem.find(u8, page.text, "[output cut at 51200 bytes; read on with lines={") != null,
    );
    const long = try arena.alloc(u8, 3000);
    @memset(long, 'z');
    try fixture.put("b", long);
    const cut = try fixture.call(files.read, "{\"path\":\"b\"}", false);
    try testing.expect(std.mem.find(
        u8,
        cut.text,
        "… [line cut: 2000 of 3000 bytes shown]\n" ++
            "[1 long lines cut at 2000 bytes; codemode read{path=..., whole=true} gives the exact bytes]\n",
    ) != null);
}

// reference: src/harness/bounded_read_test.odin:232
test "read defs: bounded_read defaults, errors, direct cancel ignored, batch cancel before start" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    // This reference directory has only the file "a".
    try fixture.tmp.dir.deleteTree(testing.io, "src");
    try fixture.put("a", "first\r\nsecond\n");
    // A checkout of its own: the miss hint looks for the same name in it, not in the live one.
    try fixture.tmp.dir.createDirPath(testing.io, ".git");
    // A direct read never checks the cancel flag; a batch checks it before the start.
    var stop: std.atomic.Value(bool) = .init(true);
    fixture.context.stop = &stop;
    const whole = "path: a\nlines: 1-2 of 2\ntext[2\t]{line\ttext:raw}:\n" ++
        "  1#50\tfirst\n  2#5a\tsecond\n";
    const Case = struct { args: []const u8, failed: bool, text: []const u8 };
    const cases = [_]Case{
        .{ .args = "{\"path\":\"a\"}", .failed = false, .text = whole },
        .{
            .args = "{\"path\":\"a\",\"offset\":1.9,\"limit\":1.1}",
            .failed = false,
            .text = "path: a\nlines: 1-1 of 2\ntext[1\t]{line\ttext:raw}:\n  1#50\tfirst\n",
        },
        .{
            .args = "{\"path\":\"a\",\"offset\":\"bad\",\"limit\":\"bad\"}",
            .failed = false,
            .text = whole,
        },
        .{
            .args = "{\"path\":\".\"}",
            .failed = true,
            .text = ". is a folder, not a file: list it with grep{path=...} or " ++
                "grep{glob=\"dir/**/*.ext\"}",
        },
    };
    for (cases) |case| {
        const result = try fixture.call(files.read, case.args, false);
        try testing.expectEqual(case.failed, result.failed);
        try testing.expectEqualStrings(case.text, result.text);
    }
    const absent = try fixture.call(files.read, "{\"path\":\"absent\"}", false);
    try testing.expect(absent.failed);
    try testing.expectEqualStrings(
        "cannot read absent: Not_Exist\nNearest folder that exists: .. It has: a.",
        absent.text,
    );

    // Pre-cancelled batch: a single read call for "absent" never starts and returns
    // "cancelled before it started" (reference: src/harness/bounded_read_test.odin:250-257).
    const Native = @import("../agent/agent.zig");
    const History = @import("../agent/history.zig");
    const fake = @import("../providers/fake.zig");
    const Descriptor = @import("../providers/descriptor.zig").Descriptor;
    const FakeClock = @import("../clock.zig").FakeClock;
    const Harness = @import("harness.zig");
    const agent_tools = @import("agent_tools.zig");

    const PreCancel = struct {
        native: *Native,
        triggered: std.Io.Event = .unset,
        fn cancel(ctx: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.native.stop.store(true, .release);
            self.triggered.set(testing.io);
        }
    };
    const replies = [_]fake.Reply{
        .{ .script = .{
            .tool = "absent",
            .tool_name = "read",
            .tool_args = "{\"path\":\"absent\"}",
        } },
        .{ .script = .{ .text = "done" } },
    };
    var server = try fake.Server.init(testing.io, 0, &replies);
    defer server.deinit(testing.io, testing.allocator);
    var serving = try testing.io.concurrent(
        fake.Server.serve,
        .{ &server, testing.io, testing.allocator },
    );
    defer serving.cancel(testing.io) catch |err| std.log.debug("bounded_read fake: {t}", .{err});
    var url_buf: [64]u8 = undefined;
    const descriptor: Descriptor = .{
        .id = "fake",
        .base_url = server.url(&url_buf),
        .auth = .bearer,
        .wire = .chat,
    };
    var clock: FakeClock = .{};
    clock.set_wall_ms(1_800_000_000_000);
    var harness: Harness = undefined;
    try harness.init(.{
        .gpa = testing.allocator,
        .io = testing.io,
        .clock = clock.clock(),
        .guard = .{ .kind = .passthrough, .available = false },
        .profiles = &.{null},
        .root = fixture.context.root,
        .home = fixture.context.root,
        .env = &.{"PATH=/usr/bin:/bin"},
        .spill_dir = fixture.context.root,
        .bash = "/bin/bash",
    });
    defer harness.deinit();
    var native: Native = undefined;
    var pre_cancel: PreCancel = .{ .native = &native };
    native = .init(testing.allocator, testing.io, clock.clock(), .{
        .descriptor = &descriptor,
        .credential = .{ .secret = "test-key" },
        .model = "m",
        .session = "s_bounded_read",
        .parts = .{ .cwd = fixture.context.root, .date = "2026-12-01" },
        .secrets_refresh = .{ .context = &pre_cancel, .refresh_fn = PreCancel.cancel },
    });
    defer native.deinit();
    native.tools = agent_tools.of(&harness);
    const batch_agent = native.agent();
    try batch_agent.prompt(.{ .text = "read absent" });
    try pre_cancel.triggered.waitTimeout(testing.io, .{
        .duration = .{ .clock = .awake, .raw = .fromSeconds(5) },
    });
    try testing.expect(batch_agent.abort());
    try testing.expect(batch_agent.next() == null);
    const messages = native.history.items();
    try testing.expect(messages.len >= 3);
    const results = messages[2].blocks;
    try testing.expectEqual(@as(usize, 1), results.len);
    const first_line, _ = std.mem.cutScalar(u8, results[0].tool_result.parts[0].text, '\n') orelse
        .{ results[0].tool_result.parts[0].text, "" };
    try testing.expectEqualStrings(History.NOT_STARTED, first_line);
    try testing.expectEqualStrings("cancelled before it started", first_line);
    try testing.expect(results[0].tool_result.is_error);
}

test "read defs: a C struct field is a variable in the outline, a nested struct a struct" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("n.c", "struct outer {\n    struct inner {\n        int a;\n    } in;\n" ++
        "    int b;\n};\n\nint main(void) {\n    return 0;\n}\n");
    const outline = try fixture.call(files.read, "{\"path\":\"n.c\",\"outline\":true}", false);
    try testing.expectEqualStrings(
        "summary: 6 definitions in n.c (10 lines, c)\nshown: all\n" ++
            "symbols[6]{lines,kind,name}:\n  1-6,struct,outer\n  2-4,variable,in\n" ++
            "  2-4,struct,inner\n  3-3,variable,a\n  5-5,variable,b\n  8-10,function,main\n",
        outline.text,
    );
}
test "read defs: a member variable's outline row carries its type in a type column" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    // The folder of the reference fixture holds only its two files.
    try fixture.tmp.dir.deleteTree(testing.io, "src");
    try fixture.put("a.odin", "package p\n\n// Doc of helper.\nhelper :: proc(n: int) -> int {\n" ++
        "\treturn n * 2\n}\n\nThing :: struct {\n\tx: int,\n}\n");
    try fixture.put("sub/b.odin", "package p\n\nhelper_two :: proc() {\n" ++
        "\tinner :: proc() {}\n}\n\n" ++
        "Thing :: struct {}\n");
    const one = try fixture.call(files.read, "{\"path\":\"a.odin\",\"outline\":true}", false);
    try testing.expectEqualStrings("summary: 3 definitions in a.odin (10 lines, odin)\n" ++
        "shown: all\n" ++
        "symbols[3]{lines,kind,name,type:raw}:\n  4-6,function,helper,\n  8-10,struct,Thing,\n" ++
        "  9-9,variable,x,int\n", one.text);
    const folder = try fixture.call(files.read, "{\"path\":\".\",\"outline\":true}", false);
    try testing.expect(!folder.failed);
    // The whole text of the reference binary for the same folder.
    try testing.expectEqualStrings("summary: 6 definitions in 2 files under .\nshown: all\n" ++
        "\"a.odin\"[3]{lines,kind,name,type:raw}:\n" ++
        "  4-6,function,helper,\n  8-10,struct,Thing,\n" ++
        "  9-9,variable,x,int\n\"sub/b.odin\"[3]:\n  3-5,function,helper_two,\n" ++
        "  4-4,function,inner,\n  7-7,struct,Thing,\n", folder.text);
}

// reference: src/harness/read_tags_test.odin:21
test "reference test_read_symbol" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.tmp.dir.deleteTree(testing.io, "src");
    try fixture.put("a.odin", "package p\n\n// Doc of helper.\nhelper :: proc(n: int) -> int {\n" ++
        "\treturn n * 2\n}\n\nThing :: struct {\n\tx: int,\n}\n");
    try fixture.put("sub/b.odin", "package p\n\nhelper_two :: proc() {\n\tinner :: proc() {}\n" ++
        "}\n\nThing :: struct {}\n");
    const helper_args = "{\"path\":\"a.odin\",\"symbol\":\"helper\"}";
    const helper = try fixture.call(files.read, helper_args, false);
    try testing.expect(!helper.failed);
    try testing.expectEqualStrings("helper · a.odin:4-6 · 3 lines + 1 doc line\n" ++
        "     3#38\t// Doc of helper.\n     4#46\thelper :: proc(n: int) -> int {\n" ++
        "     5#04\t\treturn n * 2\n     6#14\t}\n", helper.text);
    const upper =
        try fixture.call(files.read, "{\"path\":\"a.odin\",\"symbol\":\"HELPER\"}", false);
    try testing.expect(!upper.failed);
    try testing.expectEqualStrings(helper.text, upper.text);
    const lower = try fixture.call(files.read, "{\"path\":\".\",\"symbol\":\"thing\"}", false);
    try testing.expect(!lower.failed);
    try testing.expectEqualStrings("2 definitions of \"thing\"; name one with Parent.Name or " ++
        "path=\nThing (struct) a.odin:8-10\nThing (struct) sub/b.odin:7-7\n", lower.text);
    const exact = try fixture.call(files.read, "{\"path\":\".\",\"symbol\":\"Thing\"}", false);
    try testing.expect(!exact.failed);
    try testing.expectEqualStrings("2 definitions of \"Thing\"; name one with Parent.Name or " ++
        "path=\nThing (struct) a.odin:8-10\nThing (struct) sub/b.odin:7-7\n", exact.text);
    const part = try fixture.call(files.read, "{\"path\":\"a.odin\",\"symbol\":\"elp\"}", false);
    try testing.expect(!part.failed);
    try testing.expect(std.mem.startsWith(u8, part.text, "helper · a.odin:4-6 · 3 lines + " ++
        "1 doc line  [no exact \"elp\"]\n     3#38\t"));
    const held = try fixture.call(files.read, "{\"path\":\".\",\"symbol\":\"help\"}", false);
    try testing.expect(!held.failed);
    try testing.expect(std.mem.startsWith(u8, held.text, "no definition named \"help\"; 2 names " ++
        "hold it (symbol= one of them):\nhelper (function) a.odin:4-6\n" ++
        "helper_two (function) sub/b.odin:3-5\n"));
    const nested = try fixture.call(
        files.read,
        "{\"path\":\"sub\",\"symbol\":\"helper_two.inner\"}",
        false,
    );
    try testing.expect(!nested.failed);
    try testing.expect(std.mem.startsWith(
        u8,
        nested.text,
        "helper_two.inner · sub/b.odin:4-4 · 1 line\n     4#8c\t",
    ));
    const near = try fixture.call(files.read, "{\"path\":\"a.odin\",\"symbol\":\"helpr\"}", false);
    try testing.expect(near.failed);
    try testing.expect(std.mem.find(u8, near.text, "no definition \"helpr\" in a.odin") != null);
    try testing.expect(std.mem.find(u8, near.text, "nearest:\nhelper (function) a.odin:4-6\n" ++
        "hint: codemode grep{pattern=\"helpr\", regex=false}") != null);
    const nowhere = try fixture.call(files.read, "{\"path\":\".\",\"symbol\":\"nowhere\"}", false);
    try testing.expect(nowhere.failed);
    try testing.expect(std.mem.find(u8, nowhere.text, "no file holds") != null);
    const outline = try fixture.call(files.read, "{\"path\":\"a.odin\",\"outline\":true}", false);
    try testing.expectEqualStrings("summary: 3 definitions in a.odin (10 lines, odin)\n" ++
        "shown: all\nsymbols[3]{lines,kind,name,type:raw}:\n  4-6,function,helper,\n" ++
        "  8-10,struct,Thing,\n  9-9,variable,x,int\n", outline.text);
    const region = try fixture.call(files.read, "{\"path\":\"a.odin\",\"region\":5}", false);
    try testing.expectEqualStrings("helper · a.odin:4-6 · 3 lines + 1 doc line\n" ++
        "  helper :: proc(n: int) -> int", region.text);
    const outside = try fixture.call(files.read, "{\"path\":\"a.odin\",\"region\":7}", false);
    try testing.expect(std.mem.find(u8, outside.text, "outside every definition") != null);
    const structured = try fixture.call(
        files.read,
        "{\"path\":\"a.odin\",\"symbol\":\"helper\",\"json\":true}",
        false,
    );
    const want_structured =
        "[{\"path\":\"a.odin\",\"name\":\"helper\",\"kind\":\"function\"," ++
        "\"first\":3,\"last\":6,\"line\":4,\"signature\":\"helper :: proc(n: int) -> int\"," ++
        "\"label\":\"helper proc\",\"depth\":0}]";
    try testing.expectEqualStrings(want_structured, structured.text);
    const folder = try fixture.call(files.read, "{\"path\":\".\",\"outline\":true}", false);
    try testing.expect(!folder.failed);
    const folder_prefix =
        "summary: 6 definitions in 2 files under .\nshown: all\n" ++
        "\"a.odin\"[3]{lines,kind,name,type:raw}:\n  4-6,function,helper,\n";
    try testing.expect(std.mem.startsWith(u8, folder.text, folder_prefix));
    try testing.expect(std.mem.find(u8, folder.text, "\n\"sub/b.odin\"[3]:\n" ++
        "  3-5,function,helper_two,\n  4-4,function,inner,\n") != null);
    const folder_region = try fixture.call(files.read, "{\"path\":\"sub\",\"region\":3}", false);
    try testing.expect(folder_region.failed);
    try testing.expect(std.mem.find(u8, folder_region.text, "is a folder") != null);
    const body = try fixture.call(
        files.read,
        "{\"path\":\"a.odin\",\"symbol\":\"Thing\",\"body\":true}",
        false,
    );
    try testing.expect(!body.failed);
    try testing.expect(std.mem.startsWith(u8, body.text, "Thing · a.odin:8-10 · 3 lines\n"));
    const union_result = try fixture.call(
        files.read,
        "{\"path\":\"a.odin\",\"symbol\":\"Thing\",\"symbols\":[\"helper\"]}",
        false,
    );
    try testing.expect(!union_result.failed);
    try testing.expect(std.mem.startsWith(u8, union_result.text, "Thing · a.odin:8-10"));
    try testing.expect(std.mem.find(u8, union_result.text, "\nhelper · a.odin:4-6") != null);
    const skeleton = try fixture.call(files.read, "{\"path\":\"a.odin\",\"skeleton\":true}", false);
    try testing.expect(!skeleton.failed);
    try testing.expect(std.mem.startsWith(u8, skeleton.text, "summary: 3 definitions in a.odin"));
}

test "read defs: skeleton=true without a symbol reads the outline" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("a.odin", "package p\n\n// Doc of helper.\nhelper :: proc(n: int) -> int {\n" ++
        "\treturn n * 2\n}\n\nThing :: struct {\n\tx: int,\n}\n");
    const outline = try fixture.call(files.read, "{\"path\":\"a.odin\",\"skeleton\":true}", false);
    try testing.expect(!outline.failed);
    try testing.expectEqualStrings("summary: 3 definitions in a.odin (10 lines, odin)\n" ++
        "shown: all\nsymbols[3]{lines,kind,name,type:raw}:\n  4-6,function,helper,\n" ++
        "  8-10,struct,Thing,\n  9-9,variable,x,int\n", outline.text);
}

test "read defs: a region read ends at the signature, with no newline after it" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("a.odin", "package p\n\n// Doc of helper.\nhelper :: proc(n: int) -> int {\n" ++
        "\treturn n * 2\n}\n\nThing :: struct {\n\tx: int,\n}\n");
    const inside = try fixture.call(files.read, "{\"path\":\"a.odin\",\"region\":5}", false);
    try testing.expectEqualStrings("helper · a.odin:4-6 · 3 lines + 1 doc line\n" ++
        "  helper :: proc(n: int) -> int", inside.text);
    const outside = try fixture.call(files.read, "{\"path\":\"a.odin\",\"region\":7}", false);
    try testing.expectEqualStrings("a.odin:7 is outside every definition (3 in the file; " ++
        "outline=true lists them)", outside.text);
}

test "read defs: a region read shows a header over several lines as one line" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("a.odin", "package p\n\nensure :: proc(\n\ts: int,\n\tlast := false,\n" ++
        ") -> int {\n\treturn s\n}\n");
    const result = try fixture.call(files.read, "{\"path\":\"a.odin\",\"region\":7}", false);
    try testing.expectEqualStrings("ensure · a.odin:3-8 · 6 lines\n" ++
        "  ensure :: proc( s: int, last := false, ) -> int", result.text);
}

test "read defs: a skeleton shows a child header over several lines as one line" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("b.zig", "pub const S = struct {\n    pub fn add(\n        a: u32,\n" ++
        "        b: u32,\n    ) u32 {\n        return a + b;\n    }\n};\n");
    const result = try fixture.call(
        files.read,
        "{\"path\":\"b.zig\",\"symbol\":\"S\",\"skeleton\":true}",
        false,
    );
    try testing.expectEqualStrings("S · b.zig:1-8 · 8 lines [skeleton: children by " ++
        "declaration, bodies elided]\n     1\tpub const S = struct {\n" ++
        "     2\t    pub fn add( a: u32, b: u32, ) u32  … 3-7\n     8\t};\n", result.text);
}

test "read defs: a decorated definition starts at its decorator, a doc comment stays apart" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("a.odin", "package a\n\n// Doc.\n@(private)\nhidden :: proc() {\n}\n");
    try fixture.put("b.py", "import functools\n\n@functools.cache\ndef cached(x):\n    return x\n");
    const odin = try fixture.call(files.read, "{\"path\":\"a.odin\",\"outline\":true}", false);
    try testing.expect(std.mem.find(u8, odin.text, "\n  4-6,function,hidden\n") != null);
    const hidden =
        try fixture.call(files.read, "{\"path\":\"a.odin\",\"symbol\":\"hidden\"}", false);
    try testing.expect(std.mem.startsWith(u8, hidden.text, "hidden · a.odin:4-6 · 3 lines + " ++
        "1 doc line\n     3#46\t// Doc.\n"));
    const python = try fixture.call(files.read, "{\"path\":\"b.py\",\"outline\":true}", false);
    try testing.expect(std.mem.find(u8, python.text, "\n  3-5,function,cached\n") != null);
    const cached = try fixture.call(files.read, "{\"path\":\"b.py\",\"symbol\":\"cached\"}", false);
    try testing.expect(std.mem.startsWith(u8, cached.text, "cached · b.py:3-5 · 3 lines\n" ++
        "     3#ef\t@functools.cache\n"));
}

test "read defs: a symbol read stops at the 50 KB cap after the line that crosses it" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(testing.allocator);
    try data.appendSlice(testing.allocator, "\n\ndef huge():\n");
    for (0..2000) |_|
        try data.appendSlice(
            testing.allocator,
            "    x = 'padding padding padding padding padding'\n",
        );
    try fixture.put("big.py", data.items);
    const result = try fixture.call(files.read, "{\"path\":\"big.py\",\"symbol\":\"huge\"}", false);
    try testing.expect(std.mem.endsWith(u8, result.text, "\n   856#9f\t    x = 'padding padding " ++
        "padding padding padding'\n[cut at the 50 KB read cap: lines 3-856 shown, 1147 of 2001 " ++
        "left out; read on with lines={857, 2003}]\n"));
    data.clearRetainingCapacity();
    try data.appendSlice(testing.allocator, "package big\n\nhuge :: proc() {\n");
    for (0..2000) |_|
        try data.appendSlice(
            testing.allocator,
            "\tx := \"padding padding padding padding padding\"\n",
        );
    try data.appendSlice(testing.allocator, "}\n");
    try fixture.put("big.odin", data.items);
    const odin = try fixture.call(files.read, "{\"path\":\"big.odin\",\"symbol\":\"huge\"}", false);
    try testing.expect(std.mem.endsWith(u8, odin.text, "\n[cut at the 50 KB read cap: lines " ++
        "3-885 shown, 1119 of 2002 left out; read on with lines={886, 2004}]\n"));
}

test "read defs: a folder symbol found in a file without a grammar ends with the grammar hint" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("guessed/a_test.swift", "// needle is used here\n");
    try fixture.put("guessed/b.swift", "func needle() {}\n");
    const hint = "hint: swift grammar is not installed; fix: ask the user to press Install for " ++
        "swift on the grammar notice above the composer; line-based guesses do not establish " ++
        "symbol absence";
    const note = "(note: incomplete symbol search: candidate guessed/a_test.swift has only " ++
        "line-based guesses; symbol absence is not established; swift grammar is not " ++
        "installed; fix: ask the user to press Install for swift on the grammar notice above " ++
        "the composer; line-based guesses do not establish symbol absence; other definitions " ++
        "may be missed)";
    const expected = "needle · guessed/b.swift:1-1 · 1 line\n     1#7d\tfunc needle() {}\n\n" ++
        hint ++ "\n" ++ note;
    for ([_][]const u8{
        "{\"path\":\"guessed\",\"symbol\":\"needle\"}",
        "{\"path\":\"guessed\",\"symbols\":[\"needle\"]}",
    }) |args| {
        const result = try fixture.call(files.read, args, false);
        try testing.expectEqualStrings(expected, result.text);
    }
}

test "reference test_read_skeleton_callees" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.tmp.dir.deleteTree(testing.io, "src");
    try fx.put("a.odin", "package a\n\ntwice :: proc(n: int) -> int {\n\treturn n * 2\n}\n" ++
        "\nouter :: proc(n: int) -> int {\n\tinner :: proc(k: int) -> int {\n" ++
        "\t\treturn twice(k)\n\t}\n\treturn inner(n) // twice\n}\n");
    try fx.put("s.py", "def norm(k):\n    return k\n\nclass Store:\n" ++
        "    def get(self, key):\n        return norm(key)\n\n" ++
        "    def put(self, key):\n        self.get(key)\n");
    try fx.put("r.ts", "function clamp(n: number) {\n  return n\n}\n" ++
        "export function run(n: number) {\n  return clamp(n) + 'clamp'.length\n}\n");
    const unavailable = "callees unavailable: outline queries do not provide call references\n";
    const elided = " [skeleton: children by declaration, bodies elided]\n";
    const Case = struct {
        args: []const u8,
        prefix: []const u8,
        suffix: []const u8 = "",
        exact: bool = false,
        bad: bool = false,
    };
    const cases = [_]Case{
        .{
            .args = "{\"path\":\"a.odin\",\"symbol\":\"outer\",\"skeleton\":true}",
            .prefix = "outer · a.odin:7-12 · 6 lines" ++ elided ++
                "     7\touter :: proc(n: int) -> int {\n" ++
                "     8\t\tinner :: proc(k: int) -> int  … 9-10\n" ++
                "    11\t\treturn inner(n) // twice\n    12\t}\n",
            .exact = true,
        },
        .{
            .args = "{\"path\":\"a.odin\",\"symbol\":\"outer\",\"callees\":true}",
            .prefix = "outer · a.odin:7-12 · 6 lines\n     7#98\touter",
            .suffix = "    12#14\t}\n" ++ unavailable,
        },
        .{
            .args = "{\"path\":\"s.py\",\"symbol\":\"Store\",\"skeleton\":true,\"callees\":true}",
            .prefix = "Store · s.py:4-9 · 6 lines" ++ elided ++
                "     4\tclass Store:\n     5\t    def get(self, key):  … 6\n" ++
                "     7\t\n     8\t    def put(self, key):  … 9\n" ++ unavailable,
            .exact = true,
        },
        .{
            .args = "{\"path\":\"r.ts\",\"symbol\":\"run\",\"skeleton\":true,\"callees\":true}",
            .prefix = "run · r.ts:4-6 · 3 lines" ++ elided ++
                "     4\texport function run(n: number) {\n\t… body elided (5-6)\n" ++
                unavailable,
            .exact = true,
        },
        .{
            .args = "{\"path\":\"r.ts\",\"symbol\":\"clamp\",\"callees\":true}",
            .prefix = "",
            .suffix = unavailable,
        },
        .{
            .args = "{\"path\":\"s.py\",\"symbol\":\"nope\",\"skeleton\":true}",
            .prefix = "no definition \"nope\"",
            .bad = true,
        },
    };
    for (cases) |case| {
        const result = try fx.call(files.read, case.args, false);
        errdefer std.debug.print("{s}\n{s}\n", .{ case.args, result.text });
        try testing.expectEqual(case.bad, result.failed);
        if (case.exact) {
            try testing.expectEqualStrings(case.prefix, result.text);
        } else {
            try testing.expect(std.mem.startsWith(u8, result.text, case.prefix));
            try testing.expect(std.mem.endsWith(u8, result.text, case.suffix));
        }
    }
}

test "definitions cache: a warm ranged read and grep keep the uncached output; edits reparse" {
    const t = std.testing;
    const Trees = @import("../syntax/tree_finder.zig");
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var memory: std.heap.ArenaAllocator = .init(t.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", arena);
    const initial = "fn one() void {\n    return;\n}\n";
    try tmp.dir.writeFile(t.io, .{ .sub_path = "a.zig", .data = initial });
    const stamp = (try tmp.dir.statFile(t.io, "a.zig", .{})).mtime;
    var trees: Trees = .{ .io = t.io };
    defer trees.deinit();
    var ctx: files.Context = .{ .io = t.io, .root = root, .finder = trees.finder() };
    // A distinct vtable delegates to the same syntax parser, without the cache.
    var direct = ctx.finder.?.vtable.*;
    direct.calls = null;
    ctx.finder.?.vtable = &direct;
    const range = files.Args.parse(arena, "{\"path\":\"a.zig\",\"offset\":2,\"limit\":1}");
    const grep_args = files.Args.parse(
        arena,
        "{\"path\":\"a.zig\",\"pattern\":\"return\",\"expand\":\"definition\"}",
    );
    const plain = try files.read(arena, &ctx, range, false);
    try t.expectEqualStrings("[in one 1-3]", plain.nav);
    const expected = try files.grep(arena, &ctx, grep_args, false, .{
        .stop = .{ .io = t.io },
    });
    try t.expect(std.mem.find(u8, expected.text, "[in one ") != null);
    ctx.finder = trees.finder();
    _ = try files.read(arena, &ctx, range, false);
    var second: Trees = .{ .io = t.io };
    defer second.deinit();
    ctx.finder = second.finder();
    const hit = try files.read(arena, &ctx, range, false);
    try t.expectEqualStrings(plain.text, hit.text);
    try t.expectEqualStrings(plain.nav, hit.nav);
    // A production read seeded the definitions: a second finder needs no parser.
    try t.expectEqual(0, second.idle_count);
    const expanded = try files.grep(arena, &ctx, grep_args, false, .{
        .stop = .{ .io = t.io },
    });
    try t.expectEqualStrings(expected.text, expanded.text);
    try t.expectEqualStrings(expected.details_json, expanded.details_json);
    // Grep separately tests whether this file can supply references.
    for ([_][]const u8{ "two", "six", "longer" }, 0..) |name, i| {
        const path = if (i == 1) "replacement" else "a.zig";
        const modified = try arena.print("fn {s}() void {{\n    return;\n}}\n", .{name});
        try tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = modified });
        const file = try tmp.dir.openFile(t.io, path, .{ .mode = .read_write });
        try file.setTimestamps(t.io, .{ .modify_timestamp = .{ .new = stamp } });
        file.close(t.io);
        if (i == 1) try tmp.dir.rename(path, tmp.dir, "a.zig", t.io);
        const changed = try files.read(arena, &ctx, range, false);
        try t.expectEqualStrings(try arena.print("[in {s} 1-3]", .{name}), changed.nav);
        const changed_grep = try files.grep(arena, &ctx, grep_args, false, .{
            .stop = .{ .io = t.io },
        });
        const owner = try arena.print("[in {s} ", .{name});
        try t.expect(std.mem.find(u8, changed_grep.text, owner) != null);
    }
}
