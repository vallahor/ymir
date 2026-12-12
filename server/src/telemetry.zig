//! The bench telemetry files. Three environment names each name a file; the runner reads them
//! once at its start (`Files.of_env`):
//! - `YMIR_RUN_STATS`: one `run_stats` line at the end of each run (one turn of the agent) and
//!   one `call_stats` line after each model request of the turn.
//! - `YMIR_CALL_BODY`: each request body replaces the file (no headers, so no key).
//! - `YMIR_HTTP_LOG`: one line per HTTP attempt with the transport timings in ms.
//! Each line is one append of at most `LINE_BYTES_MAX` bytes, so the lines of several runner
//! processes do not mix. A write that fails logs once per file and never fails the turn.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Writer = std.Io.Writer;
pub const RouteTrace = @import("RouteTrace.zig");

/// Only the single-producer in-process driver installs this sink. Normal binaries have
/// neither a clock read nor a recorder. The driver restores the action before stepping a turn.
pub inline fn route_trace() ?*RouteTrace {
    const root = @import("root");
    return if (@hasDecl(root, "active_route_trace")) root.active_route_trace() else null;
}

test {
    _ = RouteTrace;
}
const codec = @import("wire/codec.zig");
const cache_watch = @import("agent/cache_watch.zig");

/// The longest line; a longer one is dropped with the write-failure log.
pub const LINE_BYTES_MAX = 16 * 1024;
/// The tools that a `run_stats` line counts by name; more names are not counted.
pub const TOOLS_MAX = 32;
pub const TOOL_NAME_BYTES_MAX = 64;
/// The longest error text of a `call_stats` line; a longer one is cut.
pub const ERROR_BYTES_MAX = 256;

pub const Kind = enum { run_stats, call_body, http_log };

const ENV_NAMES = std.enums.EnumArray(Kind, []const u8).init(.{
    .run_stats = "YMIR_RUN_STATS",
    .call_body = "YMIR_CALL_BODY",
    .http_log = "YMIR_HTTP_LOG",
});

/// A failed write logs once per file kind for the whole process.
var warned = std.enums.EnumArray(Kind, std.atomic.Value(bool)).initFill(.init(false));

/// The file paths; empty: that file is off. The strings live as long as the environment map.
pub const Files = struct {
    run_stats: []const u8 = "",
    call_body: []const u8 = "",
    http_log: []const u8 = "",

    pub fn of_env(env: *const std.process.Environ.Map) Files {
        return .{
            .run_stats = env.get(ENV_NAMES.get(.run_stats)) orelse "",
            .call_body = env.get(ENV_NAMES.get(.call_body)) orelse "",
            .http_log = env.get(ENV_NAMES.get(.http_log)) orelse "",
        };
    }
};

const AppendError = error{ NameTooLong, OpenFailed, WriteFailed } ||
    std.Io.File.OpenError || std.Io.File.LengthError || std.Io.File.WritePositionalError;
/// The errors of a telemetry write: an append, a replace, or a line over `LINE_BYTES_MAX`.
const WriteError = AppendError || std.Io.Dir.WriteFileError || error{LineTooLong};

/// Appends one line (with its line end) to `path`. Empty path: nothing.
pub fn append(io: std.Io, kind: Kind, path: []const u8, line: []const u8) void {
    if (path.len == 0) return;
    assert(line.len <= LINE_BYTES_MAX);
    append_bytes(io, path, line) catch |err| warn_once(kind, path, err);
}

fn append_bytes(io: std.Io, path: []const u8, bytes: []const u8) AppendError!void {
    if (builtin.os.tag == .windows) {
        // No append mode in std.Io: the write goes at the end the file has now.
        const file = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = false });
        defer file.close(io);
        try file.writePositionalAll(io, bytes, try file.length(io));
        return;
    }
    // O_APPEND: each write goes at the end, also with other processes writing the same file.
    var buffer: [std.Io.Dir.max_path_bytes:0]u8 = undefined;
    if (path.len >= buffer.len) return error.NameTooLong;
    @memcpy(buffer[0..path.len], path);
    buffer[path.len] = 0;
    const fd = std.c.open(
        buffer[0..path.len :0],
        .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .CLOEXEC = true },
        @as(std.c.mode_t, 0o600),
    );
    if (fd < 0) return error.OpenFailed;
    defer _ = std.c.close(fd);
    const written = std.c.write(fd, bytes.ptr, bytes.len);
    if (written < 0 or @as(usize, @intCast(written)) != bytes.len) return error.WriteFailed;
}

