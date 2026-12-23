//! The ignore rules of the server's walk (harness/files.zig), so the walk keeps the files that
//! rg keeps. The forms: `#` comments, `!` negation, a trailing `/` for folders only, a `/` at
//! the start or in the middle anchors the pattern at the folder of its file, `*` and `?` inside
//! one path part, `**` across parts, `[...]` classes and `\` escapes. An ignore file applies
//! below its folder; a deeper file wins over a higher one, a later line over an earlier one.
//! `.git/info/exclude` of a repository's folder applies under every `.gitignore`. The kinds of
//! ignore file (`Kind`) are separate chains: the first kind with a rule that matches decides,
//! as in rg. `.rgignore` and `.ignore` apply everywhere; `.gitignore` and the exclude file
//! only inside a git repository, and not above the nearest folder with a `.git` (`Folder`).
//!
//! Bounded: at most IGNORE_FILES_MAX files a walk, FILE_BYTES_MAX bytes and LINES_MAX lines a
//! file, PATTERN_BYTES_MAX bytes a pattern. A longer pattern is left out, the lines and files
//! after their limit are not read, and a larger file is not read.
//!
//! The ignore rules one walk read: every file's rules in one list, a level per file.

const Ignore = @This();

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Stop = @import("stop.zig");

rules: std.ArrayList(Rule) = .empty,
levels: std.ArrayList(LevelData) = .empty,
files_read: u32 = 0,
scope: ?ReadScope = null,

const ReadScope = @import("../scout/tree.zig").ReadScope;

fn admits(ignore: *const Ignore, arena: Allocator, path: []const u8) Allocator.Error!bool {
    const scope = ignore.scope orelse return true;
    return (try scope.check(scope.context, arena, path)).len == 0;
}

/// The ignore files one walk reads at most.
pub const IGNORE_FILES_MAX: u32 = 1_000;
/// The largest ignore file read.
pub const FILE_BYTES_MAX: usize = 1 << 20;
/// The lines of one ignore file read at most.
pub const LINES_MAX: u32 = 10_000;
/// The longest pattern kept.
pub const PATTERN_BYTES_MAX: usize = 1_024;
/// The lines parsed, and the rules matched, between two stop checks.
const STOP_CHECK_ITEMS: u32 = 256;
/// The largest `.git` file and `commondir` file read.
const GIT_LINK_BYTES_MAX: usize = 4_096;
/// The folders `in_repository` looks at, from a folder up to the file system root.
const ANCESTORS_MAX: u32 = Io.Dir.max_path_bytes / 2;

pub const FILE_NAME = ".gitignore";

/// The kinds of ignore file, in rg's order of precedence: `.rgignore`, then `.ignore`, then
/// `.gitignore` with `.git/info/exclude` under it. The first kind with a matching rule decides.
pub const Kind = enum { rg, dot, git };

pub const FILE_NAMES: std.EnumArray(Kind, []const u8) = .init(.{
    .rg = ".rgignore",
    .dot = ".ignore",
    .git = FILE_NAME,
});

const KIND_OF_NAME: std.StaticStringMap(Kind) = .initComptime(.{
    .{ ".rgignore", .rg },
    .{ ".ignore", .dot },
    .{ FILE_NAME, .git },
});

/// The kind of the ignore file named `name`; null: not an ignore file.
pub fn kind_of_name(name: []const u8) ?Kind {
    return KIND_OF_NAME.get(name);
}

/// The level of each kind for one folder.
pub const Levels = std.EnumArray(Kind, Level);

pub const LEVELS_NONE: Levels = .initFill(.none);

/// The rules for the entries of one folder. `git`: the folder is inside a git repository, so
/// its `.gitignore` files apply (rg's rule, which the reference walk keeps:
/// search_walk.odin:18-22 and `scope_decide`).
pub const Folder = struct { levels: Levels = LEVELS_NONE, git: bool = false };

pub const Rule = struct {
    /// The pattern without its `!`, its leading `/` and its trailing `/`.
    glob: []const u8,
    negate: bool,
    folder_only: bool,
    /// Matched against the path from the rule's folder; else against the path's last part.
    anchored: bool,
};

