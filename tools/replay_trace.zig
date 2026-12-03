//! Replay trace: one recorded task session replayed on the reference server and on this server
//! through the Anthropic fake, with the tool result, the wire events and the call times of each
//! call compared.
//!
//!   zig build replay_trace -- REF_BIN ZIG_BIN FAKE_PROVIDER MESSAGES_JSONL BASE_REPO OUT
//!     [ZIG_BIN_2] [--reps N] [--probe DIR] [--turn-s S]
//!
//! MESSAGES_JSONL is a recorded session (one message per line: role user | assistant |
//! toolResult). The first user message is the turn text. Request K of a replay gets assistant
//! message K (its thinking, text and tool call) from the Anthropic fake of
//! tools/payload_anthropic_fake.zig in lazy mode, so every arm runs the same scripts in the same
//! order. The arms run one at a time, each on its own `cp -cR` clone of BASE_REPO with a private
//! HOME and state under --probe (default $HOME/.cache/ymir-gate/probe-replay), as a host with the
//! settings of the task bench: tools codemode, mode full, sandbox off, thinking high,
//! effort_escalate off, the odin compiler and /opt/homebrew/bin on PATH, YMIR_FFF_LIB from the
//! caller, no TMPDIR (test.sh of the bench repository refuses one outside /tmp and makes its
//! own). The clone is deleted after each replay. FAKE_PROVIDER is not used: the chat fake answers
//! by rules, not by the order of the requests; it stays in the argument list of
//! tools/payload_parity.zig. No replay starts while
//! /Users/vallahor/projects/ymir/.ymir/local/runs/bench-active exists.
//!
//! Per call K and arm: the tool result text that the arm sends in the request after call K (the
//! text of its tool_result blocks; other text blocks of that message are kept apart as "extra"),
//! the types of the wire events that name the call, and the call_stats row of that request
//! (YMIR_RUN_STATS: tool_ms, after_ms, post_ms, ymir_ms). Per replay: the wall from turn/start to
//! turn.completed and the load (uptime) at the start. Texts are compared after the normalisation
//! of tools/payload_parity.zig (the arm folder, the session id, ids, dates, ports, elapsed times
//! "[exit 0 · 21 ms]", the arm's notice nonces) and these masks of the replay route only:
//!   clock times "at 10:22:33" -> "at <TIME>", "<DATE>T10:22:33.000Z" -> "<DATE>T<TIME>"; a file
//!              position stays: "src/a.zig:12:34" and "a.c(583:12)" are not clock times
//!   durations  "odin: 2 folders in 0.2 s" -> "in <DUR>", also "21 ms"
//!   pids       "pid 4711" -> "pid <PID>"
//!   evidence   "Evidence s1-lo (src/runner)" -> "Evidence s<EV> (src/runner)": the scout id
//!              changes between two replays of the same binary
//!   scout ids  "scout:08511a11-5da4-42c0-8842-bf14029b1d64:2" -> "scout:<UUID>:2": a new random
//!              id in each replay of the same binary
//!   nav hints  contiguous runs of "[in Name first-last]" lines are sorted in place: the
//!              reference binary emits parallel read navigation hints in non-deterministic order
//!              across reps (the line content and count stay unchanged; non-hint lines keep their
//!              order)
//! A replay is void when a request did not get the answer its content asks for, or when a
//! recorded body is shorter than its Content-Length. The replay of rep 1 of each arm is compared
//! with the other arms and with the recorded result of the session file; reps 2 and up are
//! compared with rep 1 of the same arm (a change there is not deterministic). OUT gets report.md,
//! the normalised texts of each call (texts/ARM-K.txt, texts/rec-K.txt) and one folder per replay
//! (result.json, events.jsonl, stats.jsonl, the requests of rep 1).
//!
//! When the host of an arm sends the status.updated event "the session runner exited" (data
//! x-ymir/exit {code, signal}), that replay stops at once: its calls without a result are marked
//! "runner exited (code N, signal M)" in the report, counted apart from "differs", and the other
//! arms and reps go on. The replay folder keeps host.stderr and the *.log files of the arm's
//! state (logs/). The tool exits 3 when a runner exited in any replay, else 0. Each replay runs
//! in a child process of this program (`--replay ARM REP`), and the Anthropic fake in another.
const std = @import("std");
const Io = std.Io;
const common = @import("gate/common.zig");
const host_link = @import("host_link.zig");
const lua_json = @import("lua_json.zig");
const parity = @import("payload_parity.zig");
const anthropic_fake = @import("payload_anthropic_fake.zig");
const Value = std.json.Value;
const Ctx = parity.Ctx;
const get = host_link.get;
const text_of = host_link.text;
const int_of = host_link.int;
const object = parity.object;
const string = parity.string;
const integer = parity.integer;
const items_of = parity.items_of;
const prefix = parity.prefix;

const USAGE = "usage: zig build replay_trace -- REF_BIN ZIG_BIN FAKE_PROVIDER MESSAGES_JSONL " ++
    "BASE_REPO OUT [ZIG_BIN_2] [--reps N] [--probe DIR] [--turn-s S]";
const ACTIVE = "/Users/vallahor/projects/ymir/.ymir/local/runs/bench-active";
const MIN_FREE_GIB = 14;
const CELL = 120;
const SCRIPT_CELL = 80;
const MAIN_BYTES = 60;
const ACTIVE_WAITS_MAX = 100_000;
const ACTIVE_WAIT_MS = 30_000;
const EVENTS_MAX = 1_000_000;
const PORT_BASE = 45000;
const PORT_SPREAD = 1000;
/// Each arm of one replay round gets its own port: up to 3 arms in a stride of 4.
const PORT_STRIDE = 4;
const PATH_TAIL = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin";
const CLOCK = "((?:[01]?\\d|2[0-3]):[0-5]\\d(?::[0-5]\\d(?:\\.\\d+)?)?)(?:Z|\\b)";
const UUID = "[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}";
/// The masks after the literals, in order: the normalisation of payload_parity, then the masks
/// of the replay route.
const MASKS = [_][2][]const u8{
    .{ "yw_[0-9a-f]{8,}", "yw_<ID>" },
    .{ "\"tool_call_id\":\"[^\"]*\"", "\"tool_call_id\":\"<CALL>\"" },
    .{ "\"id\":\"[^\"]*\"", "\"id\":\"<CALL>\"" },
    .{ "\\d{4}-\\d{2}-\\d{2}", "<DATE>" },
    .{ "(?m)(^|[^\\w:(./]|>T)" ++ CLOCK, "%1<TIME>" },
    .{ "(127\\.0\\.0\\.1|localhost):\\d+", "127.0.0.1:<PORT>" },
    .{ "\\b\\d+(\\.\\d+)? ?(ms|s)\\]", "<ELAPSED>]" },
    .{ "\\b\\d+(\\.\\d+)? ?(ms|s)\\b", "<DUR>" },
    .{ "\\bpid[ =:]?\\d+", "pid <PID>" },
    .{ "\\bs\\d+-[a-z0-9]{2}\\b", "s<EV>" },
    .{ "scout:" ++ UUID, "scout:<UUID>" },
};
const STAT_KEYS = [_][]const u8{ "tool_ms", "after_ms", "post_ms", "ymir_ms" };

const ArmName = enum { ref, zig, zig2 };
const Arm = struct { name: ArmName, bin: []const u8 };
const Role = enum { user, assistant, toolResult };
const Block = enum { thinking, text, toolCall };
const Opt = enum { reps, @"turn-s", probe };
const EndType = enum { @"turn.completed", @"turn.failed", @"status.updated" };
const EventMethod = enum { event };
const BodyBlock = enum { tool_result, text };
const StatsType = enum { call_stats };

/// The enum value of a decoded text, or null for an absent value or an unknown text.
fn tag(comptime E: type, value: ?Value) ?E {
    return std.meta.stringToEnum(E, text_of(value) orelse return null);
}

