//! The skill catalog of a session, the `skills` of commands/list: SKILL.md files under
//! `.ymir/skills` and `.agents/skills` of the working folder and of each folder above it up to the
//! repository root (the first folder with `.git`), then of the user's home. The frontmatter gives
//! `name` (else the folder's name) and `description`. The nearer skill of a name wins; the list is
//! sorted by name. A folder whose SKILL.md says `ymir-group: true` is a group: the group is listed,
//! and each skill that its `ymir-skills` names is listed as `group/sub` (none when `ymir-off:
//! true`). The catalog is read again on each call; it lists skills and loads none.

const std = @import("std");
const protocol = @import("../wire/protocol.zig");
const PromptVariant = @import("../settings/table.zig").PromptVariant;
pub const DEPTH_MAX = 4;
/// Folders walked up from the working folder.
pub const LEVELS_MAX = 32;
/// The largest SKILL.md that is read; a larger one is not listed.
pub const FILE_BYTES_MAX = 1 << 20;
/// Maximum frontmatter header bytes read during catalog discovery; full bodies load on demand.
pub const FRONTMATTER_BYTES_MAX: usize = 16 * 1024;
const FRONTMATTER_CHUNK_BYTES: usize = 4096;
const INDEX = "SKILL.md";
const FOLDERS = [_][2][]const u8{ .{ ".ymir", "skills" }, .{ ".agents", "skills" } };
const SPACE = " \t";
const ENTRIES_MAX = 5000;

pub const Entry = struct {
    info: protocol.SkillInfo,
    hidden: bool,
    sub: bool,
};
pub const ListError = std.mem.Allocator.Error || error{CatalogFull};

/// The skills seen from `work`, then from `home`, sorted by name; an empty folder gives none
/// (`work` of an untrusted working tree). Each value is allocated in `arena`.
pub fn list(
    arena: std.mem.Allocator,
    io: std.Io,
    work: []const u8,
    home: []const u8,
) ListError![]protocol.SkillInfo {
    const entries = try discover(arena, io, work, home);
    const out = try arena.alloc(protocol.SkillInfo, entries.len);
    for (entries, out) |entry, *info| info.* = entry.info;
    return out;
}

pub fn discover(
    arena: std.mem.Allocator,
    io: std.Io,
    work: []const u8,
    home: []const u8,
) ListError![]const Entry {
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
    std.mem.sort(Entry, catalog.skills.items, {}, by_name);
    return catalog.skills.items;
}

fn by_name(_: void, a: Entry, b: Entry) bool {
    return std.mem.lessThan(u8, a.info.name, b.info.name);
}

const Catalog = struct {
    arena: std.mem.Allocator,
    io: std.Io,
    skills: std.ArrayList(Entry) = .empty,
    visited: u32 = 0,
    seen: std.StringHashMapUnmanaged(void) = .empty,

    /// False: a nearer skill has the name. Copies extracted metadata into `catalog.arena`
    /// so temporary frontmatter buffers are not retained in memory.
    fn add(
        catalog: *Catalog,
        name: []const u8,
        path: []const u8,
        frontmatter: []const u8,
        sub: bool,
        group: bool,
    ) ListError!bool {
        if (catalog.seen.contains(name)) return false;
        const owned_name = try catalog.arena.dupe(u8, name);
        try catalog.seen.put(catalog.arena, owned_name, {});
        const raw_description = try field(catalog.arena, frontmatter, "description");
        const description = try catalog.arena.dupe(u8, raw_description);
        const hidden = if (group) false else std.mem.eql(
            u8,
            try field(catalog.arena, frontmatter, "disable-model-invocation"),
            "true",
        );
        try catalog.skills.append(catalog.arena, .{
            .info = .{
                .name = owned_name,
                .description = description,
                .path = path,
                .on = true,
            },
            .hidden = hidden,
            .sub = sub,
        });
        return true;
    }

    fn visit(catalog: *Catalog) error{CatalogFull}!void {
        if (catalog.visited >= ENTRIES_MAX) return error.CatalogFull;
        catalog.visited += 1;
    }

    /// The next entry of a folder; null at the end, or when the folder stops reading (logged).
    fn next_entry(catalog: *Catalog, iterator: *std.Io.Dir.Iterator) ?std.Io.Dir.Entry {
        return iterator.next(catalog.io) catch |err| {
            std.log.warn("skills: a folder stopped reading: {t}", .{err});
            return null;
        };
    }

    fn scan_folders(catalog: *Catalog, folder: []const u8) ListError!void {
        for (FOLDERS) |sub| try catalog.scan(
            try std.fs.path.join(catalog.arena, &.{ folder, sub[0], sub[1] }),
            0,
        );
    }

    fn scan(catalog: *Catalog, folder: []const u8, depth: u32) ListError!void {
        if (depth > DEPTH_MAX) return;
        const index = try std.fs.path.join(catalog.arena, &.{ folder, INDEX });
        var index_buf: [FRONTMATTER_BYTES_MAX]u8 = undefined;
        const index_fm = read_frontmatter(catalog.io, index, &index_buf);
        if (index_fm) |text| {
            if (std.mem.eql(u8, try field(catalog.arena, text, "ymir-group"), "true"))
                return catalog.scan_group(folder, index, text);
        }
        var dir = std.Io.Dir.cwd().openDir(catalog.io, folder, .{ .iterate = true }) catch return;
        defer dir.close(catalog.io);
        var iterator = dir.iterate();
        while (catalog.next_entry(&iterator)) |entry| {
            try catalog.visit();
            if (entry.kind == .directory) {
                if (entry.name[0] == '.' or std.mem.eql(u8, entry.name, "node_modules")) continue;
                try catalog.scan(
                    try std.fs.path.join(catalog.arena, &.{ folder, entry.name }),
                    depth + 1,
                );
            } else if (std.mem.eql(u8, entry.name, INDEX)) {
                const text = index_fm orelse continue;
                const name = try field(catalog.arena, text, "name");
                _ = try catalog.add(
                    if (name.len > 0) name else std.fs.path.basename(folder),
                    index,
                    text,
                    false,
                    false,
                );
            }
        }
    }

    fn scan_group(
        catalog: *Catalog,
        folder: []const u8,
        index: []const u8,
        text: []const u8,
    ) ListError!void {
        if (std.mem.eql(u8, try field(catalog.arena, text, "ymir-off"), "true")) return;
        const named = try field(catalog.arena, text, "name");
        const group = try catalog.arena.dupe(
            u8,
            if (named.len > 0) named else std.fs.path.basename(folder),
        );
        if (!try catalog.add(group, index, text, false, true)) return;
        var subs = std.mem.tokenizeAny(u8, try field(catalog.arena, text, "ymir-skills"), SPACE);
        var sub_buf: [FRONTMATTER_BYTES_MAX]u8 = undefined;
        while (subs.next()) |sub| {
            try catalog.visit();
            const path = try std.fs.path.join(catalog.arena, &.{ folder, sub, INDEX });
            const sub_text = read_frontmatter(catalog.io, path, &sub_buf) orelse continue;
            const name = try catalog.arena.print("{s}/{s}", .{ group, sub });
            _ = try catalog.add(name, path, sub_text, true, false);
        }
    }
};

