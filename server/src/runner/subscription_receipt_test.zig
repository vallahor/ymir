//! Opt-in receipts for staged native packages. Neither package is a build input.
const std = @import("std");
const testing = std.testing;
const service = @import("../plugin/service.zig");
const fake = @import("../providers/fake.zig");
const Receipt = @This();

listener: std.Io.net.Server,
origin: []const u8,
catalog: []const u8,
turn: []const u8,
received: std.Io.Event = .unset,

pub const TOKEN = "fixture-subscription-token";
pub const PROMPT = "Subscription receipt prompt";
const FIXTURE_BYTES_MAX = 128 * 1024;
const CLAUDE_USAGE =
    \\{"five_hour":{"utilization":25,"resets_at":"2027-01-15T05:00:00Z"},
    \\ "seven_day":{"utilization":58,"resets_at":"2027-01-21T00:00:00Z"}}
;
const CHATGPT_CATALOG =
    \\{"data":[{"id":"gpt-not-used"}],"models":[
    \\ {"slug":"gpt-5-fixture","id":"gpt-other","display_name":"Live reasoning model",
    \\  "context_window":272000},
    \\ {"slug":"gpt-hidden","visibility":"hide"},
    \\ {"slug":"gpt-5-fixture"},
    \\ {"id":"o3-fixture","context_window":-1},
    \\ {"slug":"gpt-audio"}]}
;
const CHATGPT_TURN = "data: {\"type\":\"response.output_text.delta\"," ++
    "\"delta\":\"Loopback ChatGPT reply.\"}\n\n" ++
    "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"," ++
    "\"usage\":{\"input_tokens\":8,\"output_tokens\":5}}}\n\n";

pub const Package = enum {
    claude,
    chatgpt,

    pub fn id(package: Package) []const u8 {
        return switch (package) {
            .claude => "claude-subscription",
            .chatgpt => "openai-chatgpt",
        };
    }

    pub fn origin(package: Package) []const u8 {
        return switch (package) {
            .claude => "https://api.anthropic.com",
            .chatgpt => "https://api.openai.com",
        };
    }

    pub fn stage(package: Package, arena: std.mem.Allocator) ![]const u8 {
        const variable = switch (package) {
            .claude => "YMIR_TEST_CLAUDE_PACKAGE",
            .chatgpt => "YMIR_TEST_CHATGPT_PACKAGE",
        };
        return testing.environ.getAlloc(arena, variable) catch |err| switch (err) {
            error.EnvironmentVariableMissing => error.SkipZigTest,
            else => |other| other,
        };
    }

    pub fn key(package: Package) []const u8 {
        return switch (package) {
            .claude => "YMIR_CLAUDE_ACCESS_TOKEN",
            .chatgpt => "CHATGPT_ACCESS_TOKEN",
        };
    }

    pub fn model(package: Package) []const u8 {
        return switch (package) {
            .claude => "claude-fable-5-1",
            .chatgpt => "gpt-5-fixture",
        };
    }

    pub fn answer(package: Package) []const u8 {
        return switch (package) {
            .claude => "Loopback Claude reply.",
            .chatgpt => "Loopback ChatGPT reply.",
        };
    }

    pub fn expect_usage(package: Package, arena: std.mem.Allocator, reply: []const u8) !void {
        const usage = try std.json.parseFromSliceLeaky(struct {
            result: struct { value: struct {
                state: enum { fresh, unavailable },
                provider: ?[]const u8 = null,
                windows: ?[]const @import("../providers/UsageSnapshot.zig").WireRow = null,
            } },
        }, arena, reply, .{ .ignore_unknown_fields = true });
        const value = usage.result.value;
        switch (package) {
            .claude => {
                try testing.expectEqual(.fresh, value.state);
                try testing.expectEqualStrings(package.id(), value.provider orelse "");
                const rows = value.windows orelse return error.MissingWindows;
                try testing.expectEqual(2, rows.len);
                try expect_window(rows[0], "5h", 0.25, 18_000_000, 1_799_989_200_000);
                try expect_window(rows[1], "wk", 0.58, 604_800_000, 1_800_489_600_000);
            },
            .chatgpt => {
                try testing.expectEqual(.unavailable, value.state);
                try testing.expectEqual(null, value.provider);
                try testing.expectEqual(null, value.windows);
            },
        }
    }

    pub fn expect_rows(package: Package, reply: []const u8) !void {
        const prefix = switch (package) {
            .claude => "\"provider\":\"claude-subscription\",",
            .chatgpt => "\"provider\":\"openai-chatgpt\",",
        };
        const Row = struct { []const u8, []const u8, i32 };
        const rows: []const Row = switch (package) {
            .claude => &.{
                .{ "claude-fable-5-1", "Claude Fable 5.1", 1000000 },
                .{ "claude-opus-4-7", "Claude Opus 4.7", 1000000 },
                .{ "claude-haiku-4-5-20251001", "Claude Haiku 4.5", 200000 },
                .{ "claude-fixture", "claude-fixture", 123456 },
            },
            .chatgpt => &.{
                .{ "gpt-5-fixture", "Live reasoning model", 272000 },
                .{ "o3-fixture", "o3-fixture", -1 },
            },
        };
        try testing.expectEqual(rows.len, std.mem.count(u8, reply, prefix));
        var buffer: [256]u8 = undefined;
        for (rows) |row| {
            const text = try std.mem.print(
                &buffer,
                "{s}\"id\":\"{s}\",\"name\":\"{s}\",\"context_window\":{d}",
                .{ prefix, row[0], row[1], row[2] },
            );
            try expect_contains(reply, text);
        }
    }
};

