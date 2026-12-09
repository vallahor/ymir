//! Runs the real subagent turn against loopback providers and passes its wire end to the
//! scheduler. No host process, live state, or provider account is needed.

const std = @import("std");
const testing = std.testing;
const FakeClock = @import("../clock.zig").FakeClock;
const Loop = @import("../loop/loop.zig");
const Harness = @import("../harness/harness.zig");
const agent_tools = @import("../harness/agent_tools.zig");
const fake = @import("../providers/fake.zig");
const recover = @import("../providers/recover.zig");
const Runner = @import("runner.zig");
const agent = @import("agent.zig");
const catalog = @import("../harness/catalog.zig");
const Policy = @import("../policy/layers.zig").Policy;
const PolicyGate = @import("../policy/gate.zig");
const Scheduler = @import("../subagent/scheduler.zig");
const subagent_db = @import("../subagent/db.zig");
const subagent = @import("../subagent/run.zig");
const wire = @import("../subagent/wire.zig");
const codemode = @import("../codemode/codemode.zig");
const codemode_catalog = @import("../codemode/catalog.zig");
const Coordinator = @import("../subagent/tools.zig");
const subagent_requests = @import("../subagent/requests.zig");
const store = @import("../store/store.zig");
const codec = @import("../wire/codec.zig");

const CHECKOUT_SOURCE = "src/narrow/subagent.odin";
const CHECKOUT_FACT = "Subagent_Checkout_Fact";
const PARENT_FACT = "Parent_Only_Fact";
const REVIEW_MARKER = "REVIEW_BODY_BRANCH_ORACLE";
const PROCESS_TIMEOUT_SECONDS_MAX = 15;

