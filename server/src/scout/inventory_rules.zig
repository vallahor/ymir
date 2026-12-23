//! Ignore inputs use the same tree and read policy as the rows they filter.
const Rules = @This();
const std = @import("std");
const Allocator = std.mem.Allocator;
const Ignore = @import("../search/ignore.zig");
const Tree = @import("tree.zig").Tree;
const languages = @import("../settings/languages.zig");
const comments = @import("../codemode/file_helpers.zig");
const Finder = @import("finder.zig");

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
            if (try r.exclude_path(arena, tree, base, git, kind)) |path| {
                levels.set(.git, try r.file(arena, tree, base, path, .none));
            }
        }
    }
    if (external or std.mem.eql(u8, dir, ".")) return levels;
    levels = try r.enter(arena, tree, ".", levels);
    var at: usize = 0;
    while (at < dir.len) {
        const slash = std.mem.findScalarPos(u8, dir, at, '/') orelse break;
        levels = r.ignore.levels_for(levels, dir[0..slash], .folder);
        levels = try r.enter(arena, tree, dir[0..slash], levels);
        at = slash + 1;
    }
    return r.ignore.levels_for(levels, dir, .folder);
}

fn exclude_path(
    r: *Rules,
    arena: Allocator,
    tree: Tree,
    base: []const u8,
    marker: []const u8,
    kind: @import("tree.zig").Kind,
) Allocator.Error!?[]const u8 {
    if (kind == .directory) return try join(arena, marker, "info/exclude");
    const data = try r.input(arena, tree, marker) orelse return null;
    const line = data[0 .. std.mem.findScalar(u8, data, '\n') orelse data.len];
    const prefix = "gitdir:";
    if (!std.mem.startsWith(u8, line, prefix)) return null;
    const name = std.mem.trim(u8, line[prefix.len..], &std.ascii.whitespace);
    if (name.len == 0) return null;
    const control = try control_path(arena, tree, base, name);
    const path = try join(arena, control, "commondir");
    var folder = control;
    if (try r.input(arena, tree, path)) |bytes| {
        if (bytes.len != 0) {
            folder = try control_path(
                arena,
                tree,
                control,
                std.mem.trim(u8, bytes, &std.ascii.whitespace),
            );
        }
    }
    return try join(arena, folder, "info/exclude");
}

// Keep paths under the checkout relative to the tree's already open root.
fn control_path(
    arena: Allocator,
    tree: Tree,
    base: []const u8,
    name: []const u8,
) Allocator.Error![]const u8 {
    const paths = @import("tree.zig");
    const resolved = try std.fs.path.resolve(arena, &.{ tree.checkout, base, name });
    const path = try paths.slash_path(arena, resolved);
    if (tree.checkout.len == 0) return path;
    const checkout = try paths.slash_path(arena, tree.checkout);
    return paths.relative(checkout, path) orelse path;
}

fn input(r: *Rules, arena: Allocator, tree: Tree, path: []const u8) Allocator.Error!?[]const u8 {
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

fn file(
    r: *Rules,
    arena: Allocator,
    tree: Tree,
    dir: []const u8,
    path: []const u8,
    parent: Ignore.Level,
) Allocator.Error!Ignore.Level {
    if (try r.input(arena, tree, path)) |data| {
        const base = if (std.mem.eql(u8, dir, ".")) "" else dir;
        const level = r.ignore.enter_text(arena, data, base, parent, null) catch |err|
            switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Canceled, error.Timeout => unreachable,
            };
        if (level) |got| return got;
        r.partial = true;
    }
    return parent;
}

pub fn ignores(r: *const Rules, levels: Levels, path: []const u8, folder: bool) bool {
    return r.ignore.ignored_by(levels, path, folder);
}

pub fn join(arena: Allocator, dir: []const u8, name: []const u8) Allocator.Error![]const u8 {
    if (dir.len == 0 or std.mem.eql(u8, dir, ".")) return name;
    return arena.print("{s}/{s}", .{ std.mem.trimEnd(u8, dir, "/"), name });
}

/// Classify only leading comment banners in source already admitted and loaded.
pub const Generated = struct {
    languages: ?languages.Table = null,

    const SNIFF_BYTES_MAX = 8000;

    fn table(generated: *Generated, arena: Allocator) Allocator.Error!*const languages.Table {
        if (generated.languages == null) generated.languages = try languages.merge(arena, &.{});
        return &generated.languages.?;
    }

    /// The language a scout row names for a file: the table's grammar of the file, else the
    /// grammar the finder reads it with, else the table's id when the table knows its comments
    /// (code or markup); null: none (reference: src/harness/scout_scan.odin:302).
    pub fn language_of(
        generated: *Generated,
        arena: Allocator,
        finder: Finder,
        path: []const u8,
    ) Allocator.Error!?[]const u8 {
        const entry = try comments.entry_of(arena, try generated.table(arena), path);
        if (entry) |known| if (known.get("grammar")) |text| {
            const grammar = std.json.parseFromSliceLeaky([]const u8, arena, text, .{}) catch |err|
                switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => "",
                };
            if (grammar.len > 0) return grammar;
        };
        if (finder.language(path)) |name| return name;
        const known = entry orelse return null;
        if (known.get("comment") == null and known.get("block") == null) return null;
        return known.id;
    }

    pub fn detect(
        generated: *Generated,
        arena: Allocator,
        path: []const u8,
        data: []const u8,
    ) Allocator.Error!bool {
        const head = data[0..@min(SNIFF_BYTES_MAX, data.len)];
        if (std.ascii.findIgnoreCase(head, "do not edit") == null) return false;
        const syntax = try comments.comment_of(arena, try generated.table(arena), path);
        const open = syntax.block[0];
        const close = if (syntax.block[2].len > 0) syntax.block[2] else syntax.block[1];
        var block = false;
        var lines = std.mem.splitScalar(u8, head, '\n');
        while (lines.next()) |raw| {
            var line = std.mem.trim(u8, raw, std.ascii.whitespace[0..]);
            if (line.len == 0 or std.mem.startsWith(u8, line, "#!")) continue;
            if (open.len != 0 and std.mem.startsWith(u8, line, open)) {
                block = true;
                line = line[open.len..];
            } else if (!block) {
                if (syntax.line.len == 0 or !std.mem.startsWith(u8, line, syntax.line)) break;
                line = line[syntax.line.len..];
            }
            const end = if (close.len > 0) std.mem.find(u8, line, close) else null;
            if (block) if (end) |i| {
                line = line[0..i];
                block = false;
            };
            line = std.mem.trim(u8, line, std.ascii.whitespace[0..]);
            if (block and std.mem.startsWith(u8, line, "*")) {
                line = std.mem.trimStart(u8, line[1..], std.ascii.whitespace[0..]);
            }
            for ([_][]const u8{
                "code generated",
                "generated",
                "auto-generated",
                "automatically generated",
            }) |prefix| {
                if (std.ascii.startsWithIgnoreCase(line, prefix) and
                    std.ascii.findIgnoreCase(line, "do not edit") != null) return true;
            }
            if (end != null) break;
        }
        return false;
    }
};
