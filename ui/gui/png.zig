//! PNG files of frame captures. The encoder writes 8-bit RGB (a frame is opaque), each row
//! with the filter that gives the least sum of magnitudes, and the zlib stream of
//! std.compress.flate. The decoder reads 8-bit RGB and RGBA with no interlace: the captures
//! and the golden files, not every PNG.

const std = @import("std");

const assert = std.debug.assert;
const flate = std.compress.flate;
const Crc32 = std.hash.Crc32;

/// The widest and the highest image: an 8K frame.
pub const SIDE_MAX = 8192;
/// The largest file `decode` reads.
pub const FILE_BYTES_MAX = 256 << 20;
/// The chunks of one file: the encoder writes 3.
const CHUNKS_MAX = 1 << 16;
const SIGNATURE = "\x89PNG\r\n\x1a\n";

pub const Error = error{ NotPng, Unsupported, TooLarge, Corrupt, OutOfMemory };

/// An image as RGBA bytes, row after row, with no padding.
pub const Image = struct {
    width: u32,
    height: u32,
    pixels: []u8,

    pub fn init(
        gpa: std.mem.Allocator,
        width: u32,
        height: u32,
    ) error{ OutOfMemory, TooLarge }!Image {
        if (width > SIDE_MAX or height > SIDE_MAX) return error.TooLarge;
        const pixels = try gpa.alloc(u8, @as(usize, width) * height * 4);
        return .{ .width = width, .height = height, .pixels = pixels };
    }

    pub fn deinit(image: *Image, gpa: std.mem.Allocator) void {
        gpa.free(image.pixels);
        image.* = undefined;
    }

    pub fn pixel(image: Image, x: u32, y: u32) *[4]u8 {
        assert(x < image.width and y < image.height);
        return image.pixels[(@as(usize, y) * image.width + x) * 4 ..][0..4];
    }
};

const ColorType = enum(u8) { rgb = 2, rgba = 6 };

const Filter = enum(u8) { none, sub, up, average, paeth };

/// Writes `image` as a PNG file; the alpha does not go.
pub fn encode(
    gpa: std.mem.Allocator,
    image: Image,
    writer: *std.Io.Writer,
) (std.Io.Writer.Error || error{OutOfMemory})!void {
    assert(image.width > 0 and image.height > 0);
    assert(image.width <= SIDE_MAX and image.height <= SIDE_MAX);
    assert(image.pixels.len == @as(usize, image.width) * image.height * 4);
    const channels = 3;
    const row_bytes = @as(usize, image.width) * channels;
    const raw = try gpa.alloc(u8, (row_bytes + 1) * image.height);
    defer gpa.free(raw);
    const rows = try gpa.alloc(u8, row_bytes * 2);
    defer gpa.free(rows);
    const trial = try gpa.alloc(u8, row_bytes);
    defer gpa.free(trial);
    var previous = rows[0..row_bytes];
    var current = rows[row_bytes..];
    @memset(previous, 0);
    for (0..image.height) |y| {
        const source = image.pixels[y * image.width * 4 ..][0 .. image.width * 4];
        for (0..image.width) |x| current[x * 3 ..][0..3].* = source[x * 4 ..][0..3].*;
        const out = raw[y * (row_bytes + 1) ..][0 .. row_bytes + 1];
        var best: u64 = std.math.maxInt(u64);
        for (std.enums.values(Filter)) |filter| {
            filter_row(filter, current, previous, channels, trial);
            const cost = magnitude(trial);
            if (cost >= best) continue;
            best = cost;
            out[0] = @backingInt(filter);
            @memcpy(out[1..], trial);
        }
        std.mem.swap([]u8, &previous, &current);
    }

    var compressed: std.Io.Writer.Allocating = try .initCapacity(gpa, raw.len / 8 + 64);
    defer compressed.deinit();
    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);
    const compress = try gpa.create(flate.Compress);
    defer gpa.destroy(compress);
    compress.* = flate.Compress.init(&compressed.writer, window, .zlib, .default) catch
        return error.OutOfMemory;
    compress.writer.writeAll(raw) catch return error.OutOfMemory;
    compress.finish() catch return error.OutOfMemory;

    try writer.writeAll(SIGNATURE);
    var header: [13]u8 = undefined;
    std.mem.writeInt(u32, header[0..4], image.width, .big);
    std.mem.writeInt(u32, header[4..8], image.height, .big);
    header[8..13].* = .{ 8, @backingInt(ColorType.rgb), 0, 0, 0 };
    try write_chunk(writer, "IHDR", &header);
    try write_chunk(writer, "IDAT", compressed.written());
    try write_chunk(writer, "IEND", "");
}

