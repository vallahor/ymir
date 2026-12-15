//! The note sources of a runner's agent: the project hints of the launch folder, the lesson
//! hint of the project's lessons, the status of its subagents (with coordination) and the focus
//! note of a subagent or a reviewer. The navigation slot gives none.
//! Must not move after `sources`: the agent points at it.

const NoteSources = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const notes = @import("../agent/notes.zig");
const project_notes = @import("../harness/project_notes.zig");
const Hints = @import("../lessons/hints.zig");
const Push = @import("../subagent/status_push.zig");
const sqlite = @import("../store/sqlite.zig");
const subagent_db = @import("../subagent/db.zig");
const Clock = @import("../clock.zig").Clock;
const FocusState = @import("../agent/focus.zig");
const SESSION_PREFIX = @import("../subagent/actor.zig").SESSION_PREFIX;
const subagent_wire = @import("../subagent/wire.zig");
const backlog = @import("../subagent/backlog.zig");
const planner = @import("../subagent/planner.zig");
const FoldController = @import("../backend/fold.zig");
const notice = @import("../agent/notice.zig");

project_hints: project_notes.Source,
lesson_hints: Hints,
/// Null: no coordination, so no subagents.
subagents: ?Subagents = null,
/// Null: a session or a consultant, which gets no focus note.
focus: ?Focus = null,

/// The focus state of a subagent or a reviewer, and the run's folder its paths are relative to.
pub const Focus = struct {
    state: FocusState,
    clock: Clock,
    io: std.Io,
    cwd: []const u8,
    /// The drift lines for the host: the agent's thread writes them, the runner's loop sends.
    drift: DriftLines = .{},
};

/// The bytes of drift lines that wait for the runner's loop; past them a line is dropped.
const DRIFT_BYTES_MAX = 16 * 1024;

/// The host's drift lines (`subagent/wire.zig`) between the agent's thread and the runner's loop.
pub const DriftLines = struct {
    mutex: std.Io.Mutex = .init,
    bytes: [DRIFT_BYTES_MAX]u8 = undefined,
    len: u32 = 0,

    fn put(lines: *DriftLines, io: std.Io, drifts: []const FocusState.Drift) void {
        lines.mutex.lockUncancelable(io);
        defer lines.mutex.unlock(io);
        for (drifts) |drift| {
            var w: std.Io.Writer = .fixed(lines.bytes[lines.len..]);
            subagent_wire.write_drift(&w, .{
                .signal = if (drift.signal) |signal| switch (signal) {
                    .idle => .idle,
                    .off_brief => .off_brief,
                    .reread => .reread,
                    .external => .external,
                } else .none,
                .level = drift.level,
                .text = drift.text,
            }) catch |err| switch (err) {
                error.WriteFailed => {
                    std.log.warn("focus: a drift line was dropped: the lines are full", .{});
                    return;
                },
            };
            lines.len += @intCast(w.buffered().len);
        }
    }

    /// Writes the waiting lines to `out` and flushes it.
    pub fn send(
        lines: *DriftLines,
        io: std.Io,
        out: *std.Io.Writer,
    ) std.Io.Writer.Error!void {
        lines.mutex.lockUncancelable(io);
        defer lines.mutex.unlock(io);
        if (lines.len == 0) return;
        try out.writeAll(lines.bytes[0..lines.len]);
        lines.len = 0;
        try out.flush();
    }
};

/// The subagents' rows of an agent with coordination: project.db, planner.db and its push state.
pub const Subagents = struct {
    gpa: Allocator,
    io: std.Io,
    clock: Clock,
    db: sqlite.Db,
    planner_db: sqlite.Db,
    push: Push,
    wait_order: bool = false,
    /// The project key for `planner_db` backlog/request rows; empty: no ledger block.
    backlog_project: []const u8 = "",
    /// The bell wait of the run's coordination; null: the sleep wait sleeps in slices.
    wake: ?Wake = null,

    pub fn init(
        gpa: Allocator,
        io: std.Io,
        clock: Clock,
        db: sqlite.Db,
        planner_db: sqlite.Db,
        me: []const u8,
    ) Subagents {
        return .{
            .gpa = gpa,
            .io = io,
            .clock = clock,
            .db = db,
            .planner_db = planner_db,
            .push = .{ .gpa = gpa, .me = me },
        };
    }
};

/// The wait of the run's bell: it returns at a ring (mail, a subagent's end) or after
/// `timeout_ms`, the same wake as the codemode waits.
pub const Wake = struct {
    context: *anyopaque,
    wait_fn: *const fn (context: *anyopaque, timeout_ms: i64) void,
};

