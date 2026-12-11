//! A client's path held inside the project folder. The text check refuses what leaves the root
//! by its words (an absolute path, a drive letter, a `..` part); the opens then go part by part
//! from the root's handle and never follow a symbolic link, at the last part or at a folder on the
//! way. So a link (or a folder swapped for one) never takes a read out of the project. A file
//! opens without blocking and must be a regular file: a FIFO never holds the caller's thread.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Io = std.Io;

/// How the platform reads path text: Windows takes `\` as a separator and `C:` as a drive.
pub const Platform = enum { posix, windows };

pub const NATIVE: Platform = if (builtin.os.tag == .windows) .windows else .posix;

/// The longest path and the most parts of one path.
pub const PATH_BYTES_MAX = 1024;
pub const PARTS_MAX = 128;

pub const TextError = error{ TooLong, Absolute, Drive, Parent, NulByte, TooDeep };

/// `Missing`: no entry has that name. `Skipped`: a part is a link or has the wrong kind (a file
/// for a folder, a folder for a file, a FIFO, a device). `Refused`: the entry is there but does
/// not open (no permission, a sharing violation, no handle left).
pub const OpenError = TextError || error{ Missing, Skipped, Refused, Canceled };

/// The parts of `path` (relative to the root; empty or `.` is the root) in `buffer`, without
/// empty and `.` parts; an error when the text could leave the root on `platform`.
pub fn parts_of(
    path: []const u8,
    platform: Platform,
    buffer: *[PARTS_MAX][]const u8,
) TextError![]const []const u8 {
    if (path.len > PATH_BYTES_MAX) return error.TooLong;
    if (std.mem.findScalar(u8, path, 0) != null) return error.NulByte;
    const separators: []const u8 = switch (platform) {
        .posix => "/",
        .windows => "/\\",
    };
    if (path.len > 0 and std.mem.findScalar(u8, separators, path[0]) != null) return error.Absolute;
    var count: u32 = 0;
    var parts = std.mem.splitAny(u8, path, separators);
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) return error.Parent;
        switch (platform) {
            .posix => {},
            // A colon names a drive (`C:`) or a stream (`a.txt:s`): never a plain part.
            .windows => if (std.mem.findScalar(u8, part, ':') != null) return error.Drive,
        }
        if (count == PARTS_MAX) return error.TooDeep;
        buffer[count] = part;
        count += 1;
    }
    return buffer[0..count];
}

/// An error when `path` could leave the root on this platform.
pub fn check_text(path: []const u8) TextError!void {
    var buffer: [PARTS_MAX][]const u8 = undefined;
    _ = try parts_of(path, NATIVE, &buffer);
}

/// The kind of `path` under `root` with no link followed: `.directory` for the root itself.
/// A link at any part is refused.
pub fn kind_of(io: Io, root: Io.Dir, path: []const u8) OpenError!Io.File.Kind {
    var buffer: [PARTS_MAX][]const u8 = undefined;
    const parts = try parts_of(path, NATIVE, &buffer);
    if (parts.len == 0) return .directory;
    const parent = try open_folders(io, root, parts[0 .. parts.len - 1]);
    defer parent.close(io);
    if (builtin.os.tag == .windows) return switch (try open_child(
        io,
        parent,
        parts[parts.len - 1],
    )) {
        .file => |file| blk: {
            file.close(io);
            break :blk .file;
        },
        .folder => |dir| blk: {
            dir.close(io);
            break :blk .directory;
        },
    };
    const kind = try kind_no_follow(io, parent, parts[parts.len - 1]);
    if (kind == .sym_link) return error.Skipped;
    return kind;
}

/// A path's last part as it opened: a regular file for reading or a folder.
pub const Opened = union(enum) {
    file: Io.File,
    folder: Io.Dir,
};

