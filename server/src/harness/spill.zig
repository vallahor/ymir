//! Spill files: the whole text of a tool result that was cut, a background job's whole output
//! and a gate runner step's log and exit file. They live in the session's spill folder
//! `<root>/<session id>`, outside the project: the root is `$TMPDIR/ymir-out`, else
//! `$XDG_RUNTIME_DIR/ymir-out`, else `/tmp/ymir-out-<uid>` (`root_path`). The root must be this
//! user's own closed folder; else nothing spills. A prune at a runner's start removes a
//! session folder whose newest file is older than SPILL_DAYS: a session used within the week
//! keeps all its files.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Io = std.Io;
const private = @import("../store/private.zig");
const secret_mask = @import("../agent/secret_mask.zig");
const vault_redact = @import("../vault/redact.zig");

/// Days a session's spill folder is kept after its newest file.
pub const SPILL_DAYS: u32 = 7;
/// The folder of the session spill folders, in the temp folder.
pub const ROOT_FOLDER = "ymir-out";
/// A spill file is open to its owner only: it can hold a command's secrets.
pub const FILE_PERMISSIONS: Io.File.Permissions = if (builtin.os.tag == .windows)
    .default_file
else
    .fromMode(0o600);
/// The most folder entries one prune looks at, per folder.
const ENTRIES_MAX: u32 = 10_000;
const PRUNE_STAMP = ".pruned";
/// The most bytes of a call id in a spill file name.
pub const NAME_MAX = 64;

/// A spill file's name part from a call id: each character in `[A-Za-z0-9_-]` kept, any other
/// character (one byte or more) one `_`, cut when the name has NAME_MAX bytes; "call" for an
/// empty id. A repeated id still gets a new file: the name ends with the time and a counter.
pub const Name = struct {
    bytes: [NAME_MAX]u8 = undefined,
    len: u8 = 0,

    pub fn of(id: []const u8) Name {
        var name: Name = .{};
        var index: usize = 0;
        while (index < id.len and name.len < NAME_MAX) {
            const byte = id[index];
            const keep = std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-';
            name.bytes[name.len] = if (keep) byte else '_';
            name.len += 1;
            index += character_length(id[index..]);
        }
        if (name.len == 0) {
            @memcpy(name.bytes[0.."call".len], "call");
            name.len = "call".len;
        }
        return name;
    }

    pub fn text(name: *const Name) []const u8 {
        return name.bytes[0..name.len];
    }

    /// The bytes of the UTF-8 character at the start of `rest`; 1 for a byte that starts none.
    fn character_length(rest: []const u8) usize {
        assert(rest.len > 0);
        const length = std.unicode.utf8ByteSequenceLength(rest[0]) catch return 1;
        if (length > rest.len) return 1;
        _ = std.unicode.utf8Decode(rest[0..length]) catch return 1;
        return length;
    }
};

