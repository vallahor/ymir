//! The file tree seam of scout: it lists folders and reads files of the project through a
//! `Tree` passed in. `DiskTree` is the project folder on disk; a test gives a tree in memory.
//! Paths are relative to the project root, with `/` between parts; the root is ".".
const std = @import("std");
const builtin = @import("builtin");
const confine = @import("../search/confine.zig");
const Allocator = std.mem.Allocator;

pub const Kind = enum { file, directory };

pub const Entry = struct {
    name: []const u8,
    kind: Kind,
};

pub const ListError = confine.OpenError || std.Io.Dir.OpenError || std.Io.Dir.Iterator.Error;
pub const Listing = struct {
    failure: ?ListError = null,
    entries: []const Entry = &.{},
    examined: u32 = 0,
    cut: bool = false,
};

pub const FileStamp = struct {
    size: u64,
    mtime: i96,
    ctime: i96,
    inode: std.Io.File.INode,

    pub fn from_stat(st: std.Io.File.Stat) ?FileStamp {
        if (st.kind != .file) return null;
        if (st.inode == 0 or st.ctime.nanoseconds == 0) return null;
        return .{
            .size = st.size,
            .mtime = st.mtime.nanoseconds,
            .ctime = st.ctime.nanoseconds,
            .inode = st.inode,
        };
    }
};

/// Bytes at the start of a file that decide if it is binary: one of them is NUL.
pub const BINARY_PROBE_BYTES: u32 = 8000;

fn is_binary(data: []const u8) bool {
    return std.mem.findScalar(u8, data[0..@min(data.len, BINARY_PROBE_BYTES)], 0) != null;
}

pub const Read = struct {
    data: []const u8 = "",
    stamp: ?FileStamp = null,
    /// The file is larger than the bytes asked for; data is empty.
    too_big: bool = false,
    /// The file could not be read; data is empty.
    missing: bool = false,
    /// The path did not open as a regular file. This is not a missing ignore file.
    refused: bool = false,
    /// `read_text` found a binary file; data is empty.
    binary: bool = false,
};
/// An empty reason admits a canonical path. A denial is not a grant to reveal the path.
pub const ReadScope = struct {
    context: *anyopaque,
    check: *const fn (*anyopaque, Allocator, []const u8) Allocator.Error![]const u8,
    /// The check of a path tool's read: a grant card names that tool. Null: `check`.
    tool_check: ?*const fn (*anyopaque, Allocator, Reader, []const u8) Allocator.Error![]const u8 =
        null,

    /// The tools that read through a scope.
    pub const Reader = enum { read, grep, find, ls, scout };

    pub fn tool_refusal(
        scope: ReadScope,
        arena: Allocator,
        reader: Reader,
        path: []const u8,
    ) Allocator.Error![]const u8 {
        const check = scope.tool_check orelse return scope.check(scope.context, arena, path);
        return check(scope.context, arena, reader, path);
    }
};

pub const Tree = struct {
    context: *anyopaque,
    vtable: *const VTable,
    checkout: []const u8 = "",
    read_scope: ?ReadScope = null,

    pub fn denied(tree: Tree, arena: Allocator, path: []const u8) Allocator.Error![]const u8 {
        const scope = tree.read_scope orelse return "";
        return scope.check(scope.context, arena, try canonical(arena, tree.checkout, path));
    }

    pub const VTable = struct {
        /// What `path` is; null when it does not exist, is a link or is something else.
        kind: *const fn (context: *anyopaque, path: []const u8) ?Kind,
        /// The files and folders in folder `path`, in any order; links and others left out.
        list: *const fn (
            context: *anyopaque,
            arena: Allocator,
            path: []const u8,
            entries_max: u32,
        ) Allocator.Error!Listing,
        /// The bytes of file `path`, at most `bytes_max`.
        read: *const fn (
            context: *anyopaque,
            arena: Allocator,
            path: []const u8,
            bytes_max: u32,
        ) Allocator.Error!Read,
    };

    pub fn kind(tree: Tree, path: []const u8) ?Kind {
        return tree.vtable.kind(tree.context, path);
    }

    pub fn list(
        tree: Tree,
        arena: Allocator,
        path: []const u8,
        entries_max: u32,
    ) Allocator.Error!Listing {
        return tree.vtable.list(tree.context, arena, path, entries_max);
    }

    /// Returns the underlying `DiskTree` when this tree is disk-backed, else null.
    pub fn as_disk(tree: Tree) ?*const DiskTree {
        if (tree.vtable != &DiskTree.VTABLE) return null;
        return @ptrCast(@alignCast(tree.context));
    }

    pub fn disk_copy(tree: Tree) ?DiskTree {
        if (tree.vtable != &DiskTree.VTABLE) return null;
        const disk: *const DiskTree = @ptrCast(@alignCast(tree.context));
        return disk.*;
    }

    pub fn read(
        tree: Tree,
        arena: Allocator,
        path: []const u8,
        bytes_max: u32,
    ) Allocator.Error!Read {
        return tree.vtable.read(tree.context, arena, path, bytes_max);
    }

    /// As `read`, but a binary file gives `binary` and no data. On disk only its first
    /// `BINARY_PROBE_BYTES` are read, and `arena` holds none of them.
    pub fn read_text(
        tree: Tree,
        arena: Allocator,
        path: []const u8,
        bytes_max: u32,
    ) Allocator.Error!Read {
        if (tree.as_disk()) |disk| return disk.read_file(arena, path, bytes_max, .text);
        const got = try tree.read(arena, path, bytes_max);
        return if (is_binary(got.data)) .{ .binary = true, .stamp = got.stamp } else got;
    }
};

