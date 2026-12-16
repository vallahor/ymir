//! One installed package: its manifest, its entry read safely, and the loaded plugin. Every
//! path of the manifest stays inside the package and no part of it is a symbolic link (on
//! Windows: a junction or another reparse point), so a package cannot make the server read or
//! load a file outside it. A file opens one part at a time, each part relative to the handle
//! of the folder before it, and the open handle must be the object that was checked. The
//! library of a native package loads only after the manifest and the paths pass: loading can
//! run its constructors.

const Package = @This();

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const manifest_module = @import("manifest.zig");
const descriptor_module = @import("descriptor.zig");
const Plugin = @import("invoke.zig");
const LuaPlugin = @import("lua_plugin.zig");
const NativePlugin = @import("native_plugin.zig");
const consent = @import("consent.zig");
const store = @import("../store/store.zig");

/// Owns the manifest's strings.
arena: std.heap.ArenaAllocator,
manifest: manifest_module.Manifest,
runtime: Runtime,
/// Set when `load` verified and loaded a native plugin from the content-addressed cache.
cache: ?OwnedCache = null,

pub const MANIFEST_NAME = "plugin.json";
/// The most bytes of one file of a package (a native library is the largest).
pub const FILE_BYTES_MAX: u32 = 256 << 20;
/// A fingerprint: the SHA-256 of the package content, in lower-case hex.
pub const Fingerprint = [64]u8;
/// Content-addressed native library cache root inside the state folder:
/// `<state>/plugin-cache/<sha256>/<basename>`.
pub const CACHE_FOLDER = "plugin-cache";
/// Legacy per-load snapshot folder prefix; still swept on startup to clean older installs.
pub const SNAPSHOT_PREFIX = "plugin-load-";
const STAGE_PREFIX = ".stage-";
const STAGE_TAG_BYTES = 16;
const SNAPSHOT_PID_FILE = ".owner.pid";
const STALE_SNAPSHOT_GRACE_NS: i96 = 60 * std.time.ns_per_s;
/// SHA-256 lower-case hex key of the verified native entry bytes.
pub const CacheKey = [64]u8;
/// Outcome of checking an existing cached native library against the verified entry bytes.
pub const CacheVerify = enum {
    verified,
    missing,
    tampered,
    invalid_kind,
};
/// How `ensure_native_cache` produced the stable cached library path.
pub const CacheStatus = enum {
    reused,
    created,
    repaired,
};
pub const CacheEntry = struct {
    key: CacheKey,
    status: CacheStatus,
};
pub const OwnedCache = struct {
    dir: []const u8,
    key: CacheKey,
    status: CacheStatus,
};

/// Why a private native library snapshot cannot be written.
pub const SnapshotError = error{
    NativeSnapshotCreate,
    NativeSnapshotMode,
    NativeSnapshotWrite,
};

/// The content the user trusted: a trusted load reads only this id, runtime and these bytes.
pub const Trust = struct {
    id: []const u8,
    runtime: manifest_module.Runtime,
    fingerprint: Fingerprint,
};

/// The consent store and working-tree root checked before any plugin code runs.
pub const TrustContext = struct {
    /// Path to `<state>/plugins.db` (NUL-terminated). Empty fails closed.
    store_path: [:0]const u8,
    /// Canonical working-tree root for per-project consent lookup.
    root: []const u8,
};

/// What `admit` enforces before a package's files are copied or run.
pub const AdmissionMode = union(enum) {
    /// Manifest, id rules and path confinement only (install copies files and runs no code).
    install,
    /// Every install check plus content-fingerprint trust in the user's consent store.
    execute: TrustContext,
};

/// An admitted package: its manifest text, parsed manifest, and (for `.execute`) verified trust.
pub const Admitted = struct {
    text: []const u8,
    manifest: manifest_module.Manifest,
    trust: ?Trust = null,
};

/// The outcome of `admit`: an admitted package, or the refusal text in `scratch`.
pub const Admission = union(enum) {
    admitted: Admitted,
    refused: []const u8,
};
/// The most bytes of a Lua entry or module.
pub const SOURCE_BYTES_MAX: u32 = 1 << 20;
/// The parts of one manifest path.
const PATH_PARTS_MAX: u32 = 32;

pub const Runtime = union(manifest_module.Runtime) {
    lua: LuaPlugin,
    native: NativePlugin,
};

/// Reads and loads the package in `dir`; `root` is its path for diagnostics. For a native
/// package, the entry is read once through `dir`, verified against `trust.fingerprint`, written
/// to a private 0700 snapshot inside `snapshot_dir`, and loaded from that snapshot so only the
/// verified bytes run. On a refusal nothing stays open, and `diagnostics` gets the detail.
pub fn load(
    package: *Package,
    gpa: Allocator,
    scratch: Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    root: []const u8,
    config: []const u8,
    harness: ?LuaPlugin.Harness,
    trust: Trust,
    snapshot_dir: []const u8,
    diagnostics: ?*Diagnostics,
) (LoadError || Allocator.Error)!void {
    assert(trust.id.len > 0);
    package.arena = .init(gpa);
    errdefer package.arena.deinit();
    package.cache = null;
    const read = switch (try admit(package.arena.allocator(), scratch, io, dir, root, .install)) {
        .admitted => |admitted| admitted,
        .refused => |why| return refuse(diagnostics, .{ .manifest = why }, error.ManifestRefused),
    };
    const manifest = read.manifest;
    // A trusted load follows only the id and runtime of the trust check: a manifest that turned
    // native or changed id after the check would load code that no check admitted.
    if (!std.mem.eql(u8, manifest.id, trust.id) or manifest.runtime != trust.runtime) {
        return error.ContentChanged;
    }
    package.manifest = manifest;
    // The manifest's strings go with the arena on a refusal; the detail keeps a copy.
    const entry = try scratch.dupe(u8, manifest.entry);
    switch (manifest.runtime) {
        .lua => {
            const source = try read_file(
                scratch,
                io,
                dir,
                entry,
                SOURCE_BYTES_MAX,
                NAME_RULES,
            ) orelse
                return refuse(diagnostics, .{
                    .root = root,
                    .entry = entry,
                }, error.EntryUnreadable);
            // The bytes that load are the bytes the trust check hashed.
            const fingerprint = content_fingerprint(io, dir, read.text, manifest, source) orelse
                return error.ContentChanged;
            if (!std.mem.eql(u8, &fingerprint, &trust.fingerprint)) {
                return error.ContentChanged;
            }
            package.runtime = .{ .lua = undefined };
            var refused: LuaPlugin.Diagnostics = .{};
            package.runtime.lua.load(
                gpa,
                scratch,
                entry,
                source,
                config,
                harness,
                &refused,
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => |refusal| return refuse(diagnostics, .{ .lua = refused }, refusal),
            };
        },
        .native => {
            const entry_bytes = try read_entry(scratch, io, dir, entry) orelse
                return error.ContentChanged;
            // The bytes that load are the exact bytes the trust check hashed.
            const fingerprint = content_fingerprint(
                io,
                dir,
                read.text,
                manifest,
                entry_bytes,
            ) orelse return error.ContentChanged;
            if (!std.mem.eql(u8, &fingerprint, &trust.fingerprint)) {
                return error.ContentChanged;
            }
            const owned_snapshot_dir = try package.arena.allocator().dupe(u8, snapshot_dir);
            var cache_entry: ?CacheEntry = null;
            package.runtime = .{ .native = undefined };
            var refused: NativePlugin.Diagnostics = .{};
            load_native_snapshot(
                &package.runtime.native,
                gpa,
                scratch,
                io,
                snapshot_dir,
                root,
                entry,
                entry_bytes,
                config,
                &cache_entry,
                &refused,
            ) catch |err| {
                return switch (err) {
                    error.OutOfMemory => error.OutOfMemory,
                    else => |refusal| refuse(diagnostics, .{ .native = refused }, refusal),
                };
            };
            const loaded = cache_entry.?;
            package.cache = .{
                .dir = owned_snapshot_dir,
                .key = loaded.key,
                .status = loaded.status,
            };
        },
    }
    assert((package.runtime == .lua) == (manifest.runtime == .lua));
}

