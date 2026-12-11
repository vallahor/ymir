//! Tests for harness file tools (extracted from files.zig).

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const files_mod = @import("files.zig");
const catalog = @import("catalog.zig");
const PolicyGate = @import("../policy/gate.zig");
const cap = @import("cap.zig");
const rules = @import("../policy/rules.zig");
const TreeFinder = @import("../syntax/tree_finder.zig");
const missing_path = @import("missing.zig");
const edit_match = @import("edit_match.zig");
const outcome_pieces = @import("outcome_pieces.zig");
const Searcher = @import("../search/backends.zig");
const Ignore = @import("../search/ignore.zig");
const fff = @import("../search/fff.zig");
const write_target = @import("../platform/write_target.zig");
const Result = catalog.Result;

const Stop = files_mod.Stop;
const LINE_BYTES_MAX = files_mod.LINE_BYTES_MAX;
const RAW_BYTES_MAX = files_mod.RAW_BYTES_MAX;
const RAW_PAGE_BYTES_MAX = files_mod.RAW_PAGE_BYTES_MAX;
const GREP_FILE_BYTES_MAX = files_mod.GREP_FILE_BYTES_MAX;
const Search = files_mod.Search;
const Context = files_mod.Context;
const Args = files_mod.Args;
const fail = files_mod.fail;
const resolve = files_mod.resolve;
const load = files_mod.load;
const read = files_mod.read;
const write = files_mod.write;
const edit = files_mod.edit;
const walk = files_mod.walk;
const ranked_files = files_mod.ranked_files;
const grep = files_mod.grep;
const find = files_mod.find;
const ls = files_mod.ls;

const testing = std.testing;

const Fixture = struct {
    tmp: testing.TmpDir,
    root_buffer: [Io.Dir.max_path_bytes]u8 = undefined,
    context: Context = undefined,
    arena_state: std.heap.ArenaAllocator,

    fn init(fixture: *Fixture) !void {
        fixture.* = .{ .tmp = testing.tmpDir(.{}), .arena_state = .init(testing.allocator) };
        const length = try fixture.tmp.dir.realPath(testing.io, &fixture.root_buffer);
        fixture.context = .{ .io = testing.io, .root = fixture.root_buffer[0..length] };
    }

    fn deinit(fixture: *Fixture) void {
        fixture.arena_state.deinit();
        fixture.tmp.cleanup();
    }

    const Tool = fn (std.mem.Allocator, *const Context, Args, bool) error{OutOfMemory}!Result;
    const SearchTool = fn (
        std.mem.Allocator,
        *const Context,
        Args,
        bool,
        Search,
    ) error{OutOfMemory}!Result;

    fn call(
        fixture: *Fixture,
        comptime tool: Tool,
        args_json: []const u8,
        structured: bool,
    ) !Result {
        const arena = fixture.arena_state.allocator();
        return tool(arena, &fixture.context, Args.parse(arena, args_json), structured);
    }

    /// grep or find with the walk alone.
    fn search(
        fixture: *Fixture,
        comptime tool: SearchTool,
        args_json: []const u8,
        structured: bool,
    ) !Result {
        const arena = fixture.arena_state.allocator();
        return tool(
            arena,
            &fixture.context,
            Args.parse(arena, args_json),
            structured,
            .{ .stop = .{ .io = testing.io } },
        );
    }

    fn put(fixture: *Fixture, path: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(path)) |parent|
            try fixture.tmp.dir.createDirPath(testing.io, parent);
        try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
    }
};

fn reference_search(
    fixture: *Fixture,
    searcher: *Searcher,
    comptime tool: Fixture.SearchTool,
    args: []const u8,
) error{OutOfMemory}!Result {
    const arena = fixture.arena_state.allocator();
    return tool(arena, &fixture.context, Args.parse(arena, args), false, .{
        .searcher = searcher,
        .stop = .after_ms(testing.io, null, 20_000),
    });
}

// reference: src/harness/search_regression_test.odin:18
test "reference search: scope and failure contract" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    try fixture.put("Case Space/Keep.odin", "syntax.Kind\n.Comment\nsyntax_color\n");
    try fixture.put("Case Space/drop.txt", "syntax_color\n");
    try fixture.put("Other/Outside.odin", "syntax_color\n");
    var searcher: Searcher = .init(testing.allocator, testing.io, fixture.context.root);
    defer searcher.deinit();
    const path_env = try testing.environ.getAlloc(arena, "PATH");
    const library = testing.environ.getAlloc(arena, "YMIR_FFF_LIB") catch |err| switch (err) {
        error.EnvironmentVariableMissing => "",
        else => return err,
    };
    try searcher.configure(.{ .path_env = path_env, .fff = .{ .override = library } });
    for ([_]Searcher.Order{ .rg, .builtin, .fff }) |backend| {
        searcher.set_order(backend);
        for ([_][]const u8{ "Case Space", "Case Space/Keep.odin" }, 0..) |path, index| {
            const args = try arena.print(
                "{{\"pattern\":\"syntax.Kind|\\\\.Comment|syntax_color\",\"path\":{f}," ++
                    "\"glob\":\"*.odin\",\"expand\":\"none\"}}",
                .{std.json.fmt(path, .{})},
            );
            const r = try reference_search(&fixture, &searcher, grep, args);
            const line = if (index == 1) "2:.Comment" else "Keep.odin:2:.Comment";
            errdefer std.debug.print("expected {q}, got {q}\n", .{ line, r.text });
            try testing.expect(!r.failed);
            try testing.expect(std.mem.find(u8, r.text, line) != null);
            try testing.expect(std.mem.find(u8, r.text, "drop.txt") == null);
            try testing.expect(std.mem.find(u8, r.text, "Outside.odin") == null);
        }
        const checks = [_]struct {
            tool: catalog.Kind,
            args: []const u8,
            want: []const u8,
        }{
            .{ .tool = .grep, .args =
            \\{"pattern":"nothing-here","path":"Case Space","glob":"*.odin"}
            , .want = "No matches" },
            .{ .tool = .grep, .args =
            \\{"pattern":"syntax_color","path":"Case Space","glob":"*.none"}
            , .want = "No matches" },
            .{ .tool = .find, .args =
            \\{"pattern":"*.none","path":"Case Space"}
            , .want = "No files" },
            .{ .tool = .find, .args =
            \\{"pattern":"*.odin","path":"Case Space"}
            , .want = "\"Case Space/\"[1]: Keep.odin" },
        };
        for (checks) |check_case| {
            const r = if (check_case.tool == .find)
                try reference_search(&fixture, &searcher, find, check_case.args)
            else
                try reference_search(&fixture, &searcher, grep, check_case.args);
            try testing.expect(!r.failed);
            try testing.expect(std.mem.find(u8, r.text, check_case.want) != null);
            if (check_case.tool == .find) {
                try testing.expect(std.mem.find(u8, r.text, "Outside.odin") == null);
            }
        }
        const missing = "{\"pattern\":\"*\",\"path\":\"missing-root\"}";
        for ([_]Result{
            try reference_search(&fixture, &searcher, grep, missing),
            try reference_search(&fixture, &searcher, find, missing),
        }) |r| {
            try testing.expect(r.failed);
            try testing.expect(std.mem.find(u8, r.text, "missing-root") != null);
            try testing.expect(std.mem.find(u8, r.text, "verify the path") != null);
            try testing.expect(std.mem.find(u8, r.text, "No matches") == null);
            try testing.expect(std.mem.find(u8, r.text, "No files") == null);
        }
        const file = try reference_search(&fixture, &searcher, find,
            \\{"pattern":"*.odin","path":"Case Space/Keep.odin"}
        );
        try testing.expect(file.failed);
        try testing.expect(std.mem.find(u8, file.text, "not a directory") != null);
    }
    searcher.set_order(.rg);
    const bad = try reference_search(&fixture, &searcher, grep,
        \\{"pattern":"[","path":"Case Space","glob":"*.odin"}
    );
    try testing.expect(bad.failed);
    try testing.expect(std.mem.find(u8, bad.text, "search failed (exit 2)") != null);
    try testing.expect(std.mem.find(u8, bad.text, "rg") == null);
    var launch_failure: Searcher = .init(testing.allocator, testing.io, fixture.context.root);
    defer launch_failure.deinit();
    launch_failure.rg = "/nonexistent/ymir-search-regression-rg";
    const fallback = try reference_search(&fixture, &launch_failure, grep,
        \\{"pattern":"syntax_color","path":"Case Space","glob":"*.odin"}
    );
    try testing.expect(!fallback.failed);
    try testing.expect(std.mem.find(u8, fallback.text, "Keep.odin") != null);
    var no_rg: Searcher = .init(testing.allocator, testing.io, fixture.context.root);
    defer no_rg.deinit();
    try no_rg.configure(.{ .path_env = fixture.context.root, .order = .rg });
    const r = try reference_search(&fixture, &no_rg, grep,
        \\{"pattern":"syntax_color","path":"Case Space","glob":"*.odin","expand":"none"}
    );
    try testing.expect(!r.failed);
    try testing.expectEqualStrings("Case Space/Keep.odin:3:syntax_color\n", r.text);
    try testing.expect(std.mem.find(u8, r.details_json, "\"search\":\"odin\"") != null);
}

// reference: src/harness/search_regression_test.odin:129
test "reference search: wildcard directory fallback" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    try fixture.put("scope*wild/keep.txt", "needle\n");
    try fixture.put("scopeOtherwild/outside.txt", "needle\n");
    const scope = try std.fs.path.join(arena, &.{ fixture.context.root, "scope*wild" });
    var searcher: Searcher = .init(testing.allocator, testing.io, fixture.context.root);
    defer searcher.deinit();
    const path_env = try testing.environ.getAlloc(arena, "PATH");
    const library = testing.environ.getAlloc(arena, "YMIR_FFF_LIB") catch |err| switch (err) {
        error.EnvironmentVariableMissing => "",
        else => return err,
    };
    try searcher.configure(.{ .path_env = path_env, .fff = .{ .override = library } });
    const query: Searcher.Query = .{
        .grep = .{ .pattern = "needle", .literal = false, .ignore_case = false },
    };
    const stop: Stop = .after_ms(testing.io, null, 20_000);
    try testing.expectEqual(null, try searcher.by_fff(arena, scope, query, 200, stop));
    const grep_args = "{\"pattern\":\"needle\",\"path\":\"scope*wild\",\"expand\":\"none\"}";
    searcher.set_order(.rg);
    const baseline = try reference_search(&fixture, &searcher, grep, grep_args);
    try testing.expect(!baseline.failed);
    try testing.expect(std.mem.find(u8, baseline.text, "keep.txt:1:needle") != null);
    try testing.expectEqualStrings("{\"search\":\"rg\"}", baseline.details_json);
    searcher.set_order(.fff);
    const selected = try reference_search(&fixture, &searcher, grep, grep_args);
    try testing.expect(!selected.failed);
    try testing.expect(std.mem.find(u8, selected.text, "keep.txt:1:needle") != null);
    try testing.expect(std.mem.find(u8, selected.text, "outside.txt") == null);
    try testing.expect(std.mem.find(u8, baseline.text, "outside.txt") == null);

    try testing.expectEqual(null, try searcher.by_fff(arena, scope, .list, 1000, stop));
    const dir: Context = .{ .io = testing.io, .root = scope };
    searcher.set_order(.rg);
    const find_args = Args.parse(arena, "{\"pattern\":\"*.txt\"}");
    const find_baseline = try find(arena, &dir, find_args, false, .{
        .searcher = &searcher,
        .stop = stop,
    });
    try testing.expect(!find_baseline.failed);
    try testing.expectEqualStrings("{\"search\":\"rg\"}", find_baseline.details_json);
    try testing.expectEqualStrings(
        "summary: 1 file in 1 folder\n\"./\"[1]: keep.txt\n",
        find_baseline.text,
    );
    searcher.set_order(.fff);
    const listed = try reference_search(&fixture, &searcher, find,
        \\{"pattern":"*.txt","path":"scope*wild"}
    );
    try testing.expect(!listed.failed);
    try testing.expect(std.mem.find(u8, listed.text, "keep.txt") != null);
    try testing.expect(std.mem.find(u8, listed.text, "outside.txt") == null);
}

// reference: src/harness/search_regression_test.odin:176
test "reference search: reject NUL before dispatch" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    var searcher: Searcher = .init(testing.allocator, testing.io, fixture.context.root);
    defer searcher.deinit();
    const cases = [_]struct { is_find: bool = false, field: []const u8, args: []const u8 }{
        .{ .field = "pattern", .args = "{\"pattern\":\"lower\\u0000missing\"}" },
        .{ .field = "pattern", .args = "{\"pattern\":\"lower\\u0000missing\",\"literal\":true}" },
        .{ .field = "path", .args = "{\"pattern\":\"lower\",\"path\":\".\\u0000missing\"}" },
        .{ .field = "glob", .args = "{\"pattern\":\"lower\",\"glob\":\"*.odin\\u0000missing\"}" },
        .{ .is_find = true, .field = "pattern", .args = "{\"pattern\":\"*.odin\\u0000missing\"}" },
        .{
            .is_find = true,
            .field = "path",
            .args = "{\"pattern\":\"*.odin\",\"path\":\".\\u0000missing\"}",
        },
    };
    for ([_]Searcher.Order{ .fff, .rg, .builtin }) |order| {
        searcher.set_order(order);
        for (cases) |case| {
            const result = if (case.is_find)
                try reference_search(&fixture, &searcher, find, case.args)
            else
                try reference_search(&fixture, &searcher, grep, case.args);
            const wanted = try arena.print("{s} must not contain NUL bytes", .{case.field});
            errdefer std.debug.print("{t} {s}: expected {q}, got {q}\n", .{
                order, case.args, wanted, result.text,
            });
            try testing.expect(result.failed);
            try testing.expect(std.mem.find(u8, result.text, wanted) != null);
        }
    }
}

// reference: src/harness/search_regression_test.odin:240
test "reference search: case regex and options" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    try fixture.put("case.txt", "lower\nLOWER\nSpace WORD\n\nliteral.dot\nliteralXdot\n_AZaz09\n");
    try fixture.put("second.txt", "other\n");
    var selected: Searcher = .init(testing.allocator, testing.io, fixture.context.root);
    defer selected.deinit();
    var rg: Searcher = .init(testing.allocator, testing.io, fixture.context.root);
    defer rg.deinit();
    const path = try testing.environ.getAlloc(arena, "PATH");
    const library = testing.environ.getAlloc(arena, "YMIR_FFF_LIB") catch |err| switch (err) {
        error.EnvironmentVariableMissing => null,
        else => return err,
    };
    try selected.configure(.{ .path_env = path, .order = .fff, .fff = .{ .override = library } });
    try rg.configure(.{ .path_env = path, .order = .rg });
    try testing.expectEqual(Searcher.Backend.fff, selected.order.load(.acquire).backends()[0]);
    const stop: Stop = .after_ms(testing.io, null, 20_000);
    const unsupported: Searcher.Query = .{
        .grep = .{ .pattern = "\\S+", .literal = false, .ignore_case = true },
    };
    const unsupported_result =
        try selected.by_fff(arena, fixture.context.root, unsupported, 200, stop);
    try testing.expectEqual(null, unsupported_result);
    const cases = [_]struct { pattern: []const u8, literal: bool = false, plain: bool = false }{
        .{ .pattern = "lower", .plain = true },
        .{ .pattern = "LOWER", .plain = true },
        .{ .pattern = "_AZaz09", .plain = true },
        .{ .pattern = "\\D+" },
        .{ .pattern = "\\S+" },
        .{ .pattern = "\\W+" },
        .{ .pattern = "literal.dot", .literal = true },
    };
    for (cases) |case| {
        for ([_]bool{ false, true }) |ignore_case| {
            const args = try arena.print(
                "{{\"pattern\":{f},\"ignoreCase\":{},\"literal\":{},\"expand\":\"none\"}}",
                .{ std.json.fmt(case.pattern, .{}), ignore_case, case.literal },
            );
            const baseline = try reference_search(&fixture, &rg, grep, args);
            try testing.expect(!baseline.failed);
            try testing.expectEqualStrings("{\"search\":\"rg\"}", baseline.details_json);
            const query: Searcher.Query = .{ .grep = .{
                .pattern = case.pattern,
                .ignore_case = ignore_case,
                .literal = case.literal,
            } };
            const direct = try selected.by_fff(arena, fixture.context.root, query, 200, stop);
            const supported = !ignore_case and (case.plain or case.literal);
            if (!supported) try testing.expectEqual(null, direct);
            if (supported and library != null) try testing.expect(direct != null);
            const result = try reference_search(&fixture, &selected, grep, args);
            errdefer std.debug.print("{s}: rg {q}, fff order {q}\n", .{
                args, baseline.text, result.text,
            });
            try testing.expect(!result.failed);
            if (direct != null) {
                try testing.expectEqualStrings("{\"search\":\"fff\"}", result.details_json);
            }
            const case_lines = 7;
            for (1..case_lines + 1) |line| {
                const marker = try arena.print("case.txt:{d}:", .{line});
                try testing.expectEqual(
                    std.mem.find(u8, baseline.text, marker) != null,
                    std.mem.find(u8, result.text, marker) != null,
                );
            }
        }
    }
    const limited = "{\"pattern\":\"literal\",\"limit\":1,\"expand\":\"none\"}";
    const walked = try fixture.search(grep, limited, false);
    try testing.expect(std.mem.startsWith(u8, walked.text, "[cut: 1 of 2 lines shown;"));
    try testing.expect(std.mem.find(u8, walked.text, "(2 matching lines in 1 files)") != null);
    if (library != null) {
        const result = try reference_search(&fixture, &selected, grep, limited);
        try testing.expect(!result.failed);
        try testing.expectEqualStrings("{\"search\":\"fff\"}", result.details_json);
        try testing.expectEqualStrings(
            "[cut: 1 of 2 lines shown; the last line says more]\ncase.txt:5:literal.dot\n" ++
                "[1 more lines: 1 of 2 lines shown (2 matching lines in 1 files); " ++
                "narrow the pattern or the path, or raise limit]\n",
            result.text,
        );
    }
    for ([_]*Searcher{ &selected, &rg }) |searcher| {
        const checks = [_]struct { options: []const u8, want: []const u8, absent: []const u8 = "" }{
            .{
                .options = "{\"pattern\":\"LOWER\",\"ignoreCase\":true}",
                .want = "\n  1,ref,lower\n",
            },
            .{
                .options = "{\"pattern\":\"\\\\S+\",\"ignoreCase\":true,\"expand\":\"none\"}",
                .want = "case.txt:2:LOWER",
            },
            .{
                .options = "{\"pattern\":\"literal.dot\",\"literal\":true}",
                .want = "literal.dot",
                .absent = "literalXdot",
            },
            .{
                .options = "{\"pattern\":\"LOWER\",\"context\":1}",
                .want = "Space WORD",
                .absent = "literal.dot",
            },
            .{
                .options = "{\"pattern\":\".\",\"limit\":1}",
                .want = "\nshown: 1 of ",
                .absent = "\n  2,",
            },
        };
        for (checks) |case| {
            const result = try reference_search(&fixture, searcher, grep, case.options);
            errdefer std.debug.print("expected {q}, got {q}\n", .{ case.want, result.text });
            try testing.expect(!result.failed);
            try testing.expect(std.mem.find(u8, result.text, case.want) != null);
            if (case.absent.len != 0) {
                try testing.expect(std.mem.find(u8, result.text, case.absent) == null);
            }
        }
        const find_args = "{\"pattern\":\"*.txt\",\"limit\":1}";
        const result = try reference_search(&fixture, searcher, find, find_args);
        try testing.expect(!result.failed);
        const summary = "\nshown: 1 of 2 files (limit=2 shows all)\n";
        try testing.expect(std.mem.find(u8, result.text, summary) != null);
    }
}

test "harness files: a tool path is trimmed and ~ is the home" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const context: Context = .{ .io = std.testing.io, .root = "/w/proj", .home = "/u/me" };
    const cases = [_][2][]const u8{
        .{ " .env", "/w/proj/.env" },
        .{ "\t/abs/p ", "/abs/p" },
        .{ "~", "/u/me" },
        .{ "~/k", "/u/me/k" },
        .{ "~//k", "/u/me/k" },
        .{ " ~/.ssh/x ", "/u/me/.ssh/x" },
        .{ "~x", "/w/proj/~x" },
        .{ "$HOME/a", "/w/proj/$HOME/a" },
    };
    for (cases) |case| {
        try std.testing.expectEqualStrings(case[1], try resolve(a, &context, case[0]));
    }
    const no_home: Context = .{ .io = std.testing.io, .root = "/w/proj" };
    try std.testing.expectEqualStrings("/w/proj/~/k", try resolve(a, &no_home, "~/k"));
}

test "harness files: read numbers lines, pages with offset and refuses binary files" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("a.txt", "one\r\ntwo\nthree\n");
    const all = try fixture.call(read, "{\"path\":\"a.txt\"}", true);
    try testing.expect(!all.failed);
    try testing.expectEqualStrings(
        "path: a.txt\nlines: 1-3 of 3\ntext[3\t]{line\ttext:raw}:\n  1\tone\n  2\ttwo\n  " ++
            "3\tthree\n",
        all.text,
    );
    try testing.expectEqualStrings(
        "{\"path\":\"a.txt\",\"first\":1,\"last\":3,\"total\":3,\"lines\":[\"one\",\"two\"," ++
            "\"three\"]}",
        all.details_json,
    );
    const page = try fixture.call(read, "{\"path\":\"a.txt\",\"offset\":2,\"limit\":1}", false);
    try testing.expectEqualStrings(
        "path: a.txt\nlines: 2-2 of 3\ntext[1\t]{line\ttext:raw}:\n  2\ttwo\n",
        page.text,
    );
    const past = try fixture.call(read, "{\"path\":\"a.txt\",\"offset\":9,\"limit\":2}", false);
    try testing.expect(!past.failed);
    try testing.expectEqualStrings("[offset 9 clamped: the file has 3 lines; its last lines " ++
        "follow]\npath: a.txt\nlines: 2-3 of 3\ntext[2\t]{line\ttext:raw}:\n  2\ttwo\n  " ++
        "3\tthree\n", past.text);
    try fixture.put("empty.txt", "");
    try testing.expectEqualStrings(
        "(empty.txt is empty)",
        (try fixture.call(read, "{\"path\":\"empty.txt\"}", false)).text,
    );
    const long = try fixture.arena_state.allocator().alloc(u8, LINE_BYTES_MAX + 5);
    @memset(long, 'y');
    try fixture.put("long.txt", long);
    const cut_line = try fixture.call(read, "{\"path\":\"long.txt\"}", false);
    try testing.expect(std.mem.endsWith(u8, cut_line.text, "y… [line cut: 2000 of 2005 bytes " ++
        "shown]\n[1 long lines cut at 2000 bytes; codemode read{path=..., whole=true} gives the exact " ++
        "bytes]\n"));
    const raw = try fixture.call(read, "{\"path\":\"a.txt\",\"raw\":true}", true);
    try testing.expectEqualStrings(
        "{\"path\":\"a.txt\",\"content\":\"one\\r\\ntwo\\nthree\\n\"}",
        raw.details_json,
    );
    try fixture.put("b.bin", "a\x00b");
    const binary = try fixture.call(read, "{\"path\":\"b.bin\",\"raw\":true}", true);
    try testing.expect(binary.failed);
    try testing.expectEqualStrings("b.bin is a binary file (3 bytes)", binary.text);
    const big = try fixture.arena_state.allocator().alloc(u8, RAW_BYTES_MAX + 1);
    @memset(big, 'x');
    try fixture.put("big.txt", big);
    const over = try fixture.call(read, "{\"path\":\"big.txt\",\"raw\":true}", true);
    try testing.expect(over.failed);
    try testing.expectEqualStrings("big.txt is 8388609 bytes, over the 8388608 of " ++
        "read{whole=true}, nothing read: stream it with for l, n in lines(path) do ... end " ++
        "(any size), or page it with read{path=..., offset=N, limit=M}", over.text);
    const gone = try fixture.call(read, "{\"path\":\"qqqq.txt\"}", false);
    try testing.expect(gone.failed);
    try testing.expectEqualStrings("cannot read qqqq.txt: Not_Exist\nNearest folder that " ++
        "exists: .. It has: a.txt, b.bin, big.txt, empty.txt, long.txt.", gone.text);
    try fixture.put("src/parser.zig", "");
    const near = try fixture.call(read, "{\"path\":\"src/parsr.zig\"}", false);
    try testing.expectEqualStrings("cannot read src/parsr.zig: Not_Exist\nNearest folder that " ++
        "exists: src. Close names there: parser.zig.", near.text);
    const folder = try fixture.call(read, "{\"path\":\"src\"}", false);
    try testing.expectEqualStrings(
        "src is a folder, not a file: list it with grep{path=...} or grep{glob=\"dir/**/*.ext\"}",
        folder.text,
    );
}

// reference: src/harness/nav_hint_test.odin:90
// The read result exposes the navigation line, not the parser's absolute path.
test "reference read range definition" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var trees: TreeFinder = .{ .io = testing.io };
    defer trees.deinit();
    fixture.context.finder = trees.finder();
    try fixture.put("src/a.odin", "package a\n\nFoo :: struct {\n\tx: int,\n}\n\n" ++
        "helper :: proc(n: int) -> int {\n\treturn n * 2\n}\n");
    try fixture.put("py/b.py", "class Box:\n    def get(self):\n        return 1\n\n" ++
        "def top(a):\n    return a\n");
    var many: Io.Writer.Allocating = .init(fixture.arena_state.allocator());
    try many.writer.writeAll("package many\n\n");
    for (0..8) |index| try many.writer.print("p{d} :: proc() {{}}\n\n", .{index});
    try fixture.put("many/c.odin", many.written());
    try fixture.put("many/d.py", "def a():\n    pass\ndef b():\n    pass\ndef c():\n    pass\n" ++
        "def d():\n    pass\ndef e():\n    pass\ndef f():\n    pass\n");
    try fixture.put("txt/notes.txt", "type foo\nstruct bar\n");
    const cases = [_]struct { args: []const u8, line: []const u8 }{
        .{
            .args = "{\"path\":\"src/a.odin\",\"offset\":8,\"limit\":2}",
            .line = "[in helper 7-9]",
        },
        .{ .args = "{\"path\":\"py/b.py\",\"offset\":3,\"limit\":1}", .line = "[in Box.get 2-3]" },
        .{ .args = "{\"path\":\"src/a.odin\",\"offset\":1,\"limit\":2}", .line = "" },
        .{ .args = "{\"path\":\"src/a.odin\"}", .line = "" },
        .{ .args = "{\"path\":\"src/a.odin\",\"symbol\":\"helper\"}", .line = "" },
        .{ .args = "{\"path\":\"src/a.odin\",\"offset\":8,\"raw\":true}", .line = "" },
        .{ .args = "{\"path\":\"txt/notes.txt\",\"offset\":1,\"limit\":2}", .line = "" },
    };
    for (cases) |case| {
        const result = try fixture.call(read, case.args, false);
        errdefer std.debug.print("{s}: {s}\n", .{ case.args, result.text });
        try testing.expect(!result.failed);
        try testing.expectEqualStrings(case.line, result.nav);
    }
}

