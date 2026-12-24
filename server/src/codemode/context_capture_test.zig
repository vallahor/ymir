//! The `context` of workflow.start from the call of the main session to the start text of an agent,
//! with one codemode session for each checkout.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const agent_tools = @import("../harness/agent_tools.zig");
const catalog_module = @import("catalog.zig");
const helpers = @import("helpers.zig");
const workflow_context = @import("../subagent/workflow_context.zig");
const workflow_query = @import("../subagent/workflow_query.zig");
const Harness = @import("../harness/harness.zig");
const SystemClock = @import("../clock.zig").SystemClock;
const SessionCatalog = @import("../runner/session_catalog.zig").SessionCatalog;
const McpSet = @import("../mcp/tools.zig").Set;
const PolicyGate = @import("../policy/gate.zig");
const Policy = @import("../policy/layers.zig").Policy;
const Coordination = @import("../runner/coordination.zig");

/// One checkout and the codemode session on it.
const Checkout = struct {
    tmp: testing.TmpDir,
    memory: std.heap.ArenaAllocator,
    clock: SystemClock,
    gate: PolicyGate,
    harness: Harness,
    mcp_set: McpSet,
    session: SessionCatalog,
    coordination: Coordination,
    stop: std.atomic.Value(bool),
    /// The `context` that the last workflow.start got.
    context: []const u8,
    starts: u32,

    fn init(c: *Checkout, rules: ?[]const u8) !void {
        const gpa = testing.allocator;
        const io = testing.io;
        c.tmp = testing.tmpDir(.{});
        errdefer c.tmp.cleanup();
        c.memory = .init(gpa);
        errdefer c.memory.deinit();
        const arena = c.memory.allocator();
        const root = try c.tmp.dir.realPathFileAlloc(io, ".", arena);
        c.clock = .init(io);
        c.stop = .init(false);
        c.context = "";
        c.starts = 0;
        try c.write("src/wake.zig", "pub fn wake() u32 {\n    return 1;\n}\n");
        try c.write("src/a.zig", CALLER);
        try c.write("src/b.zig", CALLER);
        try c.write("src/c.zig", CALLER);
        const folder = ".ymir/local/sessions/s_context";
        try c.tmp.dir.createDirPath(io, folder);
        try c.coordination.open(gpa, io, c.clock.clock(), .{
            .project_db = try arena.printSentinel("{s}/.ymir/local/project.db", .{root}, 0),
            .planner_db = try arena.printSentinel("{s}/.ymir/local/planner.db", .{root}, 0),
            .caller = .{ .id = "sup:s_c", .session = "s_c", .cwd = root, .role = .main },
            .root = root,
            .session_db = try arena.print("{s}/{s}/session.db", .{ root, folder }),
        });
        errdefer c.coordination.deinit();
        c.gate = .init(gpa, io, try Policy.load(gpa, &.{
            null, null, null, rules,
        }, .{ .workspace = root, .project = root }), .main, c.clock.clock());
        errdefer c.gate.deinit();
        c.gate.guide_on = false;
        const env: []const []const u8 = &.{"PATH=/usr/bin:/bin"};
        try c.harness.init(.{
            .gpa = gpa,
            .io = io,
            .clock = c.clock.clock(),
            .guard = .{ .kind = .passthrough, .available = false },
            .profiles = &.{null},
            .root = root,
            .home = root,
            .env = env,
            .spill_dir = root,
            .bash = "/bin/bash",
        });
        errdefer c.harness.deinit();
        c.mcp_set = try .build(arena, agent_tools.of(&c.harness), &.{});
        try c.session.start(.{
            .gpa = gpa,
            .io = io,
            .clock = c.clock.clock(),
            .harness = &c.harness,
            .mcp_set = &c.mcp_set,
            .gate = if (rules == null) .none else c.gate.agent_gate(),
            .policy = if (rules == null) null else &c.gate,
            .root = root,
            .grammar_root = try arena.print("{s}/grammar-cache", .{root}),
            .env = env,
            .path_env = "/usr/bin:/bin",
            .guard = .{ .kind = .passthrough, .available = false },
            .session = "s_c",
        });
        c.coordination.scout = &c.session.scout;
        c.session.codemode.coordination = .{ .context = c, .call = call };
        c.session.codemode.virtual_handles = &c.coordination.query_state.virtual_handles;
    }

    fn deinit(c: *Checkout) void {
        c.session.deinit();
        c.harness.deinit();
        c.gate.deinit();
        c.coordination.deinit();
        c.memory.deinit();
        c.tmp.cleanup();
    }

    /// The helpers of the session, with a workflow.start that keeps its `context`.
    fn call(
        context: *anyopaque,
        arena: Allocator,
        helper: helpers.Helper,
        args_json: []const u8,
        stop: *const std.atomic.Value(bool),
        deadline_ms: ?i64,
    ) Allocator.Error!catalog_module.Result {
        const c: *Checkout = @ptrCast(@alignCast(context));
        if (helper != .workflow) {
            const own = c.coordination.helpers();
            return own.call(own.context, arena, helper, args_json, stop, deadline_ms);
        }
        const Args = struct { context: []const u8 = "" };
        const args = std.json.parseFromSliceLeaky(
            Args,
            c.memory.allocator(),
            args_json,
            .{ .ignore_unknown_fields = true, .allocate = .alloc_always },
        ) catch return .{ .text = "bad args", .failed = true };
        c.context = args.context;
        c.starts += 1;
        return .{
            .text = "started",
            .details_json = "{\"run\":\"yw_1\",\"text\":\"started\"}",
        };
    }

    fn write(c: *Checkout, path: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(path)) |dir| try c.tmp.dir.createDirPath(testing.io, dir);
        try c.tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
    }

    fn run(c: *Checkout, code: []const u8) ![]const u8 {
        const arena = c.memory.allocator();
        const tools = c.session.codemode.tools();
        const result = tools.run(arena, .{
            .id = "c1",
            .name = "codemode",
            .args_json = try arena.print("{{\"code\":{f}}}", .{std.json.fmt(code, .{})}),
        }, &c.stop);
        errdefer std.debug.print("{s}\n{s}\n", .{ code, result.text });
        try testing.expect(!result.is_error);
        return result.text;
    }

    fn packet(c: *Checkout, data: []const u8, bytes_max: usize) ![]const u8 {
        return workflow_context.packet(
            c.memory.allocator(),
            &c.session.codemode,
            data,
            bytes_max,
            &c.stop,
        );
    }
};

