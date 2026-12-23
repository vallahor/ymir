//! Policy-bound file write target: an open directory handle of the checked real parent (or
//! deepest existing real ancestor plus relative folders to create) and the leaf file name.
//!
//! Resolution opens the directory handle before the caller checks policy rules, removing the
//! TOCTOU window between resolution, admission and write. All writes and old-content reads go
//! through this handle with no link following (`O_NOFOLLOW` on POSIX, `OPEN_REPARSE_POINT` and
//! `FILE_ATTRIBUTE_REPARSE_POINT` checks on Windows) and replace the leaf atomically via an
//! exclusive temp file in the same directory handle and `renameat` / `FileRenameInformation`.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// Maximum symbolic link hops followed when resolving a path or its leaf target.
pub const LINK_HOPS_MAX: u32 = 8;
/// Maximum total component steps during path resolution.
pub const PATH_STEPS_MAX: u32 = 256;
/// Maximum path components held on the stack.
pub const PARTS_MAX: u32 = 128;
/// Maximum UTF-8 bytes of a single leaf name converted for Windows NT calls.
const LEAF_BYTES_MAX: usize = 1024;
/// Maximum exclusive temp file creation retries on name collision.
pub const TEMP_ATTEMPTS_MAX: u32 = 16;
/// Maximum EINTR retries on a raw POSIX openat syscall.
const INTR_RETRIES_MAX: u32 = 16;
/// Maximum directory entries scanned when resolving an existing leaf's on-disk name.
const DIR_SCAN_ENTRIES_MAX: u32 = 262_144;

/// Errors when opening or preparing the parent directory handle for a write.
pub const ParentError = error{
    SymLinkParent,
    NotDir,
    FileNotFound,
    AccessDenied,
    PermissionDenied,
    NoSpaceLeft,
    ReadOnlyFileSystem,
    NameTooLong,
    BadPathName,
    SystemResources,
    ProcessFdQuotaExceeded,
    SystemFdQuotaExceeded,
    Canceled,
    Unexpected,
};

/// Errors when opening the leaf for reading without following links.
pub const OpenReadError = error{
    SymLinkLeaf,
    NotRegularFile,
    FileNotFound,
    IsDir,
    NotDir,
    AccessDenied,
    PermissionDenied,
    NameTooLong,
    BadPathName,
    SystemResources,
    ProcessFdQuotaExceeded,
    SystemFdQuotaExceeded,
    Canceled,
    Unexpected,
};

/// Errors when atomically creating or replacing the leaf through the bound parent handle.
pub const WriteError = ParentError || error{
    SymLinkLeaf,
    NotRegularFile,
    IsDir,
    TempFileFailed,
    FileTooBig,
    InputOutput,
    BrokenPipe,
    DiskQuota,
    FileBusy,
    DeviceBusy,
    LinkQuotaExceeded,
    CrossDevice,
    PipeBusy,
};

/// Whether a native write must carry a policy-bound `WriteTarget`.
pub const BoundMode = enum {
    /// No policy gate ran: the harness may open an unbound target directly.
    optional,
    /// The policy is on: a missing `WriteTarget` is refused instead of reopened by name, so a
    /// link swapped in after the check cannot redirect the write (TOCTOU).
    required,
};
/// Errors when opening a target directly from an absolute path.
pub const UnboundError = ParentError || error{
    OutOfMemory,
    UnresolvedLink,
    CannotBind,
    IsDir,
};

/// A policy-checked destination for a native file write or edit.
///
/// Ownership: the caller that received `WriteTarget` from `resolve` or `open` owns `base_dir`
/// and must close it via `deinit(io)`. Slices (`missing_dirs`, `leaf`, `real_path`) live in the
/// arena passed to `resolve`/`open` or `dupe_paths`.
pub const WriteTarget = struct {
    /// Open handle of the real parent directory, or deepest existing real ancestor when
    /// `missing_dirs` is non-empty.
    base_dir: Io.Dir,
    /// Relative sub-directories (separated by `/`) to create under `base_dir`; empty when
    /// `base_dir` is already the real parent.
    missing_dirs: []const u8,
    /// Single file name inside the real parent (no separators, not `.` or `..`, no NUL).
    leaf: []const u8,
    /// Canonical absolute path checked by policy.
    real_path: []const u8,

    /// Closes the owned directory handle and invalidates the struct.
    pub fn deinit(target: *WriteTarget, io: Io) void {
        target.base_dir.close(io);
        target.* = undefined;
    }

    /// Copies the path slices into `arena`, keeping the same `base_dir` handle.
    pub fn dupe_paths(target: WriteTarget, arena: Allocator) Allocator.Error!WriteTarget {
        assert(target.leaf.len > 0);
        return .{
            .base_dir = target.base_dir,
            .missing_dirs = if (target.missing_dirs.len == 0)
                ""
            else
                try arena.dupe(u8, target.missing_dirs),
            .leaf = try arena.dupe(u8, target.leaf),
            .real_path = try arena.dupe(u8, target.real_path),
        };
    }

    /// Ensures all `missing_dirs` exist under `base_dir` without following symlinks and returns
    /// the real parent handle. Caller must call `deinit(io)` on the returned `PreparedParent`.
    pub fn prepare_write(target: *const WriteTarget, io: Io) ParentError!PreparedParent {
        assert(target.leaf.len > 0);
        if (target.missing_dirs.len == 0) {
            return .{ .dir = target.base_dir, .owned = false };
        }
        const dir = try create_and_open_dirs(io, target.base_dir, target.missing_dirs);
        return .{ .dir = dir, .owned = true };
    }

    /// Opens the leaf for reading without following symlinks. Fails with `FileNotFound` when
    /// `missing_dirs` is non-empty (does not create directories).
    pub fn open_read_nofollow(target: *const WriteTarget, io: Io) OpenReadError!OpenedFile {
        assert(target.leaf.len > 0);
        if (target.missing_dirs.len > 0) return error.FileNotFound;
        return open_read_nofollow_in(io, target.base_dir, target.leaf);
    }

    /// Creates missing parent folders safely (no link following) and atomically writes `data`
    /// to `leaf` inside the bound parent directory handle.
    pub fn write_atomic(target: *const WriteTarget, io: Io, data: []const u8) WriteError!void {
        assert(target.leaf.len > 0);
        var parent = try target.prepare_write(io);
        defer parent.deinit(io);
        return write_atomic_in(io, parent.dir, target.leaf, data);
    }
};

/// An existing regular file opened with no link following, plus its stat from the open handle.
pub const OpenedFile = struct {
    file: Io.File,
    stat: Io.File.Stat,
};

/// A materialized real parent handle; `deinit` closes it only when it was newly opened.
pub const PreparedParent = struct {
    dir: Io.Dir,
    owned: bool,

    pub fn deinit(parent: *PreparedParent, io: Io) void {
        if (parent.owned) parent.dir.close(io);
        parent.* = undefined;
    }
};

pub const ResolveOptions = struct {
    /// Keep `base_dir` open and return `WriteTarget` inside `BoundInfo.target`.
    keep_handle: bool = false,
};

pub const BoundInfo = struct {
    /// Canonical absolute path taken from the opened handle.
    real_path: []const u8,
    /// Present when `keep_handle` is true.
    target: ?WriteTarget = null,
};

pub const Resolved = union(enum) {
    bound: BoundInfo,
    /// Path is a volume root (or a link resolving to a volume root), not a writable file.
    is_dir: []const u8,
    /// Path is empty, relative, contains a NUL byte, or has an invalid volume prefix.
    bad_path,
    /// Path has more than `PARTS_MAX` components.
    path_too_deep,
    /// Symlink loop or chain longer than `LINK_HOPS_MAX`.
    unresolved_link,
    /// Could not open the volume root or query the real path of the opened directory handle.
    cannot_bind,
};