pub const Spill = struct {
    io: Io,
    dir: []const u8,
    /// Added to the time in the file names: names stay unique within the process.
    number: std.atomic.Value(u64) = .init(0),
    /// The secret values masked in each file besides the shapes; null: the shapes only. Must
    /// outlive the spill.
    secrets: ?*secret_mask.Known = null,
    /// Optional compiled Vault Layer 2 redactor applied to every byte before touching disk.
    /// Must outlive the spill.
    redactor: ?*const vault_redact.Redactor = null,

    /// A new spill file for call `id`: `<dir>/<id name>-<hex>.txt`, the hex the time in ns
    /// plus a counter, so a repeated or missing id, or two ids that clean the same, never share
    /// a file. In `arena`; null when the harness has no spill folder.
    pub fn path(
        spill: *Spill,
        arena: std.mem.Allocator,
        id: []const u8,
    ) error{OutOfMemory}!?[]const u8 {
        if (spill.dir.len == 0) return null;
        const name: Name = .of(id);
        const now: u64 = @intCast(@max(0, Io.Timestamp.now(spill.io, .real).nanoseconds));
        const number = spill.number.fetchAdd(1, .monotonic);
        return try arena.print(
            "{s}{c}{s}-{x}.txt",
            .{ spill.dir, std.fs.path.sep, name.text(), now +% number },
        );
    }

    /// Opens a streaming spill writer for `file` (mode 0600; its folder made). Every byte
    /// passes through Vault Layer 2 streaming redaction (when attached) and `secret_mask` before
    /// touching disk. Call `finish` before `deinit`; an unfinished or failed stream deletes its
    /// partial file and zeroizes all working buffers.
    pub fn open_stream(
        spill: *Spill,
        gpa: std.mem.Allocator,
        file: []const u8,
    ) error{OutOfMemory}!?StreamWriter {
        assert(file.len > 0);
        Io.Dir.cwd().createDirPath(spill.io, spill.dir) catch |err| {
            _ = lost(file, err);
            return null;
        };
        var stream_redactor: ?vault_redact.StreamRedactor = null;
        if (spill.redactor) |redactor| {
            if (!redactor.is_empty()) {
                stream_redactor = try vault_redact.StreamRedactor.init(gpa, redactor);
            }
        }
        errdefer if (stream_redactor) |*sr| sr.deinit(gpa);

        const handle = Io.Dir.cwd().createFile(spill.io, file, .{
            .permissions = FILE_PERMISSIONS,
        }) catch |err| {
            if (stream_redactor) |*sr| sr.deinit(gpa);
            _ = lost(file, err);
            return null;
        };
        return .{
            .io = spill.io,
            .file = handle,
            .path = file,
            .secrets = spill.secrets,
            .redactor = if (stream_redactor != null) spill.redactor else null,
            .stream_redactor = stream_redactor,
        };
    }

    /// Writes `bytes`, its secrets masked and vaulted secrets redacted, as the spill file `file`
    /// (mode 0600; its folder made). False when it cannot: a partial file is removed.
    pub fn write_at(
        spill: *Spill,
        arena: std.mem.Allocator,
        file: []const u8,
        bytes: []const u8,
    ) error{OutOfMemory}!bool {
        assert(file.len > 0);
        if (spill.redactor) |redactor| {
            if (!redactor.is_empty()) {
                var stream = (try spill.open_stream(arena, file)) orelse return false;
                defer stream.deinit(arena);
                if (!try stream.write(arena, bytes)) return false;
                return try stream.finish(arena);
            }
        }
        const masked = try secret_mask.replace(arena, bytes, spill.secrets);
        Io.Dir.cwd().createDirPath(spill.io, spill.dir) catch |err| return lost(file, err);
        Io.Dir.cwd().writeFile(spill.io, .{
            .sub_path = file,
            .data = masked.text,
            .flags = .{ .permissions = FILE_PERMISSIONS },
        }) catch |err| {
            Io.Dir.cwd().deleteFile(spill.io, file) catch |delete_err|
                std.log.debug("spill: {s}: {t}", .{ file, delete_err });
            return lost(file, err);
        };
        return true;
    }

    /// Writes `bytes` to a new spill file for call `id` (`path`, `write_at`). The path is in
    /// `arena`; null when the harness has no spill folder or the file could not be written
    /// (the cut then names no file).
    pub fn write(
        spill: *Spill,
        arena: std.mem.Allocator,
        id: []const u8,
        bytes: []const u8,
    ) error{OutOfMemory}!?[]const u8 {
        const file = (try spill.path(arena, id)) orelse return null;
        return if (try spill.write_at(arena, file, bytes)) file else null;
    }

    const WriteError = Io.Dir.CreateDirPathError || Io.Dir.WriteFileError || Io.File.OpenError;

    fn lost(file: []const u8, err: WriteError) bool {
        std.log.debug("spill: {s}: {t}", .{ file, err });
        return false;
    }

    /// Streaming spill writer that applies Vault Layer 2 redaction and `secret_mask` before any
    /// byte reaches disk. Zeroizes all working buffers on `finish` and `deinit`.
    pub const StreamWriter = struct {
        io: Io,
        file: ?Io.File,
        /// Borrowed path valid until `deinit`.
        path: []const u8,
        /// Borrowed known secret set; must outlive this stream.
        secrets: ?*secret_mask.Known,
        /// Borrowed Vault Layer 2 redactor; must outlive this stream.
        redactor: ?*const vault_redact.Redactor,
        stream_redactor: ?vault_redact.StreamRedactor,
        mask: secret_mask.FileMask = .{},
        failed: bool = false,
        finished: bool = false,

        const MaskSink = struct {
            stream_writer: *StreamWriter,
            gpa: std.mem.Allocator,
            oom: bool = false,
            io_failed: bool = false,
            writer: Io.Writer,

            const VTABLE: Io.Writer.VTable = .{
                .drain = drain,
            };

            fn init(stream_writer: *StreamWriter, gpa: std.mem.Allocator) MaskSink {
                return .{
                    .stream_writer = stream_writer,
                    .gpa = gpa,
                    .writer = .{
                        .vtable = &VTABLE,
                        .buffer = &.{},
                        .end = 0,
                    },
                };
            }

            fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
                const self: *MaskSink = @fieldParentPtr("writer", w);
                assert(data.len > 0);
                if (w.end > 0) {
                    try self.emit(w.buffer[0..w.end]);
                    w.end = 0;
                }
                var consumed: usize = 0;
                for (data[0 .. data.len - 1]) |slice| {
                    try self.emit(slice);
                    consumed += slice.len;
                }
                const last = data[data.len - 1];
                for (0..splat) |_| {
                    try self.emit(last);
                    consumed += last.len;
                }
                return consumed;
            }

            fn emit(self: *MaskSink, slice: []const u8) Io.Writer.Error!void {
                if (slice.len == 0) return;
                const ok = self.stream_writer.write_masked(
                    self.gpa,
                    slice,
                    false,
                ) catch |err| switch (err) {
                    error.OutOfMemory => {
                        self.oom = true;
                        return error.WriteFailed;
                    },
                };
                if (!ok) {
                    self.io_failed = true;
                    return error.WriteFailed;
                }
            }
        };

        /// Feeds an arbitrary chunk into the streaming spill writer.
        pub fn write(
            self: *StreamWriter,
            gpa: std.mem.Allocator,
            bytes: []const u8,
        ) error{OutOfMemory}!bool {
            assert(!self.finished);
            if (self.failed or self.file == null) return false;
            if (bytes.len == 0) return true;
            if (self.stream_redactor) |*sr| {
                const redactor = self.redactor.?;
                var sink = MaskSink.init(self, gpa);
                sr.feed(redactor, bytes, &sink.writer) catch {
                    self.abort();
                    if (sink.oom) return error.OutOfMemory;
                    return false;
                };
                return true;
            }
            return self.write_masked(gpa, bytes, false);
        }

        /// Flushes any held overlap tails on EOF, closes the file, and zeroizes working buffers.
        pub fn finish(self: *StreamWriter, gpa: std.mem.Allocator) error{OutOfMemory}!bool {
            if (self.finished) return !self.failed;
            self.finished = true;
            defer self.zeroize_buffers();
            if (self.failed or self.file == null) {
                self.abort();
                return false;
            }
            if (self.stream_redactor) |*sr| {
                const redactor = self.redactor.?;
                var sink = MaskSink.init(self, gpa);
                sr.finish(redactor, &sink.writer) catch {
                    self.abort();
                    if (sink.oom) return error.OutOfMemory;
                    return false;
                };
            }
            if (!try self.write_masked(gpa, "", true)) return false;
            if (self.file) |handle| {
                handle.close(self.io);
                self.file = null;
            }
            return !self.failed;
        }

        /// Releases buffers and removes any partial file if `finish` did not succeed.
        pub fn deinit(self: *StreamWriter, gpa: std.mem.Allocator) void {
            if (!self.finished and self.file != null) {
                self.abort();
            } else if (self.file) |handle| {
                handle.close(self.io);
                self.file = null;
            }
            self.zeroize_buffers();
            if (self.stream_redactor) |*sr| sr.deinit(gpa);
            self.mask.deinit(gpa);
            self.* = undefined;
        }

        fn write_masked(
            self: *StreamWriter,
            gpa: std.mem.Allocator,
            bytes: []const u8,
            final: bool,
        ) error{OutOfMemory}!bool {
            const handle = self.file orelse return false;
            var scratch: std.heap.ArenaAllocator = .init(gpa);
            defer scratch.deinit();
            const masked = self.mask.feed(
                gpa,
                scratch.allocator(),
                bytes,
                self.secrets,
                final,
            ) catch |err| switch (err) {
                error.OutOfMemory => {
                    self.abort();
                    return error.OutOfMemory;
                },
            };
            if (masked.len == 0) return true;
            handle.writeStreamingAll(self.io, masked) catch |err| {
                std.log.debug("spill: {s}: {t}", .{ self.path, err });
                self.abort();
                return false;
            };
            return true;
        }

        fn zeroize_buffers(self: *StreamWriter) void {
            if (self.stream_redactor) |*sr| sr.zeroize();
            if (self.mask.kept.items.len > 0) {
                std.crypto.secureZero(u8, self.mask.kept.items);
            }
        }

        fn abort(self: *StreamWriter) void {
            self.failed = true;
            if (self.file) |handle| {
                handle.close(self.io);
                self.file = null;
            }
            Io.Dir.cwd().deleteFile(self.io, self.path) catch |delete_err|
                std.log.debug("spill: {s}: {t}", .{ self.path, delete_err });
        }
    };
};

