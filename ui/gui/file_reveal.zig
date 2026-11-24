//! Resolves a selected project file for the system file manager.
const std = @import("std");
const confine = @import("project_paths");

/// Resolve a reveal request only while the path is still a regular project file.
pub fn reveal_path(
    io: std.Io,
    arena: std.mem.Allocator,
    root: []const u8,
    relative: []const u8,
) (std.mem.Allocator.Error || std.Io.Dir.OpenError || confine.OpenError)![]const u8 {
    const dir = try std.Io.Dir.cwd().openDir(io, root, .{});
    defer dir.close(io);
    if (try confine.kind_of(io, dir, relative) != .file) return error.Skipped;
    return std.fs.path.join(arena, &.{ root, relative });
}
