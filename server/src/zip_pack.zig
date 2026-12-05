//! A deterministic zip writer for the release archive. The entries come in byte order of their
//! names, every entry has one fixed modification time, and an entry is deflated when that makes
//! it smaller, else stored. Equal inputs give equal bytes, so the sha256 of an archive is a
//! property of its files. There is no zip64: an archive stays below 4 GiB. The script library
//! binds `pack_folder` as `fs.zip`, and the release tool (tools/release/main.zig) packs with it;
//! std.zip reads what it writes.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Writer = Io.Writer;
const zip = std.zip;
const flate = std.compress.flate;

/// The most entries of one archive (the central directory counts them in a u16).
pub const ENTRIES_MAX: u32 = 4096;
/// The longest entry name.
pub const NAME_BYTES_MAX: u32 = 1024;
/// The largest entry: far above a release binary, and below the u32 size of a zip without zip64.
pub const ENTRY_BYTES_MAX: u32 = 1 << 30;
/// The largest archive: its offsets are u32 without zip64.
pub const ARCHIVE_BYTES_MAX: u64 = std.math.maxInt(u32);
/// The deepest folder that `pack_folder` walks.
pub const DEPTH_MAX: u32 = 16;
/// 1980-01-01 00:00:00, the first date of the DOS format: the time of every entry.
pub const DOS_DATE: u16 = (0 << 9) | (1 << 5) | 1;
pub const DOS_TIME: u16 = 0;
/// Version 2.0: deflate.
const VERSION_NEEDED: u16 = 20;
/// Made by Unix (3), version 2.0: unzip applies the mode in the high half of the external
/// attributes, so an executable stays one.
const VERSION_MADE_BY: u16 = (3 << 8) | 20;
const LOCAL_HEADER_BYTES: u32 = @sizeOf(zip.LocalFileHeader);
const CENTRAL_HEADER_BYTES: u32 = @sizeOf(zip.CentralDirectoryFileHeader);

comptime {
    assert(ENTRIES_MAX <= std.math.maxInt(u16));
    assert(NAME_BYTES_MAX <= std.math.maxInt(u16));
    assert(LOCAL_HEADER_BYTES == 30);
    assert(CENTRAL_HEADER_BYTES == 46);
}

/// The Unix mode of an entry.
pub const Mode = enum {
    file,
    executable,

    fn unix(mode: Mode) u32 {
        return switch (mode) {
            .file => 0o100644,
            .executable => 0o100755,
        };
    }
};

pub const Error = Allocator.Error || Writer.Error || error{
    TooManyEntries,
    NameInvalid,
    NameOrder,
    EntryTooLarge,
    ArchiveTooLarge,
};

/// One written entry, for the central directory. Its name is a range of `Encoder.names`.
const Record = struct {
    name_start: u32,
    name_len: u16,
    method: zip.CompressionMethod,
    mode: Mode,
    crc32: u32,
    compressed_size: u32,
    size: u32,
    offset: u32,
};