/// `path` under `root`, opened with no link followed at any part: a regular file for reading or
/// a folder (a new handle of the root itself for an empty path). The last part opens once on
/// POSIX: the kind of that handle decides, so a part swapped after a check is never read as
/// something else. The caller closes it.
pub fn open_entry(io: Io, root: Io.Dir, path: []const u8) OpenError!Opened {
    var buffer: [PARTS_MAX][]const u8 = undefined;
    const parts = try parts_of(path, NATIVE, &buffer);
    if (parts.len == 0) return .{ .folder = try open_folders(io, root, parts) };
    const parent = try open_folders(io, root, parts[0 .. parts.len - 1]);
    defer parent.close(io);
    return open_child(io, parent, parts[parts.len - 1]);
}

/// `name` (one part) in `dir`, opened as itself: a regular file for reading or a folder. On POSIX
/// it opens once and the kind of that handle decides. The caller closes it.
pub fn open_child(io: Io, parent: Io.Dir, name: []const u8) OpenError!Opened {
    assert(name.len > 0);
    switch (builtin.os.tag) {
        .windows => {
            if (open_folder(io, parent, name)) |folder| {
                return .{ .folder = folder };
            } else |err| switch (err) {
                // Not a folder: it may be a file.
                error.Skipped => {},
                else => |other| return other,
            }
            return .{ .file = try open_regular(io, parent, name) };
        },
        else => {
            const file = try open_nonblocking(parent, name);
            errdefer file.close(io);
            const stat = file.stat(io) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => return error.Refused,
            };
            switch (stat.kind) {
                .file => {
                    try set_blocking(file.handle);
                    return .{ .file = file };
                },
                // The same handle reads the folder: it is not opened again by its name.
                .directory => return .{ .folder = .{ .handle = file.handle } },
                else => return error.Skipped,
            }
        },
    }
}

/// The regular file `path` under `root`, opened for reading with no link followed at any part.
/// The caller closes it.
pub fn open_file(io: Io, root: Io.Dir, path: []const u8) OpenError!Io.File {
    var buffer: [PARTS_MAX][]const u8 = undefined;
    const parts = try parts_of(path, NATIVE, &buffer);
    if (parts.len == 0) return error.Refused;
    const parent = try open_folders(io, root, parts[0 .. parts.len - 1]);
    defer parent.close(io);
    return open_regular(io, parent, parts[parts.len - 1]);
}

/// A new handle of the folder `path` under `root`, opened part by part with no link followed;
/// a new handle of the root itself for an empty path. The caller closes it.
pub fn open_dir(io: Io, root: Io.Dir, path: []const u8) OpenError!Io.Dir {
    return open_dir_report(io, root, path, null);
}

pub fn open_dir_report(
    io: Io,
    root: Io.Dir,
    path: []const u8,
    cause: ?*?Io.Dir.OpenError,
) OpenError!Io.Dir {
    var buffer: [PARTS_MAX][]const u8 = undefined;
    const parts = try parts_of(path, NATIVE, &buffer);
    return open_folders_report(io, root, parts, cause);
}

/// Open a canonical absolute folder from its volume, with no linked component.
pub fn open_absolute_dir(io: Io, path: []const u8) OpenError!Io.Dir {
    if (path.len == 0 or path.len > PATH_BYTES_MAX) return error.Refused;
    const volume = switch (NATIVE) {
        .posix => std.fs.path.parsePathPosix(path).root,
        .windows => blk: {
            const parsed = std.fs.path.parsePathWindows(u8, path);
            switch (parsed.kind) {
                .drive_absolute, .unc_absolute => break :blk parsed.root,
                else => return error.Refused,
            }
        },
    };
    if (volume.len == 0) return error.Refused;
    const root = Io.Dir.openDirAbsolute(io, volume, .{ .follow_symlinks = false }) catch |err|
        return switch (err) {
            error.Canceled => error.Canceled,
            error.FileNotFound => error.Missing,
            else => error.Refused,
        };
    defer root.close(io);
    if (builtin.os.tag == .windows) try check_reparse(root.handle);
    return open_dir(io, root, path[volume.len..]);
}