pub fn deinit(package: *Package, io: std.Io) void {
    _ = io;
    switch (package.runtime) {
        .lua => |*lua| lua.deinit(),
        .native => |*native| native.deinit(),
    }
    package.arena.deinit();
    package.* = undefined;
}

pub fn as_plugin(package: *Package) Plugin {
    return switch (package.runtime) {
        .lua => |*lua| lua.as_plugin(),
        .native => |*native| native.as_plugin(),
    };
}

/// Why a package does not load.
pub const LoadError = error{ ManifestRefused, EntryUnreadable, ContentChanged } ||
    SnapshotError || LuaPlugin.LoadError || NativePlugin.LoadError;

/// The detail of a refused package.
pub const Diagnostics = struct {
    root: []const u8 = "",
    entry: []const u8 = "",
    /// The refusal line of the manifest.
    manifest: []const u8 = "",
    lua: LuaPlugin.Diagnostics = .{},
    native: NativePlugin.Diagnostics = .{},
};

/// The refusal line of `err`, in `arena`.
pub fn describe(
    arena: Allocator,
    err: LoadError,
    diagnostics: Diagnostics,
) Allocator.Error![]const u8 {
    const d = diagnostics;
    return switch (err) {
        error.ManifestRefused => d.manifest,
        error.EntryUnreadable => arena.print(
            "{s}: entry {s} is not readable or over 1 MiB",
            .{ d.root, d.entry },
        ),
        error.ContentChanged => "the package content changed after its trust check",
        error.NativeSnapshotCreate => "cannot create private native snapshot",
        error.NativeSnapshotMode => "cannot restrict native snapshot permissions",
        error.NativeSnapshotWrite => "cannot write native snapshot",
        error.EntryTooLarge,
        error.EntryParse,
        error.RemovedGlobal,
        error.NodesMax,
        error.InstsMax,
        => |lua_error| LuaPlugin.describe(
            arena,
            lua_error,
            d.lua,
        ),
        else => |native_error| NativePlugin.describe(arena, native_error, d.native),
    };
}

fn refuse(diagnostics: ?*Diagnostics, detail: Diagnostics, err: LoadError) LoadError {
    if (diagnostics) |out| out.* = detail;
    return err;
}

/// The bytes of the file `path` of the package in `dir`, or null when it does not read.
pub fn read_entry(
    scratch: Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    path: []const u8,
) Allocator.Error!?[]const u8 {
    const file = open_file(io, dir, path) catch return null;
    defer file.close(io);
    var reader = file.reader(io, &.{});
    return reader.interface.allocRemaining(scratch, .limited(FILE_BYTES_MAX)) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ReadFailed, error.StreamTooLong => return null,
        };
}

/// Ensures `bytes` is stored as a verified read-only file at
/// `<state_path>/plugin-cache/<sha256>/<name>` and returns its content key and status.
/// Reusing a stable content-addressed path avoids random drop-and-delete binary churn that
/// triggers macOS AMFI/XProtect, Windows Defender/locked-DLL leaks, and Linux fapolicyd/EDR
/// alerts while still verifying the exact trusted bytes before every load.
pub fn ensure_native_cache(
    io: std.Io,
    scratch: Allocator,
    state_path: []const u8,
    name: []const u8,
    bytes: []const u8,
) (SnapshotError || Allocator.Error)!CacheEntry {
    if (state_path.len == 0 or name.len == 0) return error.NativeSnapshotCreate;
    if (std.mem.findAny(u8, name, "/\\") != null or std.mem.eql(u8, name, ".") or
        std.mem.eql(u8, name, ".."))
    {
        return error.NativeSnapshotCreate;
    }
    const key = sha256_hex(bytes);
    const windows = builtin.os.tag == .windows;
    const folder_mode: std.Io.File.Permissions = if (windows) .default_dir else .fromMode(0o700);

    var state = std.Io.Dir.cwd().openDir(io, state_path, .{}) catch
        return error.NativeSnapshotCreate;
    defer state.close(io);

    var cache_root = open_or_create_private_dir(io, state, CACHE_FOLDER, folder_mode, windows) catch
        return error.NativeSnapshotCreate;
    defer cache_root.close(io);

    var entry_dir = open_or_create_private_dir(io, cache_root, &key, folder_mode, windows) catch
        return error.NativeSnapshotCreate;
    defer entry_dir.close(io);

    const prior = try verify_cached_file(io, scratch, entry_dir, name, bytes, windows);
    if (prior == .verified) {
        return .{ .key = key, .status = .reused };
    }
    const status = try stage_cached_file(io, scratch, entry_dir, name, bytes, prior, windows);
    return .{ .key = key, .status = status };
}

