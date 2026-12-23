//! Image files on their way into a prompt: the limits, the types the wire takes, the path of a
//! pasted or dropped file and its pixel size. No pixel is decoded here (`image_shrink`).
const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;

pub const COUNT_MAX = 8;
/// Allow base64 expansion and leave room for the prompt and the JSON envelope.
pub const PROMPT_BYTES_MAX = 2 * 1024 * 1024;
/// Maximum file size probed on attach (reference: `src/attach/attach.odin:14`, 8 * 5 MiB).
pub const READ_BYTES_MAX: u32 = 40 * 1024 * 1024;
pub const PATH_BYTES_MAX = 4096;

pub const Mime = enum {
    png,
    jpeg,
    gif,
    webp,

    pub fn sniff(data: []const u8) ?Mime {
        if (std.mem.startsWith(u8, data, "\x89PNG\r\n\x1a\n")) return .png;
        if (std.mem.startsWith(u8, data, "\xff\xd8\xff")) return .jpeg;
        if (std.mem.startsWith(u8, data, "GIF8")) return .gif;
        if (data.len >= 12) {
            if (std.mem.startsWith(u8, data, "RIFF")) {
                if (std.mem.eql(u8, data[8..12], "WEBP")) return .webp;
            }
        }
        return null;
    }

    pub fn name(mime: Mime) []const u8 {
        return switch (mime) {
            .png => "image/png",
            .jpeg => "image/jpeg",
            .gif => "image/gif",
            .webp => "image/webp",
        };
    }
};

pub const Error = Allocator.Error || error{
    NotImage,
    TooLarge,
    TooMany,
    TooMuch,
    StorageFull,
    NoRoom,
    Unreadable,
};

pub fn path_is_image(path: []const u8) bool {
    const ext = std.fs.path.extension(std.fs.path.basenameWindows(path));
    for ([_][]const u8{ ".png", ".jpg", ".jpeg", ".gif", ".webp" }) |candidate| {
        if (std.ascii.eqlIgnoreCase(ext, candidate)) return true;
    }
    return false;
}

/// The opened file must be regular. Nonblocking open on POSIX also closes the stat/open race
/// if a regular file is replaced with a FIFO.
fn open_file(io: std.Io, path: [:0]const u8) error{Unreadable}!std.Io.File {
    if (@import("builtin").os.tag == .windows) {
        return std.Io.Dir.cwd().openFile(io, path, .{ .allow_directory = false }) catch
            return error.Unreadable;
    }
    const flags: std.c.O = .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .CLOEXEC = true };
    const fd = std.c.open(path.ptr, flags);
    if (fd < 0) return error.Unreadable;
    return .{ .handle = fd, .flags = .{ .nonblocking = true } };
}

pub fn open_regular_file(io: std.Io, path: []const u8) error{Unreadable}!std.Io.File {
    if (path.len == 0 or path.len > PATH_BYTES_MAX) return error.Unreadable;
    if (std.mem.findScalar(u8, path, 0) != null) return error.Unreadable;
    var terminated: [PATH_BYTES_MAX + 1]u8 = undefined;
    @memcpy(terminated[0..path.len], path);
    terminated[path.len] = 0;
    return open_file(io, terminated[0..path.len :0]);
}

pub fn read_file(io: std.Io, gpa: Allocator, path: []const u8) Error![]u8 {
    const file = try open_regular_file(io, path);
    defer file.close(io);
    const stat = file.stat(io) catch return error.Unreadable;
    if (stat.kind != .file or stat.size == 0) return error.Unreadable;
    if (stat.size > READ_BYTES_MAX) return error.TooLarge;
    var buffer: [4096]u8 = undefined;
    var reader = file.reader(io, &buffer);
    const data = reader.interface.allocRemaining(gpa, .limited(READ_BYTES_MAX + 1)) catch |err|
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.ReadFailed => error.Unreadable,
            error.StreamTooLong => error.TooLarge,
        };
    if (data.len == 0) {
        gpa.free(data);
        return error.Unreadable;
    }
    if (data.len > READ_BYTES_MAX) {
        gpa.free(data);
        return error.TooLarge;
    }
    return data;
}

