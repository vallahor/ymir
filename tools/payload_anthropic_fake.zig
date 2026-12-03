//! A recording fake of the Anthropic Messages wire for the payload parity check and the replay
//! trace. Each of them starts it as a child of its own program:
//!
//!   payload_parity --anthropic-fake PORT ANSWERS OUT
//!
//! ANSWERS is a JSON file {answers = [...], text = DEFAULT, main = TURN, lazy}: answer N goes to
//! request N, each an object with the optional parts thinking (with signature), text and tool
//! (with args, a JSON value or text). A request after the last answer gets DEFAULT as text (or
//! DEFAULT itself when it is an object). Every answer is one SSE stream with Content-Length and
//! Connection: close. OUT gets one JSON line per request in the order the requests came:
//! {answer, body, head = {request line, header lines}, n, want}. The fake writes OUT.ready when it
//! listens and stops when OUT.stop exists.
//!
//! The fake listens on 127.0.0.1:PORT and takes one connection at a time: connection N gets
//! answer N, and a connection after the last answer gets the default. It reads the whole request
//! (the head, then Content-Length bytes of body) before it answers, so a record always holds the
//! whole body. `lazy` (one request at a time, with no bound on the count of answers) gives the
//! same order; without it there are 7 answers at most, as before.
//!
//! `want` is the answer that the request's own content asks for: a request of the main session
//! (its first message holds TURN, the text of the first turn) with K assistant messages wants
//! answer K + 1, any other request (a worker, or a request after the last answer) wants 0, the
//! default. The driver voids a run where `answer` and `want` differ.
const std = @import("std");
const Io = std.Io;
const posix = std.posix;
const common = @import("gate/common.zig");
const host_link = @import("host_link.zig");
const lua_json = @import("lua_json.zig");
const Value = std.json.Value;
const get = host_link.get;
const text_of = host_link.text;

/// The first argument that makes a driver program run the fake.
pub const FLAG = "--anthropic-fake";
const MODEL = "claude-opus-5-5";
const ANSWERS_EAGER_MAX = 7;
/// The step of the wait for a connection or the stop file.
const POLL_MS = 50;
/// The longest wait of the fake for its stop file: a day.
const POLLS_MAX = 24 * 3600 * 1000 / POLL_MS;
/// The time a client has to send its whole request.
const REQUEST_MS = 30000;
const HEAD_BYTES_MAX = 64 << 10;
const BODY_BYTES_MAX = 64 << 20;
const ANSWERS_BYTES_MAX = 64 << 20;
const READ_CHUNK = 64 << 10;

pub const Error = error{ OutOfMemory, Failed } || Io.Writer.Error;

const Fake = struct {
    arena: std.mem.Allocator,
    io: Io,
    answers: []const Value,
    default: Value,
    main: ?[]const u8,
};