/// One line of an ignore file as a rule; null: a blank line, a comment, or a pattern past
/// PATTERN_BYTES_MAX.
pub fn parse_line(raw: []const u8) ?Rule {
    var line = raw;
    if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
    // Trailing spaces go, unless a `\` escapes the last one.
    while (line.len > 0 and line[line.len - 1] == ' ') {
        if (line.len >= 2 and line[line.len - 2] == '\\') break;
        line = line[0 .. line.len - 1];
    }
    if (line.len == 0 or line[0] == '#') return null;
    var negate = false;
    if (line[0] == '!') {
        negate = true;
        line = line[1..];
    } else if (line.len >= 2 and line[0] == '\\' and (line[1] == '!' or line[1] == '#')) {
        line = line[1..];
    }
    var folder_only = false;
    if (line.len > 0 and line[line.len - 1] == '/') {
        folder_only = true;
        line = line[0 .. line.len - 1];
    }
    const anchored = std.mem.findScalar(u8, line, '/') != null;
    if (anchored and line[0] == '/') line = line[1..];
    if (line.len == 0 or line.len > PATTERN_BYTES_MAX) return null;
    return .{ .glob = line, .negate = negate, .folder_only = folder_only, .anchored = anchored };
}

/// `rule` decides `path` (from the rule's folder, `/` separators; `folder`: a folder).
pub fn rule_matches(rule: Rule, path: []const u8, folder: bool) bool {
    assert(path.len > 0);
    if (rule.folder_only and !folder) return false;
    if (rule.anchored) return path_match(rule.glob, path);
    const name = if (std.mem.findScalarLast(u8, path, '/')) |at| path[at + 1 ..] else path;
    return part_match(rule.glob, name);
}

/// The end of the part of `text` that starts at `start`: the next `/` or the text's end.
fn part_end(text: []const u8, start: usize) usize {
    return if (std.mem.findScalarPos(u8, text, start, '/')) |at| at else text.len;
}

/// `glob` against `path`, part by part: a `**` part is any count of parts (also none); a final
/// `**` needs one part at least. One backtrack point: the last `**`.
fn path_match(glob: []const u8, path: []const u8) bool {
    // A position at `len + 1` is past the last part.
    var g: usize = 0;
    var p: usize = 0;
    var star_g: ?usize = null;
    var star_p: usize = 0;
    const steps_max = (glob.len + 2) * (path.len + 2);
    var steps: usize = 0;
    while (steps < steps_max) : (steps += 1) {
        if (g <= glob.len) {
            const g_end = part_end(glob, g);
            const part = glob[g..g_end];
            if (std.mem.eql(u8, part, "**")) {
                if (g_end == glob.len) return p <= path.len;
                g = g_end + 1;
                star_g = g;
                star_p = p;
                continue;
            }
            if (p <= path.len) {
                const p_end = part_end(path, p);
                if (part_match(part, path[p..p_end])) {
                    g = g_end + 1;
                    p = p_end + 1;
                    continue;
                }
            }
        } else if (p > path.len) return true;
        const at = star_g orelse return false;
        if (star_p > path.len) return false;
        star_p = part_end(path, star_p) + 1;
        p = star_p;
        g = at;
    }
    return false;
}

/// `glob` against one path part: `*` any text, `?` one byte, `[...]` a class, `\` escapes.
fn part_match(glob: []const u8, name: []const u8) bool {
    var g: usize = 0;
    var n: usize = 0;
    var star_g: ?usize = null;
    var star_n: usize = 0;
    const steps_max = (glob.len + 2) * (name.len + 2);
    var steps: usize = 0;
    while (steps < steps_max) : (steps += 1) {
        if (g < glob.len) {
            switch (glob[g]) {
                '*' => {
                    while (g < glob.len and glob[g] == '*') g += 1;
                    star_g = g;
                    star_n = n;
                    continue;
                },
                '?' => if (n < name.len) {
                    g += 1;
                    n += 1;
                    continue;
                },
                '[' => if (class_match(glob, g, if (n < name.len) name[n] else null)) |class| {
                    if (class.hit) {
                        g = class.end;
                        n += 1;
                        continue;
                    }
                } else if (n < name.len and name[n] == '[') {
                    // No closing `]`: a plain byte.
                    g += 1;
                    n += 1;
                    continue;
                },
                '\\' => if (g + 1 < glob.len and n < name.len and glob[g + 1] == name[n]) {
                    g += 2;
                    n += 1;
                    continue;
                },
                else => |byte| if (n < name.len and byte == name[n]) {
                    g += 1;
                    n += 1;
                    continue;
                },
            }
        } else if (n == name.len) return true;
        const at = star_g orelse return false;
        if (star_n >= name.len) return false;
        star_n += 1;
        n = star_n;
        g = at;
    }
    return false;
}

