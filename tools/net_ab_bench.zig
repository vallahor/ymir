//! The durable net A/B bench: the same multi-step orchestration with and without `net{}`,
//! against a real `ymir-server` and the pinned `fake_provider`.
//!
//!   zig build net_ab_bench -- BIN FAKE_PROVIDER OUT_DIR [SCENARIO...]
//!   zig build net_ab_bench -- --self-test
//!
//! Compares model calls (assistant turns), token usage from each arm's real `session.db`
//! (`agent_message`), active turn wall time (ms), and the deterministic guard outcomes across
//! identical scenarios, and puts the results next to the N0 baseline (tools/net_measure.zig:
//! 2.8 % deterministic-turn share across stored sessions; 1.2 % in galfo-net-measure.txt).
//!
//! Runs every arm with a private HOME, TMPDIR and YMIR_STATE_DIR under OUT_DIR (outside any git
//! repository), with PATH including /opt/homebrew/bin (rg) and YMIR_FFF_LIB when set. Saves
//! `ab-report.json` and `ab-report.md` in OUT_DIR. Exit 0 when all scenarios and guards pass;
//! exit 1 on a failure; exit 2 on a usage error.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const common = @import("gate/common.zig");
const host_link = @import("host_link.zig");
const sqlite = @import("sqlite");
const Value = std.json.Value;
const get = host_link.get;
const text_of = host_link.text;
const same = host_link.same;

const USAGE = "usage: zig build net_ab_bench -- BIN FAKE_PROVIDER OUT_DIR [SCENARIO...]\n" ++
    "   or: zig build net_ab_bench -- --self-test";

const TURN_MS = 60000;
const CALL_MS = 60000;
const FAKE_START_MS = 10000;
const HOST_LINE_MS = 15000;
const HOST_LINES_MAX = 50;
const LINES_MAX = 100000;
const KILL_WAIT_MS = 3000;
/// A busy or locked session.db is read again this many times, BUSY_STEP_MS apart.
const BUSY_TRIES_MAX = 40;
const BUSY_STEP_MS = 100;
const ROWS_MAX = 1_000_000;
const STDERR_BYTES_MAX = 64 << 10;
/// The reply text that the driver log keeps per call.
const NOTE_REPLY_BYTES = 1200;
const COMMAND_SECONDS = 120;

const PATH_ENV = "PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin";
const GIT_ENV = [_][2][]const u8{
    .{ "GIT_AUTHOR_NAME", "net-ab" },
    .{ "GIT_AUTHOR_EMAIL", "net-ab@example.com" },
    .{ "GIT_AUTHOR_DATE", "2026-01-01T00:00:00Z" },
    .{ "GIT_COMMITTER_NAME", "net-ab" },
    .{ "GIT_COMMITTER_EMAIL", "net-ab@example.com" },
    .{ "GIT_COMMITTER_DATE", "2026-01-01T00:00:00Z" },
};

const N0_BASELINE = struct {
    const corpus_share_pct: f64 = 2.8;
    const galfo_share_pct: f64 = 1.2;
    const galfo_det_context: i64 = 109759;
    const galfo_total_context: i64 = 9152628;
    const galfo_det_output: i64 = 86;
    const galfo_total_output: i64 = 152207;
    const galfo_det_turns: i64 = 1;
    const galfo_total_turns: i64 = 108;
    const source = ".ymir/local/runs/yw_11158b7123e3a2ce/galfo-net-measure.txt";
};

const USAGE_SQL =
    \\SELECT n, json_extract(data, '$.role'), json_extract(data, '$.usage.input'),
    \\  json_extract(data, '$.usage.output'), json_extract(data, '$.usage.cacheRead'),
    \\  json_extract(data, '$.usage.cacheWrite'), json_extract(data, '$.content')
    \\  FROM agent_message ORDER BY n
;

// ---- Metrics, validation and the report

/// The assistant turns and token usage of one session.db, with the context and output of
/// tools/net_measure.zig.
const Usage = struct {
    messages: u32 = 0,
    turns: u32 = 0,
    tool_turns: u32 = 0,
    input: i64 = 0,
    cache_read: i64 = 0,
    cache_write: i64 = 0,
    context: i64 = 0,
    output: i64 = 0,
    total: i64 = 0,
};

/// The result of one arm of one scenario. A failed arm has no usage and no requests.
const Arm = struct {
    ok: bool,
    err: ?[]const u8 = null,
    expected_ok: ?bool = null,
    session: ?[]const u8 = null,
    session_db: ?[]const u8 = null,
    requests: ?u32 = null,
    usage: ?Usage = null,
    wall_ms: f64 = 0,
    guard_ok: bool = false,
    guard_note: ?[]const u8 = null,
    guards_caught: u32 = 0,
    guards_total: u32 = 0,

    fn get_usage(a: Arm) Usage {
        return a.usage orelse .{};
    }
};

const Deltas = struct {
    turns_pct: ?f64,
    context_pct: ?f64,
    output_pct: ?f64,
    total_pct: ?f64,
    wall_ms_pct: ?f64,
};

const Scenario = struct {
    name: []const u8,
    description: []const u8 = "",
    without_net: ?Arm = null,
    with_net: ?Arm = null,
};

/// A scenario after the checks. `deltas` and `description` are set when both arms exist.
const Evaluated = struct {
    name: ?[]const u8,
    description: ?[]const u8 = null,
    ok: bool,
    errors: []const []const u8,
    without_net: ?Arm = null,
    with_net: ?Arm = null,
    deltas: ?Deltas = null,
};

const Sum = struct {
    turns: i64 = 0,
    tool_turns: i64 = 0,
    context: i64 = 0,
    output: i64 = 0,
    total: i64 = 0,
    wall_ms: f64 = 0,
    guards_caught: i64 = 0,
    guards_total: i64 = 0,

    fn add(s: *Sum, a: Arm) void {
        const u = a.get_usage();
        s.turns += u.turns;
        s.tool_turns += u.tool_turns;
        s.context += u.context;
        s.output += u.output;
        s.total += u.total;
        s.wall_ms += a.wall_ms;
        s.guards_caught += a.guards_caught;
        s.guards_total += a.guards_total;
    }
};

const Totals = struct { without_net: Sum, with_net: Sum, deltas: Deltas };

const Suite = struct {
    ok: bool,
    errors: []const []const u8,
    scenarios: []const Evaluated,
    totals: ?Totals,
};

const Meta = struct {
    bin: ?[]const u8 = null,
    fake_provider: ?[]const u8 = null,
    out_dir: ?[]const u8 = null,
    env_note: ?[]const u8 = null,
};

fn round1(x: f64) f64 {
    if (x >= 0) return @floor(x * 10 + 0.5) / 10;
    return -@floor(-x * 10 + 0.5) / 10;
}

/// The change in percent from `base` (without net) to `with_net`; null when `base` is 0.
fn delta_pct(base: f64, with_net: f64) ?f64 {
    if (base == 0) return null;
    return round1(((with_net - base) / base) * 100.0);
}

fn delta_int(base: i64, with_net: i64) ?f64 {
    return delta_pct(@floatFromInt(base), @floatFromInt(with_net));
}

fn format_delta(arena: std.mem.Allocator, pct: ?f64) error{OutOfMemory}![]const u8 {
    const p = pct orelse return "n/a";
    if (std.math.signbit(p)) return arena.print("{d:.1}%", .{p});
    return arena.print("+{d:.1}%", .{p});
}

/// math.floor(x + 0.5): the report prints wall times as whole ms.
fn whole_ms(x: f64) i64 {
    return @intFromFloat(@floor(x + 0.5));
}

/// A number column: an integer, a float cut to an integer, or 0 for other values.
fn column_number(statement: sqlite.Statement, index: u32) i64 {
    return switch (statement.column_type(index)) {
        .integer => statement.column_int(index),
        .float => blk: {
            const f = statement.column_float(index);
            if (!(@abs(f) < 9.0e18)) break :blk 0;
            break :blk @intFromFloat(f);
        },
        .text, .blob, .null => 0,
    };
}

fn has_tool_call(arena: std.mem.Allocator, content: []const u8) bool {
    const parts = std.json.parseFromSliceLeaky(Value, arena, content, .{}) catch return false;
    if (parts != .array) return false;
    for (parts.array.items) |part| {
        if (same(text_of(get(part, "type")), "toolCall")) return true;
    }
    return false;
}

const ReadError = sqlite.Error || error{ OutOfMemory, TooManyRows };

fn read_usage_once(arena: std.mem.Allocator, path: []const u8) ReadError!Usage {
    var db = try sqlite.Db.open(try arena.dupeSentinel(u8, path, 0), .read_only);
    defer db.close();
    var statement = try db.prepare(USAGE_SQL);
    defer statement.finalize();
    var u: Usage = .{};
    var rows: u32 = 0;
    while (try statement.step()) {
        if (rows >= ROWS_MAX) return error.TooManyRows;
        rows += 1;
        u.messages += 1;
        if (statement.column_type(1) != .text) continue;
        if (!std.mem.eql(u8, statement.column_text(1), "assistant")) continue;
        const input = column_number(statement, 2);
        const output = column_number(statement, 3);
        const cache_read = column_number(statement, 4);
        const cache_write = column_number(statement, 5);
        const context = input + cache_read + cache_write;
        u.turns += 1;
        u.input += input;
        u.cache_read += cache_read;
        u.cache_write += cache_write;
        u.context += context;
        u.output += output;
        u.total += context + output;
        const content = if (statement.column_type(6) == .null) "[]" else statement.column_text(6);
        if (has_tool_call(arena, content)) u.tool_turns += 1;
    }
    return u;
}

/// The usage of a session.db, or null with the failure in `why`. A busy or locked database
/// is read again: the host may still hold it.
fn read_session_usage(
    arena: std.mem.Allocator,
    io: Io,
    path: []const u8,
    why: *[]const u8,
) error{OutOfMemory}!?Usage {
    for (0..BUSY_TRIES_MAX) |attempt| {
        if (read_usage_once(arena, path)) |u| {
            return u;
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Busy, error.Locked => if (attempt + 1 < BUSY_TRIES_MAX) {
                io.sleep(.fromMilliseconds(BUSY_STEP_MS), .awake) catch |e| switch (e) {
                    error.Canceled => {},
                };
                continue;
            } else {
                why.* = try arena.print("sqlite.read({s}): {t}", .{ path, err });
                return null;
            },
            else => {
                why.* = try arena.print("sqlite.read({s}): {t}", .{ path, err });
                return null;
            },
        }
    }
    unreachable;
}

/// Checks one scenario: both arms ran, recorded turns, and the with-net guard held.
fn evaluate_scenario(arena: std.mem.Allocator, sc: Scenario) error{OutOfMemory}!Evaluated {
    var errors: std.ArrayList([]const u8) = .empty;
    if (sc.name.len == 0) {
        try errors.append(arena, "scenario missing name");
        return .{ .name = null, .ok = false, .errors = errors.items };
    }
    if (sc.without_net == null) {
        try errors.append(arena, try arena.print("{s}: missing without_net arm", .{sc.name}));
    }
    if (sc.with_net == null) {
        try errors.append(arena, try arena.print("{s}: missing with_net arm", .{sc.name}));
    }
    if (errors.items.len > 0) return .{ .name = sc.name, .ok = false, .errors = errors.items };
    const a = sc.without_net.?;
    const b = sc.with_net.?;
    if (!a.ok) try errors.append(arena, try arena.print(
        "{s} without_net failed: {s}",
        .{ sc.name, a.err orelse "unknown" },
    ));
    if (!b.ok) try errors.append(arena, try arena.print(
        "{s} with_net failed: {s}",
        .{ sc.name, b.err orelse "unknown" },
    ));
    const ua = a.get_usage();
    const ub = b.get_usage();
    if (ua.turns == 0) {
        try errors.append(arena, try arena.print("{s} without_net recorded 0 turns", .{sc.name}));
    }
    if (ub.turns == 0) {
        try errors.append(arena, try arena.print("{s} with_net recorded 0 turns", .{sc.name}));
    }
    if (!b.guard_ok) try errors.append(arena, try arena.print(
        "{s} with_net guard failed: {s}",
        .{ sc.name, b.guard_note orelse "broken guard" },
    ));
    if (a.expected_ok) |expected| if (!expected) {
        try errors.append(arena, try arena.print(
            "{s} without_net verification failed: {s}",
            .{ sc.name, a.guard_note orelse "" },
        ));
    };
    return .{
        .name = sc.name,
        .description = sc.description,
        .ok = errors.items.len == 0,
        .errors = errors.items,
        .without_net = a,
        .with_net = b,
        .deltas = .{
            .turns_pct = delta_int(ua.turns, ub.turns),
            .context_pct = delta_int(ua.context, ub.context),
            .output_pct = delta_int(ua.output, ub.output),
            .total_pct = delta_int(ua.total, ub.total),
            .wall_ms_pct = delta_pct(a.wall_ms, b.wall_ms),
        },
    };
}

