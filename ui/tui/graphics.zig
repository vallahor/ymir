//! Images on the terminal screen. A row of an image is one marked cell in the lines of its item,
//! so that scroll, wrap, clip and overlay treat it as text. After the frame is painted,
//! `present` takes the marks out of the grid and compares the images that they place with those
//! on the screen: only a change writes bytes, and the pixels go to the terminal once (kitty) or
//! once per position (iTerm2, which has no stored images).
//!
//! The images on the screen at exit stay in the terminal with the transcript. Each run draws its
//! ids from `run_id_base`, so that a later run in the same window does not replace them.
const std = @import("std");
const ymir_client = @import("ymir_client");
const image_shrink = @import("image_shrink");
const cells = @import("cells.zig");
const input = @import("input.zig");
const screen = @import("screen.zig");
const tty = @import("tty.zig");

const prompt_image = ymir_client.prompt_image;
const timeline = ymir_client.timeline;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const assert = std.debug.assert;
const Images = @This();

/// The images of one session that can be drawn; a later one shows its text line only.
pub const ENTRIES_MAX = 256;
/// The images on one screen.
pub const PLACED_MAX = 32;
/// The size of a drawn image, in cells.
pub const COLS_MAX = 60;
pub const ROWS_MAX = 12;
/// The longest side of the copy that the terminal gets, in pixels.
pub const THUMB_SIDE_MAX = 800;
/// The copies kept for iTerm2, which needs the bytes again when an image moves.
pub const THUMBS_BYTES_MAX: usize = 16 << 20;
/// An image that no decoder here reads (WebP) goes to iTerm2 as it is, up to this size.
pub const ORIGINAL_BYTES_MAX: usize = 1 << 20;
/// The image files whose header is known; a later one takes the place of the oldest.
const FILES_MAX = 256;
/// The part of a file or of an attachment that is read to find its pixel size.
const HEADER_BYTES_MAX = 256 << 10;
/// The base64 bytes of one kitty graphics command.
const KITTY_CHUNK_BYTES = 4096;
const NAME_BYTES_MAX = 128;

comptime {
    // An id is the base plus a slot: the slots of two bases never meet.
    assert(ENTRIES_MAX == 256);
    assert(ORIGINAL_BYTES_MAX <= THUMBS_BYTES_MAX);
}

/// The kitty image ids of one run: 22 random bits above the 8 bits of the slot. The fixed high
/// bit keeps them away from the small ids that other programs count up from 1.
pub fn run_id_base(random: u32) u32 {
    return 0x4000_0000 | (random & 0x3fff_ff00);
}

/// What the first bytes of an image say.
const Header = struct {
    mime: ?prompt_image.Mime,
    size: ?prompt_image.Size,

    fn of(data: []const u8) Header {
        return .{ .mime = .sniff(data), .size = prompt_image.pixel_size(data) };
    }
};

/// The header of a file as it was at the last read; another stat makes a new read.
const KnownFile = struct {
    path_hash: u64,
    inode: std.Io.File.INode,
    bytes: u64,
    modified: std.Io.Timestamp,
    header: Header,
    /// The key of its entry: the hash of the path and of the header bytes.
    key: u64,
};

/// How the terminal draws an image. `none`: the text line stands for it.
pub const Protocol = enum { none, kitty, iterm2 };

/// The protocol that the answers of the terminal prove.
pub fn protocol_of(kitty_graphics: bool, terminal: input.Terminal) Protocol {
    if (kitty_graphics) return .kitty;
    return switch (terminal) {
        .iterm2, .wezterm => .iterm2,
        .other => .none,
    };
}

/// The size of a cell in pixels; the default is for a terminal that does not say it.
pub const CellPixels = struct {
    w: u16 = 8,
    h: u16 = 16,

    pub fn of(size: tty.CellSize) CellPixels {
        if (size.columns == 0 or size.rows == 0) return .{};
        const w = size.width_px / size.columns;
        const h = size.height_px / size.rows;
        return if (w > 0 and h > 0) .{ .w = w, .h = h } else .{};
    }
};

/// What decides the rows that an image takes: a cached row is good for one look.
pub const Look = struct { protocol: Protocol = .none, cell: CellPixels = .{} };

