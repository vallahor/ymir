//! Read frozen frame artifacts. Write only into the comparison directory.
const std = @import("std");
const png = @import("png");
const Image = png.Image;
const Dir = std.Io.Dir;
const Allocator = std.mem.Allocator;
const OUTPUT = "docs/parity/visual/comparisons";
const REVISIONS = [_][]const u8{ "48da5c6", "6d74454", "07cebf8", "92cb75c", "7ad3d3e", "1921157" };
const LEFT = 230;
const TOP = 600;
const WIDTH = (900 - LEFT) * 2;
const HEIGHT = (900 - TOP) * 2;
const Rect = struct { x: f32, y: f32, width: f32, height: f32 };
const Boxes = struct {
    prompt_card: ?Rect,
    prompt: ?Rect,
    composer_footer: ?Rect,
    attach: ?Rect,
    model: ?Rect,
    access: ?Rect,
    mic: ?Rect,
    send: ?Rect,
    menu: ?Rect,
    menu_selected: ?Rect,
};

// The row label and chip text offsets pin the edges that depend on the font.
const EXPECTED = [_][4]f32{
    .{ 268, 790, 580, 96 }, .{ 274, 794, 568, 56 }, .{ 268, 850, 580, 36 },
    .{ 276, 850, 28, 28 },  .{ 309, 850, 135, 28 }, .{ 662, 850, 110, 28 },
    .{ 773, 850, 28, 28 },  .{ 812, 850, 28, 28 },  .{ 281, 707, 560, 86 },
    .{ 285, 711, 552, 26 },
};
const NAMES = [_][]const u8{
    "CARD",
    "EDITOR HIT",
    "FOOTER",
    "ATTACH",
    "MODEL",
    "ACCESS",
    "MIC",
    "SEND",
    "POPUP",
    "SELECTED ROW",
};

fn load_crop(gpa: Allocator, io: std.Io, path: []const u8, pinned: ?[32]u8) !Image {
    const bytes = try Dir.cwd().readFileAlloc(io, path, gpa, .limited(png.FILE_BYTES_MAX));
    defer gpa.free(bytes);
    if (pinned) |expected| {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
        if (!std.mem.eql(u8, &expected, &digest)) return error.WrongReferenceFrame;
    }
    var full = try png.decode(gpa, bytes);
    defer full.deinit(gpa);
    if (full.width != 2800 or full.height != 1800) return error.WrongFrameDimensions;
    const crop = try Image.init(gpa, WIDTH, HEIGHT);
    for (0..HEIGHT) |y| {
        const start = ((TOP * 2 + y) * full.width + LEFT * 2) * 4;
        @memcpy(
            crop.pixels[y * WIDTH * 4 ..][0 .. WIDTH * 4],
            full.pixels[start..][0 .. WIDTH * 4],
        );
    }
    return crop;
}

pub fn save(
    gpa: Allocator,
    io: std.Io,
    out: Dir,
    name: []const u8,
    image: Image,
    sums: *std.Io.Writer,
) !void {
    var file: std.Io.Writer.Allocating = .init(gpa);
    defer file.deinit();
    try png.encode(gpa, image, &file.writer);
    try out.writeFile(io, .{ .sub_path = name, .data = file.written() });
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(file.written(), &digest, .{});
    try sums.print("{x}  {s}\n", .{ &digest, name });
}

fn pair(gpa: Allocator, left: Image, right: Image) !Image {
    const result = try Image.init(gpa, WIDTH * 2, HEIGHT);
    for (0..HEIGHT) |y| {
        const start = y * WIDTH * 4;
        const row = result.pixels[start * 2 ..][0 .. WIDTH * 8];
        @memcpy(row[0 .. WIDTH * 4], left.pixels[start..][0 .. WIDTH * 4]);
        @memcpy(row[WIDTH * 4 ..], right.pixels[start..][0 .. WIDTH * 4]);
    }
    return result;
}

const Color = [4]u8;
const PAPER: Color = .{ 24, 30, 41, 255 };
const GRID: Color = .{ 62, 74, 90, 255 };
const LABEL: Color = .{ 221, 231, 243, 255 };
const ORACLE: Color = .{ 88, 220, 222, 255 };
const ACTUAL: Color = .{ 255, 177, 86, 255 };
const PAD_X = 52;
const PAD_Y = 62;

pub fn block(image: Image, x: u32, y: u32, w: u32, h: u32, color: Color) void {
    for (y..y + h) |j| for (x..x + w) |i| {
        image.pixel(@intCast(i), @intCast(j)).* = color;
    };
}