/// Resolves `path` for a native write by walking from the volume root with open directory
/// handles and querying the kernel real path of the opened handle before constructing
/// `real_path`. Leaf symlinks are followed (up to `LINK_HOPS_MAX`) so the returned handle binds
/// the real target's parent directory. When `options.keep_handle` is true, ownership of
/// `bound.target.?.base_dir` transfers to the caller.
pub fn resolve(
    arena: Allocator,
    io: Io,
    path: []const u8,
    options: ResolveOptions,
) Allocator.Error!Resolved {
    if (path.len == 0 or !std.fs.path.isAbsolute(path)) return .bad_path;
    const parsed = parse_absolute(arena, path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.BadPathName => return .bad_path,
        error.NameTooLong => return .path_too_deep,
    };
    if (parsed.parts.len == 0) return .{ .is_dir = parsed.volume };
    var walked = try walk_parent(arena, io, parsed.volume, parsed.parts, 0, options.keep_handle);
    switch (walked) {
        .unresolved_link => return .unresolved_link,
        .cannot_bind => return .cannot_bind,
        .is_dir => |vol| return .{ .is_dir = vol },
        .done => |*info| {
            errdefer if (info.dir) |dir| dir.close(io);
            const target_real = try build_path_from_base(
                arena,
                info.base_real,
                info.missing,
                info.leaf,
            );
            const missing_joined = if (info.missing.len == 0)
                ""
            else
                try std.mem.join(arena, "/", info.missing);
            const target: ?WriteTarget = if (info.dir) |dir| .{
                .base_dir = dir,
                .missing_dirs = missing_joined,
                .leaf = info.leaf,
                .real_path = target_real,
            } else null;
            return .{ .bound = .{
                .real_path = target_real,
                .target = target,
            } };
        },
    }
}

/// Opens an unbound `WriteTarget` directly from an absolute path (for callers running without
/// a policy gate). Refuses unresolved link chains, bad paths and root paths.
pub fn open(arena: Allocator, io: Io, path: []const u8) UnboundError!WriteTarget {
    if (path.len == 0 or !std.fs.path.isAbsolute(path)) return error.BadPathName;
    const resolved = try resolve(arena, io, path, .{ .keep_handle = true });
    return switch (resolved) {
        .unresolved_link => error.UnresolvedLink,
        .cannot_bind => error.CannotBind,
        .is_dir => error.IsDir,
        .bad_path => error.BadPathName,
        .path_too_deep => error.NameTooLong,
        .bound => |info| info.target.?,
    };
}

/// Opens `leaf` inside `parent_dir` for reading without following symlinks or blocking on FIFOs.
pub fn open_read_nofollow_in(
    io: Io,
    parent_dir: Io.Dir,
    leaf: []const u8,
) OpenReadError!OpenedFile {
    assert(leaf.len > 0);
    if (!valid_leaf(leaf)) return error.BadPathName;
    const file = switch (builtin.os.tag) {
        .windows => try open_read_windows(parent_dir, leaf),
        else => try open_read_posix(parent_dir, leaf),
    };
    errdefer file.close(io);
    if (builtin.os.tag == .windows) try check_reparse_read(file.handle);
    const stat = file.stat(io) catch |err| return map_stat_read_err(err);
    switch (stat.kind) {
        .file => {},
        .directory => return error.IsDir,
        .sym_link => return error.SymLinkLeaf,
        else => return error.NotRegularFile,
    }
    if (builtin.os.tag != .windows) try set_blocking(file.handle);
    return .{ .file = file, .stat = stat };
}

/// Stats `leaf` inside `parent_dir` without following symlinks. Returns `null` when absent.
pub fn stat_leaf_nofollow(
    io: Io,
    parent_dir: Io.Dir,
    leaf: []const u8,
) OpenReadError!?Io.File.Stat {
    assert(leaf.len > 0);
    if (!valid_leaf(leaf)) return error.BadPathName;
    if (builtin.os.tag == .windows) {
        const file = open_read_windows(parent_dir, leaf) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => |other| return other,
        };
        defer file.close(io);
        try check_reparse_read(file.handle);
        const stat = file.stat(io) catch |err| return map_stat_read_err(err);
        return switch (stat.kind) {
            .file => stat,
            .directory => error.IsDir,
            .sym_link => error.SymLinkLeaf,
            else => error.NotRegularFile,
        };
    }
    const stat = parent_dir.statFile(io, leaf, .{ .follow_symlinks = false }) catch |err| {
        return switch (err) {
            error.FileNotFound => null,
            error.Canceled => error.Canceled,
            error.AccessDenied => error.AccessDenied,
            error.PermissionDenied => error.PermissionDenied,
            error.NotDir => error.NotDir,
            error.NameTooLong => error.NameTooLong,
            error.BadPathName => error.BadPathName,
            error.SystemResources => error.SystemResources,
            error.SymLinkLoop => error.SymLinkLeaf,
            else => error.Unexpected,
        };
    };
    return switch (stat.kind) {
        .file => stat,
        .directory => error.IsDir,
        .sym_link => error.SymLinkLeaf,
        else => error.NotRegularFile,
    };
}

/// Atomically writes `data` to `leaf` inside `parent_dir` with no link following, preserving
/// the existing file's POSIX mode bits when replacing an existing regular file.
pub fn write_atomic_in(
    io: Io,
    parent_dir: Io.Dir,
    leaf: []const u8,
    data: []const u8,
) WriteError!void {
    var pending = try PendingWrite.init(io, parent_dir, leaf);
    defer pending.deinit(io);
    pending.file.writeStreamingAll(io, data) catch |err| return map_stream_write_err(err);
    return pending.commit(io);
}

/// Gives `to` the owner and the group of `from`. False: the system refuses it.
pub fn keep_owner(from: Io.File, to: Io.File) bool {
    if (builtin.os.tag == .windows) return true;
    const old = owner_of(from) orelse return false;
    const new = owner_of(to) orelse return false;
    if (std.meta.eql(old, new)) return true;
    return std.c.fchown(to.handle, old.uid, old.gid) == 0;
}

const Owner = struct { uid: std.c.uid_t, gid: std.c.gid_t };

fn owner_of(file: Io.File) ?Owner {
    if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        var st: linux.Statx = undefined;
        const mask: linux.STATX = .{ .UID = true, .GID = true };
        if (std.c.statx(file.handle, "", linux.AT.EMPTY_PATH, mask, &st) != 0) return null;
        return .{ .uid = st.uid, .gid = st.gid };
    }
    var st: std.c.Stat = undefined;
    if (std.c.fstat(file.handle, &st) != 0) return null;
    return .{ .uid = st.uid, .gid = st.gid };
}

