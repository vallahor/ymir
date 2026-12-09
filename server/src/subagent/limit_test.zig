//! The limit route end to end: Lua limit plugins, loaded like any plugin package, decide on
//! the starts and the usage of a scheduler over a private project.db.

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const metric = @import("../metric.zig");
const clock_module = @import("../clock.zig");
const protocol = @import("../wire/protocol.zig");
const Package = @import("../plugin/package.zig");
const Registry = @import("../plugin/registry.zig");
const run_module = @import("run.zig");
const db_module = @import("db.zig");
const limit_module = @import("limit.zig");
const scheduler_module = @import("scheduler.zig");

const Run = run_module.Run;
const Scheduler = scheduler_module;

/// Decides on the run's own input tokens; a start by its task.
const CAP_SOURCE =
    \\return function(operation, input)
    \\  if operation == "register" then
    \\    return ymir.json.encode(ymir.json.array({{kind = "limit", id = "tokens", description = "Caps the input tokens of a run"}}))
    \\  end
    \\  local r = ymir.json.decode(input)
    \\  if r.request ~= "usage" then
    \\    if r.start.task == "refuse me" then return ymir.json.encode({decision = "refuse", reason = "no starts today"}) end
    \\    if r.start.task == "stop me" then return ymir.json.encode({decision = "stop", reason = "no runs now"}) end
    \\    if r.start.task == "hold me" then return ymir.json.encode({decision = "hold", reason = "wait for the budget"}) end
    \\    return ymir.json.encode({decision = "continue"})
    \\  end
    \\  local total = r.usage.run_total.input
    \\  if total >= 1000 then error("the cap broke") end
    \\  if total >= 100 then return ymir.json.encode({decision = "stop", reason = "over 100 tokens"}) end
    \\  if total >= 50 then return ymir.json.encode({decision = "hold", reason = "over 50 tokens"}) end
    \\  return ymir.json.encode({decision = "continue"})
    \\end
;

/// Holds every run whose tree used 100 input tokens or more.
const TREE_SOURCE =
    \\return function(operation, input)
    \\  if operation == "register" then
    \\    return ymir.json.encode(ymir.json.array({{kind = "limit", id = "tree"}}))
    \\  end
    \\  local r = ymir.json.decode(input)
    \\  if r.request == "usage" and r.usage.tree_total.input >= 100 then
    \\    return ymir.json.encode({decision = "hold", reason = "the tree is over 100 tokens"})
    \\  end
    \\  return ymir.json.encode({decision = "continue"})
    \\end
;

/// Holds a run after a call of 50 input tokens or more; its re-check answers `continue`.
const ONCE_SOURCE =
    \\return function(operation, input)
    \\  if operation == "register" then
    \\    return ymir.json.encode(ymir.json.array({{kind = "limit", id = "once"}}))
    \\  end
    \\  local r = ymir.json.decode(input)
    \\  if r.request == "usage" and r.usage.point == "call" and r.usage.run_total.input >= 50 then
    \\    return ymir.json.encode({decision = "hold", reason = "a pause after 50 tokens"})
    \\  end
    \\  return ymir.json.encode({decision = "continue"})
    \\end
;

const PLUGINS_MAX = 2;

/// What the limit plugins were asked about usage: the counts, not the strings (they live for
/// the call only).
const Seen = struct { point: protocol
    .UsagePoint, call_input: i64, run_input: i64, tree_input: i64, run_calls: i64 };