/// The longest one bell wait of a sleep wait: then the rows are read again.
const SLEEP_SLICE_MS: i64 = 500;
/// The most wakes of one sleep wait: a ring storm ends it as elapsed.
const SLEEP_WAKES_MAX: u32 = 1 << 16;
/// The longest sender id that the mail check reads.
const SENDER_BYTES_MAX = 512;

const VTABLE: notes.Sources.VTable = .{
    .nav = notes.Sources.none.vtable.nav,
    .lesson = lesson,
    .project = project,
    .live_children = live_children,
    .status = status,
    .focus = focus_note,
    .take_steers = take_steers,
    .take_mail = take_mail,
    .fold_anchor = fold_anchor,
    .fold_ledger = fold_ledger,
    .fold_plan = fold_plan,
    .keeper_backlog = keeper_backlog,
    .folded = folded,
    .plan_work = plan_work,
    .sleep_wait = sleep_wait,
};
pub fn deinit(note_sources: *NoteSources) void {
    note_sources.lesson_hints.deinit();
    if (note_sources.subagents) |*subagents| subagents.push.deinit();
    if (note_sources.focus) |*focus| focus.state.deinit();
}

pub fn sources(note_sources: *NoteSources) notes.Sources {
    return .{ .context = note_sources, .vtable = &VTABLE };
}

pub fn ledger_source(note_sources: *NoteSources) FoldController.LedgerSource {
    return .{ .context = note_sources, .read_fn = fold_backend_state };
}
fn from(context: *anyopaque) *NoteSources {
    return @ptrCast(@alignCast(context));
}

fn lesson(context: *anyopaque, arena: Allocator, call: notes.Call) Allocator.Error![]const u8 {
    return from(context).lesson_hints.hint(
        arena,
        call.name,
        call.args_json,
        call.text,
        call.incomplete(),
    );
}

fn project(context: *anyopaque, arena: Allocator, call: notes.Call) Allocator.Error![]const u8 {
    const source = from(context).project_hints.sources();
    return source.vtable.project(source.context, arena, call);
}

/// A failed read counts no subagents: the sleep hint is advice, not a fact the turn needs.
fn live_children(context: *anyopaque) u32 {
    const subagents = if (from(context).subagents) |*subagents| subagents else return 0;
    var arena: std.heap.ArenaAllocator = .init(subagents.gpa);
    defer arena.deinit();
    return Push.live_children(arena.allocator(), subagents.db, subagents.push.me) catch |err| {
        std.log.warn("notes: the subagents were not counted: {t}", .{err});
        return 0;
    };
}

/// A sleep of the agent while its subagents run: it ends at `ms`, at mail for the agent, at the
/// end of one of its subagents, or at `stop`. Without coordination: unavailable.
fn sleep_wait(context: *anyopaque, ms: u32, stop: *const std.atomic.Value(bool)) notes.SleepEnd {
    const owner = from(context);
    if (owner.subagents == null) return .{ .why = .unavailable };
    const subagents = &owner.subagents.?;
    const start = subagents.clock.wall_ms();
    const deadline = start +| ms;
    const live_before = live_children(context);
    for (0..SLEEP_WAKES_MAX) |_| {
        const now = subagents.clock.wall_ms();
        const waited = now - start;
        if (stop.load(.acquire)) return .{ .why = .stopped, .waited_ms = waited };
        if (mail_waits(subagents)) return .{ .why = .mail, .waited_ms = waited };
        if (live_children(context) < live_before)
            return .{ .why = .subagent_ended, .waited_ms = waited };
        if (now >= deadline) return .{ .why = .elapsed, .waited_ms = waited };
        const slice = @min(deadline - now, SLEEP_SLICE_MS);
        if (subagents.wake) |wake| {
            wake.wait_fn(wake.context, slice);
        } else {
            subagents.io.sleep(.fromMilliseconds(slice), .awake) catch |err| switch (err) {
                error.Canceled => return .{ .why = .stopped, .waited_ms = waited },
            };
        }
    }
    return .{ .why = .elapsed, .waited_ms = subagents.clock.wall_ms() - start };
}

/// An unread message waits for the agent. A failed read is no mail: the sleep goes on.
fn mail_waits(subagents: *Subagents) bool {
    var buffer: [SENDER_BYTES_MAX]u8 = undefined;
    const sender = subagent_db.mail_pending(
        subagents.db,
        &buffer,
        subagents.push.me,
        "",
        0,
    ) catch |err|
        switch (err) {
            // The row is there; only its sender is too long to copy.
            error.BadRow => return true,
            else => |other| {
                std.log.warn("notes: the mail was not read: {t}", .{other});
                return false;
            },
        };
    return sender != null;
}

const STEERS_MAX = 64;

