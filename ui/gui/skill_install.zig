//! Installs a selected local skill folder without replacing an existing installation.
const std = @import("std");
const builtin = @import("builtin");
const Dir = std.Io.Dir;
const File = std.Io.File;
const path = std.fs.path;
const testing = std.testing;

const MANIFEST = "SKILL.md";
// The host catalog reads at most 1 MiB per manifest.
const FILE_BYTES_MAX = 1 << 20;
const TOTAL_BYTES_MAX = 16 << 20;
const DEPTH_MAX = 8;
const ENTRIES_MAX = 512;
const PATH_BYTES_MAX = 4096;
const NAME_BYTES_MAX = 128;
const COPY_BUFFER_BYTES = 16 << 10;
const PRIVATE_DIR: Dir.Permissions = if (File.Permissions.has_executable_bit)
    .fromMode(0o700)
else
    .default_dir;

pub const InstallError = error{
    InvalidHome,
    InvalidSource,
    InvalidName,
    MissingSkillFile,
    AlreadyInstalled,
    UnsupportedEntry,
    OverlappingFolders,
    FileTooLarge,
    TotalTooLarge,
    TooDeep,
    TooManyEntries,
    SourceIo,
    DestinationIo,
    RollbackFailed,
    OutOfMemory,
    Canceled,
};

/// Handles a request from the local GUI. A false result leaves the frame schedule unchanged.
pub fn perform(app: *@import("ymir_app").App, io: std.Io, home: ?[]const u8) bool {
    const source = app.install_skills.request() orelse return false;
    install(io, app.gpa, home orelse "", source) catch |err| {
        std.log.warn("Cannot add the skill folder: {t}", .{err});
        app.install_skills.finish(app.gpa, .failed) catch |finish_err| {
            std.log.warn("Cannot record skill install failure: {t}", .{finish_err});
        };
        return true;
    };
    app.install_skills.finish(app.gpa, .added) catch |finish_err| {
        std.log.warn("Cannot record skill install result: {t}", .{finish_err});
    };
    return true;
}

/// Copies file contents and the directory layout, not source ownership or permissions.
/// The caller supplies a trusted home and should not modify the selected folder during the copy.
/// Publication uses a non-replacing rename. Failed copies remove only their private staging tree.
pub fn install(
    io: std.Io,
    gpa: std.mem.Allocator,
    home: []const u8,
    source: []const u8,
) InstallError!void {
    if (!local_absolute(home)) return error.InvalidHome;
    if (!local_absolute(source)) return error.InvalidSource;
    const name = path.basename(source);
    if (!valid_skill_name(name)) return error.InvalidName;

    const from = open_absolute(io, source, true) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.InvalidName => return error.InvalidSource,
        error.SymLinkLoop, error.UnsupportedEntry => return error.UnsupportedEntry,
        else => return source_error(err),
    };
    defer from.close(io);
    const manifest = from.statFile(io, MANIFEST, .{ .follow_symlinks = false }) catch |err|
        switch (err) {
            error.FileNotFound => return error.MissingSkillFile,
            else => return source_error(err),
        };
    if (manifest.kind != .file) return error.UnsupportedEntry;
    if (manifest.size > FILE_BYTES_MAX) return error.FileTooLarge;

    const buffer = try gpa.alloc(u8, COPY_BUFFER_BYTES);
    defer gpa.free(buffer);

    const home_dir = open_absolute(io, home, false) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.InvalidName => return error.InvalidHome,
        error.SymLinkLoop, error.UnsupportedEntry => return error.UnsupportedEntry,
        else => return destination_error(err),
    };
    defer home_dir.close(io);
    const config = try ensure_dir(io, home_dir, ".ymir");
    defer config.close(io);
    const skills = try ensure_dir(io, config, "skills");
    defer skills.close(io);
    try check_collision(io, skills, name);
    const skills_stat = skills.stat(io) catch |err| return destination_error(err);
    const source_stat = from.stat(io) catch |err| return source_error(err);
    if (source_stat.inode == skills_stat.inode) return error.OverlappingFolders;

    var random: [16]u8 = undefined;
    io.randomSecure(&random) catch |err| return destination_error(err);
    const stage_prefix = ".install-";
    var stage_name: [stage_prefix.len + random.len * 2]u8 = undefined;
    @memcpy(stage_name[0..stage_prefix.len], stage_prefix);
    const hex = std.fmt.bytesToHex(random, .lower);
    @memcpy(stage_name[stage_prefix.len..], &hex);
    skills.createDir(io, &stage_name, PRIVATE_DIR) catch |err| return destination_error(err);
    copy_and_publish(io, from, skills, &stage_name, name, skills_stat.inode, buffer) catch |err| {
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        skills.deleteTree(io, &stage_name) catch return error.RollbackFailed;
        return err;
    };
}