// reference: src/harness/bounded_read_test.odin:192 (positional read cases)
// FileReadPositional returns bytes or an error, not a terminal status with bytes.
test "reference bounded read stream errors" {
    const Input = struct {
        var source: []const u8 = "";
        var chunk_bytes: usize = 0;
        var snapshot_bytes: u64 = 0;
        var terminal: ?Io.File.ReadPositionalError = null;

        fn read_at(
            _: ?*anyopaque,
            _: Io.File,
            dest: []const []u8,
            at: u64,
        ) Io.File.ReadPositionalError!usize {
            if (at >= source.len) {
                if (terminal) |err| return err;
                return 0;
            }
            const start: usize = @intCast(at);
            const count = @min(source.len - start, chunk_bytes, dest[0].len);
            @memcpy(dest[0][0..count], source[start..][0..count]);
            return count;
        }

        fn stat(ctx: ?*anyopaque, file: Io.File) Io.File.StatError!Io.File.Stat {
            var result = try testing.io.vtable.fileStat(ctx, file);
            result.size = snapshot_bytes;
            return result;
        }
    };
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("fixture", "");
    var vtable = testing.io.vtable.*;
    vtable.fileReadPositional = Input.read_at;
    vtable.fileStat = Input.stat;
    fixture.context.io.vtable = &vtable;
    const arena = fixture.arena_state.allocator();
    const unicode_line = "é😀\r\n";
    const source = try arena.alloc(u8, unicode_line.len * 5000);
    for (0..5000) |index| {
        const start = index * unicode_line.len;
        @memcpy(source[start..][0..unicode_line.len], unicode_line);
    }
    Input.source = source;
    Input.terminal = null;
    Input.snapshot_bytes = 0;
    for ([_]usize{ 1, 3, 65536 }) |chunk_bytes| {
        Input.chunk_bytes = chunk_bytes;
        const args = "{\"path\":\"fixture\",\"offset\":1,\"limit\":1000}";
        const page = try fixture.call(read, args, false);
        try testing.expect(!page.failed);
        try testing.expect(std.mem.find(u8, page.text, "\nlines: 1-1000 of 5000\n") != null);
        try testing.expect(std.mem.find(u8, page.text, "read on") == null);
    }

    // The file interface supplies InputOutput for a late I/O error, not Invalid_Argument.
    const line = "long line\n";
    const long_source = try arena.alloc(u8, line.len * 10000);
    for (0..10000) |index| @memcpy(long_source[index * line.len ..][0..line.len], line);
    Input.chunk_bytes = 1024;
    Input.terminal = error.InputOutput;
    for ([_][]const u8{ long_source, "\x00binary" }) |data| {
        Input.source = data;
        const args = "{\"path\":\"fixture\",\"offset\":1,\"limit\":100000}";
        const page = try fixture.call(read, args, false);
        try testing.expect(page.failed);
        try testing.expect(std.mem.startsWith(u8, page.text, "cannot read fixture:"));
    }

    Input.chunk_bytes = 2;
    Input.terminal = null;
    const args = "{\"path\":\"fixture\",\"offset\":1,\"limit\":1}";
    const expected = "path: fixture\nlines: 1-1 of 1\ntext[1\t]{line\ttext:raw}:\n  1\tabc\n";
    Input.source = "abc";
    Input.snapshot_bytes = 100;
    const shrunk = try fixture.call(read, args, false);
    try testing.expectEqualStrings(expected, shrunk.text);
    Input.source = "abc\nlater";
    Input.snapshot_bytes = 3;
    const grown = try fixture.call(read, args, false);
    try testing.expectEqualStrings(expected, grown.text);
}

test "harness files: a ranged folder read keeps the folder refusal" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("src/parser.zig", "");
    for ([_][]const u8{ "\"offset\":1", "\"limit\":1" }) |selector| {
        const arena = fixture.arena_state.allocator();
        const args = try arena.print("{{\"path\":\"src\",{s}}}", .{selector});
        const folder = try fixture.call(read, args, false);
        try testing.expect(folder.failed);
        try testing.expectEqualStrings("src is a folder, not a file: list it with grep{path=...} " ++
            "or grep{glob=\"dir/**/*.ext\"}", folder.text);
    }
    // No path reads the root, as an empty path does.
    const root = try fixture.call(read, "{}", false);
    try testing.expect(root.failed);
    try testing.expectEqualStrings(". is a folder, not a file: list it with grep{path=...} " ++
        "or grep{glob=\"dir/**/*.ext\"}", root.text);
}

// reference: src/harness/bounded_read_test.odin:160
test "harness reference: raw page text has exact line and byte boundaries" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("fixture", "a\r\n\nb\nlast");
    const cases = [_]struct { request: []const u8, expected: []const u8 }{
        .{
            .request = "{\"path\":\"fixture\",\"raw\":true,\"offset\":2,\"limit\":3}",
            .expected = "2 4 4 10\n\nb\nlast\n",
        },
        .{
            .request = "{\"path\":\"fixture\",\"raw\":true,\"offset\":3,\"limit\":1,\"byte\":4}",
            .expected = "3 3 -1 6\nb\n",
        },
        .{
            .request = "{\"path\":\"fixture\",\"raw\":true,\"offset\":4,\"limit\":10,\"byte\":6}",
            .expected = "4 4 4 10\nlast\n",
        },
    };
    for (cases) |case| {
        const page = try fixture.call(read, case.request, false);
        try testing.expectEqualStrings(case.expected, page.text);
    }
    const arena = fixture.arena_state.allocator();
    const line_count = 15_000;
    const line_bytes = 100;
    const whole_bytes_max = 1 << 20;
    const page_bytes_max = whole_bytes_max - 64;
    const per = @divFloor(page_bytes_max, line_bytes);
    const data = try arena.alloc(u8, line_count * line_bytes);
    @memset(data, 'x');
    for (0..line_count) |index| data[(index + 1) * line_bytes - 1] = '\n';
    try fixture.put("fixture", data);
    const large = try fixture.call(
        read,
        "{\"path\":\"fixture\",\"raw\":true,\"offset\":1,\"limit\":1073741824}",
        false,
    );
    const header = try arena.print("1 {d} 15000 {d}\n", .{ per, per * line_bytes });
    try testing.expect(std.mem.startsWith(u8, large.text, header));
    try testing.expect(large.text.len <= whole_bytes_max);
    const line = try arena.alloc(u8, whole_bytes_max);
    @memset(line, 'y');
    try fixture.put("fixture", line);
    const over = try fixture.call(
        read,
        "{\"path\":\"fixture\",\"raw\":true,\"offset\":1,\"limit\":10}",
        false,
    );
    try testing.expect(over.failed);
    try testing.expect(std.mem.find(u8, over.text, "line 1 is over") != null);
}

// reference: src/harness/read.odin:18
test "harness files: a raw read with offset gives a page of whole lines and the next page's line" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("a.txt", "one\r\ntwo\nthree\n");
    const first = try fixture.call(
        read,
        "{\"path\":\"a.txt\",\"raw\":true,\"offset\":1,\"limit\":2}",
        true,
    );
    try testing.expectEqualStrings("1 2 3 9\none\r\ntwo\n", first.text);
    try testing.expectEqualStrings("{\"path\":\"a.txt\",\"content\":\"one\\r\\ntwo\\n\"," ++
        "\"first\":1,\"last\":2,\"next\":3,\"next_byte\":9}", first.details_json);
    // The last page has no next; byte starts the page there with no skipped lines.
    const last = try fixture.call(
        read,
        "{\"path\":\"a.txt\",\"raw\":true,\"offset\":3,\"limit\":2}",
        true,
    );
    try testing.expectEqualStrings(
        "{\"path\":\"a.txt\",\"content\":\"three\\n\",\"first\":3,\"last\":3}",
        last.details_json,
    );
    const at_byte = try fixture.call(
        read,
        "{\"path\":\"a.txt\",\"raw\":true,\"offset\":3,\"byte\":9}",
        true,
    );
    try testing.expectEqualStrings(last.details_json, at_byte.details_json);
    // A skip without byte counts the bytes of the skipped lines.
    const middle = try fixture.call(
        read,
        "{\"path\":\"a.txt\",\"raw\":true,\"offset\":2,\"limit\":1}",
        true,
    );
    try testing.expectEqualStrings(
        "{\"path\":\"a.txt\",\"content\":\"two\\n\",\"first\":2,\"last\":2,\"next\":3," ++
            "\"next_byte\":9}",
        middle.details_json,
    );
    // Past the end: an empty page.
    const past = try fixture.call(read, "{\"path\":\"a.txt\",\"raw\":true,\"offset\":9}", true);
    try testing.expect(!past.failed);
    try testing.expectEqualStrings(
        "{\"path\":\"a.txt\",\"content\":\"\",\"first\":9,\"last\":8}",
        past.details_json,
    );
    // A last line without a line end.
    try fixture.put("open.txt", "x\ny");
    const open = try fixture.call(read, "{\"path\":\"open.txt\",\"raw\":true,\"offset\":1}", true);
    try testing.expectEqualStrings(
        "{\"path\":\"open.txt\",\"content\":\"x\\ny\",\"first\":1,\"last\":2}",
        open.details_json,
    );
    // A file over the raw limit pages by bytes: a line that does not fit goes to the next page.
    const arena = fixture.arena_state.allocator();
    const half = try arena.alloc(u8, RAW_PAGE_BYTES_MAX / 2 + 1);
    @memset(half, 'h');
    try fixture.put("big.txt", try std.mem.concat(arena, u8, &.{ half, "\n", half, "\n" }));
    const big_first = try fixture.call(
        read,
        "{\"path\":\"big.txt\",\"raw\":true,\"offset\":1}",
        false,
    );
    const first_header = try arena.print("1 1 2 {d}\n", .{half.len + 1});
    try testing.expect(std.mem.startsWith(u8, big_first.text, first_header));
    try testing.expectEqual(first_header.len + half.len + 1, big_first.text.len);
    const big_second = try fixture.call(
        read,
        "{\"path\":\"big.txt\",\"raw\":true,\"offset\":2}",
        true,
    );
    const second_header = try arena.print("2 2 2 {d}\n", .{2 * (half.len + 1)});
    try testing.expect(std.mem.startsWith(u8, big_second.text, second_header));
    try testing.expectEqual(second_header.len + half.len + 1, big_second.text.len);
    try testing.expect(std.mem.endsWith(u8, big_second.details_json, "\"first\":2,\"last\":2}"));
    // One line over the page bytes, a binary file and a missing file fail.
    const long = try arena.alloc(u8, RAW_PAGE_BYTES_MAX + 1);
    @memset(long, 'l');
    try fixture.put("long.txt", long);
    try fixture.put("long2.txt", try std.mem.concat(arena, u8, &.{ "a\n", long, "\n" }));
    for ([_]bool{ false, true }) |structured| {
        const over = try fixture.call(
            read,
            "{\"path\":\"long.txt\",\"raw\":true,\"offset\":1}",
            structured,
        );
        try testing.expect(over.failed);
        try testing.expectEqualStrings(
            "long.txt: line 1 is over the 1048512 bytes of a page",
            over.text,
        );
        const second = try fixture.call(
            read,
            "{\"path\":\"long2.txt\",\"raw\":true,\"offset\":2,\"limit\":1}",
            structured,
        );
        try testing.expect(second.failed);
        try testing.expectEqualStrings(
            "long2.txt: line 2 is over the 1048512 bytes of a page",
            second.text,
        );
        // The line before a long one ends the page; the long line is the next page's.
        const before = try fixture.call(
            read,
            "{\"path\":\"long2.txt\",\"raw\":true,\"offset\":1}",
            structured,
        );
        try testing.expectEqualStrings("1 1 2 2\na\n", before.text);
    }
    // A line that fills the page with its line end fits.
    const full = try arena.alloc(u8, RAW_PAGE_BYTES_MAX - 1);
    @memset(full, 'f');
    try fixture.put("full.txt", try std.mem.concat(arena, u8, &.{ full, "\n" }));
    const fits = try fixture.call(read, "{\"path\":\"full.txt\",\"raw\":true,\"offset\":1}", false);
    try testing.expect(!fits.failed);
    const full_header = try arena.print("1 1 1 {d}\n", .{RAW_PAGE_BYTES_MAX});
    try testing.expect(std.mem.startsWith(u8, fits.text, full_header));
    try testing.expectEqual(full_header.len + RAW_PAGE_BYTES_MAX, fits.text.len);
    try fixture.put("b.bin", "a\x00b");
    const binary = try fixture.call(read, "{\"path\":\"b.bin\",\"raw\":true,\"offset\":1}", true);
    try testing.expectEqualStrings("b.bin is a binary file", binary.text);
    const gone = try fixture.call(read, "{\"path\":\"gone.txt\",\"raw\":true,\"offset\":1}", true);
    try testing.expect(gone.failed);
    try testing.expect(std.mem.startsWith(u8, gone.text, "cannot read gone.txt: Not_Exist"));
}

test "harness files: write makes folders, edit needs one match" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const wrote = try fixture.call(
        write,
        "{\"path\":\"d/e/f.txt\",\"content\":\"a = 1\\nb = 1\\n\"}",
        false,
    );
    try testing.expectEqualStrings("Created d/e/f.txt (2 lines)", wrote.text);
    const twice = try fixture.call(
        edit,
        "{\"path\":\"d/e/f.txt\",\"old\":\" = 1\",\"new\":\" = 2\"}",
        false,
    );
    try testing.expect(twice.failed);
    try testing.expectEqualStrings("edit 1: old is found more than once in d/e/f.txt. " ++
        "Expand old with exact surrounding context until it is unique.\nCandidate " ++
        "locations (1-based byte columns) and exact line context: original disk " ++
        "bytes.\nd/e/f.txt:1:2\n     1\ta = 1\n     2\tb = 1\nd/e/f.txt:2:2\n     1\ta = 1\n  " ++
        "   2\tb = 1\n Nothing from this call was written to the target file.", twice.text);
    const missing = try fixture.call(
        edit,
        "{\"path\":\"d/e/f.txt\",\"old\":\"c = 1\",\"new\":\"\"}",
        false,
    );
    try testing.expect(missing.failed);
    const ok = try fixture.call(edit, "{\"path\":\"d/e/f.txt\",\"edits\":[{\"old\":\"a = " ++
        "1\",\"new\":\"a = 2\"},{\"old\":\"b = 1\",\"new\":\"b = 3\"}]}", false);
    try testing.expectEqualStrings("Edited d/e/f.txt (2 changes)", ok.text);
    var buffer: [64]u8 = undefined;
    try testing.expectEqualStrings(
        "a = 2\nb = 3\n",
        try fixture.tmp.dir.readFile(testing.io, "d/e/f.txt", &buffer),
    );
}

test "harness files: a bad write or edit argument changes no file; empty and NUL texts pass" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const io = testing.io;
    const dir = fixture.tmp.dir;
    const original = "one two three";
    const Case = struct { tool: *const Fixture.Tool, args: []const u8 };
    const cases = [_]Case{
        .{ .tool = write, .args = "null" },
        .{ .tool = write, .args = "[]" },
        .{ .tool = write, .args = "false" },
        .{ .tool = write, .args = "42" },
        .{ .tool = edit, .args = "[]" },
        .{ .tool = edit, .args = "false" },
        .{ .tool = edit, .args = "null" },
        .{ .tool = write, .args =
        \\{"path":"keep.txt\u0000other","content":"bad"}
        },
        .{ .tool = edit, .args =
        \\{"path":"keep.txt\u0000other","old":"one","new":"bad"}
        },
        .{ .tool = edit, .args =
        \\{"path":"keep.txt\u0000other","edits":[{"old":"one","new":"bad"}]}
        },
        .{ .tool = write, .args =
        \\{"path":"keep.txt"}
        },
        .{ .tool = write, .args =
        \\{"path":"keep.txt","content":null}
        },
        .{ .tool = write, .args =
        \\{"path":"keep.txt","content":42}
        },
        .{ .tool = write, .args =
        \\{"path":"keep.txt","content":false}
        },
        .{ .tool = write, .args =
        \\{"path":null,"content":"bad"}
        },
        .{ .tool = write, .args =
        \\{"path":42,"content":"bad"}
        },
        .{ .tool = write, .args =
        \\{"path":false,"content":"bad"}
        },
        .{ .tool = write, .args =
        \\{"path":"keep.txt","content":[]}
        },
        .{ .tool = write, .args =
        \\{"path":"keep.txt","content":{}}
        },
        .{ .tool = write, .args =
        \\{"content":"bad"}
        },
        .{ .tool = edit, .args =
        \\{"path":"keep.txt","old":"one"}
        },
        .{ .tool = edit, .args =
        \\{"path":"keep.txt","old":"one","new":null}
        },
        .{ .tool = edit, .args =
        \\{"path":"keep.txt","old":"one","new":42}
        },
        .{ .tool = edit, .args =
        \\{"path":"keep.txt","old":"one","new":false}
        },
        .{ .tool = edit, .args =
        \\{"path":"keep.txt","old":42,"new":"bad"}
        },
        .{ .tool = edit, .args =
        \\{"path":"keep.txt","new":"bad"}
        },
        .{ .tool = edit, .args =
        \\{"path":"keep.txt","old":null,"new":"bad"}
        },
        .{ .tool = edit, .args =
        \\{"path":"keep.txt","old":false,"new":"bad"}
        },
        .{ .tool = edit, .args =
        \\{"path":false,"old":"one","new":"bad"}
        },
        .{ .tool = edit, .args =
        \\{"path":"keep.txt","old":"one","new":[]}
        },
        .{ .tool = edit, .args =
        \\{"path":"keep.txt","old":"one","new":{}}
        },
        .{ .tool = edit, .args =
        \\{"path":"keep.txt","edits":null,"old":"one","new":"bad"}
        },
        .{ .tool = edit, .args =
        \\{"path":"keep.txt","edits":{}}
        },
        .{ .tool = edit, .args =
        \\{"path":"keep.txt","edits":[]}
        },
        .{ .tool = edit, .args =
        \\{"path":"keep.txt","edits":[{"old":"one","new":"ONE"},null]}
        },
        .{ .tool = edit, .args =
        \\{"path":"keep.txt","edits":[{"old":"one","new":"ONE"},{"old":"two"}]}
        },
        .{ .tool = edit, .args =
        \\{"path":"keep.txt","edits":[{"old":"one","new":"ONE"},
        \\{"old":"two","new":false}]}
        },
    };
    var buffer: [64]u8 = undefined;
    for (cases) |case| {
        try fixture.put("keep.txt", original);
        const result = try case.tool(
            fixture.arena_state.allocator(),
            &fixture.context,
            Args.parse(fixture.arena_state.allocator(), case.args),
            false,
        );
        try testing.expect(result.failed);
        try testing.expect(std.mem.find(u8, result.text, "invalid") != null or
            std.mem.find(u8, result.text, "no edits") != null);
        try testing.expectEqualStrings(original, try dir.readFile(io, "keep.txt", &buffer));
    }

    // A bad write makes no target and no parent folder.
    const absent = try fixture.call(write,
        \\{"path":"newdir/absent.txt","content":false}
    , false);
    try testing.expectEqualStrings(
        "invalid write arguments: content must be a string",
        absent.text,
    );
    try testing.expectError(error.FileNotFound, fixture.tmp.dir.access(io, "newdir", .{}));
    // A bad later item fails before the target is read.
    const later = try fixture.call(edit,
        \\{"path":"absent.txt","edits":[{"old":"one","new":"ONE"},{"old":"two"}]}
    , false);
    try testing.expectEqualStrings("invalid edit arguments: edit 2: new must be a string " ++
        "Nothing from this call was written to the target file.", later.text);

    // An empty text is a value; unknown keys pass and edits wins over the single fields.
    const emptied = try fixture.call(edit,
        \\{"path":"keep.txt","edits":[{"old":"one","new":""}],"new":null,"extra":true}
    , false);
    try testing.expect(!emptied.failed);
    try testing.expectEqualStrings(" two three", try dir.readFile(io, "keep.txt", &buffer));
    const cleared = try fixture.call(write,
        \\{"path":"keep.txt","content":"","extra":true}
    , false);
    try testing.expect(!cleared.failed);
    try testing.expectEqualStrings("", try fixture.tmp.dir.readFile(io, "keep.txt", &buffer));
    // A NUL is byte data outside the path.
    const nul = try fixture.call(write,
        \\{"path":"keep.txt","content":"one\u0000two"}
    , false);
    try testing.expect(!nul.failed);
    try testing.expectEqualStrings("one\x00two", try dir.readFile(io, "keep.txt", &buffer));
    const nul_edit = try fixture.call(edit,
        \\{"path":"keep.txt","old":"one\u0000two","new":"three\u0000four"}
    , false);
    try testing.expect(!nul_edit.failed);
    try testing.expectEqualStrings(
        "three\x00four",
        try fixture.tmp.dir.readFile(io, "keep.txt", &buffer),
    );
}

test "harness files: a page read, a folder read, a patch with context, a redone edit and ls" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const created = try fixture.call(write,
        \\{"path":"sub/a.txt","content":"one\ntwo\nthree\nfour\n"}
    , true);
    try testing.expect(!created.failed);
    try testing.expect(std.mem.startsWith(u8, created.text, "Created"));
    try testing.expect(std.mem.find(u8, created.details_json, "+two") != null);
    const page = try fixture.call(read,
        \\{"path":"sub/a.txt","offset":2,"limit":2}
    , false);
    try testing.expectEqualStrings("path: sub/a.txt\nlines: 2-3 of 4\n" ++
        "text[2\t]{line\ttext:raw}:\n  2\ttwo\n  3\tthree\n", page.text);
    const folder = try fixture.call(read, "{\"path\":\"sub\"}", false);
    try testing.expect(folder.failed);
    try testing.expect(std.mem.find(
        u8,
        folder.text,
        "is a folder, not a file: list it with grep{path=...}",
    ) != null);
    const replaced = try fixture.call(edit,
        \\{"path":"sub/a.txt","edits":[{"old":"three","new":"THREE\n3b"}]}
    , true);
    try testing.expect(!replaced.failed);
    try testing.expect(std.mem.find(
        u8,
        replaced.details_json,
        "@@ -1,4 +1,5 @@\\n one\\n two\\n-three\\n+THREE\\n+3b\\n four",
    ) != null);
    var buffer: [64]u8 = undefined;
    try testing.expectEqualStrings(
        "one\ntwo\nTHREE\n3b\nfour\n",
        try fixture.tmp.dir.readFile(testing.io, "sub/a.txt", &buffer),
    );
    // Lines an edit keeps around its change are context, not removed and added again.
    const kept = try fixture.call(edit, "{\"path\":\"sub/a.txt\"," ++
        "\"old\":\"two\\nTHREE\\n3b\\nfour\"," ++
        "\"new\":\"two\\nTHREE\\nnew\\n3b\\nfour\"}", true);
    try testing.expect(std.mem.find(
        u8,
        kept.details_json,
        "@@ -1,5 +1,6 @@\\n one\\n two\\n THREE\\n+new\\n 3b\\n four",
    ) != null);
    // An overwrite: only its change.
    const over = try fixture.call(write,
        \\{"path":"sub/a.txt","content":"one\ntwo\nTHREE\n3b\nfour\n"}
    , true);
    try testing.expect(std.mem.find(u8, over.details_json, "-new\\n") != null);
    try testing.expect(std.mem.find(u8, over.details_json, "-one") == null);
    try testing.expect(std.mem.find(u8, over.details_json, "+one") == null);
    const absent = try fixture.call(edit,
        \\{"path":"sub/a.txt","old":"nope","new":"x"}
    , false);
    try testing.expect(absent.failed);
    try testing.expect(std.mem.find(u8, absent.text, "not found") != null);
    try testing.expect(std.mem.find(u8, absent.text, "already") == null);
    // A redone edit: its old is gone and its new is there.
    const redone = try fixture.call(edit,
        \\{"path":"sub/a.txt","old":"three","new":"THREE\n3b"}
    , false);
    try testing.expect(redone.failed);
    try testing.expect(
        std.mem.find(u8, redone.text, "new occurs in the original disk text") != null,
    );
    try testing.expect(std.mem.find(u8, redone.text, "does not prove") != null);
    _ = try fixture.call(write, "{\"path\":\"b.txt\",\"content\":\"x x\"}", false);
    const twice = try fixture.call(
        edit,
        "{\"path\":\"b.txt\",\"old\":\"x\",\"new\":\"y\"}",
        false,
    );
    try testing.expect(twice.failed);
    try testing.expect(std.mem.find(u8, twice.text, "more than once") != null);
    const listed = try fixture.call(ls, "{}", false);
    try testing.expectEqualStrings("dirs[1]: sub\nfiles[1]: b.txt\n", listed.text);
}

/// The added and removed lines of a call's patch (its details' "patch" field).
fn patch_counts(arena: std.mem.Allocator, details_json: []const u8) ![2]u32 {
    const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, details_json, .{});
    const patch = (value.object.get("patch") orelse return .{ 0, 0 }).string;
    var counts: [2]u32 = .{ 0, 0 };
    var lines = std.mem.splitScalar(u8, patch, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "+")) counts[0] += 1;
        if (std.mem.startsWith(u8, line, "-")) counts[1] += 1;
    }
    return counts;
}

