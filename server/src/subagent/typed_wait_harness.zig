//! Suspend and resume an admitted long harness wait (`wait_for`, `bash` job, or another
//! long harness wait) when high-priority mail interrupts the subagent, without replaying the
//! admitted command.
//!
//! Uses the approved typed wait result fields (`woke`, `matched`, `status`, `events`,
//! `remaining_ms`) recorded in
//! `docs/lessons/decisions/typed-wait-result-fields-are-an-approved-difference.md`.
//!
//! Integration hookup for `server/src/codemode/codemode.zig` (2 lines, once disjoint):
//!   1. Before polling an admitted `wait_for` or `bash` job, check
//!      `typed_wait_harness.poll_interrupt(db, arena, run_id, &admitted, now_ms, &fp)`.
//!   2. On `.suspended`, return `step.suspended.result` and persist `step.suspended.saved_json`;
//!      on resume, call `typed_wait_harness.resume_admitted(arena, saved_json, now_ms, done)`.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const Allocator = std.mem.Allocator;
const db_module = @import("db.zig");
const typed_wait = @import("typed_wait.zig");
const run_module = @import("run.zig");

/// Closed set of admitted harness waits that suspend and resume without replay.
pub const Kind = enum {
    wait_for,
    bash_job,
    harness_wait,
};

/// Closed lifecycle states of an admitted harness wait.
pub const State = enum {
    active,
    suspended,
    completed,
    expired,
};

/// Persisted state of an admitted harness wait. Holding `handle_id` lets resume reattach to
/// the already-running job or wait handle without replaying the original side-effecting call.
pub const AdmittedWait = struct {
    kind: Kind,
    handle_id: []const u8,
    deadline_ms: i64,
    admitted_ms: i64,
    targets: []const []const u8 = &.{},
    handled_id: i64 = 0,
    delivery_call_id: i64 = 0,
    suspended_at_ms: ?i64 = null,
    resume_count: u32 = 0,
    state: State = .active,

    pub fn remaining_ms(wait: AdmittedWait, now_ms: i64) i64 {
        return @max(0, wait.deadline_ms -| now_ms);
    }

    pub fn encode(wait: AdmittedWait, arena: Allocator) Allocator.Error![]const u8 {
        assert(wait.handle_id.len > 0);
        return std.json.Stringify.valueAlloc(arena, wait, .{});
    }

    pub fn decode(arena: Allocator, encoded: []const u8) error{ InvalidSavedWait, OutOfMemory }!AdmittedWait {
        const parsed = std.json.parseFromSliceLeaky(AdmittedWait, arena, encoded, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidSavedWait,
        };
        if (parsed.handle_id.len == 0) return error.InvalidSavedWait;
        return parsed;
    }
};

/// Outcome of polling or resuming an admitted harness wait.
pub const Step = union(enum) {
    /// No interrupting mail and deadline has not expired; continue polling the admitted handle.
    still_waiting,
    /// High-priority mail interrupted the wait; handle stays live (no cancel, no replay).
    suspended: struct {
        result: typed_wait.Result,
        saved_json: []const u8,
        wake_text: []const u8,
    },
    /// Resumed after handling interrupting mail; reattach to `handle_id` with `remaining_ms`.
    resumed: struct {
        kind: Kind,
        handle_id: []const u8,
        remaining_ms: i64,
        resume_count: u32,
        replay: bool,
    },
    /// The admitted handle finished while suspended; return its result without replay.
    completed: struct {
        kind: Kind,
        handle_id: []const u8,
        result: typed_wait.Result,
        replay: bool,
    },
    /// The original deadline elapsed with no waking mail.
    expired: struct {
        kind: Kind,
        handle_id: []const u8,
        result: typed_wait.Result,
        wake_text: []const u8,
    },
};

