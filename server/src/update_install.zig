//! `ymir-server update --install`: replaces the binaries beside the running ymir-server with
//! those of the latest release of the build's repository, when that release is newer. It runs
//! only when a person runs the command.
//!
//! The steps: read the latest release (as `--check` does); find the archive
//! `ymir-VERSION-OS-ARCH.zip` and `SHA256SUMS` among its files; download both (only files under
//! github.com/OWNER/REPO/releases/download, with redirects only to GitHub's file hosts); check the
//! archive's sha256 against its line in SHA256SUMS; unpack its programs into a work folder beside
//! the binary; and swap each program by rename. The old file stays as NAME.old for a rollback.
//! A failure before the swap changes nothing; a failed swap puts the files swapped before back.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Writer = Io.Writer;
const update = @import("update.zig");
const zip_pack = @import("zip_pack.zig");
const Source = update.Source;

/// The largest release archive that the install downloads.
pub const ARCHIVE_BYTES_MAX: u32 = 256 << 20;
/// The largest SHA256SUMS file.
pub const SUMS_BYTES_MAX: u32 = 64 << 10;
/// The most files of one release.
pub const ASSETS_MAX: u32 = 256;
/// The release file with the sha256 of each archive, in the format of `sha256sum`.
pub const SUMS_NAME = "SHA256SUMS";
/// The folder beside the binary that holds the download and the unpacked programs. It is on
/// the same file system as the binaries, so a rename moves a program into place.
pub const WORK_FOLDER = ".ymir-update";
/// The old file of a replaced program: NAME.old.
pub const OLD_SUFFIX = ".old";
const ARCHIVE_FILE = "archive.zip";

/// The programs of a release archive that an install replaces. The licences and notices of
/// the archive stay in it.
pub const Program = enum {
    server,
    tui,
    gui,
    fff,

    pub fn file_name(program: Program, os: std.Target.Os.Tag) []const u8 {
        const windows = os == .windows;
        return switch (program) {
            .server => if (windows) "ymir-server.exe" else "ymir-server",
            .tui => if (windows) "ymir-tui.exe" else "ymir-tui",
            .gui => if (windows) "ymir.exe" else "ymir",
            .fff => switch (os) {
                .windows => "libfff_c.dll",
                .macos => "libfff_c.dylib",
                else => "libfff_c.so",
            },
        };
    }
};

/// How a program is replaced.
pub const Swap = enum {
    /// macOS and Linux: the old file is copied to NAME.old, then the new one is renamed over
    /// NAME. NAME exists at every moment, and a running program keeps its old image.
    copy_aside,
    /// Windows, which can rename a running .exe but not replace it: NAME is renamed to
    /// NAME.old, then the new one to NAME. When the second rename fails, the first is undone.
    rename_aside,

    pub const native: Swap = if (builtin.os.tag == .windows) .rename_aside else .copy_aside;
};

/// The system whose archive the install takes, and how it swaps.
pub const Target = struct {
    os: std.Target.Os.Tag,
    arch: std.Target.Cpu.Arch,
    swap: Swap,

    pub const native: Target = .{ .os = builtin.os.tag, .arch = builtin.cpu.arch, .swap = .native };
};

/// The folder of the binaries: its handle, and its path for the messages.
pub const Place = struct { dir: Io.Dir, path: []const u8 };

pub const Action = enum {
    replaced,
    /// The archive has the program, but the folder does not: the install does not add it.
    not_installed,
};

pub const Change = struct { name: []const u8, action: Action };

/// What one install did. Each text is in the arena of the install.
pub const Outcome = union(enum) {
    /// The latest release (its tag) is not newer than this build: nothing was fetched past it.
    current: []const u8,
    installed: struct { tag: []const u8, changes: []const Change },
    /// The one-line reason; it says whether the files changed.
    failure: []const u8,
};

const Asset = struct { name: []const u8, browser_download_url: []const u8 };
const Release = struct { tag_name: []const u8, assets: []const Asset = &.{} };

/// Installs the latest release of `repo` from `source` into `place`, when `version`, this
/// build's version, takes it (`Version.offers`), or when `version` is no version.
pub fn install(
    arena: Allocator,
    io: Io,
    source: Source,
    repo: []const u8,
    version: []const u8,
    target: Target,
    place: Place,
) Allocator.Error!Outcome {
    if (repo.len == 0) return .{ .failure = update.NO_REPO };
    if (!update.repo_valid(repo)) return .{ .failure = update.BAD_REPO };
    const url = try std.mem.concat(arena, u8, &.{ update.API_URL, repo, "/releases/latest" });
    const text = switch (try source.fetch(arena, url, update.RESPONSE_BYTES_MAX, .api)) {
        .data => |data| data,
        .failure => |why| return .{ .failure = why },
    };
    const no_release = "the latest release has no valid tag_name and assets";
    const release = try release_of(arena, text) orelse return .{ .failure = no_release };
    const tag = release.tag_name;
    const latest = update.version_of(tag) orelse return .{ .failure = update.NO_VERSION };
    if (update.version_of(version)) |current| {
        if (!current.offers(latest)) return .{ .current = tag };
    }
    const latest_text = if (std.mem.startsWith(u8, tag, "v")) tag[1..] else tag;
    const folder = try arena.print("ymir-{s}-{t}-{t}", .{
        latest_text,
        target.os,
        target.arch,
    });
    const archive = try std.mem.concat(arena, u8, &.{ folder, ".zip" });
    const archive_url = asset_url(release.assets, archive) orelse {
        const why = "the release {s} has no archive for {t}-{t} ({s}); nothing changed";
        return failure(arena, why, .{ tag, target.os, target.arch, archive });
    };
    const sums_url = asset_url(release.assets, SUMS_NAME) orelse {
        return failure(arena, "the release {s} has no {s}; nothing changed", .{ tag, SUMS_NAME });
    };
    const prefix =
        try std.mem.concat(arena, u8, &.{ "https://github.com/", repo, "/releases/download/" });
    for ([_][]const u8{ sums_url, archive_url }) |file_url| {
        if (!release_url_allowed(file_url, prefix)) {
            const why = "the release file {s} is not under {s}; nothing changed";
            return failure(arena, why, .{ file_url, prefix });
        }
    }
    const sums = switch (try source.fetch(arena, sums_url, SUMS_BYTES_MAX, .asset)) {
        .data => |data| data,
        .failure => |why| {
            return failure(arena, "cannot download {s}: {s}; nothing changed", .{ SUMS_NAME, why });
        },
    };
    const expected = sum_of(sums, archive) orelse {
        const why = "{s} has no sha256 for {s}; nothing changed";
        return failure(arena, why, .{ SUMS_NAME, archive });
    };
    return apply(arena, io, source, archive_url, archive, expected, folder, tag, target, place);
}

fn failure(arena: Allocator, comptime text: []const u8, args: anytype) Allocator.Error!Outcome {
    return .{ .failure = try arena.print(text, args) };
}