/// Runs the fake with args PORT ANSWERS OUT; the exit code of the child.
pub fn main_fake(
    arena: std.mem.Allocator,
    io: Io,
    args: []const []const u8,
    output: common.Output,
) Error!u8 {
    if (args.len < 3) {
        try output.print_err("usage: payload_parity {s} PORT ANSWERS OUT\n", .{FLAG});
        return 2;
    }
    const out_path = args[2];
    const port = std.fmt.parseInt(u16, args[0], 10) catch {
        try output.print_err("payload_anthropic_fake: bad port: {s}\n", .{args[0]});
        return 2;
    };
    const spec_text = switch (try common.read_file(arena, io, Io.Dir.cwd(), args[1])) {
        .ok => |bytes| bytes,
        .failed => {
            try output.print_err("payload_anthropic_fake: no {s}\n", .{args[1]});
            return 1;
        },
    };
    const spec = try lua_json.decode(arena, spec_text) orelse {
        try output.print_err("payload_anthropic_fake: {s} is not JSON\n", .{args[1]});
        return 1;
    };
    const lazy = truthy(get(spec, "lazy"));
    const answers: []const Value = if (get(spec, "answers")) |a|
        (if (a == .array) a.array.items else &.{})
    else
        &.{};
    if (answers.len > ANSWERS_EAGER_MAX and !lazy) {
        try output.print_err("payload_anthropic_fake: 7 answers at most\n", .{});
        return 2;
    }
    var fake: Fake = .{
        .arena = arena,
        .io = io,
        .answers = answers,
        .default = try default_answer(arena, get(spec, "text")),
        .main = text_of(get(spec, "main")),
    };
    const address = Io.net.IpAddress.parseIp4("127.0.0.1", port) catch unreachable;
    var server = address.listen(io, .{ .reuse_address = true }) catch |err| {
        try output.print_err("payload_anthropic_fake: listen on {d}: {t}\n", .{ port, err });
        return 1;
    };
    defer server.deinit(io);
    const record_file = Io.Dir.cwd().createFile(io, out_path, .{}) catch |err| {
        try output.print_err("payload_anthropic_fake: {s}: {t}\n", .{ out_path, err });
        return 1;
    };
    defer record_file.close(io);
    try write_marker(arena, io, out_path, ".ready", output);
    const stop = try std.mem.concat(arena, u8, &.{ out_path, ".stop" });
    var count: u32 = 0;
    for (0..POLLS_MAX) |_| {
        if (common.exists(io, Io.Dir.cwd(), stop)) break;
        var fds = [_]posix.pollfd{.{
            .fd = server.socket.handle,
            .events = posix.POLL.IN,
            .revents = 0,
        }};
        const ready = posix.poll(&fds, POLL_MS) catch |err| {
            try output.print_err("payload_anthropic_fake: poll: {t}\n", .{err});
            return 1;
        };
        if (ready == 0) continue;
        const stream = server.accept(io) catch |err| switch (err) {
            error.WouldBlock, error.ConnectionAborted => continue,
            else => |e| {
                try output.print_err("payload_anthropic_fake: accept: {t}\n", .{e});
                return 1;
            },
        };
        defer stream.close(io);
        count += 1;
        const line = try serve(&fake, stream, count);
        record_file.writeStreamingAll(io, line) catch |err| {
            try output.print_err("payload_anthropic_fake: {s}: {t}\n", .{ out_path, err });
            return 1;
        };
    }
    return 0;
}

fn write_marker(
    arena: std.mem.Allocator,
    io: Io,
    out_path: []const u8,
    suffix: []const u8,
    output: common.Output,
) Error!void {
    const path = try std.mem.concat(arena, u8, &.{ out_path, suffix });
    Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "" }) catch |err| {
        try output.print_err("payload_anthropic_fake: {s}: {t}\n", .{ path, err });
        return error.Failed;
    };
}

/// Lua truth of a decoded value: everything but nil and false.
fn truthy(value: ?Value) bool {
    const v = value orelse return false;
    return !(v == .bool and !v.bool);
}

/// The default answer: `text` when it is an object, else {text = text or "TURN-DONE"}.
fn default_answer(arena: std.mem.Allocator, text: ?Value) error{OutOfMemory}!Value {
    if (text) |t| if (t == .object) return t;
    var object: std.json.ObjectMap = .empty;
    try object.put(arena, "text", .{ .string = text_of(text) orelse "TURN-DONE" });
    return .{ .object = object };
}

const Request = struct { head: []const u8, body: []const u8 };

/// One connection: its request read whole, its answer written, and its record line.
fn serve(f: *Fake, stream: Io.net.Stream, n: u32) Error![]const u8 {
    const request = try read_request(f.arena, f.io, stream.socket.handle);
    const index: usize = if (n <= f.answers.len) n else 0;
    const answer = if (index > 0) f.answers[index - 1] else f.default;
    const reply = try reply_text(f.arena, index, answer);
    var buffer: [READ_CHUNK]u8 = undefined;
    var writer = stream.writer(f.io, &buffer);
    // A client that left before its answer still gets its record.
    writer.interface.writeAll(reply) catch |err| switch (err) {
        error.WriteFailed => {},
    };
    writer.interface.flush() catch |err| switch (err) {
        error.WriteFailed => {},
    };
    const body = body_text(f.arena, request.body) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
    };
    return record_line(f.arena, n, index, want_of(f, body), request.head, body);
}

