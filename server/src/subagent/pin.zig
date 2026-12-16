//! The pinned subagent binary. A subagent runs the host's own build, never a newer file at the
//! same path: the build renames a new binary over the old path, so a subagent that starts or
//! resumes after a rebuild would else run the new build under the old host.
//!
//! The pin is `<subagents dir>/bin/<build id>/<binary name>`: the host's
//! binary's contents, copied from the handle held at project open. The fff library that sits beside
//! the host's binary goes beside the pin the same way: the fff loader looks in the binary's
//! folder; a library that does not go there is logged, and the pin has none. The folder is
//! made as `<build id>.tmp-<tag>` and renamed into place, so a folder that exists is complete
//! and is reused. Any other failure is an error; the caller writes one stderr line and runs
//! the unpinned path. Session runners are not pinned.

const std = @import("std");
const Io = std.Io;
const File = Io.File;
const fff = @import("../search/fff.zig");

/// The longest pin path.
pub const PATH_MAX = 1024;
/// The most `bin` entries that one prune removes.
pub const PRUNE_MAX = 64;
/// The build id of a build made without `-Dbuild_id`.
pub const DEV_ID = "dev";

pub const Error = error{ NameTooLong, PinFailed };

/// The build id of the pin: `configured`, or for a dev build `dev-<size hex>-<mtime ns
/// hex>` of the binary, so two dev builds never share a pin.
pub fn build_id(buffer: []u8, configured: []const u8, stat: File.Stat) Error![]const u8 {
    if (configured.len != 0 and !std.mem.eql(u8, configured, DEV_ID)) return configured;
    const mtime: u128 = @intCast(@max(0, stat.mtime.nanoseconds));
    return std.mem.print(
        buffer,
        "{s}-{x}-{x}",
        .{ DEV_ID, stat.size, mtime },
    ) catch error.NameTooLong;
}

const Image = struct {
    file: File,
    stat: File.Stat,

    fn open(io: Io, path: []const u8) Error!Image {
        const file = Io.Dir.cwd().openFile(io, path, .{}) catch return error.PinFailed;
        errdefer file.close(io);
        const stat = file.stat(io) catch return error.PinFailed;
        if (stat.kind != .file) return error.PinFailed;
        return .{ .file = file, .stat = stat };
    }

    fn install(image: Image, io: Io, target: []const u8) Error!void {
        const out = Io.Dir.cwd().createFile(io, target, .{
            .exclusive = true,
            .permissions = image.stat.permissions,
        }) catch return error.PinFailed;
        defer out.close(io);
        var reader = image.file.reader(io, &.{});
        reader.size = image.stat.size;
        var buffer: [4096]u8 = undefined;
        var writer = out.writer(io, &buffer);
        const n = writer.interface.sendFileAll(&reader, .limited(image.stat.size)) catch
            return error.PinFailed;
        if (n != image.stat.size) return error.PinFailed;
        writer.flush() catch return error.PinFailed;
    }
};

/// The project owns these two files from open until pin installation or close.
pub const Source = struct {
    image: Image,
    library: ?Image,

    pub fn open(io: Io, exe: []const u8) Error!Source {
        const image = try Image.open(io, exe);
        var path_buffer: [PATH_MAX]u8 = undefined;
        const library = std.mem.print(&path_buffer, "{s}" ++ std.fs.path.sep_str ++
            fff.LIBRARY_NAME, .{std.fs.path.dirname(exe) orelse "."}) catch
            return .{ .image = image, .library = null };
        return .{ .image = image, .library = Image.open(io, library) catch null };
    }

    pub fn close(source: Source, io: Io) void {
        if (source.library) |library| library.file.close(io);
        source.image.file.close(io);
    }
};