const Source = union(enum) {
    /// The image `ordinal` (1-based) of the user message `row`.
    prompt: struct { row: u32, ordinal: u32 },
    /// A file; the path belongs to the entry.
    file: []const u8,
};

const Entry = struct {
    key: u64,
    source: Source,
    size: prompt_image.Size,
    /// The PNG copy (or the file itself for iTerm2) and its size; empty: not made yet.
    thumb: []u8 = &.{},
    thumb_size: prompt_image.Size = .{ .w = 0, .h = 0 },
    /// The terminal has the pixels (kitty).
    sent: bool = false,
    failed: bool = false,
};

const Placement = struct {
    slot: u16,
    x: u16,
    /// The screen row of the first image row; negative: above the screen.
    top: i32,
    cols: u8,
    rows: u8,
    /// The image rows `first` to `end` show.
    first: u8,
    end: u8,
    id: u32 = 0,

    fn same_spot(a: Placement, b: Placement) bool {
        return a.slot == b.slot and a.x == b.x and a.top == b.top and
            a.cols == b.cols and a.rows == b.rows;
    }

    fn whole(placement: Placement) bool {
        return placement.first == 0 and placement.end == placement.rows;
    }
};

protocol: Protocol = .none,
cell: CellPixels = .{},
/// Reads the image files; null: no file is read and a file shows its text line only.
io: ?std.Io = null,
session_serial: u64 = 0,
/// The kitty id of slot 0; `start_run` gives each run its own.
id_base: u32 = 0x594d_0000,
entries: std.ArrayList(Entry) = .empty,
files: std.ArrayList(KnownFile) = .empty,
files_oldest: u32 = 0,
thumbs_bytes: usize = 0,
placed: [PLACED_MAX]Placement = undefined,
placed_len: u32 = 0,
next_id: u32 = 1,

pub fn deinit(images: *Images, gpa: Allocator) void {
    images.free_entries(gpa);
    images.entries.deinit(gpa);
    images.files.deinit(gpa);
    images.* = undefined;
}

/// Call it before the first frame: the ids of this run do not meet those of another one.
pub fn start_run(images: *Images, io: std.Io) void {
    assert(images.entries.items.len == 0);
    var random: [4]u8 = undefined;
    io.random(&random);
    images.id_base = run_id_base(@bitCast(random));
}

pub fn look(images: *const Images) Look {
    return .{ .protocol = images.protocol, .cell = images.cell };
}

fn free_entries(images: *Images, gpa: Allocator) void {
    for (images.entries.items) |*entry| {
        gpa.free(entry.thumb);
        switch (entry.source) {
            .prompt => {},
            .file => |path| gpa.free(path),
        }
    }
    images.entries.clearRetainingCapacity();
    images.thumbs_bytes = 0;
}

/// Where an image goes in the lines: its entry and its size in cells.
const Box = struct { slot: u16, cols: u8, rows: u8 };

fn box(images: *const Images, slot: u16, width: u16) Box {
    const size = images.entries.items[slot].size;
    const cell_w: u64 = @max(images.cell.w, 1);
    const cell_h: u64 = @max(images.cell.h, 1);
    // A window too narrow for an image gives a box of one column: `draw_rows` leaves it out.
    const cols_max: u64 = std.math.clamp(width, 1, COLS_MAX);
    // The box in pixels; an image is made smaller, never larger.
    var w: u64 = size.w;
    var h: u64 = size.h;
    if (w > cols_max * cell_w) {
        h = @max(1, h * cols_max * cell_w / w);
        w = cols_max * cell_w;
    }
    if (h > ROWS_MAX * cell_h) {
        w = @max(1, w * ROWS_MAX * cell_h / h);
        h = ROWS_MAX * cell_h;
    }
    return .{
        .slot = slot,
        .cols = @intCast(@min(cols_max, @divCeil(w, cell_w))),
        .rows = @intCast(@min(ROWS_MAX, @divCeil(h, cell_h))),
    };
}

fn find(images: *const Images, key: u64) ?u16 {
    for (images.entries.items, 0..) |entry, slot| {
        if (entry.key == key) return @intCast(slot);
    }
    return null;
}

fn drawable(images: *const Images, mime: prompt_image.Mime) bool {
    return switch (images.protocol) {
        .none => false,
        // Only PNG goes to kitty, and stb does not decode WebP.
        .kitty => mime != .webp,
        .iterm2 => true,
    };
}

