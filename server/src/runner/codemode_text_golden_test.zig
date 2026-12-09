//! The codemode text the provider gets for one codemode call, byte for byte. Each case of the
//! golden file runs on the normal batch path: a fake provider asks for one codemode call, and
//! the native agent runs it over the session catalog in a new git repository that holds the
//! golden tree in one commit. The tool result message of that batch must equal the recorded
//! text and `is_error`. Three values of the run change first: the repository folder (as given
//! and cleaned) becomes ROOT, a duration " DIGITS ms" becomes " N ms" and a spill path becomes
//! SPILL (docs: 03b section 8). The recorded texts come from a run whose folder was given with
//! a doubled '/', which a shell's `$PWD` does not keep: so the folder is given that way here too.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const metric = @import("../metric.zig");
const fake = @import("../providers/fake.zig");
const Descriptor = @import("../providers/descriptor.zig").Descriptor;
const Native = @import("../agent/agent.zig");
const Harness = @import("../harness/harness.zig");
const harness_tools = @import("../harness/agent_tools.zig");
const mcp = @import("../mcp/root.zig");
const SessionCatalog = @import("session_catalog.zig").SessionCatalog;
const SystemClock = @import("../clock.zig").SystemClock;
const paths = @import("../platform/paths.zig");

const GOLDEN = @embedFile("../codemode/testdata/codemode_text/golden.jsonl");

const LONG_LINE_PART = "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ-";
const LONG_LINE_4 = LONG_LINE_PART ++ LONG_LINE_PART ++ LONG_LINE_PART ++ LONG_LINE_PART;
const LONG_LINE_8 = LONG_LINE_4 ++ LONG_LINE_4;
const LONG_LINE_16 = LONG_LINE_8 ++ LONG_LINE_8;

const GOLDEN_TREE = [_]struct { path: []const u8, text: []const u8 }{
    .{ .path = "data/long.txt", .text = "short line\n" ++
        LONG_LINE_16 ++ LONG_LINE_16 ++ "\nlast line\n" },
    .{ .path = "docs/notes.md", .text = "# Notes\n\nparse_args takes the flags.\n" ++
        "TODO: more flags\n" },
    .{ .path = "src/a.go", .text = "package a\n\n// parse_args reads the flags.\nfunc " ++
        "parse_args(argv []string) int {\n\tcount := 0\n\tfor _, arg := " ++
        "range argv {\n\t\tif arg != \"\" {\n\t\t\tcount += 1\n\t\t}\n\t}\n\treturn " ++
        "count\n}\n\nfunc main() {\n\t_ = parse_args([]string{\"-v\", " ++
        "\"x\"})\n}\n" },
    .{ .path = "src/b.go", .text = "package a\n\nfunc helper() int {\n" ++
        "\treturn parse_args(nil)\n}\n" },
};

const GOLDEN_CASES = [_]struct { name: []const u8, code: []const u8 }{
    .{ .name = "empty", .code = "local x = 1" },
    .{ .name = "text_string", .code = "text(\"hello\")" },
    .{ .name = "text_values", .code = "text(nil); text(42); text(1.5); text(true); " ++
        "text({a=1, b={2, 3}, c=\"x\"})" },
    .{ .name = "text_toon", .code = "text({{name=\"a\", n=1}, {name=\"b,c\", n=2}, " ++
        "{name=\"\", n=-3}})" },
    .{ .name = "text_mixed_array", .code = "text({{name=\"a\"}, {name=\"b\", extra=true}})" },
    .{ .name = "print_console", .code = "print(\"one\"); print(\"two\", 3)" },
    .{ .name = "return_only", .code = "return {ok=true, list={1, 2}}" },
    .{ .name = "text_and_return", .code = "text(\"head\"); return \"tail\"" },
    .{ .name = "text_non_utf8", .code = "text(\"a\\xffb\")" },
    .{ .name = "read_page", .code = "text(tools.read{path=\"src/a.go\"})" },
    .{ .name = "read_range", .code = "text(tools.read{path=\"src/a.go\", offset=4, limit=3})" },
    .{ .name = "read_past_end", .code = "text(tools.read{path=\"src/b.go\", offset=40, limit=2})" },
    .{ .name = "read_long_line", .code = "text(tools.read{path=\"data/long.txt\"})" },
    .{ .name = "read_outline", .code = "text(tools.read{path=\"src/a.go\", outline=true})" },
    .{ .name = "read_outline_folder", .code = "text(tools.read{path=\"src\", outline=true})" },
    .{ .name = "read_symbol", .code = "text(tools.read{path=\"src/a.go\", " ++
        "symbol=\"parse_args\"})" },
    .{ .name = "read_missing", .code = "text(tools.read{path=\"src/none.go\"})" },
    .{ .name = "grep_default", .code = "text(tools.grep{pattern=\"parse_args\", path=\"src\"})" },
    .{ .name = "grep_text_search", .code = "text(tools.grep{pattern=\"TODO\", path=\".\"})" },
    .{ .name = "grep_none", .code = "text(tools.grep{pattern=\"no_such_name\", path=\"src\"})" },
    .{ .name = "grep_literal_hint", .code = "text(tools.grep{pattern=\"a|b\", literal=true, " ++
        "path=\"src\"})" },
    .{ .name = "grep_plain", .code = "text(tools.grep{pattern=\"parse_args\", path=\"src\"," ++
        " expand=\"none\"})" },
    .{ .name = "grep_context", .code = "text(tools.grep{pattern=\"count\", path=\"src/a.go\"," ++
        " context=1})" },
    .{ .name = "grep_definition", .code = "text(tools.grep{pattern=\"parse_args\", path=\"src\"," ++
        " expand=\"definition\"})" },
    .{ .name = "find", .code = "text(tools.find{pattern=\"*.go\", path=\".\"})" },
    .{ .name = "find_limit", .code = "text(tools.find{pattern=\"*\", path=\".\", limit=2})" },
    .{ .name = "ls", .code = "text(tools.ls{path=\".\"})" },
    .{ .name = "bash", .code = "text(tools.bash{command=\"echo hi; printf 'a\\tb\\n'\"})" },
    .{ .name = "bash_exit", .code = "text(tools.bash({command=\"echo out; echo err >&2;" ++
        " exit 3\"}, {structured=false}))" },
    .{ .name = "edit", .code = "text(tools.edit{path=\"src/b.go\", " ++
        "oldText=\"helper\", newText=\"helper_two\"})" },
    .{ .name = "write_new", .code = "text(tools.write{path=\"src/c.go\", " ++
        "content=\"package a\\n\\nconst c = 1\\n\"})" },
    .{ .name = "edit_then_read", .code = "tools.edit{path=\"src/a.go\", oldText=\"count := 0\"," ++
        " newText=\"count := 1\"}; t" ++
        "ext(tools.read{path=\"src/a.go\", offset=5, " ++
        "limit=1})" },
    .{ .name = "syntax_error", .code = "text(\"a\"" },
    .{ .name = "script_error", .code = "local t = nil\ntext(t.x)" },
    .{ .name = "unknown_global", .code = "text(lenn(\"x\"))" },
    .{ .name = "tool_error", .code = "tools.edit{path=\"src/b.go\", oldText=\"return\", " ++
        "newText=\"return 0 +\"}\ntoo" ++
        "ls.read{path=\"src/none.go" ++
        "\"}\ntools.edit{path=\"src/a.go\", oldText=\"main\", " ++
        "newText=\"main2\"}" },
    .{ .name = "expect_fail", .code = "tools.read{path=\"src/none.go\", expect=\"fail\"}; " ++
        "tools.edit{path=\"src/a.go\", oldText=\"func " ++
        "main()\", newText=\"func main2()\"}" },
    .{ .name = "bash_secret", .code = "text(tools.bash{command=\"echo " ++
        "password=abcd1234efgh5678; echo " ++
        "ghp_0123456789abcdefghij0123\"})" },
    .{ .name = "big_output", .code = "for i = 1, 3000 do print(\"line \" .. i) end" },
    .{ .name = "tool_error_caught", .code = "local ok, e = pcall(tools.read, " ++
        "{path=\"src/none.go\"}); text(tostring(ok))" },
};

/// The number of cases in the golden file.
const CASES = GOLDEN_CASES.len;

const Case = struct {
    name: []const u8,
    code: []const u8,
    text: []const u8,
    is_error: bool,
};

const Got = struct {
    text: []const u8,
    is_error: bool,
};

/// The bytes of a diff window: an escaped window fits a metric line.
const WINDOW_BYTES_MAX = 400;

/// The part of the codemode text a case needs and the server does not give yet (the first one
/// its diff shows).
const Gap = enum {
    /// The guide's phase line ("No change yet. ...", "Changed since the last verification: ...").
    guide_phase,
    /// The trace after the text of a run with calls, and the summary of a failed one.
    trace,
    /// The hints of a failed script: "t is nil: set at line", the caret, the check before the run.
    failure_hint,
    /// The texts of the harness tools in codemode (read, grep, edit, write, bash).
    tool_text,
    /// Bytes that are not UTF-8 become U+FFFD.
    utf8,
};

