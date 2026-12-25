//! What the Profiler shows, computed from one `x-ymir/session/profile` reply: the totals of each
//! lane, the statistics per tool, the folds and the cache breaks, and the time scale of the view.
//! No drawing and no context here.

const std = @import("std");
const ymir_client = @import("ymir_client");

const wire = ymir_client.wire;
const client_time = ymir_client.time;

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const assert = std.debug.assert;

/// Input-equivalent tokens: each kind at its price relative to uncached input.
const CACHE_WRITE_WEIGHT = 1.25;
const CACHE_READ_WEIGHT = 0.1;
/// A fold: a context under this share of the previous one, by more than `FOLD_DROP_MIN` tokens.
const FOLD_RATIO = 0.85;
const FOLD_DROP_MIN = 5_000;
/// A cache miss writes more tokens than this.
const MISS_WRITE_MIN = 40_000;
/// A provider keeps a prompt cache for five minutes.
const CACHE_IDLE_MS = 5 * std.time.ms_per_min;
/// The deepest zoom.
pub const SPAN_MS_MIN: f64 = 50;
const FIT_MARGIN = 0.02;

pub const Turn = wire.XProfileTurn;
pub const Tool = wire.XProfileTool;
pub const Lane = wire.XProfileLane;

pub const Kind = enum { turn, tool };
/// A turn or a tool call: `index` in the turns or the tools of the lane.
pub const Pick = struct { kind: Kind, lane: u32, index: u32 };

pub const Totals = struct {
    input: i64 = 0,
    output: i64 = 0,
    cache_read: i64 = 0,
    cache_write: i64 = 0,
    equiv: f64 = 0,
    cost_micros: i64 = 0,
    /// The turns with a known cost.
    costs: u32 = 0,
    turns: u32 = 0,
    calls: u32 = 0,
    errors: u32 = 0,
    folds: u32 = 0,
    breaks: u32 = 0,
    busy_ms: i64 = 0,
    context_first: i64 = 0,
    context_last: i64 = 0,
    context_max: i64 = 0,
    grown: i64 = 0,
    growths: u32 = 0,

    pub fn tokens(t: Totals) i64 {
        return t.input + t.output + t.cache_read + t.cache_write;
    }

    /// The share of the input that came from the cache; null: no input.
    pub fn hit(t: Totals) ?f64 {
        const sent = t.input + t.cache_read + t.cache_write;
        if (sent <= 0) return null;
        return float(t.cache_read) / float(sent);
    }

    /// The mean context growth per turn, folds left out.
    pub fn growth(t: Totals) i64 {
        if (t.growths == 0) return 0;
        return @divTrunc(t.grown, t.growths);
    }

    fn add(t: *Totals, other: Totals) void {
        t.input += other.input;
        t.output += other.output;
        t.cache_read += other.cache_read;
        t.cache_write += other.cache_write;
        t.equiv += other.equiv;
        t.cost_micros += other.cost_micros;
        t.costs += other.costs;
        t.turns += other.turns;
        t.calls += other.calls;
        t.errors += other.errors;
        t.folds += other.folds;
        t.breaks += other.breaks;
        t.busy_ms += other.busy_ms;
        t.context_max = @max(t.context_max, other.context_max);
        t.grown += other.grown;
        t.growths += other.growths;
    }
};

pub const Fold = struct { lane: u32, turn: u32, before: i64, after: i64 };

pub const Cause = enum {
    idle,
    model,
    fold,
    prefix,

    pub fn label(cause: Cause) []const u8 {
        return switch (cause) {
            .idle => "idle > 5 min",
            .model => "model change",
            .fold => "fold",
            .prefix => "prefix changed",
        };
    }
};

/// A turn that wrote the cache again instead of reading it.
pub const Break = struct { lane: u32, turn: u32, before: i64, cause: Cause };

pub const HIST_BINS = 18;

pub const ZoneCategory = enum(u8) {
    all,
    llm,
    codemode,
    tools,
    check,

    pub fn label(cat: ZoneCategory) []const u8 {
        return switch (cat) {
            .all => "All",
            .llm => "LLM",
            .codemode => "Codemode",
            .tools => "Tools",
            .check => "Check",
        };
    }
};