/// The path of the spill root, not checked, in `arena`: on POSIX `$TMPDIR/ymir-out`, else
/// `$XDG_RUNTIME_DIR/ymir-out` (per user on Linux), else `/tmp/ymir-out-<uid>`; on Windows
/// `<temp>/ymir-out` (the user's own temp folder).
pub fn root_path(
    arena: std.mem.Allocator,
    env: *const std.process.Environ.Map,
    temp: []const u8,
) error{OutOfMemory}![]const u8 {
    if (builtin.os.tag == .windows) return std.fs.path.join(arena, &.{ temp, ROOT_FOLDER });
    for ([_][]const u8{ "TMPDIR", "XDG_RUNTIME_DIR" }) |name| {
        const base = env.get(name) orelse continue;
        if (base.len > 0) return std.fs.path.join(arena, &.{ base, ROOT_FOLDER });
    }
    return arena.print("/tmp/{s}-{d}", .{ ROOT_FOLDER, std.c.getuid() });
}

/// The root of the spill folders (`root_path` of environment `env` and temp folder `temp`), in
/// `arena`, made when it is missing. "" when it is not this user's own closed folder.
pub fn root_of(
    arena: std.mem.Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    temp: []const u8,
) error{OutOfMemory}![]const u8 {
    const root = try root_path(arena, env, temp);
    return if (private_folder(arena, io, root)) root else "";
}