/// A release file URL: HTTPS on github.com with no user, no password and no port but 443,
/// under `prefix` (https://github.com/OWNER/REPO/releases/download/), with a rest of plain
/// parts: letters, digits, `.`, `-`, `_` and `+`, and no `.` or `..` part.
pub fn release_url_allowed(url: []const u8, prefix: []const u8) bool {
    const uri = std.Uri.parse(url) catch return false;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "https")) return false;
    if (uri.user != null or uri.password != null) return false;
    if (uri.port) |port| {
        if (port != 443) return false;
    }
    const host = uri.host orelse return false;
    const name = switch (host) {
        .raw => |raw| raw,
        // A percent-encoded host has a `%` only when it is not github.com.
        .percent_encoded => |encoded| encoded,
    };
    if (!std.mem.eql(u8, name, "github.com")) return false;
    if (!std.mem.startsWith(u8, url, prefix)) return false;
    var parts = std.mem.splitScalar(u8, url[prefix.len..], '/');
    while (parts.next()) |part| {
        if (part.len == 0) return false;
        if (std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
        for (part) |byte| {
            const plain = std.ascii.isAlphanumeric(byte) or
                std.mem.findScalar(u8, ".-_+", byte) != null;
            if (!plain) return false;
        }
    }
    return true;
}

/// The release object of the API, or null when it has no usable tag or too many files.
fn release_of(arena: Allocator, text: []const u8) Allocator.Error!?Release {
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const parsed = std.json.parseFromSliceLeaky(Release, arena, text, options);
    const release = parsed catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (release.tag_name.len == 0 or release.tag_name.len > update.TAG_BYTES_MAX) return null;
    if (release.assets.len > ASSETS_MAX) return null;
    return release;
}

fn asset_url(assets: []const Asset, name: []const u8) ?[]const u8 {
    for (assets) |asset| {
        if (std.mem.eql(u8, asset.name, name)) return asset.browser_download_url;
    }
    return null;
}

/// The sha256 (64 hex digits) of `name` in a file of `sha256sum` lines: `HEX  NAME` or
/// `HEX *NAME`. Null when no line names it.
pub fn sum_of(sums: []const u8, name: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, sums, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len < 66 or line[64] != ' ') continue;
        const hex = line[0..64];
        var digits = true;
        for (hex) |byte| digits = digits and std.ascii.isHex(byte);
        if (!digits) continue;
        const mark = line[65];
        if (mark != ' ' and mark != '*') continue;
        if (std.mem.eql(u8, line[66..], name)) return hex;
    }
    return null;
}

/// Streams downloaded archive bytes to a file on disk while hashing with SHA-256 and
/// enforcing a hard byte limit. Never allocates.
const ArchiveSink = struct {
    file_writer: Io.File.Writer,
    hasher: std.crypto.hash.sha2.Sha256 = .init(.{}),
    bytes_max: u64,
    written: u64 = 0,
    failure: Failure = .none,
    writer: Writer,

    const Failure = union(enum) {
        none,
        too_large,
        write_failed: ?Io.File.Writer.Error,
    };
    const VTABLE: Writer.VTable = .{
        .drain = drain_impl,
    };

    fn init(io: Io, file: Io.File, buffer: []u8, bytes_max: u64) ArchiveSink {
        return .{
            .file_writer = file.writer(io, buffer),
            .bytes_max = bytes_max,
            .writer = .{
                .vtable = &VTABLE,
                .buffer = &.{},
                .end = 0,
            },
        };
    }

    fn feed(self: *ArchiveSink, bytes: []const u8) Writer.Error!void {
        if (bytes.len == 0) return;
        if (bytes.len > self.bytes_max - self.written) {
            self.failure = .too_large;
            return error.WriteFailed;
        }
        self.file_writer.interface.writeAll(bytes) catch {
            self.failure = .{ .write_failed = self.file_writer.err };
            return error.WriteFailed;
        };
        self.hasher.update(bytes);
        self.written += bytes.len;
    }
    fn drain_impl(w: *Writer, data: []const []const u8, splat: usize) Writer.Error!usize {
        const self: *ArchiveSink = @alignCast(@fieldParentPtr("writer", w));
        std.debug.assert(data.len > 0);
        if (w.end > 0) {
            try self.feed(w.buffer[0..w.end]);
            w.end = 0;
        }
        var consumed: usize = 0;
        for (data[0 .. data.len - 1]) |slice| {
            try self.feed(slice);
            consumed += slice.len;
        }
        const last = data[data.len - 1];
        for (0..splat) |_| {
            try self.feed(last);
            consumed += last.len;
        }
        return consumed;
    }

    fn finish(self: *ArchiveSink) Writer.Error![std.crypto.hash.sha2.Sha256.digest_length]u8 {
        self.file_writer.interface.flush() catch {
            self.failure = .{ .write_failed = self.file_writer.err };
            return error.WriteFailed;
        };
        return self.hasher.finalResult();
    }
};
const DownloadOutcome = union(enum) {
    digest: [std.crypto.hash.sha2.Sha256.digest_length]u8,
    failure: []const u8,
};

const UnpackOutcome = union(enum) {
    found: std.EnumSet(Program),
    failure: []const u8,
};

/// Streams `archive_url` directly into `archive_file` while updating SHA-256 incrementally.
fn stream_archive(
    arena: Allocator,
    io: Io,
    source: Source,
    archive_url: []const u8,
    archive_name: []const u8,
    archive_file: Io.File,
    bytes_max: u32,
) Allocator.Error!DownloadOutcome {
    var write_buffer: [update.STREAM_CHUNK_BYTES]u8 = undefined;
    var sink = ArchiveSink.init(io, archive_file, &write_buffer, bytes_max);
    switch (try source.stream(arena, archive_url, bytes_max, .asset, &sink.writer)) {
        .ok => {},
        .failure => |why| {
            const text = "cannot download {s}: {s}; nothing changed";
            return .{ .failure = try arena.print(text, .{ archive_name, why }) };
        },
        .write_failed => return .{
            .failure = switch (sink.failure) {
                .too_large => try arena.print(
                    "cannot download {s}: the release file is larger than its limit; " ++
                        "nothing changed",
                    .{archive_name},
                ),
                .write_failed => |err| try arena.print(
                    "cannot write {s}: {s}; nothing changed",
                    .{ ARCHIVE_FILE, if (err) |e| @errorName(e) else "WriteFailed" },
                ),
                .none => try arena.print(
                    "cannot write {s}: WriteFailed; nothing changed",
                    .{ARCHIVE_FILE},
                ),
            },
        },
    }
    const digest = sink.finish() catch {
        const why = switch (sink.failure) {
            .too_large => "the release file is larger than its limit",
            .write_failed => |err| if (err) |e| @errorName(e) else "WriteFailed",
            .none => "WriteFailed",
        };
        return .{ .failure = try arena.print(
            "cannot write {s}: {s}; nothing changed",
            .{ ARCHIVE_FILE, why },
        ) };
    };
    return .{ .digest = digest };
}