/// The arguments of one program run.
const Run = struct {
    pos: []const []const u8,
    arms: []const Arm,
    messages: []const u8,
    base_repo: []const u8,
    out: []const u8,
    probe: []const u8,
    reps: u32,
    turn_s_text: []const u8,
    turn_ms: i64,
};

/// The session file: the turn text, the answer of each request, the recorded result of each
/// call, each script.
const Session = struct {
    turn: ?[]const u8,
    answers: []const Value,
    /// The recorded result of call K at index K - 1.
    recorded: []const ?[]const u8,
    scripts: []const []const u8,
    users: i64,
};

/// tostring of a decoded value: a table reads "table" (the script printed an address), an
/// absent value or a JSON null "nil".
fn lua_text(arena: std.mem.Allocator, value: ?Value) error{OutOfMemory}![]const u8 {
    const v = value orelse return "nil";
    return switch (v) {
        .string => |s| s,
        .integer => |i| arena.print("{d}", .{i}),
        .float => |f| if (f == @floor(f) and @abs(f) < 1e15)
            arena.print("{d}.0", .{f})
        else
            arena.print("{d}", .{f}),
        .number_string => |s| s,
        .bool => |b| if (b) "true" else "false",
        .null => "nil",
        .array, .object => "table",
    };
}

/// A Lua number of a decoded value, or null.
fn number(value: ?Value) ?f64 {
    const v = value orelse return null;
    return switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => null,
    };
}

/// True for a value that the script saw as a table: an object or an array.
fn is_table(value: ?Value) bool {
    const v = value orelse return false;
    return v == .object or v == .array;
}

fn joined(arena: std.mem.Allocator, parts: []const []const u8) error{OutOfMemory}![]const u8 {
    return std.mem.join(arena, "\n", parts);
}

fn text_blocks(
    arena: std.mem.Allocator,
    content: ?Value,
) error{OutOfMemory}![]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    for (items_of(content)) |b| {
        const kind = text_of(get(b, "type")) orelse continue;
        if (std.meta.stringToEnum(Block, kind) != .text) continue;
        if (text_of(get(b, "text"))) |t| try parts.append(arena, t);
    }
    return joined(arena, parts.items);
}

fn load_session(c: *Ctx, path: []const u8) Ctx.Error!Session {
    const text = (try c.read(path)) orelse return c.fatal(1, "no {s}", .{path});
    var turn: ?[]const u8 = null;
    var answers: std.ArrayList(Value) = .empty;
    var recorded: std.ArrayList(?[]const u8) = .empty;
    var scripts: std.ArrayList([]const u8) = .empty;
    var users: i64 = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0 and lines.peek() == null) break;
        const m = try lua_json.decode(c.arena, line) orelse
            return c.fatal(1, "{s}: not JSON: {s}", .{ path, prefix(line, 200) });
        const content = get(m, "content");
        const role_text = text_of(get(m, "role")) orelse continue;
        const role = std.meta.stringToEnum(Role, role_text) orelse continue;
        switch (role) {
            .user => {
                users += 1;
                if (turn == null) {
                    turn = text_of(content) orelse try text_blocks(c.arena, content);
                }
            },
            .assistant => {
                const a = try answer_of(c, content);
                try answers.append(c.arena, a);
                try recorded.append(c.arena, null);
                const code = text_of(get(get(a, "args"), "code"));
                const shown = text_of(get(a, "text")) orelse "";
                const script = code orelse try c.arena.print("(text) {s}", .{shown});
                try scripts.append(c.arena, script);
            },
            .toolResult => if (answers.items.len > 0) {
                recorded.items[answers.items.len - 1] = try text_blocks(c.arena, content);
            },
        }
    }
    return .{
        .turn = turn,
        .answers = answers.items,
        .recorded = recorded.items,
        .scripts = scripts.items,
        .users = users,
    };
}

/// The answer of one assistant message: its thinking, text and first tool call.
fn answer_of(c: *Ctx, content: ?Value) Ctx.Error!Value {
    var a: std.json.ObjectMap = .empty;
    var thinking: std.ArrayList([]const u8) = .empty;
    var texts: std.ArrayList([]const u8) = .empty;
    var extra_calls: i64 = 0;
    for (items_of(content)) |b| {
        const kind_text = text_of(get(b, "type")) orelse continue;
        const kind = std.meta.stringToEnum(Block, kind_text) orelse continue;
        switch (kind) {
            .thinking => {
                if (text_of(get(b, "thinking"))) |t| try thinking.append(c.arena, t);
                if (get(b, "thinkingSignature")) |sig| {
                    try a.put(c.arena, "signature", sig);
                } else {
                    _ = a.swapRemove("signature");
                }
            },
            .text => if (text_of(get(b, "text"))) |t| try texts.append(c.arena, t),
            .toolCall => if (a.get("tool") != null) {
                extra_calls += 1;
            } else {
                if (get(b, "name")) |name| try a.put(c.arena, "tool", name);
                if (get(b, "arguments")) |args| try a.put(c.arena, "args", args);
            },
        }
    }
    if (extra_calls > 0) try a.put(c.arena, "extra_calls", integer(extra_calls));
    if (thinking.items.len > 0) {
        try a.put(c.arena, "thinking", string(try joined(c.arena, thinking.items)));
    }
    if (texts.items.len > 0) try a.put(c.arena, "text", string(try joined(c.arena, texts.items)));
    return .{ .object = a };
}

fn is_digits(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |ch| if (!std.ascii.isDigit(ch)) return false;
    return true;
}

/// A navigation hint line "[in Name first-last]".
fn is_nav_line(line: []const u8) bool {
    if (!std.mem.startsWith(u8, line, "[in ") or !std.mem.endsWith(u8, line, "]")) return false;
    if (line.len < 5) return false;
    const inner = line[4 .. line.len - 1];
    const space = std.mem.findScalarLast(u8, inner, ' ') orelse return false;
    if (space == 0) return false;
    const range = inner[space + 1 ..];
    const dash = std.mem.findScalar(u8, range, '-') orelse return false;
    return is_digits(range[0..dash]) and is_digits(range[dash + 1 ..]);
}

fn less_text(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// Each contiguous run of navigation hint lines sorted in place.
fn sort_nav_runs(arena: std.mem.Allocator, s: []const u8) error{OutOfMemory}![]const u8 {
    if (std.mem.find(u8, s, "[in ") == null) return s;
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, s, '\n');
    while (it.next()) |l| try lines.append(arena, l);
    const all = lines.items;
    var i: usize = 0;
    while (i < all.len) {
        if (!is_nav_line(all[i])) {
            i += 1;
            continue;
        }
        var j = i;
        while (j + 1 < all.len and is_nav_line(all[j + 1])) j += 1;
        std.mem.sort([]const u8, all[i .. j + 1], {}, less_text);
        i = j + 1;
    }
    return joined(arena, all);
}

/// The normalisation of tools/payload_parity.zig, then the masks of the replay route.
fn normalise(
    arena: std.mem.Allocator,
    text: []const u8,
    literals: []const parity.Literal,
) parity.GsubError![]const u8 {
    var s = text;
    for (literals) |pair| {
        if (pair.from.len == 0) continue;
        s = try std.mem.replaceOwned(u8, arena, s, pair.from, pair.to);
    }
    for (MASKS) |rule| s = try parity.re_gsub(arena, s, rule[0], rule[1]);
    return sort_nav_runs(arena, s);
}

fn normalise_or_fatal(
    c: *Ctx,
    text: []const u8,
    literals: []const parity.Literal,
) Ctx.Error![]const u8 {
    return normalise(c.arena, text, literals) catch |err| switch (err) {
        error.OutOfMemory => |e| e,
        error.Regex => c.fatal(1, "a normalisation pattern does not compile", .{}),
    };
}