/// The spill folder of session `session` in root `root` (`root_of`), in `arena`. "" when
/// there is no root: then nothing spills.
pub fn session_folder(
    arena: std.mem.Allocator,
    root: []const u8,
    session: []const u8,
) error{OutOfMemory}![]const u8 {
    if (root.len == 0) return "";
    return std.fs.path.join(arena, &.{ root, session });
}

/// Makes folder `path` (mode 0700 on POSIX) when it is missing. True when it is a folder, not a
/// link, of this user and closed to group and others. A folder of another user, or one open to
/// others, is refused, never changed. On Windows the temp folder is the user's own.
fn private_folder(arena: std.mem.Allocator, io: Io, path: []const u8) bool {
    if (builtin.os.tag == .windows) {
        Io.Dir.cwd().createDirPath(io, path) catch return false;
        return true;
    }
    const path_z = arena.dupeSentinel(u8, path, 0) catch return false;
    // EEXIST: another runner made it meanwhile; the check below decides.
    _ = std.c.mkdir(path_z, 0o700);
    return private.own_closed_folder(path_z);
}

/// At most once per day, removes session folders and loose files older than SPILL_DAYS.
/// Gives the count removed. The caller supplies its private spill root.
pub fn prune(io: Io, root: []const u8, now: Io.Timestamp) u32 {
    if (root.len == 0) return 0;
    var folder = Io.Dir.cwd().openDir(io, root, .{
        .iterate = true,
        .follow_symlinks = false,
    }) catch return 0;
    defer folder.close(io);
    if (!prune_due(io, folder, now)) return 0;
    const before = now.nanoseconds - @as(i96, SPILL_DAYS) * std.time.ns_per_day;
    var entries = folder.iterate();
    var removed: u32 = 0;
    var seen: u32 = 0;
    while (seen < ENTRIES_MAX) : (seen += 1) {
        const entry = (entries.next(io) catch break) orelse break;
        if (std.mem.eql(u8, entry.name, PRUNE_STAMP)) continue;
        const stat = folder.statFile(io, entry.name, .{ .follow_symlinks = false }) catch continue;
        const newest = switch (entry.kind) {
            .directory => newest_in(io, folder, entry.name, stat.mtime.nanoseconds) orelse continue,
            else => stat.mtime.nanoseconds,
        };
        if (newest >= before) continue;
        switch (entry.kind) {
            .directory => folder.deleteTree(io, entry.name) catch continue,
            else => folder.deleteFile(io, entry.name) catch continue,
        }
        removed += 1;
    }
    return removed;
}

fn prune_due(io: Io, folder: Io.Dir, now: Io.Timestamp) bool {
    if (folder.statFile(io, PRUNE_STAMP, .{ .follow_symlinks = false })) |stat| {
        if (stat.kind == .file) {
            if (stat.mtime.nanoseconds > now.nanoseconds - std.time.ns_per_day) return false;
        }
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return false,
    }
    // Replace the stamp itself, never write through a link at its name.
    var stamp = folder.createFileAtomic(io, PRUNE_STAMP, .{
        .permissions = FILE_PERMISSIONS,
        .replace = true,
    }) catch return false;
    defer stamp.deinit(io);
    stamp.file.setTimestamps(io, .{ .modify_timestamp = .{ .new = now } }) catch return false;
    stamp.replace(io) catch return false;
    return true;
}

/// The newest change time of the folder and its entries; null when it does not open.
fn newest_in(io: Io, parent: Io.Dir, name: []const u8, folder_ns: i96) ?i96 {
    var folder = parent.openDir(io, name, .{ .iterate = true }) catch return null;
    defer folder.close(io);
    var newest = folder_ns;
    var entries = folder.iterate();
    var seen: u32 = 0;
    while (seen < ENTRIES_MAX) : (seen += 1) {
        const entry = (entries.next(io) catch return null) orelse break;
        const stat = folder.statFile(io, entry.name, .{ .follow_symlinks = false }) catch continue;
        newest = @max(newest, stat.mtime.nanoseconds);
    }
    return newest;
}

const testing = std.testing;

