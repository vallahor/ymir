//! A user's test-output parsers (the test_parsers setting): a Lua chunk per format name that
//! returns function(text) -> report. It runs on the evaluator with no tools, files or modules,
//! and it stops after TEXT_FN_SECONDS and at the run's memory limit. A user's parser wins over
//! the bundled one of the same name (cargo, gotest, odin, pytest, zig); the generic formats (tap,
//! junit, lines, headless) are not replaced. The helpers a parser sees (report, lines_of,
//! starts, loc_of …) are native functions.
//!
//! A report is a table: passed, failed, skipped, cached, ok_uncounted, tracks_leaks, timed_out,
//! cached_items, uncounted_items, failures ({name, pkg, path, line, message, log_excerpt,
//! finished}) and leaks ({name, pkg, path, line, kind, bytes, after_crash}). With no `failed`
//! field the count of failures is the failed count.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const engine = @import("../lua/engine.zig");
const lua_host = @import("../lua/host.zig");
const lib = @import("../lua/lib.zig");
const value = @import("../lua/value.zig");
const eval = @import("../lua/eval.zig");
const checks_config = @import("checks_config.zig");
const test_report = @import("test_report.zig");

const Eval = eval.Eval;
const Value = value.Value;
const TableId = value.TableId;
const FuncId = value.FuncId;
const Error = value.Error;
const NIL = value.NIL;
const Report = test_report.Report;
const Failure = test_report.Failure;
const Leak = test_report.Leak;

/// The seconds a user's parser runs before it is stopped.
pub const TEXT_FN_SECONDS = 10;
/// The excerpt bytes a parser keeps per failure, as the bundled parsers do.
const EXCERPT_MAX = 1200;
/// Lua's %s.
const SPACE = " \t\n\r\x0b\x0c";

/// The globals a parser must not reach: modules, files, chunks of text and the session store.
const HIDDEN = [_][]const u8{
    "io",
    "os",
    "require",
    "package",
    "dofile",
    "loadfile",
    "load",
    "store",
};

/// What the parser's run may use besides the evaluator.
pub const Limits = struct {
    /// The clock of the time limit; null: only `outer` stops the run.
    io: ?std.Io = null,
    /// The host of the run that called the parser: its stop (cancel, deadline) also stops it.
    outer: ?lua_host.Host = null,
};

/// The report of `text` in the format `format_name`: the user's parser of that name when there is
/// one and the format is not generic, else this server's parser (an unknown name reads as lines).
pub fn parse(
    arena: Allocator,
    parsers: []const checks_config.Parser,
    format_name: []const u8,
    text: []const u8,
    limits: Limits,
) Allocator.Error!Report {
    const generic = if (std.meta.stringToEnum(
        test_report.Format,
        format_name,
    )) |format| switch (format) {
        .tap, .junit, .lines, .headless => true,
        .cargo, .gotest, .odin, .pytest, .zig => false,
    } else false;
    if (!generic) {
        for (parsers) |parser| {
            if (std.mem.eql(u8, parser.name, format_name)) return run_parser(
                arena,
                parser,
                text,
                limits,
            );
        }
    }
    return test_report.parse(arena, test_report.format_of(format_name), text);
}

/// The format names known now: the generic ones, then the bundled and the user's in name order.
pub fn format_names(
    arena: Allocator,
    parsers: []const checks_config.Parser,
) Allocator.Error![]const u8 {
    var extra: std.ArrayList([]const u8) = .empty;
    try extra.appendSlice(arena, &.{ "cargo", "gotest", "odin", "pytest", "zig" });
    for (parsers) |parser| {
        const known = for (extra.items) |name| {
            if (std.mem.eql(u8, name, parser.name)) break true;
        } else false;
        if (!known) try extra.append(arena, parser.name);
    }
    std.mem.sort([]const u8, extra.items, {}, less_than);
    assert(extra.items.len >= 5);
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "tap, junit, lines, headless");
    for (extra.items) |name| try out.print(arena, ", {s}", .{name});
    return out.items;
}

