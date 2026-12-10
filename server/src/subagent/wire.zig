//! The stdout lines of a subagent runner (`ymir-server --run --subagent`). After each model call
//! it writes a usage line, which the host reads while the turn runs:
//! `{"type":"usage","usage":USAGE}`. When its turn ends it writes the end line, which the host
//! reads after the process exits:
//! `{"type":"end","status":"completed"|"interrupted"|"failed"|"wait","text":TEXT,"usage":USAGE}`;
//! a `wait` end also has `"wait":{"kind":KIND,"arg":ARG,"until_ms":N}`: the run sleeps.
//! USAGE: `{input,output,cache_read,cache_write,cost,calls}`; in the end line, the model calls
//! that no usage line carried. A focus signal of its agent goes out at once as
//! `{"type":"ymir_drift","signal":SIGNAL,"level":N,"text":TEXT}`; an empty signal: back on task.

const std = @import("std");
const assert = std.debug.assert;
const codec = @import("../wire/codec.zig");
const run_module = @import("run.zig");
const ProviderEnd = @import("../providers/transport.zig").Ended;

pub const TYPE_END = "end";
pub const TYPE_USAGE = "usage";
pub const TYPE_DRIFT = "ymir_drift";
const DRIFT_HEAD = "{\"type\":\"" ++ TYPE_DRIFT ++ "\"";
/// The longest drift line the host parses: a signal text and a task anchor of at most 300
/// bytes, escaped.
const DRIFT_LINE_BYTES_MAX = 4096;

/// A focus signal of the agent; `signal` none: the drift ended.
pub const Drift = struct {
    signal: run_module.Drift = .none,
    level: u8 = 0,
    text: []const u8 = "",
};

pub fn write_drift(out: *std.Io.Writer, drift: Drift) std.Io.Writer.Error!void {
    try out.writeAll(DRIFT_HEAD ++ ",\"signal\":\"");
    if (drift.signal != .none) try out.writeAll(@tagName(drift.signal));
    try out.print("\",\"level\":{d},\"text\":", .{drift.level});
    try codec.write_string(out, drift.text);
    try out.writeAll("}\n");
}

/// The drift of a drift line, its text in `buffer`; null: `line` is another line.
fn parse_drift(line: []const u8, buffer: []u8) ?Drift {
    if (!std.mem.startsWith(u8, line, DRIFT_HEAD) or line.len > DRIFT_LINE_BYTES_MAX) return null;
    var fixed: std.heap.FixedBufferAllocator = .init(buffer);
    return std.json.parseFromSliceLeaky(
        Drift,
        fixed.allocator(),
        line,
        .{ .ignore_unknown_fields = true },
    ) catch null;
}
const TOOL_HEAD = "{\"type\":\"active_tool\"";
/// The head of a snapshot with an empty name: no tool is in flight.
const TOOL_IDLE = TOOL_HEAD ++ ",\"name\":\"\"";
pub const TOOL_NAME_BYTES_MAX = 128;
pub const TOOL_TAIL_BYTES_MAX = 600;
/// The short form of a call: its first line, at most this long.
pub const TOOL_CALL_BYTES_MAX = 120;
// Each source byte can take up to six bytes after JSON escaping; the rest: the keys, the byte
// count and the wait name.
pub const TOOL_SNAPSHOT_BYTES_MAX =
    6 * (TOOL_NAME_BYTES_MAX + TOOL_TAIL_BYTES_MAX + TOOL_CALL_BYTES_MAX) + 128;

/// A subagent's last tool still in flight. An empty name clears a previous snapshot.
/// `call`: the short form of the call; `bytes`: the output bytes of the call so far (0:
/// unknown); `wait`: what the call says it waits for.
pub const Tool = struct {
    activity: run_module.Activity = .unknown,
    name: []const u8 = "",
    output: []const u8 = "",
    call: []const u8 = "",
    bytes: u64 = 0,
    wait: run_module.LongWait = .none,
};

pub fn write_tool(out: *std.Io.Writer, tool: Tool) std.Io.Writer.Error!void {
    try out.writeAll(TOOL_HEAD ++ ",\"name\":");
    try codec.write_string(out, tool.name);
    try out.writeAll(",\"output\":");
    try codec.write_string(out, tool.output);
    if (tool.call.len > 0) {
        try out.writeAll(",\"call\":");
        try codec.write_string(out, tool.call);
    }
    if (tool.activity != .unknown) try out.print(",\"activity\":\"{t}\"", .{tool.activity});
    if (tool.bytes > 0) try out.print(",\"bytes\":{d}", .{tool.bytes});
    if (tool.wait != .none) try out.print(",\"wait\":\"{t}\"", .{tool.wait});
    try out.writeAll("}\n");
}

