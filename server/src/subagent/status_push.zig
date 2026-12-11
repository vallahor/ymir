//! The pushed status of an agent's subagents: the last result of a batch gets one
//! "[ymir status]" line per live child whose status changed since the last push (its run
//! state, what it waits for, its limit hold, its plan step, an unanswered call to this agent,
//! idle too long). A child seen for the first time gets no line: its start told it. An ended
//! child gets none: its end mail tells it.
//!
//! The push state of one agent.

const Push = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const db_module = @import("db.zig");
const planner = @import("planner.zig");
const Run = @import("run.zig").Run;
const Status = @import("status.zig");

const Db = db_module.Db;

gpa: Allocator,
/// The agent: its run id, or `sup:<session>`.
me: []const u8,
/// Wall ms of the last read; null: none yet.
pushed_at_ms: ?i64 = null,
/// The signature of each live child at the last push; the keys are owned.
pushed: std.StringHashMapUnmanaged(u64) = .empty,

pub const Error = db_module.Error || planner.Error;

/// A push reads the rows at most this often.
pub const PUSH_MS: i64 = 2000;
/// Lines per push; past them one line counts the rest.
pub const PUSH_LINES: u32 = 6;
/// Bytes per line at most.
pub const LINE_MAX: usize = 200;
/// A running child that was not heard from this long is idle.
pub const IDLE_MS: i64 = 5 * 60 * 1000;
const MS_PER_MIN: i64 = 60 * 1000;
const RUN_ID_PREFIX = "yw_";
const RUN_ID_HEX = 16;
const SHORT_HEX = 6;

/// One child's status as shown, and the facts it compares between pushes.
pub const Child = struct { text: []const u8, signature: u64 };

/// The status of `run`: `step` its plan step's state (null: no step), `open_call` the id of
/// its unanswered call to this agent (0: none).
pub fn child_status(
    arena: Allocator,
    run: *const Run,
    step: ?planner.StepState,
    open_call: i64,
    now_ms: i64,
) Allocator.Error!Child {
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(arena, @tagName(run.state));
    if (run.state == .sleeping) switch (run.wait_kind) {
        .none => {},
        .reply => try text.print(arena, " · waits for the answer to #{s}", .{run.wait_arg}),
        else => |kind| {
            try text.print(arena, " · waits for {t}", .{kind});
            if (run.wait_arg.len > 0) try text.print(arena, " {s}", .{run.wait_arg});
        },
    };
    if (run.state == .queued and
        run.held != .none) try text.print(arena, " · held by the {t} limit", .{run.held});
    if (step) |state| {
        if (state != .active) try text.print(arena, " · step {d} {t}", .{ run.step, state });
    }
    if (open_call != 0) try text.print(
        arena,
        " · asks you #{d}: msg{{reply={d}, text=\"...\"}}",
        .{ open_call, open_call },
    );
    const idle = run.state == .running and (run.stalled or (run.heard_ms > 0 and
        now_ms - run.heard_ms > IDLE_MS));
    const long = run.state == .running and run.long_running;
    if (long) {
        try text.print(arena, " · long running · {s}", .{run.tool_name});
        if (run.tool_call.len > 0) try text.print(arena, " ({s})", .{run.tool_call});
        const minutes = @divFloor(@max(now_ms - run.tool_since_ms, 0), MS_PER_MIN);
        try text.print(arena, " · {d} min · ", .{minutes});
        var check_buffer: [64]u8 = undefined;
        var check: std.Io.Writer = .fixed(&check_buffer);
        Status.write_long_check(&check, run) catch unreachable; // 64 bytes fit each text
        try text.appendSlice(arena, check.buffered());
    } else if (idle) {
        if (run.heard_ms > 0) {
            try text.print(
                arena,
                " · idle {d} min",
                .{@divFloor(@max(now_ms - run.heard_ms, 0), MS_PER_MIN)},
            );
        } else {
            try text.appendSlice(arena, " · idle");
        }
    }
    var hasher: std.hash.Wyhash = .init(0);
    for ([_][]const u8{
        @tagName(run.state),
        @tagName(run.wait_kind),
        run.wait_arg,
        @tagName(run.held),
        if (step) |state| @tagName(state) else "-",
    }) |part| {
        hasher.update(part);
        hasher.update("|");
    }
    hasher.update(std.mem.asBytes(&open_call));
    hasher.update(&.{@intFromBool(idle)});
    const check = @backingInt(run.long_check);
    hasher.update(&.{ @intFromBool(long), check, @backingInt(run.long_wait) });
    return .{ .text = text.items, .signature = hasher.final() };
}

