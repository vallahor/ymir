//! The plan progress of a run's end notice: the plan steps its parent must act on (blocked,
//! unowned or remaining), one line each, from the run's own plan step and the newest plan the
//! run made. Empty when there is none: the parent reads the rest with plan show. It reads
//! planner.db in one read transaction and changes nothing.

const std = @import("std");
const assert = std.debug.assert;
const planner = @import("planner.zig");
const Run = @import("run.zig").Run;

pub const Error = planner.Error;

/// Step lines of one plan at most. A plan has fewer steps, so no step line is left out.
const STEPS_MAX = 11;
/// Characters of a title or a reason kept; a longer one ends with "…".
const LINE_CHARS_MAX = 300;

comptime {
    assert(planner.PLAN_STEPS_MAX <= STEPS_MAX);
}

/// The one authority rule that the parent's guidance does not state.
const AUTHORITY = "\nThis snapshot is status: it authorizes no restart or resend by itself; " ++
    "your task decides whether to resume this subagent.";

/// The snapshot of `run`'s plans, in `arena`; empty: no step to show, or `run` did not end.
pub fn terminal_text(arena: std.mem.Allocator, db: planner.Db, run: *const Run) Error![]const u8 {
    if (!run.state.terminal() or run.ended_ms <= 0) return "";
    db.lock();
    db.exec("BEGIN") catch |err| {
        db.unlock();
        return err;
    };
    defer db.rollback();
    const own = try latest_created(db, run.id);
    var out: std.Io.Writer.Allocating = .init(arena);
    if (run.plan != 0 and run.step > 0) {
        if (try planner.load(db, arena, run.plan)) |plan| {
            scope_write(&out, &plan, run.step, run.id) catch return error.OutOfMemory;
        }
    }
    if (own != 0 and own != run.plan) {
        if (try planner.load(db, arena, own)) |plan| {
            scope_write(&out, &plan, 0, run.id) catch return error.OutOfMemory;
        }
    }
    if (out.written().len == 0) return "";
    out.writer.writeAll(AUTHORITY) catch return error.OutOfMemory;
    return out.written();
}

/// The newest plan that the session `session` made, also an ended one; 0: none.
fn latest_created(db: planner.Db, session: []const u8) Error!i64 {
    if (session.len == 0) return 0;
    var statement = try db.prepare(
        "SELECT id FROM plan WHERE session = ?1 ORDER BY id DESC LIMIT 1",
    );
    defer statement.finalize();
    try statement.bind_text(1, session);
    if (!try statement.step()) return 0;
    return statement.column_int(0);
}

/// The lines of the open steps of `plan`: only step `step` when it is not 0.
fn scope_write(
    out: *std.Io.Writer.Allocating,
    plan: *const planner.Plan,
    step: u32,
    subagent: []const u8,
) std.Io.Writer.Error!void {
    if (plan.state != .open) return;
    const w = &out.writer;
    for (plan.steps) |s| {
        if (step > 0 and s.n != step) continue;
        var pending: u32 = 0;
        var failed: u32 = 0;
        for (s.criteria) |criterion| {
            if (criterion.pass) |pass| {
                if (!pass) failed += 1;
            } else pending += 1;
        }
        if (s.state == .skipped) continue;
        if (s.state == .done and pending == 0 and failed == 0) continue;
        const other = s.who.len != 0 and !std.mem.eql(u8, s.who, subagent);
        // Reassigned: its new owner reports it.
        if (step > 0 and other) continue;
        if (out.written().len > 0) try w.writeByte('\n');
        try w.print("P{d}.{d} ", .{ plan.id, s.n });
        try first_line_write(w, s.title);
        try w.print(": {s}", .{state_text(s.state)});
        if (s.state == .blocked) {
            const why = if (s.brief.len != 0) s.brief else s.notes;
            if (has_line(why)) {
                try w.writeAll(" (");
                try first_line_write(w, why);
                try w.writeByte(')');
            }
        }
        if (s.who.len == 0 and step == 0) {
            try w.writeAll("; unowned");
        } else if (other) try w.print("; owner {s}", .{s.who});
        if (pending > 0 or failed > 0) {
            try w.print("; acceptance {d} unchecked, {d} failed", .{ pending, failed });
        }
        if (s.needs.len > 0) {
            try w.writeAll("; ");
            try links_write(w, plan, &s);
        }
    }
}

fn state_text(state: planner.StepState) []const u8 {
    return switch (state) {
        .todo => "pending",
        .active => "incomplete",
        .done => "done, acceptance open",
        .skipped => "skipped",
        .blocked => "blocked",
    };
}