/// Downloads the archive into `work`/ARCHIVE_FILE, checks its SHA-256 against `expected`,
/// and unpacks its programs directly from the on-disk file handle.
fn download_and_unpack(
    arena: Allocator,
    io: Io,
    work: Io.Dir,
    source: Source,
    archive_url: []const u8,
    archive_name: []const u8,
    expected: []const u8,
    folder: []const u8,
    os: std.Target.Os.Tag,
) Allocator.Error!UnpackOutcome {
    const unchanged = "{s} {s}: {s}; nothing changed";
    const archive_file = work.createFile(io, ARCHIVE_FILE, .{ .read = true }) catch |err| {
        const why = try arena.print(unchanged, .{ "cannot create", ARCHIVE_FILE, @errorName(err) });
        return .{ .failure = why };
    };
    defer archive_file.close(io);
    const digest = switch (try stream_archive(
        arena,
        io,
        source,
        archive_url,
        archive_name,
        archive_file,
        ARCHIVE_BYTES_MAX,
    )) {
        .digest => |digest| digest,
        .failure => |why| return .{ .failure = why },
    };
    const actual = std.fmt.bytesToHex(digest, .lower);
    if (!std.ascii.eqlIgnoreCase(&actual, expected)) {
        const text = "the sha256 of {s} is not the one in {s}; nothing changed";
        return .{ .failure = try arena.print(text, .{ archive_name, SUMS_NAME }) };
    }
    const found = unpack(io, work, archive_file, folder, os) catch |err| {
        const why =
            try arena.print(unchanged, .{ "cannot unpack", "the archive", @errorName(err) });
        return .{ .failure = why };
    };
    return .{ .found = found };
}

/// Streams the archive to `work`, verifies its SHA-256, unpacks its programs, and swaps them in.
fn apply(
    arena: Allocator,
    io: Io,
    source: Source,
    archive_url: []const u8,
    archive_name: []const u8,
    expected: []const u8,
    folder: []const u8,
    tag: []const u8,
    target: Target,
    place: Place,
) Allocator.Error!Outcome {
    const unchanged = "{s} {s}: {s}; nothing changed";
    var work = make_work(io, place.dir) catch |err| {
        return failure(arena, unchanged, .{ "cannot make", WORK_FOLDER, @errorName(err) });
    };
    defer place.dir.deleteTree(io, WORK_FOLDER) catch |err| {
        std.log.warn("update: cannot remove {s}: {t}", .{ WORK_FOLDER, err });
    };
    defer work.close(io);
    const found = switch (try download_and_unpack(
        arena,
        io,
        work,
        source,
        archive_url,
        archive_name,
        expected,
        folder,
        target.os,
    )) {
        .found => |found| found,
        .failure => |why| return .{ .failure = why },
    };
    const server = Program.server.file_name(target.os);
    if (!found.contains(.server)) {
        return failure(arena, "the archive has no {s}/{s}; nothing changed", .{ folder, server });
    }
    var changes: std.ArrayList(Change) = .empty;
    try changes.ensureTotalCapacity(arena, std.enums.values(Program).len);
    var swapped: std.EnumSet(Program) = .empty;
    for (std.enums.values(Program)) |program| {
        if (!found.contains(program)) continue;
        const name = program.file_name(target.os);
        if (program != .server and !exists(io, place.dir, name)) {
            changes.appendAssumeCapacity(.{ .name = name, .action = .not_installed });
            continue;
        }
        const from = try arena.print("{s}/{s}", .{ folder, name });
        const old = try std.mem.concat(arena, u8, &.{ name, OLD_SUFFIX });
        swap_one(io, work, from, place.dir, name, old, target.swap) catch |err| {
            const back = if (undo(arena, io, place.dir, swapped, target.os))
                "the files replaced before it are back"
            else
                "some files replaced before it are not back: their old copies are NAME.old";
            return failure(arena, "cannot replace {s}: {s}; {s}", .{ name, @errorName(err), back });
        };
        swapped.insert(program);
        changes.appendAssumeCapacity(.{ .name = name, .action = .replaced });
    }
    return .{ .installed = .{ .tag = tag, .changes = changes.items } };
}

const WorkDirError = Io.Dir.DeleteTreeError || Io.Dir.CreateDirError || Io.Dir.OpenError;

/// Makes WORK_FOLDER in `bin` fresh: a folder left by an earlier run goes first, and the new one
/// has the mode 0700 where files have modes. An existing entry at the create is an error.
fn make_work(io: Io, bin: Io.Dir) WorkDirError!Io.Dir {
    try bin.deleteTree(io, WORK_FOLDER);
    const permissions: Io.Dir.Permissions = if (comptime Io.File.Permissions.has_executable_bit)
        .fromMode(0o700)
    else
        .default_dir;
    try bin.createDir(io, WORK_FOLDER, permissions);
    errdefer bin.deleteTree(io, WORK_FOLDER) catch |err| {
        std.log.warn("update: cannot remove {s}: {t}", .{ WORK_FOLDER, err });
    };
    return bin.openDir(io, WORK_FOLDER, .{});
}

/// Unpacks the archive's programs from the on-disk `archive_file` handle into `work`/FOLDER/NAME.
/// Returns the programs found.
fn unpack(
    io: Io,
    work: Io.Dir,
    archive_file: Io.File,
    folder: []const u8,
    os: std.Target.Os.Tag,
) !std.EnumSet(Program) {
    var buffer: [4096]u8 = undefined;
    var reader = archive_file.reader(io, &buffer);
    var iterator = try std.zip.Iterator.init(&reader);
    if (iterator.cd_record_count > zip_pack.ENTRIES_MAX) return error.TooManyEntries;
    var found: std.EnumSet(Program) = .empty;
    var name_buffer: [zip_pack.NAME_BYTES_MAX]u8 = undefined;
    // The count check above bounds the loop.
    while (try iterator.next()) |entry| {
        const name = try entry.getFilename(&reader, &name_buffer, .{});
        const program = program_of(name, folder, os) orelse continue;
        if (found.contains(program)) return error.DuplicateEntry;
        if (entry.uncompressed_size > zip_pack.ENTRY_BYTES_MAX) return error.EntryTooLarge;
        try entry.extract(&reader, .{}, &name_buffer, work);
        found.insert(program);
        if (comptime Io.File.Permissions.has_executable_bit) {
            const path = name_buffer[0..entry.filename_len];
            const unpacked = try work.openFile(io, path, .{});
            defer unpacked.close(io);
            try unpacked.setPermissions(io, .fromMode(0o755));
        }
    }
    return found;
}

/// The program that the entry `name` is: FOLDER/NAME with NAME a program's file name.
fn program_of(name: []const u8, folder: []const u8, os: std.Target.Os.Tag) ?Program {
    if (!std.mem.startsWith(u8, name, folder)) return null;
    const rest = name[folder.len..];
    if (rest.len < 2 or rest[0] != '/') return null;
    for (std.enums.values(Program)) |program| {
        if (std.mem.eql(u8, rest[1..], program.file_name(os))) return program;
    }
    return null;
}

fn exists(io: Io, dir: Io.Dir, name: []const u8) bool {
    _ = dir.statFile(io, name, .{}) catch return false;
    return true;
}

const SwapError = Io.Dir.StatFileError || Io.Dir.CopyFileError || Io.Dir.RenameError;