/// The folder `name` (one part) in `dir`, not followed when it is a link. The caller closes it.
pub fn open_folder(io: Io, dir: Io.Dir, name: []const u8) OpenError!Io.Dir {
    return open_folder_report(io, dir, name, null);
}

fn open_folder_report(
    io: Io,
    dir: Io.Dir,
    name: []const u8,
    cause: ?*?Io.Dir.OpenError,
) OpenError!Io.Dir {
    assert(name.len > 0);
    const opened = dir.openDir(
        io,
        name,
        .{ .follow_symlinks = false, .iterate = true },
    ) catch |err| {
        if (cause) |out| out.* = err;
        return switch (err) {
            error.Canceled => error.Canceled,
            error.FileNotFound => error.Missing,
            error.NotDir, error.SymLinkLoop => error.Skipped,
            else => error.Refused,
        };
    };
    errdefer opened.close(io);
    // Windows file kinds do not distinguish all reparse points, such as junctions.
    if (builtin.os.tag == .windows) try check_reparse(opened.handle);
    const stat = opened.stat(io) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return error.Refused,
    };
    if (stat.kind != .directory) return error.Skipped;
    return opened;
}

/// Opens any regular file at `path` (relative to `dir`, including `..` or absolute paths,
/// following symlinks) without blocking on a FIFO or device. Refuses non-regular files.
pub fn open_regular_path(io: Io, dir: Io.Dir, path: []const u8) OpenError!Io.File {
    if (path.len == 0) return error.Missing;
    if (std.mem.findScalar(u8, path, 0) != null) return error.NulByte;
    const file = switch (builtin.os.tag) {
        .windows => dir.openFile(io, path, .{}) catch |err| return switch (err) {
            error.Canceled => error.Canceled,
            error.FileNotFound, error.NotDir => error.Missing,
            error.IsDir => error.Skipped,
            else => error.Refused,
        },
        else => try open_path_nonblocking(dir, path),
    };
    errdefer file.close(io);
    const stat = file.stat(io) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return error.Refused,
    };
    if (stat.kind != .file) return error.Skipped;
    switch (builtin.os.tag) {
        .windows => {},
        else => try set_blocking(file.handle),
    }
    return file;
}

/// Opens any regular file or directory at `path` (relative to `dir`, including `..` or absolute
/// paths, following symlinks) without blocking on a FIFO or device.
pub fn open_entry_path(io: Io, dir: Io.Dir, path: []const u8) OpenError!Opened {
    if (std.mem.findScalar(u8, path, 0) != null) return error.NulByte;
    const target = if (path.len == 0) "." else path;
    switch (builtin.os.tag) {
        .windows => {
            if (dir.openDir(io, target, .{ .iterate = true })) |folder| {
                return .{ .folder = folder };
            } else |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.FileNotFound => return error.Missing,
                error.NotDir => {},
                else => return error.Refused,
            }
            return .{ .file = try open_regular_path(io, dir, target) };
        },
        else => {
            const file = try open_path_nonblocking(dir, target);
            errdefer file.close(io);
            const stat = file.stat(io) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => return error.Refused,
            };
            switch (stat.kind) {
                .file => {
                    try set_blocking(file.handle);
                    return .{ .file = file };
                },
                .directory => return .{ .folder = .{ .handle = file.handle } },
                else => return error.Skipped,
            }
        },
    }
}

fn open_path_nonblocking(dir: Io.Dir, path: []const u8) OpenError!Io.File {
    const c = std.c;
    const path_z = std.posix.toPosixPath(path) catch return error.Refused;
    const flags: c.O = .{ .CLOEXEC = true, .NONBLOCK = true };
    const fd = c.openat(dir.handle, &path_z, flags);
    if (fd < 0) return switch (c.errno(fd)) {
        .NOENT, .NOTDIR => error.Missing,
        .LOOP, .MLINK => error.Skipped,
        else => error.Refused,
    };
    return .{ .handle = fd, .flags = .{ .nonblocking = true } };
}