// reference: src/agent_core/spill_test.odin:56
test "reference: spill root refuses open folders and links" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var fixture = testing.tmpDir(.{});
    defer fixture.cleanup();
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const root = try fixture.dir.realPathFileAlloc(io, ".", arena);
    const dir = try std.fs.path.join(arena, &.{ root, "spill" });
    const link = try arena.print("{s}-link", .{dir});
    const dir_z = try arena.dupeSentinel(u8, dir, 0);
    try testing.expect(private_folder(arena, io, dir));
    try testing.expectEqual(0, std.c.chmod(dir_z, 0o777));
    try testing.expect(!private_folder(arena, io, dir));
    try testing.expectEqual(0, std.c.chmod(dir_z, 0o700));
    try fixture.dir.symLink(io, dir, "spill-link", .{ .is_directory = true });
    try testing.expect(private_folder(arena, io, dir));
    try testing.expect(!private_folder(arena, io, link));
}

// reference: src/agent_core/spill_test.odin:37
test "reference: spill prune keeps the mixed folder and skips the same day" {
    const io = testing.io;
    var fixture = testing.tmpDir(.{});
    defer fixture.cleanup();
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const temp = try fixture.dir.realPathFileAlloc(io, ".", arena);
    const root = try std.fs.path.join(arena, &.{ temp, "spill" });
    try testing.expect(private_folder(arena, io, root));
    var folder = try Io.Dir.cwd().openDir(io, root, .{});
    defer folder.close(io);
    const now = Io.Timestamp.now(io, .real);
    const then: Io.Timestamp = .{
        .nanoseconds = now.nanoseconds - (SPILL_DAYS + 1) * @as(i96, std.time.ns_per_day),
    };
    for ([_][]const u8{ "s1/old.txt", "s2/old.txt", "s2/new.txt" }) |path| {
        try reference_spill_file(arena, root, path);
    }
    for ([_][]const u8{ "s1/old.txt", "s2/old.txt", "s1" }) |path| {
        try reference_backdate(folder, path, then);
    }
    _ = prune(io, root, now);
    try testing.expectError(error.FileNotFound, folder.access(io, "s1", .{}));
    try folder.access(io, "s2/old.txt", .{});
    try folder.access(io, "s2/new.txt", .{});
    try reference_spill_file(arena, root, "s3/old.txt");
    try reference_backdate(folder, "s3/old.txt", then);
    try reference_backdate(folder, "s3", then);
    _ = prune(io, root, now);
    try folder.access(io, "s3/old.txt", .{});
}

fn reference_spill_file(arena: std.mem.Allocator, root: []const u8, name: []const u8) !void {
    const path = try std.fs.path.join(arena, &.{ root, name });
    var spill: Spill = .{ .io = testing.io, .dir = std.fs.path.dirname(path) orelse
        return error.MissingSpillFolder };
    try testing.expect(try spill.write_at(arena, path, "x"));
}

fn reference_backdate(folder: Io.Dir, path: []const u8, then: Io.Timestamp) !void {
    const io = testing.io;
    try folder.setTimestamps(io, path, .{
        .access_timestamp = .{ .new = then },
        .modify_timestamp = .{ .new = then },
    });
}

test "harness spill: the root is TMPDIR, else XDG_RUNTIME_DIR, else /tmp/ymir-out-<uid>" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try testing.expectEqualStrings(
        try arena.print("/tmp/ymir-out-{d}", .{std.c.getuid()}),
        try root_path(arena, &env, "/tmp"),
    );
    try env.put("XDG_RUNTIME_DIR", "/run/user/5");
    try testing.expectEqualStrings("/run/user/5/ymir-out", try root_path(arena, &env, "/tmp"));
    try env.put("TMPDIR", "/var/t");
    try testing.expectEqualStrings("/var/t/ymir-out", try root_path(arena, &env, "/var/t"));
}