pub fn canonical(
    arena: Allocator,
    checkout: []const u8,
    raw: []const u8,
) Allocator.Error![]const u8 {
    return std.fs.path.resolve(arena, &.{ checkout, raw });
}

/// An additional root already opened by the operation. Prefix uses Scout's slash paths.
pub const Pin = struct { prefix: []const u8, dir: std.Io.Dir };

/// Convert only the native path separators. A POSIX backslash is a filename byte.
pub fn slash_path(arena: Allocator, path: []const u8) Allocator.Error![]const u8 {
    if (builtin.os.tag != .windows) return path;
    const copy = try arena.dupe(u8, path);
    std.mem.replaceScalar(u8, copy, '\\', '/');
    return copy;
}

/// Match a whole path component in Scout's slash namespace.
pub fn relative(parent: []const u8, child: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, parent, child)) return "";
    if (!std.mem.startsWith(u8, child, parent)) return null;
    if (std.mem.endsWith(u8, parent, "/")) return child[parent.len..];
    if (child[parent.len] != '/') return null;
    return child[parent.len + 1 ..];
}

/// The project folder on disk and the operation's borrowed library handles.
pub const DiskTree = struct {
    io: std.Io,
    root: std.Io.Dir,
    pins: []const Pin = &.{},

    const VTABLE: Tree.VTable = .{ .kind = kind, .list = list, .read = read };

    pub fn tree(disk: *DiskTree) Tree {
        return .{ .context = disk, .vtable = &VTABLE };
    }

    pub const Location = struct { dir: std.Io.Dir, path: []const u8 };

    /// The handle and sub path that hold Scout path `path`; null: no handle holds it.
    pub fn locate(disk: *const DiskTree, path: []const u8) ?Location {
        for (disk.pins) |pin| {
            const tail = if (std.mem.eql(u8, pin.prefix, "."))
                if (std.fs.path.isAbsolute(path)) null else path
            else
                relative(pin.prefix, path);
            if (tail) |sub_path| return .{ .dir = pin.dir, .path = sub_path };
        }
        return .{ .dir = disk.root, .path = path };
    }
    /// Lightweight metadata stamp without opening/reading file bytes; null if unavailable.
    pub fn stat_stamp(disk: *const DiskTree, path: []const u8) ?FileStamp {
        const location = disk.locate(path) orelse return null;
        if (location.path.len == 0 or std.mem.eql(u8, location.path, ".")) return null;
        const st = location.dir.statFile(disk.io, location.path, .{}) catch return null;
        return FileStamp.from_stat(st);
    }

    fn kind(context: *anyopaque, path: []const u8) ?Kind {
        const disk: *DiskTree = @ptrCast(@alignCast(context));
        const location = disk.locate(path) orelse return null;
        if (location.path.len == 0 or std.mem.eql(u8, location.path, ".")) return .directory;
        const st = location.dir.statFile(disk.io, location.path, .{}) catch return null;
        return switch (st.kind) {
            .file => .file,
            .directory => .directory,
            else => null,
        };
    }
    fn list(
        context: *anyopaque,
        arena: Allocator,
        path: []const u8,
        entries_max: u32,
    ) Allocator.Error!Listing {
        const disk: *DiskTree = @ptrCast(@alignCast(context));
        const location = disk.locate(path) orelse return .{ .failure = error.Missing };
        const target = if (location.path.len == 0) "." else location.path;
        const dir = location.dir.openDir(disk.io, target, .{ .iterate = true }) catch |err|
            return .{ .failure = err };
        defer dir.close(disk.io);
        var out: std.ArrayList(Entry) = .empty;
        var it = dir.iterate();
        var examined: u32 = 0;
        while (it.next(disk.io) catch |err| return .{
            .failure = err,
            .entries = out.items,
            .examined = examined,
        }) |entry| {
            if (examined == entries_max) {
                return .{ .entries = out.items, .examined = examined, .cut = true };
            }
            examined += 1;
            if (entry.name.len == 0) continue;
            const visible: Kind = switch (entry.kind) {
                .file => .file,
                .directory => .directory,
                else => continue,
            };
            try out.append(arena, .{ .name = try arena.dupe(u8, entry.name), .kind = visible });
        }
        return .{ .entries = out.items, .examined = examined };
    }

    fn read(
        context: *anyopaque,
        arena: Allocator,
        path: []const u8,
        bytes_max: u32,
    ) Allocator.Error!Read {
        const disk: *DiskTree = @ptrCast(@alignCast(context));
        return disk.read_file(arena, path, bytes_max, .any);
    }

    fn read_file(
        disk: *const DiskTree,
        arena: Allocator,
        path: []const u8,
        bytes_max: u32,
        content: enum { any, text },
    ) Allocator.Error!Read {
        const location = disk.locate(path) orelse return .{ .missing = true, .refused = true };
        const file = confine.open_regular_path(
            disk.io,
            location.dir,
            location.path,
        ) catch |err| return .{
            .missing = true,
            .refused = err != error.Missing,
        };
        defer file.close(disk.io);
        if (file.stat(disk.io)) |st| {
            if (st.size > bytes_max and content == .any) return .{ .too_big = true };
            const stamp = FileStamp.from_stat(st);
            if (st.size == 0) return .{ .data = "", .stamp = stamp };
            const exact_len: usize = @intCast(st.size);
            var reader = file.reader(disk.io, &.{});
            var probe: [BINARY_PROBE_BYTES]u8 = undefined;
            const probe_len = if (content == .text) @min(exact_len, probe.len) else 0;
            const probed = reader.interface.readSliceShort(probe[0..probe_len]) catch
                return .{ .missing = true, .refused = true };
            const too_big = st.size > bytes_max;
            if (is_binary(probe[0..probed])) {
                return .{ .binary = true, .too_big = too_big, .stamp = stamp };
            }
            if (too_big) return .{ .too_big = true };
            const buf = try arena.alloc(u8, exact_len);
            @memcpy(buf[0..probed], probe[0..probed]);
            const rest = reader.interface.readSliceShort(buf[probed..]) catch
                return .{ .missing = true, .refused = true };
            const got = probed + rest;
            // Check whether the file grew past `bytes_max` while being read.
            if (got == exact_len and exact_len == bytes_max) {
                var extra: [1]u8 = undefined;
                const more = reader.interface.readSliceShort(&extra) catch 0;
                if (more > 0) return .{ .too_big = true };
            }
            return .{ .data = buf[0..got], .stamp = stamp };
        } else |_| {}
        var reader = file.reader(disk.io, &.{});
        const data = reader.interface.allocRemaining(
            arena,
            .limited(@as(usize, bytes_max) + 1),
        ) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.StreamTooLong => return .{ .too_big = true },
            else => return .{ .missing = true, .refused = true },
        };
        if (data.len > bytes_max) return .{ .too_big = true };
        if (content == .text and is_binary(data)) return .{ .binary = true };
        return .{ .data = data };
    }
};