fn take_steers(context: *anyopaque, arena: Allocator) Allocator.Error![]const []const u8 {
    const owner = from(context);
    const subagents = if (owner.subagents) |*subagents| subagents else return &.{};
    const mail = subagent_db.steer_take(
        subagents.db,
        arena,
        subagents.push.me,
        STEERS_MAX,
    ) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => |other| {
                std.log.warn("the orchestrator steer was not read: {t}", .{other});
                return &.{};
            },
        };
    const texts = try arena.alloc([]const u8, mail.len);
    for (mail, texts) |message, *text| {
        text.* = message.text;
        if (owner.focus) |*focus| {
            const header_end = std.mem.findScalar(u8, message.text, '\n') orelse continue;
            const task = message.text[header_end + 1 ..];
            try focus.state.rebrief(task, focus.clock.wall_ms());
        }
    }
    return texts;
}

/// The most mail one delivery takes.
pub const MAIL_MAX = 64;
/// The longest oracle handler id that `take_mail` reads.
const HANDLER_BYTES_MAX = 128;

/// The agent's unread mail, not its calls, as notices: a mail that comes while the turn is
/// busy joins its next request, not a new turn. A subagent gets its parent's mail first, then
/// the rest, as in the reference (two notices); a session gets one.
fn take_mail(context: *anyopaque, arena: Allocator) Allocator.Error![]const []const u8 {
    const subagents = if (from(context).subagents) |*subagents| subagents else return &.{};
    const me = subagents.push.me;
    return mail_notices(arena, subagents, me) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => |other| {
            std.log.warn("the agent's mail was not read: {t}", .{other});
            return &.{};
        },
    };
}

/// Each group of mail is one delivery (`mail_delivery`): the parent's, then the rest.
fn mail_notices(
    arena: Allocator,
    subagents: *const Subagents,
    me: []const u8,
) (subagent_db.Error || Allocator.Error)![]const []const u8 {
    const db = subagents.db;
    const io = subagents.io;
    const order: subagent_db.MailOrder = if (subagents.wait_order)
        try subagent_db.mail_order_get(db, arena)
    else
        .{};
    const mail = try subagent_db.notice_take_ordered(db, arena, me, MAIL_MAX, order);
    if (mail.len == 0) return &.{};
    if (order.targets_json.len > 0) {
        const texts = try arena.alloc([]const u8, 1);
        texts[0] = try mail_delivery(arena, io, mail);
        return texts;
    }
    const parent = if (std.mem.startsWith(u8, me, SESSION_PREFIX))
        ""
    else
        try subagent_db.run_parent(db, arena, me) orelse "";
    var from_parent: std.ArrayList(subagent_db.Mail) = try .initCapacity(arena, mail.len);
    var rest: std.ArrayList(subagent_db.Mail) = try .initCapacity(arena, mail.len);
    for (mail) |message| {
        const parent_mail = parent.len > 0 and std.mem.eql(u8, message.sender, parent);
        if (parent_mail) {
            from_parent.appendAssumeCapacity(message);
        } else {
            rest.appendAssumeCapacity(message);
        }
    }
    var texts: std.ArrayList([]const u8) = try .initCapacity(arena, 2);
    for ([_][]const subagent_db.Mail{ from_parent.items, rest.items }) |group| {
        if (group.len > 0) texts.appendAssumeCapacity(try mail_delivery(arena, io, group));
    }
    return texts.items;
}
/// One delivery of mail as the model reads it, "\n\n" between the mails: the host's own
/// notices as they are, other mail under its `#ID from SENDER` head. When a mail holds
/// notice-like text that the host did not write, the head line of each host notice gets a
/// nonce and the intro line ends the text. "" when there is no mail.
pub fn mail_delivery(
    arena: Allocator,
    io: std.Io,
    mails: []const subagent_db.Mail,
) Allocator.Error![]const u8 {
    if (mails.len == 0) return "";
    var quoted = false;
    for (mails) |*mail| {
        const body = if (own_mail(mail)) after_head(mail.text) else mail.text;
        if (notice.like(body)) quoted = true;
    }
    var nonce_buffer: [notice.NONCE_LEN]u8 = undefined;
    const nonce = if (quoted) notice.make(io, &nonce_buffer) else "";
    var text: std.Io.Writer.Allocating = .init(arena);
    const w = &text.writer;
    for (mails, 0..) |*mail, index| {
        if (index > 0) w.writeAll("\n\n") catch return error.OutOfMemory;
        if (!own_mail(mail)) {
            mail.write_prompt(w) catch return error.OutOfMemory;
        } else if (quoted) {
            const head_end = mail.text.len - after_head(mail.text).len;
            const head = std.mem.trimEnd(u8, mail.text[0..head_end], "\n");
            w.writeAll(try notice.tag(arena, head, nonce)) catch return error.OutOfMemory;
            w.writeAll(mail.text[head.len..]) catch return error.OutOfMemory;
        } else {
            w.writeAll(mail.text) catch return error.OutOfMemory;
        }
    }
    if (quoted) {
        w.print("\n\n{s}", .{try notice.intro(arena, nonce)}) catch return error.OutOfMemory;
    }
    return text.written();
}