/// Waits while a bench runs, then checks the free disk of HOME.
fn wait_free(c: *Ctx) Ctx.Error!void {
    for (0..ACTIVE_WAITS_MAX) |_| {
        if (!c.exists(ACTIVE)) break;
        try c.print("bench-active exists; waiting\n", .{});
        try c.sleep_ms(ACTIVE_WAIT_MS);
    }
    const home = c.environ.get("HOME") orelse "";
    const df = (try c.run(&.{ "/bin/df", "-g", home }, .{})).stdout;
    var lines = std.mem.splitScalar(u8, df, '\n');
    _ = lines.next();
    const line = lines.next() orelse return;
    var fields = std.mem.tokenizeAny(u8, line, " \t");
    _ = fields.next();
    const total = fields.next() orelse return;
    const used = fields.next() orelse return;
    const avail = fields.next() orelse return;
    if (!is_digits(total) or !is_digits(used) or !is_digits(avail)) return;
    const free = std.fmt.parseInt(i64, avail, 10) catch return;
    if (free < MIN_FREE_GIB) {
        return c.fatal(1, "disk: {d} GiB free, under {d}", .{ free, MIN_FREE_GIB });
    }
}

/// The children and the wire results of one replay.
const State = struct {
    fake: ?host_link.Proc = null,
    host: ?host_link.Proc = null,
    link: parity.Link = .{},
    session: ?Value = null,
    turn_error: ?[]const u8 = null,
    end_event: ?[]const u8 = null,
    runner_exit: ?Value = null,
    wall_s: ?f64 = null,

    fn kill_all(s: *State) void {
        if (s.host) |*p| p.kill();
        if (s.fake) |*p| p.kill();
    }
};

const Paths = struct {
    base: []const u8,
    out: []const u8,
    proj: []const u8,
    state: []const u8,
    answers: []const u8,
    fake_out: []const u8,
};

/// The fake, the host and the turn of one replay. A Failed step ends the drive, as an error
/// inside the script's pcall did.
fn drive(
    c: *Ctx,
    o: *const Run,
    arm: Arm,
    p: Paths,
    envs: []const []const u8,
    port: u16,
    session_file: Session,
    s: *State,
) Ctx.Error!void {
    s.fake = try parity.spawn(c, &.{
        try c.self_path(),
        anthropic_fake.FLAG,
        try c.arena.print("{d}", .{port}),
        p.answers,
        p.fake_out,
    }, ".", try c.join(&.{ p.base, "fake.stderr" }), .{});
    const ready = try std.mem.concat(c.arena, u8, &.{ p.fake_out, ".ready" });
    for (0..parity.FAKE_READY_TRIES) |_| {
        if (c.exists(ready)) break;
        try c.sleep_ms(parity.STEP_MS);
    }
    if (!c.exists(ready)) {
        const err_text = s.fake.?.stderr_text(c.arena, c.io, parity.STDERR_SHOWN);
        return c.fail("the Anthropic fake did not start: {s}", .{err_text});
    }
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(c.arena, envs);
    try argv.appendSlice(c.arena, &.{
        "ANTHROPIC_API_KEY=fake-key",
        "YMIR_MODEL=" ++ parity.ANTHROPIC_MODEL,
        try c.arena.print("YMIR_TRUST_ROOTS={s}", .{p.proj}),
        arm.bin,
    });
    if (arm.name == .ref) try argv.appendSlice(c.arena, &.{ "--trust", p.proj });
    try argv.appendSlice(c.arena, &.{
        "--host",
        "--listen",
        try c.arena.print("unix:{s}/sock", .{p.base}),
        "--project",
        p.proj,
        "--state",
        p.state,
    });
    const host_err = try c.join(&.{ p.base, "host.stderr" });
    s.host = try parity.spawn(c, argv.items, p.proj, host_err, .{});
    const host = &s.host.?;
    var socket: ?[]const u8 = null;
    for (0..parity.HOST_LINES_MAX) |_| {
        const got = host.read_line(c.io, parity.HOST_LINE_MS) catch |err|
            return c.fail("host not ready: {t} {s}", .{
                err,
                host.stderr_text(c.arena, c.io, parity.STDERR_SHOWN),
            });
        const line = switch (got) {
            .line => |text| text,
            .timeout, .closed => return c.fail("host not ready: {t} {s}", .{
                got,
                host.stderr_text(c.arena, c.io, parity.STDERR_SHOWN),
            }),
        };
        if (std.mem.startsWith(u8, line, "ready unix:")) {
            const rest = line["ready unix:".len..];
            if (rest.len > 0 and std.mem.findAny(u8, rest, " \t\r\n\x0b\x0c") == null) {
                socket = try c.arena.dupe(u8, rest);
                break;
            }
        }
    }
    const path = socket orelse return c.fail("host not ready: no ready line", .{});
    const link = &s.link;
    link.conn.connect(c.arena, c.io, path) catch |err|
        return c.fail("connect {s}: {t}", .{ path, err });
    defer link.conn.close(c.io);
    const client = try object(c.arena, &.{ "name", "version" }, &.{
        string("replay-trace"), string("1"),
    });
    _ = try link.call(c, null, "initialize", try object(
        c.arena,
        &.{ "protocol_version", "client_info" },
        &.{ integer(1), client },
    ));
    try link.send(c, "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}");
    const created = try link.call(c, null, "session/create", try object(
        c.arena,
        &.{"root"},
        &.{string(p.proj)},
    ));
    const result = created.result orelse return c.fail("session/create: no result", .{});
    const sv = get(result, "session");
    const session = if (sv != null and sv.? == .object) get(sv, "id") else sv;
    s.session = session;
    _ = try link.call(c, null, "session/subscribe", try object(
        c.arena,
        &.{ "session", "after_seq" },
        &.{ session, integer(0) },
    ));
    const t0 = Io.Timestamp.now(c.io, .awake);
    const input = try object(c.arena, &.{"text"}, &.{
        if (session_file.turn) |t| string(t) else null,
    });
    const reply = try link.call(c, null, "turn/start", try object(
        c.arena,
        &.{ "session", "input" },
        &.{ session, input },
    ));
    if (reply.err) |e| s.turn_error = try c.encode(e);
    const deadline_ms = t0.toMilliseconds() + o.turn_ms;
    for (0..EVENTS_MAX) |_| {
        const left = deadline_ms - Io.Timestamp.now(c.io, .awake).toMilliseconds();
        if (left <= 0) break;
        const left_ms: u32 = @intCast(@min(left, std.math.maxInt(u32)));
        const got = link.conn.recv(c.io, left_ms) catch break;
        const line = switch (got) {
            .line => |text| text,
            .timeout, .closed => break,
        };
        const m = try link.take(c, line);
        if (tag(EventMethod, get(m, "method")) != .event) continue;
        const params = get(m, "params");
        if (!parity.same_id(get(params, "session"), session)) continue;
        const type_text = text_of(get(params, "type")) orelse continue;
        const kind = std.meta.stringToEnum(EndType, type_text) orelse continue;
        switch (kind) {
            .@"turn.completed", .@"turn.failed" => {
                s.end_event = @tagName(kind);
                break;
            },
            .@"status.updated" => {
                const data = get(params, "data");
                if (!is_table(data)) continue;
                const d = get(data, "x-ymir/exit");
                if (!is_table(d)) continue;
                s.runner_exit = try object(c.arena, &.{ "code", "signal", "at" }, &.{
                    get(d, "code"), get(d, "signal"), get(params, "at"),
                });
                s.end_event = "runner exited";
                break;
            },
        }
    }
    const elapsed_ns = t0.untilNow(c.io, .awake).toNanoseconds();
    s.wall_s = @as(f64, @floatFromInt(elapsed_ns)) / std.time.ns_per_s;
}

