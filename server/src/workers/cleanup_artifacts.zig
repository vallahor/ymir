//! Build outputs never hold physical cleanup: `git worktree remove` takes ignored files with
//! the tree. Tracked changes, every untracked file and each ignored file that is not a build
//! output (nor an exact copy of the main checkout's file) are work, and they hold it.
//! The rule and the recognition of build outputs follow the Odin worker host at a0301b53d
//! (src/worker_host/cleanup_artifacts.odin:10-13, 46-61, 82-210), which this server must match.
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

/// One look at a tree. `tree` and `main` live for the call only.
const Scan = struct {
    tree: []const u8,
    /// The main checkout ("": none, so no copies).
    main: []const u8,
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
pub fn tree_work(io: Io, memory: []u8, tree: []const u8, out: []u8) Error!?[]const u8 {
    std.debug.assert(out.len >= HELD_BYTES_MAX);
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
    var scan: Scan = .{ .tree = tree, .main = main, .out = out[0..HELD_BYTES_MAX] };
    // The output is at most OUTPUT_BYTES_MAX bytes: the loop ends at its last record.
    var entries = std.mem.splitScalar(u8, status, 0);
    while (entries.next()) |entry| {
        if (entry.len == 0) continue;
        const rel = if (entry.len > 3 and entry[2] == ' ') entry[3..] else entry;
        if (std.mem.startsWith(u8, entry, "!! ")) {
            try scan_ignored(io, &scan, std.mem.trimEnd(u8, rel, "/"));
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
            if (build_output_name(rel, true)) return null;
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

/// The folder `name` at the root of `tree` is regenerable: its marker file is a regular file
/// at the tree root.
pub fn regenerable(io: Io, tree: []const u8, name: []const u8) Error!bool {
    for (REGENERABLE) |entry| {
        for (entry.dirs) |dir| {
            if (!eql(u8, dir, name)) continue;
            var path_buffer: [2 * PATH_BYTES_MAX]u8 = undefined;
            const marker = std.mem.print(&path_buffer, "{s}/{s}", .{ tree, entry.marker }) catch
                continue;
            const stat = try lstat(io, marker) orelse continue;
            if (stat.kind == .file) return true;
        }
    }
    return false;
}

/// Deletes the regenerable folders at the root of `tree` that git ignores whole (a folder
/// with tracked or untracked files in it is not one entry, so it stays). A folder that
/// cannot be deleted stays, and the check that follows holds the tree with its paths.
/// Runs on a pool thread: a deletion can take minutes. Null: git status failed.
pub fn delete_regenerable(io: Io, memory: []u8, tree: []const u8) Error!?u32 {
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
        if (!try regenerable(io, tree, name)) continue;
        var path_buffer: [2 * PATH_BYTES_MAX]u8 = undefined;
        const path = std.mem.print(&path_buffer, "{s}/{s}", .{ tree, name }) catch continue;
        // A link is not followed: only a real folder of the tree goes.
        const stat = try lstat(io, path) orelse continue;
        if (stat.kind != .directory) continue;
        Io.Dir.cwd().deleteTree(io, path) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => continue,
        };
        deleted += 1;
    }
    return deleted;
}

const testing = std.testing;
pub const TEST_OBJECT_BYTES = 72;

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

// reference: src/worker_host/cleanup_data_test.odin:33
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