// reference: src/agent_core/subagent_scout_test.odin:90-180,186-269
test "subagent_scout: first request uses the receiver checkout" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const executable = @import("test_options").runner_exe;
    // skip: missing test_options.runner_exe build artifact.
    if (executable.len == 0) return error.SkipZigTest;
    const io = testing.io;
    const gpa = testing.allocator;
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    for ([_][]const u8{ "parent/src/narrow", "parent/.ymir/local", "home", "state" }) |path| {
        try tmp.dir.createDirPath(io, path);
    }
    const home = try std.fs.path.join(arena, &.{ root, "home" });
    const state = try std.fs.path.join(arena, &.{ root, "state" });
    const parent = try std.fs.path.join(arena, &.{ root, "parent" });
    const checkout = try std.fs.path.join(arena, &.{ root, "subagent" });
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("HOME", home);
    try env.put("CLAUDE_CONFIG_DIR", home);
    try env.put("PATH", "/usr/bin:/bin");
    try env.put("GIT_CONFIG_NOSYSTEM", "1");
    try env.put("YMIR_STATE_DIR", state);
    try env.put("YMIR_TRUST_ROOTS", parent);
    try env.put("YMIR_SUBAGENTS_DIR", try arena.print("{s}/.ymir/local", .{parent}));
    try tmp.dir.writeFile(io, .{
        .sub_path = "state/settings.json",
        .data = "{\"sandbox\":\"off\"}",
    });
    try checkout_git(arena, &env, parent, &.{ "init", "-q", "-b", "main" });
    try tmp.dir.writeFile(io, .{
        .sub_path = "parent/" ++ CHECKOUT_SOURCE,
        .data = "package fixture\n" ++ CHECKOUT_FACT ++ " :: proc() { /* " ++
            REVIEW_MARKER ++ " */ }\n",
    });
    try checkout_git(arena, &env, parent, &.{ "add", CHECKOUT_SOURCE });
    try checkout_git(arena, &env, parent, &.{ "commit", "-qm", "fixture" });
    try checkout_git(
        arena,
        &env,
        parent,
        &.{ "worktree", "add", "-q", "-b", "subagent", checkout },
    );
    try tmp.dir.writeFile(io, .{
        .sub_path = "parent/" ++ CHECKOUT_SOURCE,
        .data = "package fixture\n" ++ PARENT_FACT ++ " :: proc() {}\n",
    });
    var refusal: store.Refusal = .{};
    var db = try store.open(.project, try arena.printSentinel(
        "{s}/.ymir/local/project.db",
        .{parent},
        0,
    ), .read_write, &refusal);
    defer db.close();
    var planner_db = try store.open(.planner, try arena.printSentinel(
        "{s}/.ymir/local/planner.db",
        .{parent},
        0,
    ), .read_write, &refusal);
    defer planner_db.close();

    // Real Lua subagent helper + host receipt + project.db persistence.
    const EmptyCatalog = struct {
        fn list(_: *anyopaque) []const codemode_catalog.Tool {
            return &.{};
        }
        fn start(
            _: *anyopaque,
            _: []const u8,
            _: []const u8,
            _: codemode_catalog.StartOptions,
            _: *const std.atomic.Value(bool),
        ) codemode_catalog.StartError!codemode_catalog.CallId {
            return error.UnknownTool;
        }
        fn wait(
            _: *anyopaque,
            _: codemode_catalog.CallId,
            _: std.mem.Allocator,
        ) error{OutOfMemory}!codemode_catalog.Result {
            unreachable;
        }
    };
    const NoRunners = struct {
        fn spawn(_: *anyopaque, _: *const subagent.Run) void {}
        fn kill(_: *anyopaque, _: *const subagent.Run) void {}
        fn begin(_: *anyopaque, _: u32, _: *const subagent.Run) void {}
    };
    const DirectControl = struct {
        scheduler: *Scheduler,
        fn control(self: *@This()) Coordinator.Control {
            return .{ .context = self, .request_fn = request, .wait_fn = wait };
        }
        fn wait(_: *anyopaque, _: i64) void {}
        fn request(
            ctx: *anyopaque,
            req_arena: std.mem.Allocator,
            req: subagent_requests.Request,
        ) Coordinator.RequestError!subagent_requests.Reply {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const call = try subagent_requests.send(self.scheduler.db, req_arena, "test", req, 1);
            _ = try subagent_requests.serve(self.scheduler);
            var reply = (try subagent_db.reply_take(self.scheduler.db, req_arena, call)) orelse
                return error.NoReply;
            defer reply.deinit(req_arena);
            return subagent_requests.parse_reply(req_arena, try req_arena.dupe(u8, reply.text));
        }
    };
    var fake_clock: FakeClock = .{ .wall = 1_000 };
    var stub_ctx: u8 = 0;
    var scheduler: Scheduler = .init(gpa, db, fake_clock.clock(), .{
        .runners = .{ .context = &stub_ctx, .vtable = &.{
            .spawn = NoRunners.spawn,
            .kill = NoRunners.kill,
        } },
        .preparer = .{ .context = &stub_ctx, .begin_fn = NoRunners.begin },
    });
    defer scheduler.deinit();
    var direct: DirectControl = .{ .scheduler = &scheduler };
    var coordinator: Coordinator = .{
        .db = db,
        .planner_db = planner_db,
        .control = direct.control(),
        .clock = fake_clock.clock(),
        .caller = .{ .id = "sup:main", .session = "main", .cwd = parent, .policy = "{}" },
        .seed = 42,
    };
    const inner_catalog: codemode_catalog.Catalog = .{
        .context = &stub_ctx,
        .vtable = &.{
            .list = EmptyCatalog.list,
            .start = EmptyCatalog.start,
            .wait = EmptyCatalog.wait,
        },
    };
    var coord: Coordinator.CoordCatalog = try .init(gpa, inner_catalog, &coordinator);
    defer coord.deinit();
    var stop_flag: std.atomic.Value(bool) = .init(false);

    // 1. Main agent starts orchestrator with mode="tree" on src.
    const started = try codemode.run(
        gpa,
        arena,
        coord.catalog(),
        \\local r=subagent.code{task="Supervise source inspection.",name="orchestrator",
        \\  accept={"zig build check"},worktree=false,scout={{path="src",mode="tree"}}}
        \\local id,receipt=r.run,r.text
        \\assert(type(id)=="string" and id~="", receipt); text(id)
    ,
        .{ .stop = &stop_flag },
    );
    errdefer std.debug.print("orchestrator start failed: {s}\n", .{started.text});
    try testing.expect(!started.failed);
    const orchestrator_id = std.mem.trim(u8, started.text, " \r\n\t");
    try testing.expect(orchestrator_id.len > 0);

    // Switch caller to the orchestrator in the subagent checkout.
    coordinator.caller = .{
        .id = orchestrator_id,
        .session = orchestrator_id,
        .cwd = checkout,
        .policy = "{}",
    };

    // 2. Orchestrator starts narrow child with lessons and symbols query.
    const child_start = try codemode.run(
        gpa,
        arena,
        coord.catalog(),
        \\local r=subagent.code{task="Inspect only the assigned source.",name="narrow child",
        \\  accept={"zig build check"},worktree=false,lessons="on",scout={{path="src/narrow",
        \\  queries={{id="fact",op="symbols",symbol="Subagent_Checkout_Fact"}},run={"fact"},
        \\  json=true}}}
        \\local id,receipt=r.run,r.text
        \\assert(type(id)=="string" and id~="", receipt)
        \\assert(not receipt:find("Subagent_Checkout_Fact",1,true), receipt); text(id)
    ,
        .{ .stop = &stop_flag },
    );
    errdefer std.debug.print("child start failed: {s}\n", .{child_start.text});
    try testing.expect(!child_start.failed);
    const child_id = std.mem.trim(u8, child_start.text, " \r\n\t");
    try testing.expect(std.mem.find(u8, child_start.text, CHECKOUT_FACT) == null);

    // End the narrow child before reviewing it (of= requires a terminal target run).
    var ended_child = (try subagent_db.run_get(db, arena, child_id)) orelse
        return error.MissingChildRow;
    ended_child.state = .done;
    try subagent_db.run_put(db, arena, &ended_child, orchestrator_id, null);

    // 3. Orchestrator starts review child of the narrow child with body query and view="full".
    const review_lua = try arena.print(
        \\local r=subagent.review{{task="Review Subagent_Checkout_Fact and its body.",
        \\  name="review child",of="{s}",worktree=false,scout={{{{path="src/narrow",
        \\  queries={{{{id="fact",op="body",symbol="Subagent_Checkout_Fact"}}}},run={{"fact"}},
        \\  view="full"}}}}}}
        \\local id,receipt=r.run,r.text
        \\assert(type(id)=="string" and id~="", receipt); text(id)
    ,
        .{child_id},
    );
    const review_start = try codemode.run(gpa, arena, coord.catalog(), review_lua, .{ .stop = &stop_flag });
    errdefer std.debug.print("review start failed: {s}\n", .{review_start.text});
    try testing.expect(!review_start.failed);
    const review_id = std.mem.trim(u8, review_start.text, " \r\n\t");

    // 4. Orchestrator starts unscouted child with scout_skip; receipt must include the reason.
    const omitted_start = try codemode.run(
        gpa,
        arena,
        coord.catalog(),
        \\local r=subagent.code{task="Inspect the assigned source without orientation.",
        \\  name="plain child",accept={"zig build check"},worktree=false,
        \\  scout_skip="The assigned source is already " ..
        \\  "specified; this fixture checks an unscouted first request."}
        \\local id,receipt=r.run,r.text
        \\assert(receipt:find("Scout skipped:",1,true) and
        \\  receipt:find("The assigned source is already specified",1,true),receipt); text(id)
    ,
        .{ .stop = &stop_flag },
    );
    errdefer std.debug.print("omitted start failed: {s}\n", .{omitted_start.text});
    try testing.expect(!omitted_start.failed);
    const plain_id = std.mem.trim(u8, omitted_start.text, " \r\n\t");

    // Verify persisted rows: roles/agents, parent/of links, lessons, scopes, and no leaked child facts.
    const parent_row = (try subagent_db.run_get(db, arena, orchestrator_id)) orelse
        return error.MissingOrchestratorRow;
    const child_row = (try subagent_db.run_get(db, arena, child_id)) orelse
        return error.MissingChildRow;
    const review_row = (try subagent_db.run_get(db, arena, review_id)) orelse
        return error.MissingReviewRow;
    const plain_row = (try subagent_db.run_get(db, arena, plain_id)) orelse
        return error.MissingPlainRow;

    try testing.expectEqualStrings("", parent_row.lessons);
    try expect_contains(parent_row.scout_seed, "\"path\":\"src\"");

    try testing.expectEqualStrings(orchestrator_id, child_row.parent);
    try testing.expectEqual(subagent.Role.subagent, child_row.role);
    try testing.expectEqualStrings("on", child_row.lessons);
    try expect_contains(child_row.scout_seed, "\"path\":\"src/narrow\"");
    try testing.expect(std.mem.find(u8, child_row.task, CHECKOUT_FACT) == null);

    try testing.expectEqualStrings(child_id, review_row.of);
    try testing.expectEqual(subagent.Role.reviewer, review_row.role);

    try testing.expectEqualStrings("", plain_row.scout_seed);

    // Probe the first provider request for each of the 4 real persisted runs.
    const started_rows = [_]subagent.Run{ parent_row, child_row, review_row, plain_row };
    const replies: [started_rows.len]fake.Reply = @splat(.{ .script = .{ .text = "done" } });
    var provider = try fake.Server.init(io, 0, &replies);
    defer provider.deinit(io, gpa);
    var serving = try io.concurrent(fake.Server.serve, .{ &provider, io, gpa });
    defer serving.cancel(io) catch |err| std.log.debug("fake provider: {t}", .{err});
    var url: [64]u8 = undefined;
    try env.put("YMIR_PROVIDER_FAKE_URL", provider.url(&url));
    try env.put("YMIR_MODEL", "fake/m");
    const runner = try std.Io.Dir.cwd().realPathFileAlloc(io, executable, arena);
    for (started_rows, 0..) |row, index| {
        const session_db = try arena.print("{s}/{s}.db", .{ root, row.id });
        const child = try std.process.run(arena, io, .{
            .argv = &.{
                runner,      "--run", "--subagent", "--cwd",  checkout,
                "--session", row.id,  "--model",    "fake/m", "--session-db",
                session_db,
            },
            .environ_map = &env,
            .cwd = .{ .path = checkout },
            .timeout = process_timeout(io),
        });
        errdefer std.debug.print("subagent {s}:\n{s}\n{s}\n", .{
            row.id, child.stdout, child.stderr,
        });
        try testing.expect(child.term.success());
        const end = wire.find_end(arena, child.stdout) orelse return error.MissingSubagentEnd;
        try testing.expectEqual(.completed, end.status);
        provider.mutex.lockUncancelable(io);
        defer provider.mutex.unlock(io);
        try testing.expectEqual(index + 1, provider.bodies.items.len);
        try expect_checkout_request(arena, provider.bodies.items[index], &row, checkout);
    }
    try serving.await(io);
}

