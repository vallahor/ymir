//! Build outputs never hold physical cleanup: `git worktree remove` takes ignored files with
//! the tree. Tracked changes, every untracked file and each ignored file that is not a build
//! output (nor an exact copy of the main checkout's file) are work, and they hold it.
//! The rule and the recognition of build outputs follow the Odin subagent host at a0301b53d
//! (src/subagent_host/cleanup_artifacts.odin:10-13, 46-61, 82-210), which this server must match.
//!
//! Before that check, the regenerable folders of a merged tree are deleted (`REGENERABLE`):
//! user decision docs/resource-strategy.md 4.1-4.2 (lesson resource-strategy-approved-disk-
//! guard-and-build-slots-wait-f), a difference from the reference that the user approved.

const std = @import("std");
const Io = std.Io;
const retained = @import("retained_tree.zig");
const eql = std.mem.eql;

/// Files visited inside ignored paths in one look; past it the tree holds.
pub const TREE_SCAN_FILES: u32 = 20_000;
/// Bytes compared with the main checkout's copies in one look; past it the tree holds.
pub const TREE_SCAN_BYTES: u64 = 512 << 20;
/// The bytes of the held names text (a first name always fits, cut if needed).
pub const HELD_BYTES_MAX = 2048;
/// Folders open at once under one ignored path; deeper, the tree holds.
const DEPTH_MAX = 64;
/// Names that the held text shows; the rest is "and N more".
const NAMES_MAX = 5;
/// Room kept at the end of the held text for " and N more".
const MORE_BYTES = 32;
const PATH_BYTES_MAX = retained.PATH_BYTES_MAX;
const CHUNK_BYTES = 8 * 1024;

pub const Error = error{Canceled};
/// The folder has no `.git` of its own: git would walk up and report the repository above it.
pub const WorkDirError = Error || error{NotWorktree};

/// One look at a tree. `tree` and `main` live for the call only.
const Scan = struct {
    tree: []const u8,
    /// The main checkout ("": none, so no copies).
    main: []const u8,
    /// The run id whose `.ymir/local/runs/<id>/` folder cleanup moves before removal ("": none).
    run_id: []const u8 = "",
    files: u32 = 0,
    bytes: u64 = 0,
    over: bool = false,
    held: u32 = 0,
    shown: u32 = 0,
    out: []u8,
    out_size: u32 = 0,

    fn hold(scan: *Scan, rel: []const u8) void {
        scan.held += 1;
        if (scan.shown == NAMES_MAX) return;
        const separator: []const u8 = if (scan.shown == 0) "" else ", ";
        const room = scan.out.len - MORE_BYTES - scan.out_size;
        if (separator.len + rel.len > room and scan.shown != 0) return;
        const name = rel[0..@min(rel.len, room - separator.len)];
        @memcpy(scan.out[scan.out_size..][0..separator.len], separator);
        scan.out_size += @intCast(separator.len);
        @memcpy(scan.out[scan.out_size..][0..name.len], name);
        scan.out_size += @intCast(name.len);
        scan.shown += 1;
    }
};

/// What would be lost if the tree went: "" = nothing. Otherwise the paths that hold it,
/// relative to the tree: tracked changes, every untracked file (binaries too) and each file
/// under an ignored path that is not a build output and not an exact copy of the main
/// checkout's file at the same path. Null: git status failed. The text is in `out`;
/// `memory` is git's scratch.
pub fn tree_work(io: Io, memory: []u8, tree: []const u8, out: []u8) WorkDirError!?[]const u8 {
    return tree_work_for_run(io, memory, tree, "", out);
}

pub fn tree_work_for_run(
    io: Io,
    memory: []u8,
    tree: []const u8,
    run_id: []const u8,
    out: []u8,
) WorkDirError!?[]const u8 {
    std.debug.assert(out.len >= HELD_BYTES_MAX);
    var git_buffer: [2 * PATH_BYTES_MAX]u8 = undefined;
    const dot_git = std.mem.print(&git_buffer, "{s}/.git", .{tree}) catch return null;
    if (!try has_git(io, Io.Dir.cwd(), dot_git)) return error.NotWorktree;
    var main_buffer: [PATH_BYTES_MAX]u8 = undefined;
    const main = try main_checkout(io, memory, tree, &main_buffer);
    const result = retained.git(io, memory, tree, &.{
        "status", "--porcelain", "-z", "--untracked-files=all", "--ignored=matching",
    }) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return null,
    };
    const status = switch (result) {
        .succeeded => |bytes| bytes,
        .failed => return null,
    };
    var scan: Scan = .{
        .tree = tree,
        .main = main,
        .run_id = run_id,
        .out = out[0..HELD_BYTES_MAX],
    };
    // The output is at most OUTPUT_BYTES_MAX bytes: the loop ends at its last record.
    var entries = std.mem.splitScalar(u8, status, 0);
    while (entries.next()) |entry| {
        if (entry.len == 0) continue;
        const rel = if (entry.len > 3 and entry[2] == ' ') entry[3..] else entry;
        if (std.mem.startsWith(u8, entry, "!! ")) {
            try scan_ignored(io, &scan, std.mem.trimEnd(u8, rel, "/"));
        } else if (std.mem.startsWith(u8, entry, "?? ") and
            is_own_run_evidence(std.mem.trimEnd(u8, rel, "/"), run_id))
        {
            continue;
        } else {
            scan.hold(rel);
        }
    }
    if (scan.over) return std.mem.print(
        out,
        "more ignored files than one check reads ({d} files, {d} MiB)",
        .{ TREE_SCAN_FILES, TREE_SCAN_BYTES >> 20 },
    ) catch unreachable;
    if (scan.held == 0) return "";
    var size: usize = scan.out_size;
    if (scan.held > scan.shown) {
        const more = std.mem.print(out[size..], " and {d} more", .{scan.held - scan.shown}) catch
            unreachable;
        size += more.len;
    }
    return out[0..size];
}

