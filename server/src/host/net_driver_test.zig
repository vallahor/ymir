//! Tests for the event-driven host `NetDriver` (`server/src/host/net_driver.zig`).
// no reference test: rg -n "NetDriver|net_driver" server/src (new host driver, no reference route)
const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const host = @import("host.zig");
const net_driver = @import("net_driver.zig");
const loop_root = @import("../loop/root.zig");
const Loop = loop_root.Loop;
const Event = loop_root.Event;
const FakeClock = @import("../clock.zig").FakeClock;
const store = @import("../store/store.zig");
const workers_db = @import("../workers/db.zig");
const run_module = @import("../workers/run.zig");
const lifetime = @import("../workers/lifetime.zig");
const Actor = @import("../workers/actor.zig");
const nets = @import("../nets/root.zig");
const engine = nets.engine;

const TestDb = struct {
    tmp: testing.TmpDir,
    db: store.Db,

    fn init() !TestDb {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [256]u8 = undefined;
        const path = try std.mem.printSentinel(
            &buffer,
            ".zig-cache/tmp/{s}/project.db",
            .{&tmp.sub_path},
            0,
        );
        var refusal: store.Refusal = .{};
        return .{ .tmp = tmp, .db = try store.open(.project, path, .read_write, &refusal) };
    }

    fn deinit(self: *TestDb) void {
        self.db.close();
        self.tmp.cleanup();
    }
};

const RingRecorder = struct {
    gpa: Allocator,
    rings: std.ArrayList([]u8) = .empty,

    fn init(gpa: Allocator) RingRecorder {
        return .{ .gpa = gpa };
    }

    fn deinit(self: *RingRecorder) void {
        for (self.rings.items) |entry| self.gpa.free(entry);
        self.rings.deinit(self.gpa);
    }

    fn sink(self: *RingRecorder) net_driver.RingSink {
        return .{ .context = self, .ring_fn = record };
    }

    fn record(context: *anyopaque, project_index: u32, who: []const u8) void {
        _ = project_index;
        const self: *RingRecorder = @ptrCast(@alignCast(context));
        const copy = self.gpa.dupe(u8, who) catch return;
        self.rings.append(self.gpa, copy) catch self.gpa.free(copy);
    }
};

const NET_TIMER =
    \\# net timer_auto
    \\
    \\## Purpose
    \\
    \\Wait for a two-second timer, then finish.
    \\
    \\## Places
    \\
    \\| place | capacity | note |
    \\|---|---|---|
    \\| start | - | - |
    \\| done | - | - |
    \\
    \\## Transitions
    \\
    \\| transition | in | out | handler | note |
    \\|---|---|---|---|---|
    \\| wait_two | start | done | timer | - |
    \\
    \\## Code
    \\
    \\```lua wait_two.run
    \\return {seconds = 2}
    \\```
    \\
    \\```lua wait_two.done
    \\return {done = {res.at}}
    \\```
    \\
;

const NET_WAIT_WORKER =
    \\# net wait_worker
    \\
    \\## Purpose
    \\
    \\Wait for a worker run and route pass vs failed.
    \\
    \\## Places
    \\
    \\| place | capacity | note |
    \\|---|---|---|
    \\| pending | - | - |
    \\| passed | - | - |
    \\| failed_out | - | - |
    \\
    \\## Transitions
    \\
    \\| transition | in | out | handler | note |
    \\|---|---|---|---|---|
    \\| await_child | pending | passed, failed_out | wait | - |
    \\
    \\## Code
    \\
    \\```lua await_child.run
    \\return {runs = {tok.pending}}
    \\```
    \\
    \\```lua await_child.done
    \\if res.outcome == "ok" and res.ended[1] and res.ended[1].status == "pass" then
    \\  return {passed = {res.ended[1].run}}
    \\end
    \\return {failed_out = {res.ended[1] and res.ended[1].status or "unknown"}}
    \\```
    \\
;

const NET_WORKER_OP =
    \\# net worker_op
    \\
    \\## Purpose
    \\
    \\Settle an open worker operation once its run row reaches a terminal state.
    \\
    \\## Places
    \\
    \\| place | capacity | note |
    \\|---|---|---|
    \\| task | - | - |
    \\| finished | - | - |
    \\
    \\## Transitions
    \\
    \\| transition | in | out | handler | note |
    \\|---|---|---|---|---|
    \\| do_work | task | finished | worker | - |
    \\
    \\## Code
    \\
    \\```lua do_work.run
    \\return {task = tok.task}
    \\```
    \\
    \\```lua do_work.done
    \\return {finished = {res.status}}
    \\```
    \\
;