fn swap_one(
    io: Io,
    work: Io.Dir,
    from: []const u8,
    bin: Io.Dir,
    name: []const u8,
    old: []const u8,
    swap: Swap,
) SwapError!void {
    if ((try bin.statFile(io, name, .{})).kind == .directory) return error.IsDir;
    switch (swap) {
        .copy_aside => {
            try Io.Dir.copyFile(bin, name, bin, old, io, .{});
            try Io.Dir.rename(work, from, bin, name, io);
        },
        .rename_aside => {
            try Io.Dir.rename(bin, name, bin, old, io);
            Io.Dir.rename(work, from, bin, name, io) catch |err| {
                Io.Dir.rename(bin, old, bin, name, io) catch |undo_err| {
                    std.log.err("update: cannot put {s} back: {t}", .{ name, undo_err });
                };
                return err;
            };
        },
    }
}

/// Puts the old file of each swapped program back. True when every one is back.
fn undo(
    arena: Allocator,
    io: Io,
    bin: Io.Dir,
    swapped: std.EnumSet(Program),
    os: std.Target.Os.Tag,
) bool {
    var all_back = true;
    var it = swapped.iterator();
    while (it.next()) |program| {
        const name = program.file_name(os);
        const old = std.mem.concat(arena, u8, &.{ name, OLD_SUFFIX }) catch {
            all_back = false;
            continue;
        };
        Io.Dir.rename(bin, old, bin, name, io) catch |err| {
            std.log.err("update: cannot put {s} back: {t}", .{ name, err });
            all_back = false;
        };
    }
    return all_back;
}

/// Writes the outcome for a person: the result to `out`, a failure to `err`. Returns the
/// exit code.
pub fn report(
    outcome: Outcome,
    version: []const u8,
    place_path: []const u8,
    out: *Writer,
    err: *Writer,
) Writer.Error!u8 {
    switch (outcome) {
        .current => |tag| {
            const text = "ymir-server {s} is up to date (latest release {s}); nothing to install\n";
            try out.print(text, .{ version, tag });
        },
        .installed => |installed| {
            const text = "installed {s} in {s} (this build: {s})\n";
            try out.print(text, .{ installed.tag, place_path, version });
            for (installed.changes) |change| switch (change.action) {
                .replaced => {
                    const line = "  replaced {s}; the old one is {s}" ++ OLD_SUFFIX ++ "\n";
                    try out.print(line, .{ change.name, change.name });
                },
                .not_installed => {
                    try out.print("  skipped {s}: not installed in this folder\n", .{change.name});
                },
            };
            try out.writeAll("A running host keeps the old version until it starts again.\n");
        },
        .failure => |why| {
            try err.print("update: {s}\n", .{why});
            return update.EXIT_FAILED;
        },
    }
    return 0;
}

/// `ymir-server update --install`: the folder of this binary, this system.
pub fn run(
    io: Io,
    arena: Allocator,
    source: Source,
    out: *Writer,
    err: *Writer,
    repo: []const u8,
    version: []const u8,
) !u8 {
    const path = std.process.executableDirPathAlloc(io, arena) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try err.print("update: cannot find the folder of this binary: {t}\n", .{e});
            return update.EXIT_FAILED;
        },
    };
    var dir = Io.Dir.cwd().openDir(io, path, .{}) catch |e| {
        try err.print("update: cannot open {s}: {t}\n", .{ path, e });
        return update.EXIT_FAILED;
    };
    defer dir.close(io);
    const place: Place = .{ .dir = dir, .path = path };
    const outcome = try install(arena, io, source, repo, version, .native, place);
    return report(outcome, version, path, out, err);
}

const testing = std.testing;

const HEX_A: [64]u8 = @splat('a');
const HEX_0: [64]u8 = @splat('0');
const HEX_C: [64]u8 = @splat('c');
const TEST_TARGET: Target = .{ .os = .linux, .arch = .x86_64, .swap = .copy_aside };
const TEST_REPO = "o/ymir";
/// The latest release of the tests, a build before it and one after it.
const LATEST = "2026.w49.d3.a2-stable";
const OLDER = "2026.w49.d3.a1-stable";
const NEWER = "2026.w49.d4.a1-stable";
const TEST_FOLDER = "ymir-" ++ LATEST ++ "-linux-x86_64";
const TEST_ARCHIVE = TEST_FOLDER ++ ".zip";
const DOWNLOAD = "https://github.com/o/ymir/releases/download/v" ++ LATEST ++ "/";
const API = "https://api.github.com/repos/o/ymir/releases/latest";
const ARCHIVE_URL = DOWNLOAD ++ TEST_ARCHIVE;
const SUMS_URL = DOWNLOAD ++ SUMS_NAME;

fn release_json(comptime archive_url: []const u8, comptime sums_url: []const u8) []const u8 {
    return "{\"tag_name\":\"v" ++ LATEST ++ "\",\"name\":\"" ++ LATEST ++ "\",\"assets\":[" ++
        "{\"name\":\"ymir-" ++ LATEST ++ "-macos-aarch64.zip\",\"browser_download_url\":\"" ++
        DOWNLOAD ++ "ymir-" ++ LATEST ++ "-macos-aarch64.zip\"}," ++
        "{\"name\":\"" ++ SUMS_NAME ++ "\",\"browser_download_url\":\"" ++ sums_url ++ "\"}," ++
        "{\"name\":\"" ++ TEST_ARCHIVE ++ "\",\"browser_download_url\":\"" ++
        archive_url ++ "\"}]}";
}
const RELEASE = release_json(ARCHIVE_URL, SUMS_URL);

/// A source that answers by URL and keeps the URLs it was asked for.
const MapSource = struct {
    urls: []const []const u8,
    answers: []const Source.Fetched,
    asked: [8][]const u8 = undefined,
    calls: u32 = 0,
    fn source(map: *MapSource) Source {
        return .{ .context = map, .fetch_fn = fetch, .stream_fn = stream };
    }

    fn lookup(
        map: *MapSource,
        arena: Allocator,
        url: []const u8,
        kind: update.FetchKind,
    ) Allocator.Error!Source.Fetched {
        std.debug.assert(map.calls < map.asked.len);
        map.asked[map.calls] = try arena.dupe(u8, url);
        map.calls += 1;
        const expected_kind: update.FetchKind = if (std.mem.eql(u8, url, API)) .api else .asset;
        std.debug.assert(kind == expected_kind);
        for (map.urls, map.answers) |known, answer| {
            if (std.mem.eql(u8, known, url)) return answer;
        }
        return .{ .failure = "the release file is not there (HTTP 404)" };
    }

    fn fetch(
        context: *anyopaque,
        arena: Allocator,
        url: []const u8,
        bytes_max: u32,
        kind: update.FetchKind,
    ) Allocator.Error!Source.Fetched {
        const map: *MapSource = @ptrCast(@alignCast(context));
        const answer = try map.lookup(arena, url, kind);
        if (answer == .data and answer.data.len > bytes_max) return .{ .failure = "too large" };
        return answer;
    }

    fn stream(
        context: *anyopaque,
        arena: Allocator,
        url: []const u8,
        bytes_max: u32,
        kind: update.FetchKind,
        out: *Writer,
    ) Allocator.Error!Source.Streamed {
        const map: *MapSource = @ptrCast(@alignCast(context));
        const answer = try map.lookup(arena, url, kind);
        return switch (answer) {
            .data => |data| blk: {
                var reader: Io.Reader = .fixed(data);
                break :blk switch (update.stream_limited(&reader, out, bytes_max)) {
                    .ok => .ok,
                    .too_large => .{ .failure = "the release file is larger than its limit" },
                    .read_failed => .{ .failure = "cannot reach GitHub: ReadFailed" },
                    .write_failed => .write_failed,
                };
            },
            .failure => |why| .{ .failure = why },
        };
    }
};