/// Replaces the file at `path` with `bytes`. Empty path: nothing.
pub fn replace(io: std.Io, kind: Kind, path: []const u8, bytes: []const u8) void {
    if (path.len == 0) return;
    std.Io.Dir.cwd().writeFile(
        io,
        .{ .sub_path = path, .data = bytes },
    ) catch |err| warn_once(kind, path, err);
}

fn warn_once(kind: Kind, path: []const u8, err: WriteError) void {
    if (warned.getPtr(kind).swap(true, .monotonic)) return;
    std.log.warn(
        "telemetry: {s} ({s}) was not written: {t}; later failures are not logged",
        .{ ENV_NAMES.get(kind), path, err },
    );
}

/// Milliseconds from `from` to `to` (nanoseconds of one clock); -1 when a point is missing.
pub fn span_ms(from: ?u64, to: ?u64) f64 {
    const start = from orelse return -1;
    const end = to orelse return -1;
    return ns_ms(end -| start);
}

pub fn ns_ms(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / std.time.ns_per_ms;
}

/// The scheme, host and port of a URL: the text before the path.
pub fn origin_of(url: []const u8) []const u8 {
    const host_at = if (std.mem.find(u8, url, "://")) |at| at + 3 else 0;
    const path_at = std.mem.findScalarPos(u8, url, host_at, '/') orelse url.len;
    return url[0..path_at];
}

/// The identity of the lines: the model, the session and the time.
pub const Meta = struct {
    /// Milliseconds since 1970 (the wall clock).
    ts_ms: i64,
    provider: []const u8 = "",
    model: []const u8,
    /// The session database path, when the caller has one.
    session: []const u8,
    cwd: []const u8 = "",

    fn write_model(meta: Meta, w: *Writer) Writer.Error!void {
        try w.writeByte('"');
        if (meta.provider.len > 0) {
            try codec.write_string_inner(w, meta.provider);
            try w.writeByte('/');
        }
        try codec.write_string_inner(w, meta.model);
        try w.writeByte('"');
    }
};

pub const Usage = struct {
    input: u64 = 0,
    output: u64 = 0,
    cache_read: u64 = 0,
    cache_write: u64 = 0,
};

/// Where a call's cost comes from.
pub const Cost = union(enum) {
    reported: f64,
    estimated: f64,
    unknown,
};

pub const ToolStat = struct {
    name_buffer: [TOOL_NAME_BYTES_MAX]u8 = undefined,
    name_len: u8 = 0,
    calls: u32 = 0,
    errors: u32 = 0,
    bytes: u64 = 0,

    fn name(stat: *const ToolStat) []const u8 {
        return stat.name_buffer[0..stat.name_len];
    }
};

/// The clock of the calls in one run: what the next `call_stats` line measures from.
pub const CallClock = struct {
    /// The calls of this run so far.
    n: u32 = 0,
    /// The previous call's end; null: none in this run.
    prev_end_ns: ?u64 = null,
    /// Tool batches since `prev_end_ns`.
    tool_ns: u64 = 0,
    /// The queue time (`emit_ns`) at `prev_end_ns`.
    emit_at_prev: u64 = 0,

    /// The call ended: the next one measures from here.
    pub fn done(clock: *CallClock, call: *const Call) void {
        clock.n += 1;
        clock.prev_end_ns = call.end_ns;
        clock.tool_ns = 0;
        clock.emit_at_prev = call.emit_at_done;
    }
};

