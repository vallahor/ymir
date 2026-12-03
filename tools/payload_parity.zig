//! Provider payload parity: the requests that the reference server and this server send to the
//! model provider for the same scripted session, compared part by part.
//!
//!   zig build payload_parity -- REF_BIN ZIG_BIN FAKE_PROVIDER [OUT] [CASE...]
//!
//! Each case is a JSON file in tools/payload_cases/ (approved.json is the list of approved
//! differences):
//!   name, about     the case name and what it covers
//!   tools           the tools mode, set on both servers with YMIR_TOOLS (approved.json: the
//!                   defaults differ)
//!   settings        extra keys of STATE/settings.json (model fake/m, sandbox off and mode full
//!                   are always set)
//!   project_settings  <project>/.ymir/local/settings.json (the reference reads policy only there)
//!   capture         "fake" (default): FAKE_PROVIDER answers and logs each body; "head": a
//!                   one-shot `nc -l` listener answers one text reply and records the whole
//!                   request (request line, headers, body)
//!   files           extra fixture files: {path = text}
//!   rules           FAKE_PROVIDER rules: {role, mark, tool, args}; args is a JSON value (a tool
//!                   call) or text
//!   answer          the text of every request no rule matches
//!   wire            "chat" (default): FAKE_PROVIDER on the OpenAI chat wire, model fake/m |
//!                   "anthropic": the Anthropic Messages wire, model anthropic/claude-opus-5-5
//!                   through a Lua provider plugin on both servers (the built-in host is fixed
//!                   on both), answered and recorded by the Anthropic fake of
//!                   tools/payload_anthropic_fake.zig (every request with its request line and
//!                   headers)
//!   answers         wire anthropic: the answer of each request in order ({thinking?,
//!                   signature?, text?, tool?, args?}); the requests after the last one get
//!                   `answer` as text
//!   steps           {turn=TEXT, ms?, images?}: a turn and its turn.completed (images:
//!                   {mime_type, base64}) | {start=TEXT}: turn/start without a wait (a steer
//!                   while a turn runs) | {sleep=MS} | {method=NAME, params?} ("$S" in params
//!                   is the session)
//! Both servers run as a host on a Unix socket with a private HOME and state, on the same
//! fixture project. The requests are compared after the normalisation below and nothing else:
//! the arm folder (project, state, home), the session id, run ids, tool call ids, dates, clock
//! times, elapsed and active durations, port numbers, the request id headers and the arm's own
//! notice nonces (see notice_nonces).
//! OUT (default $TMPDIR/payload-parity) keeps each arm's requests, events and driver log, and
//! report.md with every differing part. Prints one line per case and its first difference. Exit
//! 0 when every request is the same or differs only by an approved difference, 1 otherwise, 2 on
//! a usage error. Each case runs in a child process of this program (`--case NAME`), and the
//! Anthropic fake in another (`--anthropic-fake PORT ANSWERS OUT`).
const std = @import("std");
const Io = std.Io;
const common = @import("gate/common.zig");
const host_link = @import("host_link.zig");
const lua_json = @import("lua_json.zig");
const regex = @import("regex");
const anthropic_fake = @import("payload_anthropic_fake.zig");
const Value = std.json.Value;
const get = host_link.get;
const text_of = host_link.text;
const int_of = host_link.int;

const USAGE = "usage: zig build payload_parity -- REF_BIN ZIG_BIN FAKE_PROVIDER [OUT] [CASE...]";
const CASES = "tools/payload_cases";
const TURN_MS = 60000;
const PATH_ENV = "PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin";
const SNIP = 80;
/// The bytes of a reply, a completed turn and a method result that a driver log line keeps.
const NOTE_REPLY_BYTES = 1500;
const NOTE_TURN_BYTES = 600;
pub const HOST_LINES_MAX = 50;
pub const HOST_LINE_MS = 15000;
const RPC_MS = 60000;
const MESSAGES_MAX = 100_000;
const FAKE_PROVIDER_MS = 10000;
pub const FAKE_READY_TRIES = 100;
pub const STEP_MS = 100;
/// The record file of the Anthropic fake is complete once it stays the same for this many steps.
pub const STILL_STEPS = 10;
const HEAD_CAPTURE_WAIT_MS = 300;
const HEAD_LINE_MS = 3000;
const LINES_MAX = 100_000;
pub const FAKE_STOP_MS = 5000;
pub const STDERR_SHOWN = 64 << 10;
const PORT_BASE = 41000;
const PORT_SPREAD = 2000;
pub const ANTHROPIC_MODEL = "anthropic/claude-opus-5-5";
pub const PLUGIN_ID = "local-anthropic";
const GIT_ENV = [_][2][]const u8{
    .{ "GIT_AUTHOR_NAME", "payload" },
    .{ "GIT_AUTHOR_EMAIL", "payload@example.com" },
    .{ "GIT_AUTHOR_DATE", "2026-01-01T00:00:00Z" },
    .{ "GIT_COMMITTER_NAME", "payload" },
    .{ "GIT_COMMITTER_EMAIL", "payload@example.com" },
    .{ "GIT_COMMITTER_DATE", "2026-01-01T00:00:00Z" },
};
/// The fixture project: the same files and the same commit on both arms.
const FIXTURE = [_][2][]const u8{
    .{ ".gitignore", ".ymir/\n" },
    .{ "AGENTS.md", "# Fixture rules\n\n- Keep the notes short.\n" },
    .{ "README.md", "# Fixture\n\nA small project for the payload parity check.\n" },
    .{ "src/notes.txt", "alpha\nbravo\ncharlie\n" },
    .{ "src/app.py", "def add(a, b):\n    return a + b\n" },
    .{ "src/util.js", "export function twice(x) {\n  return 2 * x;\n}\n" },
};
/// The plugin manifest, as json.encode writes it (keys in byte order).
pub const PLUGIN_JSON = "{\"contract\":1,\"entry\":\"plugin.lua\",\"experimental\":true," ++
    "\"id\":\"local-anthropic\",\"roles\":\"both\",\"runtime\":\"lua\",\"version\":\"0.1.0\"}";
/// The keys whose array elements are parts of their own.
const SPLIT = [_][]const u8{ "messages", "tools", "system", "input" };

const Wire = enum { chat, anthropic };
const Capture = enum { fake, head };
const ArmName = enum { ref, zig };
const Status = enum {
    same,
    approved,
    differs,

    fn text(s: Status) []const u8 {
        return switch (s) {
            .same => "same",
            .approved => "approved",
            .differs => "DIFFERS",
        };
    }
};
const EventMethod = enum { event };
const EventType = enum { @"turn.completed" };

/// One program run: the arena, the environment and the text of the failure that ends it.
pub const Ctx = struct {
    arena: std.mem.Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
    output: common.Output,
    /// The text of the failed step (Failed) or of the end of the program (Fatal).
    why: []const u8 = "",
    exit: u8 = 1,

    /// Failed ends the current arm, as an error inside the script's pcall did; Fatal ends the
    /// program with `exit`, as the script's fail() and run() did.
    pub const Error = error{ OutOfMemory, Failed, Fatal } || Io.Writer.Error;

    pub fn fail(c: *Ctx, comptime format: []const u8, args: anytype) Error {
        c.why = try c.arena.print(format, args);
        return error.Failed;
    }

    pub fn fatal(c: *Ctx, code: u8, comptime format: []const u8, args: anytype) Error {
        c.why = try c.arena.print(format, args);
        c.exit = code;
        return error.Fatal;
    }

    /// A child run that must exit with 0; else the program ends.
    pub fn run(
        c: *Ctx,
        argv: []const []const u8,
        options: common.RunOptions,
    ) Error!common.RunResult {
        const r = try common.run(c.arena, c.io, argv, options);
        if (!r.ok()) {
            const line = try std.mem.join(c.arena, " ", argv);
            return c.fatal(1, "{s}: {s} {s}", .{ line, r.failure orelse "nil", r.stderr });
        }
        return r;
    }

    /// The file at path with data, in a folder made first.
    pub fn write(c: *Ctx, path: []const u8, data: []const u8) Error!void {
        const dir = common.dir_name(path);
        Io.Dir.cwd().createDirPath(c.io, dir) catch |err|
            return c.fatal(1, "/bin/mkdir -p {s}: {t}", .{ dir, err });
        Io.Dir.cwd().writeFile(c.io, .{ .sub_path = path, .data = data }) catch |err|
            return c.fail("{s}: {t}", .{ path, err });
    }

    pub fn remove_tree(c: *Ctx, path: []const u8) Error!void {
        Io.Dir.cwd().deleteTree(c.io, path) catch |err|
            return c.fatal(1, "{s}: {t}", .{ path, err });
    }

    pub fn read(c: *Ctx, path: []const u8) Error!?[]u8 {
        return common.read_or_null(c.arena, c.io, Io.Dir.cwd(), path);
    }

    pub fn exists(c: *const Ctx, path: []const u8) bool {
        return common.exists(c.io, Io.Dir.cwd(), path);
    }

    pub fn sleep_ms(c: *Ctx, ms: u32) Error!void {
        c.io.sleep(.fromMilliseconds(ms), .awake) catch |err| switch (err) {
            error.Canceled => return c.fatal(1, "canceled", .{}),
        };
    }

    pub fn join(c: *Ctx, parts: []const []const u8) Error![]u8 {
        return common.join(c.arena, parts);
    }

    pub fn encode(c: *Ctx, value: Value) Error![]const u8 {
        return lua_json.encode(c.arena, value) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.TooDeep => c.fail("a JSON value is nested too deep", .{}),
        };
    }

    pub fn self_path(c: *Ctx) Error![]const u8 {
        return std.process.executablePathAlloc(c.io, c.arena) catch |err|
            c.fatal(1, "own path: {t}", .{err});
    }

    pub fn print(c: *Ctx, comptime format: []const u8, args: anytype) Error!void {
        try c.output.print(format, args);
    }
};

