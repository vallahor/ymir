//! A fake `claude` for the Claude Code backend tests: stream-json user lines on stdin,
//! stream-json lines on stdout. For each user line it prints an init line with its session id
//! (and the model `sonnet`, except in `slow`), one text delta, the assistant message and a result.
//! `FAKE_CLAUDE_MODE` picks the behavior:
//! - `reply` (the default): the reply text is `fake claude: <text>`;
//! - `args`: the reply text is the argv after the program, joined by spaces;
//! - `settings`: the reply text is the content of the `--settings` file;
//! - `hang`: reads the user line and answers nothing;
//! - `crash`: exits with code 3 at the first user line;
//! - `slow`: the first user line gets the init line and the message `WORKING_1`, with no
//!   result; a later user line that starts with `DIE` ends the fake with code 3, another is
//!   added to `steers.txt` in the working folder; a line that starts with `quick` gets the
//!   `reply` answer. An interrupt control request ends the working turn with an error result,
//!   unless a user line that starts with `DEAF` came first; a first user line that starts with
//!   `TOOL` also starts a Bash call that never ends;
//! - `tool`: asks `can_use_tool` for a Bash call first (the command is the user text) and
//!   replies with the behavior of the answer.
//! Each start adds a line `start` to `starts.txt` in the working folder, and each control
//! request adds its subtype to `controls.txt`. As Claude Code 2.1.332 does, it prints nothing
//! before the first user line, and its init line names the `ymir` MCP server as connected.
//! `--version` prints the version that the backend driver's probe accepts.
const std = @import("std");

const Mode = enum { reply, args, settings, hang, crash, slow, tool };

const LINES_MAX: u32 = 10_000;
const LINE_BYTES_MAX: usize = 1 << 20;
const SESSION_DEFAULT = "fake-session-1";
const VERSION_TEXT = "2.1.332 (Claude Code)\n";
const MCP_CONNECTED = "\"mcp_servers\":[{{\"name\":\"ymir\",\"status\":\"connected\"}}]";

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len == 2 and std.mem.eql(u8, args[1], "--version")) {
        try std.Io.File.stdout().writeStreamingAll(io, VERSION_TEXT);
        return 0;
    }
    const mode_text = init.environ_map.get("FAKE_CLAUDE_MODE") orelse "reply";
    const mode = std.meta.stringToEnum(Mode, mode_text) orelse return 2;
    var session_id: []const u8 = SESSION_DEFAULT;
    var settings_path: []const u8 = "";
    for (args, 0..) |arg, index| {
        if (index + 1 >= args.len) break;
        if (std.mem.eql(u8, arg, "--resume")) session_id = args[index + 1];
        if (std.mem.eql(u8, arg, "--settings")) settings_path = args[index + 1];
    }
    const argv_text = try std.mem.join(arena, " ", args[1..]);
    try append_line(io, arena, "starts.txt", "start");

    var in_buffer: [LINE_BYTES_MAX]u8 = undefined;
    var in_file = std.Io.File.stdin().reader(io, &in_buffer);
    const in = &in_file.interface;
    var out_buffer: [64 * 1024]u8 = undefined;
    var out_file = std.Io.File.stdout().writer(io, &out_buffer);
    const out = &out_file.interface;
    var lines: u32 = 0;
    var working = false;
    var deaf = false;

    while (lines < LINES_MAX) : (lines += 1) {
        var scratch: std.heap.ArenaAllocator = .init(init.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        const line = (in.takeDelimiter('\n') catch return 1) orelse return 0;
        const message = std.json.parseFromSliceLeaky(std.json.Value, a, line, .{}) catch return 1;
        const kind = message.object.get("type") orelse return 1;
        if (std.mem.eql(u8, kind.string, "control_request")) {
            const request_id = message.object.get("request_id").?.string;
            const subtype = message.object.get("request").?.object.get("subtype").?.string;
            try append_line(io, a, "controls.txt", subtype);
            if (mode != .slow or !working or deaf or !std.mem.eql(u8, subtype, "interrupt"))
                continue;
            working = false;
            try send(
                out,
                a,
                "{{\"type\":\"control_response\",\"response\":{{\"subtype\":\"success\"," ++
                    "\"request_id\":{f}}}}}",
                .{std.json.fmt(request_id, .{})},
            );
            try send(out, a, "{{\"type\":\"result\",\"subtype\":\"error_during_execution\"," ++
                "\"is_error\":true,\"session_id\":{f}}}", .{std.json.fmt(session_id, .{})});
            continue;
        }
        if (!std.mem.eql(u8, kind.string, "user")) continue;
        const text = try content_text(a, message.object.get("message").?.object.get("content").?);

        switch (mode) {
            .hang => continue,
            .crash => return 3,
            .slow => if (!std.mem.startsWith(u8, text, "quick")) {
                if (working) {
                    if (std.mem.startsWith(u8, text, "DIE")) return 3;
                    if (std.mem.startsWith(u8, text, "DEAF")) deaf = true;
                    try append_line(io, a, "steers.txt", text);
                    continue;
                }
                working = true;
                try send(
                    out,
                    a,
                    "{{\"type\":\"system\",\"subtype\":\"init\",\"session_id\":{f}," ++
                        MCP_CONNECTED ++ "}}",
                    .{std.json.fmt(session_id, .{})},
                );
                const tool = ",{\"type\":\"tool_use\",\"id\":\"toolu_1\",\"name\":\"Bash\"," ++
                    "\"input\":{\"command\":\"make\"}}";
                try send(out, a, "{{\"type\":\"assistant\",\"message\":{{\"role\":\"assistant\"," ++
                    "\"content\":[{{\"type\":\"text\",\"text\":\"WORKING_1\"}}{s}]}}}}", .{
                    if (std.mem.startsWith(u8, text, "TOOL")) tool else "",
                });
                continue;
            },
            else => {},
        }
        try send(
            out,
            a,
            "{{\"type\":\"system\",\"subtype\":\"init\",\"session_id\":{f},\"model\":\"sonnet\"," ++
                MCP_CONNECTED ++ "}}",
            .{std.json.fmt(session_id, .{})},
        );
        const reply = switch (mode) {
            .reply, .slow => try a.print("fake claude: {s}", .{text}),
            .args => argv_text,
            .settings => std.Io.Dir.cwd().readFileAlloc(
                io,
                settings_path,
                a,
                .limited(LINE_BYTES_MAX),
            ) catch "no settings file",
            .tool => try ask_tool(out, in, a, text),
            .hang, .crash => unreachable,
        };
        try send(out, a, "{{\"type\":\"stream_event\",\"event\":{{\"type\":\"content_block_delta" ++
            "\",\"index\":0,\"delta\":{{\"type\":\"text_delta\",\"text\":{f}}}}}," ++
            "\"session_id\":{f}}}", .{ std.json.fmt(reply, .{}), std.json.fmt(session_id, .{}) });
        try send(
            out,
            a,
            "{{\"type\":\"assistant\",\"message\":{{\"role\":\"assistant\",\"content\":[{{\"type" ++
                "\":\"text\",\"text\":{f}}}]}},\"session_id\":{f}}}",
            .{ std.json.fmt(reply, .{}), std.json.fmt(session_id, .{}) },
        );
        try send(
            out,
            a,
            "{{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false,\"result\":{f}," ++
                "\"session_id\":{f}}}",
            .{ std.json.fmt(reply, .{}), std.json.fmt(session_id, .{}) },
        );
    }
    return 0;
}

