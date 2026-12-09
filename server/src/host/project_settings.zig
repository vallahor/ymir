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

pub fn project_index(h: *host.Host, members: []const host.Member, known: ?u32) ?u32 {
    if (member_of(members, "root") != null and known == null) return null;
    if (member_of(members, "project") == null) return known;
    const project = host.string_member(h, members, "project") orelse return null;
    const index = host.project_of_id(h, project) orelse return null;
    if (known) |by_root| if (by_root != index) return null;
    return index;
}

/// Subagent schedulers use the project-wide setting, not any session's overrides.
pub fn idle_alarm_min(h: *host.Host, root: []const u8) u32 {
    return read_idle_alarm(h, root) catch |err| {
        std.log.warn("subagents: cannot read idle_alarm_min: {t}", .{err});
        return table.IDLE_ALARM_DEFAULT_MIN;
    };
}

fn read_idle_alarm(h: *host.Host, root: []const u8) !u32 {
    var memory: std.heap.ArenaAllocator = .init(h.gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    const loaded = try files.load(
        arena,
        h.io,
        .cwd(),
        try settings_files(h, root),
        try project_tree(h, root),
    );
    return layers.idle_alarm_min(arena, &loaded.stack);
}

/// Retention age in days for automatic pruning of stored data.
pub fn retention_days(h: *host.Host, root: []const u8) u32 {
    return read_retention_days(h, root) catch |err| {
        std.log.warn("subagents: cannot read retention_days: {t}", .{err});
        return table.RETENTION_DEFAULT_DAYS;
    };
}

fn read_retention_days(h: *host.Host, root: []const u8) !u32 {
    var memory: std.heap.ArenaAllocator = .init(h.gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    const loaded = try files.load(
        arena,
        h.io,
        .cwd(),
        try settings_files(h, root),
        try project_tree(h, root),
    );
    return layers.retention_days(arena, &loaded.stack);
}

pub fn settings_files(h: *host.Host, root: []const u8) host.paths.Error!files.Files {
    const arena = h.arena.allocator();
    return .{
        .global = if (h.config.settings_file.len == 0) null else h.config.settings_file,
        .shared = try host.paths.project_file(arena, .native, root, .shared_settings),
        .local = try host.paths.project_file(arena, .native, root, .local_settings),
    };
}

/// The trust that a new session of this host gets at the project root: a host started with
/// `--trust DIR` grants each session it creates in that tree, so the read before a session
/// takes the same grant; else the store and the process roots decide.
fn project_tree(h: *host.Host, root: []const u8) !layers.Tree {
    if (h.config.invocation_root) |wanted| {
        if (host.runners.matching_root(h, root, root, wanted) != null) return .{ .trusted = null };
    }
    if (h.config.state_root.len == 0) return .untrusted;
    const arena = h.arena.allocator();
    const roots = h.config.trust_roots;
    const home = h.config.home;
    return (try trust.effective(arena, h.io, h.config.state_root, home, root, roots)).tree();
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
        const known = std.meta.stringToEnum(ProjectKey, key) orelse
            return host.reply_error(h, ref, id, .invalid_params, "unknown project setting");
        keys.insert(known);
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
        const value = try setting_value(arena, &merged);
        if (merged.value == null and value.chain.len == 0) {
            if (key == .model) {
                if (env_model(h.config.subagent_env)) |model| {
                    const encoded = try std.json.Stringify.valueAlloc(arena, model, .{});
                    settings[count] = .{
                        .key = "model",
                        .value = .{ .json = encoded },
                        .scope = .default,
                        .chain = &.{},
                    };
                    count += 1;
                }
            }
            continue;
        }
        settings[count] = value;
        count += 1;
    }
    var out: std.Io.Writer.Allocating = .init(arena);
    try codec.encode(&out.writer, protocol.SettingsReadResult{ .settings = settings[0..count] });
    host.reply_raw(h, ref, id, .result, out.written());
}

const ProjectKey = enum { mode, sandbox, model, thinking, theme };
const WriteKey = enum { mode, model, thinking };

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

pub fn setting_layer(layer: table.Layer) protocol.SettingLayer {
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
    if (params.values.json.len == 0 and params.key.len == 0) {
        return host.reply_error(h, ref, id, .invalid_params, "values or key is required");
    }
    const single = [1]layers.Member{.{ .key = params.key, .value = params.value.json }};
    const members = if (params.values.json.len > 0) blk: {
        switch (try files.parse_members(arena, params.values.json)) {
            .members => |members| if (members.len > 0) break :blk members,
            .failed => {},
        }
        return host.reply_error(h, ref, id, .invalid_params, "values: a nonempty object");
    } else &single;
    var pairs: [std.enums.values(WriteKey).len]files.Pair = undefined;
    var count: u32 = 0;
    const tree = try project_tree(h, root);
    var mode: ?[]const u8 = null;
    for (members) |member| {
        const key = std.meta.stringToEnum(WriteKey, member.key) orelse
            return host.reply_error(h, ref, id, .setting_scope, "write mode, model, or thinking");
        const value = setting_text(arena, key, member.value) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.BadValue => return host.reply_error(h, ref, id, .invalid_params, "bad value"),
        };
        switch (key) {
            .mode => mode = value,
            .model, .thinking => if (value != null and tree == .untrusted) {
                return host.reply_error(h, ref, id, .conflict, "trust the project first");
            },
        }
        // The settings parser keeps one entry per key.
        pairs[count] = .{ .key = @tagName(key), .value = value };
        count += 1;
    }
    if (mode) |value| {
        if (try mode_refusal(h, root, tree, value)) |why|
            return host.reply_error(h, ref, id, .conflict, why);
    }
    const local = local_settings_dir(h.io, root) catch
        return host.reply_error(h, ref, id, .internal, "cannot open project local folder");
    defer local.close(h.io);
    const name = host.paths.SETTINGS_FILE;
    switch (try files.write_checked(arena, h.io, local, name, pairs[0..count], null)) {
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

fn mode_refusal(
    h: *host.Host,
    root: []const u8,
    tree: layers.Tree,
    value: []const u8,
) !?[]const u8 {
    var paths = try settings_files(h, root);
    paths.local = null;
    const arena = h.arena.allocator();
    const loaded = try files.load(arena, h.io, .cwd(), paths, tree);
    if (loaded.broken.contains(.project_shared)) return "fix shared settings first";
    if (!try layers.project_mode_allowed(arena, &loaded.stack, tree, value))
        return "mode would widen project policy";
    return null;
}

fn setting_text(arena: std.mem.Allocator, key: WriteKey, text: []const u8) !?[]const u8 {
    if (text.len == 0) return null;
    const compact = files.compact(arena, text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.BadValue,
    };
    if (std.mem.eql(u8, compact, "null")) return null;
    if (try layers.write_check(arena, .project, @tagName(key), compact) != .ok)
        return error.BadValue;
    return compact;
}

pub fn env_model(subagent_env: []const []const u8) ?[]const u8 {
    const prefix = "YMIR_MODEL=";
    for (subagent_env) |entry| {
        if (!std.mem.startsWith(u8, entry, prefix)) continue;
        const value = std.mem.trim(u8, entry[prefix.len..], " \t\r\n");
        if (value.len > 0) return value;
    }
    return null;
}

// no reference test: git grep -n 'YMIR_MODEL' a0301b53d -- 'src/*_test.odin' finds no draft
// settings/read test for env model fallback.
test "project settings: env_model reads YMIR_MODEL from subagent_env" {
    const testing = std.testing;
    try testing.expectEqual(@as(?[]const u8, null), env_model(&.{}));
    try testing.expectEqual(@as(?[]const u8, null), env_model(&.{"YMIR_MODEL=   "}));
    try testing.expectEqualStrings(
        "fake/m",
        env_model(&.{ "OTHER=1", "YMIR_MODEL=fake/m" }).?,
    );
    try testing.expect(std.meta.stringToEnum(ProjectKey, "theme") != null);
}
