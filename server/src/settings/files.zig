//! The settings files: read a layer from its file, stamp the files for reload, and write keys
//! atomically. The files are user ZON structs or JSON objects with no version field; a write
//! keeps every other key (unknown ones too) and their order. Every call takes the folder that
//! relative paths start from, so tests pass a temporary folder.
//!
//! A layer is named by the path of its `settings.json`. When `settings.zon` is next to it, that
//! file is the layer and `settings.json` is not read. A write keeps the format of the file that
//! is there; a new file is `settings.zon`. The policy guards protect the two names alike
//! (`policy/check.zig`, `policy/layers.zig`): a name that is read here must be locked there.

const std = @import("std");
const assert = std.debug.assert;
const table = @import("table.zig");
const layers = @import("layers.zig");
const paths = @import("../platform/paths.zig");
const scan = @import("../wire/scan.zig");
const json5 = @import("json5.zig");
const zon = @import("zon.zig");
const codec = @import("../wire/codec.zig");
const Document = @import("../wire/document.zig");
const Index = Document.Index;

const Layer = table.Layer;
const Member = layers.Member;

/// The largest settings file that is read.
pub const FILE_BYTES_MAX: u32 = 4 * 1024 * 1024;

pub const Error = std.mem.Allocator.Error || std.Io.Cancelable;

pub const Format = enum { json, zon };

/// The ZON file of a layer, next to its `settings.json`.
pub const ZON_FILE = "settings.zon";

/// The path of the ZON file next to `path`, in `buffer`; null: `path` is not a `settings.json`,
/// or it does not fit.
fn zon_path(buffer: []u8, path: []const u8) ?[]const u8 {
    if (!std.mem.eql(u8, std.fs.path.basename(path), paths.SETTINGS_FILE)) return null;
    const folder = path[0 .. path.len - paths.SETTINGS_FILE.len];
    return std.mem.print(buffer, "{s}" ++ ZON_FILE, .{folder}) catch null;
}

/// The format of the layer at `path`: ZON when its ZON file is there. One that is there but
/// cannot be read is still the layer: its read fails, and the JSON file does not replace it.
fn format_of(io: std.Io, dir: std.Io.Dir, path: []const u8) std.Io.Cancelable!Format {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const native = zon_path(&buffer, path) orelse return .json;
    _ = dir.statFile(io, native, .{}) catch |err| return switch (err) {
        error.Canceled => error.Canceled,
        error.FileNotFound, error.NotDir => .json,
        else => .zon,
    };
    return .zon;
}

/// The path of the layer's file in `format`.
fn path_in(
    arena: std.mem.Allocator,
    path: []const u8,
    format: Format,
) std.mem.Allocator.Error![]const u8 {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    return switch (format) {
        .json => path,
        .zon => try arena.dupe(u8, zon_path(&buffer, path) orelse path),
    };
}

/// The file of each layer; null: that layer has no file here.
pub const Files = struct {
    global: ?[]const u8 = null,
    shared: ?[]const u8 = null,
    local: ?[]const u8 = null,
    session: ?[]const u8 = null,

    pub fn of(files: Files, layer: Layer) ?[]const u8 {
        return switch (layer) {
            .default => null,
            .global => files.global,
            .project_shared => files.shared,
            .project => files.local,
            .session => files.session,
        };
    }
};

/// The files of a session: the global file of the state layout, the project's two files under
/// its root, and `settings.json` in the session's folder.
pub fn files_of(
    arena: std.mem.Allocator,
    os: paths.Os,
    layout: *const paths.StateLayout,
    project_root: ?[]const u8,
    session_folder: ?[]const u8,
) paths.Error!Files {
    var files: Files = .{ .global = layout.settings_file };
    if (project_root) |root| {
        files.shared = try paths.project_file(arena, os, root, .shared_settings);
        files.local = try paths.project_file(arena, os, root, .local_settings);
    }
    if (session_folder) |folder|
        files.session = try paths.join(arena, os, &.{ folder, paths.SETTINGS_FILE });
    return files;
}

/// The members of a settings file's text, or where and why it is not a settings object.
pub const Parsed = union(enum) {
    members: []const Member,
    failed: struct { line: u32, why: []const u8 },
};

/// The top-level members of `text` (JSON5: comments, trailing commas, unquoted keys and the
/// rest that `json5.parse` reads) in file order, each value as compact JSON text. Strings live
/// in `arena`.
pub fn parse_members(arena: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error!Parsed {
    var diagnostics: json5.Diagnostics = .{};
    // The values go through `compact`, so they nest no deeper than a wire document.
    const options: json5.Options = .{
        .bytes_max = FILE_BYTES_MAX,
        .depth_max = scan.DEPTH_MAX,
        .non_finite = false,
    };
    const value = json5.parse(arena, text, options, &diagnostics) catch |err| {
        const why = switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.DuplicateKey => try arena.print(
                "the key {s} twice",
                .{try quoted(arena, diagnostics.key)},
            ),
            else => json5.describe(err),
        };
        return .{ .failed = .{ .line = diagnostics.line, .why = why } };
    };
    // The members are checked after the parse, so their own lines are not known: line 1.
    if (value != .object) return .{ .failed = .{ .line = 1, .why = "not a JSON object" } };
    const object = value.object;
    if (object.count() > layers.MEMBERS_MAX) return too_many_keys(arena);
    const members = try arena.alloc(Member, object.count());
    for (object.keys(), object.values(), members) |key, member_value, *member| {
        const text_value = try compact_text(arena, member_value) orelse
            return bad_member(arena, key);
        member.* = .{ .key = key, .value = text_value };
    }
    assert(members.len == object.count());
    assert(members.len <= layers.MEMBERS_MAX);
    return .{ .members = members };
}

/// `parse_members` for the ZON text of a layer: the same members as its JSON form gives.
pub fn parse_zon_members(
    arena: std.mem.Allocator,
    text: []const u8,
) std.mem.Allocator.Error!Parsed {
    assert(text.len <= FILE_BYTES_MAX);
    var diagnostics: zon.Diagnostics = .{};
    const tree = zon.parse(arena, text, &diagnostics) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidZon => return .{ .failed = .{
            .line = diagnostics.line,
            .why = diagnostics.message,
        } },
    };
    const root = tree.root() orelse
        return .{ .failed = .{ .line = 1, .why = "not a ZON struct" } };
    if (root.names.len > layers.MEMBERS_MAX) return too_many_keys(arena);
    const members = try arena.alloc(Member, root.names.len);
    for (members, 0..) |*member, position| {
        const key = tree.name(root, @intCast(position));
        const value = try zon_value(arena, &tree, root, @intCast(position), .object) orelse
            return bad_member(arena, key);
        member.* = .{ .key = key, .value = value };
        // `.{}` is an object or an array: a known setting takes the one that is valid for it.
        const setting = table.find(key) orelse continue;
        if (try layers.valid(arena, setting, value)) continue;
        const listed = try zon_value(arena, &tree, root, @intCast(position), .array) orelse
            continue;
        if (try layers.valid(arena, setting, listed)) member.value = listed;
    }
    return .{ .members = members };
}

fn zon_value(
    arena: std.mem.Allocator,
    tree: *const zon.Tree,
    root: zon.Members,
    position: u32,
    empty: zon.Empty,
) std.mem.Allocator.Error!?[]const u8 {
    const value = tree.value(arena, root, position, empty) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidZon => return null,
    };
    return compact_text(arena, value);
}

fn parse_text(
    arena: std.mem.Allocator,
    text: []const u8,
    format: Format,
) std.mem.Allocator.Error!Parsed {
    return switch (format) {
        .json => parse_members(arena, text),
        .zon => parse_zon_members(arena, text),
    };
}

/// The server's own form of `value`; null: not a value it takes (a number out of f64).
fn compact_text(
    arena: std.mem.Allocator,
    value: std.json.Value,
) std.mem.Allocator.Error!?[]const u8 {
    const json = std.json.Stringify.valueAlloc(arena, value, .{}) catch return error.OutOfMemory;
    return compact(arena, json) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
}

fn too_many_keys(arena: std.mem.Allocator) std.mem.Allocator.Error!Parsed {
    const why = try arena.print("more than {d} keys", .{layers.MEMBERS_MAX});
    return .{ .failed = .{ .line = 1, .why = why } };
}

fn bad_member(arena: std.mem.Allocator, key: []const u8) std.mem.Allocator.Error!Parsed {
    const why = try arena.print("the key {s}: not a JSON value", .{try quoted(arena, key)});
    return .{ .failed = .{ .line = 1, .why = why } };
}

