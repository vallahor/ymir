//! Finished-turn folding: collapses a completed turn's work (tool calls, reasoning, interim
//! assistant commentary) behind one "Show Work" row above the turn's final answer.

const std = @import("std");
const ymir_client = @import("ymir_client");
const plan_view = @import("plan_view.zig");
const replies = @import("turn_fold_replies.zig");
const tool_row = @import("tool_row.zig");

const timeline_file = ymir_client.timeline;
const Timeline = timeline_file.Timeline;
const RowView = timeline_file.RowView;
const wire = ymir_client.wire;
const assert = std.debug.assert;

/// Maximum rows supported in a single fold pass (matches `timeline.ROWS_MAX`).
pub const ROWS_MAX: u32 = timeline_file.ROWS_MAX;
/// Maximum formatted bytes for `format_duration`.
pub const DURATION_BYTES_MAX: usize = 32;
/// Maximum entries inspected by the reply retention selector per turn segment.
pub const SEGMENT_ENTRIES_MAX: usize = 1024;

/// First and last message timestamp (ms since epoch) of a turn; 0 means unknown.
pub const TurnTime = struct {
    start: i64 = 0,
    end: i64 = 0,
};

/// Fold state for one timeline row.
pub const Fold = struct {
    /// Folded away behind the turn's head row.
    hidden: bool = false,
    /// The turn's final answer: draws the "Show Work" row above itself.
    head: bool = false,
    /// On a head row: true when the fold is closed.
    folded: bool = false,
    /// True on a work row inside a turn fold the user opened (shown directly, not regrouped).
    unfolded: bool = false,
    /// True on the last settled blank assistant message when a turn has no real reply.
    empty_response: bool = false,
    /// 1-based turn index; 0 means before the first prompt.
    turn: u32 = 0,
    /// On a head row: turn duration in milliseconds (0 when unknown).
    dur_ms: i64 = 0,
    /// On a head row: failed tool calls hidden in the turn's work.
    failed: u32 = 0,
    /// On a head row: the turn's prompt or wake boundary row index.
    first: u32 = 0,
    /// On a head row: unique files edited or written (excluding failed calls).
    files: u32 = 0,
    /// On a head row: added lines summed across successful edits and writes.
    add: u32 = 0,
    /// On a head row: deleted lines summed across successful edits and writes.
    del: u32 = 0,
    /// On a head row: bash commands run (excluding read/search/list forms and `!cmd`).
    cmds: u32 = 0,
};

/// Set of expanded turn folds, keyed by the head's turn boundary (`first`) or 1-based turn.
pub const OpenSet = std.bit_set.Static(ROWS_MAX);

/// Computes fold metadata for `out[from..]` where `out.len == timeline.row_count()`.
/// `from` is 0 or a non-steer user prompt row; `open` marks turns opened by the user (keyed by
/// the turn's 1-based `turn` index).
pub fn compute_into(
    timeline: *const Timeline,
    live: bool,
    turn_seen: bool,
    open: *const OpenSet,
    out: []Fold,
    from: u32,
) void {
    const count = timeline.row_count();
    assert(out.len == count);
    assert(from <= count);
    if (count == 0 or from == count) return;
    assert(from == 0 or is_user_prompt(timeline.row(from)));

    const last_prompt = last_user_prompt(timeline);
    var turn: u32 = if (from > 0) out[from].turn -| 1 else 0;
    var first: ?u32 = null;
    var turn_first: ?u32 = null;
    @memset(out[from..], .{});

    const running = live and turn_seen;
    var i: u32 = from;
    while (i < count) : (i += 1) {
        const row = timeline.row(i);
        if (is_user_prompt(row)) {
            if (first) |seg_first| {
                const is_live_turn = running and turn_first == last_prompt;
                if (!is_live_turn) {
                    const dur_ms = turn_duration_ms(timeline, turn_first.?, i);
                    fold_segment(timeline, out, seg_first, i, dur_ms, is_open(open, turn));
                }
            }
            turn += 1;
            first = i;
            turn_first = i;
        } else if (first != null and is_wake(row) and starts_run(timeline, i)) {
            const is_live_turn = running and turn_first == last_prompt;
            if (!is_live_turn) {
                const dur_ms = turn_duration_ms(timeline, turn_first.?, turn_end(timeline, i));
                fold_segment(timeline, out, first.?, i, dur_ms, is_open(open, turn));
            }
            first = i;
        }
        out[i].turn = turn;
    }
    if (first) |seg_first| {
        const is_live_turn = running and turn_first == last_prompt;
        if (!is_live_turn) {
            const dur_ms = turn_duration_ms(timeline, turn_first.?, count);
            fold_segment(timeline, out, seg_first, count, dur_ms, is_open(open, turn));
        }
    }
}