/// The cases that wait for a gap: a listed case that fails counts as "later", a listed case that
/// passes fails the test, so the list only shrinks.
const LATER = std.StaticStringMap(Gap).initComptime(.{});

fn git(io: std.Io, cwd: []const u8, args: []const []const u8) !void {
    var argv: [16][]const u8 = undefined;
    const head = [_][]const u8{
        "git",
        "-C",
        cwd,
        "-c",
        "user.name=ymir",
        "-c",
        "user.email=ymir@example.com",
        "-c",
        "commit.gpgsign=false",
    };
    @memcpy(argv[0..head.len], &head);
    @memcpy(argv[head.len..][0..args.len], args);
    const result = try std.process.run(
        testing.allocator,
        io,
        .{ .argv = argv[0 .. head.len + args.len] },
    );
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);
    if (!result.term.success()) return error.GitFailed;
}

/// Runs one case's code as the one codemode call of a batch and returns the text of the tool
/// result message, normalized.
fn run_case(arena: Allocator, tree: std.json.ObjectMap, code: []const u8, path_env: []const u8) !Got {
    return run_configured_case(arena, tree, code, .{ .path_env = path_env, .double_slash = true });
}

const FixtureConfig = struct {
    path_env: []const u8,
    language_files: []const []const u8 = &.{},
    double_slash: bool = false,
    verify_provider_result: bool = false,
    absent: ?[]const u8 = null,
};

fn run_configured_case(
    arena: Allocator,
    tree: std.json.ObjectMap,
    code: []const u8,
    options: FixtureConfig,
) !Got {
    const io = testing.io;
    const gpa = testing.allocator;
    var system_clock: SystemClock = .init(io);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "repo");
    try tmp.dir.createDirPath(io, "home");
    const base = try paths.real_path(arena, io, try tmp.dir.realPathFileAlloc(io, ".", arena));
    const clean_root = try std.fs.path.join(arena, &.{ base, "repo" });
    const root = if (options.double_slash)
        try std.mem.concat(arena, u8, &.{ base, "//repo" })
    else
        clean_root;
    const home = try std.fs.path.join(arena, &.{ base, "home" });
    var entries = tree.iterator();
    while (entries.next()) |entry| {
        const sub_path = if (std.mem.eql(u8, entry.key_ptr.*, "user-checks.json"))
            "home/.ymir/checks.json"
        else
            try std.fs.path.join(arena, &.{ "repo", entry.key_ptr.* });
        if (std.fs.path.dirname(sub_path)) |folder| try tmp.dir.createDirPath(io, folder);
        try tmp.dir.writeFile(io, .{ .sub_path = sub_path, .data = entry.value_ptr.string });
    }
    try git(io, clean_root, &.{ "init", "-q" });
    try git(io, clean_root, &.{ "add", "-A" });
    try git(io, clean_root, &.{ "commit", "-q", "-m", "init" });

    const env = try arena.dupe(
        []const u8,
        &.{ try arena.print("PATH={s}", .{options.path_env}), try arena.print("HOME={s}", .{home}) },
    );
    var harness: Harness = undefined;
    try harness.init(.{
        .gpa = gpa,
        .io = io,
        .clock = system_clock.clock(),
        .guard = .{ .kind = .passthrough, .available = false },
        .profiles = &.{null},
        .root = root,
        .env = env,
        .spill_dir = try std.fs.path.join(arena, &.{ base, "ymir-out", "golden" }),
        .bash = "/bin/bash",
    });
    defer harness.deinit();
    var mcp_set: mcp.tools.Set = try .build(arena, harness_tools.of(&harness), &.{});
    var session_catalog: SessionCatalog = undefined;
    try session_catalog.start(.{
        .gpa = gpa,
        .io = io,
        .clock = system_clock.clock(),
        .harness = &harness,
        .mcp_set = &mcp_set,
        .gate = .none,
        .root = root,
        .grammar_root = try std.fs.path.join(arena, &.{ home, ".ymir", "grammars" }),
        .env = env,
        .path_env = options.path_env,
        .guard = .{ .kind = .passthrough, .available = false },
        .session = "s_golden",
        .checks = .{ .io = io, .files = &.{
            try std.fs.path.join(arena, &.{ home, ".ymir/checks.json" }),
            try std.fs.path.join(arena, &.{ clean_root, ".ymir/checks.json" }),
        } },
    });
    defer session_catalog.deinit();
    const table = try @import("../settings/languages.zig").merge(arena, options.language_files);
    session_catalog.set_table(&table);

    var args: std.Io.Writer.Allocating = .init(arena);
    try std.json.Stringify.value(.{ .language = "lua", .code = code }, .{}, &args.writer);
    const replies = [_]fake.Reply{ .{ .script = .{
        .tool_args = args.written(),
        .tool_name = "codemode",
    } }, .{ .script = .{ .text = "done" } } };
    var server = try fake.Server.init(io, 0, &replies);
    defer server.deinit(io, gpa);
    var serving = try io.concurrent(fake.Server.serve, .{ &server, io, gpa });
    defer serving.cancel(io) catch {};
    var url_buffer: [64]u8 = undefined;
    const descriptor: Descriptor = .{
        .id = "fake",
        .base_url = server.url(&url_buffer),
        .auth = .bearer,
        .wire = .chat,
        .flags = .{ .keepwarm = false },
    };
    var native: Native = .init(gpa, io, system_clock.clock(), .{
        .descriptor = &descriptor,
        .credential = .{ .secret = "test-key" },
        .model = "m",
        .session = "s_golden",
        .parts = .{ .cwd = root, .date = "2026-11-21" },
        .keepwarm = false,
    });
    defer native.deinit();
    native.tools = session_catalog.tools();
    const agent = native.agent();
    try agent.prompt(.{ .text = "go" });
    var waited: u32 = 0;
    while (waited < 60_000) {
        const output = agent.next() orelse break;
        switch (output) {
            .pending => {
                waited += 1;
                try io.sleep(.fromMilliseconds(1), .awake);
            },
            .done, .failure, .ended => break,
            else => {},
        }
    }
    const messages = native.history.items();
    if (messages.len < 3) return error.NoToolResult;
    const result = messages[2].blocks[0].tool_result;
    if (options.absent) |path| {
        try testing.expectError(error.FileNotFound, tmp.dir.access(io, path, .{}));
    }
    if (options.verify_provider_result) {
        try serving.await(io);
        try testing.expectEqual(2, server.bodies.items.len);
        const received = try provider_result(arena, server.bodies.items[1]);
        try testing.expectEqualStrings(result.parts[0].text, received);
    }
    return .{ .text = try normal(
        arena,
        result.parts[0].text,
        &.{ root, clean_root },
    ), .is_error = result.is_error };
}

fn provider_result(arena: Allocator, body: []const u8) ![]const u8 {
    const request = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
    const messages = request.object.get("messages") orelse return error.NoToolResult;
    for (messages.array.items) |message| {
        const role = message.object.get("role") orelse continue;
        if (!std.mem.eql(u8, role.string, "tool")) continue;
        const content = message.object.get("content") orelse return error.NoToolResult;
        return content.string;
    }
    return error.NoToolResult;
}

/// The run's own values out: each form of the repository folder becomes ROOT, a duration
/// " N ms", a spill path (a word that holds "/ymir-out/") SPILL.
fn normal(arena: Allocator, text: []const u8, roots: []const []const u8) ![]const u8 {
    var out: []u8 = try arena.dupe(u8, text);
    for (roots) |root| out = try std.mem.replaceOwned(u8, arena, out, root, "ROOT");
    var timed: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < out.len) {
        if (out[i] == ' ' and i + 1 < out.len and std.ascii.isDigit(out[i + 1])) {
            var j = i + 1;
            while (j < out.len and std.ascii.isDigit(out[j])) j += 1;
            if (std.mem.startsWith(u8, out[j..], " ms")) {
                try timed.appendSlice(arena, " N ms");
                i = j + 3;
                continue;
            }
        }
        try timed.append(arena, out[i]);
        i += 1;
    }
    out = timed.items;
    var spilled: std.ArrayList(u8) = .empty;
    var rest: []const u8 = out;
    while (std.mem.find(u8, rest, "/ymir-out/")) |k| {
        const from = if (std.mem.findScalarLast(u8, rest[0..k], ' ')) |space| space + 1 else 0;
        const to = if (std.mem.findAny(u8, rest[k..], " \n")) |end| k + end else rest.len;
        try spilled.appendSlice(arena, rest[0..from]);
        try spilled.appendSlice(arena, "SPILL");
        rest = rest[to..];
    }
    try spilled.appendSlice(arena, rest);
    return spilled.items;
}

/// The text as a Zig string literal body, cut at the buffer's end.
fn escaped(buffer: []u8, text: []const u8) []const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    // A full buffer cuts the window: its start is the part a reader needs.
    writer.print("{f}", .{std.zig.fmtString(text)}) catch {};
    return writer.buffered();
}