fn sha256_hex(bytes: []const u8) CacheKey {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

fn open_or_create_private_dir(
    io: std.Io,
    parent: std.Io.Dir,
    name: []const u8,
    folder_mode: std.Io.File.Permissions,
    windows: bool,
) SnapshotError!std.Io.Dir {
    parent.createDir(io, name, folder_mode) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return error.NativeSnapshotCreate,
    };
    var folder = open_folder(io, parent, name, .{}) catch return error.NativeSnapshotCreate;
    errdefer folder.close(io);
    if (!windows) {
        const st = folder.stat(io) catch return error.NativeSnapshotMode;
        if ((st.permissions.toMode() & 0o777) != 0o700) {
            folder.setPermissions(io, .fromMode(0o700)) catch return error.NativeSnapshotMode;
        }
    }
    return folder;
}

fn verify_cached_file(
    io: std.Io,
    scratch: Allocator,
    entry_dir: std.Io.Dir,
    name: []const u8,
    bytes: []const u8,
    windows: bool,
) Allocator.Error!CacheVerify {
    const st = entry_dir.statFile(io, name, .{ .follow_symlinks = false }) catch |err| {
        return switch (err) {
            error.FileNotFound => .missing,
            else => .invalid_kind,
        };
    };
    if (st.kind != .file) return .invalid_kind;
    if (st.size != bytes.len) return .tampered;
    const file = open_file(io, entry_dir, name) catch return .invalid_kind;
    defer file.close(io);
    var reader = file.reader(io, &.{});
    const existing = reader.interface.allocRemaining(scratch, .limited(bytes.len + 1)) catch |err| {
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.ReadFailed, error.StreamTooLong => .tampered,
        };
    };
    if (!std.mem.eql(u8, existing, bytes)) return .tampered;
    if (!windows and (st.permissions.toMode() & 0o777) != 0o500) {
        file.setPermissions(io, .fromMode(0o500)) catch |err| std.log.debug(
            "plugins: cached library chmod skipped: {t}",
            .{err},
        );
    }
    return .verified;
}

fn stage_cached_file(
    io: std.Io,
    scratch: Allocator,
    entry_dir: std.Io.Dir,
    name: []const u8,
    bytes: []const u8,
    prior: CacheVerify,
    windows: bool,
) (SnapshotError || Allocator.Error)!CacheStatus {
    var stage: [STAGE_PREFIX.len + STAGE_TAG_BYTES]u8 = undefined;
    @memcpy(stage[0..STAGE_PREFIX.len], STAGE_PREFIX);
    const tag = stage[STAGE_PREFIX.len..];
    io.random(tag);
    for (tag) |*c| c.* = 'a' + c.* % 26;

    const write_mode: std.Io.File.Permissions = if (windows) .default_file else .fromMode(0o700);
    entry_dir.writeFile(io, .{
        .sub_path = &stage,
        .data = bytes,
        .flags = .{ .exclusive = true, .permissions = write_mode },
    }) catch return error.NativeSnapshotWrite;
    errdefer entry_dir.deleteFile(io, &stage) catch |err| std.log.debug(
        "plugins: staged file cleanup skipped: {t}",
        .{err},
    );

    if (!windows) {
        const staged = open_file(io, entry_dir, &stage) catch return error.NativeSnapshotMode;
        defer staged.close(io);
        staged.setPermissions(io, .fromMode(0o500)) catch return error.NativeSnapshotMode;
    }

    if (prior == .invalid_kind) {
        entry_dir.deleteFile(io, name) catch |del_err| switch (del_err) {
            error.FileNotFound => {},
            error.IsDir => entry_dir.deleteTree(io, name) catch return error.NativeSnapshotWrite,
            else => return error.NativeSnapshotWrite,
        };
    } else if (prior == .tampered and windows) {
        entry_dir.deleteFile(io, name) catch |del_err| switch (del_err) {
            error.FileNotFound => {},
            else => std.log.debug("plugins: tampered file delete skipped: {t}", .{del_err}),
        };
    }

    entry_dir.rename(&stage, entry_dir, name, io) catch {
        // Another concurrent process may have placed the identical verified file (notably on
        // Windows where a mapped DLL cannot be replaced in-place). Verify and reuse if exact.
        entry_dir.deleteFile(io, &stage) catch |err| std.log.debug(
            "plugins: race stage cleanup skipped: {t}",
            .{err},
        );
        const raced = try verify_cached_file(io, scratch, entry_dir, name, bytes, windows);
        if (raced == .verified) return .reused;
        return error.NativeSnapshotWrite;
    };
    return if (prior == .missing) .created else .repaired;
}

fn is_pid_alive(pid: i32) bool {
    if (pid <= 0) return false;
    if (builtin.os.tag == .windows) return false;
    const rc = std.c.kill(@intCast(pid), @fromBackingInt(@intCast(0)));
    if (rc == 0) return true;
    return std.posix.errno(rc) != .SRCH;
}

/// Sweeps legacy `plugin-load-*` orphan snapshot folders and stale `.stage-*` temporary files
/// left inside `plugin-cache/*/` after crashed processes.
pub fn sweep_stale_snapshots(io: std.Io, state_path: []const u8) void {
    if (state_path.len == 0) return;
    var state = std.Io.Dir.cwd().openDir(io, state_path, .{ .iterate = true }) catch return;
    defer state.close(io);
    const now_ns = std.Io.Timestamp.now(io, .real).nanoseconds;
    var iter = state.iterate();
    while (iter.next(io) catch null) |entry| {
        if (entry.kind != .directory) continue;
        if (!std.mem.startsWith(u8, entry.name, SNAPSHOT_PREFIX)) continue;
        const stale = blk: {
            var folder = state.openDir(io, entry.name, .{}) catch break :blk false;
            defer folder.close(io);
            var pid_buf: [32]u8 = undefined;
            if (folder.readFile(io, SNAPSHOT_PID_FILE, &pid_buf)) |raw| {
                const trimmed = std.mem.trim(u8, raw, " \t\r\n");
                if (std.fmt.parseInt(i32, trimmed, 10)) |pid| {
                    break :blk !is_pid_alive(pid);
                } else |_| {}
            } else |_| {}
            const st = folder.stat(io) catch break :blk false;
            break :blk (now_ns - st.mtime.nanoseconds) >= STALE_SNAPSHOT_GRACE_NS;
        };
        if (stale) state.deleteTree(io, entry.name) catch |err| std.log.debug(
            "plugins: stale snapshot {s} stays: {t}",
            .{ entry.name, err },
        );
    }
    sweep_stale_cache_stages(io, state, now_ns);
}