/// Pins `exe` into `subagents_dir` under `id` and returns the pinned path (in `buffer`).
/// `tag` makes the temporary folder name unique to this caller (a pid or a seed).
pub fn pin(
    source: Source,
    io: Io,
    buffer: []u8,
    subagents_dir: []const u8,
    exe: []const u8,
    id: []const u8,
    tag: u64,
) Error![]const u8 {
    const cwd = Io.Dir.cwd();
    const sep = std.fs.path.sep_str;
    const base = std.fs.path.basename(exe);
    const final = std.mem.print(buffer, "{s}" ++ sep ++ "bin" ++ sep ++ "{s}" ++ sep ++
        "{s}", .{ subagents_dir, id, base }) catch return error.NameTooLong;
    if (cwd.statFile(io, final, .{})) |_| return final else |_| {}

    var dir_buffer: [PATH_MAX]u8 = undefined;
    const dir = std.mem.print(&dir_buffer, "{s}" ++ sep ++ "bin" ++ sep ++
        "{s}", .{ subagents_dir, id }) catch return error.NameTooLong;
    var tmp_buffer: [PATH_MAX]u8 = undefined;
    const tmp = std.mem.print(
        &tmp_buffer,
        "{s}.tmp-{x}",
        .{ dir, tag },
    ) catch return error.NameTooLong;
    var file_buffer: [PATH_MAX]u8 = undefined;
    const tmp_file = std.mem.print(&file_buffer, "{s}" ++ sep ++
        "{s}", .{ tmp, base }) catch return error.NameTooLong;

    drop_tmp(io, tmp);
    cwd.createDirPath(io, tmp) catch return error.PinFailed;
    errdefer drop_tmp(io, tmp);
    try source.image.install(io, tmp_file);
    if (source.library) |library| {
        const target = std.mem.print(&file_buffer, "{s}" ++ sep ++ fff.LIBRARY_NAME, .{tmp}) catch
            return error.NameTooLong;
        library.install(io, target) catch |err| {
            cwd.deleteFile(io, target) catch |e| {
                if (e != error.FileNotFound) return error.PinFailed;
            };
            std.log.warn("subagents: the pin has no fff library: {t}", .{err});
        };
    }
    cwd.rename(tmp, cwd, dir, io) catch {
        // Another host made the same pin first: its folder is complete.
        if (cwd.statFile(io, final, .{})) |_| {
            drop_tmp(io, tmp);
            return final;
        } else |_| return error.PinFailed;
    };
    return final;
}

/// Removes a temporary pin folder. A failure leaves a stray folder that a later pin with
/// the same tag removes; the log names it.
fn drop_tmp(io: Io, tmp: []const u8) void {
    Io.Dir.cwd().deleteTree(io, tmp) catch |err|
        std.log.warn("subagents: the pin folder {s} was not removed: {t}", .{ tmp, err });
}

/// Removes every entry of `<subagents dir>/bin` except `keep` (a build id). Call it only when
/// no other live scheduler uses the subagents dir. A running subagent keeps its open file.
/// Returns the count removed.
pub fn prune(io: Io, subagents_dir: []const u8, keep: []const u8) u32 {
    var path_buffer: [PATH_MAX]u8 = undefined;
    const bin = std.mem.print(&path_buffer, "{s}" ++ std.fs.path.sep_str ++
        "bin", .{subagents_dir}) catch return 0;
    var folder = Io.Dir.cwd().openDir(io, bin, .{ .iterate = true }) catch return 0;
    defer folder.close(io);
    // Names first, then removal: a folder does not change under its own iterator.
    var names: [PRUNE_MAX][std.fs.max_name_bytes]u8 = undefined;
    var lengths: [PRUNE_MAX]usize = undefined;
    var count: usize = 0;
    var iterator = folder.iterate();
    while (count < PRUNE_MAX) {
        const entry = (iterator.next(io) catch break) orelse break;
        if (std.mem.eql(u8, entry.name, keep)) continue;
        if (entry.name.len > std.fs.max_name_bytes) continue;
        @memcpy(names[count][0..entry.name.len], entry.name);
        lengths[count] = entry.name.len;
        count += 1;
    }
    var removed: u32 = 0;
    for (names[0..count], lengths[0..count]) |*name, length| {
        folder.deleteTree(io, name[0..length]) catch continue;
        removed += 1;
    }
    return removed;
}

const testing = std.testing;