/// The main checkout of the tree's repository ("" = none: a bare repository).
fn main_checkout(io: Io, memory: []u8, tree: []const u8, buffer: []u8) Error![]const u8 {
    const result = retained.git(io, memory, tree, &.{
        "rev-parse", "--path-format=absolute", "--git-common-dir",
    }) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return "",
    };
    const common = switch (result) {
        .succeeded => |bytes| std.mem.trimEnd(u8, bytes, "\r\n"),
        .failed => return "",
    };
    if (!eql(u8, std.fs.path.basename(common), ".git")) return "";
    const main = std.fs.path.dirname(common) orelse return "";
    if (main.len > buffer.len) return "";
    @memcpy(buffer[0..main.len], main);
    return buffer[0..main.len];
}

const Frame = struct {
    dir: Io.Dir,
    iterator: Io.Dir.Iterator,
    rel_size: u32,
};

/// One ignored path: a folder is read file by file (depth first); a link must match main's.
fn scan_ignored(io: Io, scan: *Scan, start: []const u8) Error!void {
    var rel_buffer: [PATH_BYTES_MAX]u8 = undefined;
    if (start.len > rel_buffer.len) return scan.hold(start);
    @memcpy(rel_buffer[0..start.len], start);
    var frames: [DEPTH_MAX]Frame = undefined;
    var depth: u32 = 0;
    defer for (frames[0..depth]) |*frame| frame.dir.close(io);
    if (try visit(io, scan, start)) |dir| {
        frames[0] = .{ .dir = dir, .iterator = dir.iterate(), .rel_size = @intCast(start.len) };
        depth = 1;
    }
    // Each step visits one entry or closes one folder; `visit` stops at TREE_SCAN_FILES.
    while (depth > 0) {
        if (scan.over) return;
        const frame = &frames[depth - 1];
        const parent = rel_buffer[0..frame.rel_size];
        const next = frame.iterator.next(io) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => blk: {
                scan.hold(parent);
                break :blk null;
            },
        };
        const entry = next orelse {
            frame.dir.close(io);
            depth -= 1;
            continue;
        };
        const tail = std.mem.print(rel_buffer[frame.rel_size..], "/{s}", .{entry.name}) catch {
            scan.hold(parent);
            continue;
        };
        const rel = rel_buffer[0 .. frame.rel_size + tail.len];
        if (try visit(io, scan, rel)) |dir| {
            if (depth == DEPTH_MAX) {
                dir.close(io);
                scan.over = true;
                return;
            }
            frames[depth] = .{
                .dir = dir,
                .iterator = dir.iterate(),
                .rel_size = @intCast(rel.len),
            };
            depth += 1;
        }
    }
}

/// Decides one path under an ignored path. A folder to read is returned open.
fn visit(io: Io, scan: *Scan, rel: []const u8) Error!?Io.Dir {
    if (scan.over) return null;
    scan.files += 1;
    if (scan.files > TREE_SCAN_FILES) {
        scan.over = true;
        return null;
    }
    var path_buffer: [2 * PATH_BYTES_MAX]u8 = undefined;
    const path = std.mem.print(&path_buffer, "{s}/{s}", .{ scan.tree, rel }) catch {
        scan.hold(rel);
        return null;
    };
    const stat = try lstat(io, path) orelse {
        scan.hold(rel);
        return null;
    };
    switch (stat.kind) {
        .directory => {
            if (build_output_name(rel, true) or is_own_run_evidence(rel, scan.run_id)) return null;
            const options: Io.Dir.OpenOptions = .{ .iterate = true, .follow_symlinks = false };
            return Io.Dir.cwd().openDir(io, path, options) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => {
                    scan.hold(rel);
                    return null;
                },
            };
        },
        .file => {
            if (try build_output(io, path)) return null;
            if (build_output_name(rel, false)) return null;
            if (!try same_copy(io, scan, path, rel, stat.size)) scan.hold(rel);
        },
        .sym_link => if (!try same_link(io, scan, path, rel)) scan.hold(rel),
        else => scan.hold(rel),
    }
    return null;
}

/// The link points where main's link at the same path points.
fn same_link(io: Io, scan: *Scan, path: []const u8, rel: []const u8) Error!bool {
    if (scan.main.len == 0) return false;
    var other_buffer: [2 * PATH_BYTES_MAX]u8 = undefined;
    const other = std.mem.print(&other_buffer, "{s}/{s}", .{ scan.main, rel }) catch return false;
    var a: [PATH_BYTES_MAX]u8 = undefined;
    var b: [PATH_BYTES_MAX]u8 = undefined;
    const a_size = Io.Dir.cwd().readLink(io, path, &a) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return false,
    };
    const b_size = Io.Dir.cwd().readLink(io, other, &b) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return false,
    };
    return eql(u8, a[0..a_size], b[0..b_size]);
}

/// The file has the same bytes as main's regular file at rel (a copy, e.g. from the worktree
/// include list). Sizes first, then chunks, within the scan's byte budget.
fn same_copy(io: Io, scan: *Scan, file: []const u8, rel: []const u8, size: u64) Error!bool {
    if (scan.main.len == 0) return false;
    var other_buffer: [2 * PATH_BYTES_MAX]u8 = undefined;
    const other = std.mem.print(&other_buffer, "{s}/{s}", .{ scan.main, rel }) catch return false;
    const stat = try lstat(io, other) orelse return false;
    if (stat.kind != .file or stat.size != size) return false;
    if (scan.bytes + size > TREE_SCAN_BYTES) {
        scan.over = true;
        return false;
    }
    scan.bytes += size;
    const a = try open_read(io, file) orelse return false;
    defer a.close(io);
    const b = try open_read(io, other) orelse return false;
    defer b.close(io);
    var x: [CHUNK_BYTES]u8 = undefined;
    var y: [CHUNK_BYTES]u8 = undefined;
    var at: u64 = 0;
    // At most TREE_SCAN_BYTES / CHUNK_BYTES steps: the size is within the budget.
    while (at < size) : (at += CHUNK_BYTES) {
        const n: usize = @intCast(@min(CHUNK_BYTES, size - at));
        if (!try read_full_at(io, a, x[0..n], at)) return false;
        if (!try read_full_at(io, b, y[0..n], at)) return false;
        if (!eql(u8, x[0..n], y[0..n])) return false;
    }
    return true;
}