const Class = struct { end: usize, hit: bool };

/// The class that starts at `glob[start]` (a `[`): its end and whether `byte` is in it (no
/// byte: never); null: no closing `]`.
fn class_match(glob: []const u8, start: usize, byte: ?u8) ?Class {
    assert(glob[start] == '[');
    var i = start + 1;
    var negate = false;
    if (i < glob.len and (glob[i] == '!' or glob[i] == '^')) {
        negate = true;
        i += 1;
    }
    var hit = false;
    var first = true;
    while (i < glob.len) : (first = false) {
        if (glob[i] == ']' and !first) {
            const inside = hit != negate;
            return .{ .end = i + 1, .hit = byte != null and inside };
        }
        var low = glob[i];
        if (low == '\\' and i + 1 < glob.len) {
            i += 1;
            low = glob[i];
        }
        if (i + 2 < glob.len and glob[i + 1] == '-' and glob[i + 2] != ']') {
            const high = glob[i + 2];
            if (byte) |value| {
                if (value >= low and value <= high) hit = true;
            }
            i += 3;
        } else {
            if (byte == low) hit = true;
            i += 1;
        }
    }
    return null;
}

/// The rules of one folder's ignore file, chained to the folder above.
pub const Level = enum(u32) { none = std.math.maxInt(u32), _ };

const LevelData = struct {
    parent: Level,
    /// The folder of the file, from the walk's top; "": the top.
    base: []const u8,
    first: u32,
    count: u32,
};

/// The level of `.git/info/exclude` of the repository folder `folder` (`base` from the top; a
/// worktree's `.git` file leads to its common folder): the level under the folder's
/// `.gitignore`. `.none`: no such file or no rule.
pub fn exclude(
    ignore: *Ignore,
    arena: Allocator,
    io: Io,
    folder: []const u8,
    base: []const u8,
) Allocator.Error!Level {
    const path = try ignore.locate_exclude(arena, io, folder) orelse return .none;
    return ignore.enter(arena, io, path, base, .none);
}

/// Folders that hold copies of other projects. A walk enters one only when it starts there.
const DependencyFolder = enum {
    vendor,
    vendored,
    node_modules,
    third_party,
    @"third-party",
    __pycache__,
};

pub const LeftOut = enum { hidden, ignored, dependency };

/// Why a walk leaves out the entry at `path`; null: the walk keeps it. The one rule of files{},
/// grep{}, symbols{}, edit{} and read{}: the ignore files decide first, and a `!` rule shows a
/// hidden name. `folder`: the entry is a folder.
pub fn leaves_out(ignore: *const Ignore, levels: Levels, path: []const u8, folder: bool) ?LeftOut {
    const name = std.fs.path.basenamePosix(path);
    if (std.mem.eql(u8, name, ".git")) return .hidden;
    const decided = ignore.decision(levels, path, folder);
    if (decided == true) return .ignored;
    if (folder and is_dependency(name)) return .dependency;
    if (decided == null and std.mem.startsWith(u8, name, ".")) return .hidden;
    return null;
}

pub fn is_dependency(name: []const u8) bool {
    return std.meta.stringToEnum(DependencyFolder, name) != null;
}

/// `folder` holds a `.git` of any kind: a folder, or the file of a worktree or a submodule.
pub fn has_git(arena: Allocator, io: Io, folder: []const u8) Allocator.Error!bool {
    const path = try std.fs.path.join(arena, &.{ folder, ".git" });
    _ = Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return true;
}

/// `folder` (absolute) or a folder above it, up to the file system root, holds a `.git`: the
/// folder is inside a git repository (search_walk.odin `scope_dir`, `any_git`).
pub fn in_repository(arena: Allocator, io: Io, folder: []const u8) Allocator.Error!bool {
    var current: ?[]const u8 = folder;
    var looked: u32 = 0;
    while (current) |dir| : (looked += 1) {
        if (looked == ANCESTORS_MAX) return false;
        if (try has_git(arena, io, dir)) return true;
        current = std.fs.path.dirname(dir);
    }
    return false;
}