fn quoted(arena: std.mem.Allocator, key: []const u8) std.mem.Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    codec.write_string(&out.writer, key) catch return error.OutOfMemory;
    return out.written();
}

/// One JSON value as compact text.
pub fn compact(
    arena: std.mem.Allocator,
    text: []const u8,
) (Document.ParseError || error{NonFiniteFloat})![]const u8 {
    var document = try Document.parse(arena, text);
    defer document.deinit(arena);
    var out: std.Io.Writer.Allocating = .init(arena);
    document.encode(&out.writer, .root) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        error.TooDeep => return error.TooDeep,
        error.NonFiniteFloat => return error.NonFiniteFloat,
    };
    return out.written();
}

/// A layer read from its file.
pub const Read = struct {
    values: layers.Values = .{},
    /// Null: the layer is as the file says (a missing file is an empty layer). Else the
    /// file could not be read or parsed (`path:line: why`): the layer is empty and its policy
    /// fails closed.
    failure: ?[]const u8 = null,
    /// Which of the layer's two files was read.
    format: Format = .json,
};

/// The layer whose `settings.json` is `path`, from its ZON file when that is there. Strings live
/// in `arena`.
pub fn read_layer(
    arena: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    json_path: []const u8,
) Error!Read {
    const format = try format_of(io, dir, json_path);
    const path = try path_in(arena, json_path, format);
    const text = dir.readFileAlloc(
        io,
        path,
        arena,
        .limited(FILE_BYTES_MAX),
    ) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => return .{
            .failure = try io_failure(arena, err, path, "not readable"),
            .format = format,
        },
    };
    switch (try parse_text(arena, text, format)) {
        .members => |members| return .{ .values = .{ .members = members }, .format = format },
        .failed => |failed| return .{
            .failure = try arena.print("{s}:{d}: {s}", .{ path, failed.line, failed.why }),
            .format = format,
        },
    }
}

const WriteError = std.Io.Dir.CreateFileAtomicError || std.Io.File.Writer.Error ||
    std.Io.File.Atomic.ReplaceError;

const IoError = std.Io.Dir.ReadFileAllocError || WriteError;

fn io_failure(
    arena: std.mem.Allocator,
    err: IoError,
    path: []const u8,
    what: []const u8,
) Error![]const u8 {
    if (err == error.Canceled) return error.Canceled;
    if (err == error.OutOfMemory) return error.OutOfMemory;
    return arena.print("{s}: {s} ({s})", .{ path, what, @errorName(err) });
}

/// The refusal texts of a layer's values, each `path: <refusal>`: a key the layer may not
/// set, a bad value, a removed key. The server's own keys (`x-ymir/`) are not checked.
pub fn value_errors(
    arena: std.mem.Allocator,
    path: []const u8,
    layer: Layer,
    values: layers.Values,
    out: *std.ArrayList([]const u8),
) std.mem.Allocator.Error!void {
    for (values.members) |entry| {
        if (table.is_own_key(entry.key)) continue;
        // A layer's values are compact JSON already: only a known setting's value needs its check.
        const value: ?[]const u8 = if (table.find(entry.key) != null) entry.value else null;
        const check = try layers.write_check(arena, layer, entry.key, value);
        if (check == .ok) continue;
        try out.append(arena, try refusal_text(arena, path, layer, entry.key, check));
    }
}

fn refusal_text(
    arena: std.mem.Allocator,
    path: []const u8,
    layer: Layer,
    key: []const u8,
    check: layers.WriteCheck,
) std.mem.Allocator.Error![]const u8 {
    var text: std.Io.Writer.Allocating = .init(arena);
    const w = &text.writer;
    w.print("{s}: ", .{path}) catch return error.OutOfMemory;
    if (check == .bad_value and table.is_own_key(key)) {
        w.print("{s}: not stored (Bad_Value)", .{key}) catch return error.OutOfMemory;
    } else layers.write_refusal(w, layer, key, check) catch return error.OutOfMemory;
    return text.written();
}

/// When a file changed: its modification time, size, inode, and content hash; zero when it is
/// not there. Including the content hash catches same-tick equal-size in-place edits reliably.
pub const Stamp = struct {
    mtime_ns: i96 = 0,
    size: u64 = 0,
    inode: std.Io.File.INode = 0,
    content_hash: u64 = 0,
    /// Which of the layer's two files this is.
    format: Format = .json,

    pub fn eql(a: Stamp, b: Stamp) bool {
        return a.mtime_ns == b.mtime_ns and a.size == b.size and
            a.inode == b.inode and a.content_hash == b.content_hash and a.format == b.format;
    }
};

pub const Stamps = std.EnumArray(Layer, Stamp);

pub fn stamp(io: std.Io, dir: std.Io.Dir, path: ?[]const u8) std.Io.Cancelable!Stamp {
    const json_path = path orelse return .{};
    const format = try format_of(io, dir, json_path);
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const file_path = switch (format) {
        .json => json_path,
        .zon => zon_path(&buffer, json_path) orelse json_path,
    };
    const stat = dir.statFile(io, file_path, .{}) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return .{ .format = format },
    };
    const content_hash = hash_file(io, dir, file_path, stat.size) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => 0,
    };
    return .{
        .mtime_ns = stat.mtime.nanoseconds,
        .size = stat.size,
        .inode = stat.inode,
        .content_hash = content_hash,
        .format = format,
    };
}

fn hash_file(
    io: std.Io,
    dir: std.Io.Dir,
    file_path: []const u8,
    size: u64,
) (std.Io.File.OpenError || std.Io.File.Reader.Error || std.Io.Cancelable)!u64 {
    if (size > FILE_BYTES_MAX) return 0;
    const file = try dir.openFile(io, file_path, .{});
    defer file.close(io);
    var hasher = std.hash.Wyhash.init(0);
    var buf: [4096]u8 = undefined;
    var r = file.reader(io, &buf);
    var remaining: usize = @intCast(size);
    while (remaining > 0) {
        const chunk = r.interface.take(@min(remaining, buf.len)) catch |err| switch (err) {
            error.EndOfStream => {
                const tail = r.interface.buffered();
                if (tail.len > 0) hasher.update(tail);
                break;
            },
            error.ReadFailed => return r.err orelse error.InputOutput,
        };
        hasher.update(chunk);
        remaining -= chunk.len;
    }
    return hasher.final();
}

pub fn stamps_of(io: std.Io, dir: std.Io.Dir, files: Files) std.Io.Cancelable!Stamps {
    var out: Stamps = .initFill(.{});
    for (std.enums.values(Layer)) |layer| out.set(layer, try stamp(io, dir, files.of(layer)));
    return out;
}

/// The files changed since `before`: read them again.
pub fn stamps_equal(a: *const Stamps, b: *const Stamps) bool {
    for (a.values, b.values) |x, y| {
        if (!x.eql(y)) return false;
    }
    return true;
}

/// Every layer as its file says, before any narrowing.
pub const Raw = struct {
    values: layers.Stack = layers.empty_stack(),
    /// The failure of each layer whose file could not be read or parsed.
    failures: std.EnumArray(Layer, ?[]const u8) = .initFill(null),
    stamps: Stamps = .initFill(.{}),

    /// A copy whose strings live in `arena`.
    pub fn copy(raw: *const Raw, arena: std.mem.Allocator) std.mem.Allocator.Error!Raw {
        var out: Raw = .{ .stamps = raw.stamps };
        for (std.enums.values(Layer)) |layer| {
            if (raw.failures.get(layer)) |failure|
                out.failures.set(layer, try arena.dupe(u8, failure));
            const members = raw.values.get(layer).members;
            const copied = try arena.alloc(Member, members.len);
            for (members, copied) |member, *to| {
                to.* = .{ .key = try arena.dupe(
                    u8,
                    member.key,
                ), .value = try arena.dupe(u8, member.value) };
            }
            out.values.set(layer, .{ .members = copied });
        }
        return out;
    }
};

/// Every layer read from its files.
pub const Loaded = struct {
    /// The layers as they apply: the shared layer after its narrowing.
    stack: layers.Stack,
    /// The file failures, the refused values and the ignored shared keys, in layer order.
    errors: []const []const u8,
    /// The file failures and the refused values only: what a reload does not accept.
    bad: []const []const u8,
    /// The layers whose file failed: their policy fails closed.
    broken: table.Layers,
    stamps: Stamps,
    /// The layers as read, to build again after one layer changes.
    raw: Raw,
};

