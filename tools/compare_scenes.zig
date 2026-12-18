//! `zig build compare_scenes -- --baseline DIR --current DIR --out DIR`: compares two scene
//! renders of tools/render_scenes.zig (docs/design/titan-testing.md section 8.1). A DIR is the
//! folder of a `manifest.json` or the render root that holds `<os>/manifest.json`.
//!
//! It writes `report.json` (totals and one entry per image), `report.md` (the failures and
//! warnings for a person or an agent) and `<image>-diff.png` for each failing image only.
//! Exit codes: 0 pass (warnings allowed), 1 visual regression or a missing or unexpected
//! image, 2 cannot compare (missing or corrupt manifest or PNG, I/O error).

const std = @import("std");
const builtin = @import("builtin");
const png = @import("png");
const scene_manifest = @import("scene_manifest.zig");

const Manifest = scene_manifest.Manifest;

/// The bytes of one manifest or PNG file.
const FILE_BYTES_MAX = 64 * 1024 * 1024;

/// A pixel differs when one RGB channel moves by more than `channel_max`; an image fails when
/// the differing pixels are more than `max_diff_fraction` of it, and warns when it has
/// differing pixels below that fraction. Renders of one OS with the software renderer must be
/// exact (no differing pixel at all); GPU and cross-platform renders get a small tolerance.
pub const Thresholds = struct {
    same_platform_software_channel_max: u8 = 0,
    same_platform_software_max_diff_fraction: f64 = 0,
    same_platform_gpu_channel_max: u8 = 2,
    same_platform_max_diff_fraction: f64 = 0.0005,
    cross_platform_channel_max: u8 = 8,
    cross_platform_max_diff_fraction: f64 = 0.005,

    pub const Applied = struct { channel_max: u8, max_diff_fraction: f64 };

    pub fn applied(
        thresholds: Thresholds,
        baseline: *const Manifest,
        current: *const Manifest,
    ) Applied {
        if (baseline.os != current.os or baseline.arch != current.arch) return .{
            .channel_max = thresholds.cross_platform_channel_max,
            .max_diff_fraction = thresholds.cross_platform_max_diff_fraction,
        };
        const software = baseline.renderer_backend == .software and
            current.renderer_backend == .software;
        return .{
            .channel_max = if (software)
                thresholds.same_platform_software_channel_max
            else
                thresholds.same_platform_gpu_channel_max,
            .max_diff_fraction = if (software)
                thresholds.same_platform_software_max_diff_fraction
            else
                thresholds.same_platform_max_diff_fraction,
        };
    }
};

pub const ExitCode = enum(u8) { pass = 0, regression = 1, cannot_compare = 2 };

pub const Status = enum { pass, warn, fail, size_mismatch, missing, unexpected };

pub const Bbox = struct { x: u32, y: u32, width: u32, height: u32 };

pub const Entry = struct {
    file: []const u8,
    scene: []const u8,
    status: Status,
    max_channel_delta: u8 = 0,
    differing_pixels: u64 = 0,
    diff_fraction: f64 = 0,
    diff_bbox: ?Bbox = null,
    baseline_sha256: ?[]const u8 = null,
    current_sha256: ?[]const u8 = null,
    diff_file: ?[]const u8 = null,
};

pub const Totals = struct {
    images: u32 = 0,
    passed: u32 = 0,
    warned: u32 = 0,
    failed: u32 = 0,
    missing: u32 = 0,
    unexpected: u32 = 0,
};

pub const Report = struct {
    schema_version: u32 = scene_manifest.SCHEMA_VERSION,
    exit_code: u8,
    cannot_compare: ?[]const u8 = null,
    baseline_commit: ?[]const u8 = null,
    current_commit: ?[]const u8 = null,
    same_platform: bool = true,
    channel_max: u8 = 0,
    max_diff_fraction: f64 = 0,
    totals: Totals = .{},
    entries: []const Entry = &.{},
};

pub const Paths = struct { baseline: []const u8, current: []const u8, out: []const u8 };