/// An atomic write whose bytes the caller puts in `file`: a temp file beside the leaf, which
/// `commit` renames over it. `deinit` removes the temp file of a write with no commit.
pub const PendingWrite = struct {
    parent_dir: Io.Dir,
    leaf: []const u8,
    file: Io.File,
    /// The mode of the file that the write replaces.
    permissions: ?Io.File.Permissions,
    token: u64,
    is_open: bool = true,
    is_live: bool = true,

    const NAME_BYTES = ".ymir-tmp-".len + 16;

    fn name(token: u64, buffer: *[NAME_BYTES]u8) []const u8 {
        return std.fmt.bufPrint(buffer, ".ymir-tmp-{x:0>16}", .{token}) catch unreachable;
    }

    pub fn init(io: Io, parent_dir: Io.Dir, leaf: []const u8) WriteError!PendingWrite {
        assert(leaf.len > 0);
        if (!valid_leaf(leaf)) return error.BadPathName;
        const before = stat_leaf_nofollow(io, parent_dir, leaf) catch |err|
            return map_read_to_write(err);
        const existing_perms: ?Io.File.Permissions = if (before) |st| st.permissions else null;
        const create_perms: Io.File.Permissions = if (builtin.os.tag != .windows and
            existing_perms != null)
            .fromMode(0o600)
        else
            .default_file;
        for (0..TEMP_ATTEMPTS_MAX) |_| {
            var rand_bytes: [8]u8 = undefined;
            io.random(&rand_bytes);
            const token = std.mem.readInt(u64, &rand_bytes, .little);
            var buffer: [NAME_BYTES]u8 = undefined;
            const file = parent_dir.createFile(io, name(token, &buffer), .{
                .exclusive = true,
                .truncate = true,
                .permissions = create_perms,
            }) catch |err| switch (err) {
                error.PathAlreadyExists => continue,
                else => |other| return map_create_err(other),
            };
            return .{
                .parent_dir = parent_dir,
                .leaf = leaf,
                .file = file,
                .permissions = existing_perms,
                .token = token,
            };
        }
        return error.TempFileFailed;
    }

    pub fn deinit(pending: *PendingWrite, io: Io) void {
        if (pending.is_open) pending.file.close(io);
        if (pending.is_live) {
            var buffer: [NAME_BYTES]u8 = undefined;
            pending.parent_dir.deleteFile(io, name(pending.token, &buffer)) catch |err| {
                std.log.warn("write_target: temp file cleanup failed: {t}", .{err});
            };
        }
        pending.* = undefined;
    }

    pub fn commit(pending: *PendingWrite, io: Io) WriteError!void {
        assert(pending.is_open and pending.is_live);
        if (builtin.os.tag != .windows) {
            if (pending.permissions) |perms| {
                // Apply the prior file's exact mode on the temp fd so umask does not strip bits.
                pending.file.setPermissions(io, perms) catch |err| return map_perms_err(err);
            }
        }
        pending.file.close(io);
        pending.is_open = false;

        // Re-check right before rename so a link placed during the write is refused untouched.
        _ = stat_leaf_nofollow(io, pending.parent_dir, pending.leaf) catch |err|
            return map_read_to_write(err);

        var buffer: [NAME_BYTES]u8 = undefined;
        const tmp_name = name(pending.token, &buffer);
        pending.parent_dir.rename(tmp_name, pending.parent_dir, pending.leaf, io) catch |err|
            return map_rename_err(err);
        errdefer comptime unreachable;
        pending.is_live = false;
    }
};

// --- Path parsing and step-by-step directory walking --------------------------------------------

const ParsedPath = struct {
    volume: []const u8,
    parts: []const []const u8,
};

fn parse_absolute(
    arena: Allocator,
    path: []const u8,
) (Allocator.Error || error{ BadPathName, NameTooLong })!ParsedPath {
    if (std.mem.findScalar(u8, path, 0) != null) return error.BadPathName;
    const volume = switch (builtin.os.tag) {
        .windows => blk: {
            const parsed = std.fs.path.parsePathWindows(u8, path);
            switch (parsed.kind) {
                .drive_absolute, .unc_absolute => break :blk parsed.root,
                else => return error.BadPathName,
            }
        },
        else => std.fs.path.parsePathPosix(path).root,
    };
    if (volume.len == 0) return error.BadPathName;
    const rest = path[volume.len..];
    var list: std.ArrayList([]const u8) = .empty;
    const seps: []const u8 = if (builtin.os.tag == .windows) "/\\" else "/";
    var it = std.mem.tokenizeAny(u8, rest, seps);
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            _ = list.pop();
            continue;
        }
        if (list.items.len >= PARTS_MAX) return error.NameTooLong;
        try list.append(arena, part);
    }
    return .{ .volume = volume, .parts = list.items };
}

const WalkOutcome = union(enum) {
    done: struct {
        dir: ?Io.Dir,
        base_real: []const u8,
        missing: []const []const u8,
        leaf: []const u8,
    },
    is_dir: []const u8,
    unresolved_link,
    cannot_bind,
};

const FolderStep = union(enum) {
    opened: Io.Dir,
    sym_link,
    missing,
    not_dir,
    other_err,
};

const LeafName = union(enum) {
    name: []const u8,
    sym_link,
    cannot_bind,
};

fn walk_parent(
    arena: Allocator,
    io: Io,
    initial_volume: []const u8,
    initial_parts: []const []const u8,
    initial_hops: u32,
    keep_handle: bool,
) Allocator.Error!WalkOutcome {
    assert(initial_parts.len > 0);
    var volume = initial_volume;
    var parts = initial_parts;
    var hops = initial_hops;
    var total_steps: u32 = 0;

    while (total_steps < PATH_STEPS_MAX) {
        assert(parts.len > 0);
        const parent_parts = parts[0 .. parts.len - 1];
        const leaf = parts[parts.len - 1];

        var cur_dir = open_volume_root(io, volume) catch return .cannot_bind;
        var close_cur = true;
        defer if (close_cur) cur_dir.close(io);

        var canonical: std.ArrayList([]const u8) = .empty;
        var missing: []const []const u8 = &.{};
        var restarted = false;

        for (parent_parts, 0..) |part, idx| {
            if (total_steps >= PATH_STEPS_MAX) return .unresolved_link;
            total_steps += 1;
            switch (step_folder(io, cur_dir, part)) {
                .opened => |next| {
                    cur_dir.close(io);
                    cur_dir = next;
                    try canonical.append(arena, part);
                },
                .sym_link => {
                    if (hops >= LINK_HOPS_MAX) return .unresolved_link;
                    var link_buf: [std.fs.max_path_bytes]u8 = undefined;
                    const target_text = read_link_slice(io, cur_dir, part, &link_buf) orelse
                        return .unresolved_link;
                    hops += 1;
                    const rebuilt = try apply_link(
                        arena,
                        volume,
                        canonical.items,
                        target_text,
                        parts[idx + 1 ..],
                    ) orelse return .unresolved_link;
                    if (rebuilt.parts.len == 0) return .{ .is_dir = rebuilt.volume };
                    volume = rebuilt.volume;
                    parts = rebuilt.parts;
                    restarted = true;
                    break;
                },
                .missing, .not_dir, .other_err => {
                    missing = parent_parts[idx..];
                    break;
                },
            }
        }
        if (restarted) continue;

        if (missing.len == 0) {
            var link_buf: [std.fs.max_path_bytes]u8 = undefined;
            if (try_read_leaf_link(io, cur_dir, leaf, &link_buf)) |link_text| {
                if (hops >= LINK_HOPS_MAX) return .unresolved_link;
                hops += 1;
                const rebuilt = try apply_link(
                    arena,
                    volume,
                    canonical.items,
                    link_text,
                    &.{},
                ) orelse return .unresolved_link;
                if (rebuilt.parts.len == 0) return .{ .is_dir = rebuilt.volume };
                volume = rebuilt.volume;
                parts = rebuilt.parts;
                continue;
            } else if (is_leaf_link_only(io, cur_dir, leaf)) {
                return .unresolved_link;
            }
        }

        // Take the checked directory path directly from the opened handle so case-insensitive
        // spellings and Windows 8.3 short names resolve to their real on-disk names.
        var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
        const base_len = cur_dir.realPath(io, &dir_buf) catch return .cannot_bind;
        const base_real = try arena.dupe(u8, dir_buf[0..base_len]);

        var real_leaf = leaf;
        if (missing.len == 0) {
            switch (try resolve_real_leaf(arena, io, cur_dir, base_real, leaf)) {
                .name => |name| real_leaf = name,
                .sym_link => {
                    if (hops >= LINK_HOPS_MAX) return .unresolved_link;
                    hops += 1;
                    continue;
                },
                .cannot_bind => return .cannot_bind,
            }
        }

        const out_dir: ?Io.Dir = if (keep_handle) blk: {
            close_cur = false;
            break :blk cur_dir;
        } else null;

        return .{ .done = .{
            .dir = out_dir,
            .base_real = base_real,
            .missing = missing,
            .leaf = real_leaf,
        } };
    }
    return .unresolved_link;
}

/// Returns the on-disk spelling of an existing non-link leaf inside `dir` without requiring
/// read permission on the leaf. Returns the typed `leaf` only when `leaf` does not exist yet;
/// fails closed with `.cannot_bind` if an existing leaf's on-disk name cannot be obtained.
fn resolve_real_leaf(
    arena: Allocator,
    io: Io,
    dir: Io.Dir,
    base_real: []const u8,
    leaf: []const u8,
) Allocator.Error!LeafName {
    if (builtin.os.tag == .windows) {
        return resolve_real_leaf_windows(arena, io, dir, base_real, leaf);
    }
    return resolve_real_leaf_posix(arena, io, dir, base_real, leaf);
}