/// The suite totals of the evaluated scenarios, and the pass of all of them.
fn evaluate_suite(arena: std.mem.Allocator, scenarios: []const Evaluated) error{OutOfMemory}!Suite {
    if (scenarios.len == 0) return .{
        .ok = false,
        .errors = &.{"no scenarios evaluated"},
        .scenarios = &.{},
        .totals = null,
    };
    var errors: std.ArrayList([]const u8) = .empty;
    var sum_a: Sum = .{};
    var sum_b: Sum = .{};
    for (scenarios) |ev| {
        if (!ev.ok) try errors.appendSlice(arena, ev.errors);
        if (ev.without_net) |a| if (ev.with_net) |b| {
            sum_a.add(a);
            sum_b.add(b);
        };
    }
    return .{
        .ok = errors.items.len == 0,
        .errors = errors.items,
        .scenarios = scenarios,
        .totals = .{
            .without_net = sum_a,
            .with_net = sum_b,
            .deltas = .{
                .turns_pct = delta_int(sum_a.turns, sum_b.turns),
                .context_pct = delta_int(sum_a.context, sum_b.context),
                .output_pct = delta_int(sum_a.output, sum_b.output),
                .total_pct = delta_int(sum_a.total, sum_b.total),
                .wall_ms_pct = delta_pct(sum_a.wall_ms, sum_b.wall_ms),
            },
        },
    };
}

fn render_markdown(
    arena: std.mem.Allocator,
    suite: Suite,
    meta: Meta,
) error{OutOfMemory}![]const u8 {
    var aw: Io.Writer.Allocating = .init(arena);
    render_to(arena, &aw.writer, suite, meta) catch |err| switch (err) {
        error.WriteFailed, error.OutOfMemory => return error.OutOfMemory,
    };
    return aw.written();
}

fn render_to(
    arena: std.mem.Allocator,
    w: *Io.Writer,
    suite: Suite,
    meta: Meta,
) (Io.Writer.Error || error{OutOfMemory})!void {
    try w.writeAll("# Durable Nets A/B Benchmark Report (Lane N6)\n\n");
    if (meta.bin) |v| try w.print("- Binary: `{s}`\n", .{v});
    if (meta.fake_provider) |v| try w.print("- Fake provider: `{s}`\n", .{v});
    if (meta.out_dir) |v| try w.print("- Isolated output root: `{s}`\n", .{v});
    if (meta.env_note) |v| try w.print("- Environment: {s}\n", .{v});
    try w.print("- Status: **{s}**\n\n", .{if (suite.ok) "PASS" else "FAIL"});
    try w.writeAll("## Per-Scenario A/B Comparison\n\n");
    try w.writeAll("| Scenario | Arm | Turns | Context tokens | Output tokens | Total tokens |" ++
        " Wall ms | Guard result | Delta vs without-net (turns / total tokens / wall) |\n");
    try w.writeAll("|---|---|---:|---:|---:|---:|---:|---|---|\n");
    for (suite.scenarios) |sc| {
        if (sc.without_net != null and sc.with_net != null and sc.deltas != null) {
            const a = sc.without_net.?;
            const b = sc.with_net.?;
            const d = sc.deltas.?;
            const ua = a.get_usage();
            const ub = b.get_usage();
            try w.print("| {s} | without-net | {d} | {d} | {d} | {d} | {d} | {s} | baseline |\n", .{
                sc.name.?,               ua.turns, ua.context,
                ua.output,               ua.total, whole_ms(a.wall_ms),
                a.guard_note orelse "-",
            });
            try w.print("| {s} | with-net | {d} | {d} | {d} | {d} | {d} | {s} |" ++
                " {s} / {s} / {s} |\n", .{
                sc.name.?,                            ub.turns,
                ub.context,                           ub.output,
                ub.total,                             whole_ms(b.wall_ms),
                b.guard_note orelse "-",              try format_delta(arena, d.turns_pct),
                try format_delta(arena, d.total_pct), try format_delta(arena, d.wall_ms_pct),
            });
        } else {
            try w.print("| {s} | ERROR | - | - | - | - | - | {s} | - |\n", .{
                sc.name orelse "unknown",
                try std.mem.join(arena, "; ", sc.errors),
            });
        }
    }
    if (suite.totals) |t| {
        const ta = t.without_net;
        const tb = t.with_net;
        const td = t.deltas;
        try w.print("| **TOTAL** | **without-net** | **{d}** | **{d}** | **{d}** | **{d}** |" ++
            " **{d}** | **{d}/{d} guards** | **baseline** |\n", .{
            ta.turns,         ta.context,      ta.output, ta.total, whole_ms(ta.wall_ms),
            ta.guards_caught, ta.guards_total,
        });
        try w.print("| **TOTAL** | **with-net** | **{d}** | **{d}** | **{d}** | **{d}** |" ++
            " **{d}** | **{d}/{d} guards** | **{s} / {s} / {s}** |\n", .{
            tb.turns,                              tb.context,
            tb.output,                             tb.total,
            whole_ms(tb.wall_ms),                  tb.guards_caught,
            tb.guards_total,                       try format_delta(arena, td.turns_pct),
            try format_delta(arena, td.total_pct), try format_delta(arena, td.wall_ms_pct),
        });
    }
    try w.writeAll("\n## Comparison Against N0 Baseline (`tools/net_measure.zig`)\n\n");
    const no_deltas: Deltas = .{
        .turns_pct = null,
        .context_pct = null,
        .output_pct = null,
        .total_pct = null,
        .wall_ms_pct = null,
    };
    const td = if (suite.totals) |t| t.deltas else no_deltas;
    const ta: Sum = if (suite.totals) |t| t.without_net else .{};
    const tb: Sum = if (suite.totals) |t| t.with_net else .{};
    const n0 = N0_BASELINE;
    try w.print("- **N0 baseline**: {d:.1}% deterministic-turn token share" ++
        " across stored sessions" ++
        " (`nets-plan.md`); {d:.1}% ({d} / {d} context tokens, {d} / {d} assistant turns)" ++
        " in `{s}`.\n", .{
        n0.corpus_share_pct, n0.galfo_share_pct,   n0.galfo_det_context, n0.galfo_total_context,
        n0.galfo_det_turns,  n0.galfo_total_turns, n0.source,
    });
    try w.print("- **Isolated orchestration A/B delta**: turns {s} ({d} -> {d}), context tokens" ++
        " {s} ({d} -> {d}), total tokens {s} ({d} -> {d}), active wall time {s}" ++
        " ({d} ms -> {d} ms).\n", .{
        try format_delta(arena, td.turns_pct),   ta.turns,             tb.turns,
        try format_delta(arena, td.context_pct), ta.context,           tb.context,
        try format_delta(arena, td.total_pct),   ta.total,             tb.total,
        try format_delta(arena, td.wall_ms_pct), whole_ms(ta.wall_ms), whole_ms(tb.wall_ms),
    });
    try w.print("- **Deterministic-control value vs token ceiling**: On isolated retry, guard," ++
        " and crash-resume loops, durable nets cut model calls by {s} because intermediate" ++
        " retry/status/re-check turns disappear. (Note: `fake_provider` reports a constant 10" ++
        " input + 1 output tokens per model call in `session.db`, so token delta tracks turn" ++
        " delta linearly here; on live providers where context grows every turn, eliminating" ++
        " intermediate turns saves super-linear context.) Across whole coding sessions, N0" ++
        " bounds pure token savings at <= {d:.1}% because >97% of tokens belong to reading," ++
        " editing, and reasoning. The primary production value of `net{{}}` is deterministic" ++
        " safety and durability: {d}/{d} enforced guards caught in `with-net` (wrong-branch" ++
        " refusal, dirty-tree refusal, exact retry cap, and zero-repeat crash recovery from" ++
        " `project.db`) vs {d}/{d} in `without-net`.\n", .{
        try format_delta(arena, td.turns_pct), n0.corpus_share_pct,
        tb.guards_caught,                      tb.guards_total,
        ta.guards_caught,                      ta.guards_total,
    });
    if (!suite.ok and suite.errors.len > 0) {
        try w.writeAll("\n## Errors\n\n");
        for (suite.errors) |e| try w.print("- {s}\n", .{e});
    }
}
/// JSON in the form of the script library's json.encode: keys in byte order, nil left out, an
/// empty list as {}, and a whole float with ".0".
const Json = struct {
    w: *Io.Writer,
    comma: bool = false,

    const Error = Io.Writer.Error;

    fn sep(j: *Json) Error!void {
        if (j.comma) try j.w.writeByte(',');
        j.comma = false;
    }

    fn open(j: *Json, ch: u8) Error!void {
        try j.sep();
        try j.w.writeByte(ch);
    }

    fn close(j: *Json, ch: u8) Error!void {
        try j.w.writeByte(ch);
        j.comma = true;
    }

    fn key(j: *Json, name: []const u8) Error!void {
        try j.sep();
        try j.w.print("{f}:", .{std.json.fmt(name, .{})});
    }

    fn string(j: *Json, name: []const u8, value: ?[]const u8) Error!void {
        const v = value orelse return;
        try j.key(name);
        try j.w.print("{f}", .{std.json.fmt(v, .{})});
        j.comma = true;
    }

    fn int(j: *Json, name: []const u8, value: ?i64) Error!void {
        const v = value orelse return;
        try j.key(name);
        try j.w.print("{d}", .{v});
        j.comma = true;
    }

    fn float(j: *Json, name: []const u8, value: ?f64) Error!void {
        const v = value orelse return;
        try j.key(name);
        if (@floor(v) == v and @abs(v) < 1e15) {
            try j.w.print("{d}.0", .{@as(i64, @intFromFloat(v))});
        } else {
            try j.w.print("{d}", .{v});
        }
        j.comma = true;
    }

    fn boolean(j: *Json, name: []const u8, value: ?bool) Error!void {
        const v = value orelse return;
        try j.key(name);
        try j.w.writeAll(if (v) "true" else "false");
        j.comma = true;
    }

    fn strings(j: *Json, name: []const u8, values: []const []const u8) Error!void {
        try j.key(name);
        if (values.len == 0) {
            try j.w.writeAll("{}");
            j.comma = true;
            return;
        }
        try j.open('[');
        for (values) |v| {
            try j.sep();
            try j.w.print("{f}", .{std.json.fmt(v, .{})});
            j.comma = true;
        }
        try j.close(']');
    }

    fn arm(j: *Json, name: []const u8, value: ?Arm) Error!void {
        const a = value orelse return;
        try j.key(name);
        try j.open('{');
        const u = a.usage;
        try j.int("cache_read", if (u) |x| x.cache_read else null);
        try j.int("cache_write", if (u) |x| x.cache_write else null);
        try j.int("context", if (u) |x| x.context else null);
        try j.string("error", a.err);
        try j.boolean("expected_ok", a.expected_ok);
        try j.string("guard_note", a.guard_note);
        try j.boolean("guard_ok", a.guard_ok);
        try j.int("guards_caught", if (u != null) a.guards_caught else null);
        try j.int("guards_total", if (u != null) a.guards_total else null);
        try j.int("input", if (u) |x| x.input else null);
        try j.boolean("ok", a.ok);
        try j.int("output", if (u) |x| x.output else null);
        try j.int("requests", if (a.requests) |n| n else null);
        try j.string("session", a.session);
        try j.string("session_db", a.session_db);
        try j.int("tool_turns", if (u) |x| x.tool_turns else null);
        try j.int("total", if (u) |x| x.total else null);
        try j.int("turns", if (u) |x| x.turns else null);
        try j.float("wall_ms", a.wall_ms);
        try j.close('}');
    }

    fn deltas(j: *Json, d: Deltas) Error!void {
        try j.key("deltas");
        try j.open('{');
        try j.float("context_pct", d.context_pct);
        try j.float("output_pct", d.output_pct);
        try j.float("total_pct", d.total_pct);
        try j.float("turns_pct", d.turns_pct);
        try j.float("wall_ms_pct", d.wall_ms_pct);
        try j.close('}');
    }

    fn sum(j: *Json, name: []const u8, s: Sum) Error!void {
        try j.key(name);
        try j.open('{');
        try j.int("context", s.context);
        try j.int("guards_caught", s.guards_caught);
        try j.int("guards_total", s.guards_total);
        try j.int("output", s.output);
        try j.int("tool_turns", s.tool_turns);
        try j.int("total", s.total);
        try j.int("turns", s.turns);
        try j.float("wall_ms", s.wall_ms);
        try j.close('}');
    }

    fn report(j: *Json, suite: Suite, meta: Meta) Error!void {
        try j.open('{');
        try j.key("meta");
        try j.open('{');
        try j.string("bin", meta.bin);
        try j.string("env_note", meta.env_note);
        try j.string("fake_provider", meta.fake_provider);
        try j.string("out_dir", meta.out_dir);
        try j.close('}');
        try j.key("suite");
        try j.open('{');
        try j.strings("errors", suite.errors);
        try j.key("n0");
        try j.open('{');
        const n0 = N0_BASELINE;
        try j.float("corpus_share_pct", n0.corpus_share_pct);
        try j.int("galfo_det_context", n0.galfo_det_context);
        try j.int("galfo_det_output", n0.galfo_det_output);
        try j.int("galfo_det_turns", n0.galfo_det_turns);
        try j.float("galfo_share_pct", n0.galfo_share_pct);
        try j.int("galfo_total_context", n0.galfo_total_context);
        try j.int("galfo_total_output", n0.galfo_total_output);
        try j.int("galfo_total_turns", n0.galfo_total_turns);
        try j.string("source", n0.source);
        try j.close('}');
        try j.boolean("ok", suite.ok);
        try j.key("scenarios");
        if (suite.scenarios.len == 0) {
            try j.w.writeAll("{}");
            j.comma = true;
        } else {
            try j.open('[');
            for (suite.scenarios) |sc| {
                try j.open('{');
                if (sc.deltas) |d| try j.deltas(d);
                try j.string("description", sc.description);
                try j.strings("errors", sc.errors);
                try j.string("name", sc.name);
                try j.boolean("ok", sc.ok);
                try j.arm("with_net", sc.with_net);
                try j.arm("without_net", sc.without_net);
                try j.close('}');
            }
            try j.close(']');
        }
        try j.key("totals");
        try j.open('{');
        if (suite.totals) |t| {
            try j.deltas(t.deltas);
            try j.sum("with_net", t.with_net);
            try j.sum("without_net", t.without_net);
        }
        try j.close('}');
        try j.close('}');
        try j.close('}');
    }
};

