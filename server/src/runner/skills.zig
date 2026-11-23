//! The skill catalog of a session, the `skills` of commands/list: SKILL.md files under
//! `.ymir/skills` and `.agents/skills` of the working folder and of each folder above it up to the
//! repository root (the first folder with `.git`), then of the user's home. The frontmatter gives
//! `name` (else the folder's name) and `description`. The nearer skill of a name wins; the list is
//! sorted by name. A folder whose SKILL.md says `ymir-group: true` is a group: the group is listed,
//! and each skill that its `ymir-skills` names is listed as `group/sub` (none when `ymir-off:
//! true`). The catalog is read again on each call; it lists skills and loads none.

const std = @import("std");
const protocol = @import("../wire/protocol.zig");

/// Folder levels below a skills folder that are searched.
pub const DEPTH_MAX = 4;
/// Folders walked up from the working folder.
pub const LEVELS_MAX = 32;
/// The largest SKILL.md that is read; a larger one is not listed.
pub const FILE_BYTES_MAX = 1 << 20;

const INDEX = "SKILL.md";
const FOLDERS = [_][2][]const u8{ .{ ".ymir", "skills" }, .{ ".agents", "skills" } };
const SPACE = " \t";

/// The skills seen from `work`, then from `home`, sorted by name; an empty folder gives none
/// (`work` of an untrusted working tree). Each value is allocated in `arena`.
pub fn list(
    arena: std.mem.Allocator,
    io: std.Io,
    work: []const u8,
    home: []const u8,
) ![]protocol.SkillInfo {
    var catalog: Catalog = .{ .arena = arena, .io = io };
    var folder = work;
    const levels: usize = if (work.len > 0) LEVELS_MAX else 0;
    for (0..levels) |_| {
        try catalog.scan_folders(folder);
        const git = try std.fs.path.join(arena, &.{ folder, ".git" });
        if (std.Io.Dir.cwd().access(io, git, .{})) |_| break else |_| {}
        const parent = std.fs.path.dirname(folder) orelse break;
        // The file system root is not a project folder.
        if (std.fs.path.dirname(parent) == null) break;
        folder = parent;
    }
    if (home.len > 0) try catalog.scan_folders(home);
    std.mem.sort(protocol.SkillInfo, catalog.skills.items, {}, by_name);
    return catalog.skills.items;
}

fn by_name(_: void, a: protocol.SkillInfo, b: protocol.SkillInfo) bool {
    return std.mem.lessThan(u8, a.name, b.name);
}

const Catalog = struct {
    arena: std.mem.Allocator,
    io: std.Io,
    skills: std.ArrayList(protocol.SkillInfo) = .empty,
    seen: std.StringHashMapUnmanaged(void) = .empty,

    /// False: a nearer skill has the name.
    fn add(catalog: *Catalog, name: []const u8, description: []const u8, path: []const u8) !bool {
        const entry = try catalog.seen.getOrPut(catalog.arena, name);
        if (entry.found_existing) return false;
        try catalog.skills.append(
            catalog.arena,
            .{ .name = name, .description = description, .path = path, .on = true },
        );
        return true;
    }

    /// Null: no file at `path` (most folders have none), or a file that does not read (logged).
    fn read(catalog: *Catalog, path: []const u8) ?[]const u8 {
        return std.Io.Dir.cwd().readFileAlloc(
            catalog.io,
            path,
            catalog.arena,
            .limited(FILE_BYTES_MAX),
        ) catch |err| switch (err) {
            error.FileNotFound => null,
            else => {
                std.log.warn("skills: {s} did not read: {t}", .{ path, err });
                return null;
            },
        };
    }

    /// The next entry of a folder; null at the end, or when the folder stops reading (logged).
    fn next_entry(catalog: *Catalog, iterator: *std.Io.Dir.Iterator) ?std.Io.Dir.Entry {
        return iterator.next(catalog.io) catch |err| {
            std.log.warn("skills: a folder stopped reading: {t}", .{err});
            return null;
        };
    }

    fn scan_folders(catalog: *Catalog, folder: []const u8) !void {
        for (FOLDERS) |sub| try catalog.scan(
            try std.fs.path.join(catalog.arena, &.{ folder, sub[0], sub[1] }),
            0,
        );
    }

    fn scan(catalog: *Catalog, folder: []const u8, depth: u32) !void {
        if (depth > DEPTH_MAX) return;
        const index = try std.fs.path.join(catalog.arena, &.{ folder, INDEX });
        if (catalog.read(index)) |text| {
            if (std.mem.eql(u8, try field(catalog.arena, text, "ymir-group"), "true"))
                return catalog.scan_group(folder, index, text);
        }
        var dir = std.Io.Dir.cwd().openDir(catalog.io, folder, .{ .iterate = true }) catch return;
        defer dir.close(catalog.io);
        var iterator = dir.iterate();
        while (catalog.next_entry(&iterator)) |entry| {
            if (entry.kind == .directory) {
                if (entry.name[0] == '.' or std.mem.eql(u8, entry.name, "node_modules")) continue;
                try catalog.scan(
                    try std.fs.path.join(catalog.arena, &.{ folder, entry.name }),
                    depth + 1,
                );
            } else if (std.mem.eql(u8, entry.name, INDEX)) {
                const text = catalog.read(index) orelse continue;
                const name = try field(catalog.arena, text, "name");
                _ = try catalog.add(
                    if (name.len > 0) name else std.fs.path.basename(folder),
                    try field(catalog.arena, text, "description"),
                    index,
                );
            }
        }
    }

    fn scan_group(
        catalog: *Catalog,
        folder: []const u8,
        index: []const u8,
        text: []const u8,
    ) !void {
        if (std.mem.eql(u8, try field(catalog.arena, text, "ymir-off"), "true")) return;
        const named = try field(catalog.arena, text, "name");
        const group = if (named.len > 0) named else std.fs.path.basename(folder);
        if (!try catalog.add(group, try field(catalog.arena, text, "description"), index)) return;
        var subs = std.mem.tokenizeAny(u8, try field(catalog.arena, text, "ymir-skills"), SPACE);
        while (subs.next()) |sub| {
            const path = try std.fs.path.join(catalog.arena, &.{ folder, sub, INDEX });
            const sub_text = catalog.read(path) orelse continue;
            const name = try catalog.arena.print("{s}/{s}", .{ group, sub });
            _ = try catalog.add(name, try field(catalog.arena, sub_text, "description"), path);
        }
    }
};

