//! The user's private files: the consent stores (`<state>/trust.db`, `mcp.db`, `plugins.db`)
//! and the plugin packages. Before SQLite opens a store, the file and its folder must be the
//! user's and not links, and nobody else may write them. On POSIX a store is made with mode
//! 0600 and refused with any group or other access; on Windows the same holds through the
//! owner and the DACL (`private_windows.zig`).

const std = @import("std");
const builtin = @import("builtin");
const store = @import("store.zig");
const sqlite = @import("sqlite.zig");
const private_windows = @import("private_windows.zig");

const assert = std.debug.assert;
const IS_WINDOWS = builtin.os.tag == .windows;
const IS_LINUX = builtin.os.tag == .linux;

/// The consent stores.
pub const Consent = enum {
    trust,
    mcp,
    plugins,

    fn kind(consent: Consent) store.Kind {
        return switch (consent) {
            inline else => |tag| @field(store.Kind, @tagName(tag)),
        };
    }
};

pub const OpenError = store.OpenError || error{
    /// The file or its folder is a link, another user's, or open to others.
    Unsafe,
};

pub const OpenReadOnlyError = OpenError || error{FileNotFound};

/// Opens a consent store after the owner checks; a missing file is made private first.
pub fn open_consent(
    consent: Consent,
    path: [:0]const u8,
    refusal: *store.Refusal,
) OpenError!sqlite.Db {
    try ensure_private(path);
    return store.open(consent.kind(), path, .read_write, refusal);
}

/// Opens an existing consent store read-only after the owner checks, without creating or
/// writing the file or changing its journal mode. Returns `error.FileNotFound` when the store
/// or its folder does not exist, and `error.Unsafe` when either has an unsafe type, owner or
/// permissions.
pub fn open_consent_read_only(
    consent: Consent,
    path: [:0]const u8,
    refusal: *store.Refusal,
) OpenReadOnlyError!sqlite.Db {
    try check_existing_or_missing(path);
    return store.open_with_timeout(
        consent.kind(),
        path,
        .read_only,
        store.BUSY_TIMEOUT_MS,
        refusal,
    );
}

/// Checks `path` and its folder, and makes `path` private (mode 0600, or the user's DACL entry
/// only) when it is missing.
pub fn ensure_private(path: [:0]const u8) error{Unsafe}!void {
    const folder = std.fs.path.dirname(path) orelse ".";
    if (IS_WINDOWS) {
        return private_windows.check_or_create(folder, path) catch error.Unsafe;
    }
    const c = std.c;
    const uid = c.getuid();
    var folder_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const folder_z = std.mem.printSentinel(
        &folder_buffer,
        "{s}",
        .{folder},
        0,
    ) catch return error.Unsafe;
    const parent = meta_of(folder_z) orelse return error.Unsafe;
    if (parent.mode & c.S.IFMT != c.S.IFDIR or parent.uid != uid or
        parent.mode & 0o022 != 0) return error.Unsafe;
    if (meta_of(path)) |file| {
        if (file.mode & c.S.IFMT != c.S.IFREG or file.uid != uid or
            file.mode & 0o077 != 0) return error.Unsafe;
    } else {
        const fd = c.open(
            path,
            .{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true },
            @as(c.mode_t, 0o600),
        );
        if (fd < 0) return error.Unsafe;
        _ = c.close(fd);
    }
}

/// Check a consent file without creating it.
pub fn check_existing(path: [:0]const u8) error{Unsafe}!void {
    check_existing_or_missing(path) catch return error.Unsafe;
}

fn check_existing_or_missing(path: [:0]const u8) error{ FileNotFound, Unsafe }!void {
    const folder = std.fs.path.dirname(path) orelse ".";
    if (IS_WINDOWS) {
        return private_windows.check_existing(folder, path) catch |err| switch (err) {
            error.FileNotFound => error.FileNotFound,
            error.Unsafe, error.SystemResources, error.NameTooLong => error.Unsafe,
        };
    }
    const c = std.c;
    const uid = c.getuid();
    var folder_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const folder_z = std.mem.printSentinel(
        &folder_buffer,
        "{s}",
        .{folder},
        0,
    ) catch return error.Unsafe;
    const parent = try stat_of(folder_z);
    if (parent.mode & c.S.IFMT != c.S.IFDIR or parent.uid != uid or
        parent.mode & 0o022 != 0) return error.Unsafe;
    const file = try stat_of(path);
    if (file.mode & c.S.IFMT != c.S.IFREG or file.uid != uid or
        file.mode & 0o077 != 0) return error.Unsafe;
}

