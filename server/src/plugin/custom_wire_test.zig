//! The custom-wire examples, Lua and native, driven by the Zig custom-wire runner: the same
//! NDJSON bytes give the same events, and every invalid record fails closed.
const std = @import("std");
const Allocator = std.mem.Allocator;
const test_options = @import("test_options");
const custom_wire = @import("custom_wire.zig");
const LuaPlugin = @import("lua_plugin.zig");
const NativePlugin = @import("native_plugin.zig");
const descriptor = @import("descriptor.zig");
const Plugin = @import("invoke.zig");

const testing = std.testing;
const Runtime = enum { lua, native };

/// One loaded example of either runtime.
const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    runtime: Runtime,
    lua: LuaPlugin = undefined,
    native: NativePlugin = undefined,

    fn init(fixture: *Fixture, runtime: Runtime, config: []const u8) !void {
        fixture.* = .{ .arena = .init(testing.allocator), .runtime = runtime };
        errdefer fixture.arena.deinit();
        const scratch = fixture.arena.allocator();
        switch (runtime) {
            .lua => try fixture.lua.load(
                testing.allocator,
                scratch,
                "plugin.lua",
                @embedFile("custom_wire_lua"),
                config,
                null,
                null,
            ),
            .native => try fixture.native.load(
                testing.allocator,
                scratch,
                test_options.custom_wire_native,
                config,
                null,
            ),
        }
    }

    fn deinit(fixture: *Fixture) void {
        switch (fixture.runtime) {
            .lua => fixture.lua.deinit(),
            .native => fixture.native.deinit(),
        }
        fixture.arena.deinit();
    }

    fn plugin(fixture: *Fixture) Plugin {
        return switch (fixture.runtime) {
            .lua => fixture.lua.as_plugin(),
            .native => fixture.native.as_plugin(),
        };
    }
};

/// The events of `bytes` as lines, or "failed: WHY".
fn stream_text(runtime: Runtime, bytes: []const []const u8) ![]u8 {
    var fixture: Fixture = undefined;
    try fixture.init(runtime, "{}");
    defer fixture.deinit();
    const arena = fixture.arena.allocator();
    var stream: custom_wire.Stream = try .init(
        testing.allocator,
        fixture.plugin(),
        "custom-wire",
        .ndjson,
        &.{"lookup"},
    );
    defer stream.deinit();
    var events: std.ArrayList(@import("../providers/types.zig").Event) = .empty;
    var failed: custom_wire.Diagnostics = .{};
    var failure: ?custom_wire.StreamError = null;
    for (bytes) |chunk| {
        stream.push(arena, chunk, &events, &failed) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => |stream_error| failure = stream_error,
        };
        if (failure != null) break;
    }
    if (failure == null) stream.finish(arena, &events, &failed) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => |stream_error| failure = stream_error,
    };
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    errdefer out.deinit();
    for (events.items) |event| try out.writer.print("{f}\n", .{event});
    if (failure) |err| try out.writer.print("failed: {s}\n", .{custom_wire.describe(err, failed)});
    return out.toOwnedSlice();
}

const GOOD = [_][]const u8{
    "{\"kind\":\"thinking\",\"value\":\"Considering.\"}\n{\"kind\":\"text\",\"val",
    "ue\":\"Hello\"}\n{\"kind\":\"usage\",\"input\":12,\"output\":3}\n",
    "{\"kind\":\"tool\",\"id\":\"call-1\",\"name\":\"lookup\",\"arguments\":{\"query\":\"x\"}}\n" ++
        "{\"kind\":\"done\"}",
};

const GOOD_EVENTS =
    \\thinking_delta "Considering."
    \\text_delta "Hello"
    \\usage input=12 output=3 cache_read=0 cache_write=0 cache_write_1h=0
    \\tool_start 0 "call-1" "lookup"
    \\tool_args_delta 0 "{\"query\":\"x\"}"
    \\stop tool_use
    \\
;