pub const CompareError = error{
    ManifestMissing,
    ManifestCorrupt,
    SchemaMismatch,
    TooManyImages,
    ImageMissing,
    ImageCorrupt,
    ReadFailed,
    OutOfMemory,
};

/// The file that made a compare fail with a `CompareError`.
pub const Diagnostics = struct { path: []const u8 = "" };

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var baseline: ?[]const u8 = null;
    var current: ?[]const u8 = null;
    var out: ?[]const u8 = null;
    var index: usize = 1;
    while (index + 1 < args.len) : (index += 2) {
        const flag = args[index];
        const value = args[index + 1];
        if (std.mem.eql(u8, flag, "--baseline")) {
            baseline = value;
        } else if (std.mem.eql(u8, flag, "--current")) {
            current = value;
        } else if (std.mem.eql(u8, flag, "--out")) {
            out = value;
        } else break;
    }
    if (index != args.len or baseline == null or current == null or out == null) {
        std.debug.print("usage: compare_scenes --baseline DIR --current DIR --out DIR\n", .{});
        return @backingInt(ExitCode.cannot_compare);
    }
    const paths: Paths = .{ .baseline = baseline.?, .current = current.?, .out = out.? };
    const code = run(init.gpa, init.io, std.Io.Dir.cwd(), paths, .{});
    const md = try std.fs.path.join(arena, &.{ paths.out, "report.md" });
    std.debug.print("compare_scenes: exit {d}, see {s}\n", .{ @backingInt(code), md });
    return @backingInt(code);
}

/// Compares and writes the reports; every failure becomes an exit code.
pub fn run(
    gpa: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    paths: Paths,
    thresholds: Thresholds,
) ExitCode {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    dir.createDirPath(io, paths.out) catch return .cannot_compare;
    var diagnostics: Diagnostics = .{};
    const report = compare(arena, io, dir, paths, thresholds, &diagnostics) catch |err| blk: {
        const reason = std.fmt.allocPrint(arena, "{t}: {s}", .{ err, diagnostics.path }) catch
            return .cannot_compare;
        break :blk Report{
            .exit_code = @backingInt(ExitCode.cannot_compare),
            .cannot_compare = reason,
        };
    };
    write_reports(arena, io, dir, paths.out, &report) catch return .cannot_compare;
    return @fromBackingInt(@intCast(report.exit_code));
}

fn compare(
    arena: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    paths: Paths,
    thresholds: Thresholds,
    diagnostics: *Diagnostics,
) CompareError!Report {
    const baseline_root = try manifest_dir(arena, io, dir, paths.baseline, diagnostics);
    const current_root = try manifest_dir(arena, io, dir, paths.current, diagnostics);
    const baseline = try load_manifest(arena, io, dir, baseline_root, diagnostics);
    const current = try load_manifest(arena, io, dir, current_root, diagnostics);
    const applied = thresholds.applied(&baseline, &current);
    var entries: std.ArrayList(Entry) = .empty;
    try entries.ensureTotalCapacity(arena, baseline.images.len + current.images.len);
    var totals: Totals = .{};
    for (baseline.images) |expected| {
        const found = find_image(current.images, expected.file);
        var entry: Entry = .{
            .file = expected.file,
            .scene = expected.scene,
            .status = .missing,
            .baseline_sha256 = expected.sha256,
        };
        if (found) |actual| {
            entry.current_sha256 = actual.sha256;
            entry = try compare_image(arena, io, dir, .{
                .baseline_root = baseline_root,
                .current_root = current_root,
                .out = paths.out,
                .applied = applied,
            }, entry, diagnostics);
        }
        entries.appendAssumeCapacity(entry);
    }
    for (current.images) |actual| {
        if (find_image(baseline.images, actual.file) != null) continue;
        entries.appendAssumeCapacity(.{
            .file = actual.file,
            .scene = actual.scene,
            .status = .unexpected,
            .current_sha256 = actual.sha256,
        });
    }
    for (entries.items) |entry| {
        totals.images += 1;
        switch (entry.status) {
            .pass => totals.passed += 1,
            .warn => totals.warned += 1,
            .fail, .size_mismatch => totals.failed += 1,
            .missing => totals.missing += 1,
            .unexpected => totals.unexpected += 1,
        }
    }
    const regression = totals.failed + totals.missing + totals.unexpected != 0;
    return .{
        .exit_code = @backingInt(if (regression) ExitCode.regression else ExitCode.pass),
        .baseline_commit = baseline.git_commit,
        .current_commit = current.git_commit,
        .same_platform = baseline.os == current.os and baseline.arch == current.arch,
        .channel_max = applied.channel_max,
        .max_diff_fraction = applied.max_diff_fraction,
        .totals = totals,
        .entries = entries.items,
    };
}