/// Writes the entries one by one, then the central directory. The caller passes the same
/// writer to each call.
pub const Encoder = struct {
    records: std.ArrayList(Record) = .empty,
    names: std.ArrayList(u8) = .empty,
    /// The bytes written so far: the offset of the next local header.
    offset: u64 = 0,

    pub fn deinit(encoder: *Encoder, gpa: Allocator) void {
        encoder.records.deinit(gpa);
        encoder.names.deinit(gpa);
        encoder.* = undefined;
    }

    fn name_of(encoder: *const Encoder, record: Record) []const u8 {
        return encoder.names.items[record.name_start..][0..record.name_len];
    }

    /// Writes one entry. Its name comes after the name of the entry before it in byte order.
    pub fn add(
        encoder: *Encoder,
        gpa: Allocator,
        out: *Writer,
        name: []const u8,
        data: []const u8,
        mode: Mode,
    ) Error!void {
        if (encoder.records.items.len >= ENTRIES_MAX) return error.TooManyEntries;
        if (!name_valid(name)) return error.NameInvalid;
        const count = encoder.records.items.len;
        if (count > 0) {
            const last = encoder.name_of(encoder.records.items[count - 1]);
            if (std.mem.order(u8, last, name) != .lt) return error.NameOrder;
        }
        if (data.len > ENTRY_BYTES_MAX) return error.EntryTooLarge;
        var deflated: Writer.Allocating = try .initCapacity(gpa, 4096);
        defer deflated.deinit();
        if (data.len > 0) {
            deflate(gpa, &deflated.writer, data) catch |err| switch (err) {
                // The only failure of an allocating writer.
                error.WriteFailed => return error.OutOfMemory,
                error.OutOfMemory => return error.OutOfMemory,
            };
        }
        const smaller = data.len > 0 and deflated.written().len < data.len;
        const method: zip.CompressionMethod = if (smaller) .deflate else .store;
        const body = if (smaller) deflated.written() else data;
        const entry_bytes = @as(u64, LOCAL_HEADER_BYTES) + name.len + body.len;
        if (encoder.offset + entry_bytes > ARCHIVE_BYTES_MAX) return error.ArchiveTooLarge;
        try encoder.records.ensureUnusedCapacity(gpa, 1);
        try encoder.names.ensureUnusedCapacity(gpa, name.len);
        const record: Record = .{
            .name_start = @intCast(encoder.names.items.len),
            .name_len = @intCast(name.len),
            .method = method,
            .mode = mode,
            .crc32 = std.hash.Crc32.hash(data),
            .compressed_size = @intCast(body.len),
            .size = @intCast(data.len),
            .offset = @intCast(encoder.offset),
        };
        try out.writeStruct(zip.LocalFileHeader{
            .signature = zip.local_file_header_sig,
            .version_needed_to_extract = VERSION_NEEDED,
            .flags = @bitCast(@as(u16, 0)),
            .compression_method = record.method,
            .last_modification_time = DOS_TIME,
            .last_modification_date = DOS_DATE,
            .crc32 = record.crc32,
            .compressed_size = record.compressed_size,
            .uncompressed_size = record.size,
            .filename_len = record.name_len,
            .extra_len = 0,
        }, .little);
        try out.writeAll(name);
        try out.writeAll(body);
        encoder.records.appendAssumeCapacity(record);
        encoder.names.appendSliceAssumeCapacity(name);
        encoder.offset += entry_bytes;
    }

    /// Writes the central directory and the end record. Flushing `out` is the caller's.
    pub fn finish(encoder: *Encoder, out: *Writer) Error!void {
        const directory_offset = encoder.offset;
        var directory_bytes: u64 = 0;
        for (encoder.records.items) |record| {
            directory_bytes += CENTRAL_HEADER_BYTES + record.name_len;
        }
        const end_bytes = @sizeOf(zip.EndRecord);
        if (directory_offset + directory_bytes + end_bytes > ARCHIVE_BYTES_MAX) {
            return error.ArchiveTooLarge;
        }
        for (encoder.records.items) |record| {
            try out.writeStruct(zip.CentralDirectoryFileHeader{
                .signature = zip.central_file_header_sig,
                .version_made_by = VERSION_MADE_BY,
                .version_needed_to_extract = VERSION_NEEDED,
                .flags = @bitCast(@as(u16, 0)),
                .compression_method = record.method,
                .last_modification_time = DOS_TIME,
                .last_modification_date = DOS_DATE,
                .crc32 = record.crc32,
                .compressed_size = record.compressed_size,
                .uncompressed_size = record.size,
                .filename_len = record.name_len,
                .extra_len = 0,
                .comment_len = 0,
                .disk_number = 0,
                .internal_file_attributes = 0,
                .external_file_attributes = record.mode.unix() << 16,
                .local_file_header_offset = record.offset,
            }, .little);
            try out.writeAll(encoder.name_of(record));
        }
        const count: u16 = @intCast(encoder.records.items.len);
        try out.writeStruct(zip.EndRecord{
            .signature = zip.end_record_sig,
            .disk_number = 0,
            .central_directory_disk_number = 0,
            .record_count_disk = count,
            .record_count_total = count,
            .central_directory_size = @intCast(directory_bytes),
            .central_directory_offset = @intCast(directory_offset),
            .comment_len = 0,
        }, .little);
        encoder.offset += directory_bytes + end_bytes;
    }
};

/// A relative path of `/`-separated parts: no empty, `.` or `..` part and no `\`.
pub fn name_valid(name: []const u8) bool {
    if (name.len == 0 or name.len > NAME_BYTES_MAX) return false;
    if (std.mem.findScalar(u8, name, '\\') != null) return false;
    var parts = std.mem.splitScalar(u8, name, '/');
    while (parts.next()) |part| {
        if (part.len == 0) return false;
        if (std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
    }
    return true;
}

/// Raw deflate of `data` to `out`, at the default level.
fn deflate(gpa: Allocator, out: *Writer, data: []const u8) (Allocator.Error || Writer.Error)!void {
    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);
    // About 224 KiB of tables: on the heap, not the stack.
    const compress = try gpa.create(flate.Compress);
    defer gpa.destroy(compress);
    compress.* = try flate.Compress.init(out, window, .raw, .default);
    try compress.writer.writeAll(data);
    try compress.finish();
}

pub const PackError = Error || Io.Dir.OpenError || Io.Dir.Iterator.Error || Io.File.OpenError ||
    Io.Dir.ReadFileAllocError || Io.Dir.StatFileError || Io.File.Writer.Error ||
    error{ TooDeep, EntryKind };

