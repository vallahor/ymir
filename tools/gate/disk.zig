//! Free disk space and local Zig cache check: `zig build disk` (docs/gate.md).
//!
//!   disk [--dir PATH] [--cache PATH]
//!
//! Measures free space on the volume of PATH (default ".") and the size of the local Zig cache
//! folder (default ZIG_LOCAL_CACHE_DIR if set when --dir is omitted, else PATH/.zig-cache).
//! Exits 0 when free space is at least FREE_SPACE_FLOOR_GIB GiB and the local cache is below
//! LOCAL_CACHE_CAP_KIB KiB, 1 when either limit is breached or unmeasured, and 2 on usage error.
const std = @import("std");
const builtin = @import("builtin");
const common = @import("common.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const KIB: u64 = 1 << 10;
pub const MIB: u64 = 1 << 20;
pub const GIB: u64 = 1 << 30;

/// Minimum free space required on the build volume (docs/development.md).
pub const FREE_SPACE_FLOOR_GIB: u64 = 13;
pub const FREE_SPACE_FLOOR_BYTES: u64 = FREE_SPACE_FLOOR_GIB * GIB;

/// Maximum local Zig cache size allowed (docs/development.md: below 976562 KiB).
pub const LOCAL_CACHE_CAP_KIB: u64 = 976_562;
pub const LOCAL_CACHE_CAP_BYTES: u64 = LOCAL_CACHE_CAP_KIB * KIB;

/// Default local Zig cache folder relative to the checked directory.
pub const DEFAULT_CACHE_DIR = ".zig-cache";

/// Bounded cache folder walk limits (mirrors server/src/harness/build_gate.zig).
pub const WALK_ENTRIES_MAX: u32 = 200_000;
pub const WALK_DEPTH_MAX: u8 = 64;

const WIDE_PATH_MAX: usize = 32_768;
const USAGE = "usage: disk [--dir PATH] [--cache PATH]\n";

pub const LimitStatus = enum {
    ok,
    breached,
    unmeasured,
    truncated,
};

pub const Readings = struct {
    /// Bytes free for the user on the checked volume; null when unmeasured.
    free_bytes: ?u64,
    /// Bytes used by the local cache folder (0 when absent).
    cache_bytes: u64,
    /// True when the cache folder walk hit its entry or depth limit before finishing.
    cache_truncated: bool = false,
};

pub const Limits = struct {
    free_floor_bytes: u64 = FREE_SPACE_FLOOR_BYTES,
    cache_cap_bytes: u64 = LOCAL_CACHE_CAP_BYTES,
};

pub const Report = struct {
    readings: Readings,
    limits: Limits,
    free_status: LimitStatus,
    cache_status: LimitStatus,

    pub fn ok(self: Report) bool {
        return self.free_status == .ok and self.cache_status == .ok;
    }
};

pub const DirSize = struct {
    bytes: u64 = 0,
    truncated: bool = false,
};

/// Evaluates measured readings against the free-space floor (>=) and local cache cap (<).
pub fn evaluate(readings: Readings, limits: Limits) Report {
    const free_status: LimitStatus = if (readings.free_bytes) |free|
        if (free >= limits.free_floor_bytes) .ok else .breached
    else
        .unmeasured;
    const cache_status: LimitStatus = if (readings.cache_truncated)
        .truncated
    else if (readings.cache_bytes < limits.cache_cap_bytes)
        .ok
    else
        .breached;
    return .{
        .readings = readings,
        .limits = limits,
        .free_status = free_status,
        .cache_status = cache_status,
    };
}

/// Measures free space on `volume_path` and cache size of `cache_path` against default limits.
pub fn check(io: Io, volume_path: []const u8, cache_path: []const u8) Report {
    const size = dir_size_bytes(io, cache_path);
    return evaluate(.{
        .free_bytes = free_bytes(volume_path),
        .cache_bytes = size.bytes,
        .cache_truncated = size.truncated,
    }, .{});
}

/// Formats `bytes` as floor tenths of GiB (for example `12.9 GiB`), so a value under a GiB
/// boundary never rounds up to the boundary.
pub fn write_gib(w: *Io.Writer, bytes: u64) Io.Writer.Error!void {
    const tenths: u64 = @intCast((@as(u128, bytes) * 10) / GIB);
    try w.print("{d}.{d} GiB", .{ tenths / 10, tenths % 10 });
}

/// Writes both readings and their limits on one line for `summary.txt`.
pub fn write_summary_readings(w: *Io.Writer, report: Report) Io.Writer.Error!void {
    try w.writeAll("free ");
    if (report.readings.free_bytes) |free| {
        try write_gib(w, free);
    } else {
        try w.writeAll("unmeasured");
    }
    try w.print(" (floor {d} GiB), cache ", .{report.limits.free_floor_bytes / GIB});
    if (report.readings.cache_truncated) {
        try w.print(">= {d} KiB truncated", .{report.readings.cache_bytes / KIB});
    } else {
        try w.print("{d} KiB", .{report.readings.cache_bytes / KIB});
    }
    try w.print(" (cap {d} KiB)", .{report.limits.cache_cap_bytes / KIB});
}

/// Writes the multi-line report printed by `zig build disk` and written to `disk.log`.
pub fn write_report(
    w: *Io.Writer,
    report: Report,
    volume_path: []const u8,
    cache_path: []const u8,
) Io.Writer.Error!void {
    try w.print("disk: {s}\n", .{if (report.ok()) "ok" else "fail"});
    try w.writeAll("  free: ");
    if (report.readings.free_bytes) |free| {
        try write_gib(w, free);
    } else {
        try w.writeAll("unmeasured");
    }
    try w.print(" (floor {d} GiB, path {s}) [{s}]\n", .{
        report.limits.free_floor_bytes / GIB,
        volume_path,
        free_status_label(report.free_status),
    });
    try w.writeAll("  cache: ");
    if (report.readings.cache_truncated) {
        try w.print(">= {d} KiB", .{report.readings.cache_bytes / KIB});
    } else {
        try w.print("{d} KiB", .{report.readings.cache_bytes / KIB});
    }
    try w.print(" (cap {d} KiB, path {s}) [{s}]\n", .{
        report.limits.cache_cap_bytes / KIB,
        cache_path,
        cache_status_label(report.cache_status),
    });
}

fn free_status_label(status: LimitStatus) []const u8 {
    return switch (status) {
        .ok => "ok",
        .breached => "below floor",
        .unmeasured => "unmeasured",
        .truncated => "truncated",
    };
}

fn cache_status_label(status: LimitStatus) []const u8 {
    return switch (status) {
        .ok => "ok",
        .breached => "at or above cap",
        .unmeasured => "unmeasured",
        .truncated => "walk truncated",
    };
}

/// Resolves the local cache path: explicit `--cache`, else `dir/.zig-cache` when `--dir` is
/// set, else `ZIG_LOCAL_CACHE_DIR` if non-empty, else `.zig-cache`.
pub fn resolve_cache_path(
    arena: Allocator,
    environ: *const std.process.Environ.Map,
    dir: []const u8,
    dir_set: bool,
    cache: []const u8,
) Allocator.Error![]const u8 {
    if (cache.len > 0) return cache;
    if (!dir_set) {
        if (environ.get("ZIG_LOCAL_CACHE_DIR")) |env_cache| {
            if (env_cache.len > 0) return env_cache;
        }
    }
    return common.join(arena, &.{ dir, DEFAULT_CACHE_DIR });
}

/// Bounded recursive byte sum of `path`; returns 0 when `path` is absent, a symlink, or not a
/// directory. Never follows symbolic links.
pub fn dir_size_bytes(io: Io, path: []const u8) DirSize {
    return dir_size_bytes_bounded(io, path, WALK_ENTRIES_MAX, WALK_DEPTH_MAX);
}

fn dir_size_bytes_bounded(io: Io, path: []const u8, entries_max: u32, depth_max: u8) DirSize {
    if (path.len == 0) return .{};
    const root_stat = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch
        return .{};
    if (root_stat.kind != .directory) return .{};
    var root_dir = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return .{};
    defer root_dir.close(io);
    var total: DirSize = .{};
    var entries: u32 = 0;
    walk_dir_size(io, root_dir, 0, entries_max, depth_max, &entries, &total);
    return total;
}

fn walk_dir_size(
    io: Io,
    dir: Io.Dir,
    depth: u8,
    entries_max: u32,
    depth_max: u8,
    entries: *u32,
    total: *DirSize,
) void {
    if (depth >= depth_max) {
        total.truncated = true;
        return;
    }
    var it = dir.iterate();
    while (true) {
        if (entries.* >= entries_max) {
            total.truncated = true;
            return;
        }
        const maybe = it.next(io) catch {
            total.truncated = true;
            return;
        };
        const entry = maybe orelse return;
        entries.* += 1;
        switch (entry.kind) {
            .file => {
                const st = dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch
                    continue;
                if (st.kind == .file) total.bytes +|= st.size;
            },
            .directory => {
                const st = dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch
                    continue;
                if (st.kind != .directory) continue;
                var child = dir.openDir(io, entry.name, .{ .iterate = true }) catch continue;
                defer child.close(io);
                walk_dir_size(io, child, depth + 1, entries_max, depth_max, entries, total);
            },
            else => {},
        }
    }
}

/// Bytes free for the caller on the volume of `path`; null when unmeasured.
pub fn free_bytes(path: []const u8) ?u64 {
    if (path.len == 0) return null;
    if (builtin.os.tag == .windows) {
        var wide: [WIDE_PATH_MAX]u16 = undefined;
        const len = std.unicode.utf8ToUtf16Le(wide[0 .. wide.len - 1], path) catch return null;
        wide[len] = 0;
        var free_avail: u64 = 0;
        if (GetDiskFreeSpaceExW(wide[0..len :0], &free_avail, null, null) == 0) return null;
        return free_avail;
    }
    if (Statvfs == void) return null;
    if (path.len > std.fs.max_path_bytes) return null;
    var buffer: [std.fs.max_path_bytes + 1]u8 = undefined;
    @memcpy(buffer[0..path.len], path);
    buffer[path.len] = 0;
    var facts: Statvfs = undefined;
    if (statvfs(buffer[0..path.len :0], &facts) != 0) return null;
    return std.math.mul(u64, facts.bavail, facts.frsize) catch std.math.maxInt(u64);
}

/// The head of `struct statvfs` (the C library's); `rest` covers the fields after it.
const Statvfs = switch (builtin.os.tag) {
    .linux => if (@sizeOf(c_ulong) == 8) extern struct {
        bsize: c_ulong,
        frsize: c_ulong,
        blocks: u64,
        bfree: u64,
        bavail: u64,
        rest: [16]u64,
    } else void,
    .macos => extern struct {
        bsize: c_ulong,
        frsize: c_ulong,
        blocks: c_uint,
        bfree: c_uint,
        bavail: c_uint,
        rest: [16]u64,
    },
    else => void,
};

extern "c" fn statvfs(path: [*:0]const u8, facts: *Statvfs) c_int;

extern "kernel32" fn GetDiskFreeSpaceExW(
    lpDirectoryName: ?[*:0]const u16,
    lpFreeBytesAvailableToCaller: ?*u64,
    lpTotalNumberOfBytes: ?*u64,
    lpTotalNumberOfFreeBytes: ?*u64,
) callconv(.winapi) c_int;

pub const Options = struct {
    dir: []const u8 = ".",
    dir_set: bool = false,
    cache: []const u8 = "",
};

pub fn parse_options(args: []const []const u8) error{Usage}!Options {
    var o: Options = .{};
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const Flag = enum {
            @"--dir",
            @"--cache",
        };
        const flag = std.meta.stringToEnum(Flag, args[i]) orelse return error.Usage;
        i += 1;
        if (i >= args.len or args[i].len == 0) return error.Usage;
        switch (flag) {
            .@"--dir" => {
                o.dir = args[i];
                o.dir_set = true;
            },
            .@"--cache" => o.cache = args[i],
        }
    }
    return o;
}