// reference: src/agent_core/spill_test.odin:37
test "harness spill: the session folder is <temp>/ymir-out/<session>; the prune removes a folder whose newest file is older than SPILL_DAYS" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const temp = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("TMPDIR", temp);
    const root = try root_of(arena, io, &env, temp);
    try testing.expectEqualStrings(try std.fs.path.join(arena, &.{ temp, ROOT_FOLDER }), root);
    const recent = try session_folder(arena, root, "s_recent");
    try testing.expectEqualStrings(try std.fs.path.join(arena, &.{ root, "s_recent" }), recent);
    try testing.expectEqualStrings("", try session_folder(arena, "", "s_recent"));

    var spill: Spill = .{ .io = io, .dir = recent };
    const path = (try spill.write(arena, "c1_3", "whole text")).?;
    try testing.expectEqualStrings(recent, std.fs.path.dirname(path).?);
    try testing.expect(std.mem.startsWith(u8, std.fs.path.basename(path), "c1_3-"));
    try testing.expect(std.mem.endsWith(u8, path, ".txt"));
    // Only the old folder and both its files are old. The recent folder keeps its aged file.
    const now = Io.Timestamp.now(io, .real);
    const old = try session_folder(arena, root, "s_old");
    var old_spill: Spill = .{ .io = io, .dir = old };
    for ([_]i96{ 9, 8 }) |days| {
        const old_path = (try old_spill.write(arena, "tool", "old text")).?;
        var file = try Io.Dir.cwd().openFile(io, old_path, .{ .mode = .read_write });
        defer file.close(io);
        try file.setTimestamps(
            io,
            .{ .modify_timestamp = .{
                .new = .{ .nanoseconds = now.nanoseconds - days * std.time.ns_per_day },
            } },
        );
    }
    const aged: Io.Timestamp = .{ .nanoseconds = now.nanoseconds - 8 * std.time.ns_per_day };
    try reference_backdate(Io.Dir.cwd(), old, aged);
    try reference_backdate(Io.Dir.cwd(), path, aged);
    try testing.expectEqual(@as(u32, 1), prune(io, root, now));
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, old, .{}));
    try testing.expectEqualStrings(
        "whole text",
        try Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(64)),
    );
    // Six days on the recent folder stays; eight days on it goes too.
    try testing.expectEqual(
        @as(u32, 0),
        prune(io, root, .{ .nanoseconds = now.nanoseconds + 6 * std.time.ns_per_day }),
    );
    try testing.expectEqual(
        @as(u32, 1),
        prune(io, root, .{ .nanoseconds = now.nanoseconds + 8 * std.time.ns_per_day }),
    );
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, recent, .{}));
    try testing.expectEqual(@as(u32, 0), prune(io, "/no/such/ymir/folder", now));
}

test "harness spill: a spill file is named for the call id, then the time and a counter in hex" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var spill: Spill = .{ .io = io, .dir = dir };
    // The id keeps [A-Za-z0-9_-]; any other character, one byte or more, is one '_'.
    const cases = [_][2][]const u8{
        .{ "c1/3", "c1_3-" },
        .{ "", "call-" },
        .{ "a\u{e9}b", "a_b-" },
    };
    for (cases) |case| {
        const path = (try spill.write(arena, case[0], "whole")).?;
        const name = std.fs.path.basename(path);
        try testing.expectEqualStrings(dir, std.fs.path.dirname(path).?);
        try testing.expect(std.mem.startsWith(u8, name, case[1]));
        try testing.expect(std.mem.endsWith(u8, name, ".txt"));
        _ = try std.fmt.parseInt(u64, name[case[1].len .. name.len - ".txt".len], 16);
        const stat = try Io.Dir.cwd().statFile(io, path, .{});
        if (builtin.os.tag != .windows)
            try testing.expectEqual(0o600, stat.permissions.toMode() & 0o777);
    }
    // A repeated id, or two ids that clean the same, never share a file.
    const first = (try spill.write(arena, "a.b", "x")).?;
    try testing.expect(!std.mem.eql(u8, first, (try spill.write(arena, "a_b", "x")).?));
    const again = (try spill.write(arena, "x", "x")).?;
    try testing.expect(!std.mem.eql(u8, again, (try spill.write(arena, "x", "x")).?));
    // The name part is cut at 64 bytes.
    const long_id: [500]u8 = @splat('z');
    const long_name: [64]u8 = @splat('z');
    const long = (try spill.write(arena, &long_id, "x")).?;
    try testing.expect(std.mem.startsWith(u8, std.fs.path.basename(long), &(long_name ++ "-".*)));
    try testing.expect(long.len < dir.len + 100);
}

test "harness spill: a spill file holds the text with its secrets masked" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var known: secret_mask.Known = .{};
    defer known.deinit(testing.allocator);
    try known.add(testing.allocator, "hunter2" ++ "xyz", "my_key");
    known.sort();
    var spill: Spill = .{ .io = io, .dir = try tmp.dir.realPathFileAlloc(
        io,
        ".",
        arena,
    ), .secrets = &known };
    // The parts keep a whole token out of the source.
    const path = (try spill.write(arena, "tool", "a ghp" ++ "_ab12ab12ab12ab12ab12 b hunter2" ++
        "xyz c")).?;
    try testing.expectEqualStrings(
        "a [secret: github_token] b [secret: my_key] c",
        try Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(256)),
    );
}

test "harness spill: a spill file is open to its owner only (0600)" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var spill: Spill = .{ .io = io, .dir = dir };
    const paths = [_][]const u8{
        (try spill.write(arena, "tool", "text")).?,
        (try spill.write(arena, "c1_3", "text")).?,
    };
    for (paths) |path| {
        const stat = try Io.Dir.cwd().statFile(io, path, .{});
        try testing.expectEqual(0o600, stat.permissions.toMode() & 0o777);
    }
}