/// One model request: points on the agent's monotonic clock, and the transport's spans from
/// the send. A transport span of 0 was not seen.
pub const Call = struct {
    /// The request's start: the prefix, the request and its body are built from here.
    build_ns: u64,
    pre_end_ns: ?u64 = null,
    prepare_end_ns: ?u64 = null,
    /// The body is built and the first attempt starts.
    send_ns: ?u64 = null,
    first_frame_ns: u64 = 0,
    first_block_ns: u64 = 0,
    first_delta_ns: u64 = 0,
    /// From the send to the stream's end.
    total_ns: u64 = 0,
    /// The answer is in the history.
    end_ns: u64 = 0,
    /// Time spent joining a streamed codemode script in `settle_stream` (part of `post_ms`).
    script_ns: u64 = 0,
    /// The queue time (`emit_ns`) at the send, at the stream's end and at the call's end.
    emit_at_send: u64 = 0,
    emit_at_end: u64 = 0,
    emit_at_done: u64 = 0,
    /// The last attempt's HTTP status; 0: no response head.
    status: u16 = 0,
    error_buffer: [ERROR_BYTES_MAX]u8 = undefined,
    error_len: u16 = 0,
    usage: Usage = .{},
    thinking_chars: u64 = 0,
    text_chars: u64 = 0,
    body_bytes: u64 = 0,
    /// Why the cached prefix changed (`cache_watch.Cause`); "": it did not.
    cache_why: []const u8 = "",
    /// The size of the changed part in bytes; 0: not one known part.
    cache_why_bytes: u64 = 0,
    /// The effort the request sent (a tag name); "": adaptive.
    effort: []const u8 = "",

    pub fn set_error(call: *Call, text: []const u8) void {
        const length = @min(text.len, ERROR_BYTES_MAX);
        @memcpy(call.error_buffer[0..length], text[0..length]);
        call.error_len = @intCast(length);
    }

    fn error_text(call: *const Call) []const u8 {
        return call.error_buffer[0..call.error_len];
    }

    fn stream_end_ns(call: *const Call) ?u64 {
        const send = call.send_ns orelse return null;
        if (call.total_ns == 0) return null;
        return send + call.total_ns;
    }

    fn stream_ms(call: *const Call) f64 {
        if (call.first_frame_ns == 0 or call.total_ns < call.first_frame_ns) return -1;
        return ns_ms(call.total_ns - call.first_frame_ns);
    }
};