/// `dot_git` (in `dir`) is a `.git` folder or the `.git` file of a linked worktree. A link
/// does not count: git would follow it to another repository.
pub fn has_git(io: Io, dir: Io.Dir, dot_git: []const u8) Error!bool {
    const options: Io.Dir.StatFileOptions = .{ .follow_symlinks = false };
    const stat = dir.statFile(io, dot_git, options) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return false,
    };
    return stat.kind == .directory or stat.kind == .file;
}

/// Opens the tree folder itself, never a link in its place. Each later look and deletion is
/// relative to this handle, so a link swapped in after the checks is not followed. Null: the
/// path is a link, is missing or is not a folder.
fn open_tree(io: Io, tree: []const u8) Error!?Io.Dir {
    const options: Io.Dir.OpenOptions = .{ .follow_symlinks = false };
    return Io.Dir.cwd().openDir(io, tree, options) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return null,
    };
}

/// The status of `name` in `dir` itself, not of a link's target. Null: it cannot be read.
fn lstat_at(io: Io, dir: Io.Dir, name: []const u8) Error!?Io.File.Stat {
    return dir.statFile(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return null,
    };
}

/// What shows a change of a tree's git status: its index and its HEAD (modification time and
/// size) and the merge state of its branch. A change of untracked or ignored files alone does
/// not change the stamp: a kick of the cleaner reads git again.
pub const Stamp = struct {
    index_mtime: i96 = 0,
    index_size: u64 = 0,
    head_mtime: i96 = 0,
    head_size: u64 = 0,
    merged: bool = false,
};

/// The stamp of `tree` (`merged` false: the caller sets it). Null: the tree has no `.git` of
/// its own, or its `.git` file names no git folder.
pub fn stamp_of(io: Io, tree: []const u8) Error!?Stamp {
    var dot_git_buffer: [2 * PATH_BYTES_MAX]u8 = undefined;
    const dot_git = std.mem.print(&dot_git_buffer, "{s}/.git", .{tree}) catch return null;
    const stat = try lstat(io, dot_git) orelse return null;
    var git_dir_buffer: [2 * PATH_BYTES_MAX]u8 = undefined;
    const git_dir = switch (stat.kind) {
        .directory => dot_git,
        .file => try linked_git_dir(io, tree, dot_git, &git_dir_buffer) orelse return null,
        else => return null,
    };
    var path_buffer: [3 * PATH_BYTES_MAX]u8 = undefined;
    var stamp: Stamp = .{};
    const index = std.mem.print(&path_buffer, "{s}/index", .{git_dir}) catch return null;
    if (try lstat(io, index)) |index_stat| {
        stamp.index_mtime = index_stat.mtime.nanoseconds;
        stamp.index_size = index_stat.size;
    }
    const head = std.mem.print(&path_buffer, "{s}/HEAD", .{git_dir}) catch return null;
    if (try lstat(io, head)) |head_stat| {
        stamp.head_mtime = head_stat.mtime.nanoseconds;
        stamp.head_size = head_stat.size;
    }
    return stamp;
}

/// The git folder that a linked worktree's `.git` file names (`gitdir: <path>`, relative to
/// the tree when not absolute). Null: the file has another form.
fn linked_git_dir(io: Io, tree: []const u8, dot_git: []const u8, buffer: []u8) Error!?[]const u8 {
    var file_buffer: [PATH_BYTES_MAX + 16]u8 = undefined;
    const text = Io.Dir.cwd().readFile(io, dot_git, &file_buffer) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return null,
    };
    if (text.len == file_buffer.len) return null;
    const named = std.mem.cutPrefix(u8, text, "gitdir: ") orelse return null;
    const git_dir = std.mem.trimEnd(u8, named, "\r\n");
    if (git_dir.len == 0) return null;
    if (std.fs.path.isAbsolute(git_dir)) {
        if (git_dir.len > buffer.len) return null;
        @memcpy(buffer[0..git_dir.len], git_dir);
        return buffer[0..git_dir.len];
    }
    return std.mem.print(buffer, "{s}/{s}", .{ tree, git_dir }) catch null;
}

/// The status of the path itself, not of a link's target. Null: it cannot be read.
fn lstat(io: Io, path: []const u8) Error!?Io.File.Stat {
    return Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return null,
    };
}

fn open_read(io: Io, path: []const u8) Error!?Io.File {
    return Io.Dir.cwd().openFile(io, path, .{}) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return null,
    };
}

fn read_full_at(io: Io, file: Io.File, buffer: []u8, at: u64) Error!bool {
    const n = file.readPositionalAll(io, buffer, at) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return false,
    };
    return n == buffer.len;
}

/// Build outputs known by name, under an ignored path: a debug-symbol bundle (*.dSYM, the
/// linker's) and test.sh's build/testkit-fake.key (the source key of the fake agent it built).
/// True when `rel` is the run's own `.ymir/local/runs/<run_id>` folder or a path under it.
fn is_own_run_evidence(rel: []const u8, run_id: []const u8) bool {
    if (run_id.len == 0) return false;
    const prefix = ".ymir/local/runs/";
    if (!std.mem.startsWith(u8, rel, prefix)) return false;
    const rest = rel[prefix.len..];
    if (eql(u8, rest, run_id)) return true;
    return rest.len > run_id.len and std.mem.startsWith(u8, rest, run_id) and
        rest[run_id.len] == '/';
}

pub fn build_output_name(rel: []const u8, dir: bool) bool {
    const base = std.fs.path.basename(rel);
    if (dir) return std.mem.endsWith(u8, base, ".dSYM");
    return eql(u8, base, "testkit-fake.key");
}

