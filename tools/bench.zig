//! The release speed bench (macOS): this build's server against the reference server, in pairs.
//! Each run gets its own guarded private root under /tmp, the imp1k fixture session, a fake
//! provider and a host, and measures the host start, idle, a large session open, an empty
//! session, a plain turn, a codemode turn of 20 reads and a compaction; with the UI binaries
//! also the TUI and the headless GUI.
//!
//!   zig build bench -- ZIG ODIN FAKE FIXTURE_GEN [pairs [ZIG_GUI ODIN_GUI ZIG_TUI]]
//!
//! FAKE is tools/fake_provider of the reference tree; FIXTURE_GEN is its tools/server_bench, which
//! writes the fixture project with `--fixtures-only PROJECT`. All paths are absolute. Output: one
//! JSON record per run, with a load receipt (vm.loadavg) at its start and end.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const common = @import("gate/common.zig");
const host_link = @import("host_link.zig");
const safe_root = @import("safe_root");
const pty = @import("pty");
const Value = std.json.Value;
const get = host_link.get;
const text_of = host_link.text;
const same = host_link.same;

const USAGE = "usage: zig build bench -- ZIG ODIN FAKE FIXTURE_GEN " ++
    "[pairs [ZIG_GUI ODIN_GUI ZIG_TUI]]\n";
const PAIRS_DEFAULT = 5;
const PAIRS_MAX = 20;
const CHECKED_SECONDS = 15;
const FIXTURE_SECONDS = 30;
const FAKE_START_MS = 10000;
const HOST_LINE_MS = 10000;
const HOST_LINES_MAX = 20;
const RPC_MS = 20000;
const RPC_LINES_MAX = 4000;
const IDLE_MS = 2000;
const GUI_SETTLE_MS = 500;
const GUI_MARKER_MS = 12000;
const GUI_LINES_MAX = 80;
const GUI_WHEELS = 20;
const UI_WAIT_MS = 8000;
const END_MS = 5000;
/// `h:stderr()` of the script library keeps the first 64 KiB; the GUI errors show its end.
const STDERR_BYTES_MAX = 64 << 10;
const GUI_TAIL_BYTES = 1800;
const TUI_ERROR_BYTES_MAX = 1200;
const REPLY_TEXT_BYTES_MAX = 500;
const COMPACT_TEXT_BYTES_MAX = 300;
const FAKE_LINES_MAX = 1000;
const FIXTURE_LINES = 64;
const FIXTURE_LINE = "isolated benchmark read fixture\n";

const BENCH_CODE = "for i = 1, 20 do\n" ++
    "  local s = tools.read{path='bench.txt'}\n" ++
    "  assert(type(s) == 'string' and s:find('isolated benchmark read fixture', 1, true), " ++
    "'read '..i)\n" ++
    "end\n" ++
    "text('BENCH-READS-OK')\n";

/// The fixture generator writes the UI log, not the agent transcript used by compact/fold.
const HISTORY_SQL =
    \\      CREATE TABLE IF NOT EXISTS agent_message (n INTEGER PRIMARY KEY AUTOINCREMENT,
    \\        at INTEGER NOT NULL, data TEXT NOT NULL, ctx_window INTEGER NOT NULL DEFAULT 0);
    \\      WITH RECURSIVE messages(n) AS (VALUES(1) UNION ALL SELECT n+1 FROM messages WHERE n<500)
    \\      INSERT INTO agent_message (n, at, data, ctx_window)
    \\        SELECT n, 1767323100000+n,
    \\          json_object('role', CASE WHEN n%2=1 THEN 'user' ELSE 'assistant' END,
    \\            'content', json_array(json_object('type', 'text', 'text', format('%d: %s', n,
    \\              replace(hex(zeroblob(180)), '00', ' the parser reads each field carefully.')))),
    \\            'timestamp', 1767323100000+n, 'stopReason', 'stop', 'model', 'm',
++ " 'provider', 'fake',\n" ++
    \\            'usage', json_object('input', 1000, 'output', 250)), 128000 FROM messages;
    \\    
;

const COMPACT_SQL = "select count(*) from item where kind='compaction' and " ++
    "json_extract(data,'$.status')='completed'\n" ++
    "          and instr(json_extract(data,'$.data.summary'), 'bench done') > 0;";

const Arm = enum { zig, odin };

const Config = struct {
    zig: []const u8,
    odin: []const u8,
    fake: []const u8,
    fixture: []const u8,
    pairs: u32,
    ui: ?Ui,

    const Ui = struct { zig_gui: []const u8, odin_gui: []const u8, zig_tui: []const u8 };
};

const Front = union(enum) { exit: u8, run: Config };

/// The arguments: 4 binaries, an optional pair count, then all three UI binaries or none.
fn front(io: Io, args: []const []const u8, output: common.Output) Io.Writer.Error!Front {
    const count = args.len -| 1;
    if (count != 4 and count != 5 and count != 8) {
        try output.print_err(USAGE, .{});
        return .{ .exit = 1 };
    }
    const bins_end: usize = if (count == 8) 9 else 5;
    for (args[1..bins_end], 1..) |bin, index| {
        if (index == 5) continue;
        const absolute = bin.len > 0 and bin[0] == '/';
        if (!absolute or !common.exists(io, Io.Dir.cwd(), bin)) {
            try output.print_err("error: need an absolute binary path: {s}\n", .{bin});
            return .{ .exit = 1 };
        }
    }
    const pairs_text = if (count >= 5) args[5] else "";
    const pairs: u32 = if (count >= 5)
        std.fmt.parseInt(u32, pairs_text, 10) catch 0
    else
        PAIRS_DEFAULT;
    if (pairs < 1 or pairs > PAIRS_MAX) {
        try output.print_err(USAGE, .{});
        return .{ .exit = 1 };
    }
    return .{ .run = .{
        .zig = args[1],
        .odin = args[2],
        .fake = args[3],
        .fixture = args[4],
        .pairs = pairs,
        .ui = if (count == 8)
            .{ .zig_gui = args[6], .odin_gui = args[7], .zig_tui = args[8] }
        else
            null,
    } };
}

/// The measured values of one run; null values are left out of the record.
const Values = struct {
    codemode_20_read_ms: ?f64 = null,
    empty_create_ms: ?f64 = null,
    empty_read_ms: ?f64 = null,
    gui_first_frame_ms: ?f64 = null,
    gui_idle_cpu_pct: ?f64 = null,
    gui_idle_rss_kib: ?i64 = null,
    gui_timeline_ms: ?f64 = null,
    host_idle_cpu_pct: ?f64 = null,
    host_idle_rss_kib: ?i64 = null,
    host_large_rss_kib: ?i64 = null,
    host_ready_ms: ?f64 = null,
    large_compact_reply_ms: ?f64 = null,
    large_open_ms: ?f64 = null,
    request_build_ms: ?Value = null,
    tree_large_rss_kib: ?i64 = null,
    tui_open_to_render_ms: ?f64 = null,
    tui_start_ms: ?f64 = null,
    turn_first_answer_ms: ?f64 = null,
    turn_first_event_ms: ?f64 = null,
};