const TOOL_CATEGORY_MAP = std.StaticStringMap(ZoneCategory).initComptime(.{
    .{ "codemode", .codemode },
    .{ "codemode.exec", .codemode },
    .{ "check", .check },
    .{ "tests", .check },
    .{ "bash", .check },
    .{ "run", .check },
});

pub fn tool_category(name: []const u8) ZoneCategory {
    return TOOL_CATEGORY_MAP.get(name) orelse .tools;
}

pub const ToolStat = struct {
    name: []const u8,
    count: u32 = 0,
    errors: u32 = 0,
    /// The calls with a recorded duration, and the sum of those durations.
    timed: u32 = 0,
    total_ms: i64 = 0,
    p95_ms: i64 = 0,
    max_ms: i64 = 0,
    bytes: i64 = 0,
    /// The cost of the calling turns, shared among their calls.
    equiv: f64 = 0,
};

pub const Column = enum { name, count, total, mean, p95, max, tokens, cost };
pub const Sort = struct { column: Column, descending: bool };

pub const Model = struct {
    lanes: []const Lane = &.{},
    /// One for each lane.
    totals: []const Totals = &.{},
    total: Totals = .{},
    tools: []const ToolStat = &.{},
    folds: []const Fold = &.{},
    breaks: []const Break = &.{},
    start: i64 = 0,
    end: i64 = 0,
    ttft_p50_ms: i64 = 0,
    ttft_p95_ms: i64 = 0,
    ttft_mean_ms: i64 = 0,
    latency_bins: [HIST_BINS]u32 = @splat(0),
    latency_max_ms: i64 = 0,
    /// The zones with a time that the session does not record.
    gaps: u32 = 0,
    truncated: bool = false,

    /// `result` and everything computed from it live in `arena`.
    pub fn init(arena: Allocator, result: wire.XSessionProfileResult) Allocator.Error!Model {
        var model: Model = .{ .lanes = result.lanes, .truncated = result.truncated };
        const totals = try arena.alloc(Totals, result.lanes.len);
        var tools: std.array_hash_map.String(ToolStat) = .empty;
        var folds: std.ArrayList(Fold) = .empty;
        var breaks: std.ArrayList(Break) = .empty;
        for (result.lanes, totals, 0..) |lane, *t, i| {
            const at: u32 = @intCast(i);
            t.* = .{ .turns = @intCast(lane.turns.len), .calls = @intCast(lane.tools.len) };
            if (lane.truncated or lane.unreadable) model.truncated = true;
            const calls = try arena.alloc(u32, lane.turns.len);
            @memset(calls, 0);
            for (lane.tools) |tool| {
                if (turn_of(lane, tool)) |turn| calls[turn] += 1;
            }
            for (lane.turns, 0..) |turn, n| {
                model.cover(turn.start, turn.end);
                if (!turn.measured) model.gaps += 1;
                t.input += turn.input;
                t.output += turn.output;
                t.cache_read += turn.cache_read;
                t.cache_write += turn.cache_write;
                t.equiv += equiv(turn);
                t.busy_ms += @max(turn.end - turn.start, 0);
                if (turn.cost_known) {
                    t.cost_micros += turn.cost_micros;
                    t.costs += 1;
                }
                const now = turn.context;
                if (now == 0) continue;
                t.context_max = @max(t.context_max, now);
                if (t.context_first == 0) t.context_first = now;
                const before = t.context_last;
                t.context_last = now;
                if (before == 0) continue;
                const folded = float(now) < float(before) * FOLD_RATIO and
                    before - now > FOLD_DROP_MIN;
                if (folded) {
                    t.folds += 1;
                    try folds.append(arena, .{
                        .lane = at,
                        .turn = @intCast(n),
                        .before = before,
                        .after = now,
                    });
                } else {
                    t.grown += now - before;
                    t.growths += 1;
                }
                const last = lane.turns[n - 1];
                // A miss: a large write, and under half of the last prompt read again.
                if (turn.cache_write <= MISS_WRITE_MIN or
                    turn.cache_read * 2 >= last.cache_read + last.cache_write) continue;
                t.breaks += 1;
                try breaks.append(arena, .{
                    .lane = at,
                    .turn = @intCast(n),
                    .before = before,
                    .cause = if (folded)
                        .fold
                    else if (!std.mem.eql(u8, last.model, turn.model))
                        .model
                    else if (turn.start - last.start > CACHE_IDLE_MS)
                        .idle
                    else
                        .prefix,
                });
            }
            for (lane.tools) |tool| {
                model.cover(tool.start, tool.end);
                if (tool.end == 0 or !tool.measured) model.gaps += 1;
                if (tool.@"error") t.errors += 1;
                const slot = try tools.getOrPut(arena, tool.name);
                if (!slot.found_existing) slot.value_ptr.* = .{ .name = tool.name };
                const stat = slot.value_ptr;
                stat.count += 1;
                stat.bytes += tool.bytes;
                if (tool.@"error") stat.errors += 1;
                if (tool.measured and tool.end > 0) {
                    const dur = @max(tool.end - tool.start, 0);
                    stat.timed += 1;
                    stat.total_ms += dur;
                    stat.max_ms = @max(stat.max_ms, dur);
                }
                if (turn_of(lane, tool)) |turn|
                    stat.equiv += equiv(lane.turns[turn]) / float(calls[turn]);
            }
            model.total.add(t.*);
        }
        if (totals.len > 0) {
            model.total.context_first = totals[0].context_first;
            model.total.context_last = totals[0].context_last;
        }
        model.totals = totals;
        model.tools = tools.values();
        model.folds = folds.items;
        model.breaks = breaks.items;

        // Per-tool p95 duration from timed calls.
        for (tools.values()) |*stat| {
            if (stat.timed == 0) continue;
            var samples = try arena.alloc(i64, stat.timed);
            var n: usize = 0;
            for (result.lanes) |lane| {
                for (lane.tools) |tool| {
                    if (!tool.measured or tool.end <= 0) continue;
                    if (!std.mem.eql(u8, tool.name, stat.name)) continue;
                    if (n < samples.len) {
                        samples[n] = @max(tool.end - tool.start, 0);
                        n += 1;
                    }
                }
            }
            if (n > 0) {
                std.mem.sort(i64, samples[0..n], {}, std.sort.asc(i64));
                const p95_idx = @min(n - 1, (n * 95 + 99) / 100 -| 1);
                stat.p95_ms = samples[p95_idx];
            }
        }

        // Turn TTFT / latency distribution for KPI summary and Zone Info histogram.
        var ttfts: std.ArrayList(i64) = .empty;
        for (result.lanes) |lane| {
            for (lane.turns) |turn| {
                const dur = if (turn.first > turn.start)
                    turn.first - turn.start
                else if (turn.answer > turn.start)
                    turn.answer - turn.start
                else if (turn.end > turn.start)
                    turn.end - turn.start
                else
                    0;
                if (dur > 0) try ttfts.append(arena, dur);
            }
        }
        if (ttfts.items.len > 0) {
            std.mem.sort(i64, ttfts.items, {}, std.sort.asc(i64));
            const n = ttfts.items.len;
            model.ttft_p50_ms = ttfts.items[n / 2];
            const p95_idx = @min(n - 1, (n * 95 + 99) / 100 -| 1);
            model.ttft_p95_ms = ttfts.items[p95_idx];
            var sum: i128 = 0;
            for (ttfts.items) |v| sum += v;
            model.ttft_mean_ms = @intCast(@divTrunc(sum, @as(i128, @intCast(n))));
            const ceiling = @max(ttfts.items[n - 1], 1);
            model.latency_max_ms = ceiling;
            for (ttfts.items) |v| {
                const scaled: usize = @intCast(@divTrunc(@as(i128, v) * (HIST_BINS - 1), ceiling));
                model.latency_bins[@min(scaled, HIST_BINS - 1)] += 1;
            }
        }
        return model;
    }

    fn cover(model: *Model, start: i64, end: i64) void {
        if (start <= 0) return;
        model.start = if (model.start == 0) start else @min(model.start, start);
        model.end = @max(model.end, start, end);
    }

    pub fn empty(model: *const Model) bool {
        return model.total.turns == 0 and model.total.calls == 0;
    }

    /// Whether the runs under the lane follow it in the list.
    pub fn has_children(model: *const Model, lane: usize) bool {
        return lane + 1 < model.lanes.len and
            model.lanes[lane + 1].depth > model.lanes[lane].depth;
    }

    pub fn lane_name(model: *const Model, lane: usize) []const u8 {
        const it = model.lanes[lane];
        if (it.depth == 0) return "main";
        return if (it.name.len > 0) it.name else it.run;
    }

    fn tool_value(model: *const Model, row: u32, column: Column) f64 {
        const s = model.tools[row];
        return switch (column) {
            .name => 0,
            .count => float(s.count),
            .total => if (s.timed > 0) float(s.total_ms) else -1,
            .mean => if (s.timed > 0) float(s.total_ms) / float(s.timed) else -1,
            .p95 => if (s.timed > 0) float(s.p95_ms) else -1,
            .max => if (s.timed > 0) float(s.max_ms) else -1,
            .tokens => float(@divTrunc(s.bytes, 4)),
            .cost => s.equiv,
        };
    }

    fn run_value(model: *const Model, row: u32, column: Column) f64 {
        const t = model.totals[row];
        return switch (column) {
            .name => 0,
            .count => float(t.turns),
            .total => float(t.busy_ms),
            .mean => if (t.turns > 0) float(t.busy_ms) / float(t.turns) else -1,
            .p95, .max => -1,
            .tokens => float(t.tokens()),
            .cost => t.equiv,
        };
    }

    /// The number of a cell; under 0: not recorded.
    pub fn value(model: *const Model, table: Table, row: u32, column: Column) f64 {
        return switch (table) {
            .tools => model.tool_value(row, column),
            .runs => model.run_value(row, column),
        };
    }

    /// The rows of a table in the order of `sort`; null keeps the order of the lanes. Equal
    /// rows keep their order.
    pub fn order(
        model: *const Model,
        arena: Allocator,
        table: Table,
        sort: ?Sort,
    ) Allocator.Error![]const u32 {
        const rows = try arena.alloc(u32, switch (table) {
            .tools => model.tools.len,
            .runs => model.lanes.len,
        });
        for (rows, 0..) |*row, i| row.* = @intCast(i);
        const by = sort orelse return rows;
        const Order = struct {
            model: *const Model,
            table: Table,
            by: Sort,

            fn text(o: @This(), row: u32) []const u8 {
                return switch (o.table) {
                    .tools => o.model.tools[row].name,
                    .runs => o.model.lane_name(row),
                };
            }

            fn less(o: @This(), a: u32, b: u32) bool {
                const first, const second = if (o.by.descending) .{ b, a } else .{ a, b };
                if (o.by.column == .name)
                    return std.mem.order(u8, o.text(first), o.text(second)) == .lt;
                return o.model.value(o.table, first, o.by.column) <
                    o.model.value(o.table, second, o.by.column);
            }
        };
        std.mem.sort(u32, rows, Order{ .model = model, .table = table, .by = by }, Order.less);
        return rows;
    }

    /// The details of a zone, one item per line.
    pub fn describe(model: *const Model, w: *Writer, pick: Pick) Writer.Error!void {
        if (pick.lane >= model.lanes.len) return;
        const lane = model.lanes[pick.lane];
        const name = model.lane_name(pick.lane);
        switch (pick.kind) {
            .turn => {
                if (pick.index >= lane.turns.len) return;
                const turn = lane.turns[pick.index];
                var calls: u32 = 0;
                for (lane.tools) |tool| {
                    if (tool.turn == pick.index) calls += 1;
                }
                try w.print("Turn {d} of {s}\n", .{ pick.index + 1, name });
                try write_span(w, turn.start, turn.end);
                try w.writeAll("\nThe model's part ");
                try write_duration(w, turn.answer - turn.start);
                try w.print(" · {d} tool calls", .{calls});
                if (turn.first > 0) {
                    try w.writeAll("\nFirst token after ");
                    try write_duration(w, turn.first - turn.start);
                }
                if (turn.model.len > 0) try w.print("\nModel {s}", .{turn.model});
                try w.writeAll("\nTokens in ");
                try write_count(w, turn.input);
                try w.writeAll(" · out ");
                try write_count(w, turn.output);
                try w.writeAll(" · cache read ");
                try write_count(w, turn.cache_read);
                try w.writeAll(" · cache write ");
                try write_count(w, turn.cache_write);
                try w.writeAll("\nContext ");
                if (turn.context > 0)
                    try write_count(w, turn.context)
                else
                    try w.writeAll("not recorded");
                if (lane.window > 0) {
                    try w.writeAll(" / ");
                    try write_count(w, lane.window);
                }
                try w.writeAll("\nCost ");
                try write_count(w, @intFromFloat(equiv(turn)));
                try w.writeAll(" input-equivalent");
                if (turn.cost_known) {
                    try w.writeAll(" · ");
                    try write_money(w, turn.cost_micros);
                }
                if (!turn.measured) try w.writeAll("\nStart not recorded: drawn at its answer");
            },
            .tool => {
                if (pick.index >= lane.tools.len) return;
                const tool = lane.tools[pick.index];
                try w.print("{s} · turn {d} of {s}\n", .{ tool.name, tool.turn + 1, name });
                if (tool.arg.len > 0) try w.print("{s}\n", .{tool.arg});
                if (tool.end == 0) {
                    try w.writeAll("End not recorded: the call has no result");
                    return;
                }
                try write_span(w, tool.start, tool.end);
                try w.writeAll("\nResult ");
                try write_count(w, tool.bytes);
                try w.writeAll(" bytes");
                if (tool.@"error") try w.writeAll("\nThe call failed");
                if (!tool.measured) try w.writeAll("\nStart not recorded: " ++
                    "drawn from the answer or the end of the previous call");
            },
        }
    }
};