/// The line head with which a command names what it waits for, on stderr:
/// `ymir-wait: <reason>`; the reasons are `LongWait.reason`.
pub const WAIT_LINE_HEAD = "ymir-wait: ";
const WAIT_REASONS = std.StaticStringMap(run_module.LongWait).initComptime(.{
    .{ run_module.LongWait.slot.reason(), .slot },
    .{ run_module.LongWait.disk.reason(), .disk },
    .{ run_module.LongWait.lock.reason(), .lock },
});

/// The wait that a command names: the last line of its output so far is
/// `ymir-wait: <reason>` with a known reason. Other output after that line clears the wait.
pub fn output_wait(output: []const u8) run_module.LongWait {
    var body = output;
    if (std.mem.endsWith(u8, body, "\n")) body = body[0 .. body.len - 1];
    if (std.mem.endsWith(u8, body, "\r")) body = body[0 .. body.len - 1];
    const start = if (std.mem.findScalarLast(u8, body, '\n')) |end| end + 1 else 0;
    const reason = std.mem.cutPrefix(u8, body[start..], WAIT_LINE_HEAD) orelse return .none;
    return WAIT_REASONS.get(reason) orelse .none;
}

/// The head of `text` up to its first line end, at most `TOOL_CALL_BYTES_MAX` bytes, cut at a
/// character boundary.
pub fn short_call(text: []const u8) []const u8 {
    const first = text[0 .. std.mem.findScalar(u8, text, '\n') orelse text.len];
    const line = std.mem.trim(u8, first, " \t\r");
    if (line.len <= TOOL_CALL_BYTES_MAX) return line;
    var cut: usize = TOOL_CALL_BYTES_MAX;
    while (cut > 0 and line[cut] & 0xC0 == 0x80) cut -= 1;
    return line[0..cut];
}

/// The snapshot of a tool line, its strings in `buffer`. A line that does not parse still
/// tells whether a tool runs.
fn parse_tool(line: []const u8, buffer: []u8) Tool {
    var fixed: std.heap.FixedBufferAllocator = .init(buffer);
    return std.json.parseFromSliceLeaky(
        Tool,
        fixed.allocator(),
        line,
        .{ .ignore_unknown_fields = true },
    ) catch .{ .name = if (std.mem.startsWith(u8, line, TOOL_IDLE)) "" else "tool" };
}

pub fn last_tool(arena: std.mem.Allocator, output: []const u8) ?Tool {
    // An exit can cut a new snapshot in half. Only complete lines replace the last one.
    const last = std.mem.findScalarLast(u8, output, '\n') orelse return null;
    var lines = std.mem.splitBackwardsScalar(u8, output[0..last], '\n');
    while (lines.next()) |line| {
        if (!is_tool_line(line)) continue;
        const tool = codec.decode(Tool, arena, line, null) catch continue;
        return if (tool.name.len > 0) tool else null;
    }
    return null;
}

fn is_tool_line(line: []const u8) bool {
    return line.len <= TOOL_SNAPSHOT_BYTES_MAX and std.mem.startsWith(u8, line, TOOL_HEAD);
}
const USAGE_HEAD = "{\"type\":\"" ++ TYPE_USAGE ++ "\"";
/// The longest usage line the host parses; a longer one is not a usage line.
const USAGE_LINE_BYTES_MAX = 512;

pub const Status = enum { completed, interrupted, failed, wait };

/// The wait of a turn that ended in the agent's wait tool. `until_ms`: the time limit as wall
/// time; 0: none.
pub const Wait = struct {
    kind: run_module.WaitKind,
    arg: []const u8 = "",
    until_ms: i64 = 0,

    /// The kinds a wait tool gives; the others (none, paused, limit) are the host's own.
    fn valid(wait: Wait) bool {
        return switch (wait.kind) {
            .message, .reply, .subagent, .children, .timer => true,
            .typed => wait.until_ms > 0 and wait.arg.len > 0,
            .none, .paused, .limit => false,
        };
    }
};