// A fixed three-column lettering grid keeps labels independent of installed fonts.
const GLYPHS = [_]u16{
    0o75557, 0o26227, 0o71747, 0o71717, 0o55711, 0o74717, 0o74757, 0o71111,
    0o75757, 0o75717, // 0-9
    0o25755, 0o65656,
    0o34443, 0o65556,
    0o74647, 0o74644,
    0o34553, 0o55755,
    0o72227, 0o11152,
    0o55655, 0o44447,
    0o57755, 0o57775,
    0o25552, 0o65644,
    0o25573, 0o65655,
    0o34216, 0o72222,
    0o55557,
    0o55552, 0o55775, 0o55255, 0o55222, 0o71247, // A-Z
};

pub fn label(image: Image, x: u32, y: u32, value: []const u8, color: Color) void {
    for (value, 0..) |raw, index| {
        const bits: u16 = switch (std.ascii.toUpper(raw)) {
            'A'...'Z' => |c| GLYPHS[c - 'A' + 10],
            '0'...'9' => |c| GLYPHS[c - '0'],
            '.' => 2,
            '-' => 0o00700,
            ' ' => 0,
            else => unreachable,
        };
        for (0..15) |i| if (((bits >> @intCast(14 - i)) & 1) != 0) {
            block(
                image,
                x + @as(u32, @intCast(index * 8 + i % 3 * 2)),
                y + @as(u32, @intCast(i / 3 * 2)),
                2,
                2,
                color,
            );
        };
    }
}

fn outline(image: Image, rect: Rect, dashed: bool) !void {
    if (!(rect.width > 0 and rect.height > 0 and
        rect.x >= LEFT and rect.y >= TOP and
        rect.x + rect.width <= 900 and rect.y + rect.height <= 900))
        return error.BoundsOutsideWindow;
    const x: u32 = @intFromFloat(@round((rect.x - LEFT) * 2));
    const y: u32 = @intFromFloat(@round((rect.y - TOP) * 2));
    const r: u32 = @intFromFloat(@round((rect.x + rect.width - LEFT) * 2));
    const b: u32 = @intFromFloat(@round((rect.y + rect.height - TOP) * 2));
    if (r < x + 2 or b < y + 2) return error.DegenerateBox;
    const ink = if (dashed) ACTUAL else ORACLE;
    for (x..r) |i| if (!dashed or (i - x) / 7 % 2 == 0) {
        block(image, PAD_X + @as(u32, @intCast(i)), PAD_Y + y, 1, 2, ink);
        block(image, PAD_X + @as(u32, @intCast(i)), PAD_Y + b - 2, 1, 2, ink);
    };
    for (y..b) |j| if (!dashed or (j - y) / 7 % 2 == 0) {
        block(image, PAD_X + x, PAD_Y + @as(u32, @intCast(j)), 2, 1, ink);
        block(image, PAD_X + r - 2, PAD_Y + @as(u32, @intCast(j)), 2, 1, ink);
    };
}

fn rect_text(buf: []u8, r: Rect) ![]const u8 {
    return std.mem.print(buf, "{d:.1}  {d:.1}  {d:.1}  {d:.1}", .{ r.x, r.y, r.width, r.height });
}