fn expect_stream(runtime: Runtime, expected: []const u8, bytes: []const []const u8) !void {
    const text = try stream_text(runtime, bytes);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(expected, text);
}

fn expect_failure(runtime: Runtime, bytes: []const []const u8) !void {
    const text = try stream_text(runtime, bytes);
    defer testing.allocator.free(text);
    try testing.expect(std.mem.find(u8, text, "failed: ") != null);
}

fn register_text(runtime: Runtime, config: []const u8) ![]u8 {
    var fixture: Fixture = undefined;
    try fixture.init(runtime, config);
    defer fixture.deinit();
    const arena = fixture.arena.allocator();
    const outcome = try fixture.plugin().invoke(arena, "register", "{}");
    const parsed = try descriptor.parse_batch(arena, outcome.text);
    const provider = parsed.descriptors[0].provider;
    return testing.allocator.print(
        "{s} {t} {t} {s} {s}",
        .{ provider.id, provider.wire, provider.framing, provider.base, provider.models[0].id },
    );
}

fn expect_register(runtime: Runtime) !void {
    const text = try register_text(runtime, "{\"base\":\"http://127.0.0.1:9/x\"}");
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(
        "custom-wire custom ndjson http://127.0.0.1:9/x custom-chat",
        text,
    );
}

const REQUEST_INPUT: custom_wire.Normalized = .{
    .base = "http://h/infer",
    .model = "custom-chat",
    .credential = "",
    .system = "Be brief.",
    .messages = &.{"{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"Hi\"}]}"},
    .tools = &.{},
    .max_tokens = 100,
    .thinking = "off",
};

fn request_text(runtime: Runtime, input: custom_wire.Normalized) ![]u8 {
    var fixture: Fixture = undefined;
    try fixture.init(runtime, "{}");
    defer fixture.deinit();
    const arena = fixture.arena.allocator();
    return switch (try custom_wire.request(
        arena,
        fixture.plugin(),
        "custom-wire",
        .{ .normalized = input },
    )) {
        .request => |request| testing.allocator.print(
            "{s} {s}: {s}",
            .{ request.url, request.headers[1].name, request.headers[1].value },
        ),
        .failed => |why| testing.allocator.print("failed: {s}", .{why}),
    };
}

fn expect_request(runtime: Runtime) !void {
    const text = try request_text(runtime, REQUEST_INPUT);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("http://h/infer Accept: application/x-ndjson", text);
}

fn expect_request_refused(runtime: Runtime) !void {
    var input = REQUEST_INPUT;
    input.messages = &.{"{\"role\":\"user\",\"content\":[{\"type\":\"image\"}]}"};
    const text = try request_text(runtime, input);
    defer testing.allocator.free(text);
    try testing.expect(std.mem.startsWith(u8, text, "failed: "));
}

fn expect_unsupported(runtime: Runtime) !void {
    var fixture: Fixture = undefined;
    try fixture.init(runtime, "{}");
    defer fixture.deinit();
    const outcome = try fixture.plugin().invoke(
        fixture.arena.allocator(),
        "provider.custom-wire.response",
        "{}",
    );
    try testing.expect(outcome.is_error);
}