fn sweep_stale_cache_stages(io: std.Io, state: std.Io.Dir, now_ns: i96) void {
    var cache_root = open_folder(io, state, CACHE_FOLDER, .{ .iterate = true }) catch return;
    defer cache_root.close(io);
    var hash_iter = cache_root.iterate();
    while (hash_iter.next(io) catch null) |hash_entry| {
        if (hash_entry.kind != .directory) continue;
        var entry_dir = open_folder(io, cache_root, hash_entry.name, .{ .iterate = true }) catch
            continue;
        defer entry_dir.close(io);
        var file_iter = entry_dir.iterate();
        while (file_iter.next(io) catch null) |file_entry| {
            if (file_entry.kind != .file) continue;
            if (!std.mem.startsWith(u8, file_entry.name, STAGE_PREFIX)) continue;
            const st = entry_dir.statFile(
                io,
                file_entry.name,
                .{ .follow_symlinks = false },
            ) catch continue;
            if ((now_ns - st.mtime.nanoseconds) >= STALE_SNAPSHOT_GRACE_NS) {
                entry_dir.deleteFile(io, file_entry.name) catch |err| std.log.debug(
                    "plugins: stale stage {s} stays: {t}",
                    .{ file_entry.name, err },
                );
            }
        }
    }
}

/// Ensures `bytes` is cached and verified under `<state_path>/plugin-cache/<sha256>/<basename>`
/// and loads the native plugin from that stable path so only the verified bytes run. Refusal
/// diagnostics name `root/entry`, not the cache path.
pub fn load_native_snapshot(
    native: *NativePlugin,
    gpa: Allocator,
    scratch: Allocator,
    io: std.Io,
    state_path: []const u8,
    root: []const u8,
    entry: []const u8,
    bytes: []const u8,
    config: []const u8,
    cache_out: *?CacheEntry,
    diagnostics: ?*NativePlugin.Diagnostics,
) (SnapshotError || NativePlugin.LoadError || Allocator.Error)!void {
    cache_out.* = null;
    if (state_path.len == 0) return error.NativeSnapshotCreate;
    const base = std.fs.path.basename(entry);
    const installed = try std.fs.path.join(scratch, &.{ root, entry });
    const cached = try ensure_native_cache(io, scratch, state_path, base, bytes);
    const path = try std.fs.path.join(scratch, &.{ state_path, CACHE_FOLDER, &cached.key, base });
    var refused: NativePlugin.Diagnostics = .{};
    native.load(gpa, scratch, path, config, &refused) catch |err| {
        // A refusal names the package file, not its cache copy.
        if (refused.path.len > 0) refused.path = installed;
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.LibraryOpen => {
                if (diagnostics) |out| out.* = refused;
                return error.LibraryOpen;
            },
            else => |failure| {
                cache_out.* = cached;
                if (diagnostics) |out| out.* = refused;
                return failure;
            },
        }
    };
    cache_out.* = cached;
}

/// A part's name and length go before its bytes, so two packages hash the same only when
/// every part is the same.
fn feed_part(hash: *std.crypto.hash.sha2.Sha256, name: []const u8, length: u64) void {
    var header: [8]u8 = undefined;
    std.mem.writeInt(u64, &header, name.len, .little);
    hash.update(&header);
    hash.update(name);
    std.mem.writeInt(u64, &header, length, .little);
    hash.update(&header);
}

fn hash_file(
    hash: *std.crypto.hash.sha2.Sha256,
    io: std.Io,
    dir: std.Io.Dir,
    path: []const u8,
) bool {
    const file = open_file(io, dir, path) catch return false;
    defer file.close(io);
    const stat = file.stat(io) catch return false;
    if (stat.size > FILE_BYTES_MAX) return false;
    feed_part(hash, path, stat.size);
    var buffer: [16 * 1024]u8 = undefined;
    var reader = file.readerStreaming(io, &.{});
    var total: u64 = 0;
    while (total <= FILE_BYTES_MAX) {
        const count = reader.interface.readSliceShort(&buffer) catch return false;
        if (count == 0) break;
        hash.update(buffer[0..count]);
        total += count;
    }
    return total == stat.size;
}

/// The fingerprint of the manifest `text`, the entry and the modules of `manifest` in `dir`;
/// null when a file does not read. `entry_bytes`, when given, are the entry's bytes.
pub fn content_fingerprint(
    io: std.Io,
    dir: std.Io.Dir,
    text: []const u8,
    manifest: manifest_module.Manifest,
    entry_bytes: ?[]const u8,
) ?Fingerprint {
    var hash: std.crypto.hash.sha2.Sha256 = .init(.{});
    feed_part(&hash, MANIFEST_NAME, text.len);
    hash.update(text);
    if (entry_bytes) |bytes| {
        feed_part(&hash, manifest.entry, bytes.len);
        hash.update(bytes);
    } else if (!hash_file(&hash, io, dir, manifest.entry)) return null;
    for (manifest.modules) |module| {
        if (!hash_file(&hash, io, dir, module)) return null;
    }
    return std.fmt.bytesToHex(hash.finalResult(), .lower);
}

/// A manifest whose paths passed, with its text; or why the package is refused.
pub const Read = union(enum) {
    manifest: struct { text: []const u8, manifest: manifest_module.Manifest },
    refused: []const u8,
};

/// The file name rules a package path follows. Windows adds its own (`windows_name_valid`),
/// and two paths of one package may not differ only in letter case there: they name one file.
pub const NameRules = enum { posix, windows };
pub const NAME_RULES: NameRules = if (builtin.os.tag == .windows) .windows else .posix;