/// The rules inside the folder `full` (`base` from the top; "": the top) over `outer`: its
/// ignore files of `kinds`. A `.git` in it (`git_here`) starts a repository: the `.gitignore`
/// chain starts again at its exclude file, so a nested repository does not take its parent's
/// rules. A `.gitignore` applies only inside a repository.
pub fn enter_folder(
    ignore: *Ignore,
    arena: Allocator,
    io: Io,
    full: []const u8,
    base: []const u8,
    outer: Folder,
    kinds: std.EnumSet(Kind),
    git_here: bool,
) Allocator.Error!Folder {
    var here = outer;
    if (git_here) {
        here.git = true;
        here.levels.set(.git, try ignore.exclude(arena, io, full, base));
    }
    var names = kinds.iterator();
    while (names.next()) |kind| {
        if (kind == .git and !here.git) continue;
        here.levels.set(kind, try ignore.enter(
            arena,
            io,
            try std.fs.path.join(arena, &.{ full, FILE_NAMES.get(kind) }),
            base,
            here.levels.get(kind),
        ));
    }
    return here;
}

/// What a search names. The rules of the parents do not apply inside a folder that they ignore
/// when the request names that folder or one below it; a file keeps its rules.
pub const Named = enum { folder, file };

/// The rules of the parents of the named folder `folder`, or none when they ignore it.
pub fn levels_for(ignore: *const Ignore, levels: Levels, folder: []const u8, named: Named) Levels {
    // The empty part of `a//b` names no folder: the rules have no path to match.
    if (folder.len == 0 or folder[folder.len - 1] == '/') return levels;
    if (named == .folder and ignore.decision(levels, folder, true) == true) return LEVELS_NONE;
    return levels;
}
/// The rules of the folder `scope` (from `top`, `/` separators; "": the top itself) before
/// its own files: the files of the folders from the top down to the one above `scope`, and
/// whether a `.git` above `scope` makes it a repository.
pub fn above_levels(
    ignore: *Ignore,
    arena: Allocator,
    io: Io,
    top: []const u8,
    scope: []const u8,
    named: Named,
) Allocator.Error!Folder {
    var rules: Folder = .{};
    if (std.fs.path.dirname(top)) |parent| rules.git = try in_repository(arena, io, parent);
    if (scope.len == 0) return rules;
    const all: std.EnumSet(Kind) = .full;
    rules = try ignore.enter_folder(arena, io, top, "", rules, all, try has_git(arena, io, top));
    var from: usize = 0;
    while (std.mem.findScalarPos(u8, scope, from, '/')) |slash| {
        const base = scope[0..slash];
        rules.levels = ignore.levels_for(rules.levels, base, named);
        const full = try std.fs.path.join(arena, &.{ top, base });
        rules = try ignore.enter_folder(arena, io, full, base, rules, all, try has_git(
            arena,
            io,
            full,
        ));
        from = slash + 1;
    }
    rules.levels = ignore.levels_for(rules.levels, scope, named);
    return rules;
}

/// The level of the folder `base` (from the top) whose ignore file is `file`, under
/// `parent`; `parent` when the file is missing, has no rule or is past a limit.
pub fn enter(
    ignore: *Ignore,
    arena: Allocator,
    io: Io,
    file: []const u8,
    base: []const u8,
    parent: Level,
) Allocator.Error!Level {
    if (ignore.files_read >= IGNORE_FILES_MAX) return parent;
    if (!try ignore.admits(arena, file)) return parent;
    ignore.files_read += 1;
    const text = Io.Dir.cwd().readFileAlloc(
        io,
        file,
        arena,
        .limited(FILE_BYTES_MAX),
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return parent,
    };
    return ignore.add_rules(arena, text, base, parent, null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // No stop is given: the parse never ends early.
        error.Canceled, error.Timeout => unreachable,
    };
}

/// Takes one of the IGNORE_FILES_MAX slots before an ignore file opens, so the limit bounds
/// the opens and the reads; false: no slot is left.
pub fn reserve(ignore: *Ignore) bool {
    if (ignore.files_read >= IGNORE_FILES_MAX) return false;
    ignore.files_read += 1;
    return true;
}

/// Gives back the slot of an ignore file that is missing.
pub fn release(ignore: *Ignore) void {
    assert(ignore.files_read > 0);
    ignore.files_read -= 1;
}