/// One JSON record: the run, its receipts and its errors.
const Row = struct {
    arm: Arm,
    codemode_error: ?[]const u8 = null,
    compact_error: ?[]const u8 = null,
    compact_rows: ?i64 = null,
    compact_rpc_ms: ?f64 = null,
    @"error": ?[]const u8 = null,
    gui_error: ?[]const u8 = null,
    gui_wheel_ms: ?std.ArrayList(f64) = null,
    host_ready_line_ms: ?f64 = null,
    initialize_response_bytes: ?i64 = null,
    large_child_count: ?i64 = null,
    large_items: ?i64 = null,
    load_end: ?[3]f64 = null,
    load_start: ?[3]f64 = null,
    request_body_bytes: ?Value = null,
    request_build_error: ?[]const u8 = null,
    sample: u32,
    tui_error: ?[]const u8 = null,
    values: Values = .{},
};

/// JSON in the form of the script library's json.encode: keys in byte order (the field order
/// above), nil left out, an empty list as {}, and a whole float with ".0".
const Json = struct {
    w: *Io.Writer,
    comma: bool = false,

    const WriteError = Io.Writer.Error;

    fn key(j: *Json, name: []const u8) WriteError!void {
        if (j.comma) try j.w.writeByte(',');
        try j.w.print("{f}:", .{std.json.fmt(name, .{})});
        j.comma = true;
    }

    fn float_text(w: *Io.Writer, v: f64) WriteError!void {
        if (@floor(v) == v and @abs(v) < 1e15) {
            try w.print("{d}.0", .{@as(i64, @intFromFloat(v))});
        } else {
            try w.print("{d}", .{v});
        }
    }

    fn string(j: *Json, name: []const u8, value: ?[]const u8) WriteError!void {
        const v = value orelse return;
        try j.key(name);
        try j.w.print("{f}", .{std.json.fmt(v, .{})});
    }

    fn int(j: *Json, name: []const u8, value: ?i64) WriteError!void {
        const v = value orelse return;
        try j.key(name);
        try j.w.print("{d}", .{v});
    }

    fn float(j: *Json, name: []const u8, value: ?f64) WriteError!void {
        const v = value orelse return;
        try j.key(name);
        try float_text(j.w, v);
    }

    /// A number read from JSON keeps its kind: an integer stays an integer.
    fn number(j: *Json, name: []const u8, value: ?Value) WriteError!void {
        const v = value orelse return;
        switch (v) {
            .integer => |i| try j.int(name, i),
            .float => |f| try j.float(name, f),
            .number_string => |s| {
                try j.key(name);
                try j.w.writeAll(s);
            },
            else => {},
        }
    }

    fn floats(j: *Json, name: []const u8, value: ?[]const f64) WriteError!void {
        const values = value orelse return;
        try j.key(name);
        if (values.len == 0) return j.w.writeAll("{}");
        try j.w.writeByte('[');
        for (values, 0..) |v, i| {
            if (i > 0) try j.w.writeByte(',');
            try float_text(j.w, v);
        }
        try j.w.writeByte(']');
    }
};

fn write_values(w: *Io.Writer, v: Values) Io.Writer.Error!void {
    var j: Json = .{ .w = w };
    try w.writeByte('{');
    try j.float("codemode_20_read_ms", v.codemode_20_read_ms);
    try j.float("empty_create_ms", v.empty_create_ms);
    try j.float("empty_read_ms", v.empty_read_ms);
    try j.float("gui_first_frame_ms", v.gui_first_frame_ms);
    try j.float("gui_idle_cpu_pct", v.gui_idle_cpu_pct);
    try j.int("gui_idle_rss_kib", v.gui_idle_rss_kib);
    try j.float("gui_timeline_ms", v.gui_timeline_ms);
    try j.float("host_idle_cpu_pct", v.host_idle_cpu_pct);
    try j.int("host_idle_rss_kib", v.host_idle_rss_kib);
    try j.int("host_large_rss_kib", v.host_large_rss_kib);
    try j.float("host_ready_ms", v.host_ready_ms);
    try j.float("large_compact_reply_ms", v.large_compact_reply_ms);
    try j.float("large_open_ms", v.large_open_ms);
    try j.number("request_build_ms", v.request_build_ms);
    try j.int("tree_large_rss_kib", v.tree_large_rss_kib);
    try j.float("tui_open_to_render_ms", v.tui_open_to_render_ms);
    try j.float("tui_start_ms", v.tui_start_ms);
    try j.float("turn_first_answer_ms", v.turn_first_answer_ms);
    try j.float("turn_first_event_ms", v.turn_first_event_ms);
    try w.writeByte('}');
}

fn write_row(w: *Io.Writer, row: Row) Io.Writer.Error!void {
    var j: Json = .{ .w = w };
    try w.writeByte('{');
    try j.string("arm", @tagName(row.arm));
    try j.string("codemode_error", row.codemode_error);
    try j.string("compact_error", row.compact_error);
    try j.int("compact_rows", row.compact_rows);
    try j.float("compact_rpc_ms", row.compact_rpc_ms);
    try j.string("error", row.@"error");
    try j.string("gui_error", row.gui_error);
    try j.floats("gui_wheel_ms", if (row.gui_wheel_ms) |list| list.items else null);
    try j.float("host_ready_line_ms", row.host_ready_line_ms);
    try j.int("initialize_response_bytes", row.initialize_response_bytes);
    try j.int("large_child_count", row.large_child_count);
    try j.int("large_items", row.large_items);
    try j.floats("load_end", if (row.load_end) |*l| l else null);
    try j.floats("load_start", if (row.load_start) |*l| l else null);
    try j.number("request_body_bytes", row.request_body_bytes);
    try j.string("request_build_error", row.request_build_error);
    try j.int("sample", row.sample);
    try j.string("tui_error", row.tui_error);
    try j.key("values");
    try write_values(w, row.values);
    try w.writeByte('}');
}

fn row_text(arena: std.mem.Allocator, row: Row) error{OutOfMemory}![]const u8 {
    var aw: Io.Writer.Allocating = .init(arena);
    write_row(&aw.writer, row) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    return aw.written();
}

