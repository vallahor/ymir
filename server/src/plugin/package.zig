//! One installed package: its manifest, its entry read safely, and the loaded plugin. Every
//! path of the manifest stays inside the package and no part of it is a symbolic link, so a
//! package cannot make the server read or load a file outside it. The library of a native
//! package loads only after the manifest and the paths pass: loading can run its constructors.

const Package = @This();

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const manifest_module = @import("manifest.zig");
const descriptor_module = @import("descriptor.zig");
const Plugin = @import("invoke.zig");
const LuaPlugin = @import("lua_plugin.zig");
const NativePlugin = @import("native_plugin.zig");

/// Owns the manifest's strings.
arena: std.heap.ArenaAllocator,
manifest: manifest_module.Manifest,
runtime: Runtime,

pub const MANIFEST_NAME = "plugin.json";
/// The most bytes of a Lua entry or module.
pub const SOURCE_BYTES_MAX: u32 = 1 << 20;
/// The parts of one manifest path.
const PATH_PARTS_MAX: u32 = 32;

pub const Runtime = union(manifest_module.Runtime) {
    lua: LuaPlugin,
    native: NativePlugin,
};

/// Reads and loads the package in `dir`; `root` is its path (a native library opens by
/// path). On a refusal nothing stays open, and `diagnostics` gets the detail (texts in
/// `scratch` and `root`). The package must not move after a load.
pub fn load(
    package: *Package,
    gpa: Allocator,
    scratch: Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    root: []const u8,
    config: []const u8,
    harness: ?LuaPlugin.Harness,
    diagnostics: ?*Diagnostics,
) (LoadError || Allocator.Error)!void {
    if (builtin.os.tag == .windows) {
        // Fails closed: the reparse-safe traversal for Windows is not built yet.
        return error.WindowsUnsupported;
    }
    package.arena = .init(gpa);
    errdefer package.arena.deinit();
    const manifest = switch (try read_manifest(package.arena.allocator(), scratch, io, dir, root)) {
        .manifest => |read| read.manifest,
        .refused => |why| return refuse(diagnostics, .{ .manifest = why }, error.ManifestRefused),
    };
    package.manifest = manifest;
    // The manifest's strings go with the arena on a refusal; the detail keeps a copy.
    const entry = try scratch.dupe(u8, manifest.entry);
    switch (manifest.runtime) {
        .lua => {
            const source = try read_file(scratch, io, dir, entry, SOURCE_BYTES_MAX) orelse
                return refuse(diagnostics, .{
                    .root = root,
                    .entry = entry,
                }, error.EntryUnreadable);
            package.runtime = .{ .lua = undefined };
            var refused: LuaPlugin.Diagnostics = .{};
            package.runtime.lua.load(
                gpa,
                scratch,
                entry,
                source,
                config,
                harness,
                &refused,
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => |refusal| return refuse(diagnostics, .{ .lua = refused }, refusal),
            };
        },
        .native => {
            const path = try std.fs.path.join(scratch, &.{ root, entry });
            package.runtime = .{ .native = undefined };
            var refused: NativePlugin.Diagnostics = .{};
            package.runtime.native.load(
                gpa,
                scratch,
                path,
                config,
                &refused,
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => |refusal| return refuse(diagnostics, .{ .native = refused }, refusal),
            };
        },
    }
    assert((package.runtime == .lua) == (manifest.runtime == .lua));
}

pub fn deinit(package: *Package) void {
    switch (package.runtime) {
        .lua => |*lua| lua.deinit(),
        .native => |*native| native.deinit(),
    }
    package.arena.deinit();
    package.* = undefined;
}

pub fn as_plugin(package: *Package) Plugin {
    return switch (package.runtime) {
        .lua => |*lua| lua.as_plugin(),
        .native => |*native| native.as_plugin(),
    };
}