const NET_MSG =
    \\# net notify_owner
    \\
    \\## Purpose
    \\
    \\Send a message to the owning session and finish.
    \\
    \\## Places
    \\
    \\| place | capacity | note |
    \\|---|---|---|
    \\| inbox | - | - |
    \\| sent | - | - |
    \\
    \\## Transitions
    \\
    \\| transition | in | out | handler | note |
    \\|---|---|---|---|---|
    \\| tell | inbox | sent | msg | - |
    \\
    \\## Code
    \\
    \\```lua tell.run
    \\return {to = "parent", text = tok.inbox}
    \\```
    \\
    \\```lua tell.done
    \\return {sent = {res.outcome}}
    \\```
    \\
;

fn start_net(
    gpa: Allocator,
    db: store.Db,
    run_id: []const u8,
    source: []const u8,
    tokens: []const engine.StartToken,
    owner: []const u8,
    now_ms: i64,
) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const started = try engine.start(
        gpa,
        arena_state.allocator(),
        db,
        run_id,
        source,
        tokens,
        owner,
        now_ms,
    );
    switch (started) {
        .run => |r| {
            var run = r;
            run.deinit(gpa);
        },
        .refused => return error.NetRefused,
        .failed => return error.NetFailed,
    }
}

fn seed_worker_run(
    gpa: Allocator,
    db: store.Db,
    id: []const u8,
    owner: []const u8,
    state: run_module.State,
    report: run_module.Report,
    now_ms: i64,
) !void {
    var r: run_module.Run = .{
        .id = id,
        .parent = owner,
        .name = "child",
        .state = state,
        .report = report,
        .created_ms = now_ms,
        .started_ms = now_ms,
        .ended_ms = if (state.terminal()) now_ms + 100 else 0,
        .result = if (report == .pass) "ok" else "failed",
    };
    try workers_db.run_put(db, gpa, &r, owner, null);
}

// no reference test: durable Petri net host driver is new in Ymir Zig server
test "net_driver: timer transition fires automatically when deadline elapses" {
    const gpa = testing.allocator;
    var test_db = try TestDb.init();
    defer test_db.deinit();

    var fake: FakeClock = .{ .monotonic = 1_000 * std.time.ns_per_ms, .wall = 10_000 };
    var loop = try Loop.init(gpa, testing.io, fake.clock(), .{});
    defer loop.deinit();

    var recorder = RingRecorder.init(gpa);
    defer recorder.deinit();

    const timer_token = host.token(.net_timer, 0, 0, 0);
    var driver = net_driver.Driver.init(
        gpa,
        testing.io,
        &loop,
        fake.clock(),
        timer_token,
        recorder.sink(),
    );
    defer driver.deinit();

    try start_net(
        gpa,
        test_db.db,
        "nr_timer_1",
        NET_TIMER,
        &.{.{ .place = "start", .token = "1" }},
        "sess_owner",
        fake.wall,
    );

    const projects = [_]net_driver.ProjectDb{.{ .index = 0, .db = test_db.db }};
    const initial = driver.drive_and_rearm(&projects);
    try testing.expectEqual(@as(u32, 0), initial.settled);
    try testing.expectEqual(@as(?i64, 12_000), initial.earliest_deadline_ms);
    try testing.expect(driver.timer_id != null);
    try testing.expectEqual(@as(?i64, 12_000), driver.armed_deadline_ms);

    // Before deadline: loop emits no timer event and net stays running.
    var events: [8]Event = undefined;
    fake.advance_ns(1_000 * std.time.ns_per_ms);
    const early = try loop.wait(&events, 0);
    try testing.expectEqual(@as(usize, 0), early.len);

    // At deadline: loop emits the armed `.net_timer` event without any manual net{drive=...}.
    fake.advance_ns(1_000 * std.time.ns_per_ms);
    const ready = try loop.wait(&events, 0);
    try testing.expectEqual(@as(usize, 1), ready.len);
    try testing.expectEqual(timer_token, ready[0].token);

    const after = driver.on_timer_projects(&projects);
    try testing.expectEqual(@as(u32, 1), after.settled);
    try testing.expectEqual(@as(u32, 1), after.finished);
    try testing.expectEqual(@as(?i64, null), after.earliest_deadline_ms);
    try testing.expectEqual(@as(?Loop.TimerId, null), driver.timer_id);

    var recovered = try engine.recover(gpa, test_db.db, "nr_timer_1");
    defer recovered.deinit(gpa);
    try testing.expectEqual(nets.store.RunState.ended, recovered.state);
    try testing.expectEqual(@as(usize, 0), recovered.ops.items.len);

    // Owning session received completion notice mail and a bell ring.
    const mail = try workers_db.mail_take(test_db.db, gpa, "sess_owner", 8);
    defer {
        for (mail) |*m| m.deinit(gpa);
        gpa.free(mail);
    }
    try testing.expectEqual(@as(usize, 1), mail.len);
    try testing.expectEqual(workers_db.MailKind.notice, mail[0].event_kind);
    try testing.expectEqualStrings("ymir", mail[0].sender);
    try testing.expect(std.mem.indexOf(u8, mail[0].text, "nr_timer_1") != null);
    try testing.expect(recorder.rings.items.len >= 1);
    try testing.expectEqualStrings("sess_owner", recorder.rings.items[0]);
}