/// The request bytes: the head up to its blank line, then Content-Length bytes of body, or a
/// chunked body up to its last chunk. A client that stops or ends early gives what came.
fn read_request(
    arena: std.mem.Allocator,
    io: Io,
    fd: posix.fd_t,
) error{OutOfMemory}!Request {
    var bytes: std.ArrayList(u8) = .empty;
    const deadline = Io.Timestamp.now(io, .awake).addDuration(.fromMilliseconds(REQUEST_MS));
    var head_end: ?usize = null;
    var body_start: usize = 0;
    while (head_end == null and bytes.items.len < HEAD_BYTES_MAX) {
        if (!try read_some(arena, io, fd, &bytes, deadline)) break;
        if (std.mem.find(u8, bytes.items, "\r\n\r\n")) |at| {
            head_end = at;
            body_start = at + 4;
        } else if (std.mem.find(u8, bytes.items, "\n\n")) |at| {
            head_end = at;
            body_start = at + 2;
        }
    }
    const head_len = head_end orelse return .{ .head = bytes.items, .body = "" };
    const head = bytes.items[0..head_len];
    const length = content_length(head);
    const chunked = header_has(head, "transfer-encoding", "chunked");
    while (bytes.items.len - body_start < BODY_BYTES_MAX) {
        const body = bytes.items[body_start..];
        if (length) |len| {
            if (body.len >= len) break;
        } else if (chunked) {
            if (std.mem.startsWith(u8, body, "0\r\n\r\n")) break;
            if (std.mem.endsWith(u8, body, "\r\n0\r\n\r\n")) break;
        } else break;
        if (!try read_some(arena, io, fd, &bytes, deadline)) break;
    }
    const body = bytes.items[body_start..];
    const len = @min(body.len, length orelse body.len);
    return .{ .head = bytes.items[0..head_len], .body = body[0..len] };
}

/// Reads what came before the deadline; false at the end of the stream, an error or the deadline.
fn read_some(
    arena: std.mem.Allocator,
    io: Io,
    fd: posix.fd_t,
    bytes: *std.ArrayList(u8),
    deadline: Io.Timestamp,
) error{OutOfMemory}!bool {
    try bytes.ensureUnusedCapacity(arena, READ_CHUNK);
    for (0..REQUEST_MS) |_| {
        const left_ns = Io.Timestamp.now(io, .awake).durationTo(deadline).toNanoseconds();
        if (left_ns <= 0) return false;
        const left_ms: i32 = @intCast(@min(@divFloor(left_ns, std.time.ns_per_ms) + 1, REQUEST_MS));
        var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
        const ready = posix.poll(&fds, left_ms) catch return false;
        if (ready == 0) continue;
        const free = bytes.unusedCapacitySlice();
        const n = posix.read(fd, free[0..@min(free.len, READ_CHUNK)]) catch |err| switch (err) {
            error.WouldBlock => continue,
            else => return false,
        };
        if (n == 0) return false;
        bytes.items.len += n;
        return true;
    }
    return false;
}

/// The value of the first header line `name` (any case) of a head, without the spaces around it.
fn header_value(head: []const u8, name: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, head, '\n');
    _ = lines.next();
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        const colon = std.mem.findScalar(u8, line, ':') orelse continue;
        if (!std.ascii.eqlIgnoreCase(line[0..colon], name)) continue;
        return std.mem.trim(u8, line[colon + 1 ..], " \t");
    }
    return null;
}

fn content_length(head: []const u8) ?usize {
    const value = header_value(head, "content-length") orelse return null;
    return std.fmt.parseInt(usize, value, 10) catch null;
}

fn header_has(head: []const u8, name: []const u8, word: []const u8) bool {
    const value = header_value(head, name) orelse return false;
    return std.ascii.findIgnoreCase(value, word) != null;
}