pub const Table = enum { tools, runs };

fn turn_of(lane: Lane, tool: Tool) ?usize {
    if (tool.turn < 0 or tool.turn >= lane.turns.len) return null;
    return @intCast(tool.turn);
}

fn float(n: i64) f64 {
    return @floatFromInt(n);
}

pub fn equiv(turn: Turn) f64 {
    return float(turn.input) + float(turn.cache_write) * CACHE_WRITE_WEIGHT +
        float(turn.cache_read) * CACHE_READ_WEIGHT;
}

/// The part of the time that the view shows, in unix milliseconds.
pub const Scale = struct {
    t0: f64 = 0,
    t1: f64 = 0,

    pub fn unset(s: Scale) bool {
        return s.t1 <= s.t0;
    }

    pub fn span(s: Scale) f64 {
        return s.t1 - s.t0;
    }

    /// `start` to `end` with a margin; at least one second.
    pub fn fit(start: i64, end: i64) Scale {
        const wide = @max(float(end - start), 1000);
        const margin = wide * FIT_MARGIN;
        return .{ .t0 = float(start) - margin, .t1 = float(start) + wide + margin };
    }

    /// The part of the width, 0 to 1 inside the view.
    pub fn part(s: Scale, ms: f64) f64 {
        assert(!s.unset());
        return (ms - s.t0) / s.span();
    }

    pub fn at(s: Scale, fraction: f64) f64 {
        return s.t0 + fraction * s.span();
    }

    /// Changes the span by `factor` (under 1: closer) and keeps `ms` where it is.
    pub fn zoom(s: *Scale, ms: f64, factor: f64, all: f64) void {
        const wide = std.math.clamp(s.span() * factor, SPAN_MS_MIN, @max(all * 4, 60_000));
        const k = wide / s.span();
        s.t0 = ms - (ms - s.t0) * k;
        s.t1 = s.t0 + wide;
    }

    pub fn move(s: *Scale, ms: f64) void {
        s.t0 += ms;
        s.t1 += ms;
    }

    const STEPS = [_]i64{
        1_000,      2_000,      5_000,      10_000,     15_000,      30_000,      60_000,
        120_000,    300_000,    600_000,    900_000,    1_800_000,   3_600_000,   7_200_000,
        10_800_000, 21_600_000, 43_200_000, 86_400_000, 172_800_000, 604_800_000,
    };

    /// The time between two ticks that leaves at least `share` of the width between them.
    pub fn step(s: Scale, share: f64) i64 {
        for (STEPS) |ms| {
            if (float(ms) / s.span() >= share) return ms;
        }
        return STEPS[STEPS.len - 1];
    }

    /// The first tick at or after the left edge, on a round local time.
    pub fn first_tick(s: Scale, ms: i64) i64 {
        const left: i64 = @intFromFloat(@ceil(s.t0));
        const offset = local_offset_ms(left);
        return (std.math.divCeil(i64, left + offset, ms) catch unreachable) * ms - offset;
    }
};