/// Keeps turns with failed tools, notices (including `x-ymir/notice` automatic rows), mid-turn
/// user steers, subagents, visible comm/plan tools, or a live group the user opened out of the turn
/// fold so their answers, groups, and failures stay directly visible (reference:
/// a0301b53d:src/gui/app_compact_live.odin:81-83, 121-122; src/agent/fold.odin:53-59). Normal
/// finished turns keep their turn fold summary row. A settled blank reply stays dropped and
/// "(empty response)" stays (user decision turn-fold-keeps-real-replies-visible).
/// `from` is 0 or a user prompt: the turns before its own keep their folds.
pub fn clear_tool_turns(
    timeline: *const Timeline,
    out: []Fold,
    groups_open: *const OpenSet,
    from: u32,
) void {
    const count = timeline.row_count();
    assert(out.len == count);
    assert(from <= count);
    var turns: OpenSet = .empty;
    for (out[from..], from..) |fold, index| {
        const row = timeline.row(@intCast(index));
        const open_group = index < ROWS_MAX and groups_open.isSet(index);
        const marks = open_group or is_failed_tool(row) or switch (row.kind) {
            .subagent, .notice => true,
            .user_message => row.automatic or row.steer,
            .tool_call => tool_row.is_visible_comm_tool(row.title) or
                plan_view.is_plan_tool(row.title),
            else => false,
        };
        if (marks and fold.turn < ROWS_MAX) turns.set(fold.turn);
    }
    for (out[from..], from..) |*fold, index| {
        if (fold.turn >= ROWS_MAX or !turns.isSet(fold.turn)) continue;
        const blank = is_settled_blank_reply(timeline.row(@intCast(index)));
        fold.* = .{
            .turn = fold.turn,
            .hidden = fold.hidden and blank,
            .empty_response = fold.empty_response,
        };
    }
}

/// Formats a millisecond duration as "<1s", "45s", "15m 50s", or "1h 2m".
pub fn format_duration(buffer: *[DURATION_BYTES_MAX]u8, ms: i64) []const u8 {
    if (ms < 1000) return "<1s";
    const sec: u64 = @intCast(@divTrunc(ms, 1000));
    var w: std.Io.Writer = .fixed(buffer);
    if (sec < 60) {
        w.print("{d}s", .{sec}) catch unreachable;
    } else if (sec < 3600) {
        w.print("{d}m {d}s", .{ sec / 60, sec % 60 }) catch unreachable;
    } else {
        w.print("{d}h {d}m", .{ sec / 3600, (sec / 60) % 60 }) catch unreachable;
    }
    return w.buffered();
}

fn is_open(open: *const OpenSet, turn: u32) bool {
    return turn < ROWS_MAX and open.isSet(turn);
}

/// A non-steer, non-automatic user message starts a new turn.
pub fn is_user_prompt(row: RowView) bool {
    return row.kind == .user_message and !row.steer and !row.automatic;
}

/// Messages that can wake the agent without a user prompt.
pub fn is_wake(row: RowView) bool {
    return switch (row.kind) {
        .notice, .mail, .@"x-ymir/custom" => true,
        .user_message => row.automatic,
        else => false,
    };
}

fn starts_run(timeline: *const Timeline, from: u32) bool {
    const count = timeline.row_count();
    var j: u32 = from + 1;
    while (j < count) : (j += 1) {
        const row = timeline.row(j);
        if (row.kind == .agent_message) return true;
        if (is_user_prompt(row)) return false;
    }
    return false;
}

/// The user prompt that starts the turn of row `index`; 0 before the first prompt.
pub fn turn_start(timeline: *const Timeline, index: u32) u32 {
    assert(index < timeline.row_count());
    var i: u32 = index + 1;
    while (i > 0) {
        i -= 1;
        if (is_user_prompt(timeline.row(i))) return i;
    }
    return 0;
}

fn last_user_prompt(timeline: *const Timeline) ?u32 {
    var i: u32 = timeline.row_count();
    while (i > 0) {
        i -= 1;
        if (is_user_prompt(timeline.row(i))) return i;
    }
    return null;
}

fn turn_end(timeline: *const Timeline, from: u32) u32 {
    const count = timeline.row_count();
    var j: u32 = from + 1;
    while (j < count) : (j += 1) {
        if (is_user_prompt(timeline.row(j))) return j;
    }
    return count;
}

fn turn_duration_ms(timeline: *const Timeline, start: u32, end: u32) i64 {
    var first_ms: i64 = 0;
    var last_ms: i64 = 0;
    var i: u32 = start;
    while (i < end) : (i += 1) {
        const at_s = timeline.row(i).at_s orelse continue;
        if (at_s <= 0) continue;
        const ms = at_s *| 1000;
        if (i == start or first_ms == 0) first_ms = ms;
        last_ms = @max(last_ms, ms);
    }
    if (first_ms <= 0 or last_ms <= first_ms) return 0;
    return last_ms - first_ms;
}

fn is_work_item(row: RowView) bool {
    return switch (row.kind) {
        .tool_call, .file_change, .reasoning => true,
        .command => row.detail != .command or !row.detail.command.bypass,
        else => false,
    };
}

fn is_failed_tool(row: RowView) bool {
    return switch (row.kind) {
        .tool_call, .command, .file_change => row.state == .failed,
        else => false,
    };
}

fn trim_ws(text: []const u8) []const u8 {
    return std.mem.trim(u8, text, " \t\r\n");
}