/// The first bytes of a base64 text, enough for the size.
fn decode_header(arena: Allocator, base64: []const u8) Allocator.Error!?[]u8 {
    const whole = base64[0 .. base64.len - base64.len % 4];
    return decode(arena, whole[0..@min(whole.len, HEADER_BYTES_MAX / 3 * 4)]);
}

fn decode(arena: Allocator, base64: []const u8) Allocator.Error!?[]u8 {
    const decoder = std.base64.standard.Decoder;
    const length = decoder.calcSizeForSlice(base64) catch return null;
    const bytes = try arena.alloc(u8, length);
    decoder.decode(bytes, base64) catch return null;
    return bytes;
}

/// The images of a user message, below its text: a text line and the image for each.
pub fn draw_prompt_images(
    lines: *screen.Lines,
    gpa: Allocator,
    row: timeline.RowView,
) screen.UsageError!void {
    if (row.images.len == 0) return;
    const arena = lines.output.allocator;
    var names = std.mem.splitScalar(u8, row.image_names, '\n');
    var list = std.mem.splitScalar(u8, row.images, '\n');
    var ordinal: u32 = 0;
    while (list.next()) |base64| {
        ordinal += 1;
        const header: Header = .of(try decode_header(arena, base64) orelse "");
        var label_buffer: [32]u8 = undefined;
        const label = std.mem.print(&label_buffer, "[Image #{d}]", .{ordinal}) catch unreachable;
        try draw_text_line(lines, label, names.next() orelse "", header);
        const images = lines.images orelse continue;
        const mime = header.mime orelse continue;
        const size = header.size orelse continue;
        if (!images.drawable(mime)) continue;
        const source: Source = .{ .prompt = .{ .row = row.index, .ordinal = ordinal } };
        const key = std.hash.Wyhash.hash(0, base64);
        if (images.find(key)) |slot| {
            images.entries.items[slot].source = source;
            try draw_rows(lines, images.box(slot, lines.width -| 4));
        } else if (images.entries.items.len < ENTRIES_MAX) {
            try images.entries.append(gpa, .{ .key = key, .source = source, .size = size });
            const slot: u16 = @intCast(images.entries.items.len - 1);
            try draw_rows(lines, images.box(slot, lines.width -| 4));
        }
    }
}

/// The image that a finished read returned, below the row of the tool.
pub fn draw_read_image(
    lines: *screen.Lines,
    gpa: Allocator,
    cwd: []const u8,
    row: timeline.RowView,
) screen.UsageError!void {
    if (row.kind != .tool_call or row.detail != .tool) return;
    if (row.detail.tool.verb != .read or row.state != .completed) return;
    if (!prompt_image.path_is_image(row.subject)) return;
    const images = lines.images orelse return;
    const io = images.io orelse return;
    const arena = lines.output.allocator;
    const path = try std.fs.path.resolve(arena, &.{ cwd, row.subject });
    if (!std.fs.path.isAbsolute(path)) return;
    const file = try images.known_file(gpa, arena, io, path) orelse return;
    const size = file.header.size orelse return;
    try draw_text_line(lines, std.fs.path.basename(path), "", file.header);
    const mime = file.header.mime orelse return;
    if (!images.drawable(mime)) return;
    const slot = images.find(file.key) orelse slot: {
        if (images.entries.items.len >= ENTRIES_MAX) return;
        const owned = try gpa.dupe(u8, path);
        errdefer gpa.free(owned);
        try images.entries.append(gpa, .{
            .key = file.key,
            .source = .{ .file = owned },
            .size = size,
        });
        break :slot @as(u16, @intCast(images.entries.items.len - 1));
    };
    try draw_rows(lines, images.box(slot, lines.width -| 4));
}