fn own_mail(mail: *const subagent_db.Mail) bool {
    return std.mem.eql(u8, mail.sender, subagent_db.SENDER_YMIR);
}

/// The text after the first line; "" when there is one line.
fn after_head(text: []const u8) []const u8 {
    const end = std.mem.findScalar(u8, text, '\n') orelse return "";
    return text[end + 1 ..];
}

fn fold_anchor(context: *anyopaque) []const u8 {
    const focus = if (from(context).focus) |*focus| focus else return "";
    return focus.state.anchor;
}

fn fold_ledger(context: *anyopaque, arena: Allocator) Allocator.Error![]const u8 {
    const subagents = if (from(context).subagents) |*subagents| subagents else return "";
    if (subagents.backlog_project.len == 0) return "";
    const me = subagents.push.me;
    const session = if (std.mem.startsWith(u8, me, SESSION_PREFIX))
        me[SESSION_PREFIX.len..]
    else
        me;
    return backlog.block_lines_for_session(
        subagents.planner_db,
        arena,
        subagents.backlog_project,
        session,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => "",
    };
}

fn fold_plan(context: *anyopaque, arena: Allocator) Allocator.Error![]const u8 {
    const subagents = if (from(context).subagents) |*subagents| subagents else return "";
    const me = subagents.push.me;
    if (std.mem.startsWith(u8, me, SESSION_PREFIX)) {
        const session = me[SESSION_PREFIX.len..];
        return planner.fold_block(subagents.planner_db, arena, "", session) catch |err|
            switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => "",
            };
    }
    // Subagent: surface the open plan step owned by this run (if assigned), else any open plan
    var stmt = subagents.planner_db.prepare(
        "SELECT plan, n FROM step WHERE who = ?1 AND state IN (0, 1, 4) " ++
            "ORDER BY updated DESC LIMIT 1",
    ) catch return "";
    defer stmt.finalize();
    stmt.bind_text(1, me) catch return "";
    if (stmt.step() catch false) {
        const plan_id = stmt.column_int(0);
        const step_n: u32 = @intCast(@max(stmt.column_int(1), 0));
        return planner.fold_block_for_step(subagents.planner_db, arena, plan_id, step_n) catch |err|
            switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => "",
            };
    }
    return planner.fold_block(subagents.planner_db, arena, "", me) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => "",
        };
}

/// Combines preserved goal anchor (when present), active plan snapshot, and open user requests
/// ledger for external backend fold handoffs.
fn fold_backend_state(context: *anyopaque, arena: Allocator) Allocator.Error![]const u8 {
    const anchor = fold_anchor(context);
    const plan_block = try fold_plan(context, arena);
    const ledger = try fold_ledger(context, arena);
    var out: std.ArrayList(u8) = .empty;
    if (anchor.len > 0) {
        try out.appendSlice(arena, "Task (verbatim): ");
        try out.appendSlice(arena, anchor);
    }
    for ([_][]const u8{ plan_block, ledger }) |part| {
        if (part.len == 0) continue;
        if (out.items.len > 0) try out.appendSlice(arena, "\n\n");
        try out.appendSlice(arena, part);
    }
    return out.items;
}

fn keeper_backlog(context: *anyopaque) ?notes.KeeperBacklog {
    const subagents = if (from(context).subagents) |*subagents| subagents else return null;
    if (subagents.backlog_project.len == 0) return null;
    const me = subagents.push.me;
    if (std.mem.startsWith(u8, me, "yw_")) return null;
    const session = if (std.mem.startsWith(u8, me, SESSION_PREFIX))
        me[SESSION_PREFIX.len..]
    else
        me;
    return .{
        .db = subagents.planner_db,
        .project = subagents.backlog_project,
        .session = session,
    };
}
/// then acts as it does in a session with no plan.
fn plan_work(context: *anyopaque) notes.PlanWork {
    const subagents = if (from(context).subagents) |*subagents| subagents else return .none;
    const me = subagents.push.me;
    if (!std.mem.startsWith(u8, me, SESSION_PREFIX)) return .none;
    return planner.open_work(subagents.planner_db, me[SESSION_PREFIX.len..]) catch |err| {
        std.log.warn("notes: the plan was not read: {t}", .{err});
        return .none;
    };
}