/// A run id `yw_` and 16 hex digits as shown: `yw_` and its first 6 digits. Other ids as they are.
pub fn short_id(id: []const u8) []const u8 {
    if (id.len != RUN_ID_PREFIX.len + RUN_ID_HEX or
        !std.mem.startsWith(u8, id, RUN_ID_PREFIX)) return id;
    for (id[RUN_ID_PREFIX.len..]) |c| {
        if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return id;
    }
    return id[0 .. RUN_ID_PREFIX.len + SHORT_HEX];
}

/// The longest head of `text` within `max` bytes that does not split a UTF-8 sequence.
pub fn clip_utf8(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var n = max;
    while (n > 0 and text[n] & 0xC0 == 0x80) n -= 1;
    return text[0..n];
}

/// "[ymir status] name (short id): text", cut at LINE_MAX bytes with "…".
fn status_line(arena: Allocator, run: *const Run, text: []const u8) Allocator.Error![]const u8 {
    const short = short_id(run.id);
    const line = if (run.name.len == 0 or std.mem.eql(u8, run.name, short))
        try arena.print("[ymir status] {s}: {s}", .{ short, text })
    else
        try arena.print("[ymir status] {s} ({s}): {s}", .{ run.name, short, text });
    if (line.len <= LINE_MAX) return line;
    return arena.print("{s}…", .{clip_utf8(line, LINE_MAX)});
}

/// The live children of `me` (its run id, or `sup:<session>`), in creation order. In `arena`.
fn children(arena: Allocator, db: Db, me: []const u8) Error![]const Run {
    var out: std.ArrayList(Run) = .empty;
    for (try db_module.run_load(db, arena, true)) |run| {
        if (run.state.live() and std.mem.eql(u8, run.parent, me)) try out.append(arena, run);
    }
    return out.items;
}

/// The subagents of `me` that are queued, run or sleep.
pub fn live_children(arena: Allocator, db: Db, me: []const u8) Error!u32 {
    return @intCast((try children(arena, db, me)).len);
}

fn open_call_of(calls: []const db_module.OpenCall, id: []const u8) i64 {
    for (calls) |call| {
        if (std.mem.eql(u8, call.sender, id)) return call.id;
    }
    return 0;
}

/// The state of `run`'s plan step; null: no step, no planner.db, or no such plan or step.
/// `plans` keeps each plan read in this push.
fn step_of(
    arena: Allocator,
    planner_db: ?Db,
    plans: *std.AutoHashMapUnmanaged(i64, ?planner.Plan),
    run: *const Run,
) Error!?planner.StepState {
    const db = planner_db orelse return null;
    if (run.plan == 0 or run.step == 0) return null;
    const slot = try plans.getOrPut(arena, run.plan);
    if (!slot.found_existing) slot.value_ptr.* = try planner.load(db, arena, run.plan);
    const plan = slot.value_ptr.* orelse return null;
    if (run.step > plan.steps.len) return null;
    return plan.steps[run.step - 1].state;
}

pub fn deinit(push: *Push) void {
    var keys = push.pushed.keyIterator();
    while (keys.next()) |key| push.gpa.free(key.*);
    push.pushed.deinit(push.gpa);
    push.* = undefined;
}