/// True when `path` is a folder, not a link, of this user and closed to group and others. POSIX
/// only.
pub fn own_closed_folder(path: [*:0]const u8) bool {
    comptime assert(!IS_WINDOWS);
    const meta = meta_of(path) orelse return false;
    return meta.mode & std.c.S.IFMT == std.c.S.IFDIR and meta.uid == std.c.getuid() and
        meta.mode & 0o077 == 0;
}

/// The most folders `safe_folders` walks up.
const FOLDER_LEVELS_MAX = 256;

/// The one folder policy of a consent store, on each read and each save: every folder from
/// `folder` (absolute) up to the file-system root is a folder, not a link, and not writable by
/// group or others; `folder` is the user's, and each folder above it is the user's or root's.
/// The check names paths and does not pin them: a folder that the same user renames after the
/// check is not detected. POSIX only.
pub fn safe_folders(folder: []const u8) bool {
    if (IS_WINDOWS) return false;
    if (!std.fs.path.isAbsolutePosix(folder)) return false;
    const uid = std.c.getuid();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    var current = folder;
    for (0..FOLDER_LEVELS_MAX) |level| {
        const path_z = std.mem.printSentinel(&buffer, "{s}", .{current}, 0) catch return false;
        const meta = meta_of(path_z) orelse return false;
        if (meta.mode & std.c.S.IFMT != std.c.S.IFDIR) return false;
        if (meta.mode & 0o022 != 0) return false;
        if (meta.uid != uid and (level == 0 or meta.uid != 0)) return false;
        current = std.fs.path.dirnamePosix(current) orelse return true;
    }
    return false;
}

/// Consent folders may be readable but not writable by other users.
pub fn safe_folder(path: [:0]const u8) bool {
    if (IS_WINDOWS) return false;
    const meta = meta_of(path) orelse return false;
    return meta.mode & std.c.S.IFMT == std.c.S.IFDIR and meta.uid == std.c.getuid() and
        meta.mode & 0o022 == 0;
}

pub fn safe_consent_file(path: [:0]const u8) bool {
    if (IS_WINDOWS) return false;
    const meta = meta_of(path) orelse return false;
    return meta.mode & std.c.S.IFMT == std.c.S.IFREG and meta.uid == std.c.getuid() and
        meta.links == 1 and meta.mode & 0o022 == 0;
}

const Meta = struct { mode: u32, uid: u32, links: u64 };

fn stat_of(path: [*:0]const u8) error{ FileNotFound, Unsafe }!Meta {
    const c = std.c;
    if (IS_LINUX) {
        const linux = std.os.linux;
        var status: linux.Statx = undefined;
        const mask: linux.STATX = .{ .TYPE = true, .MODE = true, .UID = true, .NLINK = true };
        const rc = c.statx(c.AT.FDCWD, path, linux.AT.SYMLINK_NOFOLLOW, mask, &status);
        if (rc != 0) return if (c.errno(rc) == .NOENT) error.FileNotFound else error.Unsafe;
        return .{ .mode = status.mode, .uid = status.uid, .links = status.nlink };
    }
    var status: c.Stat = undefined;
    const rc = c.fstatat(c.AT.FDCWD, path, &status, c.AT.SYMLINK_NOFOLLOW);
    if (rc != 0) return if (c.errno(rc) == .NOENT) error.FileNotFound else error.Unsafe;
    return .{ .mode = @intCast(status.mode), .uid = status.uid, .links = status.nlink };
}

fn meta_of(path: [*:0]const u8) ?Meta {
    return stat_of(path) catch null;
}

const testing = std.testing;

