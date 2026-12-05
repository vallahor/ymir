//! Discover read-only library folders and resolve their logical tool paths.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const paths = @import("../platform/paths.zig");
const confine = @import("../search/confine.zig");
const glob_match = @import("../policy/rules.zig").glob_match;
const catalog = @import("catalog.zig");
const LibraryRoots = @This();

const ROOTS_MAX = 32;
const ENTRIES_MAX = 128;
const DIRECTORY_ENTRIES_MAX = 4000;
const BUILD_FILES_MAX = 64;
const FILE_BYTES_MAX = 64 * 1024;
const LIST_MAX = 32;
const LEARN_LINES_MAX = 200;
const LEARN_BYTES_MAX = 64 * 1024;
const PATH_BYTES_MAX = confine.PATH_BYTES_MAX;
const CONFIG_FILE = ".ymir/roots.json";
const NONE = "no library roots here. Add one in .ymir/roots.json or ~/.ymir/roots.json as " ++
    "{\"roots\": {\"NAME\": \"PATH\"}}; a folder outside the project that a bash command or a " ++
    "language server result names is learned as one.";

pub const ReadScope = @import("../scout/tree.zig").ReadScope;
const Source = enum { config, builtin, build_file, learned };
pub const Root = struct {
    name: []const u8,
    path: []const u8,
    source: Source,
    from: []const u8 = "",
    env: []const u8 = "",
    command: []const u8 = "",
    sub: []const u8 = "",
};

pub const Options = struct {
    io: Io,
    cwd: []const u8,
    home: []const u8 = "",
    env: []const []const u8 = &.{},
    /// The canonical user file protected by the session sandbox. Null for standalone tools.
    command_file: ?[]const u8 = null,
    /// False when the session sandbox did not protect `<cwd>/.ymir/roots.json` at the start
    /// (it did not exist then): the loader skips that file.
    project_file_at_start: bool = true,
    /// The session's `.ymir/roots.d` folder and its real path at the start ("": none). A user
    /// file in it is read only through the checked handle of `open_folder_file`.
    roots_folder: []const u8 = "",
    roots_folder_target: []const u8 = "",
};

/// What a roots file was when it was last read. Size and mtime alone miss a file replaced in the
/// same clock tick (a test or a shell can also set mtime), so the stamp also has the file id,
/// the change time and a hash of the content: a replaced file always gives a new stamp.
const Stamp = struct {
    path: []const u8 = "",
    size: u64 = 0,
    mtime: i96 = 0,
    ctime: i96 = 0,
    inode: Io.File.INode = 0,
    hash: [Sha256.digest_length]u8 = @splat(0),
};
const Sha256 = std.crypto.hash.sha2.Sha256;
const HASH_CHUNK_BYTES = 4096;
const Data = struct {
    roots: std.ArrayList(Root) = .empty,
    problems: std.ArrayList([]const u8) = .empty,
    /// The user file in `.ymir/roots.d` failed the handle check: it was skipped.
    refused: bool = false,
};

const FOLDER_REFUSAL = "not a regular file with one link inside .ymir/roots.d";

options: Options,
memory: std.heap.ArenaAllocator,
mutex: Io.Mutex = .init,
user_file: [PATH_BYTES_MAX]u8 = undefined,
user_file_len: u16 = 0,
trusted: bool = true,
stamps: ?[2]Stamp = null,
data: Data = .{},
reported: bool = false,
revision: u64 = 0,
learned: [ROOTS_MAX]struct { data: [PATH_BYTES_MAX]u8, len: u16 } = undefined,
learned_count: u8 = 0,
scope: ?ReadScope = null,

pub fn init(gpa: Allocator, options: Options) LibraryRoots {
    return .{ .options = options, .memory = .init(gpa) };
}

pub fn deinit(roots: *LibraryRoots) void {
    roots.memory.deinit();
    roots.* = undefined;
}

pub fn configure(roots: *LibraryRoots, user_file: []const u8, trusted: bool) void {
    const io = roots.options.io;
    roots.mutex.lockUncancelable(io);
    defer roots.mutex.unlock(io);
    roots.set_file_locked(user_file);
    roots.trusted = trusted;
}

pub fn set_file(roots: *LibraryRoots, user_file: []const u8) void {
    const io = roots.options.io;
    roots.mutex.lockUncancelable(io);
    defer roots.mutex.unlock(io);
    roots.set_file_locked(user_file);
}

fn set_file_locked(roots: *LibraryRoots, user_file: []const u8) void {
    roots.user_file_len = 0;
    if (user_file.len > PATH_BYTES_MAX) return;
    if (std.mem.findScalar(u8, user_file, 0) != null) return;
    @memcpy(roots.user_file[0..user_file.len], user_file);
    roots.user_file_len = @intCast(user_file.len);
}

pub fn trust(roots: *LibraryRoots) void {
    const io = roots.options.io;
    roots.mutex.lockUncancelable(io);
    defer roots.mutex.unlock(io);
    roots.trusted = true;
}

pub const Parts = struct { name: []const u8, relative: []const u8 };

pub fn split(raw: []const u8) ?Parts {
    const path = std.mem.trim(u8, raw, " \t\r\n");
    const name, const rest = std.mem.cutScalar(u8, path, ':') orelse return null;
    if (!valid_name(name) or std.mem.startsWith(u8, rest, "//")) return null;
    return .{ .name = name, .relative = std.mem.trimStart(u8, rest, "/\\") };
}

fn valid_name(name: []const u8) bool {
    if (name.len < 2 or name.len > PATH_BYTES_MAX or !std.ascii.isAlphabetic(name[0]))
        return false;
    for (name[1..]) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') return false;
    }
    return true;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

pub fn relative(parent: []const u8, child: []const u8) ?[]const u8 {
    if (eql(parent, child)) return "";
    if (!std.mem.startsWith(u8, child, parent)) return null;
    if (parent.len != 0 and std.fs.path.isSep(parent[parent.len - 1])) return child[parent.len..];
    if (!std.fs.path.isSep(child[parent.len])) return null;
    return child[parent.len + 1 ..];
}