const FastLeafLookup = union(enum) {
    name: []const u8,
    sym_link,
    scan_dir,
    cannot_bind,
};

fn resolve_real_leaf_posix(
    arena: Allocator,
    io: Io,
    dir: Io.Dir,
    base_real: []const u8,
    leaf: []const u8,
) Allocator.Error!LeafName {
    if (!valid_leaf(leaf)) return .cannot_bind;
    const st = dir.statFile(io, leaf, .{ .follow_symlinks = false }) catch |err| {
        return switch (err) {
            error.FileNotFound => .{ .name = leaf },
            error.SymLinkLoop => .sym_link,
            else => .cannot_bind,
        };
    };
    if (st.kind == .sym_link) return .sym_link;

    if (comptime builtin.os.tag.isDarwin()) {
        switch (try lookup_leaf_darwin(arena, dir, leaf, st)) {
            .name => |name| return .{ .name = name },
            .sym_link => return .sym_link,
            .scan_dir => {},
            .cannot_bind => return .cannot_bind,
        }
    } else if (comptime builtin.os.tag == .linux) {
        switch (try lookup_leaf_linux(arena, io, dir, base_real, leaf, st)) {
            .name => |name| return .{ .name = name },
            .sym_link => return .sym_link,
            .scan_dir => {},
            .cannot_bind => return .cannot_bind,
        }
    }

    return scan_dir_for_leaf(arena, io, dir, leaf, st.inode);
}

const DarwinAttrList = extern struct {
    bitmapcount: u16,
    reserved: u16 = 0,
    commonattr: u32,
    volattr: u32 = 0,
    dirattr: u32 = 0,
    fileattr: u32 = 0,
    forkattr: u32 = 0,
};

const DarwinAttrRef = extern struct {
    dataoffset: i32,
    length: u32,
};

const DarwinAttrBuf = extern struct {
    length: u32,
    name_ref: DarwinAttrRef,
    obj_type: u32,
    name_data: [1024]u8,
};

const DARWIN_ATTR_BIT_MAP_COUNT: u16 = 5;
const DARWIN_ATTR_CMN_NAME: u32 = 0x0000_0001;
const DARWIN_ATTR_CMN_OBJTYPE: u32 = 0x0000_0008;
const DARWIN_FSOPT_NOFOLLOW: c_ulong = 0x0000_0001;
const DARWIN_VTYPE_LNK: u32 = 5;

extern "c" fn getattrlistat(
    dirfd: std.c.fd_t,
    path: [*:0]const u8,
    attrList: *DarwinAttrList,
    attrBuf: *anyopaque,
    attrBufSize: usize,
    options: c_ulong,
) c_int;

fn lookup_leaf_darwin(
    arena: Allocator,
    dir: Io.Dir,
    leaf: []const u8,
    st: Io.File.Stat,
) Allocator.Error!FastLeafLookup {
    const name_z = std.posix.toPosixPath(leaf) catch return .cannot_bind;
    var attr_list: DarwinAttrList = .{
        .bitmapcount = DARWIN_ATTR_BIT_MAP_COUNT,
        .commonattr = DARWIN_ATTR_CMN_NAME | DARWIN_ATTR_CMN_OBJTYPE,
    };
    var attr_buf: DarwinAttrBuf = undefined;
    var got_ok = false;
    for (0..INTR_RETRIES_MAX) |_| {
        const rc = getattrlistat(
            dir.handle,
            &name_z,
            &attr_list,
            &attr_buf,
            @sizeOf(DarwinAttrBuf),
            DARWIN_FSOPT_NOFOLLOW,
        );
        if (rc == 0) {
            got_ok = true;
            break;
        }
        switch (std.c.errno(rc)) {
            .INTR => continue,
            .NOENT => return .cannot_bind,
            .LOOP => return .sym_link,
            else => return .scan_dir,
        }
    }
    if (!got_ok) return .scan_dir;

    const buf_bytes: []const u8 = std.mem.asBytes(&attr_buf);
    const total_len: usize = attr_buf.length;
    if (total_len < @offsetOf(DarwinAttrBuf, "name_data") or total_len > buf_bytes.len) {
        return .scan_dir;
    }
    if (attr_buf.obj_type == DARWIN_VTYPE_LNK) return .sym_link;
    if (attr_buf.name_ref.dataoffset < 0) return .scan_dir;
    const ref_off: usize = @offsetOf(DarwinAttrBuf, "name_ref");
    const data_start = std.math.add(
        usize,
        ref_off,
        @as(usize, @intCast(attr_buf.name_ref.dataoffset)),
    ) catch return .scan_dir;
    const data_len: usize = attr_buf.name_ref.length;
    const data_end = std.math.add(usize, data_start, data_len) catch return .scan_dir;
    if (data_end > total_len) return .scan_dir;
    const raw_name = std.mem.sliceTo(buf_bytes[data_start..data_end], 0);
    if (!valid_leaf(raw_name)) return .scan_dir;

    // On hard-linked files (nlink > 1), ATTR_CMN_NAME can report another link's name.
    // Accept immediately only when single-link, directory, or exact-byte-equal; else scan dir.
    if (st.nlink <= 1 or st.kind == .directory or std.mem.eql(u8, raw_name, leaf)) {
        return .{ .name = try arena.dupe(u8, raw_name) };
    }
    return .scan_dir;
}

fn lookup_leaf_linux(
    arena: Allocator,
    io: Io,
    dir: Io.Dir,
    base_real: []const u8,
    leaf: []const u8,
    st: Io.File.Stat,
) Allocator.Error!FastLeafLookup {
    const c = std.c;
    const name_z = std.posix.toPosixPath(leaf) catch return .cannot_bind;
    const flags: c.O = .{ .PATH = true, .NOFOLLOW = true, .CLOEXEC = true };
    var fd: c.fd_t = -1;
    for (0..INTR_RETRIES_MAX) |_| {
        fd = c.openat(dir.handle, &name_z, flags);
        if (fd >= 0) break;
        switch (c.errno(fd)) {
            .INTR => continue,
            .NOENT => return .cannot_bind,
            .LOOP => return .sym_link,
            else => return .scan_dir,
        }
    }
    if (fd < 0) return .scan_dir;
    const file: Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
    defer file.close(io);

    // On Linux, O_PATH | O_NOFOLLOW opens a symlink itself instead of returning ELOOP.
    const fstat = file.stat(io) catch return .scan_dir;
    if (fstat.kind == .sym_link) return .sym_link;

    var file_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = file.realPath(io, &file_buf) catch return .scan_dir;
    const full = file_buf[0..len];
    const parent = std.fs.path.dirname(full) orelse return .scan_dir;
    if (!std.mem.eql(u8, parent, base_real)) return .scan_dir;
    const base = std.fs.path.basename(full);
    if (!valid_leaf(base)) return .scan_dir;
    if (st.nlink <= 1 or st.kind == .directory or std.mem.eql(u8, base, leaf)) {
        return .{ .name = try arena.dupe(u8, base) };
    }
    return .scan_dir;
}

fn scan_dir_for_leaf(
    arena: Allocator,
    io: Io,
    dir: Io.Dir,
    leaf: []const u8,
    target_inode: Io.File.INode,
) Allocator.Error!LeafName {
    var it = dir.iterate();
    var scanned: u32 = 0;
    var case_match: ?[]u8 = null;
    var sole_ino_match: ?[]u8 = null;
    var ino_matches: u32 = 0;
    var case_matches: u32 = 0;

    while (scanned < DIR_SCAN_ENTRIES_MAX) {
        const entry = (it.next(io) catch return .cannot_bind) orelse break;
        scanned += 1;
        if (!valid_leaf(entry.name)) continue;
        if (std.mem.eql(u8, entry.name, leaf)) {
            if (entry.kind == .sym_link) return .sym_link;
            return .{ .name = try arena.dupe(u8, entry.name) };
        }
        if (entry.inode == target_inode) {
            if (entry.kind == .sym_link) continue;
            ino_matches += 1;
            if (std.ascii.eqlIgnoreCase(entry.name, leaf)) {
                case_matches += 1;
                if (case_matches == 1) case_match = try arena.dupe(u8, entry.name);
            } else if (ino_matches == 1) {
                sole_ino_match = try arena.dupe(u8, entry.name);
            }
        }
    } else {
        return .cannot_bind;
    }

    if (case_matches == 1) return .{ .name = case_match.? };
    if (ino_matches == 1) {
        if (sole_ino_match) |name| return .{ .name = name };
    }
    return .cannot_bind;
}