test "codemode check: the fake provider gets the report from a configured checker" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const fixture = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{".ymir/checks.json":"{checks:[{id:'fixture', include:['*.ts'], run:['cat','report'], per:'root', markers:['tsconfig.json']}]}",
        \\ "pkg/tsconfig.json":"{}","pkg/src/a.ts":"let value: string;\nvalue = 1;\n",
        \\ "pkg/report":"src/a.ts(2,1): error TS2322: Type 'number' is not assignable to type 'string'.\n"}
    , .{});
    const got = try run_case(arena, fixture.object,
        \\local ok, report, items = check{paths={"pkg/src/a.ts"}}
        \\text(tostring(ok)); text(report); text(#items)
    , "/usr/bin:/bin:/usr/sbin:/sbin");
    try testing.expect(!got.is_error);
    try expect_check_report(got.text,
        \\false
        \\fixture pkg: 1 errors, 0 warnings, 0 other (exit 0, <seconds> s)
        \\pkg/src/a.ts:2:1: error: error TS2322: Type 'number' is not assignable to type 'string'.
        \\
        \\Source at the failures:
        \\pkg/src/a.ts:1-2
    ++ "\n     1\tlet value: string;\n     2\tvalue = 1;\n1");
    var clean_tree = fixture.object;
    try clean_tree.put(arena, "pkg/report", .{ .string = "" });
    const clean = try run_case(arena, clean_tree,
        \\local ok, report, items = check{"pkg/src/a.ts"}
        \\text(tostring(ok)); text(report); text(#items)
    , "/usr/bin:/bin:/usr/sbin:/sbin");
    try testing.expect(!clean.is_error);
    try expect_check_report(clean.text,
        \\true
        \\fixture pkg: no problems (<seconds> s)
        \\0
    );
}

test "codemode check: a failed check shows the source at the failures once" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const fixture = try std.json.parseFromSliceLeaky(std.json.Value, arena, "{" ++
        "\".ymir/checks.json\":\"{checks:[{id:'fixture', include:['*.ts'], " ++
        "run:['cat','report'], per:'root', markers:['tsconfig.json']}]}\", " ++
        "\"pkg/tsconfig.json\":\"{}\", \"pkg/src/a.ts\":\"let value: string;\\nvalue = 1;\\n\", " ++
        "\"pkg/report\":\"src/a.ts(2,1): error TS2322: Type 'number' is not assignable to type 'string'.\\n\"}", .{});
    // A root without a doubled separator: the check and the outcome route both see the place.
    const got = try run_configured_case(arena, fixture.object,
        \\local ok, report = check{paths={"pkg/src/a.ts"}}
        \\text(report)
    , .{ .path_env = "/usr/bin:/bin:/usr/sbin:/sbin" });
    try testing.expect(!got.is_error);
    try testing.expectEqual(1, std.mem.count(u8, got.text, "Source at the failures:"));
    try expect_check_report(got.text,
        \\fixture pkg: 1 errors, 0 warnings, 0 other (exit 0, <seconds> s)
        \\pkg/src/a.ts:2:1: error: error TS2322: Type 'number' is not assignable to type 'string'.
        \\
        \\Source at the failures:
        \\pkg/src/a.ts:1-2
    ++ "\n     1\tlet value: string;\n     2\tvalue = 1;");
}

test "codemode check: both helpers apply user and project overrides by id" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const fixture = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"user-checks.json":"{checks:[{id:'fixture', include:['*.fixture'], run:['false'], markers:['marker'], per:'root'}], runners:[{id:'tests',run:['sh','run-tests','{args}'],env:{ONLY:'{names}'},dirs:['src/{arg}'],timeout:20,format:'tap'}]}",
        \\ ".ymir/checks.json":"{checks:[{id:'fixture',run:['cat','check-result']}], runners:[{id:'tests',format:'junit',report:'test-results.xml'}]}",
        \\ "pkg/marker":"", "pkg/src/a.fixture":"", "pkg/check-result":"",
        \\ "run-tests":"test \"$1\" = example && test \"$ONLY\" = case",
        \\ "test-results.xml":"<testsuite tests=\"2\"><testcase name=\"one\"/><testcase name=\"two\"/></testsuite>"}
    , .{});
    const got = try run_case(arena, fixture.object,
        \\local ok, report = check{"pkg/src/a.fixture"}
        \\text(tostring(ok)); text(report)
        \\local r = tests{packages={"src/example"},names={"case"},seconds=0}
        \\text(tostring(r.ok)); text(r.passed); text(r.failed)
    , "/usr/bin:/bin:/usr/sbin:/sbin");
    try testing.expect(!got.is_error);
    try expect_check_report(got.text,
        \\true
        \\fixture pkg: no problems (<seconds> s)
        \\true
        \\2
        \\0
    );
}

test "codemode check: format on check keeps the lines from the last commit" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const fixture = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{".ymir/checks.json":"{checks:[{id:'fixture',include:['*.fixture'],run:['true'],format:['sed','s/^ *//'],format_on:true,format_stdin:true}]}",
        \\ "a.fixture":"  first\n  original\n  last\n"}
    , .{});
    const got = try run_case(arena, fixture.object,
        \\tools.write{path="a.fixture",content="  first\n    edited\n  last\n"}
        \\local ok, report = check{"a.fixture"}
        \\text(tostring(ok)); text(report)
        \\text(tostring(read_all("a.fixture") == "  first\nedited\n  last\n"))
    , "/usr/bin:/bin:/usr/sbin:/sbin");
    try testing.expect(!got.is_error);
    try expect_check_report(got.text,
        \\true
        \\formatted a.fixture (1 lines)
        \\fixture .: no problems (<seconds> s)
        \\
    ++ "Passed after the last change: this check does not need to run again. " ++
        "A compile check is not the tests.\ntrue");
}

test "codemode check: eight units overlap and the report follows input order" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const command =
        \\set -eu
        \\set -- "${1##*/}" "$2"
        \\if [ "$1" = 9 ]; then
        \\  set -- "$@" done.*; test "$#" = 10
        \\else
        \\  touch "ready.$1"
        \\  for i in $(seq 200); do
        \\    set -- "$1" "$2" ready.*
        \\    if [ "$#" = 10 ]; then break; fi
        \\    sleep 0.02
        \\  done
        \\  test "$#" = 10
        \\  if [ "$1" = 1 ]; then sleep 0.1; fi
        \\  touch "done.$1"
        \\fi
        \\printf '%s:1:1: error: unit %s\n' "$2" "$1"
    ;
    // The first eight jobs must all start before any can finish. The ninth must wait.
    const checks = try std.json.Stringify.valueAlloc(arena, .{ .checks = .{.{
        .id = "fixture",
        .include = .{"*.fixture"},
        .run = .{ "sh", "-c", command, "job", "{dir}", "{file}" },
        .per = "file",
    }} }, .{});
    var tree: std.json.ObjectMap = .{};
    try tree.put(arena, ".ymir/checks.json", .{ .string = checks });
    var code: std.ArrayList(u8) = .empty;
    try code.appendSlice(arena, "local ok, report, items = check{paths={");
    for (1..10) |n| {
        const file = try arena.print("{d}/a.fixture", .{n});
        try tree.put(arena, file, .{ .string = "" });
        try code.print(arena, "\"{s}\",", .{file});
    }
    try code.appendSlice(arena, "}}; text(tostring(ok)); for _, item in ipairs(items) do text(item.message) end");
    const got = try run_case(arena, tree, code.items, "/usr/bin:/bin:/usr/sbin:/sbin");
    try testing.expect(!got.is_error);
    const answer = got.text[0..(std.mem.find(u8, got.text, "\n[outcome]") orelse got.text.len)];
    try testing.expectEqualStrings("false\nunit 1\nunit 2\nunit 3\nunit 4\nunit 5\nunit 6\nunit 7\nunit 8\nunit 9", answer);
}

test "codemode check: TypeScript does not search a package's executable folder" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const fixture = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"pkg/tsconfig.json":"{}", "pkg/src/a.ts":"const v = 1;\n",
        \\ "pkg/node_modules/.bin/tsc":"#!/bin/sh\nexit 1\n"}
    , .{});
    const got = try run_case(arena, fixture.object,
        \\local ok, report, items = check{paths={"pkg/src/a.ts"},expect="any"}
        \\text(tostring(ok)); text(report); text(#items)
    , "/usr/bin:/bin:/usr/sbin:/sbin");
    try testing.expect(!got.is_error);
    try testing.expect(std.mem.startsWith(u8, got.text, "true\nno check for: pkg/src/a.ts (Settings → Code checks, "));
    try testing.expect(std.mem.find(u8, got.text, "/home/.ymir/checks.json)\n0") != null);
}

