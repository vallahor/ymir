//! Periodic background watcher for open projects' `.ymir/local/tmp/` scratch directories.
//! Scans every 10 minutes off the UI thread and emits a one-shot warning when total size
//! reaches or exceeds 2 GiB, re-arming only after total size drops below the threshold.
const ScratchWatch = @This();
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;

pub const CHECK_INTERVAL_MS: u64 = 10 * 60 * 1000;
pub const DEFAULT_THRESHOLD_BYTES: u64 = 2 * 1024 * 1024 * 1024;
pub const WARNING_BYTES_MAX: usize = 256;

const DEPTH_MAX: usize = 24;
const STEPS_MAX: usize = 24_000;

const ScanResult = struct {
    paths: [][]u8,
    total_bytes: u64,
};

threshold_bytes: u64 = DEFAULT_THRESHOLD_BYTES,
interval_ms: u64 = CHECK_INTERVAL_MS,
has_checked: bool = false,
last_check_ms: u64 = 0,
last_total_bytes: u64 = 0,
armed_fired: bool = false,
warning_buf: [WARNING_BYTES_MAX]u8 = undefined,
warning_len: u16 = 0,
warning_pending: bool = false,
future: ?Io.Future(ScanResult) = null,
ready: Io.Event = .unset,

pub fn deinit(self: *ScratchWatch, gpa: Allocator, io: Io) void {
    if (self.future) |*fut| {
        const res = fut.await(io);
        free_paths(gpa, res.paths);
        self.future = null;
    }
    self.* = .{};
}

/// Schedules a background scan when `interval_ms` has elapsed since the previous check.
pub fn tick(
    self: *ScratchWatch,
    gpa: Allocator,
    io: Io,
    now_ms: u64,
    project_dirs: []const []const u8,
) void {
    self.collect(gpa, io);
    if (self.future != null) return;
    if (project_dirs.len == 0) return;
    if (self.has_checked and now_ms -| self.last_check_ms < self.interval_ms) return;

    const owned = clone_paths(gpa, project_dirs) catch return;
    self.has_checked = true;
    self.last_check_ms = now_ms;
    self.ready = .unset;

    const args = .{ self, io, owned };
    self.future = io.concurrent(run_scan, args) catch |err| switch (err) {
        error.ConcurrencyUnavailable => io.async(run_scan, args),
    };
}

/// Non-blocking poll: returns the warning message once when size crosses `threshold_bytes`.
/// Re-arms only after a subsequent scan observes total size strictly below `threshold_bytes`.
pub fn poll_warning(self: *ScratchWatch, gpa: Allocator, io: Io) ?[]const u8 {
    self.collect(gpa, io);
    if (!self.warning_pending) return null;
    self.warning_pending = false;
    return self.warning_buf[0..self.warning_len];
}

/// Waits for an in-flight background scan to complete (primarily for deterministic tests).
pub fn settle(self: *ScratchWatch, gpa: Allocator, io: Io) void {
    if (self.future) |*fut| {
        const res = fut.await(io);
        self.future = null;
        self.ready = .unset;
        free_paths(gpa, res.paths);
        self.apply_measurement(res.total_bytes);
    }
}

fn collect(self: *ScratchWatch, gpa: Allocator, io: Io) void {
    const fut = &(self.future orelse return);
    if (!self.ready.isSet()) return;
    const res = fut.await(io);
    self.future = null;
    self.ready = .unset;
    free_paths(gpa, res.paths);
    self.apply_measurement(res.total_bytes);
}

fn apply_measurement(self: *ScratchWatch, total_bytes: u64) void {
    self.last_total_bytes = total_bytes;
    if (total_bytes >= self.threshold_bytes) {
        if (!self.armed_fired) {
            self.armed_fired = true;
            const gib = @as(f64, @floatFromInt(total_bytes)) / (1024.0 * 1024.0 * 1024.0);
            const formatted = if (total_bytes >= 1024 * 1024 * 1024)
                std.fmt.bufPrint(
                    &self.warning_buf,
                    "Scratch folder .ymir/local/tmp is {d:.1} GiB. " ++
                        "Consider cleaning old temp files.",
                    .{gib},
                )
            else
                std.fmt.bufPrint(
                    &self.warning_buf,
                    "Scratch folder .ymir/local/tmp is {d} bytes (exceeds limit). " ++
                        "Consider cleaning old temp files.",
                    .{total_bytes},
                );
            if (formatted) |msg| {
                self.warning_len = @intCast(msg.len);
                self.warning_pending = true;
            } else |_| {}
        }
    } else {
        self.armed_fired = false;
    }
}

fn run_scan(self: *ScratchWatch, io: Io, paths: [][]u8) ScanResult {
    defer self.ready.set(io);
    var total: u64 = 0;
    for (paths) |project_dir| {
        total +|= measure_project_scratch(io, project_dir);
    }
    return .{ .paths = paths, .total_bytes = total };
}