fn copy_and_publish(
    io: std.Io,
    from: Dir,
    skills: Dir,
    stage_name: []const u8,
    name: []const u8,
    skills_inode: File.INode,
    buffer: []u8,
) InstallError!void {
    {
        const stage = open_directory(io, skills, stage_name, false) catch |err|
            return destination_error(err);
        defer stage.close(io);
        try copy_tree(io, from, stage, skills_inode, buffer);
    }
    skills.renamePreserve(stage_name, skills, name, io) catch |err| switch (err) {
        error.PathAlreadyExists, error.DirNotEmpty => return error.AlreadyInstalled,
        // Windows can report AccessDenied for an existing destination directory.
        error.AccessDenied => {
            try check_collision(io, skills, name);
            return error.DestinationIo;
        },
        else => return destination_error(err),
    };
}

fn check_collision(io: std.Io, skills: Dir, name: []const u8) InstallError!void {
    _ = skills.statFile(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return destination_error(err),
    };
    return error.AlreadyInstalled;
}

fn ensure_dir(io: std.Io, parent: Dir, name: []const u8) InstallError!Dir {
    parent.createDir(io, name, PRIVATE_DIR) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return destination_error(err),
    };
    return open_directory(io, parent, name, false) catch |err| switch (err) {
        error.SymLinkLoop, error.NotDir, error.UnsupportedEntry => error.UnsupportedEntry,
        else => destination_error(err),
    };
}

fn open_absolute(io: std.Io, absolute: []const u8, iterate: bool) !Dir {
    var components = path.componentIterator(absolute);
    const root = components.root() orelse return error.InvalidName;
    var dir = try Dir.openDirAbsolute(io, root, .{ .follow_symlinks = false });
    errdefer dir.close(io);
    while (components.next()) |component| {
        if (!valid_component(component.name)) return error.InvalidName;
        const child = try open_directory(io, dir, component.name, iterate and
            components.peekNext() == null);
        dir.close(io);
        dir = child;
    }
    return dir;
}

fn open_directory(io: std.Io, parent: Dir, name: []const u8, iterate: bool) !Dir {
    const before = try parent.statFile(io, name, .{ .follow_symlinks = false });
    switch (before.kind) {
        .directory => {},
        .file => return error.NotDir,
        else => return error.UnsupportedEntry,
    }
    const dir = try parent.openDir(io, name, .{ .iterate = iterate, .follow_symlinks = false });
    errdefer dir.close(io);
    // On Windows a no-follow open can return a handle to a reparse point itself.
    if ((try dir.stat(io)).kind != .directory) return error.UnsupportedEntry;
    return dir;
}

const Frame = struct {
    entries: Dir.Iterator,
    target: Dir,

    fn close(frame: *Frame, io: std.Io) void {
        frame.target.close(io);
        frame.entries.reader.dir.close(io);
    }
};