fn folded(context: *anyopaque) void {
    const owner = from(context);
    owner.lesson_hints.on_fold();
    const focus = if (owner.focus) |*focus| focus else return;
    focus.state.folded();
}

fn focus_note(
    context: *anyopaque,
    arena: Allocator,
    calls: []const notes.Call,
) Allocator.Error![]const u8 {
    const focus = if (from(context).focus) |*focus| focus else return "";
    const always = try project_notes.load_focus(arena, focus.io, focus.cwd);
    var drifts: std.ArrayList(FocusState.Drift) = .empty;
    const line = try focus.state.note(
        arena,
        focus.cwd,
        calls,
        always,
        focus.clock.wall_ms(),
        &drifts,
    );
    if (drifts.items.len > 0) focus.drift.put(focus.io, drifts.items);
    return line;
}

/// A failed read pushes no line; the next push compares with the last one that worked.
fn status(context: *anyopaque, arena: Allocator) Allocator.Error![]const u8 {
    const subagents = if (from(context).subagents) |*subagents| subagents else return "";
    return subagents.push.lines(
        arena,
        subagents.db,
        subagents.planner_db,
        subagents.clock.wall_ms(),
    ) catch |err| switch (err) {
        error.OutOfMemory => |oom| return oom,
        else => |other| {
            std.log.warn("notes: the subagent status was not read: {t}", .{other});
            return "";
        },
    };
}

const testing = std.testing;
const store = @import("../store/store.zig");
const subagents_db = @import("../subagent/db.zig");
const FakeClock = @import("../clock.zig").FakeClock;

test "note sources: with subagents the sleep hint counts live children and status lines come" {
    var refusal: store.Refusal = .{};
    var db = try store.open(.project, ":memory:", .read_write, &refusal);
    defer db.close();
    var planner_db = try store.open(.planner, ":memory:", .read_write, &refusal);
    defer planner_db.close();
    var clock: FakeClock = .{ .wall = 10_000 };
    var note_sources: NoteSources = .{
        .project_hints = .{ .io = testing.io, .root = "/nowhere" },
        .lesson_hints = .init(testing.allocator, testing.io, clock.clock(), null, "/nowhere"),
        .subagents = .init(
            testing.allocator,
            testing.io,
            clock.clock(),
            db,
            planner_db,
            "sup:s_1",
        ),
    };
    defer note_sources.deinit();
    const agent_sources = note_sources.sources();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try subagents_db.run_put(
        db,
        testing.allocator,
        &.{ .id = "yw_1", .parent = "sup:s_1", .state = .running },
        "s_1",
        null,
    );
    try testing.expectEqual(1, agent_sources.vtable.live_children(agent_sources.context));
    try testing.expectEqualStrings(
        "",
        try agent_sources.vtable.status(agent_sources.context, arena),
    );
    try subagents_db.run_put(
        db,
        testing.allocator,
        &.{ .id = "yw_1", .parent = "sup:s_1", .state = .sleeping },
        "s_1",
        null,
    );
    clock.wall += Push.PUSH_MS;
    try testing.expectEqualStrings(
        "[ymir status] yw_1: sleeping",
        try agent_sources.vtable.status(agent_sources.context, arena),
    );
}

/// A bell wait that moves the fake clock by its timeout, as a wait with no ring does.
const FakeWake = struct {
    clock: *FakeClock,
    waits: u32 = 0,

    fn wake(fake: *FakeWake) Wake {
        return .{ .context = fake, .wait_fn = wait };
    }

    fn wait(context: *anyopaque, timeout_ms: i64) void {
        const fake: *FakeWake = @ptrCast(@alignCast(context));
        fake.waits += 1;
        fake.clock.wall += timeout_ms;
    }
};