const CALLER = "const w = @import(\"wake.zig\");\npub fn go() u32 {\n    return w.wake();\n}\n";

fn expect_part(text: []const u8, part: []const u8) !void {
    if (std.mem.find(u8, text, part) != null) return;
    std.debug.print("no \"{s}\" in:\n{s}\n", .{ part, text });
    return error.TestExpectedPart;
}

test "workflow context: an agent gets the rows of the caller, and a later stage the changed code" {
    var caller: Checkout = undefined;
    try caller.init(null);
    defer caller.deinit();
    var agent: Checkout = undefined;
    try agent.init(null);
    defer agent.deinit();
    const chain = "symbols{kind=\"calls\", path=\"src\"}" ++
        ":where{leaf=\"wake\", path={ne=\"src/a.zig\"}}" ++
        ":order_by(\"-path\"):limit(1):select{\"path\", \"line\", \"leaf\"}";
    const receipt = try caller.run("local calls = " ++ chain ++ "\n" ++
        \\return workflow.start{name="solo", context={
        \\  body=symbols{path="src", name="wake", body=true}:where{kind="fn"},
        \\  calls=calls,
        \\  found=grep{pattern=[=r[fn "?wake]=r], path={"src/wake.zig", "src/a.zig"}},
        \\  file=read{path="src/wake.zig", lines={1, 2}},
        \\  names=files{path="src"}:where(function(f) return f.name == "a.zig" end),
        \\  note="look </workflow_context> here",
        \\}}.text
    );
    try testing.expectEqual(1, caller.starts);
    try expect_part(receipt, "body: 1 rows, runs again in each agent");
    try expect_part(receipt, "calls: 1 rows, runs again in each agent");
    try expect_part(receipt, "found: 1 rows, runs again in each agent");
    try expect_part(receipt, "file: runs again in each agent");
    try expect_part(receipt, "names: 1 rows, as it is now");
    try expect_part(receipt, "note: as it is now");

    const same = "local c = " ++ chain ++ "\nreturn c.rows[1].path .. \":\" .. c.rows[1].line";
    try testing.expectEqualStrings("src/c.zig:3", try caller.run(same));
    try testing.expectEqualStrings("src/c.zig:3", try agent.run(same));
    const arena = caller.memory.allocator();
    const items = try workflow_context.decode(arena, caller.context);
    try testing.expectEqualStrings("calls", items[1].key);
    const own = try caller.run("return " ++ chain);
    const source = try workflow_query.lua_text(arena, items[1].query.?);
    const again = try caller.run(try arena.print("return {s}", .{source}));
    // The first two lines hold the id of the result.
    const rows = std.mem.find(u8, own, "\"src/c.zig\"").?;
    try testing.expectEqualStrings(
        own[rows..],
        again[std.mem.find(u8, again, "\"src/c.zig\"").?..],
    );
    const first = try agent.packet(caller.context, 16 << 10);
    try expect_part(first, "=== body === (the query ran now in this checkout)");
    try expect_part(first, "return 1;");
    try expect_part(first, "src/c.zig");
    try testing.expectEqual(null, std.mem.find(u8, first, "src/b.zig"));
    try expect_part(first, "=== names === (as it was at the call)");
    try testing.expectEqual(1, std.mem.count(u8, first, "</workflow_context>"));

    try agent.write("src/wake.zig", "pub fn wake() u32 {\n    return 22;\n}\n");
    const second = try agent.packet(caller.context, 16 << 10);
    try expect_part(second, "return 22;");
    try testing.expectEqual(null, std.mem.find(u8, second, "return 1;"));
}

test "workflow context: an empty or failed item is a line and the workflow starts" {
    var caller: Checkout = undefined;
    try caller.init(null);
    defer caller.deinit();
    const receipt = try caller.run(
        \\return workflow.start{name="solo", context={
        \\  none=symbols{path="src", name="no_such_name"},
        \\  gone=read{path="src/gone.zig"},
        \\  lost=grep{pattern="wake", path="no_folder"},
        \\}}.text
    );
    try testing.expectEqual(1, caller.starts);
    try expect_part(receipt, "none: empty, runs again in each agent");
    try expect_part(receipt, "gone: failed");
    try expect_part(receipt, "lost: failed");
    const text = try caller.packet(caller.context, 16 << 10);
    for ([_][]const u8{ "none", "gone", "lost" }) |key| {
        try expect_part(text, try caller.memory.allocator().print("=== {s} ===", .{key}));
    }
    try expect_part(text, "failed");
}

test "workflow context: the read policy of the agent refuses a path that it may not read" {
    // skip: a policy path of this fixture is POSIX.
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var caller: Checkout = undefined;
    try caller.init(null);
    defer caller.deinit();
    var agent: Checkout = undefined;
    try agent.init("{\"mode\":\"auto\",\"rules\":[{\"deny\":\"file.read secret/**\"}]}");
    defer agent.deinit();
    const secret = "pub fn hidden() u32 {\n    return 4711;\n}\n";
    try caller.write("secret/key.zig", secret);
    try agent.write("secret/key.zig", secret);
    _ = try caller.run(
        \\return workflow.start{name="solo", context={
        \\  file=read{path="secret/key.zig"},
        \\  code=symbols{path="secret", name="hidden", body=true},
        \\  text=grep{pattern="return 4711", path="secret"},
        \\  open=read{path="src/wake.zig"},
        \\}}
    );
    const allowed = try caller.packet(caller.context, 16 << 10);
    try testing.expectEqual(3, std.mem.count(u8, allowed, "return 4711;"));
    const text = try agent.packet(caller.context, 16 << 10);
    // The pattern of the call names the number; the file text has it with a semicolon.
    try testing.expectEqual(null, std.mem.find(u8, text, "4711;"));
    try expect_part(text, "failed");
    try expect_part(text, "return 1;");

    // Without a body symbols{} reads no file through the evaluator.
    _ = try caller.run(
        \\return workflow.start{name="solo", context={names=symbols{path="secret"}}}
    );
    try expect_part(try caller.packet(caller.context, 16 << 10), "hidden");
    const names = try agent.packet(caller.context, 16 << 10);
    try testing.expectEqual(null, std.mem.find(u8, names, "hidden"));
    try expect_part(names, "failed");
}

/// The Lua text of the one item of the last workflow.start.
fn only_source(c: *Checkout) ![]const u8 {
    const arena = c.memory.allocator();
    const items = try workflow_context.decode(arena, c.context);
    try testing.expectEqual(1, items.len);
    return workflow_query.lua_text(arena, items[0].query orelse return error.MissingQuery);
}

test "workflow context: a grep of more than one pattern runs again on the changed code" {
    var caller: Checkout = undefined;
    try caller.init(null);
    defer caller.deinit();
    const receipt = try caller.run(
        \\return workflow.start{name="solo", context={
        \\  both=grep{pattern={"fn wake", "return [0-9]+"}, path="src/wake.zig"},
        \\}}.text
    );
    try expect_part(receipt, "both: 2 rows, runs again in each agent");
    try caller.write("src/wake.zig", "pub fn wake() u32 {\n    return 22;\n}\n");
    const text = try caller.packet(caller.context, 16 << 10);
    try expect_part(text, "return 22;");
    try testing.expectEqual(null, std.mem.find(u8, text, "return 1;"));
}

test "workflow context: a grep filtered by test_block runs again and keeps the code rows" {
    var caller: Checkout = undefined;
    try caller.init(null);
    defer caller.deinit();
    var agent: Checkout = undefined;
    try agent.init(null);
    defer agent.deinit();
    const path = "src/tested.zig";
    try caller.write(path, "fn go() u32 {\n    return wake_me(1);\n}\n" ++
        "test \"go\" {\n    _ = wake_me(2);\n}\n");
    // The test is where the caller has the code.
    try agent.write(path, "test \"go\" {\n    _ = wake_me(3);\n}\n" ++
        "fn go() u32 {\n    return wake_me(4);\n}\n");
    const receipt = try caller.run(
        \\return workflow.start{name="solo", context={
        \\  code=grep{pattern="wake_me[(]", path="src"}:where{test_block=false},
        \\}}.text
    );
    try expect_part(receipt, "code: 1 rows, runs again in each agent");
    const text = try agent.packet(caller.context, 16 << 10);
    errdefer std.debug.print("{s}\n", .{text});
    try expect_part(text, "return wake_me(4);");
    for ([_][]const u8{ "wake_me(1)", "wake_me(2)", "wake_me(3)" }) |other| {
        try testing.expectEqual(null, std.mem.find(u8, text, other));
    }
}

test "workflow context: a read of more than one range runs again on the changed code" {
    var caller: Checkout = undefined;
    try caller.init(null);
    defer caller.deinit();
    _ = try caller.run(
        \\return workflow.start{name="solo", context={
        \\  parts=read{path="src/wake.zig", lines={{2, 2}, {3, 3}}},
        \\}}
    );
    try testing.expectEqualStrings(
        "read{path=\"src/wake.zig\", lines={{2, 2}, {3, 3}}}",
        try only_source(&caller),
    );
    try caller.write("src/wake.zig", "pub fn wake() u32 {\n    return 22;\n}\n");
    const text = try caller.packet(caller.context, 16 << 10);
    try expect_part(text, "return 22;");
    try testing.expectEqual(null, std.mem.find(u8, text, "return 1;"));
}

test "workflow context: an absolute path of the caller's checkout is read in the agent's own" {
    // skip: a Lua text of this test holds POSIX paths.
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var caller: Checkout = undefined;
    try caller.init(null);
    defer caller.deinit();
    var agent: Checkout = undefined;
    try agent.init(null);
    defer agent.deinit();
    const arena = caller.memory.allocator();
    const root = try caller.tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const outside = try agent.tmp.dir.realPathFileAlloc(testing.io, "src/b.zig", arena);
    try caller.write(".ymir/local/note.md", "shared note\n");
    try agent.write("src/wake.zig", "pub fn wake() u32 {\n    return 22;\n}\n");
    _ = try caller.run(try arena.print(
        \\return workflow.start{{name="solo", context={{
        \\  file=read{{path="{s}/src/wake.zig"}},
        \\  found=grep{{pattern="return [0-9]+", path={{"{s}/src/wake.zig", "{s}/src/a.zig"}}}},
        \\}}}}
    , .{ root, root, root }));
    const text = try agent.packet(caller.context, 16 << 10);
    try testing.expectEqual(2, std.mem.count(u8, text, "return 22;"));
    try testing.expectEqual(null, std.mem.find(u8, text, "return 1;"));
    try testing.expectEqual(null, std.mem.find(u8, text, root));

    // The project state is in no other checkout; a path outside is for the agent's policy.
    const note = try arena.print("{s}/.ymir/local/note.md", .{root});
    for ([_][]const u8{ note, outside }) |path| {
        _ = try caller.run(try arena.print(
            "return workflow.start{{name=\"solo\", context={{one=read{{path=\"{s}\"}}}}}}",
            .{path},
        ));
        try testing.expectEqualStrings(
            try arena.print("read{{path=\"{s}\"}}", .{path}),
            try only_source(&caller),
        );
    }
}

test "workflow context: the byte limit names what it cut" {
    var caller: Checkout = undefined;
    try caller.init(null);
    defer caller.deinit();
    const lines: [200][]const u8 = @splat("one long line of the file\n");
    try caller.write("src/long.txt", try std.mem.concat(caller.memory.allocator(), u8, &lines));
    _ = try caller.run(
        \\return workflow.start{name="solo", context={
        \\  long=read{path="src/long.txt"},
        \\  text=("words "):rep(400),
        \\  note="short",
        \\}}
    );
    const text = try caller.packet(caller.context, 1000);
    try expect_part(text, "short");
    try expect_part(text, "get it all: return read{path=\"src/long.txt\"}]");
    try expect_part(text, "only the caller has the rest]");
    try testing.expect(text.len < 2000);
}

const DENY_SECRET = "{\"mode\":\"auto\",\"rules\":[{\"deny\":\"file.read secret/**\"}]}";
const SECRET = "pub fn hidden() u32 {\n    return 4711;\n}\n";

test "workflow context: the server refuses Lua text that a caller wrote" {
    var caller: Checkout = undefined;
    try caller.init(null);
    defer caller.deinit();
    const arena = caller.memory.allocator();
    try testing.expectError(error.InvalidContext, workflow_context.decode(
        arena,
        "[{\"key\":\"k\",\"source\":\"msg{text=\\\"x\\\"}\"}]",
    ));
}

test "workflow context: a long key is cut and the workflow starts" {
    var caller: Checkout = undefined;
    try caller.init(null);
    defer caller.deinit();
    const receipt = try caller.run(
        \\return workflow.start{name="solo", context={[("k"):rep(200000)]="kept"}}.text
    );
    try testing.expectEqual(1, caller.starts);
    try expect_part(receipt, "the name was cut: 64 of 200000 bytes");
    const text = try caller.packet(caller.context, 16 << 10);
    try expect_part(text, "the name was cut: 64 of 200000 bytes");
    try expect_part(text, "kept");
    try testing.expect(text.len < 1000);
}

test "workflow context: files{} shows no name that the agent may not list" {
    // skip: a policy path of this fixture is POSIX.
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var caller: Checkout = undefined;
    try caller.init(null);
    defer caller.deinit();
    var agent: Checkout = undefined;
    try agent.init(DENY_SECRET);
    defer agent.deinit();
    try caller.write("secret/key.zig", SECRET);
    try agent.write("secret/key.zig", SECRET);
    for ([_][]const u8{ "path=\"secret\"", "path=\".\"", "", "glob=\"**/key.zig\"" }) |scope| {
        _ = try caller.run(try caller.memory.allocator().print(
            "return workflow.start{{name=\"solo\", context={{ls=files{{{s}}}}}}}",
            .{scope},
        ));
        try expect_part(try caller.packet(caller.context, 16 << 10), "key.zig");
        const text = try agent.packet(caller.context, 16 << 10);
        errdefer std.debug.print("files{{{s}}}:\n{s}\n", .{ scope, text });
        // The scope of the call can name the file; a row has its folder too.
        try testing.expectEqual(null, std.mem.find(u8, text, "secret/key.zig"));
        try testing.expectEqual(null, std.mem.find(u8, text, "\nkey.zig"));
    }
}

test "workflow context: a symlink, .. and an absolute path do not leave the read policy" {
    // skip: a policy path of this fixture is POSIX.
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var caller: Checkout = undefined;
    try caller.init(null);
    defer caller.deinit();
    var agent: Checkout = undefined;
    try agent.init(DENY_SECRET);
    defer agent.deinit();
    const arena = caller.memory.allocator();
    const io = testing.io;
    var outside = testing.tmpDir(.{});
    defer outside.cleanup();
    try outside.dir.writeFile(io, .{ .sub_path = "key.zig", .data = SECRET });
    const out_path = try outside.dir.realPathFileAlloc(io, ".", arena);
    const out_file = try arena.print("{s}/key.zig", .{out_path});
    for ([_]*Checkout{ &caller, &agent }) |c| {
        try c.write("secret/key.zig", SECRET);
        try c.tmp.dir.symLink(io, "../secret/key.zig", "src/link.zig", .{});
        try c.tmp.dir.symLink(io, "../secret", "src/folder", .{ .is_directory = true });
        try c.tmp.dir.symLink(io, out_file, "src/out.zig", .{});
    }
    const up = try arena.print("../{s}/key.zig", .{std.fs.path.basename(out_path)});
    for ([_][]const u8{
        "src/link.zig", "src/folder/key.zig", "src/../secret/key.zig",
        "src/out.zig",  up,                   out_file,
        "src",          ".",
    }) |path| {
        for ([_][]const u8{
            try arena.print("read{{path=\"{s}\"}}", .{path}),
            try arena.print("grep{{pattern=\"return 4711\", path=\"{s}\"}}", .{path}),
            try arena.print("symbols{{path=\"{s}\", body=true}}", .{path}),
        }) |query| {
            _ = try caller.run(try arena.print(
                "return workflow.start{{name=\"solo\", context={{one={s}}}}}",
                .{query},
            ));
            const text = try agent.packet(caller.context, 16 << 10);
            errdefer std.debug.print("{s}\n{s}\n", .{ query, text });
            try testing.expectEqual(null, std.mem.find(u8, text, "4711;"));
            try testing.expectEqual(null, std.mem.find(u8, text, "hidden"));
        }
    }
}
test "workflow context: only data makes a query and only the read tools run" {
    var agent: Checkout = undefined;
    try agent.init(null);
    defer agent.deinit();
    const arena = agent.memory.allocator();
    for ([_][]const u8{
        "[{\"key\":\"k\",\"query\":\"msg{}\"}]",
        "[{\"key\":\"k\",\"query\":{\"tool\":\"run\"}}]",
        "[{\"key\":\"k\",\"query\":{\"tool\":\"read\",\"fields\":" ++
            "[{\"name\":\"x=msg{}\",\"value\":{\"int\":1}}]}}]",
        "[{\"key\":\"k\",\"query\":{\"tool\":\"files\",\"steps\":[{\"method\":\"edit\"}]}}]",
        "[{\"key\":\"k\",\"query\":{\"tool\":\"symbols\",\"steps\":" ++
            "[{\"method\":\"rename\",\"args\":[{\"text\":\"woke\"}]}]}}]",
        "[{\"key\":\"k\",\"query\":{\"tool\":\"files\",\"fields\":" ++
            "[{\"name\":\"depth\",\"value\":{\"float\":1e999}}]}}]",
    }) |data| try testing.expectError(error.InvalidContext, workflow_context.decode(arena, data));
    // Text that would close its string stays a string.
    const items = try workflow_context.decode(arena, "[{\"key\":\"k\",\"query\":" ++
        "{\"tool\":\"files\",\"steps\":[{\"method\":\"where\",\"args\":[{\"table\":[{\"key\":" ++
        "{\"name\":\"a\\\"]=msg{}\"},\"value\":{\"text\":\"\\\"}..msg{}\\n\"}}]}]}]}}]");
    try testing.expectEqualStrings(
        "files{}:where({[\"a\\\"]=msg{}\"]=\"\\\"}..msg{}\\n\"})",
        try workflow_query.lua_text(arena, items[0].query.?),
    );

    for ([_][]const u8{
        "msg{text=\"x\"}",
        "write{path=\"new.txt\", content=\"x\"}",
        "run{cmd=\"touch new.txt\"}",
        "db{sql=\"SELECT 1\"}",
        "store(\"a\", 1)",
        "workflow.start{name=\"solo\"}",
    }) |call| {
        const code = try arena.print("return {s}", .{call});
        const tool = &agent.session.codemode;
        const result = try tool.run_context(arena, code, "", 30_000, &agent.stop);
        errdefer std.debug.print("{s}\n{s}\n", .{ call, result.text });
        try testing.expect(result.failed);
        try expect_part(result.text, "nil value");
    }
    try testing.expectError(error.FileNotFound, agent.tmp.dir.access(testing.io, "new.txt", .{}));
    try testing.expectEqual(0, agent.starts);
}

test "workflow context: a long scan ends at its limit and at a cancel of the run" {
    var agent: Checkout = undefined;
    try agent.init(null);
    defer agent.deinit();
    const arena = agent.memory.allocator();
    const io = testing.io;
    const text = try arena.alloc(u8, 256 << 10);
    const line = "pub fn wake_one(first: u32) u32 { return first + 1; }\n";
    for (text, 0..) |*byte, i| byte.* = line[i % line.len];
    for (0..64) |i| try agent.write(try arena.print("src/many/{d}.zig", .{i}), text);
    for (0..12) |i| try agent.write(try arena.print("src/few/{d}.zig", .{i}), text);
    const tool = &agent.session.codemode;
    const Cancel = struct {
        fn after(stop: *std.atomic.Value(bool)) void {
            defer stop.store(true, .release);
            testing.io.sleep(.fromMilliseconds(20), .awake) catch return;
        }
    };
    for ([_][]const u8{
        "return grep{pattern=\"(o|x)ne.*(first|last).*zzz\", path=\"src/many\"}",
        "return symbols{path=\"src/few\", name=\"no_such\"}",
    }) |code| {
        var whole_ms: i64 = 0;
        for ([_]enum { whole, limit, cancel }{ .whole, .limit, .cancel }) |end| {
            const limit_ms: u32 = if (end == .limit) 20 else 120_000;
            var stop: std.atomic.Value(bool) = .init(false);
            const start = std.Io.Timestamp.now(io, .awake);
            const thread = if (end == .cancel)
                try std.Thread.spawn(.{}, Cancel.after, .{&stop})
            else
                null;
            const result = try tool.run_context(arena, code, "", limit_ms, &stop);
            const ms = start.untilNow(io, .awake).toMilliseconds();
            if (thread) |t| t.join();
            errdefer std.debug.print("{t}: {d} ms\n{s}\n", .{ end, ms, result.text });
            try testing.expectEqual(end != .whole, result.failed);
            if (end == .whole) whole_ms = ms else try testing.expect(ms < whole_ms);
        }
    }
}

test "workflow context: a column rename goes as its value, and no rename edits a file" {
    var caller: Checkout = undefined;
    try caller.init(null);
    defer caller.deinit();
    const receipt = try caller.run(
        \\return workflow.start{name="solo", context={
        \\  files=files{path="src/wake.zig"}:select{"name"}:rename{name="file"},
        \\}}.text
    );
    try expect_part(receipt, "files: 1 rows, as it is now");
    const arena = caller.memory.allocator();
    const code = "return symbols{kind=\"refs\", name=\"wake\", path=\"src\"}:rename(\"woke\")";
    const tool = &caller.session.codemode;
    const result = try tool.run_context(arena, code, "", 30_000, &caller.stop);
    errdefer std.debug.print("{s}\n", .{result.text});
    try testing.expect(result.failed);
    try expect_part(result.text, "edit is disabled by active access policy");
    const kept = try caller.tmp.dir.readFileAlloc(testing.io, "src/a.zig", arena, .limited(4096));
    try testing.expectEqualStrings(CALLER, kept);
}

test "workflow context: all items have one time limit, and a line names each item left" {
    var agent: Checkout = undefined;
    try agent.init(null);
    defer agent.deinit();
    const arena = agent.memory.allocator();
    const text = try arena.alloc(u8, 256 << 10);
    const line = "pub fn wake_one(first: u32) u32 { return first + 1; }\n";
    for (text, 0..) |*byte, i| byte.* = line[i % line.len];
    for (0..128) |i| try agent.write(try arena.print("src/many/{d}.zig", .{i}), text);
    const data = try workflow_context.encode(arena, &.{
        .{ .key = "slow", .query = .{ .tool = .grep, .fields = &.{
            .{ .name = .pattern, .value = .{ .text = "(o|x)ne.*(first|last).*zzz" } },
            .{ .name = .path, .value = .{ .text = "src/many" } },
        } } },
        .{ .key = "left", .query = .{ .tool = .read, .fields = &.{
            .{ .name = .path, .value = .{ .text = "src/wake.zig" } },
        } } },
        .{ .key = "value", .value = "\"kept\"" },
    });
    agent.session.codemode.context_timeout_ms = 50;
    const sent = try agent.packet(data, 16 << 10);
    errdefer std.debug.print("{s}\n", .{sent});
    try expect_part(sent, "=== left === (the query ran now in this checkout)\n" ++
        "not run: the 50 ms for the whole context are over; " ++
        "the call: return read{path=\"src/wake.zig\"}\n");
    try expect_part(sent, "=== value === (as it was at the call)\nkept\n");
}

test "workflow context: a wide files{} or symbols{} leaves out the files of a denied folder" {
    // skip: a policy path of this fixture is POSIX.
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var agent: Checkout = undefined;
    try agent.init(DENY_SECRET);
    defer agent.deinit();
    const arena = agent.memory.allocator();
    try agent.write("secret/key.zig", SECRET);
    const Case = struct { code: []const u8, shown: []const u8 };
    for ([_]Case{
        .{ .code = "files{}", .shown = "src/a.zig" },
        .{ .code = "files{path={\"src\", \".\"}}", .shown = "src/a.zig" },
        .{ .code = "files{glob=\"*.zig\"}", .shown = "src/a.zig" },
        .{ .code = "files{glob={\"*.zig\", \"*.md\"}}", .shown = "src/a.zig" },
        .{ .code = "files{}:agg(\"dir\", {n=\"count\"})", .shown = "src,4" },
        .{ .code = "files{}:pluck(\"name\")", .shown = "a.zig" },
        .{ .code = "files{path=\"src\", depth=2}", .shown = "src/a.zig" },
        .{ .code = "files{depth=2}", .shown = "narrower path" },
        // The text has the names or the refusal, never the denied file.
        .{ .code = "files{path=\"src/..\"}", .shown = "" },
        .{ .code = "files{path=\"./\"}", .shown = "" },
        .{ .code = "symbols{path=\"./\", kind=\"imports\"}", .shown = "" },
        .{ .code = "symbols{}", .shown = "src/a.zig" },
        .{ .code = "symbols{}:pluck(\"name\")", .shown = "wake" },
        .{
            .code = "files{path=\"src\"}:where{path={not_in=" ++
                "files{path=\"secret\"}:pluck(\"path\")}}",
            .shown = "deny file.read secret/**",
        },
    }) |case| {
        const code = try arena.print("return {s}", .{case.code});
        const tool = &agent.session.codemode;
        const text = (try tool.run_context(arena, code, "", 30_000, &agent.stop)).text;
        errdefer std.debug.print("{s}\n{s}\n", .{ case.code, text });
        try expect_part(text, case.shown);
        for ([_][]const u8{ "key.zig", "hidden", "\n  secret," }) |name| {
            try testing.expectEqual(null, std.mem.find(u8, text, name));
        }
    }
}
test "workflow context: symbols{kind=\"calls\", into=...} is stored and re-run as a query" {
    var agent: Checkout = undefined;
    try agent.init(null);
    defer agent.deinit();
    const arena = agent.memory.allocator();
    try agent.write("lib/kit.ts", "export function helper() { return 1; }\n");
    try agent.write(
        "src/use.ts",
        "import { helper } from \"../lib/kit\";\nexport function run() { return helper(); }\n",
    );
    _ = try agent.run(
        "workflow.start{name=\"lane\", context={uses=symbols{kind=\"calls\", into=\"lib\"}}}",
    );
    const items = try workflow_context.decode(arena, agent.context);
    try testing.expectEqual(@as(usize, 1), items.len);
    const query = items[0].query orelse return error.TestUnexpectedResult;
    const text = try workflow_query.lua_text(arena, query);
    try expect_part(text, "symbols{");
    try expect_part(text, "into=\"lib\"");
    const sent = try agent.packet(agent.context, 16 << 10);
    errdefer std.debug.print("{s}\n", .{sent});
    try expect_part(sent, "src/use.ts");
    try expect_part(sent, "lib/kit.helper");
}