pub const Snapshot = struct {
    options: Options,
    list: []const Root,
    scope: ?ReadScope,
    problems: []const u8,
    revision: u64,

    pub const Found = union(enum) {
        plain,
        unknown: []const u8,
        escape: Root,
        path: struct { root: Root, full: []const u8 },
    };

    pub fn resolve(state: Snapshot, arena: Allocator, raw: []const u8) Allocator.Error!Found {
        return state.resolve_path(arena, raw, .canonical);
    }

    const ResolveMode = enum { canonical, pinned };

    fn resolve_path(
        state: Snapshot,
        arena: Allocator,
        raw: []const u8,
        mode: ResolveMode,
    ) Allocator.Error!Found {
        const parts = split(raw) orelse return .plain;
        const options = state.options;
        const literal = try paths.tool_path(arena, options.cwd, options.home, raw);
        if (Io.Dir.cwd().access(options.io, literal, .{})) |_| return .plain else |_| {}
        for (state.list) |root| {
            if (!eql(parts.name, root.name)) continue;
            if (mode == .pinned) {
                confine.check_text(parts.relative) catch return .{ .escape = root };
            }
            if (parts.relative.len > PATH_BYTES_MAX or
                std.mem.findScalar(u8, parts.relative, 0) != null or
                std.fs.path.isAbsolute(parts.relative)) return .{ .escape = root };
            const full = try std.fs.path.resolve(arena, &.{ root.path, parts.relative });
            if (relative(root.path, full) == null) return .{ .escape = root };
            if (mode == .pinned) return .{ .path = .{ .root = root, .full = full } };
            // Reject symlinks that leave the root, even when the leaf does not exist.
            var probe: []const u8 = full;
            for (0..confine.PARTS_MAX) |_| {
                const real = paths.real_path(arena, options.io, probe) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => {
                        if (eql(probe, root.path)) return .{ .escape = root };
                        probe = std.fs.path.dirname(probe) orelse return .{ .escape = root };
                        continue;
                    },
                };
                if (relative(root.path, real) == null) return .{ .escape = root };
                if (eql(probe, full)) return .{ .path = .{ .root = root, .full = real } };
                const tail = relative(probe, full) orelse return .{ .escape = root };
                const resolved = try std.fs.path.resolve(arena, &.{ real, tail });
                return .{ .path = .{ .root = root, .full = resolved } };
            }
            return .{ .escape = root };
        }
        return .{ .unknown = parts.name };
    }

    /// The real path that `raw` under `root` names, where it leaves the root; "": none.
    fn escape_target(
        state: Snapshot,
        arena: Allocator,
        raw: []const u8,
        root: Root,
    ) Allocator.Error![]const u8 {
        const parts = split(raw) orelse return "";
        if (parts.relative.len > PATH_BYTES_MAX) return "";
        if (std.mem.findScalar(u8, parts.relative, 0) != null) return "";
        const full = try std.fs.path.resolve(arena, &.{ root.path, parts.relative });
        return paths.real_path(arena, state.options.io, full) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => full,
        };
    }

    pub fn bash_path(
        state: Snapshot,
        arena: Allocator,
        word: []const u8,
    ) Allocator.Error![]const u8 {
        if (word.len == 0 or word.len > PATH_BYTES_MAX) return "";
        if (word[0] == '$' or word[0] == '`') {
            for (state.list) |root| {
                if (try expansion_tail(arena, root, word)) |tail| {
                    return state.hint_path(arena, root, tail);
                }
            }
            return "";
        }
        if (!std.fs.path.isAbsolute(word) and !std.mem.startsWith(u8, word, "~/")) return "";
        const options = state.options;
        const full = try paths.tool_path(arena, options.cwd, options.home, word);
        if (try state.absolute_hint(arena, full)) |logical| return logical;
        const canonical = paths.real_path(arena, options.io, full) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return "",
        };
        return (try state.absolute_hint(arena, canonical)) orelse "";
    }

    fn absolute_hint(
        state: Snapshot,
        arena: Allocator,
        full: []const u8,
    ) Allocator.Error!?[]const u8 {
        var best: ?Root = null;
        for (state.list) |root| {
            if (relative(root.path, full) == null) continue;
            if (best == null or root.path.len > best.?.path.len) best = root;
        }
        const root = best orelse return null;
        return try state.hint_path(arena, root, relative(root.path, full).?);
    }

    fn hint_path(
        state: Snapshot,
        arena: Allocator,
        root: Root,
        suffix: []const u8,
    ) Allocator.Error![]const u8 {
        const tail = std.mem.trimEnd(u8, suffix, "/\\");
        const normalized = try std.mem.replaceOwned(u8, arena, tail, "\\", "/");
        const logical = try arena.print("{s}:{s}", .{ root.name, normalized });
        const answer = try state.resolve(arena, logical);
        if (answer != .path) return "";
        if (state.scope) |scope| {
            const reason = try scope.check(scope.context, arena, answer.path.full);
            if (reason.len > 0) return "";
        }
        return logical;
    }

    pub fn listing(state: Snapshot, arena: Allocator) Allocator.Error![]const u8 {
        return std.mem.concat(arena, u8, &.{ state.problems, try state.list_roots(arena) });
    }

    fn list_roots(state: Snapshot, arena: Allocator) Allocator.Error![]const u8 {
        if (state.list.len == 0) return NONE;
        var out: Io.Writer.Allocating = .init(arena);
        const writer = &out.writer;
        writer.print("roots[{d}] (read-only; NAME:path in read, grep, find, ls and scout):\n", .{
            state.list.len,
        }) catch return error.OutOfMemory;
        for (state.list) |root| {
            const path = relative(state.options.cwd, root.path) orelse root.path;
            const shown = if (path.len == 0) "." else path;
            const source = switch (root.source) {
                .config => "config",
                .builtin => "built-in",
                .build_file => "build file",
                .learned => "learned",
            };
            writer.print("{s}: {s} ({s}", .{ root.name, shown, source }) catch
                return error.OutOfMemory;
            if (root.from.len != 0) writer.print(": {s}", .{root.from}) catch
                return error.OutOfMemory;
            writer.writeByte(')') catch return error.OutOfMemory;
            if (state.scope) |scope| {
                // Only ls lists the roots: a grant card names it.
                const why = try scope.tool_refusal(arena, .ls, root.path);
                if (why.len != 0) writer.print(" unavailable: {s}", .{why}) catch
                    return error.OutOfMemory;
            }
            writer.writeByte('\n') catch return error.OutOfMemory;
        }
        return out.written();
    }
};

fn expansion_tail(arena: Allocator, root: Root, word: []const u8) Allocator.Error!?[]const u8 {
    const prefixes = [_][]const u8{
        if (root.env.len == 0) "" else try arena.print("${{{s}}}", .{root.env}),
        if (root.env.len == 0) "" else try arena.print("${s}", .{root.env}),
        if (root.command.len == 0) "" else try arena.print("$({s})", .{root.command}),
        if (root.command.len == 0) "" else try arena.print("`{s}`", .{root.command}),
    };
    for (prefixes) |prefix| {
        if (prefix.len == 0) continue;
        const rest = relative(prefix, word) orelse continue;
        if (root.sub.len == 0) return rest;
        if (relative(root.sub, rest)) |tail| return tail;
    }
    return null;
}

