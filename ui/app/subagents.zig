//! Settings > Subagents: profiles that map each role (the main agent and the subagents it
//! delegates to) to a model, and a fallback used while the model's account is near its usage
//! limit. Kept in its own file (subagents.json next to state.json) and loaded whole into an arena:
//! edits copy into it, and a save writes it all again.

const std = @import("std");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;

pub const FILE = "subagents.json";
/// A larger file is not read: the defaults come instead.
pub const MAX_BYTES = 1024 * 1024;
/// Profiles past this count in a file are dropped.
pub const PROFILES_MAX = 64;

pub const Role = enum(u8) { main, subagent, scout, researcher, reviewer, planner, oracle };

pub const Route = struct {
    /// "provider/id"; "": the agent's own choice.
    model: []const u8 = "",
    /// Used while the model's account is near its limit; "": none.
    fallback: []const u8 = "",
};

pub const Routes = std.enums.EnumArray(Role, Route);

pub const Profile = struct {
    name: []const u8,
    routes: Routes,
};

pub const Scope = enum(u8) { global, project, session };

pub const Pick = struct {
    index: u32,
    scope: Scope,
};

pub const Resolved = struct {
    model: []const u8 = "",
    /// The fallback: the model's account is near its limit.
    fell: bool = false,
};

pub const Resolution = std.enums.EnumArray(Role, Resolved);

const Names = std.array_hash_map.String([]const u8);

pub const Subagents = struct {
    /// Owns every string, list and map below.
    arena: std.heap.ArenaAllocator,
    profiles: std.ArrayList(Profile) = .empty,
    /// The profile every project uses ("": the first).
    global: []const u8 = "",
    /// cwd -> profile name.
    project: Names = .empty,
    /// Session file -> profile name.
    session: Names = .empty,
    /// Never switch to the fallbacks without the user.
    manual: bool = false,
    /// The subagents' thinking value ("": inherit the project's or General's).
    thinking: []const u8 = "",
    /// The file under the dir given to load; "": not saved.
    path: []const u8 = "",

    pub fn init(gpa: Allocator) Subagents {
        return .{ .arena = .init(gpa) };
    }

    pub fn deinit(subagents: *Subagents) void {
        subagents.arena.deinit();
        subagents.* = undefined;
    }
};

const ProfileFile = struct {
    name: []const u8 = "",
    routes: std.json.ArrayHashMap(Route) = .{},
};

const SubagentsFile = struct {
    profiles: []const ProfileFile = &.{},
    global: []const u8 = "",
    project: std.json.ArrayHashMap([]const u8) = .{},
    session: std.json.ArrayHashMap([]const u8) = .{},
    manual: bool = false,
    thinking: []const u8 = "",
};

/// Reads path under dir; a missing, unreadable or bad file gives the default profiles.
pub fn load(subagents: *Subagents, io: std.Io, dir: Dir, path: []const u8) Allocator.Error!void {
    var scratch: std.heap.ArenaAllocator = .init(subagents.arena.child_allocator);
    defer scratch.deinit();
    const data = dir.readFileAlloc(
        io,
        path,
        scratch.allocator(),
        .limited(MAX_BYTES),
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => "",
    };
    try parse(subagents, data);
    subagents.path = try subagents.arena.allocator().dupe(u8, path);
}

/// The profiles of data, the text of subagents.json (the default profiles when it is empty or not
/// a subagents file). The path becomes "".
pub fn parse(subagents: *Subagents, data: []const u8) Allocator.Error!void {
    _ = subagents.arena.reset(.retain_capacity);
    subagents.* = .{ .arena = subagents.arena };
    const arena = subagents.arena.allocator();
    const options: std.json.ParseOptions = .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    };
    const file = std.json.parseFromSliceLeaky(
        SubagentsFile,
        arena,
        data,
        options,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return defaults(subagents),
    };
    if (file.profiles.len == 0) return defaults(subagents);
    for (file.profiles) |profile_file| {
        if (subagents.profiles.items.len >= PROFILES_MAX) break;
        if (profile_file.name.len == 0 or index_of(subagents, profile_file.name) != null) continue;
        var routes: Routes = .initFill(.{});
        for (std.enums.values(Role)) |role| {
            if (profile_file.routes.map.get(@tagName(role))) |route| routes.set(role, route);
        }
        try subagents.profiles.append(arena, .{ .name = profile_file.name, .routes = routes });
    }
    if (subagents.profiles.items.len == 0) try defaults(subagents);
    subagents.global = file.global;
    subagents.manual = file.manual;
    subagents.thinking = file.thinking;
    for (file.project.map.keys(), file.project.map.values()) |key, value| {
        try subagents.project.put(arena, key, value);
    }
    for (file.session.map.keys(), file.session.map.values()) |key, value| {
        try subagents.session.put(arena, key, value);
    }
}

