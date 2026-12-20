//! A live conformance probe of the installed, signed-in agent backends: Claude Code and
//! Antigravity `agy`.
//!
//!   zig build backend_conformance -- [--claude-only | --agy-only] [--keep-tmp]
//!
//! Opt-in: it calls each installed product with its smallest model and level (Claude haiku at
//! low effort, agy low) in a private folder under /tmp that it removes at the end. It never
//! writes ~/.claude, ~/.gemini or ~/.codex.
//!
//! Checks:
//!   1. The tool surface is the descriptor `tool_name` plus its `inert_tools` (no write or shell
//!      built-ins).
//!   2. The product token overhead stays in the budgets of spec 3.6 rule 8 (at most 1,200 for
//!      Claude, at most 2,600 for agy).
//!   3. The start-to-ready and turn times (spec section 4), and no permission prompt for a
//!      codemode call.
//!   4. `agy` 1.5 or later accepts clientInfo {"name":"ymir", "version":...}.
const std = @import("std");
const Io = std.Io;
const common = @import("gate/common.zig");
const host_link = @import("host_link.zig");
const safe_root = @import("safe_root");
const lua_json = @import("lua_json.zig");
const Value = std.json.Value;
const get = host_link.get;
const text_of = host_link.text;
const same = host_link.same;
const encode = lua_json.encode;
const decode = lua_json.decode;

const USAGE = "usage: zig build backend_conformance -- [--claude-only|--agy-only] [--agy-payload-bytes N] [--keep-tmp]\n";

const Semver = [3]u32;
const CLAUDE_MIN: Semver = .{ 2, 1, 332 };
const AGY_MIN: Semver = .{ 1, 5, 20 };
const CLAUDE_OVERHEAD_BUDGET = 1200;
const AGY_OVERHEAD_BUDGET = 2600;
const CLAUDE_TOOL_NAME = "mcp__ymir__codemode";
const AGY_TOOL_NAME = "mcp_ymir_codemode";
const AGY_INERT = [_][]const u8{ "manage_task", "list_resources", "read_resource" };
const VERSION_SECONDS = 10;
const LINE_MS = 60000;
const STDERR_SHOWN = 400;
const STDERR_KEPT = 64 << 10;
/// The most stdout lines that one product run may print; more ends the read as the end does.
const LINES_MAX = 100_000;
const READ_MS_MIN = 100;

/// A minimal JSON-RPC 2.0 MCP stdio responder with the one tool `codemode`. The temporary MCP
/// config passes it inline to `/bin/sh -c`, so it answers line by line on stdio.
const MCP_STDIO_LOOP =
    \\log="$1"
    \\payload_file="$2"
    \\while IFS= read -r line; do
    \\  [ -z "$line" ] && continue
    \\  id=$(printf '%s\n' "$line" | /usr/bin/sed -En
++
    \\ 's/.*"id"[[:space:]]*:[[:space:]]*("[^"]*"|[0-9]+).*/\1/p')
    \\  [ -z "$id" ] && continue
    \\  case "$line" in
    \\    *'"method":"initialize"'*|*'"method": "initialize"'*)
    \\      pv=$(printf '%s\n' "$line" | /usr/bin/sed -En
++
    \\ 's/.*"protocolVersion"[[:space:]]*:[[:space:]]*"([^"]*)".*/\1/p')
    \\      [ -z "$pv" ] && pv="2025-06-18"
    \\      printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":"%s",
++
    \\"capabilities":{"tools":{}},"serverInfo":{"name":"ymir",
++
    \\"version":"0.1.0-dev"}}}\n' "$id" "$pv"
    \\      ;;
    \\    *'"method":"ping"'*|*'"method": "ping"'*)
    \\      printf '{"jsonrpc":"2.0","id":%s,"result":{}}\n' "$id"
    \\      ;;
    \\    *'"method":"tools/list"'*|*'"method": "tools/list"'*)
    \\      printf '{"jsonrpc":"2.0","id":%s,"result":{"tools":[{"name":"codemode",
++
    \\"description":"Run a Lua 5.4 script inside Ymir.","inputSchema":{"type":"object",
++
    \\"properties":{"code":{"type":"string","description":"Lua 5.4 code."}},
++
    \\"required":["code"]}}]}}\n' "$id"
    \\      ;;
    \\    *'"method":"tools/call"'*|*'"method": "tools/call"'*)
    \\      [ -n "$log" ] && printf 'call\n' >> "$log"
    \\      if [ -n "$payload_file" ] && [ -f "$payload_file" ]; then
    \\        printf '{"jsonrpc":"2.0","id":%s,"result":{"content":[{"type":"text","text":"' "$id"
    \\        /bin/cat "$payload_file"
    \\        printf '"}],"isError":false}}\n'
    \\      else
    \\        printf '{"jsonrpc":"2.0","id":%s,"result":
++
    \\{"content":[{"type":"text","text":"probe_ok"}],"isError":false}}\n' "$id"
    \\      fi
    \\      ;;
    \\    *)
    \\      printf '{"jsonrpc":"2.0","id":%s,"error":{"code":-32601,
++
    \\"message":"Method not found"}}\n' "$id"
    \\      ;;
    \\  esac
    \\done
++ "\n";

/// Feeds the JSON-RPC lines of queue/in.0, in.1, ... in order into the stdin of `agy acp`.
const AGY_FEEDER =
    \\q="$1"; shift
    \\(
    \\  i=0
    \\  while true; do
    \\    f="$q/in.$i"
    \\    while [ ! -f "$f" ]; do
    \\      [ -f "$q/done" ] && exit 0
    \\      /bin/sleep 0.01
    \\    done
    \\    /bin/cat "$f"
    \\    i=$((i + 1))
    \\  done
    \\) | exec "$@"
++ "\n";

const AGY_AGENT =
    \\---
    \\name: ymir
    \\description: Ymir's agent, every action goes through Ymir's codemode MCP tool.
    \\tools: []
    \\subagent: false
    \\mainAgent: true
    \\---
    \\# System Prompt
    \\You are a concise assistant. Reply briefly.
++ "\n";

const CLAUDE_DROP = [_][]const u8{
    "ANTHROPIC_API_KEY",
    "ANTHROPIC_AUTH_TOKEN",
    "ANTHROPIC_BASE_URL",
    "CLAUDE_CONFIG_DIR",
    "CLAUDE_CODE_USE_BEDROCK",
    "CLAUDE_CODE_USE_VERTEX",
    "TMPDIR",
};

const AGY_DROP = [_][]const u8{
    "GEMINI_API_KEY",
    "GOOGLE_API_KEY",
    "GOOGLE_APPLICATION_CREDENTIALS",
    "GCLOUD_PROJECT",
    "CLOUDSDK_CORE_PROJECT",
    "GEMINI_HOME",
    "BROWSER",
    "TMPDIR",
    "PYTHONUNBUFFERED",
    "ANTIGRAVITY_HARNESS_PATH",
};

const EnvPair = struct { name: []const u8, value: []const u8 };

const Config = struct {
    claude: bool = true,
    agy: bool = true,
    keep_tmp: bool = false,
    agy_payload_bytes: u32 = 0,
};

const Front = union(enum) { exit: u8, run: Config };