pub const End = struct {
    status: Status,
    /// The agent's last text (completed) or the failure text.
    text: []const u8 = "",
    usage: run_module.Usage = .{},
    provider_end: ?ProviderEnd = null,
    /// Typed end cause from the runner when not a provider failure (e.g. `step_limit`).
    end_cause: ?run_module.EndCause = null,
    /// A step limit: the turn committed or changed files.
    progress: bool = false,
    /// Set exactly when `status` is `wait`.
    wait: ?Wait = null,

    pub fn cause(end: End) run_module.EndCause {
        if (end.end_cause) |typed_cause| return typed_cause;
        const typed = end.provider_end orelse return run_module.cause_of_text(end.text, .provider);
        return run_module.cause_of_failure(.{
            .class = typed.class,
            .status = typed.status,
            .message = end.text,
        });
    }
};

pub fn write_end(out: *std.Io.Writer, end: End) std.Io.Writer.Error!void {
    assert((end.status == .wait) == (end.wait != null));
    try out.writeAll("{\"type\":\"" ++ TYPE_END ++ "\",\"status\":\"");
    try out.writeAll(@tagName(end.status));
    try out.writeAll("\",\"text\":");
    try codec.write_string(out, end.text);
    if (end.wait) |wait| {
        assert(wait.valid());
        try out.print(",\"wait\":{{\"kind\":\"{t}\",\"arg\":", .{wait.kind});
        try codec.write_string(out, wait.arg);
        try out.print(",\"until_ms\":{d}}}", .{wait.until_ms});
    }
    if (end.provider_end) |provider_end| {
        try out.writeAll(",\"provider_end\":");
        try std.json.Stringify.value(provider_end, .{}, out);
    }
    if (end.end_cause) |end_cause| {
        try out.print(",\"end_cause\":\"{t}\"", .{end_cause});
    }
    if (end.progress) try out.writeAll(",\"progress\":true");
    try write_count(out, end.usage);
    try out.writeAll("}\n");
}

/// The usage line of one model call (or of the calls since the last line).
pub fn write_usage(out: *std.Io.Writer, usage: run_module.Usage) std.Io.Writer.Error!void {
    try out.writeAll(USAGE_HEAD);
    try write_count(out, usage);
    try out.writeAll("}\n");
}

fn write_count(out: *std.Io.Writer, u: run_module.Usage) std.Io.Writer.Error!void {
    try out.print(",\"usage\":{{\"input\":{d},\"output\":{d},\"cache_read\":{d},\"cache_write\":" ++
        "{d},\"cost\":{d}", .{
        u.input, u.output, u.cache_read, u.cache_write,
        if (std.math.isFinite(u.cost))
            u.cost
        else
            0,
    });
    if (u.cost_estimate) |est| {
        if (std.math.isFinite(est)) try out.print(",\"cost_estimate\":{d}", .{est});
    }
    try out.print(",\"calls\":{d}}}", .{u.calls});
}

/// The usage of a usage line; null: `line` is another line.
pub fn parse_usage(line: []const u8) ?run_module.Usage {
    if (!std.mem.startsWith(u8, line, USAGE_HEAD) or line.len > USAGE_LINE_BYTES_MAX) return null;
    // Numbers only: the parse fits in a fixed buffer.
    var buffer: [2 * USAGE_LINE_BYTES_MAX]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
    const Line = struct { usage: run_module.Usage };
    const parsed = std.json.parseFromSliceLeaky(
        Line,
        fixed.allocator(),
        line,
        .{ .ignore_unknown_fields = true },
    ) catch return null;
    return parsed.usage;
}