fn diagram(gpa: Allocator, sha: []const u8, boxes: Boxes) !Image {
    const image = try Image.init(gpa, WIDTH + PAD_X + 30, HEIGHT + PAD_Y + 272);
    errdefer {
        var owned = image;
        owned.deinit(gpa);
    }
    block(image, 0, 0, image.width, image.height, PAPER);
    label(image, PAD_X, 12, "COMPOSER AND SLASH   DENSITY 2   LOGICAL POINTS", LABEL);
    label(image, PAD_X + 440, 12, sha, LABEL);
    var buf: [80]u8 = undefined;
    for (0..14) |i| {
        const axis: u32 = @intCast(250 + i * 50);
        const x = PAD_X + (axis - LEFT) * 2;
        block(image, x, PAD_Y, 1, HEIGHT + 4, GRID);
        label(image, x - 12, PAD_Y - 18, try std.mem.print(&buf, "{d}", .{axis}), LABEL);
    }
    for (0..7) |i| {
        const axis: u32 = @intCast(TOP + i * 50);
        const y = PAD_Y + (axis - TOP) * 2;
        block(image, PAD_X - 4, y, WIDTH + 4, 1, GRID);
        label(image, 12, y - 5, try std.mem.print(&buf, "{d}", .{axis}), LABEL);
    }
    const base = PAD_Y + HEIGHT + 22;
    label(image, PAD_X, base, "BOUNDS", LABEL);
    label(image, 250, base, "SOLID   EXPECTED X Y W H", ORACLE);
    label(image, 690, base, "DASHED   ACTUAL X Y W H", ACTUAL);
    inline for (@typeInfo(Boxes).@"struct".field_names, EXPECTED, NAMES, 0..) |key, row, name, i| {
        const expected: Rect = .{ .x = row[0], .y = row[1], .width = row[2], .height = row[3] };
        try outline(image, expected, false);
        const y = base + 22 + 21 * i;
        label(image, PAD_X, y, name, LABEL);
        label(image, 250, y, try rect_text(&buf, expected), ORACLE);
        const actual = @field(boxes, key);
        label(image, 690, y, if (actual) |r| try rect_text(&buf, r) else "ABSENT", ACTUAL);
    }
    inline for (@typeInfo(Boxes).@"struct".field_names) |key| {
        if (@field(boxes, key)) |r| try outline(image, r, true);
    }
    return image;
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const one = args.len == 5;
    if (args.len != 4 and !one) return error.ExpectedReferencePngMatchedDirCandidatesDir;
    if (one) _ = std.meta.stringToEnum(enum { @"--matched-only" }, args[3]) orelse
        return error.UnknownComparisonMode;
    const io = init.io;
    const gpa = init.gpa;
    var out = try Dir.cwd().openDir(io, OUTPUT, .{});
    defer out.close(io);
    var sums: std.Io.Writer.Allocating = .init(arena);
    var pin: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(
        &pin,
        "26a8eac3ccafa3d8442b3c3979ccbea673e20a7c5fc19b31c6ee9aef57d689a7",
    );
    var reference = try load_crop(gpa, io, args[1], pin);
    defer reference.deinit(gpa);
    if (one) {
        const sha = args[4];
        if (sha.len < 7 or sha.len > 40) return error.InvalidRevision;
        for (sha) |byte| if (!std.ascii.isHex(byte)) return error.InvalidRevision;
        const path = try std.fs.path.join(arena, &.{ args[2], sha, "frame.png" });
        var matched = try load_crop(gpa, io, path, null);
        defer matched.deinit(gpa);
        var side = try pair(gpa, reference, matched);
        defer side.deinit(gpa);
        try out.createDir(io, sha, .default_dir);
        const name = try arena.print("{s}/side-by-side.png", .{sha});
        try save(gpa, io, out, name, side, &sums.writer);
        const receipt = try arena.print("{s}/SHA256SUMS", .{sha});
        return out.writeFile(io, .{ .sub_path = receipt, .data = sums.written() });
    }
    try save(gpa, io, out, "reference.png", reference, &sums.writer);
    for (REVISIONS) |sha| {
        const matched_path = try std.fs.path.join(arena, &.{ args[2], sha, "frame.png" });
        const original_path = try std.fs.path.join(arena, &.{ args[3], sha, "frame.png" });
        const static_path = try std.fs.path.join(arena, &.{ args[3], sha, "snapshot.png" });
        const rect_path = try std.fs.path.join(arena, &.{ args[2], sha, "boxes.json" });
        const json = try Dir.cwd().readFileAlloc(io, rect_path, arena, .limited(16 << 10));
        const boxes = try std.json.parseFromSliceLeaky(
            Boxes,
            arena,
            json,
            .{ .ignore_unknown_fields = true },
        );
        var matched = try load_crop(gpa, io, matched_path, null);
        defer matched.deinit(gpa);
        var original = try load_crop(gpa, io, original_path, null);
        defer original.deinit(gpa);
        var snapshot = try load_crop(gpa, io, static_path, null);
        defer snapshot.deinit(gpa);
        var side = try pair(gpa, reference, matched);
        defer side.deinit(gpa);
        var plot = try diagram(gpa, sha, boxes);
        defer plot.deinit(gpa);
        try out.createDirPath(io, sha);
        inline for (.{ matched, original, snapshot, side, plot }, .{
            "matched", "executable", "static", "side-by-side", "geometry",
        }) |image, name| {
            try save(
                gpa,
                io,
                out,
                try arena.print("{s}/{s}.png", .{ sha, name }),
                image,
                &sums.writer,
            );
        }
    }
    try out.writeFile(io, .{ .sub_path = "SHA256SUMS", .data = sums.written() });
}