fn less_than(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// The state of one parser run, the evaluator's `lib_ctx`.
const Run = struct {
    arena: Allocator,
    input: []const u8,
    limits: Limits,
    start: ?std.Io.Timestamp,
    report: ?Report = null,
    err: []const u8 = "",
};

/// A parser on `text`. A parser that fails, or returns no table, gives the lines parse of the
/// text with a first failure that names the parser and says why.
fn run_parser(
    arena: Allocator,
    parser: checks_config.Parser,
    text: []const u8,
    limits: Limits,
) Allocator.Error!Report {
    var run: Run = .{
        .arena = arena,
        .input = text,
        .limits = limits,
        .start = if (limits.io) |io| std.Io.Timestamp.now(io, .awake) else null,
    };
    const h: lua_host.Host = .{ .ctx = &run, .vtable = &.{ .out = run_out, .stop = run_stop } };
    const chunk = try std.mem.concat(
        arena,
        u8,
        &.{ "return (function()\n", parser.source, "\nend)()(input)\n" },
    );
    const chunk_name = try std.mem.concat(arena, u8, &.{ "=", parser.name });
    // The parse and the run allocate in `arena`: they end with the calling run.
    const end = engine.run(
        arena,
        h,
        chunk,
        .{ .chunk = chunk_name, .setup = setup, .lib_ctx = &run, .on_return = take },
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.LuaError, error.WriteFailed => engine.End.failed,
    };
    var why: []const u8 = switch (end) {
        .done => "its value is not a report",
        .stopped => "the Lua chunk was stopped (time or memory limit)",
        .failed, .exited => if (run.err.len > 0) run.err else "the Lua chunk failed",
    };
    if (end == .done) {
        if (run.report) |report| return report;
    }
    if (end == .done) assert(run.report == null);
    if (end == .exited) why = "the Lua chunk failed";
    var report = try test_report.parse(arena, .lines, text);
    var failures: std.ArrayList(Failure) = .empty;
    try failures.append(
        arena,
        .{
            .name = parser.name,
            .message = try arena.print("the {s} parser failed: {s}", .{ parser.name, why }),
        },
    );
    try failures.appendSlice(arena, report.failures);
    report.failures = failures.items;
    report.failed = @intCast(failures.items.len);
    return report;
}

fn run_out(ctx: *anyopaque, kind: lua_host.Kind, text: []const u8) std.Io.Writer.Error!void {
    const run: *Run = @ptrCast(@alignCast(ctx));
    switch (kind) {
        .err => run.err = run.arena.dupe(u8, text) catch return error.WriteFailed,
        .text, .console, .result => {},
    }
}

fn run_stop(ctx: *anyopaque) bool {
    const run: *Run = @ptrCast(@alignCast(ctx));
    if (run.limits.outer) |outer| {
        if (outer.stop()) return true;
    }
    if (run.start) |start| return start.untilNow(
        run.limits.io.?,
        .awake,
    ).toSeconds() >= TEXT_FN_SECONDS;
    return false;
}

const HELPERS = [_]struct { []const u8, value.Builtin }{
    .{ "report", lua_report },
    .{ "starts", lua_starts },
    .{ "ends", lua_ends },
    .{ "has", lua_has },
    .{ "trim", lua_trim },
    .{ "trim_left", lua_trim_left },
    .{ "trim_right", lua_trim_right },
    .{ "lines_of", lua_lines_of },
    .{ "last_find", lua_last_find },
    .{ "split", lua_split },
    .{ "partition", lua_partition },
    .{ "fields", lua_fields },
    .{ "leading_int", lua_leading_int },
    .{ "int_of", lua_int_of },
    .{ "loc_of", lua_loc_of },
};

fn setup(ev: *Eval) Error!void {
    const run: *Run = @ptrCast(@alignCast(ev.lib_ctx.?));
    for (HIDDEN) |name| try value.raw_set_str(&ev.o, ev.arena, ev.globals, name, NIL);
    for (HELPERS) |helper| try lib.set_fn(ev, ev.globals, helper[0], helper[1]);
    try value.raw_set_str(&ev.o, ev.arena, ev.globals, "EXCERPT_MAX", value.int_value(EXCERPT_MAX));
    try value.raw_set_str(
        &ev.o,
        ev.arena,
        ev.globals,
        "input",
        try value.str_copy(&ev.o, ev.arena, run.input),
    );
}

/// The chunk's value as a report, copied into the caller's arena; not a table: none.
fn take(ev: *Eval, results: []const Value) Error!void {
    const run: *Run = @ptrCast(@alignCast(ev.lib_ctx.?));
    const v = if (results.len > 0) results[0] else NIL;
    if (v.kind != .table) return;
    const t = v.u.t;
    const arena = run.arena;
    var report: Report = .{
        .passed = count(ev, t, "passed"),
        .skipped = count(ev, t, "skipped"),
        .cached = count(ev, t, "cached"),
        .ok_uncounted = count(ev, t, "ok_uncounted"),
        .tracks_leaks = flag(ev, t, "tracks_leaks"),
        .timed_out = flag(ev, t, "timed_out"),
        .cached_items = try strings(ev, arena, t, "cached_items"),
        .uncounted_items = try strings(ev, arena, t, "uncounted_items"),
    };
    var failures: std.ArrayList(Failure) = .empty;
    const failure_rows = list(ev, t, "failures");
    for (1..failure_rows.len + 1) |i| {
        const row = item(ev, failure_rows.t, i) orelse continue;
        try failures.append(arena, .{
            .name = try str(ev, arena, row, "name"),
            .pkg = try str(ev, arena, row, "pkg"),
            .path = try str(ev, arena, row, "path"),
            .line = count(ev, row, "line"),
            .message = try str(ev, arena, row, "message"),
            .log_excerpt = try str(ev, arena, row, "log_excerpt"),
            .finished = flag(ev, row, "finished"),
        });
    }
    var leaks: std.ArrayList(Leak) = .empty;
    const leak_rows = list(ev, t, "leaks");
    for (1..leak_rows.len + 1) |i| {
        const row = item(ev, leak_rows.t, i) orelse continue;
        const kind_value = value.raw_get_str(&ev.o, row, "kind");
        const kind_text = if (kind_value.kind == .string) value.as_str(&ev.o, kind_value) else "";
        try leaks.append(arena, .{
            .name = try str(ev, arena, row, "name"),
            .pkg = try str(ev, arena, row, "pkg"),
            .path = try str(ev, arena, row, "path"),
            .line = count(ev, row, "line"),
            .kind = std.meta.stringToEnum(test_report.LeakKind, kind_text) orelse .leak,
            .bytes = count(ev, row, "bytes"),
            .after_crash = flag(ev, row, "after_crash"),
        });
    }
    assert(failures.items.len <= test_report.FAILURES_MAX);
    assert(leaks.items.len <= test_report.FAILURES_MAX);
    report.failures = failures.items;
    report.leaks = leaks.items;
    report.failed = if (value.raw_get_str(&ev.o, t, "failed").kind != .nil) count(
        ev,
        t,
        "failed",
    ) else @intCast(failures.items.len);
    run.report = report;
}

/// A number field as a count: an integer, or a float cut to one; anything else, and a
/// negative number, is 0.
fn count(ev: *Eval, t: TableId, key: []const u8) u32 {
    const v = value.raw_get_str(&ev.o, t, key);
    const n: i64 = switch (v.kind) {
        .int => v.u.i,
        .float => if (std.math.isFinite(v.u.f) and @abs(v.u.f) < 1e15) @intFromFloat(v.u.f) else 0,
        else => 0,
    };
    return @intCast(std.math.clamp(n, 0, std.math.maxInt(u32)));
}

fn flag(ev: *Eval, t: TableId, key: []const u8) bool {
    const v = value.raw_get_str(&ev.o, t, key);
    return v.kind == .bool and v.u.b;
}

fn str(ev: *Eval, arena: Allocator, t: TableId, key: []const u8) Allocator.Error![]const u8 {
    const v = value.raw_get_str(&ev.o, t, key);
    if (v.kind != .string) return "";
    return arena.dupe(u8, value.as_str(&ev.o, v));
}

/// A list field: its table and its length up to FAILURES_MAX (the items 1..n that are not nil).
const List = struct { t: TableId = .none, len: usize = 0 };

fn list(ev: *Eval, t: TableId, key: []const u8) List {
    const v = value.raw_get_str(&ev.o, t, key);
    if (v.kind != .table) return .{};
    var n: usize = 0;
    while (n < test_report.FAILURES_MAX) : (n += 1) {
        if (value.raw_get(&ev.o, v.u.t, value.int_value(@intCast(n + 1))).kind == .nil) break;
    }
    assert(n <= test_report.FAILURES_MAX);
    return .{ .t = v.u.t, .len = n };
}

fn item(ev: *Eval, t: TableId, i: usize) ?TableId {
    const v = value.raw_get(&ev.o, t, value.int_value(@intCast(i)));
    return if (v.kind == .table) v.u.t else null;
}

fn strings(
    ev: *Eval,
    arena: Allocator,
    t: TableId,
    key: []const u8,
) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const rows = list(ev, t, key);
    for (1..rows.len + 1) |i| {
        const v = value.raw_get(&ev.o, rows.t, value.int_value(@intCast(i)));
        if (v.kind == .string) try out.append(arena, try arena.dupe(u8, value.as_str(&ev.o, v)));
    }
    return out.items;
}

