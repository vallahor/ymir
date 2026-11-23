//! The file tree seam of scout: it lists folders and reads files of the project through a
//! `Tree` passed in. `DiskTree` is the project folder on disk; a test gives a tree in memory.
//! Paths are relative to the project root, with `/` between parts; the root is ".".
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

pub const Kind = enum { file, directory };

pub const Entry = struct {
    name: []const u8,
    kind: Kind,
};

pub const Read = struct {
    data: []const u8 = "",
    /// The file is larger than the bytes asked for; data is empty.
    too_big: bool = false,
    /// The file could not be read; data is empty.
    missing: bool = false,
};

pub const Tree = struct {
    context: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// What `path` is; null when it does not exist, is a link or is something else.
        kind: *const fn (context: *anyopaque, path: []const u8) ?Kind,
        /// The files and folders in folder `path`, in any order; links and others left out.
        list: *const fn (
            context: *anyopaque,
            arena: Allocator,
            path: []const u8,
        ) Allocator.Error![]const Entry,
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

    pub fn list(tree: Tree, arena: Allocator, path: []const u8) Allocator.Error![]const Entry {
        return tree.vtable.list(tree.context, arena, path);
    }

    pub fn read(
        tree: Tree,
        arena: Allocator,
        path: []const u8,
        bytes_max: u32,
    ) Allocator.Error!Read {
        return tree.vtable.read(tree.context, arena, path, bytes_max);
    }
};

/// The project folder on disk.
pub const DiskTree = struct {
    io: std.Io,
    root: std.Io.Dir,

    const VTABLE: Tree.VTable = .{ .kind = kind, .list = list, .read = read };

    pub fn tree(disk: *DiskTree) Tree {
        return .{ .context = disk, .vtable = &VTABLE };
    }

    fn kind(context: *anyopaque, path: []const u8) ?Kind {
        const disk: *DiskTree = @ptrCast(@alignCast(context));
        const stat = disk.root.statFile(
            disk.io,
            path,
            .{ .follow_symlinks = false },
        ) catch return null;
        return switch (stat.kind) {
            .file => .file,
            .directory => .directory,
            else => null,
        };
    }

    fn list(context: *anyopaque, arena: Allocator, path: []const u8) Allocator.Error![]const Entry {
        const disk: *DiskTree = @ptrCast(@alignCast(context));
        var out: std.ArrayList(Entry) = .empty;
        var dir = disk.root.openDir(
            disk.io,
            path,
            .{ .iterate = true, .follow_symlinks = false },
        ) catch return out.items;
        defer dir.close(disk.io);
        var it = dir.iterate();
        while (it.next(disk.io) catch |err| list_end(err)) |entry| {
            const entry_kind: Kind = switch (entry.kind) {
                .file => .file,
                .directory => .directory,
                else => continue,
            };
            try out.append(arena, .{ .name = try arena.dupe(u8, entry.name), .kind = entry_kind });
        }
        return out.items;
    }

    fn read(
        context: *anyopaque,
        arena: Allocator,
        path: []const u8,
        bytes_max: u32,
    ) Allocator.Error!Read {
        const disk: *DiskTree = @ptrCast(@alignCast(context));
        const data = disk.root.readFileAlloc(
            disk.io,
            path,
            arena,
            .limited(@as(usize, bytes_max) + 1),
        ) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.StreamTooLong => return .{ .too_big = true },
            else => return .{ .missing = true },
        };
        if (data.len > bytes_max) return .{ .too_big = true };
        return .{ .data = data };
    }
};

/// A folder read that fails ends the list: the entries read so far stay.
fn list_end(err: std.Io.Dir.Iterator.Error) ?std.Io.Dir.Entry {
    std.log.debug("scout tree: folder read: {t}", .{err});
    return null;
}