/// Milliseconds of the monotonic clock.
fn now_ms(io: Io) i64 {
    return Io.Timestamp.now(io, .awake).toMilliseconds();
}

/// A JSON object of keys and values; a null value leaves its key out, as nil in a Lua table.
pub fn object(
    arena: std.mem.Allocator,
    keys: []const []const u8,
    values: []const ?Value,
) error{OutOfMemory}!Value {
    std.debug.assert(keys.len == values.len);
    var map: std.json.ObjectMap = .empty;
    for (keys, values) |k, v| if (v) |value| try map.put(arena, k, value);
    return .{ .object = map };
}

pub fn string(s: []const u8) Value {
    return .{ .string = s };
}

pub fn integer(i: i64) Value {
    return .{ .integer = i };
}

/// Lua truth of a decoded value: everything but nil and false.
pub fn truthy(value: ?Value) bool {
    const v = value orelse return false;
    return !(v == .bool and !v.bool);
}

/// The items of an array value; an object (an empty Lua table) or nil has none.
pub fn items_of(value: ?Value) []const Value {
    const v = value orelse return &.{};
    return if (v == .array) v.array.items else &.{};
}

/// The first `bytes_max` bytes of a text, as s:sub(1, N).
pub fn prefix(s: []const u8, bytes_max: usize) []const u8 {
    return s[0..@min(s.len, bytes_max)];
}

/// True when two ids (a session id) are both present and the same string or number.
pub fn same_id(a: ?Value, b: ?Value) bool {
    const x = a orelse return false;
    const y = b orelse return false;
    return switch (x) {
        .string => |s| y == .string and std.mem.eql(u8, s, y.string),
        .integer => |i| int_of(y) == i,
        else => false,
    };
}

/// tostring of an id or a number.
pub fn id_text(arena: std.mem.Allocator, value: Value) error{OutOfMemory}![]const u8 {
    return switch (value) {
        .string => |s| s,
        .integer => |i| arena.print("{d}", .{i}),
        else => lua_json.encode(arena, value) catch |err| switch (err) {
            error.OutOfMemory => |e| e,
            error.TooDeep => "table",
        },
    };
}

/// One case file, decoded where it enters.
const Case = struct {
    name: []const u8,
    tools: []const u8,
    settings: ?Value,
    project_settings: ?Value,
    capture: Capture,
    files: ?Value,
    rules: []const Value,
    answer: []const u8,
    wire: Wire,
    answers: ?Value,
    steps: []const Value,

    fn decode(c: *Ctx, file: []const u8, value: Value) Ctx.Error!Case {
        const name = text_of(get(value, "name")) orelse return c.fatal(1, "{s}: no name", .{file});
        const tools = text_of(get(value, "tools")) orelse
            return c.fatal(1, "{s}: no tools", .{file});
        const capture: Capture = if (text_of(get(value, "capture"))) |t|
            std.meta.stringToEnum(Capture, t) orelse
                return c.fatal(1, "{s}: unknown capture {s}", .{ file, t })
        else
            .fake;
        const wire: Wire = if (text_of(get(value, "wire"))) |t|
            std.meta.stringToEnum(Wire, t) orelse
                return c.fatal(1, "{s}: unknown wire {s}", .{ file, t })
        else
            .chat;
        return .{
            .name = name,
            .tools = tools,
            .settings = get(value, "settings"),
            .project_settings = get(value, "project_settings"),
            .capture = capture,
            .files = get(value, "files"),
            .rules = items_of(get(value, "rules")),
            .answer = text_of(get(value, "answer")) orelse "TURN-DONE",
            .wire = wire,
            .answers = get(value, "answers"),
            .steps = items_of(get(value, "steps")),
        };
    }
};

/// A step of a case, in the order the script tested its keys.
const Step = union(enum) {
    turn: struct { text: []const u8, ms: i64, images: ?Value },
    start: []const u8,
    sleep: i64,
    method: struct { name: []const u8, params: ?Value },
    none,

    fn of(value: Value) Step {
        if (text_of(get(value, "turn"))) |t| return .{ .turn = .{
            .text = t,
            .ms = int_of(get(value, "ms")) orelse TURN_MS,
            .images = get(value, "images"),
        } };
        if (text_of(get(value, "start"))) |t| return .{ .start = t };
        if (int_of(get(value, "sleep"))) |ms| return .{ .sleep = ms };
        if (text_of(get(value, "method"))) |m| return .{ .method = .{
            .name = m,
            .params = get(value, "params"),
        } };
        return .none;
    }
};

/// One recorded request: its head (request line and headers) when the capture keeps it.
pub const Request = struct {
    head: ?[]const []const u8 = null,
    body: []const u8,
    /// The body's length before the normalisation.
    raw_len: usize = 0,
    answer: ?i64 = null,
    want: ?i64 = null,
};

/// An approved difference of approved.json.
const Approved = struct { id: []const u8, pattern: ?[]const u8, content_length: bool };

fn approved_list(c: *Ctx, value: Value) Ctx.Error![]const Approved {
    var list: std.ArrayList(Approved) = .empty;
    for (items_of(value)) |a| {
        const id = get(a, "id") orelse continue;
        try list.append(c.arena, .{
            .id = try id_text(c.arena, id),
            .pattern = text_of(get(a, "pattern")),
            .content_length = truthy(get(a, "content_length")),
        });
    }
    return list.items;
}
// ---- JSON text scanning that keeps the bytes and the key order of a body. Indices are 0-based
// and may run one past either end, as the script's 1-based indices did.

fn byte_at(s: []const u8, i: isize) ?u8 {
    if (i < 0 or i >= s.len) return null;
    return s[@intCast(i)];
}

/// The first byte at or after i that is not a space, tab, CR or LF; s.len when none.
fn skip_ws(s: []const u8, i: isize) isize {
    var j: usize = @intCast(@max(i, 0));
    while (j < s.len) : (j += 1) {
        switch (s[j]) {
            ' ', '\t', '\r', '\n' => {},
            else => return @intCast(j),
        }
    }
    return @intCast(s.len);
}

/// The first byte at or after i in `set`, or null.
fn find_any(s: []const u8, i: isize, set: []const u8) ?isize {
    const from: usize = @intCast(@max(i, 0));
    if (from >= s.len) return null;
    const k = std.mem.findAnyPos(u8, s, from, set) orelse return null;
    return @intCast(k);
}

/// The index of the last byte of the value at s[i]: a string's closing quote, an object's or
/// array's closing bracket, or the byte before the next `,`, `]` or `}`.
fn value_end(s: []const u8, i: isize) isize {
    const last: isize = @as(isize, @intCast(s.len)) - 1;
    const c = byte_at(s, i);
    if (c == '"') return string_end(s, i);
    if (c == '{' or c == '[') {
        var depth: isize = 0;
        var j = i;
        while (j <= last) {
            const k = find_any(s, j, "[]{}\"") orelse return last;
            const d = s[@intCast(k)];
            if (d == '"') {
                j = string_end(s, k) + 1;
            } else {
                depth += if (d == '{' or d == '[') 1 else -1;
                if (depth == 0) return k;
                j = k + 1;
            }
        }
        return last;
    }
    const k = find_any(s, i, ",]}") orelse @as(isize, @intCast(s.len));
    return k - 1;
}

/// The closing quote of the string at s[i], or the last byte when it has none.
fn string_end(s: []const u8, i: isize) isize {
    var j = i + 1;
    while (true) {
        const k = find_any(s, j, "\"\\") orelse return @as(isize, @intCast(s.len)) - 1;
        if (s[@intCast(k)] == '\\') j = k + 2 else return k;
    }
}

/// s:sub(first, last) with 0-based inclusive bounds; empty when last < first.
fn sub(s: []const u8, first: isize, last: isize) []const u8 {
    const a: usize = @intCast(std.math.clamp(first, 0, @as(isize, @intCast(s.len))));
    const b: usize = @intCast(std.math.clamp(last + 1, 0, @as(isize, @intCast(s.len))));
    if (b <= a) return "";
    return s[a..b];
}

const Member = struct { key: ?[]const u8, first: isize, last: isize };

/// The members of the object or array at s[i]: their keys (objects) and bounds.
fn members(arena: std.mem.Allocator, s: []const u8, i: isize) error{OutOfMemory}![]Member {
    var out: std.ArrayList(Member) = .empty;
    const close: u8 = if (byte_at(s, i) == '{') '}' else ']';
    var j = skip_ws(s, i + 1);
    // Bounded: j moves past at least one byte each pass.
    while (j < s.len and s[@intCast(j)] != close) {
        var key: ?[]const u8 = null;
        if (close == '}') {
            const e = value_end(s, j);
            key = sub(s, j + 1, e - 1);
            j = skip_ws(s, skip_ws(s, e + 1) + 1);
        }
        const e = value_end(s, j);
        try out.append(arena, .{ .key = key, .first = j, .last = e });
        j = skip_ws(s, e + 1);
        if (byte_at(s, j) != ',') break;
        j = skip_ws(s, j + 1);
    }
    return out.items;
}

const Part = struct { name: []const u8, text: []const u8 };

fn split_key(key: []const u8) bool {
    for (SPLIT) |k| if (std.mem.eql(u8, k, key)) return true;
    return false;
}

