//! Settings -> Skills background job and disk/git operations: Add (local folder or Git link),
//! Check for updates, Update, Remove, and group enable/disable toggles
//! (reference: src/gui/app_skills_job.odin, src/gui/app_skills.odin, src/agent/skillsrc.odin,
//! src/agent/skillgroup.odin).
const std = @import("std");
const builtin = @import("builtin");
const ymir_app = @import("ymir_app");
const ymui = @import("ymui");
const InstallSkills = @FieldType(ymir_app.App, "install_skills");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;
const path = std.fs.path;

pub const SKILL_SOURCES_FILE = "skill-sources.json";
/// Maximum bytes of child command output kept (reference: src/gui/app_skills_job.odin:47).
pub const SKILL_OUT_CAP: usize = 64 * 1024;
const SKILL_MD_MAX: usize = 1 << 20;
const SOURCES_JSON_MAX: usize = 2 << 20;

pub const JobKind = InstallSkills.JobKind;
pub const EvKind = InstallSkills.EvKind;
pub const Event = InstallSkills.Event;

/// Serializable source record matching `<home>/.ymir/skill-sources.json`
/// (reference: src/agent/skillsrc.odin:28).
pub const SkillSource = struct {
    name: []const u8 = "",
    url: []const u8 = "",
    path: []const u8 = "",
    branch: []const u8 = "",
    commit: []const u8 = "",
    from: []const u8 = "",
    group: bool = false,
    off: []const []const u8 = &.{},
    disabled: bool = false,
};

const SourcesFile = struct {
    skills: []const SkillSource = &.{},
};

/// Parsed repository URL, optional branch, and optional subpath
/// (reference: src/agent/skillsrc.odin:87).
pub const SkillLink = struct {
    url: []const u8,
    branch: []const u8,
    path: []const u8,
};

pub fn skills_dir(gpa: Allocator, home: []const u8) Allocator.Error![]u8 {
    return path.join(gpa, &.{ home, ".ymir", "skills" });
}

pub fn skill_sources_file(gpa: Allocator, home: []const u8) Allocator.Error![]u8 {
    return path.join(gpa, &.{ home, ".ymir", SKILL_SOURCES_FILE });
}

/// Mirror directory for blobless update checks: `<home>/.cache/ymir-skills/<slug>`
/// (reference: src/agent/skillsrc.odin:185).
pub fn skill_mirror_dir(gpa: Allocator, home: []const u8, url: []const u8) Allocator.Error![]u8 {
    var u = url;
    if (std.mem.find(u8, u, "://")) |i| u = u[i + 3 ..];
    const trimmed = std.mem.trimEnd(u8, u, ".git");
    const slug = try skill_slug(gpa, trimmed);
    defer gpa.free(slug);
    return path.join(gpa, &.{ home, ".cache", "ymir-skills", slug });
}

/// Parses a Git repo link or GitHub `/tree/<branch>/<path>` or `/blob/<branch>/<path>/SKILL.md`
/// (reference: src/agent/skillsrc.odin:91).
pub fn skill_link(text: []const u8) SkillLink {
    const t = std.mem.trimEnd(u8, std.mem.trim(u8, text, " \t\r\n"), "/");
    for ([_][]const u8{ "/tree/", "/blob/" }) |mark| {
        if (std.mem.startsWith(u8, t, "http")) {
            if (std.mem.find(u8, t, mark)) |i| {
                if (i > 0) {
                    const url = std.mem.trimEnd(u8, t[0..i], ".git");
                    const rest = t[i + mark.len ..];
                    var branch: []const u8 = rest;
                    var sub: []const u8 = "";
                    if (std.mem.findScalar(u8, rest, '/')) |j| {
                        branch = rest[0..j];
                        sub = rest[j + 1 ..];
                    }
                    sub = std.mem.trimEnd(u8, std.mem.trimEnd(u8, sub, "SKILL.md"), "/");
                    return .{ .url = url, .branch = branch, .path = sub };
                }
            }
        }
    }
    return .{ .url = t, .branch = "", .path = "" };
}

/// Expands leading `~` or `~/` using `home` (reference: src/agent/skillsrc.odin:166).
pub fn expand_home(gpa: Allocator, home: []const u8, raw: []const u8) Allocator.Error![]u8 {
    if (std.mem.eql(u8, raw, "~")) return gpa.dupe(u8, home);
    if (std.mem.startsWith(u8, raw, "~/")) {
        return std.mem.concat(gpa, u8, &.{ home, raw[1..] });
    }
    return gpa.dupe(u8, raw);
}

/// True when `text` names a local filesystem folder rather than a Git URL
/// (reference: src/agent/skillsrc.odin:111).
pub fn skill_link_is_local(io: Io, gpa: Allocator, home: []const u8, text: []const u8) bool {
    const t = std.mem.trim(u8, text, " \t\r\n");
    if (t.len == 0 or std.mem.find(u8, t, "://") != null or std.mem.startsWith(u8, t, "git@")) {
        return false;
    }
    if (std.mem.startsWith(u8, t, "/") or std.mem.startsWith(u8, t, "~") or
        std.mem.startsWith(u8, t, "."))
    {
        return true;
    }
    const expanded = expand_home(gpa, home, t) catch return false;
    defer gpa.free(expanded);
    return is_dir(io, expanded);
}

/// Converts free text to a safe lowercase folder slug `[a-z0-9_-]`
/// (reference: src/agent/skillsrc.odin:153).
pub fn skill_slug(gpa: Allocator, raw: []const u8) Allocator.Error![]u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(gpa);
    for (trimmed) |ch| {
        const lower = std.ascii.toLower(ch);
        if ((lower >= 'a' and lower <= 'z') or (lower >= '0' and lower <= '9') or
            lower == '_' or lower == '-')
        {
            try buf.append(gpa, lower);
        } else if (buf.items.len > 0 and buf.items[buf.items.len - 1] != '-') {
            try buf.append(gpa, '-');
        }
    }
    const sliced = std.mem.trim(u8, buf.items, "-");
    const out = try gpa.dupe(u8, sliced);
    buf.deinit(gpa);
    return out;
}

/// Reads a YAML frontmatter key from a `SKILL.md` file (including block scalars `>-` / `|`)
/// (reference: src/agent/skillsrc.odin:136).
pub fn skill_field(gpa: Allocator, text: []const u8, key: []const u8) Allocator.Error![]u8 {
    if (!std.mem.startsWith(u8, text, "---")) return gpa.dupe(u8, "");
    const end = std.mem.find(u8, text[3..], "\n---") orelse return gpa.dupe(u8, "");
    const front = text[3 .. 3 + end];
    var lines = std.mem.splitScalar(u8, front, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        const l = std.mem.trim(u8, line, " \t");
        if (!std.mem.startsWith(u8, l, key) or l.len <= key.len or l[key.len] != ':') continue;
        const v = std.mem.trim(u8, l[key.len + 1 ..], " \t");
        const strip_block = std.mem.trimEnd(u8, v, "+-");
        const is_block = std.mem.eql(u8, strip_block, ">") or std.mem.eql(u8, strip_block, "|");
        if (v.len > 0 and !is_block) {
            return gpa.dupe(u8, std.mem.trim(u8, v, "\"'"));
        }
        var parts: std.ArrayList(u8) = .empty;
        errdefer parts.deinit(gpa);
        while (lines.next()) |raw_next| {
            const next = std.mem.trimEnd(u8, raw_next, "\r");
            if (next.len > 0 and next[0] != ' ' and next[0] != '\t') break;
            const trimmed = std.mem.trim(u8, next, " \t");
            if (trimmed.len == 0) continue;
            if (parts.items.len > 0) try parts.append(gpa, ' ');
            try parts.appendSlice(gpa, trimmed);
        }
        return parts.toOwnedSlice(gpa);
    }
    return gpa.dupe(u8, "");
}

/// First 7 characters of a commit SHA (reference: src/agent/skillsrc.odin:191).
pub fn short_pin(pin: []const u8) []const u8 {
    return pin[0..@min(pin.len, 7)];
}

