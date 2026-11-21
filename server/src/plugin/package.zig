//! One installed package: its manifest, its entry read safely, and the loaded plugin. Every
//! path of the manifest stays inside the package and no part of it is a symbolic link, so a
//! package cannot make the server read or load a file outside it. The library of a native
//! package loads only after the manifest and the paths pass: loading can run its constructors.
const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const manifest_module = @import("manifest.zig");
const descriptor_module = @import("descriptor.zig");
const invoke_module = @import("invoke.zig");
const lua_plugin = @import("lua_plugin.zig");
const native_plugin = @import("native_plugin.zig");

pub const MANIFEST_NAME = "plugin.json";
/// The most bytes of a Lua entry or module.
pub const SOURCE_BYTES_MAX: u32 = 1 << 20;
/// The parts of one manifest path.
const PATH_PARTS_MAX: u32 = 32;

pub const Runtime = union(manifest_module.Runtime) {
    lua: lua_plugin.LuaPlugin,
    native: native_plugin.NativePlugin,
};

pub const Package = struct {
    /// Owns the manifest's strings.
    arena: std.heap.ArenaAllocator,
    manifest: manifest_module.Manifest,
    runtime: Runtime,

    /// Reads and loads the package in `dir`; `root` is its path (a native library opens by
    /// path). Null when loaded; else the reason in `scratch`, and nothing stays open. The
    /// package must not move after a load.
    pub fn load(
        package: *Package,
        gpa: Allocator,
        scratch: Allocator,
        io: std.Io,
        dir: std.Io.Dir,
        root: []const u8,
        config: []const u8,
        harness: ?lua_plugin.Harness,
    ) Allocator.Error!?[]const u8 {
        if (builtin.os.tag == .windows) {
            // Fails closed: the reparse-safe traversal for Windows is not built yet.
            return "plugin packages do not load on Windows yet";
        }
        package.arena = .init(gpa);
        errdefer package.arena.deinit();
        const manifest = switch (try read_manifest(package.arena.allocator(), scratch, io, dir, root)) {
            .manifest => |read| read.manifest,
            .refused => |why| return try refuse(package, scratch, "{s}", .{why}),
        };
        package.manifest = manifest;
        switch (manifest.runtime) {
            .lua => {
                const source = try read_file(scratch, io, dir, manifest.entry, SOURCE_BYTES_MAX) orelse
                    return try refuse(package, scratch, "{s}: entry {s} is not readable or over 1 MiB", .{ root, manifest.entry });
                package.runtime = .{ .lua = undefined };
                if (try package.runtime.lua.load(gpa, scratch, manifest.entry, source, config, harness)) |why| {
                    return try refuse(package, scratch, "{s}", .{why});
                }
            },
            .native => {
                const path = try std.fs.path.join(scratch, &.{ root, manifest.entry });
                package.runtime = .{ .native = undefined };
                if (try package.runtime.native.load(gpa, scratch, path, config)) |why| {
                    return try refuse(package, scratch, "{s}", .{why});
                }
            },
        }
        return null;
    }

    pub fn deinit(package: *Package) void {
        switch (package.runtime) {
            .lua => |*lua| lua.deinit(),
            .native => |*native| native.deinit(),
        }
        package.arena.deinit();
        package.* = undefined;
    }

    pub fn as_plugin(package: *Package) invoke_module.Plugin {
        return switch (package.runtime) {
            .lua => |*lua| lua.as_plugin(),
            .native => |*native| native.as_plugin(),
        };
    }
};

/// A manifest whose paths passed, with its text; or why the package is refused.
pub const Read = union(enum) {
    manifest: struct { text: []const u8, manifest: manifest_module.Manifest },
    refused: []const u8,
};

/// Reads the manifest in `dir` and checks every path of it; runs no plugin code. The
/// manifest's strings live in `arena`; a refusal in `scratch`.
pub fn read_manifest(arena: Allocator, scratch: Allocator, io: std.Io, dir: std.Io.Dir, root: []const u8) Allocator.Error!Read {
    const text = try read_file(scratch, io, dir, MANIFEST_NAME, manifest_module.MANIFEST_BYTES_MAX) orelse
        return .{ .refused = try std.fmt.allocPrint(scratch, "{s}: no readable " ++ MANIFEST_NAME ++ " of at most 64 KiB", .{root}) };
    const manifest = switch (try manifest_module.parse(arena, text)) {
        .manifest => |manifest| manifest,
        .refused => |why| return .{ .refused = try std.fmt.allocPrint(scratch, "{s}: {s}", .{ root, why }) },
    };
    if (try path_refusal(scratch, io, dir, manifest.entry)) |why| {
        return .{ .refused = try std.fmt.allocPrint(scratch, "{s}: entry {s}: {s}", .{ root, manifest.entry, why }) };
    }
    for (manifest.modules) |module| {
        if (try path_refusal(scratch, io, dir, module)) |why| {
            return .{ .refused = try std.fmt.allocPrint(scratch, "{s}: module {s}: {s}", .{ root, module, why }) };
        }
    }
    return .{ .manifest = .{ .text = text, .manifest = manifest } };
}

fn refuse(package: *Package, scratch: Allocator, comptime format: []const u8, args: anytype) Allocator.Error![]const u8 {
    const why = try std.fmt.allocPrint(scratch, format, args);
    package.arena.deinit();
    return why;
}

/// The registration: `register` with the input {}, then the descriptors. A failed call or a
/// bad descriptor refuses the whole package.
pub fn register(arena: Allocator, plugin: invoke_module.Plugin) Allocator.Error!descriptor_module.Parsed {
    const outcome = try plugin.invoke(arena, "register", "{}");
    if (outcome.is_error) return .{ .refused = try std.fmt.allocPrint(arena, "register failed: {s}", .{outcome.text}) };
    return descriptor_module.parse_batch(arena, outcome.text);
}