const Rig = struct {
    t: db_module.TestDb,
    fake_clock: clock_module.FakeClock = .{ .wall = 1_000 },
    arena: std.heap.ArenaAllocator,
    tmps: [PLUGINS_MAX]testing.TmpDir = undefined,
    packages: [PLUGINS_MAX]Package = undefined,
    count: u32 = 0,
    registry: Registry,
    route: limit_module.Route = .{ .targets = &.{} },
    spawned: u32 = 0,
    killed: u32 = 0,
    seen: std.ArrayList(Seen) = .empty,

    fn init() !Rig {
        return .{
            .t = try db_module.TestDb.init(),
            .arena = .init(testing.allocator),
            .registry = .init(testing.allocator, &.{}),
        };
    }

    fn deinit(rig: *Rig) void {
        for (rig.packages[0..rig.count], rig.tmps[0..rig.count]) |*package, *tmp| {
            package.deinit(testing.io);
            tmp.cleanup();
        }
        rig.seen.deinit(testing.allocator);
        rig.registry.deinit();
        rig.arena.deinit();
        rig.t.deinit();
    }

    /// Loads a Lua package with `id` and `source` in place, then publishes every loaded one.
    fn load(rig: *Rig, id: []const u8, source: []const u8) !void {
        // skip: requires POSIX (not supported on Windows).
        if (builtin.os.tag == .windows) return error.SkipZigTest;
        if (rig.count == PLUGINS_MAX) return error.TooManyPlugins;
        const arena = rig.arena.allocator();
        const slot = rig.count;
        rig.tmps[slot] = testing.tmpDir(.{});
        const tmp = &rig.tmps[slot];
        const manifest = try arena.print("{{\"id\":\"{s}\",\"version\":\"0.1.0\",\"contract\":1," ++
            "\"experimental\":true,\"runtime\":\"lua\",\"entry\":\"plugin.lua\",\"roles\":\"serv" ++
            "er\"}}", .{id});
        try tmp.dir.writeFile(testing.io, .{ .sub_path = Package.MANIFEST_NAME, .data = manifest });
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "plugin.lua", .data = source });
        const root = try arena.print(".zig-cache/tmp/{s}", .{tmp.sub_path});
        const admitted = switch (try Package.admit(
            arena,
            arena,
            testing.io,
            tmp.dir,
            root,
            .install,
        )) {
            .admitted => |admitted| admitted,
            .refused => return error.PluginRefused,
        };
        const print = Package.content_fingerprint(
            testing.io,
            tmp.dir,
            admitted.text,
            admitted.manifest,
            null,
        ) orelse return error.PluginRefused;
        const trust: Package.Trust = .{
            .id = admitted.manifest.id,
            .runtime = admitted.manifest.runtime,
            .fingerprint = print,
        };
        var refused: Package.Diagnostics = .{};
        rig.packages[slot].load(
            testing.allocator,
            arena,
            testing.io,
            tmp.dir,
            root,
            "{}",
            null,
            trust,
            "",
            &refused,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => |refusal| {
                tmp.cleanup();
                std.log.err("load: {s}", .{try Package.describe(arena, refusal, refused)});
                return error.PluginRefused;
            },
        };
        rig.count += 1;
        var batches: [PLUGINS_MAX]Registry.Batch = undefined;
        var named: [PLUGINS_MAX]limit_module.Named = undefined;
        for (rig.packages[0..rig.count], 0..) |*package, i| {
            const plugin = package.as_plugin();
            const descriptors = switch (try Package.register(arena, plugin)) {
                .descriptors => |descriptors| descriptors,
                .refused => return error.PluginRefused,
            };
            batches[i] = .{ .plugin = package.manifest.id, .descriptors = descriptors };
            named[i] = .{ .id = package.manifest.id, .plugin = plugin };
        }
        rig.registry.publish(arena, batches[0..rig.count], null) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.PluginRefused,
        };
        rig.route.targets = try limit_module.targets_of(
            arena,
            rig.registry.entries,
            named[0..rig.count],
        );
    }

    fn scheduler(rig: *Rig) Scheduler {
        return .init(testing.allocator, rig.t.db, rig.fake_clock.clock(), .{
            .runners = .{ .context = rig, .vtable = &.{ .spawn = spawn, .kill = kill } },
            .preparer = .{ .context = rig, .begin_fn = begin },
            .limit = .{ .context = rig, .ask_fn = ask },
        });
    }

    /// Keeps the usage that the limit plugins get, then asks them (none: no answer).
    fn ask(
        context: *anyopaque,
        arena: std.mem.Allocator,
        input: []const u8,
    ) std.mem.Allocator.Error![]const limit_module.Answer {
        const rig: *Rig = @ptrCast(@alignCast(context));
        const Input = struct {
            request: limit_module.RequestKind,
            usage: ?struct {
                point: protocol.UsagePoint,
                call: struct { input: i64 },
                run_total: struct { input: i64, calls: i64 },
                tree_total: struct { input: i64 },
            } = null,
        };
        const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
        const asked = std.json.parseFromSliceLeaky(Input, arena, input, options) catch |err|
            switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => @panic("a limit input that is not its JSON"),
            };
        if (asked.usage) |usage| try rig.seen.append(testing.allocator, .{
            .point = usage.point,
            .call_input = usage.call.input,
            .run_input = usage.run_total.input,
            .tree_input = usage.tree_total.input,
            .run_calls = usage.run_total.calls,
        });
        return rig.route.hook().ask(arena, input);
    }

    fn spawn(context: *anyopaque, _: *const Run) void {
        const rig: *Rig = @ptrCast(@alignCast(context));
        rig.spawned += 1;
    }

    fn kill(context: *anyopaque, _: *const Run) void {
        const rig: *Rig = @ptrCast(@alignCast(context));
        rig.killed += 1;
    }

    fn begin(_: *anyopaque, _: u32, _: *const Run) void {}

    fn audit_count(rig: *Rig, run: []const u8) !usize {
        return (try limit_module.audit_read(rig.t.db, rig.arena.allocator(), run)).len;
    }

    /// The text of the newest mail to `who`, in the rig's arena; "" when there is none.
    fn last_mail(rig: *Rig, who: []const u8) ![]const u8 {
        const mails = try db_module.mail_take(rig.t.db, testing.allocator, who, 16);
        defer db_module.Mail.free_all(testing.allocator, mails);
        if (mails.len == 0) return "";
        return rig.arena.allocator().dupe(u8, mails[mails.len - 1].text);
    }
};