/// Sends complete usage and drift lines to the sink in order. Drift text lives until the
/// next line. Keeps the last complete tool snapshot, other lines and the partial line.
/// Reports tool snapshots only when they end after `seen_bytes`, the length before the read.
/// `skip`: the first line is only the end of a line too long to keep.
/// Returns the length of the bytes kept.
pub fn take_usage(
    comptime Sink: type,
    data: []u8,
    skip: *bool,
    seen_bytes: usize,
    sink: Sink,
) usize {
    const complete = if (std.mem.findScalarLast(u8, data, '\n')) |last| last + 1 else 0;
    var kept: usize = 0;
    var at: usize = 0;
    var tool_at: usize = 0;
    var tool_len: usize = 0;
    var drift_buffer: [2 * DRIFT_LINE_BYTES_MAX]u8 = undefined;
    var tool_buffer: [2 * TOOL_SNAPSHOT_BYTES_MAX]u8 = undefined;
    // Each pass takes one line: `complete` bounds the passes.
    while (at < complete) {
        const line_end = (std.mem.findScalarPos(
            u8,
            data[0..complete],
            at,
            '\n',
        ) orelse unreachable) + 1;
        const line = data[at..line_end];
        at = line_end;
        if (skip.*) {
            skip.* = false;
            continue;
        }
        if (parse_usage(line[0 .. line.len - 1])) |usage| {
            sink.call(usage);
            continue;
        }
        if (parse_drift(line[0 .. line.len - 1], &drift_buffer)) |drift| {
            sink.drift(drift);
            continue;
        }
        if (is_tool_line(line)) {
            if (line_end > seen_bytes) {
                sink.tool_snapshot(parse_tool(line[0 .. line.len - 1], &tool_buffer));
            }
            const after = tool_at + tool_len;
            @memmove(data[tool_at..][0 .. kept - after], data[after..kept]);
            kept -= tool_len;
            tool_at = kept;
            tool_len = line.len;
        }
        @memmove(data[kept..][0..line.len], line);
        kept += line.len;
    }
    @memmove(data[kept..][0 .. data.len - complete], data[complete..]);
    return kept + (data.len - complete);
}

/// The last end line in `output`; null: the runner wrote none. Strings live in `arena`.
pub fn find_end(arena: std.mem.Allocator, output: []const u8) ?End {
    const Line = struct {
        type: []const u8 = "",
        status: ?Status = null,
        text: []const u8 = "",
        usage: run_module.Usage = .{},
        provider_end: ?ProviderEnd = null,
        end_cause: ?run_module.EndCause = null,
        progress: bool = false,
        wait: ?Wait = null,
    };
    var found: ?End = null;
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "{\"type\":\"" ++ TYPE_END ++ "\"")) continue;
        const parsed = std.json.parseFromSliceLeaky(
            Line,
            arena,
            line,
            .{ .ignore_unknown_fields = true },
        ) catch continue;
        const status = parsed.status orelse continue;
        // A wait end names a wait the host serves; any other end has none.
        if (status == .wait) {
            const wait = parsed.wait orelse continue;
            if (!wait.valid()) continue;
        } else if (parsed.wait != null) continue;
        found = .{
            .status = status,
            .text = parsed.text,
            .usage = parsed.usage,
            .provider_end = parsed.provider_end,
            .end_cause = parsed.end_cause,
            .progress = parsed.progress,
            .wait = if (status == .wait) parsed.wait else null,
        };
    }
    return found;
}

/// The message of a `runner/failed` line in `output` (an open failure), or null.
pub fn find_failed(arena: std.mem.Allocator, output: []const u8) ?[]const u8 {
    const Params = struct { message: []const u8 = "" };
    const Line = struct { method: []const u8 = "", params: Params = .{} };
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |line| {
        if (std.mem.find(u8, line, "\"runner/failed\"") == null) continue;
        const parsed = std.json.parseFromSliceLeaky(
            Line,
            arena,
            line,
            .{ .ignore_unknown_fields = true },
        ) catch continue;
        return parsed.params.message;
    }
    return null;
}

const testing = std.testing;

test "subagents wire: the end line goes out and comes back; other lines are skipped" {
    var buffer: std.Io.Writer.Allocating = .init(testing.allocator);
    defer buffer.deinit();
    try buffer.writer.writeAll("noise\n{\"jsonrpc\":\"2.0\",\"method\":\"runner/failed\",\"param" ++
        "s\":{\"session\":\"s\",\"message\":\"busy\"}}\n");
    try write_end(&buffer.writer, .{
        .status = .completed,
        .text = "all \"done\"\n",
        .usage = .{ .input = 7, .output = 2, .cost = 0.25, .calls = 3 },
    });
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const end = find_end(arena.allocator(), buffer.written()).?;
    try testing.expectEqual(Status.completed, end.status);
    try testing.expectEqualStrings("all \"done\"\n", end.text);
    try testing.expectEqual(
        run_module.Usage{ .input = 7, .output = 2, .cost = 0.25, .calls = 3 },
        end.usage,
    );
    try testing.expectEqualStrings("busy", find_failed(arena.allocator(), buffer.written()).?);
    try testing.expect(find_end(
        arena.allocator(),
        "{\"type\":\"end\",\"status\":\"odd\"}\n",
    ) == null);
}