/// The regular file `name` (one part) in `dir`, opened for reading, not followed when it is a
/// link. On POSIX the open does not block (a FIFO swapped in after any check opens at once), the
/// handle's own kind is checked, and then the handle blocks again for the reads. On Windows the
/// open is tried once (see `open_windows`).
pub fn open_regular(io: Io, dir: Io.Dir, name: []const u8) OpenError!Io.File {
    assert(name.len > 0);
    const file = switch (builtin.os.tag) {
        .windows => try open_windows(dir, name),
        else => try open_nonblocking(dir, name),
    };
    errdefer file.close(io);
    if (builtin.os.tag == .windows) try check_reparse(file.handle);
    const stat = file.stat(io) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return error.Refused,
    };
    if (stat.kind != .file) return error.Skipped;
    switch (builtin.os.tag) {
        .windows => {},
        else => try set_blocking(file.handle),
    }
    return file;
}

/// `name` in `dir` opened with O_NOFOLLOW and O_NONBLOCK: a link is refused, a FIFO opens at
/// once.
fn open_nonblocking(dir: Io.Dir, name: []const u8) OpenError!Io.File {
    const c = std.c;
    const name_z = std.posix.toPosixPath(name) catch return error.Refused;
    const flags: c.O = .{ .CLOEXEC = true, .NOFOLLOW = true, .NONBLOCK = true };
    const fd = c.openat(dir.handle, &name_z, flags);
    if (fd < 0) return switch (c.errno(fd)) {
        .NOENT => error.Missing,
        // A link at the name: ELOOP, or EMLINK on FreeBSD.
        .LOOP, .MLINK, .NOTDIR => error.Skipped,
        else => error.Refused,
    };
    return .{ .handle = fd, .flags = .{ .nonblocking = true } };
}

/// `name` in `dir` opened for reading as itself: a link is not followed. One try: a sharing
/// violation refuses the file at once, where the std open sleeps and tries again, so the open
/// never holds a search past its deadline.
fn open_windows(dir: Io.Dir, name: []const u8) OpenError!Io.File {
    const windows = std.os.windows;
    if (name.len > PATH_BYTES_MAX) return error.Refused;
    var name_buffer: [PATH_BYTES_MAX]u16 = undefined;
    const length = std.unicode.wtf8ToWtf16Le(&name_buffer, name) catch return error.Refused;
    var handle: windows.HANDLE = undefined;
    var io_status: windows.IO_STATUS_BLOCK = undefined;
    const status = windows.ntdll.NtCreateFile(
        &handle,
        .{ .STANDARD = .{ .SYNCHRONIZE = true }, .GENERIC = .{ .READ = true } },
        &.{
            .RootDirectory = dir.handle,
            .ObjectName = @constCast(&windows.UNICODE_STRING.init(name_buffer[0..length])),
        },
        &io_status,
        null,
        .{ .NORMAL = true },
        .VALID_FLAGS,
        .OPEN,
        .{ .IO = .SYNCHRONOUS_NONALERT, .NON_DIRECTORY_FILE = true, .OPEN_REPARSE_POINT = true },
        null,
        0,
    );
    return switch (status) {
        .SUCCESS => .{ .handle = handle, .flags = .{ .nonblocking = false } },
        .OBJECT_NAME_NOT_FOUND, .OBJECT_PATH_NOT_FOUND => error.Missing,
        .FILE_IS_A_DIRECTORY => error.Skipped,
        else => error.Refused,
    };
}