/// The header of the file at `path`. A row that runs draws at each frame: only a file that is new
/// or changed is opened. Null: the file cannot be read.
fn known_file(
    images: *Images,
    gpa: Allocator,
    arena: Allocator,
    io: std.Io,
    path: []const u8,
) Allocator.Error!?KnownFile {
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch return null;
    const path_hash = std.hash.Wyhash.hash(1, path);
    const at: ?usize = for (images.files.items, 0..) |file, index| {
        if (file.path_hash == path_hash) break index;
    } else null;
    if (at) |index| {
        const file = images.files.items[index];
        if (file.inode == stat.inode and file.bytes == stat.size and
            file.modified.nanoseconds == stat.mtime.nanoseconds) return file;
    }
    const data = try read_header(arena, io, path) orelse return null;
    const file: KnownFile = .{
        .path_hash = path_hash,
        .inode = stat.inode,
        .bytes = stat.size,
        .modified = stat.mtime,
        .header = .of(data),
        // The header is in the key: a file written again is another image.
        .key = std.hash.Wyhash.hash(path_hash, data),
    };
    if (at) |index| {
        images.files.items[index] = file;
    } else if (images.files.items.len < FILES_MAX) {
        try images.files.append(gpa, file);
    } else {
        images.files.items[images.files_oldest] = file;
        images.files_oldest = (images.files_oldest + 1) % FILES_MAX;
    }
    return file;
}

fn read_header(arena: Allocator, io: std.Io, path: []const u8) Allocator.Error!?[]u8 {
    const file = prompt_image.open_regular_file(io, path) catch return null;
    defer file.close(io);
    const buffer = try arena.alloc(u8, HEADER_BYTES_MAX);
    const length = file.readPositionalAll(io, buffer, 0) catch return null;
    return buffer[0..length];
}

/// `[Image #1] shot.png · PNG · 640×480`: all that a terminal with no images shows.
fn draw_text_line(
    lines: *screen.Lines,
    label: []const u8,
    name: []const u8,
    header: Header,
) !void {
    var buffer: [NAME_BYTES_MAX * 2 + 96]u8 = undefined;
    var out: Writer = .fixed(&buffer);
    write_text_line(&out, label, name, header) catch |err| switch (err) {
        // The buffer holds the longest line.
        error.WriteFailed => unreachable,
    };
    if (lines.width > 4) try lines.put_spaces(2, .{});
    try lines.put(out.buffered(), .{ .fg = lines.palette.muted }, false);
    try lines.newline();
}

fn write_text_line(
    out: *Writer,
    label: []const u8,
    name: []const u8,
    header: Header,
) Writer.Error!void {
    var label_buffer: [NAME_BYTES_MAX]u8 = undefined;
    var name_buffer: [NAME_BYTES_MAX]u8 = undefined;
    try out.writeAll(safe_name(&label_buffer, label));
    if (name.len > 0) try out.print(" {s}", .{safe_name(&name_buffer, name)});
    if (header.mime) |mime| try out.print(" · {s}", .{type_name(mime)});
    if (header.size) |size| try out.print(" · {d}×{d}", .{ size.w, size.h });
}

pub fn type_name(mime: prompt_image.Mime) []const u8 {
    return switch (mime) {
        .png => "PNG",
        .jpeg => "JPEG",
        .gif => "GIF",
        .webp => "WebP",
    };
}

/// `name` with no byte that a terminal obeys: a control character, a C1 character, a character
/// that changes the text direction or a broken UTF-8 byte becomes `_`. A long name is cut.
pub fn safe_name(buffer: []u8, name: []const u8) []const u8 {
    var length: usize = 0;
    var at: usize = 0;
    while (at < name.len) {
        const size = std.unicode.utf8ByteSequenceLength(name[at]) catch 1;
        const end = @min(name.len, at + size);
        // `utf8Decode` takes a lone byte as it is and asserts a whole sequence.
        const point: ?u21 = if (std.unicode.utf8ValidateSlice(name[at..end]))
            std.unicode.utf8Decode(name[at..end]) catch null
        else
            null;
        const safe = if (point) |p| switch (p) {
            0...0x1f, 0x7f...0x9f => false,
            0x061c, 0x200e, 0x200f, 0x2028...0x202e, 0x2066...0x2069 => false,
            else => true,
        } else false;
        const shown = if (safe) name[at..end] else "_";
        if (length + shown.len > buffer.len) break;
        @memcpy(buffer[length..][0..shown.len], shown);
        length += shown.len;
        at = if (point == null) at + 1 else end;
    }
    return buffer[0..length];
}

/// One line per image row, each with its mark. The text of these lines is blank.
fn draw_rows(lines: *screen.Lines, image: Box) !void {
    if (lines.width < 5) return;
    for (0..image.rows) |index| {
        // Only a cell: the text that goes to the scrollback stays an empty line.
        try lines.record_blank(2, mark(image, @intCast(index)));
        try lines.newline();
    }
}

