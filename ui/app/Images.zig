//! Bounded storage for image chips shared by the editor, its undo steps and queued drafts.
const Images = @This();
const std = @import("std");
const ymui = @import("ymui");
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
    const base64_bytes = std.base64.standard.Encoder.calcSize(PROMPT_BYTES_MAX);
    assert(base64_bytes + 64 * 1024 < wire.MESSAGE_BYTES_MAX);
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

const Chip = struct {
    source: ?[]const u8,
    data: []const u8,
    text: []const u8,
    caret: u32,
    ctx: ?*const ymui.Context = null,
    width: f32 = 0,
};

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
    const filename = if (chip.source) |source| sanitize(&name_buffer, source) else std.mem.print(&name_buffer, "pasted-{d}.{t}", .{ images.pasted + 1, mime }) catch
        unreachable; // The count never exceeds STORAGE_COUNT_MAX.
    var short: [name_buffer.len]u8 = undefined;
    const name = if (chip.ctx) |ctx| fit_name(ctx, filename, chip.width, &short) else filename;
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

const CHIP_WIDTH_MAX: f32 = 240;

fn fit_name(ctx: *const ymui.Context, name: []const u8, width: f32, out: []u8) []const u8 {
    if (ctx.metrics.unit != .pixel) return name;
    const scale = ctx.metrics.line / 20;
    const padding = ctx.text_size(.ui, mention.TOK_PAD ++ mention.TOK_END).width;
    const available = @min(width, CHIP_WIDTH_MAX * scale) - padding;
    if (ctx.text_size(.ui, name).width <= available) return name;
    const ellipsis = "…";
    var end = @min(name.len, out.len - ellipsis.len);
    for (0..name.len) |_| {
        const prefix = markdown.clip_utf8(name, end);
        @memcpy(out[0..prefix.len], prefix);
        @memcpy(out[prefix.len..][0..ellipsis.len], ellipsis);
        const short = out[0 .. prefix.len + ellipsis.len];
        if (prefix.len == 0 or ctx.text_size(.ui, short).width <= available) return short;
        end = prefix.len - 1;
    }
    return ellipsis;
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

/// Read the displayed name after `image_id` validates the token.
pub fn chip_label(token: []const u8) []const u8 {
    assert(token.len > mention.TOK_PAD.len + mention.TOK_END.len + ID_BYTES);
    return token[mention.TOK_PAD.len .. token.len - mention.TOK_END.len - ID_BYTES];
}

pub const ChipLook = struct {
    pitch: f32,
    advance: f32,
    ink: ymui.command.ColorToken,
    tag: []const u8 = "chip",
    remove: ?ymui.Id = null,
};

pub const SentMarker = struct {
    start: u32,
    end: u32,
    number: u16,

    pub fn label(marker: SentMarker, buffer: *[9]u8) []const u8 {
        return std.mem.print(buffer, "Image {d}", .{marker.number}) catch unreachable;
    }
};

pub fn sent_marker(text: []const u8, from: u32) ?SentMarker {
    const prefix = "[Image #";
    var position = from;
    for (from..text.len) |_| {
        const found = std.mem.findPos(u8, text, position, prefix) orelse return null;
        const start: u32 = @intCast(found);
        position = start + @as(u32, prefix.len);
        var end = position;
        var number: u16 = 0;
        for (text[position..][0..@min(3, text.len - position)]) |byte| {
            if (!std.ascii.isDigit(byte)) break;
            number = number * 10 + (byte - '0');
            end += 1;
        }
        if (number > 0 and end < text.len and text[end] == ']') {
            return .{ .start = start, .end = end + 1, .number = number };
        }
    }
    return null;
}

pub fn sent_advance(measure: ymui.context.MeasureText, density: f32, name: []const u8) f32 {
    // Use the same token measure as the composer, without the space after the chip.
    var buffer: [mention.TOK_PAD.len + 9 + ID_BYTES + mention.TOK_END.len + 1]u8 = undefined;
    const token = chip_text(&buffer, .{ .lead = false, .name = name, .id = @fromBackingInt(0) });
    const bytes = token orelse unreachable;
    const width = measure.function(measure.renderer, .ui, bytes[0 .. bytes.len - 1]).width;
    return if (density > 0) @ceil(width * density - 0.01) / density else width;
}

/// The chip uses the line pitch with a one-point inset at each end. Center its ink
/// in that slot without the leading of a regular label.
pub fn draw_chip(
    ctx: *ymui.Context,
    id: ymui.Id,
    name: []const u8,
    look: ChipLook,
) ymui.context.Error!void {
    assert(ctx.metrics.unit == .pixel);
    assert(look.advance > 0);
    const scale = ctx.metrics.line / 20;
    const inset = @min(2 * scale, look.advance);
    const width = look.advance - inset;
    const height = look.pitch;
    const lead = ctx.text_size(.ui, mention.TOK_PAD).width;
    const options: ymui.element.BoxOptions = .{
        .width = .{ .fixed = width },
        .height = .{ .fixed = height },
        .fill = .accent,
        .radius = .inner,
        .border = .thin,
        .border_color = .accent,
        .overlay_border = true,
        .align_y = .center,
        .clip_x = true,
    };
    var border = ctx.options.theme.rgba(.accent);
    border.a = 90;
    try ctx.open(id, ymui.element.box_declaration(ctx, options), .{
        .tag = try ctx.add_tag(id, look.tag),
        .color = .accent,
        .border_color = .accent,
        .border_override = border,
        .border = .thin,
        .radius = .inner,
        .fill_alpha_max = 40,
        .paint_inset_y = scale,
    });
    _ = try ymui.box_begin(ctx, @src(), .{
        .width = .{ .fixed = lead },
        .height = .{ .fixed = height },
        .align_y = .center,
    });
    _ = try ymui.box_begin(ctx, @src(), .{ .width = .{ .fixed = 5 * scale } });
    ymui.box_end(ctx);
    if (look.remove == null) _ = try ymui.label(ctx, @src(), ymui.command.Icon.file.glyph(), .{
        .icon = .file,
        .file_icon = .image,
        .color = .accent,
        .wrap = .none,
    });
    ymui.box_end(ctx);
    _ = try ymui.label(ctx, @src(), name, .{
        .type_style = .editor,
        .color = look.ink,
        .wrap = .none,
    });
    if (look.remove) |remove| {
        // Replace the file icon while the pointer is over the chip. The advance stays fixed.
        var overlay = ymui.element.box_declaration(ctx, .{
            .width = .{ .fixed = lead },
            .height = .{ .fixed = height },
            .align_x = .center,
            .align_y = .center,
        });
        overlay.floating = .{ .attach_to = .parent };
        try ctx.open(remove, overlay, .{
            .tag = try ctx.add_tag(remove, "remove_image"),
            .semantic = .button,
        });
        _ = try ymui.label(ctx, @src(), ymui.command.Icon.close.glyph(), .{
            .icon = .close,
            .icon_size = .small,
            .color = .accent,
            .wrap = .none,
        });
        ctx.close();
    }
    ctx.close();
    _ = try ymui.box_begin(ctx, @src(), .{ .width = .{ .fixed = inset } });
    ymui.box_end(ctx);
}

/// A recalled or edited draft can have stored images whose chips are no longer in the text.
pub fn has_chip(images: *const Images, text: []const u8) bool {
    if (images.entries.len == 0) return false;
    var from: u32 = 0;
    for (0..text.len) |_| {
        const token = mention.chip_next(text, from) orelse break;
        if (images.image_id(text[token.start..token.end]) != null) return true;
        from = token.end;
    }
    return false;
}

const Scan = struct {
    bytes: u32 = 0,
    count: u8 = 0,
    ids: [COUNT_MAX]ImageId = undefined,
    names: [COUNT_MAX][]const u8 = undefined,

    fn index_of(scan_result: *const Scan, id: ImageId) ?usize {
        return std.mem.findScalar(ImageId, scan_result.ids[0..scan_result.count], id);
    }
};
const ScanError = error{ TooMany, TooLarge };

fn scan(images: *const Images, text: []const u8) ScanError!Scan {
    var result: Scan = .{};
    var from: u32 = 0;
    for (0..text.len) |_| {
        const token = mention.chip_next(text, from) orelse break;
        from = token.end;
        const id = images.image_id(text[token.start..token.end]) orelse continue;
        if (result.index_of(id) != null) continue;
        if (result.count == COUNT_MAX) return error.TooMany;
        const len = images.entries.items(.len)[@backingInt(id)];
        if (len > PROMPT_BYTES_MAX - result.bytes) return error.TooLarge;
        result.ids[result.count] = id;
        result.names[result.count] = text[token.start + mention.TOK_PAD.len .. token.end - mention.TOK_END.len - ID_BYTES];
        result.count += 1;
        result.bytes += len;
    }
    return result;
}

pub const PayloadError = ScanError || Allocator.Error;

/// Replace the chips with numbered text and encode images in the order of the chips.
pub fn payload(images: *const Images, arena: Allocator, text: []const u8) PayloadError!wire.Input {
    if (images.entries.len == 0) return .{ .text = text };
    const scanned = try images.scan(text);
    if (scanned.count == 0) return .{ .text = text };
    const attached = try arena.alloc(wire.Image, scanned.count);
    const encoder = std.base64.standard.Encoder;
    for (scanned.ids[0..scanned.count], attached) |id, *image| {
        const row = images.entries.get(@backingInt(id));
        const output = try arena.alloc(u8, encoder.calcSize(row.len));
        image.* = .{
            .mime_type = row.mime.name(),
            .base64 = encoder.encode(output, images.content(id)),
        };
    }
    // The reference trims ASCII space, leaving the no-break spaces in the chip intact.
    const body = std.mem.trim(u8, text, " \t\r\n");
    return .{ .text = try images.numbered(arena, body, &scanned, null), .images = attached };
}

fn numbered(
    images: *const Images,
    arena: Allocator,
    body: []const u8,
    scanned: *const Scan,
    marks: ?[]u8,
) Allocator.Error![]const u8 {
    var prose: std.Io.Writer.Allocating = .init(arena);
    var from: u32 = 0;
    var copied: u32 = 0;
    for (0..body.len) |_| {
        const token = mention.chip_next(body, from) orelse break;
        from = token.end;
        const id = images.image_id(body[token.start..token.end]) orelse continue;
        const index = scanned.index_of(id).?;
        prose.writer.writeAll(body[copied..token.start]) catch return error.OutOfMemory;
        if (marks) |bits| {
            const at = prose.written().len;
            bits[at / 8] |= @as(u8, 1) << @as(u3, @truncate(at));
        }
        prose.writer.print("[Image #{d}]", .{index + 1}) catch return error.OutOfMemory;
        copied = token.end;
    }
    prose.writer.writeAll(body[copied..]) catch return error.OutOfMemory;
    return prose.written();
}

pub const Named = struct { name: []const u8, data: []const u8 };
pub const SavedDraft = struct {
    text: []const u8,
    attachments: []const Named,
    /// One bit per byte. A set bit identifies an attachment, not a typed image label.
    marks: ?[]const u8 = null,
};

/// The database stores the numbered text and the original named blobs, not transient IDs.
pub fn pack_draft(
    images: *const Images,
    arena: Allocator,
    text: []const u8,
) PayloadError!?SavedDraft {
    const scanned = try images.scan(text);
    if (scanned.count == 0) return null;
    const attachments = try arena.alloc(Named, scanned.count);
    for (attachments, 0..) |*attachment, index| attachment.* = .{
        .name = scanned.names[index],
        .data = images.content(scanned.ids[index]),
    };
    comptime assert(mention.TOK_PAD.len + ID_BYTES + mention.TOK_END.len >= "[Image #8]".len);
    const marks = try arena.alloc(u8, @divCeil(text.len, 8));
    @memset(marks, 0);
    const numbered_text = try images.numbered(arena, text, &scanned, marks);
    return .{
        .text = numbered_text,
        .attachments = attachments,
        .marks = marks[0..@divCeil(numbered_text.len, 8)],
    };
}

pub fn unpack_draft(
    images: *Images,
    gpa: Allocator,
    arena: Allocator,
    saved: SavedDraft,
    text_bytes_max: u32,
) Error![]const u8 {
    if (saved.attachments.len > COUNT_MAX) return error.TooMany;
    if (saved.text.len > text_bytes_max) return error.NoRoom;
    if (saved.marks) |bits| {
        if (bits.len != @divCeil(saved.text.len, 8)) return error.Unreadable;
    }
    const entries_before = images.entries.len;
    const bytes_before = images.bytes.items.len;
    errdefer {
        images.entries.shrinkRetainingCapacity(entries_before);
        images.bytes.shrinkRetainingCapacity(bytes_before);
    }
    var buffer: [COUNT_MAX][mention.LABEL_BYTES_MAX + 16]u8 = undefined;
    var tokens: [COUNT_MAX][]const u8 = @splat("");
    var result: std.ArrayList(u8) = .empty;
    var copied: usize = 0;
    const prefix = "[Image #";
    const marker_len = prefix.len + 2;
    for (0..saved.text.len) |at| {
        if (at < copied or marker_len > saved.text.len - at) continue;
        if (saved.marks) |bits| {
            if ((bits[at / 8] >> @as(u3, @truncate(at))) & 1 == 0) continue;
        }
        const marker = saved.text[at..][0..marker_len];
        if (!std.mem.startsWith(u8, marker, prefix) or marker[marker_len - 1] != ']') continue;
        const index = marker[prefix.len] -% '1';
        if (index >= saved.attachments.len) continue;
        if (tokens[index].len == 0) {
            const attachment = saved.attachments[index];
            const chip = try images.insert(gpa, &buffer[index], .{
                .text = "",
                .caret = 0,
                .source = attachment.name,
                .data = attachment.data,
            });
            tokens[index] = chip[0 .. chip.len - 1];
        }
        if (result.items.len + at - copied + tokens[index].len > text_bytes_max)
            return error.NoRoom;
        try result.appendSlice(arena, saved.text[copied..at]);
        try result.appendSlice(arena, tokens[index]);
        copied = at + marker_len;
    }
    if (result.items.len + saved.text.len - copied > text_bytes_max) return error.NoRoom;
    try result.appendSlice(arena, saved.text[copied..]);
    return result.items;
}

pub const Draft = struct { text: []const u8, caret: u32 };

/// The saved draft format is text only. An image ID is not valid in another GUI process.
pub fn draft_text(images: *const Images, arena: Allocator, draft: Draft) Allocator.Error!Draft {
    var from: u32 = 0;
    var copied: u32 = 0;
    var removed: u32 = 0;
    var result: std.ArrayList(u8) = .empty;
    for (0..draft.text.len) |_| {
        const token = mention.chip_next(draft.text, from) orelse break;
        from = token.end;
        if (images.image_id(draft.text[token.start..token.end]) == null) continue;
        try result.appendSlice(arena, draft.text[copied..token.start]);
        removed += @min(token.end, draft.caret) -| token.start;
        copied = token.end;
    }
    if (copied == 0) return draft;
    try result.appendSlice(arena, draft.text[copied..]);
    return .{ .text = result.items, .caret = draft.caret - removed };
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

const testing = std.testing;
const PNG_TEST = "\x89PNG\r\n\x1a\n";
const JPEG_TEST = "\xff\xd8\xff";

fn test_chip(images: *Images, scratch: []u8, data: []const u8) Error![]const u8 {
    return images.insert(testing.allocator, scratch, .{
        .source = "same-name.png",
        .data = data,
        .text = "",
        .caret = 0,
    });
}

test "composer images: the reference numbers unique images in first-use order" {
    var images: Images = .empty;
    defer images.deinit(testing.allocator);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var first_buffer: [mention.CHIP_BYTES_MAX + 2]u8 = undefined;
    var second_buffer: [mention.CHIP_BYTES_MAX + 2]u8 = undefined;
    const first = try test_chip(&images, &first_buffer, PNG_TEST);
    const second = try test_chip(&images, &second_buffer, JPEG_TEST);
    const text = try alloc.print("\tsee {s}and {s}or {s}\n", .{ second, first, second });
    const input = try images.payload(alloc, text);
    try testing.expectEqualStrings("see [Image #1] and [Image #2] or [Image #1]", input.text);
    const packed_images = input.images orelse return error.ExpectedImages;
    try testing.expectEqual(2, packed_images.len);
    try testing.expectEqualStrings("image/jpeg", packed_images[0].mime_type);
    try testing.expectEqualStrings("/9j/", packed_images[0].base64);
    try testing.expectEqualStrings("image/png", packed_images[1].mime_type);
    try testing.expectEqualStrings("iVBORw0KGgo=", packed_images[1].base64);
    const after_delete = try images.payload(alloc, "see no image");
    try testing.expectEqual(null, after_delete.images);
    try testing.expectEqualStrings("see no image", after_delete.text);
}

test "composer images: a failed image does not enter the store" {
    var images: Images = .empty;
    defer images.deinit(testing.allocator);
    var scratch: [mention.CHIP_BYTES_MAX + 2]u8 = undefined;
    try testing.expectError(error.NotImage, test_chip(&images, &scratch, "not a PNG"));
    try testing.expectError(error.Unreadable, test_chip(&images, &scratch, ""));
    try testing.expectError(error.NoRoom, test_chip(&images, scratch[0..1], PNG_TEST));
    try testing.expectEqual(0, images.entries.len);
    try testing.expectEqual(0, images.bytes.items.len);
}

test "composer images: the count cap rejects a ninth image" {
    var images: Images = .empty;
    defer images.deinit(testing.allocator);
    const chip_bytes = mention.CHIP_BYTES_MAX + 2;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    var scratch: [chip_bytes]u8 = undefined;
    for (0..COUNT_MAX) |_| {
        const chip = try test_chip(&images, &scratch, PNG_TEST);
        try text.appendSlice(testing.allocator, chip);
    }
    try testing.expectError(error.TooMany, images.insert(testing.allocator, &scratch, .{
        .source = null,
        .data = PNG_TEST,
        .text = text.items,
        .caret = @intCast(text.items.len),
    }));
    try testing.expectEqual(COUNT_MAX, images.entries.len);
}

test "composer images: image bytes over the prompt cap are refused" {
    var images: Images = .empty;
    defer images.deinit(testing.allocator);
    const data = try testing.allocator.alloc(u8, PROMPT_BYTES_MAX + 1);
    defer testing.allocator.free(data);
    @memcpy(data[0..PNG_TEST.len], PNG_TEST);
    var scratch: [mention.CHIP_BYTES_MAX + 2]u8 = undefined;
    try testing.expectError(error.TooLarge, test_chip(&images, &scratch, data));
}

test "composer images: a persisted text draft does not refer to an in-memory image ID" {
    var images: Images = .empty;
    defer images.deinit(testing.allocator);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var scratch: [mention.CHIP_BYTES_MAX + 2]u8 = undefined;
    const token = try test_chip(&images, &scratch, PNG_TEST);
    const text = try arena.allocator().print("{s}after", .{token});
    const draft = try images.draft_text(arena.allocator(), .{
        .text = text,
        .caret = @intCast(text.len - 1),
    });
    try testing.expectEqualStrings(" after", draft.text);
    try testing.expectEqual(5, draft.caret);
}