/// The three load averages of `sysctl -n vm.loadavg` ("{ 3.53 4.51 4.46 }"): each run of
/// digits, a dot and digits, as the pattern %d+%.%d+ finds them.
fn parse_load(text: []const u8) ?[3]f64 {
    var values: [3]f64 = undefined;
    var count: usize = 0;
    var at: usize = 0;
    while (at < text.len) {
        if (!std.ascii.isDigit(text[at])) {
            at += 1;
            continue;
        }
        const start = at;
        while (at < text.len and std.ascii.isDigit(text[at])) at += 1;
        if (at + 1 >= text.len or text[at] != '.' or !std.ascii.isDigit(text[at + 1])) continue;
        at += 1;
        while (at < text.len and std.ascii.isDigit(text[at])) at += 1;
        if (count == values.len) return null;
        values[count] = std.fmt.parseFloat(f64, text[start..at]) catch return null;
        count += 1;
    }
    if (count != values.len) return null;
    return values;
}

/// The RSS and CPU time of a process and the RSS of its direct children.
const Sample = struct { rss_kib: i64, cpu_ms: f64, tree_rss_kib: i64, children: i64 };

/// Reads `ps -axo pid=,ppid=,rss=,time=` lines ("  297     1   1344   0:00.46") for `pid`.
fn parse_ps(text: []const u8, pid: i64) ?Sample {
    var own: ?Sample = null;
    var child_rss: i64 = 0;
    var children: i64 = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeAny(u8, line, " \t");
        const p = std.fmt.parseInt(i64, fields.next() orelse continue, 10) catch continue;
        const parent = std.fmt.parseInt(i64, fields.next() orelse continue, 10) catch continue;
        const rss = std.fmt.parseInt(i64, fields.next() orelse continue, 10) catch continue;
        const time = fields.next() orelse continue;
        const minutes_text, const seconds_text = std.mem.cutScalar(u8, time, ':') orelse continue;
        const minutes = std.fmt.parseInt(i64, minutes_text, 10) catch continue;
        const seconds = std.fmt.parseFloat(f64, seconds_text) catch continue;
        if (p == pid) own = .{
            .rss_kib = rss,
            .cpu_ms = (@as(f64, @floatFromInt(minutes)) * 60 + seconds) * 1000,
            .tree_rss_kib = rss,
            .children = 0,
        };
        if (parent == pid) {
            child_rss += rss;
            children += 1;
        }
    }
    var result = own orelse return null;
    result.tree_rss_kib += child_rss;
    result.children = children;
    return result;
}

/// The first "http://127.0.0.1:PORT/v1" in a line.
fn find_url(line: []const u8) ?[]const u8 {
    const host = "http://127.0.0.1:";
    var from: usize = 0;
    while (std.mem.findPos(u8, line, from, host)) |start| : (from = start + 1) {
        var end = start + host.len;
        while (end < line.len and std.ascii.isDigit(line[end])) end += 1;
        if (end == start + host.len) continue;
        if (!std.mem.startsWith(u8, line[end..], "/v1")) continue;
        return line[start .. end + "/v1".len];
    }
    return null;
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

/// Lua's tonumber of an integer text with spaces around it, or null.
fn lua_int(text: []const u8) ?i64 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    return std.fmt.parseInt(i64, trimmed, 10) catch null;
}

/// The session of a reply: `session.id` when it is an object, else `session`.
fn session_of(result: Value) ?[]const u8 {
    const session = get(result, "session") orelse return null;
    if (session == .object) return text_of(get(session, "id"));
    return text_of(session);
}

fn number_of(value: ?Value) ?f64 {
    const v = value orelse return null;
    return switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => null,
    };
}

fn tail(text: []const u8, bytes: usize) []const u8 {
    return text[text.len -| bytes..];
}

fn head(text: []const u8, bytes: usize) []const u8 {
    return text[0..@min(text.len, bytes)];
}

const Reply = struct { result: Value, bytes: usize, at: Io.Timestamp };

/// What the events of one turn showed, with the time each first came.
const Turn = struct {
    prompt: []const u8,
    code: bool,
    session: []const u8,
    first: ?Io.Timestamp = null,
    answer: ?Io.Timestamp = null,
    completed: bool = false,
    tool_start: ?Io.Timestamp = null,
    tool_end: ?Io.Timestamp = null,
    tool_result: ?Io.Timestamp = null,

    fn event(t: *Turn, params: ?Value, at: Io.Timestamp, line: []const u8) void {
        if (!same(text_of(get(params, "session")), t.session)) return;
        const kind = text_of(get(params, "type"));
        const has = struct {
            fn f(haystack: []const u8, needle: []const u8) bool {
                return std.mem.find(u8, haystack, needle) != null;
            }
        }.f;
        if (t.first == null and (same(kind, "turn.started") or has(line, t.prompt))) t.first = at;
        if (t.answer == null and has(line, "bench done")) t.answer = at;
        if (same(kind, "turn.completed")) t.completed = true;
        if (t.code and has(line, "\"codemode\"")) {
            if (same(kind, "item.started")) t.tool_start = at;
            if (same(kind, "item.completed")) t.tool_end = at;
        }
        if (t.code and has(line, "BENCH-READS-OK") and same(kind, "item.completed")) {
            t.tool_result = at;
        }
    }
};

const Error = error{ Failed, OutOfMemory };