test "custom wire lua: the example registers its provider" {
    try expect_register(.lua);
}
test "custom wire native: the example registers its provider" {
    try expect_register(.native);
}
test "custom wire lua: the request goes to the base with the NDJSON accept header" {
    try expect_request(.lua);
}
test "custom wire native: the request goes to the base with the NDJSON accept header" {
    try expect_request(.native);
}
test "custom wire lua: an unsupported content block fails the request" {
    try expect_request_refused(.lua);
}
test "custom wire native: an unsupported content block fails the request" {
    try expect_request_refused(.native);
}
test "custom wire lua: split NDJSON bytes stream as events" {
    try expect_stream(.lua, GOOD_EVENTS, &GOOD);
}
test "custom wire native: split NDJSON bytes stream as events" {
    try expect_stream(.native, GOOD_EVENTS, &GOOD);
}
test "custom wire lua: an unknown record kind fails" {
    try expect_failure(.lua, &.{"{\"kind\":\"unknown\"}\n"});
}
test "custom wire native: an unknown record kind fails" {
    try expect_failure(.native, &.{"{\"kind\":\"unknown\"}\n"});
}
test "custom wire lua: a negative usage count fails" {
    try expect_failure(.lua, &.{"{\"kind\":\"usage\",\"input\":-1,\"output\":3}\n"});
}
test "custom wire native: a negative usage count fails" {
    try expect_failure(.native, &.{"{\"kind\":\"usage\",\"input\":-1,\"output\":3}\n"});
}
test "custom wire lua: a fractional usage count fails" {
    try expect_failure(.lua, &.{"{\"kind\":\"usage\",\"input\":1.5,\"output\":3}\n"});
}
test "custom wire native: a fractional usage count fails" {
    try expect_failure(.native, &.{"{\"kind\":\"usage\",\"input\":1.5,\"output\":3}\n"});
}
test "custom wire lua: a stream without a terminal record fails" {
    try expect_failure(.lua, &.{"{\"kind\":\"text\",\"value\":\"a\"}\n"});
}
test "custom wire native: a stream without a terminal record fails" {
    try expect_failure(.native, &.{"{\"kind\":\"text\",\"value\":\"a\"}\n"});
}
test "custom wire lua: a record after the terminal record fails" {
    try expect_failure(.lua, &.{"{\"kind\":\"done\"}\n{\"kind\":\"text\",\"value\":\"a\"}\n"});
}
test "custom wire native: a record after the terminal record fails" {
    try expect_failure(.native, &.{"{\"kind\":\"done\"}\n{\"kind\":\"text\",\"value\":\"a\"}\n"});
}
test "custom wire lua: a tool that was not offered fails" {
    try expect_failure(
        .lua,
        &.{"{\"kind\":\"tool\",\"id\":\"c\",\"name\":\"rm\",\"arguments\":{}}\n{\"kind\":\"done" ++
            "\"}\n"},
    );
}
test "custom wire native: a tool that was not offered fails" {
    try expect_failure(
        .native,
        &.{"{\"kind\":\"tool\",\"id\":\"c\",\"name\":\"rm\",\"arguments\":{}}\n{\"kind\":\"done" ++
            "\"}\n"},
    );
}
test "custom wire lua: provider.custom-wire.response is unsupported" {
    try expect_unsupported(.lua);
}
test "custom wire native: provider.custom-wire.response is unsupported" {
    try expect_unsupported(.native);
}

/// A plugin that keeps its last input and answers with `output`.
const FakeRequest = struct {
    output: []const u8,
    input: []const u8 = "",

    fn plugin(fake: *FakeRequest) Plugin {
        return .{ .context = fake, .invoke_fn = invoke };
    }

    fn invoke(
        context: *anyopaque,
        arena: Allocator,
        _: []const u8,
        input: []const u8,
        _: Plugin.Payload,
    ) Allocator.Error!Plugin.Outcome {
        const fake: *FakeRequest = @ptrCast(@alignCast(context));
        fake.input = try arena.dupe(u8, input);
        return .{ .is_error = false, .text = fake.output };
    }
};

/// A stream plugin that counts its calls and the frames of each; the final call stops.
const FakeStream = struct {
    calls: u32 = 0,
    frames: [CALLS_MAX]u32 = @splat(0),

    const CALLS_MAX = 8;
    const STOP = "{\"state\":null,\"events\":[{\"type\":\"stop\",\"delta\":\"stop\"}]}";
    const MORE = "{\"state\":null,\"events\":[]}";

    fn plugin(fake: *FakeStream) Plugin {
        return .{ .context = fake, .invoke_fn = invoke };
    }

    fn invoke(
        context: *anyopaque,
        arena: Allocator,
        _: []const u8,
        input: []const u8,
        _: Plugin.Payload,
    ) Allocator.Error!Plugin.Outcome {
        const fake: *FakeStream = @ptrCast(@alignCast(context));
        const bad: Plugin.Outcome = .{ .is_error = true, .text = "the input is not a stream call" };
        const root = std.json.parseFromSliceLeaky(std.json.Value, arena, input, .{}) catch |err|
            switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return bad,
            };
        if (root != .object) return bad;
        const frames = root.object.get("frames") orelse return bad;
        const final = root.object.get("final") orelse return bad;
        if (frames != .array or final != .bool) return bad;
        if (fake.calls == CALLS_MAX) return bad;
        fake.frames[fake.calls] = @intCast(frames.array.items.len);
        fake.calls += 1;
        return .{ .is_error = false, .text = if (final.bool) STOP else MORE };
    }
};