fn new_run(id: []const u8, parent: []const u8, task: []const u8) !Run {
    var run: Run = .{ .report = .pass };
    errdefer run.deinit(testing.allocator);
    try run.set(testing.allocator, "id", id);
    try run.set(testing.allocator, "parent", parent);
    try run.set(testing.allocator, "task", task);
    return run;
}

fn call(input: i64) run_module.Usage {
    return .{ .input = input, .output = 1, .calls = 1 };
}

test "subagents limit route: one usage ask per call and per end, with run and tree totals" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler();
    defer s.deinit();
    const p = try s.start(try new_run("yw_p", "sup:s1", "work"));
    const c = try s.start(try new_run("yw_c", "yw_p", "work"));
    try s.send(.{ .usage = .{ .run = c, .call = call(10) } });
    try s.send(.{ .usage = .{ .run = p, .call = call(5) } });
    // The end line's calls count before the end, so the end ask has them.
    try s.send(.{ .turn_ended = .{ .run = c, .end = .{ .done = "ok" }, .usage = call(3) } });
    try testing.expectEqual(@as(usize, 4), rig.seen.items.len);
    try testing.expectEqual(
        Seen{ .point = .call, .call_input = 10, .run_input = 10, .tree_input = 10, .run_calls = 1 },
        rig.seen.items[0],
    );
    try testing.expectEqual(
        Seen{ .point = .call, .call_input = 5, .run_input = 5, .tree_input = 15, .run_calls = 1 },
        rig.seen.items[1],
    );
    try testing.expectEqual(
        Seen{ .point = .call, .call_input = 3, .run_input = 13, .tree_input = 18, .run_calls = 2 },
        rig.seen.items[2],
    );
    try testing.expectEqual(
        Seen{ .point = .end, .call_input = 0, .run_input = 13, .tree_input = 18, .run_calls = 2 },
        rig.seen.items[3],
    );
}

