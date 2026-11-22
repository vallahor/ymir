//! Plot corresponding draw commands, not layout boxes guessed from text.
const std = @import("std");
const png = @import("png");
const paint = @import("generate.zig");
const Image = png.Image;
const Dir = std.Io.Dir;
const Allocator = std.mem.Allocator;
const ROOT = "docs/parity/visual/";
const OUTPUT = ROOT ++ "comparisons/regions";
const TIMELINE_OUTPUT = ROOT ++ "comparisons/timeline-9ccb58b";
const Pin = struct {
    revision: []const u8,
    frame_hash: []const u8,
    trace_hash: []const u8,
    replay_hash: []const u8,
    static_hash: []const u8,
};
const Anchor = struct { name: []const u8, draw: u16, trace: []const u16 };
const Region = struct { name: []const u8, window: [4]u32, anchors: []const Anchor };
const Spec = struct {
    reference_hash: []const u8,
    draw_hash: []const u8,
    pins: []const Pin,
    regions: []const Region,
};
const Rect = [4]f32;
const Color = [4]u8;
const EXPECTED: Color = .{ 88, 220, 222, 255 };
const ACTUAL: Color = .{ 255, 177, 86, 255 };
const INK: Color = .{ 221, 231, 243, 255 };
const PX = 48;
const PY = 56;

fn pinned_bytes(
    gpa: Allocator,
    io: std.Io,
    path: []const u8,
    hash: []const u8,
    limit: usize,
) ![]u8 {
    const bytes = try Dir.cwd().readFileAlloc(io, path, gpa, .limited(limit));
    errdefer gpa.free(bytes);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    var expected: [32]u8 = undefined;
    if (hash.len != 64) return error.BadHashLength;
    _ = try std.fmt.hexToBytes(&expected, hash);
    if (!std.mem.eql(u8, &digest, &expected)) return error.SourceChanged;
    return bytes;
}
fn frame(gpa: Allocator, io: std.Io, path: []const u8, hash: []const u8) !Image {
    const bytes = try pinned_bytes(gpa, io, path, hash, png.FILE_BYTES_MAX);
    defer gpa.free(bytes);
    var image = try png.decode(gpa, bytes);
    errdefer image.deinit(gpa);
    if (image.width != 2800 or image.height != 1800) return error.BadDimensions;
    return image;
}
fn crop(gpa: Allocator, full: Image, window: [4]u32) !Image {
    const x, const y, const w, const h = window;
    var image = try Image.init(gpa, w * 2, h * 2);
    for (0..image.height) |j| {
        const n = image.width * 4;
        const start = ((2 * y + j) * full.width + 2 * x) * 4;
        @memcpy(image.pixels[n * j ..][0..n], full.pixels[start..][0..n]);
    }
    return image;
}
fn pair(gpa: Allocator, left: Image, right: Image) !Image {
    const image = try Image.init(gpa, left.width * 2, left.height);
    const n = left.width * 4;
    for (0..left.height) |i| {
        const row = image.pixels[i * 2 * n ..][0 .. 2 * n];
        @memcpy(row[0..n], left.pixels[i * n ..][0..n]);
        @memcpy(row[n..], right.pixels[i * n ..][0..n]);
    }
    return image;
}