// no reference test: git grep -n -i -E 'sleep_poll|shell sleep|bare sleep' a0301b53d -- src
// (only the sleep hint, no early wake)
test "note sources: mail wake: a sleep wait ends early on mail and else at its time" {
    var refusal: store.Refusal = .{};
    var db = try store.open(.project, ":memory:", .read_write, &refusal);
    defer db.close();
    var planner_db = try store.open(.planner, ":memory:", .read_write, &refusal);
    defer planner_db.close();
    var clock: FakeClock = .{ .wall = 10_000 };
    var fake_wake: FakeWake = .{ .clock = &clock };
    var note_sources: NoteSources = .{
        .project_hints = .{ .io = testing.io, .root = "/nowhere" },
        .lesson_hints = .init(testing.allocator, testing.io, clock.clock(), null, "/nowhere"),
        .subagents = .init(testing.allocator, testing.io, clock.clock(), db, planner_db, "sup:s_1"),
    };
    defer note_sources.deinit();
    note_sources.subagents.?.wake = fake_wake.wake();
    const agent_sources = note_sources.sources();
    try subagents_db.run_put(
        db,
        testing.allocator,
        &.{ .id = "yw_1", .parent = "sup:s_1", .state = .running },
        "s_1",
        null,
    );
    var stop: std.atomic.Value(bool) = .init(false);
    // No mail: the wait ends at its time, in bell slices.
    const elapsed = agent_sources.vtable.sleep_wait(agent_sources.context, 2_000, &stop);
    try testing.expectEqual(notes.SleepEnd.Why.elapsed, elapsed.why);
    try testing.expectEqual(2_000, elapsed.waited_ms);
    try testing.expectEqual(4, fake_wake.waits);
    // Mail for the agent: the wait ends at once.
    _ = try subagents_db.mail_send(db, .{
        .event_kind = .message,
        .sender = "yw_1",
        .recipient = "sup:s_1",
        .text = "done",
    }, clock.wall);
    const mail = agent_sources.vtable.sleep_wait(agent_sources.context, 30_000, &stop);
    try testing.expectEqual(notes.SleepEnd.Why.mail, mail.why);
    try testing.expectEqual(0, mail.waited_ms);
    // A stop ends the wait before any slice.
    stop.store(true, .release);
    const stopped = agent_sources.vtable.sleep_wait(agent_sources.context, 30_000, &stop);
    try testing.expectEqual(notes.SleepEnd.Why.stopped, stopped.why);
}

test "note sources: a subagent's focus state gives the focus note of a batch; without one none" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    // The project keeps docs/ on every task: its reads are not outside the task.
    try tmp.dir.createDirPath(testing.io, ".ymir");
    try tmp.dir.writeFile(
        testing.io,
        .{ .sub_path = project_notes.FILE, .data = "{\"focus\":[\"docs/\"]}" },
    );
    var clock: FakeClock = .{ .wall = 10_000 };
    var note_sources: NoteSources = .{
        .project_hints = .{ .io = testing.io, .root = cwd },
        .lesson_hints = .init(testing.allocator, testing.io, clock.clock(), null, cwd),
        .focus = .{ .state = .init(
            testing.allocator,
            .subagent,
            clock.wall,
        ), .clock = clock.clock(), .io = testing.io, .cwd = cwd },
    };
    defer note_sources.deinit();
    try note_sources.focus.?.state.set_anchor("Fix a.zig.");
    const agent_sources = note_sources.sources();
    const docs: notes.Call = .{
        .name = "grep",
        .args_json = "{\"path\":\"docs/x.md\"}",
        .text = "",
        .is_error = false,
    };
    const other: notes.Call = .{
        .name = "grep",
        .args_json = "{\"path\":\"src/b.zig\"}",
        .text = "",
        .is_error = false,
    };
    for (0..FocusState.NOTE_GAP) |_| try testing.expectEqualStrings(
        "",
        try agent_sources.vtable.focus(agent_sources.context, arena, &.{docs}),
    );
    var line: []const u8 = "";
    for (0..24) |_| line = try agent_sources.vtable.focus(agent_sources.context, arena, &.{other});
    try testing.expectEqualStrings("[ymir focus] 24 reads outside the files your task names " ++
        "since your last edit, test or commit; task: Fix a.zig.", line);
    // The crossed level waits as a drift line for the host, sent once.
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try note_sources.focus.?.drift.send(testing.io, &out.writer);
    try testing.expectEqualStrings("{\"type\":\"ymir_drift\",\"signal\":\"off_brief\",\"level\":1," ++
        "\"text\":\"24 reads outside the files your task names since your last edit, test or " ++
        "commit; task: Fix a.zig..\"}\n", out.written());
    const sent = out.written().len;
    try note_sources.focus.?.drift.send(testing.io, &out.writer);
    try testing.expectEqual(sent, out.written().len);
}

test "note sources: without coordination no subagent counts and no status line" {
    var clock: FakeClock = .{ .wall = 10_000 };
    var note_sources: NoteSources = .{
        .project_hints = .{ .io = testing.io, .root = "/nowhere" },
        .lesson_hints = .init(testing.allocator, testing.io, clock.clock(), null, "/nowhere"),
    };
    defer note_sources.deinit();
    const agent_sources = note_sources.sources();
    try testing.expectEqual(0, agent_sources.vtable.live_children(agent_sources.context));
    try testing.expectEqualStrings(
        "",
        try agent_sources.vtable.status(agent_sources.context, testing.allocator),
    );
    try testing.expectEqualStrings(
        "",
        try agent_sources.vtable.focus(agent_sources.context, testing.allocator, &.{}),
    );
}