/// The arguments, in order: help prints the usage, an unknown one exits 2.
fn front(args: []const []const u8, output: common.Output) Io.Writer.Error!Front {
    var config: Config = .{};
    var i: usize = @min(args.len, 1);
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--claude-only")) {
            config.agy = false;
        } else if (std.mem.eql(u8, a, "--agy-only")) {
            config.claude = false;
        } else if (std.mem.eql(u8, a, "--keep-tmp")) {
            config.keep_tmp = true;
        } else if (std.mem.eql(u8, a, "--agy-payload-bytes")) {
            i += 1;
            if (i >= args.len) {
                try output.print_err("backend_conformance: --agy-payload-bytes needs N\n", .{});
                return .{ .exit = 2 };
            }
            config.agy_payload_bytes = std.fmt.parseInt(u32, args[i], 10) catch {
                try output.print_err("backend_conformance: invalid --agy-payload-bytes: {s}\n", .{args[i]});
                return .{ .exit = 2 };
            };
        } else if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
            try output.print("{s}", .{USAGE});
            return .{ .exit = 0 };
        } else {
            try output.print_err("backend_conformance: unknown argument: {s}\n", .{a});
            return .{ .exit = 2 };
        }
    }
    return .{ .run = config };
}

/// The digits at s[at..], or null.
fn digits_at(s: []const u8, at: usize) ?[]const u8 {
    var end = at;
    while (end < s.len and std.ascii.isDigit(s[end])) end += 1;
    if (end == at) return null;
    return s[at..end];
}

/// The first "N.N.N" in text, as the pattern (%d+)%.(%d+)%.(%d+) finds it.
fn parse_semver(text: []const u8) ?Semver {
    for (0..text.len) |start| {
        var at = start;
        var v: Semver = undefined;
        for (&v, 0..) |*part, i| {
            if (i > 0) {
                if (at >= text.len or text[at] != '.') break;
                at += 1;
            }
            const d = digits_at(text, at) orelse break;
            part.* = std.fmt.parseInt(u32, d, 10) catch break;
            at += d.len;
        } else return v;
    }
    return null;
}

fn semver_ge(a: Semver, b: Semver) bool {
    if (a[0] != b[0]) return a[0] > b[0];
    if (a[1] != b[1]) return a[1] > b[1];
    return a[2] >= b[2];
}

/// folder as a path relative to home, for `agy --gemini-dir`.
fn folder_rel_home(
    arena: std.mem.Allocator,
    home: []const u8,
    folder: []const u8,
) error{OutOfMemory}![]const u8 {
    const ch = std.mem.trimEnd(u8, home, "/");
    const cf = std.mem.trimEnd(u8, folder, "/");
    if (std.mem.eql(u8, cf, ch)) return ".";
    if (cf.len > ch.len and std.mem.startsWith(u8, cf, ch) and cf[ch.len] == '/') {
        return cf[ch.len + 1 ..];
    }
    const up = std.mem.countScalar(u8, ch, '/');
    var out: std.ArrayList(u8) = .empty;
    for (0..up) |_| try out.appendSlice(arena, "../");
    try out.appendSlice(arena, std.mem.trimStart(u8, cf, "/"));
    return out.items;
}

fn has_prefix(name: []const u8, prefixes: []const []const u8) bool {
    for (prefixes) |p| {
        if (std.mem.startsWith(u8, name, p)) return true;
    }
    return false;
}

fn listed(name: []const u8, names: []const []const u8) bool {
    for (names) |n| {
        if (std.mem.eql(u8, name, n)) return true;
    }
    return false;
}

/// `/usr/bin/env -i` with this environment less the dropped names, then the set names.
fn clean_env_argv(
    arena: std.mem.Allocator,
    env: []const EnvPair,
    drop_exact: []const []const u8,
    drop_prefix: []const []const u8,
    set: []const EnvPair,
) error{OutOfMemory}![]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ "/usr/bin/env", "-i" });
    for (env) |pair| {
        if (pair.name.len == 0) continue;
        if (listed(pair.name, drop_exact) or has_prefix(pair.name, drop_prefix)) continue;
        var dropped = false;
        for (set) |s| dropped = dropped or std.mem.eql(u8, s.name, pair.name);
        if (dropped) continue;
        try argv.append(arena, try arena.print("{s}={s}", .{ pair.name, pair.value }));
    }
    for (set) |s| try argv.append(arena, try arena.print("{s}={s}", .{ s.name, s.value }));
    return argv.items;
}

/// A number read from JSON: an integer stays an integer, as in the script library.
const Num = union(enum) {
    integer: i64,
    float: f64,

    fn of(value: ?Value) ?Num {
        const v = value orelse return null;
        return switch (v) {
            .integer => |i| .{ .integer = i },
            .float => |f| .{ .float = f },
            .number_string => |s| .{ .float = std.fmt.parseFloat(f64, s) catch return null },
            else => null,
        };
    }

    fn float_of(n: Num) f64 {
        return switch (n) {
            .integer => |i| @floatFromInt(i),
            .float => |f| f,
        };
    }

    fn add(a: Num, b: Num) Num {
        if (a == .integer and b == .integer) return .{ .integer = a.integer +% b.integer };
        return .{ .float = a.float_of() + b.float_of() };
    }

    fn text(n: Num, arena: std.mem.Allocator) error{OutOfMemory}![]const u8 {
        return switch (n) {
            .integer => |i| arena.print("{d}", .{i}),
            .float => |f| lua_float_text(arena, f),
        };
    }
};

/// tostring of a float: "%.14g", with ".0" when it looks like an integer.
fn lua_float_text(arena: std.mem.Allocator, f: f64) error{OutOfMemory}![]const u8 {
    if (std.math.isNan(f)) return if (std.math.signbit(f)) "-nan" else "nan";
    if (std.math.isInf(f)) return if (f < 0) "-inf" else "inf";
    if (@floor(f) == f and @abs(f) < 1e14) {
        if (f == 0 and std.math.signbit(f)) return "-0.0";
        return arena.print("{d}.0", .{@as(i64, @intFromFloat(f))});
    }
    var buffer: [64]u8 = undefined;
    const sci = std.mem.print(&buffer, "{e:.13}", .{f}) catch unreachable;
    const e_at = std.mem.findScalar(u8, sci, 'e').?;
    const exp = std.fmt.parseInt(i32, sci[e_at + 1 ..], 10) catch unreachable;
    if (exp < -4 or exp >= 14) {
        const mantissa = strip_zeros(sci[0..e_at]);
        const sign: u8 = if (exp < 0) '-' else '+';
        return arena.print("{s}e{c}{d:0>2}", .{ mantissa, sign, @abs(exp) });
    }
    const decimals: usize = @intCast(13 - exp);
    const fixed = try arena.print("{[v]d:.[p]}", .{ .v = f, .p = decimals });
    return strip_zeros(fixed);
}

/// A decimal text without the zeros after its point, and without the point then.
fn strip_zeros(s: []const u8) []const u8 {
    if (std.mem.findScalar(u8, s, '.') == null) return s;
    return std.mem.trimEnd(u8, std.mem.trimEnd(u8, s, "0"), ".");
}

/// tostring of a decoded value. A table has no stable address text: it prints "table".
fn lua_tostring(arena: std.mem.Allocator, value: ?Value) error{OutOfMemory}![]const u8 {
    const v = value orelse return "nil";
    return switch (v) {
        .null, .array, .object => "table",
        .bool => |b| if (b) "true" else "false",
        .integer, .float, .number_string => (Num.of(v) orelse return "nil").text(arena),
        .string => |s| s,
    };
}

/// Lua truth: everything but nil and false. A JSON null decodes to a table, so it is true.
fn truthy(value: ?Value) bool {
    const v = value orelse return false;
    return !(v == .bool and !v.bool);
}

/// A table in the script library: an object, an array, or a JSON null.
fn is_table(value: ?Value) bool {
    const v = value orelse return false;
    return v == .object or v == .array or v == .null;
}

/// The usage tokens of a turn: the input, the cache writes and the cache reads.
fn usage_tokens(usage: ?Value, input_name: []const u8) Num {
    var sum: Num = Num.of(get(usage, input_name)) orelse .{ .integer = 0 };
    for ([_][]const u8{ "cache_creation_input_tokens", "cache_read_input_tokens" }) |name| {
        sum = sum.add(Num.of(get(usage, name)) orelse .{ .integer = 0 });
    }
    return sum;
}