const Side = enum { draw, trace };
fn source_line(bytes: []const u8, number: u16) ![]const u8 {
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    for (1..number) |_| _ = lines.next() orelse return error.MissingLine;
    return lines.next() orelse error.MissingLine;
}
fn read_rect(line: []const u8, side: Side) !Rect {
    var fields = std.mem.tokenizeScalar(u8, line, ' ');
    var r: Rect = undefined;
    switch (side) {
        .draw => for (&r) |*v| {
            v.* = try std.fmt.parseFloat(f32, fields.next() orelse return error.ShortRecord);
        },
        .trace => {
            const kind = fields.next() orelse return error.ShortRecord;
            if (!std.mem.eql(u8, kind, "text") and !std.mem.eql(u8, kind, "rectangle"))
                return error.NotDrawCommand;
            const point = std.mem.cutScalar(
                u8,
                fields.next() orelse return error.ShortRecord,
                ',',
            ) orelse return error.BadPoint;
            const size = std.mem.cutScalar(
                u8,
                fields.next() orelse return error.ShortRecord,
                'x',
            ) orelse return error.BadSize;
            r = .{
                try std.fmt.parseFloat(f32, point[0]),
                try std.fmt.parseFloat(f32, point[1]),
                try std.fmt.parseFloat(f32, size[0]),
                try std.fmt.parseFloat(f32, size[1]),
            };
        },
    }
    return r;
}
fn outline(image: Image, win: [4]u32, rect: Rect, side: Side) !void {
    const x: i32 = @intFromFloat(@round(rect[0] * 2));
    const y: i32 = @intFromFloat(@round(rect[1] * 2));
    const right: i32 = @intFromFloat(@round((rect[0] + rect[2]) * 2));
    const bottom: i32 = @intFromFloat(@round((rect[1] + rect[3]) * 2));
    const ox: i32 = @intCast(win[0] * 2);
    const oy: i32 = @intCast(win[1] * 2);
    if (x < ox or y < oy or right > ox + @as(i32, @intCast(win[2] * 2)) or
        bottom > oy + @as(i32, @intCast(win[3] * 2)))
        return error.OutsideCrop;
    const l: u32 = @intCast(x - ox + PX);
    const t: u32 = @intCast(y - oy + PY);
    const r: u32 = @intCast(right - ox + PX);
    const b: u32 = @intCast(bottom - oy + PY);
    const color = if (side == .draw) EXPECTED else ACTUAL;
    for (l..r) |i| if (side == .draw or (i - l) / 6 % 2 == 0) {
        paint.block(image, @intCast(i), t, 1, 2, color);
        paint.block(image, @intCast(i), b - 2, 1, 2, color);
    };
    for (t..b) |j| if (side == .draw or (j - t) / 6 % 2 == 0) {
        paint.block(image, l, @intCast(j), 2, 1, color);
        paint.block(image, r - 2, @intCast(j), 2, 1, color);
    };
}
fn diagram(
    gpa: Allocator,
    region: Region,
    pin_index: usize,
    sha: []const u8,
    draw: []const u8,
    trace: []const u8,
    evidence: *std.Io.Writer,
) !Image {
    const win = region.window;
    const w = win[2] * 2;
    const h = win[3] * 2;
    const base = PY + h + 16;
    const image = try Image.init(
        gpa,
        @max(670, PX + w + 24),
        base + 45 + @as(u32, @intCast(region.anchors.len)) * 17,
    );
    errdefer {
        var owned = image;
        owned.deinit(gpa);
    }
    paint.block(image, 0, 0, image.width, image.height, .{ 24, 30, 41, 255 });
    paint.label(image, PX, 8, region.name, INK);
    paint.label(image, PX + 170, 8, sha, INK);
    var buf: [48]u8 = undefined;
    for (0..w + 1) |i| {
        const x = win[0] + i / 2;
        if (i % 2 != 0 or x % 100 != 0) continue;
        const pos: u32 = @intCast(PX + i);
        paint.block(image, pos, PY, 1, h, .{ 62, 74, 90, 255 });
        paint.label(image, pos - 10, PY - 18, try std.mem.print(&buf, "{d}", .{x}), INK);
    }
    for (0..h + 1) |i| {
        const y = win[1] + i / 2;
        if (i % 2 != 0 or y % 50 != 0) continue;
        const pos: u32 = @intCast(PY + i);
        paint.block(image, PX, pos, w, 1, .{ 62, 74, 90, 255 });
        paint.label(image, 5, pos - 5, try std.mem.print(&buf, "{d}", .{y}), INK);
    }
    paint.label(image, PX, base, "LANDMARK", INK);
    for ([_]Side{ .draw, .trace }, 0..) |side, k| {
        const col = @as(u32, @intCast(k)) * 175 + 315;
        const color = if (side == .draw) EXPECTED else ACTUAL;
        paint.label(
            image,
            col,
            base,
            if (side == .draw) "SOLID DRAW LINE" else "DASH TRACE LINE",
            color,
        );
        for (region.anchors, 0..) |anchor, i| {
            const y = base + 21 + @as(u32, @intCast(i)) * 17;
            if (side == .draw) paint.label(image, PX, y, anchor.name, INK);
            const number = if (side == .draw) anchor.draw else anchor.trace[pin_index];
            if (number == 0) {
                paint.label(image, col, y, "NO BOUND", color);
                try evidence.print(
                    "{s}\t{s}\t{t}\t-\tNO BOUND\n",
                    .{ region.name, anchor.name, side },
                );
            } else {
                const line = try source_line(if (side == .draw) draw else trace, number);
                try outline(image, win, try read_rect(line, side), side);
                paint.label(image, col, y, try std.mem.print(&buf, "{d}", .{number}), color);
                try evidence.print(
                    "{s}\t{s}\t{t}\t{d}\t{s}\n",
                    .{ region.name, anchor.name, side, number, line },
                );
            }
        }
    }
    return image;
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const timeline = args.len > 1 and std.mem.eql(u8, args[1], "timeline");
    const output = if (timeline) TIMELINE_OUTPUT else OUTPUT;
    const roots = args[if (timeline) @as(usize, 2) else 1..];
    if (roots.len != 0 and roots.len != 2) return error.ExpectedOptionalMatchedAndCandidateRoots;
    const gpa = init.gpa;
    const io = init.io;
    const cwd = Dir.cwd();
    const bytes = try cwd.readFileAlloc(
        io,
        try std.fs.path.join(arena, &.{ output, "anchors.json" }),
        arena,
        .limited(128 << 10),
    );
    const spec = try std.json.parseFromSliceLeaky(Spec, arena, bytes, .{});
    if (timeline) {
        if (spec.pins.len != 1 or spec.regions.len != 4 or
            !std.mem.eql(u8, spec.pins[0].revision, "9ccb58b")) return error.WrongTimelineManifest;
    } else if (spec.pins.len != 4 or spec.regions.len != 6) return error.WrongRegionManifest;
    for (spec.regions) |region| for (region.anchors) |anchor| {
        if (anchor.trace.len != spec.pins.len) return error.WrongAnchorCount;
    };
    var out = try cwd.openDir(io, output, .{});
    defer out.close(io);
    var sums: std.Io.Writer.Allocating = .init(arena);
    const draw = try pinned_bytes(arena, io, ROOT ++ "reference/draw.txt", spec.draw_hash, 1 << 20);
    var reference = try frame(gpa, io, ROOT ++ "reference/scene.png", spec.reference_hash);
    defer reference.deinit(gpa);
    for (spec.pins, 0..) |pin, i| {
        const external = roots.len == 2 and (timeline or i == 1 or i == 2);
        const matched = if (external) roots[0] else ROOT ++ "matched";
        const trace = try pinned_bytes(
            arena,
            io,
            try std.fs.path.join(arena, &.{ matched, pin.revision, "trace.txt" }),
            pin.trace_hash,
            1 << 20,
        );
        var actual = try frame(
            gpa,
            io,
            try std.fs.path.join(arena, &.{ matched, pin.revision, "frame.png" }),
            pin.frame_hash,
        );
        defer actual.deinit(gpa);
        const candidates = if (external) roots[1] else ROOT ++ "candidates";
        var replay = try frame(
            gpa,
            io,
            try std.fs.path.join(arena, &.{ candidates, pin.revision, "frame.png" }),
            pin.replay_hash,
        );
        defer replay.deinit(gpa);
        var snapshot = try frame(
            gpa,
            io,
            try std.fs.path.join(arena, &.{ candidates, pin.revision, "snapshot.png" }),
            pin.static_hash,
        );
        defer snapshot.deinit(gpa);
        var evidence: std.Io.Writer.Allocating = .init(arena);
        try evidence.writer.writeAll(
            "region\tlandmark\tsource\tline\tverbatim draw command (logical points)\n",
        );
        for (spec.regions) |region| {
            const dir = try arena.print("{s}/{s}", .{ region.name, pin.revision });
            try out.createDirPath(io, dir);
            var left = try crop(gpa, reference, region.window);
            defer left.deinit(gpa);
            if (i == 0) try paint.save(
                gpa,
                io,
                out,
                try arena.print("{s}/reference.png", .{region.name}),
                left,
                &sums.writer,
            );
            var right = try crop(gpa, actual, region.window);
            defer right.deinit(gpa);
            var both = try pair(gpa, left, right);
            defer both.deinit(gpa);
            var geometry = try diagram(gpa, region, i, pin.revision, draw, trace, &evidence.writer);
            defer geometry.deinit(gpa);
            var replay_crop = try crop(gpa, replay, region.window);
            defer replay_crop.deinit(gpa);
            var static_crop = try crop(gpa, snapshot, region.window);
            defer static_crop.deinit(gpa);
            inline for (.{ right, both, geometry, replay_crop, static_crop }, .{
                "crop", "pair", "geometry", "replay", "static",
            }) |image, name| {
                try paint.save(
                    gpa,
                    io,
                    out,
                    try arena.print("{s}/{s}.png", .{ dir, name }),
                    image,
                    &sums.writer,
                );
            }
        }
        const name = try arena.print("{s}.tsv", .{pin.revision});
        try out.writeFile(io, .{ .sub_path = name, .data = evidence.written() });
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(evidence.written(), &digest, .{});
        try sums.writer.print("{x}  {s}\n", .{ &digest, name });
    }
    try out.writeFile(io, .{ .sub_path = "SHA256SUMS", .data = sums.written() });
}