test "note sources: the plan work of a session counts its open edit steps; a subagent has none" {
    var refusal: store.Refusal = .{};
    var db = try store.open(.project, ":memory:", .read_write, &refusal);
    defer db.close();
    var planner_db = try store.open(.planner, ":memory:", .read_write, &refusal);
    defer planner_db.close();
    var clock: FakeClock = .{ .wall = 10_000 };
    const gpa = testing.allocator;
    var note_sources: NoteSources = .{
        .project_hints = .{ .io = testing.io, .root = "/nowhere" },
        .lesson_hints = .init(gpa, testing.io, clock.clock(), null, "/nowhere"),
        .subagents = .init(gpa, testing.io, clock.clock(), db, planner_db, "sup:s_1"),
    };
    defer note_sources.deinit();
    const session = note_sources.sources();
    try testing.expectEqual(notes.PlanWork.none, session.vtable.plan_work(session.context));
    const created = try planner.create(planner_db, "/p", "s_1", "Ship", "", &.{
        .{ .title = "code a", .kind = .code },
        .{ .title = "review a", .kind = .review },
        .{ .title = "fix b", .kind = .fix },
        .{ .title = "plain" },
    }, 10);
    if (created != .ok) return error.TestUnexpectedResult;
    const id = created.ok;
    try testing.expectEqual(
        notes.PlanWork{ .open = .{ .plan = id, .edit_steps = 2 } },
        session.vtable.plan_work(session.context),
    );
    // A step that ended is not open.
    const ended = try planner.set_step(planner_db, gpa, id, 1, .{ .state = .done }, 20);
    if (ended != .ok) return error.TestUnexpectedResult;
    try testing.expectEqual(
        notes.PlanWork{ .open = .{ .plan = id, .edit_steps = 1 } },
        session.vtable.plan_work(session.context),
    );
    // A subagent reads no plan of its own: it keeps the guide of a session with no plan.
    var child_sources: NoteSources = .{
        .project_hints = .{ .io = testing.io, .root = "/nowhere" },
        .lesson_hints = .init(gpa, testing.io, clock.clock(), null, "/nowhere"),
        .subagents = .init(gpa, testing.io, clock.clock(), db, planner_db, "yw_1"),
    };
    defer child_sources.deinit();
    const child = child_sources.sources();
    try testing.expectEqual(notes.PlanWork.none, child.vtable.plan_work(child.context));
}

test "note sources: a script's read miss outside the error flag gets its lesson line" {
    const lesson_mod = @import("../lessons/lesson.zig");
    const lesson_store = @import("../lessons/store.zig");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.createDirPath(testing.io, "src");
    try tmp.dir.writeFile(
        testing.io,
        .{ .sub_path = "src/a.zig", .data = "pub fn a() void {}\n" },
    );
    const top = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    var refusal: store.Refusal = .{};
    var db = try store.open(.project, ":memory:", .read_write, &refusal);
    defer db.close();
    var clock: FakeClock = .{ .wall = 1767323100000 };
    var s = try lesson_store.open(db, null, testing.io, top, lesson_mod.DEFAULT_DIR, null);
    const saved = (try lesson_store.write(arena, &s, .{
        .topic = "render",
        .title = "Atlas overflow",
        .symptom = "quokka renderer glyph atlas overflowed beyond texture bounds",
        .cause = "the atlas never grows",
        .fix = "grow the atlas",
        .cites = &.{"src/a.zig"},
        .set = .initMany(&.{ .topic, .title, .symptom, .cause, .fix, .cites }),
    }, clock.wall)).saved;
    var note_sources: NoteSources = .{
        .project_hints = .{ .io = testing.io, .root = top },
        .lesson_hints = .init(testing.allocator, testing.io, clock.clock(), db, top),
    };
    defer note_sources.deinit();
    const agent_sources = note_sources.sources();
    var call: notes.Call = .{
        .name = "codemode",
        .args_json = "{}",
        .text = "alpha\n\n[script error]\n" ++
            "error: quokka renderer glyph atlas overflowed beyond texture\n",
        .is_error = false,
    };
    try testing.expectEqualStrings(
        "",
        try agent_sources.vtable.lesson(agent_sources.context, arena, call),
    );
    call.unflagged = .read_miss;
    try testing.expectEqualStrings(
        try Hints.line(arena, saved.id, clock.wall, "Atlas overflow", "grow the atlas"),
        try agent_sources.vtable.lesson(agent_sources.context, arena, call),
    );
}