fn ms_since(io: Io, start: Io.Timestamp) f64 {
    const ns: f64 = @floatFromInt(start.untilNow(io, .awake).nanoseconds);
    return ns / std.time.ns_per_ms;
}

fn end_text(arena: std.mem.Allocator, end: ?host_link.End) error{OutOfMemory}![]const u8 {
    const e = end orelse return "timeout";
    return switch (e) {
        .exited => |code| arena.print("{d}", .{code}),
        .signal => |signal| arena.print("ended by signal {d}", .{signal}),
    };
}

/// Each run of Lua's %s characters as one space.
fn collapse_space(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var in_space = false;
    for (text) |ch| {
        if (common.is_space(ch)) {
            if (!in_space) try out.append(arena, ' ');
            in_space = true;
        } else {
            try out.append(arena, ch);
            in_space = false;
        }
    }
    return out.items;
}

fn semver_text(arena: std.mem.Allocator, v: Semver) error{OutOfMemory}![]const u8 {
    return arena.print("{d}.{d}.{d}", .{ v[0], v[1], v[2] });
}

fn is_file(io: Io, path: []const u8) bool {
    const stat = Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return stat.kind != .directory;
}

/// The first file `name` in the folders of PATH.
fn which(
    arena: std.mem.Allocator,
    io: Io,
    path_env: []const u8,
    name: []const u8,
) error{OutOfMemory}!?[]const u8 {
    var it = std.mem.splitScalar(u8, path_env, ':');
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        const candidate = try common.join(arena, &.{ dir, name });
        if (is_file(io, candidate)) return candidate;
    }
    return null;
}

/// The MCP config of a product: the stdio loop with its call log and optional payload file.
fn mcp_config(
    arena: std.mem.Allocator,
    call_log: []const u8,
    payload_file: []const u8,
    agy: bool,
) error{OutOfMemory}![]u8 {
    const tail = if (agy)
        ",\"timeoutSeconds\":-1,\"tools\":{\"codemode\":{\"eager\":true}}"
    else
        "";
    return arena.print(
        "{{\"mcpServers\":{{\"ymir\":{{\"args\":[\"-c\",{f},\"_\",{f},{f}]," ++
            "\"command\":\"/bin/sh\"{s}}}}}}}",
        .{
            std.json.fmt(MCP_STDIO_LOOP, .{}),
            std.json.fmt(call_log, .{}),
            std.json.fmt(payload_file, .{}),
            tail,
        },
    );
}

/// One user message in the stream-json input of Claude Code.
fn claude_prompt(arena: std.mem.Allocator, prompt: []const u8) error{OutOfMemory}![]u8 {
    return arena.print(
        "{{\"message\":{{\"content\":[{{\"text\":{f},\"type\":\"text\"}}]," ++
            "\"role\":\"user\"}},\"type\":\"user\"}}\n",
        .{std.json.fmt(prompt, .{})},
    );
}

const ClaudeEvent = enum { system, control_request, stream_event, result, user };

fn claude_event(ev: Value) ?ClaudeEvent {
    return std.meta.stringToEnum(ClaudeEvent, text_of(get(ev, "type")) orelse return null);
}

fn is_permission_request(ev: Value) bool {
    return same(text_of(get(get(ev, "request"), "subtype")), "can_use_tool");
}

/// What the first Claude Code run showed.
const ClaudeRun = struct {
    init_ms: ?f64 = null,
    tools_seen: ?Value = null,
    mcp_connected: bool = false,
    mcp_servers: ?Value = null,
    permission_prompts: u32 = 0,
    overhead: ?Num = null,
    result_text: ?Value = null,
    result_err: ?[]const u8 = null,
    ttft_ms: ?Value = null,
    duration_ms: ?Value = null,
    total_ms: f64 = 0,
    end: ?host_link.End = null,
    stderr: []const u8 = "",
};

const AgyMethod = enum { @"session/request_permission", @"session/update" };
const AgyUpdate = enum { agent_message_chunk, usage_update, tool_call };

/// The answer to one request, or why it did not come; both are null on an empty result.
const Reply = struct { result: ?Value, err: ?[]const u8 };