test "scout tree: a text read of a binary file allocates nothing" {
    const testing = std.testing;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var bytes: [BINARY_PROBE_BYTES + 100]u8 = @splat('a');
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = &bytes });
    bytes[BINARY_PROBE_BYTES - 1] = 0;
    try tmp.dir.writeFile(io, .{ .sub_path = "a.bin", .data = &bytes });
    var disk: DiskTree = .{ .io = io, .root = tmp.dir };
    const tree = disk.tree();
    const binary = try tree.read_text(testing.failing_allocator, "a.bin", bytes.len);
    try testing.expect(binary.binary);
    try testing.expectEqual(0, binary.data.len);
    // A file over the limit says that it is binary too.
    const big = try tree.read_text(testing.failing_allocator, "a.bin", bytes.len - 1);
    try testing.expect(big.binary and big.too_big);
    const cut = try tree.read_text(testing.failing_allocator, "a.txt", bytes.len - 1);
    try testing.expect(cut.too_big);
    const text = try tree.read_text(testing.allocator, "a.txt", bytes.len);
    defer testing.allocator.free(text.data);
    bytes[BINARY_PROBE_BYTES - 1] = 'a';
    try testing.expectEqualStrings(&bytes, text.data);
}

test "scout tree: disk listing examines and allocates only within the entry bound" {
    const testing = std.testing;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "a", "b", "c" }) |name| {
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "" });
    }
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    var disk: DiskTree = .{ .io = io, .root = tmp.dir };
    const tree = disk.tree();
    const first = try tree.list(memory.allocator(), ".", 1);
    try testing.expectEqual(1, first.examined);
    try testing.expectEqual(1, first.entries.len);
    try testing.expect(first.cut);
    const exact = try tree.list(memory.allocator(), ".", 3);
    try testing.expectEqual(3, exact.examined);
    try testing.expectEqual(3, exact.entries.len);
    try testing.expect(!exact.cut);
}
