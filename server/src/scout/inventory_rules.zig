//! Ignore inputs use the same tree and read policy as the rows they filter.
const Rules = @This();
const std = @import("std");
const Allocator = std.mem.Allocator;
const Ignore = @import("../search/ignore.zig");
const Tree = @import("tree.zig").Tree;

pub const Levels = Ignore.Levels;
pub const NONE = Ignore.LEVELS_NONE;
pub const FILE_MAX = 256 * 1024;
ignore: Ignore = .{},
source_left: u32,
partial: bool = false,
git: bool = false,

pub fn enter(
    r: *Rules,
    arena: Allocator,
    tree: Tree,
    dir: []const u8,
    parent: Levels,
) Allocator.Error!Levels {
    var levels = parent;
    for (std.enums.values(Ignore.Kind)) |kind| {
        if (kind == .git and !r.git) continue;
        const path = try join(arena, dir, Ignore.FILE_NAMES.get(kind));
        levels.set(kind, try r.file(arena, tree, dir, path, parent.get(kind)));
    }
    return levels;
}

pub fn above(r: *Rules, arena: Allocator, tree: Tree, dir: []const u8) Allocator.Error!Levels {
    var levels = NONE;
    const external = std.fs.path.isAbsolute(dir);
    const base = if (external) dir else ".";
    const git = try join(arena, base, ".git");
    if ((try tree.denied(arena, git)).len == 0) {
        if (tree.kind(git)) |kind| {
            r.git = true;
            if (try r.exclude(arena, tree, base, git, kind)) |path| {
                levels.set(.git, try r.file(arena, tree, base, path, .none));
            }
        }
    }
    if (external or std.mem.eql(u8, dir, ".")) return levels;
    levels = try r.enter(arena, tree, ".", levels);
    var at: usize = 0;
    while (at < dir.len) {
        const slash = std.mem.findScalarPos(u8, dir, at, '/') orelse break;
        levels = try r.enter(arena, tree, dir[0..slash], levels);
        at = slash + 1;
    }
    return levels;
}

fn exclude(
    r: *Rules,
    arena: Allocator,
    tree: Tree,
    base: []const u8,
    marker: []const u8,
    kind: @import("tree.zig").Kind,
) Allocator.Error!?[]const u8 {
    if (kind == .directory) return try join(arena, marker, "info/exclude");
    const data = try r.read_input(arena, tree, marker) orelse return null;
    const line = data[0 .. std.mem.findScalar(u8, data, '\n') orelse data.len];
    const prefix = "gitdir:";
    if (!std.mem.startsWith(u8, line, prefix)) return null;
    const name = std.mem.trim(u8, line[prefix.len..], " \t\r");
    if (name.len == 0) return null;
    const control = try control_path(arena, tree, base, name);
    const path = try join(arena, control, "commondir");
    const common = if (try r.read_input(arena, tree, path)) |bytes|
        try control_path(arena, tree, control, std.mem.trim(u8, bytes, " \t\r\n"))
    else
        control;
    return try join(arena, common, "info/exclude");
}

fn control_path(
    arena: Allocator,
    tree: Tree,
    base: []const u8,
    name: []const u8,
) Allocator.Error![]const u8 {
    const paths = @import("tree.zig");
    const path = try std.fs.path.resolve(arena, &.{ tree.checkout, base, name });
    const slash = try paths.slash_path(arena, path);
    if (tree.checkout.len == 0) return slash;
    const checkout = try paths.slash_path(arena, tree.checkout);
    return paths.relative(checkout, slash) orelse slash;
}

fn file(
    r: *Rules,
    arena: Allocator,
    tree: Tree,
    dir: []const u8,
    path: []const u8,
    parent: Ignore.Level,
) Allocator.Error!Ignore.Level {
    const body = try r.read_input(arena, tree, path) orelse return parent;
    const base = if (std.mem.eql(u8, dir, ".")) "" else dir;
    const level = r.ignore.enter_text(arena, body, base, parent, null) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled, error.Timeout => unreachable,
        };
    if (level) |got| return got;
    r.partial = true;
    return parent;
}

fn read_input(
    r: *Rules,
    arena: Allocator,
    tree: Tree,
    path: []const u8,
) Allocator.Error!?[]const u8 {
    if ((try tree.denied(arena, path)).len != 0 or !r.ignore.reserve()) {
        r.partial = true;
        return null;
    }
    const body = try tree.read(arena, path, @min(FILE_MAX, r.source_left -| 1));
    if (body.missing) {
        r.ignore.release();
        // Unowned worktree metadata is not opened outside the inventory's held roots.
        if (body.refused) r.partial = true;
        return null;
    }
    if (body.too_big or body.data.len >= r.source_left) {
        r.partial = true;
        return null;
    }
    r.source_left -= @intCast(body.data.len);
    return body.data;
}

pub fn ignores(r: *const Rules, levels: Levels, path: []const u8, folder: bool) bool {
    return r.ignore.ignored_by(levels, path, folder);
}

pub fn join(arena: Allocator, dir: []const u8, name: []const u8) Allocator.Error![]const u8 {
    if (dir.len == 0 or std.mem.eql(u8, dir, ".")) return name;
    return arena.print("{s}/{s}", .{ std.mem.trimEnd(u8, dir, "/"), name });
}