/// A Finder paste contains the URL representation, not a display name or a POSIX path.
pub fn clipboard_file_path(buf: []u8, url: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, url, "file://")) return null;
    const path = parse_file_path(buf, url) orelse return null;
    if (std.mem.startsWith(u8, path, "//") or !std.unicode.utf8ValidateSlice(path)) return null;
    return path;
}

/// Parse a dropped or pasted local path (`file://` URI or absolute `/` path).
/// reference: src/attach/attach.odin:142 (`file_path`)
pub fn parse_file_path(buf: []u8, text: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (std.mem.startsWith(u8, trimmed, "file://")) {
        var rest = trimmed["file://".len..];
        if (std.mem.startsWith(u8, rest, "localhost/")) {
            rest = rest["localhost".len..];
        }
        if (!std.mem.startsWith(u8, rest, "/")) return null;
        var out_len: usize = 0;
        var i: usize = 0;
        while (i < rest.len) {
            if (out_len >= buf.len) return null;
            if (rest[i] == '%') {
                if (i + 2 >= rest.len) return null;
                const hi = hex_digit(rest[i + 1]) orelse return null;
                const lo = hex_digit(rest[i + 2]) orelse return null;
                const byte = (@as(u8, hi) << 4) | lo;
                if (byte == 0 or byte == '\n') return null;
                buf[out_len] = byte;
                out_len += 1;
                i += 3;
            } else {
                if (rest[i] == 0 or rest[i] == '\n') return null;
                buf[out_len] = rest[i];
                out_len += 1;
                i += 1;
            }
        }
        return buf[0..out_len];
    }
    if (!std.mem.startsWith(u8, trimmed, "/")) return null;
    if (trimmed.len > buf.len) return null;
    if (std.mem.findAny(u8, trimmed, "\n\x00") != null) return null;
    @memcpy(buf[0..trimmed.len], trimmed);
    return buf[0..trimmed.len];
}

fn hex_digit(byte: u8) ?u4 {
    return switch (byte) {
        '0'...'9' => @intCast(byte - '0'),
        'a'...'f' => @intCast(byte - 'a' + 10),
        'A'...'F' => @intCast(byte - 'A' + 10),
        else => null,
    };
}

/// Recognize an existing local path dropped or pasted as text.
/// reference: src/gui/app_attach.odin:169 (`attach_drop_path`)
pub fn drop_path(io: std.Io, buf: []u8, text: []const u8) ?[]const u8 {
    const parsed = parse_file_path(buf, text) orelse return null;
    if (std.mem.findAny(u8, parsed, "\n\x00") != null) return null;
    _ = std.Io.Dir.cwd().statFile(io, parsed, .{}) catch return null;
    return parsed;
}

/// The most paths that one paste or drop can name.
pub const PASTED_PATHS_MAX = 32;

