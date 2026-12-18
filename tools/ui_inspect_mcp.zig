//! `zig build ui_inspect_mcp -- [--socket PATH]`: a stdio MCP server that forwards the tools
//! `inspect_tree`, `send_input` and `screenshot` to the debug live-window driver
//! (ui/gui/live_driver.zig, docs/design/titan-testing.md section 8.2). The socket path comes
//! from `--socket` or from `YMIR_UI_DRIVER=socket:<path>`. One driver request per tool call;
//! the driver's JSON-RPC response is the text of the tool result.

const std = @import("std");

const LINE_BYTES_MAX = 1 << 20;
const REQUESTS_MAX = 1 << 24;
const PROTOCOL_VERSION = "2025-06-18";

const McpMethod = enum {
    initialize,
    ping,
    @"tools/list",
    @"tools/call",
    @"notifications/initialized",
};

const Tool = enum { inspect_tree, send_input, screenshot };

const TOOLS_JSON =
    \\{"tools":[
++
    \\{"name":"inspect_tree","description":"The accessibility tree of the live window.",
++
    \\"inputSchema":{"type":"object","properties":{}}},
++
    \\{"name":"send_input","description":"Send L1 input ops (pointer_move, pointer_press,
++
    \\ pointer_release, key, text, scroll) to the live window.",
++
    \\"inputSchema":{"type":"object","properties":{"ops":{"type":"array"}},"required":["ops"]}},
++
    \\{"name":"screenshot","description":"Write a PNG of the live window.",
++
    \\"inputSchema":{"type":"object","properties":{"path":{"type":"string"}}}}]}
;

const SocketForwarder = struct {
    io: std.Io,
    path: []const u8,

    pub const Error = std.Io.net.UnixAddress.InitError || std.Io.net.UnixAddress.ConnectError ||
        error{ ReadFailed, WriteFailed, OutOfMemory, EndOfStream, StreamTooLong };

    /// Sends one request line and returns the response line (in `arena`).
    pub fn forward(
        forwarder: *SocketForwarder,
        arena: std.mem.Allocator,
        line: []const u8,
    ) Error![]const u8 {
        const address = try std.Io.net.UnixAddress.init(forwarder.path);
        const stream = try address.connect(forwarder.io);
        defer stream.close(forwarder.io);
        var write_buffer: [4096]u8 = undefined;
        var stream_writer = stream.writer(forwarder.io, &write_buffer);
        try stream_writer.interface.writeAll(line);
        try stream_writer.interface.writeByte('\n');
        try stream_writer.interface.flush();
        const read_buffer = try arena.alloc(u8, LINE_BYTES_MAX);
        var stream_reader = stream.reader(forwarder.io, read_buffer);
        const response = try stream_reader.interface.takeDelimiter('\n') orelse
            return error.EndOfStream;
        return try arena.dupe(u8, response);
    }
};

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    var socket_path: ?[]const u8 = null;
    var index: usize = 1;
    while (index < args.len) : (index += 1) {
        if (std.mem.eql(u8, args[index], "--socket") and index + 1 < args.len) {
            index += 1;
            socket_path = args[index];
        } else {
            std.debug.print("usage: ui_inspect_mcp [--socket PATH]\n", .{});
            return 2;
        }
    }
    if (socket_path == null) {
        if (init.environ_map.get("YMIR_UI_DRIVER")) |value| {
            if (std.mem.startsWith(u8, value, "socket:")) socket_path = value["socket:".len..];
        }
    }
    const path = socket_path orelse {
        std.debug.print("ui_inspect_mcp: pass --socket PATH or YMIR_UI_DRIVER=socket:PATH\n", .{});
        return 2;
    };
    const read_buffer = try arena.alloc(u8, LINE_BYTES_MAX);
    var stdin_reader = std.Io.File.stdin().reader(io, read_buffer);
    var write_buffer: [4096]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(io, &write_buffer);
    var forwarder: SocketForwarder = .{ .io = io, .path = path };
    _ = try serve(
        SocketForwarder,
        &forwarder,
        init.gpa,
        &stdin_reader.interface,
        &stdout_writer.interface,
        REQUESTS_MAX,
    );
    return 0;
}