fn temp_path(buffer: []u8, tmp: *std.testing.TmpDir, name: []const u8) ![:0]const u8 {
    var real: [std.fs.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(testing.io, &real);
    return std.mem.printSentinel(buffer, "{s}/{s}", .{ real[0..length], name }, 0);
}

test "store private: each consent store is made for the user alone and opens again" {
    // skip: requires POSIX (not supported on Windows).
    if (IS_WINDOWS) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var refusal: store.Refusal = .{};
    for ([_]Consent{ .trust, .mcp, .plugins }) |consent| {
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const path = try temp_path(&buffer, &tmp, @tagName(consent));
        var db = try open_consent(consent, path, &refusal);
        db.close();
        try testing.expectEqual(@as(u32, 0o600), meta_of(path).?.mode & 0o777);
        var again = try open_consent(consent, path, &refusal);
        again.close();
    }
}

test "store private (Windows): each new consent store passes the owner and DACL checks; a folder is refused" {
    // skip: requires POSIX (not supported on Windows).
    if (!IS_WINDOWS) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var refusal: store.Refusal = .{};
    for ([_]Consent{ .trust, .mcp, .plugins }) |consent| {
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const path = try temp_path(&buffer, &tmp, @tagName(consent));
        var db = try open_consent(consent, path, &refusal);
        db.close();
        // Opened again: the checks still pass.
        var again = try open_consent(consent, path, &refusal);
        again.close();
    }
    try tmp.dir.createDir(testing.io, "folder", .default_dir);
    var folder_buffer: [std.fs.max_path_bytes]u8 = undefined;
    try testing.expectError(
        error.Unsafe,
        ensure_private(try temp_path(&folder_buffer, &tmp, "folder")),
    );
}

test "store private (Windows): read-only open checks existing stores and does not create" {
    // skip: requires Windows.
    if (!IS_WINDOWS) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var refusal: store.Refusal = .{};
    var missing_buf: [std.fs.max_path_bytes]u8 = undefined;
    const missing = try temp_path(&missing_buf, &tmp, "missing.db");
    try testing.expectError(
        error.FileNotFound,
        open_consent_read_only(.plugins, missing, &refusal),
    );
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "missing.db", .{}));
    var nested_buf: [std.fs.max_path_bytes]u8 = undefined;
    const nested = try temp_path(&nested_buf, &tmp, "no-such-folder/plugins.db");
    try testing.expectError(
        error.FileNotFound,
        open_consent_read_only(.plugins, nested, &refusal),
    );
    for ([_]Consent{ .trust, .mcp, .plugins }) |consent| {
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const path = try temp_path(&buffer, &tmp, @tagName(consent));
        var db = try open_consent(consent, path, &refusal);
        db.close();
        var reader = try open_consent_read_only(consent, path, &refusal);
        reader.close();
    }
    try tmp.dir.createDir(testing.io, "folder", .default_dir);
    var folder_buf: [std.fs.max_path_bytes]u8 = undefined;
    try testing.expectError(
        error.Unsafe,
        open_consent_read_only(.plugins, try temp_path(&folder_buf, &tmp, "folder"), &refusal),
    );
}

test "store private: a link, or a file open to others, is refused" {
    // skip: requires POSIX (not supported on Windows).
    if (IS_WINDOWS) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    var refusal: store.Refusal = .{};
    const open_path = try temp_path(&buffer, &tmp, "open.db");
    const fd = std.c.open(
        open_path,
        .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true },
        @as(std.c.mode_t, 0o644),
    );
    try testing.expect(fd >= 0);
    _ = std.c.close(fd);
    _ = std.c.chmod(open_path, 0o644);
    for ([_]Consent{ .trust, .mcp, .plugins }) |consent| {
        try testing.expectError(error.Unsafe, open_consent(consent, open_path, &refusal));
    }
    var link_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const link_path = try temp_path(&link_buffer, &tmp, "link.db");
    try testing.expectEqual(@as(c_int, 0), std.c.symlink(open_path, link_path));
    try testing.expectError(error.Unsafe, ensure_private(link_path));
}