/// The length of a "Content-Length: N" head line, as [Cc]ontent%-[Ll]ength: *(%d+).
fn content_length(h: []const u8) ?usize {
    if (h.len < 15) return null;
    if (h[0] != 'C' and h[0] != 'c') return null;
    if (!std.mem.eql(u8, h[1..8], "ontent-")) return null;
    if (h[8] != 'L' and h[8] != 'l') return null;
    if (!std.mem.eql(u8, h[9..15], "ength:")) return null;
    var i: usize = 15;
    while (i < h.len and h[i] == ' ') i += 1;
    const start = i;
    while (i < h.len and std.ascii.isDigit(h[i])) i += 1;
    if (i == start) return null;
    return std.fmt.parseInt(usize, h[start..i], 10) catch null;
}

const Got = struct { result: []const u8, extra: []const u8 };

/// The tool result and the extra text of the last user message of a request body, by the count
/// of its assistant messages; null when the request carries no call result.
fn got_of(c: *Ctx, q: Value) Ctx.Error!?struct { k: i64, got: Got } {
    if (int_of(get(q, "want"))) |want| if (want == 0) return null;
    const b = (try lua_json.decode(c.arena, text_of(get(q, "body")) orelse "")) orelse return null;
    if (b != .object) return null;
    const messages = get(b, "messages");
    if (!is_table(messages)) return null;
    const list = items_of(messages);
    var k: i64 = 0;
    for (list) |m| {
        if (tag(Role, get(m, "role")) == .assistant) k += 1;
    }
    if (k == 0 or list.len == 0) return null;
    const last = list[list.len - 1];
    if (tag(Role, get(last, "role")) != .user) return null;
    const content = get(last, "content");
    if (!is_table(content)) return null;
    var t: std.ArrayList([]const u8) = .empty;
    var x: std.ArrayList([]const u8) = .empty;
    for (items_of(content)) |blk| {
        const kind = tag(BodyBlock, get(blk, "type")) orelse continue;
        switch (kind) {
            .tool_result => {
                const inner = get(blk, "content");
                if (text_of(inner)) |text| {
                    try t.append(c.arena, text);
                } else for (items_of(inner)) |part| {
                    if (tag(BodyBlock, get(part, "type")) != .text) continue;
                    if (text_of(get(part, "text"))) |text| try t.append(c.arena, text);
                }
            },
            .text => if (text_of(get(blk, "text"))) |text| try x.append(c.arena, text),
        }
    }
    return .{ .k = k, .got = .{
        .result = try joined(c.arena, t.items),
        .extra = try joined(c.arena, x.items),
    } };
}

/// One replay of one arm, in its own child process: writes OUT/ARM-REP/result.json.
fn replay(c: *Ctx, o: *const Run, arm: Arm, rep: []const u8, port: u16) Ctx.Error!void {
    const rep_number = std.fmt.parseInt(u32, rep, 10) catch
        return c.fatal(1, "--replay {s} {s}: not a count", .{ @tagName(arm.name), rep });
    const session_file = try load_session(c, o.messages);
    const name = @tagName(arm.name);
    const base = try c.arena.print("{s}/{s}-{s}", .{ o.probe, name, rep });
    const out = try c.arena.print("{s}/{s}-{s}", .{ o.out, name, rep });
    _ = try c.run(&.{ "/bin/rm", "-rf", base, out }, .{});
    const proj = try c.join(&.{ base, "repo" });
    const state = try c.join(&.{ base, "state" });
    const home = try c.join(&.{ base, "home" });
    _ = try c.run(&.{ "/bin/mkdir", "-p", home, try c.join(&.{ state, "run/host" }), out }, .{});
    _ = try c.run(&.{
        "/bin/chmod",
        "700",
        try c.join(&.{ state, "run" }),
        try c.join(&.{ state, "run/host" }),
    }, .{});
    _ = try c.run(&.{ "/bin/cp", "-cR", o.base_repo, proj }, .{});
    const settings = try object(
        c.arena,
        &.{ "model", "thinking", "tools_mode", "sandbox", "mode", "effort_escalate" },
        &.{
            string(parity.ANTHROPIC_MODEL), string("high"), string("codemode"),
            string("off"),                  string("full"), string("off"),
        },
    );
    try c.write(try c.join(&.{ state, "settings.json" }), try c.encode(settings));
    const odin_out = (try c.run(&.{ "/bin/sh", "-c", "command -v odin" }, .{})).stdout;
    const odin = std.mem.trimEnd(u8, odin_out, " \t\r\n\x0b\x0c");
    const slash = std.mem.findScalarLast(u8, odin, '/') orelse
        return c.fatal(1, "no odin on PATH", .{});
    const is_ref = arm.name == .ref;
    var envs: std.ArrayList([]const u8) = .empty;
    try envs.appendSlice(c.arena, &.{
        "/usr/bin/env",
        "-i",
        try c.arena.print("HOME={s}", .{home}),
        try c.arena.print("YMIR_STATE_DIR={s}", .{state}),
        try c.arena.print("PATH={s}:" ++ PATH_TAIL, .{odin[0..slash]}),
        "LANG=en_US.UTF-8",
        try c.arena.print("USER={s}", .{c.environ.get("USER") orelse "replay"}),
        "YMIR_TOOLS=codemode",
        try c.arena.print("YMIR_RUN_STATS={s}/stats.jsonl", .{out}),
    });
    if (c.environ.get("YMIR_FFF_LIB")) |lib| {
        try envs.append(c.arena, try c.arena.print("YMIR_FFF_LIB={s}", .{lib}));
    }
    if (is_ref) {
        const db = try object(c.arena, &.{"db"}, &.{string(try c.join(&.{ state, "ymir.db" }))});
        try envs.append(c.arena, try c.arena.print("YMIR_STATE_DB={s}", .{try c.encode(db)}));
    }
    const pdir = try c.join(&.{ base, "plugin", parity.PLUGIN_ID });
    try c.write(try c.join(&.{ pdir, "plugin.json" }), parity.PLUGIN_JSON);
    const url = try c.arena.print("http://127.0.0.1:{d}{s}", .{
        port,
        if (is_ref) "/v1/messages" else "/v1",
    });
    try c.write(try c.join(&.{ pdir, "plugin.lua" }), try parity.plugin_source(c, url));
    const actions = [_][2][]const u8{
        .{ "install", pdir },
        .{ "trust", parity.PLUGIN_ID },
        .{ "enable", parity.PLUGIN_ID },
    };
    for (actions) |action| {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(c.arena, envs.items);
        try argv.appendSlice(c.arena, &.{ arm.bin, "plugin", action[0], action[1] });
        if (is_ref) {
            try argv.appendSlice(c.arena, &.{ "--project", proj });
        } else {
            try argv.appendSlice(c.arena, &.{ "--root", proj, "--state", state });
        }
        _ = try c.run(argv.items, .{ .cwd = proj });
    }
    // The fake finds the main session by its first message; the encoded content escapes
    // newlines and quotes.
    const turn = session_file.turn orelse "";
    const first = turn[0 .. std.mem.findAny(u8, turn, "\n\"\\") orelse turn.len];
    const main_text = prefix(first, MAIN_BYTES);
    const p: Paths = .{
        .base = base,
        .out = out,
        .proj = proj,
        .state = state,
        .answers = try c.join(&.{ out, "answers.json" }),
        .fake_out = try c.join(&.{ out, "requests.jsonl" }),
    };
    var answer_list: std.json.Array = .init(c.arena);
    try answer_list.appendSlice(session_file.answers);
    const spec = try object(c.arena, &.{ "answers", "text", "main", "lazy" }, &.{
        .{ .array = answer_list }, string("TURN-DONE"), string(main_text), .{ .bool = true },
    });
    try c.write(p.answers, try c.encode(spec));
    const uptime = (try c.run(&.{"/usr/bin/uptime"}, .{})).stdout;
    const load = std.mem.trimEnd(u8, uptime, " \t\r\n\x0b\x0c");

    var s: State = .{};
    var ok = true;
    // The script wrote `ok and nil or tostring(why)`: "nil" after a replay that went well.
    var why: []const u8 = "nil";
    drive(c, o, arm, p, envs.items, port, session_file, &s) catch |err| switch (err) {
        error.Failed => {
            ok = false;
            why = c.why;
        },
        else => |e| {
            s.kill_all();
            return e;
        },
    };
    finish(c, p, &s) catch |err| {
        s.kill_all();
        return err;
    };
    try write_result(c, rep, name, load, session_file, p, &s, ok, why);
    if (rep_number > 1) _ = try c.run(&.{ "/bin/rm", "-f", p.fake_out }, .{});
    _ = try c.run(&.{ "/bin/rm", "-rf", base }, .{});
}