// no reference test: durable Petri net host driver is new in Ymir Zig server
test "net_driver: worker-wait transition fires automatically on done and failed" {
    const gpa = testing.allocator;
    var test_db = try TestDb.init();
    defer test_db.deinit();

    var fake: FakeClock = .{ .monotonic = 0, .wall = 20_000 };
    var loop = try Loop.init(gpa, testing.io, fake.clock(), .{});
    defer loop.deinit();

    var recorder = RingRecorder.init(gpa);
    defer recorder.deinit();

    var driver = net_driver.Driver.init(
        gpa,
        testing.io,
        &loop,
        fake.clock(),
        host.token(.net_timer, 0, 0, 0),
        recorder.sink(),
    );
    defer driver.deinit();

    // Case 1: watched worker transitions from running -> done (pass).
    try seed_worker_run(gpa, test_db.db, "yw_child_ok", "sess_w", .running, .none, fake.wall);
    try start_net(
        gpa,
        test_db.db,
        "nr_wait_ok",
        NET_WAIT_WORKER,
        &.{.{ .place = "pending", .token = "\"yw_child_ok\"" }},
        "sess_w",
        fake.wall,
    );

    const projects = [_]net_driver.ProjectDb{.{ .index = 0, .db = test_db.db }};
    const first = driver.drive_and_rearm(&projects);
    try testing.expectEqual(@as(u32, 0), first.settled);
    try testing.expectEqual(@as(?Loop.TimerId, null), driver.timer_id);

    try seed_worker_run(gpa, test_db.db, "yw_child_ok", "sess_w", .done, .pass, fake.wall);
    const second = driver.drive_and_rearm(&projects);
    try testing.expectEqual(@as(u32, 1), second.settled);
    try testing.expectEqual(@as(u32, 1), second.finished);

    var ok_run = try engine.recover(gpa, test_db.db, "nr_wait_ok");
    defer ok_run.deinit(gpa);
    try testing.expectEqual(nets.store.RunState.ended, ok_run.state);
    try testing.expectEqual(@as(usize, 1), ok_run.tokens.items.len);
    try testing.expectEqualStrings(
        "passed",
        ok_run.net.places[@backingInt(ok_run.tokens.items[0].place)].name,
    );

    // Case 2: watched worker transitions from running -> failed.
    try seed_worker_run(gpa, test_db.db, "yw_child_fail", "sess_w", .running, .none, fake.wall);
    try start_net(
        gpa,
        test_db.db,
        "nr_wait_fail",
        NET_WAIT_WORKER,
        &.{.{ .place = "pending", .token = "\"yw_child_fail\"" }},
        "sess_w",
        fake.wall,
    );
    _ = driver.drive_and_rearm(&projects);

    try seed_worker_run(gpa, test_db.db, "yw_child_fail", "sess_w", .failed, .none, fake.wall);
    const third = driver.drive_and_rearm(&projects);
    try testing.expectEqual(@as(u32, 1), third.settled);
    try testing.expectEqual(@as(u32, 1), third.finished);

    var fail_run = try engine.recover(gpa, test_db.db, "nr_wait_fail");
    defer fail_run.deinit(gpa);
    try testing.expectEqual(nets.store.RunState.ended, fail_run.state);
    try testing.expectEqual(@as(usize, 1), fail_run.tokens.items.len);
    try testing.expectEqualStrings(
        "failed_out",
        fail_run.net.places[@backingInt(fail_run.tokens.items[0].place)].name,
    );
}

