//! The project file that a missing tool path most likely names, so a moved or misspelled path
//! is fixed in one call. A read-only tool takes the one match and says so; edit never moves to
//! another file: it fails with the corrected path. Several matches are listed.

const std = @import("std");
const Io = std.Io;
const files = @import("files.zig");

/// Candidates listed when a missing path matches several files.
const LISTED_MAX: usize = 5;
/// Folder entries the walk outside git reads at most.
const VISIT_MAX: u32 = 40_000;
/// Folder depth the walk outside git enters at most.
const DEPTH_MAX: u32 = 24;
/// Folders the walk up to the git root climbs at most.
const CLIMB_MAX: u32 = 64;
/// The bytes of `git ls-files` output read at most.
const GIT_OUTPUT_MAX: usize = 64 << 20;
const GIT_TIMEOUT_MS: i64 = 10_000;
/// Folders the walk outside git never enters, beside hidden ones.
const SKIPPED = [_][]const u8{ "node_modules", "build", "target", "zig-out" };

pub const Guess = union(enum) {
    none,
    /// The one answer, absolute.
    found: []const u8,
    /// Up to LISTED_MAX candidates, relative to the project root, in order.
    several: []const []const u8,
};

/// For `path` that is not there (relative to `cwd`, or absolute inside the project): the file or
/// folder it most likely names. Tried in order: the project root (the git root above `cwd`) +
/// path, `cwd`/src + path, root/src + path, then the project's entries whose path ends with
/// path, else (for a bare name, or with several hits) whose name is its name. A path that leaves
/// the project gets no guess.
pub fn guess(
    arena: std.mem.Allocator,
    context: *const files.Context,
    path: []const u8,
) error{OutOfMemory}!Guess {
    const cwd = context.root;
    const io = context.io;
    const trimmed = std.mem.trim(u8, path, " \t\r\n\x0b\x0c");
    if (trimmed.len == 0 or std.mem.eql(u8, trimmed, ".")) return .none;
    if (std.mem.startsWith(u8, trimmed, "~") or std.mem.startsWith(u8, trimmed, ".."))
        return .none;
    if (std.mem.findAny(u8, trimmed, "*?[{") != null) return .none;
    const root = try project_root(arena, io, cwd);
    var relative = trimmed;
    if (std.fs.path.isAbsolute(trimmed)) {
        const clean = try std.fs.path.resolveAlloc(arena, &.{trimmed});
        if (!under(root, clean)) return .none;
        relative = clean[root.len + 1 ..];
    }
    relative = try clean_relative(arena, relative);
    if (std.mem.eql(u8, relative, ".") or std.mem.startsWith(u8, relative, "..") or
        std.fs.path.isAbsolute(relative)) return .none;
    const bases = [_][]const u8{
        root,
        try std.fs.path.join(arena, &.{ cwd, "src" }),
        try std.fs.path.join(arena, &.{ root, "src" }),
    };
    for (bases) |base| {
        const candidate = try std.fs.path.resolveAlloc(arena, &.{ base, relative });
        if (exists(io, candidate) and try in_project(arena, io, root, candidate)) {
            if (try files.guess_admits(arena, context, candidate)) return .{ .found = candidate };
        }
    }
    // Suffix matches first ("x/y.zig" ends a path), else the bare name's matches.
    var matches: Matches = .{
        .tail = try std.mem.concat(arena, u8, &.{ "/", relative }),
        .name = std.fs.path.basename(relative),
    };
    if (!try matches.from_git(arena, io, root)) try matches.from_walk(arena, io, root);
    const pool = if (matches.by_tail.items.len > 0)
        matches.by_tail.items
    else
        matches.by_name.items;
    var hits: std.ArrayList([]const u8) = .empty;
    for (pool) |hit| {
        if (!try in_project(arena, io, root, hit)) continue;
        if (try files.guess_admits(arena, context, hit)) try hits.append(arena, hit);
    }
    if (hits.items.len == 1 and
        (matches.by_tail.items.len > 0 or std.mem.findScalar(u8, relative, '/') == null))
        return .{ .found = hits.items[0] };
    if (hits.items.len == 0) return .none;
    std.mem.sort([]const u8, hits.items, {}, less_than);
    const listed = try arena.alloc([]const u8, @min(hits.items.len, LISTED_MAX));
    for (listed, hits.items[0..listed.len]) |*item, hit| item.* = hit[root.len + 1 ..];
    return .{ .several = listed };
}

/// The note that heads the result of a call whose path was replaced by its guess.
pub fn note(
    arena: std.mem.Allocator,
    cwd: []const u8,
    path: []const u8,
    found: []const u8,
) error{OutOfMemory}![]const u8 {
    const prefix = try std.mem.concat(arena, u8, &.{ cwd, "/" });
    const shown = if (std.mem.startsWith(u8, found, prefix)) found[prefix.len..] else found;
    return arena.print("[{s} resolved from {s}]\n", .{ shown, path });
}

/// The candidates of a missing path that matches several files.
pub fn list(
    arena: std.mem.Allocator,
    path: []const u8,
    several: []const []const u8,
) error{OutOfMemory}![]const u8 {
    return arena.print("\nno file {s}; it may be one of: {s} (give the full path)", .{
        path,
        try std.mem.join(arena, ", ", several),
    });
}