/// Writes the file: a temp file, then a rename. False: not written.
pub fn save(subagents: *const Subagents, io: std.Io, dir: Dir) bool {
    if (subagents.path.len == 0) return false;
    const gpa = subagents.arena.child_allocator;
    const data = marshal(gpa, subagents) catch return false;
    defer gpa.free(data);
    const permissions: Dir.Permissions = if (@hasDecl(Dir.Permissions, "fromMode"))
        .fromMode(0o600)
    else
        .default_file;
    var file = dir.createFileAtomic(io, subagents.path, .{
        .replace = true,
        .permissions = permissions,
    }) catch return false;
    defer file.deinit(io);
    file.file.writeStreamingAll(io, data) catch return false;
    file.replace(io) catch return false;
    return true;
}

/// The text of subagents.json; the caller frees it.
pub fn marshal(gpa: Allocator, subagents: *const Subagents) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    write_file(&out.writer, subagents) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    return out.toOwnedSlice();
}

fn write_file(writer: *std.Io.Writer, subagents: *const Subagents) std.Io.Writer.Error!void {
    var w: std.json.Stringify = .{ .writer = writer, .options = .{ .whitespace = .indent_tab } };
    try w.beginObject();
    try w.objectField("profiles");
    try w.beginArray();
    for (subagents.profiles.items) |profile| {
        try w.beginObject();
        try w.objectField("name");
        try w.write(profile.name);
        try w.objectField("routes");
        try w.beginObject();
        for (std.enums.values(Role)) |role| {
            const route = profile.routes.get(role);
            if (route.model.len == 0 and route.fallback.len == 0) continue;
            try w.objectField(@tagName(role));
            try w.write(route);
        }
        try w.endObject();
        try w.endObject();
    }
    try w.endArray();
    try w.objectField("global");
    try w.write(subagents.global);
    inline for (.{ "project", "session" }) |name| {
        try w.objectField(name);
        const map = &@field(subagents, name);
        try w.beginObject();
        for (map.keys(), map.values()) |key, value| {
            try w.objectField(key);
            try w.write(value);
        }
        try w.endObject();
    }
    try w.objectField("manual");
    try w.write(subagents.manual);
    try w.objectField("thinking");
    try w.write(subagents.thinking);
    try w.endObject();
}

fn route_of(model: []const u8, fallback: []const u8) Route {
    return .{ .model = model, .fallback = fallback };
}

/// The four starting profiles: Claude writes, ChatGPT explores and reviews, and each role falls
/// back to the other account near a limit.
pub fn defaults(subagents: *Subagents) Allocator.Error!void {
    const OPUS = "anthropic/claude-opus-5-5";
    const SONNET = "anthropic/claude-sonnet-5-5";
    const HAIKU = "anthropic/claude-haiku-5-5";
    const FABLE = "anthropic/claude-fable-5-1";
    const LUNA = "openai-codex/gpt-6-luna";
    const SOL = "openai-codex/gpt-6.1-sol";
    const TERRA = "openai-codex/gpt-6.1-terra";
    const ASTRA = "openai-codex/gpt-6-astra";
    const profiles = [_]Profile{
        .{
            .name = "Balanced",
            .routes = .init(.{
                .main = .{}, // the agent's own default model
                .subagent = route_of(SONNET, SOL),
                .scout = route_of(LUNA, HAIKU),
                .researcher = route_of(LUNA, HAIKU),
                .reviewer = route_of(SOL, SONNET),
                .planner = route_of(OPUS, SOL),
                .oracle = route_of(SOL, OPUS),
            }),
        },
        .{ .name = "Save Claude", .routes = .init(.{
            .main = route_of(SONNET, ""),
            .subagent = route_of(SOL, SONNET),
            .scout = route_of(LUNA, HAIKU),
            .researcher = route_of(LUNA, HAIKU),
            .reviewer = route_of(SOL, SONNET),
            .planner = route_of(SONNET, SOL),
            .oracle = route_of(SOL, SONNET),
        }) },
        .{ .name = "Max quality", .routes = .init(.{
            .main = route_of(OPUS, ""),
            .subagent = route_of(OPUS, SOL),
            .scout = route_of(LUNA, HAIKU),
            .researcher = route_of(SONNET, LUNA),
            .reviewer = route_of(ASTRA, OPUS),
            .planner = route_of(FABLE, OPUS),
            .oracle = route_of(FABLE, ASTRA),
        }) },
        .{ .name = "Fast", .routes = .init(.{
            .main = route_of(SONNET, ""),
            .subagent = route_of(TERRA, SONNET),
            .scout = route_of(LUNA, HAIKU),
            .researcher = route_of(LUNA, HAIKU),
            .reviewer = route_of(SONNET, TERRA),
            .planner = route_of(SONNET, TERRA),
            .oracle = .{},
        }) },
    };
    subagents.profiles.clearRetainingCapacity();
    try subagents.profiles.appendSlice(subagents.arena.allocator(), &profiles);
}