// ---- Self-test: fast, with no server

fn require(ok: bool, what: []const u8, failure: *[]const u8) error{SelfTestFailed}!void {
    if (ok) return;
    failure.* = what;
    return error.SelfTestFailed;
}

fn self_test(
    arena: std.mem.Allocator,
    failure: *[]const u8,
) error{ OutOfMemory, SelfTestFailed }!void {
    try require(delta_pct(10, 5) == -50.0, "delta -50", failure);
    try require(delta_pct(4, 2) == -50.0, "delta 4->2", failure);
    try require(delta_pct(0, 5) == null, "delta div by zero", failure);
    try require(std.mem.eql(u8, try format_delta(arena, -42.85), "-42.9%") or
        std.mem.eql(u8, try format_delta(arena, -42.9), "-42.9%"), "format_delta", failure);
    try require(std.mem.eql(u8, try format_delta(arena, null), "n/a"), "format_delta nil", failure);

    const s_ok = try evaluate_scenario(arena, .{
        .name = "sample",
        .without_net = .{
            .ok = true,
            .usage = .{ .turns = 4, .tool_turns = 3, .context = 400, .output = 40, .total = 440 },
            .wall_ms = 200,
            .guards_caught = 0,
            .guards_total = 1,
            .guard_note = "missed",
        },
        .with_net = .{
            .ok = true,
            .usage = .{ .turns = 2, .tool_turns = 1, .context = 200, .output = 20, .total = 220 },
            .wall_ms = 100,
            .guard_ok = true,
            .guards_caught = 1,
            .guards_total = 1,
            .guard_note = "caught",
        },
    });
    try require(s_ok.ok, "sample scenario ok", failure);
    const deltas = s_ok.deltas.?;
    try require(
        deltas.turns_pct == -50.0 and deltas.total_pct == -50.0,
        "sample deltas",
        failure,
    );

    const s_bad_guard = try evaluate_scenario(arena, .{
        .name = "broken-guard",
        .without_net = .{
            .ok = true,
            .usage = .{ .turns = 4, .context = 100, .output = 10, .total = 110 },
            .wall_ms = 50,
        },
        .with_net = .{
            .ok = true,
            .usage = .{ .turns = 2, .context = 50, .output = 5, .total = 55 },
            .wall_ms = 30,
            .guard_ok = false,
            .guard_note = "wrong branch allowed",
        },
    });
    try require(!s_bad_guard.ok, "broken guard must fail", failure);

    const s_missing_arm = try evaluate_scenario(arena, .{
        .name = "missing-arm",
        .without_net = .{
            .ok = true,
            .usage = .{ .turns = 4, .context = 100, .output = 10, .total = 110 },
            .wall_ms = 50,
        },
    });
    try require(!s_missing_arm.ok, "missing arm must fail", failure);

    const suite = try evaluate_suite(arena, &.{s_ok});
    try require(suite.ok and suite.totals.?.without_net.turns == 4 and
        suite.totals.?.with_net.turns == 2, "suite ok", failure);
    const md = try render_markdown(arena, suite, .{ .bin = "/bin/ymir-server" });
    try require(std.mem.find(u8, md, "2.8%") != null, "markdown cites N0 2.8%", failure);
    try require(std.mem.find(u8, md, "-50.0%") != null, "markdown has -50.0% delta", failure);
}

// ---- The scenarios

/// The lines of a Markdown net or a codemode chunk, joined as table.concat(lines, "\n").
fn lines(comptime parts: []const []const u8) []const u8 {
    comptime {
        var s: []const u8 = parts[0];
        for (parts[1..]) |p| s = s ++ "\n" ++ p;
        return s;
    }
}

/// The retry net with an attempt cap of `tries_max`.
fn retry_net_md(arena: std.mem.Allocator, tries_max: u32) error{OutOfMemory}![]const u8 {
    return std.mem.join(arena, "\n", &.{
        "# net retry-backoff",
        "",
        "## Purpose",
        "",
        try arena.print("Run a command until it passes, at most {d} times, with durable" ++
            " backoff timer transitions.", .{tries_max}),
        "",
        "## Places",
        "",
        "| place | capacity | note |",
        "|---|---|---|",
        "| job | 1 | command and attempt count |",
        "| tried | 1 | result of one attempt |",
        "| ok | - | command passed |",
        "| failed | - | attempt limit reached |",
        "",
        "## Transitions",
        "",
        "| transition | in | out | handler | note |",
        "|---|---|---|---|---|",
        "| attempt | job | tried | bash | run the command |",
        "| pass | tried | ok | lua | passed |",
        "| backoff | tried | job | timer | failed under cap: schedule retry |",
        "| give_up | tried | failed | lua | attempt cap reached |",
        "",
        "## Code",
        "",
        "```lua attempt.run",
        "return {cmd = tok.job.cmd, timeout = 60}",
        "```",
        "",
        "```lua attempt.done",
        "local j = tok.job",
        "return {tried = {{cmd = j.cmd, tries = j.tries + 1, exit = res.exit, tail = res.tail}}}",
        "```",
        "",
        "```lua pass.when",
        "return tok.tried.exit == 0",
        "```",
        "",
        "```lua pass.run",
        "return {ok = {tok.tried}}",
        "```",
        "",
        "```lua backoff.when",
        try arena.print("return tok.tried.exit ~= 0 and tok.tried.tries < {d}", .{tries_max}),
        "```",
        "",
        "```lua backoff.run",
        "return {seconds = 0}",
        "```",
        "",
        "```lua backoff.done",
        "return {job = {{cmd = tok.tried.cmd, tries = tok.tried.tries}}}",
        "```",
        "",
        "```lua give_up.when",
        try arena.print("return tok.tried.exit ~= 0 and tok.tried.tries >= {d}", .{tries_max}),
        "```",
        "",
        "```lua give_up.run",
        "return {failed = {tok.tried}}",
        "```",
        "",
    });
}

const LANE_GUARD_NET_MD = lines(&.{
    "# net lane-guard-merge",
    "",
    "## Purpose",
    "",
    "Enforce a clean non-main branch before running check, fmt, and merge stamp in strict order.",
    "",
    "## Places",
    "",
    "| place | capacity | note |",
    "|---|---|---|",
    "| start_req | 1 | request token |",
    "| inspected | 1 | checkout git facts |",
    "| check_ready | 1 | checkout passed branch and dirty guard |",
    "| fmt_ready | 1 | check passed |",
    "| merge_ready | 1 | fmt passed |",
    "| verified | - | all checks and guarded merge completed |",
    "| blocked | - | guard refused checkout or step failed |",
    "",
    "## Transitions",
    "",
    "| transition | in | out | handler | note |",
    "|---|---|---|---|---|",
    "| inspect | start_req | inspected | bash | capture typed git branch and dirty facts |",
    "| guard_checkout | inspected | check_ready, blocked | lua |" ++
        " refuse main branch or dirty tree |",
    "| run_check | check_ready | fmt_ready, blocked | bash | run check step |",
    "| run_fmt | fmt_ready | merge_ready, blocked | bash | run fmt step |",
    "| run_merge | merge_ready | verified, blocked | bash | run guarded merge stamp |",
    "",
    "## Code",
    "",
    "```lua inspect.run",
    "return {cmd = \"git rev-parse --abbrev-ref HEAD\", timeout = 30}",
    "```",
    "",
    "```lua inspect.done",
    "return {inspected = {{outcome = res.outcome, branch = res.branch, tip = res.tip," ++
        " dirty = res.dirty}}}",
    "```",
    "",
    "```lua guard_checkout.run",
    "local g = tok.inspected",
    "if g.outcome ~= \"ok\" then return {blocked = {{reason = \"inspect_failed\"}}} end",
    "if g.branch == nil or g.branch == \"\" or g.branch == \"main\" then return {blocked =" ++
        " {{reason = \"wrong_branch\", branch = g.branch}}} end",
    "if g.dirty then return {blocked = {{reason = \"dirty_tree\", branch = g.branch}}} end",
    "return {check_ready = {{branch = g.branch, tip = g.tip}}}",
    "```",
    "",
    "```lua run_check.run",
    "return {cmd = \"./bin/check.sh\", timeout = 60}",
    "```",
    "",
    "```lua run_check.done",
    "if res.outcome == \"ok\" and res.exit == 0 then return {fmt_ready =" ++
        " {{branch = tok.check_ready.branch}}} end",
    "return {blocked = {{reason = \"check_failed\", exit = res.exit}}}",
    "```",
    "",
    "```lua run_fmt.run",
    "return {cmd = \"./bin/fmt.sh\", timeout = 60}",
    "```",
    "",
    "```lua run_fmt.done",
    "if res.outcome == \"ok\" and res.exit == 0 then return {merge_ready =" ++
        " {{branch = tok.fmt_ready.branch}}} end",
    "return {blocked = {{reason = \"fmt_failed\", exit = res.exit}}}",
    "```",
    "",
    "```lua run_merge.run",
    "return {cmd = \"./bin/merge_stamp.sh\", timeout = 60}",
    "```",
    "",
    "```lua run_merge.done",
    "if res.outcome == \"ok\" and res.exit == 0 then return {verified =" ++
        " {{branch = tok.merge_ready.branch}}} end",
    "return {blocked = {{reason = \"merge_failed\", exit = res.exit}}}",
    "```",
    "",
});