/// What one run cost and did. The fields that the agent has no feature for stay 0 in the line.
pub const RunStats = struct {
    started_ns: u64 = 0,
    requests: u32 = 0,
    tokens: Usage = .{},
    cost: f64 = 0,
    ctx_max: u64 = 0,
    cost_reported: f64 = 0,
    cost_estimated: f64 = 0,
    known: u32 = 0,
    estimates: u32 = 0,
    unknown: u32 = 0,
    folds: u32 = 0,
    /// The context tokens the run's folds freed.
    ctx_freed: u64 = 0,
    summary_input: u64 = 0,
    summary_output: u64 = 0,
    /// Attempts after the first of each request.
    retries: u32 = 0,
    /// Switches to the fallback route.
    fallbacks: u32 = 0,
    /// Answers cut at the output limit or empty that the run asked again.
    stops: u32 = 0,
    /// Stream rules that cut an answer (`agent/rules.zig`).
    rules: u32 = 0,
    rewinds: u32 = 0,
    rewound_messages: u32 = 0,
    /// The cache diagnostics of the run's requests.
    cache: cache_watch.Diagnostics = .{},
    /// Requests after the cache life ran out that wrote the cache, and the tokens they wrote.
    gap_writes: u32 = 0,
    gap_write_tokens: u64 = 0,
    /// The keepwarm pings of the run's tool rounds, their failed ones and their tokens. Their
    /// cost is in `cost` too.
    pings: u32 = 0,
    ping_errors: u32 = 0,
    ping_input: u64 = 0,
    ping_output: u64 = 0,
    ping_read: u64 = 0,
    ping_write: u64 = 0,
    ping_cost: f64 = 0,
    tools: [TOOLS_MAX]ToolStat = undefined,
    tool_count: u8 = 0,
    call: CallClock = .{},

    pub fn start(now_ns: u64) RunStats {
        return .{ .started_ns = now_ns };
    }

    /// A request of the turn and its tokens.
    pub fn request(stats: *RunStats, usage: Usage, cost: ?Cost) void {
        stats.requests += 1;
        stats.tokens.input += usage.input;
        stats.tokens.output += usage.output;
        stats.tokens.cache_read += usage.cache_read;
        stats.tokens.cache_write += usage.cache_write;
        stats.ctx_max = @max(stats.ctx_max, usage.input + usage.cache_read + usage.cache_write);
        switch (cost orelse return) {
            .reported => |value| {
                stats.cost += value;
                stats.cost_reported += value;
                stats.known += 1;
            },
            // `cost` is the reported cost only (src/agent_core/stats.odin:54).
            .estimated => |value| {
                stats.cost_estimated += value;
                stats.estimates += 1;
            },
            .unknown => stats.unknown += 1,
        }
    }

    /// A tool's result went to the model.
    pub fn tool(stats: *RunStats, name: []const u8, bytes: usize, is_error: bool) void {
        const stat = stats.tool_of(name) orelse return;
        stat.calls += 1;
        stat.bytes += bytes;
        if (is_error) stat.errors += 1;
    }

    fn tool_of(stats: *RunStats, name: []const u8) ?*ToolStat {
        const kept = name[0..@min(name.len, TOOL_NAME_BYTES_MAX)];
        for (stats.tools[0..stats.tool_count]) |*stat| {
            if (std.mem.eql(u8, stat.name(), kept)) return stat;
        }
        if (stats.tool_count == TOOLS_MAX) return null;
        const stat = &stats.tools[stats.tool_count];
        stat.* = .{ .name_len = @intCast(kept.len) };
        @memcpy(stat.name_buffer[0..kept.len], kept);
        stats.tool_count += 1;
        return stat;
    }

    pub fn write(stats: *const RunStats, w: *Writer, meta: Meta, now_ns: u64) Writer.Error!void {
        try w.print("{{\"type\":\"run_stats\",\"ts\":{d},\"model\":", .{meta.ts_ms});
        try meta.write_model(w);
        try w.writeAll(",\"session\":");
        try codec.write_string(w, meta.session);
        try w.writeAll(",\"cwd\":");
        try codec.write_string(w, meta.cwd);
        const elapsed_ms = (now_ns -| stats.started_ns) / std.time.ns_per_ms;
        try w.print(
            ",\"ms\":{d},\"requests\":{d},\"input\":{d},\"output\":{d},\"cacheRead\":{d}," ++
                "\"cacheWrite\":{d},\"cost\":{d:.6},\"ctxMax\":{d},",
            .{
                elapsed_ms,
                stats.requests,
                stats.tokens.input,
                stats.tokens.output,
                stats.tokens.cache_read,
                stats.tokens.cache_write,
                stats.cost,
                stats.ctx_max,
            },
        );
        try w.print(
            "\"costAccounting\":{{\"reported\":{d:.9},\"estimated\":{d:.9},\"known\":{d}," ++
                "\"estimates\":{d},\"unknown\":{d}}},",
            .{
                stats.cost_reported,
                stats.cost_estimated,
                stats.known,
                stats.estimates,
                stats.unknown,
            },
        );
        try w.writeAll("\"cacheDiagnostics\":");
        try stats.cache.write(w);
        try w.writeByte(',');
        try w.print(
            "\"folds\":{d},\"ctxFreed\":{d},\"summaryInput\":{d},\"summaryOutput\":{d},",
            .{ stats.folds, stats.ctx_freed, stats.summary_input, stats.summary_output },
        );
        try w.print("\"pings\":{d},\"pingRead\":{d},\"pingWrite\":{d},\"pingErrors\":{d}," ++
            "\"pingInput\":{d},\"pingOutput\":{d},\"pingCost\":{d:.6},\"gapWrites\":{d}," ++
            "\"gapWriteTokens\":{d},", .{
            stats.pings,
            stats.ping_read,
            stats.ping_write,
            stats.ping_errors,
            stats.ping_input,
            stats.ping_output,
            stats.ping_cost,
            stats.gap_writes,
            stats.gap_write_tokens,
        });
        try w.print("\"retries\":{d},\"fallbacks\":{d},\"stops\":{d},\"rules\":{d}," ++
            "\"rewinds\":{d},\"rewoundMsgs\":{d},\"reviews\":0,\"reviewNotes\":0," ++
            "\"reviewSkipped\":0,\"tools\":{{", .{
            stats.retries,
            stats.fallbacks,
            stats.stops,
            stats.rules,
            stats.rewinds,
            stats.rewound_messages,
        });
        for (stats.tools[0..stats.tool_count], 0..) |*stat, index| {
            if (index > 0) try w.writeByte(',');
            try codec.write_string(w, stat.name());
            try w.print(
                ":{{\"calls\":{d},\"errors\":{d},\"bytes\":{d}}}",
                .{ stat.calls, stat.errors, stat.bytes },
            );
        }
        try w.writeAll("}}\n");
    }
};

