//! Reads one text file of a `.ymir` folder: the path stays under its folder (a link that leaves
//! it is refused) and the size has a limit. Specializations and prompt overrides use it.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Read = union(enum) {
    ok: []const u8,
    not_found,
    /// A sentence that starts with the label of the file.
    refused: []const u8,
};

pub const Request = struct {
    /// The project root or the home folder; empty: no such tier.
    root: []const u8,
    /// The folder under `root`.
    rel_dir: []const u8,
    file_name: []const u8,
    /// Names the file in a refusal.
    label: []const u8,
    bytes_max: u32,
};

pub fn read(arena: Allocator, io: std.Io, request: Request) Allocator.Error!Read {
    if (request.root.len == 0) return .not_found;
    const label = request.label;
    const base_path = try std.fs.path.join(arena, &.{ request.root, request.rel_dir });
    var base_dir = std.Io.Dir.cwd().openDir(io, base_path, .{}) catch return .not_found;
    defer base_dir.close(io);

    var base_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = base_dir.realPath(io, &base_buffer) catch return .not_found;
    const base_real = base_buffer[0..base_len];
    var target_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const target_len = base_dir.realPathFile(
        io,
        request.file_name,
        &target_buffer,
    ) catch |err| switch (err) {
        error.FileNotFound => return .not_found,
        else => return .{ .refused = try arena.print(
            "{s}: cannot resolve path ({t})",
            .{ label, err },
        ) },
    };
    if (!is_confined_under(target_buffer[0..target_len], base_real)) {
        return .{ .refused = try arena.print(
            "{s}: symlink escapes {s}",
            .{ label, request.rel_dir },
        ) };
    }
    const bytes = base_dir.readFileAlloc(
        io,
        request.file_name,
        arena,
        .limited(@as(usize, request.bytes_max) + 1),
    ) catch |err| switch (err) {
        error.FileNotFound => return .not_found,
        error.StreamTooLong => return .{ .refused = try arena.print(
            "{s} exceeds {d} byte limit",
            .{ label, request.bytes_max },
        ) },
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .refused = try arena.print(
            "{s}: read failed ({t})",
            .{ label, err },
        ) },
    };
    return .{ .ok = bytes };
}

fn is_confined_under(candidate: []const u8, root: []const u8) bool {
    if (candidate.len <= root.len) return false;
    if (!std.mem.startsWith(u8, candidate, root)) return false;
    return candidate[root.len] == '/' or candidate[root.len] == '\\';
}