// no reference test: git grep -n -E 'depth >|DEPTH|nest' a0301b53d -- src/agent
//   (no subagent nesting limit; audit 1202 M8 found a 9-level chain)
test "subagents limit route: a subagent at the fourth level cannot start a fifth" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler();
    defer s.deinit();
    _ = try s.start(try new_run("yw_0", "sup:s1", "work"));
    _ = try s.start(try new_run("yw_1", "yw_0", "work"));
    _ = try s.start(try new_run("yw_2", "yw_1", "work"));
    _ = try s.start(try new_run("yw_3", "yw_2", "work"));
    try testing.expectError(error.LimitRefused, s.start(try new_run("yw_4", "yw_3", "work")));
    try testing.expectEqual(@as(?u32, null), s.actor.find("yw_4"));
    try testing.expectEqualStrings(
        "subagents nest at most 4 levels: yw_3 is at level 4",
        s.refused(),
    );
    // A sibling at a lower level still starts.
    _ = try s.start(try new_run("yw_5", "yw_2", "work"));
    // The review of a run at level 4 still starts.
    var reviewer = try new_run("yw_6", "yw_3", "review");
    reviewer.role = .reviewer;
    _ = try s.start(reviewer);
}

test "subagents limit route: with no limit plugin nothing stops for usage" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler();
    defer s.deinit();
    const w = try s.start(try new_run("yw_w", "sup:s1", "work"));
    try s.send(.{ .usage = .{ .run = w, .call = call(1_000_000) } });
    try testing.expectEqual(run_module.State.running, s.actor.get(w).state);
}

test "subagents limit route: a start at any quota percentage starts without a confirm" {
    var rig = try Rig.init();
    defer rig.deinit();
    try rig.load("cap", CAP_SOURCE);
    var s = rig.scheduler();
    defer s.deinit();
    const w = try s.start(try new_run("yw_w", "sup:s1", "work"));
    try testing.expectEqual(run_module.State.running, s.actor.get(w).state);
}

test "subagents limit route: a refuse keeps the subagent from starting" {
    var rig = try Rig.init();
    defer rig.deinit();
    try rig.load("cap", CAP_SOURCE);
    var s = rig.scheduler();
    defer s.deinit();
    const p = try s.start(try new_run("yw_p", "sup:s1", "work"));
    try testing.expectError(error.LimitRefused, s.start(try new_run("yw_c", "yw_p", "refuse me")));
    try testing.expectEqual(@as(?u32, null), s.actor.find("yw_c"));
    try testing.expectEqualStrings("cap/tokens refuse: no starts today", s.refused());
    _ = p;
}

test "subagents limit route: each decision writes one audit row and shows its reason" {
    var rig = try Rig.init();
    defer rig.deinit();
    try rig.load("cap", CAP_SOURCE);
    var s = rig.scheduler();
    defer s.deinit();
    try testing.expectError(
        error.LimitRefused,
        s.start(try new_run("yw_c", "sup:s1", "refuse me")),
    );
    try testing.expectEqual(@as(usize, 1), try rig.audit_count("yw_c"));
    try testing.expectEqualStrings(
        "[ymir limit] yw_c run_start: cap/tokens refuse: no starts today",
        try rig.last_mail("sup:s1"),
    );
}

test "subagents limit route: a stop ends the run cancelled with cause limit and the reason in error" {
    var rig = try Rig.init();
    defer rig.deinit();
    try rig.load("cap", CAP_SOURCE);
    var s = rig.scheduler();
    defer s.deinit();
    const w = try s.start(try new_run("yw_w", "sup:s1", "work"));
    try s.send(.{ .usage = .{ .run = w, .call = call(120) } });
    const run = s.actor.get(w);
    try testing.expectEqual(run_module.State.cancelled, run.state);
    try testing.expectEqual(run_module.EndCause.limit, run.cause);
    try testing.expectEqualStrings("cap/tokens stop: over 100 tokens", run.@"error");
    try testing.expectEqual(@as(u32, 1), rig.killed);
}

test "subagents limit route: a hold keeps no process until the user resumes" {
    var rig = try Rig.init();
    defer rig.deinit();
    try rig.load("cap", CAP_SOURCE);
    var s = rig.scheduler();
    defer s.deinit();
    const w = try s.start(try new_run("yw_w", "sup:s1", "work"));
    try s.send(.{ .usage = .{ .run = w, .call = call(60) } });
    try testing.expectEqual(run_module.WaitKind.limit, s.actor.get(w).wait_kind);
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(w).state);
    try testing.expectEqual(@as(u32, 1), rig.killed);
    try s.send(.tick);
    try testing.expectEqual(@as(u32, 1), rig.spawned);
    try s.send(.{ .@"resume" = .{ .run = w, .text = "go on" } });
    try testing.expectEqual(run_module.State.running, s.actor.get(w).state);
}

