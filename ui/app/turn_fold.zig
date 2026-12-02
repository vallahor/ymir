//! Finished-turn folding: collapses a completed turn's work (tool calls, reasoning, interim
//! assistant commentary) behind one "Show Work" row above the turn's final answer.

const std = @import("std");
const ymir_client = @import("ymir_client");

const timeline_file = ymir_client.timeline;
const Timeline = timeline_file.Timeline;
const RowView = timeline_file.RowView;
const wire = ymir_client.wire;
const assert = std.debug.assert;

/// Maximum rows supported in a single fold pass (matches `timeline.ROWS_MAX`).
pub const ROWS_MAX: u32 = timeline_file.ROWS_MAX;
/// Maximum formatted bytes for `format_duration`.
pub const DURATION_BYTES_MAX: usize = 32;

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
    /// 1-based turn index; 0 means before the first prompt.
    turn: u32 = 0,
    /// On a head row: turn duration in milliseconds (0 when unknown).
    dur_ms: i64 = 0,
    /// On a head row: failed tool calls hidden in the turn's work.
    failed: u32 = 0,
    /// On a head row: the turn's prompt or wake boundary row index.
    first: u32 = 0,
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

/// Computes fold metadata for every row in `timeline`.
pub fn compute(
    timeline: *const Timeline,
    live: bool,
    turn_seen: bool,
    open: *const OpenSet,
    out: []Fold,
) void {
    compute_into(timeline, live, turn_seen, open, out, 0);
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
    const final = final_idx orelse return;
    var has_work = false;
    var failed: u32 = 0;
    var i: u32 = first + 1;
    while (i < final) : (i += 1) {
        const row = timeline.row(i);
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
    if (open) return;

    i = first + 1;
    while (i < final) : (i += 1) {
        const row = timeline.row(i);
        if (is_work_item(row) or row.kind == .agent_message) {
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
    compute(&tl, false, true, &open, &f);
    // 0 user, 1 reasoning, 2 assistant commentary, 3 tool, 4 final "done", 5 user, 6 assistant
    try testing.expect(!f[0].hidden and f[1].hidden and f[2].hidden and f[3].hidden);
    try testing.expect(f[4].head and f[4].folded and !f[4].hidden);
    try testing.expectEqual(@as(i64, 950_000), f[4].dur_ms);
    try testing.expect(!f[6].head and !f[5].hidden and !f[6].hidden);
    try testing.expectEqual(@as(u32, 1), f[0].turn);
    try testing.expectEqual(@as(u32, 2), f[6].turn);

    open.set(1);
    compute(&tl, false, true, &open, &f);
    try testing.expect(!f[1].hidden and !f[2].hidden and !f[3].hidden);
    try testing.expect(f[4].head and !f[4].folded);

    // A run in progress: its turn is shown whole; earlier turns still fold.
    open.unset(1);
    compute(&tl, true, true, &open, &f);
    try testing.expect(f[1].hidden and f[4].head);

    try load_snapshot(&tl, arena, TURN_A);
    var f1: [5]Fold = undefined;
    compute(&tl, true, true, &open, &f1);
    try testing.expect(!f1[1].hidden and !f1[2].hidden and !f1[3].hidden and !f1[4].head);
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
    compute(&tl, false, true, &open, &f);
    for (f) |item| try testing.expect(!item.hidden and !item.head);

    try load_snapshot(
        &tl,
        arena,
        \\{"id":"a1","kind":"agent_message","status":"completed","data":{"text":"orphan"}}
        ,
    );
    var f2: [1]Fold = undefined;
    compute(&tl, false, true, &open, &f2);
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
        compute(&tl, live, true, &open, full[0..n]);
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
    compute(&tl, false, true, &open, &f);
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
    compute(&tl, false, true, &open, &f);
    try testing.expect(f[4].head and !f[4].hidden);
    try testing.expectEqual(@as(u32, 0), f[4].first);
    try testing.expect(!f[5].hidden and !f[5].head);
}