/// The `call_stats` line of `call`, measured from `clock`.
pub fn write_call(
    w: *Writer,
    clock: *const CallClock,
    call: *const Call,
    meta: Meta,
) Writer.Error!void {
    try w.print("{{\"type\":\"call_stats\",\"ts\":{d},\"model\":", .{meta.ts_ms});
    try meta.write_model(w);
    try w.writeAll(",\"session\":");
    try codec.write_string(w, meta.session);
    try w.print(",\"n\":{d},\"status\":{d},\"error\":", .{ clock.n, call.status });
    try codec.write_string(w, call.error_text());
    const send = call.send_ns;
    try w.print(",\"build_ms\":{d:.1},\"pre_ms\":{d:.1},\"prepare_ms\":{d:.1}," ++
        "\"body_ms\":{d:.1},", .{
        span_ms(call.build_ns, send),
        span_ms(call.build_ns, call.pre_end_ns),
        span_ms(call.pre_end_ns, call.prepare_end_ns),
        span_ms(call.prepare_end_ns, send),
    });
    const stream_ms = call.stream_ms();
    try w.print("\"ttfb_ms\":{d:.1},\"ttft_ms\":{d:.1},\"first_delta_ms\":{d:.1}," ++
        "\"stream_ms\":{d:.1},\"post_ms\":{d:.1},\"script_ms\":{d:.1},", .{
        seen_ms(call.first_frame_ns),
        seen_ms(call.first_block_ns),
        seen_ms(call.first_delta_ns),
        stream_ms,
        span_ms(call.stream_end_ns(), call.end_ns),
        ns_ms(call.script_ns),
    });
    const after = span_ms(clock.prev_end_ns, call.build_ns);
    const tool: f64 = if (clock.prev_end_ns != null) ns_ms(clock.tool_ns) else -1;
    const ymir: f64 = if (after >= 0) after - tool else -1;
    const emit_after: f64 = if (clock.prev_end_ns != null)
        ns_ms(call.emit_at_send -| clock.emit_at_prev)
    else
        -1;
    try w.print("\"after_ms\":{d:.1},\"tool_ms\":{d:.1},\"ymir_ms\":{d:.1},\"emit_stream_ms\":" ++
        "{d:.1},\"emit_after_ms\":{d:.1},", .{
        after,
        tool,
        ymir,
        ns_ms(call.emit_at_end -| call.emit_at_send),
        emit_after,
    });
    const out_rate: f64 = if (stream_ms > 0)
        @as(f64, @floatFromInt(call.usage.output)) / (stream_ms / 1000)
    else
        0;
    try w.print("\"input\":{d},\"output\":{d},\"cacheRead\":{d},\"cacheWrite\":{d}," ++
        "\"thinkingChars\":{d},\"textChars\":{d},\"bodyBytes\":{d},\"outTokS\":{d:.1},", .{
        call.usage.input,
        call.usage.output,
        call.usage.cache_read,
        call.usage.cache_write,
        call.thinking_chars,
        call.text_chars,
        call.body_bytes,
        out_rate,
    });
    try w.writeAll("\"cacheWhy\":");
    try codec.write_string(w, call.cache_why);
    try w.print(",\"cacheWhyBytes\":{d},\"effort\":", .{call.cache_why_bytes});
    try codec.write_string(w, call.effort);
    try w.writeAll("}\n");
}

fn seen_ms(ns: u64) f64 {
    if (ns == 0) return -1;
    return ns_ms(ns);
}

/// Appends the `call_stats` line of `call`.
pub fn append_call(
    io: std.Io,
    path: []const u8,
    clock: *const CallClock,
    call: *const Call,
    meta: Meta,
) void {
    if (path.len == 0) return;
    var buffer: [LINE_BYTES_MAX]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    write_call(&w, clock, call, meta) catch return warn_once(.run_stats, path, error.LineTooLong);
    append(io, .run_stats, path, w.buffered());
}

/// Appends the `run_stats` line of `stats`.
pub fn append_run(
    io: std.Io,
    path: []const u8,
    stats: *const RunStats,
    meta: Meta,
    now_ns: u64,
) void {
    if (path.len == 0) return;
    var buffer: [LINE_BYTES_MAX]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    stats.write(&w, meta, now_ns) catch return warn_once(.run_stats, path, error.LineTooLong);
    append(io, .run_stats, path, w.buffered());
}