/// Check the opened handle, not a path that could now name a different entry.
fn check_reparse(handle: std.os.windows.HANDLE) OpenError!void {
    const windows = std.os.windows;
    var status: windows.IO_STATUS_BLOCK = undefined;
    var info: windows.FILE.BASIC_INFORMATION = undefined;
    switch (windows.ntdll.NtQueryInformationFile(handle, &status, &info, @sizeOf(
        windows.FILE.BASIC_INFORMATION,
    ), .Basic)) {
        .SUCCESS => if (info.FileAttributes.REPARSE_POINT) return error.Skipped,
        .CANCELLED => return error.Canceled,
        else => return error.Refused,
    }
}

/// Clears O_NONBLOCK on a regular file's handle.
fn set_blocking(fd: Io.File.Handle) OpenError!void {
    const c = std.c;
    const status_flags = c.fcntl(fd, c.F.GETFL);
    if (status_flags < 0) return error.Refused;
    const nonblock: c_int = @bitCast(@as(u32, @bitCast(c.O{ .NONBLOCK = true })));
    if (c.fcntl(fd, c.F.SETFL, status_flags & ~nonblock) < 0) return error.Refused;
}

/// A new handle of the folder `parts` under `root`, opened part by part with no link followed.
fn open_folders(io: Io, root: Io.Dir, parts: []const []const u8) OpenError!Io.Dir {
    return open_folders_report(io, root, parts, null);
}

/// Preserve the first open failure for callers that report it. Use the same confined walk.
fn open_folders_report(
    io: Io,
    root: Io.Dir,
    parts: []const []const u8,
    cause: ?*?Io.Dir.OpenError,
) OpenError!Io.Dir {
    assert(parts.len <= PARTS_MAX);
    var dir = try open_folder_report(io, root, ".", cause);
    for (parts) |part| {
        const next = open_folder_report(io, dir, part, cause) catch |err| {
            dir.close(io);
            return err;
        };
        dir.close(io);
        dir = next;
    }
    return dir;
}

/// The kind of `name` in `dir`; a link is `.sym_link`, never its target's kind.
fn kind_no_follow(io: Io, dir: Io.Dir, name: []const u8) OpenError!Io.File.Kind {
    const stat = dir.statFile(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        error.FileNotFound => return error.Missing,
        else => return error.Refused,
    };
    return stat.kind;
}

const testing = std.testing;

test "search confine: the text check per platform: separators, drives, .. and the limits" {
    var buffer: [PARTS_MAX][]const u8 = undefined;
    const parts = try parts_of("src//./a.zig", .posix, &buffer);
    try testing.expectEqual(2, parts.len);
    try testing.expectEqualStrings("a.zig", parts[1]);
    try testing.expectEqual(0, (try parts_of("", .posix, &buffer)).len);
    try testing.expectEqual(0, (try parts_of(".", .windows, &buffer)).len);
    try testing.expectError(error.Absolute, parts_of("/etc/passwd", .posix, &buffer));
    try testing.expectError(error.Absolute, parts_of("\\x", .windows, &buffer));
    try testing.expectError(error.Absolute, parts_of("\\\\server\\share", .windows, &buffer));
    try testing.expectError(error.Parent, parts_of("src/../../x", .posix, &buffer));
    try testing.expectError(error.Parent, parts_of("src\\..\\x", .windows, &buffer));
    // On POSIX a backslash is a byte of a name, so `..\x` is one part, not a parent.
    try testing.expectEqual(1, (try parts_of("..\\x", .posix, &buffer)).len);
    try testing.expectError(error.Drive, parts_of("C:\\x", .windows, &buffer));
    try testing.expectError(error.Drive, parts_of("C:x", .windows, &buffer));
    try testing.expectError(error.Drive, parts_of("a.txt:stream", .windows, &buffer));
    try testing.expectEqual(1, (try parts_of("a:b", .posix, &buffer)).len);
    try testing.expectError(error.NulByte, parts_of("a\x00b", .posix, &buffer));
    var long: [PATH_BYTES_MAX + 1]u8 = @splat('a');
    try testing.expectError(error.TooLong, parts_of(&long, .posix, &buffer));
    var deep: [2 * PARTS_MAX + 1]u8 = @splat('/');
    for (0..PARTS_MAX + 1) |index| deep[2 * index] = 'a';
    try testing.expectError(error.TooDeep, parts_of(&deep, .posix, &buffer));
}