/// The end of a replay: the fake's last records, the children, the host's stderr and the logs
/// of the arm's state, kept before the clone is deleted.
fn finish(c: *Ctx, p: Paths, s: *State) Ctx.Error!void {
    // The last request ends before turn.completed; wait until the record file stays the same
    // for 1 s.
    var last: ?usize = null;
    var still: u32 = 0;
    for (0..parity.FAKE_READY_TRIES) |_| {
        const n = if (try c.read(p.fake_out)) |bytes| bytes.len else 0;
        if (last != null and last.? == n) {
            still += 1;
        } else {
            still = 0;
            last = n;
        }
        if (still >= parity.STILL_STEPS) break;
        try c.sleep_ms(parity.STEP_MS);
    }
    try c.write(try std.mem.concat(c.arena, u8, &.{ p.fake_out, ".stop" }), "");
    if (s.fake) |*f| _ = f.wait(c.io, parity.FAKE_STOP_MS);
    s.kill_all();
    const base_slash = try std.mem.concat(c.arena, u8, &.{ p.base, "/" });
    _ = try common.run(c.arena, c.io, &.{ "/usr/bin/pkill", "-f", base_slash }, .{});
    _ = try common.run(c.arena, c.io, &.{ "/usr/bin/pkill", "-f", p.fake_out }, .{});
    if (s.host != null) {
        if (try c.read(try c.join(&.{ p.base, "host.stderr" }))) |text| {
            try c.write(try c.join(&.{ p.out, "host.stderr" }), text);
        }
    }
    const logs = try common.run(c.arena, c.io, &.{
        "/usr/bin/find",
        p.base,
        "-name",
        "*.log",
        "-not",
        "-path",
        try c.join(&.{ p.proj, "*" }),
    }, .{});
    var it = std.mem.splitScalar(u8, logs.stdout, '\n');
    while (it.next()) |path| {
        if (path.len == 0) continue;
        const rel = try c.arena.dupe(u8, path[@min(path.len, p.base.len + 1)..]);
        std.mem.replaceScalar(u8, rel, '/', '_');
        const text = (try c.read(path)) orelse "";
        try c.write(try c.join(&.{ p.out, "logs", rel }), text);
    }
    const events = try parity.lines_text(c, s.link.events.items);
    try c.write(try c.join(&.{ p.out, "events.jsonl" }), events);
}

fn write_result(
    c: *Ctx,
    rep: []const u8,
    name: []const u8,
    load: []const u8,
    session_file: Session,
    p: Paths,
    s: *const State,
    ok: bool,
    why: []const u8,
) Ctx.Error!void {
    // Each main-session request with K assistant messages carries the result of call K.
    var reqs: std.ArrayList(Value) = .empty;
    var bodies: std.ArrayList(parity.Request) = .empty;
    var order: std.ArrayList([]const u8) = .empty;
    var void_replay = false;
    var lines = std.mem.splitScalar(u8, (try c.read(p.fake_out)) orelse "", '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const q = try lua_json.decode(c.arena, line) orelse
            return c.fatal(1, "{s}: not JSON: {s}", .{ p.fake_out, prefix(line, 200) });
        try reqs.append(c.arena, q);
        const body = text_of(get(q, "body")) orelse "";
        try bodies.append(c.arena, .{ .body = body });
        const answer = int_of(get(q, "answer"));
        const want = int_of(get(q, "want"));
        var entry = try lua_text(c.arena, get(q, "answer"));
        if (answer != want) {
            const want_text = try lua_text(c.arena, get(q, "want"));
            entry = try c.arena.print("{s}(want {s})", .{ entry, want_text });
            void_replay = true;
        }
        var length: ?usize = null;
        for (items_of(get(q, "head"))) |h| {
            if (length == null) length = content_length(text_of(h) orelse "");
        }
        if (length) |l| if (l != body.len) {
            void_replay = true;
            entry = try c.arena.print("{s}(body {d} of {d})", .{ entry, body.len, l });
        };
        try order.append(c.arena, entry);
    }
    var literals: std.ArrayList(parity.Literal) = .empty;
    if (s.session) |sv| {
        const id = try parity.id_text(c.arena, sv);
        try literals.append(c.arena, .{ .from = id, .to = "<SESSION>" });
    }
    try literals.append(c.arena, .{ .from = p.base, .to = "<ARM>" });
    for (try parity.notice_nonces(c.arena, bodies.items), 1..) |nonce, n| {
        try literals.append(c.arena, .{
            .from = try c.arena.print("#{s}", .{nonce}),
            .to = try c.arena.print("#<NONCE{d}>", .{n}),
        });
    }
    var got: std.AutoHashMapUnmanaged(i64, Got) = .empty;
    for (reqs.items) |q| {
        if (try got_of(c, q)) |g| try got.put(c.arena, g.k, g.got);
    }
    // call_stats row N is request N + 1 (0-based); its tool_ms is the tool of call N.
    var stats: std.AutoHashMapUnmanaged(i64, Value) = .empty;
    const stats_text = try c.read(try c.join(&.{ p.out, "stats.jsonl" }));
    var stat_lines = std.mem.splitScalar(u8, stats_text orelse "", '\n');
    while (stat_lines.next()) |line| {
        const row = try lua_json.decode(c.arena, line) orelse continue;
        if (row != .object) continue;
        if (tag(StatsType, get(row, "type")) != .call_stats) continue;
        const n = int_of(get(row, "n")) orelse continue;
        if (!stats.contains(n)) try stats.put(c.arena, n, row);
    }
    var calls: std.json.Array = .init(c.arena);
    for (0..session_file.answers.len) |i| {
        const k: i64 = @intCast(i + 1);
        const g = got.get(k);
        var types: std.ArrayList([]const u8) = .empty;
        const needle = try c.arena.print("\"toolu_{d}\"", .{k});
        for (s.link.events.items) |line| {
            if (std.mem.find(u8, line, needle) == null) continue;
            const m = (try lua_json.decode(c.arena, line)) orelse continue;
            if (text_of(get(get(m, "params"), "type"))) |t| try types.append(c.arena, t);
        }
        const st = stats.get(k);
        var exited: ?Value = null;
        if (s.runner_exit) |ex| if (g == null) {
            exited = string(try c.arena.print("runner exited (code {s}, signal {s})", .{
                try lua_text(c.arena, get(ex, "code")),
                try lua_text(c.arena, get(ex, "signal")),
            }));
        };
        var call: std.json.ObjectMap = .empty;
        if (exited) |e| try call.put(c.arena, "exited", e);
        try call.put(c.arena, "result", string(if (g) |v|
            try normalise_or_fatal(c, v.result, literals.items)
        else
            "(no result)"));
        try call.put(c.arena, "extra", string(if (g) |v|
            try normalise_or_fatal(c, v.extra, literals.items)
        else
            ""));
        try call.put(c.arena, "events", string(try std.mem.join(c.arena, ",", types.items)));
        for (STAT_KEYS) |key| {
            try call.put(c.arena, key, get(st, key) orelse integer(-1));
        }
        try calls.append(.{ .object = call });
    }
    var result: std.json.ObjectMap = .empty;
    try result.put(c.arena, "arm", string(name));
    try result.put(c.arena, "rep", string(rep));
    try result.put(c.arena, "load", string(load));
    try result.put(c.arena, "calls", .{ .array = calls });
    if (s.session) |sv| try result.put(c.arena, "session", sv);
    if (s.turn_error) |e| try result.put(c.arena, "turn_error", string(e));
    if (s.end_event) |e| try result.put(c.arena, "end_event", string(e));
    if (s.runner_exit) |e| try result.put(c.arena, "runner_exit", e);
    if (s.wall_s) |w| try result.put(c.arena, "wall_s", .{ .float = w });
    try result.put(c.arena, "ok", .{ .bool = ok });
    try result.put(c.arena, "why", string(why));
    try result.put(c.arena, "requests", integer(@intCast(reqs.items.len)));
    try result.put(c.arena, "order", string(try std.mem.join(c.arena, ",", order.items)));
    try result.put(c.arena, "void", .{ .bool = void_replay });
    try c.write(try c.join(&.{ p.out, "result.json" }), try c.encode(.{ .object = result }));
}