// reference: src/agent_core/spill_test.odin:55
test "codemode reference: spill root permissions and links" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const parent = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const folder = try arena.printSentinel("{s}/spill", .{parent}, 0);
    const link = try arena.printSentinel("{s}-link", .{folder}, 0);
    try testing.expect(private_folder(arena, io, folder));
    try testing.expectEqual(@as(c_int, 0), std.c.chmod(folder, 0o777));
    try testing.expect(!private_folder(arena, io, folder));
    try testing.expectEqual(@as(c_int, 0), std.c.chmod(folder, 0o700));
    try testing.expectEqual(@as(c_int, 0), std.c.symlink(folder, link));
    try testing.expect(private_folder(arena, io, folder));
    try testing.expect(!private_folder(arena, io, link));
}

test "harness spill: a root open to others is refused: nothing spills" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const temp = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const root = try std.fs.path.join(arena, &.{ temp, ROOT_FOLDER });
    try tmp.dir.createDir(io, ROOT_FOLDER, .fromMode(0o755));
    const root_z = try arena.dupeSentinel(u8, root, 0);
    try testing.expectEqual(@as(c_int, 0), std.c.chmod(root_z, 0o755));
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("TMPDIR", temp);
    try testing.expectEqualStrings("", try root_of(arena, io, &env, temp));
}

test "V3B spill streaming: split multi-encoding secrets write zero bytes" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", arena);

    const secret = "sk_live_V3B/a+b\"c<d>9876";
    const url_upper = "sk_live_V3B%2Fa%2Bb%22c%3Cd%3E9876";
    const url_lower = "sk_live_V3B%2fa%2bb%22c%3cd%3e9876";
    const json_esc = "sk_live_V3B/a+b\\\"c<d>9876";

    // Build phase-0, phase-1, and phase-2 Base64 (standard and URL-safe) encodings.
    var b64_buf: [64]u8 = undefined;
    const b64_p0 = try arena.dupe(u8, std.base64.standard.Encoder.encode(&b64_buf, secret));
    const b64_p1_full = std.base64.standard.Encoder.encode(&b64_buf, "X" ++ secret ++ "Y");
    const b64_p1 = try arena.dupe(u8, b64_p1_full);
    const b64_p2_full = std.base64.standard.Encoder.encode(&b64_buf, "XY" ++ secret ++ "Z");
    const b64_p2 = try arena.dupe(u8, b64_p2_full);
    const b64_url_p1 = try arena.dupe(
        u8,
        std.base64.url_safe_no_pad.Encoder.encode(&b64_buf, "X" ++ secret ++ "Y"),
    );

    const inputs = [_]vault_redact.SecretInput{
        try vault_redact.secret_input(secret),
    };
    var redactor = try vault_redact.Redactor.init(testing.allocator, &inputs);
    defer redactor.deinit(testing.allocator);

    var spill: Spill = .{
        .io = io,
        .dir = dir,
        .redactor = &redactor,
    };

    // Build an oversized payload (> STREAM_CHUNK_BYTES) with secrets across chunk edges.
    var payload: std.ArrayList(u8) = .empty;
    const pad_len = vault_redact.STREAM_CHUNK_BYTES - 5;
    try payload.appendNTimes(arena, 'A', pad_len);
    try payload.appendSlice(arena, secret); // straddles STREAM_CHUNK_BYTES
    try payload.appendSlice(arena, "\nurl_u=");
    try payload.appendSlice(arena, url_upper);
    try payload.appendSlice(arena, "\nurl_l=");
    try payload.appendSlice(arena, url_lower);
    try payload.appendSlice(arena, "\njson=");
    try payload.appendSlice(arena, json_esc);
    try payload.appendSlice(arena, "\nb64_0=");
    try payload.appendSlice(arena, b64_p0);
    try payload.appendSlice(arena, "\nb64_1=");
    try payload.appendSlice(arena, b64_p1);
    try payload.appendSlice(arena, "\nb64_2=");
    try payload.appendSlice(arena, b64_p2);
    try payload.appendSlice(arena, "\nb64_u=");
    try payload.appendSlice(arena, b64_url_p1);
    try payload.appendSlice(arena, "\ntail-ok\n");

    // Path 1: one-shot Spill.write on oversized payload (streams across STREAM_CHUNK_BYTES).
    const one_shot_path = (try spill.write(arena, "v3b_oneshot", payload.items)).?;
    const one_shot_disk = try Io.Dir.cwd().readFileAlloc(
        io,
        one_shot_path,
        arena,
        .limited(vault_redact.STREAM_CHUNK_BYTES * 4),
    );

    // Path 2: explicit open_stream fed in 7-byte chunks so every encoding splits across writes.
    const stream_path = (try spill.path(arena, "v3b_stream")).?;
    var sw = (try spill.open_stream(testing.allocator, stream_path)).?;
    defer sw.deinit(testing.allocator);
    var pos: usize = 0;
    while (pos < payload.items.len) {
        const end = @min(pos + 7, payload.items.len);
        try testing.expect(try sw.write(testing.allocator, payload.items[pos..end]));
        pos = end;
    }
    try testing.expect(try sw.finish(testing.allocator));
    const stream_disk = try Io.Dir.cwd().readFileAlloc(
        io,
        stream_path,
        arena,
        .limited(vault_redact.STREAM_CHUNK_BYTES * 4),
    );

    for ([_][]const u8{ one_shot_disk, stream_disk }) |disk| {
        try testing.expect(std.mem.find(u8, disk, secret) == null);
        try testing.expect(std.mem.find(u8, disk, url_upper) == null);
        try testing.expect(std.mem.find(u8, disk, url_lower) == null);
        try testing.expect(std.mem.find(u8, disk, json_esc) == null);
        try testing.expect(std.mem.find(u8, disk, b64_p0) == null);
        try testing.expect(std.mem.find(u8, disk, b64_p1[4 .. b64_p1.len - 4]) == null);
        try testing.expect(std.mem.find(u8, disk, b64_p2[4 .. b64_p2.len - 4]) == null);
        try testing.expect(std.mem.find(u8, disk, b64_url_p1[4 .. b64_url_p1.len - 4]) == null);
        try testing.expect(std.mem.count(u8, disk, vault_redact.REDACTED_MARKER) >= 8);
        try testing.expect(std.mem.endsWith(u8, disk, "\ntail-ok\n"));
    }

    // Unfinished StreamWriter removes its partial file on deinit.
    const aborted_path = (try spill.path(arena, "v3b_abort")).?;
    {
        var aborted = (try spill.open_stream(testing.allocator, aborted_path)).?;
        defer aborted.deinit(testing.allocator);
        try testing.expect(try aborted.write(testing.allocator, "partial"));
    }
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().access(io, aborted_path, .{}));
}