/// The one admission gate before any plugin files are copied, loaded or evaluated.
/// Checks the manifest, the shared id validator, path confinement (no escaping paths or links),
/// and — for `.execute` — content trust in the user's consent store without creating or writing
/// the store. Manifest strings live in `arena`; refusal text lives in `scratch`.
pub fn admit(
    arena: Allocator,
    scratch: Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    root: []const u8,
    mode: AdmissionMode,
) Allocator.Error!Admission {
    const read = switch (try read_manifest_with(arena, scratch, io, dir, root, NAME_RULES)) {
        .manifest => |read| read,
        .refused => |why| return .{ .refused = why },
    };
    switch (mode) {
        .install => return .{ .admitted = .{
            .text = read.text,
            .manifest = read.manifest,
        } },
        .execute => |ctx| {
            const fingerprint = content_fingerprint(
                io,
                dir,
                read.text,
                read.manifest,
                null,
            ) orelse return .{ .refused = "the package content cannot be read" };
            if (try check_trust(scratch, ctx, read.manifest.id, &fingerprint)) |why| {
                return .{ .refused = why };
            }
            return .{ .admitted = .{
                .text = read.text,
                .manifest = read.manifest,
                .trust = .{
                    .id = read.manifest.id,
                    .runtime = read.manifest.runtime,
                    .fingerprint = fingerprint,
                },
            } };
        },
    }
}

fn check_trust(
    scratch: Allocator,
    ctx: TrustContext,
    id: []const u8,
    fingerprint: *const Fingerprint,
) Allocator.Error!?[]const u8 {
    assert(id.len > 0);
    if (ctx.store_path.len == 0) return try not_trusted(scratch, id);
    var refusal: store.Refusal = .{};
    var db = consent.open_read_only(ctx.store_path, &refusal) catch |err| switch (err) {
        error.FileNotFound => return try not_trusted(scratch, id),
        else => return try scratch.print(
            "the plugin consent store does not open: {s}",
            .{@errorName(err)},
        ),
    };
    defer db.close();
    const effective = consent.effective(scratch, db, ctx.root, id) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return "the plugin consent store cannot be read",
    };
    if (!std.mem.eql(u8, effective.policy.trusted, fingerprint)) {
        return try not_trusted(scratch, id);
    }
    return null;
}

fn not_trusted(scratch: Allocator, id: []const u8) Allocator.Error![]const u8 {
    return scratch.print("plugin {s} is not trusted for the current package content", .{id});
}

/// `read_manifest` with the name rules of `rules`.
fn read_manifest_with(
    arena: Allocator,
    scratch: Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    root: []const u8,
    rules: NameRules,
) Allocator.Error!Read {
    const text = try read_file(
        scratch,
        io,
        dir,
        MANIFEST_NAME,
        manifest_module.MANIFEST_BYTES_MAX,
        rules,
    ) orelse
        return .{ .refused = try scratch.print("{s}: no readable " ++ MANIFEST_NAME ++
            " of at most 64 KiB", .{root}) };
    const manifest = switch (try manifest_module.parse(arena, text)) {
        .manifest => |manifest| manifest,
        .refused => |why| return .{ .refused = try scratch.print("{s}: {s}", .{ root, why }) },
    };
    assert(text.len <= manifest_module.MANIFEST_BYTES_MAX + 1);
    var part: []const u8 = "";
    check_path(io, dir, manifest.entry, rules, &part) catch |err| {
        return .{ .refused = try scratch.print(
            "{s}: entry {s}: {s}",
            .{ root, manifest.entry, try describe_path(scratch, err, part) },
        ) };
    };
    for (manifest.modules, 0..) |module, index| {
        check_path(io, dir, module, rules, &part) catch |err| {
            return .{ .refused = try scratch.print(
                "{s}: module {s}: {s}",
                .{ root, module, try describe_path(scratch, err, part) },
            ) };
        };
        const earlier = manifest.modules[0..index];
        switch (rules) {
            .posix => {},
            .windows => if (same_file_windows(manifest.entry, earlier, module)) |other|
                return .{ .refused = try scratch.print(
                    "{s}: module {s}: {s} names the same file on Windows",
                    .{ root, module, other },
                ) },
        }
    }
    return .{ .manifest = .{ .text = text, .manifest = manifest } };
}

/// The registration: `register` with the input {}, then the descriptors. A failed call or a
/// bad descriptor refuses the whole package.
pub fn register(arena: Allocator, plugin: Plugin) Allocator.Error!descriptor_module.Parsed {
    const outcome = try plugin.invoke(arena, "register", "{}");
    if (outcome.is_error)
        return .{ .refused = try arena.print("register failed: {s}", .{outcome.text}) };
    return descriptor_module.parse_batch(arena, outcome.text);
}

/// The earlier path of the package (`entry` or one of `earlier`) that differs from `path`
/// only in ASCII letter case, or null. Windows file names ignore that case, so both name one
/// file there.
fn same_file_windows(
    entry: []const u8,
    earlier: []const []const u8,
    path: []const u8,
) ?[]const u8 {
    assert(earlier.len < manifest_module.MODULES_MAX);
    if (std.ascii.eqlIgnoreCase(entry, path)) return entry;
    for (earlier) |other| {
        if (std.ascii.eqlIgnoreCase(other, path)) return other;
    }
    return null;
}

/// The file at `path` in `dir`, or null when it does not open safely or is over `bytes_max`.
fn read_file(
    scratch: Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    path: []const u8,
    bytes_max: u32,
    rules: NameRules,
) Allocator.Error!?[]const u8 {
    var part: []const u8 = "";
    const file = open_inside(io, dir, path, rules, &part) catch return null;
    defer file.close(io);
    var reader = file.reader(io, &.{});
    return reader.interface.allocRemaining(scratch, .limited(bytes_max + 1)) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ReadFailed, error.StreamTooLong => return null,
        };
}

/// Opens the regular file `path` of the package in `dir` with the rules of this system: no
/// part leaves the package or is a link. The caller closes the file.
pub fn open_file(io: std.Io, dir: std.Io.Dir, path: []const u8) PathError!std.Io.File {
    var part: []const u8 = "";
    return open_inside(io, dir, path, NAME_RULES, &part);
}

/// Opens the folder `name` in `parent` and refuses a link at its end. On Windows an open with
/// no follow does not fail for a junction or a symbolic link: it opens the reparse point
/// itself. So the kind of the open handle decides, on every system.
pub fn open_folder(
    io: std.Io,
    parent: std.Io.Dir,
    name: []const u8,
    options: std.Io.Dir.OpenOptions,
) std.Io.Dir.OpenError!std.Io.Dir {
    var no_follow = options;
    no_follow.follow_symlinks = false;
    const folder = try parent.openDir(io, name, no_follow);
    const stat = folder.stat(io) catch {
        folder.close(io);
        return error.NotDir;
    };
    if (stat.kind != .directory) {
        folder.close(io);
        return error.NotDir;
    }
    return folder;
}