fn write_chunk(
    writer: *std.Io.Writer,
    kind: *const [4]u8,
    data: []const u8,
) std.Io.Writer.Error!void {
    try writer.writeInt(u32, @intCast(data.len), .big);
    try writer.writeAll(kind);
    try writer.writeAll(data);
    var crc: Crc32 = .init();
    crc.update(kind);
    crc.update(data);
    try writer.writeInt(u32, crc.final(), .big);
}

/// The sum of the filtered bytes as signed magnitudes: a small sum compresses well.
fn magnitude(bytes: []const u8) u64 {
    var sum: u64 = 0;
    for (bytes) |byte| {
        const signed: i8 = @bitCast(byte);
        sum += @abs(signed);
    }
    return sum;
}

fn paeth(left: u8, up: u8, up_left: u8) u8 {
    const estimate = @as(i16, left) + up - up_left;
    const to_left = @abs(estimate - left);
    const to_up = @abs(estimate - up);
    const to_up_left = @abs(estimate - up_left);
    if (to_left <= to_up and to_left <= to_up_left) return left;
    if (to_up <= to_up_left) return up;
    return up_left;
}

/// The byte a filter predicts for `index` of a row, from the bytes already known.
fn predict(
    filter: Filter,
    row: []const u8,
    previous: []const u8,
    channels: usize,
    index: usize,
) u8 {
    const left: u8 = if (index >= channels) row[index - channels] else 0;
    const up = previous[index];
    const up_left: u8 = if (index >= channels) previous[index - channels] else 0;
    return switch (filter) {
        .none => 0,
        .sub => left,
        .up => up,
        .average => @intCast((@as(u16, left) + up) / 2),
        .paeth => paeth(left, up, up_left),
    };
}

fn filter_row(
    filter: Filter,
    row: []const u8,
    previous: []const u8,
    channels: usize,
    out: []u8,
) void {
    for (out, row, 0..) |*byte, value, index| {
        byte.* = value -% predict(filter, row, previous, channels, index);
    }
}

/// Reads a PNG file of 8-bit RGB or RGBA with no interlace; RGB gets an alpha of 255.
pub fn decode(gpa: std.mem.Allocator, bytes: []const u8) Error!Image {
    if (bytes.len > FILE_BYTES_MAX) return error.TooLarge;
    if (!std.mem.startsWith(u8, bytes, SIGNATURE)) return error.NotPng;
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(gpa);
    var width: u32 = 0;
    var height: u32 = 0;
    var color: ColorType = .rgb;
    var rest = bytes[SIGNATURE.len..];
    var ended = false;
    for (0..CHUNKS_MAX) |_| {
        if (rest.len < 12) return error.Corrupt;
        const len = std.mem.readInt(u32, rest[0..4], .big);
        if (len > rest.len - 12) return error.Corrupt;
        const kind = rest[4..8];
        const body = rest[8..][0..len];
        var crc: Crc32 = .init();
        crc.update(kind);
        crc.update(body);
        if (crc.final() != std.mem.readInt(u32, rest[8 + len ..][0..4], .big)) return error.Corrupt;
        rest = rest[12 + len ..];
        if (std.mem.eql(u8, kind, "IHDR")) {
            if (len != 13) return error.Corrupt;
            width = std.mem.readInt(u32, body[0..4], .big);
            height = std.mem.readInt(u32, body[4..8], .big);
            if (width == 0 or height == 0) return error.Corrupt;
            if (width > SIDE_MAX or height > SIDE_MAX) return error.TooLarge;
            const depth, const method, const filtering, const interlace =
                .{ body[8], body[10], body[11], body[12] };
            if (depth != 8 or method != 0 or filtering != 0 or interlace != 0)
                return error.Unsupported;
            color = std.enums.fromInt(ColorType, body[9]) orelse return error.Unsupported;
        } else if (std.mem.eql(u8, kind, "IDAT")) {
            try data.appendSlice(gpa, body);
        } else if (std.mem.eql(u8, kind, "IEND")) {
            ended = true;
            break;
        }
    }
    if (!ended or width == 0) return error.Corrupt;
    const channels: usize = switch (color) {
        .rgb => 3,
        .rgba => 4,
    };
    const row_bytes = @as(usize, width) * channels;
    const raw = try gpa.alloc(u8, (row_bytes + 1) * height);
    defer gpa.free(raw);
    var input: std.Io.Reader = .fixed(data.items);
    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);
    var inflate: flate.Decompress = .init(&input, .zlib, window);
    inflate.reader.readSliceAll(raw) catch return error.Corrupt;

    var image: Image = try .init(gpa, width, height);
    errdefer image.deinit(gpa);
    const zeros = try gpa.alloc(u8, row_bytes);
    defer gpa.free(zeros);
    @memset(zeros, 0);
    var previous: []const u8 = zeros;
    for (0..height) |y| {
        const line = raw[y * (row_bytes + 1) ..][0 .. row_bytes + 1];
        const filter = std.enums.fromInt(Filter, line[0]) orelse return error.Corrupt;
        const row = line[1..];
        for (0..row_bytes) |index| row[index] +%= predict(filter, row, previous, channels, index);
        for (0..width) |x| {
            const out = image.pixels[(y * width + x) * 4 ..][0..4];
            switch (color) {
                .rgb => out.* = .{ row[x * 3], row[x * 3 + 1], row[x * 3 + 2], 0xff },
                .rgba => out.* = row[x * 4 ..][0..4].*,
            }
        }
        previous = row;
    }
    return image;
}

