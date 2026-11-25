//! The project's languages for the grammar offer: a bounded count of the file extensions of
//! the project (the search backend's list, else the walk, with the ignore rules), each mapped to
//! its grammar through the one extension table of grammars.zig. Each language found gets its
//! file count and its grammar's status: built in, installed in the store, pinned but not
//! installed, or no grammar known.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const grammars = @import("grammars.zig");
const Store = @import("installer.zig");
const harness_files = @import("../harness/files.zig");
const backends = @import("../search/backends.zig");

/// The most files one census counts; the rest are not read.
pub const FILES_MAX: u32 = 20_000;
/// The longest one census runs (off the runner's thread).
pub const MS_MAX: u64 = 5_000;
/// The most languages one census keeps: every known grammar, then the unknown extensions with
/// the most files.
pub const LANGUAGES_MAX: u32 = 32;

comptime {
    assert(LANGUAGES_MAX >=
        std.enums.values(grammars.Builtin).len + std.enums.values(grammars.Download).len);
    assert(FILES_MAX <= harness_files.WALK_FILES_MAX);
}

/// The grammar of a language. Each tag is its wire name.
pub const Status = enum {
    /// Compiled into the binary.
    builtin,
    /// In the store: a pinned grammar's library, or the user's own grammar (`<id>/local/`).
    installed,
    /// Pinned (it can be installed) but not in the store.
    missing,
    /// No grammar is known for the extension.
    unknown,
};

pub const Language = struct {
    /// The grammar id; for an unknown grammar, the extension (lower case).
    name: []const u8,
    status: Status,
    /// The files of the project with its extensions.
    files: u32,
    /// A pinned grammar: the version an install gets; else "".
    version: []const u8 = "",
    /// A pinned grammar: the bytes an install downloads; else 0.
    bytes: u32 = 0,
};

pub const Census = struct {
    /// Known grammars first, then by file count (most first), then by name.
    languages: []Language,
    /// The files counted.
    files: u32,
    /// Not every file of the project was counted (FILES_MAX or the list's own limit).
    truncated: bool,
};

pub const Error = backends.Error;

/// The census of the project at `root`. `search.stop` ends it (a deadline of MS_MAX is the
/// caller's). `store` null: no grammar counts as installed.
pub fn take(
    arena: std.mem.Allocator,
    io: Io,
    search: harness_files.Search,
    root: []const u8,
    store: ?*Store,
) Error!Census {
    assert(root.len > 0);
    const listed = try harness_files.listed_files(arena, io, search, root);
    var census = try count(arena, listed.files.items);
    if (listed.truncated) census.truncated = true;
    if (store) |grammar_store| classify(census.languages, grammar_store);
    return census;
}

/// The languages of `paths` (at most FILES_MAX of them), with the status their grammar has
/// with no store: built in, pinned and missing, or unknown.
pub fn count(arena: std.mem.Allocator, paths: []const []const u8) error{OutOfMemory}!Census {
    const counted: u32 = @intCast(@min(paths.len, FILES_MAX));
    var names: std.StringArrayHashMapUnmanaged(u32) = .empty;
    for (paths[0..counted]) |path| {
        var buffer: [grammars.EXTENSION_BYTES_MAX]u8 = undefined;
        const name = if (grammars.known_of_path(path)) |known| grammars.id_of(known) else name: {
            const extension = grammars.extension_of(path);
            if (extension.len == 0 or extension.len > grammars.EXTENSION_BYTES_MAX) continue;
            break :name std.ascii.lowerString(&buffer, extension);
        };
        const entry = try names.getOrPut(arena, name);
        if (!entry.found_existing) {
            entry.key_ptr.* = try arena.dupe(u8, name);
            entry.value_ptr.* = 0;
        }
        entry.value_ptr.* += 1;
    }
    const languages = try arena.alloc(Language, names.count());
    for (names.keys(), names.values(), languages) |name, files, *language| {
        language.* = .{ .name = name, .status = .unknown, .files = files };
        const known = grammars.known_of_id(name) orelse continue;
        switch (known) {
            .builtin => language.status = .builtin,
            .download => |download| {
                const entry = grammars.DOWNLOADS.get(download);
                language.* = .{
                    .name = name,
                    .status = .missing,
                    .files = files,
                    .version = entry.rev,
                    .bytes = entry.bytes,
                };
            },
        }
    }
    std.mem.sort(Language, languages, {}, before);
    return .{
        .languages = languages[0..@min(languages.len, LANGUAGES_MAX)],
        .files = counted,
        .truncated = paths.len > counted,
    };
}

/// The store's grammars: a pinned grammar whose library is there (with an outline query or
/// not), or a user grammar for the extension, counts as installed. A built-in grammar stays
/// built in.
pub fn classify(languages: []Language, store: *Store) void {
    for (languages) |*language| {
        switch (language.status) {
            .builtin, .installed => {},
            .missing => {
                const download = grammars.known_of_id(language.name).?.download;
                const first_extension = grammars.DOWNLOADS.get(download).extensions[0];
                if (store.has_installed(first_extension) or store.has_library(download)) {
                    language.status = .installed;
                }
            },
            .unknown => if (store.has_installed(language.name)) {
                language.status = .installed;
            },
        }
    }
}