/// One drawn block of a row: one zone, or `count` narrow zones that touch.
pub const Block = struct { x0: f32, x1: f32, first: u32, count: u32 };

/// The blocks of one row of a lane in the view, left to right. `narrow` is the width under
/// which neighbors join, so a row never has more than `width / narrow` narrow blocks.
pub const Blocks = struct {
    lane: *const Lane,
    kind: Kind,
    scale: Scale,
    width: f32,
    narrow: f32,
    index: u32 = 0,
    held: ?Block = null,

    pub fn next(it: *Blocks) ?Block {
        const len = switch (it.kind) {
            .turn => it.lane.turns.len,
            .tool => it.lane.tools.len,
        };
        while (it.index < len) {
            const i = it.index;
            it.index += 1;
            const start, const end = zone_span(it.lane, it.kind, i);
            if (float(end) < it.scale.t0 or float(start) > it.scale.t1) continue;
            const x0 = it.place(start);
            const x1 = @max(it.place(end), x0 + 1);
            const block: Block = .{ .x0 = x0, .x1 = x1, .first = i, .count = 1 };
            const held = &(it.held orelse {
                it.held = block;
                continue;
            });
            const both_narrow = x1 - x0 < it.narrow and
                held.x1 - held.x0 < it.narrow * float32(held.count);
            if (both_narrow and x0 < held.x0 + it.narrow * float32(held.count)) {
                it.held = .{
                    .x0 = held.x0,
                    .x1 = @max(held.x1, x1),
                    .first = held.first,
                    .count = held.count + 1,
                };
                continue;
            }
            const out = held.*;
            it.held = block;
            return out;
        }
        defer it.held = null;
        return it.held;
    }

    /// The edges stay a little outside the view, so a wide zone keeps no border there.
    fn place(it: *const Blocks, ms: i64) f32 {
        const x: f32 = @floatCast(std.math.clamp(it.scale.part(float(ms)), -0.01, 1.01));
        return x * it.width;
    }

    fn float32(n: u32) f32 {
        return @floatFromInt(n);
    }
};