/// Pushes each chunk of NDJSON `chunks` to one stream of `fake`, then finishes it.
fn fake_stream(
    fake: *FakeStream,
    arena: Allocator,
    chunks: []const []const u8,
) (custom_wire.StreamError || Allocator.Error)!void {
    var stream: custom_wire.Stream =
        try .init(testing.allocator, fake.plugin(), "p", .ndjson, &.{});
    defer stream.deinit();
    var events: std.ArrayList(@import("../providers/types.zig").Event) = .empty;
    for (chunks) |chunk| try stream.push(arena, chunk, &events, null);
    try stream.finish(arena, &events, null);
}

/// `count` frames of `size` bytes, each with its line feed.
fn frame_lines(arena: Allocator, count: usize, size: usize) ![]u8 {
    const lines = try arena.alloc(u8, count * (size + 1));
    for (0..count) |index| {
        const line = lines[index * (size + 1) ..][0 .. size + 1];
        @memset(line[0..size], 'x');
        line[size] = '\n';
    }
    return lines;
}

test "custom wire stream: one push of 40 frames goes to calls of 32 and 8 frames" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var fake: FakeStream = .{};
    try fake_stream(&fake, arena.allocator(), &.{try frame_lines(arena.allocator(), 40, 2)});
    try testing.expectEqual(3, fake.calls);
    try testing.expectEqualSlices(u32, &.{ 32, 8, 0 }, fake.frames[0..3]);
}

test "custom wire stream: frames over 64 KiB together go to separate calls" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var fake: FakeStream = .{};
    // 100 KiB goes alone; 32 + 32 KiB is the limit and goes together; one more byte does not.
    const chunk = try std.mem.concat(scratch, u8, &.{
        try frame_lines(scratch, 1, 100 * 1024),
        try frame_lines(scratch, 2, 32 * 1024),
        try frame_lines(scratch, 1, 1),
    });
    try fake_stream(&fake, scratch, &.{chunk});
    try testing.expectEqual(4, fake.calls);
    try testing.expectEqualSlices(u32, &.{ 1, 2, 1, 0 }, fake.frames[0..4]);
}

test "custom wire stream: 16 MiB of transport bytes pass and one byte more fails" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var fake: FakeStream = .{};
    var stream: custom_wire.Stream =
        try .init(testing.allocator, fake.plugin(), "p", .ndjson, &.{});
    defer stream.deinit();
    var events: std.ArrayList(@import("../providers/types.zig").Event) = .empty;
    // Blank lines make no frames: the limit counts transport bytes.
    const mebibyte = try scratch.alloc(u8, 1 << 20);
    @memset(mebibyte, '\n');
    for (0..16) |_| try stream.push(scratch, mebibyte, &events, null);
    try testing.expectError(error.StreamTooLarge, stream.push(scratch, "\n", &events, null));
    try testing.expectEqual(0, fake.calls);
    try testing.expectEqualStrings(
        "custom provider transport exceeds total byte limit",
        custom_wire.describe(error.StreamTooLarge, .{}),
    );
}

const GOOD_OUTPUT =
    "{\"url\":\"https://h/v1\",\"headers\":[{\"name\":\"X-A\",\"value\":\"1\"}],\"body\":\"{}\"}";
