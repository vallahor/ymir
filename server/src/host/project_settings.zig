//! Project-only settings over the host socket. No runner or session state is needed.

const std = @import("std");
const host = @import("host.zig");
const codec = @import("../wire/codec.zig");
const protocol = @import("../wire/protocol.zig");
const files = @import("../settings/files.zig");
const layers = @import("../settings/layers.zig");
const table = @import("../settings/table.zig");
const trust = @import("../settings/trust.zig");
const member_of = host.members_module.find;

pub fn serve(
    h: *host.Host,
    ref: host.Ref,
    id: []const u8,
    method: host.methods.Index,
    members: []const host.Member,
    raw: []const u8,
    known: ?u32,
) void {
    const index = project_index(h, members, known) orelse
        return host.reply_error(h, ref, id, .not_found, "no such project");
    const root = h.projects.items[index].root;
    const result = switch (method) {
        .@"settings/read" => read(h, ref, id, root, raw),
        .@"settings/write" => write(h, ref, id, root, raw),
        else => unreachable,
    };
    result catch host.reply_error(h, ref, id, .internal, "project settings failed");
}

fn project_index(h: *host.Host, members: []const host.Member, known: ?u32) ?u32 {
    if (member_of(members, "root") != null and known == null) return null;
    if (member_of(members, "project") == null) return known;
    const project = host.string_member(h, members, "project") orelse return null;
    const index = host.project_of_id(h, project) orelse return null;
    if (known) |by_root| if (by_root != index) return null;
    return index;
}

fn settings_files(h: *host.Host, root: []const u8) !files.Files {
    const arena = h.arena.allocator();
    return .{
        .global = if (h.config.settings_file.len == 0) null else h.config.settings_file,
        .shared = try host.paths.project_file(arena, .native, root, .shared_settings),
        .local = try host.paths.project_file(arena, .native, root, .local_settings),
    };
}

fn project_tree(h: *host.Host, root: []const u8) !layers.Tree {
    if (h.config.state_root.len == 0) return .untrusted;
    const arena = h.arena.allocator();
    const store = try host.paths.join(arena, .native, &.{ h.config.state_root, trust.STORE_FILE });
    return (try trust.check(arena, h.io, store, root, h.config.trust_roots)).tree();
}

fn read(h: *host.Host, ref: host.Ref, id: []const u8, root: []const u8, raw: []const u8) !void {
    const arena = h.arena.allocator();
    const params = codec.decode(protocol.SettingsReadParams, arena, raw, null) catch
        return host.reply_error(h, ref, id, .invalid_params, "invalid settings/read params");
    if (params.session.len != 0 or params.scope != null) {
        return host.reply_error(h, ref, id, .invalid_params, "use empty session and omit scope");
    }
    var keys: std.EnumSet(ProjectKey) = if (params.keys.len == 0) .full else .empty;
    for (params.keys) |key| {
        keys.insert(std.meta.stringToEnum(ProjectKey, key) orelse
            return host.reply_error(h, ref, id, .invalid_params, "keys: mode or sandbox"));
    }
    const loaded = try files.load(
        arena,
        h.io,
        .cwd(),
        try settings_files(h, root),
        try project_tree(h, root),
    );
    var settings: [std.enums.values(ProjectKey).len]protocol.SettingValue = undefined;
    var count: u32 = 0;
    var selected = keys.iterator();
    while (selected.next()) |key| {
        const merged = try layers.merge(arena, &loaded.stack, @tagName(key));
        settings[count] = try setting_value(arena, &merged);
        count += 1;
    }
    var out: std.Io.Writer.Allocating = .init(arena);
    try codec.encode(&out.writer, protocol.SettingsReadResult{ .settings = settings[0..count] });
    host.reply_raw(h, ref, id, .result, out.written());
}

const ProjectKey = enum { mode, sandbox };