/// Checks the subagent's inbox while an admitted harness wait is active.
/// Plain non-urgent messages from unrelated senders do not interrupt the wait.
/// High-priority mail (`urgent`, `call`, or matching `child_end`) suspends the wait cleanly
/// without cancelling or replaying the admitted handle, returning the approved typed result.
pub fn poll_interrupt(
    db: db_module.Db,
    arena: Allocator,
    recipient: []const u8,
    wait: *AdmittedWait,
    now_ms: i64,
    fingerprint: *?db_module.MailFingerprint,
) db_module.Error!Step {
    assert(wait.handle_id.len > 0);
    const left = wait.remaining_ms(now_ms);
    const targets_json = try std.json.Stringify.valueAlloc(arena, typed_wait.Targets{
        .targets = wait.targets,
        .handled_id = wait.handled_id,
        .delivery_call_id = wait.delivery_call_id,
    }, .{});
    const wake = try db_module.wait_interrupt(db, arena, .{
        .recipient = recipient,
        .targets_json = targets_json,
        .expired = left == 0,
        .saved = wait.state == .suspended,
    }, fingerprint);
    if (wake) |ready| {
        wait.state = .suspended;
        wait.suspended_at_ms = now_ms;
        wait.handled_id = ready.row.id;
        wait.delivery_call_id = if (ready.row.kind() == .call) ready.row.id else 0;
        const events = try arena.dupe(typed_wait.Event, &.{typed_wait.Event.from_row(&ready.row)});
        const result = typed_wait.Result.init(events, ready.matched, left);
        return .{ .suspended = .{
            .result = result,
            .saved_json = try wait.encode(arena),
            .wake_text = try result.wake_text(arena),
        } };
    }
    if (left == 0) {
        wait.state = .expired;
        const result = typed_wait.Result.init(&.{}, false, 0);
        return .{ .expired = .{
            .kind = wait.kind,
            .handle_id = wait.handle_id,
            .result = result,
            .wake_text = try result.wake_text(arena),
        } };
    }
    return .still_waiting;
}

/// Resumes a previously suspended admitted harness wait after the subagent handles the
/// interrupting mail. Never replays the original command (`replay == false`).
pub fn resume_admitted(
    arena: Allocator,
    saved_json: []const u8,
    now_ms: i64,
    handle_done: bool,
) error{ InvalidSavedWait, OutOfMemory }!Step {
    var wait = try AdmittedWait.decode(arena, saved_json);
    const left = wait.remaining_ms(now_ms);
    if (handle_done) {
        wait.state = .completed;
        const result = typed_wait.Result.init(&.{}, false, left);
        return .{ .completed = .{
            .kind = wait.kind,
            .handle_id = wait.handle_id,
            .result = result,
            .replay = false,
        } };
    }
    if (left == 0) {
        wait.state = .expired;
        const result = typed_wait.Result.init(&.{}, false, 0);
        return .{ .expired = .{
            .kind = wait.kind,
            .handle_id = wait.handle_id,
            .result = result,
            .wake_text = try result.wake_text(arena),
        } };
    }
    wait.state = .active;
    wait.suspended_at_ms = null;
    wait.resume_count += 1;
    return .{ .resumed = .{
        .kind = wait.kind,
        .handle_id = wait.handle_id,
        .remaining_ms = left,
        .resume_count = wait.resume_count,
        .replay = false,
    } };
}