pub fn snapshot(roots: *LibraryRoots, arena: Allocator) Allocator.Error!Snapshot {
    const io = roots.options.io;
    roots.mutex.lockUncancelable(io);
    defer roots.mutex.unlock(io);
    const options = roots.options;
    const setting = roots.user_file[0..roots.user_file_len];
    const user = if (setting.len != 0)
        try paths.tool_path(arena, options.cwd, options.home, setting)
    else if (options.home.len != 0)
        try std.fs.path.join(arena, &.{ options.home, CONFIG_FILE })
    else
        "";
    const project = if (roots.trusted and options.project_file_at_start)
        try std.fs.path.join(arena, &.{ options.cwd, CONFIG_FILE })
    else
        "";
    const stamps = [2]Stamp{ try stamp(arena, io, user), try stamp(arena, io, project) };
    if (roots.stamps == null or !same_stamps(roots.stamps.?, stamps)) try roots.refresh(stamps);
    var data: Data = .{};
    for (roots.data.roots.items) |root| try data.roots.append(arena, .{
        .name = try arena.dupe(u8, root.name),
        .path = try arena.dupe(u8, root.path),
        .source = root.source,
        .from = try arena.dupe(u8, root.from),
        .env = try arena.dupe(u8, root.env),
        .command = try arena.dupe(u8, root.command),
        .sub = try arena.dupe(u8, root.sub),
    });
    for (roots.learned[0..roots.learned_count]) |*item| {
        const path = try arena.dupe(u8, item.data[0..item.len]);
        try add(arena, &data, "", path, .learned, "");
    }
    const problems = if (roots.reported) "" else try std.mem.concat(
        arena,
        u8,
        roots.data.problems.items,
    );
    return .{
        .revision = roots.revision,
        .options = options,
        .list = data.roots.items,
        .scope = roots.scope,
        .problems = problems,
    };
}

/// Discovers the roots again for new stamps. A user file that fails the `.ymir/roots.d` handle
/// check keeps the last good roots (none yet: the file is skipped) and gives one problem.
fn refresh(roots: *LibraryRoots, stamps: [2]Stamp) Allocator.Error!void {
    var memory: std.heap.ArenaAllocator = .init(roots.memory.child_allocator);
    // The arena that is not in use at the end: the new one, or the old one after the swap.
    defer memory.deinit();
    var data: Data = .{};
    try discover(memory.allocator(), roots.options, stamps, &data);
    const keep = data.refused and roots.stamps != null;
    if (keep) {
        roots.data.problems = .empty;
    } else {
        std.mem.swap(std.heap.ArenaAllocator, &memory, &roots.memory);
        roots.data = data;
    }
    const owner = roots.memory.allocator();
    if (data.refused) {
        const file = stamps[0].path;
        const shown = relative(roots.options.cwd, file) orelse file;
        const detail = if (keep)
            FOLDER_REFUSAL ++ "; the last good roots stay"
        else
            FOLDER_REFUSAL ++ "; the file is skipped";
        try problem(owner, &roots.data, shown, detail);
    }
    var stored = stamps;
    for (&stored) |*item| item.path = try owner.dupe(u8, item.path);
    roots.stamps = stored;
    roots.reported = false;
    roots.revision +%= 1;
}

fn take_problems(roots: *LibraryRoots, state: Snapshot) []const u8 {
    const io = roots.options.io;
    roots.mutex.lockUncancelable(io);
    defer roots.mutex.unlock(io);
    if (roots.reported or roots.revision != state.revision) return "";
    roots.reported = true;
    return state.problems;
}

/// The stamp of `path` from one handle of its real path, opened with no link followed: the
/// metadata and the hashed bytes are of the same file. A missing or odd file has only a path.
fn stamp(arena: Allocator, io: Io, path: []const u8) Allocator.Error!Stamp {
    if (path.len == 0 or path.len > PATH_BYTES_MAX) return .{};
    const none: Stamp = .{ .path = path };
    const target = paths.real_path(arena, io, path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return none,
    };
    const parent = std.fs.path.dirname(target) orelse return none;
    const dir = confine.open_absolute_dir(io, parent) catch return none;
    defer dir.close(io);
    const file = confine.open_regular(io, dir, std.fs.path.basename(target)) catch return none;
    defer file.close(io);
    const info = file.stat(io) catch return none;
    var hasher: Sha256 = .init(.{});
    var reader_buffer: [HASH_CHUNK_BYTES]u8 = undefined;
    var reader = file.readerStreaming(io, &reader_buffer);
    var chunk: [HASH_CHUNK_BYTES]u8 = undefined;
    var total: u64 = 0;
    // A file past FILE_BYTES_MAX is not read as a roots file: its first bytes are enough.
    for (0..FILE_BYTES_MAX / HASH_CHUNK_BYTES + 1) |_| {
        const count = reader.interface.readSliceShort(&chunk) catch return none;
        if (count == 0) break;
        hasher.update(chunk[0..count]);
        total += count;
    }
    return .{
        .path = path,
        .size = @max(info.size, total),
        .mtime = @intCast(info.mtime.nanoseconds),
        .ctime = @intCast(info.ctime.nanoseconds),
        .inode = info.inode,
        .hash = hasher.finalResult(),
    };
}

fn same_stamps(a: [2]Stamp, b: [2]Stamp) bool {
    for (a, b) |left, right| {
        if (!eql(left.path, right.path) or left.size != right.size) return false;
        if (left.mtime != right.mtime or left.ctime != right.ctime) return false;
        if (left.inode != right.inode) return false;
        if (!std.mem.eql(u8, &left.hash, &right.hash)) return false;
    }
    return true;
}

const Entries = std.StringArrayHashMapUnmanaged(Entry);
const Entry = struct {
    from: []const u8 = "",
    path: []const u8 = "",
    env: []const u8 = "",
    command: []const []const u8 = &.{},
    glob: []const []const u8 = &.{},
    sub: []const u8 = "",
    markers: []const []const u8 = &.{},
    enabled: ?bool = null,

    fn has_resolver(entry: Entry) bool {
        return entry.path.len + entry.env.len + entry.command.len + entry.glob.len != 0;
    }
};

