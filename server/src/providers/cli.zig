//! The command lines of the provider library:
//!
//! - `ymir-server fake-provider [--port N] [--text T] [--deltas N] [--tool CMD] [--tool-name NAME]
//!   [--tool-arg NAME] [--delay MS] [--replay FILE]...`: the fake provider on 127.0.0.1 until
//!   the process ends. With `--replay` it sends the recorded streams in turn; else the
//!   scripted chat stream. `--tool-name codemode --tool-arg code` makes the tool call a script.
//! - `ymir-server provider-check FILE [--model M]`: loads a descriptor from its JSON form and
//!   runs a tool turn and a text turn of it against the fake provider. Exit 0 when both
//!   turns give the expected events.

const std = @import("std");
const types = @import("types.zig");
const descriptor_mod = @import("descriptor.zig");
const adapter = @import("adapter.zig");
const transport = @import("transport.zig");
const fake = @import("fake.zig");
const Document = @import("../wire/document.zig");
const lifeline = @import("../platform/lifeline.zig");

const Writer = std.Io.Writer;

pub const EXIT_FAILED: u8 = 1;
pub const EXIT_USAGE: u8 = 2;
/// The most recorded streams of one fake provider.
pub const REPLAYS_MAX: u32 = 64;
pub const REPLAY_BYTES_MAX: u32 = 64 * 1024 * 1024;

pub const FAKE_USAGE =
    "usage: ymir-server fake-provider [--port N] [--text T] [--deltas N] [--tool CMD] " ++
    "[--tool-name NAME] [--tool-arg NAME] [--tool-args JSON] [--delay MS] [--replay FILE]...\n";
pub const CHECK_USAGE =
    \\usage: ymir-server provider-check FILE [--model M]
    \\
;

/// The options of `fake-provider`; each takes a value.
const FakeOption = enum {
    @"--port",
    @"--delay",
    @"--deltas",
    @"--text",
    @"--tool",
    @"--tool-name",
    @"--tool-arg",
    @"--tool-args",
    @"--replay",
};

fn value_of(args: []const []const u8, at: *usize) ?[]const u8 {
    if (at.* + 1 >= args.len) return null;
    at.* += 1;
    return args[at.*];
}

pub const FakeArgs = struct { port: u16, delay_ms: u32, replies: std.ArrayList(fake.Reply) };

pub const ParseFakeError = std.mem.Allocator.Error || Writer.Error;

/// The fake provider's options, with each `--replay` file read once; null: the usage or the
/// read failure went to `err`.
pub fn parse_fake(
    arena: std.mem.Allocator,
    io: std.Io,
    args: []const []const u8,
    err: *Writer,
) ParseFakeError!?FakeArgs {
    var port: u16 = 0;
    var delay_ms: u32 = 0;
    var script: fake.Script = .{};
    var replies: std.ArrayList(fake.Reply) = .empty;
    var at: usize = 0;
    while (at < args.len) : (at += 1) {
        const option = std.meta.stringToEnum(FakeOption, args[at]) orelse {
            try err.writeAll(FAKE_USAGE);
            return null;
        };
        const value = value_of(args, &at) orelse {
            try err.writeAll(FAKE_USAGE);
            return null;
        };
        const number = std.fmt.parseInt(u32, value, 10) catch null;
        const valid = switch (option) {
            .@"--port" => number != null and number.? <= std.math.maxInt(u16),
            .@"--delay" => number != null,
            .@"--deltas" => number != null and number.? <= fake.DELTAS_MAX,
            .@"--text" => true,
            .@"--tool", .@"--tool-args" => value.len <= fake.TOOL_BYTES_MAX,
            .@"--tool-name", .@"--tool-arg" => value.len > 0 and value.len <= fake.TOOL_NAME_MAX,
            .@"--replay" => replies.items.len < REPLAYS_MAX,
        };
        if (!valid) {
            try err.writeAll(FAKE_USAGE);
            return null;
        }
        switch (option) {
            .@"--port" => port = @intCast(number.?),
            .@"--delay" => delay_ms = number.?,
            .@"--deltas" => script.deltas = number.?,
            .@"--text" => script.text = value,
            .@"--tool" => script.tool = value,
            .@"--tool-name" => script.tool_name = value,
            .@"--tool-arg" => script.tool_arg = value,
            .@"--tool-args" => script.tool_args = value,
            .@"--replay" => {
                const bytes = std.Io.Dir.cwd().readFileAlloc(
                    io,
                    value,
                    arena,
                    .limited(REPLAY_BYTES_MAX),
                ) catch |e| {
                    try err.print("error: cannot read {s}: {t}\n", .{ value, e });
                    return null;
                };
                try replies.append(arena, .{ .recorded = bytes });
            },
        }
    }
    if (replies.items.len == 0) try replies.append(arena, .{ .script = script });
    return .{ .port = port, .delay_ms = delay_ms, .replies = replies };
}