test "harness files: a patch counts only the changed lines of a long file" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    var text: std.ArrayList(u8) = .empty;
    for (0..3000) |i| try text.print(arena, "line {d}\n", .{i});
    const original = text.items;
    try fixture.put("long.txt", original);
    const Step = struct { args: []const u8, add: u32, del: u32 };
    const steps = [_]Step{
        .{ .args =
        \\{"path":"long.txt","old":"line 1500\n","new":"changed 1500\n"}
        , .add = 1, .del = 1 },
        // One replacement with separated changes and unchanged middle lines.
        .{ .args =
        \\{"path":"long.txt","old":"line 10\nline 11\nline 12\nline 13",
        \\"new":"changed 10\nline 11\nline 12\nchanged 13"}
        , .add = 2, .del = 2 },
        // One call counts its original-to-final change, not the steps between.
        .{ .args =
        \\{"path":"long.txt","edits":[{"old":"changed 10","new":"again 10"},
        \\{"old":"again 10","new":"final 10"}]}
        , .add = 1, .del = 1 },
        // Replacements that cancel have no net change.
        .{ .args =
        \\{"path":"long.txt","edits":[{"old":"final 10","new":"temporary"},
        \\{"old":"temporary","new":"final 10"}]}
        , .add = 0, .del = 0 },
    };
    for (steps) |step| {
        const result = try fixture.call(edit, step.args, true);
        try testing.expect(!result.failed);
        const counts = try patch_counts(arena, result.details_json);
        try testing.expectEqual(step.add, counts[0]);
        try testing.expectEqual(step.del, counts[1]);
    }
    const io = testing.io;
    const before = try fixture.tmp.dir.readFileAlloc(io, "long.txt", arena, .unlimited);
    const failed = try fixture.call(edit,
        \\{"path":"long.txt","edits":[{"old":"final 10","new":"not saved"},
        \\{"old":"missing text","new":"oops"}]}
    , true);
    try testing.expect(failed.failed);
    try testing.expectEqualStrings("", failed.details_json);
    const after = try fixture.tmp.dir.readFileAlloc(io, "long.txt", arena, .unlimited);
    try testing.expectEqualStrings(before, after);
    // A whole-file write keeps the unchanged middle lines out of its patch.
    try fixture.put("long.txt", original);
    const once = try std.mem.replaceOwned(u8, arena, original, "line 10\n", "changed 10\n");
    const changed = try std.mem.replaceOwned(u8, arena, once, "line 2000\n", "changed 2000\n");
    var args: std.Io.Writer.Allocating = .init(arena);
    try std.json.Stringify.value(.{ .path = "long.txt", .content = changed }, .{}, &args.writer);
    const wrote = try fixture.call(write, args.written(), true);
    try testing.expect(!wrote.failed);
    const counts = try patch_counts(arena, wrote.details_json);
    try testing.expectEqual(2, counts[0]);
    try testing.expectEqual(2, counts[1]);
}

test "harness files: an edit and a write keep the file mode and write through a link" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const io = testing.io;
    const dir = fixture.tmp.dir;
    try dir.writeFile(io, .{
        .sub_path = "run.sh",
        .data = "echo a\n",
        .flags = .{ .permissions = .fromMode(0o755) },
    });
    // The create mode passes through the umask: set the mode the test needs.
    try dir.setFilePermissions(io, "run.sh", .fromMode(0o755), .{});
    const edited = try fixture.call(edit, "{\"path\":\"run.sh\",\"old\":\"echo a\"," ++
        "\"new\":\"echo b\"}", false);
    try testing.expect(!edited.failed);
    const after_edit = try dir.statFile(io, "run.sh", .{});
    try testing.expectEqual(0o755, after_edit.permissions.toMode() & 0o777);
    _ = try fixture.call(write, "{\"path\":\"run.sh\",\"content\":\"echo c\\n\"}", false);
    const after_write = try dir.statFile(io, "run.sh", .{});
    try testing.expectEqual(0o755, after_write.permissions.toMode() & 0o777);
    try fixture.put("real/conf.txt", "x = 1\n");
    try dir.symLink(io, "real/conf.txt", "conf.txt", .{});
    const linked = try fixture.call(edit, "{\"path\":\"conf.txt\",\"old\":\"x = 1\"," ++
        "\"new\":\"x = 2\"}", false);
    try testing.expect(!linked.failed);
    try testing.expectEqualStrings("Edited conf.txt (1 change)", linked.text);
    const link = try dir.statFile(io, "conf.txt", .{ .follow_symlinks = false });
    try testing.expectEqual(Io.File.Kind.sym_link, link.kind);
    var buffer: [16]u8 = undefined;
    try testing.expectEqualStrings("x = 2\n", try dir.readFile(io, "real/conf.txt", &buffer));
}

test "harness files: the details of a write and an edit carry the unified patch" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    // A new file: every line is added.
    const created = try fixture.call(
        write,
        "{\"path\":\"p.txt\",\"content\":\"a\\nb\\nc\\n\"}",
        true,
    );
    try testing.expectEqualStrings(
        "{\"path\":\"p.txt\",\"bytes\":6,\"created\":true,\"patch\":\"@@ -0,0 +1,3 " ++
            "@@\\n+a\\n+b\\n+c\\n\"}",
        created.details_json,
    );
    // A small edit: the changed line with its context.
    const edited = try fixture.call(
        edit,
        "{\"path\":\"p.txt\",\"old\":\"b\",\"new\":\"B\"}",
        true,
    );
    try testing.expectEqualStrings(
        "{\"path\":\"p.txt\",\"edits\":1,\"line\":2,\"patch\":\"@@ -1,3 +1,3 @@\\n " ++
            "a\\n-b\\n+B\\n c\\n\"}",
        edited.details_json,
    );
    // A write over a file diffs against the old text.
    const wrote = try fixture.call(write, "{\"path\":\"p.txt\",\"content\":\"a\\nB\\n\"}", true);
    try testing.expectEqualStrings(
        "{\"path\":\"p.txt\",\"bytes\":4,\"created\":false,\"patch\":\"@@ -1,3 +1,2 @@\\n a\\n " ++
            "B\\n-c\\n\"}",
        wrote.details_json,
    );
    // A binary side gets no patch.
    const binary = try fixture.call(write, "{\"path\":\"p.txt\",\"content\":\"a\\u0000b\"}", true);
    try testing.expectEqualStrings(
        "{\"path\":\"p.txt\",\"bytes\":3,\"created\":false}",
        binary.details_json,
    );
    // Two texts that share no line are past the diff budget: the patch is marked coarse.
    const arena = fixture.arena_state.allocator();
    var old: std.ArrayList(u8) = .empty;
    var args: std.ArrayList(u8) = .empty;
    try args.appendSlice(arena, "{\"path\":\"q.txt\",\"content\":\"");
    for (0..2000) |i| {
        try old.print(arena, "a{d}\n", .{i});
        try args.print(arena, "b{d}\\n", .{i});
    }
    try args.appendSlice(arena, "\"}");
    try fixture.put("q.txt", old.items);
    const coarse = try fixture.call(write, args.items, true);
    try testing.expect(std.mem.endsWith(u8, coarse.details_json, ",\"patch_coarse\":true}"));
    try testing.expect(std.mem.find(u8, coarse.details_json, "\"patch\":\"@@ -1,") != null);
}

/// n lines "l1".."lN", with "x = 1" at the lines in `at`.
fn near_lines(arena: std.mem.Allocator, n: usize, at: []const usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (1..n + 1) |i| {
        if (std.mem.findScalar(usize, at, i) != null)
            try out.appendSlice(arena, "x = 1\n")
        else
            try out.print(arena, "l{d}\n", .{i});
    }
    return out.items;
}

fn disk(fixture: *Fixture, path: []const u8) ![]const u8 {
    return fixture.tmp.dir.readFileAlloc(
        testing.io,
        path,
        fixture.arena_state.allocator(),
        .limited(1 << 20),
    );
}

fn expect_edit_text(text: []const u8, part: []const u8) !void {
    if (std.mem.find(u8, text, part) != null) return;
    std.debug.print("expected substring {q}, got {q}\n", .{ part, text });
    return error.TestUnexpectedResult;
}

// reference: src/harness/edit_batch_test.odin:12
test "harness edit: ambiguity shows exact context for a retry" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    fixture.context.outcome = .empty;
    const arena = fixture.arena_state.allocator();
    const first_disk = "left\nsame\nright\nother\nsame\nend\n";
    const cases = [_][5][]const u8{
        .{ first_disk, "same", ":2:1", ":5:1", "     1\tleft\n     2\tsame\n     3\tright" },
        .{
            "one\nsame\npair\nend\nother\nsame\npair\nstop\n",
            "same\npair",
            ":2:1",
            ":6:1",
            "     2\tsame\n     3\tpair",
        },
        .{ "banana\n", "ana", ":1:2", ":1:4", "     1\tbanana" },
        .{ "é猫é猫\n", "猫", ":1:3", ":1:8", "     1\té猫é猫" },
        .{ "a\na\na\na\na\n", "a", ":1:1", ":3:1", "Partial output" },
        .{ "head\n\nend\n\n", "\n", ":1:5", ":2:1", "     2\t\n" },
    };
    for (cases) |case| {
        try fixture.put("file.txt", case[0]);
        const args = try std.json.Stringify.valueAlloc(arena, .{
            .path = "file.txt",
            .old = case[1],
            .new = "replacement",
        }, .{});
        const result = try fixture.call(edit, args, false);
        try testing.expect(result.failed);
        try expect_edit_text(result.text, "more than once");
        try expect_edit_text(result.text, "Expand old with exact surrounding context " ++
            "until it is unique");
        try expect_edit_text(result.text, try arena.print("file.txt{s}", .{case[2]}));
        try expect_edit_text(result.text, try arena.print("file.txt{s}", .{case[3]}));
        try expect_edit_text(result.text, case[4]);
        try expect_edit_text(result.text, "original disk bytes");
        try expect_edit_text(result.text, "Nothing from this call was written");
        try testing.expectEqualStrings(case[0], try disk(&fixture, "file.txt"));
    }
    try fixture.put("file.txt", first_disk);
    const retry = try fixture.call(edit,
        \\{"path":"file.txt","old":"left\nsame\nright","new":"left\nchanged\nright"}
    , false);
    try testing.expect(!retry.failed);
    try testing.expectEqualStrings(
        "left\nchanged\nright\nother\nsame\nend\n",
        try disk(&fixture, "file.txt"),
    );
    // The repeated-edit diagnostic includes a lead line before the bounded context.
    const lead = "edit 1: old is found more than once in file.txt. " ++
        "Expand old with exact surrounding context until it is unique.";
    const many_disk = try arena.alloc(u8, 10_000);
    @memset(many_disk, 'a');
    const many = try edit_match.repeated(arena, many_disk, "aa", 1, "file.txt", false);
    try testing.expectEqual(edit_match.AMBIGUITY_CANDIDATES, std.mem.count(u8, many, "file.txt:"));
    try testing.expect(std.mem.find(u8, many, "file.txt:1:4") == null);
    try expect_edit_text(many, "No exhaustive count");
    var huge: ["é猫".len * 10_000]u8 = undefined;
    for (0..10_000) |index| @memcpy(huge[index * "é猫".len ..][0.."é猫".len], "é猫");
    const huge_disk = try arena.print(
        "{s}Target{s}\n{s}Target{s}",
        .{ &huge, &huge, &huge, &huge },
    );
    const clipped = try edit_match.repeated(arena, huge_disk, "Target", 1, "file.txt", false);
    const hint = clipped[lead.len..];
    try testing.expect(std.unicode.utf8ValidateSlice(hint));
    try testing.expect(hint.len <= edit_match.AMBIGUITY_BYTES);
    try expect_edit_text(hint, "line clipped");
    try expect_edit_text(hint, "Target");
    try testing.expect(std.mem.count(u8, hint, "\t") <= edit_match.AMBIGUITY_LINES);
    try expect_edit_text(hint, "Partial output");
    var huge_path: ["猫".len * 2000]u8 = undefined;
    for (0..2000) |index| @memcpy(huge_path[index * "猫".len ..][0.."猫".len], "猫");
    const long_path = try edit_match.repeated(arena, "aa", "a", 1, &huge_path, false);
    const tail = long_path[lead.len - "file.txt".len + huge_path.len ..];
    try testing.expect(std.unicode.utf8ValidateSlice(tail));
    try testing.expect(tail.len <= edit_match.AMBIGUITY_BYTES);
    try expect_edit_text(tail, "Partial output");
    try fixture.put("file.txt", "disk original\n");
    const staged = try fixture.call(edit,
        \\{"path":"file.txt","edits":[{"old":"disk original","new":"staged\nstaged"},
    ++
        \\{"old":"staged","new":"changed"}]}
    , false);
    try testing.expect(staged.failed);
    try expect_edit_text(staged.text, "file.txt:1:1");
    try expect_edit_text(staged.text, "file.txt:2:1");
    try expect_edit_text(staged.text, "     1\tstaged");
    try expect_edit_text(staged.text, "NOT current disk bytes");
    try expect_edit_text(staged.text, "rebuild the full batch");
    try testing.expect(std.mem.find(u8, staged.text, "original disk bytes") == null);
    try expect_edit_text(staged.text, "Nothing from this call was written");
    try testing.expectEqualStrings("disk original\n", try disk(&fixture, "file.txt"));
}

// reference: src/harness/edit_batch_test.odin:66
test "harness edit: batch diagnostics use original disk bytes" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    fixture.context.outcome = .empty;
    const cases = [_]struct {
        original: []const u8,
        args: []const u8,
        want: []const u8,
        absent: []const u8,
    }{
        .{ .original = "A", .args =
        \\{"path":"file.txt","edits":[{"old":"A","new":"B"},
        ++
            \\{"old":"X","new":"B"}]}
        , .want = "after earlier staged edits", .absent = "new occurs" },
        .{ .original = "value := 1\n", .args =
        \\{"path":"file.txt","edits":[{"old":"1","new":"2"},
        ++
            \\{"old":"value:=2","new":"value := 3"}]}
        , .want = "value := 1", .absent = "value := 2" },
        .{ .original = "A\nB\n", .args =
        \\{"path":"file.txt","edits":[{"old":"A","new":"C"},
        ++
            \\{"old":"X","new":"B"}]}
        , .want = "does not prove this edit was applied", .absent = "probably applied" },
        .{ .original = "A", .args =
        \\{"path":"file.txt","edits":[{"old":"A","new":"B B"},
        ++
            \\{"old":"B","new":"C"}]}
        , .want = "NOT current disk bytes", .absent = "the file there now" },
        .{ .original = "A", .args =
        \\{"path":"file.txt","edits":[{"old":"A","new":"B"},
        ++
            \\{"old":"","new":"C"}]}
        , .want = "old is empty", .absent = "already" },
        .{ .original = "A", .args =
        \\{"path":"file.txt","edits":[{"old":"A","new":"B"},{"old":"X"}]}
        , .want = "invalid edit arguments", .absent = "already" },
        .{ .original = "A", .args =
        \\{"path":"file.txt","edits":[]}
        , .want = "no edits", .absent = "already" },
    };
    for (cases) |case| {
        try fixture.put("file.txt", case.original);
        const result = try fixture.call(edit, case.args, false);
        try testing.expect(result.failed);
        try expect_edit_text(result.text, case.want);
        try testing.expect(std.mem.find(u8, result.text, case.absent) == null);
        try expect_edit_text(
            result.text,
            "Nothing from this call was written to the target file.",
        );
        try testing.expectEqualStrings(case.original, try disk(&fixture, "file.txt"));
    }
    const chained = try fixture.call(edit,
        \\{"path":"file.txt","edits":[{"old":"A","new":"B"},
    ++
        \\{"old":"B","new":"C"}]}
    , false);
    try testing.expect(!chained.failed);
    try testing.expectEqualStrings("C", try disk(&fixture, "file.txt"));
}

// reference: src/harness/edit_retry_test.odin:11
test "harness edit: missing old gets hint, near lines, and retry that applies" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const file = "a\nfoo(1)\nbar(2)\nc\n";
    try fixture.put("f.txt", file);
    const miss = try fixture.call(
        edit,
        "{\"path\":\"f.txt\",\"old\":\"foo(1)\\nbar(3)\\n\",\"new\":\"foo(1)\\nbar(4)\\n" ++
            "\"}",
        false,
    );
    try testing.expect(miss.failed);
    try testing.expectEqualStrings("edit 1: old not found in f.txt (it must match exactly, " ++
        "whitespace included). Original disk context (earlier edits in this batch were not " ++
        "applied): " ++
        "Its lines 1-1 match file lines 2-2 (indentation ignored); its line 2 \"bar(3)\" " ++
        "differs from file line 3 \"bar(2)\"." ++
        "\nnearest to old line 2: f.txt:3; the file there now (copy old from it):\n     " ++
        "1\ta\n     2\tfoo(1)\n     3\tbar(2)\n     4\tc\n     5\t" ++
        "\nIf the file lines at f.txt:2 are the ones old meant: this edit replaces them " ++
        "with your new; a failed edit writes nothing.\nedit{path=\"f.txt\", " ++
        "old=[=[foo(1)\nbar(2)\n]=], new=[=[foo(1)\nbar(4)\n]=], near=2}" ++
        " Nothing from this call was written to the target file.", miss.text);
    try testing.expectEqualStrings(file, try disk(&fixture, "f.txt"));
    // The retry as sent applies.
    const again = try fixture.call(edit, "{\"path\":\"f.txt\",\"old\":\"foo(1)\\nbar(2)\\n\"" ++
        ",\"new\":\"foo(1)\\nbar(4)\\n\",\"near\":2}", false);
    try testing.expectEqualStrings("Edited f.txt (1 change)", again.text);
    try testing.expectEqualStrings("a\nfoo(1)\nbar(4)\nc\n", try disk(&fixture, "f.txt"));
    try fixture.put("f.txt", file);
    fixture.context.outcome = .empty;
    const disabled = try fixture.call(edit,
        \\{"path":"f.txt","old":"foo(1)\nbar(3)\n","new":"foo(1)\nbar(4)\n"}
    , false);
    try testing.expect(std.mem.find(u8, disabled.text, "If the file lines") == null);
    fixture.context.outcome = .initOne(.near);
    // No close line: no retry.
    const far = try fixture.call(
        edit,
        "{\"path\":\"f.txt\",\"old\":\"zzz qqq\\n\",\"new\":\"y\"}",
        false,
    );
    try testing.expect(std.mem.find(u8, far.text, "If the file lines") == null);
    // A batch: no retry; the edit says it came after the others.
    const batch = try fixture.call(edit, "{\"path\":\"f.txt\",\"edits\":[{\"old\":\"a\\n\"," ++
        "\"new\":\"b\\n\"},{\"old\":\"foo(1)\\nbar(3)\\n\",\"new\":\"x\"}]}", false);
    try testing.expect(std.mem.startsWith(
        u8,
        batch.text,
        "edit 2: old not found in f.txt after earlier staged edits (it must",
    ));
    try testing.expect(std.mem.find(u8, batch.text, "If the file lines") == null);
    // The long brackets of the retry are ones its text does not close.
    const brackets = try fixture.call(
        edit,
        "{\"path\":\"f.txt\",\"old\":\"bar(3)\",\"new\":\"x ]=]\"}",
        false,
    );
    try testing.expect(std.mem.find(
        u8,
        brackets.text,
        "old=[=[bar(2)]=], new=[==[x ]=]]==], near=3}",
    ) != null);
    // A new that is in the file: a clue, not a proof.
    try fixture.put("g.txt", "A\nB\n");
    const clue = try fixture.call(edit, "{\"path\":\"g.txt\",\"edits\":[{\"old\":\"A\"," ++
        "\"new\":\"C\"},{\"old\":\"X\",\"new\":\"B\"}]}", false);
    try testing.expect(std.mem.find(u8, clue.text, ". new occurs in the original disk text; " ++
        "this may indicate an earlier edit, but does not prove this edit was applied. " ++
        "Original disk context") != null);
    try testing.expectEqualStrings("A\nB\n", try disk(&fixture, "g.txt"));
    // A missing file names the nearest folder. A checkout of its own: the hint looks for the
    // same name in it, not in the live checkout around .zig-cache.
    try fixture.tmp.dir.createDirPath(testing.io, ".git");
    const gone = try fixture.call(
        edit,
        "{\"path\":\"gone.txt\",\"old\":\"a\",\"new\":\"b\"}",
        false,
    );
    try testing.expect(std.mem.startsWith(
        u8,
        gone.text,
        "cannot read gone.txt: Not_Exist\nNearest folder that exists: .",
    ));
    try testing.expect(
        std.mem.endsWith(u8, gone.text, " Nothing from this call was written to the target file."),
    );
}

test "harness edit: a single miss gives the retry only with near" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("x", "abcdY");
    const prefix = "edit 1: old not found in x (it must match exactly, " ++
        "whitespace included). Original disk context (earlier edits in this batch were not " ++
        "applied): No line of old is in the file: read the file again.\n" ++
        "nearest to old line 1: x:1; the file there now (copy old from it):\n     1\tabcdY";
    const retry = "\nIf the file lines at x:1 are the ones old meant: this edit replaces " ++
        "them with your new; a failed edit writes nothing.\nedit{path=\"x\", " ++
        "old=[=[abcdY]=], new=[=[Z]=], near=1}";
    const suffix = " Nothing from this call was written to the target file.";
    for ([_]bool{ true, false }) |near| {
        fixture.context.outcome.setPresent(.near, near);
        for ([_][]const u8{
            \\{"path":"x","old":"abcdX","new":"Z"}
            ,
            \\{"path":"x","edits":[{"old":"abcdX","new":"Z"}]}
            ,
        }) |args| {
            const miss = try fixture.call(edit, args, false);
            try testing.expect(miss.failed);
            const expected = if (near) prefix ++ retry ++ suffix else prefix ++ suffix;
            try testing.expectEqualStrings(expected, miss.text);
            try testing.expectEqualStrings("abcdY", try disk(&fixture, "x"));
        }
    }
}

// reference: src/harness/edit_near_test.odin:22
test "harness edit: near=LINE picks the match of a repeated old closest to the line" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    fixture.context.outcome = .initOne(.near);
    const two = try near_lines(arena, 30, &.{ 2, 20 });
    const args = "{{\"path\":\"f.txt\",\"old\":\"x = 1\",\"new\":\"x = 2\",\"near\":{d}}}";
    // Each of two matches.
    try fixture.put("f.txt", two);
    try testing.expectEqualStrings(
        "Edited f.txt (1 change)",
        (try fixture.call(edit, try arena.print(args, .{3}), false)).text,
    );
    try testing.expect(std.mem.startsWith(u8, try disk(&fixture, "f.txt"), "l1\nx = 2\nl3\n"));
    const tail = two["l1\nx = 1\n".len..];
    try testing.expectEqualStrings(
        try arena.print("l1\nx = 2\n{s}", .{tail}),
        try disk(&fixture, "f.txt"),
    );
    try fixture.put("f.txt", two);
    const second = try fixture.call(edit, try arena.print(args, .{18}), false);
    try testing.expect(!second.failed);
    try testing.expect(std.mem.find(u8, try disk(&fixture, "f.txt"), "l1\nx = 1\n") != null);
    try testing.expectStringStartsWith(try disk(&fixture, "f.txt"), "l1\nx = 1\n");
    try testing.expect(std.mem.find(u8, try disk(&fixture, "f.txt"), "l19\nx = 2\nl21\n") != null);
    // A tie fails.
    try fixture.put("f.txt", two);
    const tie = try fixture.call(edit, try arena.print(args, .{11}), false);
    try testing.expect(
        std.mem.startsWith(u8, tie.text, "edit 1: old is found more than once in f.txt."),
    );
    try testing.expect(tie.failed);
    try expect_edit_text(tie.text, "Expand old");
    try testing.expectEqualStrings(two, try disk(&fixture, "f.txt"));
    // The closest match more than 40 lines away fails; 40 lines away is picked.
    const far = try near_lines(arena, 120, &.{ 2, 100 });
    try fixture.put("f.txt", far);
    const beyond = try fixture.call(edit, try arena.print(args, .{50}), false);
    try testing.expect(beyond.failed);
    try expect_edit_text(beyond.text, "old is found more than once");
    try testing.expectEqualStrings(far, try disk(&fixture, "f.txt"));
    try testing.expect(!(try fixture.call(edit, try arena.print(args, .{42}), false)).failed);
    try testing.expect(std.mem.startsWith(u8, try disk(&fixture, "f.txt"), "l1\nx = 2\n"));
    // One match: near is not read, however far.
    try fixture.put("f.txt", try near_lines(arena, 10, &.{5}));
    try testing.expect(!(try fixture.call(edit, try arena.print(args, .{1000}), false)).failed);
    try expect_edit_text(try disk(&fixture, "f.txt"), "l4\nx = 2\nl6\n");
    // In a batch, near counts the lines after the earlier edits: the matches move to 11 and 19.
    try fixture.put("f.txt", try near_lines(arena, 20, &.{ 2, 10 }));
    const batch = try fixture.call(edit, "{\"path\":\"f.txt\",\"edits\":[{\"old\":\"l1\\n\"," ++
        "\"new\":\"a\\na\\na\\na\\na\\na\\na\\na\\na\\na\\n\"},{\"old\":\"x = 1\"," ++
        "\"new\":\"x = 2\",\"near\":12}]}", false);
    try testing.expectEqualStrings("Edited f.txt (2 changes)", batch.text);
    try testing.expect(std.mem.find(u8, try disk(&fixture, "f.txt"), "a\nx = 2\nl3\n") != null);
    try testing.expect(std.mem.find(u8, try disk(&fixture, "f.txt"), "l9\nx = 1\n") != null);
    try fixture.put("f.txt", two);
    fixture.context.outcome = .empty;
    const disabled = try fixture.call(edit, try arena.print(args, .{3}), false);
    const plain = try fixture.call(edit,
        \\{"path":"f.txt","old":"x = 1","new":"x = 2"}
    , false);
    try testing.expect(disabled.failed);
    try expect_edit_text(disabled.text, "old is found more than once");
    try testing.expectEqualStrings(plain.text, disabled.text);
    try testing.expectEqualStrings(two, try disk(&fixture, "f.txt"));
    // A repeat in the text after earlier edits: its candidates are no disk places.
    try fixture.put("f.txt", "disk original\n");
    const staged = try fixture.call(edit, "{\"path\":\"f.txt\",\"edits\":[{\"old\":\"disk " ++
        "original\",\"new\":\"staged\\nstaged\"},{\"old\":\"staged\"," ++
        "\"new\":\"changed\"}]}", false);
    try testing.expect(std.mem.find(u8, staged.text, "f.txt:1:1\n     1\tstaged\n") != null);
    try testing.expect(std.mem.find(u8, staged.text, "NOT current disk bytes") != null);
    try testing.expectEqualStrings("disk original\n", try disk(&fixture, "f.txt"));
}