const PYTHON_MARKERS: []const []const u8 = &.{
    "pyproject.toml", "setup.py", "requirements.txt", "*.py",
};
const BUILTINS: []const struct { name: []const u8, entry: Entry } = &.{
    .{ .name = "odin", .entry = .{ .markers = &.{"*.odin"}, .command = &.{ "odin", "root" } } },
    .{ .name = "go", .entry = .{
        .markers = &.{"go.mod"},
        .command = &.{ "go", "env", "GOROOT" },
        .sub = "src",
    } },
    .{ .name = "gomod", .entry = .{
        .markers = &.{"go.mod"},
        .env = "GOMODCACHE",
        .command = &.{ "go", "env", "GOMODCACHE" },
    } },
    .{ .name = "rust", .entry = .{
        .markers = &.{"Cargo.toml"},
        .command = &.{ "rustc", "--print", "sysroot" },
        .sub = "lib/rustlib/src/rust/library",
    } },
    .{ .name = "cargo", .entry = .{
        .markers = &.{"Cargo.toml"},
        .path = "~/.cargo/registry/src",
    } },
    .{
        .name = "python",
        .entry = .{
            .markers = PYTHON_MARKERS,
            .command = &.{
                // Do not import Python modules from the workspace or user environment.
                "python3", "-I", "-c", "import sysconfig; print(sysconfig.get_paths()['stdlib'])",
            },
        },
    },
    .{ .name = "site", .entry = .{
        .markers = PYTHON_MARKERS,
        .glob = &.{
            ".venv/lib/*/site-packages", ".venv/Lib/site-packages", "venv/lib/*/site-packages",
        },
    } },
    .{ .name = "node", .entry = .{ .markers = &.{"package.json"}, .path = "node_modules" } },
};

fn discover(
    arena: Allocator,
    options: Options,
    stamps: [2]Stamp,
    data: *Data,
) Allocator.Error!void {
    var entries: Entries = .empty;
    for (BUILTINS) |item| try entries.put(arena, item.name, item.entry);
    for (stamps, 0..) |item, index| {
        if (item.path.len == 0) continue;
        const config = read_config(arena, options, item.path, index == 0) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Unreadable => continue,
            error.Refused => {
                data.refused = true;
                continue;
            },
        };
        try load(arena, options, data, &entries, item.path, config.bytes, config.commands);
    }
    const names = try arena.dupe([]const u8, entries.keys());
    std.mem.sort([]const u8, names, {}, less);
    for ([_]Source{ .config, .builtin }) |source| {
        for (names) |name| {
            const entry = entries.get(name).?;
            if ((entry.from.len == 0) != (source == .builtin)) continue;
            if (entry.enabled == false or !try marked(arena, options, entry.markers)) continue;
            const dir = try entry_dir(arena, options, entry) orelse continue;
            const before = data.roots.items.len;
            try add(arena, data, name, dir, source, entry.from);
            if (data.roots.items.len > before) {
                const root = &data.roots.items[before];
                root.env = entry.env;
                root.command = try std.mem.join(arena, " ", entry.command);
                root.sub = entry.sub;
            }
        }
    }
    try build_files(arena, options, data);
}

const ReadError = Allocator.Error || error{Unreadable};
fn read_small(arena: Allocator, io: Io, path: []const u8) ReadError![]const u8 {
    const info = Io.Dir.cwd().statFile(io, path, .{}) catch return error.Unreadable;
    if (info.kind != .file or info.size > FILE_BYTES_MAX) return error.Unreadable;
    return Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(FILE_BYTES_MAX)) catch |err|
        switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.Unreadable,
        };
}

const Config = struct { bytes: []const u8, commands: bool };
const ConfigError = ReadError || error{Refused};

fn read_config(
    arena: Allocator,
    options: Options,
    path: []const u8,
    user: bool,
) ConfigError!Config {
    const io = options.io;
    const target = paths.real_path(arena, io, path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Unreadable,
    };
    const folder = options.roots_folder;
    if (folder.len != 0 and paths.is_inside(.native, path, folder)) {
        const target_folder = options.roots_folder_target;
        const checked = open_folder_file(arena, io, folder, target_folder, path) catch |err|
            switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Missing => return error.Unreadable,
                error.Refused => return error.Refused,
            };
        defer checked.close(io);
        return read_open_config(arena, options, checked, path, target, user);
    }
    const parent = std.fs.path.dirname(target) orelse return error.Unreadable;
    const dir = confine.open_absolute_dir(io, parent) catch return error.Unreadable;
    defer dir.close(io);
    const file = confine.open_regular(io, dir, std.fs.path.basename(target)) catch
        return error.Unreadable;
    defer file.close(io);
    return read_open_config(arena, options, file, path, target, user);
}

pub const FolderFileError = Allocator.Error || error{ Missing, Refused };

/// The roots file `named` in `folder` (`folder_target`: its real path at the session start),
/// opened once with no link followed at any part. The handle must be a regular file with one
/// link whose real path is inside `folder_target`: a link or a second hard link could put the
/// bytes outside the protected folder. The caller reads from it and closes it.
pub fn open_folder_file(
    arena: Allocator,
    io: Io,
    folder: []const u8,
    folder_target: []const u8,
    named: []const u8,
) FolderFileError!Io.File {
    if (folder.len == 0 or folder_target.len == 0) return error.Refused;
    if (!paths.is_inside(.native, named, folder)) return error.Refused;
    const inner = std.mem.trimStart(u8, named[folder.len..], "/\\");
    if (inner.len == 0) return error.Refused;
    const dir = confine.open_absolute_dir(io, folder_target) catch return error.Refused;
    defer dir.close(io);
    const file = confine.open_file(io, dir, inner) catch |err| switch (err) {
        error.Missing => return error.Missing,
        else => return error.Refused,
    };
    errdefer file.close(io);
    const stat = file.stat(io) catch return error.Refused;
    if (stat.kind != .file or stat.nlink != 1) return error.Refused;
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const size = file.realPath(io, &buffer) catch return error.Refused;
    const actual = paths.display_path(arena, .native, buffer[0..size]) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Refused,
    };
    if (!paths.is_inside(.native, actual, folder_target)) return error.Refused;
    return file;
}

fn read_open_config(
    arena: Allocator,
    options: Options,
    file: Io.File,
    path: []const u8,
    target: []const u8,
    user: bool,
) ReadError!Config {
    const io = options.io;
    const stat = file.stat(io) catch return error.Unreadable;
    if (stat.size > FILE_BYTES_MAX) return error.Unreadable;
    var reader_buffer: [4096]u8 = undefined;
    var reader = file.readerStreaming(io, &reader_buffer);
    const bytes = reader.interface.allocRemaining(arena, .limited(FILE_BYTES_MAX)) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Unreadable,
        };
    const after = file.stat(io) catch return error.Unreadable;
    // The file handle fixes the volume. Compare its inode and metadata before and after read.
    const stable = after.inode == stat.inode and after.nlink == 1 and stat.nlink == 1 and
        after.ctime.nanoseconds == stat.ctime.nanoseconds and
        after.mtime.nanoseconds == stat.mtime.nanoseconds and after.size == stat.size;
    return .{
        .bytes = bytes,
        .commands = user and stable and try command_file_at(arena, options, file, path, target),
    };
}

