//! Packs a release folder for `zig build release` (build.zig add_release):
//!
//!   release-pack FOLDER ARCHIVE SUMS
//!
//! writes FOLDER/SHA256SUMS with the sha256 of every other file of FOLDER (the format of
//! `sha256sum -c`), packs FOLDER into the zip ARCHIVE (server/src/zip_pack.zig), then puts the
//! archive's sha256 in SUMS. A line of another archive in SUMS stays.
// no reference test: tools/release.lua has no test of its sums or zip step (grep "SHA256SUMS" in
// server/src and tools). The proof is the release check on Windows: Expand-Archive unpacks the
// zip and Get-FileHash matches each line of the folder's SHA256SUMS.
const std = @import("std");
const zip_pack = @import("zip_pack");

const SUMS_NAME = "SHA256SUMS";
/// The largest SUMS file that is read.
const SUMS_BYTES_MAX = 1 << 20;
/// The most lines of SUMS.
const LINES_MAX = 4096;
/// The length of `HEX  ` before the file name of a sums line.
const NAME_START = 64 + 2;

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const gpa = init.gpa;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 4) {
        std.log.err("usage: release-pack FOLDER ARCHIVE SUMS", .{});
        return 2;
    }
    const folder_path, const archive_path, const sums_path = .{ args[1], args[2], args[3] };
    const cwd = std.Io.Dir.cwd();

    var folder = try cwd.openDir(io, folder_path, .{ .iterate = true });
    defer folder.close(io);
    const files = try zip_pack.list_files(arena, io, folder);
    std.mem.sort([]const u8, files, {}, less);
    var sums: std.Io.Writer.Allocating = .init(arena);
    for (files) |name| {
        if (std.mem.eql(u8, name, SUMS_NAME)) continue;
        const data = try folder.readFileAlloc(io, name, gpa, .limited(zip_pack.ENTRY_BYTES_MAX));
        defer gpa.free(data);
        try sums.writer.print("{s}  {s}\n", .{ &sha256_hex(data), name });
    }
    try folder.writeFile(io, .{ .sub_path = SUMS_NAME, .data = sums.written() });

    try zip_pack.pack_folder(gpa, io, folder_path, archive_path);
    const archive = try cwd.readFileAlloc(io, archive_path, gpa, .limited(std.math.maxInt(u32)));
    const archive_line = try arena.print("{s}  {s}", .{
        &sha256_hex(archive),
        std.fs.path.basename(archive_path),
    });
    gpa.free(archive);

    // The lines of the other archives stay; the line of this one is new.
    const old = cwd.readFileAlloc(io, sums_path, arena, .limited(SUMS_BYTES_MAX)) catch |err|
        switch (err) {
            error.FileNotFound => "",
            else => |rest| return rest,
        };
    var lines: std.ArrayList([]const u8) = .empty;
    try lines.append(arena, archive_line);
    var old_lines = std.mem.tokenizeScalar(u8, old, '\n');
    while (old_lines.next()) |line| {
        if (line.len <= NAME_START) continue;
        if (std.mem.eql(u8, line[NAME_START..], archive_line[NAME_START..])) continue;
        if (lines.items.len >= LINES_MAX) return error.TooManyLines;
        try lines.append(arena, line);
    }
    std.mem.sort([]const u8, lines.items, {}, less_by_name);
    var out: std.Io.Writer.Allocating = .init(arena);
    for (lines.items) |line| try out.writer.print("{s}\n", .{line});
    try cwd.writeFile(io, .{ .sub_path = sums_path, .data = out.written() });

    var stdout_buffer: [512]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &stdout_buffer);
    try stdout.interface.print("release: {s}\n", .{archive_line});
    try stdout.interface.flush();
    return 0;
}

fn sha256_hex(data: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

fn less(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

fn less_by_name(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a[NAME_START..], b[NAME_START..]) == .lt;
}
