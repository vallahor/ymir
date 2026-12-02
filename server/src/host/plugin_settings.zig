//! `x-ymir/plugin/inspect` with no session (`session` "") and `x-ymir/plugin/set`, for a
//! project: Settings > Plugins lists, installs, trusts, enables and disables plugins before a
//! session opens. Each change makes the same plugin host call as `ymir-server plugin`
//! (plugin/cli.zig), with the project's root as the consent key, and its refusal is the CLI's
//! line. The call runs off the host loop: an install copies files and the consent store locks.

const std = @import("std");
const host = @import("host.zig");
const plugin = @import("../plugin/root.zig");
const codec = @import("../wire/codec.zig");
const errors = @import("../wire/errors.zig");
const protocol = @import("../wire/protocol.zig");

pub const Job = struct {
    arena: std.heap.ArenaAllocator,
    client: host.Ref,
    id: []const u8,
    io: std.Io,
    /// The working tree: the key of the consent.
    root: []const u8,
    state: []const u8,
    /// Null: the list only.
    change: ?protocol.XPluginSetParams,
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
    if (h.plugin_job != null) {
        return host.reply_overloaded(h, ref, id, "a plugin settings call is in progress");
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
                "invalid x-ymir/plugin/set params",
            ),
        };
    };
    const id_copy = memory.dupe(u8, id) catch {
        arena.deinit();
        return host.reply_error(h, ref, id, .internal, "cannot start plugin settings call");
    };
    h.plugin_job = .{
        .arena = arena,
        .client = ref,
        .id = id_copy,
        .io = h.io,
        .root = h.projects.items[project].root,
        .state = h.config.state_root,
        .change = change,
    };
    h.pool.submit(.{
        .run = run,
        .context = &h.plugin_job.?,
        .token = host.token(.plugin_settings, 0, 0, 0),
    }) catch {
        release(h);
        return host.reply_overloaded(h, ref, id, "cannot queue plugin settings call");
    };
}

const ChangeError = error{ OutOfMemory, BadParams };

fn change_of(
    arena: std.mem.Allocator,
    method: host.methods.Index,
    raw: []const u8,
) ChangeError!?protocol.XPluginSetParams {
    switch (method) {
        .@"x-ymir/plugin/inspect" => return null,
        .@"x-ymir/plugin/set" => {},
        else => unreachable,
    }
    return codec.decode(protocol.XPluginSetParams, arena, raw, null) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.BadParams,
    };
}

fn run(context: *anyopaque) void {
    const job: *Job = @ptrCast(@alignCast(context));
    job.reply = reply_of(job) catch return;
}

fn reply_of(job: *Job) (error{OutOfMemory} || codec.EncodeError)!Reply {
    const arena = job.arena.allocator();
    var out: std.Io.Writer.Allocating = .init(arena);
    if (job.state.len == 0) {
        var rpc_error = errors.rpc_error(.unsupported, "no plugin folder here");
        rpc_error.data.?.capability = if (job.change == null)
            "x-ymir/plugin/inspect"
        else
            "x-ymir/plugin/set";
        try codec.encode(&out.writer, rpc_error);
        return .{ .kind = .@"error", .json = out.written() };
    }
    var plugins: plugin.Host = try .init(arena, job.io, .{
        .plugins_dir = try std.fs.path.join(arena, &.{ job.state, plugin.Host.PLUGINS_FOLDER }),
        .store_path = try std.fs.path.join(arena, &.{ job.state, plugin.consent.STORE_FILE }),
        .root = job.root,
    });
    defer plugins.deinit();
    if (job.change) |change| {
        if (try refusal_of(arena, &plugins, change)) |text| {
            try codec.encode(&out.writer, errors.rpc_error(.invalid_params, text));
            return .{ .kind = .@"error", .json = out.written() };
        }
    }
    const value: protocol.XResult = .{ .value = .{ .json = try plugins.inspect(arena) } };
    try codec.encode(&out.writer, value);
    return .{ .kind = .result, .json = out.written() };
}

/// The change as `ymir-server plugin ACTION` makes it; null: done. A refusal is the CLI's line
/// with no newline. A relative folder is refused: the host's folder is not the user's.
fn refusal_of(
    arena: std.mem.Allocator,
    plugins: *plugin.Host,
    change: protocol.XPluginSetParams,
) error{OutOfMemory}!?[]const u8 {
    var refused: plugin.Host.Diagnostics = .{};
    const result = switch (change.action) {
        .install => if (std.fs.path.isAbsolute(change.plugin))
            plugins.install(arena, change.plugin, &refused)
        else
            return "plugin install: the folder is not an absolute path",
        .trust => plugins.set_in(arena, change.plugin, .trust, scope_of(change), &refused),
        .enable => plugins.set_in(arena, change.plugin, .enable, scope_of(change), &refused),
        .disable => plugins.set_in(arena, change.plugin, .disable, scope_of(change), &refused),
    };
    result catch |failure| switch (failure) {
        error.OutOfMemory => return error.OutOfMemory,
        else => |refusal| return try arena.print("plugin {t}: {s}", .{
            change.action,
            try plugin.Host.describe(arena, refusal, refused),
        }),
    };
    return null;
}

fn scope_of(change: protocol.XPluginSetParams) plugin.consent.Scope {
    return switch (change.scope) {
        .project => .project,
        .global => .global,
    };
}

pub fn complete(h: *host.Host) void {
    const job = if (h.plugin_job) |*entry| entry else return;
    defer release(h);
    if (h.client(job.client) == null) return;
    if (job.reply) |reply| {
        host.reply_raw(h, job.client, job.id, reply.kind, reply.json);
    } else {
        host.reply_error(h, job.client, job.id, .internal, "plugin settings call failed");
    }
    host.flush(h, job.client.slot);
}

/// On shutdown the pool has stopped, including jobs that did not begin.
pub fn release(h: *host.Host) void {
    if (h.plugin_job) |*job| job.arena.deinit();
    h.plugin_job = null;
}

// no reference test: git grep -n -i -E 'plugin.*(global|scope)|(global|scope).*plugin'
// a0301b53d -- src in /Users/vallahor/projects/odin/ymir finds none.
test "plugin settings: x-ymir/plugin/set takes a scope; with none it is the project" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const global = (try change_of(
        arena,
        .@"x-ymir/plugin/set",
        "{\"session\":\"\",\"action\":\"enable\",\"plugin\":\"demo\",\"scope\":\"global\"}",
    )).?;
    try std.testing.expectEqual(plugin.consent.Scope.global, scope_of(global));
    const project = (try change_of(
        arena,
        .@"x-ymir/plugin/set",
        "{\"session\":\"\",\"action\":\"disable\",\"plugin\":\"demo\"}",
    )).?;
    try std.testing.expectEqual(plugin.consent.Scope.project, scope_of(project));
    try std.testing.expectError(error.BadParams, change_of(
        arena,
        .@"x-ymir/plugin/set",
        "{\"session\":\"\",\"action\":\"enable\",\"plugin\":\"demo\",\"scope\":\"all\"}",
    ));
}