fn find_image(images: []const scene_manifest.Image, file: []const u8) ?scene_manifest.Image {
    for (images) |image| {
        if (std.mem.eql(u8, image.file, file)) return image;
    }
    return null;
}

/// `root` when it holds the manifest, else `root/<host os>`.
fn manifest_dir(
    arena: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    root: []const u8,
    diagnostics: *Diagnostics,
) CompareError![]const u8 {
    const direct = try std.fs.path.join(arena, &.{ root, scene_manifest.FILE_NAME });
    if (dir.access(io, direct, .{})) |_| return root else |_| {}
    const nested = try std.fs.path.join(arena, &.{ root, @tagName(builtin.os.tag) });
    const nested_file = try std.fs.path.join(arena, &.{ nested, scene_manifest.FILE_NAME });
    dir.access(io, nested_file, .{}) catch {
        diagnostics.path = direct;
        return error.ManifestMissing;
    };
    return nested;
}

fn load_manifest(
    arena: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    root: []const u8,
    diagnostics: *Diagnostics,
) CompareError!Manifest {
    const path = try std.fs.path.join(arena, &.{ root, scene_manifest.FILE_NAME });
    diagnostics.path = path;
    const bytes = dir.readFileAlloc(io, path, arena, .limited(FILE_BYTES_MAX)) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.FileNotFound => return error.ManifestMissing,
            else => return error.ReadFailed,
        };
    const manifest = std.json.parseFromSliceLeaky(Manifest, arena, bytes, .{
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.ManifestCorrupt,
    };
    if (manifest.schema_version != scene_manifest.SCHEMA_VERSION) return error.SchemaMismatch;
    if (manifest.images.len > scene_manifest.IMAGES_MAX) return error.TooManyImages;
    return manifest;
}

const ImageContext = struct {
    baseline_root: []const u8,
    current_root: []const u8,
    out: []const u8,
    applied: Thresholds.Applied,
};

fn read_image_file(
    arena: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    root: []const u8,
    file: []const u8,
    diagnostics: *Diagnostics,
) CompareError![]const u8 {
    const path = try std.fs.path.join(arena, &.{ root, file });
    diagnostics.path = path;
    return dir.readFileAlloc(io, path, arena, .limited(FILE_BYTES_MAX)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound => return error.ImageMissing,
        else => return error.ReadFailed,
    };
}

fn decode(
    arena: std.mem.Allocator,
    bytes: []const u8,
    path: []const u8,
    diagnostics: *Diagnostics,
) CompareError!png.Image {
    return png.decode(arena, bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            diagnostics.path = path;
            return error.ImageCorrupt;
        },
    };
}

