//! Resolves a selected project file for the system file manager.
const std = @import("std");
const builtin = @import("builtin");

const PATH_BYTES_MAX = 1024;
const PARTS_MAX = 128;

pub const RevealError = std.mem.Allocator.Error || std.Io.Dir.OpenError || error{
    TooLong,
    Absolute,
    Drive,
    Parent,
    NulByte,
    TooDeep,
    Missing,
    Skipped,
    Refused,
};

/// Resolve a reveal request only while the path is a confined regular project file
/// with no symbolic link on any path component.
pub fn reveal_path(
    io: std.Io,
    arena: std.mem.Allocator,
    root: []const u8,
    relative: []const u8,
) RevealError![]const u8 {
    var parts_buf: [PARTS_MAX][]const u8 = undefined;
    const parts = try split_confined(relative, &parts_buf);
    if (parts.len == 0) return error.Skipped;

    var dir = try std.Io.Dir.cwd().openDir(io, root, .{});
    defer dir.close(io);

    for (parts[0 .. parts.len - 1]) |part| {
        const next = dir.openDir(io, part, .{ .follow_symlinks = false }) catch |err| {
            return map_open_err(err);
        };
        dir.close(io);
        dir = next;
    }

    const leaf = parts[parts.len - 1];
    const stat = dir.statFile(io, leaf, .{ .follow_symlinks = false }) catch |err| {
        return map_stat_err(err);
    };
    if (stat.kind != .file) return error.Skipped;
    return std.fs.path.join(arena, &.{ root, relative });
}

fn split_confined(
    path: []const u8,
    buffer: *[PARTS_MAX][]const u8,
) error{ TooLong, Absolute, Drive, Parent, NulByte, TooDeep }![]const []const u8 {
    if (path.len > PATH_BYTES_MAX) return error.TooLong;
    if (std.mem.findScalar(u8, path, 0) != null) return error.NulByte;
    const is_win = builtin.os.tag == .windows;
    const separators: []const u8 = if (is_win) "/\\" else "/";
    if (path.len > 0 and std.mem.findScalar(u8, separators, path[0]) != null) {
        return error.Absolute;
    }
    var count: usize = 0;
    var it = std.mem.splitAny(u8, path, separators);
    while (it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) return error.Parent;
        if (is_win and std.mem.findScalar(u8, part, ':') != null) return error.Drive;
        if (count == PARTS_MAX) return error.TooDeep;
        buffer[count] = part;
        count += 1;
    }
    return buffer[0..count];
}

fn map_open_err(err: std.Io.Dir.OpenError) RevealError {
    return switch (err) {
        error.FileNotFound => error.Missing,
        error.NotDir, error.SymLinkLoop => error.Skipped,
        error.AccessDenied, error.PermissionDenied => error.Refused,
        else => err,
    };
}

fn map_stat_err(err: std.Io.Dir.StatFileError) RevealError {
    return switch (err) {
        error.FileNotFound => error.Missing,
        error.NotDir, error.SymLinkLoop => error.Skipped,
        error.AccessDenied, error.PermissionDenied => error.Refused,
        else => error.Skipped,
    };
}