/// Why a path of the package may not be read.
pub const PathError = error{
    PathLeaves,
    PathPartsMax,
    PartMissing,
    PartLink,
    PathFolder,
    PartNotFolder,
    PartNotFile,
    PartName,
    PartChanged,
};

/// The refusal line of `err`; `part` is the part of the path it names.
fn describe_path(arena: Allocator, err: PathError, part: []const u8) Allocator.Error![]const u8 {
    return switch (err) {
        error.PathLeaves => "the path leaves the package",
        error.PathPartsMax => "the path has too many parts",
        error.PartMissing => arena.print("{s} does not exist", .{part}),
        error.PartLink => arena.print("{s} is a symbolic link", .{part}),
        error.PathFolder => "the path is a folder",
        error.PartNotFolder => arena.print("{s} is not a folder", .{part}),
        error.PartNotFile => arena.print("{s} is not a regular file", .{part}),
        error.PartName => arena.print("{s} is not a valid Windows file name", .{part}),
        error.PartChanged => arena.print("{s} changed while it was read", .{part}),
    };
}

/// Refuses a `path` that may not be read in the package: a part that escapes, a link, a
/// name the rules refuse, or no regular file at the end. `part` gets the part a refusal names.
fn check_path(
    io: std.Io,
    dir: std.Io.Dir,
    path: []const u8,
    rules: NameRules,
    part: *[]const u8,
) PathError!void {
    const file = try open_inside(io, dir, path, rules, part);
    file.close(io);
}

/// Opens the regular file `path` in `dir`, one part at a time: each part is checked (not a
/// link or a reparse point, an allowed name) relative to the folder handle before it, then
/// opened with no follow, and the open handle must be the object that was checked. So a part
/// that changes into a link between the check and the open is refused too.
fn open_inside(
    io: std.Io,
    dir: std.Io.Dir,
    path: []const u8,
    rules: NameRules,
    part: *[]const u8,
) PathError!std.Io.File {
    if (!manifest_module.inside_package(path)) return error.PathLeaves;
    var folder = dir;
    var owned = false;
    defer if (owned) folder.close(io);
    var start: usize = 0;
    for (0..PATH_PARTS_MAX) |_| {
        const end = std.mem.findScalarPos(u8, path, start, '/') orelse path.len;
        const name = path[start..end];
        const last = end == path.len;
        part.* = path[0..end];
        switch (rules) {
            .posix => {},
            .windows => if (!windows_name_valid(name)) return error.PartName,
        }
        const stat = folder.statFile(
            io,
            name,
            .{ .follow_symlinks = false },
        ) catch return error.PartMissing;
        switch (stat.kind) {
            .sym_link => return error.PartLink,
            .directory => if (last) return error.PathFolder,
            .file => if (!last) return error.PartNotFolder,
            else => return error.PartNotFile,
        }
        if (last) {
            const file = folder.openFile(io, name, .{
                .follow_symlinks = false,
                .allow_directory = false,
            }) catch return error.PartMissing;
            const opened = file.stat(io) catch {
                file.close(io);
                return error.PartMissing;
            };
            if (opened.kind != .file or opened.inode != stat.inode) {
                file.close(io);
                return error.PartChanged;
            }
            assert(part.*.len == path.len);
            return file;
        }
        const next = folder.openDir(io, name, .{ .follow_symlinks = false }) catch
            return error.PartMissing;
        const opened = next.stat(io) catch {
            next.close(io);
            return error.PartMissing;
        };
        if (opened.kind != .directory or opened.inode != stat.inode) {
            next.close(io);
            return error.PartChanged;
        }
        if (owned) folder.close(io);
        folder = next;
        owned = true;
        start = end + 1;
    }
    return error.PathPartsMax;
}

/// True when Windows reads the file name `name` as written: no reserved device name (also
/// with an extension, as `con.lua`), no trailing dot or space (Windows drops them), none of
/// `< > : " / \ | ? *` or a control byte, and no `~` before a digit (an 8.3 short name can
/// name another file of the folder).
pub fn windows_name_valid(name: []const u8) bool {
    if (name.len == 0) return false;
    const tail = name[name.len - 1];
    if (tail == '.' or tail == ' ') return false;
    for (name, 0..) |byte, at| switch (byte) {
        0...31, '<', '>', ':', '"', '/', '\\', '|', '?', '*' => return false,
        '~' => if (at + 1 < name.len and std.ascii.isDigit(name[at + 1])) return false,
        else => {},
    };
    const stem_end = std.mem.findScalar(u8, name, '.') orelse name.len;
    const stem = std.mem.trimEnd(u8, name[0..stem_end], " ");
    return !manifest_module.is_reserved_windows_name(stem);
}

const testing = std.testing;

const LUA_MANIFEST = "{\"id\":\"hello\",\"version\":\"1\",\"contract\":1,\"experimental\":true," ++
    "\"runtime\":\"lua\",\"entry\":\"lib/plugin.lua\",\"roles\":\"server\"}";
const LUA_ENTRY =
    \\return function(operation)
    \\  return ymir.json.encode(ymir.json.array({{kind = "tool", id = "greet", description = "Greets", input_schema = "{}"}}))
    \\end
;

fn write_package(dir: std.Io.Dir, manifest: []const u8) !void {
    try dir.writeFile(testing.io, .{ .sub_path = MANIFEST_NAME, .data = manifest });
    try dir.createDirPath(testing.io, "lib");
}

fn test_trust(scratch: Allocator, dir: std.Io.Dir) !Trust {
    const read = switch (try admit(scratch, scratch, testing.io, dir, ".", .install)) {
        .admitted => |admitted| admitted,
        .refused => return .{ .id = "hello", .runtime = .lua, .fingerprint = @splat('0') },
    };
    const print = content_fingerprint(
        testing.io,
        dir,
        read.text,
        read.manifest,
        null,
    ) orelse @as(Fingerprint, @splat('0'));
    return .{ .id = read.manifest.id, .runtime = read.manifest.runtime, .fingerprint = print };
}

fn load_test(scratch: Allocator, dir: std.Io.Dir) !?[]const u8 {
    var package: Package = undefined;
    var refused: Diagnostics = .{};
    const trust = try test_trust(scratch, dir);
    package.load(
        testing.allocator,
        scratch,
        testing.io,
        dir,
        ".",
        "{}",
        null,
        trust,
        "",
        &refused,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => |refusal| return try describe(scratch, refusal, refused),
    };
    package.deinit(testing.io);
    return null;
}

