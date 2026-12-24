//! The project's languages for the grammar offer: a bounded count of the file extensions of
//! the project's tracked files (`git ls-files`, else a walk; vendor and generated folders left
//! out), each mapped to its grammar through the one extension table of grammars.zig; a file
//! with no extension and no known name is mapped by its first bytes (a shebang or a
//! modeline). The list comes from git or the walk, never from the search index: an index
//! opened here would watch the project for the whole session. A language counts with
//! MIN_FILES files or 1 % of the bytes. Each language counted gets its file count and its
//! grammar's status: built in, installed in the store, pinned but not installed, or no
//! grammar known.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Io = std.Io;
const platform_paths = @import("../platform/paths.zig");
const grammars = @import("grammars.zig");
const Store = @import("installer.zig");
const ImportConfig = @import("import_config.zig").ImportConfig;
const DiskTree = @import("../scout/tree.zig").DiskTree;
const Stop = @import("../search/stop.zig");
const glob_match = @import("../platform/glob.zig").pattern_match;
/// The most files one census counts; the rest are not read.
pub const FILES_MAX: u32 = 20_000;
/// The longest one census runs (off the runner's thread).
pub const MS_MAX: u64 = 5_000;
/// The most languages one census keeps: every known grammar, then the unknown extensions with
/// the most files.
pub const LANGUAGES_MAX: u32 = 32;
/// A language with fewer files and under 1 % of the bytes is not counted.
pub const MIN_FILES: u32 = 3;
/// The most files with no known extension whose first bytes are read (shebang, modeline).
pub const HEADS_MAX: u32 = 2_000;
/// The first bytes of a file read for its shebang or modeline.
const HEAD_BYTES = 512;
/// The first lines of a file searched for a modeline.
const MODELINE_LINES_MAX: u32 = 5;
/// The longest modeline file type read; a longer one names no language.
const MODE_BYTES_MAX = 32;
/// The bytes `trim` removes, as a whitespace set.
const WHITESPACE = " \t\r\n\x0b\x0c";
/// A shebang's interpreter (also without its trailing version digits and dots) to its
/// language id: `#!/usr/bin/env lua5.4` is lua.
const SHEBANGS = std.StaticStringMap([]const u8).initComptime(.{
    .{ "lua", "lua" },       .{ "luajit", "lua" },         .{ "perl", "perl" },
    .{ "php", "php" },       .{ "ruby", "ruby" },          .{ "swift", "swift" },
    .{ "elixir", "elixir" }, .{ "runhaskell", "haskell" },
});
/// A modeline's file type (`vim: ft=X`, `-*- mode: X -*-`) to its language id.
const MODELINES = std.StaticStringMap([]const u8).initComptime(.{
    .{ "odin", "odin" },
    .{ "toml", "toml" },
    .{ "lua", "lua" },
    .{ "perl", "perl" },
    .{ "gitignore", "gitignore" },
    .{ "html", "html" },
    .{ "gitattributes", "gitattributes" },
    .{ "java", "java" },
    .{ "gitconfig", "gitconfig" },
    .{ "php", "php" },
    .{ "ruby", "ruby" },
    .{ "csharp", "csharp" },
    .{ "cs", "csharp" },
    .{ "kotlin", "kotlin" },
    .{ "swift", "swift" },
    .{ "zig", "zig" },
    .{ "go", "go" },
    .{ "rust", "rust" },
    .{ "cpp", "cpp" },
    .{ "c++", "cpp" },
    .{ "css", "css" },
    .{ "yaml", "yaml" },
    .{ "dockerfile", "dockerfile" },
    .{ "make", "make" },
    .{ "sql", "sql" },
    .{ "nix", "nix" },
    .{ "elixir", "elixir" },
    .{ "haskell", "haskell" },
    .{ "scala", "scala" },
});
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
    assert(HEADS_MAX <= FILES_MAX);
}

/// One file the census counts.
pub const File = struct {
    /// Relative to the root, with `/` between the folders.
    path: []const u8,
    bytes: u64 = 0,
    /// The language id its first bytes name, when its name and extension name none.
    head: ?[]const u8 = null,
};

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
    /// The user's own parser (`<id>/local/` in the store) reads it.
    local: bool = false,
    /// The user's own outline query (`<id>/local/queries/outline.scm`) gives its definitions.
    custom_outline: bool = false,
    /// An outline query (the product's or the user's own) gives its definitions.
    outline: bool = false,
    /// An import rule (the merged `imports.zon`) gives its imports.
    imports: bool = false,
};

pub const Census = struct {
    /// Known grammars first, then by file count (most first), then by name.
    languages: []Language,
    /// The files counted.
    files: u32,
    /// Not every file of the project was counted (FILES_MAX or the list's own limit).
    truncated: bool,
    /// The merged import rules of the project; null: the defaults count.
    config: ?ImportConfig = null,
    /// The extensions of files that are not code: the defaults and the user's and the
    /// project's `non_code.zon` (`non_code_of`).
    non_code: []const []const u8 = NON_CODE_EXTENSIONS,

    /// Classifies the languages again and reads the store's user facts again: an install, a
    /// new user grammar, or a custom outline that a load found invalid since the census.
    pub fn refresh(census: *Census, store: ?*Store) void {
        const config = if (census.config) |*loaded| loaded else null;
        if (store) |grammar_store| {
            grammar_store.mutex.lockUncancelable(grammar_store.io);
            defer grammar_store.mutex.unlock(grammar_store.io);
            classify_locked(census.languages, grammar_store);
            mark_forms_locked(census.languages, grammar_store, config);
        } else {
            mark_forms_locked(census.languages, null, config);
        }
    }

    /// Same as `refresh`, skipping the store when an install currently holds `store.mutex`.
    /// Holds `store.mutex` across the whole refresh so no install can interleave.
    pub fn try_refresh(census: *Census, store: *Store) void {
        if (!store.mutex.tryLock()) return;
        defer store.mutex.unlock(store.io);
        const config = if (census.config) |*loaded| loaded else null;
        classify_locked(census.languages, store);
        mark_forms_locked(census.languages, store, config);
    }
};