fn setting_value(arena: std.mem.Allocator, merged: *const layers.Value) !protocol.SettingValue {
    var chain: std.ArrayList(protocol.SettingLayerValue) = .empty;
    for (std.enums.values(table.Layer)) |layer| {
        const text = merged.chain.get(layer) orelse continue;
        try chain.append(arena, .{
            .scope = setting_layer(layer),
            .value = .{ .json = text },
            .refused = merged.refused.contains(layer),
        });
    }
    return .{
        .key = merged.key,
        .value = .{ .json = merged.value orelse "null" },
        .scope = setting_layer(merged.from),
        .chain = chain.items,
    };
}

fn setting_layer(layer: table.Layer) protocol.SettingLayer {
    return switch (layer) {
        .default => .default,
        .global => .global,
        .project_shared => .project_shared,
        .project => .project,
        .session => .session,
    };
}

fn write(h: *host.Host, ref: host.Ref, id: []const u8, root: []const u8, raw: []const u8) !void {
    const arena = h.arena.allocator();
    const params = codec.decode(protocol.SettingsWriteParams, arena, raw, null) catch
        return host.reply_error(h, ref, id, .invalid_params, "invalid settings/write params");
    if (params.session.len != 0 or params.scope != .project) {
        return host.reply_error(h, ref, id, .setting_scope, "only project scope without a session");
    }
    const key, const text = if (params.values.json.len > 0) blk: {
        switch (try files.parse_members(arena, params.values.json)) {
            .members => |members| if (members.len == 1)
                break :blk .{ members[0].key, members[0].value },
            .failed => {},
        }
        return host.reply_error(h, ref, id, .invalid_params, "values: only mode");
    } else .{ params.key, params.value.json };
    if (std.meta.stringToEnum(ProjectKey, key) != .mode) {
        return host.reply_error(h, ref, id, .setting_scope, "only mode without a session");
    }
    const value = mode_value(arena, text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.BadMode => return host.reply_error(h, ref, id, .invalid_params, "invalid mode"),
    };
    if (value) |mode| {
        var paths = try settings_files(h, root);
        paths.local = null;
        const tree = try project_tree(h, root);
        const loaded = try files.load(arena, h.io, .cwd(), paths, tree);
        if (loaded.broken.contains(.project_shared)) {
            return host.reply_error(h, ref, id, .conflict, "fix shared settings first");
        }
        if (!try layers.project_mode_allowed(arena, &loaded.stack, tree, mode)) {
            return host.reply_error(h, ref, id, .conflict, "mode would widen project policy");
        }
    }
    const pairs = [_]files.Pair{.{ .key = "mode", .value = value }};
    const local = local_settings_dir(h.io, root) catch
        return host.reply_error(h, ref, id, .internal, "cannot open project local folder");
    defer local.close(h.io);
    const name = host.paths.SETTINGS_FILE;
    switch (try files.write_checked(arena, h.io, local, name, &pairs, null)) {
        .refused => |why| return host.reply_error(h, ref, id, .internal, why),
        .unchanged, .written => {},
    }
    // No session revision or durable event exists for this write.
    host.reply_raw(h, ref, id, .result, "{\"rev\":0,\"seq\":0}");
}

// Hold the destination directory open so a project link cannot redirect the write.
fn local_settings_dir(io: std.Io, root: []const u8) !std.Io.Dir {
    const project = try std.Io.Dir.cwd().openDir(io, root, .{ .follow_symlinks = false });
    defer project.close(io);
    const config = try project.openDir(io, host.paths.STATE_FOLDER, .{ .follow_symlinks = false });
    defer config.close(io);
    return config.openDir(io, "local", .{ .follow_symlinks = false });
}

fn mode_value(arena: std.mem.Allocator, text: []const u8) !?[]const u8 {
    if (text.len == 0) return null;
    const compact = files.compact(arena, text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.BadMode,
    };
    if (std.mem.eql(u8, compact, "null")) return null;
    if (try layers.write_check(arena, .project, "mode", compact) != .ok) return error.BadMode;
    return compact;
}