fn compare_image(
    arena: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    context: ImageContext,
    entry_in: Entry,
    diagnostics: *Diagnostics,
) CompareError!Entry {
    var entry = entry_in;
    const file = entry.file;
    const baseline_root = context.baseline_root;
    const current_root = context.current_root;
    const baseline_bytes = try read_image_file(arena, io, dir, baseline_root, file, diagnostics);
    const current_bytes = try read_image_file(arena, io, dir, current_root, file, diagnostics);
    const baseline_sha = scene_manifest.sha256_hex(baseline_bytes);
    const current_sha = scene_manifest.sha256_hex(current_bytes);
    entry.baseline_sha256 = try arena.dupe(u8, &baseline_sha);
    entry.current_sha256 = try arena.dupe(u8, &current_sha);
    if (std.mem.eql(u8, &baseline_sha, &current_sha)) {
        entry.status = .pass;
        return entry;
    }
    const baseline_path = try std.fs.path.join(arena, &.{ context.baseline_root, file });
    const current_path = try std.fs.path.join(arena, &.{ context.current_root, file });
    const baseline = try decode(arena, baseline_bytes, baseline_path, diagnostics);
    const current = try decode(arena, current_bytes, current_path, diagnostics);
    if (baseline.width != current.width or baseline.height != current.height) {
        entry.status = .size_mismatch;
        return entry;
    }
    const measure = measure_diff(baseline, current, context.applied.channel_max);
    entry.max_channel_delta = measure.max_channel_delta;
    entry.differing_pixels = measure.differing_pixels;
    const total = @as(u64, current.width) * current.height;
    entry.diff_fraction = if (total == 0)
        0
    else
        @as(f64, @floatFromInt(measure.differing_pixels)) / @as(f64, @floatFromInt(total));
    entry.diff_bbox = measure.bbox;
    if (measure.differing_pixels == 0) {
        entry.status = .pass;
    } else if (entry.diff_fraction <= context.applied.max_diff_fraction) {
        entry.status = .warn;
    } else {
        entry.status = .fail;
        const stem = std.fs.path.stem(file);
        const diff_name = try std.fmt.allocPrint(arena, "{s}-diff.png", .{stem});
        const diff_path = try std.fs.path.join(arena, &.{ context.out, diff_name });
        diagnostics.path = diff_path;
        write_diff(arena, io, dir, diff_path, baseline, current, context.applied.channel_max) catch
            return error.ReadFailed;
        entry.diff_file = diff_name;
    }
    return entry;
}

const Measure = struct { max_channel_delta: u8, differing_pixels: u64, bbox: ?Bbox };

fn pixel_delta(a: []const u8, b: []const u8) u8 {
    var delta: u8 = 0;
    for (a[0..3], b[0..3]) |x, y| delta = @max(delta, if (x > y) x - y else y - x);
    return delta;
}

fn measure_diff(baseline: png.Image, current: png.Image, channel_max: u8) Measure {
    std.debug.assert(baseline.pixels.len == current.pixels.len);
    var result: Measure = .{ .max_channel_delta = 0, .differing_pixels = 0, .bbox = null };
    var min_x: u32 = std.math.maxInt(u32);
    var min_y: u32 = std.math.maxInt(u32);
    var max_x: u32 = 0;
    var max_y: u32 = 0;
    for (0..current.height) |row| {
        for (0..current.width) |column| {
            const offset = (row * current.width + column) * 4;
            const delta = pixel_delta(
                baseline.pixels[offset..][0..4],
                current.pixels[offset..][0..4],
            );
            result.max_channel_delta = @max(result.max_channel_delta, delta);
            if (delta <= channel_max) continue;
            result.differing_pixels += 1;
            const x: u32 = @intCast(column);
            const y: u32 = @intCast(row);
            min_x = @min(min_x, x);
            min_y = @min(min_y, y);
            max_x = @max(max_x, x);
            max_y = @max(max_y, y);
        }
    }
    if (result.differing_pixels != 0) result.bbox = .{
        .x = min_x,
        .y = min_y,
        .width = max_x - min_x + 1,
        .height = max_y - min_y + 1,
    };
    return result;
}