/// A call with no result has no end: it is drawn as a mark at its start.
pub fn zone_span(lane: *const Lane, kind: Kind, index: u32) struct { i64, i64 } {
    return switch (kind) {
        .turn => .{ lane.turns[index].start, lane.turns[index].answer },
        .tool => .{ lane.tools[index].start, @max(lane.tools[index].end, lane.tools[index].start) },
    };
}

// Text

pub fn write_count(w: *Writer, n: i64) Writer.Error!void {
    // A limit is where the rounded text would reach the next unit: 999,999 is "1.0M".
    const size = @abs(n);
    if (size < 1000) return w.print("{d}", .{n});
    if (size < 9_950) return w.print("{d:.1}k", .{float(n) / 1e3});
    if (size < 999_500) return w.print("{d:.0}k", .{float(n) / 1e3});
    if (size < 999_950_000) return w.print("{d:.1}M", .{float(n) / 1e6});
    return w.print("{d:.1}B", .{float(n) / 1e9});
}

pub fn write_duration(w: *Writer, ms_signed: i64) Writer.Error!void {
    const ms: u64 = @intCast(@max(ms_signed, 0));
    if (ms < 1000) return w.print("{d} ms", .{ms});
    if (ms < 60_000) return w.print("{d:.1} s", .{@as(f64, @floatFromInt(ms)) / 1000});
    if (ms < 3_600_000) return w.print("{d} m {d:0>2} s", .{ ms / 60_000, (ms / 1000) % 60 });
    return w.print("{d} h {d:0>2} m", .{ ms / 3_600_000, (ms / 60_000) % 60 });
}

