//! Bounded storage for image chips shared by the editor, its undo steps and queued drafts.
const Images = @This();
const std = @import("std");
const wire = @import("ymir_client").wire;
const mention = @import("mention.zig");
const markdown = @import("markdown.zig");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;

entries: std.MultiArrayList(Entry) = .empty,
bytes: std.ArrayList(u8) = .empty,
pasted: u32 = 0,

pub const empty: Images = .{};
pub const COUNT_MAX = 8;
/// Allow base64 expansion and leave room for the prompt and the JSON envelope.
pub const PROMPT_BYTES_MAX = 2 * 1024 * 1024;
const STORAGE_BYTES_MAX = 64 * 1024 * 1024;
pub const STORAGE_COUNT_MAX = 512;
const PATH_BYTES_MAX = 4096;
const SELECTOR = "\u{fe00}";
const ID_BYTES = 3 * SELECTOR.len;
pub const ImageId = enum(u16) { _ };
const Entry = struct { start: u32, len: u32, mime: Mime };

comptime {
    assert(STORAGE_COUNT_MAX <= 1 << 12);
    assert(STORAGE_BYTES_MAX <= std.math.maxInt(u32));
    assert(std.base64.standard.Encoder.calcSize(PROMPT_BYTES_MAX) < wire.MESSAGE_BYTES_MAX);
}

