//! The pool's steps for restoring retained source. Prep saves intent and owner identity
//! between steps. A failed step leaves the checkout and any restore lock in place.

const std = @import("std");
const Io = std.Io;
const Prep = @import("prep.zig");
const Run = @import("run.zig").Run;
const retained = @import("retained_tree.zig");
const eql = std.mem.eql;

pub const Step = enum { inspect, add, unlock, include };
pub const Save = enum { intent, owner, completion };
pub const Result = union(enum) { save: Save, ready, failed: []const u8 };

const PREFIX = "could not recreate requested worktree: ";
const LOCK_BYTES_MAX = 512;
pub const REF_BYTES_MAX = 192;
pub const IDENTITY_BYTES_MAX = 64;

pub fn inspect(io: Io, memory: []u8, source: *const Run, identities: *retained.Identities) Io.Cancelable!Result {
    if (try retained.validate(io, memory, source, .{ .check_branch = false })) |why|
        return .{ .failed = why.text() };
    const tree = source.wt_saved_path;
    if (!std.fs.path.isAbsolute(tree)) return .{ .failed = PREFIX ++ "source path is not absolute" };
    if (!try canonical_parent(io, tree)) return .{ .failed = PREFIX ++ "parent identity changed" };
    switch (try path_state(io, tree)) {
        .present => {},
        .missing => {
            if (try retained.validate(io, memory, source, .{})) |why|
                return .{ .failed = absent_failure(why) };
            if (!try retained.registry_absent(io, memory, source.wt_repo, tree))
                return .{ .failed = PREFIX ++ "registry absence is uncertain" };
            return .{ .save = .intent };
        },
        .uncertain => return .{ .failed = PREFIX ++ "path absence is uncertain" },
    }
    if (!try retained.identity(io, memory, tree, source.wt_repo, identities))
        return .{ .failed = PREFIX ++ "existing path has uncertain repository identity" };
    if (eql(u8, source.wt_path, tree)) {
        if (same_identity(source, identities)) {
            if (!source.wt_restoring) return .ready;
            return finish_check(io, memory, source, identities);
        }
    }
    if (!source.wt_restoring) return .{
        .failed = PREFIX ++ "path exists without matching owner identity; preserved it",
    };
    return check_locked(io, memory, source, identities);
}

pub fn add(io: Io, memory: []u8, source: *const Run, identities: *retained.Identities) Io.Cancelable!Result {
    std.debug.assert(source.wt_restoring);
    std.debug.assert(source.wt_path.len == 0);
    const tree = source.wt_saved_path;
    if (!try canonical_parent(io, tree)) return .{ .failed = PREFIX ++ "parent identity changed" };
    if (try retained.validate(io, memory, source, .{})) |why| return .{ .failed = absent_failure(why) };
    if (try path_state(io, tree) == .uncertain)
        return .{ .failed = PREFIX ++ "path absence is uncertain" };
    if (!try retained.registry_absent(io, memory, source.wt_repo, tree))
        return .{ .failed = PREFIX ++ "registry absence is uncertain" };
    var buffer: [LOCK_BYTES_MAX]u8 = undefined;
    const reason = lock_reason(source, &buffer);
    const detached = source.wt_branch.len == 0 or eql(u8, source.wt_branch, "HEAD");
    const args: []const []const u8 = if (detached)
        &.{ "worktree", "add", "--lock", "--reason", reason, "--detach", "--", tree, source.wt_ref }
    else
        &.{ "worktree", "add", "--lock", "--reason", reason, "--", tree, source.wt_branch };
    if (!try command(io, memory, source.wt_repo, args)) return .{
        .failed = PREFIX ++ "Git refused restoration; partial artifacts remain held",
    };
    return check_locked(io, memory, source, identities);
}

fn check_locked(io: Io, memory: []u8, source: *const Run, identities: *retained.Identities) Io.Cancelable!Result {
    if (try verify_source(io, memory, source)) |why| return .{ .failed = why };
    switch (try lock_state(io, memory, source)) {
        .absent, .uncertain, .not_regular => return .{ .failed = PREFIX ++ "restore lock identity is uncertain" },
        .foreign, .unreadable => return .{ .failed = PREFIX ++ "interrupted restore identity is not proven" },
        .owned => {},
    }
    if (!try retained.identity(io, memory, source.wt_saved_path, source.wt_repo, identities))
        return .{ .failed = PREFIX ++ "restored repository identity is uncertain" };
    return finish_check(io, memory, source, identities);
}