fn is_answered_ask_tool(row: RowView) bool {
    return row.kind == .tool_call and row.detail == .tool and
        row.detail.tool.verb == .ask_user and row.state == .completed;
}

fn is_settled_blank_reply(row: RowView) bool {
    return row.kind == .agent_message and row.state == .completed and
        trim_ws(row.body).len == 0 and row.extra.len == 0;
}

fn collect_entries(
    timeline: *const Timeline,
    first: u32,
    end: u32,
    buf: *[SEGMENT_ENTRIES_MAX]replies.Entry,
) []const replies.Entry {
    var len: usize = 0;
    // Keep the tail of a very long segment so recent anchors and the sign-off stay in range.
    const span = end - (first + 1);
    const start: u32 = if (span > SEGMENT_ENTRIES_MAX / 2)
        end - @as(u32, SEGMENT_ENTRIES_MAX / 2)
    else
        first + 1;
    var i: u32 = start;
    while (i < end and len < SEGMENT_ENTRIES_MAX) : (i += 1) {
        const row = timeline.row(i);
        switch (row.kind) {
            .agent_message => {
                if (trim_ws(row.body).len == 0) continue;
                buf[len] = .{ .assistant = .{ .id = i, .text = row.body, .phase = .none } };
                len += 1;
            },
            .user_message => {
                buf[len] = if (row.steer) .steer else .other;
                len += 1;
            },
            .request => {
                if (row.detail == .request and row.detail.request.answer != .open) {
                    buf[len] = switch (row.detail.request.kind) {
                        .select, .confirm, .input, .editor => .question_answer,
                        .tool, .command, .file_change => .interactive_pause,
                    };
                } else {
                    buf[len] = .other;
                }
                len += 1;
            },
            .tool_call => {
                buf[len] = .{ .tool = .{ .name = row.title } };
                len += 1;
                if (is_answered_ask_tool(row) and len < SEGMENT_ENTRIES_MAX) {
                    buf[len] = .question_answer;
                    len += 1;
                }
            },
            .command, .file_change, .subagent => {
                buf[len] = .{ .tool = .{ .name = row.title } };
                len += 1;
            },
            .reasoning => {
                buf[len] = .reasoning;
                len += 1;
            },
            .notice, .mail, .compaction, .reference, .@"x-ymir/custom" => {
                buf[len] = .other;
                len += 1;
            },
        }
    }
    return buf[0..len];
}

fn fold_segment(
    timeline: *const Timeline,
    out: []Fold,
    first: u32,
    end: u32,
    dur_ms: i64,
    open: bool,
) void {
    var final_idx: ?u32 = null;
    var rev: u32 = end;
    while (rev > first + 1) {
        rev -= 1;
        const row = timeline.row(rev);
        if (row.kind == .agent_message and trim_ws(row.body).len > 0) {
            final_idx = rev;
            break;
        }
    }
    const final = final_idx orelse {
        var last_blank: ?u32 = null;
        var j: u32 = first + 1;
        while (j < end) : (j += 1) {
            const row = timeline.row(j);
            if (is_settled_blank_reply(row)) last_blank = j;
            // More tools after a blank message: that blank was not the run's reply.
            if (row.kind == .tool_call) last_blank = null;
        }
        if (last_blank) |blank_idx| {
            j = first + 1;
            while (j < blank_idx) : (j += 1) {
                if (is_settled_blank_reply(timeline.row(j))) out[j].hidden = true;
            }
            out[blank_idx].empty_response = true;
        }
        return;
    };

    // Drop any settled blank assistant replies after the real final reply.
    var trailing: u32 = final + 1;
    while (trailing < end) : (trailing += 1) {
        if (is_settled_blank_reply(timeline.row(trailing))) {
            out[trailing].hidden = true;
        }
    }

    var has_work = false;
    var failed: u32 = 0;
    var summary: tool_row.GroupSummary = .{};
    var i: u32 = first + 1;
    while (i < final) : (i += 1) {
        const row = timeline.row(i);
        const row_failed = row.state == .failed;
        switch (row.kind) {
            .tool_call => summary.add_with_patch(row.title, row.subject, row_failed, row.patch),
            .command => if (row.detail != .command or !row.detail.command.bypass) {
                summary.add("bash", row.title, row_failed);
            },
            .file_change => summary.add_with_patch("edit", row.title, row_failed, row.patch),
            else => {},
        }
        if (is_work_item(row) or (row.kind == .agent_message and
            (row.body.len > 0 or row.extra.len > 0)))
        {
            has_work = true;
        }
        if (is_failed_tool(row)) failed += 1;
    }
    if (!has_work) return;

    out[final].head = true;
    out[final].folded = !open;
    out[final].first = first;
    out[final].dur_ms = dur_ms;
    out[final].failed = failed;
    out[final].files = summary.files();
    out[final].add = summary.added;
    out[final].del = summary.deleted;
    out[final].cmds = summary.cmds;
    if (open) {
        var j: u32 = first + 1;
        while (j < final) : (j += 1) {
            if (is_work_item(timeline.row(j))) out[j].unfolded = true;
        }
        return;
    }

    var entries_buf: [SEGMENT_ENTRIES_MAX]replies.Entry = undefined;
    const entries = collect_entries(timeline, first, final + 1, &entries_buf);
    const retained = replies.select_retained(entries);

    i = first + 1;
    while (i < final) : (i += 1) {
        const row = timeline.row(i);
        if (row.kind == .agent_message) {
            if (!retained.isSet(i)) out[i].hidden = true;
        } else if (is_work_item(row) and !is_answered_ask_tool(row) and !is_failed_tool(row)) {
            out[i].hidden = true;
        }
    }
}