/// First clause of a description, at most 60 bytes on a UTF-8 codepoint boundary
/// (reference: src/agent/skillgroup.odin:102).
pub fn short_desc(gpa: Allocator, d: []const u8) Allocator.Error![]u8 {
    var s = std.mem.trim(u8, d, " \t\r\n");
    if (std.mem.findAny(u8, s, ".;:")) |i| {
        if (i > 0) s = s[0..i];
    }
    if (s.len <= 60) return gpa.dupe(u8, s);
    var cut: usize = 60;
    while (cut > 0 and (s[cut] & 0xc0) == 0x80) cut -= 1;
    const head = std.mem.trim(u8, s[0..cut], " \t\r\n");
    return std.mem.concat(gpa, u8, &.{ head, "…" });
}

pub fn ref_of(gpa: Allocator, branch: []const u8) Allocator.Error![]u8 {
    if (branch.len == 0) return gpa.dupe(u8, "origin/HEAD");
    return std.mem.concat(gpa, u8, &.{ "origin/", branch });
}

pub fn first_line(out: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, out, " \t\r\n");
    if (std.mem.findScalar(u8, trimmed, '\n')) |nl| {
        return std.mem.trim(u8, trimmed[0..nl], " \t\r\n");
    }
    return trimmed;
}

/// Validates a skill folder name against traversal before deletion
/// (reference: src/gui/app_skills.odin:168).
pub fn valid_remove_name(name: []const u8) bool {
    if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    return std.mem.findAny(u8, name, "/\\") == null;
}

/// Loads recorded sources from `<home>/.ymir/skill-sources.json` into `arena`
/// (reference: src/agent/skillsrc.odin:56).
pub fn skill_sources_load(io: Io, arena: Allocator, home: []const u8) []SkillSource {
    const file_path = skill_sources_file(arena, home) catch return &.{};
    const data = Dir.cwd().readFileAlloc(
        io,
        file_path,
        arena,
        .limited(SOURCES_JSON_MAX),
    ) catch return &.{};
    const parsed = std.json.parseFromSliceLeaky(SourcesFile, arena, data, .{
        .ignore_unknown_fields = true,
    }) catch return &.{};
    return arena.dupe(SkillSource, parsed.skills) catch return &.{};
}

/// Saves recorded sources atomically to `<home>/.ymir/skill-sources.json`
/// (reference: src/agent/skillsrc.odin:65).
pub fn skill_sources_save(
    io: Io,
    scratch: Allocator,
    list: []const SkillSource,
    home: []const u8,
) bool {
    const file_path = skill_sources_file(scratch, home) catch return false;
    if (path.dirname(file_path)) |dir_name| {
        Dir.cwd().createDirPath(io, dir_name) catch return false;
    }
    const payload: SourcesFile = .{ .skills = list };
    const data = std.json.Stringify.valueAlloc(
        scratch,
        payload,
        .{ .whitespace = .indent_2 },
    ) catch return false;
    const tmp = std.mem.concat(scratch, u8, &.{ file_path, ".tmp" }) catch return false;
    Dir.cwd().writeFile(io, .{ .sub_path = tmp, .data = data }) catch return false;
    Dir.cwd().rename(tmp, Dir.cwd(), file_path, io) catch return false;
    return true;
}

fn is_dir(io: Io, target: []const u8) bool {
    const stat = Dir.cwd().statFile(io, target, .{}) catch return false;
    return stat.kind == .directory;
}

fn path_exists(io: Io, target: []const u8) bool {
    _ = Dir.cwd().statFile(io, target, .{ .follow_symlinks = false }) catch return false;
    return true;
}

fn join_rel(gpa: Allocator, a: []const u8, b: []const u8) Allocator.Error![]u8 {
    if (a.len == 0) return gpa.dupe(u8, b);
    if (b.len == 0) return gpa.dupe(u8, a);
    return path.join(gpa, &.{ a, b });
}

/// Finds all folders under `root` containing `SKILL.md` (depth <= 4, skips `.` and `node_modules`)
/// (reference: src/agent/skillsrc.odin:119).
pub fn skill_folders(
    io: Io,
    arena: Allocator,
    root: []const u8,
) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const root_manifest = try join_rel(arena, root, "SKILL.md");
    if (path_exists(io, root_manifest)) {
        try out.append(arena, "");
        return out.items;
    }
    try skill_folders_in(io, arena, root, "", 0, &out);
    std.mem.sort([]const u8, out.items, {}, less_str);
    return out.items;
}

fn skill_folders_in(
    io: Io,
    arena: Allocator,
    root: []const u8,
    rel: []const u8,
    depth: usize,
    out: *std.ArrayList([]const u8),
) Allocator.Error!void {
    if (depth > 4) return;
    const cur = try join_rel(arena, root, rel);
    var dir = Dir.cwd().openDir(io, cur, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .directory) continue;
        if (std.mem.startsWith(u8, entry.name, ".") or
            std.mem.eql(u8, entry.name, "node_modules"))
        {
            continue;
        }
        const sub = try join_rel(arena, rel, entry.name);
        const manifest = try path.join(arena, &.{ root, sub, "SKILL.md" });
        if (path_exists(io, manifest)) {
            try out.append(arena, sub);
        } else {
            try skill_folders_in(io, arena, root, sub, depth + 1, out);
        }
    }
}

/// Skill folder name from `SKILL.md` frontmatter `name`, else directory basename, else `fallback`
/// (reference: src/agent/skillgroup.odin:39).
pub fn skill_dir_name(
    io: Io,
    arena: Allocator,
    dir_path: []const u8,
    fallback: []const u8,
) Allocator.Error![]u8 {
    const manifest = try join_rel(arena, dir_path, "SKILL.md");
    if (Dir.cwd().readFileAlloc(io, manifest, arena, .limited(SKILL_MD_MAX))) |text| {
        const raw = try skill_field(arena, text, "name");
        const slug = try skill_slug(arena, raw);
        if (slug.len > 0) return slug;
    } else |_| {}
    if (dir_path.len > 0) {
        const base = try skill_slug(arena, path.basename(dir_path));
        if (base.len > 0) return base;
    }
    return skill_slug(arena, fallback);
}

fn under_skills(rel: []const u8) bool {
    const sep = std.mem.findAny(u8, rel, "/\\") orelse return false;
    return sep > 0 and std.mem.eql(u8, rel[0..sep], "skills");
}

/// Picks skill folders to install: prefers top-level `skills/` if present and deduplicates by name
/// (reference: src/agent/skillgroup.odin:20).
pub fn skill_pick(
    io: Io,
    arena: Allocator,
    root: []const u8,
    folders: []const []const u8,
) Allocator.Error![]const []const u8 {
    var top = false;
    for (folders) |f| {
        if (under_skills(f)) {
            top = true;
            break;
        }
    }
    var out: std.ArrayList([]const u8) = .empty;
    var seen: std.array_hash_map.String(void) = .empty;
    for (folders) |f| {
        if (top and !under_skills(f)) continue;
        const full = try join_rel(arena, root, f);
        const name = try skill_dir_name(io, arena, full, path.basename(root));
        if (name.len == 0 or seen.contains(name)) continue;
        try seen.put(arena, name, {});
        try out.append(arena, f);
    }
    return out.items;
}

/// Copies a skill folder recursively, omitting top-level dot directories (like `.git`).
/// Returns `null` on success or an error string (reference: src/agent/skillgroup.odin:47).
pub fn skill_copy(io: Io, arena: Allocator, from: []const u8, dest: []const u8) ?[]const u8 {
    copy_dir_recursive(io, arena, from, dest, true) catch |err| {
        return std.fmt.allocPrint(arena, "{t}", .{err}) catch "copy failed";
    };
    return null;
}

fn copy_dir_recursive(
    io: Io,
    arena: Allocator,
    from: []const u8,
    dest: []const u8,
    top_level: bool,
) !void {
    try Dir.cwd().createDirPath(io, dest);
    var src_dir = try Dir.cwd().openDir(io, from, .{ .iterate = true });
    defer src_dir.close(io);
    var dst_dir = try Dir.cwd().openDir(io, dest, .{});
    defer dst_dir.close(io);
    var it = src_dir.iterate();
    while (try it.next(io)) |entry| {
        if (top_level and entry.kind == .directory and std.mem.startsWith(u8, entry.name, ".")) {
            continue;
        }
        const src_child = try path.join(arena, &.{ from, entry.name });
        const dst_child = try path.join(arena, &.{ dest, entry.name });
        switch (entry.kind) {
            .directory => try copy_dir_recursive(io, arena, src_child, dst_child, false),
            .file => {
                const bytes = try src_dir.readFileAlloc(io, entry.name, arena, .limited(16 << 20));
                try dst_dir.writeFile(io, .{ .sub_path = entry.name, .data = bytes });
            },
            else => {},
        }
    }
}