/// One run: its private root, its children, its connection and its record.
const Bench = struct {
    arena: std.mem.Allocator,
    io: Io,
    config: Config,
    /// This process's pid: the children end with it.
    harness: []const u8,
    row: Row,
    why: []const u8 = "",
    root: []const u8 = "",
    home: []const u8 = "",
    tmp: []const u8 = "",
    state: []const u8 = "",
    project: []const u8 = "",
    listen: []const u8 = "",
    zig_socket: []const u8 = "",
    rules: []const u8 = "",
    request_log: []const u8 = "",
    file: []const u8 = "",
    stats: []const u8 = "",
    gui_script: []const u8 = "",
    session_db: []const u8 = "",
    url: []const u8 = "",
    socket: []const u8 = "",
    procs: std.ArrayList(host_link.Proc) = .empty,
    conn: host_link.LineConn = undefined,
    connected: bool = false,
    next_id: i64 = 0,

    fn fail(b: *Bench, comptime format: []const u8, args: anytype) Error {
        b.why = try b.arena.print(format, args);
        return error.Failed;
    }

    fn join(b: *Bench, parts: []const []const u8) Error![]const u8 {
        return common.join(b.arena, parts);
    }

    fn now(b: *Bench) Io.Timestamp {
        return Io.Timestamp.now(b.io, .awake);
    }

    fn after(b: *Bench, ms: u32) Io.Timestamp {
        return b.now().addDuration(.fromMilliseconds(ms));
    }

    fn left_ms(b: *Bench, deadline: Io.Timestamp) u32 {
        const ns = b.now().durationTo(deadline).toNanoseconds();
        if (ns <= 0) return 0;
        return @intCast(@min(@divFloor(ns, std.time.ns_per_ms), std.math.maxInt(u32)));
    }

    fn ms_since(b: *Bench, start: Io.Timestamp) f64 {
        return ms_between(start, b.now());
    }

    fn ms_between(start: Io.Timestamp, end: Io.Timestamp) f64 {
        const ns: f64 = @floatFromInt(start.durationTo(end).toNanoseconds());
        return ns / std.time.ns_per_ms;
    }

    fn sleep(b: *Bench, ms: u32) void {
        b.io.sleep(.fromMilliseconds(ms), .awake) catch |err| switch (err) {
            error.Canceled => return,
        };
    }

    /// Checks the run's root, its project and the paths a launch uses, with `extra`.
    fn guard(b: *Bench, repo: ?[]const u8, extra: []const []const u8) Error!void {
        var paths: std.ArrayList([]const u8) = .empty;
        try paths.appendSlice(b.arena, &.{
            b.home, b.tmp, b.state, b.project, b.listen, b.zig_socket,
        });
        try paths.appendSlice(b.arena, extra);
        var failure: safe_root.Failure = .{};
        safe_root.check(b.arena, b.io, .{
            .root = b.root,
            .project = repo,
            .paths = paths.items,
        }, &failure) catch |err| return b.fail("safe-root: {s}{s}: {s}", .{
            failure.path, failure.suffix, safe_root.describe(err),
        });
    }

    /// argv in an empty environment with only PATH.
    fn bare(b: *Bench, tail_argv: []const []const u8) Error![]const []const u8 {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(b.arena, &.{ "/usr/bin/env", "-i", "PATH=/usr/bin:/bin" });
        try argv.appendSlice(b.arena, tail_argv);
        return argv.items;
    }

    /// argv in an empty environment with the run's HOME, tmp and state and the harness.
    fn clean(b: *Bench, tail_argv: []const []const u8) Error![]const []const u8 {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(b.arena, &.{
            "GIT_CONFIG_NOSYSTEM=1",
            try b.arena.print("HOME={s}", .{b.home}),
            try b.arena.print("TMPDIR={s}", .{b.tmp}),
            try b.arena.print("YMIR_STATE_DIR={s}", .{b.state}),
            try b.arena.print("{s}={s}", .{ safe_root.HARNESS_ENV, b.harness }),
        });
        try argv.appendSlice(b.arena, tail_argv);
        return b.bare(argv.items);
    }

    /// clean with the fake provider as the model.
    fn model(b: *Bench, tail_argv: []const []const u8) Error![]const []const u8 {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(b.arena, &.{
            try b.arena.print("YMIR_PROVIDER_FAKE_URL={s}", .{b.url}),
            "YMIR_PROVIDER_FAKE_MODELS=m",
            "YMIR_MODEL=fake/m",
            "YMIR_TOOLS=all",
        });
        try argv.appendSlice(b.arena, tail_argv);
        return b.clean(argv.items);
    }

    /// Runs argv to its end and returns its stdout; a failed run fails the step.
    fn checked(
        b: *Bench,
        argv: []const []const u8,
        cwd: ?[]const u8,
        seconds: u32,
    ) Error![]const u8 {
        const r = try common.run(b.arena, b.io, argv, .{ .cwd = cwd, .timeout_seconds = seconds });
        if (!r.ok()) {
            const words = try std.mem.join(b.arena, " ", argv);
            return b.fail("{s}: {s} {s}", .{ words, r.failure orelse "nil", r.stderr });
        }
        return r.stdout;
    }

    fn write(b: *Bench, path: []const u8, data: []const u8) Error!void {
        Io.Dir.cwd().writeFile(b.io, .{ .sub_path = path, .data = data }) catch |err|
            return b.fail("{s}: {t}", .{ path, err });
    }

    fn load_avg(b: *Bench) Error![3]f64 {
        const text = try b.checked(
            try b.bare(&.{ "/usr/sbin/sysctl", "-n", "vm.loadavg" }),
            null,
            CHECKED_SECONDS,
        );
        return parse_load(text) orelse b.fail("missing load averages", .{});
    }

    fn process_sample(b: *Bench, pid: std.posix.pid_t) Error!Sample {
        const text = try b.checked(
            try b.clean(&.{ "/bin/ps", "-axo", "pid=,ppid=,rss=,time=" }),
            null,
            CHECKED_SECONDS,
        );
        return parse_ps(text, pid) orelse b.fail("owned process exited before RSS sample", .{});
    }

    /// Starts argv in the project; the run kills it at its end.
    fn spawn(b: *Bench, argv: []const []const u8) Error!u32 {
        const index: u32 = @intCast(b.procs.items.len);
        const stderr_path = try b.join(&.{ b.root, try b.arena.print("proc{d}.err", .{index}) });
        const child = host_link.Proc.spawn(b.arena, b.io, argv, .{
            .cwd = b.project,
            .stderr_path = stderr_path,
        }) catch |err| return b.fail("{s}: {t}", .{ argv[0], err });
        try b.procs.append(b.arena, child);
        return index;
    }

    fn stderr_of(b: *Bench, id: u32) []const u8 {
        return b.procs.items[id].stderr_text(b.arena, b.io, STDERR_BYTES_MAX);
    }

    fn start_fake(b: *Bench) Error!void {
        const id = try b.spawn(try b.clean(&.{
            b.config.fake, "--rules", b.rules, "--log", b.request_log, "--text", "bench done",
        }));
        const deadline = b.after(FAKE_START_MS);
        for (0..FAKE_LINES_MAX) |_| {
            const left = b.left_ms(deadline);
            if (left == 0) break;
            const result = b.procs.items[id].read_line(b.io, left) catch |err|
                return b.fail("fake provider did not start: {t}", .{err});
            switch (result) {
                .line => |line| if (find_url(line)) |url| {
                    b.url = try b.arena.dupe(u8, url);
                    return;
                },
                .timeout, .closed => break,
            }
        }
        return b.fail("fake provider did not start: {s}", .{b.stderr_of(id)});
    }

    fn send(b: *Bench, method: []const u8, params: []const u8) Error!i64 {
        b.next_id += 1;
        const line = try b.arena.print(
            "{{\"id\":{d},\"jsonrpc\":\"2.0\",\"method\":{f},\"params\":{s}}}",
            .{ b.next_id, std.json.fmt(method, .{}), params },
        );
        try b.send_line(line);
        return b.next_id;
    }

    fn send_line(b: *Bench, line: []const u8) Error!void {
        b.conn.send(line) catch |err| return b.fail("socket send: {t}", .{err});
    }

    /// Reads lines until the reply to `want` (and, with a turn, its turn.completed event).
    fn collect(b: *Bench, want: i64, events: ?*Turn) Error!Reply {
        var reply: ?Reply = null;
        const deadline = b.after(RPC_MS);
        for (0..RPC_LINES_MAX) |_| {
            const left = b.left_ms(deadline);
            if (left == 0) return b.fail("benchmark RPC timed out", .{});
            const result = b.conn.recv(b.io, left) catch |err|
                return b.fail("socket receive: {t}", .{err});
            const received = b.now();
            // The reader reuses its buffer, and the parsed strings may point into the line.
            const line = switch (result) {
                .line => |l| try b.arena.dupe(u8, l),
                .timeout, .closed => return b.fail("socket receive: {t}", .{result}),
            };
            const msg = std.json.parseFromSliceLeaky(Value, b.arena, line, .{}) catch |err|
                return b.fail("json: {t}: {s}", .{ err, head(line, REPLY_TEXT_BYTES_MAX) });
            const method = get(msg, "method");
            if (events) |t| {
                if (same(text_of(method), "event")) t.event(get(msg, "params"), received, line);
            }
            const id = host_link.int(get(msg, "id"));
            if (id != null and id.? == want and method == null) {
                if (!same(text_of(get(msg, "jsonrpc")), "2.0")) {
                    return b.fail("assertion failed!", .{});
                }
                const value = get(msg, "result") orelse
                    return b.fail("{s}", .{head(line, REPLY_TEXT_BYTES_MAX)});
                reply = .{ .result = value, .bytes = line.len, .at = received };
            }
            if (reply) |r| {
                if (events == null or events.?.completed) return r;
            }
        }
        return b.fail("benchmark RPC event limit exceeded", .{});
    }

    fn call(b: *Bench, method: []const u8, params: []const u8) Error!Reply {
        return b.collect(try b.send(method, params), null);
    }

    fn quoted(b: *Bench, text: []const u8) Error![]const u8 {
        return b.arena.print("{f}", .{std.json.fmt(text, .{})});
    }

    /// One turn on the empty session; `code` asks the fake provider for the codemode reads.
    fn turn(b: *Bench, session: []const u8, prompt: []const u8, code: bool) Error!void {
        var t: Turn = .{ .prompt = prompt, .code = code, .session = session };
        const start = b.now();
        const params = try b.arena.print("{{\"input\":{{\"text\":{s}}},\"session\":{s}}}", .{
            try b.quoted(prompt), try b.quoted(session),
        });
        _ = try b.collect(try b.send("turn/start", params), &t);
        const answer = t.answer orelse
            return b.fail("fake turn did not emit the expected answer", .{});
        if (!t.completed) return b.fail("fake turn did not emit the expected answer", .{});
        const v = &b.row.values;
        if (code) {
            if (t.tool_start == null or t.tool_end == null or t.tool_result == null) {
                return b.fail("missing codemode start, end or read receipt", .{});
            }
            v.codemode_20_read_ms = ms_between(t.tool_start.?, t.tool_end.?);
        } else {
            const first = t.first orelse return b.fail("fake turn had no first event", .{});
            v.turn_first_event_ms = ms_between(start, first);
            v.turn_first_answer_ms = ms_between(start, answer);
        }
    }

    fn tui(b: *Bench, exe: []const u8) Error!void {
        if (comptime !pty.supported) return b.fail("no pseudo terminal on this platform", .{});
        try b.guard(b.project, &.{b.socket});
        const v = &b.row.values;
        var start = b.now();
        var terminal: pty.Process = undefined;
        terminal.start(b.arena, b.io, b.arena, .{
            .argv = try b.model(&.{ "TERM=xterm-256color", exe, b.project }),
            .env = &.{},
            .cwd = b.project,
            .columns = 120,
            .rows = 40,
        }) catch |err| return b.fail("{s}: {t}", .{ exe, err });
        defer terminal.deinit(b.arena);
        const row = try terminal.wait_text(b.arena, b.io, "Please change the", .shown, UI_WAIT_MS);
        if (row != .done) {
            return b.fail("TUI did not draw the fixture row: {s}", .{
                try terminal.screen_text(b.arena),
            });
        }
        v.tui_start_ms = b.ms_since(start);
        start = b.now();
        terminal.send("\r") catch |err| return b.fail("TUI send: {t}", .{err});
        const timeline = try terminal.wait_text(
            b.arena,
            b.io,
            "The parser now reads",
            .shown,
            UI_WAIT_MS,
        );
        if (timeline != .done) {
            return b.fail("TUI did not draw the long timeline: {s}", .{
                try terminal.screen_text(b.arena),
            });
        }
        v.tui_open_to_render_ms = b.ms_since(start);
        terminal.send("\x03") catch |err| return b.fail("TUI send: {t}", .{err});
        const end = terminal.wait_end(b.io, END_MS);
        const normal = if (end) |e| switch (e) {
            .exited => |code| code == 0,
            .signaled => false,
        } else false;
        if (!normal) return b.fail("TUI did not exit normally", .{});
    }

    /// The time a GUI stdout line equal to `expected` came.
    fn marker(b: *Bench, app: u32, expected: []const u8) Error!Io.Timestamp {
        const deadline = b.after(GUI_MARKER_MS);
        for (0..GUI_LINES_MAX) |_| {
            const left = b.left_ms(deadline);
            if (left == 0) return b.fail("GUI deadline: {s}", .{expected});
            const result = b.procs.items[app].read_line(b.io, left) catch |err|
                return b.fail("GUI {s}: {t}", .{ expected, err });
            switch (result) {
                .line => |line| if (std.mem.eql(u8, line, expected)) return b.now(),
                .timeout, .closed => return b.fail("GUI {s}: {t} {s}", .{
                    expected, result, tail(b.stderr_of(app), GUI_TAIL_BYTES),
                }),
            }
        }
        return b.fail("GUI did not emit {s}", .{expected});
    }

    fn gui(b: *Bench, exe: []const u8) Error!void {
        try b.guard(b.project, &.{ b.socket, b.gui_script });
        var script: std.ArrayList(u8) = .empty;
        try script.appendSlice(
            b.arena,
            "echo BENCH_FRAME\nwait \"The parser now reads\" 8000\n" ++
                "echo BENCH_TIMELINE\nwait 4500\n",
        );
        for (1..GUI_WHEELS + 1) |i| {
            try script.print(b.arena, "wheel 800 480 5\nsettle\necho BENCH_WHEEL_{d}\n", .{i});
        }
        try script.appendSlice(b.arena, "quit\n");
        try b.write(b.gui_script, script.items);
        const v = &b.row.values;
        const start = b.now();
        const app = try b.spawn(try b.model(&.{
            "YMIR_HEADLESS_REAL=1",
            "YMIR_SOFTWARE=1",
            try b.arena.print("YMIR_SESSIONS_DIR={s}/.ymir/local/sessions", .{b.project}),
            exe,
            "--headless",
            b.gui_script,
            "--session",
            "imp1k",
            b.project,
        }));
        defer b.procs.items[app].kill();
        v.gui_first_frame_ms = ms_between(start, try b.marker(app, "BENCH_FRAME"));
        v.gui_timeline_ms = ms_between(start, try b.marker(app, "BENCH_TIMELINE"));
        b.sleep(GUI_SETTLE_MS);
        const pid = b.procs.items[app].pid;
        const before = try b.process_sample(pid);
        const idle = b.now();
        b.sleep(IDLE_MS);
        const sample = try b.process_sample(pid);
        v.gui_idle_rss_kib = sample.rss_kib;
        v.gui_idle_cpu_pct = 100 * (sample.cpu_ms - before.cpu_ms) / b.ms_since(idle);
        var last = try b.marker(app, "BENCH_WHEEL_1");
        // Marker intervals include wheel dispatch, repaint, settle frames and client I/O.
        // These are not isolated frame times.
        b.row.gui_wheel_ms = .empty;
        for (2..GUI_WHEELS + 1) |i| {
            const at = try b.marker(app, try b.arena.print("BENCH_WHEEL_{d}", .{i}));
            try b.row.gui_wheel_ms.?.append(b.arena, ms_between(last, at));
            last = at;
        }
        const end = b.procs.items[app].wait(b.io, END_MS);
        const normal = if (end) |e| switch (e) {
            .exited => |code| code == 0,
            .signal => false,
        } else false;
        if (!normal) return b.fail("GUI failed: {s}", .{tail(b.stderr_of(app), GUI_TAIL_BYTES)});
    }

    fn compact(b: *Bench) Error!f64 {
        _ = try b.call(
            "settings/write",
            "{\"key\":\"model\",\"scope\":\"session\",\"session\":\"imp1k\",\"value\":\"fake/m\"}",
        );
        _ = try b.call("model/list", "{\"session\":\"imp1k\"}");
        const t = b.now();
        const reply = try b.call("context/compact", "{\"session\":\"imp1k\"}");
        if (get(reply.result, "seq") == null) {
            return b.fail("compact did not return a seq: {s}", .{
                head(try host_link.encode(b.arena, reply.result), COMPACT_TEXT_BYTES_MAX),
            });
        }
        const elapsed = b.ms_since(t);
        const persisted = try b.checked(
            try b.clean(&.{ "/usr/bin/sqlite3", "-readonly", b.session_db, COMPACT_SQL }),
            null,
            CHECKED_SECONDS,
        );
        const rows = lua_int(persisted) orelse return b.fail("assertion failed!", .{});
        b.row.compact_rows = rows;
        b.row.compact_rpc_ms = elapsed;
        if (rows != 1) {
            return b.fail("compact returned without a completed fake-provider summary item", .{});
        }
        return elapsed;
    }

    /// The steps of one run; an error ends the run and goes into its record.
    fn body(b: *Bench, arm: Arm, bin: []const u8) Error!void {
        const row = &b.row;
        const v = &row.values;
        row.load_start = try b.load_avg();
        try b.guard(null, &.{ b.rules, b.request_log, b.file });
        for ([_][]const u8{ b.home, b.tmp, b.state }) |dir| {
            Io.Dir.createDirAbsolute(b.io, dir, .default_dir) catch |err|
                return b.fail("{s}: {t}", .{ dir, err });
        }
        _ = try b.checked(
            try b.clean(&.{ "/bin/mkdir", "-m", "700", "-p", b.listen }),
            null,
            CHECKED_SECONDS,
        );
        try b.guard(null, &.{ b.rules, b.request_log, b.file, b.session_db });
        _ = try b.checked(
            try b.clean(&.{ b.config.fixture, "--fixtures-only", b.project }),
            b.root,
            FIXTURE_SECONDS,
        );
        _ = try b.checked(
            try b.clean(&.{ "/usr/bin/git", "init", "-q", "--template=" }),
            b.project,
            CHECKED_SECONDS,
        );
        try b.guard(b.project, &.{ b.rules, b.request_log, b.file, b.session_db });
        row.large_items = lua_int(try b.checked(
            try b.clean(&.{ "/usr/bin/sqlite3", b.session_db, "select count(*) from item;" }),
            null,
            CHECKED_SECONDS,
        ));
        if (row.large_items == null or row.large_items.? != 1000) {
            return b.fail("fixture item count is not 1000", .{});
        }
        _ = try b.checked(
            try b.clean(&.{ "/usr/bin/sqlite3", b.session_db, HISTORY_SQL }),
            null,
            CHECKED_SECONDS,
        );
        var fixture: std.ArrayList(u8) = .empty;
        for (0..FIXTURE_LINES) |_| try fixture.appendSlice(b.arena, FIXTURE_LINE);
        try b.write(b.file, fixture.items);
        try b.write(b.rules, try b.arena.print(
            "user\tBENCHCODE\tcodemode\t{{\"code\":{f},\"language\":\"lua\"}}\n",
            .{std.json.fmt(BENCH_CODE, .{})},
        ));

        try b.guard(b.project, &.{ b.rules, b.request_log });
        try b.start_fake();
        try b.guard(b.project, &.{b.stats});
        var t = b.now();
        const host = try b.spawn(try b.model(&.{
            try b.arena.print("YMIR_RUN_STATS={s}", .{b.stats}),
            bin,
            "--host",
            "--listen",
            try b.arena.print("unix:{s}", .{b.listen}),
            "--project",
            b.project,
            "--state",
            b.state,
        }));
        var socket: ?[]const u8 = null;
        for (0..HOST_LINES_MAX) |_| {
            const result = b.procs.items[host].read_line(b.io, HOST_LINE_MS) catch |err|
                return b.fail("host not ready: {t} {s}", .{ err, b.stderr_of(host) });
            const line = switch (result) {
                .line => |line| line,
                .timeout, .closed => return b.fail("host not ready: {t} {s}", .{
                    result, b.stderr_of(host),
                }),
            };
            if (ready_socket(line)) |path| {
                socket = try b.arena.dupe(u8, path);
                break;
            }
        }
        row.host_ready_line_ms = b.ms_since(t);
        const path = socket orelse return b.fail("unexpected socket: nil", .{});
        if (!std.mem.eql(u8, path, b.listen) and !std.mem.eql(u8, path, b.zig_socket)) {
            return b.fail("unexpected socket: {s}", .{path});
        }
        b.socket = path;
        try b.guard(b.project, &.{path});
        b.conn.connect(b.arena, b.io, path) catch |err|
            return b.fail("connect {s}: {t}", .{ path, err });
        b.connected = true;
        const initialized = try b.call(
            "initialize",
            "{\"client_info\":{\"name\":\"release-bench\",\"version\":\"1\"}," ++
                "\"protocol_version\":1}",
        );
        const filled = switch (initialized.result) {
            .object => |o| o.count() > 0,
            .array => |a| a.items.len > 0,
            else => false,
        };
        if (!filled) return b.fail("empty initialize result", .{});
        v.host_ready_ms = ms_between(t, initialized.at);
        row.initialize_response_bytes = @intCast(initialized.bytes);
        try b.send_line("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}");
        const host_pid = b.procs.items[host].pid;
        const before = try b.process_sample(host_pid);
        const idle_start = b.now();
        b.sleep(IDLE_MS);
        const idle = try b.process_sample(host_pid);
        v.host_idle_rss_kib = idle.rss_kib;
        v.host_idle_cpu_pct = 100 * (idle.cpu_ms - before.cpu_ms) / b.ms_since(idle_start);
        t = b.now();
        const large = try b.call("session/read", "{\"session\":\"imp1k\"}");
        v.large_open_ms = b.ms_since(t);
        if (!same(session_of(large.result), "imp1k")) {
            return b.fail("large session/read returned another session", .{});
        }
        const large_sample = try b.process_sample(host_pid);
        v.host_large_rss_kib = large_sample.rss_kib;
        v.tree_large_rss_kib = large_sample.tree_rss_kib;
        row.large_child_count = large_sample.children;

        if (b.config.ui) |ui| {
            if (arm == .zig) {
                b.tui(ui.zig_tui) catch |err| switch (err) {
                    error.Failed => row.tui_error = head(b.why, TUI_ERROR_BYTES_MAX),
                    error.OutOfMemory => |e| return e,
                };
            }
            b.gui(if (arm == .zig) ui.zig_gui else ui.odin_gui) catch |err| switch (err) {
                error.Failed => row.gui_error = b.why,
                error.OutOfMemory => |e| return e,
            };
        }

        t = b.now();
        const created = try b.call(
            "session/create",
            try b.arena.print("{{\"root\":{s}}}", .{try b.quoted(b.project)}),
        );
        v.empty_create_ms = b.ms_since(t);
        const empty = session_of(created.result) orelse
            return b.fail("missing empty session id", .{});
        const session_params = try b.arena.print("{{\"session\":{s}}}", .{try b.quoted(empty)});
        t = b.now();
        const empty_read = try b.call("session/read", session_params);
        v.empty_read_ms = b.ms_since(t);
        if (!same(session_of(empty_read.result), empty)) {
            return b.fail("empty session/read returned another session", .{});
        }
        _ = try b.call("session/subscribe", try b.arena.print(
            "{{\"after_seq\":0,\"session\":{s}}}",
            .{try b.quoted(empty)},
        ));
        try b.turn(empty, "BENCHPLAIN", false);
        const stats = try common.read_or_null(b.arena, b.io, Io.Dir.cwd(), b.stats) orelse "";
        var lines = std.mem.tokenizeScalar(u8, stats, '\n');
        while (lines.next()) |line| {
            const record = std.json.parseFromSliceLeaky(Value, b.arena, line, .{}) catch |err|
                return b.fail("json: {t}: {s}", .{ err, head(line, REPLY_TEXT_BYTES_MAX) });
            if (!same(text_of(get(record, "type")), "call_stats")) continue;
            if (host_link.int(get(record, "status")) != 200) continue;
            const build_ms = number_of(get(record, "build_ms")) orelse continue;
            if (build_ms < 0) continue;
            v.request_build_ms = get(record, "build_ms");
            row.request_body_bytes = get(record, "bodyBytes");
            break;
        }
        if (v.request_build_ms == null) row.request_build_error = "no successful call_stats record";
        b.turn(empty, "BENCHCODE", true) catch |err| switch (err) {
            error.Failed => row.codemode_error = b.why,
            error.OutOfMemory => |e| return e,
        };
        if (b.compact()) |elapsed| {
            v.large_compact_reply_ms = elapsed;
        } else |err| switch (err) {
            error.Failed => row.compact_error = b.why,
            error.OutOfMemory => |e| return e,
        }
    }

    /// One run in a new private root: the steps, the cleanup, the record. error.Failed here
    /// ends the bench (`b.why` says why) after the record of a failed run is printed.
    fn run(b: *Bench, arm: Arm, bin: []const u8, output: common.Output) Error!void {
        const created = safe_root.create_host_root(b.arena, b.io) catch |err|
            return b.fail("mktemp: {s}", .{safe_root.describe(err)});
        // mktemp names /tmp; on macOS the children see its real path.
        b.root = if (builtin.os.tag == .macos)
            try b.arena.print("/private{s}", .{created})
        else
            created;
        b.home = try b.join(&.{ b.root, "h" });
        b.tmp = try b.join(&.{ b.root, "t" });
        b.state = try b.join(&.{ b.root, "s" });
        b.project = try b.join(&.{ b.root, "p" });
        b.listen = try b.join(&.{ b.state, "run/host" });
        b.zig_socket = try b.join(&.{ b.listen, "server.sock" });
        b.rules = try b.join(&.{ b.root, "rules" });
        b.request_log = try b.join(&.{ b.root, "requests" });
        b.file = try b.join(&.{ b.project, "bench.txt" });
        b.stats = try b.join(&.{ b.root, "stats.jsonl" });
        b.gui_script = try b.join(&.{ b.root, "gui.txt" });
        b.session_db = try b.join(&.{ b.project, ".ymir/local/sessions/imp1k/session.db" });

        var failed: ?[]const u8 = null;
        b.body(arm, bin) catch |err| switch (err) {
            error.Failed => failed = b.why,
            error.OutOfMemory => |e| return e,
        };
        if (b.connected) b.conn.close(b.io);
        b.connected = false;
        var index = b.procs.items.len;
        while (index > 0) {
            index -= 1;
            b.procs.items[index].kill();
        }
        var failure: safe_root.Failure = .{};
        safe_root.check(b.arena, b.io, .{ .root = b.root }, &failure) catch |err|
            return b.fail("safe-root: {s}{s}: {s}", .{
                failure.path, failure.suffix, safe_root.describe(err),
            });
        Io.Dir.cwd().deleteTree(b.io, b.root) catch |err|
            return b.fail("{s}: {t}", .{ b.root, err });
        b.row.load_end = try b.load_avg();
        b.row.@"error" = failed;
        output.print("{s}\n", .{try row_text(b.arena, b.row)}) catch |err| switch (err) {
            error.WriteFailed => return b.fail("stdout: {t}", .{err}),
        };
        if (failed) |why| return b.fail("{s}", .{why});
    }
};

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    var arena_state: std.heap.ArenaAllocator = .init(init.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var out_buffer: [4096]u8 = undefined;
    var err_buffer: [4096]u8 = undefined;
    var out_file = Io.File.stdout().writer(io, &out_buffer);
    var err_file = Io.File.stderr().writer(io, &err_buffer);
    const output: common.Output = .{ .out = &out_file.interface, .err = &err_file.interface };

    const config = switch (try front(io, args, output)) {
        .exit => |code| return code,
        .run => |config| config,
    };
    const harness = try arena.print("{d}", .{std.c.getpid()});
    var run_arena: std.heap.ArenaAllocator = .init(init.gpa);
    defer run_arena.deinit();
    for (1..config.pairs + 1) |sample| {
        // Odd samples run the Zig arm first, even samples the reference arm.
        const order: [2]Arm = if (sample % 2 == 1) .{ .zig, .odin } else .{ .odin, .zig };
        for (order) |arm| {
            _ = run_arena.reset(.retain_capacity);
            var b: Bench = .{
                .arena = run_arena.allocator(),
                .io = io,
                .config = config,
                .harness = harness,
                .row = .{ .arm = arm, .sample = @intCast(sample) },
            };
            const bin = switch (arm) {
                .zig => config.zig,
                .odin => config.odin,
            };
            b.run(arm, bin, output) catch |err| switch (err) {
                error.Failed => {
                    try output.print_err("error: {s}\n", .{b.why});
                    return 1;
                },
                error.OutOfMemory => |e| return e,
            };
        }
    }
    return 0;
}

