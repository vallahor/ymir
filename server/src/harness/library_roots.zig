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
const TEXT_BYTES_MAX = 8 * 1024 * 1024;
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
};

pub const Options = struct {
    io: Io,
    cwd: []const u8,
    home: []const u8 = "",
    env: []const []const u8 = &.{},
};

const Stamp = struct { path: []const u8 = "", size: u64 = 0, mtime: i96 = 0 };
const Data = struct {
    roots: std.ArrayList(Root) = .empty,
    problems: std.ArrayList([]const u8) = .empty,
};

options: Options,
memory: std.heap.ArenaAllocator,
mutex: Io.Mutex = .init,
user_file: [PATH_BYTES_MAX]u8 = undefined,
user_file_len: u16 = 0,
trusted: bool = true,
stamps: ?[2]Stamp = null,
data: Data = .{},
reported: bool = false,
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

    pub const Found = union(enum) {
        plain,
        unknown: []const u8,
        escape: Root,
        path: struct { root: Root, full: []const u8 },
    };

    pub fn resolve(state: Snapshot, arena: Allocator, raw: []const u8) Allocator.Error!Found {
        const parts = split(raw) orelse return .plain;
        const options = state.options;
        const literal = try paths.tool_path(arena, options.cwd, options.home, raw);
        if (Io.Dir.cwd().access(options.io, literal, .{})) |_| return .plain else |_| {}
        for (state.list) |root| {
            if (!eql(parts.name, root.name)) continue;
            if (parts.relative.len > PATH_BYTES_MAX or
                std.mem.findScalar(u8, parts.relative, 0) != null or
                std.fs.path.isAbsolute(parts.relative)) return .{ .escape = root };
            const full = try std.fs.path.resolve(arena, &.{ root.path, parts.relative });
            if (relative(root.path, full) == null) return .{ .escape = root };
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
            const shown = relative(state.options.cwd, root.path) orelse root.path;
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
                const why = try scope.check(scope.context, arena, root.path);
                if (why.len != 0) writer.print(" unavailable: {s}", .{why}) catch
                    return error.OutOfMemory;
            }
            writer.writeByte('\n') catch return error.OutOfMemory;
        }
        return out.written();
    }
};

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
    const project = if (roots.trusted)
        try std.fs.path.join(arena, &.{ options.cwd, CONFIG_FILE })
    else
        "";
    const stamps = [2]Stamp{ stamp(io, user), stamp(io, project) };
    if (roots.stamps == null or !same_stamps(roots.stamps.?, stamps)) {
        var memory: std.heap.ArenaAllocator = .init(roots.memory.child_allocator);
        errdefer memory.deinit();
        const cache = memory.allocator();
        var data: Data = .{};
        try discover(cache, options, stamps, &data);
        var stored = stamps;
        for (&stored) |*item| item.path = try cache.dupe(u8, item.path);
        roots.memory.deinit();
        roots.memory = memory;
        roots.stamps = stored;
        roots.data = data;
        roots.reported = false;
    }
    var data: Data = .{};
    for (roots.data.roots.items) |root| try data.roots.append(arena, .{
        .name = try arena.dupe(u8, root.name),
        .path = try arena.dupe(u8, root.path),
        .source = root.source,
        .from = try arena.dupe(u8, root.from),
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
    roots.reported = true;
    return .{
        .options = options,
        .list = data.roots.items,
        .scope = roots.scope,
        .problems = problems,
    };
}

fn stamp(io: Io, path: []const u8) Stamp {
    if (path.len == 0 or path.len > PATH_BYTES_MAX) return .{};
    const info = Io.Dir.cwd().statFile(io, path, .{}) catch return .{ .path = path };
    if (info.kind != .file) return .{ .path = path };
    return .{ .path = path, .size = info.size, .mtime = @intCast(info.mtime.nanoseconds) };
}

fn same_stamps(a: [2]Stamp, b: [2]Stamp) bool {
    for (a, b) |left, right| {
        if (!eql(left.path, right.path) or left.size != right.size or left.mtime != right.mtime)
            return false;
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

fn discover(
    arena: Allocator,
    options: Options,
    stamps: [2]Stamp,
    data: *Data,
) Allocator.Error!void {
    var entries: Entries = .empty;
    try entries.put(arena, "site", .{
        .markers = &.{ "pyproject.toml", "setup.py", "requirements.txt", "*.py" },
        .glob = &.{
            ".venv/lib/*/site-packages",
            ".venv/Lib/site-packages",
            "venv/lib/*/site-packages",
        },
    });
    for (stamps, 0..) |item, index| {
        if (item.path.len == 0) continue;
        const bytes = read_small(arena, options.io, item.path) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Unreadable => continue,
        };
        try load(arena, options, data, &entries, item.path, bytes, index == 0);
    }
    const names = try arena.dupe([]const u8, entries.keys());
    std.mem.sort([]const u8, names, {}, less);
    for ([_]Source{ .config, .builtin }) |source| {
        for (names) |name| {
            const entry = entries.get(name).?;
            if ((entry.from.len == 0) != (source == .builtin)) continue;
            if (entry.enabled == false or !try marked(arena, options, entry.markers)) continue;
            const dir = try entry_dir(arena, options, entry) orelse continue;
            try add(arena, data, name, dir, source, entry.from);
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
    user: bool,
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
    const real = paths.real_path(arena, options.io, file) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => "",
    };
    const cwd = paths.real_path(arena, options.io, options.cwd) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => "",
    };
    const commands = user and real.len != 0 and cwd.len != 0 and relative(cwd, real) == null;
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
) Allocator.Error![]const DirectoryEntry {
    var folder = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return &.{};
    defer folder.close(io);
    var iterator = folder.iterate();
    var list: std.ArrayList(DirectoryEntry) = .empty;
    for (0..DIRECTORY_ENTRIES_MAX) |_| {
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
    const top = try directory_entries(arena, options.io, options.cwd);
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
        const children = try directory_entries(scratch.allocator(), options.io, path);
        const count = @min(children.len, DIRECTORY_ENTRIES_MAX - checked);
        checked += count;
        for (children[0..count]) |child| {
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
        const children = try directory_entries(arena, options.io, parent);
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
    const files = try directory_entries(arena, options.io, options.cwd);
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

    pub fn show(
        dispatch: Dispatch,
        arena: Allocator,
        cwd: []const u8,
        result: catalog.Result,
    ) Allocator.Error!catalog.Result {
        if (dispatch.used.items.len == 0) return result;
        var shaped = result;
        shaped.text = try shape(arena, cwd, result.text, dispatch.used.items);

        shaped.details_json = try shape(arena, cwd, result.details_json, dispatch.used.items);
        shaped.nav = try shape(arena, cwd, result.nav, dispatch.used.items);
        return dispatch.with_problems(arena, shaped);
    }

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
            const state = try roots.snapshot(arena);
            dispatch.result = .{ .text = try state.listing(arena) };
            return dispatch;
        }
    };
    var values: std.ArrayList(*std.json.Value) = .empty;
    if (path) |value| if (value.* == .string and split(value.string) != null) {
        try values.append(arena, value);
    };
    if (use == .scout) if (many) |array| {
        if (array.* == .array and array.array.items.len <= ARG_PATHS_MAX) {
            for (array.array.items) |*value| {
                if (value.* == .string and split(value.string) != null)
                    try values.append(arena, value);
            }
        }
    };
    if (values.items.len == 0) return dispatch;
    const state = try roots.snapshot(arena);
    dispatch.scope = state.scope;
    dispatch.problems = state.problems;
    for (values.items) |value| {
        if (try translate(arena, state, &dispatch.used, value, use)) |reason| {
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

fn translate(
    arena: Allocator,
    state: Snapshot,
    used: *std.ArrayList(Root),
    value: *std.json.Value,
    use: Use,
) Allocator.Error!?[]const u8 {
    const raw = value.string;
    switch (try state.resolve(arena, raw)) {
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
            if (state.scope) |scope| {
                const reason = try scope.check(scope.context, arena, found.full);
                if (reason.len > 0)
                    return try arena.print("Blocked by a hard lock: {s}", .{reason});
            }
            value.* = .{ .string = found.full };
            for (used.items) |root| if (eql(root.name, found.root.name)) return null;
            try used.append(arena, found.root);
        },
    }
    return null;
}

fn shape(
    arena: Allocator,
    cwd: []const u8,
    text: []const u8,
    used: []const Root,
) Allocator.Error![]const u8 {
    if (text.len == 0 or text.len > TEXT_BYTES_MAX) return text;
    var result = text;
    for (used) |root| {
        const alias = try std.mem.concat(arena, u8, &.{ root.name, ":" });
        const shown = relative(cwd, root.path) orelse root.path;
        for ([_][]const u8{ root.path, shown }) |prefix| {
            if (prefix.len == 0) continue;
            if (eql(result, prefix)) {
                result = alias;
                continue;
            }
            for ([_][]const u8{ "/", "\\", "\"" }) |suffix| {
                const from = try std.mem.concat(arena, u8, &.{ prefix, suffix });
                if (std.mem.find(u8, result, from) == null) continue;
                const to = if (suffix[0] == '"') try std.mem.concat(
                    arena,
                    u8,
                    &.{ alias, suffix },
                ) else alias;
                if (result.len > TEXT_BYTES_MAX) break;
                result = try std.mem.replaceOwned(u8, arena, result, from, to);
            }
        }
    }
    return result;
}