/// Lists sorted sub-skill folder names inside a group directory `gdir`
/// (reference: src/agent/skillgroup.odin:71).
pub fn skill_group_subs(
    io: Io,
    arena: Allocator,
    gdir: []const u8,
) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var dir = Dir.cwd().openDir(io, gdir, .{ .iterate = true }) catch return &.{};
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .directory or std.mem.startsWith(u8, entry.name, ".")) continue;
        const manifest = try path.join(arena, &.{ gdir, entry.name, "SKILL.md" });
        if (path_exists(io, manifest)) {
            try out.append(arena, try arena.dupe(u8, entry.name));
        }
    }
    std.mem.sort([]const u8, out.items, {}, less_str);
    return out.items;
}

/// Writes the group's index `SKILL.md` with `ymir-group: true`, `ymir-skills:`, and optional
/// `ymir-off: true` (reference: src/agent/skillgroup.odin:80).
pub fn skill_group_write(
    io: Io,
    arena: Allocator,
    gdir: []const u8,
    name: []const u8,
    off: []const []const u8,
    disabled: bool,
) bool {
    const subs = skill_group_subs(io, arena, gdir) catch return false;
    var on: std.ArrayList([]const u8) = .empty;
    var descs: std.ArrayList([]const u8) = .empty;
    for (subs) |sub| {
        if (contains_str(off, sub)) continue;
        const sub_md = path.join(arena, &.{ gdir, sub, "SKILL.md" }) catch return false;
        const text = Dir.cwd().readFileAlloc(io, sub_md, arena, .limited(SKILL_MD_MAX)) catch "";
        const desc = skill_field(arena, text, "description") catch return false;
        on.append(arena, sub) catch return false;
        descs.append(arena, desc) catch return false;
    }

    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    w.print(
        "---\nname: {s}\ndescription: A group of {d} skills: ",
        .{ name, on.items.len },
    ) catch return false;
    for (on.items, 0..) |sub, i| {
        if (i > 0) w.writeAll("; ") catch return false;
        const sd = short_desc(arena, descs.items[i]) catch return false;
        w.print("{s} ({s})", .{ sub, sd }) catch return false;
    }
    w.writeAll(
        ". Load this index to choose one.\nymir-group: true\nymir-skills:",
    ) catch return false;
    for (on.items) |sub| w.print(" {s}", .{sub}) catch return false;
    w.writeByte('\n') catch return false;
    if (disabled) w.writeAll("ymir-off: true\n") catch return false;
    w.print(
        "---\n# {s}\n\nThis group's skills. Load the one the task needs with " ++
            "codemode, then follow it:\n\n",
        .{name},
    ) catch return false;
    for (on.items, 0..) |sub, i| {
        w.print(
            "- {s}/{s}: {s}\n  skill{{load=\"{s}/{s}\"}}\n",
            .{ name, sub, descs.items[i], name, sub },
        ) catch return false;
    }

    const md_path = path.join(arena, &.{ gdir, "SKILL.md" }) catch return false;
    const tmp_path = std.mem.concat(arena, u8, &.{ md_path, ".tmp" }) catch return false;
    Dir.cwd().writeFile(io, .{ .sub_path = tmp_path, .data = out.written() }) catch return false;
    Dir.cwd().rename(tmp_path, Dir.cwd(), md_path, io) catch return false;
    return true;
}

/// Builds a skill group directory at `dest` from `rels` under `root` and writes its index
/// (reference: src/agent/skillgroup.odin:57).
pub fn skill_group_build(
    io: Io,
    arena: Allocator,
    root: []const u8,
    rels: []const []const u8,
    dest: []const u8,
    name: []const u8,
    off: []const []const u8,
    disabled: bool,
) struct { count: usize, err: ?[]const u8 } {
    Dir.cwd().createDirPath(io, dest) catch |err| {
        const msg = std.fmt.allocPrint(arena, "{t}", .{err}) catch "mkdir failed";
        return .{ .count = 0, .err = msg };
    };
    var count: usize = 0;
    for (rels) |rel| {
        const from = join_rel(arena, root, rel) catch
            return .{ .count = count, .err = "out of memory" };
        const sub = skill_dir_name(io, arena, from, rel) catch
            return .{ .count = count, .err = "out of memory" };
        const sub_dest = join_rel(arena, dest, sub) catch
            return .{ .count = count, .err = "out of memory" };
        if (sub.len == 0 or path_exists(io, sub_dest)) continue;
        if (skill_copy(io, arena, from, sub_dest)) |e| return .{ .count = count, .err = e };
        count += 1;
    }
    if (!skill_group_write(io, arena, dest, name, off, disabled)) {
        return .{ .count = count, .err = "could not write the group's SKILL.md" };
    }
    return .{ .count = count, .err = null };
}

/// Toggles a group (`sub == ""`) or one sub-skill on/off and rewrites both `skill-sources.json`
/// and the group's `SKILL.md` (reference: src/agent/skillgroup.odin:114).
pub fn skill_group_toggle(
    io: Io,
    arena: Allocator,
    group: []const u8,
    sub: []const u8,
    on: bool,
    home: []const u8,
) bool {
    const list = skill_sources_load(io, arena, home);
    var target: ?*SkillSource = null;
    for (list) |*s| {
        if (std.mem.eql(u8, s.name, group)) {
            target = s;
            break;
        }
    }
    const src = target orelse return false;
    if (!src.group) return false;
    if (sub.len == 0) {
        src.disabled = !on;
    } else {
        var next_off: std.ArrayList([]const u8) = .empty;
        for (src.off) |x| {
            if (!std.mem.eql(u8, x, sub)) next_off.append(arena, x) catch return false;
        }
        if (!on) next_off.append(arena, sub) catch return false;
        src.off = next_off.items;
    }
    if (!skill_sources_save(io, arena, list, home)) return false;
    const sdir = skills_dir(arena, home) catch return false;
    const gdir = path.join(arena, &.{ sdir, group }) catch return false;
    return skill_group_write(io, arena, gdir, group, src.off, src.disabled);
}

/// Builds a clean environment for git subprocesses: strips `GIT_*` and disables prompts
/// (reference: src/gui/app_skills_job.odin:396).
pub fn git_job_env(
    gpa: Allocator,
    base: *const std.process.Environ.Map,
) Allocator.Error!std.process.Environ.Map {
    var env: std.process.Environ.Map = .init(gpa);
    errdefer env.deinit();
    var it = base.iterator();
    while (it.next()) |kv| {
        if (std.mem.startsWith(u8, kv.key_ptr.*, "GIT_")) continue;
        try env.put(kv.key_ptr.*, kv.value_ptr.*);
    }
    try env.put("GIT_TERMINAL_PROMPT", "0");
    return env;
}