/// Measures `<project_dir>/.ymir/local/tmp` recursively without following symlinks.
pub fn measure_project_scratch(io: Io, project_dir: []const u8) u64 {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const scratch_path = std.fmt.bufPrint(
        &path_buf,
        "{s}/.ymir/local/tmp",
        .{project_dir},
    ) catch return 0;
    const root = Dir.cwd().openDir(io, scratch_path, .{
        .iterate = true,
        .follow_symlinks = false,
    }) catch return 0;
    return measure_dir(io, root);
}

fn measure_dir(io: Io, root: Dir) u64 {
    var stack: [DEPTH_MAX]Dir.Iterator = undefined;
    stack[0] = root.iterateAssumeFirstIteration();
    var depth: usize = 1;
    defer for (stack[0..depth]) |*iter| iter.reader.dir.close(io);
    var bytes: u64 = 0;
    for (0..STEPS_MAX) |_| {
        const iter = &stack[depth - 1];
        const entry = (iter.next(io) catch return bytes) orelse {
            iter.reader.dir.close(io);
            depth -= 1;
            if (depth == 0) return bytes;
            continue;
        };
        const parent = iter.reader.dir;
        if (entry.kind == .directory) {
            if (depth == DEPTH_MAX) continue;
            const child = parent.openDir(io, entry.name, .{
                .iterate = true,
                .follow_symlinks = false,
            }) catch continue;
            stack[depth] = child.iterateAssumeFirstIteration();
            depth += 1;
        } else if (entry.kind == .file or entry.kind == .unknown) {
            const st = parent.statFile(io, entry.name, .{
                .follow_symlinks = false,
            }) catch continue;
            if (st.kind == .file) bytes +|= st.size;
        }
    }
    return bytes;
}

fn clone_paths(gpa: Allocator, paths: []const []const u8) Allocator.Error![][]u8 {
    const out = try gpa.alloc([]u8, paths.len);
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |p| gpa.free(p);
        gpa.free(out);
    }
    for (paths) |p| {
        out[filled] = try gpa.dupe(u8, p);
        filled += 1;
    }
    return out;
}

fn free_paths(gpa: Allocator, paths: [][]u8) void {
    for (paths) |p| gpa.free(p);
    gpa.free(paths);
}

test "scratch watch: warns once at threshold, suppresses repeats, and re-arms after drop" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const root_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root_path);
    const dirs = [_][]const u8{root_path};

    var watch: ScratchWatch = .{
        .threshold_bytes = 1024,
        .interval_ms = 1_000,
    };
    defer watch.deinit(gpa, io);

    // 1. Missing `.ymir/local/tmp` -> 0 bytes, no warning.
    watch.tick(gpa, io, 10_000, &dirs);
    watch.settle(gpa, io);
    try std.testing.expectEqual(@as(u64, 0), watch.last_total_bytes);
    try std.testing.expectEqual(@as(?[]const u8, null), watch.poll_warning(gpa, io));

    // 2. Write 1500 bytes (> 1024 threshold) in nested scratch folder.
    const nested = try tmp.dir.createDirPathOpen(io, ".ymir/local/tmp/run1", .{});
    defer nested.close(io);
    const payload: [1500]u8 = @splat('x');
    try nested.writeFile(io, .{ .sub_path = "blob.bin", .data = &payload });

    // Before interval elapses, tick is skipped.
    watch.tick(gpa, io, 10_500, &dirs);
    watch.settle(gpa, io);
    try std.testing.expectEqual(@as(?[]const u8, null), watch.poll_warning(gpa, io));

    // After interval elapses, scan detects >= threshold and emits one-shot warning.
    watch.tick(gpa, io, 11_000, &dirs);
    watch.settle(gpa, io);
    try std.testing.expectEqual(@as(u64, 1500), watch.last_total_bytes);
    const warn1 = watch.poll_warning(gpa, io) orelse return error.TestExpectedEqual;
    try std.testing.expect(std.mem.find(u8, warn1, ".ymir/local/tmp") != null);
    try std.testing.expectEqual(@as(?[]const u8, null), watch.poll_warning(gpa, io));

    // 3. Another tick while still above threshold does NOT re-emit.
    watch.tick(gpa, io, 12_000, &dirs);
    watch.settle(gpa, io);
    try std.testing.expectEqual(@as(?[]const u8, null), watch.poll_warning(gpa, io));

    // 4. Delete file so size drops below threshold -> re-arms without warning.
    try nested.deleteFile(io, "blob.bin");
    watch.tick(gpa, io, 13_000, &dirs);
    watch.settle(gpa, io);
    try std.testing.expectEqual(@as(u64, 0), watch.last_total_bytes);
    try std.testing.expectEqual(@as(?[]const u8, null), watch.poll_warning(gpa, io));

    // 5. Grow above threshold again -> warning fires once more.
    try nested.writeFile(io, .{ .sub_path = "blob2.bin", .data = &payload });
    watch.tick(gpa, io, 14_000, &dirs);
    watch.settle(gpa, io);
    try std.testing.expect(watch.poll_warning(gpa, io) != null);
    try std.testing.expectEqual(@as(?[]const u8, null), watch.poll_warning(gpa, io));
}