const File = struct { name: []const u8, data: []const u8 };

/// A release archive of `files` under FOLDER/, in the caller's arena.
fn archive_of(arena: Allocator, files: []const File) ![]const u8 {
    var out: Writer.Allocating = .init(arena);
    var encoder: zip_pack.Encoder = .{};
    defer encoder.deinit(arena);
    for (files) |file| {
        const name = try arena.print("{s}/{s}", .{ TEST_FOLDER, file.name });
        try encoder.add(arena, &out.writer, name, file.data, .executable);
    }
    try encoder.finish(&out.writer);
    return out.written();
}

fn sums_of(arena: Allocator, archive: []const u8) ![]const u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(archive, &digest, .{});

    return arena.print("{s}  ymir-" ++ LATEST ++ "-macos-aarch64.zip\n{s}  {s}\n", .{
        &HEX_A,
        std.fmt.bytesToHex(digest, .lower),
        TEST_ARCHIVE,
    });
}

const NEW_FILES = [_]File{
    .{ .name = "LICENSE", .data = "MIT" },
    .{ .name = "libfff_c.so", .data = "new fff" },
    .{ .name = "licenses/clay-LICENSE.md", .data = "zlib" },
    .{ .name = "ymir-server", .data = "new server" },
    .{ .name = "ymir-tui", .data = "new tui" },
};

/// A folder `bin` with the old ymir-server and ymir-tui, and no libfff_c.so.
fn old_bin(io: Io, tmp: *testing.TmpDir) !Io.Dir {
    try tmp.dir.createDirPath(io, "bin");
    const flags: Io.Dir.CreateFileOptions = .{ .permissions = .executable_file };
    try tmp.dir.writeFile(io, .{
        .sub_path = "bin/ymir-server",
        .data = "old server",
        .flags = flags,
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/ymir-tui", .data = "old tui", .flags = flags });
    return tmp.dir.openDir(io, "bin", .{});
}

fn expect_file(io: Io, dir: Io.Dir, name: []const u8, data: []const u8) !void {
    var buffer: [64]u8 = undefined;
    const read = try dir.readFile(io, name, &buffer);
    try testing.expectEqualStrings(data, read);
}

/// The folder still holds the old files only: nothing changed.
fn expect_unchanged(io: Io, bin: Io.Dir) !void {
    try expect_file(io, bin, "ymir-server", "old server");
    try expect_file(io, bin, "ymir-tui", "old tui");
    for ([_][]const u8{ "ymir-server.old", "ymir-tui.old", "libfff_c.so", WORK_FOLDER }) |name| {
        try testing.expect(!exists(io, bin, name));
    }
}

// no reference test: git grep -n "@(test)" a0301b53d -- src/update (newer, parse and fetch only;
// no test installs a release)
test "update install: a good archive replaces the installed programs and keeps the old ones" {
    const io = testing.io;
    for (std.enums.values(Swap)) |swap| {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var bin = try old_bin(io, &tmp);
        defer bin.close(io);
        const archive = try archive_of(arena, &NEW_FILES);
        var map: MapSource = .{
            .urls = &.{ API, SUMS_URL, ARCHIVE_URL },
            .answers = &.{
                .{ .data = RELEASE },
                .{ .data = try sums_of(arena, archive) },
                .{ .data = archive },
            },
        };
        var target = TEST_TARGET;
        target.swap = swap;
        const place: Place = .{ .dir = bin, .path = "bin" };
        const outcome = try install(arena, io, map.source(), TEST_REPO, OLDER, target, place);
        const installed = outcome.installed;
        try testing.expectEqualStrings("v" ++ LATEST, installed.tag);
        try testing.expectEqual(3, installed.changes.len);
        try testing.expectEqualStrings("ymir-server", installed.changes[0].name);
        try testing.expectEqual(Action.replaced, installed.changes[0].action);
        try testing.expectEqualStrings("ymir-tui", installed.changes[1].name);
        try testing.expectEqual(Action.replaced, installed.changes[1].action);
        try testing.expectEqualStrings("libfff_c.so", installed.changes[2].name);
        try testing.expectEqual(Action.not_installed, installed.changes[2].action);
        try expect_file(io, bin, "ymir-server", "new server");
        try expect_file(io, bin, "ymir-server.old", "old server");
        try expect_file(io, bin, "ymir-tui", "new tui");
        try expect_file(io, bin, "ymir-tui.old", "old tui");
        try testing.expect(!exists(io, bin, "libfff_c.so"));
        try testing.expect(!exists(io, bin, "LICENSE"));
        try testing.expect(!exists(io, bin, WORK_FOLDER));
        if (comptime Io.File.Permissions.has_executable_bit) {
            const stat = try bin.statFile(io, "ymir-server", .{});
            try testing.expectEqual(0o755, stat.permissions.toMode() & 0o777);
        }
        try testing.expectEqual(3, map.calls);
        try testing.expectEqualStrings(API, map.asked[0]);
        try testing.expectEqualStrings(SUMS_URL, map.asked[1]);
        try testing.expectEqualStrings(ARCHIVE_URL, map.asked[2]);
    }
}

// no reference test: git grep -n "@(test)" a0301b53d -- src/update (newer, parse and fetch only;
// no test installs a release)
test "update install: a wrong checksum or a cut download replaces nothing" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const archive = try archive_of(arena, &NEW_FILES);
    const good_sums = try sums_of(arena, archive);
    const wrong_sums = try arena.print("{s}  {s}\n", .{ &HEX_0, TEST_ARCHIVE });
    const Case = struct { sums: Source.Fetched, archive: Source.Fetched, failure: []const u8 };
    const cases = [_]Case{
        .{
            .sums = .{ .data = wrong_sums },
            .archive = .{ .data = archive },
            .failure = "the sha256 of " ++ TEST_ARCHIVE ++
                " is not the one in SHA256SUMS; nothing changed",
        },
        .{
            .sums = .{ .data = good_sums },
            .archive = .{ .data = archive[0 .. archive.len / 2] },
            .failure = "the sha256 of " ++ TEST_ARCHIVE ++
                " is not the one in SHA256SUMS; nothing changed",
        },
        .{
            .sums = .{ .data = good_sums },
            .archive = .{ .failure = "cannot reach GitHub: ReadFailed" },
            .failure = "cannot download " ++ TEST_ARCHIVE ++
                ": cannot reach GitHub: ReadFailed; nothing changed",
        },
        .{
            .sums = .{ .failure = "the download did not end in 600 s" },
            .archive = .{ .data = archive },
            .failure = "cannot download SHA256SUMS: the download did not end in 600 s; " ++
                "nothing changed",
        },
        .{
            .sums = .{ .data = "not a sums file\n" },
            .archive = .{ .data = archive },
            .failure = "SHA256SUMS has no sha256 for " ++ TEST_ARCHIVE ++ "; nothing changed",
        },
    };
    for (cases) |case| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var bin = try old_bin(io, &tmp);
        defer bin.close(io);
        var map: MapSource = .{
            .urls = &.{ API, SUMS_URL, ARCHIVE_URL },
            .answers = &.{ .{ .data = RELEASE }, case.sums, case.archive },
        };
        const place: Place = .{ .dir = bin, .path = "bin" };
        const outcome =
            try install(arena, io, map.source(), TEST_REPO, OLDER, TEST_TARGET, place);
        try testing.expectEqualStrings(case.failure, outcome.failure);
        try expect_unchanged(io, bin);
    }
}