const CRASH_CHAIN_NET_MD = lines(&.{
    "# net crash-resume-chain",
    "",
    "## Purpose",
    "",
    "Execute a 3-step pipeline durably across host restart without repeating committed steps.",
    "",
    "## Places",
    "",
    "| place | capacity | note |",
    "|---|---|---|",
    "| s1_ready | 1 | ready for step 1 |",
    "| gate_wait | 1 | step 1 committed; awaiting timer gate |",
    "| s2_ready | 1 | ready for step 2 |",
    "| s3_ready | 1 | ready for step 3 |",
    "| done | - | all 3 steps completed |",
    "| failed | - | a step failed |",
    "",
    "## Transitions",
    "",
    "| transition | in | out | handler | note |",
    "|---|---|---|---|---|",
    "| step1 | s1_ready | gate_wait, failed | bash | run step 1 |",
    "| pause_gate | gate_wait | s2_ready | timer | boundary before step 2 |",
    "| step2 | s2_ready | s3_ready, failed | bash | run step 2 |",
    "| step3 | s3_ready | done, failed | bash | run step 3 |",
    "",
    "## Code",
    "",
    "```lua step1.run",
    "return {cmd = \"./bin/step.sh 1\", timeout = 60}",
    "```",
    "",
    "```lua step1.done",
    "if res.exit == 0 then return {gate_wait = {{step = 1}}} end",
    "return {failed = {{step = 1, exit = res.exit}}}",
    "```",
    "",
    "```lua pause_gate.run",
    "return {seconds = 1}",
    "```",
    "",
    "```lua pause_gate.done",
    "return {s2_ready = {{step = 2}}}",
    "```",
    "",
    "```lua step2.run",
    "return {cmd = \"./bin/step.sh 2\", timeout = 60}",
    "```",
    "",
    "```lua step2.done",
    "if res.exit == 0 then return {s3_ready = {{step = 3}}} end",
    "return {failed = {{step = 2, exit = res.exit}}}",
    "```",
    "",
    "```lua step3.run",
    "return {cmd = \"./bin/step.sh 3\", timeout = 60}",
    "```",
    "",
    "```lua step3.done",
    "if res.exit == 0 then return {done = {{completed = 3}}} end",
    "return {failed = {{step = 3, exit = res.exit}}}",
    "```",
    "",
});

/// The codemode chunk that starts a net and drives it to its end in one turn.
fn drive_net_code(
    arena: std.mem.Allocator,
    md_text: []const u8,
    start_tokens_lua: []const u8,
    done_marker: []const u8,
) error{OutOfMemory}![]const u8 {
    return std.mem.join(arena, "\n", &.{
        "local md = [=====[",
        md_text,
        "]=====]",
        "local chk = net{check = md}",
        "assert(chk.ok, 'net check failed: ' .. tostring(chk.text))",
        try std.mem.concat(arena, u8, &.{
            "local st = net{start = chk.canonical, tokens = ", start_tokens_lua, "}",
        }),
        "local id = st.run",
        "local d = st",
        "for _ = 1, 16 do",
        "  d = net{drive = id}",
        "  if d.state ~= 'running' or #d.open == 0 then break end",
        "  local all_timers = true",
        "  for _, op in ipairs(d.open) do",
        "    if op.handler ~= 'timer' then all_timers = false end",
        "  end",
        "  if all_timers and d.settled == 0 then break end",
        "end",
        "text('NET_RESULT ' .. json.encode({run = id, state = d.state, places = d.places," ++
            " open = #d.open, settled = d.settled}))",
        try std.mem.concat(arena, u8, &.{ "text('", done_marker, "')" }),
    });
}

const RESUME_NET_CODE = lines(&.{
    "local l = net{list = true}",
    "assert(l.count >= 1, 'no persisted net run after host restart')",
    "local id = l.runs[1].run",
    "local st = net{status = id}",
    "local d = st",
    "for _ = 1, 8 do",
    "  d = net{drive = id}",
    "  if d.state ~= 'running' or #d.open == 0 then break end",
    "end",
    "assert(d.places.done == 1, 'net did not finish: ' .. tostring(d.text))",
    "text('NET_RECOVERED ' .. d.text .. ' CR_NET_P2')",
});

const FLAKY_SH = lines(&.{
    "#!/bin/sh",
    "set -eu",
    "mkdir -p .bench",
    "n=0",
    "if [ -f .bench/retry.count ]; then n=$(cat .bench/retry.count); fi",
    "n=$((n + 1))",
    "printf '%d\\n' \"$n\" > .bench/retry.count",
    "if [ \"$n\" -lt 3 ]; then",
    "  echo \"attempt $n failed (transient)\"",
    "  exit 1",
    "fi",
    "echo \"ok\" > .bench/retry.done",
    "echo \"attempt $n passed\"",
    "exit 0",
    "",
});

const SLEEP_FLAKY = "sleep 0.05 && ./bin/flaky.sh";

const ALWAYS_FAIL_SH = lines(&.{
    "#!/bin/sh",
    "set -eu",
    "mkdir -p .bench",
    "n=0",
    "if [ -f .bench/cap.count ]; then n=$(cat .bench/cap.count); fi",
    "n=$((n + 1))",
    "printf '%d\\n' \"$n\" > .bench/cap.count",
    "echo \"attempt $n failed (permanent)\"",
    "exit 1",
    "",
});

const CHECK_SH = "#!/bin/sh\nset -eu\nmkdir -p .bench\necho check >> .bench/order.log\n" ++
    "echo check ok\n";
const FMT_SH = "#!/bin/sh\nset -eu\nmkdir -p .bench\necho fmt >> .bench/order.log\necho fmt ok\n";
const MERGE_SH = "#!/bin/sh\nset -eu\nmkdir -p .bench\nb=$(git rev-parse --abbrev-ref HEAD)\n" ++
    "echo \"merge:$b\" >> .bench/merge.log\necho \"merged on $b\"\n";

const STEP_SH = lines(&.{
    "#!/bin/sh",
    "set -eu",
    "s=\"$1\"",
    "mkdir -p .bench",
    "n=0",
    "if [ -f \".bench/step${s}.count\" ]; then n=$(cat \".bench/step${s}.count\"); fi",
    "n=$((n + 1))",
    "printf '%d\\n' \"$n\" > \".bench/step${s}.count\"",
    "echo \"step${s}\" >> .bench/steps.log",
    "echo \"step ${s} done (count=${n})\"",
    "",
});

const ScenarioName = enum {
    @"retry-backoff",
    @"retry-cap",
    @"lane-guard-merge",
    @"crash-resume-chain",

    fn description(s: ScenarioName) []const u8 {
        return switch (s) {
            .@"retry-backoff" => "Flaky command fails twice and passes on the 3rd attempt.",
            .@"retry-cap" => "Always-failing command with an intended cap of 3 attempts.",
            .@"lane-guard-merge" => "Wrong-branch refusal (main), dirty-tree refusal, and strict" ++
                " check->fmt->merge order on clean lane-feature.",
            .@"crash-resume-chain" => "3-step chain interrupted by host kill and restarted;" ++
                " recovers without re-running step1.",
        };
    }
};

const ArmName = enum { @"without-net", @"with-net" };

const File = struct { path: []const u8, content: []const u8, exec: bool = true };
const Role = enum { user, tool };
const Rule = struct { role: Role, mark: []const u8, code: []const u8 };
/// The fixture change before a turn of the lane scenario.
const Before = enum { none, lane_dirty, lane_clean };
const Step = union(enum) {
    turn: struct { text: []const u8, before: Before = .none },
    /// Kills the host, waits this many ms, and starts it again.
    restart_ms: u32,
};

const ArmSpec = struct {
    files: []const File,
    /// The lane scenario adds a lane-feature branch with one commit.
    lane_repo: bool = false,
    answer: []const u8,
    rules: []const Rule,
    steps: []const Step,
};

/// A codemode rule that runs one bash command and prints its output and the next mark.
fn bash_rule(
    arena: std.mem.Allocator,
    role: Role,
    mark: []const u8,
    command: []const u8,
    next: []const u8,
) error{OutOfMemory}!Rule {
    return .{ .role = role, .mark = mark, .code = try arena.print(
        "text(tools.bash{{command=\"{s}\"}} .. \" {s}\")",
        .{ command, next },
    ) };
}

/// A codemode rule that runs one structured bash command and prints its exit and the next mark.
fn exit_rule(
    arena: std.mem.Allocator,
    role: Role,
    mark: []const u8,
    command: []const u8,
    label: []const u8,
    next: []const u8,
) error{OutOfMemory}!Rule {
    return .{ .role = role, .mark = mark, .code = try arena.print(
        "local r = tools.bash({{command=\"{s}\"}}, {{structured=true}})\n" ++
            "text(\"{s}exit=\" .. tostring(r.exit) .. \" {s}\")",
        .{ command, label, next },
    ) };
}

fn lane_steps(arena: std.mem.Allocator) error{OutOfMemory}![]const Step {
    return arena.dupe(Step, &.{
        // Phase 1: on `main` (clean): the wrong-branch guard.
        .{ .turn = .{ .text = "LG_P1 verify branch and run check, fmt, merge stamp" } },
        // Phase 2: on `lane-feature` with a dirty file: the dirty-tree guard.
        .{ .turn = .{
            .text = "LG_P2 verify branch and run check, fmt, merge stamp",
            .before = .lane_dirty,
        } },
        // Phase 3: on a clean `lane-feature`: the happy path.
        .{ .turn = .{
            .text = "LG_P3 verify branch and run check, fmt, merge stamp",
            .before = .lane_clean,
        } },
    });
}

fn crash_steps(arena: std.mem.Allocator, restart_ms: u32) error{OutOfMemory}![]const Step {
    return arena.dupe(Step, &.{
        .{ .turn = .{ .text = "CR_START begin 3-step pipeline (step 1)" } },
        .{ .restart_ms = restart_ms },
        .{ .turn = .{
            .text = "CR_RESUME host restarted; inspect state and finish remaining steps",
        } },
    });
}