/// The level of the folder `base` from the whole `text` of its ignore file, which the caller
/// read from a folder handle in a slot from `reserve`. null: the text has more than
/// LINES_MAX lines, so its rules are not used (a part of them would keep a path that a
/// later line hides). `stop` is checked every STOP_CHECK_ITEMS lines; null: no stop.
pub fn enter_text(
    ignore: *Ignore,
    arena: Allocator,
    text: []const u8,
    base: []const u8,
    parent: Level,
    stop: ?Stop,
) (Allocator.Error || Stop.Error)!?Level {
    assert(ignore.files_read > 0);
    // n lines hold n - 1 separators past a last newline.
    const body = if (std.mem.endsWith(u8, text, "\n")) text[0 .. text.len - 1] else text;
    if (std.mem.countScalar(u8, body, '\n') >= LINES_MAX) return null;
    return try ignore.add_rules(arena, text, base, parent, stop);
}

fn add_rules(
    ignore: *Ignore,
    arena: Allocator,
    text: []const u8,
    base: []const u8,
    parent: Level,
    stop: ?Stop,
) (Allocator.Error || Stop.Error)!Level {
    const first: u32 = @intCast(ignore.rules.items.len);
    var lines = std.mem.splitScalar(u8, text, '\n');
    var count: u32 = 0;
    while (lines.next()) |line| : (count += 1) {
        if (count >= LINES_MAX) break;
        if (stop) |held| {
            if (count % STOP_CHECK_ITEMS == 0) try held.check();
        }
        if (parse_line(line)) |rule| try ignore.rules.append(arena, rule);
    }
    const added: u32 = @as(u32, @intCast(ignore.rules.items.len)) - first;
    if (added == 0) return parent;
    try ignore.levels.append(arena, .{
        .parent = parent,
        .base = base,
        .first = first,
        .count = added,
    });
    return @fromBackingInt(@as(u32, @intCast(ignore.levels.items.len - 1)));
}

/// `path` (from the top) is ignored at `level`: the deepest file's last matching rule
/// decides; a `!` rule keeps the path.
pub fn ignored(ignore: *const Ignore, level: Level, path: []const u8, folder: bool) bool {
    const found = ignore.matched(level, path, folder, null) catch |err| switch (err) {
        // No stop is given: the match never ends early.
        error.Canceled, error.Timeout => unreachable,
    };
    return found orelse false;
}

/// `path` is ignored at `levels`: the first kind with a matching rule decides.
pub fn ignored_by(ignore: *const Ignore, levels: Levels, path: []const u8, folder: bool) bool {
    return ignore.decision(levels, path, folder) orelse false;
}

/// The first matching rule decides. Null leaves the default to the caller.
pub fn decision(ignore: *const Ignore, levels: Levels, path: []const u8, folder: bool) ?bool {
    for (std.enums.values(Kind)) |kind| {
        const found = ignore.matched(levels.get(kind), path, folder, null) catch |err|
            switch (err) {
                // No stop is given: the match never ends early.
                error.Canceled, error.Timeout => unreachable,
            };
        if (found) |hidden| return hidden;
    }
    return null;
}

/// No kind has a rule at `levels`.
pub fn levels_empty(levels: Levels) bool {
    for (levels.values) |level| {
        if (level != .none) return false;
    }
    return true;
}

/// `ignored` with `stop` checked every STOP_CHECK_ITEMS rules.
pub fn ignored_until(
    ignore: *const Ignore,
    level: Level,
    path: []const u8,
    folder: bool,
    stop: Stop,
) Stop.Error!bool {
    return (try ignore.matched(level, path, folder, stop)) orelse false;
}

fn matched(
    ignore: *const Ignore,
    level: Level,
    path: []const u8,
    folder: bool,
    stop: ?Stop,
) Stop.Error!?bool {
    var current = level;
    var hops: usize = 0;
    var checked: u32 = 0;
    while (current != .none) : (hops += 1) {
        assert(hops < ignore.levels.items.len);
        const data = ignore.levels.items[@backingInt(current)];
        const relative = if (data.base.len == 0) path else path[data.base.len + 1 ..];
        assert(data.base.len == 0 or (std.mem.startsWith(
            u8,
            path,
            data.base,
        ) and path[data.base.len] == '/'));
        var index = data.count;
        while (index > 0) : (checked += 1) {
            if (stop) |held| {
                if (checked % STOP_CHECK_ITEMS == 0) try held.check();
            }
            index -= 1;
            const rule = ignore.rules.items[data.first + index];
            if (rule_matches(rule, relative, folder)) return !rule.negate;
        }
        current = data.parent;
    }
    return null;
}

