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

/// An empty reason admits a canonical path. A denial is not a grant to reveal the path.
pub const ReadScope = struct {
    context: *anyopaque,
    check: *const fn (*anyopaque, Allocator, []const u8) Allocator.Error![]const u8,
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

pub fn canonical(
    arena: Allocator,
    checkout: []const u8,
    raw: []const u8,
) Allocator.Error![]const u8 {
    return std.fs.path.resolve(arena, &.{ checkout, raw });
}

/// The project folder on disk.
pub const DiskTree = struct {
    io: std.Io,
    root: std.Io.Dir,

    const VTABLE: Tree.VTable = .{ .kind = kind, .list = list, .read = read };

    pub fn tree(disk: *DiskTree) Tree {
        return .{ .context = disk, .vtable = &VTABLE };
    }

    const Parent = struct { dir: std.Io.Dir, name: []const u8, owned: bool };

    // Do not follow links in any component, not just at the leaf.
    fn parent(disk: *DiskTree, path: []const u8) ?Parent {
        const absolute = std.fs.path.isAbsolute(path);
        var dir = disk.root;
        var owned = false;
        if (absolute) {
            dir = std.Io.Dir.openDirAbsolute(disk.io, "/", .{}) catch return null;
            owned = true;
        }
        var parts = std.mem.tokenizeScalar(u8, path, '/');
        while (parts.next()) |name| {
            if (std.mem.eql(u8, name, "..")) {
                if (owned) dir.close(disk.io);
                return null;
            }
            if (parts.peek() == null) return .{ .dir = dir, .name = name, .owned = owned };
            const next = dir.openDir(disk.io, name, .{ .follow_symlinks = false });
            if (owned) dir.close(disk.io);
            dir = next catch return null;
            owned = true;
        }
        return .{ .dir = dir, .name = ".", .owned = owned };
    }

    fn kind(context: *anyopaque, path: []const u8) ?Kind {
        const disk: *DiskTree = @ptrCast(@alignCast(context));
        const directory = disk.parent(path) orelse return null;
        defer if (directory.owned) directory.dir.close(disk.io);
        const stat = directory.dir.statFile(
            disk.io,
            directory.name,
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
        const directory = disk.parent(path) orelse return out.items;
        defer if (directory.owned) directory.dir.close(disk.io);
        var dir = directory.dir.openDir(
            disk.io,
            directory.name,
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
        const directory = disk.parent(path) orelse return .{ .missing = true };
        defer if (directory.owned) directory.dir.close(disk.io);
        const file = directory.dir.openFile(disk.io, directory.name, .{
            .allow_directory = false,
            .follow_symlinks = false,
        }) catch return .{ .missing = true };
        defer file.close(disk.io);
        var reader = file.reader(disk.io, &.{});
        const data = reader.interface.allocRemaining(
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
