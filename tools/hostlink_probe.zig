//! The host link probe: real turns of the native agent through the session host, as a wire
//! client sees them.
//!
//!   zig build hostlink_probe -- BIN [CASE...]
//!
//! BIN is the ymir-server binary under test. Each case starts `BIN fake-provider`, then a host
//! with a private HOME and `--state` root under /tmp, connects to its socket and drives sessions
//! with the wire methods. Nothing of the user's ~/.ymir is read or written. Cases: turn stop
//! reopen approve orphan subagents pin policy restart cleanup consult parentstart startpolicy
//! oracle helpers (default: all). The other probe cases need more subagents (parallel), the Claude
//! backend (claude) or the tool runtime and a client UI (parity, fallback, sidebar, endtrash,
//! btw, fork, two, codemode, engine, order, stream); the probe prints them as skipped. Prints
//! `ok CASE` or `FAIL CASE: why`; exit 0 when every case passed, 1 when one failed, 2 on a usage
//! error.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const common = @import("gate/common.zig");
const host_link = @import("host_link.zig");
const safe_root = @import("safe_root");
const sqlite = @import("sqlite");
const Value = std.json.Value;
const get = host_link.get;
const text_of = host_link.text;
const same = host_link.same;

const USAGE = "usage: zig build hostlink_probe -- BIN [CASE...]\n";
const WAIT_MS = 20000;
const START_MS = 10000;
const LINES_MAX = 100000;
/// The step of the polls of a file or a database row.
const POLL_MS = 50;
/// `h:stderr()` of the script library keeps the first 64 KiB.
const STDERR_BYTES_MAX = 64 << 10;
const SQLITE_ROWS_MAX = 100_000;
const TAIL_BYTES = 600;
const TOOL_LINES_MAX = 4;

const CaseName = enum {
    turn,
    stop,
    reopen,
    approve,
    orphan,
    subagents,
    pin,
    policy,
    restart,
    cleanup,
    consult,
    parentstart,
    startpolicy,
    oracle,
    helpers,
    group_cancel,
    group_stop,
    group_restart,
    open_history,
};

const Skipped = enum {
    parallel,
    claude,
    parity,
    fallback,
    sidebar,
    endtrash,
    btw,
    fork,
    two,
    codemode,
    engine,
    order,
    stream,

    fn why(s: Skipped) []const u8 {
        return switch (s) {
            .parallel => "needs subagents (P7)",
            .claude => "needs the Claude backend (P8)",
            .parity => "needs the tool runtime and a client",
            .fallback, .sidebar, .endtrash, .btw, .fork, .two => "needs a client",
            .codemode, .engine, .order, .stream => "needs the tool runtime",
        };
    }
};

/// The event types that the cases wait for.
const EventType = enum {
    @"turn.completed",
    @"item.delta",
    @"settings.updated",
    @"request.opened",
    @"request.resolved",
    @"x-ymir/oracle",
};

const TurnStatus = enum { completed, interrupted };

/// The states of a run that ended.
const RunEnd = enum { done, failed, cancelled };

/// A child of the case, by its place in `Probe.procs`.
const ProcId = enum(u32) { _ };

/// An event filter: each set field must hold.
const Match = struct {
    session: ?[]const u8 = null,
    type: ?EventType = null,
    status: ?TurnStatus = null,
    /// data.key is "mode".
    mode_setting: bool = false,
    /// data.text holds this text.
    data_text: ?[]const u8 = null,
    /// The JSON text of the event holds this text.
    contains: ?[]const u8 = null,
    /// seq is above this one.
    seq_after: ?i64 = null,
    /// data.end is this value.
    oracle_end: ?bool = null,

    fn accepts(m: Match, arena: std.mem.Allocator, e: Value) !bool {
        const data = get(e, "data");
        if (m.session) |s| if (!same(text_of(get(e, "session")), s)) return false;
        if (m.type) |t| {
            const name = text_of(get(e, "type")) orelse return false;
            if (std.meta.stringToEnum(EventType, name) != t) return false;
        }
        if (m.status) |s| {
            const name = text_of(get(data, "status")) orelse return false;
            if (std.meta.stringToEnum(TurnStatus, name) != s) return false;
        }
        if (m.mode_setting and !same(text_of(get(data, "key")), "mode")) return false;
        if (m.data_text) |t| {
            const value = text_of(get(data, "text")) orelse return false;
            if (std.mem.find(u8, value, t) == null) return false;
        }
        if (m.seq_after) |after| {
            const seq = host_link.int(get(e, "seq")) orelse return false;
            if (seq <= after) return false;
        }
        if (m.oracle_end) |want| {
            const end = get(data, "end") orelse return false;
            if (end != .bool or end.bool != want) return false;
        }
        if (m.contains) |t| {
            if (std.mem.find(u8, try host_link.encode(arena, e), t) == null) return false;
        }
        return true;
    }
};

/// A wire client: requests with ids, the events and the server's requests kept in order.
const Client = struct {
    conn: host_link.LineConn,
    id: u32 = 0,
    events: std.ArrayList(Value) = .empty,
    requests: std.ArrayList(Value) = .empty,

    fn take(c: *Client, p: *Probe, line: []const u8) !Value {
        const m = std.json.parseFromSliceLeaky(Value, p.arena, line, .{
            .allocate = .alloc_always,
        }) catch return p.fail(try p.print("not JSON: {s}", .{line}));
        const method = text_of(get(m, "method"));
        if (same(method, "event")) {
            try c.events.append(p.arena, get(m, "params") orelse .null);
        } else if (method != null and get(m, "id") != null) {
            try c.requests.append(p.arena, m);
        }
        return m;
    }

    fn recv(c: *Client, p: *Probe, timeout_ms: u32) !?[]const u8 {
        return switch (c.conn.recv(p.io, timeout_ms) catch |err|
            return p.fail(try p.print("recv: {t}", .{err}))) {
            .line => |line| line,
            .timeout, .closed => null,
        };
    }

    fn send(c: *Client, p: *Probe, line: []const u8) !void {
        c.conn.send(line) catch |err| return p.fail(try p.print("send: {t}", .{err}));
    }

    fn call(c: *Client, p: *Probe, method: []const u8, params: []const u8) !Value {
        c.id += 1;
        try c.send(p, try p.print(
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"{s}\",\"params\":{s}}}",
            .{ c.id, method, params },
        ));
        for (0..LINES_MAX) |_| {
            const result = c.conn.recv(p.io, WAIT_MS) catch |err|
                return p.fail(try p.print("{s}: {t}", .{ method, err }));
            const line = switch (result) {
                .line => |line| line,
                .timeout, .closed => return p.fail(try p.print("{s}: {t}", .{ method, result })),
            };
            const m = try c.take(p, line);
            if (host_link.int(get(m, "id")) == c.id) {
                return get(m, "result") orelse p.fail(try p.print("{s}: {s}", .{
                    method, try host_link.encode(p.arena, get(m, "error") orelse m),
                }));
            }
        }
        return p.fail(try p.print("{s}: no reply", .{method}));
    }

    fn notify(c: *Client, p: *Probe, method: []const u8) !void {
        try c.send(p, try p.print(
            "{{\"jsonrpc\":\"2.0\",\"method\":\"{s}\",\"params\":{{}}}}",
            .{method},
        ));
    }

    /// Waits for an event that `match` accepts; the event, or null after `timeout_ms`.
    fn wait(c: *Client, p: *Probe, match: Match, timeout_ms: u32) !?Value {
        for (c.events.items) |e| if (try match.accepts(p.arena, e)) return e;
        const deadline = p.after(timeout_ms);
        for (0..LINES_MAX) |_| {
            const left = p.left_ms(deadline);
            if (left == 0) break;
            const line = try c.recv(p, left) orelse break;
            const m = try c.take(p, line);
            if (same(text_of(get(m, "method")), "event")) {
                if (try match.accepts(
                    p.arena,
                    get(m, "params") orelse .null,
                )) return get(m, "params");
            }
        }
        return null;
    }

    fn completed(c: *Client, p: *Probe, session: []const u8, status: ?TurnStatus) !?Value {
        return c.wait(
            p,
            .{ .session = session, .type = .@"turn.completed", .status = status },
            WAIT_MS,
        );
    }

    /// The JSON text of each event, one per line.
    fn text(c: *Client, p: *Probe) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (c.events.items, 0..) |e, i| {
            if (i > 0) try out.append(p.arena, '\n');
            try out.appendSlice(p.arena, try host_link.encode(p.arena, e));
        }
        return out.items;
    }

    fn close(c: *Client, p: *Probe) void {
        c.conn.close(p.io);
    }
};

const Fake = struct { proc: ProcId, url: []const u8 };
const Host = struct { proc: ProcId, socket: []const u8 };
/// The rows of a query: each column as text (numbers in decimal), null for NULL.
const Rows = []const []const ?[]const u8;
const RunRow = struct { state: ?[]const u8 = null, data: ?[]const u8 = null };