// reference: src/harness/edit_staged_test.odin:12
test "harness edit: staged fallback leaves ordinary replies unchanged" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const original = "a\nx = 1\nb\nc\n";
    const two =
        \\{"path":"f.txt","edits":[{"old":"b\n","new":"b\nx = 1\n"},
    ++
        \\{"old":"x = 1\n","new":"x = 2\n"}]}
    ;
    const matched = "Edited f.txt (2 changes); edit 2 matched the original text; " ++
        "applied after edit 1";
    fixture.context.outcome = .initOne(.staged);
    try fixture.put("f.txt", original);
    const applied = try fixture.call(edit, two, false);
    try testing.expect(!applied.failed);
    try testing.expectEqualStrings(matched, applied.text);
    try testing.expectEqualStrings("a\nx = 2\nb\nx = 1\nc\n", try disk(&fixture, "f.txt"));
    try fixture.put("f.txt", original);
    const three = try fixture.call(edit,
        \\{"path":"f.txt","edits":[{"old":"c\n","new":"c\nx = 1\n"},
    ++
        \\{"old":"b\n","new":"B\n"},{"old":"x = 1\n","new":"x = 2\n"}]}
    , false);
    try testing.expectEqualStrings(
        "Edited f.txt (3 changes); edit 3 matched the original text; applied after edits 1-2",
        three.text,
    );
    try testing.expectEqualStrings("a\nx = 2\nB\nc\nx = 1\n", try disk(&fixture, "f.txt"));
    try fixture.put("f.txt", original);
    fixture.context.outcome = .empty;
    const off = try fixture.call(edit, two, false);
    try testing.expect(off.failed);
    try expect_edit_text(off.text, "edit 2: old is found more than once");
    try testing.expectEqualStrings(original, try disk(&fixture, "f.txt"));
    const plain =
        \\{"path":"f.txt","edits":[{"old":"a\n","new":"A\n"},
    ++
        \\{"old":"c\n","new":"C\n"}]}
    ;
    const plain_off = try fixture.call(edit, plain, false);
    try fixture.put("f.txt", original);
    fixture.context.outcome = .initOne(.staged);
    const plain_on = try fixture.call(edit, plain, false);
    try testing.expectEqualStrings(plain_off.text, plain_on.text);
    try testing.expectEqualStrings("A\nx = 1\nb\nC\n", try disk(&fixture, "f.txt"));
    const overlap = [_][]const u8{
        \\{"path":"f.txt","edits":[{"old":"x = 1\n","new":"y\nx = 1\n"},
        ++
            \\{"old":"a\nx = 1\n","new":"z\n"}]}
        ,
        \\{"path":"f.txt","edits":[{"old":"x = 1\nb\n","new":"x = 1\nb\nx = 1\n"},
        ++
            \\{"old":"x = 1\n","new":"x = 2\n"}]}
        ,
    };
    for (overlap) |args| {
        try fixture.put("f.txt", original);
        fixture.context.outcome = .empty;
        const want = try fixture.call(edit, args, false);
        fixture.context.outcome = .initOne(.staged);
        const got = try fixture.call(edit, args, false);
        try testing.expect(got.failed);
        try expect_edit_text(got.text, "edit 2: old");
        try testing.expectEqualStrings(want.text, got.text);
        try testing.expectEqualStrings(original, try disk(&fixture, "f.txt"));
    }
    const many_disk = "x = 1\nb\nx = 1\n";
    try fixture.put("f.txt", many_disk);
    fixture.context.outcome = .empty;
    const want = try fixture.call(edit, two, false);
    fixture.context.outcome = .initOne(.staged);
    const many = try fixture.call(edit, two, false);
    try testing.expect(many.failed);
    try expect_edit_text(many.text, "edit 2: old is found more than once");
    try testing.expectEqualStrings(want.text, many.text);
    try testing.expectEqualStrings(many_disk, try disk(&fixture, "f.txt"));
    const lines = try near_lines(fixture.arena_state.allocator(), 30, &.{ 2, 20 });
    const both =
        \\{"path":"f.txt","edits":[{"old":"l18\n","new":"x = 1\n"},
    ++
        \\{"old":"x = 1","new":"x = 2","near":19}]}
    ;
    try fixture.put("f.txt", lines);
    fixture.context.outcome = .initOne(.near);
    const near_only = try fixture.call(edit, both, false);
    try testing.expect(near_only.failed);
    try expect_edit_text(near_only.text, "old is found more than once");
    fixture.context.outcome = .initMany(&.{ .near, .staged });
    const combined = try fixture.call(edit, both, false);
    try testing.expectEqualStrings(matched, combined.text);
    const combined_disk = try disk(&fixture, "f.txt");
    try testing.expectStringStartsWith(combined_disk, "l1\nx = 1\n");
    try expect_edit_text(combined_disk, "l17\nx = 1\nl19\nx = 2\nl21\n");
    try fixture.put("f.txt", lines);
    fixture.context.outcome = .initOne(.staged);
    const staged_only = try fixture.call(edit, both, false);
    try testing.expect(staged_only.failed);
    try expect_edit_text(staged_only.text, "old is found more than once");
    try testing.expectEqualStrings(lines, try disk(&fixture, "f.txt"));
}

test "harness edit: an edits item written against the original file applies there" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const file = "a\nx = 1\nb\nc\n";
    // Edit 1 adds a copy of edit 2's old; edit 2 means the original one.
    try fixture.put("f.txt", file);
    const two = try fixture.call(
        edit,
        "{\"path\":\"f.txt\",\"edits\":[{\"old\":\"b\\n\"," ++
            "\"new\":\"b\\nx = 1\\n\"},{\"old\":\"x = 1\\n\"," ++
            "\"new\":\"x = 2\\n\"}]}",
        false,
    );
    try testing.expectEqualStrings(
        "Edited f.txt (2 changes); edit 2 matched the original text; applied after edit 1",
        two.text,
    );
    try testing.expectEqualStrings("a\nx = 2\nb\nx = 1\nc\n", try disk(&fixture, "f.txt"));
    // The third edit names the edits before it.
    try fixture.put("f.txt", file);
    const three = try fixture.call(edit, "{\"path\":\"f.txt\",\"edits\":[{\"old\":\"c\\n\"," ++
        "\"new\":\"c\\nx = 1\\n\"},{\"old\":\"b\\n\",\"new\":\"B\\n\"}," ++
        "{\"old\":\"x = 1\\n\",\"new\":\"x = 2\\n\"}]}", false);
    try testing.expectEqualStrings(
        "Edited f.txt (3 changes); edit 3 matched the original text; applied after edits 1-2",
        three.text,
    );
    try testing.expectEqualStrings("a\nx = 2\nB\nc\nx = 1\n", try disk(&fixture, "f.txt"));
    // An earlier edit before the match moves it.
    try fixture.put("f.txt", "a\nx = 1\nb\n");
    const moved = try fixture.call(edit, "{\"path\":\"f.txt\",\"edits\":[{\"old\":\"a\\n\"," ++
        "\"new\":\"a\\nx = 1\\nq\\n\"},{\"old\":\"x = 1\\n\",\"new\":\"x = " ++
        "2\\n\"}]}", false);
    try testing.expect(!moved.failed);
    try testing.expectEqualStrings("a\nx = 1\nq\nx = 2\nb\n", try disk(&fixture, "f.txt"));
    // A batch that needs no mapping says nothing more.
    try fixture.put("f.txt", file);
    const plain = try fixture.call(edit, "{\"path\":\"f.txt\",\"edits\":[{\"old\":\"a\\n\"," ++
        "\"new\":\"A\\n\"},{\"old\":\"c\\n\",\"new\":\"C\\n\"}]}", false);
    try testing.expectEqualStrings("Edited f.txt (2 changes)", plain.text);
    // An original match that overlaps an earlier edit fails: not found, then found more than once.
    try fixture.put("f.txt", file);
    const covered = try fixture.call(edit, "{\"path\":\"f.txt\",\"edits\":[{\"old\":\"x = " ++
        "1\\n\",\"new\":\"y\\nx = 1\\n\"},{\"old\":\"a\\nx = 1\\n\"," ++
        "\"new\":\"z\\n\"}]}", false);
    try testing.expect(std.mem.startsWith(
        u8,
        covered.text,
        "edit 2: old not found in f.txt after earlier staged edits",
    ));
    const quoted = try fixture.call(edit, "{\"path\":\"f.txt\",\"edits\":[{\"old\":\"x = " ++
        "1\\nb\\n\",\"new\":\"x = 1\\nb\\nx = 1\\n\"},{\"old\":\"x = 1\\n\"," ++
        "\"new\":\"x = 2\\n\"}]}", false);
    try testing.expect(
        std.mem.startsWith(u8, quoted.text, "edit 2: old is found more than once in f.txt."),
    );
    try testing.expectEqualStrings(file, try disk(&fixture, "f.txt"));
    // Several original matches without near fail.
    try fixture.put("f.txt", "x = 1\nb\nx = 1\n");
    const many = try fixture.call(
        edit,
        "{\"path\":\"f.txt\",\"edits\":[{\"old\":\"b\\n\"," ++
            "\"new\":\"b\\nx = 1\\n\"},{\"old\":\"x = 1\\n\"," ++
            "\"new\":\"x = 2\\n\"}]}",
        false,
    );
    try testing.expect(
        std.mem.startsWith(u8, many.text, "edit 2: old is found more than once in f.txt."),
    );
    try testing.expectEqualStrings("x = 1\nb\nx = 1\n", try disk(&fixture, "f.txt"));
    // near=19 ties in the staged text (lines 18 and 20) and picks line 20 of the original.
    const arena = fixture.arena_state.allocator();
    try fixture.put("f.txt", try near_lines(arena, 30, &.{ 2, 20 }));
    const near = try fixture.call(
        edit,
        "{\"path\":\"f.txt\",\"edits\":[{\"old\":\"l18\\n\"," ++
            "\"new\":\"x = 1\\n\"},{\"old\":\"x = 1\"," ++
            "\"new\":\"x = 2\",\"near\":19}]}",
        false,
    );
    try testing.expectEqualStrings(
        "Edited f.txt (2 changes); edit 2 matched the original text; applied after edit 1",
        near.text,
    );
    try testing.expect(std.mem.startsWith(u8, try disk(&fixture, "f.txt"), "l1\nx = 1\n"));
    try testing.expect(
        std.mem.find(u8, try disk(&fixture, "f.txt"), "l17\nx = 1\nl19\nx = 2\nl21\n") != null,
    );
}

test "harness edit: without near and staged pieces, near is omitted and unmapped" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const off: outcome_pieces.Pieces = .initMany(&.{ .near, .staged });
    fixture.context.outcome = outcome_pieces.DEFAULT.differenceWith(off);
    const arena = fixture.arena_state.allocator();
    const two = try near_lines(arena, 30, &.{ 2, 20 });
    try fixture.put("f.txt", two);
    const near_args = "{\"path\":\"f.txt\",\"old\":\"x = 1\",\"new\":\"x = 2\",\"near\":3}";
    const near = try fixture.call(edit, near_args, false);
    const repeated = ": old is found more than once in f.txt.";
    try testing.expectStringStartsWith(near.text, "edit 1" ++ repeated);
    try testing.expectEqualStrings(two, try disk(&fixture, "f.txt"));
    try fixture.put("f.txt", "a\nx = 1\nb\nc\n");
    const staged_args = "{\"path\":\"f.txt\",\"edits\":[" ++
        "{\"old\":\"b\\n\",\"new\":\"b\\nx = 1\\n\"}," ++
        "{\"old\":\"x = 1\\n\",\"new\":\"x = 2\\n\"}]}";
    const staged = try fixture.call(edit, staged_args, false);
    try testing.expectStringStartsWith(staged.text, "edit 2" ++ repeated);
    try testing.expectEqualStrings("a\nx = 1\nb\nc\n", try disk(&fixture, "f.txt"));
}

test "harness edit: the edit tool takes near at the top and in each edits item" {
    const tool = catalog.TOOLS[@backingInt(catalog.Kind.edit)];
    try testing.expectEqual(
        2,
        std.mem.count(u8, tool.schema_json, "\"near\":{\"type\":\"integer\""),
    );
    try testing.expect(std.mem.endsWith(u8, tool.description, " near=LINE picks the match " ++
        "closest to that line. An edits item written against the original file applies there " ++
        "when it overlaps no earlier item."));
}

// reference: src/harness/notice_test.odin:13
test "harness files: selected search backend appears only in details" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    try fixture.put("src/a.txt", "needle\n");
    var searcher: Searcher = .init(testing.allocator, testing.io, fixture.context.root);
    defer searcher.deinit();
    try searcher.configure(.{ .order = .rg, .rg = "/nonexistent/rg-missing" });
    const search: Search = .{ .searcher = &searcher, .stop = .after_ms(testing.io, null, 5000) };
    const listing = try find(arena, &fixture.context, Args.parse(arena,
        \\{"pattern":"*.txt"}
    ), false, search);
    const matches = try grep(arena, &fixture.context, Args.parse(arena,
        \\{"pattern":"needle"}
    ), false, search);
    for ([_]Result{ listing, matches }) |result| {
        try testing.expect(!result.failed);
        try testing.expect(std.mem.find(u8, result.text, "search") == null);
        try testing.expect(std.mem.find(u8, result.text, "available") == null);
    }
    try expect_edit_text(matches.text, "\n\"src/a.txt\"[1]{");
    try testing.expectEqualStrings(
        "summary: 1 file in 1 folder\n\"src/\"[1]: a.txt\n",
        listing.text,
    );
    for ([_]Result{ listing, matches }) |result| {
        try expect_edit_text(result.details_json, "\"search\":");
        try expect_edit_text(result.details_json, "\"wanted\":\"rg\"");
    }
}

test "harness files: grep falls back to the walk when the selected rg cannot start" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    try fixture.put("Case Space/Keep.txt", "one\ntwo\nhit\n");
    try fixture.put("Case Space/skip.py", "hit\n");
    try fixture.put("Outside.txt", "hit\n");
    var searcher: Searcher = .init(testing.allocator, testing.io, fixture.context.root);
    defer searcher.deinit();
    try searcher.configure(.{ .order = .rg, .rg = "absent-rg", .path_env = fixture.context.root });
    const search: Search = .{ .searcher = &searcher, .stop = .after_ms(testing.io, null, 5000) };
    const result = try grep(arena, &fixture.context, Args.parse(arena,
        \\{"pattern":"hit","path":"Case Space","glob":"*.txt","expand":"none"}
    ), false, search);
    try testing.expect(!result.failed);
    try testing.expectEqualStrings("Case Space/Keep.txt:3:hit\n", result.text);
    try testing.expectEqualStrings("{\"search\":\"odin\",\"wanted\":\"rg\"}", result.details_json);
}

fn search_gate_refusal(
    ptr: *anyopaque,
    scratch: std.mem.Allocator,
    path: []const u8,
) error{OutOfMemory}![]const u8 {
    const gate: *PolicyGate = @ptrCast(@alignCast(ptr));
    return if (try gate.allows_read(scratch, path)) "" else "denied";
}

test "harness files: a floor-only directory grep tries fff then launches rg once" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const io = testing.io;
    const arena = fixture.arena_state.allocator();
    const root = fixture.context.root;
    const Gate = @import("../policy/gate.zig");
    const Policy = @import("../policy/check.zig").Policy;
    var clock: @import("../clock.zig").FakeClock = .{};
    var gate: Gate = .init(testing.allocator, io, try Policy.load(testing.allocator, &.{}, .{
        .project = root,
        .workspace = root,
    }), .main, clock.clock());
    defer gate.deinit();
    fixture.context.policy_gate = &gate;
    fixture.context.search_scope = .{ .context = &gate, .check = search_gate_refusal };
    try fixture.tmp.dir.writeFile(io, .{
        .sub_path = "rg",
        .flags = .{ .permissions = .fromMode(0o700) },
        .data =
        \\#!/bin/sh
        \\printf 'launch\n' >> ../launches
        \\printf './hit.txt\0001:needle\n'
        \\
        ,
    });
    try fixture.put("src/hit.txt", "needle\n");
    for (0..40) |number| try fixture.put(try arena.print("src/file{d}", .{number}), "nothing\n");
    var searcher: Searcher = .init(testing.allocator, io, root);
    defer searcher.deinit();
    try searcher.configure(.{
        .path_env = root,
        .fff = .{ .override = @import("test_options").fake_fff },
    });
    const result = try grep(arena, &fixture.context, Args.parse(arena,
        \\{"path":"src","pattern":"needle","expand":"none"}
    ), false, .{ .searcher = &searcher, .stop = .after_ms(io, null, 5000) });
    try testing.expectEqualStrings("src/hit.txt:1:needle\n", result.text);
    try testing.expectEqualStrings("launch\n", try disk(&fixture, "launches"));
    try testing.expect(searcher.fff_state == .absent);
}

test "harness files: grep admits ignore inputs before applying them" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const root = fixture.context.root;
    const policy = try @import("../policy/check.zig").Policy.load(testing.allocator, &.{
        \\{"rules":[{"deny":"file.read @workspace/src/.ignore"}]}
    }, .{ .project = root, .workspace = root });
    var clock: @import("../clock.zig").FakeClock = .{};
    var gate: PolicyGate = .init(testing.allocator, testing.io, policy, .main, clock.clock());
    defer gate.deinit();
    fixture.context.policy_gate = &gate;
    fixture.context.search_scope = .{ .context = &gate, .check = search_gate_refusal };
    try fixture.put("src/.ignore", "hit.txt\n");
    try fixture.put("src/hit.txt", "123\n");
    var searcher: Searcher = .init(testing.allocator, testing.io, root);
    defer searcher.deinit();
    try searcher.configure(.{
        .order = .rg,
        .path_env = try testing.environ.getAlloc(arena, "PATH"),
    });
    // skip: missing rg binary on PATH.
    if (searcher.rg == null) return error.SkipZigTest;
    const args = Args.parse(arena,
        \\{"path":"src","pattern":"123","expand":"none"}
    );
    const search: Search = .{ .searcher = &searcher, .stop = .{ .io = testing.io } };
    const with = try grep(arena, &fixture.context, args, false, search);
    try testing.expectEqualStrings("src/hit.txt:1:123\n", with.text);
    try fixture.tmp.dir.deleteFile(testing.io, "src/.ignore");
    const without = try grep(arena, &fixture.context, args, false, search);
    try testing.expectEqualStrings(without.text, with.text);
}

test "harness files: a nested recursive exclusion starts one directory search" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const root = fixture.context.root;
    const policy = try @import("../policy/check.zig").Policy.load(testing.allocator, &.{
        \\{"rules":[{"deny":"file.read @workspace/**/private.txt"}]}
    }, .{ .project = root, .workspace = root });
    var clock: @import("../clock.zig").FakeClock = .{};
    var gate: PolicyGate = .init(testing.allocator, testing.io, policy, .main, clock.clock());
    defer gate.deinit();
    fixture.context.policy_gate = &gate;
    fixture.context.search_scope = .{ .context = &gate, .check = search_gate_refusal };
    try fixture.tmp.dir.writeFile(testing.io, .{
        .sub_path = "rg",
        .flags = .{ .permissions = .fromMode(0o700) },
        .data =
        \\#!/bin/sh
        \\printf '%s\n' "$@" >> ../arguments
        \\printf './hit.txt\0001:needle\n'
        \\
        ,
    });
    try fixture.put("src/private.txt", "needle\n");
    try fixture.put("src/hit.txt", "needle\n");
    var searcher: Searcher = .init(testing.allocator, testing.io, root);
    defer searcher.deinit();
    try searcher.configure(.{ .order = .rg, .path_env = root });
    const args = Args.parse(arena,
        \\{"path":"src","pattern":"needle","expand":"none","limit":1}
    );
    const search: Search = .{ .searcher = &searcher, .stop = .after_ms(testing.io, null, 5000) };
    const with = try grep(arena, &fixture.context, args, true, search);
    try testing.expectEqualStrings("src/hit.txt:1:needle\n", with.text);
    const argv = try disk(&fixture, "arguments");
    try testing.expectEqualStrings("--no-config\n--line-number\n" ++
        "--with-filename\n--no-heading\n--color\nnever\n--null\n-g\n!.env\n-g\n!.env.\n-g\n" ++
        "!.env.{*[^et],e,*[^lt]e,le,*[^p]le,ple,*[^m]ple,mple,*[^a]mple,ample," ++
        "*[^sx]ample,*[^.]sample,xample,*[^e]xample,*[^.]example,te,*[^a]te,ate," ++
        "*[^l]ate,late,*[^p]late,plate,*[^m]plate,mplate,*[^e]mplate,emplate," ++
        "*[^t]emplate,*[^.]template,t,*[^s]t,st,*[^i]st,ist,*[^d]ist,*[^.]dist}" ++
        "\n-g\n!/**/private.txt\n-e\nneedle\n.\n", argv);
}

test "harness files: a refused rg hit changes no count" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const root = fixture.context.root;
    const policy = try @import("../policy/check.zig").Policy.load(testing.allocator, &.{
        \\{"rules":[{"deny":"file.read @workspace/src/private.txt"}]}
    }, .{ .project = root, .workspace = root });
    var clock: @import("../clock.zig").FakeClock = .{};
    var gate: PolicyGate = .init(testing.allocator, testing.io, policy, .main, clock.clock());
    defer gate.deinit();
    fixture.context.policy_gate = &gate;
    fixture.context.search_scope = .{ .context = &gate, .check = search_gate_refusal };
    try fixture.tmp.dir.writeFile(testing.io, .{
        .sub_path = "rg",
        .flags = .{ .permissions = .fromMode(0o700) },
        .data =
        \\#!/bin/sh
        \\printf '%s\n' "$@" > ../arguments
        \\if test -f private.txt; then printf './private.txt\0001:needle\n'; fi
        \\printf './hit.txt\0001:needle\n'
        \\
        ,
    });
    try fixture.put("src/private.txt", "needle\n");
    try fixture.put("src/hit.txt", "needle\n");
    var searcher: Searcher = .init(testing.allocator, testing.io, root);
    defer searcher.deinit();
    try searcher.configure(.{ .order = .rg, .path_env = root });
    const args = Args.parse(arena,
        \\{"path":"src","pattern":"needle","expand":"none","limit":1}
    );
    const search: Search = .{ .searcher = &searcher, .stop = .after_ms(testing.io, null, 5000) };
    const with = try grep(arena, &fixture.context, args, true, search);
    try testing.expectEqualStrings("src/hit.txt:1:needle\n", with.text);
    const argv = try disk(&fixture, "arguments");
    try testing.expect(std.mem.find(u8, argv, "-g\n!/private.txt\n") != null);
    try testing.expect(std.mem.endsWith(u8, argv, "-e\nneedle\n.\n"));
    try fixture.tmp.dir.deleteFile(testing.io, "src/private.txt");
    const without = try grep(arena, &fixture.context, args, true, search);
    try testing.expectEqualStrings(without.text, with.text);
    try testing.expectEqualStrings(without.details_json, with.details_json);
}

test "harness files: structured plain hits have an enclosing end without expansion" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    for ([_][]const u8{ "sample.zig", "sample.unknown" }) |path| {
        try fixture.put(path, "fn example() void {\n    hit();\n}\n");
        const args = try std.json.Stringify.valueAlloc(fixture.arena_state.allocator(), .{
            .pattern = "hit",
            .path = path,
            .expand = "none",
        }, .{});
        const result = try fixture.search(grep, args, true);
        try testing.expect(!result.failed);
        try testing.expect(std.mem.find(u8, result.details_json, "\"symbol\":\"example\"") != null);
        try testing.expect(std.mem.find(u8, result.details_json, "\"last\":3") != null);
        try testing.expect(std.mem.find(u8, result.details_json, "\"def\":") == null);
    }
}

test "harness files: public find selects rg and reports its glob error" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    try fixture.put("hit.txt", "hit\n");
    var searcher: Searcher = .init(testing.allocator, testing.io, fixture.context.root);
    defer searcher.deinit();
    try searcher.configure(.{
        .path_env = try testing.environ.getAlloc(arena, "PATH"),
        .order = .rg,
    });
    // skip: missing rg binary on PATH.
    if (searcher.rg == null) return error.SkipZigTest;
    const search: Search = .{ .searcher = &searcher, .stop = .{ .io = testing.io } };
    for ([_][]const u8{ "*.txt", "*.miss", "[" }, 0..) |pattern, index| {
        const args = Args.parse(
            arena,
            try std.json.Stringify.valueAlloc(arena, .{ .pattern = pattern }, .{}),
        );
        const result = try find(arena, &fixture.context, args, false, search);
        try testing.expectEqualStrings("{\"search\":\"rg\"}", result.details_json);
        try testing.expectEqual(index == 2, result.failed);
        switch (index) {
            0 => try testing.expect(std.mem.find(u8, result.text, "hit.txt") != null),
            1 => try testing.expectEqualStrings("No files", result.text),
            else => try testing.expect(std.mem.startsWith(
                u8,
                result.text,
                "search failed (exit 2)",
            )),
        }
    }
    inline for (.{ grep, find }) |tool| {
        const result = try fixture.search(tool, "{\"pattern\":\"\"}", false);
        try testing.expect(result.failed);
        try testing.expectEqualStrings("pattern is empty", result.text);
    }
}

test "harness files: piece refusals use the folder text and the exact binary probe" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var data: [8001]u8 = @splat('a');
    data[8000] = 0;
    try fixture.put("folder/probe", &data);
    const folder = try fixture.call(read,
        \\{"path":"folder","whole":true,"byte":0,"bytes":true}
    , false);
    try testing.expect(folder.failed);
    try testing.expectEqualStrings("folder is a folder, not a file: list it with " ++
        "grep{path=...} or grep{glob=\"dir/**/*.ext\"}", folder.text);
    const request = "{\"path\":\"folder/probe\",\"whole\":true,\"byte\":0}";
    const allowed = try fixture.call(read, request, false);
    try testing.expect(!allowed.failed);
    try testing.expectEqualSlices(u8, &data, allowed.text[5..]);
    data[7999] = 0;
    try fixture.put("folder/probe", &data);
    const refused = try fixture.call(read, request, false);
    try testing.expect(refused.failed);
    try testing.expectEqualStrings("folder/probe is a binary file (8001 bytes)", refused.text);
}

test "harness files: internal byte reads return bounded pieces and the file size" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const three_parts = 2 * RAW_PAGE_BYTES_MAX + 1;
    const data = try arena.alloc(u8, three_parts);
    for (data, 0..) |*byte, i| byte.* = @truncate(i);
    for ([_]usize{ 3, RAW_PAGE_BYTES_MAX, RAW_PAGE_BYTES_MAX + 1, three_parts }) |size| {
        try fixture.put("piece.bin", data[0..size]);
        for ([_]usize{ 0, RAW_PAGE_BYTES_MAX, 2 * RAW_PAGE_BYTES_MAX, size, size + 1 }) |byte| {
            const args = try std.json.Stringify.valueAlloc(arena, .{
                .path = "piece.bin",
                .whole = true,
                .byte = byte,
                .bytes = true,
            }, .{});
            const result = try fixture.call(read, args, false);
            try testing.expect(!result.failed);
            const head, const part = std.mem.cutScalar(u8, result.text, '\n') orelse
                return error.TestUnexpectedResult;
            try testing.expectEqual(size, try std.fmt.parseUnsigned(usize, head, 10));
            const start = @min(byte, size);
            try testing.expectEqualSlices(
                u8,
                data[start..@min(start + RAW_PAGE_BYTES_MAX, size)],
                part,
            );
        }
    }
    const raw = try fixture.call(read, "{\"path\":\"piece.bin\",\"whole\":true,\"byte\":0}", false);
    try testing.expect(raw.failed);
    try testing.expect(std.mem.find(u8, raw.text, "binary file") != null);
    const large = try fixture.tmp.dir.createFile(testing.io, "large.bin", .{});
    defer large.close(testing.io);
    try large.setLength(testing.io, RAW_BYTES_MAX + 1);
    const refused = try fixture.call(read,
        \\{"path":"large.bin","whole":true,"byte":0,"bytes":true}
    , false);
    try testing.expect(refused.failed);
    try testing.expectEqualStrings("large.bin is 8388609 bytes, over the 8388608 of read{whole=true}, " ++
        "nothing read: stream it with for l, n in lines(path) do ... end (any size), " ++
        "or page it with read{path=..., offset=N, limit=M}", refused.text);
    try fixture.put(".env", "refused bytes");
    fixture.context.library_root = fixture.context.root;
    fixture.context.library_name = "lib";
    fixture.context.library_scope = .{ .context = &fixture, .check = struct {
        fn refuse(
            _: *anyopaque,
            _: std.mem.Allocator,
            _: []const u8,
        ) error{OutOfMemory}![]const u8 {
            return "denied";
        }
    }.refuse };
    const hidden = try fixture.call(read,
        \\{"path":".env","whole":true,"byte":0,"bytes":true}
    , false);
    try testing.expect(hidden.failed);
    const ordinary = try fixture.call(read, "{\"path\":\".env\"}", false);
    try testing.expect(ordinary.failed);
    try testing.expectEqualStrings(ordinary.text, hidden.text);
}