/// Extensions of files that are not code (the embedded `non_code.zon`): never offered a
/// grammar. `<home>/.ymir/syntax/non_code.zon` and `<repo>/.ymir/syntax/non_code.zon` add more.
const NON_CODE_EXTENSIONS: []const []const u8 = @import("non_code.zon");
/// The largest `non_code.zon` override read; a larger one is ignored.
const NON_CODE_BYTES_MAX = 64 * 1024;

fn non_code(list: []const []const u8, name: []const u8) bool {
    for (list) |extension| {
        if (std.ascii.eqlIgnoreCase(extension, name)) return true;
    }
    return false;
}

/// The default extensions that are not code, with those of the user's (`home`) and the
/// project's (`root`) `.ymir/syntax/non_code.zon` added. A file that is missing, too large or
/// malformed adds nothing (as an `imports.zon` override). `home_override` null: the account
/// home (none in a test).
pub fn non_code_of(
    arena: std.mem.Allocator,
    io: Io,
    root: []const u8,
    home_override: ?[]const u8,
) error{OutOfMemory}![]const []const u8 {
    const home: ?[]const u8 = home_override orelse if (!builtin.is_test)
        platform_paths.account_home(arena) catch null
    else
        null;
    var list: std.ArrayList([]const u8) = .empty;
    try list.appendSlice(arena, NON_CODE_EXTENSIONS);
    for ([_]?[]const u8{ home, root }) |maybe_base| {
        const base = maybe_base orelse continue;
        if (try read_confined_non_code(io, arena, base)) |bytes| {
            try append_non_code_zon(arena, bytes, &list);
        }
    }
    return list.items;
}