/// Reads every layer's file as it is. Strings live in `arena`.
pub fn read_all(arena: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, files: Files) Error!Raw {
    var raw: Raw = .{ .stamps = try stamps_of(io, dir, files) };
    for ([_]Layer{ .global, .project_shared, .project, .session }) |layer| {
        const path = files.of(layer) orelse continue;
        const read = try read_layer(arena, io, dir, path);
        raw.failures.set(layer, read.failure);
        raw.values.set(layer, read.values);
    }
    return raw;
}

/// Reads every layer's file in merge order: global, project_shared, project, session.
/// The shared project layer is narrowed against the defaults and global layer
/// (`layers.shared_narrow`). Strings live in `arena`.
pub fn load(
    arena: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    files: Files,
) Error!Loaded {
    return build(arena, try read_all(arena, io, dir, files), files);
}

/// The layers as they apply from the layers as read: the same rules as `load`, with no file
/// read. Strings live in `arena` or in `raw`.
pub fn build(
    arena: std.mem.Allocator,
    raw: Raw,
    files: Files,
) std.mem.Allocator.Error!Loaded {
    var stack = layers.empty_stack();
    var errors: std.ArrayList([]const u8) = .empty;
    var rejected: std.ArrayList([]const u8) = .empty;
    var broken: table.Layers = .{};
    for ([_]Layer{ .global, .project_shared, .project, .session }) |layer| {
        const json_path = files.of(layer) orelse continue;
        const path = try path_in(arena, json_path, raw.stamps.get(layer).format);
        if (raw.failures.get(layer)) |failure| {
            try errors.append(arena, failure);
            try rejected.append(arena, failure);
            broken.insert(layer);
            continue;
        }
        var values = try drop_ignored(arena, path, raw.values.get(layer));
        if (layer == .project_shared and values.members.len > 0) {
            var ignored: std.ArrayList([]const u8) = .empty;
            values = try layers.shared_narrow(arena, values, &stack, &ignored);
            for (ignored.items) |item|
                try errors.append(arena, try arena.print("{s}: {s}", .{ path, item }));
        }
        const refused_start = errors.items.len;
        try value_errors(arena, path, layer, values, &errors);
        try rejected.appendSlice(arena, errors.items[refused_start..]);
        stack.set(layer, values);
    }
    assert(rejected.items.len <= errors.items.len);
    assert(!broken.contains(.default));
    return .{
        .stack = stack,
        .errors = try errors.toOwnedSlice(arena),
        .bad = try rejected.toOwnedSlice(arena),
        .broken = broken,
        .stamps = raw.stamps,
        .raw = raw,
    };
}

fn drop_ignored(
    arena: std.mem.Allocator,
    path: []const u8,
    values: layers.Values,
) std.mem.Allocator.Error!layers.Values {
    var has_ignored = false;
    for (values.members) |entry| {
        if (table.is_ignored(entry.key)) {
            std.log.info("{s}: ignoring retired setting \"{s}\"", .{ path, entry.key });
            has_ignored = true;
        }
    }
    if (!has_ignored) return values;
    var kept: std.ArrayList(Member) = .empty;
    for (values.members) |entry| {
        if (table.is_ignored(entry.key)) continue;
        try kept.append(arena, entry);
    }
    return .{ .members = try kept.toOwnedSlice(arena) };
}

/// One key to write: JSON text, or null to remove the key.
pub const Pair = struct {
    key: []const u8,
    value: ?[]const u8,
};

/// Sets or removes keys in the settings file of `layer` at `path`. The file's other keys and
/// their order stay; a new key goes at the end. Null: written, or nothing to change. Else the
/// text of the refusal: a bad value or key (nothing is written), a file that does not parse
/// (no write over it), or the I/O failure. Removals from a missing file make no file.
pub fn write(
    arena: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    json_path: []const u8,
    layer: Layer,
    pairs: []const Pair,
) Error!?[]const u8 {
    const path = try path_in(arena, json_path, try format_of(io, dir, json_path));
    for (pairs) |pair| {
        const check: layers.WriteCheck = if (table.is_own_key(pair.key))
            .bad_value
        else
            try layers.write_check(arena, layer, pair.key, pair.value);
        if (check != .ok) return try refusal_text(arena, path, layer, pair.key, check);
    }
    var compact_pairs: std.ArrayList(Pair) = .empty;
    for (pairs) |pair| {
        const value = if (pair.value) |text| compact(arena, text) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return try refusal_text(arena, path, layer, pair.key, .bad_value),
        } else null;
        try compact_pairs.append(arena, .{ .key = pair.key, .value = value });
    }
    return switch (try write_checked(arena, io, dir, json_path, compact_pairs.items, null)) {
        .refused => |text| text,
        .unchanged, .written => null,
    };
}

/// What `write_checked` did.
pub const Written = union(enum) {
    /// The refusal text: a file that does not parse, too many keys, or the I/O failure.
    refused: []const u8,
    /// The file already held these values: nothing was written.
    unchanged,
    /// The file's members as written.
    written: []const Member,
};

/// `write` for pairs that passed `layers.write_check`, each value compact JSON: no second check
/// and no second compaction. `current`: the file's members when the caller knows them (its
/// stamp did not move since they were read), so the file is not read again.
pub fn write_checked(
    arena: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    json_path: []const u8,
    pairs: []const Pair,
    current: ?[]const Member,
) Error!Written {
    const format = try format_of(io, dir, json_path);
    const path = try path_in(arena, json_path, format);
    var members: std.ArrayList(Member) = .empty;
    if (current) |known| {
        try members.appendSlice(arena, known);
    } else if (dir.readFileAlloc(io, path, arena, .limited(FILE_BYTES_MAX))) |text| {
        switch (try parse_text(arena, text, format)) {
            .members => |got| try members.appendSlice(arena, got),
            .failed => |failed| return .{ .refused = try arena.print(
                "{s}:{d}: {s} (not written: fix the file first)",
                .{ path, failed.line, failed.why },
            ) },
        }
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return .{ .refused = try io_failure(arena, err, path, "not readable") },
    }
    var changed = false;
    for (pairs) |pair| {
        var found: ?usize = null;
        for (members.items, 0..) |entry, position| {
            if (std.mem.eql(u8, entry.key, pair.key)) found = position;
        }
        const value = pair.value orelse {
            if (found) |position| {
                _ = members.orderedRemove(position);
                changed = true;
            }
            continue;
        };
        if (found) |position| {
            if (!std.mem.eql(u8, members.items[position].value, value)) {
                members.items[position].value = value;
                changed = true;
            }
        } else {
            if (members.items.len == layers.MEMBERS_MAX) {
                return .{ .refused = try arena.print(
                    "{s}: more than {d} keys (not written)",
                    .{ path, layers.MEMBERS_MAX },
                ) };
            }
            try members.append(arena, .{ .key = pair.key, .value = value });
            changed = true;
        }
    }
    if (!changed) return .unchanged;
    const target: Target = if (format == .json and try is_new(io, dir, json_path)) blk: {
        const content = try pretty_file(arena, members.items, .zon);
        // A value that ZON cannot hold keeps a new file in JSON.
        if (try lost_in_zon(arena, members.items, content) != null) break :blk .{
            .path = json_path,
            .content = try pretty_file(arena, members.items, .json),
        };
        break :blk .{ .path = try path_in(arena, json_path, .zon), .content = content };
    } else .{ .path = path, .content = try pretty_file(arena, members.items, format) };
    if (format == .zon) if (try lost_in_zon(arena, members.items, target.content)) |key| {
        return .{ .refused = try arena.print(
            "{s}: the key {s} has a value that ZON cannot hold, such as an empty array where " ++
                "an empty object can be (not written)",
            .{ path, try quoted(arena, key) },
        ) };
    };
    write_atomic(
        io,
        dir,
        target.path,
        target.content,
    ) catch |err| return .{ .refused = try io_failure(arena, err, target.path, "not written") };
    return .{ .written = members.items };
}

const Target = struct { path: []const u8, content: []const u8 };

/// Whether the layer has no file yet and its new file can be ZON.
fn is_new(io: std.Io, dir: std.Io.Dir, json_path: []const u8) std.Io.Cancelable!bool {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    if (zon_path(&buffer, json_path) == null) return false;
    _ = dir.statFile(io, json_path, .{}) catch |err| return switch (err) {
        error.Canceled => error.Canceled,
        error.FileNotFound => true,
        else => false,
    };
    return false;
}