/// The words of a drop: a terminal quotes a path (`'a b.png'`) or escapes it (`a\ b.png`) and
/// puts a blank between two paths. Null: a word is no absolute path, `~/` path or `file://`
/// URI of an image, or there are too many words. The paths are in `arena`.
pub fn pasted_paths(
    arena: Allocator,
    text: []const u8,
    home: []const u8,
) Allocator.Error!?[]const []const u8 {
    var paths: std.ArrayList([]const u8) = .empty;
    var word: std.ArrayList(u8) = .empty;
    const Quote = enum { none, single, double };
    var quote: Quote = .none;
    var open = false;
    var at: usize = 0;
    while (at <= text.len) : (at += 1) {
        const byte: u8 = if (at < text.len) text[at] else ' ';
        if (at == text.len and quote != .none) return null;
        switch (byte) {
            0 => return null,
            ' ', '\t', '\r', '\n' => if (quote == .none) {
                if (!open) continue;
                if (paths.items.len == PASTED_PATHS_MAX) return null;
                const path = try image_path(arena, word.items, home) orelse return null;
                try paths.append(arena, path);
                word.clearRetainingCapacity();
                open = false;
                continue;
            },
            '\'' => if (quote != .double) {
                quote = if (quote == .none) .single else .none;
                open = true;
                continue;
            },
            '"' => if (quote != .single) {
                quote = if (quote == .none) .double else .none;
                open = true;
                continue;
            },
            '\\' => if (quote != .single) {
                at += 1;
                if (at >= text.len or std.ascii.isControl(text[at])) return null;
                try word.append(arena, text[at]);
                open = true;
                continue;
            },
            else => {},
        }
        try word.append(arena, byte);
        open = true;
    }
    return if (paths.items.len > 0) paths.items else null;
}

fn image_path(arena: Allocator, word: []const u8, home: []const u8) Allocator.Error!?[]const u8 {
    if (word.len == 0 or word.len > PATH_BYTES_MAX) return null;
    if (home.len > 0 and std.mem.startsWith(u8, word, "~/")) {
        if (!path_is_image(word)) return null;
        return try std.fs.path.join(arena, &.{ home, word[2..] });
    }
    const buffer = try arena.alloc(u8, PATH_BYTES_MAX);
    const path = parse_file_path(buffer, word) orelse return null;
    return if (path_is_image(path)) path else null;
}

pub const Size = struct { w: u32, h: u32 };

/// The most header segments of a JPEG read to find its size.
const JPEG_SEGMENTS_MAX = 256;

/// The pixel size that the header of `data` gives; null: not an image, or a broken header.
pub fn pixel_size(data: []const u8) ?Size {
    const size: Size = switch (Mime.sniff(data) orelse return null) {
        .png => if (data.len < 24) return null else .{
            .w = std.mem.readInt(u32, data[16..20], .big),
            .h = std.mem.readInt(u32, data[20..24], .big),
        },
        .gif => if (data.len < 10) return null else .{
            .w = std.mem.readInt(u16, data[6..8], .little),
            .h = std.mem.readInt(u16, data[8..10], .little),
        },
        .jpeg => jpeg_size(data) orelse return null,
        .webp => webp_size(data) orelse return null,
    };
    return if (size.w == 0 or size.h == 0) null else size;
}

fn jpeg_size(data: []const u8) ?Size {
    var at: usize = 2;
    for (0..JPEG_SEGMENTS_MAX) |_| {
        while (at < data.len and data[at] == 0xff) at += 1;
        if (at + 8 > data.len) return null;
        switch (data[at]) {
            0xc0...0xc3, 0xc5...0xc7, 0xc9...0xcb, 0xcd...0xcf => return .{
                .h = std.mem.readInt(u16, data[at + 4 ..][0..2], .big),
                .w = std.mem.readInt(u16, data[at + 6 ..][0..2], .big),
            },
            0xd9, 0xda => return null,
            else => {},
        }
        at += 1 + @as(usize, std.mem.readInt(u16, data[at + 1 ..][0..2], .big));
        if (at >= data.len or data[at] != 0xff) return null;
    }
    return null;
}

fn webp_size(data: []const u8) ?Size {
    if (data.len < 30) return null;
    const Chunk = enum { @"VP8 ", VP8L, VP8X };
    switch (std.meta.stringToEnum(Chunk, data[12..16]) orelse return null) {
        .@"VP8 " => return .{
            .w = std.mem.readInt(u16, data[26..28], .little) & 0x3fff,
            .h = std.mem.readInt(u16, data[28..30], .little) & 0x3fff,
        },
        .VP8L => {
            const bits = std.mem.readInt(u32, data[21..25], .little);
            return .{ .w = (bits & 0x3fff) + 1, .h = ((bits >> 14) & 0x3fff) + 1 };
        },
        .VP8X => return .{
            .w = @as(u32, std.mem.readInt(u24, data[24..27], .little)) + 1,
            .h = @as(u32, std.mem.readInt(u24, data[27..30], .little)) + 1,
        },
    }
}