// ---- The parent: each replay in its own child process, one arm at a time.

/// The call row of a result: the fields that the report reads.
const Call = struct {
    result: []const u8,
    exited: ?[]const u8,
    events: []const u8,
    tool_ms: ?f64,
};

fn call_of(c: *Ctx, r: Value, name: []const u8, k: usize) Ctx.Error!Call {
    const calls = items_of(get(r, "calls"));
    if (k >= calls.len) return c.fatal(1, "{s}: no call {d}", .{ name, k + 1 });
    const v = calls[k];
    return .{
        .result = text_of(get(v, "result")) orelse "",
        .exited = text_of(get(v, "exited")),
        .events = text_of(get(v, "events")) orelse "",
        .tool_ms = number(get(v, "tool_ms")),
    };
}

/// A report cell: the first CELL bytes in backquotes, with CR, LF, | and ` escaped.
fn cell(arena: std.mem.Allocator, s: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(arena, '`');
    for (prefix(s, CELL)) |ch| switch (ch) {
        '\r' => try out.appendSlice(arena, "\\r"),
        '\n' => try out.appendSlice(arena, "\\n"),
        '|' => try out.appendSlice(arena, "\\|"),
        '`' => try out.append(arena, '\''),
        else => try out.append(arena, ch),
    };
    try out.append(arena, '`');
    return out.items;
}

const LineDiff = struct { line: usize, a: []const u8, b: []const u8 };

/// The first line (1-based) where two texts differ; a missing line reads "(none)".
fn first_line_diff(a: []const u8, b: []const u8) ?LineDiff {
    var la = std.mem.splitScalar(u8, a, '\n');
    var lb = std.mem.splitScalar(u8, b, '\n');
    var i: usize = 1;
    while (true) : (i += 1) {
        const x = la.next();
        const y = lb.next();
        if (x == null and y == null) return null;
        if (x != null and y != null and std.mem.eql(u8, x.?, y.?)) continue;
        return .{ .line = i, .a = x orelse "(none)", .b = y orelse "(none)" };
    }
}

/// The sum of the positive values of a time key over the calls of a replay.
fn sum(r: Value, key: []const u8) f64 {
    var s: f64 = 0;
    for (items_of(get(r, "calls"))) |call| {
        const v = number(get(call, key)) orelse continue;
        if (v > 0) s += v;
    }
    return s;
}

fn less_f64(_: void, a: f64, b: f64) bool {
    return a < b;
}

const MedMin = struct { med: f64, min: f64 };

fn med_min(list: []f64) MedMin {
    std.debug.assert(list.len > 0);
    std.mem.sort(f64, list, {}, less_f64);
    const n = list.len;
    const med = if (n % 2 == 1) list[n / 2] else (list[n / 2 - 1] + list[n / 2]) / 2;
    return .{ .med = med, .min = list[0] };
}

const Totals = struct {
    rec_ref: u32 = 0,
    rec_zig: u32 = 0,
    ref_zig: u32 = 0,
    ref_zig2: u32 = 0,
    calls: u32 = 0,
    exited: u32 = 0,
};

/// "same" (and a count in `total`), "differs", or why an arm has no text: its runner exited.
fn same(
    total: *u32,
    x: []const u8,
    y: []const u8,
    cx: ?Call,
    cy: ?Call,
) []const u8 {
    if (cx) |v| if (v.exited) |why| return why;
    if (cy) |v| if (v.exited) |why| return why;
    if (std.mem.eql(u8, x, y)) {
        total.* += 1;
        return "same";
    }
    return "differs";
}

fn parent(c: *Ctx, o: *const Run) Ctx.Error!u8 {
    const session_file = try load_session(c, o.messages);
    _ = try c.run(&.{ "/bin/mkdir", "-p", try c.join(&.{ o.out, "texts" }), o.probe }, .{});
    const self = try c.self_path();
    // results[rep - 1][arm]
    const results = try c.arena.alloc([3]Value, o.reps);
    var runner_exits: u32 = 0;
    for (0..o.reps) |ri| {
        const rep = try c.arena.print("{d}", .{ri + 1});
        for (o.arms, 0..) |a, ai| {
            try wait_free(c);
            var argv: std.ArrayList([]const u8) = .empty;
            try argv.append(c.arena, self);
            try argv.appendSlice(c.arena, o.pos);
            try argv.appendSlice(c.arena, &.{
                "--probe", o.probe, "--turn-s", o.turn_s_text, "--replay", @tagName(a.name), rep,
            });
            const child = try common.run(c.arena, c.io, argv.items, .{});
            const path = try c.arena.print("{s}/{s}-{s}/result.json", .{
                o.out, @tagName(a.name), rep,
            });
            const text = try c.read(path) orelse return c.fatal(1, "{s} rep {s}: no result: {s}", .{
                @tagName(a.name), rep, child.stderr,
            });
            const r = try lua_json.decode(c.arena, text) orelse
                return c.fatal(1, "{s} is not JSON", .{path});
            results[ri][ai] = r;
            if (get(r, "runner_exit")) |ex| {
                runner_exits += 1;
                try c.print("{s} rep {s}: runner exited (code {s}, signal {s}) at {s}\n", .{
                    @tagName(a.name),
                    rep,
                    try lua_text(c.arena, get(ex, "code")),
                    try lua_text(c.arena, get(ex, "signal")),
                    try lua_text(c.arena, get(ex, "at")),
                });
            }
            try c.print("{s} rep {s}: {s} requests {d} wall {d:.1} s void {s} {s}\n", .{
                @tagName(a.name),
                rep,
                try lua_text(c.arena, get(r, "end_event")),
                int_of(get(r, "requests")) orelse 0,
                number(get(r, "wall_s")) orelse -1,
                try lua_text(c.arena, get(r, "void")),
                if (parity.truthy(get(r, "ok"))) "" else try lua_text(c.arena, get(r, "why")),
            });
        }
    }
    const report = try write_report(c, o, session_file, results);
    try c.write(try c.join(&.{ o.out, "report.md" }), try parity.lines_text(c, report.lines));
    try c.print("{s}\n", .{report.total_line});
    try c.print("report: {s}/report.md\n", .{o.out});
    return if (runner_exits > 0) 3 else 0;
}

const Report = struct { lines: []const []const u8, total_line: []const u8 };