test "subagents limit route: a hold at a start keeps the run queued; only a stop at a start is a refuse" {
    var rig = try Rig.init();
    defer rig.deinit();
    try rig.load("cap", CAP_SOURCE);
    var s = rig.scheduler();
    defer s.deinit();
    // `stop` at a start: the run does not start, as for `refuse`.
    try testing.expectError(error.LimitRefused, s.start(try new_run("yw_s", "sup:s1", "stop me")));
    try testing.expectEqual(@as(?u32, null), s.actor.find("yw_s"));
    try testing.expectEqualStrings("cap/tokens stop: no runs now", s.refused());
    // `hold` at a start: the run is admitted queued, with no process.
    const h = try s.start(try new_run("yw_h", "sup:s1", "hold me"));
    try testing.expectEqual(run_module.State.queued, s.actor.get(h).state);
    try testing.expectEqual(run_module.WaitKind.limit, s.actor.get(h).wait_kind);
    try testing.expectEqual(@as(u32, 0), rig.spawned);
    try testing.expectEqualStrings("cap/tokens hold: wait for the budget", s.actor.get(h).@"error");
    // Before its period it is not asked again and stays queued.
    try s.send(.tick);
    try testing.expectEqual(@as(usize, 0), rig.seen.items.len);
    try testing.expectEqual(run_module.State.queued, s.actor.get(h).state);
    // The re-check is a usage ask of point `hold`; its `continue` starts the run.
    rig.fake_clock.wall += s.actor.config.limit_recheck_ms;
    try s.send(.tick);
    try testing.expectEqual(protocol.UsagePoint.hold, rig.seen.items[0].point);
    try testing.expectEqual(run_module.State.running, s.actor.get(h).state);
    try testing.expectEqual(@as(u32, 1), rig.spawned);
    try testing.expectEqualStrings("", s.actor.get(h).@"error");
}

test "subagents limit route: a held run is asked again after its period; a continue releases it" {
    var rig = try Rig.init();
    defer rig.deinit();
    try rig.load("once", ONCE_SOURCE);
    var s = rig.scheduler();
    defer s.deinit();
    const w = try s.start(try new_run("yw_w", "sup:s1", "work"));
    try s.send(.{ .usage = .{ .run = w, .call = call(60) } });
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(w).state);
    try testing.expectEqual(@as(u32, 1), rig.spawned);
    // Before its period the held run is not asked again.
    try s.send(.tick);
    try testing.expectEqual(@as(usize, 1), rig.seen.items.len);
    rig.fake_clock.wall += s.actor.config.limit_recheck_ms;
    try s.send(.tick);
    try testing.expectEqual(@as(usize, 2), rig.seen.items.len);
    try testing.expectEqual(protocol.UsagePoint.hold, rig.seen.items[1].point);
    try testing.expectEqual(@as(i64, 0), rig.seen.items[1].call_input);
    try testing.expectEqual(@as(i64, 60), rig.seen.items[1].run_input);
    // The answer was `continue`: the run goes on in a new process, with no user resume.
    try testing.expectEqual(run_module.State.running, s.actor.get(w).state);
    try testing.expectEqual(@as(u32, 2), rig.spawned);
    try testing.expectEqualStrings("", s.actor.get(w).@"error");
    // The start, the call and the re-check: one audit row each.
    try testing.expectEqual(@as(usize, 3), try rig.audit_count("yw_w"));
}

test "subagents limit route: a re-check that still holds keeps the run asleep" {
    var rig = try Rig.init();
    defer rig.deinit();
    try rig.load("cap", CAP_SOURCE);
    var s = rig.scheduler();
    defer s.deinit();
    const w = try s.start(try new_run("yw_w", "sup:s1", "work"));
    try s.send(.{ .usage = .{ .run = w, .call = call(60) } });
    rig.fake_clock.wall += s.actor.config.limit_recheck_ms;
    try s.send(.tick);
    try testing.expectEqual(protocol.UsagePoint.hold, rig.seen.items[rig.seen.items.len - 1].point);
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(w).state);
    try testing.expectEqual(run_module.WaitKind.limit, s.actor.get(w).wait_kind);
    try testing.expectEqual(@as(u32, 1), rig.spawned);
    try testing.expectEqualStrings("cap/tokens hold: over 50 tokens", s.actor.get(w).@"error");
}

