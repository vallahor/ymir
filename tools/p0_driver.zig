//! P1 process driver: request plus reply, an 8-client fan-out and a 960 KiB request and
//! reply, through the socket of a host under test.
//!
//!   zig build p0_driver -- HOST_BIN FAKE_BIN
//!
//! HOST_BIN is the server under test; FAKE_BIN runs `fake-provider`. The driver checks its
//! private root with shared/safe_root.zig before each launch. The host and the fake provider
//! get this process as their harness (`YMIR_PROC_HARNESS`), so they end with it.
const std = @import("std");
const Io = std.Io;
const common = @import("gate/common.zig");
const safe_root = @import("safe_root");

const USAGE = "usage: p0_driver HOST_BIN FAKE_BIN\n";
/// Timed request and reply calls per method, after `WARMUP_CALLS`.
const CALLS = 2000;
const WARMUP_CALLS = 200;
/// Clients that subscribe in the fan-out, beside the first one.
const FANOUT_CLIENTS = 8;
/// Rounds of the big settings write and read; the first `BIG_WARMUP_ROUNDS` are not kept.
const BIG_ROUNDS = 23;
const BIG_WARMUP_ROUNDS = 3;
/// The big value: a 1 KiB text (this piece 64 times) 960 times.
const BIG_PIECE = "abcdefghijklmnop";
const BIG_PIECES = 64 * 960;
/// The whole run; past it the driver exits and the lifeline ends its children.
const DRIVER_SECONDS_MAX = 600;
/// Lines that a child prints before its address line.
const START_LINES_MAX = 1000;
/// The longest line on the socket (the big settings reply is about 960 KiB).
const LINE_BYTES_MAX = 4 << 20;
/// Lines read for one reply, or for one turn of the fan-out.
const LINES_MAX = 1 << 22;
const START_LINE_BYTES_MAX = 4096;
const FAILURE_BYTES_MAX = 300;
const SKIP_BYTES_MAX = 200;
const GIT_SECONDS_MAX = 15;
const PS_SECONDS_MAX = 10;