/// Asks `can_use_tool` for `Bash` with `command`, then waits for the control response; the
/// reply names its behavior and, for a deny, its message.
fn ask_tool(
    out: *std.Io.Writer,
    in: *std.Io.Reader,
    a: std.mem.Allocator,
    command: []const u8,
) ![]const u8 {
    try send(out, a, "{{\"type\":\"control_request\",\"request_id\":\"req-1\"," ++
        "\"request\":{{\"subtype\":\"can_use_tool\",\"tool_name\":\"Bash\",\"tool_use_id\":\"t" ++
        "oolu_1\",\"input\":{{\"command\":{f}}}}}}}", .{std.json.fmt(command, .{})});
    var lines: u32 = 0;
    while (lines < LINES_MAX) : (lines += 1) {
        const line = (try in.takeDelimiter('\n')) orelse return error.EndOfStream;
        const message = try std.json.parseFromSliceLeaky(std.json.Value, a, line, .{});
        if (!std.mem.eql(u8, message.object.get("type").?.string, "control_response")) continue;
        const answer = message.object.get("response").?.object.get("response").?.object;
        const behavior = answer.get("behavior").?.string;
        const why = if (answer.get("message")) |value| value.string else "";
        return a.print("tool {s}: {s}", .{ behavior, why });
    }
    return error.EndOfStream;
}

/// The text of a user message: a string, or the text blocks of an array joined.
fn content_text(a: std.mem.Allocator, content: std.json.Value) ![]const u8 {
    switch (content) {
        .string => |text| return text,
        .array => |blocks| {
            var text: std.ArrayList(u8) = .empty;
            for (blocks.items) |block| {
                const kind = block.object.get("type") orelse continue;
                if (!std.mem.eql(u8, kind.string, "text")) continue;
                try text.appendSlice(a, block.object.get("text").?.string);
            }
            return text.items;
        },
        else => return error.BadContent,
    }
}

/// Adds `text` and a newline to the file `name` in the working folder.
fn append_line(io: std.Io, a: std.mem.Allocator, name: []const u8, text: []const u8) !void {
    const old = std.Io.Dir.cwd().readFileAlloc(io, name, a, .limited(LINE_BYTES_MAX)) catch "";
    const data = try std.mem.concat(a, u8, &.{ old, text, "\n" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = name, .data = data });
}

fn send(
    out: *std.Io.Writer,
    a: std.mem.Allocator,
    comptime format: []const u8,
    values: anytype,
) !void {
    const line = try a.print(format, values);
    try out.writeAll(line);
    try out.writeAll("\n");
    try out.flush();
}
