//! Requests to the scheduler from another process (a runner, a client): a request is a call
//! mail row to `HOST`, the answer is a reply row. The bell only wakes the reader; the rows
//! survive a restart of either side. Delivery is not an answer: the caller waits for the
//! reply row, never for the delivered flag.
//!
//! A process with no wire (the app, the command line) writes a `request` table row instead:
//! op `cleanup_resolve`, sender `user`, the run id, body `keep`, `discard` or `retry`, and a
//! reply key. Its answer is a `reply` row under that key: "ok", else why not.

const std = @import("std");
const Allocator = std.mem.Allocator;
const run_module = @import("run.zig");
const db_module = @import("db.zig");
const Bell = @import("bell.zig");
const Scheduler = @import("scheduler.zig");
const cleanup = @import("cleanup.zig");
const risk_review = @import("risk_review.zig");
const git_facts = @import("git_facts.zig");
const red_green = @import("red_green.zig");

const Run = run_module.Run;
const Db = db_module.Db;

/// The recipient of every request row.
pub const HOST = "host";
/// The bell name of the host's worker scheduler, which serves the request rows. The app reads
/// its bell row: a running run whose scheduler has no live bell row shows as stopped.
pub const SCHEDULER_BELL = "scheduler";
/// Requests one serve call takes at most.
pub const SERVE_MAX: u32 = 64;

pub const Kind = enum { start, cancel, @"resume", cleanup, report, model, housekeep };
const housekeeping = @import("housekeeping.zig");
const ThinkingLevel = @import("../agent/thinking.zig").Level;

pub const MODEL_BYTES_MAX = 512;

pub fn valid_model(model: []const u8) bool {
    if (model.len > MODEL_BYTES_MAX) return false;
    const slash = std.mem.findScalar(u8, model, '/') orelse return false;
    if (slash == 0 or slash + 1 == model.len) return false;
    for (model) |byte| if (byte <= ' ' or byte == 127) return false;
    return true;
}

/// The ops of the `request` table that the scheduler serves.
pub const RowOp = enum { cleanup_resolve };

/// A person's decisions on a `cleanup_resolve` row.
const RESOLVE_HOWS = std.StaticStringMap(run_module.CleanupHow).initComptime(.{
    .{ "keep", .keep },
    .{ "discard", .discard },
    .{ "retry", .retry },
});

pub const Request = struct {
    kind: Kind,
    /// start: the run to admit (its id is set).
    run: ?Run = null,
    /// cancel, resume: the run id.
    id: []const u8 = "",
    /// resume: the text; cancel: the reason (empty: "cancelled by" the sender).
    text: []const u8 = "",
    /// cleanup: the decision on run `id`.
    how: ?run_module.CleanupHow = null,
    /// report: the status the sender's done{} gave.
    status: ?run_module.Report = null,
    /// report: the pending risk review (`risk_review.Review` as JSON); empty: none.
    review: []const u8 = "",
    /// report: the git facts of the sender's checkout; null: none were read.
    git: ?git_facts.GitFacts = null,
    red_green: ?red_green.Report = null,
    /// model: the new provider/id and effort; absent fields leave the run's picks alone.
    model: []const u8 = "",
    thinking: ?ThinkingLevel = null,
    housekeep: ?housekeeping.Delete = null,
};

pub const Reply = struct {
    ok: bool,
    id: []const u8 = "",
    @"error": []const u8 = "",
    housekeep: ?HousekeepReply = null,
};

pub const HousekeepReply = struct { text: []const u8, details_json: []const u8 = "" };

/// Null means the host holds the call until the delete job ends.
pub const Housekeeper = struct {
    context: *anyopaque,
    begin: *const fn (*anyopaque, Allocator, db_module.Mail, housekeeping.Delete) Scheduler.Error!?Reply,
};

/// The reply of a reply row's text. A stored row follows the rule of a stored file: an unknown
/// member, from a newer or older build, is ignored. Strings can point into `text`.
pub fn parse_reply(
    arena: std.mem.Allocator,
    text: []const u8,
) std.json.ParseError(std.json.Scanner)!Reply {
    return std.json.parseFromSliceLeaky(Reply, arena, text, .{ .ignore_unknown_fields = true });
}