pub fn write_money(w: *Writer, micros: i64) Writer.Error!void {
    const usd = float(micros) / 1e6;
    return if (@abs(usd) < 0.1) w.print("${d:.4}", .{usd}) else w.print("${d:.2}", .{usd});
}

fn local_offset_ms(ms: i64) i64 {
    return client_time.local_offset_s(@divFloor(ms, 1000)) * 1000;
}

pub fn write_clock(w: *Writer, ms: i64, seconds: bool) Writer.Error!void {
    if (ms <= 0) return w.writeAll("?");
    const day: u32 = @intCast(@divFloor(@mod(ms + local_offset_ms(ms), std.time.ms_per_day), 1000));
    try w.print("{d:0>2}:{d:0>2}", .{ day / 3600, (day / 60) % 60 });
    if (seconds) try w.print(":{d:0>2}", .{day % 60});
}

pub fn write_date(w: *Writer, ms: i64) Writer.Error!void {
    const local = @divFloor(@max(ms + local_offset_ms(ms), 0), 1000);
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = @intCast(local) };
    const year = epoch.getEpochDay().calculateYearDay();
    const month = year.calculateMonthDay();
    try w.print("{d:0>4}-{d:0>2}-{d:0>2}", .{
        year.year,
        month.month.numeric(),
        month.day_index + 1,
    });
}