test "bench writes its record as json.encode does" {
    // no reference test: build tool moved from tools/bench.lua; the expected strings are the
    // script library's json.encode of the same tables (bench-lua.txt in the lane's run folder)
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var row: Row = .{ .arm = .zig, .sample = 1 };
    row.values.host_ready_ms = 12.5;
    row.values.host_idle_rss_kib = 2048;
    row.values.request_build_ms = .{ .integer = 3 };
    row.values.host_idle_cpu_pct = 0.0;
    row.values.large_open_ms = 1234.0625;
    row.load_start = parse_load("{ 6.53 5.77 4.73 }").?;
    row.load_end = parse_load("{ 7.00 2.10 1.25 }").?;
    row.gui_wheel_ms = .empty;
    row.large_items = lua_int("1000\n");
    row.@"error" = "a \"b\"\n\tc/d";
    row.compact_rows = 1;
    row.request_body_bytes = .{ .integer = 4096 };
    try std.testing.expectEqualStrings(
        "{\"arm\":\"zig\",\"compact_rows\":1,\"error\":\"a \\\"b\\\"\\n\\tc/d\"," ++
            "\"gui_wheel_ms\":{},\"large_items\":1000,\"load_end\":[7.0,2.1,1.25]," ++
            "\"load_start\":[6.53,5.77,4.73],\"request_body_bytes\":4096,\"sample\":1," ++
            "\"values\":{\"host_idle_cpu_pct\":0.0,\"host_idle_rss_kib\":2048," ++
            "\"host_ready_ms\":12.5,\"large_open_ms\":1234.0625,\"request_build_ms\":3}}",
        try row_text(arena, row),
    );
    try std.testing.expectEqualStrings(
        "{\"arm\":\"odin\",\"sample\":2,\"values\":{}}",
        try row_text(arena, .{ .arm = .odin, .sample = 2 }),
    );
}