/// A regular file with a whole compiled-object header: ELF (class, byte order, version), thin
/// Mach-O (file type and load commands), universal Mach-O (a small arch count), PE (the
/// PE\0\0 signature at the offset stored at 0x3C) or an ar archive (its first member header).
/// A magic prefix alone is not enough.
pub fn build_output(io: Io, path: []const u8) Error!bool {
    const stat = try lstat(io, path) orelse return false;
    if (stat.kind != .file) return false;
    const file = try open_read(io, path) orelse return false;
    defer file.close(io);
    const size = stat.size;
    var h: [68]u8 = undefined;
    const n: usize = @intCast(@min(size, h.len));
    if (n < 8) return false;
    if (!try read_full_at(io, file, h[0..n], 0)) return false;
    if (eql(u8, h[0..8], "!<arch>\n")) return n >= 68 and eql(u8, h[66..68], "`\n");
    if (eql(u8, h[0..4], "\x7fELF"))
        return n >= 52 and (h[4] == 1 or h[4] == 2) and (h[5] == 1 or h[5] == 2) and h[6] == 1;
    if (eql(u8, h[0..2], "MZ")) {
        if (n < 0x40) return false;
        const at: u64 = std.mem.readInt(u32, h[0x3C..][0..4], .little);
        if (at < 4 or at + 4 > size) return false;
        var signature: [4]u8 = undefined;
        if (!try read_full_at(io, file, &signature, at)) return false;
        return eql(u8, &signature, "PE\x00\x00");
    }
    if (n < 28) return false;
    switch (std.mem.readInt(u32, h[0..4], .big)) {
        0xfeedface, 0xfeedfacf, 0xcefaedfe, 0xcffaedfe => {
            const endian: std.builtin.Endian = if (h[0] == 0xfe) .big else .little;
            const kind = std.mem.readInt(u32, h[12..16], endian);
            const commands = std.mem.readInt(u32, h[16..20], endian);
            return kind >= 1 and kind <= 12 and commands >= 1 and commands <= 4096;
        },
        // Also Java class files: those have a version (>= 45) where the arch count is.
        0xcafebabe => {
            const arches: u64 = std.mem.readInt(u32, h[4..8], .big);
            return arches >= 1 and arches <= 32 and 8 + 20 * arches <= size;
        },
        else => return false,
    }
}

/// A marker file at the tree root and the folders it makes regenerable: deleting one loses
/// only time. `zig-pkg` holds content-hashed packages that `zig build --fetch` gets again.
pub const Regenerable = struct {
    marker: []const u8,
    dirs: []const []const u8,
};

const PYTHON_DIRS = [_][]const u8{ ".venv", "__pycache__", ".pytest_cache" };

/// The defaults of docs/resource-strategy.md 4.1. A folder counts only when its marker file
/// is at the tree root.
pub const REGENERABLE = [_]Regenerable{
    .{ .marker = "build.zig", .dirs = &.{ ".zig-cache", "zig-out", "zig-pkg" } },
    .{ .marker = "Cargo.toml", .dirs = &.{"target"} },
    .{ .marker = "package.json", .dirs = &.{ "node_modules", "dist", ".next" } },
    .{ .marker = "pyproject.toml", .dirs = &PYTHON_DIRS },
    .{ .marker = "requirements.txt", .dirs = &PYTHON_DIRS },
    .{ .marker = "CMakeLists.txt", .dirs = &.{"build"} },
};

/// The folder `name` at the root of the open tree is regenerable: its marker file is a regular
/// file at the tree root.
pub fn regenerable(io: Io, tree_dir: Io.Dir, name: []const u8) Error!bool {
    for (REGENERABLE) |entry| {
        for (entry.dirs) |dir| {
            if (!eql(u8, dir, name)) continue;
            const stat = try lstat_at(io, tree_dir, entry.marker) orelse continue;
            if (stat.kind == .file) return true;
        }
    }
    return false;
}

/// Deletes the regenerable folders at the root of `tree` that git ignores whole (a folder
/// with tracked or untracked files in it is not one entry, so it stays). A folder that
/// cannot be deleted stays, and the check that follows holds the tree with its paths.
/// Runs on a pool thread: a deletion can take minutes. Null: git status failed, or the tree is
/// not one folder of `worktrees` (by its name or after links), is a link or has no `.git` of
/// its own. The deletions go through one handle of the tree.
pub fn delete_regenerable(
    io: Io,
    memory: []u8,
    worktrees: []const u8,
    tree: []const u8,
) Error!?u32 {
    if (!inside_worktrees(worktrees, tree)) return null;
    var tree_dir = try open_tree(io, tree) orelse return null;
    defer tree_dir.close(io);
    if (!try real_inside_worktrees(io, worktrees, tree, tree_dir)) return null;
    if (!try has_git(io, tree_dir, ".git")) return null;
    const result = retained.git(io, memory, tree, &.{
        "status", "--porcelain", "-z", "--untracked-files=all", "--ignored=matching",
    }) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return null,
    };
    const status = switch (result) {
        .succeeded => |bytes| bytes,
        .failed => return null,
    };
    var deleted: u32 = 0;
    // The output is at most OUTPUT_BYTES_MAX bytes: the loop ends at its last record.
    var entries = std.mem.splitScalar(u8, status, 0);
    while (entries.next()) |entry| {
        const folder = std.mem.cutPrefix(u8, entry, "!! ") orelse continue;
        const name = std.mem.cutSuffix(u8, folder, "/") orelse continue;
        if (name.len == 0 or std.mem.findScalar(u8, name, '/') != null) continue;
        if (!try regenerable(io, tree_dir, name)) continue;
        // A link is not followed: only a real folder of the tree goes. A link swapped in after
        // this look is unlinked, not followed (`deleteTree` deletes a file name first).
        const stat = try lstat_at(io, tree_dir, name) orelse continue;
        if (stat.kind != .directory) continue;
        tree_dir.deleteTree(io, name) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => continue,
        };
        deleted += 1;
    }
    return deleted;
}

/// The build folders that the trim of an ended run deletes (resource-strategy.md 4.1, the
/// `build.zig` row): only these names, only at the tree root.
pub const BUILD_FOLDERS = [_][]const u8{ ".zig-cache", "zig-out", "zig-pkg" };