/// A body's parts in order: the top-level keys, then each field; the elements of messages,
/// tools, system and input, each content element before its whole message.
fn body_parts(arena: std.mem.Allocator, s: []const u8) error{OutOfMemory}![]Part {
    var list: std.ArrayList(Part) = .empty;
    const i = skip_ws(s, 0);
    if (byte_at(s, i) != '{') {
        try list.append(arena, .{ .name = "body", .text = s });
        return list.items;
    }
    const fields = try members(arena, s, i);
    var keys: std.ArrayList([]const u8) = .empty;
    for (fields) |m| try keys.append(arena, m.key.?);
    try list.append(arena, .{
        .name = "top-level keys",
        .text = try std.mem.join(arena, ",", keys.items),
    });
    for (fields) |m| {
        const key = m.key.?;
        if (split_key(key) and byte_at(s, m.first) == '[') {
            const elements = try members(arena, s, m.first);
            for (elements, 0..) |e, n| {
                const name = try arena.print("{s}[{d}]", .{ key, n });
                if (byte_at(s, e.first) == '{') {
                    for (try members(arena, s, e.first)) |f| {
                        if (!host_link.same(f.key, "content")) continue;
                        if (byte_at(s, f.first) != '[') continue;
                        for (try members(arena, s, f.first), 0..) |x, cn| {
                            try list.append(arena, .{
                                .name = try arena.print("{s}.content[{d}]", .{ name, cn }),
                                .text = sub(s, x.first, x.last),
                            });
                        }
                    }
                }
                try list.append(arena, .{ .name = name, .text = sub(s, e.first, e.last) });
            }
            try list.append(arena, .{
                .name = try arena.print("{s} count", .{key}),
                .text = try arena.print("{d}", .{elements.len}),
            });
        } else {
            try list.append(arena, .{
                .name = try arena.print("field {s}", .{key}),
                .text = sub(s, m.first, m.last),
            });
        }
    }
    return list.items;
}

/// A recorded HTTP request: its request line and headers as parts, then its body parts.
fn request_parts(arena: std.mem.Allocator, r: Request) error{OutOfMemory}![]Part {
    var list: std.ArrayList(Part) = .empty;
    if (r.head) |head| {
        try list.append(arena, .{
            .name = "request line",
            .text = if (head.len > 0) head[0] else "",
        });
        var names: std.ArrayList([]const u8) = .empty;
        var headers: std.ArrayList(Part) = .empty;
        for (head[@min(head.len, 1)..]) |line| {
            const colon = std.mem.findScalar(u8, line, ':');
            const name = try std.ascii.allocLowerString(arena, line[0 .. colon orelse line.len]);
            try names.append(arena, name);
            try headers.append(arena, .{
                .name = try arena.print("header {s}", .{name}),
                .text = line,
            });
        }
        try list.append(arena, .{
            .name = "header names",
            .text = try std.mem.join(arena, ",", names.items),
        });
        try list.appendSlice(arena, headers.items);
    }
    try list.appendSlice(arena, try body_parts(arena, r.body));
    return list.items;
}

/// The notice nonces of one arm, in the order they first come. A server writes a new random
/// nonce for each tool round (or mail delivery) that holds notice-like text, and ends that
/// round with its intro line "[ymir #NONCE] Some text here has the form of a ymir notice. ...".
/// Only a nonce named by an intro line of this arm is the arm's own; any other "#xxxxxxxx" text
/// stays as it is.
pub fn notice_nonces(
    arena: std.mem.Allocator,
    requests: []const Request,
) error{OutOfMemory}![]const []const u8 {
    const open = "[ymir #";
    const close = "] Some text here has the form of a ymir notice.";
    var list: std.ArrayList([]const u8) = .empty;
    for (requests) |q| {
        const body = q.body;
        var at: usize = 0;
        while (std.mem.findPos(u8, body, at, open)) |i| {
            at = i + 1;
            const start = i + open.len;
            if (start + 8 + close.len > body.len) break;
            const nonce = body[start..][0..8];
            const hex = for (nonce) |ch| {
                if (!std.ascii.isDigit(ch) and !(ch >= 'a' and ch <= 'f')) break false;
            } else true;
            if (!hex or !std.mem.eql(u8, body[start + 8 ..][0..close.len], close)) continue;
            at = start + 8 + close.len;
            const seen = for (list.items) |n| {
                if (std.mem.eql(u8, n, nonce)) break true;
            } else false;
            if (!seen) try list.append(arena, nonce);
        }
    }
    return list.items;
}

pub const GsubError = error{ OutOfMemory, Regex };

/// re.gsub of the script library: every match of a regex replaced (%1 is a group).
pub fn re_gsub(
    arena: std.mem.Allocator,
    s: []const u8,
    pattern: []const u8,
    repl: []const u8,
) GsubError![]const u8 {
    var res: regex.Result = .{};
    const call: regex.Request = .{ .op = 's', .pattern = pattern, .repl = repl, .s = s };
    regex.run(arena, call, &res, null) catch |err|
        switch (err) {
            error.OutOfMemory => |e| return e,
            else => return error.Regex,
        };
    return res.out;
}

/// A literal text and the mask that replaces it.
pub const Literal = struct { from: []const u8, to: []const u8 };

const NORMALISE = [_][2][]const u8{
    .{ "yw_[0-9a-f]{8,}", "yw_<ID>" },
    .{ "\"tool_call_id\":\"[^\"]*\"", "\"tool_call_id\":\"<CALL>\"" },
    .{ "\"id\":\"[^\"]*\"", "\"id\":\"<CALL>\"" },
    .{ "\\d{4}-\\d{2}-\\d{2}", "<DATE>" },
    .{ "\\b\\d{1,2}:\\d{2}(:\\d{2}(\\.\\d+)?)?\\b", "<TIME>" },
    .{ "(127\\.0\\.0\\.1|localhost):\\d+", "127.0.0.1:<PORT>" },
    // elapsed times of a run (a clock reading, not server bytes): "[exit 0 · 21 ms]"
    .{ "\\b\\d+(\\.\\d+)? ?(ms|s)\\]", "<ELAPSED>]" },
    // active durations in worker status, completion and focus notices: "0 s active",
    // "5 min active", "1 h 5 min active"
    .{ "\\b(?:\\d+ h )?\\d+(?:\\.\\d+)? ?(?:ms|s|min|d) active\\b", "<ACTIVE> active" },
    .{ "(?i)((x-)?(client-)?request-id: )[^\\r\\n]*", "request-id: <RID>" },
};

fn normalise(
    arena: std.mem.Allocator,
    text: []const u8,
    literals: []const Literal,
) GsubError![]const u8 {
    var s = text;
    for (literals) |pair| {
        if (pair.from.len == 0) continue;
        s = try std.mem.replaceOwned(u8, arena, s, pair.from, pair.to);
    }
    for (NORMALISE) |rule| s = try re_gsub(arena, s, rule[0], rule[1]);
    return s;
}

fn approve(
    arena: std.mem.Allocator,
    text: []const u8,
    approved: []const Approved,
) GsubError![]const u8 {
    var s = text;
    for (approved) |a| {
        const pattern = a.pattern orelse continue;
        s = try re_gsub(arena, s, pattern, try arena.print("<APPROVED {s}>", .{a.id}));
    }
    return s;
}

/// The index of the first differing byte, or the shorter length.
fn first_diff(a: []const u8, b: []const u8) usize {
    const n = @min(a.len, b.len);
    for (0..n) |i| if (a[i] != b[i]) return i;
    return n;
}

/// SNIP bytes from 20 before `at`, with CR and LF written as \r and \n.
fn snip(arena: std.mem.Allocator, s: []const u8, at: usize) error{OutOfMemory}![]const u8 {
    const from = at -| 20;
    const part = s[@min(from, s.len)..@min(s.len, from + SNIP)];
    const cr = try std.mem.replaceOwned(u8, arena, part, "\r", "\\r");
    return std.mem.replaceOwned(u8, arena, cr, "\n", "\\n");
}

/// The digits of "Content-Length: N" as the script's tonumber and tostring keep them.
fn content_length(line: []const u8) ?i64 {
    const head = "Content-Length: ";
    if (!std.mem.startsWith(u8, line, head)) return null;
    const digits = line[head.len..];
    if (digits.len == 0) return null;
    for (digits) |ch| if (!std.ascii.isDigit(ch)) return null;
    if (digits.len > 1 and digits[0] == '0') return null;
    return std.fmt.parseInt(i64, digits, 10) catch null;
}

fn signed(n: usize) i64 {
    return @intCast(n);
}

const Explained = struct { ok: bool, used_approved: bool };

/// The byte change from normalisation and approved wording must match the HTTP Content-Length
/// difference, and each arm's Content-Length must match its own raw body length.
fn explained_length(
    arena: std.mem.Allocator,
    ref: Request,
    zig: Request,
    x: []const u8,
    y: []const u8,
    approved: []const Approved,
) GsubError!Explained {
    const no: Explained = .{ .ok = false, .used_approved = false };
    const ref_len = content_length(x) orelse return no;
    const zig_len = content_length(y) orelse return no;
    if (ref_len != signed(ref.raw_len)) return no;
    if (zig_len != signed(zig.raw_len)) return no;
    const norm_delta = (signed(zig.raw_len) - signed(zig.body.len)) -
        (signed(ref.raw_len) - signed(ref.body.len));
    var approved_delta: i64 = 0;
    for (approved) |a| {
        const pattern = a.pattern orelse continue;
        if (!a.content_length) continue;
        const ref_bytes = signed(ref.body.len) -
            signed((try re_gsub(arena, ref.body, pattern, "")).len);
        const zig_bytes = signed(zig.body.len) -
            signed((try re_gsub(arena, zig.body, pattern, "")).len);
        approved_delta += zig_bytes - ref_bytes;
    }
    return .{
        .ok = zig_len - ref_len == norm_delta + approved_delta,
        .used_approved = approved_delta != 0,
    };
}

const Diff = struct { name: []const u8, ref: []const u8, zig: []const u8 };
const Compared = struct { status: Status, parts: []const Diff };