test "plugin package: a Lua package loads" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try write_package(tmp.dir, LUA_MANIFEST);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "lib/plugin.lua", .data = LUA_ENTRY });
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqual(@as(?[]const u8, null), try load_test(arena.allocator(), tmp.dir));
}

// no reference test: `git grep -F 'registers its descriptors' a0301b53d -- '*_test.odin'`: none
test "plugin package: a Lua package registers its descriptors" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try write_package(tmp.dir, LUA_MANIFEST);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "lib/plugin.lua", .data = LUA_ENTRY });
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var package: Package = undefined;
    const trust = try test_trust(arena.allocator(), tmp.dir);
    try package.load(
        testing.allocator,
        arena.allocator(),
        testing.io,
        tmp.dir,
        ".",
        "{}",
        null,
        trust,
        "",
        null,
    );
    defer package.deinit(testing.io);
    const parsed = try register(arena.allocator(), package.as_plugin());
    try testing.expectEqualStrings("greet", parsed.descriptors[0].tool.id);
}

test "plugin package: an entry behind a symbolic link is refused" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try write_package(tmp.dir, LUA_MANIFEST);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "outside.lua", .data = LUA_ENTRY });
    try tmp.dir.symLink(testing.io, "../outside.lua", "lib/plugin.lua", .{});
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const why = (try load_test(
        arena.allocator(),
        tmp.dir,
    )) orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.endsWith(u8, why, "lib/plugin.lua is a symbolic link"));
}

test "plugin package: a folder behind a symbolic link is refused" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = MANIFEST_NAME, .data = LUA_MANIFEST });
    try tmp.dir.createDirPath(testing.io, "real");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "real/plugin.lua", .data = LUA_ENTRY });
    try tmp.dir.symLink(testing.io, "real", "lib", .{ .is_directory = true });
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const why = (try load_test(
        arena.allocator(),
        tmp.dir,
    )) orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.endsWith(u8, why, "lib is a symbolic link"));
}

test "plugin package: a missing manifest refuses the package" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expect(try load_test(arena.allocator(), tmp.dir) != null);
}

test "plugin package: a missing entry refuses the package" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try write_package(tmp.dir, LUA_MANIFEST);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expect(try load_test(arena.allocator(), tmp.dir) != null);
}

test "plugin package: a Lua entry that uses io refuses the package" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try write_package(tmp.dir, LUA_MANIFEST);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "lib/plugin.lua", .data = "return io.open" });
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const why = (try load_test(
        arena.allocator(),
        tmp.dir,
    )) orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.startsWith(u8, why, "lib/plugin.lua:1: io.open is not available"));
}

// no reference test: `git grep -F 'harness call during' a0301b53d -- '*_test.odin'`: none
test "plugin package: a harness call during registration fails the registration" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try write_package(tmp.dir, LUA_MANIFEST);
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "lib/plugin.lua",
        .data = "return function() ymir.call('read', {path = 'a'}) return '[]' end",
    });
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var package: Package = undefined;
    const trust = try test_trust(arena.allocator(), tmp.dir);
    try package.load(
        testing.allocator,
        arena.allocator(),
        testing.io,
        tmp.dir,
        ".",
        "{}",
        null,
        trust,
        "",
        null,
    );
    defer package.deinit(testing.io);
    try testing.expect((try register(arena.allocator(), package.as_plugin())) == .refused);
}

// no reference test: git grep -n -i "reserved\|CON\b" a0301b53d -- src/platform src/plugin_host
// (none; the reference refuses plugins on Windows in src/platform/plugin_file_windows.odin:4)
test "plugin package: Windows names refuse devices, trailing dots and spaces, and short names" {
    const refused = [_][]const u8{
        "CON",     "con",         "con.lua", "Con.Lua",      "CON .lua", "nul",
        "aux.txt", "prn",         "com1",    "COM9.dll",     "com0",     "lpt1",
        "LPT9.x",  "com\xc2\xb9", "conin$",  "CONOUT$",      "plugin.",  "plugin ",
        "a<b",     "a>b",         "a\"b",    "a|b",          "a?b",      "a*b",
        "a:b",     "a\\b",        "a\x01b",  "PLUGIN~1.LUA", "",
    };
    for (refused) |name| {
        if (windows_name_valid(name)) {
            std.debug.print("expected a refusal of \"{s}\"\n", .{name});
            return error.TestUnexpectedResult;
        }
    }
    const accepted = [_][]const u8{
        "plugin.lua", "console.lua", "com10", "lpt", "nul-free.lua", "connect", "a~b", ".hidden",
    };
    for (accepted) |name| {
        if (!windows_name_valid(name)) {
            std.debug.print("expected \"{s}\" to pass\n", .{name});
            return error.TestUnexpectedResult;
        }
    }
}

// no reference test: git grep -n -i "reserved\|CON\b" a0301b53d -- src/platform src/plugin_host
// (none; the reference refuses plugins on Windows in src/platform/plugin_file_windows.odin:4)
test "plugin package: a reserved Windows name is refused under the Windows rules only" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const manifest = "{\"id\":\"hello\",\"version\":\"1\",\"contract\":1,\"experimental\":true," ++
        "\"runtime\":\"lua\",\"entry\":\"lib/CON.lua\",\"roles\":\"server\"}";
    try write_package(tmp.dir, manifest);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "lib/CON.lua", .data = LUA_ENTRY });
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const windows = try read_manifest_with(a, a, testing.io, tmp.dir, ".", .windows);
    try testing.expectEqualStrings(
        ".: entry lib/CON.lua: lib/CON.lua is not a valid Windows file name",
        windows.refused,
    );
    const posix = try read_manifest_with(a, a, testing.io, tmp.dir, ".", .posix);
    try testing.expect(posix == .manifest);
}