/// Background thread state for Add, Check, and Update jobs
/// (reference: src/gui/app_skills_job.odin:31).
pub const SkillJob = struct {
    gpa: Allocator,
    io: Io,
    kind: JobKind,
    arg: []u8,
    names: [][]u8,
    home: []u8,
    env: std.process.Environ.Map,
    mu: Io.Mutex = .init,
    evs: std.ArrayList(Event) = .empty,
    canceled: bool = false,
    running_child: ?std.process.Child.Id = null,
    done: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    /// Starts one background job (reference: src/gui/app_skills_job.odin:50).
    pub fn start(
        gpa: Allocator,
        io: Io,
        base_env: *const std.process.Environ.Map,
        kind: JobKind,
        arg: []const u8,
        names: []const []const u8,
        home: []const u8,
    ) !*SkillJob {
        const job = try gpa.create(SkillJob);
        errdefer gpa.destroy(job);
        const arg_copy = try gpa.dupe(u8, arg);
        errdefer gpa.free(arg_copy);
        const home_copy = try gpa.dupe(u8, home);
        errdefer gpa.free(home_copy);
        var names_copy = try gpa.alloc([]u8, names.len);
        var filled: usize = 0;
        errdefer {
            for (names_copy[0..filled]) |n| gpa.free(n);
            gpa.free(names_copy);
        }
        for (names, 0..) |n, i| {
            names_copy[i] = try gpa.dupe(u8, n);
            filled = i + 1;
        }
        var env = try git_job_env(gpa, base_env);
        errdefer env.deinit();

        job.* = .{
            .gpa = gpa,
            .io = io,
            .kind = kind,
            .arg = arg_copy,
            .names = names_copy,
            .home = home_copy,
            .env = env,
        };
        job.thread = try std.Thread.spawn(.{}, run, .{job});
        return job;
    }

    /// Cancels the job and terminates any active child git process
    /// (reference: src/gui/app_skills_job.odin:62).
    pub fn cancel(job: *SkillJob) void {
        job.mu.lockUncancelable(job.io);
        defer job.mu.unlock(job.io);
        job.canceled = true;
        if (job.running_child) |pid| {
            kill_child_id(pid);
        }
    }

    /// Cancels, joins the worker thread, and frees all owned memory
    /// (reference: src/gui/app_skills_job.odin:68).
    pub fn destroy(job: *SkillJob) void {
        if (job.thread) |th| {
            job.cancel();
            th.join();
            job.thread = null;
        }
        const gpa = job.gpa;
        gpa.free(job.arg);
        gpa.free(job.home);
        for (job.names) |n| gpa.free(n);
        gpa.free(job.names);
        for (job.evs.items) |*ev| ev.deinit(gpa);
        job.evs.deinit(gpa);
        job.env.deinit();
        gpa.destroy(job);
    }

    pub fn is_canceled(job: *SkillJob) bool {
        job.mu.lockUncancelable(job.io);
        defer job.mu.unlock(job.io);
        return job.canceled;
    }

    /// Enqueues a progress event for the UI thread (reference: src/gui/app_skills_job.odin:123).
    pub fn emit(job: *SkillJob, name: []const u8, kind: EvKind, text: []const u8) void {
        const name_copy = job.gpa.dupe(u8, name) catch return;
        const text_copy = job.gpa.dupe(u8, text) catch {
            job.gpa.free(name_copy);
            return;
        };
        job.mu.lockUncancelable(job.io);
        defer job.mu.unlock(job.io);
        job.evs.append(job.gpa, .{
            .name = name_copy,
            .text = text_copy,
            .kind = kind,
        }) catch {
            job.gpa.free(name_copy);
            job.gpa.free(text_copy);
        };
    }

    /// Drains all queued events since the last call (ownership transfers to caller).
    pub fn drain_events(job: *SkillJob) std.ArrayList(Event) {
        job.mu.lockUncancelable(job.io);
        defer job.mu.unlock(job.io);
        const taken = job.evs;
        job.evs = .empty;
        return taken;
    }

    fn run(job: *SkillJob) void {
        defer job.done.store(true, .release);
        var arena_state: std.heap.ArenaAllocator = .init(job.gpa);
        defer arena_state.deinit();
        var sk: SkillRun = .{
            .job = job,
            .arena = arena_state.allocator(),
        };
        defer sk.end();
        switch (job.kind) {
            .add => sk.add(),
            .check => sk.check(),
            .update => sk.update(),
        }
    }
};

const Clone = struct {
    dir: []const u8 = "",
    head: []const u8 = "",
    err: []const u8 = "",
};