const Probe = struct {
    arena: std.mem.Allocator,
    io: Io,
    out: common.Output,
    env: []const EnvPair,
    path_env: []const u8,
    home: []const u8,
    tmp_root: []const u8,
    work_dir: []const u8,
    why: []const u8 = "",

    const Error = error{ OutOfMemory, Failed, WriteFailed };

    fn fail(c: *Probe, comptime format: []const u8, args: anytype) Error {
        c.why = c.arena.print(format, args) catch "out of memory";
        return error.Failed;
    }

    fn print(c: *Probe, comptime format: []const u8, args: anytype) Error!void {
        try c.out.print(format, args);
    }

    fn mkdir(c: *Probe, path: []const u8) Error!void {
        Io.Dir.cwd().createDirPath(c.io, path) catch |err| {
            return c.fail("mkdir {s}: {s}", .{ path, @errorName(err) });
        };
    }

    fn write(c: *Probe, path: []const u8, data: []const u8) Error!void {
        Io.Dir.cwd().writeFile(c.io, .{ .sub_path = path, .data = data }) catch |err| {
            return c.fail("write {s}: {s}", .{ path, @errorName(err) });
        };
    }

    fn join(c: *Probe, parts: []const []const u8) Error![]const u8 {
        return common.join(c.arena, parts);
    }

    /// The version of exe when it is at least min; else null after a FAIL line.
    fn version(c: *Probe, exe: []const u8, product: []const u8, min: Semver) Error!?Semver {
        const vr = try common.run(c.arena, c.io, &.{ exe, "--version" }, .{
            .timeout_seconds = VERSION_SECONDS,
        });
        const both = try c.arena.print("{s} {s}", .{ vr.stdout, vr.stderr });
        const ver = parse_semver(both) orelse {
            const shown = if (vr.started) vr.stdout else "nil";
            try c.print("FAIL: could not parse {s} --version: {s}\n", .{ product, shown });
            return null;
        };
        const ver_text = try semver_text(c.arena, ver);
        try c.print("binary: {s} (version {s})\n", .{ exe, ver_text });
        if (!semver_ge(ver, min)) {
            const min_text = try semver_text(c.arena, min);
            try c.print("FAIL: version {s} < min {s}\n", .{ ver_text, min_text });
            return null;
        }
        return ver;
    }

    /// Starts a product; null after a FAIL line when it does not start.
    fn spawn(
        c: *Probe,
        argv: []const []const u8,
        stdin: ?[]const u8,
        stderr_path: []const u8,
        product: []const u8,
    ) Error!?host_link.Proc {
        const home_dir = try c.join(&.{ c.tmp_root, "home" });
        const tmp_dir = try c.join(&.{ c.tmp_root, "tmp" });
        const state_dir = try c.join(&.{ c.tmp_root, "state" });
        try c.mkdir(home_dir);
        try c.mkdir(tmp_dir);
        try c.mkdir(state_dir);
        return host_link.Proc.spawn(c.arena, c.io, argv, .{
            .cwd = c.work_dir,
            .stderr_path = stderr_path,
            .env = .{
                .root = c.tmp_root,
                .home = home_dir,
                .tmp = tmp_dir,
                .state_dir = state_dir,
                .path = if (c.path_env.len > 0) c.path_env else safe_root.DEFAULT_PATH,
            },
            .stdin = stdin,
        }) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => {
                try c.print("FAIL: spawn {s}: {s}\n", .{ product, @errorName(err) });
                return null;
            },
        };
    }

    /// The next decoded stdout line, or null at the end, at a timeout or at the line limit.
    fn next_line(c: *Probe, h: *host_link.Proc, lines: *u32, timeout_ms: u32) Error!?Value {
        while (lines.* < LINES_MAX) {
            lines.* += 1;
            const result = h.read_line(c.io, timeout_ms) catch return null;
            switch (result) {
                .line => |line| return try decode(c.arena, line) orelse continue,
                .timeout, .closed => return null,
            }
        }
        return null;
    }

    fn claude_run(c: *Probe, argv: []const []const u8, dir: []const u8) Error!?ClaudeRun {
        const prompt = try claude_prompt(c.arena, "Reply with just OK.");
        const err_path = try c.join(&.{ dir, "stderr_a.txt" });
        const t0: Io.Timestamp = .now(c.io, .awake);
        var h = try c.spawn(argv, prompt, err_path, "claude") orelse return null;
        defer h.kill();
        var r: ClaudeRun = .{};
        var lines: u32 = 0;
        while (try c.next_line(&h, &lines, LINE_MS)) |ev| {
            const kind = claude_event(ev) orelse continue;
            switch (kind) {
                .system => if (same(text_of(get(ev, "subtype")), "init")) {
                    r.init_ms = ms_since(c.io, t0);
                    r.tools_seen = get(ev, "tools");
                    r.mcp_servers = get(ev, "mcp_servers");
                    if (r.mcp_servers) |servers| if (servers == .array) {
                        for (servers.array.items) |srv| {
                            if (same(text_of(get(srv, "name")), "ymir") and
                                same(text_of(get(srv, "status")), "connected"))
                            {
                                r.mcp_connected = true;
                            }
                        }
                    };
                },
                .control_request => if (is_permission_request(ev)) {
                    r.permission_prompts += 1;
                },
                .stream_event => {
                    const event = get(ev, "event");
                    if (is_table(event) and same(text_of(get(event, "type")), "message_start")) {
                        if (!truthy(r.ttft_ms) and truthy(get(ev, "ttft_ms"))) {
                            r.ttft_ms = get(ev, "ttft_ms");
                        }
                        const usage = get(get(event, "message"), "usage");
                        if (r.overhead == null and is_table(usage)) {
                            r.overhead = usage_tokens(usage, "input_tokens");
                        }
                    }
                },
                .result => {
                    r.result_text = get(ev, "result");
                    if (truthy(get(ev, "is_error"))) {
                        const why = if (truthy(get(ev, "result")))
                            get(ev, "result")
                        else
                            get(ev, "subtype");
                        r.result_err = try lua_tostring(c.arena, why);
                    }
                    r.duration_ms = get(ev, "duration_ms");
                    if (r.overhead == null and is_table(get(ev, "usage"))) {
                        r.overhead = usage_tokens(get(ev, "usage"), "input_tokens");
                    }
                },
                .user => {},
            }
        }
        r.total_ms = ms_since(c.io, t0);
        r.end = h.wait(c.io, 5000);
        r.stderr = h.stderr_text(c.arena, c.io, STDERR_KEPT);
        return r;
    }

    /// The second Claude Code run: one codemode call.
    fn claude_call(
        c: *Probe,
        argv: []const []const u8,
        dir: []const u8,
        perms: *u32,
        saw_tool_result: *bool,
    ) Error!f64 {
        const prompt = try claude_prompt(
            c.arena,
            "Call mcp__ymir__codemode once with code 'return 1', then reply OK.",
        );
        const err_path = try c.join(&.{ dir, "stderr_b.txt" });
        const t1: Io.Timestamp = .now(c.io, .awake);
        var h = try c.spawn(argv, prompt, err_path, "claude") orelse
            return c.fail("spawn claude failed", .{});
        defer h.kill();
        var lines: u32 = 0;
        while (try c.next_line(&h, &lines, LINE_MS)) |ev| {
            const kind = claude_event(ev) orelse continue;
            switch (kind) {
                .control_request => if (is_permission_request(ev)) {
                    perms.* += 1;
                },
                .user => if (get(ev, "tool_use_result") != null) {
                    saw_tool_result.* = true;
                },
                .system, .stream_event, .result => {},
            }
        }
        const total_ms = ms_since(c.io, t1);
        _ = h.wait(c.io, 5000);
        return total_ms;
    }

    fn probe_claude(c: *Probe) Error!bool {
        try c.print("\n=== Claude Code (claude-code) ===\n", .{});
        const exe = try which(c.arena, c.io, c.path_env, "claude") orelse {
            try c.print(
                "SKIP: claude not found on PATH (install and run: claude auth login)\n",
                .{},
            );
            return true;
        };
        _ = try c.version(exe, "claude", CLAUDE_MIN) orelse return false;

        const dir = try c.join(&.{ c.tmp_root, "claude" });
        const ctmp = try c.join(&.{ dir, "tmp" });
        const call_log = try c.join(&.{ dir, "mcp_calls.log" });
        try c.mkdir(dir);
        try c.mkdir(ctmp);
        const mcp_path = try c.join(&.{ dir, "mcp.json" });
        const sys_path = try c.join(&.{ dir, "system.md" });
        try c.write(mcp_path, try mcp_config(c.arena, call_log, "", false));
        try c.write(sys_path, "You are a concise assistant. Reply briefly.");

        const prefix = try clean_env_argv(c.arena, c.env, &CLAUDE_DROP, &.{"ANTHROPIC_"}, &.{
            .{ .name = "TMPDIR", .value = ctmp },
            .{ .name = "MCP_TOOL_TIMEOUT", .value = "86400000" },
            .{ .name = "MAX_MCP_OUTPUT_TOKENS", .value = "200000" },
            .{ .name = "CLAUDE_CODE_DISABLE_AUTO_MEMORY", .value = "1" },
            .{ .name = "CLAUDE_CODE_DISABLE_CLAUDE_MDS", .value = "1" },
            .{ .name = "DISABLE_TELEMETRY", .value = "1" },
        });
        const argv = try std.mem.concat(c.arena, []const u8, &.{ prefix, &.{
            exe,                        "-p",
            "--input-format",           "stream-json",
            "--output-format",          "stream-json",
            "--verbose",                "--include-partial-messages",
            "--permission-prompt-tool", "stdio",
            "--tools",                  "",
            "--mcp-config",             mcp_path,
            "--strict-mcp-config",      "--setting-sources",
            "",                         "--disable-slash-commands",
            "--system-prompt-file",     sys_path,
            "--allowedTools",           CLAUDE_TOOL_NAME,
            "--model",                  "haiku",
            "--effort",                 "low",
            "--autocompact",            "200000",
        } });

        // Run A: the minimal overhead and the tool surface of the init event.
        const r = try c.claude_run(argv, dir) orelse return false;
        if (r.result_err) |why| {
            try c.print("FAIL: claude returned error: {s}\n", .{why});
            if (r.stderr.len > 0) {
                try c.print("  stderr: {s}\n", .{r.stderr[0..@min(r.stderr.len, STDERR_SHOWN)]});
            }
            return false;
        }
        var bad_tools: std.ArrayList([]const u8) = .empty;
        var ok_tools = false;
        if (r.tools_seen) |seen| {
            var saw_codemode = false;
            if (seen == .array) for (seen.array.items) |t| {
                if (same(text_of(t), CLAUDE_TOOL_NAME)) {
                    saw_codemode = true;
                } else {
                    try bad_tools.append(c.arena, try lua_tostring(c.arena, t));
                }
            };
            ok_tools = saw_codemode and bad_tools.items.len == 0;
        }
        const exit_text = try end_text(c.arena, r.end);
        try c.print(
            "  init_ms: {d:.0} ms, total_ms: {d:.0} ms, ttft_ms: {s}, duration_ms: {s}, " ++
                "exit: {s}\n",
            .{
                r.init_ms orelse -1,
                r.total_ms,
                try lua_tostring(c.arena, r.ttft_ms),
                try lua_tostring(c.arena, r.duration_ms),
                exit_text,
            },
        );
        try c.print("  mcp_servers: {s}\n", .{try c.encode_or_empty(r.mcp_servers)});
        try c.print("  tools_seen: {s}\n", .{try c.encode_or_empty(r.tools_seen)});
        try c.print("  permission_prompts: {d}\n", .{r.permission_prompts});
        try c.print("  overhead_tokens: {s} (budget <= {d})\n", .{
            try c.num_text(r.overhead),
            CLAUDE_OVERHEAD_BUDGET,
        });
        try c.print("  reply: {s}\n", .{try lua_tostring(c.arena, r.result_text)});

        // Run B: one codemode call through MCP with no permission prompt.
        var call_perms: u32 = 0;
        var saw_tool_result = false;
        const call_ms = try c.claude_call(argv, dir, &call_perms, &saw_tool_result);
        const mcp_called = is_file(c.io, call_log);
        try c.print(
            "  codemode call probe: saw_tool_result={}, mcp_called={}, permission_prompts={d}, " ++
                "total_ms={d:.0} ms\n",
            .{ saw_tool_result, mcp_called, call_perms, call_ms },
        );

        const pass = r.mcp_connected and ok_tools and r.permission_prompts == 0 and
            call_perms == 0 and saw_tool_result and mcp_called and
            within(r.overhead, CLAUDE_OVERHEAD_BUDGET);
        if (pass) {
            try c.print("PASS: Claude Code conformance passed\n", .{});
        } else {
            try c.print("FAIL: Claude Code conformance check failed\n", .{});
            try c.report_failure(bad_tools.items, r.overhead, CLAUDE_OVERHEAD_BUDGET);
        }
        return pass;
    }

    fn encode_or_empty(c: *Probe, value: ?Value) Error![]const u8 {
        const v = value orelse return "{}";
        return encode(c.arena, v) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.TooDeep => return c.fail("a JSON value is nested too deep", .{}),
        };
    }

    fn num_text(c: *Probe, n: ?Num) Error![]const u8 {
        const v = n orelse return "nil";
        return v.text(c.arena);
    }

    fn report_failure(
        c: *Probe,
        bad_tools: []const []const u8,
        overhead: ?Num,
        budget: i64,
    ) Error!void {
        if (bad_tools.len > 0) {
            const list = try std.mem.join(c.arena, ", ", bad_tools);
            try c.print("  unexpected tools: {s}\n", .{list});
        }
        if (overhead) |n| if (n.float_of() > @as(f64, @floatFromInt(budget))) {
            try c.print("  overhead {d} exceeds budget {d}\n", .{
                @as(i64, @intFromFloat(n.float_of())),
                budget,
            });
        };
    }

    fn build_payload(arena: std.mem.Allocator, target_bytes: u32) error{OutOfMemory}![]u8 {
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(arena, "HEAD_TOK_1111\\n");
        var line_no: u32 = 1;
        var mid_written = false;
        while (out.items.len + 80 < target_bytes) : (line_no += 1) {
            if (!mid_written and out.items.len >= target_bytes / 2) {
                try out.appendSlice(arena, "MID_TOK_5555\\n");
                mid_written = true;
            }
            const row = try arena.print(
                "row_{d:0>4}_abcdefghijklmnopqrstuvwxyz0123456789abcdefghijkl\\n",
                .{line_no},
            );
            try out.appendSlice(arena, row);
        }
        try out.appendSlice(arena, "TAIL_TOK_9999");
        return out.items;
    }

    fn probe_agy(c: *Probe, payload_bytes: u32) Error!bool {
        try c.print("\n=== Antigravity (antigravity / agy) ===\n", .{});
        var exe: ?[]const u8 = null;
        if (c.home.len > 0) {
            const fixed = try c.join(&.{ c.home, ".local/bin/agy" });
            if (is_file(c.io, fixed)) exe = fixed;
        }
        if (exe == null) exe = try which(c.arena, c.io, c.path_env, "agy");
        const bin = exe orelse {
            try c.print(
                "SKIP: agy not found (install and run `agy` once and sign in with Google)\n",
                .{},
            );
            return true;
        };
        _ = try c.version(bin, "agy", AGY_MIN) orelse return false;

        const dir = try c.join(&.{ c.tmp_root, "agy" });
        const atmp = try c.join(&.{ dir, "tmp" });
        const queue_dir = try c.join(&.{ dir, "q" });
        const call_log = try c.join(&.{ dir, "mcp_calls.log" });
        const agents_dir = try c.join(&.{ dir, "config/agents" });
        for ([_][]const u8{ dir, atmp, queue_dir, agents_dir }) |d| try c.mkdir(d);
        var payload_file: []const u8 = "";
        if (payload_bytes > 0) {
            payload_file = try c.join(&.{ dir, "payload.txt" });
            try c.write(payload_file, try build_payload(c.arena, payload_bytes));
        }
        try c.write(try c.join(&.{ agents_dir, "ymir.md" }), AGY_AGENT);
        try c.write(try c.join(&.{ dir, "config/mcp_config.json" }), try mcp_config(
            c.arena,
            call_log,
            payload_file,
            true,
        ));
        const rel_home = try folder_rel_home(c.arena, c.home, dir);
        const prefix = try clean_env_argv(
            c.arena,
            c.env,
            &AGY_DROP,
            &.{ "GOOGLE_CLOUD_", "AGY_ACP_" },
            &.{.{ .name = "TMPDIR", .value = atmp }},
        );
        const argv = try std.mem.concat(c.arena, []const u8, &.{ prefix, &.{
            "/bin/sh",                        "-c",
            AGY_FEEDER,                       "_",
            queue_dir,                        bin,
            "acp",                            "--gemini-dir",
            rel_home,                         "--agent",
            "ymir",                           "--disable-telemetry",
            "--dangerously-skip-permissions", "--include-default-customizations=false",
        } });
        const t0: Io.Timestamp = .now(c.io, .awake);
        const err_path = try c.join(&.{ dir, "stderr.txt" });
        const h = try c.spawn(argv, null, err_path, "agy") orelse return false;
        var a: Agy = .{ .c = c.*, .h = h, .queue_dir = queue_dir };
        defer a.h.kill();
        const pass = try a.run(t0, call_log, payload_bytes);
        c.why = a.c.why;
        return pass;
    }
};