fn write_span(w: *Writer, start: i64, end: i64) Writer.Error!void {
    try write_clock(w, start, true);
    try w.writeAll(" → ");
    try write_clock(w, end, true);
    try w.writeAll(" · ");
    try write_duration(w, end - start);
}

const testing = std.testing;

const TEST_LANES = [_]Lane{
    .{
        .run = "s_1",
        .turns = &.{
            .{
                .start = 1_000,
                .answer = 2_000,
                .end = 5_000,
                .measured = true,
                .model = "a",
                .input = 1_000,
                .cache_write = 190_000,
                .context = 191_000,
            },
            .{
                .start = 5_000,
                .answer = 6_000,
                .end = 6_000,
                .measured = true,
                .model = "a",
                .input = 1_000,
                .cache_read = 290_000,
                .context = 291_000,
            },
            .{
                .start = 7_000,
                .answer = 8_000,
                .end = 8_000,
                .model = "a",
                .cache_write = 100_000,
                .context = 100_000,
            },
        },
        .tools = &.{
            .{ .turn = 0, .start = 2_000, .end = 5_000, .measured = true, .name = "read" },
            .{ .turn = 0, .start = 2_000, .end = 2_500, .measured = true, .name = "grep" },
            .{ .turn = 1, .start = 6_000, .name = "read", .@"error" = true },
        },
    },
    .{ .run = "r_1", .depth = 1, .name = "scan" },
};

test "profiler model: totals, tools, folds and breaks" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const model: Model = try .init(arena, .{ .lanes = &TEST_LANES });
    try testing.expectEqual(1_000, model.start);
    try testing.expectEqual(8_000, model.end);
    try testing.expectEqual(3, model.total.turns);
    try testing.expectEqual(291_000, model.total.context_max);
    try testing.expectEqual(1, model.folds.len);
    try testing.expectEqual(2, model.folds[0].turn);
    try testing.expectEqual(Cause.fold, model.breaks[0].cause);
    try testing.expectEqual(100_000, model.total.growth());
    // The third turn has no recorded start, and the last call has no result.
    try testing.expectEqual(2, model.gaps);
    try testing.expectEqual(2, model.tools[0].count);
    try testing.expectEqual(1, model.tools[0].timed);
    try testing.expect(model.has_children(0));
    const rows = try model.order(arena, .tools, .{ .column = .total, .descending = false });
    try testing.expectEqualSlices(u32, &.{ 1, 0 }, rows);
}