// no reference test: git grep -n -i "eqlIgnoreCase\|case" a0301b53d -- src/plugin_host (none;
// the reference refuses plugins on Windows in src/platform/plugin_file_windows.odin:4)
test "plugin package: two paths that differ only in case are refused under the Windows rules" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const manifest = "{\"id\":\"hello\",\"version\":\"1\",\"contract\":1,\"experimental\":true," ++
        "\"runtime\":\"lua\",\"entry\":\"lib/plugin.lua\",\"roles\":\"server\"," ++
        "\"modules\":[\"lib/util.lua\",\"lib/Plugin.lua\"]}";
    try write_package(tmp.dir, manifest);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "lib/plugin.lua", .data = LUA_ENTRY });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "lib/util.lua", .data = "return 1" });
    // A case-sensitive file system needs the second name too.
    tmp.dir.writeFile(testing.io, .{ .sub_path = "lib/Plugin.lua", .data = "return 2" }) catch |err|
        switch (err) {
            error.PathAlreadyExists => {},
            else => |other| return other,
        };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const windows = try read_manifest_with(a, a, testing.io, tmp.dir, ".", .windows);
    try testing.expectEqualStrings(
        ".: module lib/Plugin.lua: lib/plugin.lua names the same file on Windows",
        windows.refused,
    );
}

// no reference test: git grep -n "plugin.json" a0301b53d -- src/plugin_host/*_test.odin
// (no test of a linked manifest)
test "plugin package: a manifest behind a symbolic link is refused" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "outside");
    try tmp.dir.createDirPath(testing.io, "package/lib");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "outside/plugin.json", .data = LUA_MANIFEST });
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "package/lib/plugin.lua",
        .data = LUA_ENTRY,
    });
    try tmp.dir.symLink(testing.io, "../outside/plugin.json", "package/plugin.json", .{});
    var package = try tmp.dir.openDir(testing.io, "package", .{});
    defer package.close(testing.io);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const read = try admit(a, a, testing.io, package, "pkg", .install);
    try testing.expectEqualStrings("pkg: no readable plugin.json of at most 64 KiB", read.refused);
}

test "plugin package: load refuses a mismatched trust fingerprint or id" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try write_package(tmp.dir, LUA_MANIFEST);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "lib/plugin.lua", .data = LUA_ENTRY });
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const good = try test_trust(a, tmp.dir);
    var bad_print = good;
    bad_print.fingerprint[0] = if (good.fingerprint[0] == '0') '1' else '0';
    var package: Package = undefined;
    try testing.expectError(error.ContentChanged, package.load(
        testing.allocator,
        a,
        testing.io,
        tmp.dir,
        ".",
        "{}",
        null,
        bad_print,
        "",
        null,
    ));
    var bad_id = good;
    bad_id.id = "other";
    try testing.expectError(error.ContentChanged, package.load(
        testing.allocator,
        a,
        testing.io,
        tmp.dir,
        ".",
        "{}",
        null,
        bad_id,
        "",
        null,
    ));
}

test "plugin package: ensure_native_cache reuses stable path and repairs tampering" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const state_path = try tmp.dir.realPathFileAlloc(io, ".", arena);

    const payload = "verified-native-bytes-v1";
    const first = try ensure_native_cache(io, arena, state_path, "libhello.dylib", payload);
    try testing.expectEqual(CacheStatus.created, first.status);

    const second = try ensure_native_cache(io, arena, state_path, "libhello.dylib", payload);
    try testing.expectEqual(CacheStatus.reused, second.status);
    try testing.expectEqualStrings(&first.key, &second.key);

    // Tampering with the cached file must be detected and repaired before reuse.
    const rel = try arena.print("{s}/{s}/libhello.dylib", .{ CACHE_FOLDER, &first.key });
    if (builtin.os.tag != .windows) {
        const f = try tmp.dir.openFile(io, rel, .{});
        defer f.close(io);
        try f.setPermissions(io, .fromMode(0o700));
    }
    try tmp.dir.writeFile(io, .{ .sub_path = rel, .data = "tampered-evil-bytes" });

    const third = try ensure_native_cache(io, arena, state_path, "libhello.dylib", payload);
    try testing.expectEqual(CacheStatus.repaired, third.status);
    try testing.expectEqualStrings(&first.key, &third.key);
    const read_back = try tmp.dir.readFileAlloc(io, rel, arena, .limited(1024));
    try testing.expectEqualStrings(payload, read_back);
    if (builtin.os.tag != .windows) {
        const st = try tmp.dir.statFile(io, rel, .{ .follow_symlinks = false });
        try testing.expectEqual(@as(u32, 0o500), st.permissions.toMode() & 0o777);
    }
}

test "plugin package: sweep_stale_snapshots removes dead-pid legacy snapshots and keeps live/other dirs" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const state_path = try tmp.dir.realPathFileAlloc(io, ".", arena);

    // 1. Live legacy snapshot owned by current PID must stay.
    try tmp.dir.createDir(io, "plugin-load-livepid0000000000", .default_dir);
    var pid_buf: [32]u8 = undefined;
    const pid_text = try std.fmt.bufPrint(&pid_buf, "{d}\n", .{std.c.getpid()});
    try tmp.dir.writeFile(io, .{
        .sub_path = "plugin-load-livepid0000000000/" ++ SNAPSHOT_PID_FILE,
        .data = pid_text,
    });
    // 2. Dead-PID legacy snapshot must be swept immediately.
    try tmp.dir.createDir(io, "plugin-load-deadpid0000000000", .default_dir);
    try tmp.dir.writeFile(io, .{
        .sub_path = "plugin-load-deadpid0000000000/" ++ SNAPSHOT_PID_FILE,
        .data = "999999\n",
    });
    // 3. Fresh legacy snapshot (no pid file, recent mtime) must stay during grace period.
    try tmp.dir.createDir(io, "plugin-load-freshlegacy000000", .default_dir);
    // 4. Verified plugin-cache entry and unrelated directory must stay untouched.
    const cached = try ensure_native_cache(io, arena, state_path, "live.so", "bytes");
    try tmp.dir.createDir(io, "other-dir", .default_dir);

    sweep_stale_snapshots(io, state_path);

    var d_live = try tmp.dir.openDir(io, "plugin-load-livepid0000000000", .{});
    d_live.close(io);
    var d_fresh = try tmp.dir.openDir(io, "plugin-load-freshlegacy000000", .{});
    d_fresh.close(io);
    var d_other = try tmp.dir.openDir(io, "other-dir", .{});
    d_other.close(io);
    const cache_rel = try arena.print("{s}/{s}/live.so", .{ CACHE_FOLDER, &cached.key });
    try tmp.dir.access(io, cache_rel, .{});
    try testing.expectError(
        error.FileNotFound,
        tmp.dir.openDir(io, "plugin-load-deadpid0000000000", .{}),
    );
}