/// Why a package does not load.
pub const LoadError = error{ WindowsUnsupported, ManifestRefused, EntryUnreadable } ||
    LuaPlugin.LoadError || NativePlugin.LoadError;

/// The detail of a refused package.
pub const Diagnostics = struct {
    root: []const u8 = "",
    entry: []const u8 = "",
    /// The refusal line of the manifest.
    manifest: []const u8 = "",
    lua: LuaPlugin.Diagnostics = .{},
    native: NativePlugin.Diagnostics = .{},
};

/// The refusal line of `err`, in `arena`.
pub fn describe(
    arena: Allocator,
    err: LoadError,
    diagnostics: Diagnostics,
) Allocator.Error![]const u8 {
    const d = diagnostics;
    return switch (err) {
        error.WindowsUnsupported => "plugin packages do not load on Windows yet",
        error.ManifestRefused => d.manifest,
        error.EntryUnreadable => arena.print(
            "{s}: entry {s} is not readable or over 1 MiB",
            .{ d.root, d.entry },
        ),
        error.EntryTooLarge,
        error.EntryParse,
        error.RemovedGlobal,
        error.NodesMax,
        error.InstsMax,
        => |lua_error| LuaPlugin.describe(
            arena,
            lua_error,
            d.lua,
        ),
        else => |native_error| NativePlugin.describe(arena, native_error, d.native),
    };
}

fn refuse(diagnostics: ?*Diagnostics, detail: Diagnostics, err: LoadError) LoadError {
    if (diagnostics) |out| out.* = detail;
    return err;
}

/// A manifest whose paths passed, with its text; or why the package is refused.
pub const Read = union(enum) {
    manifest: struct { text: []const u8, manifest: manifest_module.Manifest },
    refused: []const u8,
};

/// Reads the manifest in `dir` and checks every path of it; runs no plugin code. The
/// manifest's strings live in `arena`; a refusal in `scratch`.
pub fn read_manifest(
    arena: Allocator,
    scratch: Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    root: []const u8,
) Allocator.Error!Read {
    const text = try read_file(
        scratch,
        io,
        dir,
        MANIFEST_NAME,
        manifest_module.MANIFEST_BYTES_MAX,
    ) orelse
        return .{ .refused = try scratch.print("{s}: no readable " ++ MANIFEST_NAME ++
            " of at most 64 KiB", .{root}) };
    const manifest = switch (try manifest_module.parse(arena, text)) {
        .manifest => |manifest| manifest,
        .refused => |why| return .{ .refused = try scratch.print("{s}: {s}", .{ root, why }) },
    };
    assert(text.len <= manifest_module.MANIFEST_BYTES_MAX + 1);
    var part: []const u8 = "";
    check_path(io, dir, manifest.entry, &part) catch |err| {
        return .{ .refused = try scratch.print(
            "{s}: entry {s}: {s}",
            .{ root, manifest.entry, try describe_path(scratch, err, part) },
        ) };
    };
    for (manifest.modules) |module| {
        check_path(io, dir, module, &part) catch |err| {
            return .{ .refused = try scratch.print(
                "{s}: module {s}: {s}",
                .{ root, module, try describe_path(scratch, err, part) },
            ) };
        };
    }
    return .{ .manifest = .{ .text = text, .manifest = manifest } };
}

/// The registration: `register` with the input {}, then the descriptors. A failed call or a
/// bad descriptor refuses the whole package.
pub fn register(arena: Allocator, plugin: Plugin) Allocator.Error!descriptor_module.Parsed {
    const outcome = try plugin.invoke(arena, "register", "{}");
    if (outcome.is_error)
        return .{ .refused = try arena.print("register failed: {s}", .{outcome.text}) };
    return descriptor_module.parse_batch(arena, outcome.text);
}