/// The text of the last part with a name, as a table keyed by name keeps it.
fn last_text(parts: []const Part, name: []const u8) ?[]const u8 {
    var found: ?[]const u8 = null;
    for (parts) |p| if (std.mem.eql(u8, p.name, name)) {
        found = p.text;
    };
    return found;
}

/// The differing parts of two requests: {name, ref, zig} with SNIP bytes from 20 before the
/// first differing byte.
fn compare(
    arena: std.mem.Allocator,
    ref: Request,
    zig: Request,
    approved: []const Approved,
) GsubError!Compared {
    const a = try request_parts(arena, ref);
    const b = try request_parts(arena, zig);
    var names: std.ArrayList([]const u8) = .empty;
    for (a) |p| try names.append(arena, p.name);
    for (b) |p| if (last_text(a, p.name) == null) try names.append(arena, p.name);
    var raw = false;
    var out: std.ArrayList(Diff) = .empty;
    for (names.items) |name| {
        const x = last_text(a, name) orelse "(none)";
        const y = last_text(b, name) orelse "(none)";
        if (std.mem.eql(u8, name, "header content-length")) {
            const explained = try explained_length(arena, ref, zig, x, y, approved);
            if (!explained.ok) {
                var rx = x;
                var ry = y;
                const ref_line = try arena.print("Content-Length: {d}", .{ref.raw_len});
                const zig_line = try arena.print("Content-Length: {d}", .{zig.raw_len});
                if (std.mem.eql(u8, rx, ry) or !std.mem.eql(u8, rx, ref_line) or
                    !std.mem.eql(u8, ry, zig_line))
                {
                    rx = try arena.print("{s} (raw {d})", .{ rx, ref.raw_len });
                    ry = try arena.print("{s} (raw {d})", .{ ry, zig.raw_len });
                }
                const at = first_diff(rx, ry);
                try out.append(arena, .{
                    .name = name,
                    .ref = try snip(arena, rx, at),
                    .zig = try snip(arena, ry, at),
                });
            } else if (!std.mem.eql(u8, x, y) and explained.used_approved) {
                raw = true;
            }
        } else if (!std.mem.eql(u8, x, y)) {
            raw = true;
            const ax = try approve(arena, x, approved);
            const ay = try approve(arena, y, approved);
            if (!std.mem.eql(u8, ax, ay)) {
                const at = first_diff(ax, ay);
                try out.append(arena, .{
                    .name = name,
                    .ref = try snip(arena, ax, at),
                    .zig = try snip(arena, ay, at),
                });
            }
        }
    }
    if (out.items.len > 0) return .{ .status = .differs, .parts = out.items };
    return .{ .status = if (raw) .approved else .same, .parts = out.items };
}
// ---- The driver of one arm

/// The driver log of an arm: each note rewrites the whole file, as the script did.
pub const Notes = struct {
    path: []const u8,
    lines: std.ArrayList([]const u8) = .empty,

    pub fn add(n: *Notes, c: *Ctx, comptime format: []const u8, args: anytype) Ctx.Error!void {
        try n.lines.append(c.arena, try c.arena.print(format, args));
        var out: std.ArrayList(u8) = .empty;
        for (n.lines.items) |l| {
            try out.appendSlice(c.arena, l);
            try out.append(c.arena, '\n');
        }
        Io.Dir.cwd().writeFile(c.io, .{ .sub_path = n.path, .data = out.items }) catch |err|
            return c.fail("{s}: {t}", .{ n.path, err });
    }
};

pub const Reply = struct { result: ?Value, err: ?Value };

/// The host link of one arm: a line connection whose lines are all kept in `events`.
pub const Link = struct {
    conn: host_link.LineConn = undefined,
    id: i64 = 0,
    events: std.ArrayList([]const u8) = .empty,

    pub fn take(l: *Link, c: *Ctx, line: []const u8) Ctx.Error!Value {
        const kept = try c.arena.dupe(u8, line);
        try l.events.append(c.arena, kept);
        return try lua_json.decode(c.arena, kept) orelse
            c.fail("not JSON: {s}", .{prefix(kept, 200)});
    }

    pub fn send(l: *Link, c: *Ctx, line: []const u8) Ctx.Error!void {
        l.conn.send(line) catch |err| return c.fail("send: {t}", .{err});
    }

    pub fn call(
        l: *Link,
        c: *Ctx,
        notes: ?*Notes,
        method: []const u8,
        params: Value,
    ) Ctx.Error!Reply {
        l.id += 1;
        const request = try object(c.arena, &.{ "id", "jsonrpc", "method", "params" }, &.{
            integer(l.id), string("2.0"), string(method), params,
        });
        try l.send(c, try c.encode(request));
        for (0..MESSAGES_MAX) |_| {
            const got = l.conn.recv(c.io, RPC_MS) catch |err|
                return c.fail("{s}: {t}", .{ method, err });
            const line = switch (got) {
                .line => |text| text,
                .timeout, .closed => return c.fail("{s}: {t}", .{ method, got }),
            };
            const m = try l.take(c, line);
            if (int_of(get(m, "id")) == l.id and get(m, "method") == null) {
                const kept = l.events.items[l.events.items.len - 1];
                if (notes) |log| {
                    try log.add(c, "{s} -> {s}", .{ method, prefix(kept, NOTE_REPLY_BYTES) });
                }
                return .{ .result = get(m, "result"), .err = get(m, "error") };
            }
        }
        return c.fail("{s}: no reply", .{method});
    }

    /// The params of the first event of `session` with type turn.completed before ms pass; null
    /// at the deadline, at the end of the link, or with no session (a sleep).
    pub fn wait(l: *Link, c: *Ctx, session: ?Value, ms: i64) Ctx.Error!?Value {
        const deadline = now_ms(c.io) + ms;
        for (0..MESSAGES_MAX) |_| {
            const left = deadline - now_ms(c.io);
            if (left <= 0) return null;
            const got = l.conn.recv(c.io, @intCast(@min(left, std.math.maxInt(u32)))) catch |err|
                switch (err) {
                    error.LineTooLong, error.ReadFailed => return null,
                };
            const line = switch (got) {
                .line => |text| text,
                .timeout, .closed => return null,
            };
            const m = try l.take(c, line);
            const method = text_of(get(m, "method")) orelse continue;
            if (std.meta.stringToEnum(EventMethod, method) == null) continue;
            const params = get(m, "params");
            if (session == null) continue;
            if (!same_id(get(params, "session"), session)) continue;
            const kind = text_of(get(params, "type")) orelse continue;
            if (std.meta.stringToEnum(EventType, kind) == .@"turn.completed") return params;
        }
        return null;
    }
};

/// The children of one arm, killed in the reverse order of their start.
const Children = struct {
    provider: ?host_link.Proc = null,
    listener: ?host_link.Proc = null,
    fake: ?host_link.Proc = null,
    host: ?host_link.Proc = null,

    fn kill_all(k: *Children) void {
        if (k.host) |*p| p.kill();
        if (k.fake) |*p| p.kill();
        if (k.listener) |*p| p.kill();
        if (k.provider) |*p| p.kill();
    }
};

const Arm = struct {
    name: ArmName,
    bin: []const u8,
    base: []const u8,
    proj: []const u8,
    state: []const u8,
    home: []const u8,
    port: u16,
    envs: []const []const u8,
    model: []const u8,
    notes: Notes,
    children: Children = .{},
    session: ?Value = null,
};

const Driver = struct {
    c: *Ctx,
    ref_bin: []const u8,
    zig_bin: []const u8,
    fake_provider: []const u8,
    out: []const u8,
    approved: []const Approved,
};

fn rules_text(c: *Ctx, case: Case) Ctx.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (case.rules, 0..) |r, i| {
        if (i > 0) try out.append(c.arena, '\n');
        const args_value = get(r, "args") orelse Value.null;
        const args = text_of(args_value) orelse try c.encode(args_value);
        const fields = [_][]const u8{
            text_of(get(r, "role")) orelse "",
            text_of(get(r, "mark")) orelse "",
            text_of(get(r, "tool")) orelse "",
            args,
        };
        try out.appendSlice(c.arena, try std.mem.join(c.arena, "\t", &fields));
    }
    try out.append(c.arena, '\n');
    return out.items;
}

/// The Lua provider plugin that points the anthropic provider at the recording fake. Every
/// other operation (the reference's provider.anthropic.request) gets its input back unchanged.
pub fn plugin_source(c: *Ctx, base: []const u8) Ctx.Error![]const u8 {
    const model = try object(c.arena, &.{ "id", "name", "window" }, &.{
        string("claude-opus-5-5"), string("Claude Opus 5.5"), integer(1000000),
    });
    var models: std.json.Array = .init(c.arena);
    try models.append(model);
    const provider = try object(
        c.arena,
        &.{ "kind", "id", "wire", "base", "override", "key_env", "models" },
        &.{
            string("provider"), string("anthropic"),         string("anthropic"),  string(base),
            .{ .bool = true },  string("ANTHROPIC_API_KEY"), .{ .array = models },
        },
    );
    var list: std.json.Array = .init(c.arena);
    try list.append(provider);
    const register = try c.encode(.{ .array = list });
    return c.arena.print("return function(operation, input)\n  if operation == \"register\" " ++
        "then return [==[{s}]==] end\n  return input\nend\n", .{register});
}