/// The frontmatter value of `key` ("": none). A `>` or `|` value joins its indented lines with
/// one space; quotes around a value go.
pub fn field(arena: std.mem.Allocator, text: []const u8, key: []const u8) ![]const u8 {
    if (!std.mem.startsWith(u8, text, "---")) return "";
    const end = std.mem.find(u8, text[3..], "\n---") orelse return "";
    var lines = std.mem.splitScalar(u8, text[3..][0..end], '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, SPACE ++ "\r");
        if (!std.mem.startsWith(u8, line, key) or line.len <= key.len or
            line[key.len] != ':') continue;
        const value = std.mem.trim(u8, line[key.len + 1 ..], SPACE);
        const style = std.mem.trimEnd(u8, value, "+-");
        if (value.len > 0 and !std.mem.eql(u8, style, ">") and
            !std.mem.eql(u8, style, "|")) return std.mem.trim(u8, value, "\"'");
        var parts: std.ArrayList(u8) = .empty;
        while (lines.next()) |next_raw| {
            const next = std.mem.trimEnd(u8, next_raw, "\r");
            if (next.len > 0 and next[0] != ' ' and next[0] != '\t') break;
            const part = std.mem.trim(u8, next, SPACE);
            if (part.len == 0) continue;
            if (parts.items.len > 0) try parts.append(arena, ' ');
            try parts.appendSlice(arena, part);
        }
        return parts.items;
    }
    return "";
}

/// A SKILL.md's text after its frontmatter, trimmed.
pub fn body(text: []const u8) []const u8 {
    if (!std.mem.startsWith(u8, text, "---")) return std.mem.trim(u8, text, " \t\r\n");
    const end = std.mem.find(
        u8,
        text[3..],
        "\n---",
    ) orelse return std.mem.trim(u8, text, " \t\r\n");
    var rest = text[3 + end + 4 ..];
    // The rest of the closing `---` line.
    if (std.mem.findScalar(u8, rest, '\n')) |newline| {
        if (std.mem.trim(u8, rest[0..newline], " \t\r").len == 0) rest = rest[newline + 1 ..];
    }
    return std.mem.trim(u8, rest, " \t\r\n");
}

/// The text that loads a skill into the model's context: its name, its file, the folder that
/// its references are relative to, and its body. In `arena`.
pub fn load_text(
    arena: std.mem.Allocator,
    name: []const u8,
    path: []const u8,
    file: []const u8,
) error{OutOfMemory}![]const u8 {
    const folder = std.fs.path.dirname(path) orelse ".";
    return arena.print(
        "<skill name=\"{s}\" location=\"{s}\">\nReferences are relative to {s}.\n\n{s}\n</skill>",
        .{ name, path, folder, body(file) },
    );
}

