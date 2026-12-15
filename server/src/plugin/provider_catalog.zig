//! An optional catalog read. The plugin supplies a path and maps the bounded HTTP response.
const std = @import("std");
const descriptor = @import("descriptor.zig");
const hook = @import("provider_hook.zig");
const service = @import("service.zig");
const adapter = @import("../providers/adapter.zig");
const anthropic = @import("../providers/anthropic.zig");
const model_catalog = @import("../catalog/model_catalog.zig");
const Allocator = std.mem.Allocator;
/// A plugin's model list body has the bound of every service response, as the server's own
/// list (src/plugin_service/service.odin:17-18 of the reference: 1 MiB).
const BODY_BYTES_MAX = service.BODY_BYTES_MAX;
const PATH_BYTES_MAX = 2048;
const ID_BYTES_MAX = 256;
const NAME_BYTES_MAX = 256;
const Version = enum(u8) { first = 1 };
const Error = hook.Error || error{CatalogUnavailable};

pub fn read(
    arena: Allocator,
    link: hook.Link,
    transport: service.Transport,
    provider: descriptor.Provider,
    credential: []const u8,
) Error![]const descriptor.Model {
    return read_with_timeout(
        arena,
        link,
        transport,
        provider,
        credential,
        service.CATALOG_TIMEOUT_MS,
    );
}

pub fn read_with_timeout(
    arena: Allocator,
    link: hook.Link,
    transport: service.Transport,
    provider: descriptor.Provider,
    credential: []const u8,
    timeout_ms: u32,
) Error![]const descriptor.Model {
    const origin = provider.models_origin orelse return error.HookWrongHook;
    if (credential.len > 0) service.check_credential(credential) catch
        return error.HookMismatch;
    const input = try link.call(arena, .models_request, "{\"version\":1}");
    const Request = struct { method: enum { GET }, path: []const u8 };
    if (input.len > 2 * PATH_BYTES_MAX + 128) return error.HookTooLarge;
    const request = std.json.parseFromSliceLeaky(Request, arena, input, .{}) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.HookMismatch,
        };
    if (request.path.len > PATH_BYTES_MAX) return error.HookTooLarge;
    service.check_path(request.path) catch return error.HookMismatch;
    var headers: [4]service.Header = undefined;
    const subscription = provider.credential_strategy == .@"claude-subscription";
    const api_key = provider.wire == .anthropic and !subscription;
    var list: std.ArrayList(service.Header) = .initBuffer(&headers);
    if (provider.wire == .anthropic) {
        list.appendAssumeCapacity(.{ .name = "anthropic-version", .value = anthropic.VERSION });
        if (subscription) {
            list.appendAssumeCapacity(.{
                .name = "anthropic-beta",
                .value = adapter.CLAUDE_CODE_BETA,
            });
            list.appendAssumeCapacity(.{ .name = "x-app", .value = "cli" });
            list.appendAssumeCapacity(.{
                .name = "user-agent",
                .value = adapter.CLAUDE_CODE_USER_AGENT,
            });
        } else if (credential.len > 0) {
            list.appendAssumeCapacity(.{ .name = "x-api-key", .value = credential });
        }
    } else if (provider.credential_strategy == .@"codex-oauth" or
        std.mem.eql(u8, provider.id, descriptor.CODEX_ID))
    {
        list.appendAssumeCapacity(.{ .name = "OpenAI-Beta", .value = "responses=experimental" });
        list.appendAssumeCapacity(.{ .name = "originator", .value = "ymir" });
        const account = try adapter.account_of(arena, credential);
        if (account.len > 0) {
            list.appendAssumeCapacity(.{ .name = "ChatGPT-Account-Id", .value = account });
        }
    }
    const bearer = !api_key and credential.len > 0;
    const authorization = if (bearer) try arena.print("Bearer {s}", .{credential}) else "";
    const received = transport.send(arena, .{
        .method = .GET,
        .origin = origin,
        .url = try std.mem.concat(arena, u8, &.{ origin, request.path }),
        .headers = list.items,
        .body = null,
        .authorization = authorization,
        .timeout_ms = if (timeout_ms > 0) timeout_ms else service.CATALOG_TIMEOUT_MS,
        .usage_body_bytes_max = BODY_BYTES_MAX,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Setup, error.Transport, error.Timeout => return error.CatalogUnavailable,
        error.Limit => return error.HookTooLarge,
    };
    if (received.body.len > BODY_BYTES_MAX) return error.HookTooLarge;
    if (received.status != 200 or !std.unicode.utf8ValidateSlice(received.body))
        return error.CatalogUnavailable;
    const reply = try std.json.Stringify.valueAlloc(arena, .{
        .version = @backingInt(Version.first),
        .status = received.status,
        .body = received.body,
    }, .{});
    return parse(arena, try link.call(arena, .models_response, reply));
}