const Driver = struct {
    arena: std.mem.Allocator,
    io: Io,
    root: []const u8,
    home: []const u8,
    tmp: []const u8,
    state: []const u8,
    project: []const u8,
    harness: []const u8,
    host_bin: []const u8,
    fake_bin: []const u8,
    rows: std.ArrayList([]const u8) = .empty,

    /// Checks the root, the fixture project and the paths a launch uses.
    fn guard(d: *Driver, repo: ?[]const u8, extra: []const []const u8) !void {
        var paths: std.ArrayList([]const u8) = .empty;
        try paths.appendSlice(d.arena, &.{ d.project, d.home, d.tmp, d.state });
        try paths.appendSlice(d.arena, extra);
        var failure: safe_root.Failure = .{};
        safe_root.check(d.arena, d.io, .{
            .root = d.root,
            .project = repo,
            .paths = paths.items,
        }, &failure) catch |err| {
            std.debug.print("safe-root: {s}{s}: {s}\n", .{
                failure.path, failure.suffix, safe_root.describe(err),
            });
            return error.UnsafeRoot;
        };
    }

    /// argv in an empty environment with the private root and this process as the harness.
    fn clean(d: *Driver, tail: []const []const u8) ![]const []const u8 {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(d.arena, &.{
            "/usr/bin/env",
            "-i",
            "PATH=/usr/bin:/bin",
            "GIT_CONFIG_NOSYSTEM=1",
            try d.arena.print("HOME={s}", .{d.home}),
            try d.arena.print("TMPDIR={s}", .{d.tmp}),
            try d.arena.print("YMIR_STATE_DIR={s}", .{d.state}),
            try d.arena.print("{s}={s}", .{ safe_root.HARNESS_ENV, d.harness }),
        });
        try argv.appendSlice(d.arena, tail);
        return argv.items;
    }

    fn spawn(d: *Driver, argv: []const []const u8) !std.process.Child {
        return std.process.spawn(d.io, .{
            .argv = argv,
            .cwd = .{ .path = d.project },
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .inherit,
        });
    }

    /// Starts the fake provider; returns it and its base URL.
    fn fake_start(d: *Driver, args: []const []const u8, url: *[]const u8) !std.process.Child {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(d.arena, &.{ d.fake_bin, "fake-provider" });
        try argv.appendSlice(d.arena, args);
        try d.guard(d.project, &.{});
        var child = try d.spawn(try d.clean(argv.items));
        errdefer child.kill(d.io);
        var buffer: [START_LINE_BYTES_MAX]u8 = undefined;
        var reader = child.stdout.?.reader(d.io, &buffer);
        const line = reader.interface.takeDelimiter('\n') catch null;
        url.* = try d.arena.dupe(u8, fake_url(line orelse "") orelse {
            std.debug.print("unexpected fake provider address: {s}\n", .{line orelse "nil"});
            return error.FakeProvider;
        });
        return child;
    }

    /// Starts a host on ROOT/NAME; returns it and its socket path.
    fn host_start(
        d: *Driver,
        url: []const u8,
        name: []const u8,
        socket: *[]const u8,
    ) !std.process.Child {
        const listen = try common.join(d.arena, &.{ d.root, name });
        const zig_socket = try common.join(d.arena, &.{ listen, "server.sock" });
        try d.guard(d.project, &.{ listen, zig_socket });
        var child = try d.spawn(try d.clean(&.{
            try d.arena.print("YMIR_PROVIDER_FAKE_URL={s}", .{url}),
            "YMIR_PROVIDER_FAKE_MODELS=m",
            "YMIR_MODEL=fake/m",
            d.host_bin,
            "--host",
            "--listen",
            try d.arena.print("unix:{s}", .{listen}),
            "--project",
            d.project,
            "--state",
            d.state,
        }));
        errdefer child.kill(d.io);
        var buffer: [START_LINE_BYTES_MAX]u8 = undefined;
        var reader = child.stdout.?.reader(d.io, &buffer);
        var ready: ?[]const u8 = null;
        for (0..START_LINES_MAX) |_| {
            const line = reader.interface.takeDelimiter('\n') catch null orelse break;
            if (std.mem.startsWith(u8, line, "ready unix:")) {
                ready = line;
                break;
            }
        }
        const path = ready_socket(ready orelse "") orelse "";
        if (!std.mem.eql(u8, path, listen) and !std.mem.eql(u8, path, zig_socket)) {
            std.debug.print("unexpected host socket: {s}\n", .{ready orelse "nil"});
            return error.HostSocket;
        }
        socket.* = try d.arena.dupe(u8, path);
        return child;
    }

    fn connect(d: *Driver, socket: []const u8) !*Client {
        try d.guard(d.project, &.{socket});
        const address = try Io.net.UnixAddress.init(socket);
        const c = try d.arena.create(Client);
        c.* = .{ .io = d.io, .stream = try address.connect(d.io) };
        c.reader = c.stream.reader(d.io, try d.arena.alloc(u8, LINE_BYTES_MAX));
        c.writer = c.stream.writer(d.io, try d.arena.alloc(u8, 64 << 10));
        const r = try c.call(d.arena, "initialize",
            \\{"protocol_version":1,"client_info":{"name":"p1_driver","version":"0"}}
        );
        if (field(r.result, "server_info")) |info| {
            if (field(info, "pid")) |pid| if (pid == .integer) {
                c.pid = pid.integer;
            };
        }
        try c.send("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}");
        return c;
    }

    fn emit(d: *Driver, name: []const u8, value: f64, unit: []const u8, extra: []const u8) !void {
        try d.rows.append(d.arena, try d.arena.print("{s:<34} {d:>12.3} {s} {s}", .{
            name, value, unit, extra,
        }));
    }

    /// The host's CPU time in ms, from `ps -o cputime=` (10 ms steps).
    fn cpu_ms(d: *Driver, pid: i64) !f64 {
        const r = try common.run(d.arena, d.io, &.{
            "/bin/ps", "-o", "cputime=", "-p", try d.arena.print("{d}", .{pid}),
        }, .{ .timeout_seconds = PS_SECONDS_MAX });
        return cputime_ms(r.stdout) orelse {
            std.debug.print("ps cputime: {s}\n", .{r.stdout});
            return error.CpuTime;
        };
    }
};