const testing = std.testing;

fn put(dir: std.Io.Dir, path: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(path)) |parent| try dir.createDirPath(testing.io, parent);
    try dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
}

test "skills field: plain, quoted, folded and missing values" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = "---\nname: 'one'\ndescription: >-\n  first line\n\n  second line\nnames: x\n" ++
        "---\nbody\nname: body\n";
    try testing.expectEqualStrings("one", try field(arena, text, "name"));
    try testing.expectEqualStrings("first line second line", try field(arena, text, "description"));
    try testing.expectEqualStrings("x", try field(arena, text, "names"));
    try testing.expectEqualStrings("", try field(arena, text, "missing"));
    try testing.expectEqualStrings("", try field(arena, "name: no frontmatter\n", "name"));
}

test "skills load text: the body after the frontmatter, with the name, the file and its folder" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("BODY\nmore", body("---\nname: x\n---\n\nBODY\nmore\n"));
    try testing.expectEqualStrings("plain", body("  plain\n"));
    try testing.expectEqualStrings(
        "<skill name=\"x\" location=\"/s/x/SKILL.md\">\nReferences are relative to /s/x.\n\n" ++
            "BODY\n</skill>",
        try load_text(arena, "x", "/s/x/SKILL.md", "---\nname: x\n---\nBODY\n"),
    );
}

test "skills list: project folders up to .git, then home; the nearer name wins; groups; hidden and deep folders skipped" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    // Above the repository root: not listed.
    try put(tmp.dir, ".ymir/skills/above/SKILL.md", "---\nname: above\n---\n");
    try tmp.dir.createDirPath(testing.io, "repo/.git");
    try put(
        tmp.dir,
        "repo/.ymir/skills/near/SKILL.md",
        "---\nname: same\ndescription: the project's\n---\n",
    );
    try put(
        tmp.dir,
        "repo/work/.agents/skills/plain/SKILL.md",
        "---\ndescription: \"no name\"\n---\n",
    );
    try put(tmp.dir, "repo/work/.agents/skills/.hidden/SKILL.md", "---\nname: hidden\n---\n");
    try put(
        tmp.dir,
        "repo/work/.agents/skills/node_modules/x/SKILL.md",
        "---\nname: module\n---\n",
    );
    try put(tmp.dir, "repo/work/.agents/skills/a/b/c/d/SKILL.md", "---\nname: four\n---\n");
    try put(tmp.dir, "repo/work/.agents/skills/a/b/c/d/e/SKILL.md", "---\nname: five\n---\n");
    try put(
        tmp.dir,
        "home/.ymir/skills/far/SKILL.md",
        "---\nname: same\ndescription: the home's\n---\n",
    );
    try put(
        tmp.dir,
        "home/.agents/skills/kit/SKILL.md",
        "---\nname: kit\nymir-group: true\nymir-skills: one missing\n---\n",
    );
    try put(
        tmp.dir,
        "home/.agents/skills/kit/one/SKILL.md",
        "---\nname: ignored\ndescription: sub one\n---\n",
    );
    try put(tmp.dir, "home/.agents/skills/kit/inner/SKILL.md", "---\nname: inner\n---\n");
    try put(
        tmp.dir,
        "home/.agents/skills/off/SKILL.md",
        "---\nymir-group: true\nymir-off: true\nymir-skills: s\n---\n",
    );
    try put(tmp.dir, "home/.agents/skills/off/s/SKILL.md", "---\nname: s\n---\n");

    const work = try std.fs.path.join(arena, &.{ base, "repo", "work" });
    const home = try std.fs.path.join(arena, &.{ base, "home" });
    const skills = try list(arena, testing.io, work, home);
    var names: std.ArrayList(u8) = .empty;
    for (skills) |skill| {
        try testing.expect(skill.on);
        try names.print(arena, "{s};", .{skill.name});
    }
    try testing.expectEqualStrings("four;kit;kit/one;plain;same;", names.items);
    try testing.expectEqualStrings("sub one", skills[2].description);
    try testing.expectEqualStrings(try std.fs.path.join(
        arena,
        &.{ home, ".agents", "skills", "kit", "one", "SKILL.md" },
    ), skills[2].path);
    try testing.expectEqualStrings("no name", skills[3].description);
    try testing.expectEqualStrings("the project's", skills[4].description);
    try testing.expectEqualStrings(try std.fs.path.join(
        arena,
        &.{ base, "repo", ".ymir", "skills", "near", "SKILL.md" },
    ), skills[4].path);

    // No home: the project's skills only.
    try testing.expectEqual(@as(usize, 3), (try list(arena, testing.io, work, "")).len);
}