// ---- the helpers a parser sees

fn text_arg(
    ev: *Eval,
    args: []const Value,
    i: usize,
    name: []const u8,
    buf: *[value.NUMBER_TEXT_MAX]u8,
) Error![]const u8 {
    return lib.check_str(ev, args, i, name, buf);
}

fn new_string(ev: *Eval, s: []const u8) Error!Value {
    return value.str_copy(&ev.o, ev.arena, s);
}

fn new_list(ev: *Eval, items: []const []const u8) Error!Value {
    const t = try value.new_table(&ev.o, ev.arena, items.len, .none);
    for (items, 1..) |s, i| try value.raw_set(
        &ev.o,
        ev.arena,
        t,
        value.int_value(@intCast(i)),
        try new_string(ev, s),
    );
    return value.table_value(t);
}

/// report(): an empty report.
fn lua_report(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = args;
    _ = f;
    const t = try value.new_table(&ev.o, ev.arena, 0, .none);
    for (
        [_][]const u8{ "passed", "skipped", "cached", "ok_uncounted" },
    ) |key| try value.raw_set_str(&ev.o, ev.arena, t, key, value.int_value(0));
    for ([_][]const u8{ "failures", "leaks", "cached_items", "uncounted_items" }) |key| {
        try value.raw_set_str(
            &ev.o,
            ev.arena,
            t,
            key,
            value.table_value(try value.new_table(&ev.o, ev.arena, 0, .none)),
        );
    }
    return lib.ret1(ev, value.table_value(t));
}