// no reference test: durable Petri net host driver is new in Ymir Zig server
test "net_driver: worker op and msg op settle automatically and wake owner" {
    const gpa = testing.allocator;
    var test_db = try TestDb.init();
    defer test_db.deinit();

    var fake: FakeClock = .{ .monotonic = 0, .wall = 30_000 };
    var loop = try Loop.init(gpa, testing.io, fake.clock(), .{});
    defer loop.deinit();

    var recorder = RingRecorder.init(gpa);
    defer recorder.deinit();

    var driver = net_driver.Driver.init(
        gpa,
        testing.io,
        &loop,
        fake.clock(),
        host.token(.net_timer, 0, 0, 0),
        recorder.sink(),
    );
    defer driver.deinit();

    const projects = [_]net_driver.ProjectDb{.{ .index = 0, .db = test_db.db }};

    // Worker op settles when its deterministic request run id finishes.
    try start_net(
        gpa,
        test_db.db,
        "nr_wop",
        NET_WORKER_OP,
        &.{.{ .place = "task", .token = "\"build\"" }},
        "sess_m",
        fake.wall,
    );
    _ = driver.drive_and_rearm(&projects);

    var id_buf: [19]u8 = undefined;
    const expected_run_id = run_module.request_run_id(&id_buf, "sess_m", "nr_wop.1");
    try seed_worker_run(gpa, test_db.db, expected_run_id, "sess_m", .done, .pass, fake.wall);

    const w_stats = driver.drive_and_rearm(&projects);
    try testing.expectEqual(@as(u32, 1), w_stats.settled);
    try testing.expectEqual(@as(u32, 1), w_stats.finished);

    var w_run = try engine.recover(gpa, test_db.db, "nr_wop");
    defer w_run.deinit(gpa);
    try testing.expectEqual(nets.store.RunState.ended, w_run.state);

    // Msg op delivers mail to owner and rings the bell.
    try start_net(
        gpa,
        test_db.db,
        "nr_msg",
        NET_MSG,
        &.{.{ .place = "inbox", .token = "\"hello from net\"" }},
        "sess_m",
        fake.wall,
    );
    const m_stats = driver.drive_and_rearm(&projects);
    try testing.expectEqual(@as(u32, 1), m_stats.settled);
    try testing.expectEqual(@as(u32, 1), m_stats.finished);

    const mail = try workers_db.mail_take(test_db.db, gpa, "sess_m", 16);
    defer {
        for (mail) |*m| m.deinit(gpa);
        gpa.free(mail);
    }
    var saw_msg = false;
    for (mail) |m| {
        if (std.mem.eql(u8, m.text, "hello from net")) saw_msg = true;
    }
    try testing.expect(saw_msg);
    try testing.expect(recorder.rings.items.len >= 2);
}

// no reference test: durable Petri net host driver is new in Ymir Zig server
test "net_driver: idempotent under repeated wakes, single-flight guard, and clean shutdown" {
    const gpa = testing.allocator;
    var test_db = try TestDb.init();
    defer test_db.deinit();

    var fake: FakeClock = .{ .monotonic = 0, .wall = 40_000 };
    var loop = try Loop.init(gpa, testing.io, fake.clock(), .{});
    defer loop.deinit();

    var driver = net_driver.Driver.init(
        gpa,
        testing.io,
        &loop,
        fake.clock(),
        host.token(.net_timer, 0, 0, 0),
        null,
    );
    defer driver.deinit();

    try start_net(
        gpa,
        test_db.db,
        "nr_guard",
        NET_TIMER,
        &.{.{ .place = "start", .token = "1" }},
        "sess_g",
        fake.wall,
    );

    const projects = [_]net_driver.ProjectDb{.{ .index = 0, .db = test_db.db }};
    _ = driver.drive_and_rearm(&projects);
    const first_timer = driver.timer_id;
    try testing.expect(first_timer != null);

    var r1 = try engine.recover(gpa, test_db.db, "nr_guard");
    const seq_before = r1.seq;
    r1.deinit(gpa);

    // Repeated wake before deadline is idempotent and keeps the same armed timer.
    const repeat = driver.drive_and_rearm(&projects);
    try testing.expectEqual(@as(u32, 0), repeat.settled);
    try testing.expectEqual(first_timer, driver.timer_id);

    var r2 = try engine.recover(gpa, test_db.db, "nr_guard");
    try testing.expectEqual(seq_before, r2.seq);
    r2.deinit(gpa);

    // Single-flight guard blocks re-entrant drive for the same run ID even past deadline.
    fake.advance_ns(5_000 * std.time.ns_per_ms);
    const guard_key = try gpa.dupe(u8, "nr_guard");
    try driver.in_flight.put(gpa, guard_key, {});
    const guarded = driver.drive_run(test_db.db, 0, "nr_guard");
    try testing.expectEqual(@as(u32, 0), guarded.settled);
    if (driver.in_flight.fetchRemove("nr_guard")) |kv| gpa.free(kv.key);

    // Clean shutdown cancels pending timer; advancing clock emits zero events.
    driver.stop();
    try testing.expectEqual(@as(?Loop.TimerId, null), driver.timer_id);
    try testing.expectEqual(@as(?i64, null), driver.armed_deadline_ms);

    var events: [8]Event = undefined;
    fake.advance_ns(10_000 * std.time.ns_per_ms);
    const after_stop = try loop.wait(&events, 0);
    try testing.expectEqual(@as(usize, 0), after_stop.len);
}

