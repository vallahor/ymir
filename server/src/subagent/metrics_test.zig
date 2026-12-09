//! Debug timings of the subagent side, written as `[metric]` lines to the metric file
//! (server/src/metric.zig). They prove a shape (what
//! scales with what), not a speed: speed claims need a ReleaseFast run on a quiet machine.

const std = @import("std");
const metric = @import("../metric.zig");
const testing = std.testing;
const clock_module = @import("../clock.zig");
const run_module = @import("run.zig");
const actor_module = @import("actor.zig");
const db_module = @import("db.zig");
const scheduler_module = @import("scheduler.zig");

const Run = run_module.Run;
const Scheduler = scheduler_module;

const Samples = struct {
    values: [ROUNDS]u64 = undefined,
    count: usize = 0,

    const ROUNDS = 200;

    fn add(samples: *Samples, start: std.Io.Timestamp) void {
        samples.values[samples.count] = @intCast(start.durationTo(now()).nanoseconds);
        samples.count += 1;
    }

    fn p(samples: *Samples, percent: usize) f64 {
        const sorted = samples.values[0..samples.count];
        std.mem.sort(u64, sorted, {}, std.sort.asc(u64));
        return @as(
            f64,
            @floatFromInt(sorted[@min(sorted.len - 1, sorted.len * percent / 100)]),
        ) / 1000.0;
    }
};

fn now() std.Io.Timestamp {
    return std.Io.Clock.awake.now(testing.io);
}

const NoRunners = struct {
    fn spawn(_: *anyopaque, _: *const Run) void {}
    fn kill(_: *anyopaque, _: *const Run) void {}
    fn begin(_: *anyopaque, _: u32, _: *const Run) void {}
};

var context: u8 = 0;

fn scheduler_of(
    db: db_module.Db,
    clock: clock_module.Clock,
    config: actor_module.Config,
) Scheduler {
    return .init(testing.allocator, db, clock, .{
        .config = config,
        .runners = .{ .context = &context, .vtable = &.{
            .spawn = NoRunners.spawn,
            .kill = NoRunners.kill,
        } },
        .preparer = .{ .context = &context, .begin_fn = NoRunners.begin },
    });
}

fn owned(id: []const u8, parent: []const u8) !Run {
    const run: Run = .{ .id = id, .parent = parent, .task = "t", .report = .pass };
    return run.clone(testing.allocator);
}

// no reference test: git grep -inE 'mail.*(metric|round_trip)' a0301b53d -- '*_test.odin'
test "subagents metrics: mail send and take round trip" {
    var t = try db_module.TestDb.init();
    defer t.deinit();
    var samples: Samples = .{};
    for (0..Samples.ROUNDS) |_| {
        const start = now();
        _ = try db_module.mail_send(
            t.db,
            .{ .event_kind = .message, .sender = "yw_a", .recipient = "yw_b", .text = "a finding" },
            1,
        );
        const mails = try db_module.mail_take(t.db, testing.allocator, "yw_b", 8);
        samples.add(start);
        try testing.expectEqual(@as(usize, 1), mails.len);
        db_module.Mail.free_all(testing.allocator, mails);
    }
    try metric.line(
        "[metric] mail round trip p50 {d:.3} us, p99 {d:.3} us, max {d:.3} us",
        .{ samples.p(50), samples.p(99), samples.p(100) },
    );
}

// no reference test: git grep -inE 'oracle.*(metric|round_trip)' a0301b53d -- '*_test.odin'
test "subagents metrics: an oracle's take of calls only, with plain mail beside them" {
    var t = try db_module.TestDb.init();
    defer t.deinit();
    const main = "sup:s1";
    try testing.expectEqual(@as(?u32, 0), try db_module.oracle_set(t.db, main, "o_1", ""));
    // Plain mail for main stays unread: the filter skips it on every take.
    for (0..100) |_| _ = try db_module.mail_send(
        t.db,
        .{ .event_kind = .message, .sender = "yw_a", .recipient = main, .text = "a note" },
        1,
    );
    var samples: Samples = .{};
    for (0..Samples.ROUNDS) |_| {
        _ = try db_module.mail_send(
            t.db,
            .{
                .event_kind = .call,
                .priority = .interrupt,
                .sender = "yw_a",
                .recipient = main,
                .text = "which db?",
                .call = true,
            },
            1,
        );
        const start = now();
        const mails = try db_module.oracle_take(t.db, testing.allocator, main, "o_1", 8);
        samples.add(start);
        try testing.expectEqual(@as(usize, 1), mails.len);
        db_module.Mail.free_all(testing.allocator, mails);
    }
    try metric.line(
        "[metric] oracle mail take p50 {d:.3} us, p99 {d:.3} us, max {d:.3} us",
        .{ samples.p(50), samples.p(99), samples.p(100) },
    );
}