fn parse(arena: Allocator, input: []const u8) Error![]const descriptor.Model {
    const Result = struct { version: u8, models: []descriptor.Model };
    const result = std.json.parseFromSliceLeaky(Result, arena, input, .{}) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.HookMismatch,
        };
    if (result.version != @backingInt(Version.first) or result.models.len > descriptor.MODELS_MAX)
        return error.HookMismatch;
    for (result.models, 0..) |*row, index| {
        if (!valid_text(row.id, ID_BYTES_MAX) or !valid_text(row.name, NAME_BYTES_MAX))
            return error.HookMismatch;
        if (std.mem.findAny(u8, row.id, " \t") != null) return error.HookMismatch;
        for (result.models[0..index]) |prior| {
            if (std.mem.eql(u8, prior.id, row.id)) return error.HookMismatch;
        }
    }
    return result.models;
}

fn valid_text(value: []const u8, bytes_max: usize) bool {
    if (value.len == 0 or value.len > bytes_max) return false;
    if (!std.unicode.utf8ValidateSlice(value)) return false;
    for (value) |byte| {
        if (byte < 0x20 or byte == 0x7f) return false;
    }
    return true;
}

pub const Cache = struct {
    const TTL_MS = 60_000;
    const RETRY_MS = 10_000;
    const Hash = std.crypto.hash.sha2.Sha256;
    pub const Slot = struct {
        owner: hook.Owner,
        keys_generation: u32,
        credential: [Hash.digest_length]u8,
        due_ms: i64 = 0,
        rows: ?[]const descriptor.Model = null,
        memory: ?std.heap.ArenaAllocator = null,

        pub fn deinit(slot: *Slot) void {
            if (slot.memory) |*memory| memory.deinit();
        }

        pub fn prepare(
            slot: *?Slot,
            owner: hook.Owner,
            keys_generation: u32,
            secret: []const u8,
        ) *Slot {
            var hash: [Hash.digest_length]u8 = undefined;
            Hash.hash(secret, &hash, .{});
            if (slot.*) |*old| {
                if (std.meta.eql(old.owner, owner) and old.keys_generation == keys_generation and
                    std.mem.eql(u8, &old.credential, &hash)) return old;
                old.deinit();
            }
            slot.* = .{ .owner = owner, .keys_generation = keys_generation, .credential = hash };
            return &slot.*.?;
        }

        pub fn refresh(
            slot: *Slot,
            gpa: Allocator,
            now: i64,
            link: hook.Link,
            transport: service.Transport,
            provider: descriptor.Provider,
            secret: []const u8,
        ) Allocator.Error!void {
            return slot.refresh_with_timeout(
                gpa,
                now,
                link,
                transport,
                provider,
                secret,
                service.CATALOG_TIMEOUT_MS,
            );
        }

        pub fn refresh_with_timeout(
            slot: *Slot,
            gpa: Allocator,
            now: i64,
            link: hook.Link,
            transport: service.Transport,
            provider: descriptor.Provider,
            secret: []const u8,
            timeout_ms: u32,
        ) Allocator.Error!void {
            var memory: std.heap.ArenaAllocator = .init(gpa);
            defer memory.deinit();
            const fresh = read_with_timeout(
                memory.allocator(),
                link,
                transport,
                provider,
                secret,
                timeout_ms,
            ) catch |err|
                switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => {
                        slot.due_ms = now +| RETRY_MS;
                        return;
                    },
                };
            var kept: std.heap.ArenaAllocator = .init(gpa);
            errdefer kept.deinit();
            const arena = kept.allocator();
            const rows = try arena.alloc(descriptor.Model, fresh.len);
            for (rows, fresh) |*out, row| out.* = .{
                .id = try arena.dupe(u8, row.id),
                .name = try arena.dupe(u8, row.name),
                .window = row.window,
            };
            slot.deinit();
            slot.memory = kept;
            slot.rows = rows;
            slot.due_ms = now +| TTL_MS;
        }
    };
};