fn copy_tree(
    io: std.Io,
    from: Dir,
    target: Dir,
    skills_inode: File.INode,
    buffer: []u8,
) InstallError!void {
    var stack: [DEPTH_MAX + 1]Frame = undefined;
    stack[0] = .{ .entries = from.iterate(), .target = target };
    var depth: usize = 0;
    defer for (stack[1 .. depth + 1]) |*frame| frame.close(io);
    var entries: u32 = 0;
    var remaining: u32 = TOTAL_BYTES_MAX;
    var found_manifest = false;
    while (true) {
        const frame = &stack[depth];
        const entry = (frame.entries.next(io) catch |err| return source_error(err)) orelse {
            if (depth == 0) break;
            frame.close(io);
            depth -= 1;
            continue;
        };
        if (entries == ENTRIES_MAX) return error.TooManyEntries;
        entries += 1;
        if (!valid_component(entry.name)) return error.InvalidName;
        switch (entry.kind) {
            .file, .directory, .unknown => {},
            else => return error.UnsupportedEntry,
        }
        const is_manifest = depth == 0 and std.mem.eql(u8, entry.name, MANIFEST);
        const parent = frame.entries.reader.dir;
        const stat = parent.statFile(io, entry.name, .{ .follow_symlinks = false }) catch |err|
            return source_error(err);
        switch (stat.kind) {
            .directory => {
                if (is_manifest) return error.UnsupportedEntry;
                if (depth == DEPTH_MAX) return error.TooDeep;
                const child = try open_frame(io, parent, frame.target, entry.name, skills_inode);
                stack[depth + 1] = child;
                depth += 1;
            },
            .file => {
                try copy_file(io, parent, frame.target, entry.name, buffer, &remaining);
                if (is_manifest) found_manifest = true;
            },
            else => return error.UnsupportedEntry,
        }
    }
    if (!found_manifest) return error.MissingSkillFile;
}

fn open_frame(
    io: std.Io,
    parent: Dir,
    target: Dir,
    name: []const u8,
    skills_inode: File.INode,
) InstallError!Frame {
    const from = open_directory(io, parent, name, true) catch |err| return source_error(err);
    errdefer from.close(io);
    const stat = from.stat(io) catch |err| return source_error(err);
    // Inode matches on different volumes may conservatively reject a source.
    if (stat.inode == skills_inode) return error.OverlappingFolders;
    target.createDir(io, name, PRIVATE_DIR) catch |err| return destination_error(err);
    const into = open_directory(io, target, name, false) catch |err| return destination_error(err);
    return .{ .entries = from.iterate(), .target = into };
}

fn copy_file(
    io: std.Io,
    parent: Dir,
    target: Dir,
    name: []const u8,
    buffer: []u8,
    remaining: *u32,
) InstallError!void {
    const from = parent.openFile(io, name, .{
        .allow_directory = false,
        .follow_symlinks = false,
        .resolve_beneath = true,
    }) catch |err| return source_error(err);
    defer from.close(io);
    const stat = from.stat(io) catch |err| return source_error(err);
    if (stat.kind != .file) return error.UnsupportedEntry;
    if (stat.size > FILE_BYTES_MAX) return error.FileTooLarge;
    if (stat.size > remaining.*) return error.TotalTooLarge;
    const into = target.createFile(io, name, .{ .exclusive = true }) catch |err|
        return destination_error(err);
    defer into.close(io);
    var offset: u32 = 0;
    while (true) {
        // Read at most one byte past the budget to detect growth without writing past it.
        const limit = @min(FILE_BYTES_MAX - offset, remaining.*);
        const chunk = buffer[0..@min(buffer.len, limit + 1)];
        const size = from.readPositional(io, &.{chunk}, offset) catch |err|
            return source_error(err);
        if (size == 0) return;
        if (size > FILE_BYTES_MAX - offset) return error.FileTooLarge;
        if (size > remaining.*) return error.TotalTooLarge;
        into.writeStreamingAll(io, chunk[0..size]) catch |err| return destination_error(err);
        offset += @intCast(size);
        remaining.* -= @intCast(size);
    }
}

fn local_absolute(value: []const u8) bool {
    if (value.len > PATH_BYTES_MAX) return false;
    if (std.mem.findScalar(u8, value, 0) != null) return false;
    if (!path.isAbsolute(value)) return false;
    if (builtin.os.tag == .windows) {
        // Reject UNC paths, device namespaces and paths rooted on an implicit drive.
        if (value.len < 3) return false;
        return std.ascii.isAlphabetic(value[0]) and value[1] == ':' and path.isSep(value[2]);
    }
    return true;
}