/// The file at `path` in `dir`, or null when it does not open or is over `bytes_max`.
fn read_file(
    scratch: Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    path: []const u8,
    bytes_max: u32,
) Allocator.Error!?[]const u8 {
    return dir.readFileAlloc(io, path, scratch, .limited(bytes_max + 1)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
}

/// Why a path of the package may not be read.
const PathError = error{
    PathLeaves,
    PathPartsMax,
    PartMissing,
    PartLink,
    PathFolder,
    PartNotFolder,
    PartNotFile,
};

/// The refusal line of `err`; `part` is the part of the path it names.
fn describe_path(arena: Allocator, err: PathError, part: []const u8) Allocator.Error![]const u8 {
    return switch (err) {
        error.PathLeaves => "the path leaves the package",
        error.PathPartsMax => "the path has too many parts",
        error.PartMissing => arena.print("{s} does not exist", .{part}),
        error.PartLink => arena.print("{s} is a symbolic link", .{part}),
        error.PathFolder => "the path is a folder",
        error.PartNotFolder => arena.print("{s} is not a folder", .{part}),
        error.PartNotFile => arena.print("{s} is not a regular file", .{part}),
    };
}

/// Refuses a `path` that may not be read in the package: a part that escapes, a link, or no
/// regular file at the end. `part` gets the part a refusal names.
fn check_path(io: std.Io, dir: std.Io.Dir, path: []const u8, part: *[]const u8) PathError!void {
    if (!manifest_module.inside_package(path)) return error.PathLeaves;
    var parts: u32 = 0;
    var end: usize = 0;
    while (end < path.len) {
        if (parts == PATH_PARTS_MAX) return error.PathPartsMax;
        parts += 1;
        end = if (std.mem.findScalarPos(u8, path, end, '/')) |at| at else path.len;
        const last = end == path.len;
        part.* = path[0..end];
        const stat = dir.statFile(
            io,
            path[0..end],
            .{ .follow_symlinks = false },
        ) catch return error.PartMissing;
        switch (stat.kind) {
            .sym_link => return error.PartLink,
            .directory => if (last) return error.PathFolder,
            .file => if (!last) return error.PartNotFolder,
            else => return error.PartNotFile,
        }
        end += 1;
    }
    assert(parts <= PATH_PARTS_MAX);
    assert(part.*.len == path.len);
}

const testing = std.testing;

const LUA_MANIFEST = "{\"id\":\"hello\",\"version\":\"1\",\"contract\":1,\"experimental\":true," ++
    "\"runtime\":\"lua\",\"entry\":\"lib/plugin.lua\",\"roles\":\"server\"}";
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
    var refused: Diagnostics = .{};
    package.load(
        testing.allocator,
        scratch,
        testing.io,
        dir,
        ".",
        "{}",
        null,
        &refused,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => |refusal| return try describe(scratch, refusal, refused),
    };
    package.deinit();
    return null;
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
    try package.load(
        testing.allocator,
        arena.allocator(),
        testing.io,
        tmp.dir,
        ".",
        "{}",
        null,
        null,
    );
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
    const why = (try load_test(
        arena.allocator(),
        tmp.dir,
    )) orelse return error.TestUnexpectedResult;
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
    const why = (try load_test(
        arena.allocator(),
        tmp.dir,
    )) orelse return error.TestUnexpectedResult;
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
    const why = (try load_test(
        arena.allocator(),
        tmp.dir,
    )) orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.startsWith(u8, why, "lib/plugin.lua:1: io.open is not available"));
}

test "plugin package: a harness call during registration fails the registration" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try write_package(tmp.dir, LUA_MANIFEST);
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "lib/plugin.lua",
        .data = "return function() ymir.call('read', {path = 'a'}) return '[]' end",
    });
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var package: Package = undefined;
    try package.load(
        testing.allocator,
        arena.allocator(),
        testing.io,
        tmp.dir,
        ".",
        "{}",
        null,
        null,
    );
    defer package.deinit();
    try testing.expect((try register(arena.allocator(), package.as_plugin())) == .refused);
}