const testing = std.testing;

fn load_snapshot(timeline: *Timeline, arena: std.mem.Allocator, items_json: []const u8) !void {
    var buf: std.Io.Writer.Allocating = .init(arena);
    const out = &buf.writer;
    try out.writeAll(
        \\{"snapshot_seq":1,"session":{"id":"s","status":"idle","last_seq":1},"items":[
    );
    try out.writeAll(items_json);
    try out.writeAll("]}");
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const snap = try std.json.parseFromSliceLeaky(wire.Snapshot, arena, buf.written(), options);
    try timeline.load(arena, snap);
}

const TURN_A =
    \\{"id":"u1","kind":"user_message","status":"completed","at":"1970-01-01T00:16:40Z",
    \\"data":{"text":"do it"}},
    \\{"id":"r1","kind":"reasoning","status":"completed","at":"1970-01-01T00:16:41Z",
    \\"data":{"text":"hm"}},
    \\{"id":"a1","kind":"agent_message","status":"completed","at":"1970-01-01T00:16:41Z",
    \\"data":{"text":"let me look"}},
    \\{"id":"t1","kind":"tool_call","status":"completed","at":"1970-01-01T00:16:42Z",
    \\"data":{"tool":"bash","args":{"command":"ls"},"output":"x"}},
    \\{"id":"a2","kind":"agent_message","status":"completed","at":"1970-01-01T00:32:30Z",
    \\"data":{"text":"done"}}
;

const TURN_B =
    \\,{"id":"u2","kind":"user_message","status":"completed","at":"1970-01-01T00:33:20Z",
    \\"data":{"text":"hi"}},
    \\{"id":"a3","kind":"agent_message","status":"completed","at":"1970-01-01T00:33:21Z",
    \\"data":{"text":"hello"}}
;

// reference: src/agent/fold_test.odin:162
test "turn_fold: format_duration matches reference strings" {
    var buf: [DURATION_BYTES_MAX]u8 = undefined;
    try testing.expectEqualStrings("<1s", format_duration(&buf, 0));
    try testing.expectEqualStrings("<1s", format_duration(&buf, 999));
    try testing.expectEqualStrings("45s", format_duration(&buf, 45000));
    try testing.expectEqualStrings("15m 50s", format_duration(&buf, 950000));
    try testing.expectEqualStrings("1h 2m", format_duration(&buf, 3720000));
}

// reference: src/agent/fold_test.odin:31
test "turn_fold: folds finished turn work and respects open and live" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tl: Timeline = .init(testing.allocator);
    defer tl.deinit();
    try load_snapshot(&tl, arena, TURN_A ++ TURN_B);
    try testing.expectEqual(@as(u32, 7), tl.row_count());

    var open: OpenSet = .empty;
    var f: [7]Fold = undefined;
    compute_into(&tl, false, true, &open, &f, 0);
    // 0 user, 1 reasoning, 2 assistant commentary, 3 tool, 4 final "done", 5 user, 6 assistant
    try testing.expect(!f[0].hidden and f[1].hidden and f[2].hidden and f[3].hidden);
    try testing.expect(f[4].head and f[4].folded and !f[4].hidden);
    try testing.expectEqual(@as(i64, 950_000), f[4].dur_ms);
    try testing.expect(!f[6].head and !f[5].hidden and !f[6].hidden);
    try testing.expectEqual(@as(u32, 1), f[0].turn);
    try testing.expectEqual(@as(u32, 2), f[6].turn);

    open.set(1);
    compute_into(&tl, false, true, &open, &f, 0);
    try testing.expect(!f[1].hidden and !f[2].hidden and !f[3].hidden);
    try testing.expect(f[4].head and !f[4].folded);

    // A run in progress: its turn is shown whole; earlier turns still fold.
    open.unset(1);
    compute_into(&tl, true, true, &open, &f, 0);
    try testing.expect(f[1].hidden and f[4].head);

    try load_snapshot(&tl, arena, TURN_A);
    var f1: [5]Fold = undefined;
    compute_into(&tl, true, true, &open, &f1, 0);
    try testing.expect(!f1[1].hidden and !f1[2].hidden and !f1[3].hidden and !f1[4].head);
}

// reference: a0301b53d:src/gui/app_compact_live.odin:81-83, 121-122 (failed tools and
// user-opened live groups keep their turn unfolded; routine finished turns fold).
test "turn_fold: failed turn stays whole, routine finished turn folds with summary" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tl: Timeline = .init(testing.allocator);
    defer tl.deinit();
    try load_snapshot(
        &tl,
        arena,
        \\{"id":"u1","kind":"user_message","status":"completed","data":{"text":"build"}},
        \\{"id":"t1","kind":"tool_call","status":"failed",
        \\"data":{"tool":"bash","args":{"command":"make"}}},
        \\{"id":"a1","kind":"agent_message","status":"completed","data":{"text":"failed"}},
        \\{"id":"u2","kind":"user_message","status":"completed","data":{"text":"fix"}},
        \\{"id":"e1","kind":"tool_call","status":"completed","data":{"tool":"edit",
        \\"args":{"path":"a.zig"},"result":{"patch":"@@ -1,1 +1,2 @@\n-x\n+y\n+z\n"}}},
        \\{"id":"c1","kind":"tool_call","status":"completed","data":{"tool":"bash",
        \\"args":{"command":"zig test"}}},
        \\{"id":"a2","kind":"agent_message","status":"completed","data":{"text":"done"}}
        ,
    );
    var open: OpenSet = .empty;
    var groups_open: OpenSet = .empty;
    var f: [7]Fold = undefined;
    compute_into(&tl, false, true, &open, &f, 0);
    clear_tool_turns(&tl, &f, &groups_open, 0);
    // Turn 1 (rows 0 to 2) has a failed tool: nothing hidden, no head.
    for (f[0..3]) |fold| {
        try testing.expect(!fold.hidden);
        try testing.expect(!fold.head);
        try testing.expectEqual(@as(u32, 1), fold.turn);
    }
    // Turn 2 (rows 3 to 6) has only routine tools: folds with edit + command totals.
    try testing.expect(f[4].hidden and f[5].hidden);
    try testing.expect(f[6].head and f[6].folded);
    try testing.expectEqual(@as(u32, 1), f[6].files);
    try testing.expectEqual(@as(u32, 2), f[6].add);
    try testing.expectEqual(@as(u32, 1), f[6].del);
    try testing.expectEqual(@as(u32, 1), f[6].cmds);

    // An explicitly opened live group keeps turn 2 unfolded too.
    groups_open.set(5);
    compute_into(&tl, false, true, &open, &f, 0);
    clear_tool_turns(&tl, &f, &groups_open, 0);
    try testing.expect(!f[4].hidden and !f[5].hidden and !f[6].head);
}