fn mark(image: Box, index: u8) cells.Style {
    return .{
        .fg = .rgb(@intCast(image.slot >> 8), @truncate(image.slot), index),
        .underline_color = .rgb(image.cols, image.rows, 0),
        .mods = .{ .image = true },
    };
}

/// Takes the marks out of `back` and returns the images that they place.
fn collect(back: *cells.Buffer, found: *[PLACED_MAX]Placement) []Placement {
    var count: u32 = 0;
    const styles = back.cells.items(.style);
    for (styles, 0..) |*style, position| {
        if (!style.mods.image) continue;
        const marked = style.*;
        style.* = .{};
        const x: u16 = @intCast(position % back.cols);
        const y: i32 = @intCast(position / back.cols);
        const index = marked.fg.b;
        const next: Placement = .{
            .slot = (@as(u16, marked.fg.r) << 8) | marked.fg.g,
            .x = x,
            .top = y - index,
            .cols = @intCast(@min(marked.underline_color.r, back.cols - x)),
            .rows = marked.underline_color.g,
            .first = index,
            .end = index + 1,
        };
        for (found[0..count]) |*placement| {
            if (!placement.same_spot(next) or placement.end != index) continue;
            placement.end = index + 1;
            break;
        } else if (count < PLACED_MAX) {
            found[count] = next;
            count += 1;
        }
    }
    return found[0..count];
}

/// What the terminal did with the last frame before this one is drawn.
pub const Moved = struct {
    /// The whole screen is erased.
    clear: bool,
    /// The rows that the screen scrolled up.
    scrolled: u32,
};

/// The bytes of a frame: `before` goes out before the text, `after` behind it.
pub const Update = struct { before: []const u8 = "", after: []const u8 = "" };

/// Finds the images of `back`, removes its marks and returns the bytes that change the screen.
/// `front` holds the cells that the terminal shows; the cells of a removed image become blank.
pub fn present(
    images: *Images,
    gpa: Allocator,
    arena: Allocator,
    source: *const timeline.Timeline,
    front: *cells.Buffer,
    back: *cells.Buffer,
    moved: Moved,
) (Allocator.Error || Writer.Error)!Update {
    if (images.protocol == .none) return .{};
    var found_buffer: [PLACED_MAX]Placement = undefined;
    const found = collect(back, &found_buffer);
    var before: Writer.Allocating = .init(arena);
    var after: Writer.Allocating = .init(arena);
    if (moved.clear and images.protocol == .kitty and images.entries.items.len > 0) {
        try before.writer.writeAll("\x1b_Ga=d,d=a,q=2\x1b\\");
    }
    if (moved.clear) images.placed_len = 0;
    images.scroll(moved.scrolled);

    var kept: [PLACED_MAX]bool = @splat(false);
    for (images.placed[0..images.placed_len]) |old| {
        const at = for (found, 0..) |new, index| {
            if (!kept[index] and stays(images.protocol, old, new, front, back)) break index;
        } else {
            try images.remove(&before.writer, old, front);
            continue;
        };
        kept[at] = true;
        found[at].id = old.id;
    }
    var count: u32 = 0;
    for (found, 0..) |*placement, index| {
        if (!kept[index]) {
            placement.id = images.next_id;
            const drawn = try images.place(gpa, arena, source, &after.writer, placement.*);
            switch (drawn) {
                .drawn => images.next_id +%= 1,
                .cut => continue,
                .failed => {
                    put_failure(back, placement.*);
                    continue;
                },
            }
            if (images.next_id == 0) images.next_id = 1;
        }
        images.placed[count] = placement.*;
        count += 1;
    }
    images.placed_len = count;
    return .{ .before = before.written(), .after = after.written() };
}

/// The entries of another session go; the terminal frees their pixels. Call it before the
/// lines of the new session are made: their marks name the new entries.
pub fn sync_session(
    images: *Images,
    gpa: Allocator,
    serial: u64,
    front: *cells.Buffer,
    out: *Writer,
) Writer.Error!void {
    if (images.session_serial == serial) return;
    images.session_serial = serial;
    for (images.placed[0..images.placed_len]) |old| try images.remove(out, old, front);
    images.placed_len = 0;
    try images.free_pixels(out);
    images.free_entries(gpa);
}