test "subagents wire: a failed end carries a typed end_cause" {
    var buffer: std.Io.Writer.Allocating = .init(testing.allocator);
    defer buffer.deinit();
    try write_end(&buffer.writer, .{
        .status = .failed,
        .text = "the turn reached its step limit",
        .end_cause = .step_limit,
    });
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const end = find_end(arena.allocator(), buffer.written()) orelse return error.MissingEnd;
    try testing.expectEqual(Status.failed, end.status);
    try testing.expectEqual(run_module.EndCause.step_limit, end.end_cause.?);
    try testing.expectEqual(run_module.EndCause.step_limit, end.cause());
    try testing.expect(!end.progress);
}

test "subagents wire: a step limit end carries the turn's progress" {
    var buffer: std.Io.Writer.Allocating = .init(testing.allocator);
    defer buffer.deinit();
    try write_end(&buffer.writer, .{
        .status = .failed,
        .text = "the turn reached its step limit",
        .end_cause = .step_limit,
        .progress = true,
    });
    const want = "{\"type\":\"end\",\"status\":\"failed\",\"text\":\"the turn " ++
        "reached its step limit\",\"end_cause\":\"step_limit\",\"progress\":true,\"usage\":" ++
        "{\"input\":0,\"output\":0,\"cache_read\":0,\"cache_write\":0,\"cost\":0,\"calls\":0}}\n";
    try testing.expectEqualStrings(want, buffer.written());
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const end = find_end(arena.allocator(), buffer.written()) orelse return error.MissingEnd;
    try testing.expectEqual(run_module.EndCause.step_limit, end.cause());
    try testing.expect(end.progress);
}

test "subagents wire: a wait end carries its kind, argument and time limit" {
    var buffer: std.Io.Writer.Allocating = .init(testing.allocator);
    defer buffer.deinit();
    try write_end(&buffer.writer, .{
        .status = .wait,
        .text = "",
        .wait = .{ .kind = .subagent, .arg = "yw_\"c\"", .until_ms = 1_700_000_060_000 },
    });
    try testing.expectEqualStrings("{\"type\":\"end\",\"status\":\"wait\",\"text\":\"\"," ++
        "\"wait\":{\"kind\":\"subagent\",\"arg\":\"yw_\\\"c\\\"\",\"until_ms\":1700000060000}," ++
        "\"usage\":{\"input\":0,\"output\":0,\"cache_read\":0,\"cache_write\":0,\"cost\":0," ++
        "\"calls\":0}}\n", buffer.written());
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const end = find_end(arena.allocator(), buffer.written()) orelse return error.MissingEnd;
    try testing.expectEqual(Status.wait, end.status);
    const wait = end.wait orelse return error.MissingWait;
    try testing.expectEqual(run_module.WaitKind.subagent, wait.kind);
    try testing.expectEqualStrings("yw_\"c\"", wait.arg);
    try testing.expectEqual(@as(i64, 1_700_000_060_000), wait.until_ms);
    // A wait end without its wait, with a kind the host owns, or a wait on another end: no end.
    for ([_][]const u8{
        "{\"type\":\"end\",\"status\":\"wait\",\"text\":\"\"}",
        "{\"type\":\"end\",\"status\":\"wait\",\"wait\":{\"kind\":\"paused\"}}",
        "{\"type\":\"end\",\"status\":\"wait\",\"wait\":{\"kind\":\"nope\"}}",
        "{\"type\":\"end\",\"status\":\"completed\",\"wait\":{\"kind\":\"timer\"}}",
    }) |line| {
        errdefer std.debug.print("line: {s}\n", .{line});
        try testing.expect(find_end(arena.allocator(), line) == null);
    }
}