const WinDirLookup = union(enum) {
    name: []const u8,
    missing,
    sym_link,
    fallback_handle,
    cannot_bind,
};

fn has_windows_wildcard(name: []const u8) bool {
    for (name) |ch| {
        switch (ch) {
            '*', '?', '<', '>', '"' => return true,
            else => {},
        }
    }
    return false;
}

fn resolve_real_leaf_windows(
    arena: Allocator,
    io: Io,
    dir: Io.Dir,
    base_real: []const u8,
    leaf: []const u8,
) Allocator.Error!LeafName {
    if (!valid_leaf(leaf)) return .cannot_bind;
    if (!has_windows_wildcard(leaf)) {
        switch (try lookup_leaf_windows_dir(arena, dir, leaf)) {
            .name => |name| return .{ .name = name },
            .missing => return .{ .name = leaf },
            .sym_link => return .sym_link,
            .fallback_handle => {},
            .cannot_bind => return .cannot_bind,
        }
    }
    const opened = switch (open_any_windows_status(dir, leaf)) {
        .opened => |file| file,
        .missing => return .{ .name = leaf },
        .cannot_bind => return .cannot_bind,
    };
    defer opened.close(io);
    if (is_reparse_handle(opened.handle)) return .sym_link;
    var file_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = opened.realPath(io, &file_buf) catch return .cannot_bind;
    const full = file_buf[0..len];
    const parent = std.fs.path.dirname(full) orelse return .cannot_bind;
    if (!std.mem.eql(u8, parent, base_real)) return .cannot_bind;
    const base = std.fs.path.basename(full);
    if (!valid_leaf(base)) return .cannot_bind;
    return .{ .name = try arena.dupe(u8, base) };
}

fn lookup_leaf_windows_dir(
    arena: Allocator,
    dir: Io.Dir,
    leaf: []const u8,
) Allocator.Error!WinDirLookup {
    const windows = std.os.windows;
    if (leaf.len > LEAF_BYTES_MAX) return .cannot_bind;
    var query_buf: [LEAF_BYTES_MAX]u16 = undefined;
    const query_len = std.unicode.wtf8ToWtf16Le(&query_buf, leaf) catch return .cannot_bind;
    const query_us = windows.UNICODE_STRING.init(query_buf[0..query_len]);

    var info_buf: [4096]u8 align(@alignOf(windows.FILE_DIRECTORY_INFORMATION)) = undefined;
    var io_status: windows.IO_STATUS_BLOCK = undefined;
    const status = windows.ntdll.NtQueryDirectoryFile(
        dir.handle,
        null,
        null,
        null,
        &io_status,
        &info_buf,
        @intCast(info_buf.len),
        .Directory,
        .TRUE,
        &query_us,
        .TRUE,
    );
    switch (status) {
        .SUCCESS => {},
        .NO_SUCH_FILE, .OBJECT_NAME_NOT_FOUND, .NO_MORE_FILES => return .missing,
        .ACCESS_DENIED => return .fallback_handle,
        else => return .cannot_bind,
    }
    const min_size = @offsetOf(windows.FILE_DIRECTORY_INFORMATION, "FileName");
    if (io_status.Information < min_size) return .cannot_bind;
    const info: *const windows.FILE_DIRECTORY_INFORMATION = @ptrCast(&info_buf);
    if (info.FileAttributes.REPARSE_POINT) return .sym_link;
    const name_bytes: usize = info.FileNameLength;
    if (name_bytes == 0 or (name_bytes & 1) != 0) return .cannot_bind;
    const name_end = std.math.add(usize, min_size, name_bytes) catch return .cannot_bind;
    if (name_end > info_buf.len or name_end > io_status.Information) return .cannot_bind;
    const wide_ptr: [*]const u16 = @ptrCast(&info.FileName);
    const wide_name = wide_ptr[0 .. name_bytes / 2];
    var utf8_buf: [LEAF_BYTES_MAX]u8 = undefined;
    const utf8_len = std.unicode.calcWtf8Len(wide_name);
    if (utf8_len > utf8_buf.len) return .cannot_bind;
    const written = std.unicode.wtf16LeToWtf8(&utf8_buf, wide_name);
    const got_name = utf8_buf[0..written];
    if (!valid_leaf(got_name)) return .cannot_bind;
    return .{ .name = try arena.dupe(u8, got_name) };
}

fn apply_link(
    arena: Allocator,
    cur_volume: []const u8,
    cur_canonical: []const []const u8,
    link_target: []const u8,
    tail: []const []const u8,
) Allocator.Error!?ParsedPath {
    // Copy link_target into arena so returned slices outlive the caller's stack readLink buffer.
    const owned_target = try arena.dupe(u8, link_target);
    var volume = cur_volume;
    var parts: std.ArrayList([]const u8) = .empty;
    var rest = owned_target;
    if (std.fs.path.isAbsolute(owned_target)) {
        const parsed = parse_absolute(arena, owned_target) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.BadPathName, error.NameTooLong => return null,
        };
        volume = parsed.volume;
        try parts.appendSlice(arena, parsed.parts);
        rest = "";
    } else {
        try parts.appendSlice(arena, cur_canonical);
    }
    const seps: []const u8 = if (builtin.os.tag == .windows) "/\\" else "/";
    var it = std.mem.tokenizeAny(u8, rest, seps);
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            _ = parts.pop();
            continue;
        }
        if (parts.items.len >= PARTS_MAX) return null;
        try parts.append(arena, part);
    }
    for (tail) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            _ = parts.pop();
            continue;
        }
        if (parts.items.len >= PARTS_MAX) return null;
        try parts.append(arena, part);
    }
    return .{ .volume = volume, .parts = parts.items };
}

fn build_path_from_base(
    arena: Allocator,
    base_real: []const u8,
    missing: []const []const u8,
    leaf: []const u8,
) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, base_real);
    const sep: u8 = std.fs.path.sep;
    var need_sep = out.items.len > 0 and !std.fs.path.isSep(out.items[out.items.len - 1]);
    for (missing) |part| {
        if (need_sep) try out.append(arena, sep);
        try out.appendSlice(arena, part);
        need_sep = true;
    }
    if (need_sep) try out.append(arena, sep);
    try out.appendSlice(arena, leaf);
    return out.items;
}

fn open_volume_root(io: Io, volume: []const u8) error{Failed}!Io.Dir {
    const dir = Io.Dir.openDirAbsolute(io, volume, .{
        .follow_symlinks = false,
        .iterate = true,
    }) catch return error.Failed;
    errdefer dir.close(io);
    if (builtin.os.tag == .windows) {
        if (is_reparse_handle(dir.handle)) return error.Failed;
    }
    return dir;
}

fn step_folder(io: Io, dir: Io.Dir, name: []const u8) FolderStep {
    const opened = dir.openDir(io, name, .{
        .follow_symlinks = false,
        .iterate = true,
    }) catch |err| switch (err) {
        error.FileNotFound => return .missing,
        error.SymLinkLoop => return .sym_link,
        error.NotDir => {
            if (is_leaf_link_only(io, dir, name)) return .sym_link;
            return .not_dir;
        },
        else => return .other_err,
    };
    if (builtin.os.tag == .windows and is_reparse_handle(opened.handle)) {
        opened.close(io);
        return .sym_link;
    }
    const st = opened.stat(io) catch {
        opened.close(io);
        return .other_err;
    };
    if (st.kind != .directory) {
        opened.close(io);
        return if (st.kind == .sym_link) .sym_link else .not_dir;
    }
    return .{ .opened = opened };
}