/// Persists a plugin provider's model rows into `<dir>/<route>.json` under its route lock.
/// When `rows` is null, preserves any prior cached entries and records `failure`.
pub fn save_disk_cache(
    arena: Allocator,
    io: std.Io,
    dir: []const u8,
    route: []const u8,
    credential: []const u8,
    rows: ?[]const descriptor.Model,
    failure: ?model_catalog.Failure,
    now_ms: i64,
    lock_now_ms: i64,
) Allocator.Error!void {
    if (dir.len == 0 or !model_catalog.route_valid(route)) return;
    model_catalog.make_dir(io, dir) catch return;
    if (!model_catalog.lock(io, dir, route, lock_now_ms)) return;
    defer model_catalog.unlock(io, dir, route);
    const key_tag = model_catalog.key_tag_of(credential);
    const prior = try model_catalog.read(arena, io, dir, route);
    const prior_list: ?*const model_catalog.List = if (prior) |*found| &found.list else null;
    var list: model_catalog.List = if (rows) |fresh| blk: {
        const entries = try arena.alloc(model_catalog.Entry, fresh.len);
        for (fresh, entries) |row, *entry| entry.* = .{
            .id = row.id,
            .name = row.name,
            .window = row.window,
        };
        break :blk .{
            .route = route,
            .source = .plugin_hook,
            .origin = .live,
            .fetched_ms = now_ms,
            .version = "",
            .key_tag = key_tag,
            .entries = entries,
        };
    } else blk: {
        var kept: model_catalog.List = if (prior_list) |found| found.* else .{
            .route = route,
            .source = .plugin_hook,
            .origin = .cached,
            .fetched_ms = 0,
            .key_tag = key_tag,
            .entries = &.{},
        };
        kept.failure = failure orelse .http_status;
        kept.failed_ms = now_ms;
        break :blk kept;
    };
    model_catalog.write(io, arena, dir, &list) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NameTooLong, error.WriteFailed => {
            std.log.warn("model catalog: {s} list not written: {t}", .{ route, err });
        },
    };
}

/// A model list reply: 8 models and a pad of `x` up to exactly `bytes`.
fn codex_list(arena: Allocator, bytes: usize) Allocator.Error![]const u8 {
    var models: std.Io.Writer.Allocating = .init(arena);
    models.writer.writeAll("],\"models\":[") catch return error.OutOfMemory;
    for (0..8) |index| {
        if (index > 0) models.writer.writeByte(',') catch return error.OutOfMemory;
        models.writer.print("{{\"slug\":\"gpt-6-{d}\",\"display_name\":\"GPT 6 {d}\"}}", .{
            index,
            index,
        }) catch return error.OutOfMemory;
    }
    models.writer.writeAll("]}") catch return error.OutOfMemory;
    const head = "{\"pad\":[\"";
    const pad_end = "\"";
    const fixed = head.len + pad_end.len + models.written().len;
    std.debug.assert(bytes > fixed);
    const pad = try arena.alloc(u8, bytes - fixed);
    @memset(pad, 'x');
    const body = try std.mem.concat(arena, u8, &.{ head, pad, pad_end, models.written() });
    std.debug.assert(body.len == bytes);
    return body;
}

const FakeTransport = struct {
    body: []const u8,
    timeout_ms: u32 = 0,
    usage_body_bytes_max: ?u32 = null,

    fn send(
        context: *anyopaque,
        arena: Allocator,
        request: service.Send,
    ) service.Transport.Error!service.Response {
        _ = arena;
        const fake: *FakeTransport = @ptrCast(@alignCast(context));
        fake.timeout_ms = request.timeout_ms;
        fake.usage_body_bytes_max = request.usage_body_bytes_max;
        return .{ .status = 200, .body = fake.body };
    }

    fn exchange(
        context: *anyopaque,
        arena: Allocator,
        socket: service.WebSocket,
    ) service.Transport.WebSocketError![]const []const u8 {
        _ = context;
        _ = arena;
        _ = socket;
        return error.Setup;
    }
};