/// The status lines of the children that changed since the last push; "" when none
/// changed or the last read is less than PUSH_MS ago.
pub fn lines(push: *Push, arena: Allocator, db: Db, planner_db: ?Db, now_ms: i64) Error![]const u8 {
    if (push.pushed_at_ms) |at| {
        if (now_ms - at < PUSH_MS) return "";
    }
    push.pushed_at_ms = now_ms;
    const runs = try children(arena, db, push.me);
    if (runs.len == 0 and push.pushed.count() == 0) return "";
    const calls = try db_module.calls_open(db, arena, push.me);
    var plans: std.AutoHashMapUnmanaged(i64, ?planner.Plan) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var out: std.ArrayList(u8) = .empty;
    var shown: u32 = 0;
    var more: u32 = 0;
    for (runs) |*run| {
        try seen.put(arena, run.id, {});
        const child = try child_status(
            arena,
            run,
            try step_of(arena, planner_db, &plans, run),
            open_call_of(calls, run.id),
            now_ms,
        );
        const slot = try push.pushed.getOrPut(push.gpa, run.id);
        if (!slot.found_existing) {
            slot.key_ptr.* = push.gpa.dupe(u8, run.id) catch |err| {
                _ = push.pushed.remove(run.id);
                return err;
            };
            slot.value_ptr.* = child.signature;
            continue;
        }
        if (slot.value_ptr.* == child.signature) continue;
        slot.value_ptr.* = child.signature;
        if (shown == PUSH_LINES) {
            more += 1;
            continue;
        }
        shown += 1;
        if (out.items.len > 0) try out.append(arena, '\n');
        try out.appendSlice(arena, try status_line(arena, run, child.text));
    }
    var gone: std.ArrayList([]const u8) = .empty;
    var keys = push.pushed.keyIterator();
    while (keys.next()) |key| {
        if (!seen.contains(key.*)) try gone.append(arena, key.*);
    }
    for (gone.items) |key| {
        _ = push.pushed.remove(key);
        push.gpa.free(key);
    }
    if (more > 0) {
        if (out.items.len > 0) try out.append(arena, '\n');
        try out.print(arena, "[ymir status] {d} more changed: subagent.list{{}}", .{more});
    }
    return out.items;
}

// ---- tests --------------------------------------------------------------------------------

const testing = std.testing;
const store = @import("../store/store.zig");

const ME = "sup:s_1";

fn open_memory(kind: store.Kind) !Db {
    var refusal: store.Refusal = .{};
    return store.open(kind, ":memory:", .read_write, &refusal);
}

fn put(db: Db, run: Run) !void {
    try db_module.run_put(db, testing.allocator, &run, "s_1", null);
}

test "status push: a child seen first gets no line, a change one line, no change none" {
    var db = try open_memory(.project);
    defer db.close();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var push: Push = .{ .gpa = testing.allocator, .me = ME };
    defer push.deinit();
    try put(db, .{ .id = "yw_0123456789abcdef", .parent = ME, .name = "fixer", .state = .running });
    // Another agent's child is not this agent's.
    try put(db, .{ .id = "yw_b", .parent = "sup:s_2", .state = .running });
    try testing.expectEqualStrings("", try push.lines(arena, db, null, 10_000));
    try put(db, .{
        .id = "yw_0123456789abcdef",
        .parent = ME,
        .name = "fixer",
        .state = .sleeping,
        .wait_kind = .reply,
        .wait_arg = "7",
    });
    // Too soon after the last read.
    try testing.expectEqualStrings("", try push.lines(arena, db, null, 10_000 + PUSH_MS - 1));
    try testing.expectEqualStrings(
        "[ymir status] fixer (yw_012345): sleeping · waits for the answer to #7",
        try push.lines(arena, db, null, 20_000),
    );
    try testing.expectEqualStrings("", try push.lines(arena, db, null, 30_000));
}

// reference: src/agent_core/status_push_test.odin:12
test "status push: the step, the hold, the call to this agent and idle are in the text" {
    var db = try open_memory(.project);
    defer db.close();
    var planner_db = try open_memory(.planner);
    defer planner_db.close();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const plan = (try planner.create(
        planner_db,
        "/p",
        "s_1",
        "Plan",
        "",
        &.{ .{ .title = "a" }, .{ .title = "b" } },
        10,
    )).ok;
    var push: Push = .{ .gpa = testing.allocator, .me = ME };
    defer push.deinit();
    try put(
        db,
        .{ .id = "yw_s", .parent = ME, .state = .running, .plan = plan, .step = 2, .heard_ms = 1 },
    );
    try put(db, .{ .id = "yw_q", .parent = ME, .state = .queued });
    _ = try push.lines(arena, db, planner_db, 1000);
    const now = 1 + IDLE_MS + 3 * MS_PER_MIN;
    try put(db, .{ .id = "yw_q", .parent = ME, .state = .queued, .held = .session });
    const call = try db_module.mail_send(
        db,
        .{
            .event_kind = .call,
            .priority = .interrupt,
            .sender = "yw_s",
            .recipient = ME,
            .text = "which one?",
            .call = true,
        },
        5,
    );
    const want = try arena.print("[ymir status] yw_q: queued · held by the session limit\n" ++
        "[ymir status] yw_s: running · step 2 todo · asks you #{d}: " ++
        "msg{{reply={d}, text=\"...\"}} · idle 8 min", .{ call, call });
    try testing.expectEqualStrings(want, try push.lines(arena, db, planner_db, now));
}