const testing = std.testing;

test "gui png: an image goes out and comes back with each filter in use" {
    const gpa = testing.allocator;
    var image: Image = try .init(gpa, 37, 23);
    defer image.deinit(gpa);
    var random: std.Random.DefaultPrng = .init(7);
    for (0..image.height) |y| {
        for (0..image.width) |x| {
            const p = image.pixel(@intCast(x), @intCast(y));
            // Flat bands, gradients and noise, so the rows pick different filters.
            p.* = switch (y % 4) {
                0 => .{ 40, 50, 60, 0xff },
                1 => .{ @intCast(x * 6), @intCast(y * 9), 128, 0xff },
                2 => .{
                    random.random().int(u8),
                    random.random().int(u8),
                    random.random().int(u8),
                    0xff,
                },
                else => .{ @intCast((x * y) % 256), 3, @intCast(255 - x), 0xff },
            };
        }
    }
    var file: std.Io.Writer.Allocating = .init(gpa);
    defer file.deinit();
    try encode(gpa, image, &file.writer);
    var back = try decode(gpa, file.written());
    defer back.deinit(gpa);
    try testing.expectEqual(image.width, back.width);
    try testing.expectEqual(image.height, back.height);
    try testing.expectEqualSlices(u8, image.pixels, back.pixels);
}

test "gui png: a flat frame is small" {
    const gpa = testing.allocator;
    var image: Image = try .init(gpa, 1280, 800);
    defer image.deinit(gpa);
    for (0..image.pixels.len / 4) |index| {
        image.pixels[index * 4 ..][0..4].* = .{ 30, 31, 36, 0xff };
    }
    var file: std.Io.Writer.Allocating = .init(gpa);
    defer file.deinit();
    try encode(gpa, image, &file.writer);
    try testing.expect(file.written().len < 8 << 10);
}

test "gui png: a wrong signature, a bad checksum and a cut file are errors" {
    const gpa = testing.allocator;
    var image: Image = try .init(gpa, 2, 2);
    defer image.deinit(gpa);
    @memset(image.pixels, 0x80);
    var file: std.Io.Writer.Allocating = .init(gpa);
    defer file.deinit();
    try encode(gpa, image, &file.writer);
    const bytes = file.written();
    try testing.expectError(error.NotPng, decode(gpa, "GIF89a"));
    try testing.expectError(error.Corrupt, decode(gpa, bytes[0 .. bytes.len - 12]));
    const broken = try gpa.dupe(u8, bytes);
    defer gpa.free(broken);
    // A byte of the IHDR data: its CRC no longer matches.
    broken[SIGNATURE.len + 9] ^= 1;
    try testing.expectError(error.Corrupt, decode(gpa, broken));
}