/// True when the overhead is known and within the budget.
fn within(overhead: ?Num, budget: i64) bool {
    const n = overhead orelse return false;
    return n.float_of() <= @as(f64, @floatFromInt(budget));
}

/// One `agy acp` session: requests go through the feeder queue, replies come on stdout.
const Agy = struct {
    c: Probe,
    h: host_link.Proc,
    queue_dir: []const u8,
    send_seq: u32 = 0,
    lines: u32 = 0,
    permission_prompts: u32 = 0,
    bad_tools: std.ArrayList([]const u8) = .empty,
    saw_codemode_call: bool = false,
    usage_used: ?Num = null,

    fn send_raw(a: *Agy, line: []const u8) Probe.Error!void {
        const tmp_path = try a.c.arena.print("{s}/tmp.{d}", .{ a.queue_dir, a.send_seq });
        const in_path = try a.c.arena.print("{s}/in.{d}", .{ a.queue_dir, a.send_seq });
        try a.c.write(tmp_path, try a.c.arena.print("{s}\n", .{line}));
        Io.Dir.cwd().rename(tmp_path, Io.Dir.cwd(), in_path, a.c.io) catch |err| {
            return a.c.fail("rename {s}: {s}", .{ tmp_path, @errorName(err) });
        };
        a.send_seq += 1;
    }

    fn close_stdin(a: *Agy) Probe.Error!void {
        try a.c.write(try a.c.join(&.{ a.queue_dir, "done" }), "1");
    }

    fn read_until(
        a: *Agy,
        target_id: i64,
        reply: ?*std.ArrayList(u8),
        timeout_ms: u32,
    ) Probe.Error!Reply {
        const arena = a.c.arena;
        const start: Io.Timestamp = .now(a.c.io, .awake);
        const limit: f64 = @floatFromInt(timeout_ms);
        while (ms_since(a.c.io, start) < limit) {
            if (a.lines >= LINES_MAX) return .{ .result = null, .err = "eof" };
            a.lines += 1;
            const left = limit - ms_since(a.c.io, start);
            const wait_ms: u32 = @max(READ_MS_MIN, @as(u32, @intFromFloat(@max(left, 0))));
            const result = a.h.read_line(a.c.io, wait_ms) catch
                return .{ .result = null, .err = "eof" };
            const line = switch (result) {
                .line => |line| line,
                .timeout => return .{ .result = null, .err = "timeout" },
                .closed => return .{ .result = null, .err = "closed" },
            };
            const msg = try decode(arena, line) orelse continue;
            const id = Num.of(get(msg, "id"));
            if (id != null and id.?.float_of() == @as(f64, @floatFromInt(target_id))) {
                const e = get(msg, "error");
                if (truthy(e)) {
                    return .{ .result = null, .err = try arena.print("rpc error {s}: {s}", .{
                        try lua_tostring(arena, get(e, "code")),
                        try lua_tostring(arena, get(e, "message")),
                    }) };
                }
                return .{ .result = get(msg, "result"), .err = null };
            }
            const method = std.meta.stringToEnum(
                AgyMethod,
                text_of(get(msg, "method")) orelse continue,
            ) orelse continue;
            switch (method) {
                .@"session/request_permission" => {
                    a.permission_prompts += 1;
                    try a.send_raw(try permission_reply(arena, get(msg, "id")));
                },
                .@"session/update" => if (is_table(get(msg, "params"))) {
                    try a.update(get(get(msg, "params"), "update"), reply);
                },
            }
        }
        return .{ .result = null, .err = "timeout" };
    }

    fn update(a: *Agy, u: ?Value, reply: ?*std.ArrayList(u8)) Probe.Error!void {
        if (!is_table(u)) return;
        const arena = a.c.arena;
        const kind = std.meta.stringToEnum(
            AgyUpdate,
            text_of(get(u, "sessionUpdate")) orelse return,
        ) orelse return;
        switch (kind) {
            .agent_message_chunk => if (reply) |buffer| {
                const t = get(get(u, "content"), "text");
                if (truthy(t)) try buffer.appendSlice(arena, try lua_tostring(arena, t));
            },
            .usage_update => {
                const used = Num.of(get(u, "used"));
                if (a.usage_used == null and used != null and used.?.float_of() > 0) {
                    a.usage_used = used;
                }
            },
            .tool_call => {
                const name = get(u, "name");
                const tname = if (truthy(name)) try lua_tostring(arena, name) else "";
                if (std.mem.eql(u8, tname, AGY_TOOL_NAME)) {
                    a.saw_codemode_call = true;
                } else if (tname.len > 0 and !listed(tname, &AGY_INERT)) {
                    try a.bad_tools.append(arena, tname);
                }
            },
        }
    }

    /// A failed step: the feeder ends, the product is killed, and its stderr is shown.
    fn stop(a: *Agy, step: []const u8, why: ?[]const u8) Probe.Error!bool {
        try a.close_stdin();
        a.h.kill();
        try a.c.print("FAIL: agy {s} failed: {s}\n", .{ step, why orelse "nil" });
        const stderr = a.h.stderr_text(a.c.arena, a.c.io, STDERR_KEPT);
        try a.c.print("  stderr: {s}\n", .{stderr[0..@min(stderr.len, STDERR_SHOWN)]});
        return false;
    }

    fn run(a: *Agy, t0: Io.Timestamp, call_log: []const u8, payload_bytes: u32) Probe.Error!bool {
        const arena = a.c.arena;
        // 1. initialize with clientInfo {"name":"ymir","version":"0.1.0-dev"}.
        try a.send_raw("{\"id\":1,\"jsonrpc\":\"2.0\",\"method\":\"initialize\",\"params\":" ++
            "{\"clientCapabilities\":{\"fs\":{\"readTextFile\":false,\"writeTextFile\":false}," ++
            "\"terminal\":false},\"clientInfo\":{\"name\":\"ymir\",\"version\":\"0.1.0-dev\"}," ++
            "\"protocolVersion\":1}}");
        const init = try a.read_until(1, null, 30000);
        if (init.result == null) return a.stop("initialize", init.err);
        const client_info_ok = true;

        // 2. session/new, with mcpServers as an explicit JSON array.
        try a.send_raw(try arena.print(
            "{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/new\"," ++
                "\"params\":{{\"cwd\":{f},\"mcpServers\":[]}}}}",
            .{std.json.fmt(a.c.work_dir, .{})},
        ));
        const new = try a.read_until(2, null, 30000);
        if (new.result == null or !truthy(get(new.result, "sessionId"))) {
            return a.stop("session/new", new.err);
        }
        const session_id = try a.c.encode_or_empty(get(new.result, "sessionId"));
        const ready_ms = ms_since(a.c.io, t0);
        var level_config: ?[]const u8 = null;
        if (get(new.result, "configOptions")) |options| if (options == .array) {
            for (options.array.items) |opt| {
                const id = text_of(get(opt, "id"));
                if (same(id, "thought_level") or same(id, "thinking_level")) level_config = id;
            }
        };

        // 3. The lowest thinking level, "low".
        if (level_config) |level| {
            try a.send_raw(try arena.print(
                "{{\"id\":3,\"jsonrpc\":\"2.0\",\"method\":\"session/set_config_option\"," ++
                    "\"params\":{{\"configId\":{f},\"sessionId\":{s},\"value\":\"low\"}}}}",
                .{ std.json.fmt(level, .{}), session_id },
            ));
            _ = try a.read_until(3, null, 15000);
        }

        // 4. Turn 1: the overhead check of section 2.2.
        var reply1: std.ArrayList(u8) = .empty;
        const t1: Io.Timestamp = .now(a.c.io, .awake);
        try a.send_raw(try prompt_request(arena, 4, session_id, "Reply with just OK."));
        const p1 = try a.read_until(4, &reply1, 60000);
        const turn1_ms = ms_since(a.c.io, t1);
        if (p1.result == null) return a.stop("prompt 1", p1.err);
        var overhead: ?Num = null;
        const usage = get(p1.result, "usage");
        if (is_table(usage)) {
            overhead = Num.of(get(usage, "inputTokens")) orelse .{ .integer = 0 };
            if (a.usage_used) |used| if (used.float_of() > 0 and
                (overhead.?.float_of() == 0 or used.float_of() < overhead.?.float_of()))
            {
                overhead = used;
            };
        } else if (a.usage_used) |used| {
            overhead = used;
        }

        // 5. Turn 2: one codemode call, no permission prompt, the tool surface.
        var reply2: std.ArrayList(u8) = .empty;
        const t2: Io.Timestamp = .now(a.c.io, .awake);
        const turn2_prompt = if (payload_bytes > 0)
            "Call mcp_ymir_codemode once with code 'return 1'. Then reply ONLY with: (1) every token matching HEAD_TOK_*, MID_TOK_*, or TAIL_TOK_* that you saw in the tool result, and (2) quote any truncation/omission notice verbatim if present (else write 'NO_TRUNCATION')."
        else
            "Call mcp_ymir_codemode once with code 'return 1', then reply with OK.";
        try a.send_raw(try prompt_request(
            arena,
            5,
            session_id,
            turn2_prompt,
        ));
        const p2 = try a.read_until(5, &reply2, 60000);
        const turn2_ms = ms_since(a.c.io, t2);

        try a.close_stdin();
        _ = a.h.wait(a.c.io, 3000);
        a.h.kill();

        const mcp_called = is_file(a.c.io, call_log);
        const usage_text = if (usage) |u| try a.c.encode_or_empty(u) else "nil";
        try a.c.print("  ready_ms: {d:.0} ms, turn1_ms: {d:.0} ms, turn2_ms: {d:.0} ms\n", .{
            ready_ms,
            turn1_ms,
            turn2_ms,
        });
        try a.c.print("  clientInfo ymir accepted: {}\n", .{client_info_ok});
        try a.c.print("  level_config: {s}\n", .{level_config orelse "nil"});
        try a.c.print("  turn1 usage: {s} (usage_update.used={s})\n", .{
            usage_text,
            try a.c.num_text(a.usage_used),
        });
        try a.c.print("  overhead_tokens: {s} (budget <= {d})\n", .{
            try a.c.num_text(overhead),
            AGY_OVERHEAD_BUDGET,
        });
        try a.c.print("  turn1 reply: {s}\n", .{try collapse_space(arena, reply1.items)});
        if (payload_bytes > 0) {
            try a.c.print("  payload_bytes: {d}\n", .{payload_bytes});
            try a.c.print("  turn2 reply: {s}\n", .{try collapse_space(arena, reply2.items)});
        }
        try a.c.print("  turn2 codemode_called: {}, mcp_called: {}, permission_prompts: {d}\n", .{
            a.saw_codemode_call,
            mcp_called,
            a.permission_prompts,
        });
        if (p2.err) |why| try a.c.print("  turn2 error: {s}\n", .{why});

        const pass = client_info_ok and a.saw_codemode_call and mcp_called and
            a.bad_tools.items.len == 0 and a.permission_prompts == 0 and
            within(overhead, AGY_OVERHEAD_BUDGET);
        if (pass) {
            try a.c.print("PASS: Antigravity conformance passed\n", .{});
        } else {
            try a.c.print("FAIL: Antigravity conformance check failed\n", .{});
            try a.c.report_failure(a.bad_tools.items, overhead, AGY_OVERHEAD_BUDGET);
        }
        return pass;
    }
};