const BUILT: custom_wire.Built = .{
    .url = "https://api/v1/messages",
    .headers = &.{.{ .name = "x-api-key", .value = "k" }},
    .body = "{\"a\":1}",
    .model = "m",
    .credential = "k",
};

/// The request of `output` for `input`, as "URL NAME: VALUE BODY" or "failed: WHY".
fn fake_request_text(
    arena: Allocator,
    output: []const u8,
    input: custom_wire.RequestInput,
) ![]const u8 {
    var fake: FakeRequest = .{ .output = output };
    return switch (try custom_wire.request(arena, fake.plugin(), "p", input)) {
        .request => |request| arena.print(
            "{s} {s}: {s} {s}",
            .{ request.url, request.headers[0].name, request.headers[0].value, request.body },
        ),
        .failed => |why| arena.print("failed: {s}", .{why}),
    };
}

test "custom wire request: input kind: wire openai, responses and anthropic give the built request" {
    try testing.expect(custom_wire.input_kind(.openai) == .built and
        custom_wire.input_kind(
            .responses,
        ) == .built and custom_wire.input_kind(.anthropic) == .built);
}

test "custom wire request: input kind: wire custom gives the normalized request" {
    try testing.expectEqual(.normalized, custom_wire.input_kind(.custom));
}

test "custom wire request: built input: url, headers, body, model and credential" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var fake: FakeRequest = .{ .output = GOOD_OUTPUT };
    _ = try custom_wire.request(arena.allocator(), fake.plugin(), "p", .{ .built = BUILT });
    try testing.expectEqualStrings("{\"url\":\"https://api/v1/messages\",\"headers\":[{\"name\":" ++
        "\"x-api-key\",\"value\":\"k\"}],\"body\":\"{\\\"a\\\":1}\",\"model\":\"m\"," ++
        "\"credential\":\"k\"}", fake.input);
}

test "custom wire request: normalized input: the provider SDK's Request, version 1" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var fake: FakeRequest = .{ .output = GOOD_OUTPUT };
    var input = REQUEST_INPUT;
    input.tools = &.{
        .{ .name = "lookup", .description = "Looks up", .schema = "{\"type\":\"object\"}" },
    };
    _ = try custom_wire.request(arena.allocator(), fake.plugin(), "p", .{ .normalized = input });
    try testing.expectEqualStrings("{\"version\":1,\"base\":\"http://h/infer\"," ++
        "\"model\":\"custom-chat\",\"credential\":\"\",\"system\":\"Be brief.\"," ++
        "\"messages\":[{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"Hi\"}]}]," ++
        "\"tools\":[{\"name\":\"lookup\",\"description\":\"Looks up\",\"schema\":{\"type\":\"o" ++
        "bject\"}}],\"max_tokens\":100,\"thinking\":\"off\"}", fake.input);
}

test "custom wire request: output: the built and the normalized input give the same request" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const built = try fake_request_text(arena.allocator(), GOOD_OUTPUT, .{ .built = BUILT });
    const normalized = try fake_request_text(
        arena.allocator(),
        GOOD_OUTPUT,
        .{ .normalized = REQUEST_INPUT },
    );
    try testing.expect(
        std.mem.eql(u8, built, normalized) and std.mem.eql(u8, built, "https://h/v1 X-A: 1 {}"),
    );
}

test "custom wire request: output: a url that is not http or https fails" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const output = "{\"url\":\"file:///etc\",\"headers\":[],\"body\":\"\"}";
    try testing.expectEqualStrings(
        "failed: the request url is not http or https",
        try fake_request_text(arena.allocator(), output, .{ .built = BUILT }),
    );
}

test "custom wire request: output: a header name with a colon fails" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const output =
        "{\"url\":\"https://h\",\"headers\":[{\"name\":\"X:A\",\"value\":\"1\"}],\"body\":\"\"}";
    try testing.expectEqualStrings(
        "failed: a header name is empty or holds CR, LF or a colon",
        try fake_request_text(arena.allocator(), output, .{ .built = BUILT }),
    );
}