/// The bytes that take every image of ymir off the terminal.
fn free_pixels(images: *Images, out: *Writer) Writer.Error!void {
    for (images.entries.items, 0..) |*entry, slot| {
        if (!entry.sent) continue;
        try out.print("\x1b_Ga=d,d=I,i={d},q=2\x1b\\", .{images.id_base + slot});
        entry.sent = false;
    }
}

/// The images go up with the text; one that left the screen belongs to the scrollback.
fn scroll(images: *Images, scrolled: u32) void {
    if (scrolled == 0) return;
    var count: u32 = 0;
    for (images.placed[0..images.placed_len]) |old| {
        var placement = old;
        placement.top -|= @intCast(@min(scrolled, std.math.maxInt(i32)));
        if (placement.top +| placement.end <= 0) continue;
        images.placed[count] = placement;
        count += 1;
    }
    images.placed_len = count;
}

/// True when the terminal already shows `new`: the same place, and no more of it than before.
fn stays(
    protocol: Protocol,
    old: Placement,
    new: Placement,
    front: *const cells.Buffer,
    back: *const cells.Buffer,
) bool {
    if (!old.same_spot(new) or old.end != new.end or old.first > new.first) return false;
    // The rows that the terminal scrolled off, and no other, are gone.
    if (old.first != new.first and new.top + new.first != 0) return false;
    if (protocol != .iterm2) return true;
    // A cell that is written again erases that part of an iTerm2 image.
    for (new.first..new.end) |index| {
        const y: usize = @intCast(new.top + @as(i32, @intCast(index)));
        const start = y * back.cols + new.x;
        for (start..start + new.cols) |position| {
            const shown = front.cells.get(position);
            const wanted = back.cells.get(position);
            if (!shown.style.eql(wanted.style)) return false;
            if (!std.meta.eql(shown.text, wanted.text)) return false;
        }
    }
    return true;
}

fn remove(
    images: *const Images,
    out: *Writer,
    old: Placement,
    front: *cells.Buffer,
) Writer.Error!void {
    switch (images.protocol) {
        .none => {},
        .kitty => try out.print("\x1b_Ga=d,d=i,i={d},p={d},q=2\x1b\\", .{
            images.id_base + old.slot, old.id,
        }),
        // The image is in the cells: erase them.
        .iterm2 => for (old.first..old.end) |index| {
            const y = old.top + @as(i32, @intCast(index));
            if (y < 0 or y >= front.rows or old.x >= front.cols) continue;
            const cols = @min(old.cols, front.cols - old.x);
            try out.print("\x1b[0m\x1b[{d};{d}H\x1b[{d}X", .{ y + 1, old.x + 1, cols });
            for (0..cols) |offset| {
                front.put(old.x + @as(i32, @intCast(offset)), y, .blank, 1, .{});
            }
        },
    }
}

const Drawn = enum { drawn, cut, failed };

fn place(
    images: *Images,
    gpa: Allocator,
    arena: Allocator,
    source: *const timeline.Timeline,
    out: *Writer,
    placement: Placement,
) (Allocator.Error || Writer.Error)!Drawn {
    if (placement.slot >= images.entries.items.len) return .failed;
    // iTerm2 cannot draw a part of an image: it waits until the whole image shows.
    if (images.protocol == .iterm2 and !placement.whole()) return .cut;
    const entry = &images.entries.items[placement.slot];
    if (entry.failed) return .failed;
    if (!entry.sent and entry.thumb.len == 0) {
        if (!try images.make_thumb(gpa, arena, source, entry)) {
            entry.failed = true;
            return .failed;
        }
    }
    const x = placement.x + 1;
    const y = placement.top + placement.first + 1;
    assert(y > 0);
    switch (images.protocol) {
        .none => unreachable,
        .kitty => {
            const id = images.id_base + placement.slot;
            if (!entry.sent) {
                try write_kitty_pixels(out, id, entry.thumb);
                entry.sent = true;
                images.drop_thumb(gpa, entry);
            }
            try out.print("\x1b[{d};{d}H\x1b_Ga=p,i={d},p={d},c={d},r={d},C=1,q=2", .{
                y, x, id, placement.id, placement.cols, placement.end - placement.first,
            });
            if (!placement.whole()) {
                const from = entry.thumb_size.h * placement.first / placement.rows;
                const to = entry.thumb_size.h * placement.end / placement.rows;
                try out.print(",x=0,y={d},w={d},h={d}", .{
                    from, entry.thumb_size.w, @max(1, to - from),
                });
            }
            try out.writeAll("\x1b\\");
        },
        .iterm2 => {
            try out.print("\x1b[{d};{d}H\x1b]1337;File=inline=1;size={d};width={d};" ++
                "height={d};preserveAspectRatio=0;doNotMoveCursor=1:", .{
                y, x, entry.thumb.len, placement.cols, placement.rows,
            });
            try std.base64.standard.Encoder.encodeWriter(out, entry.thumb);
            try out.writeAll("\x07");
        },
    }
    return .drawn;
}