/// The reply that cancels a permission request.
fn permission_reply(arena: std.mem.Allocator, id: ?Value) Probe.Error![]const u8 {
    const id_text = if (id) |v| encode(arena, v) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.TooDeep => return error.Failed,
    } else null;
    const head = if (id_text) |t| try arena.print("\"id\":{s},", .{t}) else "";
    return arena.print(
        "{{{s}\"jsonrpc\":\"2.0\",\"result\":{{\"outcome\":{{\"outcome\":\"cancelled\"}}}}}}",
        .{head},
    );
}

fn prompt_request(
    arena: std.mem.Allocator,
    id: u32,
    session_id: []const u8,
    prompt: []const u8,
) error{OutOfMemory}![]const u8 {
    return arena.print(
        "{{\"id\":{d},\"jsonrpc\":\"2.0\",\"method\":\"session/prompt\",\"params\":" ++
            "{{\"prompt\":[{{\"text\":{f},\"type\":\"text\"}}],\"sessionId\":{s}}}}}",
        .{ id, std.json.fmt(prompt, .{}), session_id },
    );
}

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

    const config = switch (try front(args, output)) {
        .exit => |code| return code,
        .run => |config| config,
    };

    // A private folder strictly under /tmp.
    const mk = try common.run(arena, io, &.{
        "/usr/bin/mktemp",
        "-d",
        "/tmp/ymir-backend-conf.XXXXXX",
    }, .{ .timeout_seconds = 10 });
    if (!mk.ok()) {
        try output.print_err(
            "backend_conformance: failed to create temp directory under /tmp\n",
            .{},
        );
        return 1;
    }
    const tmp_root = std.mem.trimEnd(u8, mk.stdout, " \t\r\n\x0b\x0c");
    if (!std.mem.startsWith(u8, tmp_root, "/tmp/")) {
        try output.print_err("error: temp dir must stay strictly under /tmp\n", .{});
        return 1;
    }
    _ = try common.run(arena, io, &.{ "/bin/chmod", "700", tmp_root }, .{ .timeout_seconds = 5 });

    var env: std.ArrayList(EnvPair) = .empty;
    var it = init.environ_map.iterator();
    while (it.next()) |entry| {
        try env.append(arena, .{ .name = entry.key_ptr.*, .value = entry.value_ptr.* });
    }
    var c: Probe = .{
        .arena = arena,
        .io = io,
        .out = output,
        .env = env.items,
        .path_env = init.environ_map.get("PATH") orelse "",
        .home = init.environ_map.get("HOME") orelse "",
        .tmp_root = tmp_root,
        .work_dir = try common.join(arena, &.{ tmp_root, "work" }),
    };
    const pass = probe_all(&c, config) catch |err| switch (err) {
        error.Failed => {
            try cleanup(io, output, tmp_root, config.keep_tmp);
            try output.print_err("error: {s}\n", .{c.why});
            return 1;
        },
        error.OutOfMemory, error.WriteFailed => |e| {
            try cleanup(io, output, tmp_root, config.keep_tmp);
            return e;
        },
    };
    try cleanup(io, output, tmp_root, config.keep_tmp);
    return if (pass) 0 else 1;
}