/// Whether a language has files and a grammar that can be installed but is not.
pub fn has_missing(languages: []const Language) bool {
    for (languages) |language| {
        if (language.status == .missing and language.files > 0) return true;
    }
    return false;
}

fn before(_: void, a: Language, b: Language) bool {
    const a_known = a.status != .unknown;
    const b_known = b.status != .unknown;
    if (a_known != b_known) return a_known;
    if (a.files != b.files) return a.files > b.files;
    return std.mem.order(u8, a.name, b.name) == .lt;
}

const testing = std.testing;

fn find(census: Census, name: []const u8) ?Language {
    for (census.languages) |language| {
        if (std.mem.eql(u8, language.name, name)) return language;
    }
    return null;
}

test "census: a fixture tree of Zig, Lua, Python and an unknown extension, with the ignore rules" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const files = [_][]const u8{
        "build.zig",
        "src/main.zig",
        "src/util.ZIG",
        "lua/init.lua",
        "tools/x.py",
        "notes.xyz",
        "README",
        "out/skip.zig",
        ".hidden/a.zig",
    };
    for (files) |path| {
        if (std.fs.path.dirname(path)) |parent| try tmp.dir.createDirPath(testing.io, parent);
        try tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = "x\n" });
    }
    // A repository: the .gitignore applies only inside one.
    try tmp.dir.createDirPath(testing.io, ".git");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".gitignore", .data = "out/\n" });
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const search: harness_files.Search = .{ .stop = .{ .io = testing.io } };
    const census = try take(arena, testing.io, search, root, null);
    try testing.expect(!census.truncated);
    // The ignored folder and the hidden folder are not counted; README has no extension.
    const zig = find(census, "zig").?;
    try testing.expectEqual(Status.builtin, zig.status);
    try testing.expectEqual(@as(u32, 3), zig.files);
    try testing.expectEqual(Status.builtin, find(census, "lua").?.status);
    const python = find(census, "python").?;
    try testing.expectEqual(Status.builtin, python.status);
    try testing.expectEqual(@as(u32, 1), python.files);
    const unknown = find(census, "xyz").?;
    try testing.expectEqual(Status.unknown, unknown.status);
    // Known grammars first, the most files first; the unknown extension last.
    try testing.expectEqualStrings("zig", census.languages[0].name);
    try testing.expectEqualStrings("xyz", census.languages[census.languages.len - 1].name);
    try testing.expect(!has_missing(census.languages));
    try testing.expectEqual(@as(?Language, null), find(census, "README"));
}

test "census: a project with a swift file gets the grammar offer; built-in languages get none" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const offered = try count(arena, &.{ "src/main.zig", "Package.swift" });
    const swift = find(offered, "swift") orelse return error.TestExpectedLanguage;
    try testing.expectEqual(Status.missing, swift.status);
    try testing.expectEqual(@as(u32, 1), swift.files);
    try testing.expectEqualStrings(grammars.DOWNLOADS.get(.swift).rev, swift.version);
    try testing.expectEqual(grammars.DOWNLOADS.get(.swift).bytes, swift.bytes);
    try testing.expect(has_missing(offered.languages));
    // Only built-in languages: no grammar to offer.
    const built_in = try count(arena, &.{ "src/main.zig", "a.py", "b.c", "c.json", "d.md" });
    try testing.expectEqual(@as(usize, 5), built_in.languages.len);
    for (built_in.languages) |language| try testing.expectEqual(Status.builtin, language.status);
    try testing.expect(!has_missing(built_in.languages));
}

test "census: the grammars built into the binary get no install offer" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const paths = [_][]const u8{
        "a.tsx",    "Cargo.toml", "b.html",         "c.css",      "Dockerfile",
        "Makefile", ".gitignore", ".gitattributes", ".gitconfig",
    };
    const names = [_][]const u8{
        "tsx",  "toml",      "html",          "css",       "dockerfile",
        "make", "gitignore", "gitattributes", "gitconfig",
    };
    const built_in = try count(arena, &paths);
    try testing.expectEqual(names.len, built_in.languages.len);
    for (names) |name| {
        const language = find(built_in, name) orelse return error.TestExpectedLanguage;
        try testing.expectEqual(Status.builtin, language.status);
    }
    try testing.expect(!has_missing(built_in.languages));
}

test "census: at most FILES_MAX files and LANGUAGES_MAX languages are counted" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const paths = try arena.alloc([]const u8, FILES_MAX + 10);
    for (paths, 0..) |*path, index| {
        path.* = try arena.print("f{d}.e{d}", .{ index, index % 100 });
    }
    const census = try count(arena, paths);
    try testing.expect(census.truncated);
    try testing.expectEqual(FILES_MAX, census.files);
    try testing.expectEqual(@as(usize, LANGUAGES_MAX), census.languages.len);
    // A stop that has passed ends the census.
    const passed: harness_files.Search = .{ .stop = .{
        .io = testing.io,
        .deadline = .fromNow(testing.io, .{ .raw = .fromMilliseconds(-1), .clock = .awake }),
    } };
    try testing.expectError(error.Timeout, take(arena, testing.io, passed, "/", null));
}