/// The body as the line reader of the script library gave it: lines joined with "\n", without
/// the "\r" before each newline and without a last newline.
fn body_text(arena: std.mem.Allocator, body: []const u8) error{OutOfMemory}![]const u8 {
    var rest = body;
    if (std.mem.endsWith(u8, rest, "\n")) {
        rest = rest[0 .. rest.len - 1];
        if (std.mem.endsWith(u8, rest, "\r")) rest = rest[0 .. rest.len - 1];
    }
    if (std.mem.find(u8, rest, "\r\n") == null) return rest;
    return std.mem.replaceOwned(u8, arena, rest, "\r\n", "\n");
}

/// The answer that a request body asks for (see `want` above); -1 when the body is not a
/// Messages request.
fn want_of(f: *const Fake, body: []const u8) i64 {
    const b = (lua_json.decode(f.arena, body) catch return -1) orelse return -1;
    const messages = get(b, "messages") orelse return -1;
    if (messages != .array or messages.array.items.len == 0) return -1;
    const first = messages.array.items[0];
    if (first != .object and first != .array and first != .null) return -1;
    if (f.main) |main| {
        const content = lua_json.encode(f.arena, get(first, "content") orelse .null) catch
            return 0;
        if (std.mem.find(u8, content, main) == null) return 0;
    }
    var k: usize = 0;
    for (messages.array.items) |m| {
        if (host_link.same(text_of(get(m, "role")), "assistant")) k += 1;
    }
    return if (k < f.answers.len) @intCast(k + 1) else 0;
}

fn record_line(
    arena: std.mem.Allocator,
    n: u32,
    answer: usize,
    want: i64,
    head: []const u8,
    body: []const u8,
) error{OutOfMemory}![]const u8 {
    var out: Io.Writer.Allocating = .init(arena);
    write_record(&out.writer, n, answer, want, head, body) catch return error.OutOfMemory;
    return out.written();
}

fn write_record(
    w: *Io.Writer,
    n: u32,
    answer: usize,
    want: i64,
    head: []const u8,
    body: []const u8,
) Io.Writer.Error!void {
    try w.print("{{\"answer\":{d},\"body\":{f},\"head\":[", .{ answer, std.json.fmt(body, .{}) });
    var lines = std.mem.splitScalar(u8, head, '\n');
    var first = true;
    while (lines.next()) |raw| {
        if (!first) try w.writeByte(',');
        first = false;
        try w.print("{f}", .{std.json.fmt(std.mem.trimEnd(u8, raw, "\r"), .{})});
    }
    try w.print("],\"n\":{d},\"want\":{d}}}\n", .{ n, want });
}

fn quote(w: *Io.Writer, s: []const u8) Io.Writer.Error!void {
    try w.print("{f}", .{std.json.fmt(s, .{})});
}

fn event(w: *Io.Writer, name: []const u8, data: []const u8) Io.Writer.Error!void {
    try w.print("event: {s}\ndata: {s}\n\n", .{ name, data });
}

/// One content block: its start, its deltas and its stop.
fn block(
    arena: std.mem.Allocator,
    w: *Io.Writer,
    index: *u32,
    start: []const u8,
    deltas: []const []const u8,
) (Io.Writer.Error || error{OutOfMemory})!void {
    try event(w, "content_block_start", try arena.print(
        "{{\"type\":\"content_block_start\",\"index\":{d},\"content_block\":{s}}}",
        .{ index.*, start },
    ));
    for (deltas) |d| {
        try event(w, "content_block_delta", try arena.print(
            "{{\"type\":\"content_block_delta\",\"index\":{d},\"delta\":{s}}}",
            .{ index.*, d },
        ));
    }
    try event(w, "content_block_stop", try arena.print(
        "{{\"type\":\"content_block_stop\",\"index\":{d}}}",
        .{index.*},
    ));
    index.* += 1;
}

fn json_text(arena: std.mem.Allocator, s: []const u8) error{OutOfMemory}![]const u8 {
    return arena.print("{f}", .{std.json.fmt(s, .{})});
}