// no reference test: git grep -n "@(test)" a0301b53d -- src/update (newer, parse and fetch only;
// no test installs a release)
test "update install: no archive for this system, a file off the release page or no server" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var bin = try old_bin(io, &tmp);
    defer bin.close(io);
    const place: Place = .{ .dir = bin, .path = "bin" };
    // A Windows build looks for its own archive, which the release does not have.
    var map: MapSource = .{ .urls = &.{API}, .answers = &.{.{ .data = RELEASE }} };
    const windows: Target = .{ .os = .windows, .arch = .x86_64, .swap = .rename_aside };
    const none = try install(arena, io, map.source(), TEST_REPO, OLDER, windows, place);
    try testing.expectEqualStrings("the release v" ++ LATEST ++ " has no archive for " ++
        "windows-x86_64 (ymir-" ++ LATEST ++ "-windows-x86_64.zip); nothing changed", none.failure);
    try testing.expectEqual(1, map.calls);
    // A file that is not on the repository's release page is not fetched.
    const elsewhere = release_json("https://example.com/" ++ TEST_ARCHIVE, SUMS_URL);
    var off: MapSource = .{ .urls = &.{API}, .answers = &.{.{ .data = elsewhere }} };
    const refused = try install(arena, io, off.source(), TEST_REPO, OLDER, TEST_TARGET, place);
    const off_page = "the release file https://example.com/";
    try testing.expect(std.mem.startsWith(u8, refused.failure, off_page));
    try testing.expectEqual(1, off.calls);
    // An archive without ymir-server changes nothing.
    const archive = try archive_of(arena, &.{.{ .name = "ymir-tui", .data = "new tui" }});
    var no_server: MapSource = .{
        .urls = &.{ API, SUMS_URL, ARCHIVE_URL },
        .answers = &.{
            .{ .data = RELEASE },
            .{ .data = try sums_of(arena, archive) },
            .{ .data = archive },
        },
    };
    const empty =
        try install(arena, io, no_server.source(), TEST_REPO, OLDER, TEST_TARGET, place);
    try testing.expectEqualStrings(
        "the archive has no " ++ TEST_FOLDER ++ "/ymir-server; nothing changed",
        empty.failure,
    );
    try expect_unchanged(io, bin);
}

// no reference test: git grep -n "@(test)" a0301b53d -- src/update (newer, parse and fetch only;
// no test installs a release)
test "update install: an up-to-date build fetches nothing past the release object" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var bin = try old_bin(io, &tmp);
    defer bin.close(io);
    const place: Place = .{ .dir = bin, .path = "bin" };
    for ([_][]const u8{ LATEST, NEWER }) |version| {
        var map: MapSource = .{ .urls = &.{API}, .answers = &.{.{ .data = RELEASE }} };
        const outcome =
            try install(arena, io, map.source(), TEST_REPO, version, TEST_TARGET, place);
        try testing.expectEqualStrings("v" ++ LATEST, outcome.current);
        try testing.expectEqual(1, map.calls);
    }
    var no_repo: MapSource = .{ .urls = &.{}, .answers = &.{} };
    const outcome = try install(arena, io, no_repo.source(), "", OLDER, TEST_TARGET, place);
    try testing.expectEqualStrings(update.NO_REPO, outcome.failure);
    try testing.expectEqual(0, no_repo.calls);
    try expect_unchanged(io, bin);
}

// no reference test: git grep -n "@(test)" a0301b53d -- src/update (newer, parse and fetch only;
// no test installs a release)
test "update install: a failed swap puts the files replaced before back" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "bin/ymir-tui");
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/ymir-server", .data = "old server" });
    var bin = try tmp.dir.openDir(io, "bin", .{});
    defer bin.close(io);
    const archive = try archive_of(arena, &NEW_FILES);
    var map: MapSource = .{
        .urls = &.{ API, SUMS_URL, ARCHIVE_URL },
        .answers = &.{
            .{ .data = RELEASE },
            .{ .data = try sums_of(arena, archive) },
            .{ .data = archive },
        },
    };
    const place: Place = .{ .dir = bin, .path = "bin" };
    const outcome = try install(arena, io, map.source(), TEST_REPO, OLDER, TEST_TARGET, place);
    try testing.expect(std.mem.startsWith(u8, outcome.failure, "cannot replace ymir-tui: IsDir;"));
    try testing.expectEqual(.directory, (try bin.statFile(io, "ymir-tui", .{})).kind);
    try testing.expect(!exists(io, bin, "ymir-tui.old"));
    const back = "the files replaced before it are back";
    try testing.expect(std.mem.endsWith(u8, outcome.failure, back));
    try expect_file(io, bin, "ymir-server", "old server");
    try testing.expect(!exists(io, bin, "ymir-server.old"));
    try testing.expect(!exists(io, bin, WORK_FOLDER));
}

/// A zip of `files` with their full names, in the caller's arena, to change in place.
fn zip_of(arena: Allocator, files: []const File) ![]u8 {
    var out: Writer.Allocating = .init(arena);
    var encoder: zip_pack.Encoder = .{};
    defer encoder.deinit(arena);
    for (files) |file| try encoder.add(arena, &out.writer, file.name, file.data, .executable);
    try encoder.finish(&out.writer);
    return out.written();
}

/// Replaces each `from` in `bytes` with `to` of the same length.
fn patch(bytes: []u8, from: []const u8, to: []const u8) void {
    std.debug.assert(from.len == to.len);
    var start: usize = 0;
    while (std.mem.findPos(u8, bytes, start, from)) |at| {
        @memcpy(bytes[at..][0..to.len], to);
        start = at + to.len;
    }
}

/// Installs `archive` (with its right sha256) into a fresh old folder in `tmp`.
fn install_archive(arena: Allocator, tmp: *testing.TmpDir, archive: []const u8) !Outcome {
    const io = testing.io;
    var bin = try old_bin(io, tmp);
    defer bin.close(io);
    var map: MapSource = .{
        .urls = &.{ API, SUMS_URL, ARCHIVE_URL },
        .answers = &.{
            .{ .data = RELEASE },
            .{ .data = try sums_of(arena, archive) },
            .{ .data = archive },
        },
    };
    const place: Place = .{ .dir = bin, .path = "bin" };
    return install(arena, io, map.source(), TEST_REPO, OLDER, TEST_TARGET, place);
}