test "search confine: a link to a file outside and a linked folder on the way are refused" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "project/src");
    try tmp.dir.createDirPath(io, "outside");
    try tmp.dir.writeFile(
        io,
        .{ .sub_path = "outside/secret.zig", .data = "fn secret() void {}\n" },
    );
    try tmp.dir.writeFile(io, .{ .sub_path = "project/src/a.zig", .data = "fn a() void {}\n" });
    try tmp.dir.symLink(io, "../outside/secret.zig", "project/link.zig", .{});
    try tmp.dir.symLink(io, "../outside", "project/linked", .{ .is_directory = true });
    var root = try tmp.dir.openDir(io, "project", .{});
    defer root.close(io);

    const file = try open_file(io, root, "src/a.zig");
    file.close(io);
    try testing.expectEqual(Io.File.Kind.directory, try kind_of(io, root, "src"));
    try testing.expectEqual(Io.File.Kind.directory, try kind_of(io, root, ""));
    try testing.expectError(error.Skipped, open_file(io, root, "link.zig"));
    try testing.expectError(error.Skipped, kind_of(io, root, "link.zig"));
    try testing.expectError(error.Skipped, open_file(io, root, "linked/secret.zig"));
    try testing.expectError(error.Skipped, kind_of(io, root, "linked"));
    try testing.expectError(error.Skipped, open_file(io, root, "src"));
    try testing.expectError(error.Missing, open_file(io, root, "gone.zig"));
    try testing.expectError(error.Missing, open_dir(io, root, "gone"));
    try testing.expectError(error.Parent, open_file(io, root, "../outside/secret.zig"));
    try testing.expectError(error.Skipped, open_dir(io, root, "linked"));
    var src = try open_dir(io, root, "src");
    src.close(io);
    // One open of the last part: its handle's kind says a file or a folder.
    const entry_file = try open_entry(io, root, "src/a.zig");
    try testing.expect(entry_file == .file);
    entry_file.file.close(io);
    const entry_folder = try open_entry(io, root, "src");
    try testing.expect(entry_folder == .folder);
    entry_folder.folder.close(io);
    try testing.expectError(error.Skipped, open_entry(io, root, "link.zig"));
    try testing.expectError(error.Skipped, open_entry(io, root, "linked"));
    try testing.expectError(error.Skipped, open_entry(io, root, "linked/secret.zig"));
    try testing.expectError(error.Missing, open_entry(io, root, "gone.zig"));
    // A file there that does not open is refused, not missing.
    if (std.c.geteuid() != 0) {
        const locked = try root.createFile(io, "locked.zig", .{});
        defer locked.close(io);
        try testing.expectEqual(0, std.c.fchmod(locked.handle, 0));
        try testing.expectError(error.Refused, open_file(io, root, "locked.zig"));
        try testing.expectError(error.Refused, open_entry(io, root, "locked.zig"));
    }
}

extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;

test "search confine: a FIFO is refused at once, never opened for a blocking read" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(io, &path_buffer);
    var full_buffer: [Io.Dir.max_path_bytes + 16]u8 = undefined;
    const full = try std.mem.print(&full_buffer, "{s}/pipe.zig", .{path_buffer[0..length]});
    const fifo = try std.posix.toPosixPath(full);
    try testing.expectEqual(0, mkfifo(&fifo, 0o600));
    // No writer opens the FIFO: a blocking open would hold this thread forever.
    try testing.expectError(error.Skipped, open_file(io, tmp.dir, "pipe.zig"));
    try testing.expectError(error.Skipped, open_entry(io, tmp.dir, "pipe.zig"));
    try testing.expectEqual(Io.File.Kind.named_pipe, try kind_of(io, tmp.dir, "pipe.zig"));
}