pub const ServeError = error{ ReadFailed, WriteFailed, OutOfMemory, StreamTooLong };

/// Answers MCP lines from `reader` until the end of the stream or `requests_max`.
fn serve(
    comptime Forwarder: type,
    forwarder: *Forwarder,
    gpa: std.mem.Allocator,
    reader: *std.Io.Reader,
    writer: *std.Io.Writer,
    requests_max: u32,
) ServeError!u32 {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var served: u32 = 0;
    while (served < requests_max) : (served += 1) {
        _ = arena_state.reset(.retain_capacity);
        const line = try reader.takeDelimiter('\n') orelse break;
        const trimmed = std.mem.trimEnd(u8, line, "\r");
        if (trimmed.len == 0) continue;
        try handle(Forwarder, forwarder, arena_state.allocator(), trimmed, writer);
        try writer.flush();
    }
    return served;
}

fn handle(
    comptime Forwarder: type,
    forwarder: *Forwarder,
    arena: std.mem.Allocator,
    line: []const u8,
    out: *std.Io.Writer,
) error{ WriteFailed, OutOfMemory }!void {
    const message = std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{}) catch {
        return write_error(out, .null, -32700, "parse error");
    };
    if (message != .object) return write_error(out, .null, -32600, "invalid request");
    // A message with no id is a notification: it gets no response.
    const id = message.object.get("id") orelse return;
    const method_value = message.object.get("method") orelse .null;
    if (method_value != .string) return write_error(out, id, -32600, "invalid request");
    const method = std.meta.stringToEnum(McpMethod, method_value.string) orelse {
        return write_error(out, id, -32601, "method not found");
    };
    const params = message.object.get("params") orelse .null;
    switch (method) {
        .initialize => try write_result(out, id, "{\"protocolVersion\":\"" ++ PROTOCOL_VERSION ++
            "\",\"capabilities\":{\"tools\":{}}," ++
            "\"serverInfo\":{\"name\":\"ymir-ui-inspect\",\"version\":\"0.1.0\"}}"),
        .ping, .@"notifications/initialized" => try write_result(out, id, "{}"),
        .@"tools/list" => try write_result(out, id, TOOLS_JSON),
        .@"tools/call" => {
            const request = driver_request(arena, params) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.BadToolCall => {
                    return write_error(out, id, -32602, "unknown tool or arguments");
                },
            };
            const forwarded = forwarder.forward(arena, request);
            const response: []const u8, const failed: bool = if (forwarded) |reply|
                .{ reply, response_is_error(arena, reply) }
            else |err|
                .{ try std.mem.concat(arena, u8, &.{ "live driver: ", @errorName(err) }), true };
            try out.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
            try std.json.Stringify.value(id, .{}, out);
            try out.writeAll(",\"result\":{\"content\":[{\"type\":\"text\",\"text\":");
            try std.json.Stringify.encodeJsonString(response, .{}, out);
            try out.print("}}],\"isError\":{}}}}}\n", .{failed});
        },
    }
}

/// The live-driver JSON-RPC line of an MCP `tools/call`.
fn driver_request(
    arena: std.mem.Allocator,
    params: std.json.Value,
) error{ OutOfMemory, BadToolCall }![]const u8 {
    if (params != .object) return error.BadToolCall;
    const name = params.object.get("name") orelse return error.BadToolCall;
    if (name != .string) return error.BadToolCall;
    const tool = std.meta.stringToEnum(Tool, name.string) orelse return error.BadToolCall;
    const arguments = params.object.get("arguments") orelse .null;
    if (arguments != .null and arguments != .object) return error.BadToolCall;
    var line: std.Io.Writer.Allocating = .init(arena);
    const w = &line.writer;
    w.print("{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"{t}\"", .{tool}) catch
        return error.OutOfMemory;
    switch (tool) {
        .inspect_tree => {},
        .send_input, .screenshot => if (arguments == .object) {
            w.writeAll(",\"params\":") catch return error.OutOfMemory;
            std.json.Stringify.value(arguments, .{}, w) catch return error.OutOfMemory;
        } else if (tool == .send_input) return error.BadToolCall,
    }
    w.writeAll("}") catch return error.OutOfMemory;
    return line.written();
}