const Mime = enum {
    png,
    jpeg,
    gif,
    webp,

    fn sniff(data: []const u8) ?Mime {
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

    fn name(mime: Mime) []const u8 {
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
    StorageFull,
    NoRoom,
    Unreadable,
};

pub fn deinit(images: *Images, gpa: Allocator) void {
    images.entries.deinit(gpa);
    images.bytes.deinit(gpa);
    images.* = undefined;
}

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

pub fn read_file(io: std.Io, gpa: Allocator, path: []const u8) Error![]u8 {
    if (path.len == 0 or path.len > PATH_BYTES_MAX) return error.Unreadable;
    if (std.mem.findScalar(u8, path, 0) != null) return error.Unreadable;
    var terminated: [PATH_BYTES_MAX + 1]u8 = undefined;
    @memcpy(terminated[0..path.len], path);
    terminated[path.len] = 0;
    const file = try open_file(io, terminated[0..path.len :0]);
    defer file.close(io);
    const stat = file.stat(io) catch return error.Unreadable;
    if (stat.kind != .file or stat.size == 0) return error.Unreadable;
    if (stat.size > PROMPT_BYTES_MAX) return error.TooLarge;
    var buffer: [4096]u8 = undefined;
    var reader = file.reader(io, &buffer);
    return reader.interface.allocRemaining(gpa, .limited(PROMPT_BYTES_MAX + 1)) catch |err|
        switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.ReadFailed => error.Unreadable,
            error.StreamTooLong => error.TooLarge,
        };
}

const Chip = struct { source: ?[]const u8, data: []const u8, text: []const u8, caret: u32 };

/// `source` is the basename for a file, or null for an image pasted from the clipboard.
/// The returned text is one atomic chip and its separating spaces.
pub fn insert(
    images: *Images,
    gpa: Allocator,
    scratch: []u8,
    chip: Chip,
) Error![]const u8 {
    assert(chip.caret <= chip.text.len);
    if (chip.data.len == 0) return error.Unreadable;
    const mime = Mime.sniff(chip.data) orelse return error.NotImage;
    const active = images.scan(chip.text) catch |err| return err;
    if (active.count == COUNT_MAX) return error.TooMany;
    if (chip.data.len > PROMPT_BYTES_MAX - active.bytes) return error.TooLarge;
    if (images.entries.len == STORAGE_COUNT_MAX or
        chip.data.len > STORAGE_BYTES_MAX - images.bytes.items.len) return error.StorageFull;
    var name_buffer: [mention.LABEL_BYTES_MAX - ID_BYTES]u8 = undefined;
    const name = if (chip.source) |source| sanitize(&name_buffer, source) else
        std.mem.print(&name_buffer, "pasted-{d}.{t}", .{ images.pasted + 1, mime }) catch
            unreachable; // The count never exceeds STORAGE_COUNT_MAX.
    const id: ImageId = @fromBackingInt(@as(u16, @intCast(images.entries.len)));
    const lead = chip.caret > 0 and !std.ascii.isWhitespace(chip.text[chip.caret - 1]);
    const value = chip_text(scratch, .{ .lead = lead, .name = name, .id = id }) orelse
        return error.NoRoom;
    try images.entries.ensureUnusedCapacity(gpa, 1);
    try images.bytes.ensureUnusedCapacity(gpa, chip.data.len);
    errdefer comptime unreachable;
    images.entries.appendAssumeCapacity(.{
        .start = @intCast(images.bytes.items.len),
        .len = @intCast(chip.data.len),
        .mime = mime,
    });
    images.bytes.appendSliceAssumeCapacity(chip.data);
    if (chip.source == null) images.pasted += 1;
    return value;
}

fn sanitize(buffer: []u8, name: []const u8) []const u8 {
    if (!std.unicode.utf8ValidateSlice(name)) return "Image";
    const kept = markdown.clip_utf8(name, buffer.len);
    for (kept, buffer[0..kept.len]) |byte, *out| {
        out.* = if (std.ascii.isControl(byte)) '_' else byte;
    }
    if (std.mem.find(u8, kept, mention.TOK_END) != null) return "Image";
    return if (kept.len == 0) "Image" else buffer[0..kept.len];
}

const Label = struct { lead: bool, name: []const u8, id: ImageId };

fn chip_text(scratch: []u8, label: Label) ?[]const u8 {
    // Variation selectors have zero advance. They let two files with the same name keep
    // distinct IDs in a text edit without changing the displayed filename.
    var id_bytes: [ID_BYTES]u8 = undefined;
    for (0..3) |index| {
        const at = index * SELECTOR.len;
        @memcpy(id_bytes[at..][0..SELECTOR.len], SELECTOR);
        const shift: u4 = @intCast(index * 4);
        id_bytes[at + 2] |= @as(u8, @truncate(@backingInt(label.id) >> shift)) & 15;
    }
    return std.mem.print(scratch, "{s}{s}{s}{s}{s} ", .{
        if (label.lead) " " else "", mention.TOK_PAD, label.name, &id_bytes, mention.TOK_END,
    }) catch null;
}

pub fn image_id(images: *const Images, token: []const u8) ?ImageId {
    assert(token.len >= mention.TOK_PAD.len + mention.TOK_END.len);
    const end = token.len - mention.TOK_END.len;
    if (end < mention.TOK_PAD.len + ID_BYTES) return null;
    const suffix = token[end - ID_BYTES .. end];
    var id: u16 = 0;
    for (0..3) |index| {
        const at = index * SELECTOR.len;
        if (!std.mem.startsWith(u8, suffix[at..], SELECTOR[0..2])) return null;
        const digit = suffix[at + 2] -% SELECTOR[2];
        if (digit > 15) return null;
        id |= @as(u16, digit) << @as(u4, @intCast(index * 4));
    }
    if (id >= images.entries.len) return null;
    return @fromBackingInt(id);
}

const Scan = struct { bytes: u32 = 0, count: u8 = 0 };
const ScanError = error{ TooMany, TooLarge };

fn scan(images: *const Images, text: []const u8) ScanError!Scan {
    var result: Scan = .{};
    var from: u32 = 0;
    for (0..text.len) |_| {
        const token = mention.chip_next(text, from) orelse break;
        from = token.end;
        const id = images.image_id(text[token.start..token.end]) orelse continue;
        if (result.count == COUNT_MAX) return error.TooMany;
        const len = images.entries.items(.len)[@backingInt(id)];
        if (len > PROMPT_BYTES_MAX - result.bytes) return error.TooLarge;
        result.count += 1;
        result.bytes += len;
    }
    return result;
}

pub const PayloadError = ScanError || Allocator.Error;

/// Replace the chips with numbered text and encode images in the order of the chips.
pub fn payload(images: *const Images, arena: Allocator, text: []const u8) PayloadError!wire.Input {
    if (images.entries.len == 0) return .{ .text = text };
    const count = (try images.scan(text)).count;
    if (count == 0) return .{ .text = text };
    const attached = try arena.alloc(wire.Image, count);
    var prose: std.Io.Writer.Allocating = .init(arena);
    var from: u32 = 0;
    var copied: u32 = 0;
    var used: u8 = 0;
    const encoder = std.base64.standard.Encoder;
    for (0..text.len) |_| {
        const token = mention.chip_next(text, from) orelse break;
        from = token.end;
        const id = images.image_id(text[token.start..token.end]) orelse continue;
        const row = images.entries.get(@backingInt(id));
        const output = try arena.alloc(u8, encoder.calcSize(row.len));
        attached[used] = .{
            .mime_type = row.mime.name(),
            .base64 = encoder.encode(output, images.bytes.items[row.start..][0..row.len]),
        };
        used += 1;
        prose.writer.writeAll(text[copied..token.start]) catch return error.OutOfMemory;
        prose.writer.print("[Image #{d}]", .{used}) catch return error.OutOfMemory;
        copied = token.end;
    }
    assert(used == attached.len);
    // A chip leaves a space for subsequent typing, not a trailing byte in the prompt.
    const rest = text[copied..];
    if (!std.mem.eql(u8, rest, " ")) {
        prose.writer.writeAll(rest) catch return error.OutOfMemory;
    }
    return .{ .text = prose.written(), .images = attached };
}

pub fn content(images: *const Images, id: ImageId) []const u8 {
    const row = images.entries.get(@backingInt(id));
    return images.bytes.items[row.start..][0..row.len];
}

pub fn describe(err: Error) []const u8 {
    return switch (err) {
        error.NotImage => "The file is not a supported image",
        error.TooLarge => "Images in one prompt must fit in 2 MiB",
        error.TooMany => "A prompt can have at most 8 images",
        error.StorageFull => "The image history is full",
        error.NoRoom => "There is no room for the image chip",
        error.Unreadable => "Could not read the image",
        error.OutOfMemory => "Not enough memory for the image",
    };
}