fn tmp_path(buffer: []u8, tmp: *const testing.TmpDir) []const u8 {
    return std.mem.print(buffer, ".zig-cache" ++ std.fs.path.sep_str ++ "tmp" ++
        std.fs.path.sep_str ++ "{s}", .{&tmp.sub_path}) catch unreachable;
}

test "subagents pin: the pin is the host's own binary, made once and reused; prune keeps it" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [PATH_MAX]u8 = undefined;
    const root = tmp_path(&root_buffer, &tmp);
    const exe = try std.process.executablePathAlloc(io, testing.allocator);
    defer testing.allocator.free(exe);
    const source = try Io.Dir.cwd().statFile(io, exe, .{});

    var id_buffer: [128]u8 = undefined;
    const id = try build_id(&id_buffer, DEV_ID, source);
    try testing.expect(std.mem.startsWith(u8, id, "dev-"));
    try testing.expectEqualStrings("b42", try build_id(&id_buffer, "b42", source));

    var buffer: [PATH_MAX]u8 = undefined;
    const source1 = try Source.open(io, exe);
    defer source1.close(io);
    const pinned = try pin(source1, io, &buffer, root, exe, id, 1);
    try testing.expect(std.mem.endsWith(u8, pinned, std.fs.path.basename(exe)));
    const stat = try Io.Dir.cwd().statFile(io, pinned, .{});
    try testing.expectEqual(source.size, stat.size);
    try testing.expectEqual(1, stat.nlink);

    // The folder exists, so a second pin reuses it and leaves no temporary folder.
    var again_buffer: [PATH_MAX]u8 = undefined;
    try testing.expectEqualStrings(pinned, try pin(source1, io, &again_buffer, root, exe, id, 2));
    var leftover_buffer: [PATH_MAX]u8 = undefined;
    const leftover = try std.mem.print(&leftover_buffer, "{s}/bin/{s}.tmp-2", .{ root, id });
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, leftover, .{}));

    try tmp.dir.createDirPath(io, "bin/old-build");
    try testing.expectEqual(@as(u32, 1), prune(io, root, id));
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "bin/old-build", .{}));
    _ = try Io.Dir.cwd().statFile(io, pinned, .{});
}

// reference: src/subagent_host/runner_pin_test.odin:13
// The reference's runner_pin also prunes; here the host calls prune after pin (host/subagents.zig).
test "subagents pin: reference test_runner_pin: pin, library, stale folder, reuse, missing source" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [PATH_MAX]u8 = undefined;
    const root = tmp_path(&root_buffer, &tmp);
    const sep = std.fs.path.sep_str;
    try tmp.dir.createDirPath(io, "build");
    try tmp.dir.createDirPath(io, "subagents/bin/oldbuild");
    try tmp.dir.writeFile(io, .{ .sub_path = "build/ymir-server", .data = "binary v1" });
    try tmp.dir.writeFile(io, .{ .sub_path = "build/" ++ fff.LIBRARY_NAME, .data = "library v1" });
    const stale_file = "subagents/bin/oldbuild/ymir-server";
    try tmp.dir.writeFile(io, .{ .sub_path = stale_file, .data = "binary v0" });
    var src_buffer: [PATH_MAX]u8 = undefined;
    const in_build = "{s}" ++ sep ++ "build" ++ sep ++ "ymir-server";
    const src = try std.mem.print(&src_buffer, in_build, .{root});
    var dir_buffer: [PATH_MAX]u8 = undefined;
    const dir = try std.mem.print(&dir_buffer, "{s}" ++ sep ++ "subagents", .{root});
    var bin_buffer: [PATH_MAX]u8 = undefined;
    const bin = try std.mem.print(&bin_buffer, "{s}" ++ sep ++ "bin", .{dir});

    const source = try Source.open(io, src);
    defer source.close(io);
    var id_buffer: [128]u8 = undefined;
    const id = try build_id(&id_buffer, DEV_ID, source.image.stat);
    var buffer: [PATH_MAX]u8 = undefined;
    const pinned = try pin(source, io, &buffer, dir, src, id, 1);
    _ = prune(io, dir, id);
    try testing.expect(std.mem.startsWith(u8, pinned, bin));
    try testing.expectEqualStrings("ymir-server", std.fs.path.basename(pinned));
    var content_buffer: [64]u8 = undefined;
    const got = try Io.Dir.cwd().readFile(io, pinned, &content_buffer);
    try testing.expectEqualStrings("binary v1", got);
    var library_buffer: [PATH_MAX]u8 = undefined;
    const library = try std.mem.print(&library_buffer, "{s}" ++ sep ++ fff.LIBRARY_NAME, .{
        std.fs.path.dirname(pinned).?,
    });
    const got_library = try Io.Dir.cwd().readFile(io, library, &content_buffer);
    try testing.expectEqualStrings("library v1", got_library);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, stale_file, .{}));
    try testing.expectError(
        error.FileNotFound,
        tmp.dir.statFile(io, "subagents/bin/oldbuild", .{}),
    );

    var again_buffer: [PATH_MAX]u8 = undefined;
    const again = try pin(source, io, &again_buffer, dir, src, id, 1);
    _ = prune(io, dir, id);
    try testing.expectEqualStrings(pinned, again);
    var folder = try tmp.dir.openDir(io, "subagents/bin", .{ .iterate = true });
    defer folder.close(io);
    var entries: u32 = 0;
    var iterator = folder.iterate();
    while (try iterator.next(io)) |_| entries += 1;
    try testing.expectEqual(1, entries);

    var none_buffer: [PATH_MAX]u8 = undefined;
    const in_none = "{s}" ++ sep ++ "build" ++ sep ++ "none";
    const none = try std.mem.print(&none_buffer, in_none, .{root});
    try testing.expectError(error.PinFailed, Source.open(io, none));
}