const SkillRun = struct {
    job: *SkillJob,
    arena: Allocator,
    list: std.ArrayList(SkillSource) = .empty,
    dirty: bool = false,
    clones: std.array_hash_map.String(Clone) = .empty,
    mirrors: std.array_hash_map.String([]const u8) = .empty,

    /// Loads recorded sources and initializes per-job caches
    /// (reference: src/gui/app_skills_job.odin:130).
    fn load(sk: *SkillRun) void {
        const loaded = skill_sources_load(sk.job.io, sk.arena, sk.job.home);
        sk.list.appendSlice(sk.arena, loaded) catch |err| {
            std.log.scoped(.skills_job).warn("load sources: {t}", .{err});
        };
    }

    /// Saves modified sources and deletes temporary clones
    /// (reference: src/gui/app_skills_job.odin:139).
    fn end(sk: *SkillRun) void {
        if (sk.dirty and !skill_sources_save(sk.job.io, sk.arena, sk.list.items, sk.job.home)) {
            sk.job.emit("", .failed, "Could not save the list of sources.");
        }
        var it = sk.clones.iterator();
        while (it.next()) |kv| {
            if (kv.value_ptr.dir.len > 0) {
                delete_tree_cleanup(sk.job.io, kv.value_ptr.dir);
            }
        }
    }

    /// Add: local folder or Git link (reference: src/gui/app_skills_job.odin:152).
    fn add(sk: *SkillRun) void {
        const j = sk.job;
        sk.load();
        const dir = skills_dir(sk.arena, j.home) catch return;
        const arg = std.mem.trim(u8, j.arg, " \t\r\n");
        if (skill_link_is_local(j.io, sk.arena, j.home, arg)) {
            const expanded = expand_home(sk.arena, j.home, arg) catch return;
            const root = real_or_abs(j.io, sk.arena, expanded);
            if (!is_dir(j.io, root)) {
                const msg = std.fmt.allocPrint(
                    sk.arena,
                    "{s} is not a folder.",
                    .{arg},
                ) catch "not a folder";
                j.emit("", .failed, msg);
                return;
            }
            const found = skill_folders(j.io, sk.arena, root) catch return;
            const folders = skill_pick(j.io, sk.arena, root, found) catch return;
            if (folders.len == 0) {
                const msg = std.fmt.allocPrint(
                    sk.arena,
                    "No SKILL.md found in {s}.",
                    .{arg},
                ) catch "No SKILL.md found.";
                j.emit("", .failed, msg);
                return;
            }
            if (folders.len > 1) {
                sk.install_group(dir, root, folders, path.basename(root), .{ .from = root });
                return;
            }
            for (folders) |rel| {
                if (j.is_canceled()) return;
                const from = join_rel(sk.arena, root, rel) catch return;
                sk.install_one(dir, from, path.basename(root), .{ .from = from });
            }
            return;
        }
        const l = skill_link(arg);
        const clone_msg = std.fmt.allocPrint(
            sk.arena,
            "Cloning {s}…",
            .{l.url},
        ) catch "Cloning…";
        j.emit("", .working, clone_msg);
        const c = sk.clone(l.url, l.branch);
        if (c.err.len > 0) {
            j.emit("", .failed, c.err);
            return;
        }
        const root = join_rel(sk.arena, c.dir, l.path) catch return;
        const found = skill_folders(j.io, sk.arena, root) catch return;
        const folders = skill_pick(j.io, sk.arena, root, found) catch return;
        if (folders.len == 0) {
            const msg = std.fmt.allocPrint(
                sk.arena,
                "No SKILL.md found in {s}.",
                .{arg},
            ) catch "No SKILL.md found.";
            j.emit("", .failed, msg);
            return;
        }
        const repo = path.basename(std.mem.trimEnd(u8, l.url, ".git"));
        if (folders.len > 1) {
            sk.install_group(dir, root, folders, repo, .{
                .url = l.url,
                .path = l.path,
                .branch = l.branch,
                .commit = c.head,
            });
            return;
        }
        for (folders) |rel| {
            if (j.is_canceled()) return;
            const from = join_rel(sk.arena, root, rel) catch return;
            const sub_path = join_rel(sk.arena, l.path, rel) catch return;
            sk.install_one(dir, from, repo, .{
                .url = l.url,
                .path = sub_path,
                .branch = l.branch,
                .commit = c.head,
            });
        }
    }

    /// Installs one skill without replacing an existing folder
    /// (reference: src/gui/app_skills_job.odin:206).
    fn install_one(
        sk: *SkillRun,
        dir: []const u8,
        from: []const u8,
        fallback: []const u8,
        src: SkillSource,
    ) void {
        const j = sk.job;
        const name = skill_dir_name(j.io, sk.arena, from, fallback) catch return;
        if (name.len == 0) {
            const msg = std.fmt.allocPrint(
                sk.arena,
                "No SKILL.md found in {s}.",
                .{from},
            ) catch "No SKILL.md found.";
            j.emit("", .failed, msg);
            return;
        }
        const dest = join_rel(sk.arena, dir, name) catch return;
        if (path_exists(j.io, dest)) {
            j.emit(name, .failed, "A skill with this name exists already.");
            return;
        }
        j.emit(name, .working, "Adding…");
        if (skill_copy(j.io, sk.arena, from, dest)) |err_msg| {
            delete_tree_cleanup(j.io, dest);
            j.emit(name, .failed, err_msg);
            return;
        }
        var rec = src;
        rec.name = name;
        sk.list.append(sk.arena, rec) catch return;
        sk.dirty = true;
        j.emit(name, .ok, "Added");
    }

    /// Installs multiple skill folders as one group (reference: src/gui/app_skills_job.odin:234).
    fn install_group(
        sk: *SkillRun,
        dir: []const u8,
        root: []const u8,
        rels: []const []const u8,
        group: []const u8,
        src: SkillSource,
    ) void {
        const j = sk.job;
        const slug = skill_slug(sk.arena, group) catch return;
        const name: []const u8 = if (slug.len > 0) slug else "skills";
        const dest = join_rel(sk.arena, dir, name) catch return;
        if (path_exists(j.io, dest)) {
            j.emit(name, .failed, "A skill with this name exists already.");
            return;
        }
        j.emit(name, .working, "Adding…");
        const built = skill_group_build(j.io, sk.arena, root, rels, dest, name, &.{}, false);
        if (built.err) |err_msg| {
            delete_tree_cleanup(j.io, dest);
            j.emit(name, .failed, err_msg);
            return;
        }
        var rec = src;
        rec.name = name;
        rec.group = true;
        sk.list.append(sk.arena, rec) catch return;
        sk.dirty = true;
        const msg = std.fmt.allocPrint(
            sk.arena,
            "Added a group of {d} skills",
            .{built.count},
        ) catch "Added";
        j.emit(name, .ok, msg);
    }

    /// Checks each Git source for upstream changes since its recorded commit
    /// (reference: src/gui/app_skills_job.odin:260).
    fn check(sk: *SkillRun) void {
        const j = sk.job;
        sk.load();
        for (sk.list.items) |s| {
            if (s.url.len == 0) continue;
            if (j.is_canceled()) return;
            j.emit(s.name, .working, "Checking…");
            const why = sk.mirror(s.url, s.branch);
            if (why.len > 0) {
                j.emit(s.name, .failed, why);
                continue;
            }
            if (s.commit.len == 0) {
                j.emit(s.name, .failed, "Its commit is not recorded: remove it and add it again.");
                continue;
            }
            const mdir = skill_mirror_dir(sk.arena, j.home, s.url) catch continue;
            const ref = ref_of(sk.arena, s.branch) catch continue;
            const target_path: []const u8 = if (s.path.len > 0) s.path else ".";
            const res = sk.job_git(mdir, &.{ "diff", "--quiet", s.commit, ref, "--", target_path });
            switch (res.code) {
                0 => j.emit(s.name, .update_no, ""),
                1 => j.emit(s.name, .update_yes, ""),
                else => {
                    const line = first_line(res.out);
                    j.emit(s.name, .failed, if (line.len > 0) line else "git failed.");
                },
            }
        }
    }

    /// Ensures the blobless mirror exists and is fetched once per job
    /// (reference: src/gui/app_skills_job.odin:295).
    fn mirror(sk: *SkillRun, url: []const u8, branch: []const u8) []const u8 {
        const key = std.fmt.allocPrint(
            sk.arena,
            "{s}\n{s}",
            .{ url, branch },
        ) catch return "git failed.";
        if (sk.mirrors.get(key)) |cached| return cached;
        const mdir = skill_mirror_dir(sk.arena, sk.job.home, url) catch return "git failed.";
        const res = if (path_exists(sk.job.io, mdir))
            sk.job_git(mdir, &.{ "fetch", "--quiet" })
        else blk: {
            if (path.dirname(mdir)) |parent| {
                Dir.cwd().createDirPath(sk.job.io, parent) catch return "git failed.";
            }
            var argv: std.ArrayList([]const u8) = .empty;
            argv.appendSlice(sk.arena, &.{
                "git", "clone", "--quiet", "--filter=blob:none", "--no-checkout",
            }) catch return "git failed.";
            if (branch.len > 0) {
                argv.appendSlice(sk.arena, &.{ "--branch", branch }) catch return "git failed.";
            }
            argv.appendSlice(sk.arena, &.{ url, mdir }) catch return "git failed.";
            break :blk sk.job_exec(argv.items);
        };
        const why: []const u8 = if (res.code == 0)
            ""
        else blk: {
            const line = first_line(res.out);
            break :blk if (line.len > 0) line else "git failed.";
        };
        sk.mirrors.put(sk.arena, key, why) catch |err| {
            std.log.scoped(.skills_job).warn("mirror cache: {t}", .{err});
        };
        return why;
    }

    /// Updates each named skill in place while preserving group enable settings
    /// (reference: src/gui/app_skills_job.odin:320).
    fn update(sk: *SkillRun) void {
        const j = sk.job;
        sk.load();
        const dir = skills_dir(sk.arena, j.home) catch return;
        for (j.names) |name| {
            if (j.is_canceled()) return;
            var found: ?*SkillSource = null;
            for (sk.list.items) |*item| {
                if (std.mem.eql(u8, item.name, name)) {
                    found = item;
                    break;
                }
            }
            const s = found orelse continue;
            if (s.url.len == 0) continue;
            j.emit(name, .working, "Updating…");
            const c = sk.clone(s.url, s.branch);
            if (c.err.len > 0) {
                j.emit(name, .failed, c.err);
                continue;
            }
            const from = join_rel(sk.arena, c.dir, s.path) catch continue;
            var rels: []const []const u8 = &.{};
            const missing_upstream = if (s.group) blk: {
                const folders = skill_folders(j.io, sk.arena, from) catch break :blk true;
                rels = skill_pick(j.io, sk.arena, from, folders) catch break :blk true;
                break :blk rels.len == 0;
            } else blk: {
                const md = join_rel(sk.arena, from, "SKILL.md") catch break :blk true;
                break :blk !path_exists(j.io, md);
            };
            if (missing_upstream) {
                j.emit(name, .failed, "The skill is not in the repository any more.");
                continue;
            }
            const dest = join_rel(sk.arena, dir, name) catch continue;
            const next = std.mem.concat(sk.arena, u8, &.{ dest, ".new" }) catch continue;
            delete_tree_cleanup(j.io, next);
            const copy_err: ?[]const u8 = if (s.group)
                skill_group_build(j.io, sk.arena, from, rels, next, name, s.off, s.disabled).err
            else
                skill_copy(j.io, sk.arena, from, next);
            if (copy_err) |err_msg| {
                delete_tree_cleanup(j.io, next);
                j.emit(name, .failed, err_msg);
                continue;
            }
            delete_tree_cleanup(j.io, dest);
            Dir.cwd().rename(next, Dir.cwd(), dest, j.io) catch {
                j.emit(name, .failed, "Could not replace the skill's folder.");
                continue;
            };
            s.commit = c.head;
            sk.dirty = true;
            const msg = std.fmt.allocPrint(
                sk.arena,
                "Updated to {s}",
                .{short_pin(c.head)},
            ) catch "Updated";
            j.emit(name, .ok, msg);
        }
    }

    /// Shallow-clones `url` (at `branch`) once per job
    /// (reference: src/gui/app_skills_job.odin:364).
    fn clone(sk: *SkillRun, url: []const u8, branch: []const u8) Clone {
        const key = std.fmt.allocPrint(
            sk.arena,
            "{s}\n{s}",
            .{ url, branch },
        ) catch return .{ .err = "git failed." };
        if (sk.clones.get(key)) |cached| return cached;
        const base = skill_mirror_dir(sk.arena, sk.job.home, "tmp") catch
            return .{ .err = "git failed." };
        const stamp = Io.Timestamp.now(sk.job.io, .real).nanoseconds;
        const tmp = std.fmt.allocPrint(
            sk.arena,
            "{s}/{d}",
            .{ base, stamp },
        ) catch return .{ .err = "git failed." };
        if (path.dirname(tmp)) |parent| {
            Dir.cwd().createDirPath(sk.job.io, parent) catch return .{ .err = "git failed." };
        }
        var argv: std.ArrayList([]const u8) = .empty;
        argv.appendSlice(
            sk.arena,
            &.{ "git", "clone", "--quiet", "--depth", "1" },
        ) catch return .{ .err = "git failed." };
        if (branch.len > 0) {
            argv.appendSlice(sk.arena, &.{ "--branch", branch }) catch
                return .{ .err = "git failed." };
        }
        argv.appendSlice(sk.arena, &.{ url, tmp }) catch return .{ .err = "git failed." };
        const res = sk.job_exec(argv.items);
        var c: Clone = .{};
        if (res.code != 0) {
            delete_tree_cleanup(sk.job.io, tmp);
            const line = first_line(res.out);
            c.err = if (line.len > 0) line else "git failed.";
        } else {
            const head_res = sk.job_git(tmp, &.{ "rev-parse", "HEAD" });
            c.dir = tmp;
            c.head = std.mem.trim(u8, head_res.out, " \t\r\n");
        }
        sk.clones.put(sk.arena, key, c) catch |err| {
            std.log.scoped(.skills_job).warn("clone cache: {t}", .{err});
        };
        return c;
    }

    const ExecResult = struct { out: []const u8, code: i32 };

    fn job_git(sk: *SkillRun, dir: []const u8, args: []const []const u8) ExecResult {
        var argv: std.ArrayList([]const u8) = .empty;
        argv.appendSlice(sk.arena, &.{ "git", "-C", dir }) catch return .{ .out = "", .code = -1 };
        argv.appendSlice(sk.arena, args) catch return .{ .out = "", .code = -1 };
        return sk.job_exec(argv.items);
    }

    /// Runs `argv` capturing stdout+stderr up to `SKILL_OUT_CAP`, killable by `SkillJob.cancel`
    /// (reference: src/gui/app_skills_job.odin:415).
    fn job_exec(sk: *SkillRun, argv: []const []const u8) ExecResult {
        const j = sk.job;
        j.mu.lockUncancelable(j.io);
        if (j.canceled) {
            j.mu.unlock(j.io);
            return .{ .out = "", .code = -1 };
        }
        var child = std.process.spawn(j.io, .{
            .argv = argv,
            .environ_map = &j.env,
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .pipe,
        }) catch {
            j.mu.unlock(j.io);
            return .{ .out = "", .code = -1 };
        };
        j.running_child = child.id;
        j.mu.unlock(j.io);

        var out: std.ArrayList(u8) = .empty;
        var mr_buf: Io.File.MultiReader.Buffer(2) = undefined;
        var reader: Io.File.MultiReader = undefined;
        reader.init(sk.arena, j.io, mr_buf.toStreams(), &.{ child.stdout.?, child.stderr.? });
        defer reader.deinit();
        while (reader.fill(4096, .none)) |_| {
            const total = reader.reader(0).buffered().len + reader.reader(1).buffered().len;
            if (total >= SKILL_OUT_CAP) break;
        } else |err| switch (err) {
            error.EndOfStream => {},
            else => {},
        }
        const s0 = reader.reader(0).buffered();
        const s1 = reader.reader(1).buffered();
        const take0 = @min(s0.len, SKILL_OUT_CAP);
        out.appendSlice(sk.arena, s0[0..take0]) catch |err| {
            std.log.scoped(.skills_job).warn("capture stdout: {t}", .{err});
        };
        const rem = SKILL_OUT_CAP -| out.items.len;
        if (rem > 0 and s1.len > 0) {
            out.appendSlice(sk.arena, s1[0..@min(s1.len, rem)]) catch |err| {
                std.log.scoped(.skills_job).warn("capture stderr: {t}", .{err});
            };
        }

        const term = child.wait(j.io) catch {
            j.mu.lockUncancelable(j.io);
            j.running_child = null;
            j.mu.unlock(j.io);
            return .{ .out = out.items, .code = -1 };
        };
        j.mu.lockUncancelable(j.io);
        j.running_child = null;
        const was_canceled = j.canceled;
        j.mu.unlock(j.io);
        if (was_canceled) return .{ .out = out.items, .code = -1 };
        const code: i32 = switch (term) {
            .exited => |c| @intCast(c),
            else => -1,
        };
        return .{ .out = out.items, .code = code };
    }
};