fn finish_check(io: Io, memory: []u8, source: *const Run, identities: *retained.Identities) Io.Cancelable!Result {
    if (try verify_source(io, memory, source)) |why| return .{ .failed = why };
    if (!try retained.identity(io, memory, source.wt_saved_path, source.wt_repo, identities))
        return .{ .failed = PREFIX ++ "restored directory identity is uncertain" };
    return .{ .save = .owner };
}

pub fn unlock(io: Io, memory: []u8, source: *const Run) Io.Cancelable!Result {
    std.debug.assert(source.wt_restoring);
    std.debug.assert(eql(u8, source.wt_path, source.wt_saved_path));
    if (try verify_source(io, memory, source)) |why| return .{ .failed = why };
    // Git's registry listing also reads the lock reason. Keep a known read failure
    // distinct from an unknown directory identity. No mutation precedes the ID checks.
    const lock = try lock_state(io, memory, source);
    if (lock == .unreadable) return .{ .failed = PREFIX ++ "restore lock state is uncertain" };
    var identities: retained.Identities = undefined;
    if (!try retained.identity(io, memory, source.wt_path, source.wt_repo, &identities))
        return .{ .failed = PREFIX ++ "restored directory identity is uncertain" };
    if (!same_identity(source, &identities))
        return .{ .failed = PREFIX ++ "restored directory identity is uncertain" };
    switch (try lock_state(io, memory, source)) {
        .absent => {},
        .not_regular => return .{ .failed = PREFIX ++ "restore lock is not regular owned metadata" },
        .foreign => return .{ .failed = PREFIX ++ "foreign worktree lock remains held" },
        .uncertain, .unreadable => return .{ .failed = PREFIX ++ "restore lock state is uncertain" },
        .owned => if (!try command(io, memory, source.wt_repo, &.{ "worktree", "unlock", "--", source.wt_path }))
            return .{ .failed = PREFIX ++ "restore lock could not be released" },
    }
    return .{ .save = .completion };
}

/// The last pool step copies includes only into the directory the owner saved.
pub fn confirm_owner(io: Io, memory: []u8, source: *const Run) Io.Cancelable!Result {
    if (try retained.validate(io, memory, source, .{})) |why| return .{ .failed = why.text() };
    var identities: retained.Identities = .{};
    const uncertain: Result = .{ .failed = PREFIX ++ "restored directory identity is uncertain" };
    if (!try retained.identity(io, memory, source.wt_path, source.wt_repo, &identities))
        return uncertain;
    if (!same_identity(source, &identities)) return uncertain;
    return .ready;
}

pub fn save_failure(save: Save) []const u8 {
    return switch (save) {
        .intent => PREFIX ++ "restoration intent could not be saved",
        .owner => PREFIX ++ "restored owner identity could not be saved",
        .completion => PREFIX ++ "restoration completion could not be saved",
    };
}

fn same_identity(source: *const Run, identities: *const retained.Identities) bool {
    return eql(u8, source.wt_identity, identities.tree()) and
        eql(u8, source.wt_admin_identity, identities.admin());
}

fn absent_failure(why: retained.Refusal) []const u8 {
    inline for (comptime std.enums.values(retained.Refusal)) |value| {
        if (why == value) return comptime PREFIX ++ value.text();
    }
    unreachable;
}

const PathState = enum { present, missing, uncertain };

fn path_state(io: Io, tree: []const u8) Io.Cancelable!PathState {
    const parent = std.fs.path.dirname(tree) orelse return .uncertain;
    // A stat of the whole path can report a non-directory parent as FileNotFound.
    const dir = Io.Dir.cwd().openDir(io, parent, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.Canceled => |canceled| return canceled,
        else => return .uncertain,
    };
    defer dir.close(io);
    _ = dir.statFile(io, std.fs.path.basename(tree), .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.Canceled => |canceled| return canceled,
        error.FileNotFound => return .missing,
        else => return .uncertain,
    };
    return .present;
}

fn canonical_parent(io: Io, tree: []const u8) Io.Cancelable!bool {
    const parent = std.fs.path.dirname(tree) orelse return false;
    var buffer: [Prep.PATH_MAX]u8 = undefined;
    const canonical = (try retained.canonical(io, parent, &buffer)) orelse return false;
    return eql(u8, parent, canonical);
}