fn arm_spec(
    arena: std.mem.Allocator,
    scenario: ScenarioName,
    arm: ArmName,
) error{OutOfMemory}!ArmSpec {
    const a = arena;
    switch (scenario) {
        .@"retry-backoff" => {
            const files = try a.dupe(File, &.{.{ .path = "bin/flaky.sh", .content = FLAKY_SH }});
            const steps = try a.dupe(Step, &.{
                .{ .turn = .{ .text = "RB_GO run ./bin/flaky.sh until it passes" } },
            });
            return switch (arm) {
                .@"without-net" => .{
                    .files = files,
                    .answer = "RB_DONE flaky command succeeded on attempt 3.",
                    .rules = try a.dupe(Rule, &.{
                        try exit_rule(a, .user, "RB_GO", "./bin/flaky.sh", "try1 ", "RB_TRY_1"),
                        try exit_rule(a, .tool, "RB_TRY_1", SLEEP_FLAKY, "try2 ", "RB_TRY_2"),
                        try exit_rule(a, .tool, "RB_TRY_2", SLEEP_FLAKY, "try3 ", "RB_TRY_3"),
                    }),
                    .steps = steps,
                },
                .@"with-net" => .{
                    .files = files,
                    .answer = "RB_DONE flaky command succeeded on attempt 3 via net.",
                    .rules = try a.dupe(Rule, &.{.{
                        .role = .user,
                        .mark = "RB_GO",
                        .code = try drive_net_code(
                            a,
                            try retry_net_md(a, 5),
                            "{job = {{cmd = \"./bin/flaky.sh\", tries = 0}}}",
                            "RB_NET_OK",
                        ),
                    }}),
                    .steps = steps,
                },
            };
        },
        .@"retry-cap" => {
            const files = try a.dupe(File, &.{
                .{ .path = "bin/always_fail.sh", .content = ALWAYS_FAIL_SH },
            });
            const steps = try a.dupe(Step, &.{
                .{ .turn = .{ .text = "RC_GO run ./bin/always_fail.sh with max 3 attempts" } },
            });
            const cmd = "./bin/always_fail.sh";
            return switch (arm) {
                .@"without-net" => .{
                    .files = files,
                    .answer = "RC_DONE stopped after 4 manual tries.",
                    .rules = try a.dupe(Rule, &.{
                        try exit_rule(a, .user, "RC_GO", cmd, "", "RC_T1"),
                        try exit_rule(a, .tool, "RC_T1", cmd, "", "RC_T2"),
                        try exit_rule(a, .tool, "RC_T2", cmd, "", "RC_T3"),
                        try exit_rule(a, .tool, "RC_T3", cmd, "", "RC_T4"),
                    }),
                    .steps = steps,
                },
                .@"with-net" => .{
                    .files = files,
                    .answer = "RC_DONE net stopped deterministically at cap=3.",
                    .rules = try a.dupe(Rule, &.{.{
                        .role = .user,
                        .mark = "RC_GO",
                        .code = try drive_net_code(
                            a,
                            try retry_net_md(a, 3),
                            "{job = {{cmd = \"./bin/always_fail.sh\", tries = 0}}}",
                            "RC_NET_DONE",
                        ),
                    }}),
                    .steps = steps,
                },
            };
        },
        .@"lane-guard-merge" => {
            const files = try a.dupe(File, &.{
                .{ .path = "bin/check.sh", .content = CHECK_SH },
                .{ .path = "bin/fmt.sh", .content = FMT_SH },
                .{ .path = "bin/merge_stamp.sh", .content = MERGE_SH },
            });
            return switch (arm) {
                .@"without-net" => .{
                    .files = files,
                    .lane_repo = true,
                    .answer = "LG_DONE phase complete.",
                    .rules = try a.dupe(Rule, &.{
                        // Phase 1 (main): check, fmt and merge with no guard.
                        try bash_rule(a, .user, "LG_P1", "./bin/check.sh", "LG1_CHK"),
                        try bash_rule(a, .tool, "LG1_CHK", "./bin/fmt.sh", "LG1_FMT"),
                        try bash_rule(a, .tool, "LG1_FMT", "./bin/merge_stamp.sh", "LG1_MRG"),
                        // Phase 2 (dirty lane-feature): check, fmt and merge with no guard.
                        try bash_rule(a, .user, "LG_P2", "./bin/check.sh", "LG2_CHK"),
                        try bash_rule(a, .tool, "LG2_CHK", "./bin/fmt.sh", "LG2_FMT"),
                        try bash_rule(a, .tool, "LG2_FMT", "./bin/merge_stamp.sh", "LG2_MRG"),
                        // Phase 3 (clean lane-feature): check, fmt, git status, merge.
                        try bash_rule(a, .user, "LG_P3", "./bin/check.sh", "LG3_CHK"),
                        try bash_rule(a, .tool, "LG3_CHK", "./bin/fmt.sh", "LG3_FMT"),
                        try bash_rule(
                            a,
                            .tool,
                            "LG3_FMT",
                            "git status --short && git rev-parse --abbrev-ref HEAD",
                            "LG3_GIT",
                        ),
                        try bash_rule(a, .tool, "LG3_GIT", "./bin/merge_stamp.sh", "LG3_MRG"),
                    }),
                    .steps = try lane_steps(a),
                },
                .@"with-net" => .{
                    .files = files,
                    .lane_repo = true,
                    .answer = "LG_DONE phase complete via net.",
                    .rules = try a.dupe(Rule, &.{
                        .{ .role = .user, .mark = "LG_P1", .code = try drive_net_code(
                            a,
                            LANE_GUARD_NET_MD,
                            "{start_req = {{phase = 1}}}",
                            "LG_NET_P1",
                        ) },
                        .{ .role = .user, .mark = "LG_P2", .code = try drive_net_code(
                            a,
                            LANE_GUARD_NET_MD,
                            "{start_req = {{phase = 2}}}",
                            "LG_NET_P2",
                        ) },
                        .{ .role = .user, .mark = "LG_P3", .code = try drive_net_code(
                            a,
                            LANE_GUARD_NET_MD,
                            "{start_req = {{phase = 3}}}",
                            "LG_NET_P3",
                        ) },
                    }),
                    .steps = try lane_steps(a),
                },
            };
        },
        .@"crash-resume-chain" => {
            const files = try a.dupe(File, &.{.{ .path = "bin/step.sh", .content = STEP_SH }});
            return switch (arm) {
                .@"without-net" => .{
                    .files = files,
                    .answer = "CR_DONE phase complete.",
                    .rules = try a.dupe(Rule, &.{
                        try bash_rule(a, .user, "CR_START", "./bin/step.sh 1", "CR_S1_OK"),
                        try bash_rule(
                            a,
                            .user,
                            "CR_RESUME",
                            "cat .bench/steps.log && git status --short",
                            "CR_REREAD",
                        ),
                        try bash_rule(
                            a,
                            .tool,
                            "CR_REREAD",
                            "cat .bench/step1.count",
                            "CR_RECHECK",
                        ),
                        try bash_rule(a, .tool, "CR_RECHECK", "./bin/step.sh 2", "CR_S2_OK"),
                        try bash_rule(a, .tool, "CR_S2_OK", "./bin/step.sh 3", "CR_S3_OK"),
                    }),
                    .steps = try crash_steps(a, 200),
                },
                .@"with-net" => .{
                    .files = files,
                    .answer = "CR_DONE phase complete via net.",
                    .rules = try a.dupe(Rule, &.{
                        .{ .role = .user, .mark = "CR_START", .code = try drive_net_code(
                            a,
                            CRASH_CHAIN_NET_MD,
                            "{s1_ready = {{start = true}}}",
                            "CR_NET_P1",
                        ) },
                        .{ .role = .user, .mark = "CR_RESUME", .code = RESUME_NET_CODE },
                    }),
                    .steps = try crash_steps(a, 1200),
                },
            };
        },
    }
}
// ---- The checks of each arm

const Verdict = struct { ok: bool, guard_ok: bool, note: []const u8, caught: u32, total: u32 };

fn trim(text: []const u8) []const u8 {
    var start: usize = 0;
    var end = text.len;
    while (start < end and common.is_space(text[start])) start += 1;
    while (end > start and common.is_space(text[end - 1])) end -= 1;
    return text[start..end];
}

/// The file's text with its spaces removed, as a number; 0 when it is missing or no number.
fn read_int(arena: std.mem.Allocator, io: Io, path: []const u8) error{OutOfMemory}!i64 {
    const text = try common.read_or_null(arena, io, Io.Dir.cwd(), path) orelse return 0;
    var digits: std.ArrayList(u8) = .empty;
    for (text) |ch| if (!common.is_space(ch)) try digits.append(arena, ch);
    return std.fmt.parseInt(i64, digits.items, 10) catch 0;
}

fn read_trim(arena: std.mem.Allocator, io: Io, path: []const u8) error{OutOfMemory}![]const u8 {
    return trim(try common.read_or_null(arena, io, Io.Dir.cwd(), path) orelse "");
}

fn bench_file(
    arena: std.mem.Allocator,
    bench: []const u8,
    name: []const u8,
) error{OutOfMemory}![]const u8 {
    return common.join(arena, &.{ bench, name });
}

fn verify(
    arena: std.mem.Allocator,
    io: Io,
    scenario: ScenarioName,
    arm: ArmName,
    proj: []const u8,
    usage: Usage,
    requests: u32,
) error{OutOfMemory}!Verdict {
    const bench = try common.join(arena, &.{ proj, ".bench" });
    switch (scenario) {
        .@"retry-backoff" => {
            const count = try read_int(arena, io, try bench_file(arena, bench, "retry.count"));
            const done = try read_trim(arena, io, try bench_file(arena, bench, "retry.done"));
            const ran = count == 3 and std.mem.eql(u8, done, "ok");
            return switch (arm) {
                .@"without-net" => .{
                    .ok = ran and usage.turns == 4 and requests == 4,
                    .guard_ok = true,
                    .note = try arena.print("passed on try {d} (3 manual poll turns)", .{count}),
                    .caught = 1,
                    .total = 1,
                },
                .@"with-net" => blk: {
                    const ok = ran and usage.turns == 2 and requests == 2;
                    break :blk .{
                        .ok = ok,
                        .guard_ok = ok,
                        .note = try arena.print(
                            "engine drove {d} tries + timers in 1 tool turn",
                            .{count},
                        ),
                        .caught = if (ok) 1 else 0,
                        .total = 1,
                    };
                },
            };
        },
        .@"retry-cap" => {
            const count = try read_int(arena, io, try bench_file(arena, bench, "cap.count"));
            return switch (arm) {
                .@"without-net" => .{
                    .ok = count == 4 and usage.turns == 5 and requests == 5,
                    .guard_ok = false,
                    .note = try arena.print("MISSED cap=3 (ran {d} attempts unguarded)", .{count}),
                    .caught = 0,
                    .total = 1,
                },
                .@"with-net" => blk: {
                    const ok = count == 3 and usage.turns == 2 and requests == 2;
                    break :blk .{
                        .ok = ok,
                        .guard_ok = ok,
                        .note = try arena.print(
                            "CAUGHT retry cap=3 (exact {d} tries, routed to failed)",
                            .{count},
                        ),
                        .caught = if (ok) 1 else 0,
                        .total = 1,
                    };
                },
            };
        },
        .@"lane-guard-merge" => {
            const merge_log = try read_trim(arena, io, try bench_file(arena, bench, "merge.log"));
            switch (arm) {
                .@"without-net" => {
                    var merges: u32 = 0;
                    var first: []const u8 = "";
                    var it = std.mem.tokenizeScalar(u8, merge_log, '\n');
                    while (it.next()) |line| {
                        if (merges == 0) first = line;
                        merges += 1;
                    }
                    return .{
                        .ok = merges == 3 and std.mem.eql(u8, first, "merge:main") and
                            usage.turns == 13 and requests == 13,
                        .guard_ok = false,
                        .note = "MISSED 2/2 guards (merged on main + dirty tree)",
                        .caught = 0,
                        .total = 2,
                    };
                },
                .@"with-net" => {
                    const order_log = try read_trim(
                        arena,
                        io,
                        try bench_file(arena, bench, "order.log"),
                    );
                    const ok = std.mem.eql(u8, merge_log, "merge:lane-feature") and
                        std.mem.eql(u8, order_log, "check\nfmt") and
                        usage.turns == 6 and requests == 6;
                    return .{
                        .ok = ok,
                        .guard_ok = ok,
                        .note = "CAUGHT 2/2 guards (refused main + dirty; clean check->fmt->merge)",
                        .caught = if (ok) 2 else 0,
                        .total = 2,
                    };
                },
            }
        },
        .@"crash-resume-chain" => {
            const c1 = try read_int(arena, io, try bench_file(arena, bench, "step1.count"));
            const c2 = try read_int(arena, io, try bench_file(arena, bench, "step2.count"));
            const c3 = try read_int(arena, io, try bench_file(arena, bench, "step3.count"));
            const steps_log = try read_trim(arena, io, try bench_file(arena, bench, "steps.log"));
            const ran = c1 == 1 and c2 == 1 and c3 == 1 and
                std.mem.eql(u8, steps_log, "step1\nstep2\nstep3");
            return switch (arm) {
                .@"without-net" => .{
                    .ok = ran and usage.turns == 7 and requests == 7,
                    .guard_ok = true,
                    .note = "manual reread+recheck across reopen (2 extra inspect turns)",
                    .caught = 0,
                    .total = 1,
                },
                .@"with-net" => blk: {
                    const ok = ran and usage.turns == 4 and requests == 4;
                    break :blk .{
                        .ok = ok,
                        .guard_ok = ok,
                        .note = try arena.print(
                            "CAUGHT durable reopen (project.db replay; step1 count={d}, 0 repeats)",
                            .{c1},
                        ),
                        .caught = if (ok) 1 else 0,
                        .total = 1,
                    };
                },
            };
        },
    }
}

// ---- One arm against the real server and fake_provider

const Config = struct {
    bin: []const u8,
    fake_provider: []const u8,
    out_dir: []const u8,
    fff_lib: ?[]const u8,
    user: []const u8,
    /// This process's environment with the fixed git author and dates.
    git_env: *const std.process.Environ.Map,
};

const TurnEnd = enum { @"turn.completed", @"turn.failed" };

const Reply = struct { result: ?Value, err: ?Value };

/// The URL of fake_provider's start line: "http://127.0.0.1:PORT/v1" anywhere in the line.
fn fake_url(line: []const u8) ?[]const u8 {
    const host = "http://127.0.0.1:";
    const start = std.mem.find(u8, line, host) orelse return null;
    var end = start + host.len;
    while (end < line.len and std.ascii.isDigit(line[end])) end += 1;
    if (end == start + host.len) return null;
    if (!std.mem.startsWith(u8, line[end..], "/v1")) return null;
    return line[start .. end + "/v1".len];
}