pub fn index_of(subagents: *const Subagents, name: []const u8) ?u32 {
    for (subagents.profiles.items, 0..) |profile, index| {
        if (std.mem.eql(u8, profile.name, name)) return @intCast(index);
    }
    return null;
}

/// The profile in force for a session of cwd (session may be ""; own_pick: the session's own
/// choice, not saved yet): the narrowest scope that names a profile wins. Null without profiles.
pub fn pick(
    subagents: *const Subagents,
    cwd: []const u8,
    session: []const u8,
    own_pick: []const u8,
) ?Pick {
    if (subagents.profiles.items.len == 0) return null;
    if (own_pick.len > 0) {
        if (index_of(subagents, own_pick)) |index| return .{ .index = index, .scope = .session };
    }
    if (session.len > 0) {
        if (subagents.session.get(session)) |name| {
            if (index_of(subagents, name)) |index| return .{ .index = index, .scope = .session };
        }
    }
    if (subagents.project.get(cwd)) |name| {
        if (index_of(subagents, name)) |index| return .{ .index = index, .scope = .project };
    }
    if (index_of(subagents, subagents.global)) |index| return .{ .index = index, .scope = .global };
    return .{ .index = 0, .scope = .global };
}

/// Names the profile of a scope ("": the scope follows the wider one; global "": the first
/// profile).
pub fn set_scope(
    subagents: *Subagents,
    scope: Scope,
    key: []const u8,
    name: []const u8,
) Allocator.Error!void {
    const arena = subagents.arena.allocator();
    const map = switch (scope) {
        .global => {
            subagents.global = try arena.dupe(u8, name);
            return;
        },
        .project => &subagents.project,
        .session => &subagents.session,
    };
    if (name.len == 0) {
        _ = map.orderedRemove(key);
        return;
    }
    const owned_name = try arena.dupe(u8, name);
    const entry = try map.getOrPut(arena, key);
    if (!entry.found_existing) entry.key_ptr.* = try arena.dupe(u8, key);
    entry.value_ptr.* = owned_name;
}

/// A copy of profile from named "<name> 2", "<name> 3" and so on; returns its index.
pub fn profile_copy(subagents: *Subagents, from: u32) Allocator.Error!u32 {
    const arena = subagents.arena.allocator();
    var copy = subagents.profiles.items[from];
    // Each profile takes at most one number: one of the next count + 1 numbers is free.
    const numbers_max = subagents.profiles.items.len + 1;
    for (0..numbers_max) |offset| {
        const name = try arena.print("{s} {d}", .{ copy.name, offset + 2 });
        if (index_of(subagents, name) != null) continue;
        copy.name = name;
        try subagents.profiles.append(arena, copy);
        return @intCast(subagents.profiles.items.len - 1);
    }
    unreachable;
}

/// Renames profile index and every scope that names it. False: the name is empty or taken.
pub fn profile_rename(subagents: *Subagents, index: u32, to: []const u8) Allocator.Error!bool {
    const name = std.mem.trim(u8, to, &std.ascii.whitespace);
    if (name.len == 0) return false;
    if (index_of(subagents, name)) |other| {
        if (other != index) return false;
    }
    const profile = &subagents.profiles.items[index];
    const old = profile.name;
    const owned = try subagents.arena.allocator().dupe(u8, name);
    profile.name = owned;
    if (std.mem.eql(u8, subagents.global, old)) subagents.global = owned;
    inline for (.{ &subagents.project, &subagents.session }) |map| {
        for (map.values()) |*value| {
            if (std.mem.eql(u8, value.*, old)) value.* = owned;
        }
    }
    return true;
}