/// Writes a request row and returns its call id; ring `HOST` after this returns.
pub fn send(
    db: Db,
    gpa: std.mem.Allocator,
    sender: []const u8,
    request: Request,
    now_ms: i64,
) db_module.Error!i64 {
    const text = try std.json.Stringify.valueAlloc(gpa, request, .{});
    defer gpa.free(text);
    return db_module.mail_send(
        db,
        .{ .sender = sender, .recipient = HOST, .text = text, .call = true },
        now_ms,
    );
}

/// Takes the open requests and answers each with a reply row. Returns how many it served.
pub fn serve(scheduler: *Scheduler) Scheduler.Error!u32 {
    return serve_with(scheduler, null);
}

pub fn serve_with(scheduler: *Scheduler, housekeeper: ?Housekeeper) Scheduler.Error!u32 {
    const gpa = scheduler.gpa;
    const mails = try db_module.mail_take(scheduler.db, gpa, HOST, SERVE_MAX);
    defer db_module.Mail.free_all(gpa, mails);
    for (mails) |mail| {
        var storage: std.heap.ArenaAllocator = .init(gpa);
        defer storage.deinit();
        const arena = storage.allocator();
        const reply = try dispatch(scheduler, arena, mail, housekeeper) orelse continue;
        try answer(scheduler, arena, mail.sender, mail.id, reply);
    }
    return @as(u32, @intCast(mails.len)) + try serve_rows(scheduler);
}

fn dispatch(
    scheduler: *Scheduler,
    arena: Allocator,
    mail: db_module.Mail,
    housekeeper: ?Housekeeper,
) Scheduler.Error!?Reply {
    const parsed = std.json.parseFromSliceLeaky(Request, arena, mail.text, .{
        .ignore_unknown_fields = true,
    }) catch return .{ .ok = false, .@"error" = "bad request" };
    if (parsed.kind != .housekeep) return try handle(scheduler, arena, mail.sender, parsed);
    const current = housekeeper orelse return .{ .ok = false, .@"error" = "the delete could not look at the runs (the workers' database does not open)" };
    const args = parsed.housekeep orelse return .{ .ok = false, .@"error" = "bad request" };
    return current.begin(current.context, arena, mail, args);
}

pub fn answer(
    scheduler: *Scheduler,
    arena: Allocator,
    sender: []const u8,
    call: i64,
    reply: Reply,
) Scheduler.Error!void {
    const text = if (reply.housekeep != null)
        try std.json.Stringify.valueAlloc(arena, reply, .{})
    else
        try std.json.Stringify.valueAlloc(arena, .{
            .ok = reply.ok,
            .id = reply.id,
            .@"error" = reply.@"error",
        }, .{});
    _ = try db_module.mail_send(scheduler.db, .{
        .sender = HOST,
        .recipient = sender,
        .text = text,
        .reply_to = call,
    }, scheduler.clock.wall_ms());
    if (scheduler.options.ring) |r| r.ring_fn(r.context, sender);
}