fn head_answer(c: *Ctx, text: []const u8) Ctx.Error![]const u8 {
    const delta = try object(c.arena, &.{"content"}, &.{string(text)});
    const choice = try object(c.arena, &.{ "delta", "finish_reason" }, &.{ delta, string("stop") });
    var choices: std.json.Array = .init(c.arena);
    try choices.append(choice);
    const first = try c.encode(try object(c.arena, &.{"choices"}, &.{.{ .array = choices }}));
    const body = try c.arena.print("data: {s}\n\ndata: {{\"choices\":[],\"usage\":" ++
        "{{\"prompt_tokens\":10,\"completion_tokens\":1}}}}\n\ndata: [DONE]\n\n", .{first});
    return c.arena.print("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n" ++
        "Content-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ body.len, body });
}

/// argv: the arm's environment, then the rest.
fn with_envs(c: *Ctx, arm: *const Arm, rest: []const []const u8) Ctx.Error![]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(c.arena, arm.envs);
    try argv.appendSlice(c.arena, rest);
    return argv.items;
}

pub fn spawn(
    c: *Ctx,
    argv: []const []const u8,
    cwd: []const u8,
    stderr_path: []const u8,
    options: struct { stdin: ?[]const u8 = null, keep_stdin: bool = false },
) Ctx.Error!host_link.Proc {
    return host_link.Proc.spawn(c.arena, c.io, argv, .{
        .cwd = cwd,
        .stderr_path = stderr_path,
        .stdin = options.stdin,
        .keep_stdin = options.keep_stdin,
    }) catch |err| c.fail("{s}: {t}", .{ argv[0], err });
}

/// The fixture project, both settings files and the rules of one arm.
fn setup_arm(d: *const Driver, case: Case, arm: *Arm) Ctx.Error!void {
    const c = d.c;
    _ = try c.run(&.{
        "/bin/mkdir",
        "-p",
        arm.proj,
        arm.home,
        try c.join(&.{ arm.base, "tmp" }),
        try c.join(&.{ arm.state, "run/host" }),
    }, .{});
    _ = try c.run(&.{
        "/bin/chmod",
        "700",
        try c.join(&.{ arm.state, "run" }),
        try c.join(&.{ arm.state, "run/host" }),
    }, .{});
    for (FIXTURE) |file| try c.write(try c.join(&.{ arm.proj, file[0] }), file[1]);
    if (case.files) |files| if (files == .object) {
        var it = files.object.iterator();
        while (it.next()) |entry| {
            const data = text_of(entry.value_ptr.*) orelse "";
            try c.write(try c.join(&.{ arm.proj, entry.key_ptr.* }), data);
        }
    };
    var git_env = try c.environ.clone(c.arena);
    for (GIT_ENV) |pair| try git_env.put(pair[0], pair[1]);
    const git_runs = [_][]const []const u8{
        &.{ "git", "init", "-q", "-b", "main" },
        &.{ "git", "add", "-A" },
        &.{ "git", "commit", "-q", "-m", "Fixture." },
    };
    for (git_runs) |argv| _ = try c.run(argv, .{ .cwd = arm.proj, .environ_map = &git_env });
    var settings = try object(
        c.arena,
        &.{ "model", "sandbox", "mode", "effort_escalate", "tools_mode" },
        &.{ string(arm.model), string("off"), string("full"), string("off"), string(case.tools) },
    );
    if (case.settings) |extra| if (extra == .object) {
        var it = extra.object.iterator();
        while (it.next()) |entry| {
            try settings.object.put(c.arena, entry.key_ptr.*, entry.value_ptr.*);
        }
    };
    try c.write(try c.join(&.{ arm.state, "settings.json" }), try c.encode(settings));
    if (case.project_settings) |ps| {
        const path = try c.join(&.{ arm.proj, ".ymir/local/settings.json" });
        try c.write(path, try c.encode(ps));
    }
    try c.write(try c.join(&.{ arm.base, "rules" }), try rules_text(c, case));
}
/// The provider of one arm and its host, then the steps. A Failed step ends the arm's drive,
/// as an error inside the script's pcall did.
fn drive(d: *const Driver, case: Case, arm: *Arm) Ctx.Error!void {
    const c = d.c;
    const notes = &arm.notes;
    var url: []const u8 = "";
    const fake_out = try c.join(&.{ arm.base, "requests.jsonl" });
    switch (case.wire) {
        .anthropic => try start_anthropic(d, case, arm, fake_out),
        .chat => switch (case.capture) {
            .head => {
                const argv = [_][]const u8{
                    "/usr/bin/nc",
                    "-l",
                    "127.0.0.1",
                    try c.arena.print("{d}", .{arm.port}),
                };
                arm.children.listener = try spawn(
                    c,
                    &argv,
                    ".",
                    try c.join(&.{ arm.base, "listener.stderr" }),
                    .{ .stdin = try head_answer(c, case.answer) },
                );
                url = try c.arena.print("http://127.0.0.1:{d}/v1", .{arm.port});
                try c.sleep_ms(HEAD_CAPTURE_WAIT_MS);
            },
            .fake => url = try start_provider(d, case, arm),
        },
    }
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(c.arena, arm.envs);
    // The project is trusted on both: the reference takes --trust DIR, this server
    // YMIR_TRUST_ROOTS.
    switch (case.wire) {
        .anthropic => try argv.append(c.arena, "ANTHROPIC_API_KEY=fake-key"),
        .chat => try argv.appendSlice(c.arena, &.{
            try c.arena.print("YMIR_PROVIDER_FAKE_URL={s}", .{url}),
            "YMIR_PROVIDER_FAKE_MODELS=m",
        }),
    }
    try argv.appendSlice(c.arena, &.{
        try c.arena.print("YMIR_MODEL={s}", .{arm.model}),
        try c.arena.print("YMIR_TRUST_ROOTS={s}", .{arm.proj}),
        arm.bin,
    });
    if (arm.name == .ref) try argv.appendSlice(c.arena, &.{ "--trust", arm.proj });
    try argv.appendSlice(c.arena, &.{
        "--host",
        "--listen",
        try c.arena.print("unix:{s}/sock", .{arm.base}),
        "--project",
        arm.proj,
        "--state",
        arm.state,
    });
    const host_err = try c.join(&.{ arm.base, "host.stderr" });
    arm.children.host = try spawn(c, argv.items, arm.proj, host_err, .{});
    const host = &arm.children.host.?;
    var socket: ?[]const u8 = null;
    for (0..HOST_LINES_MAX) |_| {
        const got = host.read_line(c.io, HOST_LINE_MS) catch |err|
            return c.fail("host not ready: {t} {s}", .{
                err,
                host.stderr_text(c.arena, c.io, STDERR_SHOWN),
            });
        const line = switch (got) {
            .line => |text| try c.arena.dupe(u8, text),
            .timeout, .closed => return c.fail("host not ready: {t} {s}", .{
                got,
                host.stderr_text(c.arena, c.io, STDERR_SHOWN),
            }),
        };
        try notes.add(c, "host: {s}", .{line});
        if (std.mem.startsWith(u8, line, "ready unix:")) {
            const rest = line["ready unix:".len..];
            if (rest.len > 0 and std.mem.findAny(u8, rest, " \t\r\n\x0b\x0c") == null) {
                socket = rest;
                break;
            }
        }
    }
    const path = socket orelse return c.fail("host not ready: no ready line", .{});
    var link: Link = .{};
    link.conn.connect(c.arena, c.io, path) catch |err|
        return c.fail("connect {s}: {t}", .{ path, err });
    defer link.conn.close(c.io);
    try run_steps(c, case, arm, &link);
    try c.write(try c.join(&.{ arm.base, "events.jsonl" }), try lines_text(c, link.events.items));
}

/// Lines joined with "\n" and a last "\n", as table.concat(t, '\n') .. '\n'.
pub fn lines_text(c: *Ctx, lines: []const []const u8) Ctx.Error![]const u8 {
    return std.mem.concat(c.arena, u8, &.{ try std.mem.join(c.arena, "\n", lines), "\n" });
}

fn run_steps(c: *Ctx, case: Case, arm: *Arm, link: *Link) Ctx.Error!void {
    const notes = &arm.notes;
    const client = try object(c.arena, &.{ "name", "version" }, &.{
        string("payload-parity"), string("1"),
    });
    _ = try link.call(c, notes, "initialize", try object(
        c.arena,
        &.{ "protocol_version", "client_info" },
        &.{ integer(1), client },
    ));
    try link.send(c, "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}");
    const created = try link.call(c, notes, "session/create", try object(
        c.arena,
        &.{"root"},
        &.{string(arm.proj)},
    ));
    const result = created.result orelse return c.fail("session/create: no result", .{});
    const s = get(result, "session");
    const session = if (s != null and s.? == .object) get(s, "id") else s;
    arm.session = session;
    _ = try link.call(c, notes, "session/subscribe", try object(
        c.arena,
        &.{ "session", "after_seq" },
        &.{ session, integer(0) },
    ));
    for (case.steps, 1..) |value, i| switch (Step.of(value)) {
        .turn => |t| {
            const input = try object(c.arena, &.{ "text", "images" }, &.{
                string(t.text),
                t.images,
            });
            const reply = try link.call(c, notes, "turn/start", try object(
                c.arena,
                &.{ "session", "input" },
                &.{ session, input },
            ));
            if (reply.err) |e| try notes.add(c, "turn error {s}", .{try c.encode(e)});
            const done = try link.wait(c, session, t.ms);
            const shown = if (done) |v| prefix(try c.encode(v), NOTE_TURN_BYTES) else "TIMEOUT";
            try notes.add(c, "turn {d} completed: {s}", .{ i, shown });
        },
        .start => |text| {
            const input = try object(c.arena, &.{"text"}, &.{string(text)});
            const reply = try link.call(c, notes, "turn/start", try object(
                c.arena,
                &.{ "session", "input" },
                &.{ session, input },
            ));
            if (reply.err) |e| try notes.add(c, "turn error {s}", .{try c.encode(e)});
        },
        .sleep => |ms| _ = try link.wait(c, null, ms),
        .method => |m| {
            // A copy per arm: "$S" is each arm's own session.
            var params: std.json.ObjectMap = .empty;
            if (m.params) |p| if (p == .object) {
                var it = p.object.iterator();
                while (it.next()) |entry| {
                    const v = entry.value_ptr.*;
                    const is_s = v == .string and std.mem.eql(u8, v.string, "$S");
                    if (is_s and session == null) continue;
                    try params.put(c.arena, entry.key_ptr.*, if (is_s) session.? else v);
                }
            };
            const reply = try link.call(c, notes, m.name, .{ .object = params });
            const both = try object(c.arena, &.{ "result", "error" }, &.{
                reply.result,
                reply.err,
            });
            try notes.add(c, "{s} {s} {s}", .{
                m.name,
                try c.encode(.{ .object = params }),
                prefix(try c.encode(both), NOTE_REPLY_BYTES),
            });
        },
        .none => {},
    };
}