/// The error code of an HTTP attempt, with the numbers of libcurl's codes that the bench
/// readers know: 0 is a response (any status).
pub const Rc = enum(u8) {
    ok = 0,
    resolve = 6,
    connect = 7,
    timeout = 28,
    aborted = 42,
    send = 55,
    receive = 56,
};

/// One HTTP attempt. The times count from the attempt's start, as libcurl's do; a time that
/// the client cannot measure, or a step that did not happen, is 0.
pub const Http = struct {
    origin: []const u8,
    status: u16 = 0,
    rc: Rc = .ok,
    /// 1: the attempt opened a connection; 0: it took one from the pool.
    new_conns: u8 = 0,
    dns_ns: u64 = 0,
    /// The TCP connect's end. Without TLS only: with TLS the client does the TCP connect and
    /// the handshake in one call, so only `tls_ns` is known.
    connect_ns: u64 = 0,
    /// The TLS handshake's end.
    tls_ns: u64 = 0,
    /// The response head.
    ttfb_ns: u64 = 0,
    total_ns: u64 = 0,

    pub fn write(http: *const Http, w: *Writer) Writer.Error!void {
        try w.writeAll("{\"origin\":");
        try codec.write_string(w, http.origin);
        try w.print(",\"status\":{d},\"rc\":{d},\"new_conns\":{d},\"dns_ms\":{d:.1}," ++
            "\"connect_ms\":{d:.1},\"tls_ms\":{d:.1},\"ttfb_ms\":{d:.1}," ++
            "\"total_ms\":{d:.1}}}\n", .{
            http.status,
            @backingInt(http.rc),
            http.new_conns,
            ns_ms(http.dns_ns),
            ns_ms(http.connect_ns),
            ns_ms(http.tls_ns),
            ns_ms(http.ttfb_ns),
            ns_ms(http.total_ns),
        });
    }
};

/// Appends the line of one HTTP attempt.
pub fn append_http(io: std.Io, path: []const u8, http: *const Http) void {
    if (path.len == 0) return;
    var buffer: [LINE_BYTES_MAX]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    http.write(&w) catch return warn_once(.http_log, path, error.LineTooLong);
    append(io, .http_log, path, w.buffered());
}

const testing = std.testing;

test "telemetry: the env names give the paths; an unset name turns its file off" {
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("YMIR_RUN_STATS", "/w/run_stats.jsonl");
    try env.put("YMIR_HTTP_LOG", "/w/http.jsonl");
    const files: Files = .of_env(&env);
    try testing.expectEqualStrings("/w/run_stats.jsonl", files.run_stats);
    try testing.expectEqualStrings("/w/http.jsonl", files.http_log);
    try testing.expectEqualStrings("", files.call_body);
}

test "telemetry: spans are -1 without a point; the origin is the URL before its path" {
    try testing.expectEqual(@as(f64, -1), span_ms(null, 5));
    try testing.expectEqual(@as(f64, -1), span_ms(5, null));
    try testing.expectEqual(@as(f64, 2.5), span_ms(1_000_000, 3_500_000));
    try testing.expectEqualStrings(
        "https://api.example.com",
        origin_of("https://api.example.com/v1/messages"),
    );
    try testing.expectEqualStrings(
        "http://127.0.0.1:8080",
        origin_of("http://127.0.0.1:8080/v1/chat/completions"),
    );
    try testing.expectEqualStrings("http://h", origin_of("http://h"));
}