/// Takes the `request` table rows and answers each that has a reply key.
fn serve_rows(scheduler: *Scheduler) Scheduler.Error!u32 {
    var arena_state: std.heap.ArenaAllocator = .init(scheduler.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const rows = try db_module.request_rows_take(scheduler.db, arena, SERVE_MAX);
    for (rows) |row| {
        const why = try handle_row(scheduler, arena, row);
        if (row.reply.len == 0) continue;
        try db_module.reply_row_put(scheduler.db, row.reply, if (why.len == 0)
            "ok"
        else
            why, scheduler.clock.wall_ms());
        if (scheduler.options.ring) |r| r.ring_fn(r.context, row.sender);
    }
    return @intCast(rows.len);
}

/// One `request` row: "" when done, else why not.
fn handle_row(
    scheduler: *Scheduler,
    arena: std.mem.Allocator,
    row: db_module.RequestRow,
) Scheduler.Error![]const u8 {
    const op = std.meta.stringToEnum(RowOp, row.op) orelse return arena.print(
        "unknown request {s}",
        .{row.op},
    );
    switch (op) {
        .cleanup_resolve => {
            const how = RESOLVE_HOWS.get(row.body) orelse return arena.print(
                "unknown \"{s}\": keep, discard or retry",
                .{row.body},
            );
            const index = scheduler.actor.find(row.run) orelse return arena.print(
                "no worker \"{s}\"",
                .{row.run},
            );
            cleanup.may_decide(
                scheduler.actor.get(index),
                row.sender,
                how,
            ) catch |err| return cleanup.refusal_text(err);
            scheduler.send(.{ .cleanup_decide = .{ .run = index, .how = how } }) catch |err|
                switch (err) {
                    error.CleanupBusy => return Scheduler.CLEANUP_BUSY,
                    else => |rest| return rest,
                };
            return "";
        },
    }
}

fn handle(
    scheduler: *Scheduler,
    arena: std.mem.Allocator,
    sender: []const u8,
    request: Request,
) Scheduler.Error!Reply {
    switch (request.kind) {
        .housekeep => unreachable,
        .start => {
            const run = request.run orelse return .{ .ok = false, .@"error" = "start needs a run" };
            if (run.id.len == 0) return .{ .ok = false, .@"error" = "start needs a run id" };
            if (scheduler.actor.find(run.id) != null)
                return .{ .ok = false, .@"error" = "run id in use" };
            const owned = try run.clone(scheduler.gpa);
            _ = scheduler.start(owned) catch |err| switch (err) {
                error.LimitRefused => return .{
                    .ok = false,
                    .@"error" = try arena.dupe(u8, scheduler.refused()),
                },
                else => |e| return e,
            };
            return .{ .ok = true, .id = run.id };
        },
        .cancel, .@"resume" => {
            // A live row that no entry holds is adopted first, not refused.
            const found = if (request.kind == .@"resume")
                try scheduler.find_for_resume(request.id)
            else
                try scheduler.find_or_adopt(request.id);
            const index = found orelse return .{ .ok = false, .@"error" = "no such run" };
            // A done run's held end notice goes at once: its waiters are released.
            if (request.kind == .cancel) {
                _ = try risk_review.cancel(scheduler, arena, index);
                const reason = if (request.text.len != 0)
                    request.text
                else
                    try arena.print("cancelled by {s}", .{sender});
                try scheduler.send(.{ .cancel = .{ .run = index, .reason = reason } });
            } else scheduler.send(.{ .@"resume" = .{
                .run = index,
                .text = request.text,
            } }) catch |err| switch (err) {
                error.CleanupBusy => return .{ .ok = false, .@"error" = Scheduler.CLEANUP_BUSY },
                else => |rest| return rest,
            };
            return .{ .ok = true, .id = request.id };
        },
        .model => {
            if (request.model.len > 0) {
                if (!valid_model(request.model))
                    return .{ .ok = false, .@"error" = "bad model: use provider/id" };
            } else if (request.thinking == null) {
                return .{ .ok = false, .@"error" = "give model, effort or both" };
            }
            const why = try scheduler.change_model(arena, sender, request.id, .{
                .model = request.model,
                .thinking = request.thinking,
            });
            if (why.len > 0) return .{ .ok = false, .@"error" = why };
            return .{ .ok = true, .id = request.id };
        },
        .cleanup => {
            const how = request.how orelse return .{
                .ok = false,
                .@"error" = "cleanup needs how: approve, keep or retry",
            };
            const index = scheduler.actor.find(request.id) orelse return .{
                .ok = false,
                .@"error" = "no such run",
            };
            cleanup.may_decide(
                scheduler.actor.get(index),
                sender,
                how,
            ) catch |err| return .{ .ok = false, .@"error" = cleanup.refusal_text(err) };
            scheduler.send(.{ .cleanup_decide = .{ .run = index, .how = how } }) catch |err|
                switch (err) {
                    error.CleanupBusy => return .{ .ok = false, .@"error" = Scheduler.CLEANUP_BUSY },
                    else => |rest| return rest,
                };
            return .{ .ok = true, .id = request.id };
        },
        // A run reports for itself only: the sender is the run.
        .report => {
            const status = request.status orelse return .{
                .ok = false,
                .@"error" = "report needs a status: pass, issues or blocked",
            };
            const index = scheduler.actor.find(sender) orelse return .{
                .ok = false,
                .@"error" = "no such run",
            };
            const git = if (request.git) |facts|
                try std.json.Stringify.valueAlloc(arena, facts, .{})
            else
                "";
            try scheduler.send(.{ .report = .{
                .run = index,
                .status = status,
                .review = request.review,
                .git = git,
                .red_green = if (request.red_green) |report|
                    try std.json.Stringify.valueAlloc(arena, report, .{})
                else
                    "",
            } });
            return .{ .ok = true, .id = sender };
        },
    }
}

const ReplyWait = struct {
    db: Db,
    gpa: std.mem.Allocator,
    call_id: i64,

    fn found(wait: *const ReplyWait) db_module.Error!?db_module.Mail {
        return db_module.reply_take(wait.db, wait.gpa, wait.call_id);
    }
};

/// Waits under the bell for the reply to call `call_id`; null after `timeout_ms`.
pub fn await_reply(
    db: Db,
    gpa: std.mem.Allocator,
    io: std.Io,
    bell: *Bell,
    call_id: i64,
    timeout_ms: i64,
) db_module.Error!?db_module.Mail {
    const wait: ReplyWait = .{ .db = db, .gpa = gpa, .call_id = call_id };
    return Bell.await_row(
        db_module.Mail,
        db_module.Error,
        *const ReplyWait,
        io,
        bell,
        timeout_ms,
        &wait,
        ReplyWait.found,
    );
}

const testing = std.testing;
const clock_module = @import("../clock.zig");

const NoRunners = struct {
    fn spawn(_: *anyopaque, _: *const Run) void {}
    fn kill(_: *anyopaque, _: *const Run) void {}
    fn begin(_: *anyopaque, _: u32, _: *const Run) void {}
};

test "workers requests: a reply row with an unknown member still reads" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const reply = try parse_reply(
        arena.allocator(),
        "{\"ok\":true,\"id\":\"yw_1\",\"error\":\"\",\"later\":1}",
    );
    try testing.expect(reply.ok);
    try testing.expectEqualStrings("yw_1", reply.id);
}