test "profiler model: zoom keeps the time under the pointer and narrow zones join" {
    var scale: Scale = .fit(1_000, 8_000);
    const before = scale.part(4_000);
    scale.zoom(4_000, 0.5, 7_000);
    try testing.expectApproxEqAbs(before, scale.part(4_000), 1e-9);
    for (0..100) |_| scale.zoom(4_000, 0.5, 7_000);
    try testing.expectApproxEqAbs(SPAN_MS_MIN, scale.span(), 1e-6);

    var wide: Blocks = .{
        .lane = &TEST_LANES[0],
        .kind = .turn,
        .scale = .fit(1_000, 8_000),
        .width = 1000,
        .narrow = 4,
    };
    for (0..3) |i| try testing.expectEqual(i, wide.next().?.first);
    try testing.expectEqual(null, wide.next());

    var tight = wide;
    tight.index = 0;
    tight.width = 4;
    try testing.expectEqual(3, tight.next().?.count);
    try testing.expectEqual(null, tight.next());
}
test "profiler model: a count that rounds up to 1000 takes the next unit" {
    const Case = struct { n: i64, text: []const u8 };
    for ([_]Case{
        .{ .n = 999, .text = "999" },
        .{ .n = 999_499, .text = "999k" },
        .{ .n = 999_999, .text = "1.0M" },
    }) |case| {
        var buffer: [32]u8 = undefined;
        var w: Writer = .fixed(&buffer);
        try write_count(&w, case.n);
        try testing.expectEqualStrings(case.text, w.buffered());
    }
}

test "profiler model: p95, max, TTFT latency histogram, and zone category mapping" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const model: Model = try .init(arena, .{ .lanes = &TEST_LANES });
    try testing.expectEqual(@as(i64, 3000), model.tools[0].p95_ms);
    try testing.expectEqual(@as(i64, 3000), model.tools[0].max_ms);
    try testing.expect(model.ttft_p50_ms > 0);
    try testing.expect(model.ttft_p95_ms >= model.ttft_p50_ms);
    try testing.expect(model.latency_max_ms > 0);
    var total_bins: u32 = 0;
    for (model.latency_bins) |b| total_bins += b;
    try testing.expect(total_bins > 0);
    try testing.expectEqual(ZoneCategory.codemode, tool_category("codemode"));
    try testing.expectEqual(ZoneCategory.check, tool_category("check"));
    try testing.expectEqual(ZoneCategory.tools, tool_category("read"));
}

test "profiler model: TTFT prefers recorded turn.first over answer duration" {
    const lanes = [_]Lane{
        .{
            .run = "s_ttft",
            .turns = &.{
                .{
                    .start = 1_000,
                    .first = 1_900,
                    .answer = 10_000,
                    .end = 12_000,
                    .measured = true,
                },
                .{
                    .start = 13_000,
                    .first = 13_300,
                    .answer = 18_000,
                    .end = 18_000,
                    .measured = true,
                },
                .{
                    .start = 20_000,
                    .first = 0,
                    .answer = 21_500,
                    .end = 22_000,
                    .measured = true,
                },
            },
        },
    };
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const model: Model = try .init(arena_state.allocator(), .{ .lanes = &lanes });
    // Sorted TTFTs: 300ms (recorded first), 900ms (recorded first), 1500ms (fallback answer-start).
    try testing.expectEqual(@as(i64, 900), model.ttft_p50_ms);
    try testing.expectEqual(@as(i64, 1500), model.ttft_p95_ms);
    try testing.expectEqual(@as(i64, 900), model.ttft_mean_ms);
    try testing.expectEqual(@as(i64, 1500), model.latency_max_ms);
}