test "subagents pin: the fff library beside the host's binary goes beside the pin" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [PATH_MAX]u8 = undefined;
    const root = tmp_path(&root_buffer, &tmp);
    try tmp.dir.createDirPath(io, "build");
    try tmp.dir.createDirPath(io, "bare");
    try tmp.dir.writeFile(io, .{ .sub_path = "build/ymir-server", .data = "server v1" });
    try tmp.dir.writeFile(io, .{ .sub_path = "build/" ++ fff.LIBRARY_NAME, .data = "library v1" });
    try tmp.dir.writeFile(io, .{ .sub_path = "bare/ymir-server", .data = "server v2" });
    const sep = std.fs.path.sep_str;

    var exe_buffer: [PATH_MAX]u8 = undefined;
    const beside = "{s}" ++ sep ++ fff.LIBRARY_NAME;
    const in_build = "{s}" ++ sep ++ "build" ++ sep ++ "ymir-server";
    const exe = try std.mem.print(&exe_buffer, in_build, .{root});
    var buffer: [PATH_MAX]u8 = undefined;
    const source2 = try Source.open(io, exe);
    defer source2.close(io);
    const pinned = try pin(source2, io, &buffer, root, exe, "b1", 1);
    var library_buffer: [PATH_MAX]u8 = undefined;
    const pin_dir = std.fs.path.dirname(pinned).?;
    const library = try std.mem.print(&library_buffer, beside, .{pin_dir});
    var content_buffer: [64]u8 = undefined;
    const library_content = try Io.Dir.cwd().readFile(io, library, &content_buffer);
    try testing.expectEqualStrings("library v1", library_content);

    // No library beside the host's binary: the pin has none either.
    var bare_buffer: [PATH_MAX]u8 = undefined;
    const in_bare = "{s}" ++ sep ++ "bare" ++ sep ++ "ymir-server";
    const bare = try std.mem.print(&bare_buffer, in_bare, .{root});
    const source3 = try Source.open(io, bare);
    defer source3.close(io);
    const bare_pinned = try pin(source3, io, &buffer, root, bare, "b2", 1);
    const bare_dir = std.fs.path.dirname(bare_pinned).?;
    const bare_library = try std.mem.print(&library_buffer, beside, .{bare_dir});
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, bare_library, .{}));

    // A library that is no file (here a folder): the pin still comes, with no library beside it.
    try tmp.dir.createDirPath(io, "odd/" ++ fff.LIBRARY_NAME);
    try tmp.dir.writeFile(io, .{ .sub_path = "odd/ymir-server", .data = "server v3" });
    var odd_buffer: [PATH_MAX]u8 = undefined;
    const in_odd = "{s}" ++ sep ++ "odd" ++ sep ++ "ymir-server";
    const odd = try std.mem.print(&odd_buffer, in_odd, .{root});
    const level = testing.log_level;
    testing.log_level = .err;
    const source4 = try Source.open(io, odd);
    defer source4.close(io);
    const odd_result = pin(source4, io, &buffer, root, odd, "b3", 1);
    testing.log_level = level;
    const odd_pinned = try odd_result;
    var odd_content: [64]u8 = undefined;
    const odd_read = try Io.Dir.cwd().readFile(io, odd_pinned, &odd_content);
    try testing.expectEqualStrings("server v3", odd_read);
    const odd_dir = std.fs.path.dirname(odd_pinned).?;
    const odd_library = try std.mem.print(&library_buffer, beside, .{odd_dir});
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, odd_library, .{}));
}