// no reference test: user-approved difference from a0301b53d (turn fold rule,
// turn-fold-keeps-real-replies-visible); a turn shown whole still drops a settled blank reply.
test "turn_fold: a turn with failed tool shown whole keeps the blank reply rules" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tl: Timeline = .init(testing.allocator);
    defer tl.deinit();
    try load_snapshot(
        &tl,
        arena,
        \\{"id":"u1","kind":"user_message","status":"completed","data":{"text":"Audit PRs"}},
        \\{"id":"w1","kind":"tool_call","status":"failed","data":{"tool":"bash"}},
        \\{"id":"a1","kind":"agent_message","status":"completed",
        \\"data":{"text":"Found two duplicate PRs."}},
        \\{"id":"a2","kind":"agent_message","status":"completed","data":{"text":"   "}}
        ,
    );
    var open: OpenSet = .empty;
    var groups_open: OpenSet = .empty;
    var f: [4]Fold = undefined;
    compute_into(&tl, false, true, &open, &f, 0);
    clear_tool_turns(&tl, &f, &groups_open, 0);
    try testing.expect(!f[1].hidden);
    try testing.expect(!f[2].hidden and !f[2].head);
    try testing.expect(f[3].hidden and !f[3].empty_response);

    try load_snapshot(
        &tl,
        arena,
        \\{"id":"u1","kind":"user_message","status":"completed","data":{"text":"Audit PRs"}},
        \\{"id":"w1","kind":"tool_call","status":"failed","data":{"tool":"bash"}},
        \\{"id":"a1","kind":"agent_message","status":"completed","data":{"text":""}}
        ,
    );
    var f2: [3]Fold = undefined;
    compute_into(&tl, false, true, &open, &f2, 0);
    clear_tool_turns(&tl, &f2, &groups_open, 0);
    try testing.expect(!f2[2].hidden and f2[2].empty_response);
}

// reference: src/agent/fold_test.odin:79
test "turn_fold: no answer or orphan items do not fold" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tl: Timeline = .init(testing.allocator);
    defer tl.deinit();
    try load_snapshot(
        &tl,
        arena,
        \\{"id":"u1","kind":"user_message","status":"completed","data":{"text":"x"}},
        \\{"id":"t1","kind":"tool_call","status":"completed","data":{"tool":"bash"}}
        ,
    );
    var open: OpenSet = .empty;
    var f: [2]Fold = undefined;
    compute_into(&tl, false, true, &open, &f, 0);
    for (f) |item| try testing.expect(!item.hidden and !item.head);

    try load_snapshot(
        &tl,
        arena,
        \\{"id":"a1","kind":"agent_message","status":"completed","data":{"text":"orphan"}}
        ,
    );
    var f2: [1]Fold = undefined;
    compute_into(&tl, false, true, &open, &f2, 0);
    try testing.expect(!f2[0].hidden and !f2[0].head and f2[0].turn == 0);
}

