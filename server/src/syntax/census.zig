//! The project's languages for the grammar offer: a bounded count of the file extensions of
//! the project's tracked files (`git ls-files`, else a walk; vendor and generated folders left
//! out), each mapped to its grammar through the one extension table of grammars.zig. The list
//! comes from git or the walk, never from the search index: an index opened here would watch
//! the project for the whole session. Each language found gets its
//! file count and its grammar's status: built in, installed in the store, pinned but not
//! installed, or no grammar known.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const grammars = @import("grammars.zig");
const Store = @import("installer.zig");
const Stop = @import("../search/stop.zig");
const glob_match = @import("../harness/project_notes.zig").glob_match;

/// The most files one census counts; the rest are not read.
pub const FILES_MAX: u32 = 20_000;
/// The longest one census runs (off the runner's thread).
pub const MS_MAX: u64 = 5_000;
/// The most languages one census keeps: every known grammar, then the unknown extensions with
/// the most files.
pub const LANGUAGES_MAX: u32 = 32;
/// Folders never counted, beside the `.gitattributes` patterns marked linguist-vendored or
/// linguist-generated.
const SKIPPED_FOLDERS = std.StaticStringMap(void).initComptime(.{
    .{".git"},             .{"vendor"},      .{"node_modules"}, .{"third_party"},
    .{"bower_components"}, .{"Pods"},        .{"dist"},         .{"build"},
    .{"target"},           .{"__pycache__"}, .{".venv"},        .{".ymir"},
});
/// The `.gitattributes` values that leave a pattern's files out.
const SKIPPED_ATTRIBUTES = std.StaticStringMap(void).initComptime(.{
    .{"linguist-vendored"},      .{"linguist-generated"},
    .{"linguist-vendored=true"}, .{"linguist-generated=true"},
});
/// The bytes of `git ls-files` output read at most; a longer list goes to the walk.
const GIT_OUTPUT_BYTES_MAX: usize = 64 << 20;
/// The bytes of `.gitattributes` read at most.
const ATTRIBUTES_BYTES_MAX: usize = 1 << 20;
/// The skip patterns of `.gitattributes` kept at most.
const ATTRIBUTE_PATTERNS_MAX: u32 = 1024;
/// The folders the walk opens at most.
const WALK_FOLDERS_MAX: u32 = 20_000;
/// The folder entries the walk reads at most.
const WALK_ENTRIES_MAX: u32 = 200_000;
/// Files between two stop checks.
const STOP_EVERY: u32 = 256;