test "bench reads the load, the process table, the fake URL and the ready line" {
    // no reference test: the patterns of tools/bench.lua (vm.loadavg, ps, the URL, the ready
    // line); proof: bench-lua.txt and bench-zig.txt in the lane's run folder
    try std.testing.expectEqual([3]f64{ 3.53, 4.51, 4.46 }, parse_load("{ 3.53 4.51 4.46 }\n").?);
    try std.testing.expectEqual(null, parse_load("{ 3.53 4.51 }"));
    try std.testing.expectEqual(null, parse_load("{ 1.0 2.0 3.0 4.0 }"));
    const ps =
        \\    1     0  20320  46:36.23
        \\  261     1  15600   5:34.14
        \\  297   261   1344   0:00.46
        \\  298   261    100   0:00.01
        \\
    ;
    const s = parse_ps(ps, 261).?;
    try std.testing.expectEqual(15600, s.rss_kib);
    try std.testing.expectApproxEqAbs((5 * 60 + 34.14) * 1000, s.cpu_ms, 1e-6);
    try std.testing.expectEqual(15600 + 1344 + 100, s.tree_rss_kib);
    try std.testing.expectEqual(2, s.children);
    try std.testing.expectEqual(null, parse_ps(ps, 999));
    try std.testing.expectEqualStrings(
        "http://127.0.0.1:4100/v1",
        find_url("listening on http://127.0.0.1:4100/v1 now").?,
    );
    try std.testing.expectEqual(null, find_url("http://127.0.0.1:/v1"));
    try std.testing.expectEqualStrings("/s/run/host", ready_socket("ready unix:/s/run/host").?);
    try std.testing.expectEqual(null, ready_socket("ready unix:/a b"));
    try std.testing.expectEqual(null, lua_int("x"));
}