test "subagents limit route: a failed limit call continues with an error line" {
    var rig = try Rig.init();
    defer rig.deinit();
    try rig.load("cap", CAP_SOURCE);
    var s = rig.scheduler();
    defer s.deinit();
    const w = try s.start(try new_run("yw_w", "sup:s1", "work"));
    try s.send(.{ .usage = .{ .run = w, .call = call(1500) } });
    try testing.expectEqual(run_module.State.running, s.actor.get(w).state);
    const mail = try rig.last_mail("sup:s1");
    try testing.expect(std.mem.startsWith(
        u8,
        mail,
        "[ymir limit] yw_w usage: cap/tokens continue: the limit call failed: ",
    ));
    const rows = try limit_module.audit_read(rig.t.db, rig.arena.allocator(), "yw_w");
    try testing.expect(std.mem.find(u8, rows[rows.len - 1], "\"failed\":true") != null);
}

test "subagents limit route: when two plugins answer, the strictest wins" {
    var rig = try Rig.init();
    defer rig.deinit();
    try rig.load("cap", CAP_SOURCE);
    try rig.load("tree", TREE_SOURCE);
    var s = rig.scheduler();
    defer s.deinit();
    const w = try s.start(try new_run("yw_w", "sup:s1", "work"));
    try s.send(.{ .usage = .{ .run = w, .call = call(120) } });
    // tree says hold, cap says stop: stop wins, and both reasons are kept.
    try testing.expectEqual(run_module.State.cancelled, s.actor.get(w).state);
    try testing.expectEqualStrings(
        "cap/tokens stop: over 100 tokens; tree/tree hold: the tree is over 100 tokens",
        s.actor.get(w).@"error",
    );
}

/// Answers without reading its input: its call is the evaluator's own cost.
const NOOP_SOURCE =
    \\return function(operation, input)
    \\  if operation == "register" then
    \\    return ymir.json.encode(ymir.json.array({{kind = "limit", id = "noop"}}))
    \\  end
    \\  return "{\"decision\":\"continue\"}"
    \\end
;

fn p50(samples: []u64) f64 {
    std.mem.sort(u64, samples, {}, std.sort.asc(u64));
    return @as(f64, @floatFromInt(samples[samples.len / 2])) / 1000.0;
}

fn since(start: std.Io.Timestamp) u64 {
    return @intCast(start.durationTo(std.Io.Clock.awake.now(testing.io)).nanoseconds);
}