/// The SSE stream of answer `a` for answer index `n`: thinking (thinking_delta,
/// signature_delta), text, tool_use.
fn stream_text(
    arena: std.mem.Allocator,
    n: usize,
    a: Value,
) (Io.Writer.Error || error{OutOfMemory})![]const u8 {
    var out: Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    var index: u32 = 0;
    try event(w, "message_start", try arena.print(
        "{{\"type\":\"message_start\",\"message\":{{\"id\":\"msg_{d}\",\"type\":\"message\"," ++
            "\"role\":\"assistant\",\"model\":\"" ++ MODEL ++ "\",\"content\":[]," ++
            "\"stop_reason\":null,\"stop_sequence\":null,\"usage\":{{\"input_tokens\":100," ++
            "\"cache_creation_input_tokens\":0,\"cache_read_input_tokens\":0," ++
            "\"output_tokens\":1}}}}}}",
        .{n},
    ));
    if (text_of(get(a, "thinking"))) |thinking| {
        const signature = text_of(get(a, "signature")) orelse try arena.print("sig-{d}", .{n});
        const start = "{\"type\":\"thinking\",\"thinking\":\"\",\"signature\":\"\"}";
        try block(arena, w, &index, start, &.{
            try arena.print("{{\"type\":\"thinking_delta\",\"thinking\":{s}}}", .{
                try json_text(arena, thinking),
            }),
            try arena.print("{{\"type\":\"signature_delta\",\"signature\":{s}}}", .{
                try json_text(arena, signature),
            }),
        });
    }
    if (text_of(get(a, "text"))) |text| {
        try block(arena, w, &index, "{\"type\":\"text\",\"text\":\"\"}", &.{
            try arena.print("{{\"type\":\"text_delta\",\"text\":{s}}}", .{
                try json_text(arena, text),
            }),
        });
    }
    const tool = text_of(get(a, "tool"));
    if (tool) |name| {
        const args_value = get(a, "args");
        const args = text_of(args_value) orelse
            lua_json.encode(arena, args_value orelse .null) catch "null";
        try block(arena, w, &index, try arena.print(
            "{{\"type\":\"tool_use\",\"id\":\"toolu_{d}\",\"name\":{s},\"input\":{{}}}}",
            .{ n, try json_text(arena, name) },
        ), &.{
            try arena.print("{{\"type\":\"input_json_delta\",\"partial_json\":{s}}}", .{
                try json_text(arena, args),
            }),
        });
    }
    const stop = text_of(get(a, "stop")) orelse if (tool != null) "tool_use" else "end_turn";
    try event(w, "message_delta", try arena.print(
        "{{\"type\":\"message_delta\",\"delta\":{{\"stop_reason\":\"{s}\"," ++
            "\"stop_sequence\":null}},\"usage\":{{\"output_tokens\":5}}}}",
        .{stop},
    ));
    try event(w, "message_stop", "{\"type\":\"message_stop\"}");
    return out.written();
}