test "custom wire request: output: a header name with CR or LF fails" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const output =
        "{\"url\":\"https://h\",\"headers\":[{\"name\":\"X\\r\\nA\",\"value\":\"1\"}]," ++
        "\"body\":\"\"}";
    try testing.expectEqualStrings(
        "failed: a header name is empty or holds CR, LF or a colon",
        try fake_request_text(arena.allocator(), output, .{ .built = BUILT }),
    );
}

test "custom wire request: output: a header value with CR or LF fails" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const output =
        "{\"url\":\"https://h\",\"headers\":[{\"name\":\"X\",\"value\":\"1\\nB: 2\"}]," ++
        "\"body\":\"\"}";
    try testing.expectEqualStrings(
        "failed: a header value holds CR or LF",
        try fake_request_text(arena.allocator(), output, .{ .built = BUILT }),
    );
}

test "custom wire request: size: an input over 1 MiB fails" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var built = BUILT;
    built.body = try arena.allocator().alloc(u8, Plugin.PAYLOAD_BYTES_MAX);
    @memset(@constCast(built.body), 'a');
    try testing.expectEqualStrings(
        "failed: the input is over 1 MiB",
        try fake_request_text(arena.allocator(), GOOD_OUTPUT, .{ .built = built }),
    );
}

test "custom wire request: size: an output over 1 MiB fails" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const big = try arena.allocator().alloc(u8, Plugin.PAYLOAD_BYTES_MAX + 1);
    @memset(big, ' ');
    try testing.expectEqualStrings(
        "failed: the request callback output is over 1 MiB",
        try fake_request_text(arena.allocator(), big, .{ .built = BUILT }),
    );
}

test "plugin hello_c: the C example built from the header registers its tool" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var plugin: NativePlugin = undefined;
    try plugin.load(testing.allocator, arena.allocator(), test_options.hello_c, "{}", null);
    defer plugin.deinit();
    const parsed = try descriptor.parse_batch(
        arena.allocator(),
        (try plugin.invoke(arena.allocator(), "register", "{}")).text,
    );
    try testing.expectEqualStrings("greet", parsed.descriptors[0].tool.id);
}

test "plugin hello_c: the C example's tool answers" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var plugin: NativePlugin = undefined;
    try plugin.load(testing.allocator, arena.allocator(), test_options.hello_c, "{}", null);
    defer plugin.deinit();
    try testing.expectEqualStrings(
        "{\"text\":\"hello, Ada\"}",
        (try plugin.invoke(arena.allocator(), "tool.greet", "{\"name\":\"Ada\"}")).text,
    );
}

test "plugin hello_c: registers after the custom wire native plugin is unloaded" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    // The first plugin's emit allocates through testing.allocator, which takes a stack trace
    // through the library's frames: std.debug now keeps the library's address range.
    var first: NativePlugin = undefined;
    const scratch = arena.allocator();
    try first.load(testing.allocator, scratch, test_options.custom_wire_native, "{}", null);
    _ = try first.invoke(scratch, "register", "{}");
    first.deinit();
    // A library mapped at the freed addresses would be unwound with the first one's tables.
    var second: NativePlugin = undefined;
    try second.load(testing.allocator, scratch, test_options.hello_c, "{}", null);
    defer second.deinit();
    const registered = try second.invoke(scratch, "register", "{}");
    const parsed = try descriptor.parse_batch(scratch, registered.text);
    try testing.expectEqualStrings("greet", parsed.descriptors[0].tool.id);
    try testing.expect(try still_mapped(test_options.custom_wire_native));
}

/// True when the system loader still has the library at `path` mapped. True where the server
/// does not open libraries with dlopen.
fn still_mapped(path: []const u8) !bool {
    if (@import("builtin").os.tag == .windows) return true;
    if (!@hasField(@FieldType(std.DynLib, "inner"), "handle")) return true;
    const path_c = try std.posix.toPosixPath(path);
    const handle = std.c.dlopen(&path_c, .{ .LAZY = true, .NOLOAD = true }) orelse return false;
    _ = std.c.dlclose(handle);
    return true;
}