test "codemode check: the fake provider gets a TypeScript error and a clean report" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var env = try testing.environ.createMap(testing.allocator);
    defer env.deinit();
    const path_env = env.get("PATH") orelse "";
    const lsp_config = @import("../lsp/config.zig");
    if (try lsp_config.find_program(arena, testing.io, path_env, "tsc") == null) {
        std.debug.print("codemode check: skip TypeScript fixture because tsc is not on PATH\n", .{});
        return error.SkipZigTest;
    }
    const fixture = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"pkg/tsconfig.json":"{\"compilerOptions\":{\"strict\":true},\"files\":[\"src/a.ts\"]}",
        \\ "pkg/src/a.ts":"let value: string;\nvalue = 1;\n"}
    , .{});
    var tree = fixture.object;
    const code =
        \\local ok, report, items = check{paths={"pkg/src/a.ts"}}
        \\text(tostring(ok)); text(report); text(#items)
    ;
    const bad = try run_case(arena, tree, code, path_env);
    try testing.expect(!bad.is_error);
    try expect_check_report(bad.text,
        \\false
        \\typescript pkg: 1 errors, 0 warnings, 0 other (exit 2, <seconds> s)
        \\pkg/src/a.ts:2:1: error: error TS2322: Type 'number' is not assignable to type 'string'.
        \\
        \\Source at the failures:
        \\pkg/src/a.ts:1-2
    ++ "\n     1\tlet value: string;\n     2\tvalue = 1;\n1");
    try tree.put(arena, "pkg/src/a.ts", .{ .string = "const value: string = 'ok';\n" });
    const clean = try run_case(arena, tree, code, path_env);
    try testing.expect(!clean.is_error);
    try expect_check_report(clean.text,
        \\true
        \\typescript pkg: no problems (<seconds> s)
        \\0
    );
}

test "codemode lsp E09: the next provider request gets the bounded syntax-only hint" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const fake_lsp = try std.Io.Dir.cwd().realPathFileAlloc(
        testing.io,
        @import("test_options").fake_lsp,
        arena,
    );
    const quoted = std.json.fmt(fake_lsp, .{});
    const settings = try arena.print(
        \\[{{"id":"ready","extensions":[".fk"],"lsp":{{"command":[{f},"serve"]}}}},
        \\ {{"id":"reject","extensions":[".bad"],"lsp":{{"command":[{f},"reject_init"]}}}}]
    , .{ quoted, quoted });
    const options: FixtureConfig = .{
        .path_env = "/usr/bin:/bin:/usr/sbin:/sbin",
        .language_files = &.{settings},
        .verify_provider_result = true,
    };
    var tree: std.json.ObjectMap = .empty;
    try tree.put(arena, "rpc_error.fk", .{ .string = "fn alpha() {}\n" });
    try tree.put(arena, "init.bad", .{ .string = "fn alpha() {}\n" });
    const cases = [_]struct { code: []const u8, failure: []const u8, hint_file: ?[]const u8 }{
        .{
            .code =
            \\for i = 1, 2 do
            \\  local result = tools.lsp{action="definition",path="rpc_error.fk",symbol="alpha",expect="fail"}
            \\  assert(not string.find(result, "Syntax-only fallback:", 1, true))
            \\  text(result)
            \\end
            ,
            .failure = "lsp: textDocument/definition: server rejected the request",
            .hint_file = "rpc_error.fk",
        },
        .{
            .code =
            \\text(tools.lsp{action="symbols",path="init.bad",expect="fail"})
            ,
            .failure = "lsp: reject did not start: initialize:",
            .hint_file = "init.bad",
        },
        .{
            .code =
            \\text(tools.lsp{action="diagnostics",path="init.bad",expect="fail"})
            ,
            .failure = "lsp: reject did not start: initialize:",
            .hint_file = null,
        },
        .{
            .code =
            \\text(tools.lsp{action="symbols",path="init.bad",query="alpha",expect="fail"})
            ,
            .failure = "lsp: reject did not start: initialize:",
            .hint_file = null,
        },
    };
    for (cases) |case| {
        const got = try run_configured_case(arena, tree, case.code, options);
        errdefer std.debug.print("E09 receiver:\n{s}\n", .{got.text});
        try testing.expect(!got.is_error);
        try testing.expect(std.mem.find(u8, got.text, case.failure) != null);
        var lines = std.mem.splitScalar(u8, got.text, '\n');
        var hints: u32 = 0;
        while (lines.next()) |line| {
            if (!std.mem.startsWith(u8, line, "Syntax-only fallback:")) continue;
            const file = case.hint_file orelse return error.UnexpectedFallbackHint;
            try testing.expectEqualStrings(try arena.print(
                "Syntax-only fallback: tools.read{{path=\"ROOT/{s}\",outline=true}} (bounded to this file). " ++
                    "This is not semantic references or passing diagnostics.",
                .{file},
            ), line);
            hints += 1;
        }
        try testing.expectEqual(@as(u32, if (case.hint_file == null) 0 else 1), hints);
    }
}

test "codemode check E27-E29: unanswered LSP files do not pass the check" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const fake_lsp = try std.Io.Dir.cwd().realPathFileAlloc(
        testing.io,
        @import("test_options").fake_lsp,
        arena,
    );
    const fake_arg = std.json.fmt(fake_lsp, .{});
    const language_file = try arena.print(
        \\[{{"id":"early","extensions":[".early"],"lsp":{{"command":[{f},"invalid-mode"]}}}},
        \\ {{"id":"late","extensions":[".late"],"lsp":{{"command":[{f},"end_on_open"]}}}},
        \\ {{"id":"clean","extensions":[".fk"],"lsp":{{"command":[{f},"serve"]}}}}]
    , .{ fake_arg, fake_arg, fake_arg });
    const options: FixtureConfig = .{
        .path_env = "/usr/bin:/bin:/usr/sbin:/sbin",
        .language_files = &.{language_file},
    };
    var tree: std.json.ObjectMap = .empty;
    try tree.put(arena, "first.early", .{ .string = "first\n" });
    try tree.put(arena, "second.late", .{ .string = "second\n" });
    for (1..11) |number| {
        const path = try arena.print("{d}/clean.fk", .{number});
        try tree.put(arena, path, .{ .string = "clean\n" });
    }
    const cases = [_]struct { path: []const u8, diagnostic: []const u8 }{
        .{ .path = "first.early", .diagnostic = "lsp early: no diagnostics of first.early " ++
            "(early did not start: the server ended; not a clean result)" },
        .{ .path = "second.late", .diagnostic = "lsp late: no diagnostics of second.late " ++
            "(the server ended; not a clean result)" },
    };
    for (cases) |case| {
        const code = try arena.print(
            "local ok, report = check{{paths={{'{s}'}}}}\ntext(tostring(ok)); text(report)",
            .{case.path},
        );
        const got = try run_configured_case(arena, tree, code, options);
        try testing.expectEqualStrings(case.diagnostic, try check_rows(got, false));
    }
    for ([_]u32{ 8, 9, 10 }) |count| {
        var code: std.ArrayList(u8) = .empty;
        try code.appendSlice(arena, "local ok, report = check{paths={'1/clean.fk'");
        for (2..count + 1) |number| try code.print(arena, ",'{d}/clean.fk'", .{number});
        try code.appendSlice(arena, "}}\ntext(tostring(ok)); text(report)");
        const got = try run_configured_case(arena, tree, code.items, options);
        var rows = std.mem.splitScalar(u8, try check_rows(got, count == 8), '\n');
        for (1..9) |number| {
            const expected = try arena.print("lsp clean: no problems in {d}/clean.fk (push, <seconds> s)", .{number});
            try expect_check_report(rows.next() orelse return error.MissingDiagnostic, expected);
        }
        if (count > 8) {
            const expected = try arena.print(
                "lsp: {d} more {s} not asked (8 at most, or the call stopped; not a clean result)",
                .{ count - 8, if (count == 9) "file" else "files" },
            );
            try testing.expectEqualStrings(expected, rows.next() orelse return error.MissingDiagnostic);
        }
        try testing.expectEqual(null, rows.next());
    }
}

fn check_rows(got: Got, passed: bool) ![]const u8 {
    try testing.expect(!got.is_error);
    const flag, const report = std.mem.cutScalar(u8, got.text, '\n') orelse
        return error.NoToolResult;
    try testing.expectEqualStrings(if (passed) "true" else "false", flag);
    const start = std.mem.find(u8, report, "\nlsp ") orelse return error.MissingDiagnostic;
    const rows = report[start + 1 ..];
    const end = std.mem.find(u8, rows, "\n[outcome]") orelse
        std.mem.find(u8, rows, "\n\ntrace[") orelse rows.len;
    return rows[0..end];
}