test "bench checks its arguments as the script did" {
    // no reference test: the usage checks of tools/bench.lua; proof: bench-lua.txt and
    // bench-zig.txt in the lane's run folder
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var out: Io.Writer.Allocating = .init(arena);
    var err: Io.Writer.Allocating = .init(arena);
    const output: common.Output = .{ .out = &out.writer, .err = &err.writer };
    const io = std.testing.io;
    const t = "/bin/sh";

    try std.testing.expectEqual(Front{ .exit = 1 }, try front(io, &.{"bench"}, output));
    try std.testing.expectEqualStrings(USAGE, err.written());
    err.clearRetainingCapacity();
    const six: []const []const u8 = &.{ "bench", t, t, t, t, "2", t };
    try std.testing.expectEqual(Front{ .exit = 1 }, try front(io, six, output));
    try std.testing.expectEqualStrings(USAGE, err.written());
    err.clearRetainingCapacity();
    const relative: []const []const u8 = &.{ "bench", t, "bin/x", t, t };
    try std.testing.expectEqual(Front{ .exit = 1 }, try front(io, relative, output));
    try std.testing.expectEqualStrings(
        "error: need an absolute binary path: bin/x\n",
        err.written(),
    );
    err.clearRetainingCapacity();
    const zero: []const []const u8 = &.{ "bench", t, t, t, t, "0" };
    try std.testing.expectEqual(Front{ .exit = 1 }, try front(io, zero, output));
    try std.testing.expectEqualStrings(USAGE, err.written());

    const plain = try front(io, &.{ "bench", t, t, t, t }, output);
    try std.testing.expectEqual(5, plain.run.pairs);
    try std.testing.expectEqual(null, plain.run.ui);
    const ui = try front(io, &.{ "bench", t, t, t, t, "3", t, t, "/bin/ls" }, output);
    try std.testing.expectEqual(3, ui.run.pairs);
    try std.testing.expectEqualStrings("/bin/ls", ui.run.ui.?.zig_tui);
}