// reference: src/agent/fold_test.odin:96
test "turn_fold: compute_into from any prompt equals full compute" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tl: Timeline = .init(testing.allocator);
    defer tl.deinit();
    try load_snapshot(&tl, arena, TURN_A ++ TURN_B ++ "," ++ TURN_A ++ TURN_B);
    const n = tl.row_count();
    var open: OpenSet = .empty;
    open.set(2);
    var full: [14]Fold = undefined;
    var out: [14]Fold = undefined;
    for ([_]bool{ false, true }) |live| {
        compute_into(&tl, live, true, &open, full[0..n], 0);
        for (0..n) |u| {
            if (tl.row(@intCast(u)).kind != .user_message) continue;
            @memcpy(out[0 .. u + 1], full[0 .. u + 1]);
            for (out[u + 1 .. n]) |*slot| slot.* = .{ .hidden = true, .turn = 99 };
            compute_into(&tl, live, true, &open, out[0..n], @intCast(u));
            try testing.expectEqualSlices(Fold, full[0..n], out[0..n]);
        }
    }
}

// reference: src/agent/extra_test.odin:164
test "turn_fold: wake notice splits turn into two fold segments" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tl: Timeline = .init(testing.allocator);
    defer tl.deinit();
    try load_snapshot(
        &tl,
        arena,
        TURN_A ++
            \\,{"id":"n1","kind":"notice","status":"completed",
            \\"data":{"text":"[acp_delegate] done"}},
            \\{"id":"t2","kind":"tool_call","status":"completed",
            \\"data":{"tool":"bash","args":{"command":"echo again"}}},
            \\{"id":"a4","kind":"agent_message","status":"completed",
            \\"data":{"text":"second answer"}}
        ,
    );
    var open: OpenSet = .empty;
    var f: [8]Fold = undefined;
    compute_into(&tl, false, true, &open, &f, 0);
    try testing.expect(f[4].head and !f[4].hidden);
    try testing.expect(f[1].hidden and f[2].hidden and f[3].hidden);
    try testing.expect(f[7].head and !f[7].hidden and f[6].hidden);
    try testing.expectEqual(@as(u32, 0), f[4].first);
    try testing.expectEqual(@as(u32, 5), f[7].first);
    try testing.expectEqual(@as(u32, 1), f[5].turn);
    try testing.expectEqual(@as(u32, 1), f[7].turn);
}

// reference: src/agent/fold_test.odin:149
test "turn_fold: status marker with no following assistant is not a boundary" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tl: Timeline = .init(testing.allocator);
    defer tl.deinit();
    try load_snapshot(
        &tl,
        arena,
        TURN_A ++
            \\,{"id":"n1","kind":"notice","status":"completed","data":{"text":"Interrupted"}}
        ,
    );
    var open: OpenSet = .empty;
    var f: [6]Fold = undefined;
    compute_into(&tl, false, true, &open, &f, 0);
    try testing.expect(f[4].head and !f[4].hidden);
    try testing.expectEqual(@as(u32, 0), f[4].first);
    try testing.expect(!f[5].hidden and !f[5].head);
}

// reference: turn fold rule apps/web/src/components/chat/MessagesTimeline.logic.test.ts:3146
// no reference test: user-approved difference from a0301b53d (turn fold rule)
test "turn_fold: drops settled blank reply when turn has real reply, keeps empty-only" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tl: Timeline = .init(testing.allocator);
    defer tl.deinit();
    try load_snapshot(
        &tl,
        arena,
        \\{"id":"u1","kind":"user_message","status":"completed","data":{"text":"Audit PRs"}},
        \\{"id":"w1","kind":"tool_call","status":"completed","data":{"tool":"bash"}},
        \\{"id":"a1","kind":"agent_message","status":"completed",
        \\"data":{"text":"Found two duplicate PRs."}},
        \\{"id":"a2","kind":"agent_message","status":"completed","data":{"text":"   "}}
        ,
    );
    var open: OpenSet = .empty;
    var f: [4]Fold = undefined;
    compute_into(&tl, false, true, &open, &f, 0);
    try testing.expect(!f[0].hidden);
    try testing.expect(f[1].hidden);
    try testing.expect(f[2].head and !f[2].hidden);
    try testing.expect(f[3].hidden and !f[3].empty_response);

    try load_snapshot(
        &tl,
        arena,
        \\{"id":"u1","kind":"user_message","status":"completed","data":{"text":"Audit PRs"}},
        \\{"id":"w1","kind":"tool_call","status":"completed","data":{"tool":"bash"}},
        \\{"id":"a1","kind":"agent_message","status":"completed","data":{"text":""}}
        ,
    );
    var f2: [3]Fold = undefined;
    compute_into(&tl, false, true, &open, &f2, 0);
    try testing.expect(!f2[2].hidden and f2[2].empty_response);
}

