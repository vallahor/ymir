//! `x-ymir/providers/list`, `x-ymir/providers/key` and `x-ymir/providers/custom` with no
//! session (`session` ""), for a project: Settings > Providers fills before a session opens.
//! The call runs off the host loop: provider plugins load, the env file takes a lock and a
//! check asks the provider. A sign-in needs a session.

const std = @import("std");
const host = @import("host.zig");
const process = @import("../runner/process.zig");
const codec = @import("../wire/codec.zig");
const errors = @import("../wire/errors.zig");
const protocol = @import("../wire/protocol.zig");

pub const Job = struct {
    arena: std.heap.ArenaAllocator,
    client: host.Ref,
    id: []const u8,
    io: std.Io,
    method: host.methods.Index,
    options: process.ProjectModels,
    /// Null: the list only.
    change: ?process.ProviderChange,
    reply: ?Reply = null,
};

const Reply = struct { kind: host.ReplyKind, json: []const u8 };

pub fn submit(
    h: *host.Host,
    ref: host.Ref,
    id: []const u8,
    method: host.methods.Index,
    raw: []const u8,
    project: u32,
) void {
    if (h.provider_job != null) {
        return host.reply_overloaded(h, ref, id, "a provider settings call is in progress");
    }
    var arena: std.heap.ArenaAllocator = .init(h.gpa);
    const memory = arena.allocator();
    const change = change_of(memory, method, raw) catch |err| {
        arena.deinit();
        return switch (err) {
            error.OutOfMemory => host.reply_error(h, ref, id, .internal, "out of memory"),
            error.BadParams => host.reply_error(
                h,
                ref,
                id,
                .invalid_params,
                switch (method) {
                    .@"x-ymir/providers/custom" => "invalid x-ymir/providers/custom params",
                    .@"x-ymir/providers/models" => "invalid x-ymir/providers/models params",
                    else => "invalid x-ymir/providers/key params",
                },
            ),
        };
    };
    const id_copy = memory.dupe(u8, id) catch {
        arena.deinit();
        return host.reply_error(h, ref, id, .internal, "cannot start provider settings call");
    };
    h.provider_job = .{
        .arena = arena,
        .client = ref,
        .id = id_copy,
        .io = h.io,
        .method = method,
        .options = .{
            .root = h.projects.items[project].root,
            .state = h.config.state_root,
            .clock = h.config.clock,
            .env = h.config.subagent_env,
        },
        .change = change,
    };
    h.pool.submit(.{
        .run = run,
        .context = &h.provider_job.?,
        .token = host.token(.provider_settings, 0, 0, 0),
    }) catch {
        release(h);
        return host.reply_overloaded(h, ref, id, "cannot queue provider settings call");
    };
}

const ChangeError = error{ OutOfMemory, BadParams };

fn change_of(
    arena: std.mem.Allocator,
    method: host.methods.Index,
    raw: []const u8,
) ChangeError!?process.ProviderChange {
    switch (method) {
        .@"x-ymir/providers/list" => return null,
        .@"x-ymir/providers/key" => {
            const params = codec.decode(protocol.XProviderKeyParams, arena, raw, null) catch |err|
                return switch (err) {
                    error.OutOfMemory => error.OutOfMemory,
                    else => error.BadParams,
                };
            return .{ .key = .{ .provider = params.provider, .key = params.key } };
        },
        .@"x-ymir/providers/custom" => {
            const Params = protocol.XProviderCustomParams;
            const params = codec.decode(Params, arena, raw, null) catch |err|
                return switch (err) {
                    error.OutOfMemory => error.OutOfMemory,
                    else => error.BadParams,
                };
            return .{ .custom = .{
                .name = params.name,
                .url = params.url,
                .key = params.key,
                .models = params.models,
                .remove = params.remove,
            } };
        },
        .@"x-ymir/providers/models" => {
            const Params = protocol.XProviderModelsParams;
            const params = codec.decode(Params, arena, raw, null) catch |err|
                return switch (err) {
                    error.OutOfMemory => error.OutOfMemory,
                    else => error.BadParams,
                };
            return .{ .models = params.provider };
        },
        else => unreachable,
    }
}

fn run(context: *anyopaque) void {
    const job: *Job = @ptrCast(@alignCast(context));
    job.reply = reply_of(job) catch return;
}

fn reply_of(job: *Job) (error{OutOfMemory} || codec.EncodeError)!Reply {
    const arena = job.arena.allocator();
    var out: std.Io.Writer.Allocating = .init(arena);
    const outcome = try process.project_providers(arena, job.io, job.options, job.change) orelse {
        var rpc_error = errors.rpc_error(.unsupported, "no provider keys here");
        rpc_error.data.?.capability = @tagName(job.method);
        try codec.encode(&out.writer, rpc_error);
        return .{ .kind = .@"error", .json = out.written() };
    };
    switch (outcome) {
        .list => |list| {
            try codec.encode(&out.writer, list);
            return .{ .kind = .result, .json = out.written() };
        },
        .models => |models| {
            try codec.encode(&out.writer, models);
            return .{ .kind = .result, .json = out.written() };
        },
        .refused => |refused| {
            var rpc_error = errors.rpc_error(.invalid_params, refused.text);
            rpc_error.data.?.path = refused.path;
            try codec.encode(&out.writer, rpc_error);
        },
        .failed => |text| try codec.encode(&out.writer, errors.rpc_error(.internal, text)),
    }
    return .{ .kind = .@"error", .json = out.written() };
}

pub fn complete(h: *host.Host) void {
    const job = if (h.provider_job) |*entry| entry else return;
    defer release(h);
    if (h.client(job.client) == null) return;
    if (job.reply) |reply| {
        host.reply_raw(h, job.client, job.id, reply.kind, reply.json);
    } else {
        host.reply_error(h, job.client, job.id, .internal, "provider settings call failed");
    }
    host.flush(h, job.client.slot);
}

/// On shutdown the pool has stopped, including jobs that did not begin.
pub fn release(h: *host.Host) void {
    if (h.provider_job) |*job| job.arena.deinit();
    h.provider_job = null;
}