fn read_link_slice(io: Io, dir: Io.Dir, name: []const u8, buf: []u8) ?[]const u8 {
    const len = dir.readLink(io, name, buf) catch return null;
    return buf[0..len];
}

fn try_read_leaf_link(io: Io, dir: Io.Dir, leaf: []const u8, buf: []u8) ?[]const u8 {
    if (!is_leaf_link_only(io, dir, leaf)) return null;
    return read_link_slice(io, dir, leaf, buf);
}

fn is_leaf_link_only(io: Io, dir: Io.Dir, name: []const u8) bool {
    if (builtin.os.tag == .windows) {
        const opened = open_any_windows(dir, name) orelse return false;
        defer opened.close(io);
        return is_reparse_handle(opened.handle);
    }
    const st = dir.statFile(io, name, .{ .follow_symlinks = false }) catch return false;
    return st.kind == .sym_link;
}

fn create_and_open_dirs(io: Io, base_dir: Io.Dir, missing_dirs: []const u8) ParentError!Io.Dir {
    assert(missing_dirs.len > 0);
    var cur = base_dir;
    var owned = false;
    errdefer if (owned) cur.close(io);

    var steps: u32 = 0;
    var it = std.mem.tokenizeScalar(u8, missing_dirs, '/');
    while (it.next()) |part| {
        if (steps >= PARTS_MAX) return error.NameTooLong;
        steps += 1;
        if (!valid_leaf(part)) return error.BadPathName;
        cur.createDir(io, part, .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => |other| return map_mkdir_err(other),
        };
        const next = open_folder_strict(io, cur, part) catch |err| return err;
        if (owned) cur.close(io);
        cur = next;
        owned = true;
    }
    assert(owned);
    return cur;
}

fn open_folder_strict(io: Io, dir: Io.Dir, name: []const u8) ParentError!Io.Dir {
    const opened = dir.openDir(io, name, .{
        .follow_symlinks = false,
        .iterate = true,
    }) catch |err| switch (err) {
        error.SymLinkLoop => return error.SymLinkParent,
        error.NotDir => {
            if (is_leaf_link_only(io, dir, name)) return error.SymLinkParent;
            return error.NotDir;
        },
        error.FileNotFound => return error.FileNotFound,
        error.AccessDenied => return error.AccessDenied,
        error.PermissionDenied => return error.PermissionDenied,
        error.NameTooLong => return error.NameTooLong,
        error.BadPathName => return error.BadPathName,
        error.SystemResources => return error.SystemResources,
        error.ProcessFdQuotaExceeded => return error.ProcessFdQuotaExceeded,
        error.SystemFdQuotaExceeded => return error.SystemFdQuotaExceeded,
        error.Canceled => return error.Canceled,
        else => return error.Unexpected,
    };
    errdefer opened.close(io);
    if (builtin.os.tag == .windows and is_reparse_handle(opened.handle)) {
        return error.SymLinkParent;
    }
    const st = opened.stat(io) catch |err| return switch (err) {
        error.Canceled => error.Canceled,
        error.AccessDenied => error.AccessDenied,
        error.PermissionDenied => error.PermissionDenied,
        else => error.Unexpected,
    };
    return switch (st.kind) {
        .directory => opened,
        .sym_link => error.SymLinkParent,
        else => error.NotDir,
    };
}

fn valid_leaf(name: []const u8) bool {
    if (name.len == 0) return false;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    if (std.mem.findScalar(u8, name, 0) != null) return false;
    if (std.mem.findScalar(u8, name, '/') != null) return false;
    if (builtin.os.tag == .windows and std.mem.findScalar(u8, name, '\\') != null) return false;
    return true;
}

// --- OS-specific no-follow file opening ---------------------------------------------------------

fn open_read_posix(dir: Io.Dir, name: []const u8) OpenReadError!Io.File {
    const c = std.c;
    const name_z = std.posix.toPosixPath(name) catch return error.NameTooLong;
    const flags: c.O = .{
        .ACCMODE = .RDONLY,
        .CLOEXEC = true,
        .NOFOLLOW = true,
        .NONBLOCK = true,
    };
    for (0..INTR_RETRIES_MAX) |_| {
        const fd = c.openat(dir.handle, &name_z, flags);
        if (fd >= 0) return .{ .handle = fd, .flags = .{ .nonblocking = true } };
        switch (c.errno(fd)) {
            .INTR => continue,
            .NOENT => return error.FileNotFound,
            .LOOP, .MLINK => return error.SymLinkLeaf,
            .ISDIR => return error.IsDir,
            .NOTDIR => return error.NotDir,
            .ACCES => return error.AccessDenied,
            .PERM => return error.PermissionDenied,
            .NAMETOOLONG => return error.NameTooLong,
            .MFILE => return error.ProcessFdQuotaExceeded,
            .NFILE => return error.SystemFdQuotaExceeded,
            .NOMEM => return error.SystemResources,
            else => return error.Unexpected,
        }
    }
    return error.Unexpected;
}

fn set_blocking(fd: Io.File.Handle) OpenReadError!void {
    const c = std.c;
    const status_flags = c.fcntl(fd, c.F.GETFL);
    if (status_flags < 0) return error.Unexpected;
    const nonblock: c_int = @bitCast(@as(u32, @bitCast(c.O{ .NONBLOCK = true })));
    if (c.fcntl(fd, c.F.SETFL, status_flags & ~nonblock) < 0) return error.Unexpected;
}