// Wall-clock time is the only variable in the reference report.
fn expect_check_report(actual: []const u8, expected: []const u8) !void {
    const prefix, const suffix = std.mem.cut(u8, expected, "<seconds>").?;
    const tail = (std.mem.cut(u8, actual, prefix) orelse {
        try testing.expectEqualStrings(expected, actual);
        return;
    })[1];
    const seconds, const rest = std.mem.cut(u8, tail, " s)") orelse return error.MissingDuration;
    const whole, const fraction = std.mem.cutScalar(u8, seconds, '.') orelse
        return error.MissingDuration;
    _ = try std.fmt.parseInt(u32, whole, 10);
    try testing.expect(fraction.len == 1 and std.ascii.isDigit(fraction[0]));
    const annotations = std.mem.find(u8, rest, "\n[outcome]") orelse
        std.mem.find(u8, rest, "\n\ntrace[") orelse rest.len;
    try testing.expectEqualStrings(suffix[" s)".len..], rest[0..annotations]);
}

fn window(text: []const u8, at: usize) []const u8 {
    const from = @min(at -| 40, text.len);
    return text[from..@min(text.len, at + 120)];
}

test "codemode summary counts the outline of structured grep hits" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const fixture = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"src/main.zig":"fn value() void {}\n"}
    , .{});
    const path_env = "/usr/bin:/bin:/usr/sbin:/sbin";
    const got = try run_case(arena, fixture.object,
        \\tools.read{path='missing'}
        \\local g = tools.grep({pattern='value', path='src'}, {structured=true})
        \\text(type(g.items))
    , path_env);
    try testing.expect(got.is_error);
    try testing.expect(std.mem.startsWith(u8, got.text, "table\n\n[tool error: read]\n"));
    try testing.expect(std.mem.find(u8, got.text, "; 2 ok (2 read-only); 0 not run") != null);
    const no_outline = try run_case(arena, fixture.object,
        \\tools.grep({pattern='absent', path='src'}, {structured=true})
        \\tools.grep({pattern='value', path='src', body=true}, {structured=true})
        \\tools.read{path='missing'}
    , path_env);
    try testing.expect(no_outline.is_error);
    try testing.expect(std.mem.find(u8, no_outline.text, "summary: call 3 failed (line 3)") != null);
    try testing.expect(std.mem.find(u8, no_outline.text, "; 2 ok (2 read-only); 0 not run") != null);
}

test "codemode receiver: a script reads a job's id, state, exit and tail, a failure's ok and exit" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const fixture = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"a.txt":"a\n"}
    , .{});
    const path_env = "/usr/bin:/bin:/usr/sbin:/sbin";
    const scripts = [_][]const u8{
        \\local j = tools.bash({command="echo one", background=true}, {structured=true})
        \\assert(j.job == "b1", tostring(j.job))
        \\text("receiver ok")
        ,
        \\local j = tools.bash({command="echo one; echo two", background=true}, {structured=true})
        \\local r = tools.bash({job=j.job, wait=10}, {structured=true})
        \\assert(r.state == "ended", tostring(r.state))
        \\assert(r.exit == 0, tostring(r.exit))
        \\assert(r.tail == "one\ntwo", tostring(r.tail))
        \\text("receiver ok")
        ,
        \\local r = tools.bash({command="echo bad; exit 3"}, {structured=true})
        \\assert(r.ok == false, tostring(r.ok))
        \\assert(r.exit == 3, tostring(r.exit))
        \\text("receiver ok")
        ,
    };
    for (scripts) |script| {
        const got = try run_case(arena, fixture.object, script, path_env);
        if (got.is_error or !std.mem.startsWith(u8, got.text, "receiver ok")) {
            std.debug.print("got: {s}\n", .{got.text});
            return error.TestUnexpectedResult;
        }
    }
}

/// One chained example of the codemode description, run on the real tools.
const Example = struct {
    /// The start of the description line whose rest is the script.
    label: []const u8 = "",
    /// A call of the description's shell table, as written there. With no `code` it runs, as
    /// `text(desc)` when it is an expression.
    desc: []const u8 = "",
    /// The script: a former example of the text, kept as a test of the same chain.
    code: []const u8 = "",
    /// Lua that runs after the script: it prints the file the example changes.
    after: []const u8 = "",
    /// Each text the result holds.
    want: []const []const u8,
};

/// The fixture of the description examples: a 40-line C file with main on line 2.
fn example_tree(arena: Allocator) !std.json.ObjectMap {
    var a_c: std.Io.Writer.Allocating = .init(arena);
    try a_c.writer.writeAll("#include <stdio.h>\nint main(void)\n");
    for (3..41) |i| try a_c.writer.print("line {d}\n", .{i});
    const text = try std.json.Stringify.valueAlloc(arena, .{
        .@"src/a.go" = "package a\n\nfunc old_name() {}\n\nfunc use() { old_name() }\n",
        .@"src/b.go" = "package a\n\nfunc b() { old_name() }\n",
        .@"src/pkg/name.go" = "package fixture\n\n" ++
            "func Name() { /* retry SCOUT_BODY_ORACLE */ }\n\nfunc send() {}\n",
        .@"bench.json" = "{\"runs\":[{\"model\":\"haiku\",\"seconds\":12.5,\"errors\":2}]}",
        .@"f.jsonl" = "{\"a\":1}\n\n{\"a\":2}\n",
        .Makefile = "all:\n\t@printf 'build evidence\\n'\n",
        .@"src/a.c" = a_c.written(),
        .@"src/r.c" = "#include <stdio.h>\n#include <stddef.h>\n// old_name stays in comments\n" ++
            "int old_name(void);\nint use(void) { return old_name(); }\n",
        .@"src/s.c" = "#include <stdio.h>\nint s(void) { return old_name(); }\n",
    }, .{});
    return (try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{})).object;
}