test "harness files: a read under a library root quotes its path line as the absolute path" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("core/types.txt", "one\ntwo\n");
    try fixture.put("core/a b.txt", "one\n");
    fixture.context.library_root = fixture.context.root;
    fixture.context.library_name = "lib";
    fixture.context.library_handle = fixture.tmp.dir;
    fixture.context.library_scope = .{ .context = &fixture, .check = struct {
        fn allow(_: *anyopaque, _: std.mem.Allocator, _: []const u8) error{OutOfMemory}![]const u8 {
            return "";
        }
    }.allow };
    const plain = try fixture.call(read, "{\"path\":\"core/types.txt\"}", false);
    try testing.expectEqualStrings("path: lib:core/types.txt\nlines: 1-2 of 2\n" ++
        "text[2\t]{line\ttext:raw}:\n  1\tone\n  2\ttwo\n", plain.text);
    const blank = try fixture.call(read, "{\"path\":\"core/a b.txt\"}", false);
    try testing.expectEqualStrings("path: lib:core/a b.txt\nlines: 1-1 of 1\n" ++
        "text[1\t]{line\ttext:raw}:\n  1\tone\n", blank.text);
}

test "harness files: the folded miss hint uses the answering line search once" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const io = testing.io;
    try fixture.tmp.dir.writeFile(io, .{
        .sub_path = "rg",
        .flags = .{ .permissions = .fromMode(0o700) },
        .data =
        \\#!/bin/sh
        \\printf '%s\n' "$*" >> ../calls
        \\case " $* " in
        \\  *' --files '*) printf './hit.txt\000';;
        \\  *' -i '*' -e word '*) printf './hit.txt\0001:WORD\n./hit.txt\0002:WORD\n';;
        \\  *) exit 1;;
        \\esac
        \\
        ,
    });
    try fixture.put("src/hit.txt", "WORD\nWORD\n");
    var searcher: Searcher = .init(testing.allocator, io, fixture.context.root);
    defer searcher.deinit();
    try searcher.configure(.{ .order = .rg, .path_env = fixture.context.root });
    for ([_][]const u8{ "word", "absent" }, [_][]const u8{
        "No matches. With ignoreCase=true: 2 lines, the first src/hit.txt:1:WORD",
        "No matches",
    }) |pattern, expected| {
        const args = try std.json.Stringify.valueAlloc(arena, .{
            .path = "src",
            .pattern = pattern,
            .glob = "*.txt",
            .expand = "none",
        }, .{});
        const result = try grep(arena, &fixture.context, Args.parse(arena, args), false, .{
            .searcher = &searcher,
            .stop = .{ .io = io },
        });
        try testing.expectEqualStrings(expected, result.text);
        var calls = std.mem.tokenizeScalar(u8, try disk(&fixture, "calls"), '\n');
        const first = calls.next() orelse return error.MissingSearch;
        try testing.expect(std.mem.startsWith(u8, first, "--no-config --line-number "));
        try testing.expect(std.mem.endsWith(u8, first, try arena.print(" -e {s} .", .{pattern})));
        const paths = calls.next() orelse return error.MissingGlobCheck;
        try testing.expect(std.mem.find(u8, paths, "--files") != null);
        const folded = calls.next() orelse return error.MissingHint;
        try testing.expectEqualStrings(try std.mem.replaceOwned(
            u8,
            arena,
            first,
            "--null ",
            "--null -i ",
        ), folded);
        try testing.expect(calls.next() == null);
        try fixture.tmp.dir.deleteFile(io, "calls");
    }
}

test "harness files: scoped find reports failures from its admission walk" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const io = testing.io;
    var searcher: Searcher = .init(testing.allocator, io, fixture.context.root);
    defer searcher.deinit();
    try searcher.configure(.{
        .order = .rg,
        .path_env = try testing.environ.getAlloc(arena, "PATH"),
    });
    // skip: missing rg binary on PATH.
    if (searcher.rg == null) return error.SkipZigTest;
    var canceled: std.atomic.Value(bool) = .init(false);
    fixture.context.search_scope = .{ .context = &canceled, .check = struct {
        fn admit(
            ptr: *anyopaque,
            _: std.mem.Allocator,
            path: []const u8,
        ) error{OutOfMemory}![]const u8 {
            const flag: *std.atomic.Value(bool) = @ptrCast(@alignCast(ptr));
            if (std.mem.eql(u8, std.fs.path.basename(path), "trigger")) flag.store(true, .release);
            return "";
        }
    }.admit };
    const search: Search = .{ .searcher = &searcher, .stop = .after_ms(io, &canceled, 5000) };
    try fixture.put("locked/file", "x");
    try fixture.tmp.dir.setFilePermissions(io, "locked", .fromMode(0), .{});
    defer fixture.tmp.dir.setFilePermissions(io, "locked", .fromMode(0o700), .{}) catch unreachable;
    const locked = try find(arena, &fixture.context, Args.parse(arena,
        \\{"path":"locked","pattern":"*"}
    ), false, search);
    // A readable root with a folder inside that does not open: the walk fails after the root check.
    try fixture.put("nest/locked/file", "x");
    try fixture.tmp.dir.setFilePermissions(io, "nest/locked", .fromMode(0), .{});
    defer fixture.tmp.dir.setFilePermissions(io, "nest/locked", .fromMode(0o700), .{}) catch
        unreachable;
    const nested = try find(arena, &fixture.context, Args.parse(arena,
        \\{"path":"nest","pattern":"*"}
    ), false, search);
    try fixture.put("open/trigger", "x");
    const stopped_find = try find(arena, &fixture.context, Args.parse(arena,
        \\{"path":"open","pattern":"*"}
    ), false, search);
    try testing.expect(locked.failed);
    try testing.expect(stopped_find.failed);
    try testing.expectEqualStrings("search path \"locked\": Permission_Denied; verify the path " ++
        "before searching", locked.text);
    // The root check fails before a backend runs: no backend answered.
    try testing.expectEqualStrings("", locked.details_json);
    try testing.expect(nested.failed);
    try testing.expectEqualStrings(try arena.print("cannot list {s}/nest/locked: {s}", .{
        fixture.context.root, missing_path.word(error.AccessDenied),
    }), nested.text);
    try testing.expectEqualStrings("search cancelled", stopped_find.text);
    const details = "{\"search\":\"odin\",\"wanted\":\"rg\"}";
    try testing.expectEqualStrings(details, nested.details_json);
    try testing.expectEqualStrings(details, stopped_find.details_json);
}

test "harness files: find failures report the backend that answered" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const io = testing.io;
    var searcher: Searcher = .init(testing.allocator, io, fixture.context.root);
    defer searcher.deinit();
    try searcher.configure(.{
        .order = .rg,
        .path_env = try testing.environ.getAlloc(arena, "PATH"),
    });
    // skip: missing rg binary on PATH.
    if (searcher.rg == null) return error.SkipZigTest;
    const args = Args.parse(arena, "{\"pattern\":\"*\"}");
    var canceled: std.atomic.Value(bool) = .init(true);
    const stopped_find = try find(arena, &fixture.context, args, false, .{
        .searcher = &searcher,
        .stop = .after_ms(io, &canceled, 5000),
    });
    try testing.expect(stopped_find.failed);
    try testing.expectEqualStrings("search cancelled", stopped_find.text);
    try testing.expectEqualStrings("{\"search\":\"rg\"}", stopped_find.details_json);
    try fixture.put("locked/file", "x");
    try fixture.tmp.dir.setFilePermissions(io, "locked", .fromMode(0), .{});
    defer fixture.tmp.dir.setFilePermissions(io, "locked", .fromMode(0o700), .{}) catch unreachable;
    searcher.set_order(.builtin);
    const folder = try find(
        arena,
        &fixture.context,
        Args.parse(arena, "{\"pattern\":\"*\",\"path\":\"locked\"}"),
        false,
        .{ .searcher = &searcher, .stop = .{ .io = io } },
    );
    try testing.expect(folder.failed);
    try testing.expectEqualStrings("search path \"locked\": Permission_Denied; verify the path " ++
        "before searching", folder.text);
    // The root check fails before a backend runs: no backend answered.
    try testing.expectEqualStrings("", folder.details_json);
    // A readable root with a folder inside that does not open: the walk answers and fails.
    try fixture.put("nest/locked/file", "x");
    try fixture.tmp.dir.setFilePermissions(io, "nest/locked", .fromMode(0), .{});
    defer fixture.tmp.dir.setFilePermissions(io, "nest/locked", .fromMode(0o700), .{}) catch
        unreachable;
    const nested = try find(
        arena,
        &fixture.context,
        Args.parse(arena, "{\"pattern\":\"*\",\"path\":\"nest\"}"),
        false,
        .{ .searcher = &searcher, .stop = .{ .io = io } },
    );
    try testing.expect(nested.failed);
    try testing.expectEqualStrings(try arena.print("cannot list {s}/nest/locked: {s}", .{
        fixture.context.root, missing_path.word(error.AccessDenied),
    }), nested.text);
    try testing.expectEqualStrings("{\"search\":\"odin\"}", nested.details_json);
    // The rg arm on the same folder.
    searcher.set_order(.rg);
    const nested_rg = try find(
        arena,
        &fixture.context,
        Args.parse(arena, "{\"pattern\":\"*\",\"path\":\"nest\"}"),
        false,
        .{ .searcher = &searcher, .stop = .{ .io = io } },
    );
    try testing.expect(nested_rg.failed);
    try testing.expectEqualStrings(
        "search failed (exit 2): ./locked: Permission denied (os error 13)",
        nested_rg.text,
    );
    try testing.expectEqualStrings("{\"search\":\"rg\"}", nested_rg.details_json);
}

/// The results of the three routes that check each listed path: walk grep, walk find, rg find.
const RouteResults = struct { walk_grep: Result, walk_find: Result, rg_find: Result };

fn route_results(
    fixture: *Fixture,
    searcher: *Searcher,
    grep_json: []const u8,
    find_json: []const u8,
) !RouteResults {
    const arena = fixture.arena_state.allocator();
    const io = fixture.context.io;
    const walk_only: Search = .{ .stop = .{ .io = io } };
    const rg: Search = .{ .searcher = searcher, .stop = .after_ms(io, null, 5000) };
    const find_args = Args.parse(arena, find_json);
    const grep_args = Args.parse(arena, grep_json);
    return .{
        .walk_grep = try grep(arena, &fixture.context, grep_args, false, walk_only),
        .walk_find = try find(arena, &fixture.context, find_args, false, walk_only),
        .rg_find = try find(arena, &fixture.context, find_args, false, rg),
    };
}

/// No route shows a byte of a file it must leave out.
fn expect_no_hidden_bytes(results: RouteResults) !void {
    const words = [_][]const u8{ "OUTSIDE", "DENIED", "ENVBYTE", "out_link", "deny", "loop" };
    for ([_]Result{ results.walk_grep, results.walk_find, results.rg_find }) |result| {
        for (words) |word| try testing.expect(std.mem.find(u8, result.text, word) == null);
        try testing.expect(std.mem.find(u8, result.text, ".env") == null);
    }
    try testing.expectEqualStrings("{\"search\":\"odin\"}", results.walk_find.details_json);
    try testing.expectEqualStrings("{\"search\":\"rg\"}", results.rg_find.details_json);
}

test "harness files: search routes leave out links, denied files and link loops" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const io = testing.io;
    const root = fixture.context.root;
    var outside = testing.tmpDir(.{});
    defer outside.cleanup();
    try outside.dir.writeFile(io, .{ .sub_path = "outside.txt", .data = "needle OUTSIDE\n" });
    var outside_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const outside_root = outside_buffer[0..try outside.dir.realPath(io, &outside_buffer)];
    const outside_file = try std.fs.path.join(arena, &.{ outside_root, "outside.txt" });
    const policy = try @import("../policy/check.zig").Policy.load(testing.allocator, &.{
        \\{"rules":[{"deny":"file.read @workspace/**/deny*.txt"}]}
    }, .{ .project = root, .workspace = root });
    var clock: @import("../clock.zig").FakeClock = .{};
    var gate: PolicyGate = .init(testing.allocator, io, policy, .main, clock.clock());
    defer gate.deinit();
    fixture.context.policy_gate = &gate;
    fixture.context.search_scope = .{ .context = &gate, .check = search_gate_refusal };
    try fixture.put("src/ok.txt", "needle ok\n");
    try fixture.put("src/deny.txt", "needle DENIED\n");
    try fixture.put("src/.env", "needle ENVBYTE\n");
    try fixture.put("src/swap.txt", "needle swap\n");
    // A link to a file outside the root, a link to a denied file, a folder link loop.
    try fixture.tmp.dir.symLink(io, outside_file, "src/out_link.txt", .{});
    try fixture.tmp.dir.symLink(io, "deny.txt", "src/deny_link.txt", .{});
    try fixture.tmp.dir.symLink(io, ".", "src/loop", .{});
    var searcher: Searcher = .init(testing.allocator, io, root);
    defer searcher.deinit();
    try searcher.configure(.{
        .order = .rg,
        .path_env = try testing.environ.getAlloc(arena, "PATH"),
    });
    // skip: missing rg binary on PATH.
    if (searcher.rg == null) return error.SkipZigTest;
    const grep_json =
        \\{"path":"src","pattern":"needle","glob":"*","expand":"none"}
    ;
    const find_json =
        \\{"path":"src","pattern":"*"}
    ;
    const first = try route_results(&fixture, &searcher, grep_json, find_json);
    try expect_no_hidden_bytes(first);
    try testing.expectEqualStrings(
        "src/ok.txt:1:needle ok\nsrc/swap.txt:1:needle swap\n",
        first.walk_grep.text,
    );
    const both = "summary: 2 files in 1 folder\n\"src/\"[2]: ok.txt,swap.txt\n";
    try testing.expectEqualStrings(both, first.walk_find.text);
    try testing.expectEqualStrings(both, first.rg_find.text);
    // A file replaced by a link between two calls: the second call admits it again or not.
    try fixture.tmp.dir.deleteFile(io, "src/swap.txt");
    try fixture.tmp.dir.symLink(io, outside_file, "src/swap.txt", .{});
    const second = try route_results(&fixture, &searcher, grep_json, find_json);
    try expect_no_hidden_bytes(second);
    try testing.expect(std.mem.find(u8, second.walk_grep.text, "swap") == null);
    try testing.expectEqualStrings("src/ok.txt:1:needle ok\n", second.walk_grep.text);
    const one = "summary: 1 file in 1 folder\n\"src/\"[1]: ok.txt\n";
    try testing.expectEqualStrings(one, second.walk_find.text);
    try testing.expectEqualStrings(one, second.rg_find.text);
    // Only left-out files match: the skip text of each route.
    const none = try route_results(
        &fixture,
        &searcher,
        "{\"path\":\"src\",\"pattern\":\"DENIED\",\"glob\":\"*\",\"expand\":\"none\"}",
        "{\"path\":\"src\",\"pattern\":\"deny*\"}",
    );
    try testing.expectEqualStrings("No matches", none.walk_grep.text);
    try testing.expectEqualStrings("No files", none.walk_find.text);
    try testing.expectEqualStrings("No files", none.rg_find.text);
}

test "harness files: a search resolves the policy roots once per call" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const Probe = struct {
        threadlocal var paths: u32 = 0;

        fn path(p: ?*anyopaque, f: Io.File, buf: []u8) Io.File.RealPathError!usize {
            paths += 1;
            return testing.io.vtable.fileRealPath(p, f, buf);
        }

        fn name_path(
            p: ?*anyopaque,
            d: Io.Dir,
            name: []const u8,
            buf: []u8,
        ) Io.Dir.RealPathFileError!usize {
            paths += 1;
            return testing.io.vtable.dirRealPathFile(p, d, name, buf);
        }
    };
    var vtable = testing.io.vtable.*;
    vtable.fileRealPath = Probe.path;
    vtable.dirRealPathFile = Probe.name_path;
    fixture.context.io.vtable = &vtable;
    const io = fixture.context.io;
    const root = fixture.context.root;
    const policy = try @import("../policy/check.zig").Policy.load(testing.allocator, &.{}, .{
        .project = root,
        .workspace = root,
    });
    var clock: @import("../clock.zig").FakeClock = .{};
    var gate: PolicyGate = .init(testing.allocator, io, policy, .main, clock.clock());
    defer gate.deinit();
    fixture.context.policy_gate = &gate;
    fixture.context.search_scope = .{ .context = &gate, .check = search_gate_refusal };
    var searcher: Searcher = .init(testing.allocator, testing.io, root);
    defer searcher.deinit();
    try searcher.configure(.{
        .order = .rg,
        .path_env = try testing.environ.getAlloc(arena, "PATH"),
    });
    // skip: missing rg binary on PATH.
    if (searcher.rg == null) return error.SkipZigTest;
    const counts = [_]u32{ 2, 6 };
    var resolved: [counts.len][3]u32 = undefined;
    for (counts, &resolved) |count, *calls| {
        for (0..count) |n| try fixture.put(try arena.print("c{d}/f{d}.txt", .{ count, n }), "x\n");
        const grep_json = try arena.print(
            \\{{"path":"c{d}","pattern":"x","expand":"none"}}
        , .{count});
        const find_json = try arena.print(
            \\{{"path":"c{d}","pattern":"*.txt"}}
        , .{count});
        const walk_only: Search = .{ .stop = .{ .io = io } };
        const rg: Search = .{ .searcher = &searcher, .stop = .after_ms(io, null, 5000) };
        const Route = struct {
            tool: *const Fixture.SearchTool,
            args: []const u8,
            search: Search,
        };
        const routes = [_]Route{
            .{ .tool = grep, .args = grep_json, .search = walk_only },
            .{ .tool = find, .args = find_json, .search = walk_only },
            .{ .tool = find, .args = find_json, .search = rg },
        };
        for (routes, calls) |route, *paths| {
            Probe.paths = 0;
            const args = Args.parse(arena, route.args);
            const result = try route.tool(arena, &fixture.context, args, false, route.search);
            try testing.expect(!result.failed);
            paths.* = Probe.paths;
        }
    }
    // The walk grep keeps one real path per opened file: its fd against the checked path.
    try testing.expectEqual(resolved[0][0] + 4, resolved[1][0]);
    try testing.expectEqual(resolved[0][1], resolved[1][1]);
    try testing.expectEqual(resolved[0][2], resolved[1][2]);
}

test "harness files: find resolves no real path per file that rg lists" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const io = testing.io;
    const Probe = struct {
        threadlocal var paths: u32 = 0;

        fn path(p: ?*anyopaque, f: Io.File, buf: []u8) Io.File.RealPathError!usize {
            paths += 1;
            return testing.io.vtable.fileRealPath(p, f, buf);
        }

        fn name_path(
            p: ?*anyopaque,
            d: Io.Dir,
            name: []const u8,
            buf: []u8,
        ) Io.Dir.RealPathFileError!usize {
            paths += 1;
            return testing.io.vtable.dirRealPathFile(p, d, name, buf);
        }
    };
    var searcher: Searcher = .init(testing.allocator, io, fixture.context.root);
    defer searcher.deinit();
    var vtable = testing.io.vtable.*;
    vtable.fileRealPath = Probe.path;
    vtable.dirRealPathFile = Probe.name_path;
    fixture.context.io.vtable = &vtable;
    const counts = [_]u32{ 2, 6 };
    var resolved: [counts.len]u32 = undefined;
    for (counts, &resolved) |count, *paths| {
        var listing: std.ArrayList(u8) = .empty;
        var expected: std.ArrayList(u8) = .empty;
        try expected.print(arena, "summary: {d} files in 1 folder\n\"./\"[{d}]: ", .{
            count, count,
        });
        for (0..count) |n| {
            const name = try arena.print("f{d}.txt", .{n});
            try fixture.put(name, "x\n");
            try listing.print(arena, "./{s}\\0", .{name});
            try expected.print(arena, "{s}{s}", .{ if (n == 0) "" else ",", name });
        }
        try expected.append(arena, '\n');
        try fixture.tmp.dir.writeFile(io, .{
            .sub_path = "rg",
            .flags = .{ .permissions = .fromMode(0o700) },
            .data = try arena.print("#!/bin/sh\nprintf '{s}'\n", .{listing.items}),
        });
        if (searcher.rg == null)
            try searcher.configure(.{ .path_env = fixture.context.root, .order = .rg });
        Probe.paths = 0;
        const listed = try find(
            arena,
            &fixture.context,
            Args.parse(arena, "{\"pattern\":\"*.txt\"}"),
            false,
            .{ .searcher = &searcher, .stop = .after_ms(io, null, 5_000) },
        );
        try testing.expectEqualStrings(expected.items, listed.text);
        paths.* = Probe.paths;
    }
    // The real path of the search folder only: none per listed file.
    try testing.expectEqual(resolved[0], resolved[1]);
}

test "harness files: the walk resolves no real path per file it lists" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const Probe = struct {
        threadlocal var paths: u32 = 0;

        fn path(p: ?*anyopaque, f: Io.File, buf: []u8) Io.File.RealPathError!usize {
            paths += 1;
            return testing.io.vtable.fileRealPath(p, f, buf);
        }

        fn name_path(
            p: ?*anyopaque,
            d: Io.Dir,
            name: []const u8,
            buf: []u8,
        ) Io.Dir.RealPathFileError!usize {
            paths += 1;
            return testing.io.vtable.dirRealPathFile(p, d, name, buf);
        }
    };
    var vtable = testing.io.vtable.*;
    vtable.fileRealPath = Probe.path;
    vtable.dirRealPathFile = Probe.name_path;
    fixture.context.io.vtable = &vtable;
    const counts = [_]u32{ 2, 6 };
    var resolved: [counts.len]u32 = undefined;
    for (counts, &resolved) |count, *paths| {
        var expected: std.ArrayList(u8) = .empty;
        try expected.print(arena, "summary: {d} files in 1 folder\n\"sub/\"[{d}]: ", .{
            count, count,
        });
        for (0..count) |n| {
            const name = try arena.print("f{d}.txt", .{n});
            try fixture.put(try arena.print("sub/{s}", .{name}), "x\n");
            try expected.print(arena, "{s}{s}", .{ if (n == 0) "" else ",", name });
        }
        try expected.append(arena, '\n');
        Probe.paths = 0;
        const listed = try fixture.search(find, "{\"pattern\":\"*.txt\"}", false);
        try testing.expectEqualStrings(expected.items, listed.text);
        paths.* = Probe.paths;
    }
    // The real path of the search folder only: none per listed file.
    try testing.expectEqual(resolved[0], resolved[1]);
}

test "harness files: rg records survive the enrichment limit with their context" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const contents = try arena.alloc(u8, GREP_FILE_BYTES_MAX + 1);
    @memset(contents, 'x');
    try fixture.put("big.txt", contents);
    try fixture.tmp.dir.writeFile(testing.io, .{
        .sub_path = "rg",
        .flags = .{ .permissions = .fromMode(0o700) },
        .data = "#!/bin/sh\nprintf './big.txt\\0004000000-before\\n" ++
            "./big.txt\\0004000001:hit\\n./big.txt\\0004000002-after\\n'\n",
    });
    var searcher: Searcher = .init(testing.allocator, testing.io, fixture.context.root);
    defer searcher.deinit();
    try searcher.configure(.{ .path_env = fixture.context.root, .order = .rg });
    const result = try grep(arena, &fixture.context, Args.parse(arena,
        \\{"pattern":"hit","context":1001,"expand":"none"}
    ), false, .{ .searcher = &searcher, .stop = .after_ms(testing.io, null, 5000) });
    try testing.expectEqualStrings("big.txt-4000000-before\nbig.txt:4000001:hit\n" ++
        "big.txt-4000002-after\n", result.text);
}

test "harness files: walk grep skips a file gone before its open under a held folder" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    try fixture.put("src/a.txt", "needle\n");
    try fixture.put("src/b.txt", "needle\n");
    // The walk lists b.txt; the open of a.txt removes it, so its open under the held folder
    // misses.
    const Probe = struct {
        threadlocal var gone: ?[]const u8 = null;

        fn path(p: ?*anyopaque, f: Io.File, buffer: []u8) Io.File.RealPathError!usize {
            if (gone) |name| {
                gone = null;
                Io.Dir.cwd().deleteFile(testing.io, name) catch return error.Unexpected;
            }
            return testing.io.vtable.fileRealPath(p, f, buffer);
        }
    };
    var vtable = testing.io.vtable.*;
    vtable.fileRealPath = Probe.path;
    fixture.context.io.vtable = &vtable;
    Probe.gone = try std.fs.path.join(arena, &.{ fixture.context.root, "src/b.txt" });
    const args = "{\"path\":\"src\",\"pattern\":\"needle\",\"expand\":\"none\"}";
    const walked = try fixture.search(grep, args, false);
    try testing.expect(Probe.gone == null);
    try testing.expectEqualStrings("src/a.txt:1:needle\n", walked.text);
}

test "harness files: real rg keeps sample names and excludes protected names" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    var searcher: Searcher = .init(testing.allocator, testing.io, fixture.context.root);
    defer searcher.deinit();
    try searcher.configure(.{
        .order = .rg,
        .path_env = try testing.environ.getAlloc(arena, "PATH"),
    });
    // skip: missing rg binary on PATH.
    if (searcher.rg == null) return error.SkipZigTest;
    const keep = [_][]const u8{
        ".env.sample",
        ".env.dist",
        ".env.example",
        ".env.template",
        ".env.local.sample",
        ".environment",
    };
    const omit = [_][]const u8{ ".env", ".env.", ".env.secret", ".env.samplex", ".env.xtemplate" };
    for (keep ++ omit) |name| try fixture.put(name, "a\n");
    const stop: Stop = .{ .io = testing.io };
    const output = (try searcher.rg_paths(arena, fixture.context.root, "*", &.{}, stop)).?;
    try testing.expect(output == .bytes);
    for (keep ++ omit, 0..) |name, index| {
        var paths = std.mem.splitScalar(u8, output.bytes, 0);
        const listed = while (paths.next()) |path| {
            if (std.mem.eql(u8, name, std.fs.path.basename(path))) break true;
        } else false;
        try testing.expectEqual(index < keep.len, listed);
    }
}