fn valid_component(name: []const u8) bool {
    if (name.len == 0 or name.len > Dir.max_name_bytes) return false;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    for (name) |byte| if (byte == 0 or path.isSep(byte)) return false;
    if (builtin.os.tag == .windows) {
        if (name[name.len - 1] == '.' or name[name.len - 1] == ' ') return false;
        for (name) |byte| {
            if (byte < 32 or std.mem.findScalar(u8, "<>:\"|?*", byte) != null) return false;
        }
        if (reserved_name(name)) return false;
    }
    return true;
}

fn valid_skill_name(name: []const u8) bool {
    if (name.len == 0 or name.len > NAME_BYTES_MAX) return false;
    if (!std.ascii.isAlphanumeric(name[0]) or name[name.len - 1] == '.') return false;
    for (name) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_' and byte != '.') {
            return false;
        }
    }
    // The host catalog omits this directory even when it contains a manifest.
    return !reserved_name(name) and !std.mem.eql(u8, name, "node_modules");
}

fn reserved_name(name: []const u8) bool {
    const stem = std.mem.trimEnd(u8, std.mem.sliceTo(name, '.'), " ");
    for ([_][]const u8{ "CON", "PRN", "AUX", "NUL" }) |reserved| {
        if (std.ascii.eqlIgnoreCase(stem, reserved)) return true;
    }
    if (stem.len < 4) return false;
    if (!std.ascii.eqlIgnoreCase(stem[0..3], "COM") and
        !std.ascii.eqlIgnoreCase(stem[0..3], "LPT")) return false;
    const number = stem[3..];
    if (number.len == 1) return number[0] >= '1' and number[0] <= '9';
    return std.mem.eql(u8, number, "¹") or std.mem.eql(u8, number, "²") or
        std.mem.eql(u8, number, "³");
}

fn source_error(err: anyerror) InstallError {
    return switch (err) {
        error.Canceled => error.Canceled,
        error.SymLinkLoop, error.IsDir, error.UnsupportedEntry => error.UnsupportedEntry,
        else => error.SourceIo,
    };
}

fn destination_error(err: anyerror) InstallError {
    return switch (err) {
        error.Canceled => error.Canceled,
        else => error.DestinationIo,
    };
}

fn fixture_path(tmp: Dir, relative: []const u8) ![]const u8 {
    var absolute: [PATH_BYTES_MAX]u8 = undefined;
    const len = try tmp.realPath(testing.io, &absolute);
    return path.join(testing.allocator, &.{ absolute[0..len], relative });
}

fn expect_contents(tmp: Dir, relative: []const u8, expected: []const u8) !void {
    var buffer: [128]u8 = undefined;
    const actual = try tmp.readFile(testing.io, relative, &buffer);
    try testing.expectEqualStrings(expected, actual);
}

test "skill install preserves the manifest, nested bytes and empty folders" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "home", .default_dir);
    try tmp.dir.createDirPath(io, "demo-skill/references/empty");
    try tmp.dir.writeFile(io, .{ .sub_path = "demo-skill/SKILL.md", .data = "# Demo\n" });
    const data = "\x00\xff\x01\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "demo-skill/references/data.bin", .data = data });
    const home = try fixture_path(tmp.dir, "home");
    defer gpa.free(home);
    const source = try fixture_path(tmp.dir, "demo-skill");
    defer gpa.free(source);

    try install(io, gpa, home, source);
    try expect_contents(tmp.dir, "home/.ymir/skills/demo-skill/SKILL.md", "# Demo\n");
    try expect_contents(tmp.dir, "home/.ymir/skills/demo-skill/references/data.bin", data);
    const empty = try tmp.dir.openDir(io, "home/.ymir/skills/demo-skill/references/empty", .{});
    defer empty.close(io);
}

test "skill install leaves an existing skill untouched" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const installed = "home/.ymir/skills/demo/SKILL.md";
    try tmp.dir.createDirPath(io, "home/.ymir/skills/demo");
    try tmp.dir.createDir(io, "demo", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = installed, .data = "old" });
    try tmp.dir.writeFile(io, .{ .sub_path = "demo/SKILL.md", .data = "new" });
    const home = try fixture_path(tmp.dir, "home");
    defer gpa.free(home);
    const source = try fixture_path(tmp.dir, "demo");
    defer gpa.free(source);

    try testing.expectError(error.AlreadyInstalled, install(io, gpa, home, source));
    try expect_contents(tmp.dir, installed, "old");
}