fn write_kitty_pixels(out: *Writer, id: u32, png: []const u8) Writer.Error!void {
    const chunk_bytes = KITTY_CHUNK_BYTES / 4 * 3;
    var at: usize = 0;
    while (at < png.len) : (at += chunk_bytes) {
        const end = @min(png.len, at + chunk_bytes);
        const more: u8 = if (end < png.len) 1 else 0;
        if (at == 0) {
            try out.print("\x1b_Ga=t,f=100,t=d,i={d},q=2,m={d};", .{ id, more });
        } else {
            try out.print("\x1b_Gq=2,m={d};", .{more});
        }
        try std.base64.standard.Encoder.encodeWriter(out, png[at..end]);
        try out.writeAll("\x1b\\");
    }
}

/// Makes the copy that the terminal gets; false: the source is gone, no decoder reads it or it
/// is too large.
fn make_thumb(
    images: *Images,
    gpa: Allocator,
    arena: Allocator,
    source: *const timeline.Timeline,
    entry: *Entry,
) Allocator.Error!bool {
    const data = try images.load(arena, source, entry.*) orelse return false;
    const small = try image_shrink.thumbnail(gpa, data, THUMB_SIDE_MAX);
    const bytes = small orelse original: {
        if (images.protocol != .iterm2 or data.len > ORIGINAL_BYTES_MAX) return false;
        const size = prompt_image.pixel_size(data) orelse return false;
        if (@as(u64, size.w) * size.h > image_shrink.DECODE_PIXELS_MAX) return false;
        break :original try gpa.dupe(u8, data);
    };
    if (bytes.len > THUMBS_BYTES_MAX) {
        gpa.free(bytes);
        return false;
    }
    if (images.thumbs_bytes + bytes.len > THUMBS_BYTES_MAX) {
        for (images.entries.items) |*other| images.drop_thumb(gpa, other);
    }
    entry.thumb = bytes;
    entry.thumb_size = prompt_image.pixel_size(bytes) orelse entry.size;
    images.thumbs_bytes += bytes.len;
    return true;
}

fn drop_thumb(images: *Images, gpa: Allocator, entry: *Entry) void {
    images.thumbs_bytes -= entry.thumb.len;
    gpa.free(entry.thumb);
    entry.thumb = &.{};
}

fn load(
    images: *const Images,
    arena: Allocator,
    source: *const timeline.Timeline,
    entry: Entry,
) Allocator.Error!?[]const u8 {
    switch (entry.source) {
        .prompt => |from| {
            if (from.row >= source.row_count()) return null;
            const row = source.row(from.row);
            const base64 = timeline.user_image(row.images, from.ordinal) orelse return null;
            if (std.hash.Wyhash.hash(0, base64) != entry.key) return null;
            return decode(arena, base64);
        },
        .file => |path| {
            const io = images.io orelse return null;
            return prompt_image.read_file(io, arena, path) catch |err| switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => null,
            };
        },
    }
}

fn put_failure(back: *cells.Buffer, placement: Placement) void {
    const y = placement.top + placement.first;
    for ("(the image cannot be drawn)", 0..) |byte, offset| {
        const x = placement.x + @as(i32, @intCast(offset));
        if (x >= back.cols) break;
        back.put(x, y, .codepoint(byte), 1, .{ .mods = .{ .dim = true } });
    }
}

test {
    _ = @import("graphics_test.zig");
}
