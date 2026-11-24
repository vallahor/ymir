//! The ChatGPT subscription's model list: `GET {base}/models` with the login token, as the
//! reference reads it. The answer's `models` (or `data`) entries give the ids; only the GPT
//! chat models stay, at most MODELS_MAX of them.

const std = @import("std");
const assert = std.debug.assert;
const exchange = @import("../providers/exchange.zig");
const transport = @import("../providers/transport.zig");
const Model = @import("agent.zig").Model;

const Allocator = std.mem.Allocator;

pub const PROVIDER = "openai-chatgpt";
/// The most models in the list.
pub const MODELS_MAX: u32 = 256;
/// The deadline of the whole request.
pub const TIMEOUT_MS: u32 = 15_000;
/// The most bytes of the answer.
pub const ANSWER_BYTES_MAX: u32 = 4 << 20;

/// The ids that the list keeps start with one of these.
const PREFIXES = [_][]const u8{ "gpt-", "chatgpt-", "codex-", "o1", "o3", "o4" };
/// An id that holds one of these is not a chat model.
const EXCLUDED = [_][]const u8{
    "audio", "realtime", "transcribe", "tts", "image", "search", "deep-research",
};

/// The list of the endpoint at `base` with `token`, in `arena`; empty when the request or its
/// answer fails.
pub fn load(
    gpa: Allocator,
    io: std.Io,
    arena: Allocator,
    base: []const u8,
    token: []const u8,
) Allocator.Error![]const Model {
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    var detached: std.Io.Group = .init;
    defer detached.cancel(io);
    var lookups: transport.Lookups = .{};
    const link: transport.Link = .{ .client = &client, .detached = &detached, .lookups = &lookups };
    return fetch(link, arena, base, token);
}

pub fn fetch(
    link: transport.Link,
    arena: Allocator,
    base: []const u8,
    token: []const u8,
) Allocator.Error![]const Model {
    assert(token.len > 0);
    const url = try arena.print("{s}/models", .{std.mem.trimEnd(u8, base, "/")});
    const authorization = try arena.print("Bearer {s}", .{token});
    const answer = try exchange.send(link, arena, .{
        .method = .GET,
        .url = url,
        .headers = &.{.{ .name = "Authorization", .value = authorization }},
        .bytes_max = ANSWER_BYTES_MAX,
        .timeout_ms = TIMEOUT_MS,
    });
    switch (answer) {
        .failure => return &.{},
        // An HTTP error gives no list.
        .reply => |reply| return if (reply.status >= 400) &.{} else parse(arena, reply.body),
    }
}

/// The models of an answer: the `models` entries (`slug` or `id`, `display_name`,
/// `context_window`, none with `visibility` "hide"), else the `data` entries (`id` or `name`
/// without "models/", `display_name` or `name`, `context_length`). Then each id once, the
/// GPT chat models only.
pub fn parse(arena: Allocator, body: []const u8) Allocator.Error![]const Model {
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{}) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return &.{},
        };
    var found: std.ArrayList(Model) = .empty;
    if (array_of(root, "models")) |entries| {
        for (entries) |entry| {
            var id = text_of(entry, "slug");
            if (id.len == 0) id = text_of(entry, "id");
            if (id.len == 0) continue;
            if (std.mem.eql(u8, text_of(entry, "visibility"), "hide")) continue;
            const name = text_of(entry, "display_name");
            try found.append(arena, .{
                .provider = PROVIDER,
                .id = id,
                .name = if (name.len > 0) name else id,
                .context_window = number_of(entry, "context_window"),
            });
            if (found.items.len == MODELS_MAX) break;
        }
    } else if (array_of(root, "data")) |entries| {
        for (entries) |entry| {
            var id = text_of(entry, "id");
            if (id.len == 0) id = trim_prefix(text_of(entry, "name"), "models/");
            if (id.len == 0) continue;
            var name = text_of(entry, "display_name");
            if (name.len == 0) name = text_of(entry, "name");
            try found.append(arena, .{
                .provider = PROVIDER,
                .id = id,
                .name = if (name.len > 0) name else id,
                .context_window = number_of(entry, "context_length"),
            });
        }
    }
    var kept: std.ArrayList(Model) = .empty;
    for (found.items) |model| {
        if (!chat_model(model.id)) continue;
        if (seen(kept.items, model.id)) continue;
        try kept.append(arena, model);
        if (kept.items.len == MODELS_MAX) break;
    }
    return kept.items;
}