/// `<top>/.git/info/exclude`, or for a `.git` file (a worktree, a submodule) the `info/exclude`
/// of the folder it names, or of that folder's `commondir`; null: no git folder.
pub fn exclude_path(arena: Allocator, io: Io, top: []const u8) Allocator.Error!?[]const u8 {
    const ignore: Ignore = .{};
    return ignore.locate_exclude(arena, io, top);
}

fn locate_exclude(
    ignore: *const Ignore,
    arena: Allocator,
    io: Io,
    top: []const u8,
) Allocator.Error!?[]const u8 {
    const dot_git = try std.fs.path.join(arena, &.{ top, ".git" });
    const stat = Io.Dir.cwd().statFile(io, dot_git, .{}) catch return null;
    switch (stat.kind) {
        .directory => return try std.fs.path.join(arena, &.{ dot_git, "info", "exclude" }),
        .file => {},
        else => return null,
    }
    if (!try ignore.admits(arena, dot_git)) return null;
    const link = try read_small(arena, io, dot_git) orelse return null;
    const named = std.mem.trim(u8, link, " \t\r\n");
    if (!std.mem.startsWith(u8, named, "gitdir:")) return null;
    const folder_text = std.mem.trim(u8, named["gitdir:".len..], " \t");
    if (folder_text.len == 0) return null;
    const folder = if (std.fs.path.isAbsolute(folder_text)) folder_text else try std.fs.path.join(
        arena,
        &.{ top, folder_text },
    );
    const common_file = try std.fs.path.join(arena, &.{ folder, "commondir" });
    if (!try ignore.admits(arena, common_file)) return null;
    const common_text = try read_small(arena, io, common_file) orelse return try std.fs.path.join(
        arena,
        &.{ folder, "info", "exclude" },
    );
    const common = std.mem.trim(u8, common_text, " \t\r\n");
    if (common.len == 0) return null;
    const common_folder = if (std.fs.path.isAbsolute(common)) common else try std.fs.path.join(
        arena,
        &.{ folder, common },
    );
    return try std.fs.path.join(arena, &.{ common_folder, "info", "exclude" });
}