/// Why a trim deletes nothing.
pub const TrimRefusal = enum {
    /// The run has not ended: a process can still work in its tree.
    running,
    /// The tree is not one folder `<worktrees>/<run>`, by its name or after links.
    outside,
    /// The tree or one of its build folders is a link.
    link,
    /// The tree has no `.git` of its own: git would report the repository above it.
    not_worktree,
};

pub const Trim = union(enum) {
    refused: TrimRefusal,
    /// The build folders deleted.
    deleted: u32,
};

/// Deletes the build folders of an ended run's tree `<worktrees>/<run>`, merged or not: each
/// name of BUILD_FOLDERS whose marker is at the tree root (`regenerable`) and that git ignores
/// whole, so no tracked, changed or untracked file is in it. Policy first: a running run, a
/// tree that is not one folder of `worktrees`, a link (the tree or a build folder) and a tree
/// with no `.git` of its own refuse, and nothing is deleted. The looks and the deletions go
/// through one handle of the tree, opened without following a link. Runs on a pool thread: a
/// deletion can take minutes.
pub fn trim_build_folders(
    io: Io,
    memory: []u8,
    worktrees: []const u8,
    tree: []const u8,
    ended: bool,
) Error!Trim {
    if (!ended) return .{ .refused = .running };
    if (!inside_worktrees(worktrees, tree)) return .{ .refused = .outside };
    const tree_stat = try lstat(io, tree) orelse return .{ .refused = .outside };
    if (tree_stat.kind == .sym_link) return .{ .refused = .link };
    if (tree_stat.kind != .directory) return .{ .refused = .outside };
    // From here every look and deletion goes through this handle: a link swapped in at the
    // tree path after the look above is not followed.
    var tree_dir = try open_tree(io, tree) orelse return .{ .refused = .link };
    defer tree_dir.close(io);
    if (!try real_inside_worktrees(io, worktrees, tree, tree_dir)) return .{ .refused = .outside };
    if (!try has_git(io, tree_dir, ".git")) return .{ .refused = .not_worktree };
    // Every link refuses before anything goes.
    for (BUILD_FOLDERS) |name| {
        const stat = try lstat_at(io, tree_dir, name) orelse continue;
        if (stat.kind == .sym_link) return .{ .refused = .link };
    }
    const result = retained.git(io, memory, tree, &.{
        "status", "--porcelain", "-z", "--untracked-files=all", "--ignored=matching",
    }) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return .{ .deleted = 0 },
    };
    const status = switch (result) {
        .succeeded => |bytes| bytes,
        .failed => return .{ .deleted = 0 },
    };
    var deleted: u32 = 0;
    // The output is at most OUTPUT_BYTES_MAX bytes: the loop ends at its last record.
    var entries = std.mem.splitScalar(u8, status, 0);
    while (entries.next()) |entry| {
        const folder = std.mem.cutPrefix(u8, entry, "!! ") orelse continue;
        const name = std.mem.cutSuffix(u8, folder, "/") orelse continue;
        if (!is_build_folder(name)) continue;
        if (!try regenerable(io, tree_dir, name)) continue;
        // The last look before the deletion: only a real folder of the tree goes. A link
        // swapped in after it is unlinked, not followed (`deleteTree` deletes a file name first).
        const stat = try lstat_at(io, tree_dir, name) orelse continue;
        if (stat.kind != .directory) continue;
        tree_dir.deleteTree(io, name) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => continue,
        };
        deleted += 1;
    }
    return .{ .deleted = deleted };
}

/// `tree` is one folder right in `worktrees`, by the path text: absolute, its parent is
/// `worktrees`, and its name is not `.` or `..`.
fn inside_worktrees(worktrees: []const u8, tree: []const u8) bool {
    if (!std.fs.path.isAbsolute(tree)) return false;
    const parent = std.fs.path.dirname(tree) orelse return false;
    if (!eql(u8, parent, worktrees)) return false;
    const name = std.fs.path.basename(tree);
    if (name.len == 0 or eql(u8, name, ".") or eql(u8, name, "..")) return false;
    return tree.len == parent.len + 1 + name.len;
}

/// The open tree is one folder right in `worktrees` after links, with the name of `tree`. A
/// link above the tree (in `worktrees` itself) is the host's own layout.
fn real_inside_worktrees(
    io: Io,
    worktrees: []const u8,
    tree: []const u8,
    tree_dir: Io.Dir,
) Error!bool {
    var trees_buffer: [PATH_BYTES_MAX]u8 = undefined;
    var tree_buffer: [PATH_BYTES_MAX]u8 = undefined;
    const trees_size = Io.Dir.cwd().realPathFile(io, worktrees, &trees_buffer) catch |err|
        switch (err) {
            error.Canceled => return error.Canceled,
            else => return false,
        };
    const tree_size = tree_dir.realPath(io, &tree_buffer) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return false,
    };
    const real_tree = tree_buffer[0..tree_size];
    if (!inside_worktrees(trees_buffer[0..trees_size], real_tree)) return false;
    return eql(u8, std.fs.path.basename(real_tree), std.fs.path.basename(tree));
}

fn is_build_folder(name: []const u8) bool {
    for (BUILD_FOLDERS) |folder| if (eql(u8, folder, name)) return true;
    return false;
}

const testing = std.testing;
pub const TEST_OBJECT_BYTES = 72;
const TEST_WHO = [_][]const u8{ "-c", "user.email=t@t", "-c", "user.name=t" };

/// A repository at `root` with a committed `build.zig` and the build folders ignored.
pub fn test_build_repo(io: Io, memory: []u8, root: []const u8) !void {
    if ((try retained.git(io, memory, root, &.{ "init", "-q" })) != .succeeded)
        return error.GitFailed;
    var path_buffer: [PATH_BYTES_MAX]u8 = undefined;
    const exclude = try std.mem.print(&path_buffer, "{s}/.git/info/exclude", .{root});
    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = exclude,
        .data = ".zig-cache/\nzig-out/\nzig-pkg/\n",
    });
    const marker = try std.mem.print(&path_buffer, "{s}/build.zig", .{root});
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = marker, .data = "// build\n" });
    if ((try retained.git(io, memory, root, &.{ "add", "build.zig" })) != .succeeded)
        return error.GitFailed;
    if ((try retained.git(io, memory, root, &(TEST_WHO ++
        [_][]const u8{ "commit", "-q", "-m", "init" }))) != .succeeded) return error.GitFailed;
}