fn write_report(
    c: *Ctx,
    o: *const Run,
    session_file: Session,
    results: []const [3]Value,
) Ctx.Error!Report {
    const n_calls = session_file.answers.len;
    const three = o.arms.len == 3;
    const recorded = try c.arena.alloc([]const u8, n_calls);
    for (recorded, 0..) |*rec, i| {
        rec.* = if (session_file.recorded[i]) |t|
            try normalise_or_fatal(c, t, &.{})
        else
            "(no result)";
        try c.write(try c.arena.print("{s}/texts/rec-{d}.txt", .{ o.out, i + 1 }), rec.*);
    }
    var names: std.ArrayList([]const u8) = .empty;
    for (o.arms) |a| try names.append(c.arena, @tagName(a.name));
    var report: std.ArrayList([]const u8) = .empty;
    try report.appendSlice(c.arena, &.{
        "# Replay trace",
        "",
        try c.arena.print("session: {s}", .{o.messages}),
        try c.arena.print("requests answered: {d}, user messages in the file: {d}", .{
            n_calls, session_file.users,
        }),
        "",
    });
    const slash_names = try std.mem.join(c.arena, "/", names.items);
    try report.append(c.arena, try c.arena.print(
        "n | script | bytes rec/{s} | rec=ref | rec=zig | ref=zig{s} | first differing line " ++
            "ref / zig | tool ms {s} | events ref=zig",
        .{ slash_names, if (three) " | ref=zig2" else "", slash_names },
    ));
    try report.append(c.arena, if (three)
        "---|---|---|---|---|---|---|---|---|---"
    else
        "---|---|---|---|---|---|---|---|---");
    var totals: Totals = .{};
    for (0..n_calls) |k| {
        var calls: [3]?Call = .{ null, null, null };
        for (o.arms, 0..) |a, ai| {
            const call = try call_of(c, results[0][ai], @tagName(a.name), k);
            calls[ai] = call;
            const path = try c.arena.print("{s}/texts/{s}-{d}.txt", .{
                o.out, @tagName(a.name), k + 1,
            });
            try c.write(path, call.result);
        }
        const ref = calls[0].?;
        const zig = calls[1].?;
        const none = "(no result)";
        if (std.mem.eql(u8, recorded[k], none) and std.mem.eql(u8, ref.result, none) and
            std.mem.eql(u8, zig.result, none)) continue;
        totals.calls += 1;
        var exited = false;
        for (calls[0..o.arms.len]) |call| {
            if (call.?.exited != null) exited = true;
        }
        if (exited) totals.exited += 1;
        var bytes: std.ArrayList([]const u8) = .empty;
        var ms: std.ArrayList([]const u8) = .empty;
        try bytes.append(c.arena, try c.arena.print("{d}", .{recorded[k].len}));
        for (calls[0..o.arms.len]) |call| {
            try bytes.append(c.arena, try c.arena.print("{d}", .{call.?.result.len}));
            try ms.append(c.arena, try c.arena.print("{d:.0}", .{call.?.tool_ms orelse 0}));
        }
        var diff: []const u8 = "";
        if (first_line_diff(ref.result, zig.result)) |d| {
            diff = try c.arena.print("line {d}: {s} / {s}", .{
                d.line, try cell(c.arena, d.a), try cell(c.arena, d.b),
            });
        }
        var row: std.ArrayList([]const u8) = .empty;
        try row.appendSlice(c.arena, &.{
            try c.arena.print("{d}", .{k + 1}),
            try cell(c.arena, prefix(session_file.scripts[k], SCRIPT_CELL)),
            try std.mem.join(c.arena, "/", bytes.items),
            same(&totals.rec_ref, recorded[k], ref.result, null, ref),
            same(&totals.rec_zig, recorded[k], zig.result, null, zig),
            same(&totals.ref_zig, ref.result, zig.result, ref, zig),
        });
        if (three) {
            const zig2 = calls[2].?;
            try row.append(c.arena, same(&totals.ref_zig2, ref.result, zig2.result, ref, zig2));
        }
        try row.append(c.arena, diff);
        try row.append(c.arena, try std.mem.join(c.arena, "/", ms.items));
        try row.append(c.arena, if (std.mem.eql(u8, ref.events, zig.events))
            "same"
        else
            try c.arena.print("differs: {s} / {s}", .{
                try cell(c.arena, ref.events), try cell(c.arena, zig.events),
            }));
        try report.append(c.arena, try std.mem.join(c.arena, " | ", row.items));
    }
    const total_line = try c.arena.print(
        "calls {d}: rec=ref same {d}, rec=zig same {d}, ref=zig same {d}{s}{s}",
        .{
            totals.calls,
            totals.rec_ref,
            totals.rec_zig,
            totals.ref_zig,
            if (three) try c.arena.print(", ref=zig2 same {d}", .{totals.ref_zig2}) else "",
            if (totals.exited > 0)
                try c.arena.print(", runner exited in {d}", .{totals.exited})
            else
                "",
        },
    );
    try report.appendSlice(c.arena, &.{
        "",
        total_line,
        "",
        "## Reps against rep 1 (not deterministic when a call changes)",
    });
    for (o.arms, 0..) |a, ai| {
        for (1..o.reps) |ri| {
            var changed: std.ArrayList([]const u8) = .empty;
            for (0..n_calls) |k| {
                const now = try call_of(c, results[ri][ai], @tagName(a.name), k);
                const first = try call_of(c, results[0][ai], @tagName(a.name), k);
                if (now.exited orelse first.exited) |why| {
                    try changed.append(c.arena, try c.arena.print("{d} ({s})", .{ k + 1, why }));
                } else if (!std.mem.eql(u8, now.result, first.result)) {
                    try changed.append(c.arena, try c.arena.print("{d}", .{k + 1}));
                }
            }
            try report.append(c.arena, try c.arena.print("- {s} rep {d}: {s}", .{
                @tagName(a.name),
                ri + 1,
                if (changed.items.len == 0)
                    "same"
                else
                    try c.arena.print("calls {s} differ", .{
                        try std.mem.join(c.arena, ",", changed.items),
                    }),
            }));
        }
    }
    try report.appendSlice(c.arena, &.{
        "",
        try c.arena.print(
            "## Times ({d} replays per arm, one arm at a time; under the load below)",
            .{o.reps},
        ),
        "",
        try c.arena.print("measure | {s} median/min | ratios to ref", .{
            try std.mem.join(c.arena, " median/min | ", names.items),
        }),
        if (three) "---|---|---|---|---" else "---|---|---|---",
    });
    const measures = [_][]const u8{
        "wall s", "sum tool_ms", "sum after_ms", "sum post_ms", "sum ymir_ms",
    };
    for (measures, 0..) |label, mi| {
        var cells: std.ArrayList([]const u8) = .empty;
        var meds: [3]f64 = .{ 0, 0, 0 };
        for (o.arms, 0..) |_, ai| {
            const list = try c.arena.alloc(f64, o.reps);
            for (list, 0..) |*v, ri| {
                const r = results[ri][ai];
                v.* = if (mi == 0)
                    number(get(r, "wall_s")) orelse -1
                else
                    sum(r, STAT_KEYS[mi - 1]);
            }
            const m = med_min(list);
            meds[ai] = m.med;
            try cells.append(c.arena, try c.arena.print("{d:.1} / {d:.1}", .{ m.med, m.min }));
        }
        var ratios: std.ArrayList([]const u8) = .empty;
        for (1..o.arms.len) |n| {
            const ratio = if (meds[0] > 0) meds[n] / meds[0] else 0;
            try ratios.append(c.arena, try c.arena.print("{s} {d:.2}", .{ names.items[n], ratio }));
        }
        try report.append(c.arena, try c.arena.print("{s} | {s} | {s}", .{
            label,
            try std.mem.join(c.arena, " | ", cells.items),
            try std.mem.join(c.arena, ", ", ratios.items),
        }));
    }
    try report.appendSlice(c.arena, &.{
        "",
        "replay | end | requests | answer order | void | wall s | load",
        "---|---|---|---|---|---|---",
    });
    for (0..o.reps) |ri| {
        for (o.arms, 0..) |a, ai| {
            const r = results[ri][ai];
            const format = "{s}-{d} | {s} | {d} | {s} | {s} | {d:.1} | {s}";
            try report.append(c.arena, try c.arena.print(format, .{
                @tagName(a.name),
                ri + 1,
                try lua_text(c.arena, get(r, "end_event")),
                int_of(get(r, "requests")) orelse 0,
                text_of(get(r, "order")) orelse "",
                try lua_text(c.arena, get(r, "void")),
                number(get(r, "wall_s")) orelse -1,
                text_of(get(r, "load")) orelse "",
            }));
        }
    }
    return .{ .lines = report.items, .total_line = total_line };
}