/// Format an attachment error using the reference message wording.
/// reference: src/gui/app_attach.odin:175 (`attach_error`), src/i18n/i18n.odin:1796-1799
pub fn format_error(buf: []u8, err: Error, name: []const u8) []const u8 {
    const label = if (name.len > 0) name else "image";
    const limit_mib: u32 = PROMPT_BYTES_MAX >> 20;
    return switch (err) {
        error.TooLarge => std.mem.print(buf, "{s} is over {d} MiB", .{ label, limit_mib }) catch
            describe(err),
        error.TooMany => std.mem.print(buf, "at most {d} images per message", .{COUNT_MAX}) catch
            describe(err),
        error.TooMuch => std.mem.print(
            buf,
            "images of one message are over {d} MiB together",
            .{limit_mib},
        ) catch describe(err),
        error.Unreadable => std.mem.print(buf, "cannot read {s}", .{label}) catch describe(err),
        else => describe(err),
    };
}

pub fn describe(err: Error) []const u8 {
    return switch (err) {
        error.NotImage => "The file is not a supported image",
        error.TooLarge => "Images in one prompt must fit in 2 MiB",
        error.TooMany => "A prompt can have at most 8 images",
        error.TooMuch => "images of one message are over 2 MiB together",
        error.StorageFull => "The image history is full",
        error.NoRoom => "There is no room for the image chip",
        error.Unreadable => "Could not read the image",
        error.OutOfMemory => "Not enough memory for the image",
    };
}

const testing = std.testing;

test "prompt image: a drop names each path with its quotes and escapes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = "/a/my\\ shot\\(1\\).png '/b/it'\\''s here.JPG' \"/c/d e.gif\" file:///f/g%20h.webp ~/i.png\n";
    const paths = (try pasted_paths(arena, text, "/home/u")) orelse return error.NoPaths;
    const expected = [_][]const u8{
        "/a/my shot(1).png", "/b/it's here.JPG", "/c/d e.gif", "/f/g h.webp", "/home/u/i.png",
    };
    try testing.expectEqual(expected.len, paths.len);
    for (expected, paths) |want, got| try testing.expectEqualStrings(want, got);
    for ([_][]const u8{
        "",           "look at /a/b.png", "/a/b.txt",        "'/a/b.png",
        "/a/b.png\\", "b.png",            "/a/b.png and so", "/a/\\\x1b[2J.png",
    }) |other| try testing.expectEqual(null, try pasted_paths(arena, other, "/home/u"));
}

test "prompt image: the header of each type gives the pixel size" {
    const png = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x02\x80\x00\x00\x01\xe0";
    try testing.expectEqual(Size{ .w = 640, .h = 480 }, pixel_size(png));
    try testing.expectEqual(Size{ .w = 3, .h = 2 }, pixel_size("GIF89a\x03\x00\x02\x00"));
    const jpeg = "\xff\xd8\xff\xe0\x00\x04ab\xff\xc0\x00\x11\x08\x00\x10\x00\x20\x03\x01";
    try testing.expectEqual(Size{ .w = 32, .h = 16 }, pixel_size(jpeg));
    const webp = "RIFF\x00\x00\x00\x00WEBPVP8X\x0a\x00\x00\x00\x00\x00\x00\x00" ++
        "\x63\x00\x00\x31\x00\x00";
    try testing.expectEqual(Size{ .w = 100, .h = 50 }, pixel_size(webp));
    try testing.expectEqual(null, pixel_size(png[0..20]));
    try testing.expectEqual(null, pixel_size("plain text"));
}