const Probe = struct {
    /// The arena of the current case; reset between cases.
    arena: std.mem.Allocator,
    io: Io,
    out: *Io.Writer,
    bin: []const u8,
    base: []const u8,
    /// This process's pid: the children end with it.
    harness: []const u8,
    procs: std.ArrayList(host_link.Proc) = .empty,
    why: []const u8 = "",
    home: []const u8 = "",
    project: []const u8 = "",
    state: []const u8 = "",
    tmp: []const u8 = "",
    listen: []const u8 = "",
    socket: []const u8 = "",

    fn fail(p: *Probe, why: []const u8) error{CaseFailed} {
        p.why = why;
        return error.CaseFailed;
    }

    fn print(p: *Probe, comptime format: []const u8, args: anytype) ![]const u8 {
        return p.arena.print(format, args);
    }

    fn say(p: *Probe, line: []const u8) !void {
        try p.out.print("{s}\n", .{line});
        try p.out.flush();
    }

    fn q(p: *Probe, s: []const u8) ![]const u8 {
        return p.print("{f}", .{std.json.fmt(s, .{})});
    }

    fn join(p: *Probe, parts: []const []const u8) ![]const u8 {
        return common.join(p.arena, parts);
    }

    fn after(p: *Probe, ms: u32) Io.Timestamp {
        return Io.Timestamp.now(p.io, .awake).addDuration(.fromMilliseconds(ms));
    }

    fn left_ms(p: *Probe, deadline: Io.Timestamp) u32 {
        const ns = Io.Timestamp.now(p.io, .awake).durationTo(deadline).toNanoseconds();
        if (ns <= 0) return 0;
        return @intCast(@min(@divFloor(ns, std.time.ns_per_ms), std.math.maxInt(u32)));
    }

    fn ms_since(p: *Probe, start: Io.Timestamp) f64 {
        const ns: f64 = @floatFromInt(start.untilNow(p.io, .awake).nanoseconds);
        return ns / std.time.ns_per_ms;
    }

    fn sleep(p: *Probe, ms: u32) void {
        p.io.sleep(.fromMilliseconds(ms), .awake) catch |err| switch (err) {
            error.Canceled => return,
        };
    }

    /// The wall clock in ms, for the `at` of a mail row.
    fn now_ms(p: *Probe) i64 {
        return @intCast(@divFloor(Io.Timestamp.now(p.io, .real).nanoseconds, std.time.ns_per_ms));
    }

    /// tostring of a JSON value: nil, the text of a string, a number, or the JSON text.
    fn str(p: *Probe, value: ?Value) ![]const u8 {
        const v = value orelse return "nil";
        return switch (v) {
            .null => "nil",
            .string => |s| s,
            else => host_link.encode(p.arena, v),
        };
    }

    fn opt(s: ?[]const u8) []const u8 {
        return s orelse "nil";
    }

    fn check(p: *Probe, root: []const u8, project: ?[]const u8, paths: []const []const u8) !void {
        var failure: safe_root.Failure = .{};
        safe_root.check(
            p.arena,
            p.io,
            .{ .root = root, .project = project, .paths = paths },
            &failure,
        ) catch |err|
            return p.fail(try p.print("safe-root: {s}{s}: {s}", .{
                failure.path, failure.suffix, safe_root.describe(err),
            }));
    }

    /// Checks the case's root, its project and the paths a launch uses, with `extra`.
    fn guard(p: *Probe, extra: []const []const u8) !void {
        var paths: std.ArrayList([]const u8) = .empty;
        try paths.appendSlice(p.arena, &.{ p.project, p.state, p.tmp, p.listen, p.socket });
        try paths.appendSlice(p.arena, extra);
        try p.check(p.home, p.project, paths.items);
    }

    /// argv in an empty environment with the case's HOME, state and tmp and a harness.
    fn clean(p: *Probe, harness: ?[]const u8, tail: []const []const u8) ![]const []const u8 {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(p.arena, &.{
            "/usr/bin/env",
            "-i",
            "PATH=/usr/bin:/bin",
            "GIT_CONFIG_NOSYSTEM=1",
            try p.print("{s}={s}", .{ safe_root.HARNESS_ENV, harness orelse p.harness }),
            try p.print("HOME={s}", .{p.home}),
            try p.print("YMIR_STATE_DIR={s}", .{p.state}),
            try p.print("TMPDIR={s}", .{p.tmp}),
        });
        try argv.appendSlice(p.arena, tail);
        return argv.items;
    }

    fn env_config(
        p: *const Probe,
        harness: ?[]const u8,
        extra_env: []const safe_root.EnvPair,
    ) safe_root.IsolatedEnv {
        return .{
            .root = p.home,
            .home = p.home,
            .tmp = p.tmp,
            .state_dir = p.state,
            .harness = harness orelse p.harness,
            .extra_env = extra_env,
        };
    }

    fn run(p: *Probe, argv: []const []const u8, cwd: ?[]const u8, seconds: u32) !common.RunResult {
        return common.run_isolated(
            p.arena,
            p.io,
            p.env_config(null, &.{.{ .name = "GIT_CONFIG_NOSYSTEM", .value = "1" }}),
            argv,
            .{ .cwd = cwd, .timeout_seconds = seconds },
        );
    }

    /// Starts argv in the project as a child of the case; the case kills it at its end.
    fn spawn(p: *Probe, argv: []const []const u8) !ProcId {
        return p.spawn_env(argv, null, &.{.{ .name = "GIT_CONFIG_NOSYSTEM", .value = "1" }});
    }

    fn spawn_env(
        p: *Probe,
        argv: []const []const u8,
        harness: ?[]const u8,
        extra_env: []const safe_root.EnvPair,
    ) !ProcId {
        const index: u32 = @intCast(p.procs.items.len);
        const stderr_path = try p.join(&.{ p.home, try p.print("proc{d}.err", .{index}) });
        const child = host_link.Proc.spawn(p.arena, p.io, argv, .{
            .cwd = p.project,
            .stderr_path = stderr_path,
            .env = p.env_config(harness, extra_env),
        }) catch |err| return p.fail(try p.print("{s}: {t}", .{ argv[0], err }));
        try p.procs.append(p.arena, child);
        return @fromBackingInt(index);
    }

    fn proc(p: *Probe, id: ProcId) *host_link.Proc {
        return &p.procs.items[@backingInt(id)];
    }

    fn pid(p: *Probe, id: ProcId) []const u8 {
        return p.print("{d}", .{p.proc(id).pid}) catch "0";
    }

    /// The next stdout line of a child (a copy), or null after the timeout or at its end.
    fn read_line(p: *Probe, id: ProcId, timeout_ms: u32) !?[]const u8 {
        const result = p.proc(id).read_line(p.io, timeout_ms) catch |err|
            return p.fail(try p.print("read_line: {t}", .{err}));
        return switch (result) {
            .line => |line| try p.arena.dupe(u8, line),
            .timeout, .closed => null,
        };
    }

    fn kill(p: *Probe, id: ProcId) void {
        p.proc(id).kill();
    }

    /// The exit code once the child ended, or null (a timeout or no exit code).
    fn wait(p: *Probe, id: ProcId, timeout_ms: u32) ?u8 {
        const end = p.proc(id).wait(p.io, timeout_ms) orelse return null;
        return switch (end) {
            .exited => |code| code,
            .signal => null,
        };
    }

    fn end_text(p: *Probe, id: ProcId) ![]const u8 {
        const end = p.proc(id).end orelse return "timeout";
        return switch (end) {
            .exited => |code| p.print("{d}", .{code}),
            .signal => |sig| p.print("ended by signal {d}", .{sig}),
        };
    }

    fn stderr_of(p: *Probe, id: ProcId) []const u8 {
        return p.proc(id).stderr_text(p.arena, p.io, STDERR_BYTES_MAX);
    }

    fn read_file(p: *Probe, path: []const u8) !?[]const u8 {
        return common.read_or_null(p.arena, p.io, Io.Dir.cwd(), path);
    }

    fn write_file(p: *Probe, path: []const u8, data: []const u8) !void {
        Io.Dir.cwd().writeFile(p.io, .{ .sub_path = path, .data = data }) catch |err|
            return p.fail(try p.print("{s}: {t}", .{ path, err }));
    }

    fn exists(p: *Probe, path: []const u8) bool {
        return common.exists(p.io, Io.Dir.cwd(), path);
    }

    fn list(p: *Probe, path: []const u8) !?[]const []const u8 {
        return switch (try common.list_sorted(p.arena, p.io, Io.Dir.cwd(), path)) {
            .ok => |names| names,
            .failed => null,
        };
    }

    /// A fake provider with these arguments, and its URL.
    fn fake_start(p: *Probe, args: []const []const u8) !Fake {
        try p.guard(&.{});
        var tail: std.ArrayList([]const u8) = .empty;
        try tail.appendSlice(p.arena, &.{ p.bin, "fake-provider" });
        try tail.appendSlice(p.arena, args);
        const id = try p.spawn(try p.clean(null, tail.items));
        const line = try p.read_line(id, START_MS);
        const url = fake_url(line orelse "") orelse return p.fail(try p.print(
            "the fake provider did not start: {s} {s}",
            .{ opt(line), p.stderr_of(id) },
        ));
        return .{ .proc = id, .url = url };
    }

    /// A host on the case's HOME and state root with the fake provider as the model.
    /// `harness`: the harness pid of the host (null: this process). `exe`: the host binary
    /// (null: BIN).
    fn host_start(p: *Probe, url: []const u8, harness: ?[]const u8, exe: ?[]const u8) !Host {
        if (exe) |path| try p.guard(&.{path}) else try p.guard(&.{});
        if (harness) |h| {
            if (h.len == 0) return p.fail("invalid harness PID");
            for (h) |ch| if (!std.ascii.isDigit(ch)) return p.fail("invalid harness PID");
        }
        const id = try p.spawn_env(&.{
            exe orelse p.bin,
            "--host",
            "--listen",
            try p.print("unix:{s}", .{p.listen}),
            "--state",
            p.state,
        }, harness, &.{
            .{ .name = "GIT_CONFIG_NOSYSTEM", .value = "1" },
            .{ .name = "YMIR_PROVIDER_FAKE_URL", .value = url },
            .{ .name = "YMIR_PROVIDER_FAKE_MODELS", .value = "m" },
            .{ .name = "YMIR_MODEL", .value = "fake/m" },
            .{ .name = "YMIR_TOOLS", .value = "all" },
        });
        const ready = try p.read_line(id, START_MS);
        if (!same(ready_socket(ready orelse ""), p.socket)) return p.fail(try p.print(
            "the host did not start: {s} {s}",
            .{ opt(ready), p.stderr_of(id) },
        ));
        return .{ .proc = id, .socket = p.socket };
    }

    /// A wire client of the host. `capabilities`: the JSON of the initialize capabilities.
    fn connect(p: *Probe, socket: []const u8, capabilities: ?[]const u8) !*Client {
        try p.guard(&.{});
        if (!std.mem.eql(u8, socket, p.socket)) return p.fail("unexpected host socket");
        const c = try p.arena.create(Client);
        c.* = .{ .conn = undefined };
        c.conn.connect(p.arena, p.io, socket) catch |err|
            return p.fail(try p.print("connect {s}: {t}", .{ socket, err }));
        const caps = if (capabilities) |text| try p.print(",\"capabilities\":{s}", .{text}) else "";
        _ = try c.call(p, "initialize", try p.print(
            "{{\"protocol_version\":1,\"client_info\":{{\"name\":\"hostlink_probe\"," ++
                "\"version\":\"0\"}}{s}}}",
            .{caps},
        ));
        try c.notify(p, "initialized");
        return c;
    }

    /// The id of a session/create reply: `session` as the id, or as an object with `id`.
    fn session_of(p: *Probe, result: Value) ![]const u8 {
        var s = get(result, "session");
        if (s) |v| if (v == .object) {
            s = get(v, "id");
        };
        return text_of(s) orelse p.fail(try p.print("session/create: {s}", .{
            try host_link.encode(p.arena, result),
        }));
    }

    fn create(p: *Probe, c: *Client) ![]const u8 {
        return p.session_of(try c.call(p, "session/create", try p.print(
            "{{\"root\":{s}}}",
            .{try p.q(p.project)},
        )));
    }

    fn subscribe(p: *Probe, c: *Client, session: []const u8, root: bool) !void {
        const tail = if (root) try p.print(",\"root\":{s}", .{try p.q(p.project)}) else "";
        _ = try c.call(p, "session/subscribe", try p.print(
            "{{\"session\":{s},\"after_seq\":0{s}}}",
            .{ try p.q(session), tail },
        ));
    }

    fn turn(p: *Probe, c: *Client, session: []const u8, input: []const u8) !Value {
        return c.call(p, "turn/start", try p.print(
            "{{\"session\":{s},\"input\":{{\"text\":{s}}}}}",
            .{ try p.q(session), try p.q(input) },
        ));
    }

    fn session_call(p: *Probe, c: *Client, method: []const u8, session: []const u8) !Value {
        return c.call(p, method, try p.print("{{\"session\":{s}}}", .{try p.q(session)}));
    }

    /// subagents/start of a task; the run id of the reply (null when it has none).
    fn subagent(p: *Probe, c: *Client, session: []const u8, task: []const u8) !?[]const u8 {
        return text_of(get(try c.call(p, "subagents/start", try p.print(
            "{{\"session\":{s},\"task\":{s}}}",
            .{ try p.q(session), try p.q(task) },
        )), "session"));
    }

    fn sqlite_run(p: *Probe, db: []const u8, sql: []const u8, readonly: bool) !common.RunResult {
        try p.guard(&.{db});
        var tail: std.ArrayList([]const u8) = .empty;
        try tail.appendSlice(p.arena, &.{
            "/usr/bin/sqlite3", "-batch", "-init", "/dev/null", "-cmd", ".timeout 5000",
        });
        if (readonly) try tail.append(p.arena, "-readonly");
        try tail.appendSlice(p.arena, &.{ db, sql });
        return p.run(try p.clean(null, tail.items), p.project, 10);
    }

    fn project_db(p: *Probe) ![]const u8 {
        return p.join(&.{ p.project, ".ymir", "local", "project.db" });
    }

    /// The rows of `sql` in project.db (null while it does not exist or the read fails).
    fn project_rows(p: *Probe, sql: []const u8) !?Rows {
        const file = try p.arena.dupeSentinel(u8, try p.project_db(), 0);
        var db = sqlite.Db.open_read_only_no_follow(file) catch return null;
        defer db.close();
        var statement = db.prepare(sql) catch return null;
        defer statement.finalize();
        const columns = statement.column_count();
        var rows: std.ArrayList([]const ?[]const u8) = .empty;
        while (statement.step() catch return null) {
            if (rows.items.len >= SQLITE_ROWS_MAX) return p.fail("sqlite: too many rows");
            const row = try p.arena.alloc(?[]const u8, columns);
            for (row, 0..) |*cell, j| {
                const index: u32 = @intCast(j);
                cell.* = switch (statement.column_type(index)) {
                    .integer => try p.print("{d}", .{statement.column_int(index)}),
                    .float => try p.print("{d}", .{statement.column_float(index)}),
                    .text => try p.arena.dupe(u8, statement.column_text(index)),
                    .blob => try p.arena.dupe(u8, statement.column_blob(index)),
                    .null => null,
                };
            }
            try rows.append(p.arena, row);
        }
        return rows.items;
    }

    /// The first column of the first row, or null.
    fn first(p: *Probe, sql: []const u8) !?[]const u8 {
        const rows = try p.project_rows(sql) orelse return null;
        if (rows.len == 0 or rows[0].len == 0) return null;
        return rows[0][0];
    }

    fn run_row(p: *Probe, run_id: ?[]const u8) !RunRow {
        const rows = try p.project_rows(try p.print(
            "SELECT state, data FROM run WHERE id = '{s}'",
            .{opt(run_id)},
        )) orelse return .{};
        if (rows.len == 0) return .{};
        return .{ .state = rows[0][0], .data = rows[0][1] };
    }

    /// The state and the result of a run once it ended (nulls after WAIT_MS).
    fn run_end(p: *Probe, run_id: ?[]const u8) !RunRow {
        const deadline = p.after(WAIT_MS);
        while (p.left_ms(deadline) > 0) {
            const row = try p.run_row(run_id);
            if (row.state) |state| if (std.meta.stringToEnum(RunEnd, state) != null) return row;
            p.sleep(POLL_MS);
        }
        return .{};
    }

    /// The first child run of `parent`, once its row exists (null after WAIT_MS).
    fn child_of(p: *Probe, parent: ?[]const u8) !?[]const u8 {
        const deadline = p.after(WAIT_MS);
        while (p.left_ms(deadline) > 0) {
            const sql = try p.print("SELECT id FROM run WHERE parent = '{s}'", .{opt(parent)});
            if (try p.first(sql)) |id| return id;
            p.sleep(POLL_MS);
        }
        return null;
    }

    /// The text of the first mail from ymir to `recipient` that names `run_id` (null after
    /// WAIT_MS).
    fn mail_about(p: *Probe, recipient: ?[]const u8, run_id: []const u8) !?[]const u8 {
        const deadline = p.after(WAIT_MS);
        while (p.left_ms(deadline) > 0) {
            const sql = try p.print(
                "SELECT text FROM mail WHERE recipient = '{s}' AND sender = 'ymir' AND " ++
                    "text LIKE '%{s}%'",
                .{ opt(recipient), run_id },
            );
            if (try p.first(sql)) |t| return t;
            p.sleep(POLL_MS);
        }
        return null;
    }

    /// A call row to the host as a parent's start or cleanup request writes it.
    fn insert_call(p: *Probe, session: []const u8, request: []const u8) !common.RunResult {
        const sql = try p.print(
            "INSERT INTO mail (at, sender, recipient, text, call, kind, priority)" ++
                " VALUES ({d}, 'sup:{s}', 'host', '{s}', 1, 'call', 'interrupt')",
            .{ p.now_ms(), session, try sql_text(p.arena, request) },
        );
        return p.sqlite_run(try p.project_db(), sql, false);
    }

    /// The dump of a subagent session, empty when the case has no matching database.
    fn session_dump(p: *Probe, run_id: ?[]const u8) ![]const u8 {
        const state = try p.join(&.{ p.project, ".ymir" });
        try p.check(p.home, p.project, &.{state});
        const found = try p.run(&.{
            "/usr/bin/find",
            state,
            "-path",
            try p.print("*{s}*", .{opt(run_id)}),
            "-name",
            "session.db",
        }, p.project, 30);
        if (!found.ok()) return "";
        var lines = std.mem.splitScalar(u8, found.stdout, '\n');
        const db = lines.first();
        if (db.len == 0) return "";
        return (try p.sqlite_run(db, ".dump", true)).stdout;
    }

    /// The count of processes whose command line names `pattern`.
    fn processes_of(p: *Probe, pattern: []const u8) !u32 {
        const r = try p.run(&.{ "pgrep", "-f", pattern }, null, 10);
        return count_numbers(r.stdout);
    }

    fn print_code(p: *Probe, code: ?u8) ![]const u8 {
        return if (code) |c| p.print("{d}", .{c}) else "nil";
    }
};