fn reply_text(arena: std.mem.Allocator, n: usize, a: Value) error{OutOfMemory}![]const u8 {
    const body = stream_text(arena, n, a) catch |err| switch (err) {
        error.WriteFailed, error.OutOfMemory => return error.OutOfMemory,
    };
    return arena.print("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n" ++
        "Content-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ body.len, body });
}

test "anthropic fake streams an answer as the script fake did" {
    // no reference test: the expected stream is the output of stream() of
    // tools/payload_anthropic_fake.lua (base 95ab4285) for the same answer.
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const answer = (try lua_json.decode(arena, "{\"thinking\":\"hm\",\"text\":\"a\\\"b\"," ++
        "\"tool\":\"codemode\",\"args\":{\"code\":\"text(1)\",\"b\":2}}")).?;
    const want = "event: message_start\ndata: {\"type\":\"message_start\",\"message\":" ++
        "{\"id\":\"msg_3\",\"type\":\"message\",\"role\":\"assistant\"," ++
        "\"model\":\"claude-opus-5-5\",\"content\":[],\"stop_reason\":null," ++
        "\"stop_sequence\":null,\"usage\":{\"input_tokens\":100," ++
        "\"cache_creation_input_tokens\":0,\"cache_read_input_tokens\":0," ++
        "\"output_tokens\":1}}}\n\n" ++
        "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0," ++
        "\"content_block\":{\"type\":\"thinking\",\"thinking\":\"\",\"signature\":\"\"}}\n\n" ++
        "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0," ++
        "\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"hm\"}}\n\n" ++
        "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0," ++
        "\"delta\":{\"type\":\"signature_delta\",\"signature\":\"sig-3\"}}\n\n" ++
        "event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
        "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":1," ++
        "\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
        "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":1," ++
        "\"delta\":{\"type\":\"text_delta\",\"text\":\"a\\\"b\"}}\n\n" ++
        "event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":1}\n\n" ++
        "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":2," ++
        "\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_3\",\"name\":\"codemode\"," ++
        "\"input\":{}}}\n\n" ++
        "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":2," ++
        "\"delta\":{\"type\":\"input_json_delta\"," ++
        "\"partial_json\":\"{\\\"b\\\":2,\\\"code\\\":\\\"text(1)\\\"}\"}}\n\n" ++
        "event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":2}\n\n" ++
        "event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":" ++
        "{\"stop_reason\":\"tool_use\",\"stop_sequence\":null}," ++
        "\"usage\":{\"output_tokens\":5}}\n\n" ++
        "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n";
    try std.testing.expectEqualStrings(want, try stream_text(arena, 3, answer));
    const reply = try reply_text(arena, 0, try default_answer(arena, null));
    try std.testing.expect(std.mem.startsWith(u8, reply, "HTTP/1.1 200 OK\r\n" ++
        "Content-Type: text/event-stream\r\nContent-Length: "));
    try std.testing.expect(std.mem.find(u8, reply, "\"text\":\"TURN-DONE\"") != null);
}

test "anthropic fake records the answer that a request asks for" {
    // no reference test: the rows follow want_of and record of tools/payload_anthropic_fake.lua
    // (base 95ab4285) on the same bodies.
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const answers = [_]Value{ .null, .null };
    var f: Fake = .{
        .arena = arena,
        .io = std.testing.io,
        .answers = &answers,
        .default = .null,
        .main = "Fix it",
    };
    const rows = [_]struct { []const u8, i64 }{
        .{ "not json", -1 },
        .{ "{\"model\":\"m\"}", -1 },
        .{ "{\"messages\":[]}", -1 },
        .{ "{\"messages\":[{\"role\":\"user\",\"content\":\"Other\"}]}", 0 },
        .{ "{\"messages\":[{\"role\":\"user\",\"content\":\"Fix it now\"}]}", 1 },
        .{ "{\"messages\":[{\"role\":\"user\",\"content\":[{\"text\":\"Fix it\"}]}," ++
            "{\"role\":\"assistant\"}]}", 2 },
        .{ "{\"messages\":[{\"role\":\"user\",\"content\":\"Fix it\"},{\"role\":\"assistant\"}," ++
            "{\"role\":\"user\"},{\"role\":\"assistant\"}]}", 0 },
    };
    for (rows) |row| try std.testing.expectEqual(row[1], want_of(&f, row[0]));
    f.main = null;
    try std.testing.expectEqual(1, want_of(&f, "{\"messages\":[{\"content\":\"x\"}]}"));

    try std.testing.expectEqualStrings("{\"a\":1}\nb", try body_text(arena, "{\"a\":1}\r\nb\r\n"));
    const line = try record_line(arena, 2, 1, 1, "POST /v1 HTTP/1.1\r\nA: b", "{}");
    try std.testing.expectEqualStrings("{\"answer\":1,\"body\":\"{}\",\"head\":" ++
        "[\"POST /v1 HTTP/1.1\",\"A: b\"],\"n\":2,\"want\":1}\n", line);
    const head = "POST /v1 HTTP/1.1\r\ncontent-length: 12\r\nTransfer-Encoding: Chunked";
    try std.testing.expectEqual(12, content_length(head).?);
    try std.testing.expect(header_has(head, "transfer-encoding", "chunked"));
}