/// Serves the fake provider. `parsed`: the options already parsed from `args`, so each replay
/// file is read once; null: parse them here.
pub fn fake_provider(
    init: std.process.Init,
    args: []const []const u8,
    parsed_args: ?FakeArgs,
    out: *Writer,
    err: *Writer,
) !u8 {
    const io = init.io;
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const parsed = parsed_args orelse (try parse_fake(
        arena,
        io,
        args,
        err,
    )) orelse return EXIT_USAGE;
    const port = parsed.port;
    const delay_ms = parsed.delay_ms;
    const replies = parsed.replies;
    // A test harness (`lifeline.HARNESS_ENV`) that is gone ends the fake provider too.
    lifeline.watch(io, lifeline.owners_of(io, init.environ_map, false), harness_gone) catch {
        try err.writeAll("ymir-server fake-provider: cannot start the lifeline thread\n");
        return EXIT_FAILED;
    };
    var server = try fake.Server.init(io, port, replies.items);
    defer server.deinit(io, gpa);
    server.frame_delay_ms = delay_ms;
    server.forever = true;
    var url_buffer: [64]u8 = undefined;
    try out.print("listening on {s}\n", .{server.url(&url_buffer)});
    try out.flush();
    try server.serve(io, gpa);
    return 0;
}

fn harness_gone() void {
    std.process.exit(EXIT_FAILED);
}

const Collector = struct {
    out: *Writer,
    last: ?types.Event = null,
    write_failed: bool = false,

    fn receive(context: *anyopaque, event: types.Event) void {
        const collector: *Collector = @ptrCast(@alignCast(context));
        collector.out.print("{f}\n", .{event}) catch {
            collector.write_failed = true;
        };
        collector.last = switch (event) {
            .stop, .@"error" => event,
            else => collector.last,
        };
    }
};

fn stopped_with(collector: *const Collector, reason: types.StopReason) bool {
    const last = collector.last orelse return false;
    return last == .stop and last.stop == reason;
}

pub fn valid_check_args(args: []const []const u8) bool {
    return args.len == 1 or (args.len == 3 and std.mem.eql(u8, args[1], "--model"));
}