const MainError = Allocator.Error || Io.Writer.Error || error{Unexpected};

pub fn main(init: std.process.Init) MainError!u8 {
    const io = init.io;
    var arena_state: std.heap.ArenaAllocator = .init(init.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var out_buffer: [1024]u8 = undefined;
    var err_buffer: [1024]u8 = undefined;
    var out_file = Io.File.stdout().writer(io, &out_buffer);
    var err_file = Io.File.stderr().writer(io, &err_buffer);
    const output: common.Output = .{ .out = &out_file.interface, .err = &err_file.interface };

    const options = parse_options(args) catch {
        try output.print_err(USAGE, .{});
        return 2;
    };
    const cache_path = try resolve_cache_path(
        arena,
        init.environ_map,
        options.dir,
        options.dir_set,
        options.cache,
    );
    const report = check(io, options.dir, cache_path);
    try write_report(output.out, report, options.dir, cache_path);
    try output.out.flush();
    return if (report.ok()) 0 else 1;
}

test "disk: free space floor below, at and above 13 GiB" {
    const below = evaluate(.{
        .free_bytes = FREE_SPACE_FLOOR_BYTES - 1,
        .cache_bytes = 0,
    }, .{});
    try std.testing.expectEqual(LimitStatus.breached, below.free_status);
    try std.testing.expectEqual(LimitStatus.ok, below.cache_status);
    try std.testing.expect(!below.ok());

    const at = evaluate(.{
        .free_bytes = FREE_SPACE_FLOOR_BYTES,
        .cache_bytes = 0,
    }, .{});
    try std.testing.expectEqual(LimitStatus.ok, at.free_status);
    try std.testing.expectEqual(LimitStatus.ok, at.cache_status);
    try std.testing.expect(at.ok());

    const above = evaluate(.{
        .free_bytes = FREE_SPACE_FLOOR_BYTES + 1,
        .cache_bytes = 0,
    }, .{});
    try std.testing.expectEqual(LimitStatus.ok, above.free_status);
    try std.testing.expectEqual(LimitStatus.ok, above.cache_status);
    try std.testing.expect(above.ok());

    const unmeasured = evaluate(.{
        .free_bytes = null,
        .cache_bytes = 0,
    }, .{});
    try std.testing.expectEqual(LimitStatus.unmeasured, unmeasured.free_status);
    try std.testing.expect(!unmeasured.ok());
}

test "disk: local cache cap below, at and above 976562 KiB" {
    const below = evaluate(.{
        .free_bytes = FREE_SPACE_FLOOR_BYTES,
        .cache_bytes = LOCAL_CACHE_CAP_BYTES - 1,
    }, .{});
    try std.testing.expectEqual(LimitStatus.ok, below.cache_status);
    try std.testing.expect(below.ok());

    const at = evaluate(.{
        .free_bytes = FREE_SPACE_FLOOR_BYTES,
        .cache_bytes = LOCAL_CACHE_CAP_BYTES,
    }, .{});
    try std.testing.expectEqual(LimitStatus.breached, at.cache_status);
    try std.testing.expect(!at.ok());

    const above = evaluate(.{
        .free_bytes = FREE_SPACE_FLOOR_BYTES,
        .cache_bytes = LOCAL_CACHE_CAP_BYTES + 1,
    }, .{});
    try std.testing.expectEqual(LimitStatus.breached, above.cache_status);
    try std.testing.expect(!above.ok());

    const truncated = evaluate(.{
        .free_bytes = FREE_SPACE_FLOOR_BYTES,
        .cache_bytes = 0,
        .cache_truncated = true,
    }, .{});
    try std.testing.expectEqual(LimitStatus.truncated, truncated.cache_status);
    try std.testing.expect(!truncated.ok());

    const both = evaluate(.{
        .free_bytes = FREE_SPACE_FLOOR_BYTES - 1,
        .cache_bytes = LOCAL_CACHE_CAP_BYTES,
    }, .{});
    try std.testing.expectEqual(LimitStatus.breached, both.free_status);
    try std.testing.expectEqual(LimitStatus.breached, both.cache_status);
    try std.testing.expect(!both.ok());
}

test "disk: summary readings and report formatting avoid rounding across limits" {
    var buf: [512]u8 = undefined;

    const below_free = evaluate(.{
        .free_bytes = FREE_SPACE_FLOOR_BYTES - 1,
        .cache_bytes = 128_400 * KIB,
    }, .{});
    var w1: Io.Writer = .fixed(&buf);
    try write_summary_readings(&w1, below_free);
    try std.testing.expectEqualStrings(
        "free 12.9 GiB (floor 13 GiB), cache 128400 KiB (cap 976562 KiB)",
        w1.buffered(),
    );

    const at_floor = evaluate(.{
        .free_bytes = FREE_SPACE_FLOOR_BYTES,
        .cache_bytes = LOCAL_CACHE_CAP_BYTES - 1,
    }, .{});
    var w2: Io.Writer = .fixed(&buf);
    try write_summary_readings(&w2, at_floor);
    try std.testing.expectEqualStrings(
        "free 13.0 GiB (floor 13 GiB), cache 976561 KiB (cap 976562 KiB)",
        w2.buffered(),
    );

    const unmeasured_and_trunc = evaluate(.{
        .free_bytes = null,
        .cache_bytes = 42 * KIB,
        .cache_truncated = true,
    }, .{});
    var w3: Io.Writer = .fixed(&buf);
    try write_summary_readings(&w3, unmeasured_and_trunc);
    try std.testing.expectEqualStrings(
        "free unmeasured (floor 13 GiB), cache >= 42 KiB truncated (cap 976562 KiB)",
        w3.buffered(),
    );

    var w4: Io.Writer = .fixed(&buf);
    try write_report(&w4, below_free, ".", ".zig-cache");
    try std.testing.expectEqualStrings(
        "disk: fail\n" ++
            "  free: 12.9 GiB (floor 13 GiB, path .) [below floor]\n" ++
            "  cache: 128400 KiB (cap 976562 KiB, path .zig-cache) [ok]\n",
        w4.buffered(),
    );
}

test "disk: dir_size_bytes sums nested files, handles missing path and enforces walk bounds" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try common.join(arena, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const missing = try common.join(arena, &.{ root, "missing" });
    const missing_size = dir_size_bytes(io, missing);
    try std.testing.expectEqual(@as(u64, 0), missing_size.bytes);
    try std.testing.expect(!missing_size.truncated);

    const cache = try common.join(arena, &.{ root, "cache" });
    const nested = try common.join(arena, &.{ cache, "sub" });
    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, nested);
    try cwd.writeFile(io, .{
        .sub_path = try common.join(arena, &.{ cache, "a.bin" }),
        .data = "12345",
    });
    try cwd.writeFile(io, .{
        .sub_path = try common.join(arena, &.{ nested, "b.bin" }),
        .data = "1234567890",
    });

    const measured = dir_size_bytes(io, cache);
    try std.testing.expectEqual(@as(u64, 15), measured.bytes);
    try std.testing.expect(!measured.truncated);

    const entry_capped = dir_size_bytes_bounded(io, cache, 1, WALK_DEPTH_MAX);
    try std.testing.expect(entry_capped.truncated);

    const depth_capped = dir_size_bytes_bounded(io, cache, WALK_ENTRIES_MAX, 1);
    try std.testing.expect(depth_capped.truncated);
}

test "disk: free_bytes measures a real directory and rejects empty path" {
    try std.testing.expectEqual(@as(?u64, null), free_bytes(""));
    const free = free_bytes(".");
    try std.testing.expect(free != null);
    try std.testing.expect(free.? > 0);
}

test "disk: cli options parse flags and reject invalid usage" {
    const plain = try parse_options(&.{"disk"});
    try std.testing.expectEqualStrings(".", plain.dir);
    try std.testing.expect(!plain.dir_set);
    try std.testing.expectEqualStrings("", plain.cache);

    const custom = try parse_options(&.{ "disk", "--dir", "/work", "--cache", "/cache" });
    try std.testing.expectEqualStrings("/work", custom.dir);
    try std.testing.expect(custom.dir_set);
    try std.testing.expectEqualStrings("/cache", custom.cache);

    try std.testing.expectError(error.Usage, parse_options(&.{ "disk", "--dir" }));
    try std.testing.expectError(error.Usage, parse_options(&.{ "disk", "--cache", "" }));
    try std.testing.expectError(error.Usage, parse_options(&.{ "disk", "--bogus", "1" }));
}