/// The plugin on the arm and the Anthropic fake as a child of this program.
fn start_anthropic(d: *const Driver, case: Case, arm: *Arm, fake_out: []const u8) Ctx.Error!void {
    const c = d.c;
    // The reference takes the base as the whole Messages URL; this server adds /messages to it.
    const pdir = try c.join(&.{ arm.base, "plugin", PLUGIN_ID });
    try c.write(try c.join(&.{ pdir, "plugin.json" }), PLUGIN_JSON);
    const base_url = try c.arena.print("http://127.0.0.1:{d}{s}", .{
        arm.port,
        if (arm.name == .ref) "/v1/messages" else "/v1",
    });
    try c.write(try c.join(&.{ pdir, "plugin.lua" }), try plugin_source(c, base_url));
    const actions = [_][2][]const u8{
        .{ "install", pdir },
        .{ "trust", PLUGIN_ID },
        .{ "enable", PLUGIN_ID },
    };
    for (actions) |action| {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(c.arena, arm.envs);
        try argv.appendSlice(c.arena, &.{ arm.bin, "plugin", action[0], action[1] });
        switch (arm.name) {
            .ref => try argv.appendSlice(c.arena, &.{ "--project", arm.proj }),
            .zig => try argv.appendSlice(c.arena, &.{ "--root", arm.proj, "--state", arm.state }),
        }
        const r = try c.run(argv.items, .{ .cwd = arm.proj });
        try arm.notes.add(c, "plugin {s}: {s}{s}", .{ action[0], r.stdout, r.stderr });
    }
    var main_turn: ?[]const u8 = null;
    for (case.steps) |st| {
        if (main_turn == null) main_turn = text_of(get(st, "turn"));
    }
    const answers = case.answers orelse Value{ .array = .init(c.arena) };
    const spec = try object(c.arena, &.{ "answers", "text", "main" }, &.{
        answers,
        string(case.answer),
        if (main_turn) |t| string(t) else null,
    });
    const answers_path = try c.join(&.{ arm.base, "answers.json" });
    try c.write(answers_path, try c.encode(spec));
    const argv = [_][]const u8{
        try c.self_path(),
        anthropic_fake.FLAG,
        try c.arena.print("{d}", .{arm.port}),
        answers_path,
        fake_out,
    };
    arm.children.fake = try spawn(c, &argv, ".", try c.join(&.{ arm.base, "fake.stderr" }), .{});
    const ready = try std.mem.concat(c.arena, u8, &.{ fake_out, ".ready" });
    for (0..FAKE_READY_TRIES) |_| {
        if (c.exists(ready)) break;
        try c.sleep_ms(STEP_MS);
    }
    if (!c.exists(ready)) {
        const err_text = arm.children.fake.?.stderr_text(c.arena, c.io, STDERR_SHOWN);
        return c.fail("the Anthropic fake did not start: {s}", .{err_text});
    }
}

/// FAKE_PROVIDER with the case rules; its URL from its start line.
fn start_provider(d: *const Driver, case: Case, arm: *Arm) Ctx.Error![]const u8 {
    const c = d.c;
    const argv = try with_envs(c, arm, &.{
        d.fake_provider,
        "--rules",
        try c.join(&.{ arm.base, "rules" }),
        "--text",
        case.answer,
        "--log",
        try c.join(&.{ arm.base, "requests.jsonl" }),
    });
    // The provider ends at the end of its stdin: a terminal stays open, and so does this pipe.
    arm.children.provider = try spawn(
        c,
        argv,
        arm.proj,
        try c.join(&.{ arm.base, "provider.stderr" }),
        .{ .keep_stdin = true },
    );
    const provider = &arm.children.provider.?;
    const deadline = now_ms(c.io) + FAKE_PROVIDER_MS;
    for (0..LINES_MAX) |_| {
        const left = deadline - now_ms(c.io);
        if (left <= 0) break;
        const got = provider.read_line(c.io, @intCast(left)) catch break;
        switch (got) {
            .line => |line| if (provider_url(line)) |url| return c.arena.dupe(u8, url),
            .timeout, .closed => break,
        }
    }
    return c.fail("the fake provider did not start", .{});
}

/// The first "http://127.0.0.1:PORT/v1" of a line.
fn provider_url(line: []const u8) ?[]const u8 {
    const host = "http://127.0.0.1:";
    var at: usize = 0;
    while (std.mem.findPos(u8, line, at, host)) |start| {
        at = start + 1;
        var end = start + host.len;
        while (end < line.len and std.ascii.isDigit(line[end])) end += 1;
        if (end == start + host.len) continue;
        if (!std.mem.startsWith(u8, line[end..], "/v1")) continue;
        return line[start .. end + "/v1".len];
    }
    return null;
}
const ArmResult = struct { requests: []Request, ok: bool, why: []const u8 };

/// One arm of a case: the fixture, both settings files, the provider, the host and the steps.
fn run_arm(
    d: *const Driver,
    case: Case,
    name: ArmName,
    bin: []const u8,
    port: u16,
) Ctx.Error!ArmResult {
    const c = d.c;
    const base = try c.join(&.{ d.out, case.name, @tagName(name) });
    try c.remove_tree(base);
    const state = try c.join(&.{ base, "state" });
    var envs: std.ArrayList([]const u8) = .empty;
    const home = try c.join(&.{ base, "home" });
    try envs.appendSlice(c.arena, &.{
        "/usr/bin/env",
        "-i",
        try c.arena.print("HOME={s}", .{home}),
        try c.arena.print("YMIR_STATE_DIR={s}", .{state}),
        PATH_ENV,
        "LANG=en_US.UTF-8",
        try c.arena.print("USER={s}", .{c.environ.get("USER") orelse "payload"}),
        try c.arena.print("TMPDIR={s}/tmp", .{base}),
        try c.arena.print("YMIR_TOOLS={s}", .{case.tools}),
    });
    if (c.environ.get("YMIR_FFF_LIB")) |lib| {
        try envs.append(c.arena, try c.arena.print("YMIR_FFF_LIB={s}", .{lib}));
    }
    // The reference runner finds the global layer (STATE/settings.json beside ymir.db) only
    // through YMIR_STATE_DB; without it the reference runs on the default settings.
    if (name == .ref) {
        const db = try object(c.arena, &.{"db"}, &.{string(try c.join(&.{ state, "ymir.db" }))});
        try envs.append(c.arena, try c.arena.print("YMIR_STATE_DB={s}", .{try c.encode(db)}));
    }
    var arm: Arm = .{
        .name = name,
        .bin = bin,
        .base = base,
        .proj = try c.join(&.{ base, "proj" }),
        .state = state,
        .home = home,
        .port = port,
        .envs = envs.items,
        .model = switch (case.wire) {
            .anthropic => ANTHROPIC_MODEL,
            .chat => "fake/m",
        },
        .notes = .{ .path = try c.join(&.{ base, "driver.log" }) },
    };
    try setup_arm(d, case, &arm);
    var ok = true;
    var why: []const u8 = "";
    drive(d, case, &arm) catch |err| switch (err) {
        error.Failed => {
            ok = false;
            why = c.why;
        },
        else => |e| {
            arm.children.kill_all();
            return e;
        },
    };
    const requests = collect(d, &arm) catch |err| {
        arm.children.kill_all();
        return err;
    };
    arm.children.kill_all();
    if (ok) {
        try arm.notes.add(c, "DRIVER OK", .{});
    } else {
        try arm.notes.add(c, "DRIVER FAIL {s}", .{why});
    }
    var literals: std.ArrayList(Literal) = .empty;
    if (arm.session) |s| {
        try literals.append(c.arena, .{ .from = try id_text(c.arena, s), .to = "<SESSION>" });
    }
    try literals.append(c.arena, .{ .from = base, .to = "<ARM>" });
    for (try notice_nonces(c.arena, requests), 1..) |nonce, n| {
        try literals.append(c.arena, .{
            .from = try c.arena.print("#{s}", .{nonce}),
            .to = try c.arena.print("#<NONCE{d}>", .{n}),
        });
    }
    for (requests) |*q| {
        q.raw_len = q.body.len;
        q.body = try normalise_or_fatal(c, q.body, literals.items);
        if (q.head) |head| {
            const lines = try c.arena.alloc([]const u8, head.len);
            for (head, lines) |h, *l| l.* = try normalise_or_fatal(c, h, literals.items);
            q.head = lines;
        }
    }
    return .{ .requests = requests, .ok = ok, .why = why };
}

fn normalise_or_fatal(c: *Ctx, text: []const u8, literals: []const Literal) Ctx.Error![]const u8 {
    return normalise(c.arena, text, literals) catch |err| switch (err) {
        error.OutOfMemory => |e| e,
        error.Regex => c.fatal(1, "a normalisation pattern does not compile", .{}),
    };
}

