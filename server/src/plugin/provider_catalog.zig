//! An optional catalog read. The plugin supplies a path and maps the bounded HTTP response.
const std = @import("std");
const descriptor = @import("descriptor.zig");
const hook = @import("provider_hook.zig");
const service = @import("service.zig");
const adapter = @import("../providers/adapter.zig");
const anthropic = @import("../providers/anthropic.zig");
const Allocator = std.mem.Allocator;

const BODY_BYTES_MAX = 128 * 1024;
const PATH_BYTES_MAX = 2048;
const TIMEOUT_MS_MAX = 5_000;
const ID_BYTES_MAX = 256;
const NAME_BYTES_MAX = 256;
const Version = enum(u8) { first = 1 };
const Error = hook.Error;

pub fn read(
    arena: Allocator,
    link: hook.Link,
    transport: service.Transport,
    provider: descriptor.Provider,
    credential: []const u8,
) Error![]const descriptor.Model {
    const origin = provider.models_origin orelse return error.ProviderHookRefused;
    if (credential.len > 0) service.check_credential(credential) catch
        return error.ProviderHookRefused;
    const input = try link.call(arena, .models_request, "{\"version\":1}");
    const Request = struct { method: enum { GET }, path: []const u8 };
    if (input.len > 2 * PATH_BYTES_MAX + 128) return error.ProviderHookRefused;
    const request = std.json.parseFromSliceLeaky(Request, arena, input, .{}) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.ProviderHookRefused,
        };
    if (request.path.len > PATH_BYTES_MAX) return error.ProviderHookRefused;
    service.check_path(request.path) catch return error.ProviderHookRefused;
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
        .timeout_ms = TIMEOUT_MS_MAX,
        .usage_body_bytes_max = BODY_BYTES_MAX,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Setup,
        error.Transport,
        error.Timeout,
        error.Limit,
        => return error.ProviderHookRefused,
    };
    if (received.status != 200 or received.body.len > BODY_BYTES_MAX or
        !std.unicode.utf8ValidateSlice(received.body)) return error.ProviderHookRefused;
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
            else => return error.ProviderHookRefused,
        };
    if (result.version != @backingInt(Version.first) or result.models.len > descriptor.MODELS_MAX)
        return error.ProviderHookRefused;
    for (result.models, 0..) |*row, index| {
        if (!valid_text(row.id, ID_BYTES_MAX) or !valid_text(row.name, NAME_BYTES_MAX))
            return error.ProviderHookRefused;
        if (std.mem.findAny(u8, row.id, " \t") != null) return error.ProviderHookRefused;
        for (result.models[0..index]) |prior| {
            if (std.mem.eql(u8, prior.id, row.id)) return error.ProviderHookRefused;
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
            var memory: std.heap.ArenaAllocator = .init(gpa);
            defer memory.deinit();
            const fresh = read(memory.allocator(), link, transport, provider, secret) catch |err|
                switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.ProviderHookRefused => {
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