fn process_timeout(io: std.Io) std.Io.Timeout {
    return .{ .deadline = .fromNow(io, .{
        .raw = .fromSeconds(PROCESS_TIMEOUT_SECONDS_MAX),
        .clock = .awake,
    }) };
}

fn checkout_git(
    arena: std.mem.Allocator,
    env: *const std.process.Environ.Map,
    checkout: []const u8,
    args: []const []const u8,
) !void {
    const io = testing.io;
    const prefix: []const []const u8 = &.{
        "git", "-C", checkout, "-c", "user.email=t@t", "-c", "user.name=t",
    };
    const result = try std.process.run(arena, io, .{
        .argv = try std.mem.concat(arena, []const u8, &.{ prefix, args }),
        .environ_map = env,
        .timeout = process_timeout(io),
    });
    errdefer std.debug.print("git: {s}\n", .{result.stderr});
    try testing.expect(result.term.success());
}

fn expect_checkout_request(
    arena: std.mem.Allocator,
    body: []const u8,
    row: *const subagent.Run,
    checkout: []const u8,
) !void {
    const Request = struct { messages: []const struct { content: []const u8 = "" } };
    const request = try codec.decode(Request, arena, body, null);
    var notice: ?[]const u8 = null;
    for (request.messages) |message| {
        try testing.expect(std.mem.find(u8, message.content, PARENT_FACT) == null);
        if (!std.mem.startsWith(u8, message.content, "<git_state>")) continue;
        try testing.expect(notice == null);
        notice = message.content;
    }
    const evidence = notice orelse return error.MissingStartNotice;
    errdefer std.debug.print("receiver first-request evidence:\n{s}\n", .{evidence});
    for ([_][]const u8{ "branch: subagent", "head: ", "dirty: 0 files", "</git_state>" }) |part| {
        try expect_contains(evidence, part);
    }
    try testing.expect(evidence.len <= 24 * 1024);
    if (row.lessons.len != 0) {
        try expect_contains(evidence, "<lessons>");
        try expect_contains(evidence, "no lesson about on");
        try expect_contains(evidence, "</lessons>");
    } else try testing.expect(std.mem.find(u8, evidence, "<lessons>") == null);
    if (row.scout_seed.len == 0) {
        try testing.expect(std.mem.find(u8, evidence, "<scout_map>") == null);
        try testing.expect(std.mem.find(u8, evidence, CHECKOUT_FACT) == null);
        return;
    }
    try expect_contains(evidence, "<scout_map>");
    if (std.mem.find(u8, row.scout_seed, "\"mode\":\"tree\"") != null) {
        try expect_contains(evidence, "narrow");
        return;
    }
    try expect_contains(evidence, CHECKOUT_FACT);
    try expect_contains(evidence, CHECKOUT_SOURCE);
    const evidence_start = std.mem.find(u8, evidence, "Evidence ") orelse
        return error.MissingRecall;
    const evidence_tail = evidence[evidence_start + "Evidence ".len ..];
    const handle, _ = std.mem.cutScalar(u8, evidence_tail, ' ') orelse
        return error.MissingRecall;
    const recall = try arena.print("recall: tools.scout{{recall=\"{s}\"}}", .{handle});
    try expect_contains(evidence, recall);
    try expect_contains(evidence, "investigation_id: scout:");
    try expect_contains(evidence, "fact (");
    const noise = [_][]const u8{
        "Usage:",              "Retention:", "Coverage:",          "Query index:", "partial=false",
        "Expand with expand=", checkout,     "\"investigation\":",
    };
    for (noise) |part| try testing.expect(std.mem.find(u8, evidence, part) == null);
    const has_body = std.mem.find(u8, evidence, REVIEW_MARKER) != null;
    try testing.expectEqual(row.role == .reviewer, has_body);
}