fn response_is_error(arena: std.mem.Allocator, reply: []const u8) bool {
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, reply, .{}) catch
        return true;
    if (value != .object) return true;
    return value.object.get("error") != null;
}

fn write_result(
    out: *std.Io.Writer,
    id: std.json.Value,
    result: []const u8,
) error{WriteFailed}!void {
    try out.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
    try std.json.Stringify.value(id, .{}, out);
    try out.print(",\"result\":{s}}}\n", .{result});
}

fn write_error(
    out: *std.Io.Writer,
    id: std.json.Value,
    code: i32,
    message: []const u8,
) error{WriteFailed}!void {
    try out.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
    try std.json.Stringify.value(id, .{}, out);
    try out.print(",\"error\":{{\"code\":{d},\"message\":\"{s}\"}}}}\n", .{ code, message });
}

const FakeForwarder = struct {
    last: [512]u8 = undefined,
    last_len: usize = 0,
    reply: []const u8,

    pub fn forward(
        fake: *FakeForwarder,
        arena: std.mem.Allocator,
        line: []const u8,
    ) error{OutOfMemory}![]const u8 {
        @memcpy(fake.last[0..line.len], line);
        fake.last_len = line.len;
        return try arena.dupe(u8, fake.reply);
    }
};

test "ui_inspect_mcp: tools/call forwards one driver request and wraps its response" {
    const gpa = std.testing.allocator;
    var fake: FakeForwarder = .{
        .reply = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"accepted\":1}}",
    };
    var reader: std.Io.Reader = .fixed(
        \\{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}
        \\{"jsonrpc":"2.0","method":"notifications/initialized"}
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"send_input",
    ++
        \\"arguments":{"ops":[{"text":"a"}]}}}
        \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"rm"}}
        \\{"jsonrpc":"2.0","id":4,"method":"resources/list"}
        \\
    );
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try std.testing.expectEqual(5, try serve(FakeForwarder, &fake, gpa, &reader, &out.writer, 8));
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","id":1,"method":"send_input","params":{"ops":[{"text":"a"}]}}
    , fake.last[0..fake.last_len]);
    const written = out.written();
    var lines = std.mem.splitScalar(u8, written, '\n');
    const first_line = lines.next().?;
    try std.testing.expect(std.mem.startsWith(u8, first_line, "{\"jsonrpc\":\"2.0\",\"id\":1," ++
        "\"result\":{\"protocolVersion\""));
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","id":2,"result":{"content":[{"type":"text","text":
    ++
        \\"{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"accepted\":1}}"}],"isError":false}}
    , lines.next().?);
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","id":3,"error":{"code":-32602,"message":"unknown tool or arguments"}}
    , lines.next().?);
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","id":4,"error":{"code":-32601,"message":"method not found"}}
    , lines.next().?);
    try std.testing.expectEqualStrings("", lines.next().?);
}

test "ui_inspect_mcp: the tool list names the three tools" {
    const gpa = std.testing.allocator;
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, TOOLS_JSON, .{});
    defer parsed.deinit();
    const tools = parsed.value.object.get("tools").?.array.items;
    try std.testing.expectEqual(3, tools.len);
    for (tools, std.enums.values(Tool)) |tool, expected| {
        try std.testing.expectEqualStrings(@tagName(expected), tool.object.get("name").?.string);
    }
}