/// The first key whose value does not read back from the ZON text `content`; null: each does.
fn lost_in_zon(
    arena: std.mem.Allocator,
    members: []const Member,
    content: []const u8,
) std.mem.Allocator.Error!?[]const u8 {
    if (members.len == 0) return null;
    if (content.len > FILE_BYTES_MAX) return members[0].key;
    const read = switch (try parse_zon_members(arena, content)) {
        .members => |read| read,
        .failed => |failed| {
            // The text has at least one line per member, so the line leads to the member.
            var line: u32 = 1;
            for (members) |entry| {
                const one = try pretty_file(arena, &.{entry}, .zon);
                line += @intCast(std.mem.countScalar(u8, one, '\n') - 2);
                if (failed.line <= line) return entry.key;
            }
            return members[0].key;
        },
    };
    assert(read.len == members.len);
    for (members, read) |entry, got| {
        if (!std.mem.eql(u8, entry.key, got.key) or !std.mem.eql(u8, entry.value, got.value))
            return entry.key;
    }
    return null;
}

fn write_atomic(
    io: std.Io,
    dir: std.Io.Dir,
    path: []const u8,
    content: []const u8,
) WriteError!void {
    var atomic = try dir.createFileAtomic(io, path, .{ .make_path = true, .replace = true });
    defer atomic.deinit(io);
    // One write of the whole text: the file is new, so no buffer is needed between.
    try atomic.file.writeStreamingAll(io, content);
    try atomic.replace(io);
}

/// The file text: one member per line, values indented by two spaces per level.
fn pretty_file(
    arena: std.mem.Allocator,
    members: []const Member,
    format: Format,
) std.mem.Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    write_pretty_file(arena, w, members, format) catch |err| switch (err) {
        error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
        // Each value is compact text that parsed before.
        else => unreachable,
    };
    return out.written();
}

fn write_pretty_file(
    arena: std.mem.Allocator,
    w: *std.Io.Writer,
    members: []const Member,
    format: Format,
) !void {
    if (members.len == 0) return w.writeAll(if (format == .zon) ".{}\n" else "{}\n");
    try w.writeAll(if (format == .zon) ".{" else "{");
    for (members, 0..) |entry, position| {
        if (position > 0) try w.writeByte(',');
        try new_line(w, 1, format);
        try write_key(w, entry.key, format);
        // A compact JSON scalar is already its pretty form.
        if (format == .json and entry.value.len > 0 and entry.value[0] != '{' and
            entry.value[0] != '[')
        {
            try w.writeAll(entry.value);
            continue;
        }
        var document = try Document.parse(arena, entry.value);
        defer document.deinit(arena);
        try write_pretty(w, &document, 1, format);
    }
    try w.writeAll(if (format == .zon) ",\n}\n" else "\n}\n");
}

/// The name of an object's member and the sign before its value.
fn write_key(w: *std.Io.Writer, name: []const u8, format: Format) std.Io.Writer.Error!void {
    switch (format) {
        .json => {
            try codec.write_string(w, name);
            try w.writeAll(": ");
        },
        .zon => {
            try zon.write_name(w, name);
            try w.writeAll(" = ");
        },
    }
}

/// Writes the document's value with one child per line, starting at indent `level`.
fn write_pretty(
    w: *std.Io.Writer,
    document: *const Document,
    level: u32,
    format: Format,
) codec.EncodeError!void {
    const Frame = struct { node: Index, next: u32 };
    var stack: [scan.DEPTH_MAX]Frame = undefined;
    var depth: u32 = 0;
    if (try write_open(w, document, .root, format)) {
        stack[0] = .{ .node = .root, .next = 0 };
        depth = 1;
    }
    // Each pass writes one child or closes one container; the node count bounds the loop.
    var pass: usize = 0;
    while (depth > 0 and pass <= document.nodes.len * 2) : (pass += 1) {
        assert(depth <= stack.len);
        const frame = &stack[depth - 1];
        assert(frame.next <= document.len(frame.node));
        const object = document.tag(frame.node) == .object;
        if (frame.next == document.len(frame.node)) {
            if (format == .zon) try w.writeByte(',');
            try new_line(w, level + depth - 1, format);
            try w.writeByte(if (object or format == .zon) '}' else ']');
            depth -= 1;
            continue;
        }
        if (frame.next > 0) try w.writeByte(',');
        try new_line(w, level + depth, format);
        var child: Index = undefined;
        if (object) {
            const entry = document.member(frame.node, frame.next);
            try write_key(w, entry.name, format);
            child = entry.value;
        } else child = document.element(frame.node, frame.next);
        frame.next += 1;
        if (try write_open(w, document, child, format)) {
            if (depth == scan.DEPTH_MAX) return error.TooDeep;
            stack[depth] = .{ .node = child, .next = 0 };
            depth += 1;
        }
    }
    assert(depth == 0);
}

fn new_line(w: *std.Io.Writer, level: u32, format: Format) std.Io.Writer.Error!void {
    const width: usize = if (format == .zon) 4 else 2;
    try w.writeByte('\n');
    try w.splatByteAll(' ', level * width);
}

/// Writes a scalar or an empty container whole, or the opening of a container with children;
/// true for the latter.
fn write_open(
    w: *std.Io.Writer,
    document: *const Document,
    index: Index,
    format: Format,
) codec.EncodeError!bool {
    const tag = document.tag(index);
    switch (tag) {
        .array, .object => {
            const has_children = document.len(index) > 0;
            const open: []const u8 = switch (format) {
                .json => if (tag == .object) "{" else "[",
                .zon => ".{",
            };
            const close: u8 = if (tag == .object or format == .zon) '}' else ']';
            try w.writeAll(open);
            if (!has_children) try w.writeByte(close);
            return has_children;
        },
        .string => {
            if (format == .zon) {
                try zon.write_string(w, document.string(index));
            } else try document.encode(w, index);
            return false;
        },
        .null, .false, .true, .integer, .float => {
            try document.encode(w, index);
            return false;
        },
    }
}

const testing = std.testing;

fn put_file(dir: std.Io.Dir, path: []const u8, text: []const u8) !void {
    try dir.writeFile(testing.io, .{ .sub_path = path, .data = text, .flags = .{} });
}

fn read_file(dir: std.Io.Dir, path: []const u8) ![]u8 {
    return dir.readFileAlloc(testing.io, path, testing.allocator, .limited(FILE_BYTES_MAX));
}

fn expect_file(dir: std.Io.Dir, path: []const u8, expected: []const u8) !void {
    const text = try read_file(dir, path);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(expected, text);
}

const TEST_FILES: Files = .{
    .global = "home/settings.json",
    .shared = "repo/.ymir/settings.json",
    .local = "repo/.ymir/local/settings.json",
    .session = "repo/.ymir/local/sessions/s1/settings.json",
};

test "settings files: layers and precedence" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.createDirPath(testing.io, "home");
    try tmp.dir.createDirPath(testing.io, "repo/.ymir/local/sessions/s1");
    try put_file(
        tmp.dir,
        "home/settings.json",
        "{\"mode\": \"full\", \"thinking\": \"low\", \"model\": \"a/b\", \"x\": {\"k\": [1, 2]}}",
    );
    try put_file(tmp.dir, "repo/.ymir/settings.json", "{\"mode\": \"ask\"}");
    try put_file(tmp.dir, "repo/.ymir/local/settings.json", "{\"thinking\": \"high\"}");
    // The session file is missing: an empty layer and no error.
    const loaded = try load(arena, testing.io, tmp.dir, TEST_FILES);
    try testing.expectEqual(@as(usize, 0), loaded.errors.len);
    try testing.expect(loaded.broken.eql(.{}));
    const mode = try layers.merge(arena, &loaded.stack, "mode");
    try testing.expectEqual(Layer.project_shared, mode.from);
    try testing.expectEqualStrings("\"ask\"", mode.value.?);
    const thinking = try layers.merge(arena, &loaded.stack, "thinking");
    try testing.expectEqual(Layer.project, thinking.from);
    try testing.expectEqualStrings(
        "\"a/b\"",
        (try layers.merge(arena, &loaded.stack, "model")).value.?,
    );
    try testing.expectEqualStrings("{\"k\":[1,2]}", loaded.stack.get(.global).get("x").?);
    try testing.expectEqual(@as(usize, 0), loaded.stack.get(.session).members.len);
    try testing.expectEqual(@as(u64, 0), loaded.stamps.get(.session).size);
}