/// `text`: the descriptor file's bytes when the caller already read them with this bound; null
/// reads the file here.
pub fn provider_check(
    init: std.process.Init,
    args: []const []const u8,
    text_read: ?[]const u8,
    out: *Writer,
    err: *Writer,
) !u8 {
    const io = init.io;
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    if (!valid_check_args(args)) {
        try err.writeAll(CHECK_USAGE);
        return EXIT_USAGE;
    }
    const model = if (args.len == 3) args[2] else "model-under-check";
    const text = text_read orelse std.Io.Dir.cwd().readFileAlloc(
        io,
        args[0],
        arena,
        .limited(descriptor_mod.JSON_BYTES_MAX + 1),
    ) catch |e| {
        try err.print("error: cannot read {s}: {t}\n", .{ args[0], e });
        return EXIT_USAGE;
    };
    const entry = descriptor_mod.parse_json(arena, text, null) catch |e| {
        try err.print("error: {s} is not a valid descriptor: {t}\n", .{ args[0], e });
        return EXIT_FAILED;
    };
    if (entry.wire != .chat) {
        try err.print(
            "error: the fake provider speaks the chat wire; {s} uses {t}\n",
            .{ entry.id, entry.wire },
        );
        return EXIT_FAILED;
    }
    var url_buffer: [adapter.URL_BYTES_MAX]u8 = undefined;
    try out.print("descriptor {s}: wire {t}, auth {t}, endpoint {s}\n", .{
        entry.id, entry.wire, entry.auth, try adapter.url(&url_buffer, &entry),
    });

    const replies = [_]fake.Reply{
        .{ .script = .{ .tool = "ls" } },
        .{ .script = .{ .text = "done" } },
    };
    var server = try fake.Server.init(io, 0, &replies);
    defer server.deinit(io, gpa);
    var serving = try io.concurrent(fake.Server.serve, .{ &server, io, gpa });
    // After the await below, the cancel only returns the stored result.
    defer if (serving.cancel(io)) |_| {} else |e| std.log.debug("fake provider: {t}", .{e});
    var fake_url_buffer: [64]u8 = undefined;
    const options: transport.Options = .{ .base_url = server.url(&fake_url_buffer) };
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    var detached: std.Io.Group = .init;
    defer detached.cancel(io);
    var lookups: transport.Lookups = .{};
    var abort: transport.Abort = .{};
    var collector: Collector = .{ .out = out };
    const sink: transport.Sink = .{ .context = &collector, .function = Collector.receive };
    const credential: adapter.Credential = .{ .secret = "provider-check-key" };

    const tools = [_]types.ToolSchema{.{
        .name = "bash",
        .description = "Run a shell command.",
        .schema = "{\"type\":\"object\",\"properties\":{\"command\":{\"type\":\"string\"}}," ++
            "\"required\":[\"command\"]}",
    }};
    const first = [_]types.Message{
        .{ .role = .user, .blocks = &.{.{ .text = "List the files." }} },
    };
    var request: types.Request = .{
        .model = model,
        .system = .{ .head = "You are a coding agent.\n" },
        .messages = &first,
        .tools = &tools,
        .cache_key = "provider-check",
    };
    try out.writeAll("turn 1\n");
    _ = try transport.call(
        &client,
        &detached,
        &lookups,
        gpa,
        &request,
        &entry,
        credential,
        &abort,
        sink,
        options,
    );
    const tool_turn = stopped_with(&collector, .tool_use);

    const second = [_]types.Message{
        first[0],
        .{ .role = .assistant, .blocks = &.{.{ .tool_call = .{
            .id = "call_fake_1",
            .name = "bash",
            .args_json = "{\"command\":\"ls\"}",
        } }} },
        .{ .role = .user, .blocks = &.{.{ .tool_result = .{
            .call_id = "call_fake_1",
            .parts = &.{.{ .text = "a.txt" }},
        } }} },
    };
    request.messages = &second;
    collector.last = null;
    try out.writeAll("turn 2\n");
    _ = try transport.call(
        &client,
        &detached,
        &lookups,
        gpa,
        &request,
        &entry,
        credential,
        &abort,
        sink,
        options,
    );
    const text_turn = stopped_with(&collector, .end_turn);
    // The server's last read ends when the client closes the connection.
    try detached.await(io);
    client.deinit();
    client = .{ .allocator = gpa, .io = io };
    try serving.await(io);

    var bodies_valid = server.bodies.items.len == 2;
    for (server.bodies.items, 1..) |body, number| {
        _ = Document.parse(arena, body) catch {
            bodies_valid = false;
            continue;
        };
        try out.print("body {d}: {s}\n", .{ number, body });
    }
    const pass = tool_turn and text_turn and bodies_valid and !collector.write_failed;
    try out.print("provider-check: {s}\n", .{if (pass) "pass" else "fail"});
    return if (pass) 0 else EXIT_FAILED;
}