/// Reads only the YAML frontmatter header (`--- ... \n---`) of `SKILL.md` into `buf` without
/// reading or retaining the full skill body. Returns null when the file does not exist, fails to
/// open/read, or exceeds `FILE_BYTES_MAX`. Returns `""` when the file exists without frontmatter.
pub fn read_frontmatter(io: std.Io, path: []const u8, buf: []u8) ?[]const u8 {
    const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => {
            std.log.warn("skills: {s} did not read: {t}", .{ path, err });
            return null;
        },
    };
    defer file.close(io);
    const stat = file.stat(io) catch |err| {
        std.log.warn("skills: {s} did not read: {t}", .{ path, err });
        return null;
    };
    if (stat.size > FILE_BYTES_MAX) {
        std.log.warn("skills: {s} did not read: StreamTooLong", .{path});
        return null;
    }
    const max_len = @min(buf.len, FRONTMATTER_BYTES_MAX);
    var total: usize = 0;
    while (total < max_len) {
        const chunk_end = @min(total + FRONTMATTER_CHUNK_BYTES, max_len);
        const got = file.readPositionalAll(io, buf[total..chunk_end], total) catch |err| {
            std.log.warn("skills: {s} did not read: {t}", .{ path, err });
            return null;
        };
        if (got == 0) break;
        total += got;
        if (total < 3) continue;
        if (!std.mem.startsWith(u8, buf[0..total], "---")) return buf[0..0];
        if (std.mem.find(u8, buf[3..total], "\n---")) |end| {
            return buf[0 .. 3 + end + 4];
        }
    }
    if (total < 3 or !std.mem.startsWith(u8, buf[0..total], "---")) return buf[0..0];
    return buf[0..total];
}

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

const PROMPT_HEAD =
    "\n\n<skills>\nThis is the installed skill catalog, not permission to activate " ++
    "skills. Select or load a skill only when the user explicitly asks for it in their " ++
    "prompt, when the project's instruction files (AGENTS.md, CLAUDE.md and the like) " ++
    "ask for it by name, or when it was already selected through the client or " ++
    "inherited from that user selection. Never select or load a new skill merely " ++
    "because its description, language, paths or commands match the task. Use " ++
    "skill{select=\"name\"} to record an explicit user request without loading text. " ++
    "Plan steps and subagents may choose when to load an already selected skill, but " ++
    "their metadata never authorizes an additional skill. Delegate selected skills as " ++
    "dormant authorization, not forced loads. Use codemode's skill{load=\"name\"} when " ++
    "needed (not a read of its file: a read is not tracked and cannot be dropped). " ++
    "Active skills stay loaded across step endings and folds until an explicit " ++
    "unload/remove command or request. drop unloads text but preserves task selection; " ++
    "only an explicit client Remove or user-requested deselect revokes it. Paths in a " ++
    "skill are relative to its folder.\n<available_skills>\n";