test "harness files: rg supplies the matched lines and its errors" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    try fixture.tmp.dir.writeFile(testing.io, .{
        .sub_path = "rg",
        .flags = .{ .permissions = .fromMode(0o700) },
        .data =
        \\#!/bin/sh
        \\printf '%s\n' "$@" > arguments
        \\for arg do case "$arg" in
        \\    '[') printf 'regex parse error:\n    (?:[)\n       ^\n' >&2
        \\         echo 'error: unclosed character class' >&2; exit 2;;
        \\    '000') exit 1;;
        \\esac; done
        \\printf './a.txt\0002:backend row\n'
        \\
        ,
    });
    try fixture.put("a.txt", "not matched\nsource row\n");
    var searcher: Searcher = .init(testing.allocator, testing.io, fixture.context.root);
    defer searcher.deinit();
    try searcher.configure(.{ .path_env = fixture.context.root, .environment_order = "rg" });
    searcher.set_order(.builtin);
    const search: Search = .{ .searcher = &searcher, .stop = .after_ms(testing.io, null, 5000) };
    const hit = try grep(arena, &fixture.context, Args.parse(arena,
        \\{"pattern":"a.b","literal":true,"ignoreCase":true,"glob":"*.txt","expand":"none"}
    ), false, search);
    try testing.expectEqualStrings("a.txt:2:backend row\n", hit.text);
    try testing.expectEqualStrings("{\"search\":\"rg\"}", hit.details_json);
    const arguments = try disk(&fixture, "arguments");
    try testing.expectEqualStrings("--no-config\n--line-number\n" ++
        "--with-filename\n--no-heading\n--color\nnever\n--null\n-i\n-F\n-g\n*.txt\n" ++
        "-g\n!.git\n-g\n!.env\n-g\n!.env.\n-g\n" ++
        "!.env.{*[^et],e,*[^lt]e,le,*[^p]le,ple,*[^m]ple,mple,*[^a]mple,ample," ++
        "*[^sx]ample,*[^.]sample,xample,*[^e]xample,*[^.]example,te,*[^a]te,ate," ++
        "*[^l]ate,late,*[^p]late,plate,*[^m]plate,mplate,*[^e]mplate,emplate," ++
        "*[^t]emplate,*[^.]template,t,*[^s]t,st,*[^i]st,ist,*[^d]ist,*[^.]dist}" ++
        "\n-e\na.b\n.\n", arguments);
    const missed = try grep(arena, &fixture.context, Args.parse(arena,
        \\{"pattern":"000"}
    ), false, search);
    try testing.expectEqualStrings("No matches", missed.text);
    const invalid = try grep(arena, &fixture.context, Args.parse(arena,
        \\{"pattern":"["}
    ), false, search);
    try testing.expect(invalid.failed);
    try testing.expectEqualStrings("search failed (exit 2): regex parse error:\n" ++
        "    (?:[)\n       ^\nerror: unclosed character class", invalid.text);
}

test "harness files: grep and find give the walk's answer from fff and from rg" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("src/a.zig", "fn main() void {}\nconst x = main;\n");
    try fixture.put("src/b.txt", "main here\nMain too\n");
    try fixture.put("src/deep/d.zig", "pub fn main() void {}\n");
    try fixture.put("src/.dot", "main\n");
    try fixture.put(".hidden/c.zig", "fn main() void {}\n");
    // Both routes skip this folder when it is explicitly ignored.
    try fixture.put(".ignore", "node_modules/\n");
    try fixture.put("node_modules/m.zig", "fn main() void {}\n");
    try fixture.put("README.md", "no main here\n");
    const calls = [_]ParityCall{
        .{ .find = false, .args = "{\"pattern\":\"main\",\"expand\":\"none\"}" },
        .{ .find = false, .args = "{\"pattern\":\"main\",\"path\":\"src\",\"expand\":\"none\"}" },
        .{
            .find = false,
            .args = "{\"pattern\":\"main\",\"path\":\"src/deep\",\"expand\":\"none\"}",
        },
        .{
            .find = false,
            .args = "{\"pattern\":\"MAIN\",\"ignoreCase\":true,\"expand\":\"none\"}",
        },
        .{ .find = false, .args = "{\"pattern\":\"ma[i]n\\\\b\",\"glob\":\"*.zig\"}" },
        .{ .find = false, .args = "{\"pattern\":\"qqq\"}" },
        .{ .find = true, .args = "{\"pattern\":\"*\"}" },
        .{ .find = true, .args = "{\"pattern\":\"*.zig\",\"path\":\"src\"}" },
    };
    var walk_texts: [calls.len][]const u8 = undefined;
    for (calls, &walk_texts) |call, *walk_text| {
        const result = if (call.find) try fixture.search(
            find,
            call.args,
            false,
        ) else try fixture.search(grep, call.args, false);
        walk_text.* = result.text;
    }
    // src/.dot is hidden: no walk lists it.
    try testing.expectEqualStrings("README.md:1:no main here\nsrc/a.zig:1:fn " ++
        "main() void {}\nsrc/a.zig:2:const x = main;\nsrc/b.txt:1:main here\nsrc/deep/d.zig:1:" ++
        "pub fn main() void {}\n", walk_texts[0]);
    // Neither rg nor fff here: the walk's answer above is all this test checks.
    if (try expect_backends_agree(&fixture, &calls, &walk_texts) == 0) return error.SkipZigTest;
}

const ParityCall = struct { find: bool, args: []const u8 };

/// Runs each call with rg, then with fff (when YMIR_FFF_LIB names it), each alone before the
/// walk, and expects the walk's text. Returns how many of the two answered.
fn expect_backends_agree(
    fixture: *Fixture,
    calls: []const ParityCall,
    walk_texts: []const []const u8,
) !u32 {
    const arena = fixture.arena_state.allocator();
    const path_env = testing.environ.getAlloc(arena, "PATH") catch "";
    const library: ?[]const u8 = testing.environ.getAlloc(arena, "YMIR_FFF_LIB") catch null;
    var answered: u32 = 0;
    for ([_]Searcher.Order{ .rg, .fff }) |order| {
        var searcher: Searcher = .init(testing.allocator, testing.io, fixture.context.root);
        defer searcher.deinit();
        // Each order with its own backend alone before the walk.
        try searcher.configure(.{
            .order = order,
            .rg = if (order == .rg) "rg" else "",
            .path_env = path_env,
            .fff = .{ .override = if (order == .fff) library orelse "" else "" },
        });
        const probe = try searcher.files(
            arena,
            fixture.context.root,
            .list,
            100,
            Stop.after_ms(testing.io, null, 20_000),
        ) orelse {
            // A library the test names must answer.
            try testing.expect(order != .fff or library == null);
            continue;
        };
        try testing.expectEqual(order.backends()[0], probe.backend);
        answered += 1;
        const search: Search = .{ .searcher = &searcher, .stop = Stop.after_ms(
            testing.io,
            null,
            20_000,
        ) };
        for (calls, walk_texts) |call, walk_text| {
            const parsed = Args.parse(arena, call.args);
            const result = if (call.find) try find(
                arena,
                &fixture.context,
                parsed,
                false,
                search,
            ) else try grep(arena, &fixture.context, parsed, false, search);
            testing.expectEqualStrings(walk_text, result.text) catch |err| {
                std.debug.print("order {t}, args {s}\n", .{ order, call.args });
                return err;
            };
        }
    }
    return answered;
}

test "harness files: grep and find skip .gitignore'd files; read and edit still open them" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    // No line here holds the word the calls grep for.
    try fixture.put(".gitignore", "*.log\n/build/\nsecret?.txt\ndocs/**/gen.md\n");
    try fixture.put(".git/info/exclude", "local.txt\n");
    try fixture.put("src/.gitignore", "!keep.log\ntmp/\n");
    const files = [_]struct { path: []const u8, kept: bool }{
        .{ .path = "a.log", .kept = false },
        .{ .path = "keep.log", .kept = false },
        .{ .path = "src/keep.log", .kept = true },
        .{ .path = "src/x.log", .kept = false },
        .{ .path = "build/out.txt", .kept = false },
        .{ .path = "src/build/out.txt", .kept = true },
        .{ .path = "secret1.txt", .kept = false },
        .{ .path = "secret10.txt", .kept = true },
        .{ .path = "docs/gen.md", .kept = false },
        .{ .path = "docs/a/b/gen.md", .kept = false },
        .{ .path = "docs/a/gen.txt", .kept = true },
        .{ .path = "local.txt", .kept = false },
        .{ .path = "src/local.txt", .kept = false },
        .{ .path = "src/tmp/t.txt", .kept = false },
        .{ .path = "src/main.zig", .kept = true },
    };
    for (files) |file| try fixture.put(file.path, "word\n");
    const calls = [_]ParityCall{
        .{ .find = false, .args = "{\"pattern\":\"word\",\"expand\":\"none\"}" },
        .{ .find = false, .args = "{\"pattern\":\"word\",\"path\":\"src\",\"expand\":\"none\"}" },
        .{
            .find = false,
            .args = "{\"pattern\":\"word\",\"path\":\"src/build\",\"expand\":\"none\"}",
        },
        .{ .find = false, .args = "{\"pattern\":\"word\",\"path\":\"docs\",\"expand\":\"none\"}" },
        .{ .find = true, .args = "{\"pattern\":\"*\"}" },
        .{ .find = true, .args = "{\"pattern\":\"*\",\"path\":\"src\"}" },
    };
    var walk_texts: [calls.len][]const u8 = undefined;
    for (calls, &walk_texts) |call, *walk_text| {
        const result = if (call.find) try fixture.search(
            find,
            call.args,
            false,
        ) else try fixture.search(grep, call.args, false);
        walk_text.* = result.text;
    }
    try testing.expectEqualStrings("docs/a/gen.txt:1:word\nsecret10.txt:1:word\nsrc/build/out" ++
        ".txt:1:word\nsrc/keep.log:1:word\nsrc/main.zig:1:word\n", walk_texts[0]);
    try testing.expectEqualStrings(
        "src/build/out.txt:1:word\nsrc/keep.log:1:word\nsrc/main.zig:1:word\n",
        walk_texts[1],
    );
    const grep_lines = try std.mem.concat(
        fixture.arena_state.allocator(),
        u8,
        &.{ "\n", walk_texts[0] },
    );
    for (files) |file| {
        const line = try std.mem.concat(
            fixture.arena_state.allocator(),
            u8,
            &.{ "\n", file.path, ":1:word\n" },
        );
        const listed = std.mem.find(u8, grep_lines, line) != null;
        testing.expectEqual(file.kept, listed) catch |err| {
            std.debug.print("{s}\n", .{file.path});
            return err;
        };
    }
    // Only search skips them: a path still reads and edits.
    const read_ignored = try fixture.call(read, "{\"path\":\"a.log\"}", false);
    try testing.expect(!read_ignored.failed);
    try testing.expect(std.mem.endsWith(u8, read_ignored.text, "  1\tword\n"));
    const edit_ignored = try fixture.call(
        edit,
        "{\"path\":\"src/tmp/t.txt\",\"old\":\"word\",\"new\":\"done\"}",
        false,
    );
    try testing.expect(!edit_ignored.failed);
    try testing.expectEqualStrings("done\n", try fixture.tmp.dir.readFileAlloc(
        testing.io,
        "src/tmp/t.txt",
        fixture.arena_state.allocator(),
        .limited(64),
    ));
    // Neither rg nor fff here: the walk's answers above are all this test checks.
    if (try expect_backends_agree(&fixture, &calls, &walk_texts) == 0) return error.SkipZigTest;
}

test "harness files: a .rgignore or .ignore rule decides before .gitignore on every backend" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    // No line here holds the word the calls grep for.
    // A repository: rg and the walk read a .gitignore only inside one.
    try fixture.tmp.dir.createDirPath(testing.io, ".git");
    try fixture.put(".gitignore", "*.log\n");
    try fixture.put(".ignore", "!keep.log\nhidden/\ndrop.txt\n");
    try fixture.put("src/.ignore", "keep.log\n");
    try fixture.put("src/.rgignore", "!drop.txt\n");
    const files = [_]struct { path: []const u8, kept: bool }{
        .{ .path = "a.log", .kept = false },
        .{ .path = "keep.log", .kept = true },
        .{ .path = "drop.txt", .kept = false },
        .{ .path = "hidden/x.txt", .kept = false },
        .{ .path = "src/keep.log", .kept = false },
        .{ .path = "src/drop.txt", .kept = true },
        .{ .path = "src/main.zig", .kept = true },
    };
    for (files) |file| try fixture.put(file.path, "word\n");
    const calls = [_]ParityCall{
        .{ .find = false, .args = "{\"pattern\":\"word\",\"expand\":\"none\"}" },
        .{ .find = false, .args = "{\"pattern\":\"word\",\"path\":\"src\",\"expand\":\"none\"}" },
        .{ .find = true, .args = "{\"pattern\":\"*\"}" },
        .{ .find = true, .args = "{\"pattern\":\"*\",\"path\":\"src\"}" },
    };
    var walk_texts: [calls.len][]const u8 = undefined;
    for (calls, &walk_texts) |call, *walk_text| {
        const result = if (call.find) try fixture.search(
            find,
            call.args,
            false,
        ) else try fixture.search(grep, call.args, false);
        walk_text.* = result.text;
    }
    try testing.expectEqualStrings(
        "keep.log:1:word\nsrc/drop.txt:1:word\nsrc/main.zig:1:word\n",
        walk_texts[0],
    );
    try testing.expectEqualStrings("src/drop.txt:1:word\nsrc/main.zig:1:word\n", walk_texts[1]);
    for (files) |file| {
        const line = try std.mem.concat(
            fixture.arena_state.allocator(),
            u8,
            &.{ "\n", file.path, ":1:word\n" },
        );
        const listed = std.mem.find(u8, try std.mem.concat(
            fixture.arena_state.allocator(),
            u8,
            &.{ "\n", walk_texts[0] },
        ), line) != null;
        testing.expectEqual(file.kept, listed) catch |err| {
            std.debug.print("{s}\n", .{file.path});
            return err;
        };
    }
    // Neither rg nor fff here: the walk's answers above are all this test checks.
    if (try expect_backends_agree(&fixture, &calls, &walk_texts) == 0) return error.SkipZigTest;
}

test "harness files: outside a git repository a .gitignore hides nothing on every backend" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    // The test folder must be outside every repository: a checkout holds it in one.
    const arena = fixture.arena_state.allocator();
    if (try Ignore.in_repository(arena, testing.io, fixture.context.root)) {
        std.debug.print("skip: the test folder is inside a git repository\n", .{});
        return error.SkipZigTest;
    }
    try fixture.put(".gitignore", "*.log\n");
    try fixture.put(".ignore", "!keep.log\nhidden/\ndrop.txt\n");
    try fixture.put("src/.ignore", "keep.log\n");
    try fixture.put("src/.rgignore", "!drop.txt\n");
    for ([_][]const u8{
        "a.log",        "keep.log",     "drop.txt",     "hidden/x.txt",
        "src/keep.log", "src/drop.txt", "src/main.zig",
    }) |path| try fixture.put(path, "word\n");
    const calls = [_]ParityCall{
        .{ .find = false, .args = "{\"pattern\":\"word\",\"expand\":\"none\"}" },
        .{ .find = true, .args = "{\"pattern\":\"*.log\"}" },
    };
    var walk_texts: [calls.len][]const u8 = undefined;
    for (calls, &walk_texts) |call, *walk_text| {
        const result = if (call.find) try fixture.search(
            find,
            call.args,
            false,
        ) else try fixture.search(grep, call.args, false);
        walk_text.* = result.text;
    }
    // The .gitignore's `*.log` does not apply: a.log is listed; the .ignore rules still do.
    try testing.expectEqualStrings(
        "a.log:1:word\nkeep.log:1:word\nsrc/drop.txt:1:word\nsrc/main.zig:1:word\n",
        walk_texts[0],
    );
    // skip: neither rg nor fff backend is available.
    if (try expect_backends_agree(&fixture, &calls, &walk_texts) == 0) return error.SkipZigTest;
}

test "harness files: file finder skips ignore-excluded files in walk and fff" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const root = fixture.context.root;
    try fixture.put(".git/info/exclude", "local.txt\n");
    try fixture.put(".gitignore", "*.log.txt\n");
    try fixture.put("main.txt", "word\n");
    try fixture.put("local.txt", "word\n");
    try fixture.put("run.log.txt", "word\n");
    const walked = try ranked_files(
        arena,
        testing.io,
        .{ .stop = Stop.after_ms(testing.io, null, 20_000) },
        root,
        "txt",
        10,
    );
    try testing.expectEqual(Searcher.Backend.builtin, walked.backend);
    try testing.expectEqual(1, walked.paths.len);
    try testing.expectEqualStrings("main.txt", walked.paths[0]);
    // fff's ranked list gets the same rules; the fff part runs only with YMIR_FFF_LIB.
    const library = testing.environ.getAlloc(arena, "YMIR_FFF_LIB") catch |err| switch (err) {
        // skip: missing YMIR_FFF_LIB shared library.
        error.EnvironmentVariableMissing => return error.SkipZigTest,
        else => return err,
    };
    var searcher: Searcher = .init(testing.allocator, testing.io, root);
    defer searcher.deinit();
    try searcher.configure(.{ .order = .fff, .rg = "", .fff = .{ .override = library } });
    const search: Search = .{ .searcher = &searcher, .stop = Stop.after_ms(
        testing.io,
        null,
        20_000,
    ) };
    // The library answers.
    try testing.expect((try searcher.ranked(arena, "txt", 10, search.stop)) != null);
    const ranked = try ranked_files(arena, testing.io, search, root, "txt", 10);
    try testing.expectEqual(1, ranked.paths.len);
    try testing.expectEqualStrings("main.txt", ranked.paths[0]);
}

test "harness files: the file finder leaves out a link outside and a file under a linked folder" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const root = fixture.context.root;
    try fixture.put("main.txt", "word\n");
    var other = testing.tmpDir(.{});
    defer other.cleanup();
    try other.dir.writeFile(testing.io, .{ .sub_path = "secret.txt", .data = "word\n" });
    const outside = try other.dir.realPathFileAlloc(testing.io, ".", arena);
    try fixture.tmp.dir.symLink(
        testing.io,
        try std.fs.path.join(arena, &.{ outside, "secret.txt" }),
        "link.txt",
        .{},
    );
    try fixture.tmp.dir.symLink(testing.io, outside, "linked", .{ .is_directory = true });
    const ranked = try ranked_files(
        arena,
        testing.io,
        .{ .stop = Stop.after_ms(testing.io, null, 20_000) },
        root,
        "txt",
        10,
    );
    try testing.expectEqual(1, ranked.paths.len);
    try testing.expectEqualStrings("main.txt", ranked.paths[0]);
}

// no reference test: git grep -n 'config\|zshrc\|hidden' a0301b53d -- src/fff/ finds no dotfile
// finder test (in a0301b53d, fff and git ls-files include dotfiles and dot-folders by default).
test "harness files: file finder lists dotfiles, excludes .git, .ymir/local, .env" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const root = fixture.context.root;
    try fixture.put(".git/config", "[core]\n");
    try fixture.put(".gitignore", "nushell/*.txt\n");
    try fixture.put("README.md", "# configs\n");
    try fixture.put("ghostty/.config/ghostty/config", "font-size = 14\n");
    try fixture.put("hypr/.config/hypr/hyprland.conf", "monitor = ,\n");
    try fixture.put("zsh/.zshrc", "export PATH=$PATH\n");
    try fixture.put("nushell/ignored.txt", "skip\n");
    try fixture.put(".ymir/local/project.db", "db\n");
    try fixture.put(".ymir/settings.json", "{}\n");
    try fixture.put(".env", "SECRET=1\n");
    try fixture.put(".env.example", "SECRET=\n");
    try fixture.put("node_modules/pkg/index.js", "module.exports = 1;\n");

    const expect_paths = struct {
        fn check(paths: []const []const u8) !void {
            var has_readme = false;
            var has_ghostty = false;
            var has_hypr = false;
            var has_zshrc = false;
            var has_gitignore = false;
            var has_ymir_settings = false;
            var has_env_example = false;
            for (paths) |p| {
                if (std.mem.eql(u8, p, "README.md")) has_readme = true;
                if (std.mem.eql(u8, p, "ghostty/.config/ghostty/config")) has_ghostty = true;
                if (std.mem.eql(u8, p, "hypr/.config/hypr/hyprland.conf")) has_hypr = true;
                if (std.mem.eql(u8, p, "zsh/.zshrc")) has_zshrc = true;
                if (std.mem.eql(u8, p, ".gitignore")) has_gitignore = true;
                if (std.mem.eql(u8, p, ".ymir/settings.json")) has_ymir_settings = true;
                if (std.mem.eql(u8, p, ".env.example")) has_env_example = true;
                try testing.expect(!std.mem.startsWith(u8, p, ".git/"));
                try testing.expect(!std.mem.startsWith(u8, p, ".ymir/local/"));
                try testing.expect(!std.mem.eql(u8, p, ".env"));
                try testing.expect(!std.mem.eql(u8, p, "nushell/ignored.txt"));
                try testing.expect(!std.mem.startsWith(u8, p, "node_modules/"));
            }
            try testing.expect(has_readme);
            try testing.expect(has_ghostty);
            try testing.expect(has_hypr);
            try testing.expect(has_zshrc);
            try testing.expect(has_gitignore);
            try testing.expect(has_ymir_settings);
            try testing.expect(has_env_example);
        }
    }.check;

    // Builtin walk arm
    const walked = try ranked_files(
        arena,
        testing.io,
        .{ .stop = Stop.after_ms(testing.io, null, 20_000) },
        root,
        "",
        32,
    );
    try testing.expectEqual(Searcher.Backend.builtin, walked.backend);
    try expect_paths(walked.paths);

    // rg arm (when rg is on PATH)
    if (testing.environ.getAlloc(arena, "PATH")) |path_env| {
        var rg_searcher: Searcher = .init(testing.allocator, testing.io, root);
        defer rg_searcher.deinit();
        try rg_searcher.configure(.{ .order = .rg, .path_env = path_env });
        const rg_ranked = try ranked_files(
            arena,
            testing.io,
            .{ .searcher = &rg_searcher, .stop = Stop.after_ms(testing.io, null, 20_000) },
            root,
            "",
            32,
        );
        try expect_paths(rg_ranked.paths);
    } else |_| {}

    // fff arm (when YMIR_FFF_LIB is set)
    if (testing.environ.getAlloc(arena, "YMIR_FFF_LIB")) |library| {
        var fff_searcher: Searcher = .init(testing.allocator, testing.io, root);
        defer fff_searcher.deinit();
        try fff_searcher.configure(.{
            .order = .fff,
            .path_env = testing.environ.getAlloc(arena, "PATH") catch "",
            .fff = .{ .override = library },
        });
        const fff_ranked = try ranked_files(
            arena,
            testing.io,
            .{ .searcher = &fff_searcher, .stop = Stop.after_ms(testing.io, null, 20_000) },
            root,
            "",
            32,
        );
        try expect_paths(fff_ranked.paths);
    } else |_| {}
}

test "harness files: grep treats hashes in regex alternatives as text" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    try fixture.put("subagents.md", "## Integration\nIntegration\n## Branch\n## Other\n");
    var flag: std.atomic.Value(bool) = .init(false);
    const search: Search = .{ .stop = .{ .io = testing.io, .flag = &flag } };
    const result = try grep(
        arena,
        &fixture.context,
        Args.parse(arena, "{\"pattern\":\"## Integration|## Branch\",\"path\":\"subagents.md\"}"),
        true,
        search,
    );
    try testing.expect(!result.failed);
    const data = try std.json.parseFromSliceLeaky(std.json.Value, arena, result.details_json, .{});
    const items = data.object.get("items").?.array.items;
    try testing.expectEqual(2, items.len);
    try testing.expectEqualStrings("## Integration", items[0].object.get("text").?.string);
    try testing.expectEqualStrings("## Branch", items[1].object.get("text").?.string);
}

test "harness files: grep and find refuse a NUL in a text field and a limit out of 1 to 2^32-1" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    try fixture.put("src/lower.zig", "lower\n");
    const Case = struct { find: bool, field: []const u8, args: []const u8 };
    const nul_cases = [_]Case{
        .{ .find = false, .field = "pattern", .args =
        \\{"pattern":"lower\u0000missing"}
        },
        .{ .find = false, .field = "pattern", .args =
        \\{"pattern":"lower\u0000missing","literal":true}
        },
        .{ .find = false, .field = "path", .args =
        \\{"pattern":"lower","path":".\u0000missing"}
        },
        .{ .find = false, .field = "glob", .args =
        \\{"pattern":"lower","glob":"*.zig\u0000missing"}
        },
        .{ .find = true, .field = "pattern", .args =
        \\{"pattern":"*.zig\u0000missing"}
        },
        .{ .find = true, .field = "path", .args =
        \\{"pattern":"*.zig","path":".\u0000missing"}
        },
    };
    for (nul_cases) |case| {
        const result = if (case.find)
            try fixture.search(find, case.args, false)
        else
            try fixture.search(grep, case.args, false);
        try testing.expect(result.failed);
        try testing.expectEqualStrings(
            try arena.print("{s} must not contain NUL bytes", .{case.field}),
            result.text,
        );
    }
    const bad = [_][]const u8{ "0", "-1", "4294967296", "9223372036854775807", "1.5", "1e100" } ++
        [_][]const u8{ "null", "\"2\"" };
    for ([_]bool{ false, true }) |is_find| {
        for (bad) |value| {
            const args = try arena.print("{{\"pattern\":\"lower\",\"limit\":{s}}}", .{value});
            const result = if (is_find)
                try fixture.search(find, args, false)
            else
                try fixture.search(grep, args, false);
            try testing.expect(result.failed);
            try testing.expectEqualStrings(
                "limit must be an integer from 1 to 4294967295",
                result.text,
            );
        }
        const top = "{\"pattern\":\"lower\",\"limit\":4294967295}";
        const result = if (is_find)
            try fixture.search(find, top, false)
        else
            try fixture.search(grep, top, false);
        try testing.expect(!result.failed);
    }
}