fn open_read_windows(dir: Io.Dir, name: []const u8) OpenReadError!Io.File {
    const windows = std.os.windows;
    if (name.len > LEAF_BYTES_MAX) return error.NameTooLong;
    var name_buf: [LEAF_BYTES_MAX]u16 = undefined;
    const length = std.unicode.wtf8ToWtf16Le(&name_buf, name) catch return error.BadPathName;
    var handle: windows.HANDLE = undefined;
    var io_status: windows.IO_STATUS_BLOCK = undefined;
    const status = windows.ntdll.NtCreateFile(
        &handle,
        .{ .STANDARD = .{ .SYNCHRONIZE = true }, .GENERIC = .{ .READ = true } },
        &.{
            .RootDirectory = dir.handle,
            .ObjectName = @constCast(&windows.UNICODE_STRING.init(name_buf[0..length])),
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
        .OBJECT_NAME_NOT_FOUND, .OBJECT_PATH_NOT_FOUND => error.FileNotFound,
        .FILE_IS_A_DIRECTORY => error.IsDir,
        .ACCESS_DENIED => error.AccessDenied,
        .CANCELLED => error.Canceled,
        else => error.Unexpected,
    };
}

const WinOpenAny = union(enum) {
    opened: Io.File,
    missing,
    cannot_bind,
};

fn open_any_windows_status(dir: Io.Dir, name: []const u8) WinOpenAny {
    const windows = std.os.windows;
    if (name.len > LEAF_BYTES_MAX) return .cannot_bind;
    var name_buf: [LEAF_BYTES_MAX]u16 = undefined;
    const length = std.unicode.wtf8ToWtf16Le(&name_buf, name) catch return .cannot_bind;
    var handle: windows.HANDLE = undefined;
    var io_status: windows.IO_STATUS_BLOCK = undefined;
    const status = windows.ntdll.NtCreateFile(
        &handle,
        .{
            .STANDARD = .{ .SYNCHRONIZE = true },
            .SPECIFIC = .{ .FILE = .{ .READ_ATTRIBUTES = true } },
        },
        &.{
            .RootDirectory = dir.handle,
            .ObjectName = @constCast(&windows.UNICODE_STRING.init(name_buf[0..length])),
        },
        &io_status,
        null,
        .{ .NORMAL = true },
        .VALID_FLAGS,
        .OPEN,
        .{ .IO = .SYNCHRONOUS_NONALERT, .OPEN_REPARSE_POINT = true },
        null,
        0,
    );
    return switch (status) {
        .SUCCESS => .{ .opened = .{ .handle = handle, .flags = .{ .nonblocking = false } } },
        .OBJECT_NAME_NOT_FOUND, .OBJECT_PATH_NOT_FOUND => .missing,
        else => .cannot_bind,
    };
}

fn open_any_windows(dir: Io.Dir, name: []const u8) ?Io.File {
    return switch (open_any_windows_status(dir, name)) {
        .opened => |file| file,
        .missing, .cannot_bind => null,
    };
}

fn is_reparse_handle(handle: std.os.windows.HANDLE) bool {
    const windows = std.os.windows;
    var status: windows.IO_STATUS_BLOCK = undefined;
    var info: windows.FILE.BASIC_INFORMATION = undefined;
    return switch (windows.ntdll.NtQueryInformationFile(
        handle,
        &status,
        &info,
        @sizeOf(windows.FILE.BASIC_INFORMATION),
        .Basic,
    )) {
        .SUCCESS => info.FileAttributes.REPARSE_POINT,
        else => true,
    };
}

fn check_reparse_read(handle: std.os.windows.HANDLE) OpenReadError!void {
    const windows = std.os.windows;
    var status: windows.IO_STATUS_BLOCK = undefined;
    var info: windows.FILE.BASIC_INFORMATION = undefined;
    switch (windows.ntdll.NtQueryInformationFile(
        handle,
        &status,
        &info,
        @sizeOf(windows.FILE.BASIC_INFORMATION),
        .Basic,
    )) {
        .SUCCESS => if (info.FileAttributes.REPARSE_POINT) return error.SymLinkLeaf,
        .CANCELLED => return error.Canceled,
        else => return error.AccessDenied,
    }
}

// --- Error mapping helpers ----------------------------------------------------------------------

fn map_stat_read_err(err: Io.File.StatError) OpenReadError {
    return switch (err) {
        error.AccessDenied => error.AccessDenied,
        error.PermissionDenied => error.PermissionDenied,
        error.SystemResources => error.SystemResources,
        error.Canceled => error.Canceled,
        else => error.Unexpected,
    };
}

fn map_read_to_write(err: OpenReadError) WriteError {
    return switch (err) {
        error.SymLinkLeaf => error.SymLinkLeaf,
        error.NotRegularFile => error.NotRegularFile,
        error.FileNotFound => error.FileNotFound,
        error.IsDir => error.IsDir,
        error.NotDir => error.NotDir,
        error.AccessDenied => error.AccessDenied,
        error.PermissionDenied => error.PermissionDenied,
        error.NameTooLong => error.NameTooLong,
        error.BadPathName => error.BadPathName,
        error.SystemResources => error.SystemResources,
        error.ProcessFdQuotaExceeded => error.ProcessFdQuotaExceeded,
        error.SystemFdQuotaExceeded => error.SystemFdQuotaExceeded,
        error.Canceled => error.Canceled,
        error.Unexpected => error.Unexpected,
    };
}

fn map_mkdir_err(err: Io.Dir.CreateDirError) ParentError {
    return switch (err) {
        error.AccessDenied => error.AccessDenied,
        error.PermissionDenied => error.PermissionDenied,
        error.NoSpaceLeft => error.NoSpaceLeft,
        error.ReadOnlyFileSystem => error.ReadOnlyFileSystem,
        error.NotDir => error.NotDir,
        error.FileNotFound => error.FileNotFound,
        error.NameTooLong => error.NameTooLong,
        error.BadPathName => error.BadPathName,
        error.SystemResources => error.SystemResources,
        error.SymLinkLoop => error.SymLinkParent,
        error.Canceled => error.Canceled,
        else => error.Unexpected,
    };
}

fn map_create_err(err: Io.File.OpenError) WriteError {
    return switch (err) {
        error.AccessDenied => error.AccessDenied,
        error.PermissionDenied => error.PermissionDenied,
        error.NoSpaceLeft => error.NoSpaceLeft,
        error.ReadOnlyFileSystem => error.ReadOnlyFileSystem,
        error.IsDir => error.IsDir,
        error.NotDir => error.NotDir,
        error.FileNotFound => error.FileNotFound,
        error.NameTooLong => error.NameTooLong,
        error.BadPathName => error.BadPathName,
        error.SystemResources => error.SystemResources,
        error.ProcessFdQuotaExceeded => error.ProcessFdQuotaExceeded,
        error.SystemFdQuotaExceeded => error.SystemFdQuotaExceeded,
        error.FileBusy => error.FileBusy,
        error.DeviceBusy => error.DeviceBusy,
        error.FileTooBig => error.FileTooBig,
        error.SymLinkLoop => error.SymLinkLeaf,
        error.Canceled => error.Canceled,
        else => error.Unexpected,
    };
}

fn map_stream_write_err(err: Io.File.Writer.Error) WriteError {
    return switch (err) {
        error.AccessDenied => error.AccessDenied,
        error.NoSpaceLeft => error.NoSpaceLeft,
        error.DiskQuota => error.DiskQuota,
        error.FileTooBig => error.FileTooBig,
        error.InputOutput => error.InputOutput,
        error.BrokenPipe => error.BrokenPipe,
        error.SystemResources => error.SystemResources,
        error.Canceled => error.Canceled,
        else => error.Unexpected,
    };
}

fn map_perms_err(err: Io.File.SetPermissionsError) WriteError {
    return switch (err) {
        error.AccessDenied => error.AccessDenied,
        error.PermissionDenied => error.PermissionDenied,
        error.ReadOnlyFileSystem => error.ReadOnlyFileSystem,
        error.InputOutput => error.InputOutput,
        error.SystemResources => error.SystemResources,
        error.Canceled => error.Canceled,
        else => error.Unexpected,
    };
}

fn map_rename_err(err: Io.Dir.RenameError) WriteError {
    return switch (err) {
        error.AccessDenied => error.AccessDenied,
        error.PermissionDenied => error.PermissionDenied,
        error.NoSpaceLeft => error.NoSpaceLeft,
        error.ReadOnlyFileSystem => error.ReadOnlyFileSystem,
        error.IsDir => error.IsDir,
        error.NotDir => error.NotDir,
        error.FileNotFound => error.FileNotFound,
        error.NameTooLong => error.NameTooLong,
        error.BadPathName => error.BadPathName,
        error.SystemResources => error.SystemResources,
        error.FileBusy => error.FileBusy,
        error.LinkQuotaExceeded => error.LinkQuotaExceeded,
        error.CrossDevice => error.CrossDevice,
        error.PipeBusy => error.PipeBusy,
        error.SymLinkLoop => error.SymLinkLeaf,
        error.Canceled => error.Canceled,
        else => error.Unexpected,
    };
}

// --- Tests --------------------------------------------------------------------------------------

const testing = std.testing;

test "write target: atomic replace keeps mode and refuses swapped leaf or parent link" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "work/sub");
    try tmp.dir.createDirPath(io, "denied");
    try tmp.dir.writeFile(io, .{ .sub_path = "denied/secret.txt", .data = "keep\n" });
    try tmp.dir.writeFile(io, .{
        .sub_path = "work/sub/run.sh",
        .data = "echo 1\n",
        .flags = .{ .permissions = .fromMode(0o755) },
    });
    try tmp.dir.setFilePermissions(io, "work/sub/run.sh", .fromMode(0o755), .{});

    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const run_path = try std.fs.path.join(arena, &.{ base, "work/sub/run.sh" });

    // 1. Atomic replace preserves mode bits (0o755).
    const res1 = try resolve(arena, io, run_path, .{ .keep_handle = true });
    var target1 = res1.bound.target.?;
    defer target1.deinit(io);
    try target1.write_atomic(io, "echo 2\n");
    const st = try tmp.dir.statFile(io, "work/sub/run.sh", .{});
    try testing.expectEqual(@as(u32, 0o755), @as(u32, st.permissions.toMode() & 0o777));
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("echo 2\n", try tmp.dir.readFile(io, "work/sub/run.sh", &buf));

    // 2. Leaf swapped for a symlink after check is refused; target stays unchanged.
    const swap_path = try std.fs.path.join(arena, &.{ base, "work/sub/swap.txt" });
    const res2 = try resolve(arena, io, swap_path, .{ .keep_handle = true });
    var target2 = res2.bound.target.?;
    defer target2.deinit(io);
    const secret_path = try std.fs.path.join(arena, &.{ base, "denied/secret.txt" });
    try tmp.dir.symLink(io, secret_path, "work/sub/swap.txt", .{});
    try testing.expectError(error.SymLinkLeaf, target2.write_atomic(io, "pwned\n"));
    try testing.expectError(error.SymLinkLeaf, target2.open_read_nofollow(io));
    try testing.expectEqualStrings("keep\n", try tmp.dir.readFile(io, "denied/secret.txt", &buf));

    // 3. Parent folder swapped for a link to a denied folder after check: write stays on
    // the original checked directory inode, never in denied/.
    const out_path = try std.fs.path.join(arena, &.{ base, "work/sub/out.txt" });
    const res3 = try resolve(arena, io, out_path, .{ .keep_handle = true });
    var target3 = res3.bound.target.?;
    defer target3.deinit(io);
    const denied_dir = try std.fs.path.join(arena, &.{ base, "denied" });
    try tmp.dir.rename("work/sub", tmp.dir, "work/sub_old", io);
    try tmp.dir.symLink(io, denied_dir, "work/sub", .{ .is_directory = true });
    try target3.write_atomic(io, "bound\n");
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "denied/out.txt", .{}));
    const bound_text = try tmp.dir.readFile(io, "work/sub_old/out.txt", &buf);
    try testing.expectEqualStrings("bound\n", bound_text);
}