/// The requests of an arm from its capture: the head listener's lines, the Anthropic fake's
/// records, or the provider's body log.
fn collect(d: *const Driver, arm: *Arm) Ctx.Error![]Request {
    const c = d.c;
    var requests: std.ArrayList(Request) = .empty;
    const fake_out = try c.join(&.{ arm.base, "requests.jsonl" });
    if (arm.children.listener) |*listener| {
        var lines: std.ArrayList([]const u8) = .empty;
        for (0..LINES_MAX) |_| {
            const got = listener.read_line(c.io, HEAD_LINE_MS) catch break;
            switch (got) {
                .line => |line| try lines.append(c.arena, try c.arena.dupe(u8, line)),
                .timeout, .closed => break,
            }
        }
        var head: std.ArrayList([]const u8) = .empty;
        var body: std.ArrayList([]const u8) = .empty;
        var in_body = false;
        for (lines.items) |l| {
            if (in_body) {
                try body.append(c.arena, l);
            } else if (l.len == 0) {
                in_body = true;
            } else {
                try head.append(c.arena, l);
            }
        }
        try c.write(try c.join(&.{ arm.base, "request.txt" }), try lines_text(c, lines.items));
        if (head.items.len > 0) try requests.append(c.arena, .{
            .head = head.items,
            .body = try std.mem.join(c.arena, "\n", body.items),
        });
    } else if (arm.children.fake) |*fake| {
        // The last answers end before turn.completed; wait until the record file stays the same
        // for 1 s.
        var last: ?usize = null;
        var still: u32 = 0;
        for (0..FAKE_READY_TRIES) |_| {
            const n = if (try c.read(fake_out)) |bytes| bytes.len else 0;
            if (last != null and last.? == n) {
                still += 1;
            } else {
                still = 0;
                last = n;
            }
            if (still >= STILL_STEPS) break;
            try c.sleep_ms(STEP_MS);
        }
        try c.write(try std.mem.concat(c.arena, u8, &.{ fake_out, ".stop" }), "");
        _ = fake.wait(c.io, FAKE_STOP_MS);
        var it = std.mem.tokenizeScalar(u8, (try c.read(fake_out)) orelse "", '\n');
        while (it.next()) |line| {
            const r = try lua_json.decode(c.arena, line) orelse
                return c.fatal(1, "{s}: not JSON: {s}", .{ fake_out, prefix(line, 200) });
            var head: std.ArrayList([]const u8) = .empty;
            for (items_of(get(r, "head"))) |h| try head.append(c.arena, text_of(h) orelse "");
            const answer = int_of(get(r, "answer"));
            const want = int_of(get(r, "want"));
            try requests.append(c.arena, .{
                .head = head.items,
                .body = text_of(get(r, "body")) orelse "",
                .answer = answer,
                .want = want,
            });
            try arm.notes.add(c, "request {s}: answer {s} want {s}", .{
                try opt_text(c, int_of(get(r, "n"))),
                try opt_text(c, answer),
                try opt_text(c, want),
            });
        }
    } else {
        const text = (try c.read(fake_out)) orelse "";
        var it = std.mem.tokenizeScalar(u8, text, '\n');
        while (it.next()) |line| try requests.append(c.arena, .{ .body = line });
    }
    return requests.items;
}

/// The answers of an arm's requests, with the wanted answer where it differs.
fn order_text(c: *Ctx, requests: []const Request) Ctx.Error![]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    for (requests) |q| {
        const answer = try opt_text(c, q.answer);
        if (q.answer == q.want) {
            try parts.append(c.arena, answer);
        } else {
            const want = try opt_text(c, q.want);
            try parts.append(c.arena, try c.arena.print("{s}(want {s})", .{ answer, want }));
        }
    }
    return std.mem.join(c.arena, ",", parts.items);
}

/// A number as tostring wrote it, "nil" when absent.
fn opt_text(c: *Ctx, n: ?i64) Ctx.Error![]const u8 {
    return if (n) |v| c.arena.print("{d}", .{v}) else "nil";
}

/// True when a request did not get the answer it asks for, or the arms got different answers.
fn shifted(ref: []const Request, zig: []const Request) bool {
    for ([_][]const Request{ ref, zig }) |requests| {
        for (requests) |q| if (q.answer != q.want) return true;
    }
    for (0..@min(ref.len, zig.len)) |i| if (ref[i].answer != zig[i].answer) return true;
    return false;
}

const Counts = struct {
    compared: i64 = 0,
    same: i64 = 0,
    approved: i64 = 0,
    differs: i64 = 0,
    void: i64 = 0,
};

fn result_value(
    c: *Ctx,
    counts: Counts,
    rows: []const []const u8,
    bad: bool,
    line: []const u8,
) Ctx.Error!Value {
    var row_list: std.json.Array = .init(c.arena);
    for (rows) |r| try row_list.append(string(r));
    return object(
        c.arena,
        &.{ "rows", "compared", "same", "approved", "differs", "void", "bad", "line" },
        &.{
            .{ .array = row_list },   integer(counts.compared), integer(counts.same),
            integer(counts.approved), integer(counts.differs),  integer(counts.void),
            .{ .bool = bad },         string(line),
        },
    );
}

/// One case on both arms: its rows, counts and line go to OUT/NAME/result.json.
fn run_case(d: *const Driver, case: Case) Ctx.Error!void {
    const c = d.c;
    const now_s = @divFloor(Io.Timestamp.now(c.io, .real).nanoseconds, std.time.ns_per_s);
    const port: u16 = @intCast(PORT_BASE + @mod(now_s, PORT_SPREAD) * 2);
    var got: [2][]Request = undefined;
    for ([_]ArmName{ .ref, .zig }, 0..) |name, n| {
        const bin = switch (name) {
            .ref => d.ref_bin,
            .zig => d.zig_bin,
        };
        const r = try run_arm(d, case, name, bin, port + @as(u16, @intCast(n)));
        if (!r.ok) try c.print("{s} {t} driver: {s}\n", .{ case.name, name, r.why });
        got[n] = r.requests;
    }
    const ref = got[0];
    const zig = got[1];
    var counts: Counts = .{};
    var rows: std.ArrayList([]const u8) = .empty;
    const result_path = try c.join(&.{ d.out, case.name, "result.json" });
    // The Anthropic fake answers in the order of the connections. When a request did not get the
    // answer its content asks for (answer ~= want), or the two arms got different answers for
    // request N, the histories differ for that reason alone: the case is void, never "differs".
    if (case.wire == .anthropic and shifted(ref, zig)) {
        counts.void = 1;
        const order_ref = try order_text(c, ref);
        const order_zig = try order_text(c, zig);
        try rows.append(c.arena, try c.arena.print("{s} | - | VOID | answer order | {s} | {s}", .{
            case.name, order_ref, order_zig,
        }));
        const line = try c.arena.print("{s} requests ref={d} zig={d} VOID answer order: ref {s} " ++
            "zig {s}", .{ case.name, ref.len, zig.len, order_ref, order_zig });
        try c.write(result_path, try c.encode(try result_value(c, counts, rows.items, true, line)));
        return;
    }
    var first: ?[]const u8 = null;
    if (ref.len != zig.len) {
        first = try c.arena.print("request count: reference {d}, zig {d}", .{ ref.len, zig.len });
        try rows.append(c.arena, try c.arena.print("{s} | - | DIFFERS | request count | " ++
            "{d} | {d}", .{
            case.name, ref.len, zig.len,
        }));
    }
    for (0..@min(ref.len, zig.len)) |i| {
        const n = i + 1;
        const r = compare(c.arena, ref[i], zig[i], d.approved) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.Regex => return c.fatal(1, "an approved pattern does not compile", .{}),
        };
        counts.compared += 1;
        switch (r.status) {
            .same => counts.same += 1,
            .approved => counts.approved += 1,
            .differs => counts.differs += 1,
        }
        try rows.append(c.arena, try c.arena.print("{s} | {d} | {s} | | |", .{
            case.name, n, r.status.text(),
        }));
        for (r.parts) |p| {
            try rows.append(c.arena, try c.arena.print("{s} | {d} | DIFFERS | {s} | " ++
                "`{s}` | `{s}`", .{
                case.name, n, p.name, p.ref, p.zig,
            }));
            if (first == null) first = try c.arena.print("request {d} {s}: ref `{s}` zig `{s}`", .{
                n, p.name, p.ref, p.zig,
            });
        }
    }
    const bad = ref.len == 0 or first != null;
    const tail = if (first) |f|
        try c.arena.print(" first: {s}", .{f})
    else if (ref.len == 0) " no request" else "";
    const line = try c.arena.print("{s} requests ref={d} zig={d} same={d} approved={d} " ++
        "differs={d}{s}", .{
        case.name,       ref.len,        zig.len, counts.same,
        counts.approved, counts.differs, tail,
    });
    try c.write(result_path, try c.encode(try result_value(c, counts, rows.items, bad, line)));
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
            try output.print_err("payload_parity: {s}\n", .{c.why});
            return c.exit;
        },
        error.OutOfMemory, error.WriteFailed => |e| e,
    };
}