// no reference test: rg -n "NetDriver|net_driver" server/src (new host driver, no reference route)
test "net_driver: notifies updated sink when a timer advances a net run" {
    const gpa = testing.allocator;
    const protocol = @import("../wire/protocol.zig");
    var test_db = try TestDb.init();
    defer test_db.deinit();

    const UpdatedRecorder = struct {
        count: u32 = 0,
        last_project: u32 = 0,
        last_state: protocol.XNetRunState = .running,
        last_kind: protocol.XNetEventKind = .started,
        last_seq: i64 = 0,
        last_run: [64]u8 = undefined,
        last_run_len: usize = 0,

        fn record(
            context: *anyopaque,
            project_index: u32,
            data: *const protocol.XNetUpdatedData,
        ) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.count += 1;
            self.last_project = project_index;
            self.last_state = data.state;
            self.last_kind = data.kind;
            self.last_seq = data.net_seq;
            const n = @min(data.run.len, self.last_run.len);
            @memcpy(self.last_run[0..n], data.run[0..n]);
            self.last_run_len = n;
        }
    };

    var fake: FakeClock = .{ .monotonic = 1_000 * std.time.ns_per_ms, .wall = 10_000 };
    var loop = try Loop.init(gpa, testing.io, fake.clock(), .{});
    defer loop.deinit();

    var updates: UpdatedRecorder = .{};
    var driver = net_driver.Driver.init(
        gpa,
        testing.io,
        &loop,
        fake.clock(),
        host.token(.net_timer, 0, 0, 0),
        null,
    );
    driver.updated = .{ .context = &updates, .updated_fn = UpdatedRecorder.record };
    defer driver.deinit();

    try start_net(
        gpa,
        test_db.db,
        "nr_live_1",
        NET_TIMER,
        &.{.{ .place = "start", .token = "1" }},
        "sess_owner",
        fake.wall,
    );

    const projects = [_]net_driver.ProjectDb{.{ .index = 2, .db = test_db.db }};
    // Initial drive fires the timer transition (opening the timer op) -> emits fired update.
    _ = driver.drive_and_rearm(&projects);
    try testing.expectEqual(@as(u32, 1), updates.count);
    try testing.expectEqual(protocol.XNetRunState.running, updates.last_state);
    try testing.expectEqual(protocol.XNetEventKind.fired, updates.last_kind);

    // Repeated wake before deadline makes no progress -> emits no duplicate update.
    _ = driver.drive_and_rearm(&projects);
    try testing.expectEqual(@as(u32, 1), updates.count);

    // At deadline: timer settles and net ends -> updated sink is notified with ended state.
    fake.advance_ns(2_000 * std.time.ns_per_ms);
    _ = driver.on_timer_projects(&projects);
    try testing.expectEqual(@as(u32, 2), updates.count);
    try testing.expectEqual(@as(u32, 2), updates.last_project);
    try testing.expectEqualStrings("nr_live_1", updates.last_run[0..updates.last_run_len]);
    try testing.expectEqual(protocol.XNetRunState.ended, updates.last_state);
    try testing.expectEqual(protocol.XNetEventKind.ended, updates.last_kind);
    try testing.expect(updates.last_seq > 2);
}

const NET_BASH =
    \\# net bash-bg
    \\
    \\## Purpose
    \\
    \\Run a shell command through the owning runner.
    \\
    \\## Places
    \\
    \\| place | capacity | note |
    \\|---|---|---|
    \\| job | 1 | command |
    \\| done | - | finished |
    \\
    \\## Transitions
    \\
    \\| transition | in | out | handler | note |
    \\|---|---|---|---|---|
    \\| run_cmd | job | done | bash | execute |
    \\
    \\## Code
    \\
    \\```lua run_cmd.run
    \\return {cmd = tok.job.cmd, timeout = 30}
    \\```
    \\
    \\```lua run_cmd.done
    \\return {done = {{exit = res.exit}}}
    \\```
    \\
;

// no reference test: rg -n "NetDriver|net_driver" server/src (new host driver, no reference route)
test "net_driver: dispatches runner-scoped bash op once per seq to drive_runner sink" {
    const gpa = testing.allocator;
    var test_db = try TestDb.init();
    defer test_db.deinit();

    const DriveRecorder = struct {
        count: u32 = 0,
        last_project: u32 = 0,
        last_owner: [64]u8 = undefined,
        last_owner_len: usize = 0,
        last_run: [64]u8 = undefined,
        last_run_len: usize = 0,

        fn record(
            context: *anyopaque,
            project_index: u32,
            owner: []const u8,
            run_id: []const u8,
        ) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.count += 1;
            self.last_project = project_index;
            const on = @min(owner.len, self.last_owner.len);
            @memcpy(self.last_owner[0..on], owner[0..on]);
            self.last_owner_len = on;
            const rn = @min(run_id.len, self.last_run.len);
            @memcpy(self.last_run[0..rn], run_id[0..rn]);
            self.last_run_len = rn;
            return true;
        }
    };

    var fake: FakeClock = .{ .monotonic = 1_000 * std.time.ns_per_ms, .wall = 10_000 };
    var loop = try Loop.init(gpa, testing.io, fake.clock(), .{});
    defer loop.deinit();

    var drives: DriveRecorder = .{};
    var driver = net_driver.Driver.init(
        gpa,
        testing.io,
        &loop,
        fake.clock(),
        host.token(.net_timer, 0, 0, 0),
        null,
    );
    driver.drive_runner = .{ .context = &drives, .drive_fn = DriveRecorder.record };
    defer driver.deinit();

    try start_net(
        gpa,
        test_db.db,
        "nr_bash_1",
        NET_BASH,
        &.{.{ .place = "job", .token = "{cmd = \"echo hi\"}" }},
        "sup:s_owner",
        fake.wall,
    );

    const projects = [_]net_driver.ProjectDb{.{ .index = 1, .db = test_db.db }};
    _ = driver.drive_and_rearm(&projects);
    try testing.expectEqual(@as(u32, 1), drives.count);
    try testing.expectEqual(@as(u32, 1), drives.last_project);
    try testing.expectEqualStrings("sup:s_owner", drives.last_owner[0..drives.last_owner_len]);
    try testing.expectEqualStrings("nr_bash_1", drives.last_run[0..drives.last_run_len]);

    // Repeated wake at the same seq does not spam duplicate dispatches.
    _ = driver.drive_and_rearm(&projects);
    try testing.expectEqual(@as(u32, 1), drives.count);
}