/// starts(s, p): s begins with p.
fn lua_starts(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    var a: [value.NUMBER_TEXT_MAX]u8 = undefined;
    var b: [value.NUMBER_TEXT_MAX]u8 = undefined;
    return lib.ret1(
        ev,
        value.bool_value(
            std.mem.startsWith(
                u8,
                try text_arg(ev, args, 0, "starts", &a),
                try text_arg(ev, args, 1, "starts", &b),
            ),
        ),
    );
}

/// ends(s, p): s ends with p.
fn lua_ends(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    var a: [value.NUMBER_TEXT_MAX]u8 = undefined;
    var b: [value.NUMBER_TEXT_MAX]u8 = undefined;
    return lib.ret1(
        ev,
        value.bool_value(
            std.mem.endsWith(
                u8,
                try text_arg(ev, args, 0, "ends", &a),
                try text_arg(ev, args, 1, "ends", &b),
            ),
        ),
    );
}

/// has(s, p): s holds the plain text p.
fn lua_has(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    var a: [value.NUMBER_TEXT_MAX]u8 = undefined;
    var b: [value.NUMBER_TEXT_MAX]u8 = undefined;
    return lib.ret1(
        ev,
        value.bool_value(
            std.mem.find(
                u8,
                try text_arg(ev, args, 0, "has", &a),
                try text_arg(ev, args, 1, "has", &b),
            ) != null,
        ),
    );
}

