//! A fake stdio MCP server for the MCP server tests: one JSON-RPC message per line on stdin and
//! stdout. argv[1] is the mode:
//! - `serve` answers initialize, tools/list (one tool, `echo`) and every other request with the
//!   text "ok"; a call whose arguments hold `crash` exits with code 3; notifications get nothing;
//! - `crash` exits with code 3 at once;
//! - `hang` reads one line and then sleeps; `sleep` sleeps at once;
//! - `text`, `long`, `twice` and `version` read one line, write one answer that breaks the
//!   protocol or a bound (not JSON, 6000 bytes with no line end, a key twice, JSON-RPC 1.0) and
//!   read one more line.
const std = @import("std");

const Mode = enum { serve, crash, hang, sleep, text, long, twice, version };

const MESSAGES_MAX: u32 = 100_000;
const LINE_BYTES_MAX = 64 * 1024;
/// The sleep of `hang` and `sleep`: longer than any test waits.
const SLEEP_S = 30;
const LONG_BYTES = 6000;

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const mode: Mode = if (args.len > 1)
        std.meta.stringToEnum(Mode, args[1]) orelse return 2
    else
        .serve;
    var in_buffer: [LINE_BYTES_MAX]u8 = undefined;
    var in_file = std.Io.File.stdin().reader(io, &in_buffer);
    const in = &in_file.interface;
    var out_buffer: [LINE_BYTES_MAX]u8 = undefined;
    var out_file = std.Io.File.stdout().writer(io, &out_buffer);
    const out = &out_file.interface;
    switch (mode) {
        .serve => return serve(init.gpa, in, out),
        .crash => return 3,
        .sleep => {
            try io.sleep(.fromSeconds(SLEEP_S), .awake);
            return 0;
        },
        .hang => {
            _ = try in.takeDelimiter('\n');
            try io.sleep(.fromSeconds(SLEEP_S), .awake);
            return 0;
        },
        .text, .long, .twice, .version => {
            _ = try in.takeDelimiter('\n');
            switch (mode) {
                .text => try out.writeAll("not json\n"),
                .long => try out.splatByteAll('a', LONG_BYTES),
                .twice => try out.writeAll(
                    "{\"jsonrpc\":\"2.0\",\"id\":1,\"id\":1,\"result\":{}}\n",
                ),
                .version => try out.writeAll("{\"jsonrpc\":\"1.0\",\"id\":1,\"result\":{}}\n"),
                else => unreachable,
            }
            try out.flush();
            _ = try in.takeDelimiter('\n');
            return 0;
        },
    }
}

fn serve(gpa: std.mem.Allocator, in: *std.Io.Reader, out: *std.Io.Writer) !u8 {
    var messages: u32 = 0;
    while (messages < MESSAGES_MAX) : (messages += 1) {
        const line = try in.takeDelimiter('\n') orelse return 0;
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        const arena = scratch.allocator();
        const message = try std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{});
        const id = message.object.get("id") orelse continue;
        const method = message.object.get("method").?.string;
        const params = message.object.get("params") orelse .null;
        const result: []const u8 = if (std.mem.eql(u8, method, "initialize"))
            "{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{\"tools\":{}}," ++
                "\"serverInfo\":{\"name\":\"fake\",\"version\":\"1\"}}"
        else if (std.mem.eql(u8, method, "tools/list"))
            "{\"tools\":[{\"name\":\"echo\",\"description\":\"Echo.\",\"inputSchema\":{\"type\":" ++
                "\"object\"}}]}"
        else if (crashes(params))
            return 3
        else
            "{\"content\":[{\"type\":\"text\",\"text\":\"ok\"}]}";
        try out.print(
            "{{\"jsonrpc\":\"2.0\",\"id\":{f},\"result\":{s}}}\n",
            .{ std.json.fmt(id, .{}), result },
        );
        try out.flush();
    }
    return 0;
}

/// A call whose arguments hold `crash`.
fn crashes(params: std.json.Value) bool {
    if (params != .object) return false;
    const arguments = params.object.get("arguments") orelse return false;
    return arguments == .object and arguments.object.get("crash") != null;
}