fn append_non_code_zon(
    arena: std.mem.Allocator,
    bytes: []const u8,
    list: *std.ArrayList([]const u8),
) error{OutOfMemory}!void {
    const source = try arena.dupeSentinel(u8, bytes, 0);
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const added = std.zon.parse.fromSlice([]const []const u8, .{
        .gpa = arena,
        .arena = arena,
        .source = source,
        .diagnostics = &diagnostics,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseZon => return,
    };
    try list.appendSlice(arena, added);
}

fn path_confined_under(candidate: []const u8, parent: []const u8) bool {
    if (candidate.len <= parent.len) return false;
    if (!std.mem.startsWith(u8, candidate, parent)) return false;
    return candidate[parent.len] == '/' or candidate[parent.len] == '\\';
}

fn read_confined_non_code(
    io: Io,
    arena: std.mem.Allocator,
    base_root: []const u8,
) error{OutOfMemory}!?[]const u8 {
    if (base_root.len == 0) return null;
    var root_dir = Io.Dir.cwd().openDir(io, base_root, .{}) catch return null;
    defer root_dir.close(io);
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = root_dir.realPath(io, &root_buf) catch return null;
    const root_real = root_buf[0..root_len];

    var base_dir = root_dir.openDir(io, ".ymir/syntax", .{}) catch return null;
    defer base_dir.close(io);
    var base_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = base_dir.realPath(io, &base_buf) catch return null;
    const base_real = base_buf[0..base_len];
    if (!path_confined_under(base_real, root_real)) return null;

    var target_buf: [std.fs.max_path_bytes]u8 = undefined;
    const target_len = base_dir.realPathFile(io, "non_code.zon", &target_buf) catch return null;
    if (!path_confined_under(target_buf[0..target_len], base_real)) return null;

    const st = base_dir.statFile(io, "non_code.zon", .{}) catch return null;
    if (st.kind != .file) return null;

    const bytes = base_dir.readFileAlloc(
        io,
        "non_code.zon",
        arena,
        .limited(@as(usize, NON_CODE_BYTES_MAX) + 1),
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (bytes.len > NON_CODE_BYTES_MAX) return null;
    return bytes;
}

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
    var census = try count_files(arena, listed.files);
    if (listed.truncated) census.truncated = true;
    census.config = try import_config_of(arena, io, root);
    census.non_code = try non_code_of(arena, io, root, null);
    census.refresh(store);
    return census;
}

const Listed = struct {
    /// Relative to the root, with `/` between the folders.
    paths: [][]const u8,
    /// More files were there than FILES_MAX (or the walk's limits).
    truncated: bool,
};

const Kept = struct {
    files: []File,
    /// More files were there than FILES_MAX (or the walk's limits).
    truncated: bool,
};

/// The files the census counts: the tracked files from `git ls-files`, else a walk; at most
/// FILES_MAX before the skips. A file in a skipped folder or under a skip pattern of
/// `.gitattributes`, and a path that is not a regular file, are left out. A file with no known
/// name, no extension (or only a leading dot) gets the language of its first bytes, for at
/// most HEADS_MAX files.
fn listed_files(arena: std.mem.Allocator, io: Io, stop: Stop, root: []const u8) Error!Kept {
    const listed = try git_files(arena, io, stop, root) orelse
        try walk_files(arena, io, stop, root);
    const patterns = try attribute_skips(arena, io, root);
    var dir = Io.Dir.cwd().openDir(io, root, .{}) catch {
        return .{ .files = &.{}, .truncated = listed.truncated };
    };
    defer dir.close(io);
    const files = try arena.alloc(File, listed.paths.len);
    var kept: usize = 0;
    var heads: u32 = 0;
    for (listed.paths, 0..) |path, index| {
        if (index % STOP_EVERY == 0) try stop.check();
        if (skipped(path, patterns)) continue;
        // Links are followed; a deleted tracked file or a submodule is left out.
        const stat = dir.statFile(io, path, .{}) catch continue;
        if (stat.kind != .file) continue;
        files[kept] = .{ .path = path, .bytes = stat.size };
        if (grammars.known_of_path(path) == null and has_no_extension(path)) {
            if (heads < HEADS_MAX) {
                heads += 1;
                files[kept].head = head_language(io, dir, path);
            }
        }
        kept += 1;
    }
    return .{ .files = files[0..kept], .truncated = listed.truncated };
}

/// Whether the file name has no dot, or only a leading one (`.bashrc`).
fn has_no_extension(path: []const u8) bool {
    const name = if (std.mem.findScalarLast(u8, path, '/')) |end| path[end + 1 ..] else path;
    const dot = std.mem.findScalarLast(u8, name, '.') orelse return true;
    return dot == 0;
}

/// The language id that the first HEAD_BYTES of a file name; null: none, or no read.
fn head_language(io: Io, dir: Io.Dir, path: []const u8) ?[]const u8 {
    var file = dir.openFile(io, path, .{}) catch return null;
    defer file.close(io);
    var buffer: [HEAD_BYTES]u8 = undefined;
    const length = file.readPositional(io, &.{&buffer}, 0) catch return null;
    return language_of_head(buffer[0..length]);
}

/// The language id of a file's first bytes: its shebang's interpreter, else its modeline.
fn language_of_head(head: []const u8) ?[]const u8 {
    if (shebang(head)) |interpreter| {
        if (SHEBANGS.get(interpreter)) |id| return id;
        if (SHEBANGS.get(std.mem.trimEnd(u8, interpreter, "0123456789."))) |id| return id;
    }
    var buffer: [MODE_BYTES_MAX]u8 = undefined;
    const mode = modeline(head, &buffer) orelse return null;
    return MODELINES.get(mode);
}

/// The interpreter of a `#!` line: `#!/usr/bin/env -S python3 -u` is python3; null: none.
fn shebang(head: []const u8) ?[]const u8 {
    const rest = std.mem.cutPrefix(u8, head, "#!") orelse return null;
    const line = if (std.mem.findScalar(u8, rest, '\n')) |end| rest[0..end] else rest;
    var words = std.mem.tokenizeAny(u8, line, WHITESPACE);
    var index: u32 = 0;
    while (words.next()) |word| : (index += 1) {
        const cut = std.mem.findScalarLast(u8, word, '/');
        const name = if (cut) |end| word[end + 1 ..] else word;
        if (index == 0 and std.mem.eql(u8, name, "env")) continue;
        if (std.mem.startsWith(u8, name, "-")) continue;
        if (std.mem.findScalar(u8, name, '=') != null) continue;
        return if (name.len == 0) null else name;
    }
    return null;
}

/// The file type of a modeline in the first MODELINE_LINES_MAX lines, in lower case in
/// `buffer`: vim's `ft=X`, `filetype=X`, `syntax=X`, Emacs's `-*- mode: X -*-` or `-*- X -*-`.
/// The first modeline found answers; null: none.
fn modeline(head: []const u8, buffer: *[MODE_BYTES_MAX]u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, head, '\n');
    var line_count: u32 = 0;
    while (lines.next()) |raw_line| {
        line_count += 1;
        if (line_count > MODELINE_LINES_MAX) break;
        const line = std.mem.cutSuffix(u8, raw_line, "\r") orelse raw_line;
        if (std.mem.find(u8, line, "-*-")) |start| {
            var inner = line[start + 3 ..];
            if (std.mem.find(u8, inner, "-*-")) |end| inner = inner[0..end];
            inner = std.mem.trim(u8, inner, WHITESPACE);
            const has_colon = std.mem.findScalar(u8, inner, ':') != null;
            var parts = std.mem.splitScalar(u8, inner, ';');
            while (parts.next()) |raw_part| {
                const part = std.mem.trim(u8, raw_part, WHITESPACE);
                if (std.mem.findScalar(u8, part, ':')) |colon| {
                    const key = std.mem.trim(u8, part[0..colon], WHITESPACE);
                    if (std.ascii.eqlIgnoreCase(key, "mode")) {
                        return word_lower(part[colon + 1 ..], buffer);
                    }
                } else if (!has_colon) return word_lower(part, buffer);
            }
        }
        const vim = std.mem.find(u8, line, "vim:") != null or
            std.mem.find(u8, line, "vi:") != null or std.mem.find(u8, line, "ex:") != null;
        if (vim) {
            for ([_][]const u8{ "ft=", "filetype=", "syntax=" }) |key| {
                if (std.mem.find(u8, line, key)) |at| {
                    return word_lower(line[at + key.len ..], buffer);
                }
            }
        }
    }
    return null;
}