fn chat_model(id: []const u8) bool {
    var prefixed = false;
    for (PREFIXES) |prefix| {
        if (std.mem.startsWith(u8, id, prefix)) prefixed = true;
    }
    if (!prefixed) return false;
    for (EXCLUDED) |word| {
        if (std.mem.find(u8, id, word) != null) return false;
    }
    return true;
}

fn seen(list: []const Model, id: []const u8) bool {
    assert(list.len <= MODELS_MAX);
    for (list) |model| {
        if (std.mem.eql(u8, model.id, id)) return true;
    }
    return false;
}

fn array_of(value: std.json.Value, key: []const u8) ?[]const std.json.Value {
    if (value != .object) return null;
    const member = value.object.get(key) orelse return null;
    if (member != .array) return null;
    return member.array.items;
}

fn text_of(value: std.json.Value, key: []const u8) []const u8 {
    if (value != .object) return "";
    const member = value.object.get(key) orelse return "";
    return switch (member) {
        .string => |text| text,
        else => "",
    };
}

fn number_of(value: std.json.Value, key: []const u8) i64 {
    if (value != .object) return 0;
    const member = value.object.get(key) orelse return 0;
    return switch (member) {
        .integer => |number| number,
        else => 0,
    };
}

fn trim_prefix(text: []const u8, prefix: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, text, prefix)) text[prefix.len..] else text;
}

/// The list read once, as the reference reads each connected provider's catalog once (at the
/// start, and a provider not read yet when it is needed): the first call with a token sends
/// the request; later calls, also after a key change, give the same list. A call with no
/// token sends nothing and reads nothing, so a later sign-in reads the list.
pub const Listing = struct {
    arena: std.heap.ArenaAllocator,
    models: []const Model = &.{},
    read: bool = false,

    pub fn init(gpa: Allocator) Listing {
        return .{ .arena = .init(gpa) };
    }

    pub fn deinit(listing: *Listing) void {
        listing.arena.deinit();
        listing.* = undefined;
    }

    pub fn get(
        listing: *Listing,
        gpa: Allocator,
        io: std.Io,
        base: []const u8,
        token: []const u8,
    ) Allocator.Error![]const Model {
        if (listing.read) return listing.models;
        if (token.len == 0) return &.{};
        const list = try load(gpa, io, listing.arena.allocator(), base, token);
        listing.models = list;
        listing.read = true;
        return list;
    }
};

const testing = std.testing;
const fake = @import("../providers/fake.zig");

test "chatgpt models: the models form takes slug, then id; hidden models and others go" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const body =
        \\{"models":[
        \\{"slug":"gpt-6.2-sol","display_name":"GPT-6.2 Sol","context_window":400000},
        \\{"id":"gpt-6-mini"},
        \\{"slug":"gpt-hidden","visibility":"hide"},
        \\{"slug":"gpt-6.2-sol","display_name":"again"},
        \\{"slug":"gpt-realtime-1"},
        \\{"slug":"o3-pro","display_name":""},
        \\{"slug":"claude-x"},
        \\{"display_name":"no id"}
        \\],"data":[{"id":"gpt-from-data"}]}
    ;
    const list = try parse(arena, body);
    try testing.expectEqual(3, list.len);
    try testing.expectEqualStrings(PROVIDER, list[0].provider);
    try testing.expectEqualStrings("gpt-6.2-sol", list[0].id);
    try testing.expectEqualStrings("GPT-6.2 Sol", list[0].name);
    try testing.expectEqual(400_000, list[0].context_window);
    // No slug: the id; no name: the id; no window: 0.
    try testing.expectEqualStrings("gpt-6-mini", list[1].id);
    try testing.expectEqualStrings("gpt-6-mini", list[1].name);
    try testing.expectEqual(0, list[1].context_window);
    try testing.expectEqualStrings("o3-pro", list[2].id);
}