test "note sources: folded clears lesson hints seen even without focus" {
    const lesson_mod = @import("../lessons/lesson.zig");
    const lesson_store = @import("../lessons/store.zig");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.createDirPath(testing.io, "src");
    try tmp.dir.writeFile(
        testing.io,
        .{ .sub_path = "src/a.zig", .data = "pub fn a() void {}\n" },
    );
    const top = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    var refusal: store.Refusal = .{};
    var db = try store.open(.project, ":memory:", .read_write, &refusal);
    defer db.close();
    var clock: FakeClock = .{ .wall = 1767323100000 };
    var s = try lesson_store.open(db, null, testing.io, top, lesson_mod.DEFAULT_DIR, null);
    const saved = (try lesson_store.write(arena, &s, .{
        .topic = "render",
        .title = "Atlas overflow",
        .symptom = "quokka renderer glyph atlas overflowed beyond texture bounds",
        .cause = "the atlas never grows",
        .fix = "grow the atlas",
        .cites = &.{"src/a.zig"},
        .set = .initMany(&.{ .topic, .title, .symptom, .cause, .fix, .cites }),
    }, clock.wall)).saved;

    // Session without `focus`: folded() must still reset lesson_hints seen state.
    var note_sources: NoteSources = .{
        .project_hints = .{ .io = testing.io, .root = top },
        .lesson_hints = .init(testing.allocator, testing.io, clock.clock(), db, top),
    };
    defer note_sources.deinit();
    try testing.expect(note_sources.focus == null);
    const agent_sources = note_sources.sources();
    const fail_call: notes.Call = .{
        .name = "bash",
        .args_json = "{}",
        .text = "error: quokka renderer glyph atlas overflowed beyond texture\n",
        .is_error = true,
    };
    const want = try Hints.line(arena, saved.id, clock.wall, "Atlas overflow", "grow the atlas");
    try testing.expectEqualStrings(
        want,
        try agent_sources.vtable.lesson(agent_sources.context, arena, fail_call),
    );
    // Repeat before fold does not spam.
    try testing.expectEqualStrings(
        "",
        try agent_sources.vtable.lesson(agent_sources.context, arena, fail_call),
    );
    try testing.expect(note_sources.lesson_hints.loaded);
    // Context fold resets seen state while keeping signature cache loaded.
    agent_sources.vtable.folded(agent_sources.context);
    try testing.expect(note_sources.lesson_hints.loaded);
    // Same failure after fold resurfaces the lesson.
    try testing.expectEqualStrings(
        want,
        try agent_sources.vtable.lesson(agent_sources.context, arena, fail_call),
    );
}

test "note sources: fold_plan and backend ledger_source surface active plan and step" {
    var refusal: store.Refusal = .{};
    var db = try store.open(.project, ":memory:", .read_write, &refusal);
    defer db.close();
    var planner_db = try store.open(.planner, ":memory:", .read_write, &refusal);
    defer planner_db.close();
    var clock: FakeClock = .{ .wall = 10_000 };
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    _ = (try planner.create(planner_db, "/proj", "s_1", "Keep goals intact", "", &.{
        .{ .title = "Step one", .who = "yw_child_1", .accept = &.{"all tests pass"} },
        .{ .title = "Step two" },
    }, 100)).ok;

    // Main session gets full active plan in fold_plan and backend ledger_source.
    var main_ns: NoteSources = .{
        .project_hints = .{ .io = testing.io, .root = "/nowhere" },
        .lesson_hints = .init(testing.allocator, testing.io, clock.clock(), null, "/nowhere"),
        .subagents = .init(testing.allocator, testing.io, clock.clock(), db, planner_db, "sup:s_1"),
    };
    defer main_ns.deinit();
    const main_src = main_ns.sources();
    const main_plan = try main_src.vtable.fold_plan(main_src.context, arena);
    try testing.expect(std.mem.find(u8, main_plan, "Keep goals intact") != null);
    try testing.expect(std.mem.find(u8, main_plan, "Remaining: 2 open step(s)") != null);
    const backend_ls = main_ns.ledger_source();
    const backend_state = try backend_ls.read_fn(backend_ls.context, arena);
    try testing.expect(std.mem.find(u8, backend_state, "Keep goals intact") != null);

    // Subagent assigned to step 1 gets its step + criteria in fold_plan.
    var child_ns: NoteSources = .{
        .project_hints = .{ .io = testing.io, .root = "/nowhere" },
        .lesson_hints = .init(testing.allocator, testing.io, clock.clock(), null, "/nowhere"),
        .subagents = .init(
            testing.allocator,
            testing.io,
            clock.clock(),
            db,
            planner_db,
            "yw_child_1",
        ),
    };
    defer child_ns.deinit();
    const child_src = child_ns.sources();
    const child_plan = try child_src.vtable.fold_plan(child_src.context, arena);
    try testing.expect(std.mem.find(u8, child_plan, "1. Step one") != null);
    try testing.expect(std.mem.find(u8, child_plan, "all tests pass") != null);
    try testing.expect(std.mem.find(u8, child_plan, "2. Step two") == null);
}