/// The leading word of `text` (letters, digits, `_`, `-`, `+`) in lower case; "" when it is
/// longer than the buffer (no language has so long a name).
fn word_lower(text: []const u8, buffer: *[MODE_BYTES_MAX]u8) []const u8 {
    const trimmed = std.mem.trim(u8, text, WHITESPACE);
    var end: usize = 0;
    while (end < trimmed.len) : (end += 1) {
        const byte = trimmed[end];
        const word = std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-' or byte == '+';
        if (!word) break;
    }
    if (end > buffer.len) return "";
    const out = buffer[0..end];
    std.ascii.lowerString(out, trimmed[0..end]);
    return out;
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
    if (!result.term.eql(.success)) return null;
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

/// The languages of `paths` (at most FILES_MAX of them, sizes unknown), with the status their
/// grammar has with no store: built in, pinned and missing, or unknown.
pub fn count(arena: std.mem.Allocator, paths: []const []const u8) error{OutOfMemory}!Census {
    const files = try arena.alloc(File, @min(paths.len, FILES_MAX + 1));
    for (files, paths[0..files.len]) |*file, path| file.* = .{ .path = path };
    var census = try count_files(arena, files);
    if (paths.len > files.len) census.truncated = true;
    return census;
}

/// The files and bytes of one language.
const Tally = struct { files: u32, bytes: u64 };

/// The languages of `files` (at most FILES_MAX of them): a file's name or extension, else its
/// first bytes. A language counts with MIN_FILES files or 1 % of the bytes of the files.
fn count_files(arena: std.mem.Allocator, files: []const File) error{OutOfMemory}!Census {
    const counted: u32 = @intCast(@min(files.len, FILES_MAX));
    var names: std.array_hash_map.String(Tally) = .empty;
    var total: u64 = 0;
    for (files[0..counted]) |file| {
        total += file.bytes;
        var buffer: [grammars.EXTENSION_BYTES_MAX]u8 = undefined;
        const name = if (grammars.known_of_path(file.path)) |known|
            grammars.id_of(known)
        else if (file.head) |id| id else name: {
            const extension = grammars.extension_of(file.path);
            if (extension.len == 0 or extension.len > grammars.EXTENSION_BYTES_MAX) continue;
            const ext_lower = buffer[0..extension.len];
            std.ascii.lowerString(ext_lower, extension);
            break :name ext_lower;
        };
        const entry = try names.getOrPut(arena, name);
        if (!entry.found_existing) {
            entry.key_ptr.* = try arena.dupe(u8, name);
            entry.value_ptr.* = .{ .files = 0, .bytes = 0 };
        }
        entry.value_ptr.files += 1;
        entry.value_ptr.bytes += file.bytes;
    }
    var kept: std.ArrayList(Language) = try .initCapacity(arena, names.count());
    for (names.keys(), names.values()) |name, tally| {
        if (tally.files < MIN_FILES and tally.bytes *| 100 < total) continue;
        const files_of = tally.files;
        kept.appendAssumeCapacity(.{ .name = name, .status = .unknown, .files = files_of });
        const language = &kept.items[kept.items.len - 1];
        const known = grammars.known_of_id(name) orelse continue;
        switch (known) {
            .builtin => language.status = .builtin,
            .download => |download| {
                const entry = grammars.DOWNLOADS.get(download);
                language.* = .{
                    .name = name,
                    .status = .missing,
                    .files = files_of,
                    .version = entry.rev,
                    .bytes = entry.bytes,
                };
            },
        }
    }
    const languages = kept.items;
    std.mem.sort(Language, languages, {}, before);
    return .{
        .languages = languages[0..@min(languages.len, LANGUAGES_MAX)],
        .files = counted,
        .truncated = files.len > counted,
    };
}

/// The store's grammars: a pinned grammar whose library is there (with an outline query or
/// not), or a user grammar for the extension, counts as installed. A built-in grammar stays
/// built in.
pub fn classify(languages: []Language, store: *Store) void {
    store.mutex.lockUncancelable(store.io);
    defer store.mutex.unlock(store.io);
    classify_locked(languages, store);
}

fn classify_locked(languages: []Language, store: *Store) void {
    for (languages) |*language| {
        // `.installed` is decided again: a slot that failed since then reads no file.
        switch (language.status) {
            .builtin => {},
            .installed, .missing, .unknown => {
                const known = grammars.known_of_id(language.name) orelse {
                    const installed = store.has_installed_locked(language.name);
                    language.status = if (installed) .installed else .unknown;
                    continue;
                };
                switch (known) {
                    .builtin => {},
                    .download => |download| {
                        const installed = download_installed_locked(store, download);
                        language.status = if (installed) .installed else .missing;
                    },
                }
            },
        }
    }
}

/// The import rules of the project at `root`: the defaults merged with the user's and the
/// project's `imports.zon`. Null: the folder did not open, so the defaults count.
pub fn import_config_of(arena: std.mem.Allocator, io: Io, root: []const u8) Error!?ImportConfig {
    var dir = Io.Dir.cwd().openDir(io, root, .{}) catch return null;
    defer dir.close(io);
    var disk: DiskTree = .{ .io = io, .root = dir };
    return try ImportConfig.load(io, arena, disk.tree(), null);
}

/// Marks what reads each language: the user's own parser and outline query (the store's
/// facts), an outline query, and an import rule (`config`; null: the default rules). The
/// grammar's name is the user's folder when a user grammar has the language, else its id.
pub fn mark_forms(languages: []Language, store: ?*Store, config: ?*const ImportConfig) void {
    if (store) |grammar_store| {
        grammar_store.mutex.lockUncancelable(grammar_store.io);
        defer grammar_store.mutex.unlock(grammar_store.io);
        mark_forms_locked(languages, grammar_store, config);
    } else {
        mark_forms_locked(languages, null, config);
    }
}

fn mark_forms_locked(languages: []Language, store: ?*Store, config: ?*const ImportConfig) void {
    for (languages) |*language| {
        var id = language.name;
        // A user grammar that failed or went away since the last call marks nothing.
        language.local = false;
        language.custom_outline = false;
        if (store) |grammar_store| {
            if (user_facts_of_locked(grammar_store, language.name)) |facts| {
                if (facts.parser or facts.custom_outline) id = facts.id;
                language.local = facts.parser;
                language.custom_outline = facts.custom_outline;
            }
        }
        const product_outline = if (grammars.known_of_id(id)) |known|
            grammars.outline_of(known).len > 0
        else
            false;
        language.outline = language.custom_outline or product_outline;
        const rule = if (config) |loaded| loaded.get(id) else ImportConfig.default_rule(id);
        language.imports = if (rule) |found| found.has_imports() else false;
    }
}

/// Whether the store reads a pinned grammar: by any extension of it, or by its library.
/// Caller holds `store.mutex`.
fn download_installed_locked(store: *Store, download: grammars.Download) bool {
    for (grammars.DOWNLOADS.get(download).extensions) |extension| {
        if (store.has_installed_locked(extension)) return true;
    }
    return store.has_library_locked(download);
}

/// The user grammar's facts for a language: by the census name of a language with no known
/// grammar, else by any extension of the grammar (a user `meta.json` may name only one).
/// Caller holds `store.mutex`.
fn user_facts_of_locked(store: *Store, name: []const u8) ?Store.UserFacts {
    const known = grammars.known_of_id(name) orelse return store.user_facts_locked(name);
    for (grammars.extensions_of(known)) |extension| {
        if (store.user_facts_locked(extension)) |facts| return facts;
    }
    return null;
}

/// The longest syntax capability line (`format_capabilities`).
pub const CAPABILITIES_BYTES_MAX: u32 = 320;
/// The bytes of " +NN" kept free at the end of each list: the count of the names left out.
const MORE_BYTES_MAX: u32 = 4;
const AST_HEADER = "AST: ";
const APPROXIMATE_HEADER = "approximate (no grammar; install under " ++
    "~/.ymir/grammars/<id>/local/ or use grep{}): ";
const NO_OUTLINE_HEADER = "no outline: ";
const NO_IMPORTS_HEADER = "no imports: ";
/// The end of each list in the line: each later list keeps room for its header and count.
const AST_END_MAX: u32 = 130;
const APPROXIMATE_END_MAX: u32 = 280;
const NO_OUTLINE_END_MAX: u32 = 302;

comptime {
    assert(LANGUAGES_MAX < 100);
    assert(AST_HEADER.len + MORE_BYTES_MAX <= AST_END_MAX);
    assert(AST_END_MAX + 2 + APPROXIMATE_HEADER.len + MORE_BYTES_MAX <= APPROXIMATE_END_MAX);
    assert(APPROXIMATE_END_MAX + 2 + NO_OUTLINE_HEADER.len + MORE_BYTES_MAX <=
        NO_OUTLINE_END_MAX);
    assert(NO_OUTLINE_END_MAX + 2 + NO_IMPORTS_HEADER.len + MORE_BYTES_MAX <=
        CAPABILITIES_BYTES_MAX);
}

/// The lists of the capability line, in the order of the line.
const List = enum {
    /// A grammar reads it: symbols{} gives the tree's definitions.
    ast,
    /// No grammar reads it: the line finder and grep{} give approximate rows.
    approximate,
    /// A grammar reads it, but no outline query gives its definitions.
    no_outline,
    /// A grammar and an outline read it, but no import rule gives its imports.
    no_imports,

    fn header(list: List) []const u8 {
        return switch (list) {
            .ast => AST_HEADER,
            .approximate => APPROXIMATE_HEADER,
            .no_outline => NO_OUTLINE_HEADER,
            .no_imports => NO_IMPORTS_HEADER,
        };
    }

    fn end(list: List) u32 {
        return switch (list) {
            .ast => AST_END_MAX,
            .approximate => APPROXIMATE_END_MAX,
            .no_outline => NO_OUTLINE_END_MAX,
            .no_imports => CAPABILITIES_BYTES_MAX,
        };
    }
};

/// The note after a language name in the line.
const Mark = enum {
    plain,
    local,
    custom_outline,
    local_custom_outline,
    pinned,

    fn text(mark: Mark) []const u8 {
        return switch (mark) {
            .plain => "",
            .local => "(local)",
            .custom_outline => "(custom outline)",
            .local_custom_outline => "(local, custom outline)",
            .pinned => "(pinned)",
        };
    }
};

/// The mark of a language in `list`; null: not in the list.
fn mark_of(language: Language, list: List, non_code_list: []const []const u8) ?Mark {
    const ast = switch (language.status) {
        .builtin, .installed => true,
        .missing, .unknown => false,
    };
    switch (list) {
        .ast => {
            if (!ast) return null;
            if (language.local and language.custom_outline) return .local_custom_outline;
            if (language.local) return .local;
            if (language.custom_outline) return .custom_outline;
            return .plain;
        },
        .approximate => return switch (language.status) {
            .builtin, .installed => null,
            .missing => .pinned,
            .unknown => if (non_code(non_code_list, language.name)) null else .plain,
        },
        .no_outline => return if (ast and !language.outline) .plain else null,
        .no_imports => return if (ast and language.outline and !language.imports) .plain else null,
    }
}

/// Whether a name may go in the system tail: an extension from a file name can hold any byte.
fn plain_name(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |byte| {
        const plain = std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-' or
            byte == '+' or byte == '#' or byte == '.';
        if (!plain) return false;
    }
    return true;
}

fn append(buffer: *[CAPABILITIES_BYTES_MAX]u8, length: *u32, text: []const u8) void {
    assert(length.* + text.len <= CAPABILITIES_BYTES_MAX);
    @memcpy(buffer[length.*..][0..text.len], text);
    length.* += @intCast(text.len);
}

/// One line on the syntax of the project for the system tail: the languages a grammar reads
/// (with the user's own parser and outline query marked), the languages read approximately
/// (no grammar installed), and the forms a grammar lacks. In the census order, at most
/// CAPABILITIES_BYTES_MAX bytes (a list that is cut ends with the count left out), and no path.
/// "": the census has no language.
pub fn format_capabilities(buffer: *[CAPABILITIES_BYTES_MAX]u8, census: Census) []const u8 {
    assert(census.languages.len <= LANGUAGES_MAX);
    var length: u32 = 0;
    for (std.enums.values(List)) |list| {
        var shown: u32 = 0;
        var left_out: u32 = 0;
        for (census.languages) |language| {
            if (!plain_name(language.name)) continue;
            const mark = mark_of(language, list, census.non_code) orelse continue;
            const lead: []const u8 = if (shown > 0) ", " else if (length > 0) "; " else "";
            const header = if (shown > 0) "" else list.header();
            const need = lead.len + header.len + language.name.len + mark.text().len;
            // After the first name left out, the list keeps the census order: no shorter name
            // of fewer files goes after it.
            if (left_out > 0 or length + need + MORE_BYTES_MAX > list.end()) {
                left_out += 1;
                continue;
            }
            append(buffer, &length, lead);
            append(buffer, &length, header);
            append(buffer, &length, language.name);
            append(buffer, &length, mark.text());
            shown += 1;
        }
        if (left_out > 0) {
            // Each list starts with room for its header and the count (the comptime asserts).
            if (shown == 0) {
                append(buffer, &length, if (length > 0) "; " else "");
                append(buffer, &length, list.header());
            }
            var more: [MORE_BYTES_MAX]u8 = undefined;
            const lead = if (shown > 0) " +" else "+";
            const tally = std.mem.print(&more, "{s}{d}", .{ lead, left_out }) catch unreachable;
            append(buffer, &length, tally);
        }
    }
    assert(length <= CAPABILITIES_BYTES_MAX);
    return buffer[0..length];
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
    if (!result.term.eql(.success)) return error.TestGitFailed;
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

test "census: a shebang script counts; a language under 3 files and 1 % of the bytes does not" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // Perl comments: the extension names the language, not the text.
    const long: [1800]u8 = @splat('#');
    const files = [_]struct { []const u8, []const u8 }{
        .{ "a.pl", &long },                                   .{ "b.pl", &long },
        .{ "src/c.pl", &long },                               .{ "vendor/v.pl", &long },
        .{ "gen/g.pl", &long },                               .{ "one.swift", "let x = 1\n" },
        .{ "tools/run", "#!/usr/bin/env perl\nprint 1;\n" },  .{ "x.kt", "val x = 1\n" },
        .{ "y.kt", "val y = 1\n" },                           .{ "z.kt", "val z = 1\n" },
        .{ ".gitattributes", "gen/** linguist-generated\n" },
    };
    for (files) |file| {
        if (std.fs.path.dirname(file[0])) |parent| try tmp.dir.createDirPath(testing.io, parent);
        try tmp.dir.writeFile(testing.io, .{ .sub_path = file[0], .data = file[1] });
    }
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "untracked.pl", .data = "print 2;\n" });
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    try git_in(arena, root, &.{ "init", "-q" });
    try git_in(arena, root, &.{
        "add",  "a.pl", "b.pl", "src",            "vendor", "gen", "tools", "one.swift",
        "x.kt", "y.kt", "z.kt", ".gitattributes",
    });
    const census = try take(arena, testing.io, .{ .io = testing.io }, root, null);
    try testing.expect(!census.truncated);
    // a, b, c and the shebang script; not vendor/, gen/ or the untracked one.
    const perl = find(census, "perl") orelse return error.TestExpectedLanguage;
    try testing.expectEqual(@as(u32, 4), perl.files);
    // Three small files: the file count is enough.
    const kotlin = find(census, "kotlin") orelse return error.TestExpectedLanguage;
    try testing.expectEqual(@as(u32, 3), kotlin.files);
    // One small file, under 1 % of the bytes: not counted.
    try testing.expectEqual(@as(?Language, null), find(census, "swift"));
    try testing.expectEqual(@as(?Language, null), find(census, "gitattributes"));
    try testing.expectEqual(@as(usize, 2), census.languages.len);
    try testing.expect(has_missing(census.languages));
}