test "chatgpt models: the data form takes id or name, and context_length" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const body =
        \\{"data":[{"id":"gpt-5.5","context_length":272000},
        \\{"name":"models/gpt-5.5-pro"},{"id":"chatgpt-4o-latest","display_name":"Latest"},
        \\{"id":"codex-mini"},{"id":"o4-mini"},{"id":"o1"},{"id":"dall-e-3"},
        \\{"id":"gpt-image-1"},{"id":"gpt-4o-audio"},{"id":"gpt-4o-transcribe"},
        \\{"id":"gpt-4o-mini-tts"},{"id":"gpt-4o-search-preview"},{"id":"o3-deep-research"}]}
    ;
    const list = try parse(arena, body);
    const ids = [_][]const u8{
        "gpt-5.5", "gpt-5.5-pro", "chatgpt-4o-latest", "codex-mini", "o4-mini", "o1",
    };
    try testing.expectEqual(ids.len, list.len);
    for (ids, list) |id, model| try testing.expectEqualStrings(id, model.id);
    try testing.expectEqual(272_000, list[0].context_window);
    try testing.expectEqualStrings("models/gpt-5.5-pro", list[1].name);
    try testing.expectEqualStrings("Latest", list[2].name);
    // Not JSON, or no list: no models.
    try testing.expectEqual(0, (try parse(arena, "not json")).len);
    try testing.expectEqual(0, (try parse(arena, "{\"data\":{}}")).len);
    try testing.expectEqual(0, (try parse(arena, "[]")).len);
}

test "chatgpt models: at most MODELS_MAX models" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var body: std.Io.Writer.Allocating = .init(arena);
    try body.writer.writeAll("{\"data\":[");
    for (0..MODELS_MAX + 10) |index| {
        if (index > 0) try body.writer.writeByte(',');
        try body.writer.print("{{\"id\":\"gpt-{d}\"}}", .{index});
    }
    try body.writer.writeAll("]}");
    try testing.expectEqual(MODELS_MAX, (try parse(arena, body.written())).len);
}

test "chatgpt models: the list comes from GET {base}/models; an HTTP error gives none" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const body = "{\"models\":[{\"slug\":\"gpt-6.2-sol\",\"display_name\":\"GPT-6.2 Sol\"}]}";
    const replies = [_]fake.Reply{
        .{ .status = .{ .code = 200, .body = body } },
        .{ .status = .{ .code = 401, .body = body } },
    };
    var server = try fake.Server.init(io, 0, &replies);
    defer server.deinit(io, gpa);
    var serving = try io.concurrent(fake.Server.serve, .{ &server, io, gpa });
    defer _ = serving.cancel(io) catch {};
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    var detached: std.Io.Group = .init;
    defer detached.cancel(io);
    var lookups: transport.Lookups = .{};
    const link: transport.Link = .{ .client = &client, .detached = &detached, .lookups = &lookups };
    const base = try arena.print("http://127.0.0.1:{d}/v1/", .{server.port});
    const list = try fetch(link, arena, base, "fake-token");
    try testing.expectEqual(1, list.len);
    try testing.expectEqualStrings("gpt-6.2-sol", list[0].id);
    try testing.expectEqualStrings("GPT-6.2 Sol", list[0].name);
    try testing.expectEqual(0, (try fetch(link, arena, base, "fake-token")).len);
    try testing.expectEqual(2, server.served);
}

test "chatgpt models: the list is read once, at the first call with a token" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const body = "{\"models\":[{\"slug\":\"gpt-6.2-sol\",\"display_name\":\"GPT-6.2 Sol\"}]}";
    const replies = [_]fake.Reply{.{ .status = .{ .code = 200, .body = body } }};
    var server = try fake.Server.init(io, 0, &replies);
    defer server.deinit(io, gpa);
    var serving = try io.concurrent(fake.Server.serve, .{ &server, io, gpa });
    defer _ = serving.cancel(io) catch {};
    const base = try arena.print("http://127.0.0.1:{d}/v1", .{server.port});
    var listing: Listing = .init(gpa);
    defer listing.deinit();
    // No token: no request, and the list is not read yet.
    try testing.expectEqual(0, (try listing.get(gpa, io, base, "")).len);
    try testing.expectEqual(0, server.served);
    try testing.expect(!listing.read);
    const first = try listing.get(gpa, io, base, "token-1");
    try testing.expectEqual(1, first.len);
    try testing.expectEqual(1, server.served);
    // A key change (another token) sends no request: the list stays.
    const again = try listing.get(gpa, io, base, "token-2");
    try testing.expectEqual(1, again.len);
    try testing.expectEqualStrings("gpt-6.2-sol", again[0].id);
    try testing.expectEqual(1, server.served);
}