test "harness files: grep miss gives empty items; context outside u32 range fails" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    try fixture.put("src/a.zig", "fn main() void {}\n");
    var flag: std.atomic.Value(bool) = .init(false);
    const search: Search = .{ .stop = .{ .io = testing.io, .flag = &flag } };
    const none = try grep(
        arena,
        &fixture.context,
        Args.parse(arena, "{\"pattern\":\"absent_name\"}"),
        true,
        search,
    );
    try testing.expect(!none.failed);
    try testing.expectEqualStrings("{\"items\":[],\"truncated\":false}", none.details_json);
    const text_context = try grep(
        arena,
        &fixture.context,
        Args.parse(arena, "{\"pattern\":\"main\",\"context\":\"2\"}"),
        true,
        search,
    );
    try testing.expect(text_context.failed);
    try testing.expectEqualStrings(
        "context must be an integer from 0 to 4294967295",
        text_context.text,
    );
    const negative_context = try grep(
        arena,
        &fixture.context,
        Args.parse(arena, "{\"pattern\":\"main\",\"context\":-1}"),
        false,
        search,
    );
    try testing.expect(negative_context.failed);
    const number_context = try grep(
        arena,
        &fixture.context,
        Args.parse(arena, "{\"pattern\":\"main\",\"context\":2}"),
        false,
        search,
    );
    try testing.expect(!number_context.failed);
}

test "harness files: grep/find name missing root and nearest folder; find refuses file" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    // A checkout of its own: the miss hint looks for the same name in it, not in the live one.
    try fixture.tmp.dir.createDirPath(testing.io, ".git");
    try fixture.put("src/a.zig", "fn main() void {}\n");
    var flag: std.atomic.Value(bool) = .init(false);
    const search: Search = .{ .stop = .{ .io = testing.io, .flag = &flag } };
    const missing = try grep(
        arena,
        &fixture.context,
        Args.parse(arena, "{\"pattern\":\"main\",\"path\":\"src/b.zig\"}"),
        false,
        search,
    );
    try testing.expect(missing.failed);
    try testing.expectEqualStrings(
        "search path \"src/b.zig\": Not_Exist; verify the path " ++
            "before searching\nNearest folder that exists: src. Close names there: a.zig.",
        missing.text,
    );
    const no_folder = try find(
        arena,
        &fixture.context,
        Args.parse(arena, "{\"pattern\":\"*.zig\",\"path\":\"lib\"}"),
        false,
        search,
    );
    try testing.expect(no_folder.failed);
    try testing.expect(std.mem.startsWith(
        u8,
        no_folder.text,
        "search path \"lib\": Not_Exist; verify the path before searching\n",
    ));
    const file_root = try find(
        arena,
        &fixture.context,
        Args.parse(arena, "{\"pattern\":\"*.zig\",\"path\":\"src/a.zig\"}"),
        false,
        search,
    );
    try testing.expect(file_root.failed);
    try testing.expectEqualStrings("find path \"src/a.zig\" is not a directory; use its parent " ++
        "directory and a filename pattern", file_root.text);
}

test "harness files: grep rows carry role and enclosing def; find and ls group names" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("src/a.zig", "fn main() void {}\nconst x = main;\n");
    try fixture.put("src/b.txt", "main here\n");
    try fixture.put(".hidden/c.zig", "fn main() void {}\n");
    try fixture.put("README.md", "no match\n");
    const hits = try fixture.search(grep, "{\"pattern\":\"ma[i]n\\\\b\",\"glob\":\"*.zig\"}", true);
    try testing.expect(!hits.failed);
    try testing.expectEqualStrings(
        \\summary: 2 occurrences of ma[i]n\b in 1 file
        \\shown: all
        \\"src/a.zig"[2]{line,role,enclosing,text:raw}:
        \\  1,def,main,fn main() void {}
        \\  2,ref,x,const x = main;
        \\
    , hits.text);
    try testing.expectEqualStrings("{\"items\":[{\"path\":\"src/a.zig\",\"line\":1,\"col\":4," ++
        "\"text\":\"fn main() void {}\",\"symbol\":\"main\",\"kind\":\"definition\",\"last\":1}," ++
        "{\"path\":\"src/a.zig\",\"line\":2,\"col\":11,\"text\":\"const x = main;\"," ++
        "\"symbol\":\"x\",\"kind\":\"use\",\"last\":2}],\"truncated\":false}", hits.details_json);
    // The bench's control arm (YMIR_GREP_COL=1): the rows show the column again.
    fixture.context.grep_column = true;
    const columns = try fixture.search(
        grep,
        "{\"pattern\":\"ma[i]n\\\\b\",\"glob\":\"*.zig\"}",
        true,
    );
    fixture.context.grep_column = false;
    try testing.expectEqualStrings(
        \\summary: 2 occurrences of ma[i]n\b in 1 file
        \\shown: all
        \\"src/a.zig"[2]{line,col,role,enclosing,text:raw}:
        \\  1,4,def,main,fn main() void {}
        \\  2,11,ref,x,const x = main;
        \\
    , columns.text);
    const bad = try fixture.search(grep, "{\"pattern\":\"(a\"}", false);
    try testing.expect(bad.failed);
    const none = try fixture.search(grep, "{\"pattern\":\"qqq\"}", false);
    try testing.expectEqualStrings("No matches", none.text);
    const glob_empty = try fixture.search(
        grep,
        "{\"pattern\":\"main\",\"glob\":\"*.go\"}",
        true,
    );
    try testing.expectEqualStrings(
        "No matches. No file under . matches glob \"*.go\": widen the glob or drop it.",
        glob_empty.text,
    );
    try testing.expectEqualStrings("{\"items\":[],\"truncated\":false}", glob_empty.details_json);
    const needle_missing = try fixture.search(
        grep,
        "{\"pattern\":\"qqq\",\"glob\":\"*.zig\"}",
        false,
    );
    try testing.expectEqualStrings("No matches", needle_missing.text);
    const single_missing = try fixture.search(
        grep,
        "{\"pattern\":\"qqq\",\"path\":\"src/a.zig\",\"glob\":\"*.go\"}",
        false,
    );
    try testing.expectEqualStrings("No matches", single_missing.text);
    const literal = try fixture.search(grep, "{\"pattern\":\"a|b\",\"literal\":true}", false);
    try testing.expectEqualStrings("No matches. literal=true searched these characters as text " ++
        "(| ( * \\ are not regex here): drop literal for a regex.", literal.text);
    const plain = try fixture.search(
        grep,
        "{\"pattern\":\"main\",\"path\":\"src\",\"expand\":\"none\"}",
        false,
    );
    try testing.expectEqualStrings(
        "src/a.zig:1:fn main() void {}\nsrc/a.zig:2:const x = main;\nsrc/b.txt:1:main here\n",
        plain.text,
    );
    const one = try fixture.search(
        grep,
        "{\"pattern\":\"main\",\"path\":\"src/b.txt\",\"expand\":false}",
        false,
    );
    try testing.expectEqualStrings("1:main here\n", one.text);
    try fixture.put("src/c.txt", "a1\nb\nc\nd\na2\n");
    const around = try fixture.search(
        grep,
        "{\"pattern\":\"a\\\\d\",\"path\":\"src\",\"context\":1}",
        false,
    );
    try testing.expectEqualStrings(
        "src/c.txt:1:a1\nsrc/c.txt-2-b\n--\nsrc/c.txt-4-d\nsrc/c.txt:5:a2\n",
        around.text,
    );
    const cut = try fixture.search(
        grep,
        "{\"pattern\":\"a\\\\d\",\"path\":\"src\",\"context\":1,\"limit\":2}",
        true,
    );
    try testing.expectEqualStrings("[cut: 2 of 4 lines shown; the last line says " ++
        "more]\nsrc/c.txt:1:a1\nsrc/c.txt-2-b\n[2 more lines: 2 of 4 lines shown (2 matching " ++
        "lines in 1 files); narrow the pattern or the path, or raise limit]\n", cut.text);
    try testing.expect(std.mem.endsWith(u8, cut.details_json, "\"truncated\":true}"));
    const found = try fixture.search(find, "{\"pattern\":\"*.zig\",\"limit\":5}", true);
    try testing.expectEqualStrings("summary: 1 file in 1 folder\n\"src/\"[1]: a.zig\n", found.text);
    const listed = try fixture.call(ls, "{}", false);
    try testing.expectEqualStrings("dirs[2]: .hidden,src\nfiles[1]: README.md\n", listed.text);
}

test "harness files: an empty find names the hidden and ignored folders it skipped" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put(".gitignore", "local/\n");
    try fixture.put(".git/HEAD", "ref: refs/heads/main\n");
    try fixture.put(".state/x.db", "x");
    try fixture.put("local/s/session.db", "x");
    try fixture.put("src/a.zig", "const a = 1;\n");
    try fixture.put("src/.cache/y.db", "y");
    try fixture.put("lib/b.zig", "const b = 1;\n");
    const cases = [_]struct { args: []const u8, text: []const u8 }{
        .{
            .args = "{\"pattern\":\"*.db\"}",
            .text = "No files. find skips hidden and ignored folders; here it skipped .state/, " ++
                "local/, src/.cache/. List one with grep{path=\".state\"} or read a direct " ++
                "path.",
        },
        .{
            .args = "{\"pattern\":\"*.db\",\"path\":\"src\"}",
            .text = "No files. find skips hidden and ignored folders; here it skipped " ++
                "src/.cache/. List one with grep{path=\"src/.cache\"} or read a direct path.",
        },
        .{ .args = "{\"pattern\":\"*.none\",\"path\":\"lib\"}", .text = "No files" },
    };
    for (cases) |case| {
        const result = try fixture.search(find, case.args, false);
        try testing.expectEqualStrings(case.text, result.text);
        try testing.expect(!result.failed);
    }
}

test "harness files: grep rows and find paths sort by part, before the limit cuts them" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    for ([_][]const u8{ "z.txt", "a-b.txt", "a/c/d.txt", "a/b.txt" }) |path|
        try fixture.put(path, "word\n");
    const cases = [_]struct { find: bool, args: []const u8, text: []const u8 }{
        .{
            .find = false,
            .args = "{\"pattern\":\"word\",\"expand\":\"none\"}",
            .text = "a/b.txt:1:word\na/c/d.txt:1:word\na-b.txt:1:word\nz.txt:1:word\n",
        },
        .{
            .find = false,
            .args = "{\"pattern\":\"word\",\"expand\":\"none\",\"limit\":2}",
            .text = "[cut: 2 of 4 lines shown; the last line says more]\na/b.txt:1:word\n" ++
                "a/c/d.txt:1:word\n[2 more lines: 2 of 4 lines shown (4 matching lines in 4 " ++
                "files); narrow the pattern or the path, or raise limit]\n",
        },
        .{
            .find = true,
            .args = "{\"pattern\":\"*.txt\"}",
            .text = "summary: 4 files in 3 folders\n\"a/\"[1]: b.txt\n\"a/c/\"[1]: d.txt\n" ++
                "\"./\"[2]: a-b.txt,z.txt\n",
        },
        .{
            .find = true,
            .args = "{\"pattern\":\"*.txt\",\"limit\":3}",
            .text = "summary: 4 files in 3 folders\nshown: 3 of 4 files (limit=4 shows all)\n" ++
                "\"a/\"[1]: b.txt\n\"a/c/\"[1]: d.txt\n\"./\"[1]: a-b.txt\n",
        },
    };
    for (cases) |case| {
        const result = if (case.find)
            try fixture.search(find, case.args, false)
        else
            try fixture.search(grep, case.args, false);
        testing.expectEqualStrings(case.text, result.text) catch |err| {
            std.debug.print("args {s}\n", .{case.args});
            return err;
        };
    }
}

/// Puts `count` files in `folder` and expects the exact find text for them: all of them, or the
/// first `limit` with the shown line. The walk answers first, then rg and fff when they are here.
fn expect_find_lists(fixture: *Fixture, folder: []const u8, count: u32, limit: ?u32) !void {
    const arena = fixture.arena_state.allocator();
    for (0..count) |i| try fixture.put(try arena.print("{s}/f{d:0>4}.txt", .{ folder, i }), "");
    const shown = if (limit) |cut| @min(cut, count) else count;
    var expected: Io.Writer.Allocating = .init(arena);
    const w = &expected.writer;
    try w.print("summary: {d} files in 1 folder\n", .{count});
    if (shown < count)
        try w.print("shown: {d} of {d} files (limit={d} shows all)\n", .{ shown, count, count });
    try w.print("\"{s}/\"[{d}]: ", .{ folder, shown });
    for (0..shown) |i| try w.print("{s}f{d:0>4}.txt", .{ if (i == 0) "" else ",", i });
    try w.writeByte('\n');
    const args = if (limit) |cut| try arena.print(
        "{{\"pattern\":\"*.txt\",\"path\":\"{s}\",\"limit\":{d}}}",
        .{ folder, cut },
    ) else try arena.print("{{\"pattern\":\"*.txt\",\"path\":\"{s}\"}}", .{folder});
    const walked = try fixture.search(find, args, false);
    try testing.expectEqualStrings(expected.written(), walked.text);
    const calls = [_]ParityCall{.{ .find = true, .args = args }};
    _ = try expect_backends_agree(fixture, &calls, &.{walked.text});
}

test "harness files: find lists 150 files whole on every backend" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try expect_find_lists(&fixture, "n150", 150, null);
}

test "harness files: find lists 201 files whole on every backend" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try expect_find_lists(&fixture, "n201", 201, null);
}

test "harness files: find lists 500 files whole on every backend" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try expect_find_lists(&fixture, "n500", 500, null);
}

test "harness files: find cuts 500 files at an explicit limit of 300 on every backend" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try expect_find_lists(&fixture, "n500", 500, 300);
}
test "harness files: find lists 5001 files at an explicit limit of 5001 on every backend" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try expect_find_lists(&fixture, "n5001", 5001, 5001);
}

test "harness files: a grep on a path that moved names the same name elsewhere in the checkout" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    try fixture.put(".git/HEAD", "ref: refs/heads/main\n");
    try fixture.put("src/gui/projects/app_projects.zig", "const a = 1;\n");
    try fixture.put("src/git/vcs/a.zig", "const b = 1;\n");
    try fixture.put("build/vcs/x", "\n");
    const root = fixture.context.root;
    const moved = try fixture.search(
        grep,
        "{\"pattern\":\"a\",\"path\":\"src/gui/app_projects.zig\"}",
        false,
    );
    try testing.expect(moved.failed);
    try testing.expectStringEndsWith(moved.text, try arena.print(
        "\nNearest folder that exists: src/gui. Close names there: projects/. Same name " ++
            "elsewhere: {s}/src/gui/projects/app_projects.zig.",
        .{root},
    ));
    const folder = try fixture.search(grep, "{\"pattern\":\"a\",\"path\":\"src/vcs\"}", false);
    try testing.expect(folder.failed);
    try testing.expectStringEndsWith(folder.text, try arena.print(
        "\nNearest folder that exists: src. It has: git/, gui/. Same name elsewhere: " ++
            "{s}/src/git/vcs/.",
        .{root},
    ));
}

test "read: the binary check reads the first 8000 bytes of a file" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var late: [8005]u8 = @splat('x');
    late[8000] = 0;
    @memcpy(late[8001..], "tail");
    try fixture.put("r/n8000", &late);
    var early: [8004]u8 = @splat('x');
    early[7999] = 0;
    @memcpy(early[8000..], "tail");
    try fixture.put("r/n7999", &early);
    const page = try fixture.call(read, "{\"path\":\"r/n8000\",\"offset\":1,\"limit\":1}", false);
    try testing.expect(!page.failed);
    try testing.expect(std.mem.find(u8, page.text, "\n[1 long lines cut at 2000 bytes; " ++
        "codemode read{path=..., whole=true} gives the exact bytes]") != null);
    const binary = try fixture.call(read, "{\"path\":\"r/n7999\",\"offset\":1,\"limit\":1}", false);
    try testing.expect(binary.failed);
    try testing.expectEqualStrings("r/n7999 is a binary file (8004 bytes)", binary.text);
}

test "read: a limit below 1 shows no line, a limit over the default shows more" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    // Bounded read table fixtures with one or more lines and their expected counts.
    const Case = struct { data: []const u8, total: u32 };
    const cases = [_]Case{
        .{ .data = "\n", .total = 1 },
        .{ .data = "\r", .total = 1 },
        .{ .data = "\r\n", .total = 1 },
        .{ .data = "a\r\nb\n\nend\r", .total = 4 },
        .{ .data = "a\n", .total = 1 },
        .{ .data = "a", .total = 1 },
    };
    const pages = [_][]const u8{
        "\"offset\":-1,\"limit\":-1", "\"offset\":-1,\"limit\":0",  "\"offset\":1,\"limit\":-1",
        "\"offset\":1,\"limit\":0",   "\"offset\":1,\"limit\":0.5", "\"offset\":1,\"limit\":-0.5",
    };
    const arena = fixture.arena_state.allocator();
    for (cases) |case| {
        try fixture.put("a", case.data);
        for (pages) |page| {
            const args = try arena.print("{{\"path\":\"a\",{s}}}", .{page});
            const got = try fixture.call(read, args, false);
            try testing.expect(!got.failed);
            const want = try arena.print("path: a\nlines: none of {d}\n", .{case.total});
            try testing.expectEqualStrings(want, got.text);
        }
    }
    try fixture.put("a", "a\r\nb\n\nend\r");
    const second = try fixture.call(read, "{\"path\":\"a\",\"offset\":2.5,\"limit\":-3}", false);
    try testing.expectEqualStrings("path: a\nlines: none of 4\n", second.text);
    // Past the end a limit below 1 still gives the last line.
    const past = try fixture.call(read, "{\"path\":\"a\",\"offset\":50000,\"limit\":0}", false);
    try testing.expectEqualStrings("[offset 50000 clamped: the file has 4 lines; its last lines " ++
        "follow]\npath: a\nlines: 4-4 of 4\ntext[1\t]{line\ttext:raw}:\n  4\tend\n", past.text);
    var many: [80000]u8 = undefined;
    for (0..40000) |i| @memcpy(many[i * 2 ..][0..2], "x\n");
    try fixture.put("a", &many);
    const long = try fixture.call(read, "{\"path\":\"a\",\"offset\":1,\"limit\":5000}", false);
    try testing.expect(std.mem.startsWith(u8, long.text, "path: a\nlines: 1-5000 of 40000\n"));
}
test "harness files: a search root or a folder read that does not open fails as the stat" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("d000/x.odin", "package p\nTarget :: 1\n");
    try fixture.put("f000.odin", "package p\nTarget :: 1\n");
    const closed = [_][]const u8{ "d000", "f000.odin" };
    for (closed) |path| try fixture.tmp.dir.setFilePermissions(testing.io, path, .fromMode(0), .{});
    defer for (closed) |path| {
        fixture.tmp.dir.setFilePermissions(testing.io, path, .fromMode(0o755), .{}) catch |err| {
            std.debug.print("restore chmod {s}: {t}\n", .{ path, err });
        };
    };
    // A user who reads every file (root) opens them.
    if (fixture.tmp.dir.openFile(testing.io, "f000.odin", .{})) |file| {
        file.close(testing.io);
        // skip: privileged process ignores chmod 0o000 permissions.
        return error.SkipZigTest;
    } else |_| {}
    const Case = struct { tool: enum { grep, find }, args: []const u8, want: []const u8 };
    const cases = [_]Case{
        .{ .tool = .grep, .args = "{\"path\":\"d000\",\"pattern\":\"Target\"}", .want = "d000" },
        .{ .tool = .find, .args = "{\"path\":\"d000\",\"pattern\":\"*.odin\"}", .want = "d000" },
        .{
            .tool = .grep,
            .args = "{\"path\":\"f000.odin\",\"pattern\":\"Target\"}",
            .want = "f000.odin",
        },
        .{
            .tool = .find,
            .args = "{\"path\":\"f000.odin\",\"pattern\":\"*.odin\"}",
            .want = "f000.odin",
        },
    };
    for (cases) |case| {
        const got = switch (case.tool) {
            .grep => try fixture.search(grep, case.args, false),
            .find => try fixture.search(find, case.args, false),
        };
        try testing.expect(got.failed);
        const want = try fixture.arena_state.allocator().print(
            "search path \"{s}\": Permission_Denied; verify the path before searching",
            .{case.want},
        );
        try testing.expectEqualStrings(want, got.text);
    }
    const symbol = try fixture.call(read, "{\"path\":\"d000\",\"symbol\":\"Target\"}", false);
    try testing.expect(symbol.failed);
    try testing.expectEqualStrings("cannot read d000: Permission_Denied", symbol.text);
}

// reference: src/harness/harness_test.odin:415
test "harness reference: search tools" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("src/a.odin", "foo :: 1\nbar :: foo\n");
    try fixture.put(".git/x.odin", "foo\n");
    const walked = try fixture.search(
        grep,
        "{\"pattern\":\"fo+\",\"limit\":200,\"expand\":\"none\"}",
        false,
    );
    try testing.expect(!walked.failed);
    try testing.expect(std.mem.find(u8, walked.text, "src/a.odin:1:foo :: 1") != null);
    try testing.expect(std.mem.find(u8, walked.text, "src/a.odin:2:bar :: foo") != null);
    try testing.expect(std.mem.find(u8, walked.text, ".git") == null);
    const missing = try fixture.search(grep, "{\"pattern\":\"nothing-here\",\"limit\":200}", false);
    try testing.expect(!missing.failed);
    try testing.expectEqualStrings("No matches", missing.text);
    const paths_result = try fixture.search(find, "{\"pattern\":\"*.odin\",\"limit\":1000}", false);
    try testing.expectEqualStrings(
        "summary: 1 file in 1 folder\n\"src/\"[1]: a.odin\n",
        paths_result.text,
    );

    const arena = fixture.arena_state.allocator();
    var searcher: Searcher = .init(testing.allocator, testing.io, fixture.context.root);
    defer searcher.deinit();
    const path_env = try testing.environ.getAlloc(arena, "PATH");
    const library = testing.environ.getAlloc(arena, "YMIR_FFF_LIB") catch |err| switch (err) {
        error.EnvironmentVariableMissing => "",
        else => |rest| return rest,
    };
    try searcher.configure(.{
        .order = .builtin,
        .rg = "rg",
        .path_env = path_env,
        .fff = .{ .override = library },
    });
    try testing.expectEqual(Searcher.Backend.builtin, searcher.order.load(.acquire).backends()[0]);
    const search: Search = .{ .searcher = &searcher, .stop = .{ .io = testing.io } };
    const bar_args = Args.parse(arena, "{\"pattern\":\"bar\"}");
    const bar = try grep(arena, &fixture.context, bar_args, false, search);
    errdefer std.debug.print("bar: {s}\n", .{bar.text});
    try testing.expectEqualStrings(
        "bar · src/a.odin:2-2 · 1 line\n     2\tbar :: foo\n",
        bar.text,
    );
    const bar_table = try grep(arena, &fixture.context, bar_args, true, search);
    errdefer std.debug.print("bar_table: {s}\n", .{bar_table.text});
    try testing.expect(std.mem.find(u8, bar_table.text, "\"src/a.odin\"[1]{") != null);
    try testing.expect(std.mem.find(u8, bar_table.text, "\n  2,") != null);
    try testing.expect(std.mem.find(u8, bar_table.text, "\n  2,1,") == null);
    try testing.expect(std.mem.find(u8, bar_table.text, ",bar :: foo\n") != null);
    const absolute = try arena.print(
        "{{\"pattern\":\"foo\",\"path\":\"{s}/src/a.odin\",\"expand\":\"none\"}}",
        .{fixture.context.root},
    );
    for ([_]Searcher.Order{ .rg, .builtin, .fff }) |order| {
        searcher.order.store(order, .release);
        for ([_][]const u8{
            "{\"pattern\":\"foo\",\"path\":\"src/a.odin\",\"expand\":\"none\"}", absolute,
        }) |args| {
            const parsed = Args.parse(arena, args);
            const result = try grep(arena, &fixture.context, parsed, false, search);
            errdefer std.debug.print("{t} {s}: {s}\n", .{ order, args, result.text });
            try testing.expect(std.mem.endsWith(u8, result.text, "1:foo :: 1\n2:bar :: foo\n"));
            try testing.expect(std.mem.find(u8, result.text, "a.odin:") == null);
        }
    }
}

// reference: src/harness/harness_test.odin:459
test "harness reference: indexed search" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const root = fixture.context.root;
    const git = try @import("safe_root").run_git(arena, testing.io, .{
        .args = &.{ "init", "-q" },
        .cwd = .{ .path = root },
    });
    try testing.expectEqual(0, git.term.exited);
    try fixture.put("src/a.odin", "foo :: 1\nbar :: foo\n");
    try fixture.put("top.txt", "foo here\n");
    var searcher: Searcher = .init(testing.allocator, testing.io, root);
    defer searcher.deinit();
    const library = testing.environ.getAlloc(arena, "YMIR_FFF_LIB") catch |err| switch (err) {
        // skip: missing YMIR_FFF_LIB shared library.
        error.EnvironmentVariableMissing => return error.SkipZigTest,
        else => |rest| return rest,
    };
    const path_env = try testing.environ.getAlloc(arena, "PATH");
    try searcher.configure(.{
        .order = .fff,
        .rg = "rg",
        .path_env = path_env,
        .fff = .{ .override = library },
    });
    const scope = try std.fs.path.join(arena, &.{ root, "src" });
    const stop = Stop.after_ms(testing.io, null, 20_000);
    const search: Search = .{ .searcher = &searcher, .stop = stop };
    const literal_args = try arena.print(
        "{{\"pattern\":\"foo\",\"path\":\"{s}\",\"limit\":200,\"expand\":\"none\"}}",
        .{scope},
    );
    const parsed = Args.parse(arena, literal_args);
    const fff_grep = try grep(arena, &fixture.context, parsed, false, search);
    errdefer std.debug.print("indexed grep: {s}\n{s}\n", .{ fff_grep.text, fff_grep.details_json });
    try testing.expect(std.mem.find(u8, fff_grep.details_json, "\"search\":\"fff\"") != null);
    try testing.expect(std.mem.find(u8, fff_grep.text, "src/a.odin:1:foo :: 1") != null);
    try testing.expect(std.mem.find(u8, fff_grep.text, "src/a.odin:2:bar :: foo") != null);
    try testing.expect(std.mem.find(u8, fff_grep.text, "top.txt") == null);

    const regex: Searcher.Query = .{ .grep = .{
        .pattern = "ba.",
        .literal = false,
        .ignore_case = false,
    } };
    try testing.expect(try searcher.by_fff(arena, root, regex, 200, stop) == null);
    searcher.order.store(.rg, .release);
    for ([_][]const u8{ root, scope }) |folder| {
        const args = try arena.print(
            "{{\"pattern\":\"ba.\",\"path\":\"{s}\",\"limit\":200,\"expand\":\"none\"}}",
            .{folder},
        );
        const result = try grep(arena, &fixture.context, Args.parse(arena, args), false, search);
        try testing.expect(!result.failed);
        try testing.expect(std.mem.startsWith(u8, result.text, "src/a.odin:2:"));
    }
    searcher.order.store(.fff, .release);
    const find_args = Args.parse(arena, "{\"pattern\":\"*.odin\",\"limit\":1000}");
    const listing = try find(arena, &fixture.context, find_args, false, search);
    try testing.expect(std.mem.find(u8, listing.details_json, "\"search\":\"fff\"") == null);
}