fn read_small(arena: Allocator, io: Io, path: []const u8) Allocator.Error!?[]const u8 {
    return Io.Dir.cwd().readFileAlloc(
        io,
        path,
        arena,
        .limited(GIT_LINK_BYTES_MAX),
    ) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

// Tests ----------------------------------------------------------------------------------------

const testing = std.testing;

fn matches(line: []const u8, path: []const u8, folder: bool) bool {
    return rule_matches(parse_line(line).?, path, folder);
}

test "ignore: a line parses to its rule; blanks, comments and long patterns give none" {
    try testing.expectEqual(null, parse_line(""));
    try testing.expectEqual(null, parse_line("   "));
    try testing.expectEqual(null, parse_line("# note"));
    try testing.expectEqual(null, parse_line("/"));
    try testing.expectEqual(null, parse_line("!"));
    const long: [PATTERN_BYTES_MAX + 1]u8 = @splat('a');
    try testing.expectEqual(null, parse_line(&long));
    const kept: [PATTERN_BYTES_MAX]u8 = @splat('a');
    try testing.expect(parse_line(&kept) != null);
    const negated = parse_line("!keep.log\r").?;
    try testing.expect(negated.negate);
    try testing.expectEqualStrings("keep.log", negated.glob);
    const folder = parse_line("build/  ").?;
    try testing.expect(folder.folder_only);
    try testing.expect(!folder.anchored);
    try testing.expectEqualStrings("build", folder.glob);
    const anchored = parse_line("/out").?;
    try testing.expect(anchored.anchored);
    try testing.expectEqualStrings("out", anchored.glob);
    try testing.expect(parse_line("doc/a.txt").?.anchored);
    try testing.expectEqualStrings("#hash", parse_line("\\#hash").?.glob);
    try testing.expectEqualStrings("!bang", parse_line("\\!bang").?.glob);
    try testing.expect(!parse_line("\\!bang").?.negate);
    try testing.expectEqualStrings("a\\ ", parse_line("a\\ ").?.glob);
}

test "ignore: each pattern form matches its paths and no other" {
    // A name with no slash: the last part at any depth.
    try testing.expect(matches("*.log", "a.log", false));
    try testing.expect(matches("*.log", "deep/x/a.log", false));
    try testing.expect(!matches("*.log", "a.log.txt", false));
    // `*` stays inside one part.
    try testing.expect(!matches("src/*.zig", "src/deep/a.zig", false));
    try testing.expect(matches("src/*.zig", "src/a.zig", false));
    // `?`: one byte.
    try testing.expect(matches("a?c", "abc", false));
    try testing.expect(!matches("a?c", "ac", false));
    // A trailing `/`: folders only.
    try testing.expect(matches("build/", "x/build", true));
    try testing.expect(!matches("build/", "x/build", false));
    // A leading `/`: from the file's folder only.
    try testing.expect(matches("/out", "out", true));
    try testing.expect(!matches("/out", "x/out", true));
    // A middle `/` anchors too.
    try testing.expect(matches("doc/a.txt", "doc/a.txt", false));
    try testing.expect(!matches("doc/a.txt", "x/doc/a.txt", false));
    // `**`: any count of parts.
    try testing.expect(matches("**/gen", "gen", true));
    try testing.expect(matches("**/gen", "a/b/gen", true));
    try testing.expect(matches("a/**/z", "a/z", false));
    try testing.expect(matches("a/**/z", "a/b/c/z", false));
    try testing.expect(!matches("a/**/z", "b/z", false));
    try testing.expect(matches("logs/**", "logs/a/b.txt", false));
    try testing.expect(!matches("logs/**", "logs", true));
    // Classes and escapes.
    try testing.expect(matches("file[0-9].txt", "file7.txt", false));
    try testing.expect(!matches("file[0-9].txt", "filex.txt", false));
    try testing.expect(matches("file[!0-9].txt", "filex.txt", false));
    try testing.expect(matches("\\*star", "*star", false));
    try testing.expect(!matches("\\*star", "xstar", false));
    try testing.expect(matches("odd[", "odd[", false));
}

test "ignore: a deeper file and a later line win; a negation keeps the path" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const top = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    try tmp.dir.createDirPath(testing.io, "sub");
    try tmp.dir.createDirPath(testing.io, ".git/info");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".git/info/exclude", .data = "*.tmp\n" });
    try tmp.dir.writeFile(
        testing.io,
        .{ .sub_path = ".gitignore", .data = "*.log\n!keep.log\n*.tmp\n!top.tmp\n" },
    );
    try tmp.dir.writeFile(
        testing.io,
        .{ .sub_path = "sub/.gitignore", .data = "!sub.log\nkeep.log\n" },
    );
    var ignore: Ignore = .{};
    const excluded = try ignore.exclude(arena, testing.io, top, "");
    try testing.expect(excluded != .none);
    const root = try ignore.enter(
        arena,
        testing.io,
        try std.fs.path.join(arena, &.{ top, FILE_NAME }),
        "",
        excluded,
    );
    const sub = try ignore.enter(
        arena,
        testing.io,
        try std.fs.path.join(arena, &.{ top, "sub", FILE_NAME }),
        "sub",
        root,
    );
    try testing.expect(ignore.ignored(root, "a.log", false));
    try testing.expect(!ignore.ignored(root, "keep.log", false));
    try testing.expect(!ignore.ignored(root, "top.tmp", false));
    try testing.expect(ignore.ignored(excluded, "x.tmp", false));
    try testing.expect(!ignore.ignored(sub, "sub/sub.log", false));
    try testing.expect(ignore.ignored(sub, "sub/keep.log", false));
    try testing.expect(ignore.ignored(sub, "sub/other.log", false));
    // Negative: a path no rule names stays.
    try testing.expect(!ignore.ignored(sub, "sub/a.zig", false));
    // A missing file adds no level.
    const missing = try ignore.enter(
        arena,
        testing.io,
        try std.fs.path.join(arena, &.{ top, "none", FILE_NAME }),
        "none",
        root,
    );
    try testing.expectEqual(root, missing);
}