test "census: a file with no extension gets the language of its shebang or modeline" {
    const Case = struct { head: []const u8, id: ?[]const u8 };
    const cases = [_]Case{
        .{ .head = "#!/usr/bin/env lua5.4\nprint(1)\n", .id = "lua" },
        .{ .head = "#!/usr/bin/env -S perl -w", .id = "perl" },
        .{ .head = "# vim: set ft=toml:\n", .id = "toml" },
        .{ .head = ";; -*- mode: ruby -*-\n", .id = "ruby" },
        .{ .head = "plain text\n", .id = null },
        // No shebang entry for python: nothing.
        .{ .head = "#!/usr/bin/env python3\nprint(1)\n", .id = null },
    };
    for (cases) |case| {
        const found = language_of_head(case.head);
        if (case.id) |id| {
            try testing.expectEqualStrings(id, found orelse return error.TestExpectedLanguage);
        } else try testing.expectEqual(@as(?[]const u8, null), found);
    }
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

test "census capabilities: built in, a local grammar, a custom outline, approximate and limited" {
    var languages = [_]Language{
        .{ .name = "zig", .status = .builtin, .files = 40, .outline = true, .imports = true },
        .{
            .name = "lua",
            .status = .builtin,
            .files = 9,
            .local = true,
            .custom_outline = true,
            .outline = true,
            .imports = true,
        },
        .{
            .name = "c",
            .status = .builtin,
            .files = 8,
            .custom_outline = true,
            .outline = true,
            .imports = true,
        },
        .{ .name = "bash", .status = .builtin, .files = 5 },
        .{ .name = "json", .status = .builtin, .files = 4, .outline = true },
        .{
            .name = "hs",
            .status = .installed,
            .files = 3,
            .local = true,
            .custom_outline = true,
            .outline = true,
        },
        .{ .name = "swift", .status = .missing, .files = 3 },
        .{ .name = "xyz", .status = .unknown, .files = 7 },
        .{ .name = "bad\nname", .status = .unknown, .files = 3 },
    };
    const census: Census = .{ .languages = &languages, .files = 82, .truncated = false };
    var buffer: [CAPABILITIES_BYTES_MAX]u8 = undefined;
    const line = format_capabilities(&buffer, census);
    try testing.expectEqualStrings(
        "AST: zig, lua(local, custom outline), c(custom outline), bash, json, " ++
            "hs(local, custom outline); approximate (no grammar; install under " ++
            "~/.ymir/grammars/<id>/local/ or use grep{}): swift(pinned), xyz; " ++
            "no outline: bash; no imports: json, hs",
        line,
    );
    var again: [CAPABILITIES_BYTES_MAX]u8 = undefined;
    try testing.expectEqualStrings(line, format_capabilities(&again, census));
}

test "census capabilities: no language gives no line" {
    const census: Census = .{ .languages = &.{}, .files = 0, .truncated = false };
    var buffer: [CAPABILITIES_BYTES_MAX]u8 = undefined;
    try testing.expectEqualStrings("", format_capabilities(&buffer, census));

    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const empty = try take(arena, testing.io, .{ .io = testing.io }, root, null);
    try testing.expectEqualStrings("", format_capabilities(&buffer, empty));
}

test "census capabilities: LANGUAGES_MAX long names stay in the bound with the count left out" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var languages: [LANGUAGES_MAX]Language = undefined;
    for (&languages, 0..) |*language, index| {
        const status: Status = if (index < LANGUAGES_MAX / 2) .builtin else .unknown;
        const name = if (status == .builtin)
            @tagName(std.enums.values(grammars.Builtin)[index])
        else
            try arena.print("extension{d:0>7}", .{index});
        language.* = .{ .name = name, .status = status, .files = 3, .local = index % 2 == 0 };
    }
    const census: Census = .{ .languages = &languages, .files = 96, .truncated = false };
    var buffer: [CAPABILITIES_BYTES_MAX]u8 = undefined;
    const line = format_capabilities(&buffer, census);
    try testing.expect(line.len <= CAPABILITIES_BYTES_MAX);
    try testing.expect(std.mem.startsWith(u8, line, "AST: lua(local), go, rust(local)"));
    try testing.expect(std.mem.find(u8, line, "; " ++ APPROXIMATE_HEADER) != null);
    try testing.expect(std.mem.count(u8, line, " +") >= 2);
}