test "update install: an absolute, dot-dot or repeated entry name replaces nothing" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const server = TEST_FOLDER ++ "/ymir-server";
    const Case = struct {
        files: []const File,
        from: []const u8,
        to: []const u8,
        failure: []const u8,
    };
    const cases = [_]Case{
        .{
            .files = &.{
                .{ .name = "_" ++ server, .data = "abs" },
                .{ .name = server, .data = "new" },
            },
            .from = "_" ++ TEST_FOLDER,
            .to = "/" ++ TEST_FOLDER,
            .failure = "cannot unpack the archive: ZipBadFilename; nothing changed",
        },
        .{
            .files = &.{
                .{ .name = TEST_FOLDER ++ "/aa/ymir-tui", .data = "dots" },
                .{ .name = server, .data = "new" },
            },
            .from = "/aa/",
            .to = "/../",
            .failure = "cannot unpack the archive: ZipBadFilename; nothing changed",
        },
        .{
            .files = &.{
                .{ .name = server, .data = "one" },
                .{ .name = TEST_FOLDER ++ "/ymir-servez", .data = "two" },
            },
            .from = "ymir-servez",
            .to = "ymir-server",
            .failure = "cannot unpack the archive: DuplicateEntry; nothing changed",
        },
    };
    for (cases) |case| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const archive = try zip_of(arena, case.files);
        patch(archive, case.from, case.to);
        const outcome = try install_archive(arena, &tmp, archive);
        try testing.expectEqualStrings(case.failure, outcome.failure);
        var bin = try tmp.dir.openDir(io, "bin", .{});
        defer bin.close(io);
        try expect_unchanged(io, bin);
    }
}

test "update install: a link entry unpacks as a plain file, and the work folder is fresh and 0700" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tui = TEST_FOLDER ++ "/ymir-tui";
    const archive = try zip_of(arena, &.{
        .{ .name = TEST_FOLDER ++ "/ymir-server", .data = "new server" },
        .{ .name = tui, .data = "/etc/passwd" },
    });
    // The central header of the last entry: its name is the last one in the archive.
    const name_at = std.mem.findLast(u8, archive, tui).?;
    const header = name_at - @sizeOf(std.zip.CentralDirectoryFileHeader);
    const signature = &std.zip.central_file_header_sig;
    try testing.expectEqualSlices(u8, signature, archive[header..][0..4]);
    std.mem.writeInt(u32, archive[header + 38 ..][0..4], 0o120777 << 16, .little);
    const outcome = try install_archive(arena, &tmp, archive);
    try testing.expectEqual(2, outcome.installed.changes.len);
    var bin = try tmp.dir.openDir(io, "bin", .{});
    defer bin.close(io);
    const stat = try bin.statFile(io, "ymir-tui", .{ .follow_symlinks = false });
    try testing.expectEqual(Io.File.Kind.file, stat.kind);
    try expect_file(io, bin, "ymir-tui", "/etc/passwd");
    // A folder left by an earlier run goes; the new one has the mode 0700.
    try bin.createDirPath(io, WORK_FOLDER ++ "/stale");
    var work = try make_work(io, bin);
    defer work.close(io);
    try testing.expect(!exists(io, work, "stale"));
    if (comptime Io.File.Permissions.has_executable_bit) {
        const work_stat = try bin.statFile(io, WORK_FOLDER, .{});
        try testing.expectEqual(0o700, work_stat.permissions.toMode() & 0o777);
    }
    try bin.deleteTree(io, WORK_FOLDER);
}

test "update install: a release file URL is HTTPS on github.com under the release page" {
    const prefix = "https://github.com/o/ymir/releases/download/";
    try testing.expect(release_url_allowed(ARCHIVE_URL, prefix));
    try testing.expect(release_url_allowed(prefix ++ "v1.3.0-rc.1/ymir_a+b.zip", prefix));
    const refused = [_][]const u8{
        "https://github.com:443/o/ymir/releases/download/v1/x.zip",
        "https://github.com.evil/o/ymir/releases/download/v1/x.zip",
        "https://user@github.com/o/ymir/releases/download/v1/x.zip",
        "https://github.com@evil.example/o/ymir/releases/download/v1/x.zip",
        "https://github.com:8443/o/ymir/releases/download/v1/x.zip",
        "http://github.com/o/ymir/releases/download/v1/x.zip",
        "https://github.com/o/ymirx/releases/download/v1/x.zip",
        prefix,
        prefix ++ "v1/../../../../evil/r/releases/download/v1/x.zip",
        prefix ++ "v1/%2e%2e/x.zip",
        prefix ++ "v1/x.zip?u=1",
        prefix ++ "v1/x.zip#f",
        prefix ++ "v1//x.zip",
    };
    for (refused) |url| try testing.expect(!release_url_allowed(url, prefix));
}

test "update install: the sums lines, the program names and the report" {
    const hex = &HEX_A;
    const sums = HEX_A ++ "  a.zip\r\n" ++ HEX_A[0..63] ++ "x  b.zip\n" ++ HEX_C ++ " *b.zip\n";
    try testing.expectEqualStrings(hex, sum_of(sums, "a.zip").?);
    try testing.expectEqualStrings(&HEX_C, sum_of(sums, "b.zip").?);
    try testing.expectEqual(null, sum_of(sums, "c.zip"));
    try testing.expectEqual(null, sum_of(sums, "a.zi"));
    try testing.expectEqualStrings("ymir-server.exe", Program.server.file_name(.windows));
    try testing.expectEqualStrings("libfff_c.dylib", Program.fff.file_name(.macos));
    try testing.expectEqualStrings("ymir", Program.gui.file_name(.linux));
    try testing.expectEqual(Program.tui, program_of("f/ymir-tui", "f", .linux).?);
    try testing.expectEqual(null, program_of("f/sub/ymir-tui", "f", .linux));
    try testing.expectEqual(null, program_of("g/ymir-tui", "f", .linux));
    var out_buffer: [512]u8 = undefined;
    var err_buffer: [128]u8 = undefined;
    var out: Writer = .fixed(&out_buffer);
    var err: Writer = .fixed(&err_buffer);
    const changes = [_]Change{
        .{ .name = "ymir-server", .action = .replaced },
        .{ .name = "ymir", .action = .not_installed },
    };
    const installed: Outcome = .{ .installed = .{ .tag = "v1.3.0", .changes = &changes } };
    try testing.expectEqual(0, try report(installed, "1.2.0", "/opt/ymir", &out, &err));
    const current: Outcome = .{ .current = "v1.3.0" };
    try testing.expectEqual(0, try report(current, "1.3.0", "/opt/ymir", &out, &err));
    try testing.expectEqualStrings(
        "installed v1.3.0 in /opt/ymir (this build: 1.2.0)\n" ++
            "  replaced ymir-server; the old one is ymir-server.old\n" ++
            "  skipped ymir: not installed in this folder\n" ++
            "A running host keeps the old version until it starts again.\n" ++
            "ymir-server 1.3.0 is up to date (latest release v1.3.0); nothing to install\n",
        out.buffered(),
    );
    const failed = try report(.{ .failure = "no net" }, "1.2.0", "/opt/ymir", &out, &err);
    try testing.expectEqual(update.EXIT_FAILED, failed);
    try testing.expectEqualStrings("update: no net\n", err.buffered());
}