test "codemode description examples: each published chain runs on the real tools" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const desc = @import("../codemode/description.zig").DESC_HEAD;
    const path_env = "/usr/bin:/bin:/usr/sbin:/sbin";
    // The refusal of inline code names these helper forms: the policy example runs them.
    const inline_code = @import("../policy/inline_code.zig");
    const why = (try inline_code.refusal(
        arena,
        .{ .io = testing.io, .cwd = "/tmp" },
        "python3 -c 'print(1)'",
    )).?;
    try testing.expect(std.mem.find(u8, why, "%!") == null);
    for ([_][]const u8{
        "local v=read_json(\"f.json\")",
        "for v in jsonl(\"f.jsonl\") do ... end",
        "re.gsub(s,[=[\\d+]=],\"N\")",
        "fmt(\"%-8s %5.1f\",name,x)",
    }) |form| try testing.expect(std.mem.find(u8, why, form) != null);
    const examples = [_]Example{
        .{
            .code =
            \\for _,i in ipairs(tools.grep({pattern=[=[old_name\(]=],path="src"},
            \\  {structured=true}).items) do
            \\  text(tools.read{path=i.path,offset=math.max(i.line-2,1),limit=5})
            \\  tools.edit{path=i.path,oldText=i.text,
            \\    newText=(i.text:gsub("old_name%(","new_name("))}
            \\end
            ,
            .after = "text(read_all('src/b.go'))",
            .want = &.{"package a\n\nfunc b() { new_name() }\n"},
        },
        .{
            .code =
            \\for _,r in ipairs(read_json("bench.json").runs) do
            \\  text(fmt("%-10s %5.1f s %3d errors",r.model,r.seconds,r.errors))
            \\end
            ,
            .want = &.{"haiku       12.5 s   2 errors"},
        },
        .{
            .desc = "Refactor: text(edit{glob=\"src/**/*.c\",steps={{find=[=[\\bold_name\\b]=]," ++
                "with=\"new_name\",regex=true,kinds={\"code\"}},{insert=\"#include <new.h>\"," ++
                "after=\"^[#]include \",last=true}}})",
            .code =
            \\local opts={glob="src/**/*.c",steps={{find=[=[\bold_name\b]=],with="new_name",
            \\  regex=true,kinds={"code"}},{insert="#include <new.h>",after="^[#]include ",
            \\  last=true}}}
            \\text(edit(opts))
            ,
            .after = "text(read_all('src/r.c'))",
            .want = &.{
                "3 replacements, 2 inserts and 0 deleted lines in 2 files\n" ++
                    "skipped by kind: 1 (comment 1)",
                "#include <stdio.h>\n#include <stddef.h>\n#include <new.h>\n" ++
                    "// old_name stays in comments\nint new_name(void);\n" ++
                    "int use(void) { return new_name(); }\n",
            },
        },
        .{
            .code =
            \\local v=read_json("bench.json"); local r=v.runs[1]; local n=0
            \\for v in jsonl("f.jsonl") do n=n+1 end
            \\local s="v12"; local name,x=r.model,r.seconds
            \\text(r.model.." "..r.seconds.."|"..n.." lines|"..re.gsub(s,[=[\d+]=],"N").." "..
            \\  select(2,re.gsub(s,[=[\d+]=],"N")).."|"..fmt("%-8s %5.1f",name,x))
            ,
            .want = &.{"haiku 12.5|2 lines|vN 1|haiku     12.5"},
        },
        .{
            .desc = "read{path=\"src/a.c\",offset=10,limit=31}",
            .want = &.{"\n  10\tline 10\n"},
        },
        .{
            .desc = "read({path=\"src/a.c\",limit=1},{structured=true}).total",
            .want = &.{"40"},
        },
        .{
            .desc = "grep{pattern=\"main\",path=\"src\",glob=\"*.c\"}",
            .want = &.{"int main(void)"},
        },
        .{
            .code =
            \\local r=tools.grep({pattern="main",path="src"},{structured=true})
            \\for _,i in ipairs(r.items) do text(i.path..":"..i.line.." "..i.text) end
            ,
            .want = &.{"src/a.c:2 int main(void)"},
        },
        .{ .code = "text(ls{path=\"src\"})", .want = &.{"a.c"} },
        .{ .code = "text(find{path=\"src\",pattern=\"*.c\"})", .want = &.{"a.c"} },
        .{
            .code =
            \\local r=tools.find({path='src',pattern='*.c',limit=1},{structured=true})
            \\assert(r.shown==1 and #r.items==1 and r.total==3 and r.truncated,json.encode(r))
            \\local s=tools.find{path='src',pattern='*.c',limit=1}
            \\assert(s.total==3 and s.shown==1 and s.truncated and #s.items==1); return 'ok'
            ,
            .want = &.{"ok"},
        },
        .{
            .code =
            \\local a=tools.read{path="src/a.c",offset=1,limit=20}
            \\local b=tools.read{path="src/r.c",offset=1,limit=20}; text(a); text(b)
            ,
            .want = &.{ "int main(void)", "int old_name(void);" },
        },
        .{ .label = "Small projection: ", .want = &.{"a.c"} },
        .{ .label = "Grep->read: ", .want = &.{"int main(void)"} },
        .{
            .code =
            \\local r=tools.read({path="src/a.go",symbol="old_name"},{structured=true})
            \\assert(r.lines==nil and r.text==nil); local i=r.items[1]
            \\text(i.path..":"..i.first.."-"..i.last)
            ,
            .want = &.{"src/a.go:3-3"},
        },
        .{
            .code =
            \\local s=[==[literal ]=] here]==]; assert(s=="literal ]=] here")
            \\local a,b=1,2; assert(a+b==3); local n=0; for _,v in ipairs({1,2}) do n=n+v end
            \\for k,v in pairs({a=1}) do assert(k=="a" and v==1) end
            \\for line in string.lines("a\nb") do assert(type(line)=="string"); n=n+1 end
            \\assert(n==5)
            \\assert(re.match("v12",[=[\d+]=])=="12" and string.match("v12","%d+")=="12")
            \\return "ok"
            ,
            .want = &.{"ok"},
        },
        .{
            .code =
            \\local r=tools.read({path="src/a.go",symbols={"old_name"}},{structured=true})
            \\text(r.items[1].text)
            ,
            .want = &.{"func old_name() {}"},
        },
        .{
            .code =
            \\local ok,e=pcall(function() return ("plain text").items end)
            \\assert(not ok and e:find("symbol/outline/region read: .items",1,true),e)
            \\assert(e:find("bash: .exit, .text, .tail, .spill",1,true),e)
            \\assert(not e:find(".out",1,true),e)
            \\local r=tools.bash({command="printf actual"},{structured=true})
            \\assert(r.exit==0 and type(r.text)=="string" and r.out==nil); return "ok"
            ,
            .want = &.{"ok"},
        },
        .{
            .code =
            \\local r=tools.bash({command="make"},{structured=true})
            \\assert(r.ok and r.exit==0 and type(r.tail)=="string")
            \\text({ok=r.ok,exit=r.exit,tail=r.tail,spill=r.spill})
            ,
            .want = &.{"build evidence"},
        },
        .{
            .desc = "tail{path=\"run.log\",n=30,match=\"ERROR\"}",
            .code =
            \\local c="seq 1 40 > run.log; echo ERROR x >> run.log"
            \\tools.bash{command=c.."; echo EXIT 0 >> run.log"}
            \\text(tail{path="run.log",n=30,match="ERROR"})
            \\text(wait_for{path="run.log",match="EXIT",seconds=120}.line)
            ,
            .want = &.{"EXIT 0"},
        },
        .{ .desc = "procs{match=\"X\"}", .code = "text(procs{match=\"X\"})", .want = &.{"pid"} },
        .{
            .code =
            \\tools.write{path="src/a.c",content="int x = old_name(1);\n"}
            \\local r=replace_all{paths={"src/a.c"},find=[=[old_name\(]=],with="new_name(",
            \\  regex=true,expect=1}; text(r.text)
            ,
            .want = &.{"1 replacements in 1 files"},
        },
        .{
            .desc = "local j=run({cmd=\"sleep 9; make\",background=true}," ++
                "{structured=true}).job; ...; " ++
                "local r=bash({job=j,wait=120},{structured=true})",
            .code =
            \\local j=run({cmd="sleep 1; true",background=true},{structured=true}).job
            \\local r=bash({job=j,wait=120},{structured=true}); text(r.state.." "..r.exit)
            ,
            .want = &.{"ended 0"},
        },
    };
    var failed: u32 = 0;
    for (examples, 1..) |example, number| {
        if (example.desc.len > 0 and std.mem.find(u8, desc, example.desc) == null) {
            std.debug.print("example {d}: the description lacks {s}\n", .{ number, example.desc });
            failed += 1;
            continue;
        }
        var code = example.code;
        if (code.len == 0 and example.desc.len > 0) {
            const statement = std.mem.startsWith(u8, example.desc, "for ") or
                std.mem.startsWith(u8, example.desc, "local ");
            code = if (statement) example.desc else try arena.print("text({s})", .{example.desc});
        }
        if (code.len == 0) {
            var lines = std.mem.splitScalar(u8, desc, '\n');
            while (lines.next()) |line| {
                if (std.mem.startsWith(u8, line, example.label)) code = line[example.label.len..];
            }
        }
        if (code.len == 0) {
            std.debug.print("example {d}: no line {s}\n", .{ number, example.label });
            failed += 1;
            continue;
        }
        if (example.after.len > 0) code = try arena.print("{s}\n{s}", .{ code, example.after });
        // A clean root: scout takes a doubled '/' for a folder outside the project.
        const got = try run_configured_case(arena, try example_tree(arena), code, .{
            .path_env = path_env,
        });
        var ok = !got.is_error;
        for (example.want) |want| ok = ok and std.mem.find(u8, got.text, want) != null;
        if (!ok) {
            std.debug.print("example {d}: {s}\ngot: {s}\n", .{ number, code, got.text });
            failed += 1;
        }
    }
    try testing.expectEqual(0, failed);
}

/// A project with a tests runner `run.sh`: it prints `out.txt` and exits with `rc.txt`.
fn runner_tree(arena: Allocator, files: []const [2][]const u8) !std.json.ObjectMap {
    var tree: std.json.ObjectMap = .empty;
    try tree.put(arena, "run.sh", .{ .string = "cat out.txt; echo \"names=$NAMES args=$*\"; " ++
        "exit $(cat rc.txt)\n" });
    for (files) |file| try tree.put(arena, file[0], .{ .string = file[1] });
    return tree;
}

const RUNNER_CHECKS = "{\"runners\":[{\"id\":\"tests\",\"run\":[\"sh\",\"run.sh\",\"{args}\"]," ++
    "\"env\":{\"NAMES\":\"{names}\"},\"format\":\"odin\",\"dirs\":[\"src/{arg}\"]}]";

test "tests helper: a failure has its body, the last commit and the code of its top frame" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const tree = try runner_tree(arena, &.{
        .{ ".ymir/checks.json", RUNNER_CHECKS ++ "}" },
        .{ "src/pk/p_test.odin", "package pk\n\nimport \"core:testing\"\n\n@(test)\n" ++
            "test_one :: proc(t: ^testing.T) {\n\tx := 1\n\ttesting.expect_value(t, x, 2)\n}\n" },
        .{ "out.txt", "FAIL pk (1s)\n[ERROR] --- [d] [p_test.odin:8:test_one()] want 2, got 1" ++
            "\n\nFinished 2 tests in 1ms. 1 test failed.\n - pk.test_one\twant 2, got 1\n" },
        .{ "rc.txt", "1\n" },
    });
    const got = try run_configured_case(arena, tree,
        \\local t=tests{packages={'pk'},names={'pk.test_one','pk.b'}}
        \\local f=t.failures[1] or {}
        \\local fr=(f.frames or {})[1] or {}
        \\local want='FAIL 1 of 2 tests\n"src/pk/p_test.odin"[1]'..
        \\  '{line,test,message,last_change,code:raw}:\n  8,pk.test_one,"want 2, got 1",'..
        \\  tostring(f.commit)..',testing.expect_value(t, x, 2)'
        \\local rows={'ok='..tostring(t.ok),'exit='..tostring(t.exit_code),
        \\  'passed='..tostring(t.passed),'failed='..tostring(t.failed),'ran='..tostring(t.ran),
        \\  'failures='..#t.failures,'path='..tostring(f.path),'line='..tostring(f.line),
        \\  'message='..tostring(f.message),'frame='..tostring(fr.path)..':'..tostring(fr.line)..
        \\  ' '..tostring(fr.symbol)..' | '..tostring(fr.text)..' | '..tostring(fr.signature),
        \\  'commit_init='..tostring(type(f.commit)=='string' and #f.commit>8
        \\    and f.commit:sub(-5)==' init'),
        \\  'text_equal='..tostring((t.text:match('^(.-)\n\nSource at the failures:\n')
        \\    or t.text)==want),
        \\  'log='..tostring(read_all(t.log):find('names=pk.test_one,pk.b args=pk',1,true)~=nil),
        \\  'body=['..tostring(f.body)..']'}
        \\text(table.concat(rows,'\n')..'\n--\n'..t.text)
    , .{ .path_env = "/usr/bin:/bin:/usr/sbin:/sbin" });
    errdefer std.debug.print("got: {s}\n", .{got.text});
    const want = "ok=false\nexit=1\npassed=1\nfailed=1\nran=2\nfailures=1\n" ++
        "path=src/pk/p_test.odin\nline=8\nmessage=want 2, got 1\n" ++
        "frame=src/pk/p_test.odin:8 test_one | testing.expect_value(t, x, 2) | " ++
        "@(test) test_one :: proc(t: ^testing.T)\n" ++
        "commit_init=true\ntext_equal=true\nlog=true\n" ++
        "body=[test_one :: proc(t: ^testing.T) {\n\tx := 1\n" ++
        "\ttesting.expect_value(t, x, 2)\n}]\n--\n";
    try testing.expect(!got.is_error);
    try testing.expectEqualStrings(want, got.text[0..@min(want.len, got.text.len)]);
}