/// The file at `path` in `dir`, or null when it does not open or is over `bytes_max`.
fn read_file(scratch: Allocator, io: std.Io, dir: std.Io.Dir, path: []const u8, bytes_max: u32) Allocator.Error!?[]const u8 {
    return dir.readFileAlloc(io, path, scratch, .limited(bytes_max + 1)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
}

/// Why `path` may not be read in the package: a part that escapes, a link, or no regular
/// file at the end. Null when it may.
fn path_refusal(scratch: Allocator, io: std.Io, dir: std.Io.Dir, path: []const u8) Allocator.Error!?[]const u8 {
    if (!manifest_module.inside_package(path)) return "the path leaves the package";
    var parts: u32 = 0;
    var end: usize = 0;
    while (end < path.len) {
        if (parts == PATH_PARTS_MAX) return "the path has too many parts";
        parts += 1;
        end = if (std.mem.findScalarPos(u8, path, end, '/')) |at| at else path.len;
        const last = end == path.len;
        const stat = dir.statFile(io, path[0..end], .{ .follow_symlinks = false }) catch
            return try std.fmt.allocPrint(scratch, "{s} does not exist", .{path[0..end]});
        switch (stat.kind) {
            .sym_link => return try std.fmt.allocPrint(scratch, "{s} is a symbolic link", .{path[0..end]}),
            .directory => if (last) return "the path is a folder",
            .file => if (!last) return try std.fmt.allocPrint(scratch, "{s} is not a folder", .{path[0..end]}),
            else => return try std.fmt.allocPrint(scratch, "{s} is not a regular file", .{path[0..end]}),
        }
        end += 1;
    }
    return null;
}

const testing = std.testing;

const LUA_MANIFEST = "{\"id\":\"hello\",\"version\":\"1\",\"contract\":1,\"experimental\":true,\"runtime\":\"lua\",\"entry\":\"lib/plugin.lua\",\"roles\":\"server\"}";
const LUA_ENTRY =
    \\return function(operation)
    \\  return ymir.json.encode(ymir.json.array({{kind = "tool", id = "greet", description = "Greets", input_schema = "{}"}}))
    \\end
;

fn write_package(dir: std.Io.Dir, manifest: []const u8) !void {
    try dir.writeFile(testing.io, .{ .sub_path = MANIFEST_NAME, .data = manifest });
    try dir.createDirPath(testing.io, "lib");
}

fn load_test(scratch: Allocator, dir: std.Io.Dir) !?[]const u8 {
    var package: Package = undefined;
    const why = try package.load(testing.allocator, scratch, testing.io, dir, ".", "{}", null);
    if (why == null) package.deinit();
    return why;
}

test "plugin package: a Lua package loads" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try write_package(tmp.dir, LUA_MANIFEST);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "lib/plugin.lua", .data = LUA_ENTRY });
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqual(@as(?[]const u8, null), try load_test(arena.allocator(), tmp.dir));
}

test "plugin package: a Lua package registers its descriptors" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try write_package(tmp.dir, LUA_MANIFEST);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "lib/plugin.lua", .data = LUA_ENTRY });
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var package: Package = undefined;
    _ = try package.load(testing.allocator, arena.allocator(), testing.io, tmp.dir, ".", "{}", null);
    defer package.deinit();
    const parsed = try register(arena.allocator(), package.as_plugin());
    try testing.expectEqualStrings("greet", parsed.descriptors[0].tool.id);
}

test "plugin package: an entry behind a symbolic link is refused" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try write_package(tmp.dir, LUA_MANIFEST);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "outside.lua", .data = LUA_ENTRY });
    try tmp.dir.symLink(testing.io, "../outside.lua", "lib/plugin.lua", .{});
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const why = (try load_test(arena.allocator(), tmp.dir)) orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.endsWith(u8, why, "lib/plugin.lua is a symbolic link"));
}

test "plugin package: a folder behind a symbolic link is refused" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = MANIFEST_NAME, .data = LUA_MANIFEST });
    try tmp.dir.createDirPath(testing.io, "real");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "real/plugin.lua", .data = LUA_ENTRY });
    try tmp.dir.symLink(testing.io, "real", "lib", .{ .is_directory = true });
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const why = (try load_test(arena.allocator(), tmp.dir)) orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.endsWith(u8, why, "lib is a symbolic link"));
}

test "plugin package: a missing manifest refuses the package" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expect(try load_test(arena.allocator(), tmp.dir) != null);
}

test "plugin package: a missing entry refuses the package" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try write_package(tmp.dir, LUA_MANIFEST);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expect(try load_test(arena.allocator(), tmp.dir) != null);
}

test "plugin package: a Lua entry that uses io refuses the package" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try write_package(tmp.dir, LUA_MANIFEST);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "lib/plugin.lua", .data = "return io.open" });
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const why = (try load_test(arena.allocator(), tmp.dir)) orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.startsWith(u8, why, "lib/plugin.lua:1: io.open is not available"));
}

test "plugin package: a harness call during registration fails the registration" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try write_package(tmp.dir, LUA_MANIFEST);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "lib/plugin.lua", .data = "return function() ymir.call('read', {path = 'a'}) return '[]' end" });
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var package: Package = undefined;
    _ = try package.load(testing.allocator, arena.allocator(), testing.io, tmp.dir, ".", "{}", null);
    defer package.deinit();
    try testing.expect((try register(arena.allocator(), package.as_plugin())) == .refused);
}