test "census capabilities: a list with no room keeps its header and the count" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var languages: [LANGUAGES_MAX]Language = undefined;
    for (&languages, 0..) |*language, index| {
        const last = index + 1 == LANGUAGES_MAX;
        language.* = .{
            .name = try arena.print("language{d:0>8}", .{index}),
            .status = .installed,
            .files = 3,
            .outline = last,
        };
    }
    const census: Census = .{ .languages = &languages, .files = 96, .truncated = false };
    var buffer: [CAPABILITIES_BYTES_MAX]u8 = undefined;
    const line = format_capabilities(&buffer, census);
    try testing.expect(line.len <= CAPABILITIES_BYTES_MAX);
    try testing.expect(std.mem.endsWith(u8, line, " +22; no imports: +1"));
}

test "census capabilities: the outline and the import rules come from the data" {
    var languages = [_]Language{
        .{ .name = "zig", .status = .builtin, .files = 9 },
        .{ .name = "xyz", .status = .unknown, .files = 5 },
    };
    mark_forms(&languages, null, null);
    try testing.expect(languages[0].outline and languages[0].imports);
    try testing.expect(!languages[0].local and !languages[0].custom_outline);
    try testing.expect(!languages[1].outline and !languages[1].imports);
}

test "census capabilities: a list that is cut keeps the census order" {
    const long_a = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const long_b = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
    var languages = [_]Language{
        .{ .name = long_a, .status = .builtin, .files = 9 },
        .{ .name = long_b, .status = .builtin, .files = 8 },
        .{ .name = "cc", .status = .builtin, .files = 3 },
    };
    const census: Census = .{ .languages = &languages, .files = 20, .truncated = false };
    var buffer: [CAPABILITIES_BYTES_MAX]u8 = undefined;
    const line = format_capabilities(&buffer, census);
    try testing.expect(std.mem.startsWith(u8, line, "AST: " ++ long_a ++ " +2"));
    const ast = line[0 .. std.mem.findScalar(u8, line, ';') orelse line.len];
    try testing.expect(std.mem.find(u8, ast, "cc") == null);
}