/// The current image dimmed to a quarter of its gray, with each differing pixel in red.
fn write_diff(
    arena: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    path: []const u8,
    baseline: png.Image,
    current: png.Image,
    channel_max: u8,
) !void {
    var diff: png.Image = try .init(arena, current.width, current.height);
    var offset: usize = 0;
    while (offset < current.pixels.len) : (offset += 4) {
        const source = current.pixels[offset..][0..4];
        const target = diff.pixels[offset..][0..4];
        if (pixel_delta(baseline.pixels[offset..][0..4], source) > channel_max) {
            target.* = .{ 255, 0, 0, 255 };
        } else {
            const sum = @as(u32, source[0]) + source[1] + source[2];
            const gray: u8 = @intCast(@divFloor(sum, 12));
            target.* = .{ gray, gray, gray, 255 };
        }
    }
    var bytes: std.Io.Writer.Allocating = .init(arena);
    try png.encode(arena, diff, &bytes.writer);
    try dir.writeFile(io, .{ .sub_path = path, .data = bytes.written() });
}

fn write_reports(
    arena: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    out: []const u8,
    report: *const Report,
) !void {
    var json: std.Io.Writer.Allocating = .init(arena);
    try std.json.Stringify.value(report.*, .{ .whitespace = .indent_2 }, &json.writer);
    try json.writer.writeByte('\n');
    const json_path = try std.fs.path.join(arena, &.{ out, "report.json" });
    try dir.writeFile(io, .{ .sub_path = json_path, .data = json.written() });
    var md: std.Io.Writer.Allocating = .init(arena);
    try write_markdown(report, &md.writer);
    const md_path = try std.fs.path.join(arena, &.{ out, "report.md" });
    try dir.writeFile(io, .{ .sub_path = md_path, .data = md.written() });
}

fn write_markdown(report: *const Report, w: *std.Io.Writer) std.Io.Writer.Error!void {
    const code: ExitCode = @fromBackingInt(@as(u8, @intCast(report.exit_code)));
    const verdict: []const u8 = switch (code) {
        .pass => "PASS",
        .regression => "FAIL",
        .cannot_compare => "CANNOT COMPARE",
    };
    try w.print("# Scene compare: {s} (exit {d})\n\n", .{ verdict, report.exit_code });
    if (report.cannot_compare) |reason| {
        try w.print("Cannot compare: `{s}`.\n", .{reason});
        return;
    }
    const totals = report.totals;
    try w.print(
        "- baseline `{s}`, current `{s}`, {s} platform\n" ++
            "- thresholds: channel_max={d}, max_diff_fraction={d}\n" ++
            "- {d} images: {d} pass, {d} warn, {d} fail, {d} missing, {d} unexpected\n",
        .{
            report.baseline_commit orelse "-",
            report.current_commit orelse "-",
            if (report.same_platform) "same" else "cross",
            report.channel_max,
            report.max_diff_fraction,
            totals.images,
            totals.passed,
            totals.warned,
            totals.failed,
            totals.missing,
            totals.unexpected,
        },
    );
    const sections = [_]struct { title: []const u8, statuses: []const Status }{
        .{ .title = "Failures", .statuses = &.{ .fail, .size_mismatch, .missing, .unexpected } },
        .{ .title = "Warnings", .statuses = &.{.warn} },
    };
    for (sections) |section| {
        var header_written = false;
        for (report.entries) |entry| {
            if (std.mem.findScalar(Status, section.statuses, entry.status) == null) continue;
            if (!header_written) {
                try w.print("\n## {s}\n\n", .{section.title});
                header_written = true;
            }
            try w.print("- `{s}` ({s}): {t}", .{ entry.file, entry.scene, entry.status });
            if (entry.differing_pixels != 0) {
                try w.print(", {d} px differ ({d:.4}%), max channel delta {d}", .{
                    entry.differing_pixels,
                    entry.diff_fraction * 100.0,
                    entry.max_channel_delta,
                });
            }
            if (entry.diff_bbox) |bbox| {
                try w.print(", bbox {d},{d} {d}x{d}", .{ bbox.x, bbox.y, bbox.width, bbox.height });
            }
            if (entry.diff_file) |diff_file| try w.print(", diff `{s}`", .{diff_file});
            try w.writeByte('\n');
        }
    }
}