/// The worktree `<root>/<folder>/<id>` of the repository at `root` on the branch `ymir/<id>`,
/// with a commit that is not merged and a file in each build folder. The path is in `buffer`.
pub fn test_build_tree(
    io: Io,
    memory: []u8,
    root: []const u8,
    folder: []const u8,
    id: []const u8,
    buffer: []u8,
) ![]const u8 {
    const tree = try std.mem.print(buffer, "{s}/{s}/{s}", .{ root, folder, id });
    var branch_buffer: [64]u8 = undefined;
    const branch = try std.mem.print(&branch_buffer, "ymir/{s}", .{id});
    if ((try retained.git(io, memory, root, &.{
        "worktree", "add", "-q", "-b", branch, tree, "HEAD",
    })) != .succeeded) return error.GitFailed;
    if ((try retained.git(io, memory, tree, &(TEST_WHO ++
        [_][]const u8{ "commit", "-q", "--allow-empty", "-m", "work" }))) != .succeeded)
        return error.GitFailed;
    var tree_dir = try Io.Dir.cwd().openDir(io, tree, .{});
    defer tree_dir.close(io);
    const files = [_][2][]const u8{
        .{ ".zig-cache/h", "manifest" },
        .{ "zig-out/bin", "text" },
        .{ "zig-pkg/p", ".{}" },
    };
    for (files) |file| {
        try tree_dir.createDirPath(io, file[0]);
        var file_buffer: [64]u8 = undefined;
        const sub_path = try std.mem.print(&file_buffer, "{s}/file", .{file[0]});
        try tree_dir.writeFile(io, .{ .sub_path = sub_path, .data = file[1] });
    }
    return tree;
}

fn test_exists(io: Io, path: []const u8) bool {
    _ = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return false;
    return true;
}

const TrimFixture = struct {
    tmp: testing.TmpDir,
    root: [:0]const u8,
    worktrees: []const u8,
    memory: []u8,
    tree_buffer: [PATH_BYTES_MAX]u8 = undefined,
    tree: []const u8 = "",

    /// A repository and the ended run's tree `<root>/.ymir/local/worktrees/yw_t`.
    fn init(fixture: *TrimFixture) !void {
        const gpa = testing.allocator;
        const io = testing.io;
        fixture.tmp = testing.tmpDir(.{});
        fixture.root = try fixture.tmp.dir.realPathFileAlloc(io, ".", gpa);
        fixture.worktrees = try std.fs.path.join(gpa, &.{ fixture.root, ".ymir/local/worktrees" });
        fixture.memory = try gpa.alloc(u8, 4 * retained.OUTPUT_BYTES_MAX);
        try test_build_repo(io, fixture.memory, fixture.root);
        fixture.tree = try test_build_tree(
            io,
            fixture.memory,
            fixture.root,
            ".ymir/local/worktrees",
            "yw_t",
            &fixture.tree_buffer,
        );
    }

    fn deinit(fixture: *TrimFixture) void {
        const gpa = testing.allocator;
        gpa.free(fixture.memory);
        gpa.free(fixture.worktrees);
        gpa.free(fixture.root);
        fixture.tmp.cleanup();
    }

    fn has(fixture: *TrimFixture, tree: []const u8, rel: []const u8) bool {
        _ = fixture;
        var buffer: [PATH_BYTES_MAX]u8 = undefined;
        const path = std.mem.print(&buffer, "{s}/{s}", .{ tree, rel }) catch return false;
        return test_exists(testing.io, path);
    }
};

// no reference test: user decision docs/resource-strategy.md 4.1-4.2 (lesson
// resource-strategy-approved-disk-guard-and-build-slots-wait-f); the reference has no trim.
test "cleanup artifacts: the trim deletes the build folders of an ended tree, not its work" {
    const io = testing.io;
    var fixture: TrimFixture = .{ .tmp = undefined, .root = "", .worktrees = "", .memory = &.{} };
    try fixture.init();
    defer fixture.deinit();
    const tree = fixture.tree;
    var tree_dir = try Io.Dir.cwd().openDir(io, tree, .{});
    defer tree_dir.close(io);
    // Work: an untracked file, a tracked change, and a tracked file inside `zig-out`.
    try tree_dir.writeFile(io, .{ .sub_path = "notes.txt", .data = "user notes" });
    try tree_dir.writeFile(io, .{ .sub_path = "build.zig", .data = "// changed\n" });
    try tree_dir.writeFile(io, .{ .sub_path = "zig-out/keep", .data = "kept" });
    try testing.expect((try retained.git(io, fixture.memory, tree, &.{
        "add", "-f", "zig-out/keep",
    })) == .succeeded);
    try testing.expectEqual(
        Trim{ .deleted = 2 },
        try trim_build_folders(io, fixture.memory, fixture.worktrees, tree, true),
    );
    try testing.expect(!fixture.has(tree, ".zig-cache"));
    try testing.expect(!fixture.has(tree, "zig-pkg"));
    // A folder with a tracked file in it is not ignored whole: it stays with all its files.
    try testing.expect(fixture.has(tree, "zig-out/keep"));
    try testing.expect(fixture.has(tree, "zig-out/bin/file"));
    try testing.expect(fixture.has(tree, "notes.txt"));
    const marker = try tree_dir.readFile(io, "build.zig", &fixture.tree_buffer);
    try testing.expectEqualStrings("// changed\n", marker);
}

// no reference test: user decision docs/resource-strategy.md 4.1-4.2; the reference has no trim.
test "cleanup artifacts: the trim refuses the tree of a running run" {
    const io = testing.io;
    var fixture: TrimFixture = .{ .tmp = undefined, .root = "", .worktrees = "", .memory = &.{} };
    try fixture.init();
    defer fixture.deinit();
    try testing.expectEqual(
        Trim{ .refused = .running },
        try trim_build_folders(io, fixture.memory, fixture.worktrees, fixture.tree, false),
    );
    for (BUILD_FOLDERS) |folder| try testing.expect(fixture.has(fixture.tree, folder));
}