fn lua_trim(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    var a: [value.NUMBER_TEXT_MAX]u8 = undefined;
    return lib.ret1(
        ev,
        try new_string(ev, std.mem.trim(u8, try text_arg(ev, args, 0, "trim", &a), SPACE)),
    );
}

fn lua_trim_left(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    var a: [value.NUMBER_TEXT_MAX]u8 = undefined;
    return lib.ret1(
        ev,
        try new_string(
            ev,
            std.mem.trimStart(u8, try text_arg(ev, args, 0, "trim_left", &a), SPACE),
        ),
    );
}

fn lua_trim_right(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    var a: [value.NUMBER_TEXT_MAX]u8 = undefined;
    return lib.ret1(
        ev,
        try new_string(ev, std.mem.trimEnd(u8, try text_arg(ev, args, 0, "trim_right", &a), SPACE)),
    );
}

/// lines_of(text): the lines, each without its "\r" at the end; a last empty line is not one.
fn lua_lines_of(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    var a: [value.NUMBER_TEXT_MAX]u8 = undefined;
    const text = try text_arg(ev, args, 0, "lines_of", &a);
    var lines: std.ArrayList([]const u8) = .empty;
    var at: usize = 0;
    while (at < text.len) {
        const end = std.mem.findScalarPos(u8, text, at, '\n') orelse text.len;
        try lines.append(ev.arena, std.mem.trimEnd(u8, text[at..end], "\r"));
        at = end + 1;
    }
    return lib.ret1(ev, try new_list(ev, lines.items));
}

/// last_find(s, p): the last place of the plain text p in s (from 1), or nil.
fn lua_last_find(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    var a: [value.NUMBER_TEXT_MAX]u8 = undefined;
    var b: [value.NUMBER_TEXT_MAX]u8 = undefined;
    const s = try text_arg(ev, args, 0, "last_find", &a);
    const p = try text_arg(ev, args, 1, "last_find", &b);
    const at = std.mem.findLast(u8, s, p) orelse return lib.ret1(ev, NIL);
    return lib.ret1(ev, value.int_value(@intCast(at + 1)));
}

/// split(s, sep): the parts between each plain sep; an empty sep gives s whole.
fn lua_split(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    var a: [value.NUMBER_TEXT_MAX]u8 = undefined;
    var b: [value.NUMBER_TEXT_MAX]u8 = undefined;
    const s = try text_arg(ev, args, 0, "split", &a);
    const sep = try text_arg(ev, args, 1, "split", &b);
    if (sep.len == 0) return lib.ret1(ev, try new_list(ev, &.{s}));
    var parts: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitSequence(u8, s, sep);
    while (it.next()) |part| try parts.append(ev.arena, part);
    return lib.ret1(ev, try new_list(ev, parts.items));
}