fn run_main(c: *Ctx, args: []const []const u8) Ctx.Error!u8 {
    if (args.len < 4) return c.fatal(2, USAGE, .{});
    var d: Driver = .{
        .c = c,
        .ref_bin = args[1],
        .zig_bin = args[2],
        .fake_provider = args[3],
        .out = if (args.len > 4)
            args[4]
        else
            try c.arena.print("{s}/payload-parity", .{c.environ.get("TMPDIR") orelse "/tmp"}),
        .approved = &.{},
    };
    var one: ?[]const u8 = null;
    var only: []const []const u8 = &.{};
    if (args.len > 5 and std.mem.eql(u8, args[5], "--case")) {
        if (args.len > 6) one = args[6];
    } else if (args.len > 5) {
        only = args[5..];
    }
    const approved_path = CASES ++ "/approved.json";
    const approved_text = (try c.read(approved_path)) orelse
        return c.fatal(1, "no " ++ approved_path, .{});
    const approved = try lua_json.decode(c.arena, approved_text) orelse
        return c.fatal(1, approved_path ++ " is not JSON", .{});
    d.approved = try approved_list(c, approved);

    const names = switch (common.list_sorted(c.arena, c.io, Io.Dir.cwd(), CASES) catch |err|
        return c.fatal(1, "{s}: {t}", .{ CASES, err })) {
        .ok => |list| list,
        .failed => |text| return c.fatal(1, "{s}", .{text}),
    };
    var cases: std.ArrayList(Case) = .empty;
    for (names) |f| {
        if (!std.mem.endsWith(u8, f, ".json") or std.mem.eql(u8, f, "approved.json")) continue;
        const path = try c.join(&.{ CASES, f });
        const text = (try c.read(path)) orelse return c.fatal(1, "no {s}", .{path});
        const value = try lua_json.decode(c.arena, text) orelse
            return c.fatal(1, "{s} is not JSON", .{path});
        const case = try Case.decode(c, path, value);
        try cases.append(c.arena, case);
        if (one) |name| if (std.mem.eql(u8, name, case.name)) {
            try run_case(&d, case);
            return 0;
        };
    }
    if (one) |name| return c.fatal(2, "no case {s}", .{name});
    std.mem.sort(Case, cases.items, {}, case_less);
    return run_all(&d, cases.items, only);
}

fn case_less(_: void, a: Case, b: Case) bool {
    return std.mem.order(u8, a.name, b.name) == .lt;
}

fn listed(only: []const []const u8, name: []const u8) bool {
    if (only.len == 0) return true;
    for (only) |o| if (std.mem.eql(u8, o, name)) return true;
    return false;
}

/// Each case runs in its own child process of this program; the parent keeps the report.
fn run_all(d: *Driver, cases: []const Case, only: []const []const u8) Ctx.Error!u8 {
    const c = d.c;
    var report: std.ArrayList([]const u8) = .empty;
    try report.appendSlice(c.arena, &.{
        "# Payload parity",
        "",
        "case | request | status | part | reference | zig",
        "---|---|---|---|---|---",
    });
    var totals: Counts = .{};
    var bad = false;
    const self = try c.self_path();
    for (cases) |case| {
        if (!listed(only, case.name)) continue;
        try c.remove_tree(try c.join(&.{ d.out, case.name }));
        const child = try common.run(c.arena, c.io, &.{
            self, d.ref_bin, d.zig_bin, d.fake_provider, d.out, "--case", case.name,
        }, .{});
        try c.output.out.writeAll(child.stdout);
        const result_path = try c.join(&.{ d.out, case.name, "result.json" });
        const text = try c.read(result_path) orelse {
            bad = true;
            const failure = child.failure orelse "nil";
            try c.print("{s} no result: {s} {s}\n", .{ case.name, failure, child.stderr });
            try report.append(c.arena, try c.arena.print("{s} | - | FAILED | {s} | |", .{
                case.name, failure,
            }));
            continue;
        };
        const r = try lua_json.decode(c.arena, text) orelse
            return c.fatal(1, "{s} is not JSON", .{result_path});
        try c.print("{s}\n", .{text_of(get(r, "line")) orelse ""});
        for (items_of(get(r, "rows"))) |row| try report.append(c.arena, text_of(row) orelse "");
        totals.compared += int_of(get(r, "compared")) orelse 0;
        totals.same += int_of(get(r, "same")) orelse 0;
        totals.approved += int_of(get(r, "approved")) orelse 0;
        totals.differs += int_of(get(r, "differs")) orelse 0;
        totals.void += int_of(get(r, "void")) orelse 0;
        bad = bad or truthy(get(r, "bad"));
    }
    try report.append(c.arena, "");
    try report.append(c.arena, try c.arena.print(
        "compared {d}, same {d}, approved {d}, differs {d}, void cases {d}",
        .{ totals.compared, totals.same, totals.approved, totals.differs, totals.void },
    ));
    try c.write(try c.join(&.{ d.out, "report.md" }), try lines_text(c, report.items));
    try c.print("{s}\n", .{report.items[report.items.len - 1]});
    return if (bad) 1 else 0;
}

// ---- Tests: the rows of the script's --self-test, then the parts and the fake.

test {
    _ = anthropic_fake;
}

/// A request as the self-test built it: its Content-Length (or an override) and its body
/// normalised with no literals.
fn norm_req(arena: std.mem.Allocator, raw_body: []const u8, cl_override: ?usize) !Request {
    const head = try arena.alloc([]const u8, 2);
    head[0] = "POST /v1/messages HTTP/1.1";
    head[1] = try arena.print("Content-Length: {d}", .{cl_override orelse raw_body.len});
    return .{ .head = head, .raw_len = raw_body.len, .body = try normalise(arena, raw_body, &.{}) };
}

test "payload parity normalises volatile timings as the self-test did" {
    // no reference test: build tool moved from tools/payload_parity.lua; these are the rows of
    // its self_test (base 95ab4285, lines 316-325) with the same strings.
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const rows = [_][2][]const u8{
        .{ "[exit 0 · 4 ms]", "[exit 0 · <ELAPSED>]" },
        .{ "[exit 0 · 103 ms]", "[exit 0 · <ELAPSED>]" },
        .{
            "1 turns, 105 tokens, 0 s active; answer cost",
            "1 turns, 105 tokens, <ACTIVE> active; answer cost",
        },
        .{
            "1 turns, 105 tokens, 12 s active; answer cost",
            "1 turns, 105 tokens, <ACTIVE> active; answer cost",
        },
        .{
            "500 ms active, 5 min active, 1 h 5 min active, 2 d active",
            "<ACTIVE> active, <ACTIVE> active, <ACTIVE> active, <ACTIVE> active",
        },
        .{
            "short sentences, active verbs, 1 active item",
            "short sentences, active verbs, 1 active item",
        },
    };
    for (rows) |row| try std.testing.expectEqualStrings(row[1], try normalise(arena, row[0], &.{}));
}

test "payload parity explains Content-Length deltas as the self-test did" {
    // no reference test: build tool moved from tools/payload_parity.lua; these are the compare
    // rows of its self_test (base 95ab4285, lines 326-386) with the same bodies.
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const hint = [_]Approved{
        .{ .id = "hint", .pattern = "a(?: extra)? b", .content_length = true },
    };
    const elapsed_ref = "{\"text\":\"hi\\n[exit 0 · 4 ms]\"}";
    const elapsed_zig = "{\"text\":\"hi\\n[exit 0 · 10 ms]\"}";

    // Pure normalisation Content-Length delta (elapsed ms digit count).
    var r = try compare(
        arena,
        try norm_req(arena, elapsed_ref, null),
        try norm_req(arena, elapsed_zig, null),
        &.{},
    );
    try std.testing.expectEqual(Status.same, r.status);
    try std.testing.expectEqual(0, r.parts.len);
    // Pure normalisation Content-Length delta (active seconds digit count).
    r = try compare(
        arena,
        try norm_req(arena, "{\"text\":\"0 s active; done\"}", null),
        try norm_req(arena, "{\"text\":\"12 s active; done\"}", null),
        &.{},
    );
    try std.testing.expectEqual(Status.same, r.status);
    try std.testing.expectEqual(0, r.parts.len);
    // Combined approved pattern + normalised elapsed delta (a4 request 6 shape).
    r = try compare(
        arena,
        try norm_req(arena, "{\"text\":\"a b [exit 0 · 4 ms]\"}", null),
        try norm_req(arena, "{\"text\":\"a extra b [exit 0 · 10 ms]\"}", null),
        &hint,
    );
    try std.testing.expectEqual(Status.approved, r.status);
    try std.testing.expectEqual(0, r.parts.len);
    // Negative: unexplained Content-Length header mismatch still fails.
    r = try compare(
        arena,
        try norm_req(arena, elapsed_ref, null),
        try norm_req(arena, elapsed_zig, 999),
        &.{},
    );
    try std.testing.expectEqual(Status.differs, r.status);
    try std.testing.expectEqual(1, r.parts.len);
    try std.testing.expectEqualStrings("header content-length", r.parts[0].name);
    // Negative: unexplained body byte difference still fails both body and Content-Length.
    r = try compare(
        arena,
        try norm_req(arena, elapsed_ref, null),
        try norm_req(arena, "{\"text\":\"hi!\\n[exit 0 · 10 ms]\"}", null),
        &.{},
    );
    try std.testing.expectEqual(Status.differs, r.status);
    try std.testing.expect(r.parts.len >= 2);
    try std.testing.expectEqualStrings("header content-length", r.parts[0].name);
    // Negative: lying Content-Length matching ref's number despite differing raw_len still fails.
    const ref = try norm_req(arena, elapsed_ref, null);
    r = try compare(arena, ref, try norm_req(arena, elapsed_zig, ref.raw_len), &.{});
    try std.testing.expectEqual(Status.differs, r.status);
    try std.testing.expectEqual(1, r.parts.len);
    try std.testing.expectEqualStrings("header content-length", r.parts[0].name);
    // Negative: approved + timing delta plus one unexplained extra byte still fails.
    r = try compare(
        arena,
        try norm_req(arena, "{\"text\":\"a b [exit 0 · 4 ms]\"}", null),
        try norm_req(arena, "{\"text\":\"a extra b! [exit 0 · 10 ms]\"}", null),
        &hint,
    );
    try std.testing.expectEqual(Status.differs, r.status);
    try std.testing.expect(r.parts.len >= 2);
    try std.testing.expectEqualStrings("header content-length", r.parts[0].name);
}