test {
    _ = scene_manifest;
}

const TestScene = struct {
    tmp: std.testing.TmpDir,

    fn init() TestScene {
        return .{ .tmp = std.testing.tmpDir(.{}) };
    }

    fn deinit(scene: *TestScene) void {
        scene.tmp.cleanup();
    }

    /// Writes `<root>/scene@1x-default-dark.png` (4x4 of `color`) and its manifest.
    fn write(scene: *TestScene, root: []const u8, color: [4]u8) !void {
        return scene.write_image(root, 4, color, null);
    }

    /// Writes a `side`x`side` image of `color` (pixel 0 is `first` when set) and its manifest.
    fn write_image(
        scene: *TestScene,
        root: []const u8,
        side: u32,
        color: [4]u8,
        first: ?[4]u8,
    ) !void {
        const gpa = std.testing.allocator;
        const io = std.testing.io;
        const dir = scene.tmp.dir;
        try dir.createDirPath(io, root);
        var image: png.Image = try .init(gpa, side, side);
        defer image.deinit(gpa);
        var offset: usize = 0;
        while (offset < image.pixels.len) : (offset += 4) image.pixels[offset..][0..4].* = color;
        if (first) |pixel| image.pixels[0..4].* = pixel;
        var bytes: std.Io.Writer.Allocating = .init(gpa);
        defer bytes.deinit();
        try png.encode(gpa, image, &bytes.writer);
        var path_buffer: [256]u8 = undefined;
        const file = "scene@1x-default-dark.png";
        const png_path = try std.fmt.bufPrint(&path_buffer, "{s}/{s}", .{ root, file });
        try dir.writeFile(io, .{ .sub_path = png_path, .data = bytes.written() });
        const images = [_]scene_manifest.Image{.{
            .file = file,
            .scene = "scene",
            .theme = "default",
            .mode = .dark,
            .scale = 1,
            .width = side,
            .height = side,
            .sha256 = &scene_manifest.sha256_hex(bytes.written()),
        }};
        const manifest: Manifest = .{
            .schema_version = scene_manifest.SCHEMA_VERSION,
            .os = builtin.os.tag,
            .arch = builtin.cpu.arch,
            .renderer_backend = .software,
            .git_commit = "test",
            .images = &images,
        };
        var json: std.Io.Writer.Allocating = .init(gpa);
        defer json.deinit();
        try std.json.Stringify.value(manifest, .{}, &json.writer);
        const manifest_path = try std.fmt.bufPrint(&path_buffer, "{s}/manifest.json", .{root});
        try dir.writeFile(io, .{ .sub_path = manifest_path, .data = json.written() });
    }

    fn read(scene: *TestScene, path: []const u8) ![]u8 {
        return scene.tmp.dir.readFileAlloc(
            std.testing.io,
            path,
            std.testing.allocator,
            .limited(1 << 20),
        );
    }

    fn exists(scene: *TestScene, path: []const u8) bool {
        scene.tmp.dir.access(std.testing.io, path, .{}) catch return false;
        return true;
    }
};

const TEST_PATHS: Paths = .{ .baseline = "base", .current = "cur", .out = "out" };

