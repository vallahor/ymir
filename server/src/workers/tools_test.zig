//! The coordination tools through codemode: a script calls them by name through the
//! catalog seam, against a real scheduler, project.db and planner.db.

const std = @import("std");
const testing = std.testing;
const codemode = @import("../codemode/codemode.zig");
const catalog_module = @import("../codemode/catalog.zig");
const clock_module = @import("../clock.zig");
const store = @import("../store/store.zig");
const policy_module = @import("../policy/root.zig");
const run_module = @import("run.zig");
const db_module = @import("db.zig");
const planner = @import("planner.zig");
const requests = @import("requests.zig");
const scheduler_module = @import("scheduler.zig");
const tools = @import("tools.zig");

const Run = run_module.Run;

/// The host-process control: a request goes straight to the scheduler.
const DirectControl = struct {
    scheduler: *scheduler_module.Scheduler,

    fn control(direct: *DirectControl) tools.Control {
        return .{ .context = direct, .request_fn = request };
    }

    fn request(context: *anyopaque, arena: std.mem.Allocator, req: requests.Request) anyerror!requests.Reply {
        const direct: *DirectControl = @ptrCast(@alignCast(context));
        const call = try requests.send(direct.scheduler.db, arena, "test", req, 1);
        _ = try requests.serve(direct.scheduler);
        var reply = (try db_module.reply_take(direct.scheduler.db, arena, call)) orelse return error.NoReply;
        defer reply.deinit(arena);
        return std.json.parseFromSliceLeaky(requests.Reply, arena, try arena.dupe(u8, reply.text), .{});
    }
};

const Empty = struct {
    fn list(_: *anyopaque) []const catalog_module.Tool {
        return &.{};
    }
    fn start(_: *anyopaque, _: []const u8, _: []const u8, _: bool, _: *const std.atomic.Value(bool)) catalog_module.StartError!catalog_module.CallId {
        return error.UnknownTool;
    }
    fn wait(_: *anyopaque, _: catalog_module.CallId, _: std.mem.Allocator) error{OutOfMemory}!catalog_module.Result {
        unreachable;
    }
};

const NoRunners = struct {
    fn spawn(_: *anyopaque, _: *const Run) void {}
    fn kill(_: *anyopaque, _: *const Run) void {}
    fn begin(_: *anyopaque, _: u32, _: *const Run) void {}
};

const Rig = struct {
    tmp: testing.TmpDir,
    db: db_module.Db,
    planner_db: db_module.Db,
    fake_clock: clock_module.FakeClock = .{ .wall = 1_000 },
    context: u8 = 0,
    scheduler: scheduler_module.Scheduler = undefined,
    direct: DirectControl = undefined,
    coordinator: tools.Coordinator = undefined,
    coord: tools.CoordCatalog = undefined,
    arena: std.heap.ArenaAllocator,
    stop: std.atomic.Value(bool) = .init(false),

    fn init(rig: *Rig) !void {
        rig.* = .{ .tmp = testing.tmpDir(.{}), .db = undefined, .planner_db = undefined, .arena = .init(testing.allocator) };
        var buffer: [256]u8 = undefined;
        var refusal: store.Refusal = .{};
        rig.db = try store.open(.project, try std.fmt.bufPrintSentinel(&buffer, ".zig-cache/tmp/{s}/project.db", .{&rig.tmp.sub_path}, 0), .read_write, &refusal);
        rig.planner_db = try store.open(.planner, try std.fmt.bufPrintSentinel(&buffer, ".zig-cache/tmp/{s}/planner.db", .{&rig.tmp.sub_path}, 0), .read_write, &refusal);
        rig.scheduler = .init(testing.allocator, rig.db, rig.fake_clock.clock(), .{
            .runners = .{ .context = &rig.context, .vtable = &.{ .spawn = NoRunners.spawn, .kill = NoRunners.kill } },
            .preparer = .{ .context = &rig.context, .begin_fn = NoRunners.begin },
        });
        rig.direct = .{ .scheduler = &rig.scheduler };
        rig.coordinator = .{
            .db = rig.db,
            .planner_db = rig.planner_db,
            .control = rig.direct.control(),
            .clock = rig.fake_clock.clock(),
            .caller = .{ .id = "sup:s1", .session = "s1", .cwd = "/p" },
            .seed = 42,
        };
        const inner: catalog_module.Catalog = .{ .context = &rig.context, .vtable = &.{ .list = Empty.list, .start = Empty.start, .wait = Empty.wait } };
        rig.coord = try .init(testing.allocator, inner, &rig.coordinator);
    }

    fn deinit(rig: *Rig) void {
        rig.coord.deinit();
        rig.scheduler.deinit();
        rig.db.close();
        rig.planner_db.close();
        rig.arena.deinit();
        rig.tmp.cleanup();
    }

    fn go(rig: *Rig, source: []const u8) !catalog_module.Result {
        return codemode.run(testing.allocator, rig.arena.allocator(), rig.coord.catalog(), source, .{ .stop = &rig.stop });
    }
};