/// Packs every file under `folder_path` into the zip file `archive_path` (replaced), each named
/// FOLDER/PATH with FOLDER the last part of `folder_path`, in byte order of the names. An
/// executable file (an execute bit, or `.exe` where files have no such bit) gets the mode 755,
/// any other 644. A link or another kind of entry is an error: a release holds plain files.
pub fn pack_folder(
    gpa: Allocator,
    io: Io,
    folder_path: []const u8,
    archive_path: []const u8,
) PackError!void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const prefix = std.fs.path.basename(folder_path);
    if (!name_valid(prefix)) return error.NameInvalid;
    var folder = try Io.Dir.cwd().openDir(io, folder_path, .{ .iterate = true });
    defer folder.close(io);
    const files = try list_files(arena, io, folder);
    std.mem.sort([]const u8, files, {}, less);
    const file = try Io.Dir.cwd().createFile(io, archive_path, .{});
    defer file.close(io);
    var buffer: [64 * 1024]u8 = undefined;
    var file_writer = file.writer(io, &buffer);
    var encoder: Encoder = .{};
    defer encoder.deinit(gpa);
    for (files) |relative| {
        const name = try arena.print("{s}/{s}", .{ prefix, relative });
        const data = try folder.readFileAlloc(io, relative, gpa, .limited(ENTRY_BYTES_MAX));
        defer gpa.free(data);
        const stat = try folder.statFile(io, relative, .{});
        const mode = mode_of(stat.permissions, relative);
        encoder.add(gpa, &file_writer.interface, name, data, mode) catch |err| switch (err) {
            error.WriteFailed => return file_writer.err orelse error.WriteFailed,
            else => |rest| return rest,
        };
    }
    encoder.finish(&file_writer.interface) catch |err| switch (err) {
        error.WriteFailed => return file_writer.err orelse error.WriteFailed,
        else => |rest| return rest,
    };
    file_writer.interface.flush() catch return file_writer.err orelse error.WriteFailed;
}

fn less(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

fn mode_of(permissions: Io.File.Permissions, name: []const u8) Mode {
    if (comptime Io.File.Permissions.has_executable_bit) {
        return if (permissions.toMode() & 0o111 != 0) .executable else .file;
    }
    return if (std.mem.endsWith(u8, name, ".exe")) .executable else .file;
}

/// The files under `folder` as `/`-separated relative paths, in no order.
pub fn list_files(arena: Allocator, io: Io, folder: Io.Dir) ![][]const u8 {
    var files: std.ArrayList([]const u8) = .empty;
    // The folders still to read, as relative paths; "" is `folder` itself.
    var pending: std.ArrayList([]const u8) = .empty;
    try pending.append(arena, "");
    var folders_read: u32 = 0;
    while (pending.pop()) |relative| {
        folders_read += 1;
        if (folders_read > ENTRIES_MAX) return error.TooManyEntries;
        var dir = try folder.openDir(io, if (relative.len == 0) "." else relative, .{
            .iterate = true,
        });
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (files.items.len + pending.items.len >= ENTRIES_MAX) return error.TooManyEntries;
            const path = if (relative.len == 0)
                try arena.dupe(u8, entry.name)
            else
                try arena.print("{s}/{s}", .{ relative, entry.name });
            switch (entry.kind) {
                .file => try files.append(arena, path),
                .directory => {
                    if (std.mem.countScalar(u8, path, '/') + 1 >= DEPTH_MAX) return error.TooDeep;
                    try pending.append(arena, path);
                },
                else => return error.EntryKind,
            }
        }
    }
    return files.items;
}

const testing = std.testing;

/// The external attributes of the central header at `offset` of `bytes`.
fn external_attributes(bytes: []const u8, offset: usize) u32 {
    return std.mem.readInt(u32, bytes[offset + 38 ..][0..4], .little);
}