test "census capabilities: files that are not code get no grammar offer" {
    var languages = [_]Language{
        .{ .name = "png", .status = .unknown, .files = 9 },
        .{ .name = "hs", .status = .unknown, .files = 5 },
        .{ .name = "LOCK", .status = .unknown, .files = 4 },
        .{ .name = "gleam", .status = .unknown, .files = 3 },
    };
    const census: Census = .{ .languages = &languages, .files = 21, .truncated = false };
    var buffer: [CAPABILITIES_BYTES_MAX]u8 = undefined;
    try testing.expectEqualStrings(
        APPROXIMATE_HEADER ++ "hs, gleam",
        format_capabilities(&buffer, census),
    );
}

test "census: a project non_code.zon adds extensions that get no grammar offer" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var project = testing.tmpDir(.{});
    defer project.cleanup();
    const root = try project.dir.realPathFileAlloc(testing.io, ".", arena);
    var languages = [_]Language{
        .{ .name = "hs", .status = .unknown, .files = 5 },
        .{ .name = "gleam", .status = .unknown, .files = 3 },
    };
    var census: Census = .{ .languages = &languages, .files = 8, .truncated = false };
    census.non_code = try non_code_of(arena, testing.io, root, null);
    var buffer: [CAPABILITIES_BYTES_MAX]u8 = undefined;
    try testing.expectEqualStrings(
        APPROXIMATE_HEADER ++ "hs, gleam",
        format_capabilities(&buffer, census),
    );
    try project.dir.createDirPath(testing.io, ".ymir/syntax");
    try project.dir.writeFile(testing.io, .{
        .sub_path = ".ymir/syntax/non_code.zon",
        .data = ".{ \"gleam\" }\n",
    });
    census.non_code = try non_code_of(arena, testing.io, root, null);
    const filtered = format_capabilities(&buffer, census);
    try testing.expectEqualStrings(APPROXIMATE_HEADER ++ "hs", filtered);
    // A malformed override adds nothing; the defaults stay.
    const malformed: Io.Dir.WriteFileOptions = .{
        .sub_path = ".ymir/syntax/non_code.zon",
        .data = "{",
    };
    try project.dir.writeFile(testing.io, malformed);
    census.non_code = try non_code_of(arena, testing.io, root, null);
    try testing.expectEqualStrings(
        APPROXIMATE_HEADER ++ "hs, gleam",
        format_capabilities(&buffer, census),
    );
    try testing.expect(non_code(census.non_code, "PNG"));
    // Home override works and a project symlink escaping the repo is ignored.
    var home = testing.tmpDir(.{});
    defer home.cleanup();
    const home_root = try home.dir.realPathFileAlloc(testing.io, ".", arena);
    try home.dir.createDirPath(testing.io, ".ymir/syntax");
    try home.dir.writeFile(testing.io, .{
        .sub_path = ".ymir/syntax/non_code.zon",
        .data = ".{ \"hs\" }\n",
    });
    const outside_path = try std.fs.path.join(arena, &.{ home_root, "outside.zon" });
    try home.dir.writeFile(testing.io, .{
        .sub_path = "outside.zon",
        .data = ".{ \"gleam\" }\n",
    });
    try project.dir.deleteFile(testing.io, ".ymir/syntax/non_code.zon");
    try project.dir.symLink(testing.io, outside_path, ".ymir/syntax/non_code.zon", .{});
    census.non_code = try non_code_of(arena, testing.io, root, home_root);
    try testing.expectEqualStrings(
        APPROXIMATE_HEADER ++ "gleam",
        format_capabilities(&buffer, census),
    );
}