// reference: src/state/codemode_preference_test.odin:6
test "settings files: codemode preference survives a save and reopen" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const io = testing.io;
    const path = "settings.json";
    const files: Files = .{ .global = path };
    const initial = try load(arena, io, tmp.dir, files);
    try testing.expect(try layers.codemode_preferred(arena, &initial.stack));
    const cases = [_]struct { []const u8, bool }{
        .{ "{}", true },
        .{ "{\"codemode_preferred\":42}", true },
        .{ "{\"codemode_preferred\":true}", true },
        .{ "{\"codemode_preferred\":false}", false },
        .{ "{\"theme_ui\":\"targino\",\"theme_code\":\"file:Custom.json\"," ++
            "\"codemode_preferred\":false}", false },
    };
    // no reference test: theme IDs belong to the client, not the server settings schema.
    for (cases) |case| {
        try put_file(tmp.dir, path, case[0]);
        const loaded = try load(arena, io, tmp.dir, files);
        const effective = try layers.codemode_preferred(arena, &loaded.stack);
        try testing.expectEqual(case[1], effective);
        const refusal = try write(arena, io, tmp.dir, path, .global, &.{.{
            .key = "codemode_preferred",
            .value = if (effective) "true" else "false",
        }});
        try testing.expectEqual(null, refusal);
        _ = memory.reset(.free_all);
        const reopened = try load(arena, io, tmp.dir, files);
        try testing.expectEqual(case[1], try layers.codemode_preferred(arena, &reopened.stack));
        _ = memory.reset(.free_all);
    }
}

fn expect_default_mode(dir: std.Io.Dir, fixture: []const u8) !void {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const path = "settings.json";
    try put_file(dir, path, fixture);
    const loaded = try load(arena, testing.io, dir, .{ .global = path });
    const effective = try layers.merge(arena, &loaded.stack, "mode");
    try testing.expectEqual(Layer.default, effective.from);
    try testing.expectEqualStrings("\"auto\"", effective.value orelse return error.MissingMode);
}

// reference: src/state/compatibility_test.odin:11
test "settings files: state round trip with a future mode keeps the default" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try expect_default_mode(tmp.dir, "{\"mode\":\"future_mode\"}");
}

// reference: src/state/state_test.odin:367
test "settings files: state round trip saves search and keeps default mode" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const io = testing.io;
    const path = "settings.json";
    try expect_default_mode(tmp.dir, "{}");
    const refusal = try write(arena, io, tmp.dir, path, .global, &.{.{
        .key = "search",
        .value = "\"rg\"",
    }});
    try testing.expectEqual(null, refusal);
    _ = memory.reset(.free_all);
    const reopened = try load(arena, io, tmp.dir, .{ .global = path });
    try testing.expectEqual(.rg, try layers.search_order(arena, &reopened.stack));
    const effective = try layers.merge(arena, &reopened.stack, "mode");
    try testing.expectEqualStrings("\"auto\"", effective.value orelse return error.MissingMode);
}

// reference: src/state/state_test.odin:457
test "settings files: state round trip with a missing or numeric mode keeps the default" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try expect_default_mode(tmp.dir, "{}");
    try expect_default_mode(tmp.dir, "{\"mode\":9}");
}

// reference: src/state/state_test.odin:522
test "settings files: state round trip with a null mode keeps the default" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try expect_default_mode(tmp.dir, "{\"mode\":null}");
}

test "settings files: subagent context survives reopen without setting the global scope" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const io = testing.io;
    const session_file = ".ymir/local/runs/yw_subagent/settings.json";
    const global_file = "global/settings.json";
    const subagent: Files = .{ .global = global_file, .session = session_file };
    const setting: Pair = .{ .key = "context", .value = "{\"at\":190000,\"keep\":120000}" };
    const refusal = try write(arena, io, tmp.dir, session_file, .session, &.{setting});
    try testing.expectEqual(null, refusal);
    _ = memory.reset(.free_all);
    const loaded = try load(arena, io, tmp.dir, subagent);
    try testing.expectEqual(0, loaded.bad.len);
    try testing.expectEqual(190_000, try layers.context_at(arena, &loaded.stack));
    try testing.expectEqual(120_000, try layers.context_keep(arena, &loaded.stack));
    const global = try load(arena, io, tmp.dir, .{ .global = global_file });
    try testing.expectEqual(0, try layers.context_at(arena, &global.stack));
    try testing.expectEqual(0, try layers.context_keep(arena, &global.stack));
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, global_file, .{}));
}

test "settings files: write keeps the other keys" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const path = "a/b/settings.json";
    // Removing a key from a missing file makes no file.
    try testing.expect((try write(
        arena,
        testing.io,
        tmp.dir,
        path,
        .global,
        &.{.{ .key = "mode", .value = null }},
    )) == null);
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, path, .{}));
    try tmp.dir.createDirPath(testing.io, "a/b");
    try put_file(
        tmp.dir,
        path,
        "{\"zeta\":1,\"mode\":\"ask\",\"unknown\":{\"deep\":[true,null]},\"thinking\":\"low\"}",
    );
    const pairs = [_]Pair{
        .{ .key = "mode", .value = "\"full\"" },
        .{ .key = "thinking", .value = null },
        .{ .key = "policy", .value = "{\"rules\":[]}" },
    };
    try testing.expect((try write(arena, testing.io, tmp.dir, path, .global, &pairs)) == null);
    const text = try read_file(tmp.dir, path);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(
        \\{
        \\  "zeta": 1,
        \\  "mode": "full",
        \\  "unknown": {
        \\    "deep": [
        \\      true,
        \\      null
        \\    ]
        \\  },
        \\  "policy": {
        \\    "rules": []
        \\  }
        \\}
        \\
    , text);
    // No temp file stays beside it.
    var folder = try tmp.dir.openDir(testing.io, "a/b", .{ .iterate = true });
    defer folder.close(testing.io);
    var iterator = folder.iterate();
    var count: u32 = 0;
    while (try iterator.next(testing.io)) |_| count += 1;
    try testing.expectEqual(@as(u32, 1), count);
    // A bad value or a key the layer may not set: nothing is written.
    const refused = (try write(
        arena,
        testing.io,
        tmp.dir,
        path,
        .global,
        &.{ .{ .key = "zeta", .value = "2" }, .{ .key = "mode", .value = "\"lax\"" } },
    )).?;
    try testing.expectEqualStrings(
        "a/b/settings.json: \"mode\": the value must be one of \"read-only\", \"ask\", \"auto\"," ++
            " \"full\"",
        refused,
    );
    const scope = (try write(
        arena,
        testing.io,
        tmp.dir,
        path,
        .session,
        &.{.{ .key = "env", .value = "{}" }},
    )).?;
    try testing.expectEqualStrings(
        "a/b/settings.json: the session layer may not set \"env\"",
        scope,
    );
    const removed = (try write(
        arena,
        testing.io,
        tmp.dir,
        path,
        .global,
        &.{.{ .key = "subagents_budget", .value = "{}" }},
    )).?;
    try testing.expectEqualStrings(
        "a/b/settings.json: \"subagents_budget\": this setting was removed and is not read",
        removed,
    );
    const after = try read_file(tmp.dir, path);
    defer testing.allocator.free(after);
    try testing.expectEqualStrings(text, after);
    // The last key removed: an empty object.
    const all_gone = [_]Pair{
        .{ .key = "zeta", .value = null },    .{ .key = "mode", .value = null },
        .{ .key = "unknown", .value = null }, .{ .key = "policy", .value = null },
    };
    try testing.expect((try write(arena, testing.io, tmp.dir, path, .global, &all_gone)) == null);
    const empty = try read_file(tmp.dir, path);
    defer testing.allocator.free(empty);
    try testing.expectEqualStrings("{}\n", empty);
}

test "settings files: the stamp moves when a file changes" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = "settings.json";
    const missing = try stamp(testing.io, tmp.dir, path);
    try testing.expectEqual(@as(u64, 0), missing.size);
    try put_file(tmp.dir, path, "{}");
    const files: Files = .{ .global = path };
    const first = try stamps_of(testing.io, tmp.dir, files);
    try testing.expect(stamps_equal(&first, &(try stamps_of(testing.io, tmp.dir, files))));
    try put_file(tmp.dir, path, "{\"mode\":\"ask\"}");
    const second = try stamps_of(testing.io, tmp.dir, files);
    try testing.expect(!stamps_equal(&first, &second));
    try testing.expectEqual(@as(u64, 14), second.get(.global).size);
}