// no reference test: git grep -n -i 'petri' a0301b53d -- src (0 hits: no nets in the reference)
// spec: docs/workers.md:607 (worker ops run on the runner loop),
// docs/workers.md:582 (the run owns it)
// spec: docs/orchestration/examples/review-fan-out-fan-in.md:24
// (a worker transition after a lua one)
test "net_driver: dispatches an unstarted worker op to its runner, not a running one" {
    const gpa = testing.allocator;
    var test_db = try TestDb.init();
    defer test_db.deinit();

    const DriveCounter = struct {
        count: u32 = 0,

        fn record(context: *anyopaque, _: u32, _: []const u8, _: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.count += 1;
            return true;
        }
    };

    var fake: FakeClock = .{ .monotonic = 1_000 * std.time.ns_per_ms, .wall = 10_000 };
    var loop = try Loop.init(gpa, testing.io, fake.clock(), .{});
    defer loop.deinit();

    var drives: DriveCounter = .{};
    var driver = net_driver.Driver.init(
        gpa,
        testing.io,
        &loop,
        fake.clock(),
        host.token(.net_timer, 0, 0, 0),
        null,
    );
    driver.drive_runner = .{ .context = &drives, .drive_fn = DriveCounter.record };
    defer driver.deinit();
    const projects = [_]net_driver.ProjectDb{.{ .index = 0, .db = test_db.db }};

    // A worker run that already runs needs no runner drive: the host settles its end.
    try start_net(
        gpa,
        test_db.db,
        "nr_wrun",
        NET_WORKER_OP,
        &.{.{ .place = "task", .token = "\"build\"" }},
        "sup:s_owner",
        fake.wall,
    );
    var id_buf: [19]u8 = undefined;
    const running_id = run_module.request_run_id(&id_buf, "sup:s_owner", "nr_wrun.1");
    try seed_worker_run(gpa, test_db.db, running_id, "sup:s_owner", .running, .none, fake.wall);
    _ = driver.drive_and_rearm(&projects);
    try testing.expectEqual(@as(u32, 0), drives.count);

    // An open worker op with no run yet goes to the owner's runner, which starts the worker.
    try start_net(
        gpa,
        test_db.db,
        "nr_wnew",
        NET_WORKER_OP,
        &.{.{ .place = "task", .token = "\"build\"" }},
        "sup:s_owner",
        fake.wall,
    );
    _ = driver.drive_and_rearm(&projects);
    try testing.expectEqual(@as(u32, 1), drives.count);
}
const NET_WAIT_TWO =
    \\# net wait_two
    \\
    \\## Purpose
    \\
    \\Wait for a fast worker run and a slow one.
    \\
    \\## Places
    \\
    \\| place | capacity | note |
    \\|---|---|---|
    \\| pending | - | - |
    \\| ended | - | - |
    \\
    \\## Transitions
    \\
    \\| transition | in | out | handler | note |
    \\|---|---|---|---|---|
    \\| await_both | pending | ended | wait | - |
    \\
    \\## Code
    \\
    \\```lua await_both.run
    \\return {runs = {tok.pending, "yw_slow"}}
    \\```
    \\
    \\```lua await_both.done
    \\return {ended = {res.outcome}}
    \\```
    \\
;

/// A run that ended at `now_ms` with its end notice delivered to `owner`.
fn seed_told_run(
    gpa: Allocator,
    db: store.Db,
    id: []const u8,
    owner: []const u8,
    now_ms: i64,
) !void {
    const run: run_module.Run = .{
        .id = id,
        .parent = owner,
        .state = .done,
        .report = .pass,
        .created_ms = now_ms,
        .ended_ms = now_ms,
        .result = "ok",
        .told = true,
    };
    try workers_db.run_put(db, gpa, &run, owner, null);
    const mail_id = try workers_db.mail_send(db, .{
        .event_kind = .child_end,
        .child_end = .{ .run = id, .status = .pass, .exit = 0 },
        .sender = workers_db.SENDER_YMIR,
        .recipient = owner,
        .text = "notice of the end",
    }, now_ms);
    var statement = try db.prepare("UPDATE mail SET read = 1, delivered = ?2 WHERE id = ?1");
    defer statement.finalize();
    try statement.bind_int(1, mail_id);
    try statement.bind_int(2, now_ms + 1);
    _ = try statement.step();
}