test "compare_scenes: equal renders exit 0 and write no diff image" {
    var scene: TestScene = .init();
    defer scene.deinit();
    try scene.write("base", .{ 10, 20, 30, 255 });
    try scene.write("cur", .{ 10, 20, 30, 255 });
    const code = run(std.testing.allocator, std.testing.io, scene.tmp.dir, TEST_PATHS, .{});
    try std.testing.expectEqual(ExitCode.pass, code);
    try std.testing.expect(!scene.exists("out/scene@1x-default-dark-diff.png"));
    const md = try scene.read("out/report.md");
    defer std.testing.allocator.free(md);
    try std.testing.expect(std.mem.startsWith(u8, md, "# Scene compare: PASS (exit 0)\n"));
    const json = try scene.read("out/report.json");
    defer std.testing.allocator.free(json);
    const parsed = try std.json.parseFromSlice(Report, std.testing.allocator, json, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(1, parsed.value.totals.passed);
}

test "compare_scenes: a pixel diff exits 1 with a diff image and a markdown failure" {
    var scene: TestScene = .init();
    defer scene.deinit();
    try scene.write("base", .{ 10, 20, 30, 255 });
    try scene.write("cur", .{ 10, 21, 30, 255 });
    const code = run(std.testing.allocator, std.testing.io, scene.tmp.dir, TEST_PATHS, .{});
    try std.testing.expectEqual(ExitCode.regression, code);
    try std.testing.expect(scene.exists("out/scene@1x-default-dark-diff.png"));
    const md = try scene.read("out/report.md");
    defer std.testing.allocator.free(md);
    try std.testing.expect(std.mem.startsWith(u8, md, "# Scene compare: FAIL (exit 1)\n"));
    try std.testing.expect(std.mem.find(u8, md, "## Failures\n\n- `scene@1x-default-dark.png` " ++
        "(scene): fail, 16 px differ (100.0000%), max channel delta 1, bbox 0,0 4x4, " ++
        "diff `scene@1x-default-dark-diff.png`\n") != null);
}
test "compare_scenes: one changed pixel of a large software render fails" {
    var scene: TestScene = .init();
    defer scene.deinit();
    // 48x48 = 2304 px: one pixel is below the GPU fraction, but software renders must be exact.
    try scene.write_image("base", 48, .{ 10, 20, 30, 255 }, null);
    try scene.write_image("cur", 48, .{ 10, 20, 30, 255 }, .{ 11, 20, 30, 255 });
    const code = run(std.testing.allocator, std.testing.io, scene.tmp.dir, TEST_PATHS, .{});
    try std.testing.expectEqual(ExitCode.regression, code);
    try std.testing.expect(scene.exists("out/scene@1x-default-dark-diff.png"));
}

test "compare_scenes: a missing or corrupt manifest exits 2" {
    var scene: TestScene = .init();
    defer scene.deinit();
    try scene.write("base", .{ 0, 0, 0, 255 });
    try std.testing.expectEqual(
        ExitCode.cannot_compare,
        run(std.testing.allocator, std.testing.io, scene.tmp.dir, TEST_PATHS, .{}),
    );
    const md = try scene.read("out/report.md");
    defer std.testing.allocator.free(md);
    const expected = "# Scene compare: CANNOT COMPARE (exit 2)\n";
    try std.testing.expect(std.mem.startsWith(u8, md, expected));
    try scene.write("cur", .{ 0, 0, 0, 255 });
    try scene.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "cur/manifest.json", .data = "{" });
    try std.testing.expectEqual(
        ExitCode.cannot_compare,
        run(std.testing.allocator, std.testing.io, scene.tmp.dir, TEST_PATHS, .{}),
    );
}

test "compare_scenes: a corrupt PNG exits 2 and an extra scene exits 1" {
    var scene: TestScene = .init();
    defer scene.deinit();
    try scene.write("base", .{ 0, 0, 0, 255 });
    try scene.write("cur", .{ 0, 0, 0, 255 });
    try scene.tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "cur/scene@1x-default-dark.png",
        .data = "not a png",
    });
    try std.testing.expectEqual(
        ExitCode.cannot_compare,
        run(std.testing.allocator, std.testing.io, scene.tmp.dir, TEST_PATHS, .{}),
    );
    try scene.tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "base/manifest.json",
        .data = "{\"schema_version\":1,\"os\":\"" ++ @tagName(builtin.os.tag) ++ "\",\"arch\":\"" ++
            @tagName(builtin.cpu.arch) ++ "\",\"renderer_backend\":\"software\"," ++
            "\"git_commit\":\"x\",\"images\":[]}",
    });
    try std.testing.expectEqual(
        ExitCode.regression,
        run(std.testing.allocator, std.testing.io, scene.tmp.dir, TEST_PATHS, .{}),
    );
}