/// Deletes profile index (never the last one); the scopes that name it follow the wider scope.
pub fn profile_delete(subagents: *Subagents, index: u32) bool {
    if (subagents.profiles.items.len <= 1) return false;
    const old = subagents.profiles.orderedRemove(index).name;
    if (std.mem.eql(u8, subagents.global, old)) subagents.global = "";
    inline for (.{ &subagents.project, &subagents.session }) |map| {
        var at = map.count();
        while (at > 0) {
            at -= 1;
            if (std.mem.eql(u8, map.values()[at], old)) map.orderedRemoveAt(at);
        }
    }
    return true;
}

/// The provider of "provider/id" ("" when there is none).
pub fn model_provider(model: []const u8) []const u8 {
    const slash = std.mem.findScalar(u8, model, '/') orelse return "";
    return model[0..slash];
}

/// What each role runs now: the fallback while the model's provider is in near (and a fallback
/// is set). Not for main, which never changes in the middle of a session.
pub fn resolve(profile: *const Profile, near: []const []const u8) Resolution {
    var out: Resolution = .initFill(.{});
    for (std.enums.values(Role)) |role| {
        const r = profile.routes.get(role);
        out.set(role, .{ .model = r.model });
        if (role == .main or r.fallback.len == 0 or r.model.len == 0) continue;
        for (near) |provider| {
            if (!std.mem.eql(u8, provider, model_provider(r.model))) continue;
            if (std.mem.eql(u8, provider, model_provider(r.fallback))) continue;
            out.set(role, .{ .model = r.fallback, .fell = true });
            break;
        }
    }
    return out;
}

/// The JSON the agent gets (`/ymir-subagents` or YMIR_SUBAGENTS):
/// {"subagent":{"model":…,"thinking":…},…}
/// for the subagents with a model or a thinking value (main is not a subagent; thinking is the same
/// for each role). The caller frees it.
pub fn to_json(gpa: Allocator, resolution: Resolution, thinking: []const u8) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    write_json(&out.writer, resolution, thinking) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    return out.toOwnedSlice();
}

fn write_json(
    writer: *std.Io.Writer,
    resolution: Resolution,
    thinking: []const u8,
) std.Io.Writer.Error!void {
    var w: std.json.Stringify = .{ .writer = writer };
    try w.beginObject();
    for (std.enums.values(Role)) |role| {
        const resolved = resolution.get(role);
        if (role == .main or (resolved.model.len == 0 and thinking.len == 0)) continue;
        try w.objectField(@tagName(role));
        try w.beginObject();
        if (resolved.model.len > 0) {
            try w.objectField("model");
            try write_model_string(&w, resolved.model);
        }
        if (thinking.len > 0) {
            try w.objectField("thinking");
            try w.write(thinking);
        }
        try w.endObject();
    }
    try w.endObject();
}

fn write_model_string(w: *std.json.Stringify, model: []const u8) std.Io.Writer.Error!void {
    try w.beginWriteRaw();
    try w.writer.writeByte('"');
    const bytes_max = model.len;
    var run_start: usize = 0;
    var cursor: usize = 0;
    while (cursor < bytes_max) {
        if (valid_utf8_width(model[cursor..])) |width| {
            cursor += width;
            continue;
        }
        // An invalid byte contributes one replacement character, including a truncated tail.
        try std.json.Stringify.encodeJsonStringChars(model[run_start..cursor], .{}, w.writer);
        try w.writer.writeAll("\u{fffd}");
        cursor += 1;
        run_start = cursor;
    }
    try std.json.Stringify.encodeJsonStringChars(model[run_start..], .{}, w.writer);
    try w.writer.writeByte('"');
    w.endWriteRaw();
}

fn valid_utf8_width(bytes: []const u8) ?u3 {
    const width = std.unicode.utf8ByteSequenceLength(bytes[0]) catch return null;
    if (width > bytes.len) return null;
    _ = std.unicode.utf8Decode(bytes[0..width]) catch return null;
    return width;
}