fn real_or_abs(io: Io, arena: Allocator, raw: []const u8) []const u8 {
    var buf: [4096]u8 = undefined;
    if (Dir.cwd().realPathFile(io, raw, &buf)) |n| {
        return arena.dupe(u8, buf[0..n]) catch raw;
    } else |_| return raw;
}

fn delete_tree_cleanup(io: Io, target: []const u8) void {
    Dir.cwd().deleteTree(io, target) catch |err| {
        std.log.scoped(.skills_job).warn("cleanup {s}: {t}", .{ target, err });
    };
}

fn kill_child_id(id: std.process.Child.Id) void {
    if (builtin.os.tag != .windows and builtin.os.tag != .wasi) {
        std.posix.kill(id, .KILL) catch |err| switch (err) {
            error.ProcessNotFound => {},
            else => std.log.scoped(.skills_job).warn("kill child: {t}", .{err}),
        };
    }
}

fn less_str(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

fn contains_str(list: []const []const u8, needle: []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, item, needle)) return true;
    }
    return false;
}

/// Owns the active `SkillJob` on the GUI thread and services all `InstallSkills` requests
/// (reference: src/gui/app_skills.odin:42-190).
pub const Controller = struct {
    job: ?*SkillJob = null,

    pub fn deinit(ctrl: *Controller) void {
        if (ctrl.job) |j| {
            j.destroy();
            ctrl.job = null;
        }
    }

    /// Reloads `<home>/.ymir/skill-sources.json` and each group's sub-skills into the UI
    /// (reference: src/gui/app_skills.odin:42).
    pub fn reload(
        ui: *InstallSkills,
        io: Io,
        gpa: Allocator,
        home: []const u8,
    ) Allocator.Error!void {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const loaded = skill_sources_load(io, arena, home);
        const sdir = try skills_dir(arena, home);

        var next: std.ArrayList(InstallSkills.Source) = .empty;
        errdefer {
            for (next.items) |*s| s.deinit(gpa);
            next.deinit(gpa);
        }
        for (loaded) |rec| {
            var off_copy = try gpa.alloc([]u8, rec.off.len);
            var off_n: usize = 0;
            errdefer {
                for (off_copy[0..off_n]) |x| gpa.free(x);
                gpa.free(off_copy);
            }
            for (rec.off, 0..) |x, i| {
                off_copy[i] = try gpa.dupe(u8, x);
                off_n = i + 1;
            }

            var subs_copy: [][]u8 = &.{};
            if (rec.group) {
                const gdir = try path.join(arena, &.{ sdir, rec.name });
                const subs = try skill_group_subs(io, arena, gdir);
                subs_copy = try gpa.alloc([]u8, subs.len);
                var sub_n: usize = 0;
                errdefer {
                    for (subs_copy[0..sub_n]) |x| gpa.free(x);
                    gpa.free(subs_copy);
                }
                for (subs, 0..) |x, i| {
                    subs_copy[i] = try gpa.dupe(u8, x);
                    sub_n = i + 1;
                }
            }

            try next.append(gpa, .{
                .name = try gpa.dupe(u8, rec.name),
                .url = try gpa.dupe(u8, rec.url),
                .path = try gpa.dupe(u8, rec.path),
                .branch = try gpa.dupe(u8, rec.branch),
                .commit = try gpa.dupe(u8, rec.commit),
                .from = try gpa.dupe(u8, rec.from),
                .group = rec.group,
                .off = off_copy,
                .disabled = rec.disabled,
                .subs = subs_copy,
            });
        }
        ui.replace_srcs(gpa, next);
    }

    /// Removes one installed skill folder and its source record
    /// (reference: src/gui/app_skills.odin:166).
    pub fn remove(
        ctrl: *Controller,
        app: *ymir_app.App,
        io: Io,
        home: []const u8,
        name: []const u8,
    ) Allocator.Error!void {
        if (ctrl.job != null or !valid_remove_name(name)) return;
        var arena_state: std.heap.ArenaAllocator = .init(app.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const sdir = try skills_dir(arena, home);
        const target = try path.join(arena, &.{ sdir, name });
        Dir.cwd().deleteTree(io, target) catch {
            try app.install_skills.say(
                app.gpa,
                "",
                .failed,
                "Could not delete the skill's folder.",
            );
            return;
        };
        const existing = skill_sources_load(io, arena, home);
        var kept: std.ArrayList(SkillSource) = .empty;
        for (existing) |rec| {
            if (!std.mem.eql(u8, rec.name, name)) try kept.append(arena, rec);
        }
        _ = skill_sources_save(io, arena, kept.items, home);
        app.install_skills.clear_state(app.gpa, name);
        try reload(&app.install_skills, io, app.gpa, home);
        if (app.current() != null and app.intent == .none) app.intent = .palette_load;
    }

    /// Toggles a group or one sub-skill on/off (reference: src/gui/app_skills.odin:185).
    pub fn toggle(
        ctrl: *Controller,
        app: *ymir_app.App,
        io: Io,
        home: []const u8,
        group: []const u8,
        sub: []const u8,
        on: bool,
    ) Allocator.Error!void {
        if (ctrl.job != null) return;
        var arena_state: std.heap.ArenaAllocator = .init(app.gpa);
        defer arena_state.deinit();
        if (!skill_group_toggle(io, arena_state.allocator(), group, sub, on, home)) {
            try app.install_skills.say(
                app.gpa,
                "",
                .failed,
                "Could not save the list of sources.",
            );
        }
        try reload(&app.install_skills, io, app.gpa, home);
        if (app.current() != null and app.intent == .none) app.intent = .palette_load;
    }

    /// Pumps the active background job and handles any new UI request
    /// (reference: src/gui/app_skills.odin:107). Returns true when UI state changed.
    pub fn tick(
        ctrl: *Controller,
        app: *ymir_app.App,
        ctx: *ymui.Context,
        io: Io,
        environ: *const std.process.Environ.Map,
        home_opt: ?[]const u8,
    ) Allocator.Error!bool {
        const home = home_opt orelse return false;
        var changed = false;

        if (ctrl.job) |job| {
            const done = job.done.load(.acquire);
            var evs = job.drain_events();
            defer {
                for (evs.items) |*ev| ev.deinit(app.gpa);
                evs.deinit(app.gpa);
            }
            for (evs.items) |*ev| {
                try app.install_skills.apply_event(app.gpa, job.kind, ev);
                changed = true;
            }
            if (!done) {
                ctx.wake_at(ctx.now_ms +| 200, @src());
            } else {
                const kind = job.kind;
                job.destroy();
                ctrl.job = null;
                try app.install_skills.finish_job(app.gpa);
                try reload(&app.install_skills, io, app.gpa, home);
                if (kind != .check and app.current() != null and app.intent == .none) {
                    app.intent = .palette_load;
                }
                changed = true;
            }
        }

        if (app.install_skills.take_request()) |req| {
            changed = true;
            switch (req) {
                .reload => try reload(&app.install_skills, io, app.gpa, home),
                .add => |arg| {
                    if (ctrl.job == null and arg.len > 0) {
                        if (SkillJob.start(app.gpa, io, environ, .add, arg, &.{}, home)) |job| {
                            ctrl.job = job;
                            app.install_skills.running = true;
                        } else |_| {
                            try app.install_skills.say(app.gpa, "", .failed, "git failed.");
                        }
                    }
                },
                .check => {
                    if (ctrl.job == null) {
                        if (SkillJob.start(app.gpa, io, environ, .check, "", &.{}, home)) |job| {
                            ctrl.job = job;
                            app.install_skills.running = true;
                        } else |_| {
                            try app.install_skills.say(app.gpa, "", .failed, "git failed.");
                        }
                    }
                },
                .update_one => |name| {
                    if (ctrl.job == null and name.len > 0) {
                        const target = [_][]const u8{name};
                        if (SkillJob.start(app.gpa, io, environ, .update, "", &target, home)) |j| {
                            ctrl.job = j;
                            app.install_skills.running = true;
                        } else |_| {
                            try app.install_skills.say(app.gpa, "", .failed, "git failed.");
                        }
                    }
                },
                .update_all => {
                    if (ctrl.job == null) {
                        var names: std.ArrayList([]const u8) = .empty;
                        defer names.deinit(app.gpa);
                        try app.install_skills.updatable_names(&names, app.gpa);
                        if (names.items.len > 0) {
                            const started = SkillJob.start(
                                app.gpa,
                                io,
                                environ,
                                .update,
                                "",
                                names.items,
                                home,
                            );
                            if (started) |j| {
                                ctrl.job = j;
                                app.install_skills.running = true;
                            } else |_| {
                                try app.install_skills.say(app.gpa, "", .failed, "git failed.");
                            }
                        }
                    }
                },
                .cancel => {
                    if (ctrl.job) |job| job.cancel();
                },
                .remove => |name| try ctrl.remove(app, io, home, name),
                .toggle => |t| try ctrl.toggle(app, io, home, t.group, t.sub, t.on),
            }
        }
        return changed;
    }
};

// reference: src/gui/app_skills.odin:166; src/gui/app_skills_job.odin:152
test "skills job: link parsing, slugs, frontmatter fields, and remove name validation" {
    const testing = std.testing;
    const gpa = testing.allocator;

    const gh = skill_link("https://github.com/org/repo/tree/main/skills/demo");
    try testing.expectEqualStrings("https://github.com/org/repo", gh.url);
    try testing.expectEqualStrings("main", gh.branch);
    try testing.expectEqualStrings("skills/demo", gh.path);

    const blob_gh = skill_link("https://github.com/org/repo/blob/dev/a/b/SKILL.md");
    try testing.expectEqualStrings("https://github.com/org/repo", blob_gh.url);
    try testing.expectEqualStrings("dev", blob_gh.branch);
    try testing.expectEqualStrings("a/b", blob_gh.path);

    const slug = try skill_slug(gpa, "My Cool_Skill!!");
    defer gpa.free(slug);
    try testing.expectEqualStrings("my-cool_skill", slug);

    const doc = "---\nname: \"Demo Skill\"\ndescription: 'Handles testing.'\n---\nBody\n";
    const name = try skill_field(gpa, doc, "name");
    defer gpa.free(name);
    try testing.expectEqualStrings("Demo Skill", name);
    const desc = try skill_field(gpa, doc, "description");
    defer gpa.free(desc);
    try testing.expectEqualStrings("Handles testing.", desc);

    try testing.expectEqualStrings("1234567", short_pin("1234567890abcdef"));
    try testing.expectEqualStrings("abc", short_pin("abc"));

    try testing.expect(valid_remove_name("demo-skill"));
    try testing.expect(!valid_remove_name(""));
    try testing.expect(!valid_remove_name(".."));
    try testing.expect(!valid_remove_name("a/b"));
    try testing.expect(!valid_remove_name("a\\b"));
}

// reference: src/gui/app_skills_job.odin:130, :139, :152, :206, :234
// reference: src/gui/app_skills.odin:42, :166, :185
test "skills job: local single and group install, reload, toggle, and remove" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &path_buf);
    const root = path_buf[0..root_len];

    const home = try std.fs.path.join(gpa, &.{ root, "home" });
    defer gpa.free(home);
    try std.Io.Dir.cwd().createDirPath(io, home);

    // Create a local single skill folder.
    const single_src = try std.fs.path.join(gpa, &.{ root, "src-single" });
    defer gpa.free(single_src);
    try std.Io.Dir.cwd().createDirPath(io, single_src);
    {
        const md_path = try std.fs.path.join(gpa, &.{ single_src, "SKILL.md" });
        defer gpa.free(md_path);
        const f = try std.Io.Dir.cwd().createFile(io, md_path, .{});
        defer f.close(io);
        try f.writeStreamingAll(
            io,
            "---\nname: alpha\ndescription: Alpha test skill.\n---\n# Alpha\n",
        );
    }

    // Create a local multi-skill pack folder (group install).
    const pack_src = try std.fs.path.join(gpa, &.{ root, "src-pack" });
    defer gpa.free(pack_src);
    for ([_][]const u8{ "one", "two" }) |sub| {
        const dir = try std.fs.path.join(gpa, &.{ pack_src, sub });
        defer gpa.free(dir);
        try std.Io.Dir.cwd().createDirPath(io, dir);
        const md_path = try std.fs.path.join(gpa, &.{ dir, "SKILL.md" });
        defer gpa.free(md_path);
        const f = try std.Io.Dir.cwd().createFile(io, md_path, .{});
        defer f.close(io);
        const content = if (std.mem.eql(u8, sub, "one"))
            "---\nname: one\ndescription: First member.\n---\n"
        else
            "---\nname: two\ndescription: Second member.\n---\n";
        try f.writeStreamingAll(io, content);
    }

    var env_map: std.process.Environ.Map = .init(gpa);
    defer env_map.deinit();
    var app: ymir_app.App = .init(gpa);
    defer app.deinit();
    const ctx = try ymui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var ctrl: Controller = .{};
    defer ctrl.deinit();

    // Install single local skill via SkillJob + Controller.tick.
    {
        const job = try SkillJob.start(gpa, io, &env_map, .add, single_src, &.{}, home);
        ctrl.job = job;
        app.install_skills.running = true;
        var spins: usize = 0;
        while (ctrl.job != null and spins < 500) : (spins += 1) {
            _ = try ctrl.tick(&app, ctx, io, &env_map, home);
            if (ctrl.job != null) try io.sleep(.fromMilliseconds(5), .awake);
        }
        try testing.expect(ctrl.job == null);
        try testing.expect(!app.install_skills.running);
        try testing.expectEqual(@as(usize, 1), app.install_skills.srcs.items.len);
        try testing.expectEqualStrings("alpha", app.install_skills.srcs.items[0].name);
    }

    // Install multi-skill group via SkillJob + Controller.tick.
    {
        const job = try SkillJob.start(gpa, io, &env_map, .add, pack_src, &.{}, home);
        ctrl.job = job;
        app.install_skills.running = true;
        var spins: usize = 0;
        while (ctrl.job != null and spins < 500) : (spins += 1) {
            _ = try ctrl.tick(&app, ctx, io, &env_map, home);
            if (ctrl.job != null) try io.sleep(.fromMilliseconds(5), .awake);
        }
        try testing.expect(ctrl.job == null);
        try testing.expectEqual(@as(usize, 2), app.install_skills.srcs.items.len);
    }

    // Find the group source and toggle one sub-skill off, then remove both installs.
    var group_name: ?[]const u8 = null;
    for (app.install_skills.srcs.items) |src| {
        if (src.group) {
            group_name = src.name;
            try testing.expectEqual(@as(usize, 2), src.subs.len);
        }
    }
    const gname = try gpa.dupe(u8, group_name orelse return error.MissingGroup);
    defer gpa.free(gname);

    try ctrl.toggle(&app, io, home, gname, "one", false);
    for (app.install_skills.srcs.items) |src| {
        if (std.mem.eql(u8, src.name, gname)) {
            try testing.expectEqual(@as(usize, 1), src.off.len);
            try testing.expectEqualStrings("one", src.off[0]);
        }
    }

    try ctrl.remove(&app, io, home, "alpha");
    try ctrl.remove(&app, io, home, gname);
    try testing.expectEqual(@as(usize, 0), app.install_skills.srcs.items.len);
}