// reference: turn fold rule apps/web/src/components/chat/MessagesTimeline.logic.test.ts:3146
// no reference test: user-approved difference from a0301b53d (turn fold rule); main ruling
// #8759: a blank message that more tools follow is not the run's reply
test "turn_fold: a blank message that more tools follow is not an empty response" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tl: Timeline = .init(testing.allocator);
    defer tl.deinit();
    try load_snapshot(
        &tl,
        arena,
        \\{"id":"u1","kind":"user_message","status":"completed","data":{"text":"Audit PRs"}},
        \\{"id":"w1","kind":"tool_call","status":"completed","data":{"tool":"read"}},
        \\{"id":"a1","kind":"agent_message","status":"completed","data":{"text":""}},
        \\{"id":"w2","kind":"tool_call","status":"completed","data":{"tool":"bash"}}
        ,
    );
    var open: OpenSet = .empty;
    var f: [4]Fold = undefined;
    compute_into(&tl, false, true, &open, &f, 0);
    for (f) |fold| {
        try testing.expect(!fold.empty_response);
        try testing.expect(!fold.hidden);
        try testing.expect(!fold.head);
    }
}

// reference: turn fold rule apps/web/src/components/chat/MessagesTimeline.logic.test.ts:3164
// no reference test: user-approved difference from a0301b53d (turn fold rule)
test "turn_fold: keeps answer before sign-off separated only by housekeeping tools" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tl: Timeline = .init(testing.allocator);
    defer tl.deinit();
    try load_snapshot(
        &tl,
        arena,
        \\{"id":"u1","kind":"user_message","status":"completed","data":{"text":"Ship the PR"}},
        \\{"id":"w1","kind":"tool_call","status":"completed","data":{"tool":"edit"}},
        ++ "{\"id\":\"a1\",\"kind\":\"agent_message\",\"status\":\"completed\"," ++
            "\"data\":{\"text\":\"" ++
            "Closed #25391, #24213, and #16016 as fixed, plus #16252 since it no longer occurs, " ++
            "each with a reason comment; #25623 was already closed, and #25632 is now updated " ++
            "with main merged in at 0a511f7.\"}}," ++
            \\{"id":"w2","kind":"tool_call","status":"completed","data":{"tool":"ymir_wait"}},
            \\{"id":"a2","kind":"agent_message","status":"completed",
            \\"data":{"text":"Watching #25632."}}
        ,
    );
    var open: OpenSet = .empty;
    var f: [5]Fold = undefined;
    compute_into(&tl, false, true, &open, &f, 0);
    try testing.expect(f[1].hidden);
    try testing.expect(!f[2].hidden);
    try testing.expect(f[3].hidden);
    try testing.expect(f[4].head and !f[4].hidden);
}

// reference: turn fold rule apps/web/src/components/chat/MessagesTimeline.logic.test.ts:3181
// no reference test: user-approved difference from a0301b53d (turn fold rule)
test "turn_fold: counts subagent, msg, and plan tools as real work blocking sign-off retention" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const plan =
        "Round 2 scope covers the fold guard in client-runtime, the web and mobile timeline " ++
        "mappers, and the ACP closing-segment narration filter. Both reviewers get the same " ++
        "brief before we open the pull request.";
    const work_items = [_][]const u8{
        \\{"id":"w1","kind":"subagent","status":"completed","data":{"text":"subagent"}}
        ,
        \\{"id":"w1","kind":"tool_call","status":"completed","data":{"tool":"ymir_msg"}}
        ,
        \\{"id":"w1","kind":"tool_call","status":"completed","data":{"tool":"ymir_plan"}}
        ,
        \\{"id":"w1","kind":"tool_call","status":"completed","data":{"tool":"bash"}}
        ,
    };
    var open: OpenSet = .empty;
    for (work_items) |work| {
        var tl: Timeline = .init(testing.allocator);
        defer tl.deinit();
        const json = try std.fmt.allocPrint(
            arena,
            \\{{"id":"u1","kind":"user_message","status":"completed","data":{{"text":"Review"}}}},
            \\{{"id":"a1","kind":"agent_message","status":"completed","data":{{"text":"{s}"}}}},
            \\{s},
            \\{{"id":"a2","kind":"agent_message","status":"completed",
            \\"data":{{"text":"Approved."}}}}
        ,
            .{ plan, work },
        );
        try load_snapshot(&tl, arena, json);
        var f: [4]Fold = undefined;
        compute_into(&tl, false, true, &open, &f, 0);
        try testing.expect(f[1].hidden);
        try testing.expect(f[3].head and !f[3].hidden);
    }
}