// no reference test: user decision docs/resource-strategy.md 4.1-4.2; the reference has no trim.
test "cleanup artifacts: the trim refuses a tree outside the worktrees folder" {
    const io = testing.io;
    var fixture: TrimFixture = .{ .tmp = undefined, .root = "", .worktrees = "", .memory = &.{} };
    try fixture.init();
    defer fixture.deinit();
    // A tree of the repository that is not in `.ymir/local/worktrees`.
    var other_buffer: [PATH_BYTES_MAX]u8 = undefined;
    const other =
        try test_build_tree(io, fixture.memory, fixture.root, "trees", "yw_o", &other_buffer);
    try testing.expectEqual(
        Trim{ .refused = .outside },
        try trim_build_folders(io, fixture.memory, fixture.worktrees, other, true),
    );
    for (BUILD_FOLDERS) |folder| try testing.expect(fixture.has(other, folder));
    // A folder under a tree is not a tree, and `..` does not climb out.
    var nested_buffer: [PATH_BYTES_MAX]u8 = undefined;
    const nested = try std.mem.print(&nested_buffer, "{s}/zig-out", .{fixture.tree});
    try testing.expectEqual(
        Trim{ .refused = .outside },
        try trim_build_folders(io, fixture.memory, fixture.worktrees, nested, true),
    );
    const climb = try std.mem.print(&nested_buffer, "{s}/..", .{fixture.worktrees});
    try testing.expectEqual(
        Trim{ .refused = .outside },
        try trim_build_folders(io, fixture.memory, fixture.worktrees, climb, true),
    );
    try testing.expectEqual(
        Trim{ .refused = .outside },
        try trim_build_folders(io, fixture.memory, fixture.worktrees, "trees/yw_o", true),
    );
    for (BUILD_FOLDERS) |folder| try testing.expect(fixture.has(fixture.tree, folder));
}

// no reference test: user decision docs/resource-strategy.md 4.1-4.2; the reference has no trim.
test "cleanup artifacts: the trim refuses a link that points outside" {
    const io = testing.io;
    var fixture: TrimFixture = .{ .tmp = undefined, .root = "", .worktrees = "", .memory = &.{} };
    try fixture.init();
    defer fixture.deinit();
    var other_buffer: [PATH_BYTES_MAX]u8 = undefined;
    const other =
        try test_build_tree(io, fixture.memory, fixture.root, "trees", "yw_o", &other_buffer);
    // A run folder in the worktrees folder that is a link to a tree outside it.
    var link_buffer: [PATH_BYTES_MAX]u8 = undefined;
    const link = try std.mem.print(&link_buffer, "{s}/yw_link", .{fixture.worktrees});
    try Io.Dir.cwd().symLink(io, other, link, .{ .is_directory = true });
    try testing.expectEqual(
        Trim{ .refused = .link },
        try trim_build_folders(io, fixture.memory, fixture.worktrees, link, true),
    );
    for (BUILD_FOLDERS) |folder| try testing.expect(fixture.has(other, folder));
    // A build folder of the tree that is a link to a folder outside: nothing goes.
    var cache_buffer: [PATH_BYTES_MAX]u8 = undefined;
    const cache = try std.mem.print(&cache_buffer, "{s}/.zig-cache", .{fixture.tree});
    try Io.Dir.cwd().deleteTree(io, cache);
    var outside_buffer: [PATH_BYTES_MAX]u8 = undefined;
    const outside = try std.mem.print(&outside_buffer, "{s}/.zig-cache", .{other});
    try Io.Dir.cwd().symLink(io, outside, cache, .{ .is_directory = true });
    try testing.expectEqual(
        Trim{ .refused = .link },
        try trim_build_folders(io, fixture.memory, fixture.worktrees, fixture.tree, true),
    );
    try testing.expect(fixture.has(other, ".zig-cache/h/file"));
    try testing.expect(fixture.has(fixture.tree, ".zig-cache"));
    try testing.expect(fixture.has(fixture.tree, "zig-out/bin/file"));
    try testing.expect(fixture.has(fixture.tree, "zig-pkg/p/file"));
}

// no reference test: user decision docs/resource-strategy.md 4.1-4.2; the reference deletes no
// regenerable folders. Review note N3: the deletion checks the place of the tree as the trim does.
test "cleanup artifacts: the regenerable folders of a tree outside the worktrees folder stay" {
    const io = testing.io;
    var fixture: TrimFixture = .{ .tmp = undefined, .root = "", .worktrees = "", .memory = &.{} };
    try fixture.init();
    defer fixture.deinit();
    const worktrees = fixture.worktrees;
    var other_buffer: [PATH_BYTES_MAX]u8 = undefined;
    const other =
        try test_build_tree(io, fixture.memory, fixture.root, "trees", "yw_o", &other_buffer);
    try testing.expectEqual(null, try delete_regenerable(io, fixture.memory, worktrees, other));
    for (BUILD_FOLDERS) |folder| try testing.expect(fixture.has(other, folder));
    // `..` does not climb out of the worktrees folder.
    var climb_buffer: [PATH_BYTES_MAX]u8 = undefined;
    const climb = try std.mem.print(&climb_buffer, "{s}/../../../trees/yw_o", .{worktrees});
    try testing.expectEqual(null, try delete_regenerable(io, fixture.memory, worktrees, climb));
    for (BUILD_FOLDERS) |folder| try testing.expect(fixture.has(other, folder));
    // The tree in the worktrees folder loses its three build folders.
    const tree = fixture.tree;
    try testing.expectEqual(3, try delete_regenerable(io, fixture.memory, worktrees, tree));
    for (BUILD_FOLDERS) |folder| try testing.expect(!fixture.has(tree, folder));
}