const Case = struct {
    const Route = enum { fallback, prewalk };

    const ID = "yw_handoff";
    const PARENT = "sup:s_handoff";
    const PROMPT = "Change the fixture to the final value. Decision: keep the marker.";
    const ANSWER = "Composition edit complete.";
    const READ_MARKER = "unique fixture read marker";
    const INITIAL = "value=before\n" ++ READ_MARKER ++ "\n";
    const FINAL = "value=after\n" ++ READ_MARKER ++ "\n";
    const EDIT_RESULT = "Edited fixture.txt (1 change)";
    const POLICY = "Fixture policy: only read or edit this fixture.";

    const READ = tool_reply("read", "handoff_read",
        \\{\"path\":\"fixture.txt\"}
    );
    const FIRST_EDIT = tool_reply("edit", "handoff_first_edit",
        \\{\"path\":\"fixture.txt\",\"oldText\":\"before\",\"newText\":\"middle\"}
    );
    const SECOND_EDIT = tool_reply("edit", "handoff_second_edit",
        \\{\"path\":\"fixture.txt\",\"oldText\":\"middle\",\"newText\":\"after\"}
    );
    const ONLY_EDIT = tool_reply("edit", "handoff_only_edit",
        \\{\"path\":\"fixture.txt\",\"oldText\":\"before\",\"newText\":\"after\"}
    );
    const DONE: fake.Reply = .{ .script = .{ .text = ANSWER } };
    const OVERLOAD: fake.Reply = .{ .status = .{
        .code = 529,
        .body = "{\"error\":{\"message\":\"test provider overloaded\"}}",
    } };
    const EXHAUSTED: [recover.RETRY_MAX + 1]fake.Reply = @splat(OVERLOAD);
    const PRIMARY_FALLBACK = [_]fake.Reply{READ} ++ EXHAUSTED;
    const TARGET_FALLBACK = [_]fake.Reply{ ONLY_EDIT, DONE };
    const PRIMARY_PREWALK = [_]fake.Reply{ READ, FIRST_EDIT };
    const TARGET_PREWALK = [_]fake.Reply{ SECOND_EDIT, DONE };
};

/// A recorded reply can ask for another tool even when the request carries a tool result.
fn tool_reply(
    comptime name: []const u8,
    comptime id: []const u8,
    comptime escaped_args: []const u8,
) fake.Reply {
    const stream = "data: {\"choices\":[{\"index\":0,\"delta\":{" ++
        "\"role\":\"assistant\",\"tool_calls\":[{" ++
        "\"index\":0,\"id\":\"" ++ id ++ "\",\"type\":\"function\",\"function\":{\"name\":\"" ++
        name ++ "\",\"arguments\":\"" ++ escaped_args ++
        "\"}}]},\"finish_reason\":null}]}\n\n" ++
        "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"tool_calls\"}]}\n\n" ++
        "data: [DONE]\n\n";
    return .{ .recorded = stream };
}

pub const run = run_composition;

fn run_composition(comptime Process: type, route: Case.Route) !void {
    const io = testing.io;
    const gpa = testing.allocator;
    var clock: FakeClock = .{ .wall = 1767323100000 };
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "home", .default_dir);
    try tmp.dir.createDir(io, ".git", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "fixture.txt", .data = Case.INITIAL });
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const home = try std.fs.path.join(arena, &.{ root, "home" });

    var harness: Harness = undefined;
    try harness.init(.{
        .gpa = gpa,
        .io = io,
        .clock = clock.clock(),
        .guard = .{ .kind = .passthrough, .available = false },
        .profiles = &.{},
        .root = root,
        .home = home,
        .env = &.{},
        .spill_dir = root,
        .bash = "",
    });
    defer harness.deinit();

    var primary = try fake.Server.init(io, 0, switch (route) {
        .fallback => &Case.PRIMARY_FALLBACK,
        .prewalk => &Case.PRIMARY_PREWALK,
    });
    defer primary.deinit(io, gpa);
    var target = try fake.Server.init(io, 0, switch (route) {
        .fallback => &Case.TARGET_FALLBACK,
        .prewalk => &Case.TARGET_PREWALK,
    });
    defer target.deinit(io, gpa);
    var serve_primary = try io.concurrent(fake.Server.serve, .{ &primary, io, gpa });
    defer serve_primary.cancel(io) catch |err| std.log.debug("primary provider: {t}", .{err});
    var serve_target = try io.concurrent(fake.Server.serve, .{ &target, io, gpa });
    defer serve_target.cancel(io) catch |err| std.log.debug("target provider: {t}", .{err});

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try configure_env(&env, &primary, &target, route);

    var database = try subagent_db.TestDb.init();
    defer database.deinit();
    var launches: Launches = .{};
    var scheduler = Scheduler.init(gpa, database.db, clock.clock(), .{
        .config = .{ .nudge_report = false, .enforce_done = false },
        .runners = .{
            .context = &launches,
            .vtable = &.{ .spawn = Launches.spawn, .kill = Launches.kill },
        },
        .preparer = .{ .context = &launches, .begin_fn = Launches.prepare },
    });
    defer scheduler.deinit();
    const index = try scheduler.start(try run_row());
    try testing.expectEqual(1, launches.count);
    try testing.expectEqual(.running, scheduler.actor.get(index).state);

    var events: std.Io.Writer.Allocating = .init(gpa);
    defer events.deinit();
    var output: std.Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    try run_subagent(Process, &clock, &env, &harness, &scheduler, index, .{
        .root = root,
        .home = home,
        .events = &events.writer,
        .output = &output.writer,
    });

    const status = wire.find_end(arena, output.written()) orelse return error.MissingSubagentEnd;
    try testing.expectEqual(.completed, status.status);
    try testing.expectEqualStrings(Case.ANSWER, status.text);
    try testing.expectEqualStrings(Case.FINAL, try tmp.dir.readFileAlloc(
        io,
        "fixture.txt",
        arena,
        .limited(1024),
    ));
    try testing.expectEqual(1, std.mem.count(u8, events.written(), "Model switch:"));
    try expect_contains(events.written(), switch (route) {
        .fallback => "transient recovery exhausted",
        .prewalk => "planning done; the first edit batch finished",
    });

    if (route == .fallback) {
        try expect_contains(events.written(), "\"x-ymir/cause\":\"transient\"");
        try expect_contains(events.written(), "retries exhausted (transient)");
    }

    // Check before await: a missing switch must fail an assertion, not wait for a reply.
    try expect_served(&primary);
    try expect_served(&target);
    try serve_primary.await(io);
    try serve_target.await(io);
    try expect_requests(route, primary.bodies.items, target.bodies.items);
    for (primary.routes.items) |request| {
        try testing.expectEqualStrings("Bearer fixture-primary-key", request.authorization);
    }
    for (target.routes.items) |request| {
        try testing.expectEqualStrings("Bearer fixture-target-key", request.authorization);
    }

    try deliver_end(&scheduler, index, output.written(), status);
    try testing.expectEqual(1, launches.count);
    try testing.expectEqual(0, launches.prepared);
}

fn configure_env(
    env: *std.process.Environ.Map,
    primary: *const fake.Server,
    target: *const fake.Server,
    route: Case.Route,
) std.mem.Allocator.Error!void {
    var primary_url: [64]u8 = undefined;
    var target_url: [64]u8 = undefined;
    try env.put("YMIR_MODEL", "primary/main");
    try env.put("YMIR_TOOLS", "all");
    try env.put("YMIR_PROVIDER_PRIMARY_URL", primary.url(&primary_url));
    try env.put("YMIR_PROVIDER_PRIMARY_KEY", "fixture-primary-key");
    try env.put("YMIR_PROVIDER_TARGET_URL", target.url(&target_url));
    try env.put("YMIR_PROVIDER_TARGET_KEY", "fixture-target-key");
    switch (route) {
        .fallback => {
            try env.put("YMIR_MODEL_FALLBACK", "target/recovery");
            try env.put("YMIR_FALLBACK_THINKING", "high");
        },
        .prewalk => {
            try env.put("YMIR_PREWALK", "target/walk");
            try env.put("YMIR_PREWALK_THINKING", "low");
        },
    }
}

const Launches = struct {
    count: u32 = 0,
    prepared: u32 = 0,

    fn spawn(context: *anyopaque, _: *const subagent.Run) void {
        const launches: *Launches = @ptrCast(@alignCast(context));
        launches.count += 1;
    }

    fn kill(_: *anyopaque, _: *const subagent.Run) void {}

    fn prepare(context: *anyopaque, _: u32, _: *const subagent.Run) void {
        const launches: *Launches = @ptrCast(@alignCast(context));
        launches.prepared += 1;
    }
};

fn run_row() std.mem.Allocator.Error!subagent.Run {
    const gpa = testing.allocator;
    var row: subagent.Run = .{ .worktree = false };
    errdefer row.deinit(gpa);
    try row.set(gpa, "id", Case.ID);
    try row.set(gpa, "parent", Case.PARENT);
    try row.set(gpa, "task", Case.PROMPT);
    return row;
}

const SubagentFiles = struct {
    root: []const u8,
    home: []const u8,
    events: *std.Io.Writer,
    output: *std.Io.Writer,
};

fn run_subagent(
    comptime Process: type,
    clock: *FakeClock,
    env: *const std.process.Environ.Map,
    harness: *Harness,
    scheduler: *Scheduler,
    index: u32,
    files: SubagentFiles,
) !void {
    const gpa = testing.allocator;
    const io = testing.io;
    const row = scheduler.actor.get(index);
    var loop = try Loop.init(gpa, io, clock.clock(), .{});
    defer loop.deinit();
    var retry_clock: FakeClock = .{};
    var models = Process.init_models(gpa, io, clock.clock(), env, false, .{
        .descriptor = undefined,
        .model = "",
        .session = row.id,
        .parts = .{ .cwd = files.root, .date = "2026-01-02" },
        .policy_block = Case.POLICY,
        .transport = .{
            .clock = retry_clock.clock(),
            .wait = .{ .context = &retry_clock, .wait_fn = advance_retry },
            .jitter = 0.5,
        },
        .keepwarm = false,
    });
    defer Process.deinit_models(&models);
    models.tools = agent_tools.of(harness);
    var policy = try Policy.load(gpa, &.{}, .{
        .workspace = files.root,
        .project = files.root,
        .home = files.home,
    });
    policy.mode = .full;
    var gate: Gate = .{ .policy = .init(gpa, io, policy, .subagent, clock.clock()) };
    defer gate.policy.deinit();
    models.gate = .{
        .context = &gate,
        .check_fn = Gate.check,
        .check_bound_fn = Gate.check_bound,
    };
    var runner = try Runner.open(gpa, io, files.events, .{
        .root = files.root,
        .session = row.id,
        .launch_folder = files.root,
        .settings_files = .{},
        .agent = Process.agent_of(&models),
        .clock = clock.clock(),
        .lock_wait_ms = 0,
        .home = files.home,
    });
    defer runner.close();
    const code = try Process.turn(gpa, &runner, &loop, row.id, row.task, null, null, files.output);
    try testing.expectEqual(0, code);
    try testing.expectEqual(1, gate.reads);
    try testing.expectEqual(if (env.get("YMIR_PREWALK") == null) @as(u32, 1) else 2, gate.edits);
}

fn advance_retry(context: ?*anyopaque, ms: u32) void {
    const clock: *FakeClock = @ptrCast(@alignCast(context.?));
    clock.advance_ns(@as(u64, ms) * std.time.ns_per_ms);
}

const Gate = struct {
    policy: PolicyGate,
    reads: u32 = 0,
    edits: u32 = 0,

    fn check(context: ?*anyopaque, call: agent.ToolCall) agent.GateResult {
        const gate: *Gate = @ptrCast(@alignCast(context.?));
        if (gate.record(call)) |denied| return .{ .deny = denied };
        return gate.policy.agent_gate().check(call);
    }

    fn check_bound(
        context: ?*anyopaque,
        arena: std.mem.Allocator,
        call: agent.ToolCall,
    ) agent.BoundResult {
        const gate: *Gate = @ptrCast(@alignCast(context.?));
        if (gate.record(call)) |denied| return .{ .result = .{ .deny = denied } };
        return gate.policy.agent_gate().check_bound(arena, call);
    }

    fn record(gate: *Gate, call: agent.ToolCall) ?[]const u8 {
        const kind = catalog.kind_of(call.name) orelse return "not a fixture tool";
        switch (kind) {
            .read => gate.reads += 1,
            .edit => gate.edits += 1,
            else => return "not a fixture tool",
        }
        return null;
    }
};

const TestEqualError = error{TestExpectedEqual};
const TestExpectError = error{TestUnexpectedResult};

fn expect_served(server: *fake.Server) TestEqualError!void {
    server.mutex.lockUncancelable(testing.io);
    defer server.mutex.unlock(testing.io);
    try testing.expectEqual(server.replies.len, server.bodies.items.len);
}

fn expect_requests(route: Case.Route, primary: [][]u8, target: [][]u8) !void {
    for (target) |body| try expect_contains(body, Case.POLICY);
    for (primary) |body| {
        try expect_contains(body, Case.POLICY);
        try expect_contains(body, "\"model\":\"main\"");
        try testing.expect(std.mem.find(u8, body, "\"reasoning_effort\"") == null);
    }
    switch (route) {
        .fallback => {
            for (primary[2..]) |body| try testing.expectEqualStrings(primary[1], body);
            for (target) |body| {
                try expect_contains(body, "\"model\":\"recovery\"");
                try testing.expect(std.mem.find(u8, body, "\"reasoning_effort\"") == null);
            }
            try expect_contains(target[0], Case.PROMPT);
            try expect_contains(target[0], Case.READ_MARKER);
            try expect_result(target[0], "handoff_read");
            try expect_result(target[1], "handoff_only_edit");
            try testing.expectEqual(1, std.mem.count(u8, target[1], Case.EDIT_RESULT));
        },
        .prewalk => {
            for (target) |body| {
                try expect_contains(body, "\"model\":\"walk\"");
                try testing.expect(std.mem.find(u8, body, "\"reasoning_effort\"") == null);
            }
            try expect_contains(target[0], Case.PROMPT);
            try expect_result(primary[1], "handoff_read");
            try expect_result(target[0], "handoff_read");
            try expect_result(target[0], "handoff_first_edit");
            try testing.expectEqual(1, std.mem.count(u8, target[0], Case.EDIT_RESULT));
            try expect_result(target[1], "handoff_second_edit");
            try testing.expectEqual(2, std.mem.count(u8, target[1], Case.EDIT_RESULT));
        },
    }
}

fn expect_contains(text: []const u8, expected: []const u8) TestExpectError!void {
    try testing.expect(std.mem.find(u8, text, expected) != null);
}

fn expect_result(body: []const u8, call_id: []const u8) !void {
    var needle_buffer: [128]u8 = undefined;
    const needle = try std.mem.print(&needle_buffer, "\"tool_call_id\":\"{s}\"", .{call_id});
    try testing.expectEqual(1, std.mem.count(u8, body, needle));
}

fn deliver_end(scheduler: *Scheduler, index: u32, output: []const u8, end: wire.End) !void {
    var lines = std.mem.splitScalar(u8, output, '\n');
    var calls: u32 = 0;
    while (lines.next()) |line| {
        if (wire.parse_usage(line)) |usage| {
            try scheduler.send(.{ .usage = .{ .run = index, .call = usage } });
            calls += usage.calls;
        }
    }
    try testing.expect(calls > 0);
    try testing.expectEqual(0, end.usage.calls);
    scheduler.send_end(.{ .turn_ended = .{
        .run = index,
        .end = .{ .done = end.text },
        .usage = end.usage,
    } });
    const row = scheduler.actor.get(index);
    try testing.expectEqual(.done, row.state);
    // A turn is one assistant message: one per model call.
    try testing.expectEqual(calls, row.turns);
    try testing.expectEqual(calls, row.calls);
    try testing.expectEqualStrings(Case.ANSWER, row.result);

    const gpa = testing.allocator;
    const mail = try subagent_db.mail_take(scheduler.db, gpa, Case.PARENT, 2);
    defer subagent_db.Mail.free_all(gpa, mail);
    try testing.expectEqual(1, mail.len);
    try testing.expectEqual(.child_end, mail[0].kind());
    try testing.expectEqualStrings("ymir", mail[0].sender);
    try testing.expect(std.mem.startsWith(u8, mail[0].text, "[ymir_subagent completed]"));
    try expect_contains(mail[0].text, "(runId `" ++ Case.ID ++ "`, exit 0)");
    try testing.expect(std.mem.endsWith(u8, mail[0].text, Case.ANSWER));
}