test "subagents pin: on another volume the pin is a copy (RAM disk)" {
    // skip: macOS-only test.
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "tiny-bin", .data = "#!/bin/sh\nexit 0\n" });
    var tiny_file = try tmp.dir.openFile(io, "tiny-bin", .{});
    try tiny_file.setPermissions(io, .executable_file);
    tiny_file.close(io);
    const exe = try tmp.dir.realPathFileAlloc(io, "tiny-bin", gpa);
    defer gpa.free(exe);
    const source = try Io.Dir.cwd().statFile(io, exe, .{});
    // Small 2 MiB RAM disk (4096 * 512-byte sectors) avoids copying a 200+ MiB debug test binary.
    const sectors = "ram://4096";
    const attach = std.process.run(
        gpa,
        io,
        .{ .argv = &.{ "hdiutil", "attach", "-nomount", sectors } },
    ) catch return error.SkipZigTest; // skip: hdiutil RAM disk attach unavailable.
    defer gpa.free(attach.stdout);
    defer gpa.free(attach.stderr);
    // skip: hdiutil RAM disk attach unavailable.
    if (!attach.term.eql(.success)) return error.SkipZigTest;
    const device = std.mem.trim(u8, attach.stdout, " \t\r\n");
    defer {
        const detach = std.process.run(
            gpa,
            io,
            .{ .argv = &.{ "hdiutil", "detach", device, "-force" } },
        ) catch null;
        if (detach) |d| {
            gpa.free(d.stdout);
            gpa.free(d.stderr);
        }
    }
    var name_buffer: [64]u8 = undefined;
    const name = try std.mem.print(
        &name_buffer,
        "ymirpin{x}",
        .{source.mtime.nanoseconds & 0xffffff},
    );
    const erase = try std.process.run(
        gpa,
        io,
        .{ .argv = &.{ "diskutil", "erasevolume", "HFS+", name, device } },
    );
    defer gpa.free(erase.stdout);
    defer gpa.free(erase.stderr);
    try testing.expect(erase.term.eql(.success));
    var root_buffer: [PATH_MAX]u8 = undefined;
    const root = try std.mem.print(&root_buffer, "/Volumes/{s}/subagents", .{name});

    var buffer: [PATH_MAX]u8 = undefined;
    const source5 = try Source.open(io, exe);
    defer source5.close(io);
    const pinned = try pin(source5, io, &buffer, root, exe, "b1", 1);
    const stat = try Io.Dir.cwd().statFile(io, pinned, .{});
    try testing.expectEqual(source.size, stat.size);
    try testing.expectEqual(@as(File.NLink, 1), stat.nlink);
    // The copy runs across volumes with executable permissions preserved.
    const ran = try std.process.run(gpa, io, .{ .argv = &.{pinned} });
    defer gpa.free(ran.stdout);
    defer gpa.free(ran.stderr);
    try testing.expect(ran.term.eql(.success));
}