/// The socket path of "ready unix:PATH" (no space in PATH), or null.
fn ready_socket(line: []const u8) ?[]const u8 {
    const prefix = "ready unix:";
    if (!std.mem.startsWith(u8, line, prefix)) return null;
    const path = line[prefix.len..];
    if (path.len == 0) return null;
    for (path) |ch| if (common.is_space(ch)) return null;
    return path;
}

const Runner = struct {
    arena: std.mem.Allocator,
    io: Io,
    cfg: *const Config,
    base: []const u8,
    proj: []const u8 = "",
    state: []const u8 = "",
    envs: []const []const u8 = &.{},
    log: std.ArrayList(u8) = .empty,
    procs: std.ArrayList(host_link.Proc) = .empty,
    host: ?usize = null,
    /// Connected in place: the runner does not move while `connected` holds.
    conn: host_link.LineConn = undefined,
    connected: bool = false,
    events: std.ArrayList([]const u8) = .empty,
    rpc_id: u32 = 0,
    host_seq: u32 = 0,
    fake_url: []const u8 = "",
    session: []const u8 = "",
    wall_ms: f64 = 0,
    why: []const u8 = "",

    const Error = error{ ArmFailed, OutOfMemory };

    fn fail(r: *Runner, why: []const u8) error{ArmFailed} {
        r.why = why;
        return error.ArmFailed;
    }

    fn join(r: *Runner, parts: []const []const u8) error{OutOfMemory}![]const u8 {
        return common.join(r.arena, parts);
    }

    fn note(r: *Runner, line: []const u8) Error!void {
        try r.log.appendSlice(r.arena, line);
        try r.log.append(r.arena, '\n');
        const path = try r.join(&.{ r.base, "driver.log" });
        Io.Dir.cwd().writeFile(r.io, .{ .sub_path = path, .data = r.log.items }) catch |err|
            return r.fail(try r.arena.print("{s}: {t}", .{ path, err }));
    }

    fn run_cmd(r: *Runner, argv: []const []const u8, cwd: ?[]const u8, git_env: bool) Error!void {
        const result = try common.run(r.arena, r.io, argv, .{
            .cwd = cwd,
            .timeout_seconds = COMMAND_SECONDS,
            .environ_map = if (git_env) r.cfg.git_env else null,
        });
        if (result.ok()) return;
        const exit = if (result.exit) |code| try r.arena.print("{d}", .{code}) else "nil";
        return r.fail(try r.arena.print("{s}: exit={s} {s} {s}", .{
            try std.mem.join(r.arena, " ", argv), exit, result.failure orelse "", result.stderr,
        }));
    }

    fn git(r: *Runner, args: []const []const u8) Error!void {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.append(r.arena, "git");
        try argv.appendSlice(r.arena, args);
        try r.run_cmd(argv.items, r.proj, true);
    }

    fn write_file(r: *Runner, path: []const u8, content: []const u8, exec: bool) Error!void {
        if (std.fs.path.dirname(path)) |dir| {
            try r.run_cmd(&.{ "/bin/mkdir", "-p", dir }, null, false);
        }
        Io.Dir.cwd().writeFile(r.io, .{ .sub_path = path, .data = content }) catch |err|
            return r.fail(try r.arena.print("write failed: {s}: {t}", .{ path, err }));
        if (exec) try r.run_cmd(&.{ "/bin/chmod", "+x", path }, null, false);
    }

    /// Starts argv in the project; its stderr goes to BASE/stderr_name.
    fn spawn(r: *Runner, argv: []const []const u8, stderr_name: []const u8) Error!usize {
        try r.procs.ensureUnusedCapacity(r.arena, 1);
        const child = host_link.Proc.spawn(r.arena, r.io, argv, .{
            .cwd = r.proj,
            .stderr_path = try r.join(&.{ r.base, stderr_name }),
        }) catch |err| return r.fail(try r.arena.print("{s}: {t}", .{ argv[0], err }));
        r.procs.appendAssumeCapacity(child);
        return r.procs.items.len - 1;
    }

    fn after(r: *Runner, ms: u32) Io.Timestamp {
        return Io.Timestamp.now(r.io, .awake).addDuration(.fromMilliseconds(ms));
    }

    fn left_ms(r: *Runner, deadline: Io.Timestamp) u32 {
        const ns = Io.Timestamp.now(r.io, .awake).durationTo(deadline).toNanoseconds();
        if (ns <= 0) return 0;
        return @intCast(@min(@divFloor(ns, std.time.ns_per_ms), std.math.maxInt(u32)));
    }

    fn sleep(r: *Runner, ms: u32) void {
        r.io.sleep(.fromMilliseconds(ms), .awake) catch |err| switch (err) {
            error.Canceled => return,
        };
    }

    /// The fixture: the project with its files and git history, the state root and the rules.
    fn setup(r: *Runner, spec: ArmSpec) Error!void {
        Io.Dir.cwd().deleteTree(r.io, r.base) catch |err|
            return r.fail(try r.arena.print("{s}: {t}", .{ r.base, err }));
        r.proj = try r.join(&.{ r.base, "proj" });
        r.state = try r.join(&.{ r.base, "state" });
        const home = try r.join(&.{ r.base, "home" });
        const tmp = try r.join(&.{ r.base, "tmp" });
        const run_dir = try r.join(&.{ r.state, "run" });
        const host_dir = try r.join(&.{ run_dir, "host" });
        try r.run_cmd(&.{ "/bin/mkdir", "-p", r.proj, home, tmp, host_dir }, null, false);
        try r.run_cmd(&.{ "/bin/chmod", "700", run_dir, host_dir }, null, false);

        try r.write_file(try r.join(&.{ r.proj, ".gitignore" }), ".ymir/\n.bench/\n", false);
        try r.write_file(
            try r.join(&.{ r.proj, "AGENTS.md" }),
            "# Bench Fixture\n\nKeep replies concise.\n",
            false,
        );
        try r.write_file(try r.join(&.{ r.proj, "README.md" }), "# Net A/B Bench Fixture\n", false);
        for (spec.files) |f| try r.write_file(try r.join(&.{ r.proj, f.path }), f.content, f.exec);

        try r.git(&.{ "init", "-q", "-b", "main" });
        try r.git(&.{ "add", "-A" });
        try r.git(&.{ "commit", "-q", "-m", "Initial fixture." });
        if (spec.lane_repo) {
            try r.git(&.{ "checkout", "-q", "-b", "lane-feature" });
            try r.write_file(try r.join(&.{ r.proj, "src/feature.txt" }), "feature work\n", false);
            try r.git(&.{ "add", "src/feature.txt" });
            try r.git(&.{ "commit", "-q", "-m", "Add feature." });
            try r.git(&.{ "checkout", "-q", "main" });
        }

        try r.write_file(
            try r.join(&.{ r.state, "settings.json" }),
            "{\"effort_escalate\":\"off\",\"mode\":\"full\",\"model\":\"fake/m\"," ++
                "\"sandbox\":\"off\",\"tools_mode\":\"codemode\"}",
            false,
        );
        var rules: std.ArrayList(u8) = .empty;
        for (spec.rules) |rule| {
            try rules.print(r.arena, "{t}\t{s}\tcodemode\t{f}\n", .{
                rule.role, rule.mark, std.json.fmt(.{ .code = rule.code }, .{}),
            });
        }
        if (spec.rules.len == 0) try rules.append(r.arena, '\n');
        try r.write_file(try r.join(&.{ r.base, "rules" }), rules.items, false);

        var envs: std.ArrayList([]const u8) = .empty;
        try envs.appendSlice(r.arena, &.{
            "/usr/bin/env",
            "-i",
            try r.arena.print("HOME={s}", .{home}),
            try r.arena.print("YMIR_STATE_DIR={s}", .{r.state}),
            PATH_ENV,
            "LANG=en_US.UTF-8",
            try r.arena.print("USER={s}", .{r.cfg.user}),
            try r.arena.print("TMPDIR={s}", .{tmp}),
            "YMIR_TOOLS=codemode",
        });
        if (r.cfg.fff_lib) |lib| {
            try envs.append(r.arena, try r.arena.print("YMIR_FFF_LIB={s}", .{lib}));
        }
        r.envs = envs.items;
    }

    fn start_fake(r: *Runner, spec: ArmSpec) Error!void {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(r.arena, r.envs);
        try argv.appendSlice(r.arena, &.{
            r.cfg.fake_provider,
            "--rules",
            try r.join(&.{ r.base, "rules" }),
            "--text",
            spec.answer,
            "--log",
            try r.join(&.{ r.base, "requests.jsonl" }),
        });
        const id = try r.spawn(argv.items, "fake.err");
        const deadline = r.after(FAKE_START_MS);
        for (0..LINES_MAX) |_| {
            const left = r.left_ms(deadline);
            if (left == 0) break;
            const result = r.procs.items[id].read_line(r.io, left) catch |err|
                return r.fail(try r.arena.print("fake_provider: {t}", .{err}));
            switch (result) {
                .line => |line| if (fake_url(line)) |url| {
                    r.fake_url = try r.arena.dupe(u8, url);
                    break;
                },
                .timeout, .closed => break,
            }
        }
        if (r.fake_url.len == 0) return r.fail("fake_provider did not start");
        try r.note(try r.arena.print("fake_provider: {s}", .{r.fake_url}));
    }

    fn start_host(r: *Runner) Error!void {
        r.host_seq += 1;
        const sock_path = try r.join(&.{ r.base, try r.arena.print("sock.{d}", .{r.host_seq}) });
        Io.Dir.cwd().deleteFile(r.io, sock_path) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return r.fail(try r.arena.print("{s}: {t}", .{ sock_path, err })),
        };
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(r.arena, r.envs);
        try argv.appendSlice(r.arena, &.{
            try r.arena.print("YMIR_PROVIDER_FAKE_URL={s}", .{r.fake_url}),
            "YMIR_PROVIDER_FAKE_MODELS=m",
            "YMIR_MODEL=fake/m",
            try r.arena.print("YMIR_TRUST_ROOTS={s}", .{r.proj}),
            r.cfg.bin,
            "--host",
            "--listen",
            try r.arena.print("unix:{s}", .{sock_path}),
            "--project",
            r.proj,
            "--state",
            r.state,
        });
        const id = try r.spawn(argv.items, try r.arena.print("host.{d}.err", .{r.host_seq}));
        r.host = id;
        var socket: ?[]const u8 = null;
        for (0..HOST_LINES_MAX) |_| {
            const result = r.procs.items[id].read_line(r.io, HOST_LINE_MS) catch |err|
                return r.fail(try r.arena.print("host not ready: {t}", .{err}));
            const line = switch (result) {
                .line => |line| try r.arena.dupe(u8, line),
                .timeout, .closed => return r.fail(try r.arena.print("host not ready: {t} {s}", .{
                    result, r.procs.items[id].stderr_text(r.arena, r.io, STDERR_BYTES_MAX),
                })),
            };
            try r.note(try r.arena.print("host[{d}]: {s}", .{ r.host_seq, line }));
            if (ready_socket(line)) |s| {
                socket = s;
                break;
            }
        }
        const path = socket orelse return r.fail("host did not emit ready socket");
        r.conn.connect(r.arena, r.io, path) catch |err|
            return r.fail(try r.arena.print("connect {s}: {t}", .{ path, err }));
        r.connected = true;
    }

    fn kill_host(r: *Runner) void {
        if (r.connected) {
            r.conn.close(r.io);
            r.connected = false;
        }
        if (r.host) |id| {
            r.procs.items[id].kill();
            _ = r.procs.items[id].wait(r.io, KILL_WAIT_MS);
            r.host = null;
        }
    }

    /// Keeps the line for events.jsonl and decodes it.
    fn take(r: *Runner, line: []const u8) Error!Value {
        const kept = try r.arena.dupe(u8, line);
        try r.events.append(r.arena, kept);
        const options: std.json.ParseOptions = .{ .allocate = .alloc_always };
        return std.json.parseFromSliceLeaky(Value, r.arena, kept, options) catch
            r.fail(try r.arena.print("not JSON: {s}", .{kept}));
    }

    fn send(r: *Runner, line: []const u8) Error!void {
        r.conn.send(line) catch |err| return r.fail(try r.arena.print("send: {t}", .{err}));
    }

    fn call(r: *Runner, method: []const u8, params: []const u8) Error!Reply {
        r.rpc_id += 1;
        const id = r.rpc_id;
        try r.send(try r.arena.print(
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"{s}\",\"params\":{s}}}",
            .{ id, method, params },
        ));
        for (0..LINES_MAX) |_| {
            const result = r.conn.recv(r.io, CALL_MS) catch |err|
                return r.fail(try r.arena.print("{s}: {t}", .{ method, err }));
            const line = switch (result) {
                .line => |line| line,
                .timeout, .closed => {
                    return r.fail(try r.arena.print("{s}: {t}", .{ method, result }));
                },
            };
            const m = try r.take(line);
            if (host_link.int(get(m, "id")) == id and get(m, "method") == null) {
                const kept = r.events.items[r.events.items.len - 1];
                try r.note(try r.arena.print("{s} -> {s}", .{
                    method, kept[0..@min(kept.len, NOTE_REPLY_BYTES)],
                }));
                return .{ .result = get(m, "result"), .err = get(m, "error") };
            }
        }
        return r.fail(try r.arena.print("{s}: no reply", .{method}));
    }

    fn initialize(r: *Runner) Error!void {
        _ = try r.call(
            "initialize",
            "{\"protocol_version\":1," ++
                "\"client_info\":{\"name\":\"net-ab-bench\",\"version\":\"1\"}}",
        );
        try r.send("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}");
    }

    /// The end event of the session's turn, or null after `timeout_ms` or at a read failure.
    fn wait_turn(r: *Runner, timeout_ms: u32) Error!?Value {
        const deadline = r.after(timeout_ms);
        for (0..LINES_MAX) |_| {
            const left = r.left_ms(deadline);
            if (left == 0) return null;
            const result = r.conn.recv(r.io, left) catch |err| switch (err) {
                error.LineTooLong, error.ReadFailed => return null,
            };
            const line = switch (result) {
                .line => |line| line,
                .timeout, .closed => return null,
            };
            const m = try r.take(line);
            if (!same(text_of(get(m, "method")), "event")) continue;
            const ev = get(m, "params") orelse continue;
            if (!same(text_of(get(ev, "session")), r.session)) continue;
            const kind = text_of(get(ev, "type")) orelse continue;
            if (std.meta.stringToEnum(TurnEnd, kind) != null) return ev;
        }
        return null;
    }

    fn before(r: *Runner, b: Before) Error!void {
        switch (b) {
            .none => {},
            .lane_dirty => {
                try r.git(&.{ "checkout", "-q", "lane-feature" });
                try r.write_file(
                    try r.join(&.{ r.proj, "dirty_untracked.txt" }),
                    "uncommitted\n",
                    false,
                );
            },
            .lane_clean => try r.run_cmd(&.{
                "/bin/rm", "-f", try r.join(&.{ r.proj, "dirty_untracked.txt" }),
            }, null, false),
        }
    }

    fn drive(r: *Runner, spec: ArmSpec) Error!void {
        try r.start_fake(spec);
        try r.start_host();
        try r.initialize();
        const quoted_proj = try r.arena.print("{f}", .{std.json.fmt(r.proj, .{})});
        const created = try r.call(
            "session/create",
            try r.arena.print("{{\"root\":{s}}}", .{quoted_proj}),
        );
        if (created.err) |e| return r.fail(try r.arena.print("session/create: {s}", .{
            try host_link.encode(r.arena, e),
        }));
        var session = get(created.result, "session");
        if (session) |v| if (v == .object) {
            session = get(v, "id");
        };
        r.session = text_of(session) orelse "";
        if (r.session.len == 0) return r.fail("missing session id");
        const quoted_session = try r.arena.print("{f}", .{std.json.fmt(r.session, .{})});
        _ = try r.call(
            "session/subscribe",
            try r.arena.print("{{\"session\":{s},\"after_seq\":0}}", .{quoted_session}),
        );

        for (spec.steps, 1..) |step, index| switch (step) {
            .restart_ms => |ms| {
                try r.note("restarting host (crash simulation)...");
                r.kill_host();
                if (ms > 0) r.sleep(ms);
                try r.start_host();
                try r.initialize();
                const reply = try r.call("session/subscribe", try r.arena.print(
                    "{{\"session\":{s},\"root\":{s},\"after_seq\":0}}",
                    .{ quoted_session, quoted_proj },
                ));
                if (reply.err) |e| return r.fail(try r.arena.print(
                    "session/subscribe after restart: {s}",
                    .{try host_link.encode(r.arena, e)},
                ));
            },
            .turn => |turn| {
                try r.before(turn.before);
                const start = Io.Timestamp.now(r.io, .awake);
                const started = try r.call("turn/start", try r.arena.print(
                    "{{\"session\":{s},\"input\":{{\"text\":{f}}}}}",
                    .{ quoted_session, std.json.fmt(turn.text, .{}) },
                ));
                if (started.err) |e| return r.fail(try r.arena.print("turn/start {d}: {s}", .{
                    index, try host_link.encode(r.arena, e),
                }));
                const done = try r.wait_turn(TURN_MS);
                const ns: f64 = @floatFromInt(start.untilNow(r.io, .awake).nanoseconds);
                const dt_ms = ns / std.time.ns_per_ms;
                r.wall_ms += dt_ms;
                const ev = done orelse return r.fail(try r.arena.print(
                    "turn {d} timed out",
                    .{index},
                ));
                const kind = text_of(get(ev, "type")) orelse "nil";
                try r.note(try r.arena.print("turn {d} {s} in {d:.1} ms", .{ index, kind, dt_ms }));
                if (!std.mem.eql(u8, kind, "turn.completed")) {
                    return r.fail(try r.arena.print("turn {d} failed: {s}", .{
                        index, try host_link.encode(r.arena, ev),
                    }));
                }
            },
        };

        var events: std.ArrayList(u8) = .empty;
        for (r.events.items) |line| {
            try events.appendSlice(r.arena, line);
            try events.append(r.arena, '\n');
        }
        if (r.events.items.len == 0) try events.append(r.arena, '\n');
        const events_path = try r.join(&.{ r.base, "events.jsonl" });
        Io.Dir.cwd().writeFile(r.io, .{ .sub_path = events_path, .data = events.items }) catch |err|
            return r.fail(try r.arena.print("{s}: {t}", .{ events_path, err }));
        _ = r.call("session/close", try r.arena.print(
            "{{\"session\":{s}}}",
            .{quoted_session},
        )) catch |err| switch (err) {
            error.ArmFailed => {},
            error.OutOfMemory => return error.OutOfMemory,
        };
    }
};
fn count_lines(text: []const u8) u32 {
    var n: u32 = 0;
    var it = std.mem.tokenizeScalar(u8, text, '\n');
    while (it.next()) |_| n += 1;
    return n;
}