test "subagents limit route: the parts of one limit round trip (Debug timing)" {
    var rig = try Rig.init();
    defer rig.deinit();
    try rig.load("cap", CAP_SOURCE);
    var s = rig.scheduler();
    defer s.deinit();
    const w = try s.start(try new_run("yw_w", "sup:s1", "work"));
    const ROUNDS = 200;
    var round: [ROUNDS]u64 = undefined;
    for (&round) |*sample| {
        const start = std.Io.Clock.awake.now(testing.io);
        try s.send(.{ .usage = .{ .run = w, .call = .{ .calls = 1 } } });
        sample.* = since(start);
    }
    try rig.load("noop", NOOP_SOURCE);
    const count: protocol.UsageCount = .{
        .input = 10,
        .output = 2,
        .cache_read = 0,
        .cache_write = 0,
        .calls = 1,
    };
    const data: protocol.UsageData = .{
        .run = "yw_w",
        .session = "s1",
        .parent = "sup:s1",
        .subagent = "",
        .model = "m",
        .point = .call,
        .call = count,
        .turns = 0,
        .wall_ms = 5,
        .run_total = count,
        .tree_total = count,
    };
    const cap = rig.packages[0].as_plugin();
    const noop = rig.packages[1].as_plugin();
    const target: limit_module.Target = .{
        .plugin_id = "cap",
        .limit_id = "tokens",
        .plugin = cap,
    };
    var encode: [ROUNDS]u64 = undefined;
    var evaluator: [ROUNDS]u64 = undefined;
    var plugin_call: [ROUNDS]u64 = undefined;
    var decode: [ROUNDS]u64 = undefined;
    var audit: [ROUNDS]u64 = undefined;
    var run_row: [ROUNDS]u64 = undefined;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for (0..ROUNDS) |i| {
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        var start = std.Io.Clock.awake.now(testing.io);
        const input = try limit_module.input_of(a, .usage, null, &data);
        encode[i] = since(start);
        start = std.Io.Clock.awake.now(testing.io);
        _ = try noop.invoke(a, "limit.noop", input);
        evaluator[i] = since(start);
        start = std.Io.Clock.awake.now(testing.io);
        const outcome = try cap.invoke(a, "limit.tokens", input);
        plugin_call[i] = since(start);
        start = std.Io.Clock.awake.now(testing.io);
        const answer = try limit_module.answer_of(a, target, outcome);
        decode[i] = since(start);
        start = std.Io.Clock.awake.now(testing.io);
        try limit_module.audit_write(rig.t.db, a, 1, "yw_parts", .usage, answer);
        audit[i] = since(start);
        start = std.Io.Clock.awake.now(testing.io);
        try db_module.run_put(rig.t.db, testing.allocator, s.actor.get(w), "s1", null);
        run_row[i] = since(start);
    }
    // The same call in a new arena each time: every evaluator allocation is a new block.
    var fresh_call: [ROUNDS]u64 = undefined;
    for (&fresh_call) |*sample| {
        var fresh: std.heap.ArenaAllocator = .init(testing.allocator);
        defer fresh.deinit();
        const input = try limit_module.input_of(fresh.allocator(), .usage, null, &data);
        const start = std.Io.Clock.awake.now(testing.io);
        _ = try cap.invoke(fresh.allocator(), "limit.tokens", input);
        sample.* = since(start);
    }
    try metric.line("[metric] limit round trip parts p50 us: round {d:.3}; encode {d:.3}, " ++
        "evaluator (no-op call) {d:.3}, plugin call {d:.3} (in a new arena {d:.3}), decode " ++
        "{d:.3}, db audit {d:.3}, run row {d:.3}", .{
        p50(&round),      p50(&encode), p50(&evaluator),
        p50(
            &plugin_call,
        ),
        p50(&fresh_call), p50(&decode), p50(&audit),
        p50(&run_row),
    });
}

test "subagents limit route: the persisted limit round trip (Debug timing)" {
    var rig = try Rig.init();
    defer rig.deinit();
    try rig.load("cap", CAP_SOURCE);
    var s = rig.scheduler();
    defer s.deinit();
    const w = try s.start(try new_run("yw_w", "sup:s1", "work"));
    const ROUNDS = 200;
    var samples: [ROUNDS]u64 = undefined;
    // One round: a usage message, its row write, the plugin call, the audit row, the decision.
    for (&samples) |*sample| {
        const start = std.Io.Clock.awake.now(testing.io);
        try s.send(.{ .usage = .{ .run = w, .call = .{ .calls = 1 } } });
        sample.* = @intCast(start.durationTo(std.Io.Clock.awake.now(testing.io)).nanoseconds);
    }
    try testing.expectEqual(run_module.State.running, s.actor.get(w).state);
    // One row for the start, one per round.
    try testing.expectEqual(@as(usize, ROUNDS + 1), try rig.audit_count("yw_w"));
    std.mem.sort(u64, &samples, {}, std.sort.asc(u64));
    try metric.line("[metric] limit plugin round trip p50 {d:.3} us, p99 {d:.3} us, max {d:.3} " ++
        "us", .{
        @as(f64, @floatFromInt(samples[ROUNDS / 2])) / 1000.0,
        @as(f64, @floatFromInt(samples[ROUNDS * 99 / 100])) / 1000.0,
        @as(f64, @floatFromInt(samples[ROUNDS - 1])) / 1000.0,
    });
}