test "telemetry: the first call of a run has no after, tool or emit-after time (-1)" {
    const clock: CallClock = .{};
    var call: Call = .{
        .build_ns = 10 * std.time.ns_per_ms,
        .send_ns = 12 * std.time.ns_per_ms,
        .first_frame_ns = 3 * std.time.ns_per_ms,
        .total_ns = 5 * std.time.ns_per_ms,
        .end_ns = 18 * std.time.ns_per_ms,
    };
    call.usage.output = 20;
    var buffer: [LINE_BYTES_MAX]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    try write_call(&w, &clock, &call, .{ .ts_ms = 1, .model = "m", .session = "s" });
    const line = w.buffered();
    for ([_][]const u8{
        "\"n\":0,",
        "\"build_ms\":2.0,",
        "\"pre_ms\":-1.0,",
        "\"ttfb_ms\":3.0,",
        "\"ttft_ms\":-1.0,",
        "\"stream_ms\":2.0,",
        "\"post_ms\":1.0,",
        "\"script_ms\":0.0,",
        "\"after_ms\":-1.0,\"tool_ms\":-1.0,\"ymir_ms\":-1.0,",
        "\"emit_after_ms\":-1.0,",
        "\"outTokS\":10000.0,",
        "\"cacheWhy\":\"\",\"cacheWhyBytes\":0,\"effort\":\"\"}\n",
    }) |part| {
        if (std.mem.find(u8, line, part) == null) {
            std.debug.print("line: {s}\nmissing: {s}\n", .{ line, part });
            return error.TestExpectedEqual;
        }
    }
    // The next call measures from this one's end.
    var next_clock = clock;
    next_clock.done(&call);
    next_clock.tool_ns = 4 * std.time.ns_per_ms;
    const next: Call = .{
        .build_ns = 25 * std.time.ns_per_ms,
        .script_ns = 600_000,
    };
    w = .fixed(&buffer);
    try write_call(&w, &next_clock, &next, .{ .ts_ms = 1, .model = "m", .session = "s" });
    try testing.expect(std.mem.find(u8, w.buffered(), "\"n\":1,") != null);
    try testing.expect(std.mem.find(u8, w.buffered(), "\"script_ms\":0.6,") != null);
    try testing.expect(
        std.mem.find(u8, w.buffered(), "\"after_ms\":7.0,\"tool_ms\":4.0,\"ymir_ms\":3.0,") != null,
    );
}

test "telemetry: the run line counts tools by name up to the limit; missing features are 0" {
    var stats: RunStats = .start(0);
    stats.request(.{ .input = 10, .output = 2, .cache_read = 100 }, .{ .reported = 0.5 });
    stats.request(.{ .input = 20, .output = 3 }, .unknown);
    stats.tool("bash", 7, false);
    stats.tool("bash", 3, true);
    for (0..TOOLS_MAX + 4) |index| {
        var name_buffer: [16]u8 = undefined;
        stats.tool(try std.mem.print(&name_buffer, "t{d}", .{index}), 1, false);
    }
    try testing.expectEqual(@as(u8, TOOLS_MAX), stats.tool_count);
    var buffer: [LINE_BYTES_MAX]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    try stats.write(
        &w,
        .{ .ts_ms = 5, .model = "m", .session = "s", .cwd = "/p" },
        3 * std.time.ns_per_ms,
    );
    const line = w.buffered();
    for ([_][]const u8{
        "{\"type\":\"run_stats\",\"ts\":5,\"model\":\"m\",\"session\":\"s\",\"cwd\":\"/p\"," ++
            "\"ms\":3,\"requests\":2,\"input\":30,\"output\":5,\"cacheRead\":100," ++
            "\"cacheWrite\":0,\"cost\":0.500000,\"ctxMax\":110,",
        "\"known\":1,\"estimates\":0,\"unknown\":1}",
        "\"cacheDiagnostics\":{\"scope\":\"logical_history_prefix\",\"unknown\":0," ++
            "\"stable\":0,\"changed\":0,\"reset\":0,\"systemChanges\":0,\"toolChanges\":0," ++
            "\"historyChanges\":0,\"usageOverflow\":0,\"usage\":[],\"causes\":{}},",
        "\"pings\":0,",
        "\"fallbacks\":0,\"stops\":0,\"rules\":0,",
        "\"tools\":{\"bash\":{\"calls\":2,\"errors\":1,\"bytes\":10},\"t0\":",
    }) |part| {
        if (std.mem.find(u8, line, part) == null) {
            std.debug.print("line: {s}\nmissing: {s}\n", .{ line, part });
            return error.TestExpectedEqual;
        }
    }
    try testing.expect(std.mem.endsWith(u8, line, "}}\n"));
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, line, .{});
    defer parsed.deinit();
}

test "telemetry: a write that fails does not stop the caller" {
    testing.log_level = .err;
    defer testing.log_level = .warn;
    append(testing.io, .http_log, ".zig-cache/tmp/no-such-folder/x/http.jsonl", "{}\n");
    replace(testing.io, .call_body, ".zig-cache/tmp/no-such-folder/x/body.json", "{}");
    try testing.expect(warned.getPtr(.http_log).load(.monotonic));
    try testing.expect(warned.getPtr(.call_body).load(.monotonic));
}