const PROMPT_HEAD_DIRECT =
    "\n\n<skills>\nInstalled skill catalog (not auto-loaded). Call bare skill{load=\"name\"} " ++
    "only when asked (auto-outputs status & injects text; returns string).\n" ++
    "<available_skills>\n";
const DESCRIPTION_BYTES_MAX = 150;

fn description_head(description: []const u8) []const u8 {
    if (description.len <= DESCRIPTION_BYTES_MAX) return description;
    var cut = std.mem.findScalarLast(u8, description[0 .. DESCRIPTION_BYTES_MAX + 1], ' ') orelse 0;
    if (cut < DESCRIPTION_BYTES_MAX / 2) {
        cut = DESCRIPTION_BYTES_MAX;
        // A UTF-8 code point has at most three continuation bytes.
        for (0..3) |_| {
            if (description[cut] & 0xc0 != 0x80) break;
            cut -= 1;
        }
    }
    return std.mem.trimEnd(u8, description[0..cut], " ,;:.-");
}

pub fn prompt(arena: std.mem.Allocator, entries: []const Entry) error{OutOfMemory}![]const u8 {
    return prompt_variant(arena, entries, .reference);
}

pub fn prompt_variant(
    arena: std.mem.Allocator,
    entries: []const Entry,
    variant: PromptVariant,
) error{OutOfMemory}![]const u8 {
    std.debug.assert(entries.len <= ENTRIES_MAX);
    const head = if (variant == .direct) PROMPT_HEAD_DIRECT else PROMPT_HEAD;
    var out: std.ArrayList(u8) = .empty;
    for (entries) |entry| {
        if (entry.hidden or entry.sub) continue;
        if (out.items.len == 0) try out.appendSlice(arena, head);
        const description = entry.info.description;
        try out.print(
            arena,
            "  <skill>\n    <name>{s}</name>\n    <description>{s}{s}</description>\n  </skill>\n",
            .{
                entry.info.name,
                description_head(description),
                if (description.len > DESCRIPTION_BYTES_MAX) "…" else "",
            },
        );
    }
    if (out.items.len > 0) try out.appendSlice(arena, "</available_skills>\n</skills>");
    return out.items;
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

test "skills catalog: discovery reads only frontmatter and does not retain full SKILL.md bodies" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(base);

    try tmp.dir.createDirPath(testing.io, "repo/.git");
    const body_size: usize = 200 * 1024;
    var large_skill: std.ArrayList(u8) = .empty;
    defer large_skill.deinit(testing.allocator);
    try large_skill.appendSlice(
        testing.allocator,
        "---\nname: big-skill\ndescription: concise frontmatter summary\n---\n",
    );
    try large_skill.appendNTimes(testing.allocator, 'B', body_size);
    try put(tmp.dir, "repo/.ymir/skills/big-skill/SKILL.md", large_skill.items);

    const skill_path = try std.fs.path.join(
        testing.allocator,
        &.{ base, "repo", ".ymir", "skills", "big-skill", "SKILL.md" },
    );
    defer testing.allocator.free(skill_path);

    // read_frontmatter stops right after the closing delimiter and excludes the body.
    var fm_buf: [FRONTMATTER_BYTES_MAX]u8 = undefined;
    const fm = read_frontmatter(testing.io, skill_path, &fm_buf) orelse return error.MissingSkill;
    try testing.expect(fm.len < 128);
    try testing.expect(std.mem.find(u8, fm, "BBBB") == null);

    // discover retains only compact metadata in the arena (far smaller than the 200 KiB body).
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const work = try std.fs.path.join(arena_state.allocator(), &.{ base, "repo" });
    const entries = try discover(arena_state.allocator(), testing.io, work, "");
    try testing.expectEqual(@as(usize, 1), entries.len);
    try testing.expectEqualStrings("big-skill", entries[0].info.name);
    try testing.expectEqualStrings("concise frontmatter summary", entries[0].info.description);
    try testing.expect(arena_state.queryCapacity() < body_size / 4);
}

test "skills prompt_variant: direct uses compact 2-line skills header" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const entries = [_]Entry{.{
        .info = .{
            .name = "zig-lang",
            .description = "Zig core rules",
            .path = "/p/.agents/skills/zig-lang/SKILL.md",
            .on = true,
        },
        .hidden = false,
        .sub = false,
    }};
    const std_text = try prompt_variant(arena, &entries, .lean);
    const dir_text = try prompt_variant(arena, &entries, .direct);
    try testing.expect(PROMPT_HEAD_DIRECT.len <= 200);
    try testing.expect(dir_text.len + 700 < std_text.len);
    try testing.expect(std.mem.find(u8, dir_text, "skill{load=\"name\"}") != null);
    try testing.expect(std.mem.find(u8, dir_text, "<name>zig-lang</name>") != null);
}