comptime {
    assert(LANGUAGES_MAX >=
        std.enums.values(grammars.Builtin).len + std.enums.values(grammars.Download).len);
    assert(WALK_ENTRIES_MAX >= FILES_MAX);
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

pub const Error = std.mem.Allocator.Error || Stop.Error;

/// The census of the project at `root`. `stop` ends it (a deadline of MS_MAX is the
/// caller's). `store` null: no grammar counts as installed.
pub fn take(
    arena: std.mem.Allocator,
    io: Io,
    stop: Stop,
    root: []const u8,
    store: ?*Store,
) Error!Census {
    assert(root.len > 0);
    try stop.check();
    const listed = try listed_files(arena, io, stop, root);
    var census = try count(arena, listed.paths);
    if (listed.truncated) census.truncated = true;
    if (store) |grammar_store| classify(census.languages, grammar_store);
    return census;
}

const Listed = struct {
    /// Relative to the root, with `/` between the folders.
    paths: [][]const u8,
    /// More files were there than FILES_MAX (or the walk's limits).
    truncated: bool,
};

/// The files the census counts: the tracked files from `git ls-files`, else a walk; at most
/// FILES_MAX before the skips. A file in a skipped folder or under a skip pattern of
/// `.gitattributes`, and a path that is not a regular file, are left out.
fn listed_files(arena: std.mem.Allocator, io: Io, stop: Stop, root: []const u8) Error!Listed {
    var listed = try git_files(arena, io, stop, root) orelse try walk_files(arena, io, stop, root);
    const patterns = try attribute_skips(arena, io, root);
    var dir = Io.Dir.cwd().openDir(io, root, .{}) catch {
        return .{ .paths = &.{}, .truncated = listed.truncated };
    };
    defer dir.close(io);
    var kept: usize = 0;
    for (listed.paths, 0..) |path, index| {
        if (index % STOP_EVERY == 0) try stop.check();
        if (skipped(path, patterns)) continue;
        // Links are followed; a deleted tracked file or a submodule is left out.
        const stat = dir.statFile(io, path, .{}) catch continue;
        if (stat.kind != .file) continue;
        listed.paths[kept] = path;
        kept += 1;
    }
    listed.paths = listed.paths[0..kept];
    return listed;
}

/// The tracked files of `root` from `git -C root ls-files -z`; null: git failed.
fn git_files(arena: std.mem.Allocator, io: Io, stop: Stop, root: []const u8) Error!?Listed {
    const timeout: Io.Timeout = .{ .duration = .{
        .raw = .fromMilliseconds(@intCast(stop.left_ms(MS_MAX))),
        .clock = .awake,
    } };
    const result = std.process.run(arena, io, .{
        .argv = &.{ "git", "-C", root, "ls-files", "-z" },
        .stdout_limit = .limited(GIT_OUTPUT_BYTES_MAX),
        .stderr_limit = .limited(GIT_OUTPUT_BYTES_MAX),
        .timeout = timeout.toDeadline(io),
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (!result.term.success()) return null;
    var paths: std.ArrayList([]const u8) = .empty;
    var names = std.mem.splitScalar(u8, result.stdout, 0);
    while (names.next()) |name| {
        if (name.len == 0) continue;
        if (paths.items.len >= FILES_MAX) return .{ .paths = paths.items, .truncated = true };
        try paths.append(arena, name);
    }
    return .{ .paths = paths.items, .truncated = false };
}

/// The regular files under `root`, outside hidden and skipped folders; at most FILES_MAX.
fn walk_files(arena: std.mem.Allocator, io: Io, stop: Stop, root: []const u8) Error!Listed {
    var paths: std.ArrayList([]const u8) = .empty;
    var folders: std.ArrayList([]const u8) = .empty;
    try folders.append(arena, "");
    var queued: u32 = 1;
    var entries_read: u32 = 0;
    var truncated = false;
    while (folders.pop()) |folder| {
        try stop.check();
        const full = if (folder.len == 0) root else try std.fs.path.join(arena, &.{ root, folder });
        var dir = Io.Dir.cwd().openDir(io, full, .{ .iterate = true }) catch continue;
        defer dir.close(io);
        var entries = dir.iterate();
        while (entries.next(io) catch null) |entry| {
            entries_read += 1;
            if (paths.items.len >= FILES_MAX or entries_read > WALK_ENTRIES_MAX) {
                return .{ .paths = paths.items, .truncated = true };
            }
            switch (entry.kind) {
                .directory => {
                    if (SKIPPED_FOLDERS.has(entry.name)) continue;
                    if (std.mem.startsWith(u8, entry.name, ".")) continue;
                    if (queued >= WALK_FOLDERS_MAX) {
                        truncated = true;
                        continue;
                    }
                    queued += 1;
                    try folders.append(arena, try join_relative(arena, folder, entry.name));
                },
                .file => try paths.append(arena, try join_relative(arena, folder, entry.name)),
                else => {},
            }
        }
    }
    return .{ .paths = paths.items, .truncated = truncated };
}

fn join_relative(
    arena: std.mem.Allocator,
    folder: []const u8,
    name: []const u8,
) error{OutOfMemory}![]const u8 {
    if (folder.len == 0) return arena.dupe(u8, name);
    return std.mem.concat(arena, u8, &.{ folder, "/", name });
}

/// The patterns of `root`'s `.gitattributes` marked linguist-vendored or linguist-generated
/// (not `-linguist-…` nor `=false`).
fn attribute_skips(
    arena: std.mem.Allocator,
    io: Io,
    root: []const u8,
) error{OutOfMemory}![]const []const u8 {
    const path = try std.fs.path.join(arena, &.{ root, ".gitattributes" });
    const data = Io.Dir.cwd().readFileAlloc(
        io,
        path,
        arena,
        .limited(ATTRIBUTES_BYTES_MAX),
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return &.{},
    };
    var patterns: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        if (patterns.items.len >= ATTRIBUTE_PATTERNS_MAX) break;
        var words = std.mem.tokenizeAny(u8, line, " \t\r\x0b\x0c");
        const pattern = words.next() orelse continue;
        if (std.mem.startsWith(u8, pattern, "#")) continue;
        while (words.next()) |word| {
            if (!SKIPPED_ATTRIBUTES.has(word)) continue;
            try patterns.append(arena, pattern);
            break;
        }
    }
    return patterns.items;
}

/// Whether a file is in a skipped folder or matches a skip pattern: `dir/**` and `dir/`
/// take the folder, a pattern with `/` matches the path, else the file name.
fn skipped(path: []const u8, patterns: []const []const u8) bool {
    const slash = std.mem.findScalarLast(u8, path, '/');
    if (slash) |end| {
        var parts = std.mem.splitScalar(u8, path[0..end], '/');
        while (parts.next()) |part| {
            if (SKIPPED_FOLDERS.has(part)) return true;
        }
    }
    const name = if (slash) |end| path[end + 1 ..] else path;
    for (patterns) |raw| {
        const pattern = std.mem.cutPrefix(u8, raw, "/") orelse raw;
        if (std.mem.endsWith(u8, pattern, "/**") or std.mem.endsWith(u8, pattern, "/")) {
            const no_stars = std.mem.cutSuffix(u8, pattern, "**") orelse pattern;
            const folder = std.mem.cutSuffix(u8, no_stars, "/") orelse no_stars;
            if (path.len > folder.len and std.mem.startsWith(u8, path, folder) and
                path[folder.len] == '/') return true;
            continue;
        }
        if (std.mem.findScalar(u8, pattern, '/') != null) {
            if (glob_match(pattern, path)) return true;
        } else if (glob_match(pattern, name)) return true;
    }
    return false;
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
    // A repository: the tracked files are counted; the .gitignore keeps out/ untracked.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".gitignore", .data = "out/\n" });
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    try git_in(arena, root, &.{ "init", "-q" });
    try git_in(arena, root, &.{ "add", "-A" });
    const census = try take(arena, testing.io, .{ .io = testing.io }, root, null);
    try testing.expect(!census.truncated);
    // The ignored folder is not counted; the tracked hidden folder is; README has no extension.
    const zig = find(census, "zig").?;
    try testing.expectEqual(Status.builtin, zig.status);
    try testing.expectEqual(@as(u32, 4), zig.files);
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

/// Runs git in `root` for a test fixture.
fn git_in(arena: std.mem.Allocator, root: []const u8, args: []const []const u8) !void {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ "git", "-C", root });
    try argv.appendSlice(arena, args);
    const result = try std.process.run(arena, testing.io, .{ .argv = argv.items });
    if (!result.term.success()) return error.TestGitFailed;
}

test "census: tracked files are counted; vendor, generated and untracked files are not" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const files = [_][]const u8{
        "a.zig",       "b.zig",         "src/c.zig",     "vendor/v.zig", "gen/g.zig",
        ".hide/h.zig", "build/out.zig", "untracked.zig", "one.lua",
    };
    for (files) |path| {
        if (std.fs.path.dirname(path)) |parent| try tmp.dir.createDirPath(testing.io, parent);
        try tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = "x\n" });
    }
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = ".gitattributes",
        .data = "gen/** linguist-generated\n",
    });
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    try git_in(arena, root, &.{ "init", "-q" });
    try git_in(arena, root, &.{
        "add",   "a.zig",   "b.zig",          "src", "vendor", "gen", ".hide",
        "build", "one.lua", ".gitattributes",
    });
    const census = try take(arena, testing.io, .{ .io = testing.io }, root, null);
    try testing.expect(!census.truncated);
    // a, b, src/c and the hidden tracked one; not vendor/, gen/, build/ or the untracked one.
    const zig = find(census, "zig") orelse return error.TestExpectedLanguage;
    try testing.expectEqual(@as(u32, 4), zig.files);
    const lua = find(census, "lua") orelse return error.TestExpectedLanguage;
    try testing.expectEqual(@as(u32, 1), lua.files);
    const attributes = find(census, "gitattributes") orelse return error.TestExpectedLanguage;
    try testing.expectEqual(@as(u32, 1), attributes.files);
    try testing.expectEqual(@as(usize, 3), census.languages.len);
    try testing.expectEqual(@as(u32, 6), census.files);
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
    const passed: Stop = .{
        .io = testing.io,
        .deadline = .fromNow(testing.io, .{ .raw = .fromMilliseconds(-1), .clock = .awake }),
    };
    try testing.expectError(error.Timeout, take(arena, testing.io, passed, "/", null));
}