// reference: turn fold rule packages/client-runtime/src/turnFoldReplies.test.ts:6
// no reference test: user-approved difference from a0301b53d (turn fold rule)
test "turn_fold: keeps reply before answered ask_user and before mid-turn steer" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tl: Timeline = .init(testing.allocator);
    defer tl.deinit();
    try load_snapshot(
        &tl,
        arena,
        \\{"id":"u1","kind":"user_message","status":"completed","data":{"text":"Start"}},
        \\{"id":"a0","kind":"agent_message","status":"completed","data":{"text":"Checking."}},
        \\{"id":"w0","kind":"tool_call","status":"completed","data":{"tool":"read"}},
        \\{"id":"a1","kind":"agent_message","status":"completed",
        \\"data":{"text":"The pin icon is just the hover button on the highlighted row."}},
        \\{"id":"q1","kind":"tool_call","status":"completed","data":{"tool":"ask_user"}},
        \\{"id":"s1","kind":"user_message","status":"completed",
        \\"data":{"text":"Go with option A","steer":true}},
        \\{"id":"w1","kind":"tool_call","status":"completed","data":{"tool":"edit"}},
        \\{"id":"a2","kind":"agent_message","status":"completed","data":{"text":"Done."}}
        ,
    );
    var open: OpenSet = .empty;
    var f: [8]Fold = undefined;
    compute_into(&tl, false, true, &open, &f, 0);
    try testing.expect(f[1].hidden);
    try testing.expect(f[2].hidden);
    try testing.expect(!f[3].hidden);
    try testing.expect(!f[4].hidden);
    try testing.expect(!f[5].hidden);
    try testing.expect(f[6].hidden);
    try testing.expect(f[7].head and !f[7].hidden);
}

test "turn_fold: mid-turn automatic notice and steer keep their turn unfolded" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tl: Timeline = .init(testing.allocator);
    defer tl.deinit();
    try load_snapshot(
        &tl,
        arena,
        // Turn 1: mid-turn automatic notice (x-ymir/notice: true).
        \\{"id":"u1","turn":"turn-1","kind":"user_message","status":"completed",
        \\"data":{"text":"Check the answer"}},
        \\{"id":"t1","turn":"turn-1","kind":"tool_call","status":"completed",
        \\"data":{"tool":"bash","args":{"command":"echo before"}}},
        \\{"id":"a1","turn":"turn-1","kind":"agent_message","status":"completed",
        \\"data":{"text":"First complete answer."}},
        \\{"id":"n1","turn":"turn-1","kind":"user_message","status":"completed",
        \\"data":{"text":"#1066 from yw_1:\nThe lexer is ready.","x-ymir/notice":true}},
        \\{"id":"t2","turn":"turn-1","kind":"tool_call","status":"completed",
        \\"data":{"tool":"bash","args":{"command":"echo after"}}},
        \\{"id":"a2","turn":"turn-1","kind":"agent_message","status":"completed",
        \\"data":{"text":"Second complete answer."}},
        // Turn 2: mid-turn user steering message (same turn id, non-automatic).
        \\{"id":"u2","turn":"turn-2","kind":"user_message","status":"completed",
        \\"data":{"text":"Check again"}},
        \\{"id":"t3","turn":"turn-2","kind":"tool_call","status":"completed",
        \\"data":{"tool":"bash","args":{"command":"echo before"}}},
        \\{"id":"a3","turn":"turn-2","kind":"agent_message","status":"completed",
        \\"data":{"text":"First complete answer."}},
        \\{"id":"s2","turn":"turn-2","kind":"user_message","status":"completed",
        \\"data":{"text":"Please check again"}},
        \\{"id":"t4","turn":"turn-2","kind":"tool_call","status":"completed",
        \\"data":{"tool":"bash","args":{"command":"echo after"}}},
        \\{"id":"a4","turn":"turn-2","kind":"agent_message","status":"completed",
        \\"data":{"text":"Second complete answer."}},
        // Turn 3: uninterrupted routine 2-bash turn (folds).
        \\{"id":"u3","turn":"turn-3","kind":"user_message","status":"completed",
        \\"data":{"text":"Plain check"}},
        \\{"id":"t5","turn":"turn-3","kind":"tool_call","status":"completed",
        \\"data":{"tool":"bash","args":{"command":"echo before"}}},
        \\{"id":"a5","turn":"turn-3","kind":"agent_message","status":"completed",
        \\"data":{"text":"First complete answer."}},
        \\{"id":"t6","turn":"turn-3","kind":"tool_call","status":"completed",
        \\"data":{"tool":"bash","args":{"command":"echo after"}}},
        \\{"id":"a6","turn":"turn-3","kind":"agent_message","status":"completed",
        \\"data":{"text":"Second complete answer."}}
        ,
    );
    try testing.expect(tl.row(3).automatic);
    try testing.expect(!tl.row(3).steer);
    try testing.expect(tl.row(9).steer);
    try testing.expect(!tl.row(9).automatic);

    var open: OpenSet = .empty;
    var groups_open: OpenSet = .empty;
    var f: [17]Fold = undefined;
    compute_into(&tl, false, true, &open, &f, 0);
    clear_tool_turns(&tl, &f, &groups_open, 0);

    // Turn 1 (notice): unfolded, intermediate answer and both tools visible.
    for (f[0..6]) |fold| {
        try testing.expect(!fold.hidden);
        try testing.expect(!fold.head);
    }
    // Turn 2 (steer): unfolded, intermediate answer and both tools visible.
    for (f[6..12]) |fold| {
        try testing.expect(!fold.hidden);
        try testing.expect(!fold.head);
    }
    // Turn 3 (plain routine): folded behind summary row with 2 commands.
    try testing.expect(f[13].hidden and f[14].hidden and f[15].hidden);
    try testing.expect(f[16].head and f[16].folded);
    try testing.expectEqual(@as(u32, 2), f[16].cmds);
}