/// Writes a live row of `id` that no scheduler entry holds.
fn live_row(db: Db, id: []const u8, state: run_module.State) !void {
    var run: Run = .{ .state = state, .created_ms = 1 };
    defer run.deinit(testing.allocator);
    try run.set(testing.allocator, "id", id);
    try run.set(testing.allocator, "parent", "yw_p");
    try run.set(testing.allocator, "task", "do");
    if (state == .sleeping) run.wait_kind = .message;
    try db_module.run_put(db, testing.allocator, &run, "", null);
}

test "workers requests: a cancel or a resume of a live row that no entry holds adopts it first" {
    const gpa = testing.allocator;
    var t = try db_module.TestDb.init();
    defer t.deinit();
    var fake: clock_module.FakeClock = .{ .wall = 5 };
    var context: u8 = 0;
    var s: Scheduler = .init(gpa, t.db, fake.clock(), .{
        .runners = .{ .context = &context, .vtable = &.{
            .spawn = NoRunners.spawn,
            .kill = NoRunners.kill,
        } },
        .preparer = .{ .context = &context, .begin_fn = NoRunners.begin },
    });
    defer s.deinit();
    try live_row(t.db, "yw_c", .queued);
    const cancel = try send(t.db, gpa, "yw_p", .{ .kind = .cancel, .id = "yw_c" }, 1);
    try testing.expectEqual(@as(u32, 1), try serve(&s));
    var cancelled = (try db_module.reply_take(t.db, gpa, cancel)).?;
    defer cancelled.deinit(gpa);
    try testing.expectEqualStrings("{\"ok\":true,\"id\":\"yw_c\",\"error\":\"\"}", cancelled.text);
    try testing.expectEqual(run_module.State.cancelled, s.actor.get(s.actor.find("yw_c").?).state);
    try live_row(t.db, "yw_s", .sleeping);
    const resumed = try send(
        t.db,
        gpa,
        "yw_p",
        .{ .kind = .@"resume", .id = "yw_s", .text = "go on" },
        2,
    );
    try testing.expectEqual(@as(u32, 1), try serve(&s));
    var reply = (try db_module.reply_take(t.db, gpa, resumed)).?;
    defer reply.deinit(gpa);
    try testing.expectEqualStrings("{\"ok\":true,\"id\":\"yw_s\",\"error\":\"\"}", reply.text);
    try testing.expectEqual(run_module.State.running, s.actor.get(s.actor.find("yw_s").?).state);
}