test "tests helper: a cached pass of a package that no longer compiles is a failure" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const tree = try runner_tree(arena, &.{
        .{ ".ymir/checks.json", "{\"checks\":[{\"id\":\"pk\",\"include\":[\"*.pk\"]," ++
            "\"run\":[\"sh\",\"chk.sh\",\"{dir}\"],\"per\":\"dir\"}]," ++
            RUNNER_CHECKS[1..] ++ "}" },
        .{ "chk.sh", "case \"$1\" in *src/pk*) " ++
            "echo 'src/pk/p.pk:3:6: error: Undeclared name: undefined_x'; exit 1;; esac\n" },
        .{ "src/pk/p.pk", "a\nb\nc := undefined_x\n" },
        .{ "src/ok/o.pk", "fine\n" },
        .{ "out.txt", "cached pk\ncached ok\n" },
        .{ "rc.txt", "0\n" },
    });
    const got = try run_configured_case(arena, tree,
        \\local t=tests{packages={'pk','ok'}}
        \\local f=t.failures[1] or {}
        \\text('ok='..tostring(t.ok)..' exit='..tostring(t.exit_code)..' cached='..t.cached..
        \\  ' failed='..t.failed..' failures='..#t.failures..'\n'..tostring(f.pkg)..' '..
        \\  tostring(f.path)..':'..tostring(f.line)..' '..tostring(f.message))
    , .{ .path_env = "/usr/bin:/bin:/usr/sbin:/sbin" });
    errdefer std.debug.print("got: {s}\n", .{got.text});
    try testing.expect(!got.is_error);
    const want = "ok=false exit=0 cached=2 failed=1 failures=1\n" ++
        "pk src/pk/p.pk:3 Undeclared name: undefined_x\n";
    try testing.expectEqualStrings(want, got.text[0..@min(want.len, got.text.len)]);
}

test "tests helper: named tests count when the runner printed no count; none ran is a failure" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const tree = try runner_tree(arena, &.{
        .{ ".ymir/checks.json", RUNNER_CHECKS ++ "}" },
        .{ "src/pk/p_test.odin", "package pk\n\nimport \"core:testing\"\n\n@(test)\n" ++
            "test_one :: proc(t: ^testing.T) {}\n\n@(test) test_two :: proc(t: ^testing.T) {}\n" },
        .{ "out.txt", "" },
        .{ "rc.txt", "0\n" },
    });
    const got = try run_configured_case(arena, tree,
        \\local function run(out, rc, packages, names)
        \\  tools.write{path='out.txt',content=out}
        \\  tools.write{path='rc.txt',content=rc..'\n'}
        \\  local t=tests{packages=packages,names=names}
        \\  local f=t.failures[1] or {}
        \\  local rows={'ok='..tostring(t.ok),'passed='..t.passed,'failed='..t.failed,
        \\    'ran='..t.ran,'cached='..t.cached,'cached_tests='..tostring(t.cached_tests),
        \\    'uncounted='..tostring(t.uncounted),'message='..tostring(f.message),
        \\    'text='..t.text:match('^[^\n]*')}
        \\  return table.concat(rows,' ')
        \\end
        \\local fin='Fin'..'ished'
        \\text(table.concat({
        \\  run('ok   pk (1s) \n',0,{'pk'},{'test_one','pk.test_two'}),
        \\  run('cached pk\n',0,{'pk'},{'pk.test_one'}),
        \\  run('cached zz\n',0,{'zz'},{'test_one'}),
        \\  run('ok   pk (1s) \n',0,{'pk'},{'test_nope'}),
        \\  run('FAIL pk (1s)\nNo tests to run.\nno test matched NAMES=test_nope\nFAILED: pk\n',
        \\    1,{'pk'},{'test_nope'}),
        \\  run('ok   pk (1s) '..fin..' 0 tests in 1ms.\n',0,{'pk'},{}),
        \\  run('ok   pk (1s) '..fin..' 1 test in 1ms.\n',0,{'pk'},{'test_one'}),
        \\},'\n')..'\n--')
    , .{ .path_env = "/usr/bin:/bin:/usr/sbin:/sbin" });
    errdefer std.debug.print("got: {s}\n", .{got.text});
    const cached = "(1 cached: passed before with these same files; not run again)";
    const none = "0 tests ran: no test named test_nope in src/pk";
    const want = "ok=true passed=2 failed=0 ran=2 cached=0 cached_tests=nil uncounted=nil " ++
        "message=nil text=ok 2 tests, 0 leaks\n" ++
        "ok=true passed=1 failed=0 ran=0 cached=1 cached_tests=1 uncounted=nil " ++
        "message=nil text=ok 1 test " ++ cached ++ ", 0 leaks\n" ++
        "ok=true passed=1 failed=0 ran=0 cached=1 cached_tests=1 uncounted=nil " ++
        "message=nil text=ok 1 test " ++ cached ++ ", 0 leaks\n" ++
        "ok=false passed=0 failed=1 ran=1 cached=0 cached_tests=nil uncounted=1 " ++
        "message=" ++ none ++ " text=FAIL 0 tests ran\n" ++
        "ok=false passed=0 failed=1 ran=1 cached=0 cached_tests=nil uncounted=nil " ++
        "message=" ++ none ++ " text=FAIL 0 tests ran\n" ++
        "ok=false passed=0 failed=1 ran=1 cached=0 cached_tests=nil uncounted=nil " ++
        "message=0 tests ran in src/pk text=FAIL 0 tests ran\n" ++
        "ok=true passed=1 failed=0 ran=1 cached=0 cached_tests=nil uncounted=nil " ++
        "message=nil text=ok 1 test, 0 leaks\n--";
    try testing.expect(!got.is_error);
    try testing.expectEqualStrings(want, got.text[0..@min(want.len, got.text.len)]);
}

test "codemode find and ls: file names that look like result marks stay paths in every form" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const fixture = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"No files.txt":"text\n","[notes].txt":"text\n","[cut: notes].txt":"text\n",
        \\ "No files":"text\n"}
    , .{});
    const got = try run_case(arena, fixture.object,
        \\for _,name in ipairs({'find','ls'}) do
        \\  for _,structured in ipairs({false,true}) do
        \\    local args={path='.'}; if name=='find' then args.pattern='*' end
        \\    local r=tools[name](args,{structured=structured})
        \\    assert(r.total==#r.items and r.shown==#r.items and not r.truncated,tostring(r))
        \\    local found={}; for _,p in ipairs(r.items) do found[p]=true end
        \\    for _,p in ipairs({'No files.txt','[notes].txt','[cut: notes].txt','No files'}) do
        \\      assert(found[p],p..': '..tostring(r))
        \\    end
        \\  end
        \\end
        \\return 'ok'
    , "/usr/bin:/bin:/usr/sbin:/sbin");
    if (got.is_error or !std.mem.startsWith(u8, got.text, "ok")) {
        std.debug.print("got: {s}\n", .{got.text});
        return error.TestUnexpectedResult;
    }
}