fn verify_source(io: Io, memory: []u8, source: *const Run) Io.Cancelable!?[]const u8 {
    if (try retained.validate(io, memory, source, .{})) |why| return why.text();
    const checks = [_]struct { args: []const []const u8, want: []const u8 }{
        .{ .args = &.{ "rev-parse", "--verify", "HEAD^{commit}" }, .want = source.wt_tip },
        .{ .args = &.{ "rev-parse", "--abbrev-ref", "HEAD" }, .want = if (source.wt_branch.len == 0) "HEAD" else source.wt_branch },
        .{ .args = &.{ "status", "--porcelain", "--untracked-files=all" }, .want = "" },
        .{ .args = &.{ "ls-files", "-z", "--others", "--ignored", "--exclude-standard" }, .want = "" },
    };
    const changed = PREFIX ++ "interrupted restore source changed or checkout is incomplete; preserved it";
    for (checks) |check| {
        const data = (try output(io, memory, source.wt_saved_path, check.args)) orelse return changed;
        if (!eql(u8, std.mem.trimEnd(u8, data, "\r\n"), check.want)) return changed;
    }
    return null;
}

const Lock = enum { absent, not_regular, uncertain, unreadable, foreign, owned };

fn lock_state(io: Io, memory: []u8, source: *const Run) Io.Cancelable!Lock {
    const contents = (try output(io, memory, source.wt_saved_path, &.{
        "rev-parse", "--absolute-git-dir",
    })) orelse return .uncertain;
    const admin = std.mem.trimEnd(u8, contents, "\r\n");
    if (!std.fs.path.isAbsolute(admin)) return .uncertain;
    var path_buffer: [Prep.PATH_MAX + "/locked".len]u8 = undefined;
    const path = std.mem.print(&path_buffer, "{s}" ++ std.fs.path.sep_str ++ "locked", .{admin}) catch return .uncertain;
    const cwd = Io.Dir.cwd();
    const stat = cwd.statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.Canceled => |canceled| return canceled,
        error.FileNotFound => return .absent,
        else => return .uncertain,
    };
    if (stat.kind != .file) return .not_regular;
    const file = cwd.openFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.Canceled => |canceled| return canceled,
        else => return .unreadable,
    };
    defer file.close(io);
    const opened = file.stat(io) catch |err| switch (err) {
        error.Canceled => |canceled| return canceled,
        else => return .uncertain,
    };
    if (opened.kind != .file) return .not_regular;
    if (opened.inode != stat.inode) return .uncertain;
    var reader = file.reader(io, &.{});
    var fixed: std.heap.FixedBufferAllocator = .init(memory);
    const bytes = reader.interface.allocRemaining(fixed.allocator(), .limited(LOCK_BYTES_MAX)) catch |err| switch (err) {
        error.ReadFailed => switch (reader.err.?) {
            error.Canceled => |canceled| return canceled,
            else => return .unreadable,
        },
        error.OutOfMemory, error.StreamTooLong => return .unreadable,
    };
    var reason_buffer: [LOCK_BYTES_MAX]u8 = undefined;
    return if (eql(u8, std.mem.trim(u8, bytes, " \t\r\n"), lock_reason(source, &reason_buffer))) .owned else .foreign;
}

fn lock_reason(source: *const Run, buffer: *[LOCK_BYTES_MAX]u8) []const u8 {
    std.debug.assert(source.wt_ref.len <= REF_BYTES_MAX);
    std.debug.assert(source.wt_tip.len <= IDENTITY_BYTES_MAX);
    return std.mem.print(buffer, "ymir restore {s} {s}", .{ source.wt_ref, source.wt_tip }) catch unreachable;
}

fn command(io: Io, memory: []u8, dir: []const u8, args: []const []const u8) Io.Cancelable!bool {
    return (try output(io, memory, dir, args)) != null;
}

fn output(io: Io, memory: []u8, dir: []const u8, args: []const []const u8) Io.Cancelable!?[]const u8 {
    const result = retained.git(io, memory, dir, args) catch |err| switch (err) {
        error.Canceled => |canceled| return canceled,
        else => return null,
    };
    return switch (result) {
        .succeeded => |bytes| bytes,
        .failed => null,
    };
}