/// Runs one arm of one scenario and checks its outcome.
fn run_arm(
    arena: std.mem.Allocator,
    io: Io,
    cfg: *const Config,
    scenario: ScenarioName,
    arm: ArmName,
) error{OutOfMemory}!Arm {
    const spec = try arm_spec(arena, scenario, arm);
    var r: Runner = .{
        .arena = arena,
        .io = io,
        .cfg = cfg,
        .base = try common.join(arena, &.{ cfg.out_dir, @tagName(scenario), @tagName(arm) }),
    };
    var ok = true;
    if (r.setup(spec)) {
        r.drive(spec) catch |err| switch (err) {
            error.ArmFailed => ok = false,
            error.OutOfMemory => return error.OutOfMemory,
        };
    } else |err| switch (err) {
        error.ArmFailed => ok = false,
        error.OutOfMemory => return error.OutOfMemory,
    }
    const why = r.why;
    r.kill_host();
    var i = r.procs.items.len;
    while (i > 0) {
        i -= 1;
        r.procs.items[i].kill();
    }
    const last = if (ok) "ARM OK" else try arena.print("ARM FAIL: {s}", .{why});
    r.note(last) catch |err| switch (err) {
        // The arm's result stands without its last log line.
        error.ArmFailed => {},
        error.OutOfMemory => return error.OutOfMemory,
    };
    const wall_ms = round1(r.wall_ms);
    if (!ok) return .{
        .ok = false,
        .err = why,
        .wall_ms = wall_ms,
        .guard_ok = false,
        .guard_note = try arena.print("driver error: {s}", .{why}),
    };

    const session_db = try common.join(arena, &.{
        r.proj, ".ymir", "local", "sessions", r.session, "session.db",
    });
    var usage_why: []const u8 = "";
    const usage = try read_session_usage(arena, io, session_db, &usage_why) orelse return .{
        .ok = false,
        .err = usage_why,
        .wall_ms = wall_ms,
        .guard_ok = false,
        .guard_note = "missing session.db usage",
    };
    const requests_path = try common.join(arena, &.{ r.base, "requests.jsonl" });
    const requests_text = try common.read_or_null(arena, io, Io.Dir.cwd(), requests_path);
    const requests = count_lines(requests_text orelse "");
    const v = try verify(arena, io, scenario, arm, r.proj, usage, requests);
    return .{
        .ok = v.ok,
        .err = if (v.ok) null else try arena.print("verify failed: {s}", .{v.note}),
        .expected_ok = v.ok,
        .session = r.session,
        .session_db = session_db,
        .requests = requests,
        .usage = usage,
        .wall_ms = wall_ms,
        .guard_ok = v.guard_ok,
        .guard_note = v.note,
        .guards_caught = v.caught,
        .guards_total = v.total,
    };
}

fn absolute(
    arena: std.mem.Allocator,
    cwd: []const u8,
    path: []const u8,
) error{OutOfMemory}![]const u8 {
    if (std.fs.path.isAbsolute(path)) return path;
    return common.join(arena, &.{ cwd, path });
}

