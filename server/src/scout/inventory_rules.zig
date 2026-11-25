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
    if ((try tree.denied(arena, git)).len == 0) r.git = tree.kind(git) != null;
    if (r.git) levels.set(
        .git,
        try r.file(
            arena,
            tree,
            base,
            try join(
                arena,
                git,
                "info/exclude",
            ),
            .none,
        ),
    );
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

fn file(
    r: *Rules,
    arena: Allocator,
    tree: Tree,
    dir: []const u8,
    path: []const u8,
    parent: Ignore.Level,
) Allocator.Error!Ignore.Level {
    if ((try tree.denied(arena, path)).len != 0 or !r.ignore.reserve()) {
        r.partial = true;
        return parent;
    }
    const body = try tree.read(arena, path, @min(FILE_MAX, r.source_left -| 1));
    if (body.missing) {
        r.ignore.release();
        return parent;
    }
    if (!body.too_big and body.data.len < r.source_left) {
        r.source_left -= @intCast(body.data.len);
        const base = if (std.mem.eql(u8, dir, ".")) "" else dir;
        const level = r.ignore.enter_text(arena, body.data, base, parent, null) catch |err|
            switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Canceled, error.Timeout => unreachable,
            };
        if (level) |got| return got;
    }
    r.partial = true;
    return parent;
}

pub fn ignores(r: *const Rules, levels: Levels, path: []const u8, folder: bool) bool {
    return r.ignore.ignored_by(levels, path, folder);
}

pub fn join(arena: Allocator, dir: []const u8, name: []const u8) Allocator.Error![]const u8 {
    if (dir.len == 0 or std.mem.eql(u8, dir, ".")) return name;
    return arena.print("{s}/{s}", .{ std.mem.trimEnd(u8, dir, "/"), name });
}