fn expect_window(
    row: @import("../providers/UsageSnapshot.zig").WireRow,
    label: []const u8,
    used: f64,
    period_ms: i64,
    resets_at_ms: i64,
) !void {
    try testing.expectEqual(.quota, row.kind);
    try testing.expectEqualStrings(label, row.label);
    try testing.expectEqual(@as(?f64, used), row.used_fraction);
    try testing.expectEqual(@as(?i64, period_ms), row.period_ms);
    try testing.expectEqual(@as(?i64, resets_at_ms), row.resets_at_ms);
}

pub fn init(arena: std.mem.Allocator, package: Package) !Receipt {
    const fixtures = switch (package) {
        .claude => fixtures: {
            const path = try testing.environ.getAlloc(arena, "YMIR_TEST_CLAUDE_FIXTURES");
            var dir = try std.Io.Dir.cwd().openDir(testing.io, path, .{});
            defer dir.close(testing.io);
            const limit: std.Io.Limit = .limited(FIXTURE_BYTES_MAX);
            break :fixtures .{
                try dir.readFileAlloc(testing.io, "catalog.json", arena, limit),
                try dir.readFileAlloc(testing.io, "turn.sse", arena, limit),
            };
        },
        .chatgpt => .{ CHATGPT_CATALOG, CHATGPT_TURN },
    };
    const address = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var listener = try address.listen(testing.io, .{});
    errdefer listener.deinit(testing.io);
    return .{
        .listener = listener,
        .origin = try arena.print("http://127.0.0.1:{d}", .{listener.socket.address.getPort()}),
        .catalog = fixtures[0],
        .turn = fixtures[1],
    };
}

pub fn deinit(receipt: *Receipt) void {
    receipt.listener.deinit(testing.io);
    receipt.* = undefined;
}

/// Only the destination is remapped. The real HTTP transport sends the negotiated request.
pub const Metadata = struct {
    origin: []const u8,
    expected_origin: []const u8,
    http: *service.HttpTransport,
    calls: u32 = 0,

    pub fn transport(metadata: *Metadata) service.Transport {
        return .{ .context = metadata, .send_fn = send, .exchange_fn = exchange };
    }

    fn exchange(
        _: *anyopaque,
        _: std.mem.Allocator,
        _: service.WebSocket,
    ) service.Transport.WebSocketError![]const []const u8 {
        return error.Transport;
    }

    fn send(
        context: *anyopaque,
        arena: std.mem.Allocator,
        request: service.Send,
    ) service.Transport.Error!service.Response {
        const metadata: *Metadata = @ptrCast(@alignCast(context));
        metadata.calls += 1;
        if (!std.mem.eql(u8, request.origin, metadata.expected_origin)) return error.Transport;
        const path = std.mem.cutPrefix(u8, request.url, request.origin) orelse
            return error.Transport;
        var routed = request;
        routed.origin = metadata.origin;
        routed.url = try std.mem.concat(arena, u8, &.{ metadata.origin, path });
        return metadata.http.transport().send(arena, routed);
    }
};

pub fn wait(receipt: *Receipt) std.Io.Event.WaitTimeoutError!void {
    const receipt_timeout_ms_max = 5_000;
    try receipt.received.waitTimeout(testing.io, .{ .duration = .{
        .raw = .fromMilliseconds(receipt_timeout_ms_max),
        .clock = .awake,
    } });
}