/// One connection to the host: JSON-RPC lines.
const Client = struct {
    io: Io,
    stream: Io.net.Stream,
    reader: Io.net.Stream.Reader = undefined,
    writer: Io.net.Stream.Writer = undefined,
    id: u32 = 0,
    pid: ?i64 = null,
    /// Why the last call had no result.
    failure: []const u8 = "",

    fn send(c: *Client, line: []const u8) !void {
        try c.writer.interface.writeAll(line);
        try c.writer.interface.writeByte('\n');
        try c.writer.interface.flush();
    }

    /// The next line without its newline; valid until the next read.
    fn recv(c: *Client) ![]const u8 {
        const line = try c.reader.interface.takeDelimiterInclusive('\n');
        return line[0 .. line.len - 1];
    }

    /// Sends a request and returns the `result` of its reply, decoded into `scratch`.
    fn call(c: *Client, scratch: std.mem.Allocator, method: []const u8, params: []const u8) !Reply {
        c.id += 1;
        try c.send(try scratch.print(
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"{s}\",\"params\":{s}}}",
            .{ c.id, method, params },
        ));
        var want_buffer: [32]u8 = undefined;
        const want = try std.mem.print(&want_buffer, "\"id\":{d},", .{c.id});
        for (0..LINES_MAX) |_| {
            const line = try c.recv();
            if (std.mem.find(u8, line, want) == null) continue;
            if (std.mem.find(u8, line, "\"method\":\"event\"") != null) continue;
            const value = try std.json.parseFromSliceLeaky(std.json.Value, scratch, line, .{});
            const result = field(value, "result") orelse {
                c.failure = try scratch.print("{s}: {s}", .{
                    method, line[0..@min(line.len, FAILURE_BYTES_MAX)],
                });
                return error.NoResult;
            };
            return .{ .result = result, .bytes = line.len };
        }
        return error.TooManyLines;
    }

    /// Sends a prepared request and waits for its result line, with no decode.
    fn raw(c: *Client, template: Template) !usize {
        c.id += 1;
        var buffer: [1024]u8 = undefined;
        const request = try std.mem.print(&buffer, "{s}{d}{s}", .{
            template.head, c.id, template.tail,
        });
        try c.send(request);
        var want_buffer: [32]u8 = undefined;
        const want = try std.mem.print(&want_buffer, "\"id\":{d},", .{c.id});
        for (0..LINES_MAX) |_| {
            const line = try c.recv();
            if (std.mem.find(u8, line, want) == null) continue;
            if (std.mem.find(u8, line, "\"result\"") != null) return line.len;
        }
        return error.TooManyLines;
    }

    /// Reads up to the turn's end; returns the event lines it read.
    fn until_completed(c: *Client) !u64 {
        var events: u64 = 0;
        for (0..LINES_MAX) |_| {
            const line = try c.recv();
            if (std.mem.find(u8, line, "\"method\":\"event\"") != null) events += 1;
            if (std.mem.find(u8, line, "\"turn.completed\"") != null) return events;
        }
        return error.TooManyLines;
    }
};

const Reply = struct { result: std.json.Value, bytes: usize };

/// A request line split at its id.
const Template = struct { head: []const u8, tail: []const u8 };

fn field(value: std.json.Value, name: []const u8) ?std.json.Value {
    if (value != .object) return null;
    return value.object.get(name);
}

/// The session id of a session/create result: a string, or an object with `id`.
fn session_of(result: std.json.Value) ![]const u8 {
    const session = field(result, "session") orelse return error.NoSession;
    const id = if (session == .object)
        field(session, "id") orelse return error.NoSession
    else
        session;
    if (id != .string) return error.NoSession;
    return id.string;
}