test "subagents metrics: review pair at 100 slots, actor and store parts" {
    const SLOTS = 100;
    const config: actor_module.Config = .{ .slots_max = SLOTS + 8, .session_slots_max = SLOTS + 8 };
    var t = try db_module.TestDb.init();
    defer t.deinit();
    var fake_clock: clock_module.FakeClock = .{ .wall = 1_000 };
    var s = scheduler_of(t.db, fake_clock.clock(), config);
    defer s.deinit();
    var actor: actor_module = .init(testing.allocator, config);
    defer actor.deinit();
    var effects: actor_module.Effects = .{};
    var id_buffer: [32]u8 = undefined;
    for (0..SLOTS) |i| {
        const id = try std.mem.print(&id_buffer, "yw_busy{d}", .{i});
        _ = try s.start(try owned(id, "sup:s1"));
        effects = .{};
        try actor.receive(.{ .admit = try owned(id, "sup:s1") }, 1, &effects);
    }
    var whole: Samples = .{};
    var pure: Samples = .{};
    const PAIRS = 50;
    for (0..PAIRS) |i| {
        var subagent_buffer: [32]u8 = undefined;
        var reviewer_buffer: [32]u8 = undefined;
        const subagent = try std.mem.print(&subagent_buffer, "yw_w{d}", .{i});
        const reviewer = try std.mem.print(&reviewer_buffer, "yw_r{d}", .{i});
        // The scheduler: actor, run rows, end notices.
        var start = now();
        const w = try s.start(try owned(subagent, "sup:s1"));
        const r = try s.start(try owned(reviewer, "sup:s1"));
        try s.send(.{ .turn_ended = .{ .run = w, .end = .{ .done = "built" } } });
        try s.send(.{ .turn_ended = .{ .run = r, .end = .{ .done = "approve" } } });
        whole.add(start);
        // The actor alone: the same messages with no store.
        start = now();
        effects = .{};
        try actor.receive(.{ .admit = try owned(subagent, "sup:s1") }, 1, &effects);
        const aw: u32 = @intCast(actor.entries.items.len - 1);
        effects = .{};
        try actor.receive(.{ .admit = try owned(reviewer, "sup:s1") }, 1, &effects);
        const ar: u32 = @intCast(actor.entries.items.len - 1);
        effects = .{};
        try actor.receive(
            .{ .turn_ended = .{ .run = aw, .end = .{ .done = "built" } } },
            1,
            &effects,
        );
        effects = .{};
        try actor.receive(
            .{ .turn_ended = .{ .run = ar, .end = .{ .done = "approve" } } },
            1,
            &effects,
        );
        pure.add(start);
    }
    const total = whole.p(50);
    const in_actor = pure.p(50);
    try metric.line("[metric] review pair at {d} slots p50 {d:.3} us: actor {d:.3} us, store " ++
        "and notices {d:.3} us", .{ SLOTS, total, in_actor, total - in_actor });
}

// no reference test: git grep -ni "terminal.history" a0301b53d -- 'src/*_test.odin'
test "subagents metrics: terminal history does not slow a start" {
    var t = try db_module.TestDb.init();
    defer t.deinit();
    var fake_clock: clock_module.FakeClock = .{ .wall = 1_000 };
    const HISTORY = 5000;
    var empty: Samples = .{};
    var full: Samples = .{};
    for ([_]*Samples{ &empty, &full }, 0..) |samples, pass| {
        if (pass == 1) {
            try t.db.begin_immediate();
            errdefer t.db.rollback();
            var id_buffer: [32]u8 = undefined;
            for (0..HISTORY) |i| {
                var run: Run = .{
                    .id = try std.mem.print(&id_buffer, "yw_old{d}", .{i}),
                    .parent = "sup:s0",
                    .state = .done,
                    .ended_ms = 5,
                };
                try db_module.run_put(t.db, testing.allocator, &run, "s0", null);
            }
            try t.db.commit();
        }
        var s = scheduler_of(
            t.db,
            fake_clock.clock(),
            .{ .slots_max = 1024, .session_slots_max = 1024 },
        );
        defer s.deinit();
        // A restart loads live runs only.
        _ = try s.recover();
        for (0..Samples.ROUNDS) |i| {
            var id_buffer: [32]u8 = undefined;
            const id = try std.mem.print(&id_buffer, "yw_n{d}_{d}", .{ pass, i });
            const start = now();
            _ = try s.start(try owned(id, "sup:s1"));
            samples.add(start);
        }
    }
    try metric.line(
        "[metric] start p50 with no history {d:.3} us, with {d} terminal runs {d:.3} us",
        .{ empty.p(50), HISTORY, full.p(50) },
    );
    // Off the request path: the start does not grow with the history.
    try testing.expect(full.p(50) < empty.p(50) * 4 + 200);
}