const Matches = struct {
    tail: []const u8,
    name: []const u8,
    by_tail: std.ArrayList([]const u8) = .empty,
    by_name: std.ArrayList([]const u8) = .empty,

    fn add(
        matches: *Matches,
        arena: std.mem.Allocator,
        full: []const u8,
        name: []const u8,
    ) error{OutOfMemory}!void {
        if (std.mem.endsWith(u8, full, matches.tail)) {
            try matches.by_tail.append(arena, full);
        } else if (std.mem.eql(u8, name, matches.name)) {
            try matches.by_name.append(arena, full);
        }
    }

    /// The candidates from `git ls-files` (tracked and untracked, ignored ones left out): each
    /// file and each of its folders. False: no git repository at `root`, or git failed.
    fn from_git(
        matches: *Matches,
        arena: std.mem.Allocator,
        io: Io,
        root: []const u8,
    ) error{OutOfMemory}!bool {
        if (!exists(io, try std.fs.path.join(arena, &.{ root, ".git" }))) return false;
        const timeout: Io.Timeout = .{ .duration = .{
            .raw = .fromMilliseconds(GIT_TIMEOUT_MS),
            .clock = .awake,
        } };
        const result = std.process.run(arena, io, .{
            // A broken .git must not pick up an enclosing repository's ignore rules.
            .argv = &.{
                "git",                "--git-dir=.git", "--work-tree=.", "ls-files", "-z", "-co",
                "--exclude-standard",
            },
            .cwd = .{ .path = root },
            .stdout_limit = .limited(GIT_OUTPUT_MAX),
            .stderr_limit = .limited(GIT_OUTPUT_MAX),
            .timeout = timeout.toDeadline(io),
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return false,
        };
        if (!result.term.eql(.success)) return false;
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        var names = std.mem.splitScalar(u8, std.mem.trimEnd(u8, result.stdout, "\x00"), 0);
        while (names.next()) |file| {
            if (file.len == 0) continue;
            const full = try std.mem.concat(arena, u8, &.{ root, "/", file });
            var end = full.len;
            while (end > root.len) {
                const entry = full[0..end];
                const slot = try seen.getOrPut(arena, entry);
                if (!slot.found_existing)
                    try matches.add(arena, entry, std.fs.path.basename(entry));
                end = std.mem.findScalarLast(u8, full[0..end], '/') orelse break;
            }
        }
        return true;
    }

    /// The candidates outside git: a walk that skips hidden folders, dependency stores and
    /// build output.
    fn from_walk(
        matches: *Matches,
        arena: std.mem.Allocator,
        io: Io,
        root: []const u8,
    ) error{OutOfMemory}!void {
        const Folder = struct { path: []const u8, depth: u32 };
        var stack: std.ArrayList(Folder) = .empty;
        try stack.append(arena, .{ .path = root, .depth = 0 });
        var visited: u32 = 0;
        while (stack.pop()) |folder| {
            if (folder.depth > DEPTH_MAX or visited > VISIT_MAX) continue;
            var dir = Io.Dir.cwd().openDir(io, folder.path, .{ .iterate = true }) catch continue;
            defer dir.close(io);
            var entries = dir.iterate();
            while (true) {
                const entry = (entries.next(io) catch break) orelse break;
                visited += 1;
                if (std.mem.startsWith(u8, entry.name, ".")) continue;
                const full = try std.fs.path.join(arena, &.{ folder.path, entry.name });
                try matches.add(arena, full, entry.name);
                if (entry.kind != .directory) continue;
                for (SKIPPED) |skipped| {
                    if (std.mem.eql(u8, entry.name, skipped)) break;
                } else try stack.append(arena, .{ .path = full, .depth = folder.depth + 1 });
            }
        }
    }
};

/// The git root above `dir` (a folder that holds `.git`), else `dir`.
fn project_root(arena: std.mem.Allocator, io: Io, dir: []const u8) error{OutOfMemory}![]const u8 {
    const clean = try std.fs.path.resolveAlloc(arena, &.{dir});
    var folder = clean;
    var climbed: u32 = 0;
    while (climbed < CLIMB_MAX) : (climbed += 1) {
        if (exists(io, try std.fs.path.join(arena, &.{ folder, ".git" }))) return folder;
        const slash = std.mem.findScalarLast(u8, folder, '/') orelse break;
        if (slash == 0) break;
        folder = folder[0..slash];
    }
    return clean;
}

/// `path` without empty and `.` parts, each `..` taking out the part before it: "src/../../x"
/// is "../x"; "." when nothing is left.
fn clean_relative(arena: std.mem.Allocator, path: []const u8) error{OutOfMemory}![]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..") and parts.items.len > 0 and
            !std.mem.eql(u8, parts.items[parts.items.len - 1], ".."))
        {
            _ = parts.pop();
            continue;
        }
        try parts.append(arena, part);
    }
    if (parts.items.len == 0) return ".";
    return std.mem.join(arena, "/", parts.items);
}

fn exists(io: Io, path: []const u8) bool {
    _ = Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return true;
}

/// `full` is under `root`, past a separator.
fn under(root: []const u8, full: []const u8) bool {
    return full.len > root.len + 1 and std.mem.startsWith(u8, full, root) and full[root.len] == '/';
}

/// `path` with its links resolved is under `root` with its links resolved.
fn in_project(
    arena: std.mem.Allocator,
    io: Io,
    root: []const u8,
    path: []const u8,
) error{OutOfMemory}!bool {
    return under(try real(arena, io, root), try real(arena, io, path));
}

fn real(arena: std.mem.Allocator, io: Io, path: []const u8) error{OutOfMemory}![]const u8 {
    return Io.Dir.cwd().realPathFileAlloc(io, path, arena) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => path,
    };
}

fn less_than(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}