test "skill install rejects invalid paths, unsafe names and missing manifests" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "home", .default_dir);
    try tmp.dir.createDir(io, "blank", .default_dir);
    const home = try fixture_path(tmp.dir, "home");
    defer gpa.free(home);
    const blank = try fixture_path(tmp.dir, "blank");
    defer gpa.free(blank);
    const missing = try fixture_path(tmp.dir, "missing");
    defer gpa.free(missing);
    const unsafe = try fixture_path(tmp.dir, ".hidden");
    defer gpa.free(unsafe);
    const traversal = try fixture_path(tmp.dir, "blank/../blank");
    defer gpa.free(traversal);
    try tmp.dir.writeFile(io, .{ .sub_path = "ordinary-file", .data = "not a directory" });
    const ordinary_file = try fixture_path(tmp.dir, "ordinary-file");
    defer gpa.free(ordinary_file);

    try testing.expectError(error.InvalidSource, install(io, gpa, home, "blank"));
    try testing.expectError(error.InvalidSource, install(io, gpa, home, missing));
    try testing.expectError(error.InvalidSource, install(io, gpa, home, ordinary_file));
    try testing.expectError(error.InvalidSource, install(io, gpa, home, traversal));
    try testing.expectError(error.InvalidName, install(io, gpa, home, unsafe));
    try testing.expectError(error.MissingSkillFile, install(io, gpa, home, blank));
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "home/.ymir", .{}));
}

test "skill install rolls back a staged copy that exceeds the file size limit" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "home/.ymir/skills/kept");
    try tmp.dir.createDirPath(io, "demo/references");
    const kept = "home/.ymir/skills/kept/SKILL.md";
    try tmp.dir.writeFile(io, .{ .sub_path = kept, .data = "keep" });
    try tmp.dir.writeFile(io, .{ .sub_path = "demo/SKILL.md", .data = "# Demo\n" });
    {
        const big = try tmp.dir.createFile(io, "demo/references/big.bin", .{});
        defer big.close(io);
        try big.setLength(io, FILE_BYTES_MAX + 1);
    }
    const home = try fixture_path(tmp.dir, "home");
    defer gpa.free(home);
    const source = try fixture_path(tmp.dir, "demo");
    defer gpa.free(source);

    try testing.expectError(error.FileTooLarge, install(io, gpa, home, source));
    try expect_contents(tmp.dir, kept, "keep");
    const skills = try tmp.dir.openDir(io, "home/.ymir/skills", .{ .iterate = true });
    defer skills.close(io);
    var entries = skills.iterate();
    try testing.expectEqualStrings("kept", (try entries.next(io)).?.name);
    try testing.expect((try entries.next(io)) == null);
}

test "skill install rejects source and destination symlinks" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "home", .default_dir);
    try tmp.dir.createDir(io, "demo", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "demo/SKILL.md", .data = "# Demo\n" });
    try tmp.dir.symLink(io, "demo", "linked", .{ .is_directory = true });
    const home = try fixture_path(tmp.dir, "home");
    defer gpa.free(home);
    const linked = try fixture_path(tmp.dir, "linked");
    defer gpa.free(linked);
    const source = try fixture_path(tmp.dir, "demo");
    defer gpa.free(source);

    try testing.expectError(error.UnsupportedEntry, install(io, gpa, home, linked));
    try tmp.dir.symLink(io, "../demo", "home/.ymir", .{ .is_directory = true });
    try testing.expectError(error.UnsupportedEntry, install(io, gpa, home, source));
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "demo/skills", .{}));

    try tmp.dir.deleteFile(io, "home/.ymir");
    try tmp.dir.symLink(io, "SKILL.md", "demo/link.md", .{});
    try testing.expectError(error.UnsupportedEntry, install(io, gpa, home, source));
    const skills = try tmp.dir.openDir(io, "home/.ymir/skills", .{ .iterate = true });
    defer skills.close(io);
    var entries = skills.iterate();
    try testing.expect((try entries.next(io)) == null);
}

test {
    _ = @import("skills_job.zig");
}