test "workers tools: start without a step needs a name; with a name it starts" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const refused = try rig.go("return tools.start({task=\"build it\"}, {expect=\"fail\"})");
    try testing.expect(std.mem.find(u8, refused.text, "without a step needs a name") != null);
    try testing.expectEqual(@as(usize, 0), rig.scheduler.actor.entries.items.len);
    const ok = try rig.go("return tools.start{task=\"build it\", name=\"builder\"}");
    try testing.expect(!ok.failed);
    try testing.expect(std.mem.find(u8, ok.text, "as builder") != null);
    const run = rig.scheduler.actor.get(0);
    try testing.expectEqualStrings("builder", run.name);
    try testing.expectEqual(run_module.State.running, run.state);
    // An unknown field is refused before any effect.
    const unknown = try rig.go("return tools.start({task=\"x\", name=\"y\", budget=3}, {expect=\"fail\"})");
    try testing.expect(std.mem.find(u8, unknown.text, "bad arguments (UnknownField)") != null);
    try testing.expectEqual(@as(usize, 1), rig.scheduler.actor.entries.items.len);
    // The copy option names the files for the new worktree, one per line on the run.
    const copier = try rig.go("return tools.start{task=\"x\", name=\"copier\", worktree=true, copy={\"local.env\", \"conf/dev.json\"}}");
    try testing.expect(!copier.failed);
    try testing.expectEqualStrings("local.env\nconf/dev.json", rig.scheduler.actor.get(1).copy);
}

test "workers tools: start, worker_start and plan steps pass the same policy; the worker refuses what it denies" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    rig.coordinator.caller.policy =
        \\{"rules":[{"deny":"exec rm *"}]}
    ;
    _ = try rig.go(
        \\tools.start{task="a", name="one", policy={rules={{deny="exec git push *"}}}}
        \\tools.worker_start{task="b", name="two", policy={rules={{deny="exec git push *"}}}}
        \\tools.plan{title="P", steps={{title="s1", task="c", policy={rules={{deny="exec git push *"}}}}}}
    );
    try testing.expectEqual(@as(usize, 3), rig.scheduler.actor.entries.items.len);
    const roots: policy_module.Roots = .{ .home = "/h", .project = "/p", .workspace = "/p", .tmp = "/t" };
    for (rig.scheduler.actor.entries.items) |entry| {
        var policy = try policy_module.Policy.load(testing.allocator, &.{ null, null, null, null, entry.run.policy }, roots);
        defer policy.deinit();
        const push = policy.decide(.{ .kind = .exec, .target = "git push origin main" });
        try testing.expectEqual(policy_module.Decision.deny, push.decision);
        try testing.expectEqual(policy_module.Layer.worker_chain, push.layer);
        // The parent's chain still holds: a child is never wider.
        try testing.expectEqual(policy_module.Decision.deny, policy.decide(.{ .kind = .exec, .target = "rm -rf x" }).decision);
    }
    // The plan step's worker owns the step.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const plan = (try planner.load(rig.planner_db, arena.allocator(), rig.coordinator.caller.plan)).?;
    try testing.expectEqualStrings(rig.scheduler.actor.get(2).id, plan.steps[0].who);
    try testing.expectEqual(@as(u32, 1), rig.scheduler.actor.get(2).step);
}

test "workers tools: plan, close and review keep the acceptance gate" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const created = try rig.go("return tools.plan{title=\"Ship\", steps={{title=\"build\", accept={\"tests pass\"}}, {title=\"docs\", needs={1}}}}");
    try testing.expect(std.mem.find(u8, created.text, "with 2 steps") != null);
    const unchecked = try rig.go("return tools.close({step=1}, {expect=\"fail\"})");
    try testing.expect(std.mem.find(u8, unchecked.text, "unchecked") != null);
    const early = try rig.go("return tools.plan({step=2, state=\"active\"}, {expect=\"fail\"})");
    try testing.expect(std.mem.find(u8, early.text, "needs_first") != null);
    const review = try rig.go("return tools.review{verdict=\"approve\", text=\"good\", step=1}");
    try testing.expect(std.mem.find(u8, review.text, "approve") != null);
    const bad_verdict = try rig.go("return tools.review({verdict=\"maybe\", text=\"x\", step=1}, {expect=\"fail\"})");
    try testing.expect(std.mem.find(u8, bad_verdict.text, "approve or changes") != null);
    const closed = try rig.go("return tools.close{step=1, checks={{n=1, pass=true}}}");
    try testing.expect(std.mem.find(u8, closed.text, "closed") != null);
    const shown = try rig.go("return tools.plan{}");
    try testing.expect(std.mem.find(u8, shown.text, "2 docs [active]") != null);
    const last = try rig.go("return tools.plan{step=2, state=\"done\"}");
    try testing.expect(std.mem.find(u8, last.text, "the plan ended") != null);
}

test "workers tools: msg call and reply; wait ends the turn with its kind; query reads rows" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const sent = try rig.go("return tools.msg{to=\"yw_x\", text=\"why?\", call=true}");
    try testing.expect(std.mem.find(u8, sent.text, "call 1 queued to yw_x") != null);
    rig.coordinator.caller.id = "yw_x";
    const replied = try rig.go("return tools.msg{reply=1, text=\"because\"}");
    try testing.expect(std.mem.find(u8, replied.text, "reply 2 queued to sup:s1") != null);
    var reply = (try db_module.reply_take(rig.db, testing.allocator, 1)).?;
    defer reply.deinit(testing.allocator);
    try testing.expectEqualStrings("because", reply.text);
    const waited = try rig.go("return tools.wait({ids={\"yw_a\"}}, {structured=true}).wait.kind");
    try testing.expect(std.mem.find(u8, waited.text, "worker") != null);
    const rows = try rig.go("return tools.query{from=\"mail\"}");
    try testing.expect(std.mem.find(u8, rows.text, "2 rows") != null);
    const bad = try rig.go("return tools.query({from=\"steps\"}, {expect=\"fail\"})");
    try testing.expect(std.mem.find(u8, bad.text, "runs, mail or plans") != null);
}