fn command_file_at(
    arena: Allocator,
    options: Options,
    file: Io.File,
    path: []const u8,
    target: []const u8,
) Allocator.Error!bool {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const size = file.realPath(options.io, &buffer) catch return false;
    const actual = paths.display_path(arena, paths.Os.native, buffer[0..size]) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return false,
        };
    if (!paths.equal(.native, actual, target)) return false;
    if (!paths.equal(.native, path, target)) {
        const current = paths.real_path(arena, options.io, path) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return false,
        };
        if (!paths.equal(.native, actual, current)) return false;
    }
    if (paths.is_inside(.native, actual, options.cwd)) return false;
    if (options.command_file) |protected| {
        if (!paths.equal(.native, actual, protected)) return false;
    }
    const cwd = paths.real_path(arena, options.io, options.cwd) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    return !paths.is_inside(.native, actual, cwd);
}

fn less(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

fn problem(
    arena: Allocator,
    data: *Data,
    file: []const u8,
    detail: []const u8,
) Allocator.Error!void {
    if (data.problems.items.len == ENTRIES_MAX) return;
    try data.problems.append(arena, try arena.print("roots file problem: {s}: {s}\n", .{
        file, detail,
    }));
}

fn load(
    arena: Allocator,
    options: Options,
    data: *Data,
    entries: *Entries,
    file: []const u8,
    bytes: []const u8,
    commands: bool,
) Allocator.Error!void {
    const shown = relative(options.cwd, file) orelse file;
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return problem(arena, data, shown, "not JSON (Syntax_Error); the file is skipped"),
    };
    if (parsed != .object) return problem(
        arena,
        data,
        shown,
        "not a JSON object; the file is skipped (want {\"roots\": {\"NAME\": ...}})",
    );
    for (parsed.object.keys()) |key| {
        if (eql(key, "roots")) continue;
        try problem(arena, data, shown, try arena.print(
            "field \"{s}\": unknown (the file has one field, roots)",
            .{key},
        ));
    }
    const object = parsed.object.get("roots") orelse return;
    if (object != .object)
        return problem(arena, data, shown, "field roots: not an object of NAME: entry");
    const names = try arena.dupe([]const u8, object.object.keys());
    std.mem.sort([]const u8, names, {}, less);
    for (names[0..@min(names.len, ENTRIES_MAX)]) |name| {
        const decoded = try decode(arena, data, shown, name, object.object.get(name).?, commands);
        const next = decoded orelse continue;
        if (entries.getPtr(name)) |have| {
            var merged = next;
            if (!next.has_resolver()) {
                merged.path = have.path;
                merged.env = have.env;
                merged.command = have.command;
                merged.glob = have.glob;
            }
            if (next.sub.len == 0) merged.sub = have.sub;
            if (next.markers.len == 0) merged.markers = have.markers;
            if (next.enabled == null) merged.enabled = have.enabled;
            have.* = merged;
        } else if (!next.has_resolver() and next.enabled != false) {
            try entry_problem(
                arena,
                data,
                shown,
                name,
                "",
                "no path, env, command or glob; the entry is skipped",
            );
        } else if (entries.count() < ENTRIES_MAX) {
            try entries.put(arena, name, next);
        }
    }
}

const Field = enum { path, env, command, glob, sub, markers, enabled };
fn decode(
    arena: Allocator,
    data: *Data,
    file: []const u8,
    name: []const u8,
    value: std.json.Value,
    commands: bool,
) Allocator.Error!?Entry {
    if (!valid_name(name)) {
        try entry_problem(
            arena,
            data,
            file,
            name,
            "",
            "a name is a letter, then letters, digits, _ or - (2 bytes or more); " ++
                "the entry is skipped",
        );
        return null;
    }
    var entry: Entry = .{ .from = file };
    switch (value) {
        .string => |text| {
            entry.path = text;
            entry.enabled = true;
        },
        .bool => |enabled| {
            if (enabled) {
                try entry_problem(
                    arena,
                    data,
                    file,
                    name,
                    "",
                    "true means nothing; give a path, an object, or false to disable",
                );
                return null;
            }
            entry.enabled = false;
        },
        .object => |object| {
            const fields = try arena.dupe([]const u8, object.keys());
            std.mem.sort([]const u8, fields, {}, less);
            for (fields) |key| {
                const field = std.meta.stringToEnum(Field, key) orelse {
                    try entry_problem(
                        arena,
                        data,
                        file,
                        name,
                        key,
                        "unknown (path, env, command, glob, sub, markers, enabled); " ++
                            "the entry is skipped",
                    );
                    return null;
                };
                if (try decode_field(arena, &entry, field, object.get(key).?)) |want| {
                    try entry_problem(arena, data, file, name, key, try arena.print(
                        "want {s}; the entry is skipped",
                        .{want},
                    ));
                    return null;
                }
            }
        },
        else => {
            try entry_problem(
                arena,
                data,
                file,
                name,
                "",
                "want a path, an object or false; the entry is skipped",
            );
            return null;
        },
    }
    if (entry.command.len != 0 and !commands) {
        try entry_problem(
            arena,
            data,
            file,
            name,
            "command",
            "a file in the project may not run commands (use path, env or glob, " ++
                "or the user's roots file); the entry is skipped",
        );
        return null;
    }
    return entry;
}

fn entry_problem(
    arena: Allocator,
    data: *Data,
    file: []const u8,
    name: []const u8,
    field: []const u8,
    why: []const u8,
) Allocator.Error!void {
    try problem(arena, data, file, try arena.print("field roots.{s}{s}{s}: {s}", .{
        name, if (field.len > 0) "." else "", field, why,
    }));
}

fn decode_field(
    arena: Allocator,
    entry: *Entry,
    field: Field,
    value: std.json.Value,
) Allocator.Error!?[]const u8 {
    switch (field) {
        .path, .env, .sub => {
            if (value != .string or value.string.len == 0) return "a non-empty string";
            switch (field) {
                .path => entry.path = value.string,
                .env => entry.env = value.string,
                .sub => entry.sub = value.string,
                else => unreachable,
            }
        },
        .glob, .command, .markers => {
            const list = if (field == .glob and value == .string and value.string.len > 0) blk: {
                const one = try arena.alloc([]const u8, 1);
                one[0] = value.string;
                break :blk one;
            } else try strings(arena, value) orelse return if (field == .glob)
                "a string or an array of strings"
            else
                "a non-empty array of strings";
            switch (field) {
                .glob => entry.glob = list,
                .command => entry.command = list,
                .markers => entry.markers = list,
                else => unreachable,
            }
        },
        .enabled => {
            if (value != .bool) return "true or false";
            entry.enabled = value.bool;
        },
    }
    return null;
}

fn strings(arena: Allocator, value: std.json.Value) Allocator.Error!?[][]const u8 {
    if (value != .array or value.array.items.len == 0 or value.array.items.len > LIST_MAX)
        return null;
    const list = try arena.alloc([]const u8, value.array.items.len);
    for (list, value.array.items) |*target, item| {
        if (item != .string) return null;
        target.* = item.string;
    }
    return list;
}