/// The base URL of "listening on http://127.0.0.1:PORT/v1", or null.
fn fake_url(line: []const u8) ?[]const u8 {
    const prefix = "listening on ";
    const host = "http://127.0.0.1:";
    if (!std.mem.startsWith(u8, line, prefix)) return null;
    const url = line[prefix.len..];
    if (!std.mem.startsWith(u8, url, host) or !std.mem.endsWith(u8, url, "/v1")) return null;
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

/// The ms of the first "M:S.ss" in `ps -o cputime=` output, or null.
fn cputime_ms(text: []const u8) ?f64 {
    const colon = std.mem.findScalar(u8, text, ':') orelse return null;
    var start = colon;
    while (start > 0 and std.ascii.isDigit(text[start - 1])) start -= 1;
    var end = colon + 1;
    while (end < text.len and (std.ascii.isDigit(text[end]) or text[end] == '.')) end += 1;
    if (start == colon or end == colon + 1) return null;
    const minutes = std.fmt.parseFloat(f64, text[start..colon]) catch return null;
    const seconds = std.fmt.parseFloat(f64, text[colon + 1 .. end]) catch return null;
    return (minutes * 60 + seconds) * 1000;
}

/// The sample at the ceiling rank `p` of `samples` (sorted in place).
fn percentile(samples: []f64, p: f64) f64 {
    std.debug.assert(samples.len > 0);
    std.mem.sort(f64, samples, {}, std.sort.asc(f64));
    const n: f64 = @floatFromInt(samples.len);
    const rank: usize = @intFromFloat(@max(1, @ceil(n * p)));
    return samples[rank - 1];
}

fn micros_since(io: Io, start: Io.Timestamp) f64 {
    const ns: f64 = @floatFromInt(start.untilNow(io, .awake).nanoseconds);
    return ns / std.time.ns_per_us;
}

fn watchdog(io: Io) Io.Cancelable!void {
    try io.sleep(.fromSeconds(DRIVER_SECONDS_MAX), .awake);
    std.debug.print("p0_driver: over {d} s; the lifeline ends the host and the fake provider\n", .{
        DRIVER_SECONDS_MAX,
    });
    std.process.exit(1);
}

/// Request plus reply: `CALLS` timed calls of method after the warmups.
fn loop(d: *Driver, c: *Client, method: []const u8, session: []const u8) !void {
    const template: Template = .{
        .head = "{\"jsonrpc\":\"2.0\",\"id\":",
        .tail = try d.arena.print(",\"method\":\"{s}\",\"params\":{{\"session\":{f}}}}}", .{
            method, std.json.fmt(session, .{}),
        }),
    };
    for (0..WARMUP_CALLS) |_| _ = try c.raw(template);
    const samples = try d.arena.alloc(f64, CALLS);
    const total_start = Io.Timestamp.now(d.io, .awake);
    for (samples) |*sample| {
        const start = Io.Timestamp.now(d.io, .awake);
        _ = try c.raw(template);
        sample.* = micros_since(d.io, start);
    }
    const mean = micros_since(d.io, total_start) / CALLS;
    const name = try d.arena.dupe(u8, method);
    std.mem.replaceScalar(u8, name, '/', '_');
    const p95 = percentile(samples, 0.95);
    try d.emit(
        try d.arena.print("request_reply_{s}", .{name}),
        percentile(samples, 0.5),
        "us/op p50",
        try d.arena.print("p95 {d:.1} mean {d:.1} n {d}", .{ p95, mean, CALLS }),
    );
}

fn drive(d: *Driver) !void {
    try d.guard(null, &.{});
    for ([_][]const u8{ d.home, d.tmp, d.state, d.project }) |dir| {
        try Io.Dir.createDirAbsolute(d.io, dir, .default_dir);
    }
    try d.guard(null, &.{});
    const init = try common.run(d.arena, d.io, try d.clean(&.{
        "/usr/bin/git", "init", "-q", "--template=",
    }), .{ .cwd = d.project, .timeout_seconds = GIT_SECONDS_MAX });
    if (!init.ok()) {
        std.debug.print("git init: {s} {s}\n", .{ init.failure orelse "", init.stderr });
        return error.GitInit;
    }
    const session_root = try d.arena.print("{{\"root\":{f}}}", .{std.json.fmt(d.project, .{})});

    // A 20,000-delta turn for the fan-out.
    var url: []const u8 = "";
    var fake = try d.fake_start(&.{ "--deltas", "20000", "--text", "t " }, &url);
    defer fake.kill(d.io);
    var socket: []const u8 = "";
    var host = try d.host_start(url, "s1", &socket);
    defer host.kill(d.io);
    const c = try d.connect(socket);
    const session = try d.arena.dupe(u8, try session_of(
        (try c.call(d.arena, "session/create", session_root)).result,
    ));
    const session_json = try d.arena.print("{f}", .{std.json.fmt(session, .{})});
    _ = try c.call(d.arena, "session/subscribe", try d.arena.print(
        "{{\"session\":{s},\"after_seq\":0}}",
        .{session_json},
    ));

    // Request plus reply: participants/list (host) and session/stats (runner).
    try loop(d, c, "participants/list", session);
    try loop(d, c, "session/stats", session);

    // Fan-out: 8 more clients subscribe; one turn streams the deltas.
    const subscribe = try d.arena.print("{{\"session\":{s}}}", .{session_json});
    var clients: [FANOUT_CLIENTS]*Client = undefined;
    for (&clients) |*client| {
        client.* = try d.connect(socket);
        _ = try client.*.call(d.arena, "session/subscribe", subscribe);
    }
    const pid = c.pid orelse return error.NoServerPid;
    const cpu_start = try d.cpu_ms(pid);
    const fanout_start = Io.Timestamp.now(d.io, .awake);
    _ = try c.call(d.arena, "turn/start", try d.arena.print(
        "{{\"session\":{s},\"input\":{{\"text\":\"stream\"}}}}",
        .{session_json},
    ));
    var events: u64 = 0;
    for (clients) |client| events += try client.until_completed();
    const wall_ms = micros_since(d.io, fanout_start) / 1000;
    _ = try c.until_completed();
    const cpu_end = try d.cpu_ms(pid);
    const events_float: f64 = @floatFromInt(events);
    try d.emit("fanout_8_events_delivered", events_float, "events", try d.arena.print(
        "wall {d:.1} ms",
        .{wall_ms},
    ));
    try d.emit(
        "fanout_8_host_cpu_per_event",
        (cpu_end - cpu_start) * 1000 / events_float,
        "us host CPU per delivered event",
        try d.arena.print("host cpu {d:.0} ms (ps cputime, 10 ms steps)", .{cpu_end - cpu_start}),
    );
    for (clients) |client| {
        _ = try client.call(d.arena, "session/unsubscribe", subscribe);
        client.stream.close(d.io);
    }
    c.stream.close(d.io);
    host.kill(d.io);
    fake.kill(d.io);

    // The big request and reply: a session setting written, then read back (both through
    // the runner). 960 KiB, as the script driver sent it.
    var url2: []const u8 = "";
    var fake2 = try d.fake_start(&.{ "--text", "ok" }, &url2);
    defer fake2.kill(d.io);
    var host2 = try d.host_start(url2, "s2", &socket);
    defer host2.kill(d.io);
    const c2 = try d.connect(socket);
    const s2 = try d.arena.print("{f}", .{std.json.fmt(try session_of(
        (try c2.call(d.arena, "session/create", session_root)).result,
    ), .{})});
    const big = try d.arena.alloc(u8, BIG_PIECE.len * BIG_PIECES);
    for (0..BIG_PIECES) |i| @memcpy(big[i * BIG_PIECE.len ..][0..BIG_PIECE.len], BIG_PIECE);
    const write_params = try d.arena.print(
        "{{\"session\":{s},\"scope\":\"session\",\"key\":\"p0_big\",\"value\":\"{s}\"}}",
        .{ s2, big },
    );
    const read_params = try d.arena.print(
        "{{\"session\":{s},\"scope\":\"session\",\"keys\":[\"p0_big\"]}}",
        .{s2},
    );
    var scratch_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    if (c2.call(scratch, "settings/write", write_params)) |_| {
        var writes: [BIG_ROUNDS - BIG_WARMUP_ROUNDS]f64 = undefined;
        var reads: [BIG_ROUNDS - BIG_WARMUP_ROUNDS]f64 = undefined;
        var bytes: usize = 0;
        for (0..BIG_ROUNDS) |round| {
            _ = scratch_state.reset(.retain_capacity);
            var start = Io.Timestamp.now(d.io, .awake);
            _ = try c2.call(scratch, "settings/write", write_params);
            const write_us = micros_since(d.io, start);
            start = Io.Timestamp.now(d.io, .awake);
            const reply = try c2.call(scratch, "settings/read", read_params);
            const read_us = micros_since(d.io, start);
            if (round >= BIG_WARMUP_ROUNDS) {
                writes[round - BIG_WARMUP_ROUNDS] = write_us;
                reads[round - BIG_WARMUP_ROUNDS] = read_us;
            }
            bytes = reply.bytes;
        }
        const write_p95 = percentile(&writes, 0.95);
        try d.emit(
            "big_request_settings_write",
            percentile(&writes, 0.5),
            "us p50",
            try d.arena.print("p95 {d:.0} request {d} bytes n {d}", .{
                write_p95, big.len, writes.len,
            }),
        );
        const read_p95 = percentile(&reads, 0.95);
        try d.emit("big_reply_settings_read", percentile(&reads, 0.5), "us p50", try d.arena.print(
            "p95 {d:.0} reply {d} bytes n {d}",
            .{ read_p95, bytes, reads.len },
        ));
    } else |err| {
        const why = if (err == error.NoResult) c2.failure else @errorName(err);
        try d.emit("big_request_reply", 0, "skipped", why[0..@min(why.len, SKIP_BYTES_MAX)]);
    }
    c2.stream.close(d.io);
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
    if (args.len != 3) {
        try output.print_err(USAGE, .{});
        return 2;
    }
    // The build step passes the binaries relative to the repository root; the children run
    // in the fixture project, so they get absolute paths.
    var bins: [2][]const u8 = .{ args[1], args[2] };
    for (&bins) |*bin| {
        if (!std.fs.path.isAbsolute(bin.*)) {
            const cwd = try std.process.currentPathAlloc(io, arena);
            bin.* = try common.join(arena, &.{ cwd, bin.* });
        }
    }
    var failure: safe_root.Failure = .{};
    const root = safe_root.create(arena, io, &failure) catch |err| {
        try output.print_err("safe-root: {s}{s}: {s}\n", .{
            failure.path, failure.suffix, safe_root.describe(err),
        });
        return 1;
    };
    var watch = try io.concurrent(watchdog, .{io});
    // The cancel ends the sleep, so Canceled is the normal result.
    defer watch.cancel(io) catch |err| switch (err) {
        error.Canceled => {},
    };
    var d: Driver = .{
        .arena = arena,
        .io = io,
        .root = root,
        .home = try common.join(arena, &.{ root, "h" }),
        .tmp = try common.join(arena, &.{ root, "t" }),
        .state = try common.join(arena, &.{ root, "state" }),
        .project = try common.join(arena, &.{ root, "p" }),
        // A harness given by its pid alone: the children read its start time now.
        .harness = try arena.print("{d}", .{std.c.getpid()}),
        .host_bin = bins[0],
        .fake_bin = bins[1],
    };
    drive(&d) catch |err| {
        try output.print_err("p0_driver: {t}; the root {s} stays\n", .{ err, root });
        return 1;
    };
    for (d.rows.items) |row| try output.print("{s}\n", .{row});
    safe_root.check(arena, io, .{ .root = root }, &failure) catch |err| {
        try output.print_err("safe-root: {s}{s}: {s}\n", .{
            failure.path, failure.suffix, safe_root.describe(err),
        });
        return 1;
    };
    try Io.Dir.cwd().deleteTree(io, root);
    return 0;
}

test "p0 driver reads the start lines, the ps cputime and the percentile" {
    // no reference test: build tool moved from tools/p0_driver.lua; proof:
    // p0_driver-lua.txt and p0_driver-zig.txt in the lane's run folder
    try std.testing.expectEqualStrings(
        "http://127.0.0.1:4100/v1",
        fake_url("listening on http://127.0.0.1:4100/v1").?,
    );
    try std.testing.expectEqual(null, fake_url("listening on http://127.0.0.1:/v1"));
    try std.testing.expectEqual(null, fake_url("listening on http://localhost:4100/v1"));
    try std.testing.expectEqualStrings(
        "/r/s1/server.sock",
        ready_socket("ready unix:/r/s1/server.sock").?,
    );
    try std.testing.expectEqual(null, ready_socket("ready unix:/r/s 1"));
    try std.testing.expectEqual(null, ready_socket("ready tcp:1"));
    try std.testing.expectEqual(770.0, cputime_ms("   0:00.77\n").?);
    try std.testing.expectEqual(62_500.0, cputime_ms("1:02.50").?);
    try std.testing.expectEqual(null, cputime_ms("none"));
    var samples = [_]f64{ 5, 1, 4, 2, 3 };
    try std.testing.expectEqual(3.0, percentile(&samples, 0.5));
    try std.testing.expectEqual(5.0, percentile(&samples, 0.95));
    var one = [_]f64{7};
    try std.testing.expectEqual(7.0, percentile(&one, 0.0));
}