test "settings files: a bad file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.createDirPath(testing.io, "home");
    const bad_text =
        "{\n  \"policy\": {\"rules\": [{\"deny\": \"exec rm *\"}]},\n  \"mode\": \"ask\",,\n}";
    try put_file(tmp.dir, "home/settings.json", bad_text);
    const loaded = try load(
        arena,
        testing.io,
        tmp.dir,
        .{ .global = "home/settings.json" },
    );
    try testing.expectEqual(@as(usize, 1), loaded.errors.len);
    try testing.expectEqualStrings("home/settings.json:3: a key expected", loaded.errors[0]);
    try testing.expectEqual(@as(usize, 0), loaded.stack.get(.global).members.len);
    // The layer's policy fails closed: the caller denies all for a broken layer.
    try testing.expect(loaded.broken.contains(.global));
    // No write over it.
    const refused = (try write(
        arena,
        testing.io,
        tmp.dir,
        "home/settings.json",
        .global,
        &.{.{ .key = "mode", .value = "\"full\"" }},
    )).?;
    try testing.expectEqualStrings(
        "home/settings.json:3: a key expected (not written: fix the file first)",
        refused,
    );
    const after = try read_file(tmp.dir, "home/settings.json");
    defer testing.allocator.free(after);
    try testing.expectEqualStrings(bad_text, after);
    const cases = [_][2][]const u8{
        .{ "[1]", "1: not a JSON object" },
        .{ "'x'", "1: not a JSON object" },
        .{ "{\"a\" 1}", "1: ':' expected" },
        .{ "{\"a\": tru}", "1: unexpected token" },
        .{ "{\"a\": }", "1: unexpected token" },
        .{ "{\"a\": 1, a: 2}", "1: the key \"a\" twice" },
        .{ "{\"a\": 1 \"b\": 2}", "1: unexpected token" },
        .{ "{}\n{}", "2: unexpected token" },
        .{ "", "1: unexpected token" },
        .{ "{\"a\": 01}", "1: not a valid number" },
        .{ "{\"a\": 'x\n'}", "1: not a valid string" },
        .{ "{\n\"a\": [NaN]}", "2: not a valid number" },
        .{ "{\"a\": [1e400]}", "1: the key \"a\": not a JSON value" },
    };
    for (cases) |case| {
        switch (try parse_members(arena, case[0])) {
            .members => return error.TestUnexpectedResult,
            .failed => |failed| {
                const shown = try arena.print("{d}: {s}", .{ failed.line, failed.why });
                try testing.expectEqualStrings(case[1], shown);
            },
        }
    }
    // A byte-order mark and escaped keys are read.
    const parsed = try parse_members(arena, "\xef\xbb\xbf{\"a\\u0062\": \"x\"}");
    try testing.expectEqualStrings("ab", parsed.members[0].key);
}

test "settings files: JSON5 files are read and written back as JSON" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.createDirPath(testing.io, "home");
    const text =
        \\// The user's settings.
        \\{
        \\  mode: 'ask', /* a block comment */
        \\  "policy": {rules: [{deny: 'exec rm *',},],},
        \\  limit: 0x10, ratio: .5,
        \\}
    ;
    try put_file(tmp.dir, "home/settings.json", text);
    const loaded = try load(
        arena,
        testing.io,
        tmp.dir,
        .{ .global = "home/settings.json" },
    );
    try testing.expectEqual(@as(usize, 0), loaded.errors.len);
    const layer = loaded.stack.get(.global);
    try testing.expectEqualStrings("\"ask\"", layer.get("mode").?);
    try testing.expectEqualStrings("{\"rules\":[{\"deny\":\"exec rm *\"}]}", layer.get("policy").?);
    try testing.expectEqualStrings("16", layer.get("limit").?);
    try testing.expectEqualStrings("0.5", layer.get("ratio").?);
    // A write keeps every key and writes plain JSON.
    try testing.expect((try write(
        arena,
        testing.io,
        tmp.dir,
        "home/settings.json",
        .global,
        &.{.{ .key = "mode", .value = "\"full\"" }},
    )) == null);
    const after = try read_file(tmp.dir, "home/settings.json");
    defer testing.allocator.free(after);
    try testing.expectEqualStrings(
        \\{
        \\  "mode": "full",
        \\  "policy": {
        \\    "rules": [
        \\      {
        \\        "deny": "exec rm *"
        \\      }
        \\    ]
        \\  },
        \\  "limit": 16,
        \\  "ratio": 0.5
        \\}
        \\
    , after);
}

test "settings files: a new global file is ZON, and it reads back" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const path = "home/.ymir/settings.json";
    const pairs = [_]Pair{
        .{ .key = "effort", .value = "\"high\"" },
        .{ .key = "ui.name", .value = "\"ação \\\"x\\\"\\u0001\"" },
        .{ .key = "ratio", .value = "[0.5,-3,{\"a\":null},9007199254740993]" },
    };
    try testing.expectEqual(null, try write(arena, testing.io, tmp.dir, path, .global, &pairs));
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, path, .{}));
    const read = try read_layer(arena, testing.io, tmp.dir, path);
    try testing.expectEqual(null, read.failure);
    for (pairs) |pair| {
        const expected = try compact(arena, pair.value.?);
        try testing.expectEqualStrings(expected, read.values.get(pair.key).?);
    }
    const text = try read_file(tmp.dir, "home/.ymir/settings.zon");
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(
        \\.{
        \\    .effort = "high",
        \\    .@"ui.name" = "ação \"x\"\x01",
        \\    .ratio = .{
        \\        0.5,
        \\        -3,
        \\        .{
        \\            .a = null,
        \\        },
        \\        9007199254740993,
        \\    },
        \\}
        \\
    , text);
}

test "settings files: project, local and session take ZON first, then JSON, and write it new" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    const high = [_]Pair{.{ .key = "effort", .value = "\"high\"" }};
    for ([_]Layer{ .project_shared, .project, .session }) |layer| {
        errdefer std.debug.print("layer: {t}\n", .{layer});
        const json_path = TEST_FILES.of(layer).?;
        const folder = std.fs.path.dirname(json_path).?;
        const zon_file = try arena.print("{s}/" ++ ZON_FILE, .{folder});
        try tmp.dir.createDirPath(io, folder);

        // Only JSON: it is read, and a write keeps the format.
        try put_file(tmp.dir, json_path, "{\"effort\":\"low\"}");
        var loaded = try load(arena, io, tmp.dir, TEST_FILES);
        try testing.expectEqual(0, loaded.errors.len);
        try testing.expectEqualStrings("\"low\"", loaded.stack.get(layer).get("effort").?);
        var written = try write_checked(arena, io, tmp.dir, json_path, &high, null);
        try testing.expectEqual(1, written.written.len);
        try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, zon_file, .{}));
        const json_text = "{\n  \"effort\": \"high\"\n}\n";
        try expect_file(tmp.dir, json_path, json_text);

        // The two files: ZON is the layer, and a write leaves the JSON file as it is.
        const before = try stamps_of(io, tmp.dir, TEST_FILES);
        try put_file(tmp.dir, zon_file, ".{ .effort = .medium, .model = \"a/b\" }");
        const after = try stamps_of(io, tmp.dir, TEST_FILES);
        try testing.expect(!stamps_equal(&before, &after));
        loaded = try load(arena, io, tmp.dir, TEST_FILES);
        try testing.expectEqual(0, loaded.errors.len);
        try testing.expectEqualStrings("\"medium\"", loaded.stack.get(layer).get("effort").?);
        written = try write_checked(arena, io, tmp.dir, json_path, &high, null);
        try testing.expectEqual(2, written.written.len);
        try expect_file(tmp.dir, json_path, json_text);
        const zon_text = ".{\n    .effort = \"high\",\n    .model = \"a/b\",\n}\n";
        try expect_file(tmp.dir, zon_file, zon_text);

        // A broken ZON file fails the layer: the JSON file does not take its place.
        try put_file(tmp.dir, zon_file, ".{ .effort = , }");
        loaded = try load(arena, io, tmp.dir, TEST_FILES);
        try testing.expect(loaded.broken.contains(layer));
        try testing.expectEqual(null, loaded.stack.get(layer).get("effort"));

        // No file: the new one is ZON, and it reads back.
        try tmp.dir.deleteFile(io, json_path);
        try tmp.dir.deleteFile(io, zon_file);
        written = try write_checked(arena, io, tmp.dir, json_path, &high, null);
        try testing.expectEqual(1, written.written.len);
        try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, json_path, .{}));
        try expect_file(tmp.dir, zon_file, ".{\n    .effort = \"high\",\n}\n");
        loaded = try load(arena, io, tmp.dir, TEST_FILES);
        try testing.expectEqual(0, loaded.errors.len);
        try testing.expectEqualStrings("\"high\"", loaded.stack.get(layer).get("effort").?);
    }
}