/// The plugin side of a Codex list: its path, then its `models` with `slug` as rows.
fn fake_invoke(
    context: *anyopaque,
    arena: Allocator,
    owner: hook.Owner,
    phase: hook.Phase,
    input: []const u8,
) hook.Error![]const u8 {
    _ = context;
    _ = owner;
    switch (phase) {
        .models_request => return "{\"method\":\"GET\",\"path\":\"/backend-api/codex/models\"}",
        .models_response => {},
        .request, .response => return error.HookWrongHook,
    }
    const Reply = struct { version: u8, status: u16, body: []const u8 };
    const reply = std.json.parseFromSliceLeaky(Reply, arena, input, .{}) catch
        return error.HookMismatch;
    const Row = struct { slug: []const u8, display_name: []const u8 };
    const List = struct { models: []const Row };
    const list = std.json.parseFromSliceLeaky(List, arena, reply.body, .{
        .ignore_unknown_fields = true,
    }) catch return error.HookMismatch;
    const rows = try arena.alloc(descriptor.Model, list.models.len);
    for (rows, list.models) |*out, row| {
        out.* = .{ .id = row.slug, .name = row.display_name, .window = 0 };
    }
    return std.json.Stringify.valueAlloc(arena, .{ .version = 1, .models = rows }, .{});
}

fn read_fake(arena: Allocator, fake: *FakeTransport) Error![]const descriptor.Model {
    var unused: u8 = 0;
    const link: hook.Link = .{
        .context = &unused,
        .owner = .{ .entry = @fromBackingInt(0), .generation = 0 },
        .invoke_fn = fake_invoke,
    };
    const transport: service.Transport = .{
        .context = fake,
        .send_fn = FakeTransport.send,
        .exchange_fn = FakeTransport.exchange,
    };
    const provider: descriptor.Provider = .{
        .id = "openai-codex",
        .wire = .responses,
        .base = "https://chatgpt.com/backend-api/codex",
        .models_origin = "https://chatgpt.com",
    };
    return read(arena, link, transport, provider, "");
}

// reference: src/plugin_service/service_test.odin:229 (a body of MAX_RESPONSE_BYTES / 2 passes),
// src/plugin_service/service.odin:17-18 (1 MiB), src/provider_meta/catalog_test.odin:33 (15 s)
test "provider catalog: a model list over 128 KiB and within 1 MiB lists all its models" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake: FakeTransport = .{ .body = try codex_list(arena, (1 << 20) / 2) };
    const models = try read_fake(arena, &fake);
    try std.testing.expectEqual(8, models.len);
    for (models, 0..) |row, index| {
        try std.testing.expectEqualStrings(try arena.print("gpt-6-{d}", .{index}), row.id);
    }
    try std.testing.expectEqual(15_000, fake.timeout_ms);
    try std.testing.expectEqual(1 << 20, fake.usage_body_bytes_max.?);
}

// reference: src/plugin_service/service_test.odin:229 (a body of MAX_BODY_BYTES + 1 fails),
// src/plugin_service/service.odin:254 ("service response limit exceeded")
test "provider catalog: a model list over 1 MiB is refused" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake: FakeTransport = .{ .body = try codex_list(arena, (1 << 20) + 1) };
    try std.testing.expectError(error.HookTooLarge, read_fake(arena, &fake));
}

test "provider catalog: read_with_timeout forwards bounded timeout and defaults zero" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake: FakeTransport = .{ .body = try codex_list(arena, 4096) };
    var unused: u8 = 0;
    const link: hook.Link = .{
        .context = &unused,
        .owner = .{ .entry = @fromBackingInt(0), .generation = 0 },
        .invoke_fn = fake_invoke,
    };
    const transport: service.Transport = .{
        .context = &fake,
        .send_fn = FakeTransport.send,
        .exchange_fn = FakeTransport.exchange,
    };
    const provider: descriptor.Provider = .{
        .id = "openai-codex",
        .wire = .responses,
        .base = "https://chatgpt.com/backend-api/codex",
        .models_origin = "https://chatgpt.com",
    };
    const bounded = try read_with_timeout(arena, link, transport, provider, "", 4_000);
    try std.testing.expectEqual(8, bounded.len);
    try std.testing.expectEqual(@as(u32, 4_000), fake.timeout_ms);
    _ = try read_with_timeout(arena, link, transport, provider, "", 0);
    try std.testing.expectEqual(service.CATALOG_TIMEOUT_MS, fake.timeout_ms);
}