// ---- The program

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

    if (args.len >= 2 and std.mem.eql(u8, args[1], anthropic_fake.FLAG)) {
        return anthropic_fake.main_fake(arena, io, args[2..], output) catch |err| switch (err) {
            error.Failed => 1,
            error.OutOfMemory, error.WriteFailed => |e| e,
        };
    }
    var c: Ctx = .{ .arena = arena, .io = io, .environ = init.environ_map, .output = output };
    return run_main(&c, args) catch |err| switch (err) {
        error.Failed, error.Fatal => {
            try output.print_err("replay_trace: {s}\n", .{c.why});
            return c.exit;
        },
        error.OutOfMemory, error.WriteFailed => |e| e,
    };
}

fn run_main(c: *Ctx, args: []const []const u8) Ctx.Error!u8 {
    var pos: std.ArrayList([]const u8) = .empty;
    var reps_text: []const u8 = "3";
    var turn_s_text: []const u8 = "1800";
    var probe: ?[]const u8 = null;
    var replay_arm: ?[]const u8 = null;
    var replay_rep: []const u8 = "";
    var i: usize = 1;
    while (i < args.len) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--replay")) {
            if (i + 1 < args.len) replay_arm = args[i + 1];
            if (i + 2 < args.len) replay_rep = args[i + 2];
            i += 3;
        } else if (std.mem.startsWith(u8, a, "--")) {
            const value = if (i + 1 < args.len) args[i + 1] else null;
            // Another option is kept by the script and never read.
            if (std.meta.stringToEnum(Opt, a[2..])) |opt| if (value) |v| switch (opt) {
                .reps => reps_text = v,
                .@"turn-s" => turn_s_text = v,
                .probe => probe = v,
            };
            i += 2;
        } else {
            try pos.append(c.arena, a);
            i += 1;
        }
    }
    if (pos.items.len < 6) return c.fatal(2, USAGE, .{});
    var arms: std.ArrayList(Arm) = .empty;
    try arms.appendSlice(c.arena, &.{
        .{ .name = .ref, .bin = pos.items[0] },
        .{ .name = .zig, .bin = pos.items[1] },
    });
    if (pos.items.len > 6) try arms.append(c.arena, .{ .name = .zig2, .bin = pos.items[6] });
    const reps = std.fmt.parseInt(u32, reps_text, 10) catch
        return c.fatal(1, "--reps {s}: not a count", .{reps_text});
    if (reps == 0) return c.fatal(1, "--reps {s}: not a count", .{reps_text});
    const turn_s = std.fmt.parseFloat(f64, turn_s_text) catch
        return c.fatal(1, "--turn-s {s}: not a number", .{turn_s_text});
    const o: Run = .{
        .pos = pos.items,
        .arms = arms.items,
        .messages = pos.items[3],
        .base_repo = pos.items[4],
        .out = pos.items[5],
        .probe = probe orelse try c.arena.print("{s}/.cache/ymir-gate/probe-replay", .{
            c.environ.get("HOME") orelse "",
        }),
        .reps = reps,
        .turn_s_text = turn_s_text,
        .turn_ms = @intFromFloat(turn_s * 1000),
    };
    if (replay_arm) |name| {
        const wanted = std.meta.stringToEnum(ArmName, name);
        for (o.arms, 1..) |a, n| {
            if (wanted != a.name) continue;
            const now_s = Io.Timestamp.now(c.io, .real).toSeconds();
            const slot: i64 = @mod(now_s, PORT_SPREAD) * PORT_STRIDE + @as(i64, @intCast(n));
            try replay(c, &o, a, replay_rep, @intCast(PORT_BASE + slot));
            return 0;
        }
        return c.fatal(2, "no arm {s}", .{name});
    }
    return parent(c, &o);
}

// ---- Tests: the masks of the replay route in the head comment, row by row.

test "replay trace masks clock times durations pids and scout ids" {
    // no reference test: build tool moved from tools/replay_trace.lua (base 95ab4285), which had
    // no self-test; the rows are the examples of its head comment (lines 28-38).
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const rows = [_][2][]const u8{
        .{ "at 10:22:33", "at <TIME>" },
        .{ "2026-11-30T10:22:33.000Z", "<DATE>T<TIME>" },
        .{ "src/a.zig:12:34", "src/a.zig:12:34" },
        .{ "a.c(583:12)", "a.c(583:12)" },
        .{ "odin: 2 folders in 0.2 s", "odin: 2 folders in <DUR>" },
        .{ "took 21 ms", "took <DUR>" },
        .{ "[exit 0 · 21 ms]", "[exit 0 · <ELAPSED>]" },
        .{ "pid 4711", "pid <PID>" },
        .{ "Evidence s1-lo (src/runner)", "Evidence s<EV> (src/runner)" },
        .{
            "scout:08511a11-5da4-42c0-8842-bf14029b1d64:2",
            "scout:<UUID>:2",
        },
    };
    for (rows) |row| try std.testing.expectEqualStrings(row[1], try normalise(arena, row[0], &.{}));
    const literals = [_]parity.Literal{.{ .from = "/probe/ref-1", .to = "<ARM>" }};
    try std.testing.expectEqualStrings(
        "<ARM>/repo/a.txt",
        try normalise(arena, "/probe/ref-1/repo/a.txt", &literals),
    );
}

test "replay trace sorts each run of navigation hints in place" {
    // no reference test: build tool moved from tools/replay_trace.lua (base 95ab4285), which had
    // no self-test; the rows follow sort_nav_runs and is_nav_line (lines 169-194).
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expect(is_nav_line("[in run_case 1556-1633]"));
    try std.testing.expect(is_nav_line("[in \"a test\" 1-2]"));
    try std.testing.expect(!is_nav_line("[in run_case 1556]"));
    try std.testing.expect(!is_nav_line("[in 1-2]"));
    try std.testing.expect(!is_nav_line(" [in a 1-2]"));
    try std.testing.expectEqualStrings(
        "x\n[in a 1-2]\n[in b 3-4]\ny\n[in c 5-6]\n[in d 7-8]",
        try sort_nav_runs(arena, "x\n[in b 3-4]\n[in a 1-2]\ny\n[in d 7-8]\n[in c 5-6]"),
    );
    try std.testing.expectEqualStrings("no hints", try sort_nav_runs(arena, "no hints"));
}

test "replay trace reads a session file as the script did" {
    // no reference test: build tool moved from tools/replay_trace.lua (base 95ab4285), which had
    // no self-test; the rows follow load_session (lines 103-147).
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const content = try lua_json.decode(arena, "[{\"type\":\"thinking\",\"thinking\":\"t\"," ++
        "\"thinkingSignature\":\"s\"},{\"type\":\"text\",\"text\":\"a\"}," ++
        "{\"type\":\"toolCall\",\"name\":\"codemode\",\"arguments\":{\"code\":\"text(1)\"}}," ++
        "{\"type\":\"toolCall\",\"name\":\"codemode\",\"arguments\":{}}]");
    var c: Ctx = .{
        .arena = arena,
        .io = std.testing.io,
        .environ = undefined,
        .output = undefined,
    };
    const a = try answer_of(&c, content);
    try std.testing.expectEqualStrings(
        "{\"args\":{\"code\":\"text(1)\"},\"extra_calls\":1,\"signature\":\"s\"," ++
            "\"text\":\"a\",\"thinking\":\"t\",\"tool\":\"codemode\"}",
        try c.encode(a),
    );
    try std.testing.expectEqualStrings("a\nb", try text_blocks(arena, try lua_json.decode(
        arena,
        "[{\"type\":\"text\",\"text\":\"a\"},{\"type\":\"image\"}," ++
            "{\"type\":\"text\",\"text\":\"b\"}]",
    )));
    try std.testing.expectEqual(@as(?usize, 12), content_length("Content-Length: 12"));
    try std.testing.expectEqual(@as(?usize, 7), content_length("content-length:7"));
    try std.testing.expectEqual(@as(?usize, null), content_length("Content-Type: x"));
}