test "description: Edit and check keeps the edit and runs the test only on a pass" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const desc = @import("../codemode/description.zig").DESC_HEAD;
    const label = "Edit and check: ";
    var example: []const u8 = "";
    var lines = std.mem.splitScalar(u8, desc, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, label)) example = line[label.len..];
    }
    try testing.expect(example.len > 0);
    // Only the fixture path, the claim (tested apart) and the project test command change.
    var code = try std.mem.replaceOwned(u8, arena, example, "src/a.c", "src/a.fixture");
    code = try std.mem.replaceOwned(u8, arena, code, "claim{paths={p}}; ", "");
    code = try std.mem.replaceOwned(u8, arena, code, "<test>", "printf tested > tested");
    // The example ends the chunk on a failed check: it runs in a function, then the disk shows.
    const script = try arena.print(
        \\(function() {s} end)()
        \\text(read_all("src/a.fixture"))
        \\text("tested=" .. tostring((pcall(read_all, "tested"))))
    , .{code});
    for ([_]bool{ true, false }) |pass| {
        var tree: std.json.ObjectMap = .empty;
        try tree.put(arena, ".ymir/checks.json", .{ .string = "{checks:[{id:'fixture-check'," ++
            " include:['*.fixture'], run:['cat','check-result'], per:'root'}]}" });
        try tree.put(arena, "src/a.fixture", .{ .string = "a = 1\n" });
        try tree.put(arena, "check-result", .{
            .string = if (pass) "" else "src/a.fixture:1:1: error: fixture failure\n",
        });
        const got = try run_case(arena, tree, script, "/usr/bin:/bin:/usr/sbin:/sbin");
        errdefer std.debug.print("pass={}\ngot: {s}\n", .{ pass, got.text });
        try testing.expect(!got.is_error);
        try testing.expect(std.mem.find(u8, got.text, "fixture-check") != null);
        try testing.expectEqual(!pass, std.mem.find(u8, got.text, "fixture failure") != null);
        // A failed check does not roll back the edit, and it skips the test command.
        try testing.expect(std.mem.find(u8, got.text, "a = 3\n") != null);
        const tested = if (pass) "tested=true" else "tested=false";
        try testing.expect(std.mem.find(u8, got.text, tested) != null);
        // Reading items from check's first value: both correction clauses, no older advice.
        const misuse = try run_case(arena, tree,
            \\local out=check{paths={"src/a.fixture"}}; text(out.items)
        , "/usr/bin:/bin:/usr/sbin:/sbin");
        errdefer std.debug.print("misuse: {s}\n", .{misuse.text});
        try testing.expect(misuse.is_error);
        const clauses = [_][]const u8{
            "check{...} returns ok, report, items",
            "report is text, not a table",
        };
        for (clauses) |clause| try testing.expect(std.mem.find(u8, misuse.text, clause) != null);
        try testing.expect(std.mem.find(u8, misuse.text, "out.items: the diagnostics") == null);
    }
}

test "write_edit_string_validation: a wrong write or edit argument names its field" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const fixture = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"victim.txt":"preserve sentinel"}
    , .{});
    const got = try run_configured_case(arena, fixture.object,
        \\local function e(f, a) local ok, err = pcall(f, a); assert(not ok); text(err) end
        \\e(tools.write, {path='victim.txt', content=17})
        \\e(tools.write, {path='new.txt', content=false})
        \\e(tools.edit, {path='victim.txt', oldText='preserve sentinel', newText=json.null})
        \\e(tools.edit, {path='victim.txt', edits={{oldText='preserve', newText='changed'},
        \\  {oldText='sentinel', newText={}}}})
        \\e(tools.edit, {path='victim.txt', edits={}})
        \\e(tools.edit, {path='victim.txt', edits='x'})
        \\e(tools.edit, {path='victim.txt', edits={'x'}})
        \\e(tools.write, {path='a\0b', content='x'})
        \\tools.edit{path='victim.txt', edits={{oldText='preserve', newText='kept'}},
        \\  oldText='sentinel', newText='lost'}
        \\text(read_all('victim.txt'))
        \\tools.edit{path='victim.txt', oldText='kept sentinel', newText=''}
        \\tools.write{path='empty.txt', content=''}
        \\text('[' .. read_all('victim.txt') .. read_all('empty.txt') .. ']')
    , .{ .path_env = "/usr/bin:/bin", .double_slash = true, .absent = "repo/new.txt" });
    errdefer std.debug.print("{s}\n", .{got.text});
    const nothing = " Nothing from this call was written to the target file.\n";
    const expected = "invalid write arguments: content must be a string\n" ++
        "invalid write arguments: content must be a string\n" ++
        "invalid edit arguments: newText must be a string" ++ nothing ++
        "invalid edit arguments: edit 2: newText must be a string" ++ nothing ++
        // edits={} is an empty object, as json.encode writes it.
        "invalid edit arguments: edits must be an array" ++ nothing ++
        "invalid edit arguments: edits must be an array" ++ nothing ++
        "invalid edit arguments: edit 1 must be an object" ++ nothing ++
        "invalid write arguments: path must not contain NUL bytes\n" ++
        // edits wins over a top-level oldText.
        "kept sentinel\n" ++
        // Empty strings are valid: both files end empty.
        "[]\n";
    try testing.expect(std.mem.startsWith(u8, got.text, expected));
}

// reference: src/agent_core/cm_text_golden_test.odin:122
test "codemode text golden: each case gives the recorded provider text and is_error" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var lines = std.mem.splitScalar(u8, GOLDEN, '\n');
    var tree_arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer tree_arena.deinit();
    const memory = tree_arena.allocator();
    const head = lines.next() orelse return error.MissingGoldenTree;
    const stored = try std.json.parseFromSliceLeaky(
        struct { tree: std.json.Value },
        memory,
        head,
        .{},
    );
    try testing.expectEqual(.object, std.meta.activeTag(stored.tree));
    var tree: std.json.ObjectMap = .{};
    for (GOLDEN_TREE) |file| {
        const recorded = stored.tree.object.get(file.path) orelse return error.MissingGoldenFile;
        try testing.expectEqual(.string, std.meta.activeTag(recorded));
        try testing.expectEqualStrings(file.text, recorded.string);
        try tree.put(memory, file.path, .{ .string = file.text });
    }
    try testing.expectEqual(GOLDEN_TREE.len, stored.tree.object.count());
    var expected: std.StringHashMapUnmanaged(Case) = .empty;
    for (0..CASES) |_| {
        const line = lines.next() orelse return error.MissingGoldenCase;
        const case = try std.json.parseFromSliceLeaky(Case, memory, line, .{});
        if (expected.contains(case.name)) return error.DuplicateGoldenCase;
        try expected.put(memory, case.name, case);
    }
    try testing.expectEqualStrings("", lines.rest());
    var output: std.Io.Writer.Allocating = .init(memory);
    defer output.deinit();
    const header = .{ .tree = std.json.Value{ .object = tree } };
    try std.json.Stringify.value(header, .{}, &output.writer);
    try output.writer.writeByte('\n');
    var count: u32 = 0;
    var failed: u32 = 0;
    var later: u32 = 0;
    var want_buffer: [WINDOW_BYTES_MAX]u8 = undefined;
    var got_buffer: [WINDOW_BYTES_MAX]u8 = undefined;
    for (GOLDEN_CASES) |input| {
        count += 1;
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const case = expected.get(input.name) orelse {
            std.debug.print("{s}: no golden\n", .{input.name});
            return error.MissingGoldenCase;
        };
        try testing.expectEqualStrings(input.code, case.code);
        const got = try run_case(arena, tree, input.code, "/usr/bin:/bin:/usr/sbin:/sbin");
        try std.json.Stringify.value(Case{
            .name = input.name,
            .code = input.code,
            .text = got.text,
            .is_error = got.is_error,
        }, .{}, &output.writer);
        try output.writer.writeByte('\n');
        const gap = LATER.get(case.name);
        const same_error = got.is_error == case.is_error;
        const diff = std.mem.findDiff(u8, case.text, got.text);
        if (same_error and diff == null) {
            if (gap) |waits| {
                failed += 1;
                try metric.line(
                    "codemode_text {s}: passes now: remove it from LATER ({t})",
                    .{ case.name, waits },
                );
            }
            continue;
        }
        if (gap) |waits| {
            later += 1;
            try metric.line("codemode_text {s}: later ({t})", .{ case.name, waits });
        } else {
            failed += 1;
        }
        if (!same_error) {
            try metric.line(
                "codemode_text {s}: is_error {} not {}",
                .{ case.name, got.is_error, case.is_error },
            );
            continue;
        }
        const at = diff.?;
        try metric.line("codemode_text {s}: differs at byte {d}; want \"{s}\"; got \"{s}\"", .{
            case.name,
            at,
            escaped(&want_buffer, window(case.text, at)),
            escaped(&got_buffer, window(got.text, at)),
        });
    }
    try metric.line(
        "codemode_text: {d} passed, {d} failed, {d} later, of {d}",
        .{ count - failed - later, failed, later, count },
    );
    try testing.expectEqual(@as(u32, CASES), count);
    try testing.expectEqual(@as(u32, 0), failed);
    // Check regeneration in a private fixture, never against the checked-in golden.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "golden.jsonl", .data = output.written() });
}