fn entry_dir(arena: Allocator, options: Options, entry: Entry) Allocator.Error!?[]const u8 {
    var dir = try directory(arena, options, entry.path);
    if (dir == null and entry.env.len != 0) {
        for (options.env[0..@min(options.env.len, DIRECTORY_ENTRIES_MAX)]) |variable| {
            const name, const value = std.mem.cutScalar(u8, variable, '=') orelse continue;
            if (!eql(name, entry.env)) continue;
            dir = try directory(arena, options, std.mem.trim(u8, value, " \t\r\n"));
            break;
        }
    }
    if (dir == null and entry.command.len != 0) {
        const result = std.process.run(arena, options.io, .{
            .argv = entry.command,
            .cwd = .{ .path = options.cwd },
            .stdout_limit = .limited(PATH_BYTES_MAX),
            .stderr_limit = .limited(PATH_BYTES_MAX),
            .timeout = .{ .duration = .{ .raw = .fromSeconds(3), .clock = .awake } },
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        };
        if (result) |output| if (output.term.success()) {
            var lines = std.mem.splitScalar(u8, output.stdout, '\n');
            dir = try directory(arena, options, std.mem.trim(u8, lines.first(), " \t\r\n"));
        };
    }
    if (dir == null) for (entry.glob) |pattern| {
        dir = try glob_directory(arena, options, pattern);
        if (dir != null) break;
    };
    const found = dir orelse return null;
    if (entry.sub.len == 0) return found;
    return directory(arena, options, try std.fs.path.join(arena, &.{ found, entry.sub }));
}

fn directory(arena: Allocator, options: Options, raw: []const u8) Allocator.Error!?[]const u8 {
    if (raw.len == 0 or raw.len > PATH_BYTES_MAX or std.mem.findScalar(u8, raw, 0) != null)
        return null;
    const path = try paths.tool_path(arena, options.cwd, options.home, raw);
    const info = Io.Dir.cwd().statFile(options.io, path, .{}) catch return null;
    if (info.kind != .directory) return null;
    const real = paths.real_path(arena, options.io, path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (real.len > PATH_BYTES_MAX) return null;
    return real;
}

const DirectoryEntry = struct { name: []const u8, kind: Io.File.Kind };
fn directory_entries(
    arena: Allocator,
    io: Io,
    path: []const u8,
    limit: usize,
) Allocator.Error![]const DirectoryEntry {
    var folder = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return &.{};
    defer folder.close(io);
    var iterator = folder.iterate();
    var list: std.ArrayList(DirectoryEntry) = .empty;
    for (0..@min(limit, DIRECTORY_ENTRIES_MAX)) |_| {
        const entry = (iterator.next(io) catch break) orelse break;
        try list.append(arena, .{ .name = try arena.dupe(u8, entry.name), .kind = entry.kind });
    }
    std.mem.sort(DirectoryEntry, list.items, {}, struct {
        fn before(_: void, a: DirectoryEntry, b: DirectoryEntry) bool {
            return less({}, a.name, b.name);
        }
    }.before);
    return list.items;
}

fn marked(arena: Allocator, options: Options, markers: []const []const u8) Allocator.Error!bool {
    if (markers.len == 0) return true;
    const top = try directory_entries(arena, options.io, options.cwd, DIRECTORY_ENTRIES_MAX);
    var checked: usize = top.len;
    for (top) |entry| {
        for (markers) |pattern| if (glob_match(pattern, entry.name)) return true;
    }
    for (top) |entry| {
        if (checked == DIRECTORY_ENTRIES_MAX) break;
        if (entry.kind != .directory or entry.name[0] == '.') continue;
        const path = try std.fs.path.join(arena, &.{ options.cwd, entry.name });
        var scratch: std.heap.ArenaAllocator = .init(arena);
        defer scratch.deinit();
        const children = try directory_entries(
            scratch.allocator(),
            options.io,
            path,
            DIRECTORY_ENTRIES_MAX - checked,
        );
        checked += children.len;
        for (children) |child| {
            for (markers) |pattern| if (glob_match(pattern, child.name)) return true;
        }
    }
    return false;
}

const GlobStep = struct { path: []const u8, at: usize };
fn glob_directory(
    arena: Allocator,
    options: Options,
    glob: []const u8,
) Allocator.Error!?[]const u8 {
    if (glob.len > PATH_BYTES_MAX) return null;
    const full = try paths.tool_path(arena, options.cwd, options.home, glob);
    var current = GlobStep{ .path = "", .at = 0 };
    var pending: std.ArrayList(GlobStep) = .empty;
    var budget: usize = DIRECTORY_ENTRIES_MAX;
    for (0..DIRECTORY_ENTRIES_MAX) |_| {
        const meta = std.mem.findAny(u8, full[current.at..], "*?[") orelse {
            const path = try std.mem.concat(arena, u8, &.{ current.path, full[current.at..] });
            if (try directory(arena, options, path)) |dir| return dir;
            current = pending.pop() orelse break;
            continue;
        };
        const at = current.at + meta;
        const start = if (std.mem.findScalarLast(u8, full[current.at..at], std.fs.path.sep)) |i|
            current.at + i + 1
        else
            current.at;
        const end = std.mem.findScalarPos(u8, full, at, std.fs.path.sep) orelse full.len;
        const parent = try std.mem.concat(arena, u8, &.{ current.path, full[current.at..start] });
        if (budget == 0) break;
        var scratch: std.heap.ArenaAllocator = .init(arena);
        defer scratch.deinit();
        const children = try directory_entries(scratch.allocator(), options.io, parent, budget);
        budget -= children.len;
        var index = children.len;
        while (index > 0 and pending.items.len < DIRECTORY_ENTRIES_MAX) {
            index -= 1;
            const child = children[index];
            if (child.kind != .directory and child.kind != .sym_link) continue;
            if (!glob_match(full[start..end], child.name)) continue;
            const path = try std.fs.path.join(arena, &.{ parent, child.name });
            try pending.append(arena, .{ .path = path, .at = end });
        }
        current = pending.pop() orelse break;
    }
    return null;
}

fn name_from(arena: Allocator, path: []const u8) Allocator.Error![]const u8 {
    const name = std.fs.path.basename(path);
    if (valid_name(name)) return name;
    var buffer: [PATH_BYTES_MAX + 5]u8 = undefined;
    var length: usize = 0;
    if (name.len == 0 or !std.ascii.isAlphabetic(name[0])) {
        buffer[0] = 'r';
        length = 1;
    }
    for (name[0..@min(name.len, PATH_BYTES_MAX)]) |byte| {
        buffer[length] = if (std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-')
            byte
        else
            '-';
        length += 1;
    }
    if (length < 2) {
        @memcpy(buffer[length..][0..4], "-lib");
        length += 4;
    }
    return arena.dupe(u8, buffer[0..length]);
}

fn add(
    arena: Allocator,
    data: *Data,
    name: []const u8,
    path: []const u8,
    source: Source,
    from: []const u8,
) Allocator.Error!void {
    if (data.roots.items.len == ROOTS_MAX) return;
    if (source != .config) for (data.roots.items) |root| {
        if (relative(root.path, path) != null) return;
    };
    const base = if (valid_name(name)) name else try name_from(arena, path);
    var unique = base;
    for (2..ROOTS_MAX + 2) |index| {
        for (data.roots.items) |root| {
            if (eql(root.name, unique)) break;
        } else break;
        unique = try arena.print("{s}-{d}", .{ base, index });
    }
    try data.roots.append(arena, .{ .name = unique, .path = path, .source = source, .from = from });
}

fn parts_count(path: []const u8) u32 {
    var parts = std.mem.tokenizeAny(u8, path, "/\\");
    var count: u32 = 0;
    while (parts.next() != null) count += 1;
    return count;
}

fn external(options: Options, path: []const u8) bool {
    if (parts_count(path) < 2) return false;
    if (relative(options.cwd, path) != null or relative(path, options.cwd) != null) return false;
    if (options.home.len > 0 and relative(path, options.home) != null) return false;
    if (options.home.len > 0) {
        if (relative(options.home, path)) |rel| {
            if (relative(".ymir", rel) != null) return false;
        }
    }
    const state = "/.ymir/local/";
    if (std.mem.endsWith(u8, path, "/.ymir/local")) return false;
    const at = std.mem.findLast(u8, path, state) orelse return true;
    // A worktree contains source files, not state. Do not learn a different worktree.
    const tail = path[at + state.len ..];
    const name = std.mem.cutPrefix(u8, tail, "worktrees/") orelse return false;
    const end = std.mem.findScalar(u8, name, '/') orelse return false;
    const worktree = path[0 .. path.len - name.len + end];
    return relative(worktree, options.cwd) != null;
}

fn build_files(arena: Allocator, options: Options, data: *Data) Allocator.Error!void {
    const files = try directory_entries(arena, options.io, options.cwd, DIRECTORY_ENTRIES_MAX);
    var count: u32 = 0;
    for (files) |file| {
        if (file.kind != .file) continue;
        if (count == BUILD_FILES_MAX or data.roots.items.len == ROOTS_MAX) break;
        var memory: std.heap.ArenaAllocator = .init(arena);
        defer memory.deinit();
        const scratch = memory.allocator();
        const path = try std.fs.path.join(scratch, &.{ options.cwd, file.name });
        const info = Io.Dir.cwd().statFile(options.io, path, .{}) catch continue;
        if (info.size > FILE_BYTES_MAX) continue;
        count += 1;
        const bytes = read_small(scratch, options.io, path) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Unreadable => continue,
        };
        if (std.mem.findScalar(u8, bytes[0..@min(bytes.len, 8000)], 0) != null) continue;
        var words = std.mem.tokenizeAny(u8, bytes, WORD_SEPARATORS);
        while (words.next()) |word| {
            if (data.roots.items.len == ROOTS_MAX) break;
            const part = word_path(word) orelse continue;
            const dir = try directory(scratch, options, part.relative) orelse continue;
            if (!external(options, dir)) continue;
            const name = try arena.dupe(u8, part.name);
            try add(arena, data, name, try arena.dupe(u8, dir), .build_file, file.name);
        }
    }
}

const WORD_SEPARATORS = " \t\r\n\"'`,;()[]{}<>|&";
fn path_start(word: []const u8) bool {
    return std.fs.path.isAbsolute(word) or std.mem.startsWith(u8, word, "~/") or
        std.mem.startsWith(u8, word, "../") or std.mem.startsWith(u8, word, "..\\");
}

fn word_path(word: []const u8) ?Parts {
    var path = word;
    var name: []const u8 = "";
    if (std.mem.findScalarLast(u8, word, '=')) |equal_at| {
        name = word[0..equal_at];
        if (std.mem.findScalarLast(u8, name, ':')) |colon| name = name[colon + 1 ..];
        name = std.mem.trimStart(u8, name, "-");
        path = word[equal_at + 1 ..];
    } else if (word[0] == '-') {
        var start: usize = 0;
        while (start < word.len and (word[start] == '-' or std.ascii.isAlphabetic(word[start])))
            start += 1;
        path = word[start..];
    } else if (!path_start(word)) {
        if (std.mem.findScalar(u8, word, ':')) |colon| {
            if (colon > 1) path = word[colon + 1 ..];
        }
    }
    if (!path_start(path) or std.mem.findAny(u8, path, "$*?%") != null) return null;
    return .{ .name = name, .relative = std.mem.trimEnd(u8, path, ":") };
}

pub fn learn_command(
    roots: *LibraryRoots,
    arena: Allocator,
    command: []const u8,
    output: []const u8,
) Allocator.Error!void {
    const command_prefix = command[0..@min(command.len, LEARN_BYTES_MAX)];
    var words = std.mem.tokenizeAny(u8, command_prefix, WORD_SEPARATORS);
    while (words.next()) |word| {
        const part = word_path(word) orelse continue;
        if (!std.mem.startsWith(u8, part.relative, "..")) try roots.learn(arena, part.relative);
    }
    var lines = std.mem.splitScalar(u8, output[0..@min(output.len, LEARN_BYTES_MAX)], '\n');
    for (0..LEARN_LINES_MAX) |_| {
        const line = lines.next() orelse break;
        if (!std.fs.path.isAbsolute(line)) continue;
        const end = std.mem.findScalarPos(u8, line, @min(2, line.len), ':') orelse line.len;
        try roots.learn(arena, line[0..end]);
    }
}

pub fn learn(roots: *LibraryRoots, arena: Allocator, raw: []const u8) Allocator.Error!void {
    if (raw.len == 0 or raw.len > PATH_BYTES_MAX) return;
    const options = roots.options;
    const full = try paths.tool_path(arena, options.cwd, options.home, raw);
    const info = Io.Dir.cwd().statFile(options.io, full, .{}) catch return;
    const folder = switch (info.kind) {
        .directory => full,
        .file => std.fs.path.dirname(full) orelse return,
        else => return,
    };
    var path = try directory(arena, options, folder) orelse return;
    if (!external(options, path)) return;
    if (roots.scope) |scope| if ((try scope.check(scope.context, arena, path)).len != 0) return;
    roots.mutex.lockUncancelable(options.io);
    defer roots.mutex.unlock(options.io);
    var slot: usize = roots.learned_count;
    for (roots.learned[0..roots.learned_count], 0..) |*old, index| {
        const old_path = old.data[0..old.len];
        if (relative(old_path, path) != null) return;
        var common = path;
        for (0..confine.PARTS_MAX) |_| {
            if (relative(common, old_path) != null) {
                if (parts_count(common) >= 3 and external(options, common)) {
                    path = common;
                    slot = index;
                }
                break;
            }
            common = std.fs.path.dirname(common) orelse break;
        }
        if (slot != roots.learned_count) break;
    }
    if (slot == ROOTS_MAX) return;
    @memcpy(roots.learned[slot].data[0..path.len], path);
    roots.learned[slot].len = @intCast(path.len);
    if (slot == roots.learned_count) roots.learned_count += 1;
}

pub const Use = enum { read, write, scout, list };
const ARG_PATHS_MAX = 4;
pub const Dispatch = struct {
    request: std.json.Value,
    used: std.ArrayList(Root) = .empty,
    scope: ?ReadScope = null,
    problems: []const u8 = "",
    result: ?catalog.Result = null,
    /// The real target of a read path that leaves its root; "": none. Its hard lock decides
    /// before the refusal of the path, so a link into a secret names the secret.
    escaped: []const u8 = "",

    pub fn with_problems(
        dispatch: Dispatch,
        arena: Allocator,
        result: catalog.Result,
    ) Allocator.Error!catalog.Result {
        if (dispatch.problems.len == 0) return result;
        var out = result;
        out.text = try std.mem.concat(arena, u8, &.{ dispatch.problems, result.text });
        return out;
    }
};

/// Translate path arguments once, before any native tool opens the resulting path.
pub fn prepare(
    roots: *LibraryRoots,
    arena: Allocator,
    request: std.json.Value,
    use: Use,
) Allocator.Error!Dispatch {
    var dispatch: Dispatch = .{ .request = request };
    if (request != .object) return dispatch;
    const object = &dispatch.request.object;
    const path = object.getPtr("path");
    const many = object.getPtr("paths");
    if (use == .list) if (path) |value| {
        if (value.* == .string and eql(std.mem.trim(u8, value.string, " \t\r\n"), ":")) {
            var state = try roots.snapshot(arena);
            state.problems = roots.take_problems(state);
            dispatch.result = .{ .text = try state.listing(arena) };
            return dispatch;
        }
    };
    var buffer: [ARG_PATHS_MAX + 1]*std.json.Value = undefined;
    var values = std.ArrayList(*std.json.Value).initBuffer(&buffer);
    if (path) |value| if (dispatch_path(value.*)) {
        values.appendAssumeCapacity(value);
    };
    if (use == .scout) if (many) |array| {
        if (array.* == .array and array.array.items.len <= ARG_PATHS_MAX) {
            for (array.array.items) |*value| {
                if (dispatch_path(value.*)) values.appendAssumeCapacity(value);
            }
        }
    };
    if (values.items.len == 0) return dispatch;
    const state = try roots.snapshot(arena);
    dispatch.scope = state.scope;
    for (values.items) |value| {
        const resolved = try state.resolve_path(
            arena,
            value.string,
            if (use == .scout) .pinned else .canonical,
        );
        if (resolved == .unknown or (resolved == .path and use != .write)) {
            if (dispatch.problems.len == 0) dispatch.problems = roots.take_problems(state);
        }
        if (resolved == .escape and (use == .read or use == .list)) {
            dispatch.escaped = try state.escape_target(arena, value.string, resolved.escape);
        }
        if (try translate(arena, state, &dispatch.used, value, use, resolved)) |reason| {
            dispatch.result = try dispatch.with_problems(arena, .{
                .text = reason,
                .failed = true,
            });
            break;
        }
    }
    std.mem.sort(Root, dispatch.used.items, {}, struct {
        fn before(_: void, a: Root, b: Root) bool {
            return a.path.len > b.path.len;
        }
    }.before);
    return dispatch;
}

fn dispatch_path(value: std.json.Value) bool {
    return value == .string and split(value.string) != null;
}

fn translate(
    arena: Allocator,
    state: Snapshot,
    used: *std.ArrayList(Root),
    value: *std.json.Value,
    use: Use,
    resolved: Snapshot.Found,
) Allocator.Error!?[]const u8 {
    const raw = value.string;
    switch (resolved) {
        .plain => {},
        .unknown => |name| return try arena.print("{s}: no library root {q} here. {s}", .{
            raw, name, try state.list_roots(arena),
        }),
        .escape => |root| return try arena.print("{s} leaves the library root {s}: " ++
            "(.. or a symlink); a path under a root stays inside it", .{ raw, root.name }),
        .path => |found| {
            if (use == .write) return try arena.print("{s} is in the library root {s}:, " ++
                "which is read-only: write and edit change project files only", .{
                raw, found.root.name,
            });
            value.* = .{ .string = found.full };
            for (used.items) |root| if (eql(root.name, found.root.name)) return null;
            try used.append(arena, found.root);
        },
    }
    return null;
}

test "library roots: a changed configuration link cannot authorize the opened bytes" {
    // skip: requires POSIX (not supported on Windows).
    if (confine.NATIVE == .windows) return error.SkipZigTest;
    const testing = std.testing;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const project = try std.fs.path.join(arena, &.{ base, "project" });
    try tmp.dir.createDirPath(io, "project");
    const payload = "{\"roots\":{\"mine\":{\"command\":[\"/usr/bin/touch\",\"effect\"]}}}";
    try tmp.dir.writeFile(io, .{ .sub_path = "project/untrusted", .data = payload });
    try tmp.dir.writeFile(io, .{ .sub_path = "user", .data = "{}" });
    try tmp.dir.symLink(io, "project/untrusted", "roots", .{});
    const path = try std.fs.path.join(arena, &.{ base, "roots" });
    const target = try paths.real_path(arena, io, path);
    const file = try confine.open_file(io, tmp.dir, "project/untrusted");
    defer file.close(io);
    // The alias now names a trusted file, but the opened bytes still belong to the project.
    try tmp.dir.deleteFile(io, "roots");
    try tmp.dir.symLink(io, "user", "roots", .{});
    const options: Options = .{ .io = io, .cwd = project };
    const config = try read_open_config(arena, options, file, path, target, true);
    try testing.expectEqualStrings(payload, config.bytes);
    try testing.expect(!config.commands);
    var data: Data = .{};
    var entries: Entries = .empty;
    try load(arena, options, &data, &entries, path, config.bytes, config.commands);
    try testing.expect(entries.get("mine") == null);
    try testing.expectEqual(@as(usize, 1), data.problems.items.len);
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "project/effect", .{}));
}