fn run_rows(db: store.Db, id: []const u8) !i64 {
    var statement = try db.prepare("SELECT count(*) FROM run WHERE id = ?1");
    defer statement.finalize();
    try statement.bind_text(1, id);
    if (!try statement.step()) return error.BadRow;
    return statement.column_int(0);
}

// no reference test: worker lifetime is new (user decision 2026-12-04, lesson 194)
test "net_driver: a purge keeps the worker runs that an open net operation names" {
    const gpa = testing.allocator;
    var test_db = try TestDb.init();
    defer test_db.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const DriveCounter = struct {
        count: u32 = 0,

        fn record(context: *anyopaque, _: u32, _: []const u8, _: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.count += 1;
            return true;
        }
    };

    var fake: FakeClock = .{ .monotonic = 1_000 * std.time.ns_per_ms, .wall = 10_000 };
    var loop = try Loop.init(gpa, testing.io, fake.clock(), .{});
    defer loop.deinit();
    var drives: DriveCounter = .{};
    var driver = net_driver.Driver.init(
        gpa,
        testing.io,
        &loop,
        fake.clock(),
        host.token(.net_timer, 0, 0, 0),
        null,
    );
    driver.drive_runner = .{ .context = &drives, .drive_fn = DriveCounter.record };
    defer driver.deinit();
    const projects = [_]net_driver.ProjectDb{.{ .index = 0, .db = test_db.db }};
    var actor: Actor = .init(gpa, .{});
    defer actor.deinit();
    const owner = "sup:s_owner";
    const purge_options: lifetime.Options = .{
        .scope = .live,
        .dry = false,
        .now_ms = fake.wall + 2 * lifetime.GRACE_MS,
    };

    // A wait on two runs: the fast one ended and its notice was delivered; the slow one runs.
    try seed_told_run(gpa, test_db.db, "yw_fast", owner, fake.wall);
    try seed_worker_run(gpa, test_db.db, "yw_slow", owner, .running, .none, fake.wall);
    const pending = [_]engine.StartToken{.{ .place = "pending", .token = "\"yw_fast\"" }};
    try start_net(gpa, test_db.db, "nr_two", NET_WAIT_TWO, &pending, owner, fake.wall);
    // A worker operation: the runner starts its run, which ends before the next drive.
    const task = [_]engine.StartToken{.{ .place = "task", .token = "\"build\"" }};
    try start_net(gpa, test_db.db, "nr_op", NET_WORKER_OP, &task, owner, fake.wall);
    const first = driver.drive_and_rearm(&projects);
    try testing.expectEqual(0, first.settled);
    try testing.expectEqual(1, drives.count);
    var id_buf: [19]u8 = undefined;
    const started = run_module.request_run_id(&id_buf, owner, "nr_op.1");
    try seed_told_run(gpa, test_db.db, started, owner, fake.wall);

    // Both operations are open: their runs stay.
    const held = try lifetime.purge(test_db.db, arena, &actor, purge_options);
    try testing.expectEqual(0, held.whole);
    try testing.expectEqual(1, try run_rows(test_db.db, "yw_fast"));
    try testing.expectEqual(1, try run_rows(test_db.db, started));

    // The slow run ends: the wait settles with both, and the worker operation settles with
    // its run. No operation goes to the runner a second time.
    try seed_worker_run(gpa, test_db.db, "yw_slow", owner, .done, .pass, fake.wall);
    const second = driver.drive_and_rearm(&projects);
    try testing.expectEqual(2, second.settled);
    try testing.expectEqual(2, second.finished);
    try testing.expectEqual(1, drives.count);

    // The nets ended: the runs go.
    const freed = try lifetime.purge(test_db.db, arena, &actor, purge_options);
    try testing.expectEqual(2, freed.whole);
    try testing.expectEqual(0, try run_rows(test_db.db, "yw_fast"));
    try testing.expectEqual(0, try run_rows(test_db.db, started));
}

const NET_ASK_USER =
    \\# net ask-bg
    \\
    \\## Purpose
    \\
    \\Background net ask_user refusal.
    \\
    \\## Places
    \\
    \\| place | capacity | note |
    \\|---|---|---|
    \\| prompt | 1 | question |
    \\| done | - | answer |
    \\
    \\## Transitions
    \\
    \\| transition | in | out | handler | note |
    \\|---|---|---|---|---|
    \\| ask | prompt | done | ask_user | ask owner |
    \\
    \\## Code
    \\
    \\```lua ask.run
    \\return {question = tok.prompt.q}
    \\```
    \\
    \\```lua ask.done
    \\return {done = {{outcome = res.outcome, tail = res.tail or ""}}}
    \\```
    \\
;