test "harness files: ranked_files handles ../ path queries folders-first without hidden entries" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.createDirPath(io, "launch");
    try tmp.dir.createDirPath(io, "files/notes");
    try tmp.dir.createDirPath(io, "files/deep/nested");
    try tmp.dir.createDirPath(io, "files/.hidden");
    try tmp.dir.writeFile(io, .{ .sub_path = "files/report-2026.pdf", .data = "r\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "files/deep/nested/target.txt", .data = "t\n" });
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const launch = try tmp.dir.realPathFileAlloc(io, "launch", arena);
    const search: Search = .{ .stop = .{ .io = io } };
    const listed = try ranked_files(arena, io, search, launch, "../files/", 20);
    try testing.expectEqual(@as(usize, 3), listed.paths.len);
    try testing.expectEqualStrings("../files/deep/", listed.paths[0]);
    try testing.expectEqualStrings("../files/notes/", listed.paths[1]);
    try testing.expectEqualStrings("../files/report-2026.pdf", listed.paths[2]);
    const deep = try ranked_files(arena, io, search, launch, "../files/tgt", 20);
    try testing.expectEqual(@as(usize, 1), deep.paths.len);
    try testing.expectEqualStrings("../files/deep/nested/target.txt", deep.paths[0]);
}

test "bound write: leaf symlink to denied file is refused and target stays unchanged" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const Policy = @import("../policy/layers.zig").Policy;
    const Clock = @import("../clock.zig");
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "work");
    try tmp.dir.createDirPath(io, "denied");
    try tmp.dir.writeFile(io, .{ .sub_path = "denied/secret.txt", .data = "keep\n" });
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const work_root = try std.fs.path.join(arena, &.{ base, "work" });
    const secret = try std.fs.path.join(arena, &.{ base, "denied/secret.txt" });
    try tmp.dir.symLink(io, secret, "work/link.txt", .{});

    var policy = try Policy.load(testing.allocator, &.{}, .{ .workspace = work_root });
    policy.role = .subagent;
    var fake_clock: Clock.FakeClock = .{};
    var gate = PolicyGate.init(testing.allocator, io, policy, .subagent, fake_clock.clock());
    defer gate.deinit();

    // 1. Existing leaf symlink to denied file is refused by policy gate (no handle returned).
    var denied_w = gate.agent_gate().check_bound(arena, .{
        .id = "l1",
        .name = "write",
        .args = "{\"path\":\"link.txt\",\"content\":\"pwned\\n\"}",
    });
    defer denied_w.deinit(io);
    try testing.expect(denied_w.result == .deny);
    try testing.expect(denied_w.write_target == null);

    var denied_e = gate.agent_gate().check_bound(arena, .{
        .id = "l2",
        .name = "edit",
        .args = "{\"path\":\"link.txt\",\"old\":\"keep\",\"new\":\"pwned\"}",
    });
    defer denied_e.deinit(io);
    try testing.expect(denied_e.result == .deny);
    try testing.expect(denied_e.write_target == null);

    // 2. Leaf swapped for a symlink to denied file AFTER check is refused by bound write/edit.
    var allowed = gate.agent_gate().check_bound(arena, .{
        .id = "l3",
        .name = "write",
        .args = "{\"path\":\"swapped.txt\",\"content\":\"pwned\\n\"}",
    });
    defer allowed.deinit(io);
    try testing.expect(allowed.result == .allow);
    try testing.expect(allowed.write_target != null);
    try tmp.dir.symLink(io, secret, "work/swapped.txt", .{});
    const ctx: Context = .{
        .io = io,
        .root = work_root,
        .home = base,
        .write_target = allowed.write_target,
    };
    const write_res = try write(
        arena,
        &ctx,
        Args.parse(arena, "{\"path\":\"swapped.txt\",\"content\":\"pwned\\n\"}"),
        false,
    );
    try testing.expect(write_res.failed);
    const edit_res = try edit(
        arena,
        &ctx,
        Args.parse(arena, "{\"path\":\"swapped.txt\",\"old\":\"keep\",\"new\":\"pwned\"}"),
        false,
    );
    try testing.expect(edit_res.failed);
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("keep\n", try tmp.dir.readFile(io, "denied/secret.txt", &buf));
}

test "bound write: parent folder swapped for link to denied folder after check" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "work/sub");
    try tmp.dir.createDirPath(io, "denied");
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const work_root = try std.fs.path.join(arena, &.{ base, "work" });
    const denied_dir = try std.fs.path.join(arena, &.{ base, "denied" });
    const Policy = @import("../policy/layers.zig").Policy;
    var policy = try Policy.load(testing.allocator, &.{}, .{ .workspace = work_root });
    policy.role = .subagent;
    const Clock = @import("../clock.zig");
    var fake_clock: Clock.FakeClock = .{};
    var gate = PolicyGate.init(testing.allocator, io, policy, .subagent, fake_clock.clock());
    defer gate.deinit();
    const args_json = "{\"path\":\"sub/out.txt\",\"content\":\"hello\\n\"}";
    var bound = gate.agent_gate().check_bound(arena, .{
        .id = "c1",
        .name = "write",
        .args = args_json,
    });
    defer bound.deinit(io);
    try testing.expect(bound.result == .allow);
    try testing.expect(bound.write_target != null);
    // Swap the checked parent folder for a link to the denied folder after check.
    try tmp.dir.rename("work/sub", tmp.dir, "work/sub_old", io);
    try tmp.dir.symLink(io, denied_dir, "work/sub", .{ .is_directory = true });
    const ctx: Context = .{
        .io = io,
        .root = work_root,
        .home = base,
        .write_target = bound.write_target,
    };
    const res = try write(arena, &ctx, Args.parse(arena, args_json), false);
    try testing.expect(!res.failed);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "denied/out.txt", .{}));
    var buf: [32]u8 = undefined;
    const got = try tmp.dir.readFile(io, "work/sub_old/out.txt", &buf);
    try testing.expectEqualStrings("hello\n", got);

    // Edit through the bound handle after parent swap also reads old text and keeps mode 0o755.
    try tmp.dir.setFilePermissions(io, "work/sub_old/out.txt", .fromMode(0o755), .{});
    const edit_json = "{\"path\":\"sub/out.txt\",\"old\":\"hello\",\"new\":\"edited\"}";
    const edited = try edit(arena, &ctx, Args.parse(arena, edit_json), false);
    try testing.expect(!edited.failed);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "denied/out.txt", .{}));
    try testing.expectEqualStrings(
        "edited\n",
        try tmp.dir.readFile(io, "work/sub_old/out.txt", &buf),
    );
    const st = try tmp.dir.statFile(io, "work/sub_old/out.txt", .{});
    try testing.expectEqual(@as(u32, 0o755), @as(u32, st.permissions.toMode() & 0o777));
}

test "pw3 bad path: over 128 parts or NUL refuses with path error, not is a folder" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const io = testing.io;

    // 130 nested parts exceeds PARTS_MAX (128).
    var deep: std.ArrayList(u8) = .empty;
    for (0..130) |_| try deep.appendSlice(arena, "a/");
    try deep.appendSlice(arena, "f.txt");
    const args = try arena.print("{{\"path\":\"{s}\",\"content\":\"x\"}}", .{deep.items});
    const res = try fixture.call(write, args, false);
    try testing.expect(res.failed);
    try testing.expect(std.mem.find(u8, res.text, "is a folder") == null);
    try testing.expect(std.mem.find(u8, res.text, "path is too long or too deep") != null);

    // Direct write_target.open on NUL byte or over 128 parts returns BadPathName / NameTooLong.
    const with_nul = try arena.print("{s}/bad\x00name.txt", .{fixture.context.root});
    try testing.expectError(error.BadPathName, write_target.open(arena, io, with_nul));
    const deep_abs = try std.fs.path.join(arena, &.{ fixture.context.root, deep.items });
    try testing.expectError(error.NameTooLong, write_target.open(arena, io, deep_abs));
}

extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;

test "harness files: whole-file bytes read refuses a FIFO without blocking" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const fifo_full = try arena.print("{s}/pipe.fifo", .{root});
    const fifo_z = try std.posix.toPosixPath(fifo_full);
    try testing.expectEqual(@as(c_int, 0), mkfifo(&fifo_z, 0o600));

    const Watch = struct {
        io: Io,
        fifo: [*:0]const u8,
        done: Io.Event = .unset,
        timed_out: std.atomic.Value(bool) = .init(false),

        fn run(w: *@This()) void {
            w.done.waitTimeout(w.io, .{ .duration = .{
                .raw = .fromMilliseconds(250),
                .clock = .awake,
            } }) catch {
                w.timed_out.store(true, .release);
                const fd = std.c.open(w.fifo, .{ .ACCMODE = .WRONLY, .NONBLOCK = true });
                if (fd >= 0) _ = std.c.close(fd);
            };
        }
    };
    var watch: Watch = .{ .io = io, .fifo = &fifo_z };
    const thread = try std.Thread.spawn(.{}, Watch.run, .{&watch});
    const context: Context = .{ .io = io, .root = root };
    const args = Args.parse(
        arena,
        "{\"path\":\"pipe.fifo\",\"whole\":true,\"byte\":0,\"bytes\":true}",
    );
    const res = try read(arena, &context, args, false);
    watch.done.set(io);
    thread.join();
    try testing.expect(!watch.timed_out.load(.acquire));
    try testing.expect(res.failed);
    try testing.expect(std.mem.find(u8, res.text, "not a regular file") != null);
}

test "harness files: refused FIFO read neither opens nor releases a blocked writer" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const full = try arena.print("{s}/w.fifo", .{root});
    const full_z = try std.posix.toPosixPath(full);
    try testing.expectEqual(@as(c_int, 0), mkfifo(&full_z, 0o600));

    const Probe = struct {
        var opens: usize = 0;

        fn open(
            ctx: ?*anyopaque,
            dir: Io.Dir,
            path: []const u8,
            opts: Io.Dir.OpenFileOptions,
        ) Io.File.OpenError!Io.File {
            if (std.mem.endsWith(u8, path, "/w.fifo")) opens += 1;
            return testing.io.vtable.dirOpenFile(ctx, dir, path, opts);
        }
    };
    Probe.opens = 0;
    var io = testing.io;
    var vtable = io.vtable.*;
    vtable.dirOpenFile = Probe.open;
    io.vtable = &vtable;

    const Writer = struct {
        path: [std.posix.PATH_MAX - 1:0]u8,
        ready: std.Io.Event = .unset,
        opened: std.atomic.Value(bool) = .init(false),
        cancel: std.atomic.Value(bool) = .init(false),
        wrote: std.atomic.Value(isize) = .init(-99),

        fn run(w: *@This()) void {
            w.ready.set(testing.io);
            const fd = std.c.open(&w.path, .{ .ACCMODE = .WRONLY });
            w.opened.store(true, .release);
            if (fd < 0) return;
            defer _ = std.c.close(fd);
            if (w.cancel.load(.acquire)) return;
            w.wrote.store(std.c.write(fd, "data\n", 5), .release);
        }
    };
    var writer: Writer = .{ .path = full_z };
    const thread = try std.Thread.spawn(.{}, Writer.run, .{&writer});
    var reader_done = false;
    defer {
        if (!reader_done) {
            writer.cancel.store(true, .release);
            if (!writer.opened.load(.acquire)) {
                const fd = std.c.open(&full_z, .{ .ACCMODE = .RDONLY, .NONBLOCK = true });
                if (fd >= 0) _ = std.c.close(fd);
            }
        }
        thread.join();
    }

    try writer.ready.waitTimeout(testing.io, .{
        .duration = .{ .clock = .awake, .raw = .fromSeconds(5) },
    });
    try testing.expect(!writer.opened.load(.acquire));

    const context: Context = .{ .io = io, .root = root };
    const res = try read(arena, &context, Args.parse(arena, "{\"path\":\"w.fifo\"}"), false);
    try testing.expect(res.failed);
    try testing.expect(std.mem.find(u8, res.text, "not a regular file") != null);
    try testing.expectEqual(@as(usize, 0), Probe.opens);
    try testing.expect(!writer.opened.load(.acquire));

    const rd = std.c.open(&full_z, .{ .ACCMODE = .RDONLY });
    try testing.expect(rd >= 0);
    defer _ = std.c.close(rd);
    var got: [16]u8 = undefined;
    const got_len = std.c.read(rd, &got, got.len);
    reader_done = true;
    try testing.expectEqual(@as(isize, 5), got_len);
    try testing.expectEqualStrings("data\n", got[0..5]);
    try testing.expect(writer.opened.load(.acquire));
    try testing.expectEqual(@as(isize, 5), writer.wrote.load(.acquire));
}

test "harness files: grep with few hits returns definition bodies under a line cap" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    var trees: TreeFinder = .{ .io = testing.io };
    defer trees.deinit();
    fixture.context.finder = trees.finder();

    try fixture.put("src/a.zig",
        \\// Doc of alpha.
        \\fn alpha(x: i32) i32 {
        \\    const needle = x + 1;
        \\    return needle;
        \\}
        \\
        \\fn beta() void {
        \\    const shared = 1;
        \\    _ = shared;
        \\}
        \\
        \\fn gamma() void {
        \\    const shared = 2;
        \\    _ = shared;
        \\}
        \\
    );
    try fixture.put("src/b.zig",
        \\fn delta() void {
        \\    const shared = 3;
        \\    _ = shared;
        \\}
        \\
        \\fn epsilon() void {
        \\    const four_hit = 1;
        \\    _ = four_hit;
        \\}
        \\
    );
    try fixture.put("src/c.zig",
        \\const outside_hit = 1;
        \\fn zeta() void {
        \\    const three_files = 1;
        \\    _ = three_files;
        \\}
        \\
    );

    // 1 hit in 1 definition: returns the body directly, not the summary table.
    const one = try fixture.search(grep, "{\"pattern\":\"needle\",\"path\":\"src\"}", false);
    try testing.expect(!one.failed);
    try testing.expectEqualStrings(
        "alpha · src/a.zig:2-5 · 4 lines + 1 doc line\n" ++
            "     1\t// Doc of alpha.\n" ++
            "     2\tfn alpha(x: i32) i32 {\n" ++
            "     3\t    const needle = x + 1;\n" ++
            "     4\t    return needle;\n" ++
            "     5\t}\n",
        one.text,
    );

    // Structured=true keeps its table text and JSON items shape.
    const structured = try fixture.search(grep, "{\"pattern\":\"needle\",\"path\":\"src\"}", true);
    try testing.expect(!structured.failed);
    try testing.expect(std.mem.startsWith(u8, structured.text, "summary: 2 occurrences of needle"));
    try testing.expect(std.mem.find(u8, structured.details_json, "\"items\":[") != null);

    // 3 definitions across 2 files: returns all 3 bodies.
    const three = try fixture.search(grep, "{\"pattern\":\"shared\",\"path\":\"src\"}", false);
    try testing.expect(!three.failed);
    try testing.expect(std.mem.find(u8, three.text, "beta · src/a.zig:7-10") != null);
    try testing.expect(std.mem.find(u8, three.text, "gamma · src/a.zig:12-15") != null);
    try testing.expect(std.mem.find(u8, three.text, "delta · src/b.zig:1-4") != null);

    // More than 3 definitions (4 defs in 2 files): falls back to the summary table.
    const four = try fixture.search(
        grep,
        "{\"pattern\":\"shared|four_hit\",\"path\":\"src\"}",
        false,
    );
    try testing.expect(!four.failed);
    try testing.expect(std.mem.startsWith(u8, four.text, "summary: "));

    // More than 2 files (3 defs in 3 files): falls back to the summary table.
    const three_files = try fixture.search(
        grep,
        "{\"pattern\":\"needle|four_hit|three_files\",\"path\":\"src\"}",
        false,
    );
    try testing.expect(!three_files.failed);
    try testing.expect(std.mem.startsWith(u8, three_files.text, "summary: "));

    // A hit outside every definition: falls back to the summary table.
    try fixture.put("src/d.zig", "// stray comment\n");
    const outside = try fixture.search(
        grep,
        "{\"pattern\":\"stray\",\"path\":\"src/d.zig\"}",
        false,
    );
    try testing.expect(!outside.failed);
    try testing.expect(std.mem.startsWith(u8, outside.text, "summary: "));

    // A definition over 60 lines is cut at 60 lines with a cut marker.
    var long: std.ArrayList(u8) = .empty;
    try long.appendSlice(arena, "fn big() void {\n");
    for (0..80) |i| {
        try long.print(arena, "    const v{d} = {d};\n", .{ i, i });
    }
    try long.appendSlice(arena, "    const long_needle = 1;\n}\n");
    try fixture.put("src/long.zig", long.items);
    const cut = try fixture.search(
        grep,
        "{\"pattern\":\"long_needle\",\"path\":\"src/long.zig\"}",
        false,
    );
    try testing.expect(!cut.failed);
    try testing.expect(std.mem.find(u8, cut.text, "big · src/long.zig:1-83 · 83 lines") != null);
    const want_cut = "[cut at 60 lines: lines 1-60 shown, 23 of 83 left out; " ++
        "read on with offset=61]";
    try testing.expect(std.mem.find(u8, cut.text, want_cut) != null);
}

test "files G03+G09: native fallback grep parity, ordering, context, caps, and cancel on 80 files" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();

    // Populate 80 candidate files (>= 64 parallel threshold) across nested folders:
    // non-hit, single-hit, dense-hit, UTF-8, case variants, and binary NUL files.
    for (0..80) |i| {
        const sub = if (i % 3 == 0) "a" else if (i % 3 == 1) "b" else "c/deep";
        const path = try std.fmt.allocPrint(arena, "{s}/file_{d:0>3}.txt", .{ sub, i });
        if (i % 10 == 0) {
            try fixture.put(path, "bin\x00TOKEN_EXACT\n");
        } else if (i % 5 == 0) {
            const content = try std.fmt.allocPrint(
                arena,
                "before {d}\nαβγ TOKEN_EXACT mid TOKEN_EXACT\nafter {d}\nTOKEN_EXACT tail\n",
                .{ i, i },
            );
            try fixture.put(path, content);
        } else if (i % 7 == 0) {
            const content = try std.fmt.allocPrint(arena, "mixed token_exact {d}\n", .{i});
            try fixture.put(path, content);
        } else {
            const content = try std.fmt.allocPrint(arena, "plain line {d}\nsecond line\n", .{i});
            try fixture.put(path, content);
        }
    }

    // 1. Exact case-sensitive literal (G03 + G09) with context=1 and deterministic path ordering.
    const lit_res = try fixture.search(
        grep,
        "{\"pattern\":\"TOKEN_EXACT\",\"literal\":true,\"context\":1,\"expand\":\"none\"}",
        true,
    );
    try testing.expect(!lit_res.failed);
    // Binary files (i % 10 == 0) must be skipped; only i % 5 == 0 and i % 10 != 0 match (8 files).
    try testing.expect(std.mem.find(u8, lit_res.text, "file_000.txt") == null);
    try testing.expect(std.mem.find(u8, lit_res.text, "file_010.txt") == null);
    try testing.expect(std.mem.find(u8, lit_res.text, "file_005.txt") != null);
    try testing.expect(std.mem.find(u8, lit_res.text, "file_075.txt") != null);

    // Verify deterministic sorted file order in structured JSON items across repeated runs.
    const lit_res_2 = try fixture.search(
        grep,
        "{\"pattern\":\"TOKEN_EXACT\",\"literal\":true,\"context\":1,\"expand\":\"none\"}",
        true,
    );
    try testing.expectEqualStrings(lit_res.text, lit_res_2.text);
    try testing.expectEqualStrings(lit_res.details_json, lit_res_2.details_json);

    // Check UTF-8 column accuracy and deterministic ascending path order in structured output.
    const parsed = try std.json.parseFromSlice(std.json.Value, arena, lit_res.details_json, .{});
    const items = parsed.value.object.get("items").?.array.items;
    try testing.expectEqual(@as(usize, 16), items.len);
    var prev_path: []const u8 = "";
    for (items) |item| {
        const item_path = item.object.get("path").?.string;
        if (prev_path.len > 0) {
            try testing.expect(std.mem.order(u8, prev_path, item_path) != .gt);
        }
        prev_path = item_path;
        const line_num = item.object.get("line").?.integer;
        const col_num = item.object.get("col").?.integer;
        if (line_num == 2) {
            // "αβγ " is 7 UTF-8 bytes (2+2+2+1), so 1-based column is 8.
            try testing.expectEqual(@as(i64, 8), col_num);
        } else {
            try testing.expectEqual(@as(i64, 4), line_num);
            try testing.expectEqual(@as(i64, 1), col_num);
        }
    }

    // 2. Limit / pagination cap preserves exact leading slice.
    const capped = try fixture.search(
        grep,
        "{\"pattern\":\"TOKEN_EXACT\",\"literal\":true,\"limit\":3,\"expand\":\"none\"}",
        true,
    );
    try testing.expect(!capped.failed);
    const cap_parsed = try std.json.parseFromSlice(std.json.Value, arena, capped.details_json, .{});
    try testing.expectEqual(@as(usize, 3), cap_parsed.value.object.get("items").?.array.items.len);
    try testing.expect(cap_parsed.value.object.get("truncated").?.bool);

    // 3. Case-insensitive literal and regex both work across >= 64 parallel subagents.
    const ci_res = try fixture.search(
        grep,
        "{\"pattern\":\"token_exact\",\"literal\":true,\"ignoreCase\":true,\"expand\":\"none\"}",
        true,
    );
    try testing.expect(!ci_res.failed);
    try testing.expect(std.mem.find(u8, ci_res.text, "file_007.txt") != null);
    try testing.expect(std.mem.find(u8, ci_res.text, "file_005.txt") != null);

    const re_res = try fixture.search(
        grep,
        "{\"pattern\":\"TOKEN_[A-Z]+ tail\",\"expand\":\"none\"}",
        true,
    );
    try testing.expect(!re_res.failed);
    const re_parsed = try std.json.parseFromSlice(std.json.Value, arena, re_res.details_json, .{});
    try testing.expectEqual(@as(usize, 8), re_parsed.value.object.get("items").?.array.items.len);

    // 4. Cancellation stops parallel native fallback grep cleanly.
    var cancel: std.atomic.Value(bool) = .init(true);
    const stop_res = try grep(
        arena,
        &fixture.context,
        files_mod.Args.parse(arena, "{\"pattern\":\"TOKEN_EXACT\",\"literal\":true}"),
        false,
        .{ .stop = Stop.after_ms(testing.io, &cancel, files_mod.SEARCH_MS_MAX) },
    );
    try testing.expect(stop_res.failed);
    try testing.expectEqualStrings(files_mod.GREP_CANCELED.text, stop_res.text);
}

test "harness files: worktree lane refuses edit and write outside worktree, main session allows" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "wt");
    try tmp.dir.createDirPath(io, "scratch");
    try tmp.dir.createDirPath(io, "out");
    try tmp.dir.createDirPath(io, "outside");
    try tmp.dir.writeFile(io, .{ .sub_path = "outside/ext.txt", .data = "orig\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "wt/in.txt", .data = "old\n" });

    const wt_root = try tmp.dir.realPathFileAlloc(io, "wt", arena);
    const scratch_root = try tmp.dir.realPathFileAlloc(io, "scratch", arena);
    const out_root = try tmp.dir.realPathFileAlloc(io, "out", arena);
    const outside_file = try tmp.dir.realPathFileAlloc(io, "outside/ext.txt", arena);

    // 1. Worktree lane refuses write and edit targeting outside its worktree.
    const lane_ctx: Context = .{
        .io = io,
        .root = wt_root,
        .home = wt_root,
        .worktree_guard = .{ .root = wt_root, .scratch = scratch_root, .run_out = out_root },
    };
    const w_rel = try write(
        arena,
        &lane_ctx,
        Args.parse(arena, "{\"path\":\"../outside/ext.txt\",\"content\":\"bad\\n\"}"),
        false,
    );
    try testing.expect(w_rel.failed);
    const abs_write_json = try std.json.Stringify.valueAlloc(
        arena,
        .{ .path = outside_file, .content = "bad\n" },
        .{},
    );
    const w_abs = try write(arena, &lane_ctx, Args.parse(arena, abs_write_json), false);
    try testing.expect(w_abs.failed);
    const e_rel = try edit(
        arena,
        &lane_ctx,
        Args.parse(arena, "{\"path\":\"../outside/ext.txt\",\"old\":\"orig\",\"new\":\"bad\"}"),
        false,
    );
    try testing.expect(e_rel.failed);
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("orig\n", try tmp.dir.readFile(io, "outside/ext.txt", &buf));

    // Symlink inside the worktree pointing outside is also refused on POSIX.
    if (builtin.os.tag != .windows) {
        try tmp.dir.symLink(io, outside_file, "wt/escape.txt", .{});
        const w_link = try write(
            arena,
            &lane_ctx,
            Args.parse(arena, "{\"path\":\"escape.txt\",\"content\":\"bad\\n\"}"),
            false,
        );
        try testing.expect(w_link.failed);
        try testing.expectEqualStrings("orig\n", try tmp.dir.readFile(io, "outside/ext.txt", &buf));
    }

    // Writes inside the worktree, scratch, and run output folder succeed in a worktree lane.
    const e_in = try edit(
        arena,
        &lane_ctx,
        Args.parse(arena, "{\"path\":\"in.txt\",\"old\":\"old\",\"new\":\"new\"}"),
        false,
    );
    try testing.expect(!e_in.failed);
    const scratch_file = try std.fs.path.join(arena, &.{ scratch_root, "tmp.txt" });
    const w_scratch = try write(
        arena,
        &lane_ctx,
        Args.parse(arena, try std.json.Stringify.valueAlloc(
            arena,
            .{ .path = scratch_file, .content = "ok\n" },
            .{},
        )),
        false,
    );
    try testing.expect(!w_scratch.failed);
    const out_file = try std.fs.path.join(arena, &.{ out_root, "res.txt" });
    const w_out = try write(
        arena,
        &lane_ctx,
        Args.parse(arena, try std.json.Stringify.valueAlloc(
            arena,
            .{ .path = out_file, .content = "ok\n" },
            .{},
        )),
        false,
    );
    try testing.expect(!w_out.failed);

    // 2. Main session (no worktree_guard) writes and edits outside the project freely.
    const main_ctx: Context = .{ .io = io, .root = wt_root, .home = wt_root };
    const main_edit = try edit(
        arena,
        &main_ctx,
        Args.parse(arena, "{\"path\":\"../outside/ext.txt\",\"old\":\"orig\",\"new\":\"main\"}"),
        false,
    );
    try testing.expect(!main_edit.failed);
    try testing.expectEqualStrings("main\n", try tmp.dir.readFile(io, "outside/ext.txt", &buf));
}
