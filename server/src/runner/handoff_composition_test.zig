//! Runs the real worker turn against loopback providers and passes its wire end to the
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
const Scheduler = @import("../workers/scheduler.zig");
const worker_db = @import("../workers/db.zig");
const worker = @import("../workers/run.zig");
const wire = @import("../workers/wire.zig");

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

    var database = try worker_db.TestDb.init();
    defer database.deinit();
    var launches: Launches = .{};
    var scheduler = Scheduler.init(gpa, database.db, clock.clock(), .{
        .config = .{ .nudge_report = false },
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
    try run_worker(Process, &clock, &env, &harness, &scheduler, index, .{
        .root = root,
        .home = home,
        .events = &events.writer,
        .output = &output.writer,
    });

    const status = wire.find_end(arena, output.written()) orelse return error.MissingWorkerEnd;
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

    fn spawn(context: *anyopaque, _: *const worker.Run) void {
        const launches: *Launches = @ptrCast(@alignCast(context));
        launches.count += 1;
    }

    fn kill(_: *anyopaque, _: *const worker.Run) void {}

    fn prepare(context: *anyopaque, _: u32, _: *const worker.Run) void {
        const launches: *Launches = @ptrCast(@alignCast(context));
        launches.prepared += 1;
    }
};

fn run_row() std.mem.Allocator.Error!worker.Run {
    const gpa = testing.allocator;
    var row: worker.Run = .{ .worktree = false };
    errdefer row.deinit(gpa);
    try row.set(gpa, "id", Case.ID);
    try row.set(gpa, "parent", Case.PARENT);
    try row.set(gpa, "task", Case.PROMPT);
    return row;
}

const WorkerFiles = struct {
    root: []const u8,
    home: []const u8,
    events: *std.Io.Writer,
    output: *std.Io.Writer,
};

fn run_worker(
    comptime Process: type,
    clock: *FakeClock,
    env: *const std.process.Environ.Map,
    harness: *Harness,
    scheduler: *Scheduler,
    index: u32,
    files: WorkerFiles,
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
    var gate: Gate = .{};
    models.gate = .{ .context = &gate, .check_fn = Gate.check };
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
    reads: u32 = 0,
    edits: u32 = 0,

    fn check(context: ?*anyopaque, call: agent.ToolCall) agent.GateResult {
        const gate: *Gate = @ptrCast(@alignCast(context.?));
        const kind = catalog.kind_of(call.name) orelse return .{ .deny = "not a fixture tool" };
        switch (kind) {
            .read => gate.reads += 1,
            .edit => gate.edits += 1,
            else => return .{ .deny = "not a fixture tool" },
        }
        return .allow;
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
    const mail = try worker_db.mail_take(scheduler.db, gpa, Case.PARENT, 2);
    defer worker_db.Mail.free_all(gpa, mail);
    try testing.expectEqual(1, mail.len);
    try testing.expectEqual(.child_end, mail[0].kind());
    try testing.expectEqualStrings("ymir", mail[0].sender);
    try testing.expect(std.mem.startsWith(u8, mail[0].text, "[ymir_worker completed]"));
    try expect_contains(mail[0].text, "(runId `" ++ Case.ID ++ "`, exit 0)");
    try testing.expect(std.mem.endsWith(u8, mail[0].text, Case.ANSWER));
}