/// A test source that serves API/sums from memory and streams the archive from an on-disk
/// fixture file in unaligned chunks without allocating archive bytes in the install arena.
const StreamingFileSource = struct {
    io: Io,
    dir: Io.Dir,
    archive_path: []const u8,
    sums: []const u8,
    fetch_calls: u32 = 0,
    stream_calls: u32 = 0,
    archive_fetches: u32 = 0,
    ignore_limit: bool = false,

    fn source(self: *StreamingFileSource) Source {
        return .{ .context = self, .fetch_fn = fetch, .stream_fn = stream };
    }

    fn fetch(
        context: *anyopaque,
        arena: Allocator,
        url: []const u8,
        bytes_max: u32,
        kind: update.FetchKind,
    ) Allocator.Error!Source.Fetched {
        const self: *StreamingFileSource = @ptrCast(@alignCast(context));
        self.fetch_calls += 1;
        if (std.mem.eql(u8, url, API)) {
            std.debug.assert(kind == .api);
            return .{ .data = RELEASE };
        }
        if (std.mem.eql(u8, url, SUMS_URL)) {
            std.debug.assert(kind == .asset);
            return .{ .data = self.sums };
        }
        if (std.mem.eql(u8, url, ARCHIVE_URL)) {
            self.archive_fetches += 1;
            const data = self.dir.readFileAlloc(
                self.io,
                self.archive_path,
                arena,
                .limited(bytes_max),
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.StreamTooLong => return .{
                    .failure = "the release file is larger than its limit",
                },
                else => return .{ .failure = @errorName(err) },
            };
            return .{ .data = data };
        }
        return .{ .failure = "the release file is not there (HTTP 404)" };
    }

    fn stream(
        context: *anyopaque,
        _: Allocator,
        url: []const u8,
        bytes_max: u32,
        kind: update.FetchKind,
        out: *Writer,
    ) Allocator.Error!Source.Streamed {
        const self: *StreamingFileSource = @ptrCast(@alignCast(context));
        std.debug.assert(kind == .asset and std.mem.eql(u8, url, ARCHIVE_URL));
        self.stream_calls += 1;
        const file = self.dir.openFile(self.io, self.archive_path, .{}) catch |err| {
            return .{ .failure = @errorName(err) };
        };
        defer file.close(self.io);
        var read_buf: [19 * 1024]u8 = undefined;
        var reader = file.reader(self.io, &read_buf);
        const limit: u32 = if (self.ignore_limit) std.math.maxInt(u32) else bytes_max;
        return switch (update.stream_limited(&reader.interface, out, limit)) {
            .ok => .ok,
            .too_large => .{ .failure = "the release file is larger than its limit" },
            .read_failed => .{ .failure = "cannot reach GitHub: ReadFailed" },
            .write_failed => .write_failed,
        };
    }
};

test "update install: streaming download hashes incrementally and unpacks within bounded RAM" {
    const io = testing.io;
    var fixture_arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer fixture_arena_state.deinit();
    const fixture_arena = fixture_arena_state.allocator();

    // Build an archive larger than 4x the 64 KiB stream chunk size: stored + deflated entries.
    const server_bytes = try fixture_arena.alloc(u8, 260 * 1024);
    var state: u64 = 0x9e37_79b9_7f4a_7c15;
    for (server_bytes) |*byte| {
        state ^= state << 13;
        state ^= state >> 7;
        state ^= state << 17;
        byte.* = @truncate(state);
    }
    const tui_bytes = try fixture_arena.alloc(u8, 96 * 1024);
    for (tui_bytes, 0..) |*byte, index| byte.* = @truncate((index / 32) & 0x1f);

    const archive = try archive_of(fixture_arena, &.{
        .{ .name = "LICENSE", .data = "MIT" },
        .{ .name = "ymir-server", .data = server_bytes },
        .{ .name = "ymir-tui", .data = tui_bytes },
    });
    try testing.expect(archive.len > update.STREAM_CHUNK_BYTES * 4);
    const sums = try sums_of(fixture_arena, archive);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "fixture.zip", .data = archive });
    var bin = try old_bin(io, &tmp);
    defer bin.close(io);

    // 16 KiB total arena budget is < 1/16th of the archive: buffering in RAM would OOM.
    var bounded_mem: [16 * 1024]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&bounded_mem);
    var streaming: StreamingFileSource = .{
        .io = io,
        .dir = tmp.dir,
        .archive_path = "fixture.zip",
        .sums = sums,
    };
    const place: Place = .{ .dir = bin, .path = "bin" };
    const outcome =
        try install(fba.allocator(), io, streaming.source(), TEST_REPO, OLDER, TEST_TARGET, place);
    const installed = outcome.installed;
    try testing.expectEqualStrings("v" ++ LATEST, installed.tag);
    try testing.expectEqual(2, installed.changes.len);
    try testing.expectEqual(2, streaming.fetch_calls);
    try testing.expectEqual(1, streaming.stream_calls);
    try testing.expectEqual(0, streaming.archive_fetches);
    try testing.expect(fba.end_index < bounded_mem.len);

    const installed_server =
        try bin.readFileAlloc(io, "ymir-server", fixture_arena, .limited(512 * 1024));
    try testing.expectEqualSlices(u8, server_bytes, installed_server);
    const installed_tui =
        try bin.readFileAlloc(io, "ymir-tui", fixture_arena, .limited(256 * 1024));
    try testing.expectEqualSlices(u8, tui_bytes, installed_tui);
    try expect_file(io, bin, "ymir-server.old", "old server");
    try expect_file(io, bin, "ymir-tui.old", "old tui");
    try testing.expect(!exists(io, bin, WORK_FOLDER));
}

test "update install: oversize stream or sink overflow aborts with nothing changed" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var bin = try old_bin(io, &tmp);
    defer bin.close(io);

    // 1. Source reports an oversize download during install: nothing is swapped or left behind.
    const archive = try archive_of(arena, &NEW_FILES);
    var over_map: MapSource = .{
        .urls = &.{ API, SUMS_URL, ARCHIVE_URL },
        .answers = &.{
            .{ .data = RELEASE },
            .{ .data = try sums_of(arena, archive) },
            .{ .failure = "the release file is larger than its limit" },
        },
    };
    const place: Place = .{ .dir = bin, .path = "bin" };
    const over_outcome =
        try install(arena, io, over_map.source(), TEST_REPO, OLDER, TEST_TARGET, place);
    try testing.expectEqualStrings(
        "cannot download " ++ TEST_ARCHIVE ++
            ": the release file is larger than its limit; nothing changed",
        over_outcome.failure,
    );
    try expect_unchanged(io, bin);

    // 2. ArchiveSink enforces bytes_max even if a source attempts to write past the limit.
    const payload = try arena.alloc(u8, 4096);
    @memset(payload, 0x5a);
    try tmp.dir.writeFile(io, .{ .sub_path = "over.zip", .data = payload });
    var streaming: StreamingFileSource = .{
        .io = io,
        .dir = tmp.dir,
        .archive_path = "over.zip",
        .sums = "",
        .ignore_limit = true,
    };
    const out_file = try tmp.dir.createFile(io, "capped.zip", .{ .read = true });
    defer out_file.close(io);
    const capped = try stream_archive(
        arena,
        io,
        streaming.source(),
        ARCHIVE_URL,
        TEST_ARCHIVE,
        out_file,
        1024,
    );
    try testing.expectEqualStrings(
        "cannot download " ++ TEST_ARCHIVE ++
            ": the release file is larger than its limit; nothing changed",
        capped.failure,
    );
    const stat = try out_file.stat(io);
    try testing.expect(stat.size <= 1024);
}