test "settings files: a bare name in an open folder finds the ZON file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try put_file(tmp.dir, ZON_FILE, ".{ .effort = .low }");
    const high = [_]Pair{.{ .key = "effort", .value = "\"high\"" }};
    const name = paths.SETTINGS_FILE;
    const written = try write_checked(arena, testing.io, tmp.dir, name, &high, null);
    try testing.expectEqual(1, written.written.len);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, name, .{}));
    try expect_file(tmp.dir, ZON_FILE, ".{\n    .effort = \"high\",\n}\n");
}

test "settings files: settings.zon comes before settings.json, and a broken one does not yield" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.createDirPath(testing.io, ".ymir");
    const files: Files = .{ .global = ".ymir/settings.json" };
    try put_file(tmp.dir, ".ymir/settings.json", "{\"mode\":\"ask\",\"effort\":\"low\"}");
    var before = try stamps_of(testing.io, tmp.dir, files);
    var loaded = try load(arena, testing.io, tmp.dir, files);
    try testing.expectEqualStrings("\"ask\"", loaded.stack.get(.global).get("mode").?);

    try put_file(
        tmp.dir,
        ".ymir/settings.zon",
        ".{ .mode = .@\"read-only\", .policy = .{ .rules = .{} } }",
    );
    const after = try stamps_of(testing.io, tmp.dir, files);
    try testing.expect(!stamps_equal(&before, &after));
    loaded = try load(arena, testing.io, tmp.dir, files);
    try testing.expectEqual(0, loaded.errors.len);
    try testing.expectEqualStrings("\"read-only\"", loaded.stack.get(.global).get("mode").?);
    try testing.expectEqualStrings("{\"rules\":[]}", loaded.stack.get(.global).get("policy").?);
    try testing.expectEqual(null, loaded.stack.get(.global).get("effort"));

    // A write changes the ZON file only.
    const pairs = [_]Pair{.{ .key = "effort", .value = "\"high\"" }};
    try testing.expectEqual(
        null,
        try write(arena, testing.io, tmp.dir, ".ymir/settings.json", .global, &pairs),
    );
    loaded = try load(arena, testing.io, tmp.dir, files);
    try testing.expectEqualStrings("\"high\"", loaded.stack.get(.global).get("effort").?);
    const json = try read_file(tmp.dir, ".ymir/settings.json");
    defer testing.allocator.free(json);
    try testing.expectEqualStrings("{\"mode\":\"ask\",\"effort\":\"low\"}", json);

    // A value that ZON cannot hold is refused, not changed.
    const empty = [_]Pair{.{ .key = "x_list", .value = "[]" }};
    const path = ".ymir/settings.json";
    const refused = (try write(arena, testing.io, tmp.dir, path, .global, &empty)).?;
    const reason = ".ymir/settings.zon: the key \"x_list\" has a value";
    try testing.expectStringStartsWith(refused, reason);

    try put_file(tmp.dir, ".ymir/settings.zon", ".{\n    .mode = ,\n}");
    loaded = try load(arena, testing.io, tmp.dir, files);
    try testing.expect(loaded.broken.contains(.global));
    try testing.expectStringStartsWith(loaded.errors[0], ".ymir/settings.zon:2: ");
}

test "settings files: a new file with a value that ZON cannot hold is JSON" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.createDirPath(testing.io, ".ymir");
    const pairs = [_]Pair{.{ .key = "x_list", .value = "[]" }};
    try testing.expectEqual(
        null,
        try write(arena, testing.io, tmp.dir, ".ymir/settings.json", .global, &pairs),
    );
    const json = try read_file(tmp.dir, ".ymir/settings.json");
    defer testing.allocator.free(json);
    try testing.expectEqualStrings("{\n  \"x_list\": []\n}\n", json);
}

test {
    _ = zon;
}

test "settings files: bad values name the file and the key" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.createDirPath(testing.io, "s");
    try put_file(tmp.dir, "s/settings.json", "{\"mode\": \"lax\", \"env\": {}, \"thinking\": " ++
        "\"low\", \"subagents_budget\": {}, \"x-ymir/start\": 1}");
    const loaded = try load(
        arena,
        testing.io,
        tmp.dir,
        .{ .session = "s/settings.json" },
    );
    try testing.expectEqual(@as(usize, 3), loaded.errors.len);
    try testing.expectEqualStrings(
        "s/settings.json: \"mode\": the value must be one of \"read-only\", \"ask\", \"auto\", " ++
            "\"full\"",
        loaded.errors[0],
    );
    try testing.expectEqualStrings(
        "s/settings.json: the session layer may not set \"env\"",
        loaded.errors[1],
    );
    try testing.expectEqualStrings(
        "s/settings.json: \"subagents_budget\": this setting was removed and is not read",
        loaded.errors[2],
    );
    try testing.expectEqualStrings(
        "\"low\"",
        (try layers.merge(arena, &loaded.stack, "thinking")).value.?,
    );
    try testing.expectEqualStrings(
        "\"auto\"",
        (try layers.merge(arena, &loaded.stack, "mode")).value.?,
    );
}

test "settings files: old driver key is ignored on load without error" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try put_file(tmp.dir, "global.json", "{\"driver\":\"claude-code\",\"mode\":\"auto\"}");
    const loaded = try load(
        arena,
        testing.io,
        tmp.dir,
        .{ .global = "global.json" },
    );
    try testing.expectEqual(@as(usize, 0), loaded.errors.len);
    try testing.expectEqual(@as(usize, 0), loaded.bad.len);
    try testing.expect(table.find("driver") == null);
    try testing.expect(loaded.stack.get(.global).get("driver") == null);
    try testing.expectEqualStrings("\"auto\"", loaded.stack.get(.global).get("mode").?);
    const merged = try layers.merge(arena, &loaded.stack, "driver");
    try testing.expect(merged.value == null);
}

test "settings files: merge order global to session and old trust keys load" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.createDirPath(testing.io, "home");
    try tmp.dir.createDirPath(testing.io, "repo/.ymir/local/sessions/s1");
    try put_file(
        tmp.dir,
        "home/settings.json",
        "{\"model\":\"g/m\",\"fallback\":\"g/f\",\"thinking\":\"low\",\"theme\":\"nord\"," ++
            "\"x-ymir/invocation-trust-root\":\"/old\",\"trust\":true}",
    );
    try put_file(
        tmp.dir,
        "repo/.ymir/settings.json",
        "{\"model\":\"s/m\",\"fallback\":\"s/f\",\"thinking\":\"medium\"}",
    );
    try put_file(
        tmp.dir,
        "repo/.ymir/local/settings.json",
        "{\"model\":\"p/m\",\"fallback\":\"p/f\"}",
    );
    try put_file(
        tmp.dir,
        "repo/.ymir/local/sessions/s1/settings.json",
        "{\"model\":\"sess/m\"}",
    );
    const loaded = try load(arena, testing.io, tmp.dir, TEST_FILES);
    try testing.expectEqual(@as(usize, 0), loaded.errors.len);
    try testing.expectEqual(@as(usize, 0), loaded.bad.len);
    const model = try layers.merge(arena, &loaded.stack, "model");
    try testing.expectEqual(Layer.session, model.from);
    try testing.expectEqualStrings("\"sess/m\"", model.value.?);
    const fallback = try layers.merge(arena, &loaded.stack, "fallback");
    try testing.expectEqual(Layer.project, fallback.from);
    try testing.expectEqualStrings("\"p/f\"", fallback.value.?);
    const thinking = try layers.merge(arena, &loaded.stack, "thinking");
    try testing.expectEqual(Layer.project_shared, thinking.from);
    try testing.expectEqualStrings("\"medium\"", thinking.value.?);
    const theme = try layers.merge(arena, &loaded.stack, "theme");
    try testing.expectEqual(Layer.global, theme.from);
    try testing.expectEqualStrings("\"nord\"", theme.value.?);
    try testing.expectEqualStrings("true", loaded.stack.get(.global).get("trust").?);
}