test "net_driver: background net ask_user without interactive owner refuses at once" {
    const ask_card = @import("../runner/ask_card.zig");
    const gpa = testing.allocator;
    var test_db = try TestDb.init();
    defer test_db.deinit();

    var fake: FakeClock = .{ .monotonic = 0, .wall = 50_000 };
    var loop = try Loop.init(gpa, testing.io, fake.clock(), .{});
    defer loop.deinit();

    var driver = net_driver.Driver.init(
        gpa,
        testing.io,
        &loop,
        fake.clock(),
        host.token(.net_timer, 0, 0, 0),
        null,
    );
    defer driver.deinit();

    const start_tok = [_]engine.StartToken{
        .{ .place = "prompt", .token = "{q = \"Ship?\"}" },
    };
    try start_net(gpa, test_db.db, "nr_ask_bg", NET_ASK_USER, &start_tok, "yw_bg", fake.wall);

    // While an interactive session owns the run, ask_user stays open for its turn.
    try start_net(
        gpa,
        test_db.db,
        "nr_ask_live",
        NET_ASK_USER,
        &start_tok,
        "sup:sess_live",
        fake.wall,
    );
    const live_sessions = [_][]const u8{"sess_live"};
    const with_owner = [_]net_driver.ProjectDb{.{
        .index = 0,
        .db = test_db.db,
        .interactive_sessions = &live_sessions,
    }};
    const stats = driver.drive_and_rearm(&with_owner);
    // Background worker-owned run refused at once; live-owned run stays open.
    try testing.expectEqual(@as(u32, 1), stats.settled);
    try testing.expectEqual(@as(u32, 1), stats.open_runs);

    var bg_run = try engine.recover(gpa, test_db.db, "nr_ask_bg");
    defer bg_run.deinit(gpa);
    try testing.expectEqual(engine.RunState.ended, bg_run.state);
    try testing.expectEqual(@as(usize, 1), bg_run.tokens.items.len);
    const bg_tok = bg_run.tokens.items[0].text;
    try testing.expect(std.mem.find(u8, bg_tok, "outcome = \"refused\"") != null);
    try testing.expect(std.mem.find(u8, bg_tok, ask_card.NO_CARD) != null);

    // Once the interactive turn closes, the live-owned run refuses at once too.
    const no_owner = [_]net_driver.ProjectDb{.{ .index = 0, .db = test_db.db }};
    const after_turn = driver.drive_and_rearm(&no_owner);
    try testing.expectEqual(@as(u32, 1), after_turn.settled);
    try testing.expectEqual(@as(u32, 0), after_turn.open_runs);

    var live_run = try engine.recover(gpa, test_db.db, "nr_ask_live");
    defer live_run.deinit(gpa);
    try testing.expectEqual(engine.RunState.ended, live_run.state);
    const live_tok = live_run.tokens.items[0].text;
    try testing.expect(std.mem.find(u8, live_tok, "outcome = \"refused\"") != null);
    try testing.expect(std.mem.find(u8, live_tok, ask_card.NO_CARD) != null);
}

test "net_driver: cross-handle claim on one project db file allows only one driver" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [256]u8 = undefined;
    const path = try std.mem.printSentinel(
        &path_buf,
        ".zig-cache/tmp/{s}/project.db",
        .{&tmp.sub_path},
        0,
    );
    var ref1: store.Refusal = .{};
    var db1 = try store.open(.project, path, .read_write, &ref1);
    defer db1.close();
    var ref2: store.Refusal = .{};
    var db2 = try store.open(.project, path, .read_write, &ref2);
    defer db2.close();

    var fake: FakeClock = .{ .monotonic = 0, .wall = 60_000 };
    var loop = try Loop.init(gpa, testing.io, fake.clock(), .{});
    defer loop.deinit();
    var driver = net_driver.Driver.init(
        gpa,
        testing.io,
        &loop,
        fake.clock(),
        host.token(.net_timer, 0, 0, 0),
        null,
    );
    defer driver.deinit();

    try start_net(
        gpa,
        db1,
        "nr_cross",
        NET_TIMER,
        &.{.{ .place = "start", .token = "1" }},
        "sess_c",
        fake.wall,
    );
    const projects = [_]net_driver.ProjectDb{.{ .index = 0, .db = db2 }};
    _ = driver.drive_and_rearm(&projects);
    fake.advance_ns(5_000 * std.time.ns_per_ms);

    // Handle 1 holds the run claim: handle 2 must not drive or settle the due timer.
    const held = (try nets.store.claim_run(db1, "nr_cross", fake.wall)) orelse
        return error.TestUnexpectedResult;
    const blocked = driver.drive_run(db2, 0, "nr_cross");
    try testing.expectEqual(@as(u32, 0), blocked.settled);

    // Once handle 1 releases the claim, handle 2 acquires it and settles the due timer.
    held.release();
    const settled = driver.drive_run(db2, 0, "nr_cross");
    try testing.expectEqual(@as(u32, 1), settled.settled);
    try testing.expect(settled.finished);
}