test "worker model change: scheduler rejects another session and keeps the run" {
    const gpa = testing.allocator;
    var t = try db_module.TestDb.init();
    defer t.deinit();
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var fake: clock_module.FakeClock = .{ .wall = 5 };
    var context: u8 = 0;
    var scheduler: Scheduler = .init(gpa, t.db, fake.clock(), .{
        .runners = .{ .context = &context, .vtable = &.{
            .spawn = NoRunners.spawn,
            .kill = NoRunners.kill,
        } },
        .preparer = .{ .context = &context, .begin_fn = NoRunners.begin },
    });
    defer scheduler.deinit();
    const worker: Run = .{
        .id = "yw_1",
        .parent = "sup:s_1",
        .state = .running,
        .model = "fake/old",
    };
    try scheduler.actor.entries.ensureUnusedCapacity(gpa, 1);
    scheduler.actor.entries.appendAssumeCapacity(.{ .run = try worker.clone(gpa) });
    try db_module.run_put(t.db, gpa, &worker, "s_1", "keep this answer");
    const pick =
        "{\"kind\":\"model\",\"id\":\"yw_1\",\"model\":\"fake/new\",\"thinking\":\"high\"}";
    const refused = (try dispatch(&scheduler, arena, .{ .sender = "sup:s_2", .text = pick }, null)) orelse
        return error.NoReply;
    try testing.expect(!refused.ok);
    try testing.expectEqualStrings("fake/old", scheduler.actor.get(0).model);
    const accepted = (try dispatch(&scheduler, arena, .{ .sender = "sup:s_1", .text = pick }, null)) orelse
        return error.NoReply;
    try testing.expect(accepted.ok);
    const rows = try db_module.run_load(t.db, arena, false);
    try testing.expectEqual(@as(usize, 1), rows.len);
    try testing.expectEqualStrings("fake/new", rows[0].model);
    try testing.expectEqual(.high, rows[0].thinking);
    try testing.expectEqual(.worker_start, rows[0].thinking_from);
    try testing.expectEqual(.running, rows[0].state);
    try testing.expectEqualStrings("sup:s_1", rows[0].parent);
    try testing.expectEqualStrings("keep this answer", (try db_module.run_answer(
        t.db,
        arena,
        "yw_1",
    )).?);
}

test "workers requests: a start request survives until served and gets a reply row" {
    const gpa = testing.allocator;
    var t = try db_module.TestDb.init();
    defer t.deinit();
    var fake: clock_module.FakeClock = .{ .wall = 5 };
    var context: u8 = 0;
    var run: Run = .{};
    defer run.deinit(gpa);
    try run.set(gpa, "id", "yw_new");
    try run.set(gpa, "parent", "yw_p");
    try run.set(gpa, "task", "do");
    const call = try send(t.db, gpa, "yw_p", .{ .kind = .start, .run = run }, 1);
    const bad = try send(t.db, gpa, "yw_p", .{ .kind = .cancel, .id = "yw_none" }, 2);
    // Nothing answers until the scheduler serves: a delivered request is not an answer.
    try testing.expectEqual(@as(?db_module.Mail, null), try db_module.reply_take(t.db, gpa, call));
    var s: Scheduler = .init(gpa, t.db, fake.clock(), .{
        .runners = .{ .context = &context, .vtable = &.{
            .spawn = NoRunners.spawn,
            .kill = NoRunners.kill,
        } },
        .preparer = .{ .context = &context, .begin_fn = NoRunners.begin },
    });
    defer s.deinit();
    try testing.expectEqual(@as(u32, 2), try serve(&s));
    try testing.expectEqual(run_module.State.running, s.actor.get(s.actor.find("yw_new").?).state);
    var reply = (try db_module.reply_take(t.db, gpa, call)).?;
    defer reply.deinit(gpa);
    try testing.expectEqualStrings("{\"ok\":true,\"id\":\"yw_new\",\"error\":\"\"}", reply.text);
    var refused = (try db_module.reply_take(t.db, gpa, bad)).?;
    defer refused.deinit(gpa);
    try testing.expect(std.mem.find(u8, refused.text, "no such run") != null);
    try testing.expectEqual(@as(u32, 0), try serve(&s));

    // The run's done{} sets its report; a sender that is no run reports nothing.
    const reported = try send(t.db, gpa, "yw_new", .{ .kind = .report, .status = .issues }, 3);
    const stranger = try send(t.db, gpa, "yw_none", .{ .kind = .report, .status = .pass }, 4);
    try testing.expectEqual(@as(u32, 2), try serve(&s));
    try testing.expectEqual(run_module.Report.issues, s.actor.get(s.actor.find("yw_new").?).report);
    var taken = (try db_module.reply_take(t.db, gpa, reported)).?;
    defer taken.deinit(gpa);
    try testing.expectEqualStrings("{\"ok\":true,\"id\":\"yw_new\",\"error\":\"\"}", taken.text);
    var unknown = (try db_module.reply_take(t.db, gpa, stranger)).?;
    defer unknown.deinit(gpa);
    try testing.expect(std.mem.find(u8, unknown.text, "no such run") != null);
}