// no reference test: git grep -inE 'active_tool|tool snapshot' a0301b53d -- '*_test.odin'
test "subagents wire: only the last complete tool snapshot stays for the exit" {
    const Sink = struct {
        fn call(_: *@This(), _: run_module.Usage) void {}
        snapshots: u32 = 0,
        running: u32 = 0,
        fn tool_snapshot(sink: *@This(), tool: Tool) void {
            sink.snapshots += 1;
            if (tool.name.len > 0) sink.running += 1;
        }
        fn drift(_: *@This(), _: Drift) void {}
    };
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var buffer: std.Io.Writer.Allocating = .init(testing.allocator);
    defer buffer.deinit();
    try write_tool(&buffer.writer, .{ .name = "bash", .output = "old" });
    try buffer.writer.writeAll("noise\n");
    try write_tool(&buffer.writer, .{ .name = "bash", .output = "é\r\nnew" });
    try buffer.writer.writeAll(TOOL_HEAD ++ ",\"name\":\"cut");
    var skip = false;
    const data = buffer.written();
    var sink: Sink = .{};
    const kept = take_usage(*Sink, data, &skip, 0, &sink);
    try testing.expectEqual(2, sink.snapshots);
    try testing.expect(std.mem.find(u8, data[0..kept], "old") == null);
    try testing.expect(std.mem.startsWith(u8, data[0..kept], "noise\n"));
    const tool = last_tool(arena, data[0..kept]) orelse return error.MissingTool;
    try testing.expectEqualStrings("bash", tool.name);
    try testing.expectEqualStrings("é\r\nnew", tool.output);
    buffer.writer.end = kept;
    try buffer.writer.writeAll("\"}\n");
    try write_tool(&buffer.writer, .{});
    const cleared = buffer.written();
    const cleared_kept = take_usage(*Sink, cleared, &skip, kept, &sink);
    try testing.expect(last_tool(arena, cleared[0..cleared_kept]) == null);
    try testing.expectEqual(4, sink.snapshots);
    // The cleared snapshot names no tool in flight.
    try testing.expectEqual(3, sink.running);
}

// no reference test: git grep -inE 'take_usage\(' a0301b53d -- 'src/subagent_host/*test.odin'
test "subagents wire: usage and drift lines go to sink in order; other/partial lines stay" {
    var buffer: std.Io.Writer.Allocating = .init(testing.allocator);
    defer buffer.deinit();
    try write_usage(&buffer.writer, .{ .input = 10, .output = 2, .cost = 0.5, .calls = 1 });
    try buffer.writer.writeAll("noise\n");
    try write_usage(&buffer.writer, .{ .input = 20, .cache_read = 4, .calls = 2 });
    try write_drift(&buffer.writer, .{ .signal = .off_brief, .level = 2, .text = "a \"b\"." });
    try write_drift(&buffer.writer, .{});
    try write_end(&buffer.writer, .{ .status = .completed, .text = "done" });
    try buffer.writer.writeAll("{\"type\":\"usa");
    const Sink = struct {
        calls: [4]run_module.Usage = undefined,
        count: u32 = 0,
        drifts: [2]Drift = undefined,
        texts: [2][16]u8 = undefined,
        drift_count: u32 = 0,
        fn tool_snapshot(_: *@This(), _: Tool) void {}
        fn call(sink: *@This(), usage: run_module.Usage) void {
            sink.calls[sink.count] = usage;
            sink.count += 1;
        }
        fn drift(sink: *@This(), drift_line: Drift) void {
            const text = sink.texts[sink.drift_count][0..drift_line.text.len];
            @memcpy(text, drift_line.text);
            sink.drifts[sink.drift_count] = drift_line;
            sink.drifts[sink.drift_count].text = text;
            sink.drift_count += 1;
        }
    };
    var sink: Sink = .{};
    var skip = false;
    const data = buffer.written();
    const kept = take_usage(*Sink, data, &skip, 0, &sink);
    try testing.expectEqual(@as(u32, 2), sink.count);
    try testing.expectEqual(
        run_module.Usage{ .input = 10, .output = 2, .cost = 0.5, .calls = 1 },
        sink.calls[0],
    );
    try testing.expectEqual(
        run_module.Usage{ .input = 20, .cache_read = 4, .calls = 2 },
        sink.calls[1],
    );
    // The drift lines go to the sink too: a signal, then the end of the drift.
    try testing.expectEqual(@as(u32, 2), sink.drift_count);
    try testing.expectEqual(run_module.Drift.off_brief, sink.drifts[0].signal);
    try testing.expectEqual(@as(u8, 2), sink.drifts[0].level);
    try testing.expectEqualStrings("a \"b\".", sink.drifts[0].text);
    try testing.expectEqual(run_module.Drift.none, sink.drifts[1].signal);
    try testing.expectEqualStrings("noise\n{\"type\":\"end\",\"status\":\"completed\",\"text\":" ++
        "\"done\",\"usage\":" ++
        "{\"input\":0,\"output\":0,\"cache_read\":0,\"cache_write\":0,\"cost\":0,\"calls\":0}}\n" ++
        "{\"type\":\"usa", data[0..kept]);
    // The rest of a line too long to keep is dropped up to its LF.
    var rest = "ge\":{}}\nnext\n".*;
    skip = true;
    try testing.expectEqualStrings("next\n", rest[0..take_usage(*Sink, &rest, &skip, 0, &sink)]);
    try testing.expect(!skip);
    try testing.expectEqual(@as(u32, 2), sink.count);
}