// reference: src/gui/app_skills_job.odin:50, :62, :87, :123, :260, :320
test "skills job: Git add, check for updates, and update record new commit" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &path_buf);
    const root = path_buf[0..root_len];

    const home = try std.fs.path.join(gpa, &.{ root, "home" });
    defer gpa.free(home);
    try std.Io.Dir.cwd().createDirPath(io, home);

    const repo = try std.fs.path.join(gpa, &.{ root, "skill-repo" });
    defer gpa.free(repo);
    try std.Io.Dir.cwd().createDirPath(io, repo);

    const run_git = struct {
        fn call(g: Allocator, i: Io, cwd_dir: []const u8, argv: []const []const u8) !void {
            const res = try std.process.run(g, i, .{
                .argv = argv,
                .cwd = .{ .path = cwd_dir },
            });
            defer g.free(res.stdout);
            defer g.free(res.stderr);
            if (res.term != .exited or res.term.exited != 0) return error.GitFailed;
        }
    }.call;

    try run_git(gpa, io, repo, &.{ "git", "init", "-b", "main" });
    try run_git(gpa, io, repo, &.{ "git", "config", "user.email", "test@example.com" });
    try run_git(gpa, io, repo, &.{ "git", "config", "user.name", "Tester" });

    const md_path = try std.fs.path.join(gpa, &.{ repo, "SKILL.md" });
    defer gpa.free(md_path);
    {
        const f = try std.Io.Dir.cwd().createFile(io, md_path, .{});
        defer f.close(io);
        try f.writeStreamingAll(io, "---\nname: gitdemo\ndescription: Version 1.\n---\n# v1\n");
    }
    try run_git(gpa, io, repo, &.{ "git", "add", "SKILL.md" });
    try run_git(gpa, io, repo, &.{ "git", "commit", "-m", "v1" });

    const file_url = try std.fmt.allocPrint(gpa, "file://{s}", .{repo});
    defer gpa.free(file_url);

    var env_map: std.process.Environ.Map = .init(gpa);
    defer env_map.deinit();
    var app: ymir_app.App = .init(gpa);
    defer app.deinit();
    const ctx = try ymui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var ctrl: Controller = .{};
    defer ctrl.deinit();

    // 1. Git add
    {
        const job = try SkillJob.start(gpa, io, &env_map, .add, file_url, &.{}, home);
        ctrl.job = job;
        app.install_skills.running = true;
        var spins: usize = 0;
        while (ctrl.job != null and spins < 1000) : (spins += 1) {
            _ = try ctrl.tick(&app, ctx, io, &env_map, home);
            if (ctrl.job != null) try io.sleep(.fromMilliseconds(10), .awake);
        }
        try testing.expect(ctrl.job == null);
        try testing.expectEqual(@as(usize, 1), app.install_skills.srcs.items.len);
        try testing.expectEqualStrings("gitdemo", app.install_skills.srcs.items[0].name);
    }
    const commit1 = try gpa.dupe(u8, app.install_skills.srcs.items[0].commit);
    defer gpa.free(commit1);
    try testing.expect(commit1.len >= 7);

    // 2. Check while up to date
    {
        const job = try SkillJob.start(gpa, io, &env_map, .check, "", &.{}, home);
        ctrl.job = job;
        app.install_skills.running = true;
        var spins: usize = 0;
        while (ctrl.job != null and spins < 1000) : (spins += 1) {
            _ = try ctrl.tick(&app, ctx, io, &env_map, home);
            if (ctrl.job != null) try io.sleep(.fromMilliseconds(10), .awake);
        }
        try testing.expect(ctrl.job == null);
        const st = app.install_skills.states.get("gitdemo") orelse return error.MissingState;
        try testing.expectEqual(EvKind.update_no, st.kind);
    }

    // 3. Commit v2 to the origin repo, check again -> update available, then run update.
    {
        const f = try std.Io.Dir.cwd().createFile(io, md_path, .{});
        defer f.close(io);
        try f.writeStreamingAll(io, "---\nname: gitdemo\ndescription: Version 2.\n---\n# v2\n");
    }
    try run_git(gpa, io, repo, &.{ "git", "add", "SKILL.md" });
    try run_git(gpa, io, repo, &.{ "git", "commit", "-m", "v2" });

    {
        const job = try SkillJob.start(gpa, io, &env_map, .check, "", &.{}, home);
        ctrl.job = job;
        app.install_skills.running = true;
        var spins: usize = 0;
        while (ctrl.job != null and spins < 1000) : (spins += 1) {
            _ = try ctrl.tick(&app, ctx, io, &env_map, home);
            if (ctrl.job != null) try io.sleep(.fromMilliseconds(10), .awake);
        }
        try testing.expect(ctrl.job == null);
        const st = app.install_skills.states.get("gitdemo") orelse return error.MissingState;
        try testing.expectEqual(EvKind.update_yes, st.kind);
    }

    {
        const job = try SkillJob.start(gpa, io, &env_map, .update, "", &.{"gitdemo"}, home);
        ctrl.job = job;
        app.install_skills.running = true;
        var spins: usize = 0;
        while (ctrl.job != null and spins < 1000) : (spins += 1) {
            _ = try ctrl.tick(&app, ctx, io, &env_map, home);
            if (ctrl.job != null) try io.sleep(.fromMilliseconds(10), .awake);
        }
        try testing.expect(ctrl.job == null);
        try testing.expectEqual(@as(usize, 1), app.install_skills.srcs.items.len);
        try testing.expect(!std.mem.eql(u8, commit1, app.install_skills.srcs.items[0].commit));
        const installed_md = try std.fs.path.join(
            gpa,
            &.{ home, ".ymir", "skills", "gitdemo", "SKILL.md" },
        );
        defer gpa.free(installed_md);
        const body = try std.Io.Dir.cwd().readFileAlloc(io, installed_md, gpa, .limited(4096));
        defer gpa.free(body);
        try testing.expect(std.mem.find(u8, body, "Version 2.") != null);
    }
}