// no reference test: ledger_harness.tsv:437 ("No reference for mail interrupting a harness call");
// approved typed wait fields in docs/lessons/decisions/typed-wait-result-fields-are-an-approved-difference.md.
test "typed_wait_harness: urgent and call mail suspend admitted wait_for/bash without replay, resume keeps handle and deadline" {
    const store = @import("../store/store.zig");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var path_buf: [256]u8 = undefined;
    var refusal: store.Refusal = .{};
    var db = try store.open(.project, try std.mem.printSentinel(
        &path_buf,
        ".zig-cache/tmp/{s}/project.db",
        .{&tmp.sub_path},
        0,
    ), .read_write, &refusal);
    defer db.close();

    const subagent_id = "yw_harness_wait";
    try db_module.run_put(
        db,
        arena,
        &.{ .id = subagent_id, .task = "long wait" },
        subagent_id,
        null,
    );

    var wait: AdmittedWait = .{
        .kind = .wait_for,
        .handle_id = "job_42",
        .admitted_ms = 1_000,
        .deadline_ms = 11_000,
    };
    var fp: ?db_module.MailFingerprint = null;

    // 1. Plain non-urgent mail does not interrupt an admitted harness wait.
    _ = try db_module.mail_send(db, .{
        .event_kind = .message,
        .recipient = subagent_id,
        .sender = "yw_other",
        .text = "routine status note",
        .urgent = false,
    }, 1_500);
    const plain = try poll_interrupt(db, arena, subagent_id, &wait, 2_000, &fp);
    try testing.expect(plain == .still_waiting);
    try testing.expectEqual(State.active, wait.state);

    // 2. Urgent mail suspends the wait without cancelling or replaying job_42.
    const urgent_id = try db_module.mail_send(db, .{
        .event_kind = .urgent,
        .priority = .interrupt,
        .recipient = subagent_id,
        .sender = "sup:s1",
        .text = "change direction",
        .urgent = true,
    }, 3_000);
    const suspended = try poll_interrupt(db, arena, subagent_id, &wait, 3_500, &fp);
    try testing.expect(suspended == .suspended);
    const s = suspended.suspended;
    try testing.expect(s.result.woke);
    try testing.expect(!s.result.matched);
    try testing.expectEqual(@as(?db_module.EndStatus, null), s.result.status);
    try testing.expectEqual(@as(usize, 1), s.result.events.len);
    try testing.expectEqual(db_module.MailKind.urgent, s.result.events[0].kind);
    try testing.expectEqual(@as(i64, 7_500), s.result.remaining_ms);
    // Verify the exact approved A3 JSON fields appear in the wake text.
    for ([_][]const u8{
        "\"woke\":true",
        "\"matched\":false",
        "\"status\":null",
        "\"events\":[",
        "\"remaining_ms\":7500",
    }) |field| {
        try testing.expect(std.mem.find(u8, s.wake_text, field) != null);
    }

    // 3. Resume reattaches to the same admitted handle with remaining deadline and replay=false.
    const resumed = try resume_admitted(arena, s.saved_json, 5_000, false);
    try testing.expect(resumed == .resumed);
    try testing.expectEqual(Kind.wait_for, resumed.resumed.kind);
    try testing.expectEqualStrings("job_42", resumed.resumed.handle_id);
    try testing.expectEqual(@as(i64, 6_000), resumed.resumed.remaining_ms);
    try testing.expectEqual(@as(u32, 1), resumed.resumed.resume_count);
    try testing.expect(!resumed.resumed.replay);

    // Mark the handled urgent mail read before testing the next interrupting call.
    try db_module.mail_mark(db, urgent_id);

    // 4. If the admitted bash_job finished while suspended, resume completes without replay.
    var bash_wait: AdmittedWait = .{
        .kind = .bash_job,
        .handle_id = "bash_job_7",
        .admitted_ms = 1_000,
        .deadline_ms = 20_000,
    };
    const call_id = try db_module.mail_send(db, .{
        .event_kind = .call,
        .priority = .interrupt,
        .recipient = subagent_id,
        .sender = "yw_child",
        .text = "blocking question",
        .call = true,
    }, 6_000);
    const bash_susp = try poll_interrupt(db, arena, subagent_id, &bash_wait, 6_500, &fp);
    try testing.expect(bash_susp == .suspended);
    try testing.expectEqual(db_module.MailKind.call, bash_susp.suspended.result.events[0].kind);
    try testing.expectEqual(call_id, bash_wait.delivery_call_id);

    const done = try resume_admitted(arena, bash_susp.suspended.saved_json, 8_000, true);
    try testing.expect(done == .completed);
    try testing.expectEqual(Kind.bash_job, done.completed.kind);
    try testing.expectEqualStrings("bash_job_7", done.completed.handle_id);
    try testing.expectEqual(@as(i64, 12_000), done.completed.result.remaining_ms);
    try testing.expect(!done.completed.replay);

    // 5. If the original deadline elapsed while suspended, resume expires cleanly.
    const expired = try resume_admitted(arena, bash_susp.suspended.saved_json, 25_000, false);
    try testing.expect(expired == .expired);
    try testing.expectEqual(@as(i64, 0), expired.expired.result.remaining_ms);
    try testing.expect(!expired.expired.result.woke);
    try testing.expect(!expired.expired.result.matched);
}

// no reference test: ledger_harness.tsv:437 ("No reference for mail interrupting a harness call");
// approved typed wait fields in docs/lessons/decisions/typed-wait-result-fields-are-an-approved-difference.md.
test "typed_wait_harness: poll expires cleanly at deadline and rejects empty handle" {
    const store = @import("../store/store.zig");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var path_buf: [256]u8 = undefined;
    var refusal: store.Refusal = .{};
    var db = try store.open(.project, try std.mem.printSentinel(
        &path_buf,
        ".zig-cache/tmp/{s}/project.db",
        .{&tmp.sub_path},
        0,
    ), .read_write, &refusal);
    defer db.close();

    var wait: AdmittedWait = .{
        .kind = .harness_wait,
        .handle_id = "wait_9",
        .admitted_ms = 100,
        .deadline_ms = 500,
    };
    var fp: ?db_module.MailFingerprint = null;
    const step = try poll_interrupt(db, arena, "yw_none", &wait, 600, &fp);
    try testing.expect(step == .expired);
    try testing.expectEqual(State.expired, wait.state);
    try testing.expectEqual(@as(i64, 0), step.expired.result.remaining_ms);
    try testing.expectError(
        error.InvalidSavedWait,
        resume_admitted(arena, "{\"kind\":\"wait_for\",\"handle_id\":\"\",\"deadline_ms\":10,\"admitted_ms\":0}", 5, false),
    );
    _ = run_module;
}