// no reference test: approved difference,
// docs/lessons/decision/a-long-tool-call-puts-a-subagent-in-a-long-running-state-that-t.md
test "subagents wire: a tool snapshot carries the call, its output bytes and its wait" {
    const Sink = struct {
        calls: [16]u8 = undefined,
        calls_len: usize = 0,
        bytes: u64 = 0,
        wait: run_module.LongWait = .none,
        fn call(_: *@This(), _: run_module.Usage) void {}
        fn tool_snapshot(sink: *@This(), tool: Tool) void {
            @memcpy(sink.calls[0..tool.call.len], tool.call);
            sink.calls_len = tool.call.len;
            sink.bytes = tool.bytes;
            sink.wait = tool.wait;
        }
        fn drift(_: *@This(), _: Drift) void {}
    };
    var buffer: std.Io.Writer.Allocating = .init(testing.allocator);
    defer buffer.deinit();
    try write_tool(&buffer.writer, .{
        .name = "bash",
        .output = "x",
        .call = short_call("zig build test\nmore"),
        .bytes = 4096,
        .wait = .slot,
    });
    var skip = false;
    var sink: Sink = .{};
    _ = take_usage(*Sink, buffer.written(), &skip, 0, &sink);
    try testing.expectEqualStrings("zig build test", sink.calls[0..sink.calls_len]);
    try testing.expectEqual(4096, sink.bytes);
    try testing.expectEqual(run_module.LongWait.slot, sink.wait);
}

// no reference test: approved difference,
// docs/lessons/decision/a-long-tool-call-puts-a-subagent-in-a-long-running-state-that-t.md
test "subagents wire: a command that prints a build slot wait line waits for a build slot" {
    try testing.expectEqual(run_module.LongWait.slot, output_wait("ymir-wait: build slot\n"));
    try testing.expectEqual(
        run_module.LongWait.slot,
        output_wait("compile\nymir-wait: disk\nymir-wait: build slot\r\n"),
    );
    // Other output after the line clears the wait, also a partial line.
    try testing.expectEqual(
        run_module.LongWait.none,
        output_wait("ymir-wait: build slot\nzb-slot: slot taken after 65 s\n"),
    );
    try testing.expectEqual(run_module.LongWait.none, output_wait("ymir-wait: build slot\nBuild"));
    try testing.expectEqual(run_module.LongWait.none, output_wait("ymir-wait: build slot\n\n"));
    // Only a known reason at the head of a line names a wait.
    try testing.expectEqual(run_module.LongWait.none, output_wait("ymir-wait: coffee\n"));
    try testing.expectEqual(run_module.LongWait.none, output_wait("x ymir-wait: build slot\n"));
    try testing.expectEqual(run_module.LongWait.none, output_wait(""));
}

// no reference test: approved difference,
// docs/lessons/decision/a-long-tool-call-puts-a-subagent-in-a-long-running-state-that-t.md
test "subagents wire: a command that prints a disk wait line waits for disk" {
    try testing.expectEqual(run_module.LongWait.disk, output_wait("ymir-wait: disk\n"));
    const after_slot = "ymir-wait: build slot\nymir-wait: disk";
    try testing.expectEqual(run_module.LongWait.disk, output_wait(after_slot));
    try testing.expectEqual(run_module.LongWait.none, output_wait("ymir-wait: disk\nok\n"));
    // Each named reason reads back as its wait.
    for ([_]run_module.LongWait{ .slot, .disk, .lock }) |wait| {
        var buffer: [64]u8 = undefined;
        const line = try std.mem.print(&buffer, WAIT_LINE_HEAD ++ "{s}\n", .{wait.reason()});
        try testing.expectEqual(wait, output_wait(line));
    }
}
