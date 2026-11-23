//! The plugin manifest, `plugin.json` at the root of a package. Every field is known: an
//! unknown field, a path that leaves the package, an id outside its alphabet or another
//! contract refuses the package before any of its files is read.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

pub const Runtime = enum { lua, native };
pub const Roles = enum { client, server, both };

/// The operation contract this server speaks (`YMIR_PLUGIN_CONTRACT_MAJOR`).
pub const CONTRACT: i64 = 1;
pub const ID_BYTES_MAX: u32 = 64;
pub const VERSION_BYTES_MAX: u32 = 64;
pub const PATH_BYTES_MAX: u32 = 256;
pub const MODULES_MAX: u32 = 64;
pub const MANIFEST_BYTES_MAX: u32 = 64 * 1024;

pub const Manifest = struct {
    id: []const u8,
    version: []const u8,
    runtime: Runtime,
    /// The entry file, relative to the package: a Lua chunk or a shared library.
    entry: []const u8,
    /// The Lua module files the entry may load (Lua only).
    modules: []const []const u8 = &.{},
    roles: Roles,
};

/// A manifest, or the text that says why the package is refused.
pub const Parsed = union(enum) {
    manifest: Manifest,
    refused: []const u8,
};

const Field = enum { id, version, contract, experimental, runtime, entry, modules, roles };

/// Parses and checks `text`. Strings live in `arena`.
pub fn parse(arena: Allocator, text: []const u8) Allocator.Error!Parsed {
    if (text.len > MANIFEST_BYTES_MAX) return refuse("plugin.json is over 64 KiB");
    const root = std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        text,
        .{},
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return refuse("plugin.json is not JSON"),
    };
    if (root != .object) return refuse("plugin.json is not a JSON object");
    var seen: std.EnumSet(Field) = .empty;
    var id: []const u8 = "";
    var version: []const u8 = "";
    var runtime: ?Runtime = null;
    var roles: ?Roles = null;
    var entry: []const u8 = "";
    var modules: []const []const u8 = &.{};
    var it = root.object.iterator();
    while (it.next()) |member| {
        const key = member.key_ptr.*;
        const field = std.meta.stringToEnum(Field, key) orelse
            return refuse_fmt(arena, "plugin.json has the unknown field \"{s}\"", .{key});
        seen.insert(field);
        const v = member.value_ptr.*;
        switch (field) {
            .id => id = string_of(v) orelse return refuse("id is not a string"),
            .version => version = string_of(v) orelse return refuse("version is not a string"),
            .contract => if (v != .integer or v.integer != CONTRACT) {
                return refuse("contract is not 1: this server speaks contract 1");
            },
            .experimental => if (v != .bool or !v.bool) return refuse("experimental is not true"),
            .runtime => runtime = enum_of(
                Runtime,
                v,
            ) orelse return refuse("runtime is not \"lua\" or \"native\""),
            .roles => roles = enum_of(
                Roles,
                v,
            ) orelse return refuse("roles is not \"client\", \"server\" or \"both\""),
            .entry => entry = string_of(v) orelse return refuse("entry is not a string"),
            .modules => modules = try modules_of(
                arena,
                v,
            ) orelse return refuse("modules is not an array of at most 64 strings"),
        }
    }
    inline for (.{
        Field.id,
        Field.version,
        Field.contract,
        Field.experimental,
        Field.runtime,
        Field.entry,
        Field.roles,
    }) |field| {
        if (!seen.contains(field))
            return refuse("plugin.json misses the field \"" ++ @tagName(field) ++ "\"");
    }
    if (!valid_id(id)) return refuse(
        "id is not 1 to 64 of a-z 0-9 -, starting with a letter or a digit and not ending with -",
    );
    if (version.len == 0 or version.len > VERSION_BYTES_MAX)
        return refuse("version is not 1 to 64 bytes");
    if (!inside_package(entry)) return refuse_fmt(
        arena,
        "entry \"{s}\" is not a relative path inside the package",
        .{entry},
    );
    if (runtime.? == .native and seen.contains(.modules))
        return refuse("modules is for Lua plugins only");
    for (modules) |module| {
        if (!inside_package(module)) return refuse_fmt(
            arena,
            "module \"{s}\" is not a relative path inside the package",
            .{module},
        );
    }
    return .{ .manifest = .{
        .id = id,
        .version = version,
        .runtime = runtime.?,
        .entry = entry,
        .modules = modules,
        .roles = roles.?,
    } };
}