test "V3B spill weak vs strong secret: guard preserves paths, strong redacts all" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", arena);

    const strong = "V3B_strong_secret_24byte";
    const inputs = [_]vault_redact.SecretInput{
        .{ .bytes = "dev", .strength = .weak },
        try vault_redact.secret_input(strong),
    };
    var redactor = try vault_redact.Redactor.init(testing.allocator, &inputs);
    defer redactor.deinit(testing.allocator);

    var spill: Spill = .{
        .io = io,
        .dir = dir,
        .redactor = &redactor,
    };

    const sample =
        "token=dev msg=\"dev\" path=/dev/null role=developer glue=pre" ++ strong ++ "post";
    const path = (try spill.write(arena, "v3b_weak_strong", sample)).?;
    const disk = try Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1024));

    try testing.expectEqualStrings(
        "token=[REDACTED] msg=\"[REDACTED]\" path=/dev/null role=developer glue=pre[REDACTED]post",
        disk,
    );
    try testing.expect(std.mem.find(u8, disk, strong) == null);
}

test "V3B spill composition: secret_mask and vault Layer 2 compose cleanly" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", arena);

    var known: secret_mask.Known = .{};
    defer known.deinit(testing.allocator);
    try known.add(testing.allocator, "hunter2" ++ "xyz", "my_key");
    known.sort();

    const vault_secret = "V3B_vault_secret_compose_01";
    const inputs = [_]vault_redact.SecretInput{
        try vault_redact.secret_input(vault_secret),
    };
    var redactor = try vault_redact.Redactor.init(testing.allocator, &inputs);
    defer redactor.deinit(testing.allocator);

    var both_spill: Spill = .{
        .io = io,
        .dir = dir,
        .secrets = &known,
        .redactor = &redactor,
    };
    const combined =
        "a " ++ vault_secret ++ " b hunter2" ++ "xyz c ghp" ++ "_ab12ab12ab12ab12ab12 d";
    const both_path = (try both_spill.write(arena, "v3b_compose", combined)).?;
    const both_disk = try Io.Dir.cwd().readFileAlloc(io, both_path, arena, .limited(1024));
    try testing.expectEqualStrings(
        "a [REDACTED] b [secret: my_key] c [secret: github_token] d",
        both_disk,
    );

    // Empty vault redactor leaves normal text byte-for-byte unchanged.
    var empty_redactor = try vault_redact.Redactor.init(testing.allocator, &.{});
    defer empty_redactor.deinit(testing.allocator);
    var empty_spill: Spill = .{
        .io = io,
        .dir = dir,
        .redactor = &empty_redactor,
    };
    const plain = "plain output /dev/null developer 12345";
    const plain_path = (try empty_spill.write(arena, "v3b_empty", plain)).?;
    const plain_disk = try Io.Dir.cwd().readFileAlloc(io, plain_path, arena, .limited(1024));
    try testing.expectEqualStrings(plain, plain_disk);
}