/// "needs 1, 2 · uses 3 (ask yw_1)": a step's links, with who to ask about what it builds on.
fn links_write(
    w: *std.Io.Writer,
    plan: *const planner.Plan,
    s: *const planner.Step,
) std.Io.Writer.Error!void {
    for (s.needs, 0..) |b, i| {
        try w.writeAll(if (i == 0) "needs " else ", ");
        try w.print("{d}", .{b});
    }
    for (s.uses, 0..) |b, i| {
        if (i == 0) {
            try w.writeAll(if (s.needs.len > 0) " · uses " else "uses ");
        } else try w.writeAll(", ");
        try w.print("{d}", .{b});
        if (b >= 1 and b <= plan.steps.len) {
            const who = plan.steps[b - 1].who;
            if (who.len != 0) try w.print(" (ask {s})", .{who});
        }
    }
}

const SPACE = " \t\r\n\x0b\x0c";

/// The text has a line that `first_line_write` shows.
fn has_line(text: []const u8) bool {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimStart(u8, std.mem.trim(u8, raw, SPACE), "#*> ");
        if (line.len != 0) return true;
    }
    return false;
}

/// The first non-empty line of `text` without its leading "#*> ", at most `LINE_CHARS_MAX`
/// characters; a longer line is cut and ends with "…".
fn first_line_write(w: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimStart(u8, std.mem.trim(u8, raw, SPACE), "#*> ");
        if (line.len == 0) continue;
        var chars: u32 = 0;
        var at: usize = 0;
        while (at < line.len) : (chars += 1) {
            if (chars == LINE_CHARS_MAX) {
                try w.print("{s}…", .{line[0..at]});
                return;
            }
            const size = std.unicode.utf8ByteSequenceLength(line[at]) catch 1;
            at = @min(line.len, at + size);
        }
        try w.writeAll(line);
        return;
    }
}

const testing = std.testing;
const store = @import("../store/store.zig");

test "progress: the open steps of the run's step and of its own plan, one line each" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [256]u8 = undefined;
    const path = try std.mem.printSentinel(
        &buffer,
        ".zig-cache/tmp/{s}/planner.db",
        .{&tmp.sub_path},
        0,
    );
    var refusal: store.Refusal = .{};
    var db = try store.open(.planner, path, .read_write, &refusal);
    defer db.close();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The parent's plan: the run owns step 1, which it blocked.
    const parent_plan = (try planner.create(db, "/p", "s1", "Parser", "", &.{
        .{ .title = "## Build the parser\nmore", .who = "yw_w", .accept = &.{"tests pass"} },
        .{ .title = "Other", .who = "yw_o" },
    }, 10)).ok;
    _ = try planner.set_step(db, arena, parent_plan, 1, .{
        .state = .blocked,
        .brief = "\nno key",
    }, 20);
    // The run's own plan: an unowned step, a step of another subagent with its links.
    const own_plan = (try planner.create(db, "/p", "yw_w", "Docs", "", &.{
        .{ .title = "Write docs", .who = "yw_x" },
        .{ .title = "Review", .who = "yw_r", .needs = &.{1} },
        .{ .title = "Ship" },
    }, 30)).ok;
    _ = try planner.set_step(db, arena, own_plan, 3, .{ .uses = &.{ 1, 2 } }, 40);
    _ = try planner.set_step(db, arena, own_plan, 2, .{ .uses = &.{1} }, 40);
    var run: Run = .{ .id = "yw_w", .state = .done, .ended_ms = 50 };
    run.plan = parent_plan;
    run.step = 1;
    const want = try arena.print(
        "P{d}.1 Build the parser: blocked (no key); acceptance 1 unchecked, 0 failed\n" ++
            "P{d}.1 Write docs: incomplete; owner yw_x\n" ++
            "P{d}.2 Review: pending; owner yw_r; needs 1 · uses 1 (ask yw_x)\n" ++
            "P{d}.3 Ship: pending; unowned" ++ AUTHORITY,
        .{ parent_plan, own_plan, own_plan, own_plan },
    );
    try testing.expectEqualStrings(want, try terminal_text(arena, db, &run));
    // A run that has not ended shows nothing; a run with no plan shows nothing.
    run.state = .running;
    try testing.expectEqualStrings("", try terminal_text(arena, db, &run));
    var other: Run = .{ .id = "yw_n", .state = .done, .ended_ms = 50 };
    try testing.expectEqualStrings("", try terminal_text(arena, db, &other));
}

test "progress: a long first line is cut at 300 characters" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const char = "é";
    var long: [char.len * (LINE_CHARS_MAX + 1)]u8 = undefined;
    for (0..LINE_CHARS_MAX + 1) |i| @memcpy(long[i * char.len ..][0..char.len], char);
    try first_line_write(&out.writer, &long);
    const kept = long[0 .. char.len * LINE_CHARS_MAX];
    try testing.expectEqualStrings(kept, out.written()[0..kept.len]);
    try testing.expectEqualStrings("…", out.written()[kept.len..]);
}