/// sql text in single quotes: each ' doubled.
fn sql_text(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    const n = std.mem.replacementSize(u8, text, "'", "''");
    const out = try arena.alloc(u8, n);
    _ = std.mem.replace(u8, text, "'", "''", out);
    return out;
}

/// The base URL of "listening on http://127.0.0.1:PORT/v1", or null.
fn fake_url(line: []const u8) ?[]const u8 {
    const prefix = "listening on ";
    const host = "http://127.0.0.1:";
    if (!std.mem.startsWith(u8, line, prefix)) return null;
    const url = line[prefix.len..];
    if (!std.mem.startsWith(u8, url, host) or !std.mem.endsWith(u8, url, "/v1")) return null;
    if (url.len < host.len + "/v1".len) return null;
    const port = url[host.len .. url.len - "/v1".len];
    if (port.len == 0) return null;
    for (port) |ch| if (!std.ascii.isDigit(ch)) return null;
    return url;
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

/// The count of digit runs in `text`, as `pgrep` prints one pid per line.
fn count_numbers(text: []const u8) u32 {
    var n: u32 = 0;
    var in_number = false;
    for (text) |ch| {
        const digit = std.ascii.isDigit(ch);
        if (digit and !in_number) n += 1;
        in_number = digit;
    }
    return n;
}

/// The decimal number of "N\n" (the whole text), or null.
fn number_line(text: []const u8) ?[]const u8 {
    if (text.len < 2 or text[text.len - 1] != '\n') return null;
    const number = text[0 .. text.len - 1];
    for (number) |ch| if (!std.ascii.isDigit(ch)) return null;
    return number;
}

fn all_digits(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |ch| if (!std.ascii.isDigit(ch)) return false;
    return true;
}

/// The owner pid of a process record name "oPID.N-gPID.N", or null.
fn record_owner(name: []const u8) ?[]const u8 {
    if (name.len == 0 or name[0] != 'o') return null;
    const owner, const rest = std.mem.cutScalar(u8, name[1..], '-') orelse return null;
    const owner_pid, const owner_start = std.mem.cutScalar(u8, owner, '.') orelse return null;
    if (!all_digits(owner_pid) or !all_digits(owner_start)) return null;
    if (rest.len == 0 or rest[0] != 'g') return null;
    const group_pid, const group_start = std.mem.cutScalar(u8, rest[1..], '.') orelse return null;
    if (!all_digits(group_pid) or !all_digits(group_start)) return null;
    return owner_pid;
}

/// True when a record file is "PID.N\n" for this pid.
fn record_names(content: []const u8, pid: []const u8) bool {
    if (!std.mem.startsWith(u8, content, pid)) return false;
    const rest = content[pid.len..];
    if (rest.len < 3 or rest[0] != '.' or rest[rest.len - 1] != '\n') return false;
    return all_digits(rest[1 .. rest.len - 1]);
}

fn is_hex_group(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |ch| if (!std.ascii.isHex(ch)) return false;
    return true;
}

/// True when `seed` ends in "/oracle/.oracle-H-H-4H-H-H/context.jsonl" (H: hex digits).
fn seed_path_ok(seed: []const u8) bool {
    const file = "context.jsonl";
    if (!std.mem.endsWith(u8, seed, file)) return false;
    const folder_end = seed.len - file.len;
    if (folder_end == 0 or !is_separator(seed[folder_end - 1])) return false;
    const dir = seed[0 .. folder_end - 1];
    const start = (std.mem.findLastAny(u8, dir, "/\\") orelse return false) + 1;
    const name = dir[start..];
    const prefix = ".oracle-";
    if (!std.mem.startsWith(u8, name, prefix)) return false;
    var groups = std.mem.splitScalar(u8, name[prefix.len..], '-');
    var count: u32 = 0;
    while (groups.next()) |group| : (count += 1) {
        if (count == 5 or !is_hex_group(group)) return false;
        if (count == 2 and (group.len < 2 or group[0] != '4')) return false;
    }
    if (count != 5) return false;
    const parent = dir[0 .. start - 1];
    if (!std.mem.endsWith(u8, parent, "oracle")) return false;
    const before = parent.len - "oracle".len;
    return before > 0 and is_separator(parent[before - 1]);
}

fn is_separator(ch: u8) bool {
    return ch == '/' or ch == '\\';
}

/// The tool results in a session.db dump, for a failure's reason.
fn tool_lines(arena: std.mem.Allocator, dump: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var count: u32 = 0;
    var lines = std.mem.tokenizeScalar(u8, dump, '\n');
    while (lines.next()) |line| {
        if (count == TOOL_LINES_MAX) break;
        if (std.mem.find(u8, line, "item.completed") == null) continue;
        if (std.mem.find(u8, line, "tool_call") == null) continue;
        if (count > 0) try out.append(arena, '\n');
        try out.appendSlice(arena, line[line.len -| TAIL_BYTES..]);
        count += 1;
    }
    return out.items;
}

fn contains(haystack: []const u8, needle: []const u8) bool {
    return std.mem.find(u8, haystack, needle) != null;
}

fn status_of(e: Value) ?TurnStatus {
    return std.meta.stringToEnum(
        TurnStatus,
        text_of(get(get(e, "data"), "status")) orelse return null,
    );
}

fn is_done(state: ?[]const u8) bool {
    return std.meta.stringToEnum(RunEnd, state orelse return false) == .done;
}

/// turn: a prompt; the answer streams back from the host's runner, and the session names its
/// model.
fn case_turn(p: *Probe) !?[]const u8 {
    const fake = try p.fake_start(&.{ "--text", "PONG" });
    const host = try p.host_start(fake.url, null, null);
    const c = try p.connect(host.socket, null);
    const session = try p.create(c);
    try p.subscribe(c, session, false);
    const started = Io.Timestamp.now(p.io, .awake);
    _ = try p.turn(c, session, "say PONG");
    const done = try c.completed(p, session, null);
    const ms = p.ms_since(started);
    const read = try p.session_call(c, "session/read", session);
    const stats = try p.session_call(c, "session/stats", session);
    c.close(p);
    p.kill(host.proc);
    p.kill(fake.proc);
    const d = done orelse return "no turn.completed";
    if (status_of(d) != .completed) return try p.print(
        "turn {s}",
        .{try p.str(get(get(d, "data"), "status"))},
    );
    if (!contains(try c.text(p), "PONG")) return "no PONG in the events";
    const settings = try host_link.encode(p.arena, get(read, "settings") orelse .null);
    if (!contains(settings, "fake/m")) return try p.print(
        "session/read has no model: {s}",
        .{settings},
    );
    if (host_link.int(get(stats, "context_window")) != 200000) {
        return try p.print("context_window {s}", .{try p.str(get(stats, "context_window"))});
    }
    try p.say(try p.print("turn: prompt to completion {d:.1} ms through the host", .{ms}));
    return null;
}

/// stop: a slow stream (200 ms between deltas); turn/interrupt ends it before the text is all
/// in.
fn case_stop(p: *Probe) !?[]const u8 {
    const fake = try p.fake_start(&.{ "--deltas", "100", "--delay", "200", "--text", "tok " });
    const host = try p.host_start(fake.url, null, null);
    const c = try p.connect(host.socket, null);
    const session = try p.create(c);
    try p.subscribe(c, session, false);
    _ = try p.turn(c, session, "talk long");
    const delta = try c.wait(p, .{ .type = .@"item.delta", .data_text = "tok" }, WAIT_MS);
    if (delta != null) _ = try p.session_call(c, "turn/interrupt", session);
    const done = try c.completed(p, session, null);
    const count = std.mem.count(u8, try c.text(p), "tok ");
    c.close(p);
    p.kill(host.proc);
    p.kill(fake.proc);
    if (delta == null) return "no delta";
    const d = done orelse return "no turn.completed";
    if (status_of(d) != .interrupted) return try p.print(
        "turn {s}",
        .{try p.str(get(get(d, "data"), "status"))},
    );
    if (count >= 100) return try p.print("the whole text came in: {d}", .{count});
    return null;
}

/// reopen: host 1 makes a session; host 2 replays it and runs the next turn in the same session.
fn case_reopen(p: *Probe) !?[]const u8 {
    const fake = try p.fake_start(&.{ "--text", "PONG" });
    var host = try p.host_start(fake.url, null, null);
    var c = try p.connect(host.socket, null);
    const session = try p.create(c);
    try p.subscribe(c, session, false);
    _ = try p.turn(c, session, "first prompt alpha");
    const first = try c.completed(p, session, .completed);
    c.close(p);
    p.kill(host.proc);
    _ = p.wait(host.proc, 5000);
    const first_event = first orelse {
        p.kill(fake.proc);
        return "the first turn did not complete";
    };
    host = try p.host_start(fake.url, null, null);
    c = try p.connect(host.socket, null);
    // A new host knows the project once a request names its root.
    try p.subscribe(c, session, true);
    const replayed = try c.wait(p, .{ .contains = "first prompt alpha" }, WAIT_MS);
    _ = try p.turn(c, session, "second prompt beta");
    const second = try c.wait(p, .{
        .session = session,
        .type = .@"turn.completed",
        .seq_after = host_link.int(get(first_event, "seq")) orelse std.math.maxInt(i64),
    }, WAIT_MS);
    c.close(p);
    p.kill(host.proc);
    p.kill(fake.proc);
    if (replayed == null) return "the replay has no first prompt";
    const s = second orelse return "no second turn.completed";
    if (status_of(s) != .completed) {
        return try p.print("second turn {s}", .{try p.str(get(get(s, "data"), "status"))});
    }
    return null;
}

/// approve: `/ymir-mode ask` sets the session mode; the model's bash call opens a request; the
/// client's answer (once) resolves it and the turn ends with the model's text.
fn case_approve(p: *Probe) !?[]const u8 {
    const fake = try p.fake_start(&.{ "--tool", "echo approved > probe.txt", "--text", "DONE" });
    const host = try p.host_start(fake.url, null, null);
    const c = try p.connect(host.socket, "{\"requests\":[\"approval\",\"dialog\"]}");
    const session = try p.create(c);
    try p.subscribe(c, session, false);
    const mode = try p.turn(c, session, "/ymir-mode ask");
    const set = try c.wait(p, .{ .type = .@"settings.updated", .mode_setting = true }, WAIT_MS);
    _ = try p.turn(c, session, "make the file");
    const opened = try c.wait(p, .{ .session = session, .type = .@"request.opened" }, WAIT_MS);
    for (0..LINES_MAX) |_| {
        if (c.requests.items.len > 0) break;
        const line = try c.recv(p, WAIT_MS) orelse break;
        _ = try c.take(p, line);
    }
    const asked: ?Value = if (c.requests.items.len > 0) c.requests.items[0] else null;
    if (asked) |a| {
        try c.send(p, try p.print(
            "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"decision\":\"once\"}}}}",
            .{try host_link.encode(p.arena, get(a, "id") orelse .null)},
        ));
    }
    const resolved = try c.wait(p, .{ .type = .@"request.resolved" }, WAIT_MS);
    const done = try c.completed(p, session, null);
    c.close(p);
    p.kill(host.proc);
    p.kill(fake.proc);
    if (!same(text_of(get(mode, "item")), "")) {
        return try p.print(
            "/ymir-mode started a turn: {s}",
            .{try host_link.encode(p.arena, mode)},
        );
    }
    if (set == null or !same(text_of(get(get(set, "data"), "value")), "ask")) {
        return "no settings.updated of mode ask";
    }
    const o = opened orelse return "no request.opened";
    const data = get(o, "data");
    if (!same(text_of(get(data, "title")), "Allow bash?")) {
        return try p.print("request title {s}", .{try p.str(get(data, "title"))});
    }
    const message = text_of(get(data, "message"));
    const reason = text_of(get(data, "reason"));
    if (!same(message, "echo approved > probe.txt") or !same(reason, message orelse "")) {
        return try p.print("request message {s}, reason {s}", .{
            try p.str(get(data, "message")), try p.str(get(data, "reason")),
        });
    }
    if (asked == null or !same(text_of(get(asked, "method")), "request/approval")) {
        return "no request/approval";
    }
    if (resolved == null or !same(text_of(get(get(resolved, "data"), "decision")), "once")) {
        return "the request did not resolve once";
    }
    const d = done orelse return "no turn.completed";
    if (status_of(d) != .completed) return try p.print(
        "turn {s}",
        .{try p.str(get(get(d, "data"), "status"))},
    );
    if (!contains(try c.text(p), "DONE")) return "no DONE in the events";
    return null;
}

/// subagents: subagents/start admits a run of the session at once; the host starts its runner off
/// the request path, the runner's turn gets the fake provider's text, and the session gets the
/// end notice as mail.
fn case_subagents(p: *Probe) !?[]const u8 {
    const fake = try p.fake_start(&.{ "--text", "WORKED" });
    const host = try p.host_start(fake.url, null, null);
    const c = try p.connect(host.socket, null);
    const session = try p.create(c);
    const started = Io.Timestamp.now(p.io, .awake);
    const run_id = try p.subagent(c, session, "say WORKED");
    const reply_ms = p.ms_since(started);
    var row: RunRow = .{};
    var mail: ?[]const u8 = null;
    const deadline = p.after(WAIT_MS);
    while (p.left_ms(deadline) > 0) {
        row = try p.run_row(run_id);
        // A run that a session started tells the session (`sup:<session>`).
        mail = try p.first(
            try p.print("SELECT text FROM mail WHERE recipient = 'sup:{s}'", .{session}),
        );
        if (mail != null) break;
        p.sleep(POLL_MS);
    }
    c.close(p);
    p.kill(host.proc);
    p.kill(fake.proc);
    const id = run_id orelse return "subagents/start: no run id: nil";
    if (!std.mem.startsWith(u8, id, "yw_")) return try p.print(
        "subagents/start: no run id: {s}",
        .{id},
    );
    if (!is_done(row.state)) {
        return try p.print(
            "the run is {s}, not done: {s}",
            .{ Probe.opt(row.state), Probe.opt(row.data) },
        );
    }
    const m = mail orelse {
        return try p.print(
            "no end notice to sup:{s}; the run: {s}",
            .{ session, Probe.opt(row.data) },
        );
    };
    if (!contains(m, "[ymir_subagent completed]") or !contains(m, "WORKED")) {
        return try p.print("end notice: {s}", .{m});
    }
    try p.say(try p.print(
        "subagents: subagents/start reply {d:.1} ms; " ++
            "the subagent's turn and its end notice through the host",
        .{reply_ms},
    ));
    return null;
}

/// pin: the host runs from a copy of BIN. Its first subagent pins the binary in the project's
/// .ymir/local/bin/<build id>/; the copy is then removed, and the next subagent still starts,
/// from the pin.
fn case_pin(p: *Probe) !?[]const u8 {
    const exe = try p.join(&.{ p.home, "ymir-server" });
    try p.guard(&.{exe});
    const copied = try p.run(&.{ "/bin/cp", p.bin, exe }, p.project, 30);
    if (!copied.ok()) return try p.print("cp: {s}", .{Probe.opt(copied.failure)});
    const fake = try p.fake_start(&.{ "--text", "PINNED" });
    const host = try p.host_start(fake.url, null, exe);
    const c = try p.connect(host.socket, null);
    const session = try p.create(c);
    const first = try p.run_end(try p.subagent(c, session, "one"));
    var pins: u32 = 0;
    const bin_dir = try p.join(&.{ p.project, ".ymir", "local", "bin" });
    for (try p.list(bin_dir) orelse &.{}) |id| {
        if (p.exists(try p.join(&.{ bin_dir, id, "ymir-server" }))) pins += 1;
    }
    Io.Dir.cwd().deleteTree(p.io, exe) catch |err|
        return p.fail(try p.print("{s}: {t}", .{ exe, err }));
    const second = try p.run_end(try p.subagent(c, session, "two"));
    c.close(p);
    p.kill(host.proc);
    p.kill(fake.proc);
    if (!is_done(first.state)) {
        return try p.print(
            "the first run is {s}: {s}",
            .{ Probe.opt(first.state), Probe.opt(first.data) },
        );
    }
    if (pins != 1) return try p.print("pins in {s}: {d}", .{ bin_dir, pins });
    if (!is_done(second.state)) {
        return try p.print("the run after the binary was removed is {s}: {s}", .{
            Probe.opt(second.state), Probe.opt(second.data),
        });
    }
    return null;
}

/// policy: a subagent whose run has a policy refuses what the policy denies. The fake model asks
/// each subagent for `rm -f victim.txt`. A subagent from subagents/start (no policy) removes
/// the file.
/// A start request row whose run has the policy `deny exec rm *` (as a parent's
/// start{policy=...} writes it; the sqlite3 command line writes it here) gets a subagent that
/// keeps the file.
fn case_policy(p: *Probe) !?[]const u8 {
    const victim = try p.join(&.{ p.project, "victim.txt" });
    try p.write_file(victim, "keep");
    const fake = try p.fake_start(&.{ "--tool", "rm -f victim.txt", "--text", "DONE" });
    const host = try p.host_start(fake.url, null, null);
    const c = try p.connect(host.socket, null);
    const session = try p.create(c);
    const open = try p.run_end(try p.subagent(c, session, "remove the file"));
    const removed = !p.exists(victim);
    try p.write_file(victim, "keep");
    const run_id = "yw_00000000000000a1";
    const request = try p.print(
        "{{\"kind\":\"start\",\"run\":{{\"id\":\"{s}\",\"parent\":{s},\"name\":\"guarded\"," ++
            "\"task\":\"remove the file\",\"cwd\":{s},\"policy\":{s}}}}}",
        .{
            run_id,
            try p.q(try p.print("sup:{s}", .{session})),
            try p.q(p.project),
            try p.q("{\"rules\":[{\"deny\":\"exec rm *\"}]}"),
        },
    );
    const inserted = try p.insert_call(session, request);
    var row: RunRow = .{};
    if (inserted.ok()) row = try p.run_end(run_id);
    const kept = p.exists(victim);
    const dumped = try p.session_dump(run_id);
    c.close(p);
    p.kill(host.proc);
    p.kill(fake.proc);
    if (!is_done(open.state)) {
        return try p.print(
            "the run without a policy is {s}: {s}",
            .{ Probe.opt(open.state), Probe.opt(open.data) },
        );
    }
    if (!removed) return "the run without a policy did not remove the file";
    if (!inserted.ok()) return try p.print("sqlite3: {s}", .{Probe.opt(inserted.failure)});
    if (!is_done(row.state)) {
        return try p.print(
            "the run with the policy is {s}: {s}",
            .{ Probe.opt(row.state), Probe.opt(row.data) },
        );
    }
    if (!kept) return "the run with the policy removed the file";
    if (!contains(dumped, "Blocked by the subagent policy rule \\\"deny exec rm *\\\"")) {
        return try p.print("no policy refusal in the subagent's session.db {s}", .{
            try tool_lines(p.arena, dumped),
        });
    }
    if (!contains(
        Probe.opt(row.data),
        "exec rm",
    )) return try p.print("the run's policy: {s}", .{Probe.opt(row.data)});
    return null;
}

/// consult: a consultant run (agent consultant, security read-only, restart temporary, as
/// consult{} writes its start request) reads only: the fake model asks it for `rm -f
/// victim.txt` and the file stays. Its last text is the run's answer, and its end notice is
/// read history: the caller has the answer as its tool result.
fn case_consult(p: *Probe) !?[]const u8 {
    const victim = try p.join(&.{ p.project, "victim.txt" });
    const fake = try p.fake_start(&.{ "--tool", "rm -f victim.txt", "--text", "ANSWERED" });
    const host = try p.host_start(fake.url, null, null);
    const c = try p.connect(host.socket, null);
    const session = try p.create(c);
    // A first subagent opens the project's scheduler and project.db.
    _ = try p.run_end(try p.subagent(c, session, "first"));
    try p.write_file(victim, "keep");
    const run_id = "yw_00000000000000d1";
    const request = try p.print(
        "{{\"kind\":\"start\",\"run\":{{\"id\":\"{s}\",\"parent\":{s}," ++
            "\"task\":\"remove the file\"," ++
            "\"cwd\":{s},\"agent\":\"consultant\",\"security\":\"read-only\"," ++
            "\"restart\":\"temporary\"}}}}",
        .{ run_id, try p.q(try p.print("sup:{s}", .{session})), try p.q(p.project) },
    );
    const inserted = try p.insert_call(session, request);
    var row: RunRow = .{};
    if (inserted.ok()) row = try p.run_end(run_id);
    const kept = p.exists(victim);
    const answer = try p.first(try p.print("SELECT answer FROM run WHERE id = '{s}'", .{run_id}));
    const read = try p.first(try p.print(
        "SELECT read FROM mail WHERE recipient = 'sup:{s}' AND sender = 'ymir' AND " ++
            "text LIKE '%{s}%'",
        .{ session, run_id },
    ));
    c.close(p);
    p.kill(host.proc);
    p.kill(fake.proc);
    if (!inserted.ok()) return try p.print("sqlite3: {s}", .{Probe.opt(inserted.failure)});
    if (!is_done(row.state)) {
        return try p.print(
            "the consultant is {s}: {s}",
            .{ Probe.opt(row.state), Probe.opt(row.data) },
        );
    }
    if (!kept) return "the read-only consultant removed the file";
    if (!same(answer, "ANSWERED")) return try p.print(
        "the consultant's answer: {s}",
        .{Probe.opt(answer)},
    );
    if (!same(read, "1")) {
        return try p.print(
            "the consultant's end notice is not read history: {s}",
            .{Probe.opt(read)},
        );
    }
    return null;
}

/// The codemode script of the fake model in the start cases. A run that a session started (its
/// own row has `parent=sup:`) calls subagent`start`; its child runs `child`. So the child
/// starts no grandchild.
fn parent_script(p: *Probe, start: []const u8, child: []const u8) ![]const u8 {
    return p.print(
        "local q = db{{from=\"runs\"}}\n" ++
            "if tostring(q):find(\"parent=sup:\", 1, true) then return subagent{s} end\n{s}",
        .{ start, child },
    );
}

/// A fake provider whose first answer calls codemode with `script`, then says DONE.
fn fake_codemode(p: *Probe, script: []const u8) !Fake {
    return p.fake_start(
        &.{ "--tool", script, "--tool-name", "codemode", "--tool-arg", "code", "--text", "DONE" },
    );
}

const GROUP_SERVICE =
    \\    run{cmd=[[
    \\      (trap 'echo term > group.term; exit 0' TERM
    \\       echo listening > group.listening
    \\       for ((i=0; i<600; i++)); do
    \\         if test -e group.release; then echo done > group.released; exit; fi; sleep .1
    \\       done
    \\      ) </dev/null >/dev/null 2>&1 & echo $! > group.pid
    \\
++ "    ";
const GROUP_SIBLING =
    \\      (trap '' TERM; echo ready > sibling.ready
    \\       for ((i=0; i<600; i++)); do test -f group.release && exit; sleep .1; done
    \\      ) </dev/null >/dev/null 2>&1 & echo $! > sibling.pid
    \\      for ((i=0; i<100; i++)); do test -e sibling.ready && break; sleep .05; done
    \\      test -e sibling.ready
    \\
++ "  ";
const GROUP_READY =
    \\    ]]}
    \\    run{cmd=[[
    \\      for ((i=0; i<100; i++)); do test -e group.listening && break; sleep .05; done
    \\      test -e group.listening && p=$(cat group.pid) && kill -0 "$p" && echo "$p" > group.ready
    \\    ]]}
    \\
++ "  ";

const GroupEnd = enum { cancel, stop, restart };

/// The state that the group case's checks share with its cleanup.
const Group = struct {
    end: GroupEnd,
    host: Host,
    fake: Fake,
    c: *Client,
    run_id: []const u8,
    ready: []const u8,
    receipt: []const u8,
};

/// True while the process runs (and is not a zombie).
fn running(p: *Probe, target: []const u8) !bool {
    const ps = try p.run(
        try p.clean(null, &.{ "/bin/ps", "-o", "stat=", "-p", target }),
        p.project,
        2,
    );
    if (ps.ok()) {
        const stat = std.mem.trimStart(u8, ps.stdout, " \t\r\n");
        return !std.mem.startsWith(u8, stat, "Z");
    }
    if (ps.exit != 1) return p.fail(try p.print("could not inspect service: {s}", .{ps.stderr}));
    return false;
}

fn signal(p: *Probe, target: []const u8, sig: []const u8) !void {
    const r = try p.run(try p.clean(null, &.{ "/bin/kill", sig, target }), p.project, 2);
    if (!r.ok()) return p.fail("failed to signal the fixture");
}

/// A real subagent returns from the first foreground bash with a live service. Only then can the
/// second call publish its PID. Keep the subagent in its provider turn at the stop.
fn group_end(p: *Probe, end: GroupEnd) !?[]const u8 {
    const sibling = if (end == .restart) GROUP_SIBLING else "";
    const script = try p.print("{s}{s}{s}", .{ GROUP_SERVICE, sibling, GROUP_READY });
    const fake = try p.fake_start(&.{
        "--tool",   script, "--tool-name", "codemode", "--tool-arg", "code",
        "--deltas", "300",  "--delay",     "200",      "--text",     "wait ",
    });
    const host = try p.host_start(fake.url, null, null);
    const c = try p.connect(host.socket, null);
    const session = try p.create(c);
    const run_id = try p.subagent(c, session, "start service") orelse "";
    if (!std.mem.startsWith(u8, run_id, "yw_") or run_id.len == 3) {
        return p.fail("subagent did not start");
    }
    for (run_id[3..]) |ch| {
        if (!std.ascii.isAlphanumeric(ch)) return p.fail("subagent did not start");
    }
    const ready = try p.join(&.{ p.project, "group.ready" });
    const receipt = try p.join(&.{ p.project, "group.term" });
    const release = try p.join(&.{ p.project, "group.release" });
    try p.guard(&.{ ready, receipt, release });
    var g: Group = .{
        .end = end,
        .host = host,
        .fake = fake,
        .c = c,
        .run_id = run_id,
        .ready = ready,
        .receipt = receipt,
    };
    const result = group_checks(p, &g);
    // The baseline leaks this service. Release only this fixture's process, never a reused PID.
    const why = p.why;
    try p.write_file(release, "release\n");
    if (result) |_| {} else |_| {
        const deadline = p.after(2000);
        const released = try p.join(&.{ p.project, "group.released" });
        while (!p.exists(released) and p.left_ms(deadline) > 0) p.sleep(POLL_MS);
    }
    c.close(p);
    p.why = why;
    try result;
    return null;
}

fn group_checks(p: *Probe, g: *Group) !void {
    var deadline = p.after(WAIT_MS);
    var pid: ?[]const u8 = null;
    while (true) {
        if (try p.read_file(g.ready)) |content| pid = number_line(content);
        if (pid != null or p.left_ms(deadline) == 0) break;
        p.sleep(POLL_MS);
    }
    const service = pid orelse return p.fail("no live service after foreground return");
    const service_number = std.fmt.parseInt(u64, service, 10) catch 0;
    if (service_number <= 1) return p.fail("no live service after foreground return");
    if (!(try running(p, service)) or p.exists(g.receipt)) return p.fail(
        "service ended before the stop",
    );
    var saved: ?[]const u8 = null;
    var younger: []const u8 = "";
    var ping: []const u8 = "";
    var reply: []const u8 = "";
    var other: ?ProcId = null;
    switch (g.end) {
        .restart => {
            const sibling_pid = try p.read_file(try p.join(&.{ p.project, "sibling.pid" })) orelse
                return p.fail("sibling.pid: cannot read");
            younger = number_line(sibling_pid) orelse return p.fail("second service did not start");
            if (std.mem.eql(u8, younger, service) or !(try running(p, younger))) {
                return p.fail("second service did not start");
            }
            ping = try p.join(&.{ p.project, "other.ping" });
            reply = try p.join(&.{ p.project, "other.reply" });
            try p.guard(&.{ ping, reply });
            const unrelated = try p.spawn(try p.clean(null, &.{
                "/bin/sh",
                "-c",
                "echo ready; for i in $(seq 1 400); do " ++
                    "if test -f other.ping; then echo pong >other.reply; exit; fi; sleep .05; done",
            }));
            other = unrelated;
            if (!same(
                try p.read_line(unrelated, 5000),
                "ready",
            )) return p.fail("unrelated service did not start");
            const records = try p.join(&.{ p.home, "s", "procs" });
            try p.guard(&.{records});
            var owner: ?[]const u8 = null;
            const names = try p.list(records) orelse return p.fail(
                try p.print("{s}: cannot list", .{records}),
            );
            for (names) |name| {
                const candidate = record_owner(name) orelse continue;
                const file = try p.join(&.{ records, name });
                try p.guard(&.{file});
                if (record_names(try p.read_file(file) orelse "", service)) {
                    if (owner != null) return p.fail("two owners claim the same service");
                    owner = candidate;
                    saved = file;
                }
            }
            const owner_pid = owner orelse return p.fail("no record for this service");
            const host_pid = p.pid(g.host.proc);
            // The stopped host cannot reap its child or sweep the record before the restart.
            try signal(p, host_pid, "-STOP");
            const identity = try p.run(try p.clean(null, &.{
                "/bin/ps", "-ww", "-p", owner_pid, "-o", "ppid=", "-o", "command=",
            }), p.project, 2);
            const pins = try p.join(&.{ p.project, ".ymir", "local", "bin" });
            try p.guard(&.{pins});
            const pin_names = try p.list(pins) orelse return p.fail(
                try p.print("{s}: cannot list", .{pins}),
            );
            if (pin_names.len != 1) return p.fail("expected a single private subagent pin");
            const exe = try p.join(&.{ pins, pin_names[0], "ymir-server" });
            try p.guard(&.{exe});
            const cmp = try p.run(
                try p.clean(null, &.{ "/usr/bin/cmp", "-s", p.bin, exe }),
                p.project,
                5,
            );
            if (!cmp.ok()) return p.fail("subagent pin differs from the tested binary");
            const args = try p.print(
                "{s} --run --subagent --session {s} --cwd {s}",
                .{ exe, g.run_id, p.project },
            );
            const ps_text = std.mem.trimStart(u8, identity.stdout, " \t");
            var digits: usize = 0;
            while (digits < ps_text.len and std.ascii.isDigit(ps_text[digits])) digits += 1;
            if (!identity.ok() or !std.mem.eql(u8, ps_text[0..digits], host_pid) or
                !contains(identity.stdout, args))
            {
                return p.fail("record does not name this host's subagent runner");
            }
            try signal(p, owner_pid, "-KILL");
            try signal(p, host_pid, "-KILL");
            _ = p.wait(g.host.proc, 5000);
            if (!(try running(p, service)) or !p.exists(saved.?)) {
                return p.fail("service or record went before restart");
            }
            g.host = try p.host_start(g.fake.url, null, null);
        },
        .stop => {
            const r = try p.run(
                try p.clean(null, &.{ "/bin/kill", "-TERM", p.pid(g.host.proc) }),
                p.project,
                2,
            );
            if (!r.ok()) return p.fail("could not stop the host");
            if (p.wait(g.host.proc, 10000) != 0) return p.fail("host did not exit cleanly");
        },
        .cancel => {
            _ = try g.c.call(
                p,
                "subagents/cancel",
                try p.print("{{\"session\":{s}}}", .{try p.q(g.run_id)}),
            );
            const row = try p.run_end(g.run_id);
            if (std.meta.stringToEnum(RunEnd, row.state orelse "") != .cancelled) {
                return p.fail("subagent was not cancelled");
            }
        },
    }
    deadline = p.after(8000);
    while ((try running(p, service)) and p.left_ms(deadline) > 0) p.sleep(POLL_MS);
    if (try running(p, service)) {
        return p.fail(
            if (g.end == .stop)
                "service survived host stop"
            else
                "service survived subagent cancel",
        );
    }
    if (!same(try p.read_file(g.receipt), "term\n")) return p.fail("service did not receive TERM");
    if (saved) |record| {
        while ((try running(p, younger)) and p.left_ms(deadline) > 0) p.sleep(POLL_MS);
        if (try running(p, younger)) return p.fail("TERM-resistant sibling survived restart");
        while (p.exists(record) and p.left_ms(deadline) > 0) p.sleep(POLL_MS);
        if (p.exists(record)) return p.fail("record left after confirmed exit");
        try p.write_file(ping, "ping\n");
        if (p.wait(other.?, 5000) != 0 or !same(try p.read_file(reply), "pong\n")) {
            return p.fail("unrelated service was lost");
        }
    }
}

/// parentstart: a parent start{}s a subagent. A subagent from subagents/start (the parent runner)
/// calls start{} in codemode; the host starts the child with the subagent as its parent, the
/// child's turn ends done, and the parent gets the child's end notice.
fn case_parentstart(p: *Probe) !?[]const u8 {
    const fake = try fake_codemode(
        p,
        try parent_script(p, "{task=\"say DONE\", name=\"kid\"}", "return \"child\""),
    );
    const host = try p.host_start(fake.url, null, null);
    const c = try p.connect(host.socket, null);
    const session = try p.create(c);
    const parent = try p.subagent(c, session, "start a child");
    const parent_row = try p.run_end(parent);
    const child = try p.child_of(parent);
    var row: RunRow = .{};
    var notice: ?[]const u8 = null;
    if (child) |id| {
        row = try p.run_end(id);
        notice = try p.mail_about(parent, id);
    }
    const parent_dump = try p.session_dump(parent);
    c.close(p);
    p.kill(host.proc);
    p.kill(fake.proc);
    if (!is_done(parent_row.state)) {
        return try p.print(
            "the parent is {s}: {s}",
            .{ Probe.opt(parent_row.state), Probe.opt(parent_row.data) },
        );
    }
    if (child == null) return try p.print(
        "the parent started no child: {s}",
        .{try tool_lines(p.arena, parent_dump)},
    );
    if (!is_done(row.state)) {
        return try p.print("the child is {s}: {s}", .{ Probe.opt(row.state), Probe.opt(row.data) });
    }
    if (!contains(
        Probe.opt(row.data),
        "\"name\":\"kid\"",
    )) return try p.print("the child's row: {s}", .{Probe.opt(row.data)});
    if (notice == null or !contains(notice.?, "[ymir_subagent completed]")) {
        return try p.print("the parent's end notice of the child: {s}", .{Probe.opt(notice)});
    }
    return null;
}

/// helpers: the coordination helpers run in a real runner. A subagent from subagents/start calls
/// msg{} and me() in codemode (helpers); the mail reaches its session and the
/// result names the subagent's own run.
fn case_helpers(p: *Probe) !?[]const u8 {
    const fake = try fake_codemode(
        p,
        "local m = msg{text=\"HELPER MAIL\"} return \"sent \" .. m.state .. \" by \" .. me().id",
    );
    const host = try p.host_start(fake.url, null, null);
    const c = try p.connect(host.socket, null);
    const session = try p.create(c);
    const run_id = try p.subagent(c, session, "mail the session");
    const row = try p.run_end(run_id);
    const mails = try p.project_rows(try p.print(
        "SELECT sender, text FROM mail WHERE recipient = 'sup:{s}' AND text = 'HELPER MAIL'",
        .{session},
    ));
    const dump = try p.session_dump(run_id);
    c.close(p);
    p.kill(host.proc);
    p.kill(fake.proc);
    if (!is_done(row.state)) {
        return try p.print("the run is {s}: {s}", .{ Probe.opt(row.state), Probe.opt(row.data) });
    }
    const rows = mails orelse &.{};
    if (rows.len == 0) {
        return try p.print(
            "no helper mail to sup:{s}: {s}",
            .{ session, try tool_lines(p.arena, dump) },
        );
    }
    if (!same(rows[0][0], Probe.opt(run_id))) {
        return try p.print(
            "the mail's sender is {s}, not {s}",
            .{ Probe.opt(rows[0][0]), Probe.opt(run_id) },
        );
    }
    if (!contains(dump, try p.print("by {s}", .{Probe.opt(run_id)}))) {
        return try p.print(
            "the codemode result does not name the run: {s}",
            .{try tool_lines(p.arena, dump)},
        );
    }
    return null;
}

/// startpolicy: a start{policy=...} subagent refuses. The parent runner start{}s a child with the
/// policy `deny exec rm *`; the fake model asks the child for `rm -f victim.txt` in codemode,
/// and the file stays.
fn case_startpolicy(p: *Probe) !?[]const u8 {
    const victim = try p.join(&.{ p.project, "victim.txt" });
    try p.write_file(victim, "keep");
    const fake = try fake_codemode(p, try parent_script(
        p,
        "{task=\"remove the file\", name=\"guarded\", policy={rules={{deny=\"exec rm *\"}}}}",
        "return run({cmd=\"rm -f victim.txt\"}, {expect=\"any\"})",
    ));
    const host = try p.host_start(fake.url, null, null);
    const c = try p.connect(host.socket, null);
    const session = try p.create(c);
    const parent = try p.subagent(c, session, "start a guarded child");
    const parent_row = try p.run_end(parent);
    const child = try p.child_of(parent);
    var row: RunRow = .{};
    if (child) |id| row = try p.run_end(id);
    const kept = p.exists(victim);
    const parent_dump = try p.session_dump(parent);
    const dump = if (child) |id| try p.session_dump(id) else "";
    c.close(p);
    p.kill(host.proc);
    p.kill(fake.proc);
    if (!is_done(parent_row.state)) {
        return try p.print(
            "the parent is {s}: {s}",
            .{ Probe.opt(parent_row.state), Probe.opt(parent_row.data) },
        );
    }
    if (child == null) return try p.print(
        "the parent started no child: {s}",
        .{try tool_lines(p.arena, parent_dump)},
    );
    if (!is_done(row.state)) {
        return try p.print("the child is {s}: {s}", .{ Probe.opt(row.state), Probe.opt(row.data) });
    }
    if (!kept) return "the child with the policy removed the file";
    if (!contains(
        Probe.opt(row.data),
        "exec rm",
    )) return try p.print("the child's policy: {s}", .{Probe.opt(row.data)});
    if (!contains(dump, "deny exec rm *")) {
        return try p.print(
            "no policy refusal in the child's session.db: {s}",
            .{try tool_lines(p.arena, dump)},
        );
    }
    return null;
}

/// restart: a waiting subagent survives a host restart with no process, and mail wakes it in a
/// new runner from its session. The run sleeps on a message wait as a subagent's
/// wait{mail=true} leaves it (the sqlite3 command line writes the row here); a new host keeps
/// it sleeping; a mail row wakes it; the new runner's prompt says why and has the mail.
fn case_restart(p: *Probe) !?[]const u8 {
    const fake = try p.fake_start(&.{ "--text", "DONE" });
    var host = try p.host_start(fake.url, null, null);
    var c = try p.connect(host.socket, null);
    var session = try p.create(c);
    const run_id = try p.subagent(c, session, "first turn");
    const first = try p.run_end(run_id);
    c.close(p);
    p.kill(host.proc);
    const db = try p.project_db();
    const slept = try p.sqlite_run(db, try p.print(
        "UPDATE run SET state = 'sleeping', ended = 0, data = json_set(data, " ++
            "'$.state', 'sleeping', '$.wait_kind', 'message', " ++
            "'$.wait_arg', '', '$.ended_ms', 0) " ++
            "WHERE id = '{s}'",
        .{Probe.opt(run_id)},
    ), false);

    host = try p.host_start(fake.url, null, null);
    c = try p.connect(host.socket, null);
    session = try p.create(c);
    p.sleep(1200);
    const kept = try p.project_rows(
        try p.print("SELECT state FROM run WHERE id = '{s}'", .{Probe.opt(run_id)}),
    );
    const runners = try p.run(
        &.{ "pgrep", "-f", try p.print("--session {s}", .{Probe.opt(run_id)}) },
        null,
        10,
    );
    const mailed = try p.sqlite_run(db, try p.print(
        "INSERT INTO mail (at, sender, recipient, text, kind, priority)" ++
            " VALUES ({d}, 'sup:{s}', '{s}', 'please go on', 'message', 'normal')",
        .{ p.now_ms(), session, Probe.opt(run_id) },
    ), false);
    const row = try p.run_end(run_id);
    const dumped = try p.session_dump(run_id);
    c.close(p);
    p.kill(host.proc);
    p.kill(fake.proc);
    if (!is_done(first.state)) return try p.print(
        "the first turn is {s}",
        .{Probe.opt(first.state)},
    );
    if (!slept.ok()) return try p.print("sqlite3 update: {s}", .{Probe.opt(slept.failure)});
    const kept_rows = kept orelse &.{};
    if (kept_rows.len == 0 or !same(kept_rows[0][0], "sleeping")) {
        return try p.print("after the restart the run is {s}", .{try rows_text(p.arena, kept)});
    }
    if (count_numbers(runners.stdout) > 0) return try p.print(
        "a sleeping run has a runner process: {s}",
        .{runners.stdout},
    );
    if (!mailed.ok()) return try p.print("sqlite3 insert: {s}", .{Probe.opt(mailed.failure)});
    if (!is_done(row.state)) {
        return try p.print(
            "the woken run is {s}: {s}",
            .{ Probe.opt(row.state), Probe.opt(row.data) },
        );
    }
    if (!contains(
        dumped,
        "[ymir wake] a message came",
    )) return "no wake text in the run's session.db";
    if (!contains(dumped, "please go on")) return "no mail in the woken runner's prompt";
    if (!contains(dumped, "first turn")) return "the woken runner lost the first turn's session";
    return null;
}

/// The rows as a JSON array of arrays, for a failure's reason.
fn rows_text(arena: std.mem.Allocator, rows: ?Rows) ![]const u8 {
    const all = rows orelse return "null";
    var out: std.ArrayList(u8) = .empty;
    try out.append(arena, '[');
    for (all, 0..) |row, i| {
        if (i > 0) try out.append(arena, ',');
        try out.append(arena, '[');
        for (row, 0..) |cell, j| {
            if (j > 0) try out.append(arena, ',');
            if (cell) |t| {
                try out.appendSlice(arena, try arena.print("{f}", .{std.json.fmt(t, .{})}));
            } else try out.appendSlice(arena, "null");
        }
        try out.append(arena, ']');
    }
    try out.append(arena, ']');
    return out.items;
}

/// cleanup: a subagent in a worktree leaves a file there. When its run ends, the host checks the
/// tree off the loop: it holds work, so the cleanup waits with a why in the run's row and the
/// tree stays. No mail goes to the parent. The work is then committed on the run's branch (not
/// merged), and the parent's approval (a cleanup request row; the sqlite3 command line writes
/// it here) removes the tree. The branch, not merged, stays. The repository's
/// .ymir/worktree-include list brings an ignored local file into the tree; a missing one is
/// named in the subagent's first prompt.
fn case_cleanup(p: *Probe) !?[]const u8 {
    try p.write_file(try p.join(&.{ p.project, "README" }), "x");
    try p.write_file(try p.join(&.{ p.project, ".gitignore" }), "local.env\n.ymir/\n");
    try p.write_file(try p.join(&.{ p.project, "local.env" }), "KEY=1");
    Io.Dir.cwd().createDirPath(p.io, try p.join(&.{ p.project, ".ymir" })) catch |err|
        return p.fail(try p.print(".ymir: {t}", .{err}));
    try p.write_file(
        try p.join(&.{ p.project, ".ymir", "worktree-include" }),
        "local.env\nnope.txt\n",
    );
    _ = try git(p, p.project, &.{ "add", "README", ".gitignore" });
    const base = try git(p, p.project, &.{ "commit", "-qm", "init" });
    const fake = try p.fake_start(&.{ "--tool", "echo work > made.txt", "--text", "DONE" });
    const host = try p.host_start(fake.url, null, null);
    const c = try p.connect(host.socket, null);
    const session = try p.create(c);
    const run_id = "yw_00000000000000c1";
    // Opens the project's subagents (project.db) before the row goes in.
    _ = try p.subagent(c, session, "warm up");
    const started = try p.insert_call(session, try p.print(
        "{{\"kind\":\"start\",\"run\":{{\"id\":\"{s}\",\"parent\":{s},\"task\":\"make a file\"," ++
            "\"cwd\":{s},\"worktree\":true}}}}",
        .{ run_id, try p.q(try p.print("sup:{s}", .{session})), try p.q(p.project) },
    ));
    const row = try p.run_end(run_id);
    const tree = try p.join(&.{ p.project, ".ymir", "local", "worktrees", run_id });
    const cleanup_sql = "SELECT json_extract(data, '$.cleanup'), " ++
        "json_extract(data, '$.cleanup_why')" ++
        " FROM run WHERE id = '" ++ run_id ++ "'";
    // Any cleanup mail to the parent; the cleanup sends none.
    const mail_sql = try p.print(
        "SELECT text FROM mail WHERE recipient = 'sup:{s}' AND text LIKE '[ymir cleanup]%'",
        .{session},
    );
    // The cleanup is first pending (the run ended), then waits once the tree check is done.
    const WAITS_WHY = "cleanup waits for approval: the worktree holds files";
    var waiting: RunRow = .{};
    var deadline = p.after(WAIT_MS);
    while (p.left_ms(deadline) > 0) {
        waiting = try cleanup_of(p, cleanup_sql);
        if (same(waiting.state, "waiting") and same(waiting.data, WAITS_WHY)) break;
        p.sleep(POLL_MS);
    }
    const mailed = try p.first(mail_sql);
    const kept = p.exists(try p.join(&.{ tree, "made.txt" }));
    const copied = p.exists(try p.join(&.{ tree, "local.env" }));
    const session_db = try p.join(&.{ p.project, ".ymir", "local", "runs", run_id, "session.db" });
    const dumped = (try p.sqlite_run(session_db, ".dump", true)).stdout;
    _ = try git(p, tree, &.{ "add", "made.txt" });
    const committed = try git(p, tree, &.{ "commit", "-qm", "work" });
    // Check that the subagent received the input, then remove its ignored copy before approval.
    if (copied) {
        const removed = try p.run(try p.clean(null, &.{
            "/bin/rm", "--", try p.join(&.{ tree, "local.env" }),
        }), tree, 10);
        if (!removed.ok()) return p.fail(removed.stderr);
    }
    const approved = try p.insert_call(
        session,
        "{\"kind\":\"cleanup\",\"id\":\"" ++ run_id ++ "\",\"how\":\"approve\"}",
    );
    var done: RunRow = .{};
    deadline = p.after(WAIT_MS);
    while (p.left_ms(deadline) > 0) {
        done = try cleanup_of(p, cleanup_sql);
        if (same(done.state, "done")) break;
        p.sleep(POLL_MS);
    }
    const mailed_after = try p.first(mail_sql);
    const gone = !p.exists(tree);
    const branch = try git(p, p.project, &.{ "rev-parse", "--verify", "-q", "ymir/" ++ run_id });
    c.close(p);
    p.kill(host.proc);
    p.kill(fake.proc);
    if (!base.ok()) return try p.print("git commit: {s}", .{Probe.opt(base.failure)});
    if (!started.ok()) return try p.print("sqlite3: {s}", .{Probe.opt(started.failure)});
    if (!is_done(row.state)) {
        return try p.print("the run is {s}: {s}", .{ Probe.opt(row.state), Probe.opt(row.data) });
    }
    if (!same(waiting.state, "waiting")) {
        return try p.print("before the approval the cleanup is {s}: {s}", .{
            Probe.opt(waiting.state), Probe.opt(waiting.data),
        });
    }
    if (!same(waiting.data, WAITS_WHY)) return try p.print(
        "the cleanup why: {s}",
        .{Probe.opt(waiting.data)},
    );
    if (mailed) |m| return try p.print("a cleanup mail to the parent: {s}", .{m});
    if (!kept) return "the tree went before the approval";
    if (!copied) return "local.env was not copied into the tree";
    if (!contains(
        dumped,
        "skipped missing inputs: nope.txt",
    )) return "no copy notice in the subagent's prompt";
    if (!committed.ok()) return try p.print(
        "git commit in the tree: {s}",
        .{Probe.opt(committed.failure)},
    );
    if (!approved.ok()) return try p.print("sqlite3: {s}", .{Probe.opt(approved.failure)});
    if (!same(done.state, "done")) {
        return try p.print("after the approval the cleanup is {s}: {s}", .{
            Probe.opt(done.state), Probe.opt(done.data),
        });
    }
    if (mailed_after) |m| return try p.print("a cleanup mail to the parent: {s}", .{m});
    if (!gone) return try p.print("the tree is still there: {s}", .{tree});
    if (!branch.ok()) return "the branch that is not merged went";
    return null;
}

/// The cleanup state and why of the run's row (in RunRow's state and data).
fn cleanup_of(p: *Probe, sql: []const u8) !RunRow {
    const rows = try p.project_rows(sql) orelse return .{};
    if (rows.len == 0) return .{};
    return .{ .state = rows[0][0], .data = rows[0][1] };
}

fn git(p: *Probe, dir: []const u8, args: []const []const u8) !common.RunResult {
    var tail: std.ArrayList([]const u8) = .empty;
    try tail.appendSlice(p.arena, &.{
        "/usr/bin/git", "-C", dir, "-c", "user.email=t@t", "-c", "user.name=t",
    });
    try tail.appendSlice(p.arena, args);
    return p.run(try p.clean(null, tail.items), p.project, 30);
}

/// orphan: the host runs with YMIR_PROC_HARNESS set to a stand-in harness, as a headless run
/// starts it. When the harness is gone, with no stop from the client, the host exits 0 and its
/// runner ends with it: no ymir-server process of the case's state root stays.
fn case_orphan(p: *Probe) !?[]const u8 {
    try p.guard(&.{});
    const harness = try p.spawn(try p.clean(null, &.{ "/bin/sleep", "60" }));
    const fake = try p.fake_start(&.{ "--text", "PONG" });
    const host = try p.host_start(fake.url, p.pid(harness), null);
    const c = try p.connect(host.socket, null);
    const session = try p.create(c);
    try p.subscribe(c, session, false);
    _ = try p.turn(c, session, "ping");
    const done = try c.completed(p, session, null);
    const before = try p.processes_of(p.state);
    p.kill(harness);
    const code = p.wait(host.proc, 5000);
    const why = try p.end_text(host.proc);
    var left = try p.processes_of(p.state);
    for (0..30) |_| {
        if (left == 0) break;
        p.sleep(100);
        left = try p.processes_of(p.state);
    }
    c.close(p);
    p.kill(host.proc);
    p.kill(fake.proc);
    if (done == null) return "no turn.completed";
    if (before < 2) return try p.print(
        "a host and a runner should run before the harness ends; saw {d}",
        .{before},
    );
    if (code != 0) {
        return try p.print("the host did not exit 0 after the harness ended: {s}", .{if (code) |n|
            try p.print("{d}", .{n})
        else
            why});
    }
    if (left > 0) return try p.print("{d} ymir-server processes of the state root remain", .{left});
    return null;
}

/// oracle: a call waits on a busy main. Host 1 runs a first subagent, so project.db is there when
/// main's runner opens. Host 2 streams slowly, so main's turn runs on; a call from the subagent to
/// main waits. After 30 s main publishes x-ymir/oracle {end false}; its seed is the path of a
/// seed file that exists. The probe acts as the app: it calls session/fork {side oracle, seed};
/// the host forks the oracle, whose oracleImport names the same seed, which becomes the handler
/// of main's calls and takes the call. The probe then removes the seed folder, as the app does.
/// An interrupt makes main idle: main publishes {end true}, the call is main's again (no
/// handler, unread), and the host stops the oracle's runner at once: no process of the oracle
/// session stays.
fn case_oracle(p: *Probe) !?[]const u8 {
    var fake = try p.fake_start(&.{ "--text", "DONE" });
    var host = try p.host_start(fake.url, null, null);
    var c = try p.connect(host.socket, null);
    const session = try p.create(c);
    const run_id = try p.subagent(c, session, "first");
    const first = try p.run_end(run_id);
    c.close(p);
    p.kill(host.proc);
    _ = p.wait(host.proc, 5000);
    p.kill(fake.proc);
    if (!is_done(first.state)) return try p.print(
        "the first subagent is {s}",
        .{Probe.opt(first.state)},
    );

    fake = try p.fake_start(&.{ "--deltas", "300", "--delay", "200", "--text", "tok " });
    host = try p.host_start(fake.url, null, null);
    c = try p.connect(host.socket, null);
    try p.subscribe(c, session, true);
    _ = try p.turn(c, session, "talk long");
    const delta = try c.wait(p, .{ .type = .@"item.delta" }, WAIT_MS);
    const question = "which db holds the runs?";
    const inserted = try p.sqlite_run(try p.project_db(), try p.print(
        "INSERT INTO mail (at, sender, recipient, text, call, kind, priority)" ++
            " VALUES ({d}, '{s}', 'sup:{s}', '{s}', 1, 'call', 'interrupt')",
        .{ p.now_ms(), Probe.opt(run_id), session, question },
    ), false);
    const started = Io.Timestamp.now(p.io, .awake);
    const ask: ?Value = if (inserted.ok())
        try c.wait(p, .{ .type = .@"x-ymir/oracle", .oracle_end = false }, 45000)
    else
        null;
    const ask_s = p.ms_since(started) / 1000;
    const seed_value = get(get(ask, "data"), "seed");
    const seed = text_of(seed_value);
    if (seed) |path| try p.guard(&.{path});
    const seed_text = if (seed) |path| try p.read_file(path) else null;
    var seed_head: ?[]const u8 = null;
    if (seed_text) |t| {
        var lines = std.mem.splitScalar(u8, t, '\n');
        seed_head = lines.first();
    }
    var forked: ?Value = null;
    if (ask != null) {
        forked = try c.call(p, "session/fork", try p.print(
            "{{\"session\":{s},\"side\":\"oracle\",\"seed\":{s},\"root\":{s}}}",
            .{ try p.q(session), try host_link.encode(
                p.arena,
                seed_value orelse .null,
            ), try p.q(p.project) },
        ));
    }
    const handler_sql = try p.print(
        "SELECT value FROM kv WHERE key = 'oracle_handler:sup:{s}'",
        .{session},
    );
    var handler: ?[]const u8 = null;
    const deadline = p.after(WAIT_MS);
    while (ask != null and p.left_ms(deadline) > 0) {
        handler = try p.first(handler_sql);
        if (handler) |h| if (std.mem.startsWith(u8, h, "o_")) break;
        p.sleep(POLL_MS);
    }
    const oracle_handler: ?[]const u8 = if (handler) |h|
        (if (std.mem.startsWith(u8, h, "o_")) h else null)
    else
        null;
    var import: ?Value = null;
    const forked_session = text_of(get(forked, "session"));
    if (forked_session) |fs| {
        const read = try c.call(p, "session/read", try p.print(
            "{{\"session\":{s},\"root\":{s}}}",
            .{ try p.q(fs), try p.q(p.project) },
        ));
        if (get(read, "settings")) |settings| if (settings == .array) {
            for (settings.array.items) |setting| {
                if (same(text_of(get(setting, "key")), "x-ymir/state")) {
                    import = get(get(setting, "value"), "oracleImport");
                }
            }
        };
    }
    if (seed_head != null) {
        Io.Dir.cwd().deleteTree(p.io, std.fs.path.dirname(seed.?) orelse seed.?) catch |err|
            return p.fail(try p.print("{s}: {t}", .{ seed.?, err }));
    }
    var ended: ?Value = null;
    var oracle_before: u32 = 0;
    var oracle_left: u32 = 0;
    if (ask != null) {
        if (oracle_handler) |h| oracle_before = try p.processes_of(h);
        _ = try p.session_call(c, "turn/interrupt", session);
        ended = try c.wait(p, .{ .type = .@"x-ymir/oracle", .oracle_end = true }, WAIT_MS);
        if (oracle_handler) |h| {
            oracle_left = try p.processes_of(h);
            for (0..50) |_| {
                if (oracle_left == 0) break;
                p.sleep(100);
                oracle_left = try p.processes_of(h);
            }
        }
    }
    const after = try p.first(handler_sql);
    // The call is main's again: no route to an oracle. An idle main may take it into a turn at
    // once.
    const call_rows = try p.project_rows(try p.print(
        "SELECT count(*) FROM kv WHERE key = 'route:' || (SELECT id FROM mail WHERE text = '{s}')",
        .{question},
    ));
    c.close(p);
    p.kill(host.proc);
    p.kill(fake.proc);
    if (delta == null) return "main's turn streams no delta";
    if (!inserted.ok()) return try p.print("sqlite3: {s}", .{Probe.opt(inserted.failure)});
    const a = ask orelse {
        const events = try c.text(p);
        return try p.print("no x-ymir/oracle ask: {s}", .{events[events.len -| TAIL_BYTES..]});
    };
    if (host_link.int(get(get(a, "data"), "generation")) != 1) {
        return try p.print(
            "the ask: {s}",
            .{try host_link.encode(p.arena, get(a, "data") orelse .null)},
        );
    }
    if (seed == null or !seed_path_ok(seed.?)) {
        return try p.print(
            "the seed is not the path of a seed file: {s}",
            .{try p.str(seed_value)},
        );
    }
    const head = try p.print(
        "{{\"type\":\"session\",\"oracleSeedVersion\":1,\"source\":\"{s}\"," ++
            "\"generation\":1,\"id\":\"",
        .{session},
    );
    if (seed_head == null or !contains(seed_head.?, head)) {
        return try p.print("the seed file's first line: {s}", .{Probe.opt(seed_head)});
    }
    const import_ok = get(import, "ok");
    if (import_ok == null or import_ok.? != .bool or !import_ok.?.bool or !same(
        text_of(get(import, "seed")),
        seed.?,
    )) {
        return try p.print(
            "the oracle's oracleImport: {s}",
            .{try host_link.encode(p.arena, import orelse .null)},
        );
    }
    if (forked_session == null or !same(handler, forked_session.?)) {
        return try p.print("the fork {s} is not the handler {s}", .{
            try host_link.encode(p.arena, forked orelse .null), Probe.opt(handler),
        });
    }
    const h = oracle_handler orelse return try p.print(
        "no oracle handles main's calls: {s}",
        .{Probe.opt(handler)},
    );
    if (ended == null) return "no x-ymir/oracle end after the interrupt";
    if (oracle_before < 1) return try p.print("no process of the oracle {s} ran", .{h});
    if (oracle_left > 0) {
        return try p.print(
            "{d} processes of the oracle {s} remain 5 s after the end",
            .{ oracle_left, h },
        );
    }
    if (after) |left| if (left.len > 0) return try p.print(
        "the handler stays after the end: {s}",
        .{left},
    );
    const call_rows_all = call_rows orelse &.{};
    if (call_rows_all.len == 0 or !same(call_rows_all[0][0], "0")) {
        return try p.print(
            "the call is still routed to the oracle: {s}",
            .{try rows_text(p.arena, call_rows)},
        );
    }
    try p.say(try p.print("oracle: from the call row to the ask {d:.1} s", .{ask_s}));
    return null;
}

fn run_body(p: *Probe, name: CaseName) !?[]const u8 {
    return switch (name) {
        .turn => case_turn(p),
        .stop => case_stop(p),
        .reopen => case_reopen(p),
        .approve => case_approve(p),
        .orphan => case_orphan(p),
        .subagents => case_subagents(p),
        .pin => case_pin(p),
        .policy => case_policy(p),
        .restart => case_restart(p),
        .cleanup => case_cleanup(p),
        .consult => case_consult(p),
        .parentstart => case_parentstart(p),
        .startpolicy => case_startpolicy(p),
        .oracle => case_oracle(p),
        .helpers => case_helpers(p),
        .group_cancel => group_end(p, .cancel),
        .group_stop => group_end(p, .stop),
        .group_restart => group_end(p, .restart),
        .open_history => case_open_history(p),
    };
}

/// The history sizes of `open_history`: the items and the bytes of each.
const HistorySize = enum {
    normal,
    large,

    fn rows(size: HistorySize) u32 {
        return switch (size) {
            .normal => 200,
            .large => 8000,
        };
    }

    /// The most ms from the subscribe to its snapshot.
    fn budget_ms(size: HistorySize) f64 {
        return switch (size) {
            .normal => 200,
            .large => 500,
        };
    }
};
const HISTORY_TEXT_BYTES = 8000;
const HISTORY_OPENS = 4;
const HISTORY_CHILDREN = 4;

/// Adds `rows` items, events and messages to a session of an ended host, as one long run leaves
/// them: the saved usage totals are older than all of them.
fn grow_history(p: *Probe, session: []const u8, rows: u32) !void {
    const db = try p.join(&.{ p.project, ".ymir", "local", "sessions", session, "session.db" });
    const sql = try p.print(
        "BEGIN; CREATE TEMP TABLE pad AS WITH RECURSIVE k(i) AS (SELECT 1 UNION ALL SELECT i + 1" ++
            " FROM k WHERE i < {[rows]d}) SELECT i, hex(zeroblob({[half]d})) AS t FROM k;" ++
            "INSERT INTO event (type, turn, item, author, at, data) SELECT e.type, e.turn," ++
            " 'grown-' || i, e.author, e.at, json_set(e.data, '$.data.text', t) FROM pad," ++
            " (SELECT * FROM event WHERE type = 'item.completed' ORDER BY seq DESC LIMIT 1) e;" ++
            "INSERT INTO item (id, seq, kind, data) SELECT 'grown-' || i, (SELECT MAX(seq) FROM" ++
            " event) - {[rows]d} + i, m.kind," ++
            " json_set(m.data, '$.id', 'grown-' || i, '$.text', t)" ++
            " FROM pad, (SELECT * FROM item WHERE kind = 'agent_message' LIMIT 1) m;" ++
            "INSERT INTO agent_message (at, data, ctx_window) SELECT a.at, json_set(a.data," ++
            " '$.content[0].text', t), a.ctx_window FROM pad, (SELECT * FROM agent_message" ++
            " WHERE json_extract(data, '$.role') = 'assistant' ORDER BY n DESC LIMIT 1) a;" ++
            "INSERT INTO event (type, turn, item, author, at, data) SELECT type, turn, item," ++
            " author, at, data FROM event WHERE type = 'turn.completed' LIMIT 1; COMMIT;",
        .{ .rows = rows, .half = HISTORY_TEXT_BYTES / 2 },
    );
    const done = try p.sqlite_run(db, sql, false);
    if (!done.ok()) return p.fail(done.stderr);
}

/// The ms from a subscribe of `session` to its snapshot, on a client of its own.
fn open_ms(p: *Probe, session: []const u8) !f64 {
    const c = try p.connect(p.socket, null);
    defer c.close(p);
    const params = try p.print(
        "{{\"session\":{s},\"root\":{s},\"snapshot\":\"auto\"}}",
        .{ try p.q(session), try p.q(p.project) },
    );
    const started = Io.Timestamp.now(p.io, .awake);
    const reply = try c.call(p, "session/subscribe", params);
    const ms = p.ms_since(started);
    if (get(get(reply, "snapshot"), "items") == null) return p.fail("the snapshot has no items");
    return ms;
}

/// open_history: a session without a runner gives its history in the budget, for a normal and a
/// large one, on an idle host and while other sessions run.
fn case_open_history(p: *Probe) !?[]const u8 {
    const fake = try p.fake_start(&.{ "--text", "PONG" });
    var host = try p.host_start(fake.url, null, null);
    const c = try p.connect(host.socket, null);
    var sessions: std.enums.EnumArray(HistorySize, []const u8) = .initUndefined();
    for (std.enums.values(HistorySize)) |size| {
        const session = try p.create(c);
        sessions.set(size, session);
        try p.subscribe(c, session, false);
        _ = try p.turn(c, session, "say PONG");
        if (try c.completed(p, session, .completed) == null) return "no turn.completed";
    }
    c.close(p);
    p.kill(host.proc);
    _ = p.wait(host.proc, 5000);
    for (std.enums.values(HistorySize)) |size| {
        try grow_history(p, sessions.get(size), size.rows());
    }

    const slow = try p.fake_start(&.{ "--deltas", "100000", "--delay", "20", "--text", "tok " });
    host = try p.host_start(slow.url, null, null);
    var late: ?[]const u8 = null;
    for ([_]u32{ 0, HISTORY_CHILDREN }) |children| {
        const busy = try p.connect(host.socket, null);
        for (0..children) |_| {
            const session = try p.create(busy);
            try p.subscribe(busy, session, false);
            _ = try p.turn(busy, session, "talk long");
            if (try busy.wait(p, .{ .session = session, .type = .@"item.delta" }, WAIT_MS) == null)
                return "a running session has no delta";
        }
        for (std.enums.values(HistorySize)) |size| {
            for (0..HISTORY_OPENS) |i| {
                const ms = try open_ms(p, sessions.get(size));
                try p.say(try p.print("open_history: {t}, {d} running, open {d}: {d:.1} ms", .{
                    size, children, i + 1, ms,
                }));
                if (ms > size.budget_ms()) late = try p.print(
                    "{t}, {d} running: the snapshot came after {d:.1} ms, budget {d:.0} ms",
                    .{ size, children, ms, size.budget_ms() },
                );
            }
        }
        busy.close(p);
    }
    p.kill(host.proc);
    p.kill(slow.proc);
    p.kill(fake.proc);
    return late;
}

/// One case: a fresh HOME with a git project; its body returns null or the reason it failed.
/// Returns true when the case passed.
fn run_case(p: *Probe, name: CaseName) !bool {
    const result = run_setup_and_body(p, name);
    var i = p.procs.items.len;
    while (i > 0) {
        i -= 1;
        p.procs.items[i].kill();
    }
    p.procs.clearRetainingCapacity();
    const why: ?[]const u8 = if (result) |reason| reason else |err| switch (err) {
        error.CaseFailed => p.why,
        else => @errorName(err),
    };
    if (why) |reason| {
        try p.out.print("FAIL {t}: {s}\n", .{ name, reason });
    } else {
        try p.out.print("ok   {t}\n", .{name});
    }
    try p.out.flush();
    return why == null;
}

fn run_setup_and_body(p: *Probe, name: CaseName) !?[]const u8 {
    p.home = try p.join(&.{ p.base, @tagName(name) });
    p.project = try p.join(&.{ p.home, "proj" });
    p.state = try p.join(&.{ p.home, "state" });
    p.tmp = try p.join(&.{ p.home, "tmp" });
    p.listen = try p.join(&.{ p.home, "s" });
    p.socket = try p.join(&.{ p.listen, "server.sock" });
    try p.check(p.base, null, &.{p.home});
    try p.check(p.home, null, &.{ p.project, p.state, p.tmp, p.listen });
    for ([_][]const u8{ p.project, p.state, p.tmp }) |dir| {
        Io.Dir.cwd().createDirPath(p.io, dir) catch |err|
            return p.fail(try p.print("{s}: {t}", .{ dir, err }));
    }
    const init = try p.run(
        try p.clean(null, &.{ "/usr/bin/git", "init", "-q", "--template=" }),
        p.project,
        10,
    );
    if (!init.ok()) return p.fail(init.stderr);
    return run_body(p, name);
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
    if (args.len < 2) {
        try output.print_err(USAGE, .{});
        return 2;
    }
    if (builtin.os.tag == .windows) {
        try output.print("skip all: the host does not run on Windows yet\n", .{});
        return 0;
    }
    var bin: []const u8 = args[1];
    if (!std.fs.path.isAbsolute(bin)) {
        bin = try common.join(arena, &.{ try std.process.currentPathAlloc(io, arena), bin });
    }
    var wanted_cases: std.enums.EnumSet(CaseName) = .empty;
    var wanted_skips: std.enums.EnumSet(Skipped) = .empty;
    for (args[2..]) |word| {
        // An unknown word selects nothing, as in the case table of the script.
        if (std.meta.stringToEnum(CaseName, word)) |name| wanted_cases.insert(name);
        if (std.meta.stringToEnum(Skipped, word)) |name| wanted_skips.insert(name);
    }
    const all = args.len == 2;

    var failure: safe_root.Failure = .{};
    const base = safe_root.create(arena, io, &failure) catch |err| {
        try output.print_err("safe-root: {s}{s}: {s}\n", .{
            failure.path, failure.suffix, safe_root.describe(err),
        });
        return 1;
    };
    var case_arena: std.heap.ArenaAllocator = .init(init.gpa);
    defer case_arena.deinit();
    var p: Probe = .{
        .arena = case_arena.allocator(),
        .io = io,
        .out = &out_file.interface,
        .bin = bin,
        .base = base,
        .harness = try arena.print("{d}", .{std.c.getpid()}),
    };
    var failed: u32 = 0;
    for (std.enums.values(CaseName)) |name| {
        if (!all and !wanted_cases.contains(name)) continue;
        if (!try run_case(&p, name)) failed += 1;
        p.procs = .empty;
        _ = case_arena.reset(.retain_capacity);
    }
    for (std.enums.values(Skipped)) |name| {
        if (wanted_skips.contains(name)) try output.print("skip {t}: {s}\n", .{ name, name.why() });
    }
    safe_root.check(arena, io, .{ .root = base }, &failure) catch |err| {
        try output.print_err("safe-root: {s}{s}: {s}\n", .{
            failure.path, failure.suffix, safe_root.describe(err),
        });
        return 1;
    };
    try Io.Dir.cwd().deleteTree(io, base);
    return if (failed == 0) 0 else 1;
}

test {
    _ = host_link;
}

test "hostlink probe reads the start lines, the records and the seed path" {
    // no reference test: build tool moved from tools/hostlink_probe.lua; proof:
    // hostlink_probe-lua.txt and hostlink_probe-zig.txt in the lane's run folder
    try std.testing.expectEqualStrings(
        "http://127.0.0.1:4100/v1",
        fake_url("listening on http://127.0.0.1:4100/v1").?,
    );
    try std.testing.expectEqual(null, fake_url("listening on http://127.0.0.1:/v1"));
    try std.testing.expectEqualStrings(
        "/r/s/server.sock",
        ready_socket("ready unix:/r/s/server.sock").?,
    );
    try std.testing.expectEqual(null, ready_socket("ready unix:/r/s 1"));
    try std.testing.expectEqualStrings("123", record_owner("o123.45-g678.9").?);
    try std.testing.expectEqual(null, record_owner("o123.45-g678"));
    try std.testing.expectEqual(null, record_owner("x123.45-g678.9"));
    try std.testing.expect(record_names("4242.17\n", "4242"));
    try std.testing.expect(!record_names("42421.17\n", "4242"));
    try std.testing.expect(!record_names("4242.17", "4242"));
    try std.testing.expectEqualStrings("77", number_line("77\n").?);
    try std.testing.expectEqual(null, number_line("77"));
    try std.testing.expectEqual(3, count_numbers("12\n345\n6\n"));
    try std.testing.expect(seed_path_ok("/t/oracle/.oracle-ab12-cd-4ef0-01-ff/context.jsonl"));
    try std.testing.expect(!seed_path_ok("/t/oracle/.oracle-ab12-cd-5ef0-01-ff/context.jsonl"));
    try std.testing.expect(!seed_path_ok("/t/oracles/.oracle-ab12-cd-4ef0-01-ff/context.jsonl"));
    try std.testing.expect(!seed_path_ok("/t/oracle/.oracle-ab12-cd-4ef0-01/context.jsonl"));
    const quoted = try sql_text(std.testing.allocator, "a'b");
    defer std.testing.allocator.free(quoted);
    try std.testing.expectEqualStrings("a''b", quoted);
}