/// partition(s, sep): head, found, tail around the first plain sep (none: s, false, "").
fn lua_partition(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    var a: [value.NUMBER_TEXT_MAX]u8 = undefined;
    var b: [value.NUMBER_TEXT_MAX]u8 = undefined;
    const s = try text_arg(ev, args, 0, "partition", &a);
    const sep = try text_arg(ev, args, 1, "partition", &b);
    const at = std.mem.find(u8, s, sep) orelse return lib.ret3(
        ev,
        try new_string(ev, s),
        value.FALSE,
        try new_string(ev, ""),
    );
    return lib.ret3(
        ev,
        try new_string(ev, s[0..at]),
        value.TRUE,
        try new_string(ev, s[at + sep.len ..]),
    );
}

/// fields(s): the words between white space.
fn lua_fields(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    var a: [value.NUMBER_TEXT_MAX]u8 = undefined;
    var words: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, try text_arg(ev, args, 0, "fields", &a), SPACE);
    while (it.next()) |word| try words.append(ev.arena, word);
    return lib.ret1(ev, try new_list(ev, words.items));
}

/// The number at the start of s and its digit count (0, 0: none).
fn leading(s: []const u8) struct { i64, usize } {
    var k: usize = 0;
    while (k < s.len and std.ascii.isDigit(s[k])) k += 1;
    if (k == 0) return .{ 0, 0 };
    assert(k <= s.len);
    return .{ std.fmt.parseInt(i64, s[0..k], 10) catch 0, k };
}

fn lua_leading_int(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    var a: [value.NUMBER_TEXT_MAX]u8 = undefined;
    const n, const k = leading(try text_arg(ev, args, 0, "leading_int", &a));
    return lib.ret2(ev, value.int_value(n), value.int_value(@intCast(k)));
}

/// int_of(s): s as a whole number with an optional sign, or nil.
fn lua_int_of(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    var a: [value.NUMBER_TEXT_MAX]u8 = undefined;
    const s = try text_arg(ev, args, 0, "int_of", &a);
    const digits = if (s.len > 0 and (s[0] == '+' or s[0] == '-')) s[1..] else s;
    if (digits.len == 0) return lib.ret1(ev, NIL);
    for (digits) |c| {
        if (!std.ascii.isDigit(c)) return lib.ret1(ev, NIL);
    }
    const n = std.fmt.parseInt(i64, s, 10) catch return lib.ret1(ev, NIL);
    return lib.ret1(ev, value.int_value(n));
}

/// loc_of(s): "path:12:5" or "path:12" -> path, line, col, ok.
fn lua_loc_of(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    var a: [value.NUMBER_TEXT_MAX]u8 = undefined;
    const t = std.mem.trimEnd(
        u8,
        std.mem.trim(u8, try text_arg(ev, args, 0, "loc_of", &a), SPACE),
        ":",
    );
    const out = try ev.arena.alloc(Value, 4);
    out[0], out[1], out[2], out[3] = .{
        try new_string(ev, ""),
        value.int_value(0),
        value.int_value(0),
        value.FALSE,
    };
    const colon = std.mem.findScalar(u8, t, ':') orelse return out;
    if (colon == 0) return out;
    assert(colon < t.len);
    const line, const k = leading(t[colon + 1 ..]);
    if (k == 0) return out;
    const rest = t[colon + 1 + k ..];
    const col = if (rest.len > 0 and rest[0] == ':') leading(rest[1..])[0] else 0;
    out[0], out[1], out[2], out[3] = .{
        try new_string(ev, t[0..colon]),
        value.int_value(line),
        value.int_value(col),
        value.TRUE,
    };
    return out;
}

const testing = std.testing;