test "zip pack: a folder round trip through std.zip, with modes, order and the same bytes twice" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "pack/sub");
    const text: [2000]u8 = @splat('y');
    var noise: [300]u8 = undefined;
    var prng: std.Random.DefaultPrng = .init(7);
    prng.random().bytes(&noise);
    try tmp.dir.writeFile(io, .{ .sub_path = "pack/b.txt", .data = &text });
    try tmp.dir.writeFile(io, .{ .sub_path = "pack/a.bin", .data = &noise });
    try tmp.dir.writeFile(io, .{ .sub_path = "pack/empty", .data = "" });
    try tmp.dir.writeFile(io, .{
        .sub_path = "pack/sub/tool",
        .data = "#!/bin/sh\n",
        .flags = .{ .permissions = .executable_file },
    });
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const folder = try std.fs.path.join(gpa, &.{ root, "pack" });
    defer gpa.free(folder);
    const one = try std.fs.path.join(gpa, &.{ root, "one.zip" });
    defer gpa.free(one);
    const two = try std.fs.path.join(gpa, &.{ root, "two.zip" });
    defer gpa.free(two);
    try pack_folder(gpa, io, folder, one);
    try pack_folder(gpa, io, folder, two);
    const one_bytes = try tmp.dir.readFileAlloc(io, "one.zip", gpa, .limited(1 << 20));
    defer gpa.free(one_bytes);
    const two_bytes = try tmp.dir.readFileAlloc(io, "two.zip", gpa, .limited(1 << 20));
    defer gpa.free(two_bytes);
    try testing.expectEqualSlices(u8, one_bytes, two_bytes);

    const file = try tmp.dir.openFile(io, "one.zip", .{});
    defer file.close(io);
    var read_buffer: [4096]u8 = undefined;
    var reader = file.reader(io, &read_buffer);
    var iterator = try zip.Iterator.init(&reader);
    const names = [_][]const u8{ "pack/a.bin", "pack/b.txt", "pack/empty", "pack/sub/tool" };
    const contents = [_][]const u8{ &noise, &text, "", "#!/bin/sh\n" };
    const methods = [_]zip.CompressionMethod{ .store, .deflate, .store, .store };
    const modes = [_]u32{ 0o100644, 0o100644, 0o100644, 0o100755 };
    var name_buffer: [NAME_BYTES_MAX]u8 = undefined;
    for (names, contents, methods, modes) |name, content, method, mode| {
        const entry = (try iterator.next()).?;
        try testing.expectEqualStrings(name, try entry.getFilename(&reader, &name_buffer, .{}));
        try testing.expectEqual(method, entry.compression_method);
        try testing.expectEqual(DOS_DATE, entry.last_modification_date);
        try testing.expectEqual(DOS_TIME, entry.last_modification_time);
        try testing.expectEqual(std.hash.Crc32.hash(content), entry.crc32);
        var data: Writer.Allocating = .init(gpa);
        defer data.deinit();
        try entry.extractTo(&reader, &data.writer);
        try testing.expectEqualSlices(u8, content, data.written());
        if (comptime Io.File.Permissions.has_executable_bit) {
            const offset: usize = @intCast(entry.header_zip_offset);
            try testing.expectEqual(mode, external_attributes(one_bytes, offset) >> 16);
        }
    }
    try testing.expectEqual(null, try iterator.next());
    // std.zip unpacks it into a folder of the same files.
    try tmp.dir.createDirPath(io, "out");
    var out_dir = try tmp.dir.openDir(io, "out", .{});
    defer out_dir.close(io);
    try zip.extract(out_dir, &reader, .{});
    const unpacked = try out_dir.readFileAlloc(io, "pack/b.txt", gpa, .limited(1 << 20));
    defer gpa.free(unpacked);
    try testing.expectEqualStrings(&text, unpacked);
}

test "zip pack: bad names, names out of order and the entry limit fail before a write" {
    const gpa = testing.allocator;
    var out: Writer.Allocating = .init(gpa);
    defer out.deinit();
    var encoder: Encoder = .{};
    defer encoder.deinit(gpa);
    const bad = [_][]const u8{ "", "/a", "a/../b", "..", "./a", "a//b", "a/", "a\\b" };
    for (bad) |name| {
        try testing.expectError(error.NameInvalid, encoder.add(gpa, &out.writer, name, "x", .file));
    }
    try testing.expectEqual(0, out.written().len);
    try encoder.add(gpa, &out.writer, "b", "x", .file);
    try testing.expectError(error.NameOrder, encoder.add(gpa, &out.writer, "a", "x", .file));
    try testing.expectError(error.NameOrder, encoder.add(gpa, &out.writer, "b", "x", .file));
    var name_buffer: [8]u8 = undefined;
    for (1..ENTRIES_MAX) |index| {
        const name = try std.mem.print(&name_buffer, "c{d:0>4}", .{index});
        try encoder.add(gpa, &out.writer, name, "", .file);
    }
    const written = out.written().len;
    const last = encoder.add(gpa, &out.writer, "d", "", .file);
    try testing.expectError(error.TooManyEntries, last);
    try testing.expectEqual(written, out.written().len);
    try encoder.finish(&out.writer);
    try testing.expectEqual(@as(u64, out.written().len), encoder.offset);
}

test "zip pack: a link in the folder is an error" {
    // skip: platform lacks POSIX symlink/executable bits.
    if (comptime !Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "pack");
    try tmp.dir.symLink(io, "elsewhere", "pack/link", .{});
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const folder = try std.fs.path.join(gpa, &.{ root, "pack" });
    defer gpa.free(folder);
    const archive = try std.fs.path.join(gpa, &.{ root, "a.zip" });
    defer gpa.free(archive);
    try testing.expectError(error.EntryKind, pack_folder(gpa, io, folder, archive));
}