pub fn serve(receipt: *Receipt, package: Package) !void {
    defer receipt.received.set(testing.io);
    try receipt.receive(package, .catalog);
    try receipt.receive(package, .turn);
    if (package == .claude) try receipt.receive(package, .usage);
}

const Route = enum { catalog, turn, usage };

fn receive(receipt: *Receipt, package: Package, route: Route) !void {
    const io = testing.io;
    const stream = try receipt.listener.accept(io);
    defer stream.close(io);
    var input_buffer: [8192]u8 = undefined;
    var output_buffer: [8192]u8 = undefined;
    var input = stream.reader(io, &input_buffer);
    var output = stream.writer(io, &output_buffer);
    var http: std.http.Server = .init(&input.interface, &output.interface);
    var request = try http.receiveHead();
    const method: std.http.Method = switch (route) {
        .catalog, .usage => .GET,
        .turn => .POST,
    };
    try testing.expectEqual(method, request.head.method);
    try testing.expectEqualStrings(switch (package) {
        .claude => switch (route) {
            .catalog => "/v1/models?limit=1000",
            .turn => "/v1/messages",
            .usage => "/api/oauth/usage",
        },
        .chatgpt => switch (route) {
            .catalog => "/v1/models",
            .turn => "/v1/responses",
            .usage => return error.UnexpectedQuotaRoute,
        },
    }, request.head.target);
    try expect_header(&request, "authorization", "Bearer " ++ TOKEN);
    try expect_header(&request, "x-api-key", null);
    try expect_header(&request, "content-type", if (route == .turn) "application/json" else null);
    switch (package) {
        .claude => {
            const version: ?[]const u8 = if (route == .usage) null else "2023-06-01";
            try expect_header(&request, "anthropic-version", version);
            try expect_header(&request, "anthropic-beta", if (route == .usage)
                "oauth-2025-04-20"
            else
                "claude-code-20250219,oauth-2025-04-20");
            try expect_header(&request, "x-app", if (route == .usage) null else "cli");
        },
        .chatgpt => {
            try expect_header(&request, "chatgpt-account-id", null);
            try expect_header(&request, "openai-beta", null);
            try expect_header(&request, "session_id", if (route == .turn) "s_1" else null);
        },
    }
    switch (route) {
        .catalog, .usage => try testing.expectEqual(0, request.head.content_length orelse 0),
        .turn => try expect_body(&request, package),
    }
    try request.respond(switch (route) {
        .catalog => receipt.catalog,
        .turn => receipt.turn,
        .usage => CLAUDE_USAGE,
    }, .{
        .keep_alive = false,
        .extra_headers = &.{.{ .name = "content-type", .value = switch (route) {
            .catalog, .usage => "application/json",
            .turn => "text/event-stream",
        } }},
    });
}

fn expect_header(
    request: *const std.http.Server.Request,
    name: []const u8,
    value: ?[]const u8,
) !void {
    var matches: u32 = 0;
    var headers = request.iterateHeaders();
    while (headers.next()) |header| {
        if (!std.ascii.eqlIgnoreCase(name, header.name)) continue;
        matches += 1;
        try testing.expectEqualStrings(value orelse return error.UnexpectedHeader, header.value);
    }
    try testing.expectEqual(@as(u32, @intFromBool(value != null)), matches);
}

fn expect_body(request: *std.http.Server.Request, package: Package) !void {
    var buffer: [4096]u8 = undefined;
    const reader = fake.body_reader(request, &buffer) orelse return error.MissingBody;
    const body = try reader.allocRemaining(testing.allocator, .limited(FIXTURE_BYTES_MAX));
    defer testing.allocator.free(body);
    var needle: [128]u8 = undefined;
    try expect_contains(body, try std.mem.print(&needle, "\"model\":\"{s}\"", .{package.model()}));
    try expect_contains(body, "\"stream\":true");
    try expect_contains(body, PROMPT);
    switch (package) {
        .claude => try expect_contains(body, "You are Claude Code, Anthropic's official CLI"),
        .chatgpt => {
            try expect_contains(body, "\"input\":");
            try expect_contains(body, "\"prompt_cache_key\":\"s_1\"");
        },
    }
}

fn expect_contains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.find(u8, haystack, needle) != null) return;
    std.debug.print("missing in subscription receipt: {s}\n{s}\n", .{ needle, haystack });
    return error.MissingReceiptField;
}