test "lua parsers: a user's parser is a format, wins over a bundled one, never over a generic one, and a failing one names itself" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parsers = [_]checks_config.Parser{
        .{ .name = "mine", .source =
        \\return function(text)
        \\  local r = report()
        \\  for _, s in ipairs(lines_of(text)) do
        \\    if starts(s, "BAD ") then r.failures[#r.failures + 1] = {name = s:sub(5), message = "bad"}
        \\    elseif starts(s, "GOOD ") then r.passed = r.passed + 1 end
        \\  end
        \\  return r
        \\end
        },
        .{ .name = "pytest", .source = "return function(text) return {passed = 7} end" },
        .{ .name = "broken", .source = "return function(text) error(\"no parse\") end" },
        .{ .name = "tap", .source = "return function(text) return {passed = 99} end" },
        .{
            .name = "files",
            .source = "return function(text) return " ++
                "{passed = (io == nil and os == nil and load == nil and tools == nil) and 1 or " ++
                "0} end",
        },
    };
    try testing.expect(std.mem.find(u8, try format_names(arena, &parsers), "mine") != null);
    try testing.expectEqualStrings(
        "tap, junit, lines, headless, cargo, gotest, odin, pytest, zig",
        try format_names(arena, &.{}),
    );
    const mine = try parse(arena, &parsers, "mine", "GOOD a\nBAD b\n", .{});
    try testing.expectEqual(@as(u32, 1), mine.passed);
    try testing.expectEqual(@as(u32, 1), mine.failed);
    try testing.expectEqualStrings("b", mine.failures[0].name);
    try testing.expectEqual(
        @as(u32, 7),
        (try parse(arena, &parsers, "pytest", "1 passed in 0.01s\n", .{})).passed,
    );
    const broken = try parse(arena, &parsers, "broken", "src/a.go:3: boom\n", .{});
    try testing.expectEqual(@as(u32, 2), broken.failed);
    try testing.expectEqualStrings("broken", broken.failures[0].name);
    try testing.expect(
        std.mem.startsWith(u8, broken.failures[0].message, "the broken parser failed: "),
    );
    try testing.expect(std.mem.find(u8, broken.failures[0].message, "no parse") != null);
    try testing.expectEqual(@as(u32, 3), broken.failures[1].line);
    try testing.expectEqual(
        @as(u32, 1),
        (try parse(arena, &parsers, "tap", "ok 1 - a\n", .{})).passed,
    );
    try testing.expectEqual(@as(u32, 1), (try parse(arena, &parsers, "files", "", .{})).passed);
    // With no user parsers the bundled one reads it again.
    try testing.expectEqual(
        @as(u32, 1),
        (try parse(arena, &.{}, "pytest", "1 passed in 0.01s\n", .{})).passed,
    );
}

test "lua parsers: the helpers split lines, words and places as the bundled parsers read them" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parsers = [_]checks_config.Parser{.{ .name = "probe", .source =
        \\return function(text)
        \\  local r = report()
        \\  local p, l, c, ok = loc_of(" src/a.zig:12:5: ")
        \\  local h, found, t = partition("a = b", " = ")
        \\  local n, k = leading_int("42x")
        \\  local checks = {
        \\    #lines_of("a\r\nb\n") == 2, lines_of("a\r\nb\n")[1] == "a",
        \\    p == "src/a.zig", l == 12, c == 5, ok == true,
        \\    select(4, loc_of("nowhere")) == false,
        \\    h == "a", found == true, t == "b",
        \\    n == 42, k == 2, int_of("-7") == -7, int_of("7x") == nil,
        \\    #fields(" a  b\tc ") == 3, #split("a,b,,c", ",") == 4,
        \\    last_find("a.b.c", ".") == 4, trim("  x  ") == "x", trim_left(" x ") == "x ",
        \\    trim_right(" x ") == " x", ends("abc", "bc"), has("abc", "b"), EXCERPT_MAX == 1200,
        \\  }
        \\  for i, good in ipairs(checks) do
        \\    if good then r.passed = r.passed + 1 else r.failures[#r.failures + 1] = {name = "check " .. i} end
        \\  end
        \\  return r
        \\end
    }};
    const r = try parse(arena, &parsers, "probe", "", .{});
    if (r.failures.len > 0) std.debug.print(
        "failed: {s} {s}\n",
        .{ r.failures[0].name, r.failures[0].message },
    );
    try testing.expectEqual(@as(u32, 0), r.failed);
    try testing.expectEqual(@as(u32, 23), r.passed);
}