fn refuse(comptime text: []const u8) Parsed {
    return .{ .refused = text };
}

fn refuse_fmt(arena: Allocator, comptime format: []const u8, args: anytype) Allocator.Error!Parsed {
    return .{ .refused = try arena.print(format, args) };
}

fn string_of(v: std.json.Value) ?[]const u8 {
    return if (v == .string) v.string else null;
}

fn enum_of(comptime E: type, v: std.json.Value) ?E {
    if (v != .string) return null;
    return std.meta.stringToEnum(E, v.string);
}

fn modules_of(arena: Allocator, v: std.json.Value) Allocator.Error!?[]const []const u8 {
    if (v != .array or v.array.items.len > MODULES_MAX) return null;
    const out = try arena.alloc([]const u8, v.array.items.len);
    for (v.array.items, out) |item, *slot| slot.* = string_of(item) orelse return null;
    return out;
}

/// 1 to 64 bytes of `a-z 0-9 -`; the first byte is a letter or a digit, the last is not `-`.
/// So a plugin id never holds the `__` that splits a plugin tool name.
pub fn valid_id(id: []const u8) bool {
    if (id.len == 0 or id.len > ID_BYTES_MAX) return false;
    if (id[0] == '-' or id[id.len - 1] == '-') return false;
    for (id) |byte| switch (byte) {
        'a'...'z', '0'...'9', '-' => {},
        else => return false,
    };
    return true;
}

/// A relative path that stays inside the package: `/`-separated parts, none empty, `.` or `..`,
/// no `\`, `:` or NUL. Symbolic links are checked when the package is read (package.zig).
pub fn inside_package(path: []const u8) bool {
    if (path.len == 0 or path.len > PATH_BYTES_MAX) return false;
    if (std.mem.findAny(u8, path, "\\:\x00") != null) return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0) return false;
        if (std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
    }
    return true;
}

const testing = std.testing;

const GOOD =
    \\{"id":"custom-wire-lua","version":"0.1.0","contract":1,"experimental":true,"runtime":"lua","entry":"plugin.lua","roles":"server"}
;

fn refused_text(text: []const u8) ![]const u8 {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const parsed = try parse(arena_state.allocator(), text);
    return switch (parsed) {
        .manifest => "",
        // A literal or a text of the arena: the tests compare literals only.
        .refused => |why| if (std.mem.find(u8, why, "\"") == null) why else "refused",
    };
}

test "plugin manifest: a complete manifest parses" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const parsed = try parse(arena_state.allocator(), GOOD);
    try testing.expectEqual(Runtime.lua, parsed.manifest.runtime);
}

test "plugin manifest: an unknown field refuses the package" {
    try testing.expectEqualStrings("refused", try refused_text(
        \\{"id":"a","version":"1","contract":1,"experimental":true,"runtime":"lua","entry":"a.lua","roles":"server","extra":1}
    ));
}

test "plugin manifest: another contract refuses the package" {
    try testing.expectEqualStrings(
        "contract is not 1: this server speaks contract 1",
        try refused_text(
            \\{"id":"a","version":"1","contract":2,"experimental":true,"runtime":"lua","entry":"a.lua","roles":"server"}
        ),
    );
}

test "plugin manifest: an escaping entry refuses the package" {
    try testing.expectEqualStrings("refused", try refused_text(
        \\{"id":"a","version":"1","contract":1,"experimental":true,"runtime":"lua","entry":"../a.lua","roles":"server"}
    ));
}

test "plugin manifest: an absolute entry refuses the package" {
    try testing.expect(!inside_package("/etc/a.lua"));
}

test "plugin manifest: modules on a native plugin refuse the package" {
    try testing.expectEqualStrings("modules is for Lua plugins only", try refused_text(
        \\{"id":"a","version":"1","contract":1,"experimental":true,"runtime":"native","entry":"a.so","roles":"server","modules":[]}
    ));
}

test "plugin manifest: an id with __ is refused" {
    try testing.expect(!valid_id("a__b"));
}

test "plugin manifest: a missing field refuses the package" {
    try testing.expectEqualStrings("refused", try refused_text(
        \\{"id":"a","version":"1","contract":1,"experimental":true,"runtime":"lua","entry":"a.lua"}
    ));
}