fn probe_all(c: *Probe, config: Config) Probe.Error!bool {
    try c.mkdir(c.work_dir);
    const ok_claude = !config.claude or try c.probe_claude();
    const ok_agy = !config.agy or try c.probe_agy(config.agy_payload_bytes);
    return ok_claude and ok_agy;
}

fn cleanup(io: Io, output: common.Output, tmp_root: []const u8, keep: bool) Io.Writer.Error!void {
    if (keep) return output.print("kept temp folder: {s}\n", .{tmp_root});
    Io.Dir.cwd().deleteTree(io, tmp_root) catch |err| {
        try output.print_err("backend_conformance: could not remove {s}: {s}\n", .{
            tmp_root,
            @errorName(err),
        });
    };
}

test "backend conformance checks its arguments as the script did" {
    // no reference test: build tool moved from tools/backend_conformance.lua; proof:
    // backend_conformance-lua.txt and backend_conformance-zig.txt in the lane run folder.
    const gpa = std.testing.allocator;
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var err: Io.Writer.Allocating = .init(gpa);
    defer err.deinit();
    const output: common.Output = .{ .out = &out.writer, .err = &err.writer };

    const help = try front(&.{ "x", "--help", "--bogus" }, output);
    try std.testing.expectEqual(Front{ .exit = 0 }, help);
    try std.testing.expectEqualStrings(USAGE, out.written());
    try std.testing.expectEqual(Front{ .exit = 0 }, try front(&.{ "x", "-h" }, output));

    const unknown = try front(&.{ "x", "--claude-only", "--bogus" }, output);
    try std.testing.expectEqual(Front{ .exit = 2 }, unknown);
    try std.testing.expectEqualStrings(
        "backend_conformance: unknown argument: --bogus\n",
        err.written(),
    );

    const all = try front(&.{"x"}, output);
    try std.testing.expectEqual(Front{ .run = .{} }, all);
    const some = try front(&.{ "x", "--claude-only", "--keep-tmp" }, output);
    try std.testing.expectEqual(Front{ .run = .{ .agy = false, .keep_tmp = true } }, some);
    const agy = try front(&.{ "x", "--agy-only" }, output);
    try std.testing.expectEqual(Front{ .run = .{ .claude = false } }, agy);
}