// no reference test: git grep -n -E "symlink" a0301b53d -- src/subagent_host finds only
// src/subagent_host/cleanup.odin:95 (lstat before an absence check); the reference deletes no
// build folders. The link stands in for one swapped in after the check.
test "cleanup artifacts: a link in the place of a tree is not followed by the deletion" {
    const io = testing.io;
    var fixture: TrimFixture = .{ .tmp = undefined, .root = "", .worktrees = "", .memory = &.{} };
    try fixture.init();
    defer fixture.deinit();
    const worktrees = fixture.worktrees;
    var link_buffer: [PATH_BYTES_MAX]u8 = undefined;
    const link = try std.mem.print(&link_buffer, "{s}/yw_link", .{worktrees});
    try Io.Dir.cwd().symLink(io, fixture.tree, link, .{ .is_directory = true });
    try testing.expectEqual(null, try delete_regenerable(io, fixture.memory, worktrees, link));
    for (BUILD_FOLDERS) |folder| try testing.expect(fixture.has(fixture.tree, folder));
}

// no reference test: git grep -n -E "status --ignored" a0301b53d -- src finds
// src/subagent_host/cleanup_artifacts.odin:51, which runs git in the folder without a `.git` check.
// Lesson 159: the check is better behavior, and it stays.
test "cleanup artifacts: a folder without .git is not a worktree; git does not read the parent" {
    const io = testing.io;
    var fixture: TrimFixture = .{ .tmp = undefined, .root = "", .worktrees = "", .memory = &.{} };
    try fixture.init();
    defer fixture.deinit();
    // A folder in the worktrees folder with a marker and a build folder, but no `.git`.
    var plain_buffer: [PATH_BYTES_MAX]u8 = undefined;
    const plain = try std.mem.print(&plain_buffer, "{s}/yw_plain", .{fixture.worktrees});
    var plain_dir = try Io.Dir.cwd().createDirPathOpen(io, plain, .{});
    defer plain_dir.close(io);
    try plain_dir.writeFile(io, .{ .sub_path = "build.zig", .data = "// build\n" });
    try plain_dir.writeFile(io, .{ .sub_path = "notes.txt", .data = "work" });
    try plain_dir.createDirPath(io, ".zig-cache/h");
    var out: [HELD_BYTES_MAX]u8 = undefined;
    try testing.expectError(error.NotWorktree, tree_work(io, fixture.memory, plain, &out));
    const worktrees = fixture.worktrees;
    try testing.expectEqual(null, try delete_regenerable(io, fixture.memory, worktrees, plain));
    try testing.expectEqual(
        Trim{ .refused = .not_worktree },
        try trim_build_folders(io, fixture.memory, fixture.worktrees, plain, true),
    );
    try testing.expect(fixture.has(plain, ".zig-cache/h"));
}

/// The smallest header each format check accepts (the rest of a real object is not read).
/// Another kind gives no bytes.
pub fn test_object(kind: []const u8, buffer: *[TEST_OBJECT_BYTES]u8) []const u8 {
    @memset(buffer, 0);
    if (eql(u8, kind, "elf")) {
        buffer[0..7].* = .{ 0x7f, 'E', 'L', 'F', 2, 1, 1 };
        return buffer[0..64];
    }
    if (eql(u8, kind, "pe")) {
        buffer[0] = 'M';
        buffer[1] = 'Z';
        buffer[0x3C] = 0x40;
        buffer[0x40] = 'P';
        buffer[0x41] = 'E';
        return buffer[0..0x44];
    }
    // 64-bit little-endian: magic cf fa ed fe, file type 1, one load command.
    if (eql(u8, kind, "macho")) {
        buffer[0..4].* = .{ 0xcf, 0xfa, 0xed, 0xfe };
        buffer[12] = 1;
        buffer[16] = 1;
        return buffer[0..32];
    }
    if (eql(u8, kind, "ar")) {
        @memcpy(buffer[0..8], "!<arch>\n");
        @memset(buffer[8..66], ' ');
        buffer[66..70].* = .{ '`', '\n', 'x', '\n' };
        return buffer[0..70];
    }
    return buffer[0..0];
}

// reference: src/subagent_host/cleanup_data_test.odin:33
test "cleanup artifacts: a build output needs a whole header" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(dir);
    const java = [_]u8{ 0xca, 0xfe, 0xba, 0xbe, 0, 0, 0, 0x34 } ++ @as([22]u8, @splat(0));
    var buffers: [4][TEST_OBJECT_BYTES]u8 = undefined;
    const Case = struct { name: []const u8, data: []const u8, want: bool };
    const cases = [_]Case{
        .{ .name = "elf", .data = test_object("elf", &buffers[0]), .want = true },
        .{ .name = "pe", .data = test_object("pe", &buffers[1]), .want = true },
        .{ .name = "macho", .data = test_object("macho", &buffers[2]), .want = true },
        .{ .name = "ar", .data = test_object("ar", &buffers[3]), .want = true },
        // the reviewer's case: a text file deleted as a PE
        .{ .name = "mz.txt", .data = "MZ hello", .want = false },
        .{
            .name = "mz-long.txt",
            .data = "MZ hello, a note that is long enough for 0x3C. " ++
                "MZ hello, a note that is long enough for 0x3C. " ++
                "MZ hello, a note that is long enough for 0x3C. ",
            .want = false,
        },
        .{
            .name = "elf.txt",
            .data = "\x7fELF but text, long enough for a header check of fifty-two bytes",
            .want = false,
        },
        .{ .name = "arch.txt", .data = "!<arch>\nnotes", .want = false },
        .{ .name = "Main.class", .data = &java, .want = false },
        .{ .name = "empty", .data = "", .want = false },
    };
    for (cases) |case| {
        try tmp.dir.writeFile(io, .{ .sub_path = case.name, .data = case.data });
        var path_buffer: [PATH_BYTES_MAX]u8 = undefined;
        const path = try std.mem.print(&path_buffer, "{s}/{s}", .{ dir, case.name });
        testing.expectEqual(case.want, try build_output(io, path)) catch |err| {
            std.debug.print("{s}: want {}\n", .{ case.name, case.want });
            return err;
        };
    }
}