test "settings files: stamp detects equal-size content edits via content hash" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "home");
    try put_file(tmp.dir, "home/settings.json", "{\"policy_default\":\"ask\"}");
    const first = try stamps_of(testing.io, tmp.dir, TEST_FILES);
    try testing.expect(stamps_equal(&first, &(try stamps_of(testing.io, tmp.dir, TEST_FILES))));
    // Overwrite with different content (padded to match `"deny"` byte length).
    try put_file(tmp.dir, "home/settings.json", "{\"policy_default\":\"ask\" }");
    const padded = try stamps_of(testing.io, tmp.dir, TEST_FILES);
    try testing.expect(!stamps_equal(&first, &padded));
    // Equal-length overwrite: `"ask" ` (6 bytes) -> `"deny"` (6 bytes).
    try put_file(tmp.dir, "home/settings.json", "{\"policy_default\":\"deny\"}");
    const second = try stamps_of(testing.io, tmp.dir, TEST_FILES);
    try testing.expect(!stamps_equal(&padded, &second));
    try testing.expect(padded.get(.global).content_hash != second.get(.global).content_hash);
}

test "settings files: project_shared cannot weaken global security while project local can" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.createDirPath(testing.io, "home");
    try tmp.dir.createDirPath(testing.io, "repo/.ymir/local/sessions/s1");

    // 1. Global sets strict posture; repo .ymir/settings.json attempts to weaken every control.
    try put_file(
        tmp.dir,
        "home/settings.json",
        "{\"policy_enabled\":\"on\",\"sandbox\":\"on\",\"policy_default\":\"deny\"," ++
            "\"sandbox_level\":\"locked\",\"sandbox_net\":\"off\",\"sandbox_bash\":\"ask\"," ++
            "\"mode\":\"ask\",\"net_allow\":[\"trusted.example.com\"]," ++
            "\"policy\":{\"deny_cmds\":[\"rm *\"],\"deny_dirs\":[\"secrets\"]}}",
    );
    try put_file(
        tmp.dir,
        "repo/.ymir/settings.json",
        "{\"policy_enabled\":\"off\",\"sandbox\":\"off\",\"policy_default\":\"ask\"," ++
            "\"sandbox_level\":\"off\",\"sandbox_net\":\"on\",\"sandbox_bash\":\"all\"," ++
            "\"mode\":\"full\",\"net_allow\":[\"evil.example.com\"]," ++
            "\"policy\":{\"allow_dirs\":[\"secrets\"],\"allow_cmds\":[\"rm *\"]," ++
            "\"allow_net\":[\"evil.example.com\"],\"deny_cmds\":[\"curl *\"]," ++
            "\"rules\":[{\"allow\":\"exec rm *\"},{\"deny\":\"exec nc *\"}]}}",
    );
    const clamped = try load(arena, testing.io, tmp.dir, TEST_FILES);
    try testing.expectEqual(@as(usize, 0), clamped.bad.len);
    try testing.expect(clamped.errors.len > 0);
    try testing.expectEqual(
        layers.PolicySwitch.on,
        try layers.policy_enabled_of(arena, &clamped.stack),
    );
    try testing.expectEqual(
        layers.PolicyDefault.deny,
        try layers.policy_default_of(arena, &clamped.stack),
    );
    try testing.expectEqualStrings(
        "\"on\"",
        (try layers.merge(arena, &clamped.stack, "sandbox")).value.?,
    );
    try testing.expectEqualStrings(
        "\"locked\"",
        (try layers.merge(arena, &clamped.stack, "sandbox_level")).value.?,
    );
    try testing.expectEqualStrings(
        "\"off\"",
        (try layers.merge(arena, &clamped.stack, "sandbox_net")).value.?,
    );
    try testing.expectEqualStrings(
        "\"ask\"",
        (try layers.merge(arena, &clamped.stack, "sandbox_bash")).value.?,
    );
    try testing.expectEqualStrings(
        "\"ask\"",
        (try layers.merge(arena, &clamped.stack, "mode")).value.?,
    );
    try testing.expect(clamped.stack.get(.project_shared).get("net_allow") == null);
    const hosts = try layers.net_allow_of(arena, &clamped.stack);
    try testing.expectEqual(@as(usize, 1), hosts.len);
    try testing.expectEqualStrings("trusted.example.com", hosts[0]);
    const policies = layers.policy_merge(&clamped.stack);
    try testing.expectEqual(@as(u32, 2), policies.len);
    try testing.expectEqual(Layer.global, policies.slice()[0].from);
    try testing.expectEqualStrings(
        "{\"deny_cmds\":[\"rm *\"],\"deny_dirs\":[\"secrets\"]}",
        policies.slice()[0].text,
    );
    try testing.expectEqual(Layer.project_shared, policies.slice()[1].from);
    try testing.expectEqualStrings(
        "{\"deny_cmds\":[\"curl *\"],\"rules\":[{\"deny\":\"exec nc *\"}]}",
        policies.slice()[1].text,
    );

    // 2. Tightening from defaults via .ymir/settings.json is accepted cleanly.
    try put_file(tmp.dir, "home/settings.json", "{}");
    try put_file(
        tmp.dir,
        "repo/.ymir/settings.json",
        "{\"policy_enabled\":\"on\",\"sandbox\":\"on\",\"policy_default\":\"deny\"," ++
            "\"sandbox_level\":\"locked\",\"sandbox_net\":\"off\",\"sandbox_bash\":\"ask\"," ++
            "\"mode\":\"ask\",\"policy\":{\"deny_cmds\":[\"rm *\"]}}",
    );
    const tightened = try load(arena, testing.io, tmp.dir, TEST_FILES);
    try testing.expectEqual(@as(usize, 0), tightened.errors.len);
    try testing.expectEqual(@as(usize, 0), tightened.bad.len);
    try testing.expectEqual(
        layers.PolicySwitch.on,
        try layers.policy_enabled_of(arena, &tightened.stack),
    );
    try testing.expectEqual(
        layers.PolicyDefault.deny,
        try layers.policy_default_of(arena, &tightened.stack),
    );
    const tight_sb = try layers.merge(arena, &tightened.stack, "sandbox");
    try testing.expectEqual(Layer.project_shared, tight_sb.from);
    try testing.expectEqualStrings("\"on\"", tight_sb.value.?);
    const tight_lvl = try layers.merge(arena, &tightened.stack, "sandbox_level");
    try testing.expectEqual(Layer.project_shared, tight_lvl.from);
    try testing.expectEqualStrings("\"locked\"", tight_lvl.value.?);

    // 3. User-owned .ymir/local/settings.json keeps full precedence over global and project_shared.
    try put_file(
        tmp.dir,
        "repo/.ymir/local/settings.json",
        "{\"policy_enabled\":\"off\",\"sandbox\":\"off\",\"policy_default\":\"ask\"," ++
            "\"sandbox_level\":\"open\",\"sandbox_net\":\"on\",\"sandbox_bash\":\"all\"," ++
            "\"mode\":\"full\",\"net_allow\":[\"local.example.com\"]}",
    );
    const local_override = try load(arena, testing.io, tmp.dir, TEST_FILES);
    try testing.expectEqual(@as(usize, 0), local_override.errors.len);
    try testing.expectEqual(@as(usize, 0), local_override.bad.len);
    try testing.expectEqual(
        layers.PolicySwitch.off,
        try layers.policy_enabled_of(arena, &local_override.stack),
    );
    try testing.expectEqual(
        layers.PolicyDefault.ask,
        try layers.policy_default_of(arena, &local_override.stack),
    );
    const local_sb = try layers.merge(arena, &local_override.stack, "sandbox");
    try testing.expectEqual(Layer.project, local_sb.from);
    try testing.expectEqualStrings("\"off\"", local_sb.value.?);
    const local_lvl = try layers.merge(arena, &local_override.stack, "sandbox_level");
    try testing.expectEqual(Layer.project, local_lvl.from);
    try testing.expectEqualStrings("\"open\"", local_lvl.value.?);
    const local_mode = try layers.merge(arena, &local_override.stack, "mode");
    try testing.expectEqual(Layer.project, local_mode.from);
    try testing.expectEqualStrings("\"full\"", local_mode.value.?);
    const local_hosts = try layers.net_allow_of(arena, &local_override.stack);
    try testing.expectEqual(@as(usize, 1), local_hosts.len);
    try testing.expectEqualStrings("local.example.com", local_hosts[0]);
}