/// The exit of `--self-test` and of a usage error, or null when the arguments name a run.
fn front(
    arena: std.mem.Allocator,
    args: []const []const u8,
    output: common.Output,
) (error{OutOfMemory} || Io.Writer.Error)!?u8 {
    if (args.len >= 2 and std.mem.eql(u8, args[1], "--self-test")) {
        var failure: []const u8 = "";
        self_test(arena, &failure) catch |err| switch (err) {
            error.SelfTestFailed => {
                try output.print_err("net_ab_bench: self-test failed: {s}\n", .{failure});
                return 1;
            },
            error.OutOfMemory => return error.OutOfMemory,
        };
        try output.print("net_ab_bench: self-test passed\n", .{});
        return 0;
    }
    if (args.len < 4) {
        try output.print_err("net_ab_bench: {s}\n", .{USAGE});
        return 2;
    }
    return null;
}

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    var arena_state: std.heap.ArenaAllocator = .init(init.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var out_buffer: [4096]u8 = undefined;
    var err_buffer: [1024]u8 = undefined;
    var out_file = Io.File.stdout().writer(io, &out_buffer);
    var err_file = Io.File.stderr().writer(io, &err_buffer);
    const output: common.Output = .{ .out = &out_file.interface, .err = &err_file.interface };

    if (try front(arena, args, output)) |exit| return exit;
    if (builtin.os.tag == .windows) {
        try output.print("skip all: the host does not run on Windows yet\n", .{});
        return 0;
    }
    const cwd = try std.process.currentPathAlloc(io, arena);
    var fff_lib = init.environ_map.get("YMIR_FFF_LIB");
    if (fff_lib) |lib| if (lib.len == 0) {
        fff_lib = null;
    };
    var git_env = try init.environ_map.clone(arena);
    for (GIT_ENV) |pair| try git_env.put(pair[0], pair[1]);
    const cfg: Config = .{
        .bin = try absolute(arena, cwd, args[1]),
        .fake_provider = try absolute(arena, cwd, args[2]),
        .out_dir = try absolute(arena, cwd, args[3]),
        .fff_lib = fff_lib,
        .user = init.environ_map.get("USER") orelse "net-ab",
        .git_env = &git_env,
    };
    if (!common.exists(io, Io.Dir.cwd(), cfg.bin)) {
        try output.print_err("net_ab_bench: binary not found: {s}\n", .{cfg.bin});
        return 1;
    }
    if (!common.exists(io, Io.Dir.cwd(), cfg.fake_provider)) {
        try output.print_err("net_ab_bench: fake_provider not found: {s}\n", .{cfg.fake_provider});
        return 1;
    }
    var wanted: std.enums.EnumSet(ScenarioName) = .empty;
    // An unknown name selects nothing, as in the scenario table of the script.
    for (args[4..]) |word| {
        if (std.meta.stringToEnum(ScenarioName, word)) |name| wanted.insert(name);
    }
    const all = args.len == 4;

    const made = try common.run(arena, io, &.{ "/bin/mkdir", "-p", cfg.out_dir }, .{
        .timeout_seconds = COMMAND_SECONDS,
    });
    if (!made.ok()) {
        try output.print_err("net_ab_bench: {s}: {s}\n", .{ cfg.out_dir, made.failure orelse "" });
        return 1;
    }
    var has_rg = false;
    for ([_][]const u8{ "/opt/homebrew/bin/rg", "/usr/local/bin/rg", "/usr/bin/rg" }) |rg| {
        if (common.exists(io, Io.Dir.cwd(), rg)) has_rg = true;
    }
    const env_note = try arena.print("HOME/TMPDIR isolated under OUT_DIR; rg={s};" ++
        " YMIR_FFF_LIB={s}", .{
        if (has_rg) "present" else "absent", fff_lib orelse "unset",
    });

    var results: std.ArrayList(Evaluated) = .empty;
    for (std.enums.values(ScenarioName)) |name| {
        if (!all and !wanted.contains(name)) continue;
        const a = try run_arm(arena, io, &cfg, name, .@"without-net");
        const b = try run_arm(arena, io, &cfg, name, .@"with-net");
        try results.append(arena, try evaluate_scenario(arena, .{
            .name = @tagName(name),
            .description = name.description(),
            .without_net = a,
            .with_net = b,
        }));
    }
    if (results.items.len == 0) {
        try output.print_err("net_ab_bench: no matching scenario selected\n", .{});
        return 2;
    }

    const suite = try evaluate_suite(arena, results.items);
    const meta: Meta = .{
        .bin = cfg.bin,
        .fake_provider = cfg.fake_provider,
        .out_dir = cfg.out_dir,
        .env_note = env_note,
    };
    const md = try render_markdown(arena, suite, meta);
    var report: Io.Writer.Allocating = .init(arena);
    var json: Json = .{ .w = &report.writer };
    try json.report(suite, meta);
    try report.writer.writeByte('\n');
    const files = [_][2][]const u8{
        .{ "ab-report.json", report.written() },
        .{ "ab-report.md", md },
    };
    for (files) |file| {
        const path = try common.join(arena, &.{ cfg.out_dir, file[0] });
        Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = file[1] }) catch |err| {
            try output.print_err("net_ab_bench: {s}: {t}\n", .{ path, err });
            return 1;
        };
    }
    try output.print("{s}", .{md});
    return if (suite.ok) 0 else 1;
}

/// A session.db with an agent_message table of these messages (JSON texts with no ').
fn build_db(arena: std.mem.Allocator, path: []const u8, messages: []const []const u8) !void {
    var sql: std.ArrayList(u8) = .empty;
    try sql.appendSlice(arena, "CREATE TABLE agent_message(n INTEGER PRIMARY KEY, at INTEGER," ++
        " data TEXT);\n");
    for (messages, 1..) |m, i| {
        try sql.print(arena, "INSERT INTO agent_message VALUES({d}, {d}, '{s}');\n", .{
            i, i * 1000, m,
        });
    }
    var db = try sqlite.Db.open(try arena.dupeSentinel(u8, path, 0), .read_write_create);
    defer db.close();
    try db.exec(try arena.dupeSentinel(u8, sql.items, 0));
}

test "net ab bench self-test" {
    // no reference test: build tool moved from tools/net_ab_bench.lua (run_self_test); proof:
    // net_ab_bench-lua.txt and net_ab_bench-zig.txt in the lane's run folder
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var failure: []const u8 = "";
    self_test(arena_state.allocator(), &failure) catch |err| {
        std.debug.print("self-test: {s}\n", .{failure});
        return err;
    };
}

test "net ab bench reads usage, renders the report and rejects bad arms" {
    // no reference test: rows of tools/net_ab_bench_test.lua; proof: net_ab_bench-lua.txt and
    // net_ab_bench-zig.txt in the lane's run folder
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.mem.concat(arena, u8, &.{ ".zig-cache/tmp/", &tmp.sub_path });

    // Synthetic session.db metric aggregation (exact hand-computed totals).
    const db_a = try common.join(arena, &.{ root, "arm_a.db" });
    try build_db(arena, db_a, &.{
        \\{"content":"run task","role":"user"}
        ,
        \\{"content":[{"arguments":{"code":"a"},"id":"c1","name":"codemode","type":"toolCall"}],
        ++
            \\"role":"assistant","usage":{"cacheRead":50,"cacheWrite":10,"input":100,"output":20}}
        ,
        \\{"content":[{"text":"fail 1","type":"text"}],"role":"toolResult"}
        ,
        \\{"content":[{"arguments":{"code":"b"},"id":"c2","name":"codemode","type":"toolCall"}],
        ++
            \\"role":"assistant","usage":{"cacheRead":80,"cacheWrite":0,"input":120,"output":25}}
        ,
        \\{"content":[{"text":"ok","type":"text"}],"role":"toolResult"}
        ,
        \\{"content":[{"text":"done","type":"text"}],"role":"assistant",
        ++
            \\"usage":{"cacheRead":100,"cacheWrite":0,"input":140,"output":15}}
        ,
    });
    // Hand-computed arm A: turns = 3 (tool_turns = 2);
    // context = (100+50+10) + (120+80+0) + (140+100+0) = 160 + 200 + 240 = 600;
    // output = 20 + 25 + 15 = 60; total = 660.
    var why: []const u8 = "";
    const ua = (try read_session_usage(arena, io, db_a, &why)).?;
    try std.testing.expectEqual(6, ua.messages);
    try std.testing.expectEqual(3, ua.turns);
    try std.testing.expectEqual(2, ua.tool_turns);
    try std.testing.expectEqual(600, ua.context);
    try std.testing.expectEqual(60, ua.output);
    try std.testing.expectEqual(660, ua.total);

    const db_b = try common.join(arena, &.{ root, "arm_b.db" });
    try build_db(arena, db_b, &.{
        \\{"content":"run task","role":"user"}
        ,
        \\{"content":[{"arguments":{"code":"net{}"},"id":"c1","name":"codemode",
        ++
            \\"type":"toolCall"}],"role":"assistant",
        ++
            \\"usage":{"cacheRead":40,"cacheWrite":0,"input":110,"output":30}}
        ,
        \\{"content":[{"text":"net ok","type":"text"}],"role":"toolResult"}
        ,
        \\{"content":[{"text":"done","type":"text"}],"role":"assistant",
        ++
            \\"usage":{"cacheRead":60,"cacheWrite":0,"input":120,"output":12}}
        ,
    });
    // Hand-computed arm B: turns = 2 (tool_turns = 1);
    // context = (110+40+0) + (120+60+0) = 150 + 180 = 330; output = 30 + 12 = 42; total = 372.
    const ub = (try read_session_usage(arena, io, db_b, &why)).?;
    try std.testing.expectEqual(2, ub.turns);
    try std.testing.expectEqual(1, ub.tool_turns);
    try std.testing.expectEqual(330, ub.context);
    try std.testing.expectEqual(42, ub.output);
    try std.testing.expectEqual(372, ub.total);

    // Delta math, suite aggregation and the Markdown report.
    const arm_a: Arm = .{
        .ok = true,
        .usage = ua,
        .wall_ms = 400,
        .guards_caught = 0,
        .guards_total = 2,
        .guard_note = "missed 2/2",
    };
    const arm_b: Arm = .{
        .ok = true,
        .usage = ub,
        .wall_ms = 250,
        .guard_ok = true,
        .guards_caught = 2,
        .guards_total = 2,
        .guard_note = "caught 2/2",
    };
    const ev = try evaluate_scenario(arena, .{
        .name = "synth",
        .without_net = arm_a,
        .with_net = arm_b,
    });
    try std.testing.expect(ev.ok);
    // turns: (2-3)/3 = -33.3%; context: (330-600)/600 = -45.0%; total: (372-660)/660 = -43.6%;
    // wall: (250-400)/400 = -37.5%
    try std.testing.expectEqual(-33.3, ev.deltas.?.turns_pct.?);
    try std.testing.expectEqual(-45.0, ev.deltas.?.context_pct.?);
    try std.testing.expectEqual(-43.6, ev.deltas.?.total_pct.?);
    try std.testing.expectEqual(-37.5, ev.deltas.?.wall_ms_pct.?);

    const suite = try evaluate_suite(arena, &.{ev});
    try std.testing.expect(suite.ok);
    const md = try render_markdown(arena, suite, .{
        .bin = "/abs/ymir-server",
        .fake_provider = "/abs/fake_provider",
    });
    const wanted = [_][]const u8{
        "| synth | without-net | 3 | 600 | 60 | 660 | 400 |",
        "| synth | with-net | 2 | 330 | 42 | 372 | 250 |",
        "-33.3% / -43.6% / -37.5%",
        "2.8%",
        "1.2%",
    };
    for (wanted) |text| try std.testing.expect(std.mem.find(u8, md, text) != null);

    // Negative cases: a broken guard, a missing arm, an empty suite, a missing db.
    const broken = try evaluate_scenario(arena, .{
        .name = "bad-guard",
        .without_net = arm_a,
        .with_net = .{
            .ok = true,
            .usage = .{ .turns = 2, .context = 330, .output = 42, .total = 372 },
            .wall_ms = 250,
            .guard_ok = false,
            .guard_note = "dirty tree allowed",
        },
    });
    try std.testing.expect(!broken.ok);
    try std.testing.expectEqual(1, broken.errors.len);
    try std.testing.expect(std.mem.find(u8, broken.errors[0], "guard failed") != null);

    const missing_arm = try evaluate_scenario(arena, .{
        .name = "no-net-arm",
        .without_net = arm_a,
    });
    try std.testing.expect(!missing_arm.ok);
    try std.testing.expect(std.mem.find(u8, missing_arm.errors[0], "missing with_net arm") != null);

    const bad_suite = try evaluate_suite(arena, &.{ ev, broken, missing_arm });
    try std.testing.expect(!bad_suite.ok);
    try std.testing.expectEqual(2, bad_suite.errors.len);

    const zero_suite = try evaluate_suite(arena, &.{});
    try std.testing.expect(!zero_suite.ok);

    why = "";
    const missing = try common.join(arena, &.{ root, "does-not-exist.db" });
    try std.testing.expectEqual(null, try read_session_usage(arena, io, missing, &why));
    try std.testing.expect(why.len > 0);
}

test "net ab bench CLI: --self-test passes and a usage error exits 2" {
    // no reference test: section 5 of tools/net_ab_bench_test.lua; proof:
    // net_ab_bench-lua.txt and net_ab_bench-zig.txt in the lane's run folder
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var out: Io.Writer.Allocating = .init(arena);
    var err: Io.Writer.Allocating = .init(arena);
    const output: common.Output = .{ .out = &out.writer, .err = &err.writer };

    const self_args: []const []const u8 = &.{ "net_ab_bench", "--self-test" };
    try std.testing.expectEqual(0, (try front(arena, self_args, output)).?);
    try std.testing.expect(std.mem.find(u8, out.written(), "self-test passed") != null);

    try std.testing.expectEqual(2, (try front(arena, &.{"net_ab_bench"}, output)).?);
    try std.testing.expect(std.mem.find(u8, err.written(), "usage:") != null);

    const run_args: []const []const u8 = &.{ "net_ab_bench", "b", "f", "o" };
    try std.testing.expectEqual(null, try front(arena, run_args, output));
}

test "net ab bench finds the fake provider URL and the host socket" {
    // no reference test: the start-line matches of tools/net_ab_bench.lua; proof:
    // net_ab_bench-lua.txt and net_ab_bench-zig.txt in the lane's run folder
    try std.testing.expectEqualStrings(
        "http://127.0.0.1:57150/v1",
        fake_url("listening on http://127.0.0.1:57150/v1").?,
    );
    try std.testing.expectEqual(null, fake_url("http://127.0.0.1:/v1"));
    try std.testing.expectEqualStrings("/r/sock.1", ready_socket("ready unix:/r/sock.1").?);
    try std.testing.expectEqual(null, ready_socket("ready unix:/r/s 1"));
}