test "status push: past the lines of one push one line counts the rest; an ended child goes" {
    var db = try open_memory(.project);
    defer db.close();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var push: Push = .{ .gpa = testing.allocator, .me = ME };
    defer push.deinit();
    const ids = [_][]const u8{ "yw_1", "yw_2", "yw_3", "yw_4", "yw_5", "yw_6", "yw_7", "yw_8" };
    for (ids) |id| try put(db, .{ .id = id, .parent = ME, .state = .running });
    _ = try push.lines(arena, db, null, 0);
    for (ids) |id| try put(db, .{ .id = id, .parent = ME, .state = .sleeping });
    const text = try push.lines(arena, db, null, PUSH_MS);
    try testing.expectEqual(PUSH_LINES + 1, std.mem.count(u8, text, "\n") + 1);
    try testing.expect(std.mem.endsWith(
        u8,
        text,
        "\n[ymir status] 2 more changed: subagent.list{}",
    ));
    // An ended child gets no line and leaves the push state.
    try put(db, .{ .id = "yw_1", .parent = ME, .state = .done });
    try testing.expectEqualStrings("", try push.lines(arena, db, null, 2 * PUSH_MS));
    try testing.expectEqual(ids.len - 1, push.pushed.count());
    try testing.expectEqual(ids.len - 1, try live_children(arena, db, ME));
}

test "status push: a long line is cut at a character boundary; a run id is shown short" {
    try testing.expectEqualStrings("yw_0123ab", short_id("yw_0123abcdef456789"));
    try testing.expectEqualStrings("yw_0123abcdef45678Z", short_id("yw_0123abcdef45678Z"));
    try testing.expectEqualStrings("fixer", short_id("fixer"));
    try testing.expectEqualStrings("ab", clip_utf8("ab\xc3\xa9", 3));
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const long: [300]u8 = @splat('x');
    const line = try status_line(arena_state.allocator(), &.{ .id = "yw_1" }, &long);
    try testing.expectEqual(LINE_MAX + "…".len, line.len);
    try testing.expect(std.mem.endsWith(u8, line, "x…"));
}

// no reference test: approved difference,
// docs/lessons/decision/a-long-tool-call-puts-a-subagent-in-a-long-running-state-that-t.md
test "status push: a long running call shows its tool, its time and its last check" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const since = 1_000;
    var run: Run = .{
        .id = "yw_l",
        .state = .running,
        .heard_ms = since,
        .tool_name = "bash",
        .tool_call = "zig build test",
        .tool_since_ms = since,
        .long_running = true,
        .long_check = .progress,
    };
    const now = since + 7 * MS_PER_MIN;
    const progress = try child_status(arena, &run, null, 0, now);
    try testing.expectEqualStrings("[ymir status] yw_l: running · long running · bash " ++
        "(zig build test) · 7 min · progress", try status_line(arena, &run, progress.text));
    run.long_check = .waiting;
    run.long_wait = .slot;
    try testing.expectEqualStrings("running · long running · bash (zig build test) · " ++
        "7 min · waits for build slot", (try child_status(arena, &run, null, 0, now)).text);
    run.long_wait = .disk;
    try testing.expectEqualStrings("running · long running · bash (zig build test) · " ++
        "7 min · waits for disk", (try child_status(arena, &run, null, 0, now)).text);
    run.long_check = .no_progress;
    run.long_progress_ms = (14 * 60 + 5) * MS_PER_MIN;
    const quiet = try child_status(arena, &run, null, 0, now);
    try testing.expectEqualStrings("running · long running · bash (zig build test) · " ++
        "7 min · no progress since 14:05 UTC", quiet.text);
    try testing.expect(quiet.signature != progress.signature);
    // The subagent status says the same.
    var buffer: [160]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try Status.write_text(&w, &run, Status.status_of(&run, .{}));
    try testing.expectEqualStrings("running: long_running (bash zig build test · no progress " ++
        "since 14:05 UTC)", w.buffered());
}