test "ignore: the kinds decide in rg's order; in one kind the deeper file wins" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const top = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    try tmp.dir.createDirPath(testing.io, "sub/deep");
    // A repository: the .gitignore applies only inside one.
    try tmp.dir.createDirPath(testing.io, ".git");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".gitignore", .data = "*.log\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".ignore", .data = "!keep.log\ndrop.txt\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "sub/.ignore", .data = "keep.log\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "sub/.rgignore", .data = "!drop.txt\n" });
    var ignore: Ignore = .{};
    try testing.expect(levels_empty(LEVELS_NONE));
    try testing.expectEqual(Kind.dot, kind_of_name(".ignore").?);
    try testing.expectEqual(null, kind_of_name(".gitattributes"));
    const root = (try ignore.above_levels(arena, testing.io, top, "", .folder)).levels;
    try testing.expect(levels_empty(root));
    // A folder below the top gets every kind's file of the top.
    const sub = (try ignore.above_levels(arena, testing.io, top, "sub", .folder)).levels;
    try testing.expect(!levels_empty(sub));
    // .ignore's negation decides before .gitignore's rule.
    try testing.expect(!ignore.ignored_by(sub, "sub/keep.log", false));
    try testing.expect(ignore.ignored_by(sub, "sub/a.log", false));
    try testing.expect(ignore.ignored_by(sub, "sub/drop.txt", false));
    // Negative: a path no rule names stays.
    try testing.expect(!ignore.ignored_by(sub, "sub/main.zig", false));
    // In one kind the deeper file wins: sub/.ignore hides what the top .ignore keeps.
    const deep = (try ignore.above_levels(arena, testing.io, top, "sub/deep", .folder)).levels;
    try testing.expect(ignore.ignored_by(deep, "sub/deep/keep.log", false));
    // .rgignore decides before .ignore.
    try testing.expect(!ignore.ignored_by(deep, "sub/deep/drop.txt", false));
}

test "ignore: a worktree's .git file leads to the common folder's exclude" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const top = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    try tmp.dir.createDirPath(testing.io, "main/.git/info");
    try tmp.dir.createDirPath(testing.io, "main/.git/worktrees/w");
    try tmp.dir.createDirPath(testing.io, "w");
    try tmp.dir.writeFile(
        testing.io,
        .{ .sub_path = "main/.git/info/exclude", .data = "secret.txt\n" },
    );
    try tmp.dir.writeFile(
        testing.io,
        .{ .sub_path = "main/.git/worktrees/w/commondir", .data = "../..\n" },
    );
    const gitdir = try std.mem.concat(arena, u8, &.{ "gitdir: ", top, "/main/.git/worktrees/w\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "w/.git", .data = gitdir });
    var ignore: Ignore = .{};
    const level = try ignore.exclude(
        arena,
        testing.io,
        try std.fs.path.join(arena, &.{ top, "w" }),
        "",
    );
    try testing.expect(level != .none);
    try testing.expect(ignore.ignored(level, "secret.txt", false));
    try testing.expect(!ignore.ignored(level, "open.txt", false));
}

test "ignore: the files past IGNORE_FILES_MAX are not read" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const top = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = FILE_NAME, .data = "*.log\n" });
    var ignore: Ignore = .{ .files_read = IGNORE_FILES_MAX };
    const level = try ignore.enter(
        arena,
        testing.io,
        try std.fs.path.join(arena, &.{ top, FILE_NAME }),
        "",
        .none,
    );
    try testing.expectEqual(Level.none, level);
    try testing.expect(!ignore.ignored(level, "a.log", false));
    // A slot is taken before an open: at the limit there is none, and a missing file gives one
    // back.
    try testing.expect(!ignore.reserve());
    ignore.files_read = IGNORE_FILES_MAX - 1;
    try testing.expect(ignore.reserve());
    ignore.release();
    try testing.expectEqual(IGNORE_FILES_MAX - 1, ignore.files_read);
}

test "ignore: a text over LINES_MAX lines adds no rule; a passed stop ends parse and match" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const open: Stop = .{ .io = testing.io };
    const passed: Stop = .{
        .io = testing.io,
        .deadline = .fromNow(testing.io, .{ .raw = .fromMilliseconds(-1), .clock = .awake }),
    };
    var ignore: Ignore = .{};
    try testing.expect(ignore.reserve());
    // The lines past the limit would hold the rule: a cut text must not be read as a whole one.
    const long = try arena.alloc(u8, 2 * LINES_MAX + 6);
    @memset(long, '\n');
    @memcpy(long[2 * LINES_MAX ..], "*.log\n");
    try testing.expectEqual(null, try ignore.enter_text(arena, long, "", .none, open));
    try testing.expectEqual(0, ignore.rules.items.len);
    const level = (try ignore.enter_text(arena, "*.log\n", "", .none, open)) orelse
        return error.TestUnexpectedResult;
    try testing.expect(try ignore.ignored_until(level, "a.log", false, open));
    try testing.expectError(error.Timeout, ignore.ignored_until(level, "a.log", false, passed));
    try testing.expectError(error.Timeout, ignore.enter_text(arena, "*.tmp\n", "", .none, passed));
}