test "write target: missing parent swapped for link is refused and dangling chain unresolved" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "work");
    try tmp.dir.createDirPath(io, "denied");

    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);

    // Missing parent dir created as a symlink after check is refused by prepare_write.
    const nested = try std.fs.path.join(arena, &.{ base, "work/newdir/a.txt" });
    const res = try resolve(arena, io, nested, .{ .keep_handle = true });
    var target = res.bound.target.?;
    defer target.deinit(io);
    try testing.expectEqualStrings("newdir", target.missing_dirs);
    const denied_dir = try std.fs.path.join(arena, &.{ base, "denied" });
    try tmp.dir.symLink(io, denied_dir, "work/newdir", .{ .is_directory = true });
    try testing.expectError(error.SymLinkParent, target.write_atomic(io, "nope\n"));
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "denied/a.txt", .{}));

    // Dangling 9-hop chain returns .unresolved_link.
    for (0..9) |i| {
        const name = try arena.print("work/link{d}", .{i});
        const dst = try arena.print("link{d}", .{i + 1});
        try tmp.dir.symLink(io, dst, name, .{});
    }
    const chain_path = try std.fs.path.join(arena, &.{ base, "work/link0" });
    const chain_res = try resolve(arena, io, chain_path, .{ .keep_handle = false });
    try testing.expect(chain_res == .unresolved_link);
}

test "write target: hard-linked leaf keeps its own entry name and unreadable leaf resolves" {
    // skip: requires POSIX hard links and chmod (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "work/sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "work/a.txt", .data = "A\n" });

    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);

    const a_z: [*:0]const u8 = @ptrCast((try arena.print("{s}/work/a.txt\x00", .{base})).ptr);
    const b_z: [*:0]const u8 = @ptrCast((try arena.print("{s}/work/sub/b.txt\x00", .{base})).ptr);
    const z_z: [*:0]const u8 = @ptrCast((try arena.print("{s}/work/z.txt\x00", .{base})).ptr);
    try testing.expectEqual(@as(c_int, 0), std.c.link(a_z, b_z));
    try testing.expectEqual(@as(c_int, 0), std.c.link(a_z, z_z));

    var buf: [32]u8 = undefined;
    const names = [_][]const u8{ "work/a.txt", "work/sub/b.txt", "work/z.txt" };
    for (names, 0..) |name, i| {
        _ = try tmp.dir.readFile(io, names[(i + 1) % 3], &buf);
        _ = try tmp.dir.readFile(io, names[(i + 2) % 3], &buf);
        const path = try arena.print("{s}/{s}", .{ base, name });
        const resolved = try resolve(arena, io, path, .{ .keep_handle = false });
        try testing.expect(resolved == .bound);
        try testing.expectEqualStrings(path, resolved.bound.real_path);
    }

    // Write to hard link work/sub/b.txt must land in b.txt and never create work/sub/a.txt.
    _ = try tmp.dir.readFile(io, "work/z.txt", &buf);
    _ = try tmp.dir.readFile(io, "work/a.txt", &buf);
    const typed = try arena.print("{s}/work/sub/b.txt", .{base});
    var target = try open(arena, io, typed);
    defer target.deinit(io);
    try testing.expectEqualStrings("b.txt", target.leaf);
    try target.write_atomic(io, "B2\n");
    try testing.expectEqualStrings("B2\n", try tmp.dir.readFile(io, "work/sub/b.txt", &buf));
    try testing.expectEqualStrings("A\n", try tmp.dir.readFile(io, "work/a.txt", &buf));
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "work/sub/a.txt", .{}));

    // On a case-insensitive volume, same-dir hard link and unreadable mode 0o000 leaf resolve.
    if (tmp.dir.statFile(io, "work/Z.TXT", .{})) |_| {
        const z_upper = try arena.print("{s}/work/Z.TXT", .{base});
        const z_real = try arena.print("{s}/work/z.txt", .{base});
        const z_res = try resolve(arena, io, z_upper, .{ .keep_handle = false });
        try testing.expect(z_res == .bound);
        try testing.expectEqualStrings(z_real, z_res.bound.real_path);

        try tmp.dir.writeFile(io, .{ .sub_path = "work/locked.env", .data = "S=1\n" });
        const locked_z: [*:0]const u8 = @ptrCast(
            (try arena.print("{s}/work/locked.env\x00", .{base})).ptr,
        );
        defer _ = std.c.chmod(locked_z, 0o600);
        try testing.expectEqual(@as(c_int, 0), std.c.chmod(locked_z, 0o000));
        const locked_upper = try arena.print("{s}/work/LOCKED.ENV", .{base});
        const locked_real = try arena.print("{s}/work/locked.env", .{base});
        const l_res = try resolve(arena, io, locked_upper, .{ .keep_handle = false });
        try testing.expect(l_res == .bound);
        try testing.expectEqualStrings(locked_real, l_res.bound.real_path);
    } else |_| {}
}

test "write target: existing leaf refuses with cannot_bind when name cannot be verified" {
    // skip: requires POSIX dir iteration and stat vtable (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "work");
    try tmp.dir.writeFile(io, .{ .sub_path = "work/secrets.env", .data = "KEY=1\n" });

    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);

    // 1. Failing stat on leaf returns .cannot_bind (never falls back to typed leaf).
    const FailStat = struct {
        fn stat_file(
            _: ?*anyopaque,
            _: Io.Dir,
            _: []const u8,
            _: Io.Dir.StatFileOptions,
        ) Io.Dir.StatFileError!Io.File.Stat {
            return error.AccessDenied;
        }
    };
    var vtable = io.vtable.*;
    vtable.dirStatFile = FailStat.stat_file;
    const failing_io: Io = .{ .userdata = io.userdata, .vtable = &vtable };
    const path = try arena.print("{s}/work/secrets.env", .{base});
    const res = try resolve(arena, failing_io, path, .{ .keep_handle = false });
    try testing.expect(res == .cannot_bind);

    // 2. Directory scan with unmatched inode and different case fails closed with .cannot_bind.
    const work_dir = try tmp.dir.openDir(io, "work", .{ .iterate = true });
    defer work_dir.close(io);
    const scan_res = try scan_dir_for_leaf(arena, io, work_dir, "SECRETS.ENV", 0);
    try testing.expect(scan_res == .cannot_bind);
}