test "backend conformance reads versions and paths as the script did" {
    // no reference test: the rows come from the functions of tools/backend_conformance.lua run
    // on the same inputs (parse_semver, semver_ge, folder_rel_home).
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const semver_rows = [_]struct { []const u8, ?Semver }{
        .{ "2.1.400 (Claude Code)", .{ 2, 1, 400 } },
        .{ "agy version 1.5.20\n", .{ 1, 5, 20 } },
        .{ "v12", null },
        .{ "x1.2.3.4", .{ 1, 2, 3 } },
        .{ "1.2 then 3.4.5", .{ 3, 4, 5 } },
        .{ "10.0.1-beta", .{ 10, 0, 1 } },
    };
    for (semver_rows) |row| try std.testing.expectEqual(row[1], parse_semver(row[0]));

    try std.testing.expect(semver_ge(.{ 2, 1, 332 }, CLAUDE_MIN));
    try std.testing.expect(semver_ge(.{ 3, 0, 0 }, CLAUDE_MIN));
    try std.testing.expect(!semver_ge(.{ 2, 1, 331 }, CLAUDE_MIN));
    try std.testing.expect(!semver_ge(.{ 1, 4, 99 }, AGY_MIN));

    const rel_rows = [_][3][]const u8{
        .{ "/Users/a", "/Users/a", "." },
        .{ "/Users/a/", "/Users/a/b/c/", "b/c" },
        .{ "/Users/a", "/tmp/x/agy", "../../tmp/x/agy" },
        .{ "", "/tmp/x", "tmp/x" },
        .{ "/Users/ab", "/Users/a/c", "../../Users/a/c" },
    };
    for (rel_rows) |row| {
        try std.testing.expectEqualStrings(row[2], try folder_rel_home(arena, row[0], row[1]));
    }

    const env = [_]EnvPair{
        .{ .name = "A", .value = "1" },
        .{ .name = "ANTHROPIC_X", .value = "2" },
        .{ .name = "TMPDIR", .value = "/t" },
        .{ .name = "DISABLE_TELEMETRY", .value = "0" },
        .{ .name = "B", .value = "x=y" },
    };
    const argv = try clean_env_argv(arena, &env, &CLAUDE_DROP, &.{"ANTHROPIC_"}, &.{
        .{ .name = "TMPDIR", .value = "/n" },
        .{ .name = "DISABLE_TELEMETRY", .value = "1" },
    });
    const want = [_][]const u8{
        "/usr/bin/env", "-i", "A=1", "B=x=y", "TMPDIR=/n", "DISABLE_TELEMETRY=1",
    };
    try std.testing.expectEqual(want.len, argv.len);
    for (want, argv) |w, a| try std.testing.expectEqualStrings(w, a);

    try std.testing.expectEqualStrings("O K", try collapse_space(arena, "O\n\t K"));
}

test "backend conformance prints numbers and JSON as the script library does" {
    // no reference test: the expected strings are tostring and json.encode of the script
    // library on the same values (ymir-server script, base 95ab4285).
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const float_rows = [_]struct { f64, []const u8 }{
        .{ 0.1, "0.1" },
        .{ 1.0 / 3.0, "0.33333333333333" },
        .{ 1e15, "1e+15" },
        .{ 2.5, "2.5" },
        .{ 1.0, "1.0" },
        .{ -0.0, "-0.0" },
        .{ 123456.789, "123456.789" },
        .{ 1e-5, "1e-05" },
        .{ 1e100, "1e+100" },
        .{ 99999999999999.0, "99999999999999.0" },
        .{ 4.5, "4.5" },
    };
    for (float_rows) |row| {
        try std.testing.expectEqualStrings(row[1], try lua_float_text(arena, row[0]));
    }

    const rows = [_][2][]const u8{
        .{
            "{\"z\":\"a/b\\u00e9<>\\u0001\\n\",\"a\":null,\"b\":[],\"c\":{},\"d\":1.0," ++
                "\"e\":[1,null,2],\"f\":12345678901,\"g\":1.5e300,\"h\":true}",
            "{\"a\":null,\"b\":[],\"c\":{},\"d\":1.0,\"e\":[1,null,2],\"f\":12345678901," ++
                "\"g\":1.5e+300,\"h\":true,\"z\":\"a/b\u{e9}<>\\u0001\\n\"}",
        },
        .{
            "[0.1,1e-7,2.5e21,100.0,-3.25,1e20]",
            "[0.1,1e-07,2.5e+21,100.0,-3.25,100000000000000000000.0]",
        },
    };
    for (rows) |row| {
        const value = (try decode(arena, row[0])).?;
        try std.testing.expectEqualStrings(row[1], try encode(arena, value));
    }
    try std.testing.expectEqual(null, try decode(arena, "not json"));
    try std.testing.expectEqualStrings("nil", try lua_tostring(arena, null));
    try std.testing.expectEqualStrings("123", try lua_tostring(arena, .{ .integer = 123 }));
}

test "backend conformance MCP loop answers as the script's loop did" {
    // no reference test: the expected lines are the output of the loop text of
    // tools/backend_conformance.lua (base 95ab4285) on the same input under /bin/sh.
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try common.join(arena, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const call_log = try common.join(arena, &.{ root, "calls.log" });
    const input = "\n" ++
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\"," ++
        "\"params\":{\"protocolVersion\":\"2025-03-26\"}}\n" ++
        "{\"id\": \"a\", \"method\": \"ping\"}\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{}}\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"other\"}\n" ++
        "{\"id\":5,\"method\":\"initialize\"}\n";
    const want = [_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":\"2025-03-26\"," ++
            "\"capabilities\":{\"tools\":{}},\"serverInfo\":{\"name\":\"ymir\"," ++
            "\"version\":\"0.1.0-dev\"}}}",
        "{\"jsonrpc\":\"2.0\",\"id\":\"a\",\"result\":{}}",
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"tools\":[{\"name\":\"codemode\"," ++
            "\"description\":\"Run a Lua 5.4 script inside Ymir.\",\"inputSchema\":" ++
            "{\"type\":\"object\",\"properties\":{\"code\":{\"type\":\"string\"," ++
            "\"description\":\"Lua 5.4 code.\"}},\"required\":[\"code\"]}}]}}",
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"content\":[{\"type\":\"text\"," ++
            "\"text\":\"probe_ok\"}],\"isError\":false}}",
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"error\":{\"code\":-32601," ++
            "\"message\":\"Method not found\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":5,\"result\":{\"protocolVersion\":\"2025-06-18\"," ++
            "\"capabilities\":{\"tools\":{}},\"serverInfo\":{\"name\":\"ymir\"," ++
            "\"version\":\"0.1.0-dev\"}}}",
    };
    var isolated = try safe_root.IsolatedRoot.create(arena, io);
    defer isolated.deinit(arena, io);
    const argv = [_][]const u8{ "/bin/sh", "-c", MCP_STDIO_LOOP, "_", call_log };
    var h = try host_link.Proc.spawn(arena, io, &argv, .{
        .cwd = ".",
        .stderr_path = try common.join(arena, &.{ root, "stderr.txt" }),
        .env = isolated.env(),
        .stdin = input,
    });
    defer h.kill();
    for (want) |line| {
        const got = try h.read_line(io, 10000);
        try std.testing.expect(got == .line);
        try std.testing.expectEqualStrings(line, got.line);
    }
    try std.testing.expect(try h.read_line(io, 10000) == .closed);
    const log = try Io.Dir.cwd().readFileAlloc(io, call_log, arena, .limited(64));
    try std.testing.expectEqualStrings("call\n", log);
}
