//! The cell buffer of the TUI: one frame of the screen in parallel arrays (text, width,
//! style). Graphemes of one codepoint sit in the cell; longer clusters go into one shared
//! byte array of the buffer, and the cell holds their offset. Links are a URL table of the
//! buffer; cells compare links by URL.

const std = @import("std");
const vt = @import("vt");
const assert = std.debug.assert;

pub const COLS_MAX: u16 = 1024;
pub const ROWS_MAX: u16 = 512;
/// The bytes of one grapheme cluster: every emoji ZWJ sequence fits. A longer cluster
/// becomes blanks of its width.
pub const GRAPHEME_BYTES_MAX = 35;
/// The codepoints the segmenter looks at to find the end of one cluster.
pub const GRAPHEME_CODEPOINTS_MAX = 16;
/// The shared cluster store of one buffer. When it is full, a cluster becomes blanks.
pub const GRAPHEME_STORE_BYTES_MAX: u32 = 64 << 10;
pub const LINKS_MAX: u16 = 1024;
pub const URL_BYTES_MAX = 2048;
pub const LINK_STORE_BYTES_MAX: u32 = 256 << 10;

pub const Color = bitpack struct(u32) {
    kind: Kind = .default,
    r: u8 = 0,
    g: u8 = 0,
    b: u8 = 0,

    pub const Kind = enum(u8) { default, palette, rgb };

    pub const default: Color = .{};

    pub fn palette(index: u8) Color {
        return .{ .kind = .palette, .r = index };
    }

    pub fn rgb(r: u8, g: u8, b: u8) Color {
        return .{ .kind = .rgb, .r = r, .g = g, .b = b };
    }
};

pub const Underline = enum(u3) { none, single, double, curly, dotted, dashed };

pub const Mods = bitpack struct(u16) {
    bold: bool = false,
    dim: bool = false,
    italic: bool = false,
    blink: bool = false,
    reverse: bool = false,
    invisible: bool = false,
    strike: bool = false,
    overline: bool = false,
    underline: Underline = .none,
    /// The cell is on the selection fill. It is no SGR attribute: `diff.resolve` shows it in
    /// reverse video where the colors cannot set it apart (16 colors, no colors).
    selection: bool = false,
    /// The cell marks one row of an image (`graphics.zig`), which takes the mark away before
    /// the frame goes to the terminal.
    image: bool = false,
    _padding: u3 = 0,
};

/// An index into the URL table of one buffer, plus one; `none` is no link.
pub const LinkId = enum(u16) { none = 0, _ };

/// Unused bits are zero, so two styles compare as integers.
pub const Style = bitpack struct(u128) {
    fg: Color = .default,
    bg: Color = .default,
    underline_color: Color = .default,
    mods: Mods = .{},
    link: LinkId = .none,

    pub fn eql(a: Style, b: Style) bool {
        return @as(u128, @bitCast(a)) == @as(u128, @bitCast(b));
    }

    /// The style without its link, for the comparisons where a link is compared by URL.
    pub fn without_link(style: Style) Style {
        var result = style;
        result.link = .none;
        return result;
    }
};

/// The text of a cell: a codepoint, the right half of a wide grapheme, or a cluster in the
/// shared store (the top bit and the offset of its length byte).
pub const Text = enum(u32) {
    blank = ' ',
    tail = 0x11_0000,
    _,

    const CLUSTER_FLAG: u32 = 1 << 31;

    pub fn codepoint(value: u21) Text {
        return @fromBackingInt(value);
    }

    pub fn cluster(offset: u32) Text {
        assert(offset < CLUSTER_FLAG);
        return @fromBackingInt(offset | CLUSTER_FLAG);
    }

    pub fn is_cluster(text: Text) bool {
        return @backingInt(text) & CLUSTER_FLAG != 0;
    }

    pub fn cluster_offset(text: Text) u32 {
        assert(text.is_cluster());
        return @backingInt(text) & ~CLUSTER_FLAG;
    }

    pub fn as_codepoint(text: Text) u21 {
        assert(!text.is_cluster());
        assert(text != .tail);
        return @intCast(@backingInt(text));
    }
};

pub const Cell = struct {
    text: Text = .blank,
    /// 0 for the right half of a wide grapheme, else 1 or 2.
    width: u8 = 1,
    style: Style = .{},
};

/// How the terminal measures text (14-tui 5.5); the buffer and the diff follow it.
pub const WidthMethod = enum(u8) {
    /// Mode 2027: one cell per grapheme cluster, the width of the cluster.
    grapheme_cluster,
    /// The terminal sums codepoint widths: a cluster is drawn as its first codepoint and the
    /// zero-width codepoints after it, up to a ZWJ.
    wcwidth,
    /// The terminal takes our width from OSC 66; the clusters are those of mode 2027.
    explicit,
};

/// A clip on the cell grid, edges exclusive at the right and the bottom.
pub const Clip = struct {
    left: u16 = 0,
    top: u16 = 0,
    right: u16 = 0,
    bottom: u16 = 0,

    pub fn contains(clip: Clip, x: i32, y: i32) bool {
        if (x < clip.left or y < clip.top) return false;
        return x < clip.right and y < clip.bottom;
    }

    pub fn intersect(a: Clip, b: Clip) Clip {
        const left = @max(a.left, b.left);
        const top = @max(a.top, b.top);
        return .{
            .left = left,
            .top = top,
            .right = @max(left, @min(a.right, b.right)),
            .bottom = @max(top, @min(a.bottom, b.bottom)),
        };
    }
};

/// One grapheme cluster as the segmenter gives it.
pub const Grapheme = struct {
    bytes: [GRAPHEME_BYTES_MAX]u8 = undefined,
    len: u8 = 0,
    /// 1 or 2.
    width: u2 = 1,
    codepoints: u8 = 0,
    first: u21 = ' ',
    /// The cluster had more bytes than a cell holds: it draws as blanks of its width.
    too_long: bool = false,

    pub fn slice(grapheme: *const Grapheme) []const u8 {
        return grapheme.bytes[0..grapheme.len];
    }
};

fn is_control(cp: u21) bool {
    return cp < 0x20 or (cp >= 0x7f and cp < 0xa0);
}

/// Decodes one codepoint at `position`; invalid UTF-8 gives U+FFFD for one byte.
fn decode(text: []const u8, position: usize, end: *usize) u21 {
    assert(position < text.len);
    const replacement: u21 = 0xfffd;
    const length = std.unicode.utf8ByteSequenceLength(text[position]) catch {
        end.* = position + 1;
        return replacement;
    };
    if (position + length > text.len) {
        end.* = position + 1;
        return replacement;
    }
    const cp = std.unicode.utf8Decode(text[position..][0..length]) catch {
        end.* = position + 1;
        return replacement;
    };
    end.* = position + length;
    return cp;
}

/// True when every byte is printable ASCII (0x20..=0x7e): display width equals byte length.
pub fn is_printable_ascii(bytes: []const u8) bool {
    for (bytes) |byte| {
        if (byte < 0x20 or byte >= 0x7f) return false;
    }
    return true;
}

/// Terminal display width of `text` in cells; fast-paths pure printable ASCII without segmenting.
pub fn display_width(text: []const u8, method: WidthMethod) u32 {
    if (is_printable_ascii(text)) return @intCast(text.len);
    var segmenter: Segmenter = .{ .text = text, .method = method };
    var width: u32 = 0;
    for (0..text.len) |_| {
        const grapheme = segmenter.next() orelse break;
        width += grapheme.width;
    }
    return width;
}

/// Terminal display width of `text`, stopping once it exceeds `cap`. Pure printable ASCII prefix
/// up to `cap + 1` bytes resolves directly without grapheme segmentation.
pub fn display_width_capped(text: []const u8, method: WidthMethod, cap: u32) u32 {
    const check_len = @min(text.len, @as(usize, cap) + 1);
    if (is_printable_ascii(text[0..check_len])) return @intCast(check_len);
    var segmenter: Segmenter = .{ .text = text, .method = method };
    var width: u32 = 0;
    for (0..text.len) |_| {
        const grapheme = segmenter.next() orelse break;
        width += grapheme.width;
        if (width > cap) break;
    }
    return width;
}

/// Splits UTF-8 text into the graphemes that the width method draws. Control codepoints and
/// clusters of width 0 draw nothing and are dropped.
pub const Segmenter = struct {
    text: []const u8,
    position: usize = 0,
    method: WidthMethod,

    pub fn next(segmenter: *Segmenter) ?Grapheme {
        // Each round consumes at least one byte.
        while (segmenter.position < segmenter.text.len) {
            const text = segmenter.text;
            const start = segmenter.position;
            // ASCII after ASCII always breaks (CR LF are controls): no lookup.
            const byte = text[start];
            if (byte >= 0x20 and byte < 0x7f) {
                const next_ascii = start + 1 == text.len or text[start + 1] < 0x80;
                if (next_ascii) {
                    segmenter.position = start + 1;
                    var grapheme: Grapheme = .{ .len = 1, .codepoints = 1, .first = byte };
                    grapheme.bytes[0] = byte;
                    return grapheme;
                }
            }
            var codepoints: [GRAPHEME_CODEPOINTS_MAX]u21 = undefined;
            var ends: [GRAPHEME_CODEPOINTS_MAX]usize = undefined;
            var count: usize = 0;
            var position = start;
            while (count < codepoints.len and position < text.len) {
                var end: usize = 0;
                const cp = decode(text, position, &end);
                if (is_control(cp)) {
                    if (count == 0) {
                        position = end;
                        ends[0] = end;
                    }
                    break;
                }
                codepoints[count] = cp;
                ends[count] = end;
                count += 1;
                position = end;
            }
            if (count == 0) {
                segmenter.position = position;
                continue;
            }
            const measure = vt.unicode.graphemeWidth(u21, codepoints[0..count]);
            assert(measure.len >= 1);
            assert(measure.len <= count);
            segmenter.position = ends[measure.len - 1];
            var kept: []const u21 = codepoints[0..measure.len];
            var width: u2 = measure.width;
            if (segmenter.method == .wcwidth) {
                width = vt.unicode.codepointWidth(kept[0]);
                var keep: usize = 1;
                while (keep < kept.len) : (keep += 1) {
                    const cp = kept[keep];
                    if (cp == 0x200d) break;
                    if (vt.unicode.codepointWidth(cp) != 0) break;
                }
                kept = kept[0..keep];
            }
            if (width == 0) continue;
            return encode(kept, width);
        }
        return null;
    }

    fn encode(codepoints: []const u21, width: u2) Grapheme {
        assert(codepoints.len > 0);
        assert(width > 0);
        var grapheme: Grapheme = .{
            .width = width,
            .first = codepoints[0],
            .codepoints = @intCast(codepoints.len),
        };
        var len: usize = 0;
        for (codepoints) |cp| {
            const size = std.unicode.utf8CodepointSequenceLength(cp) catch 3;
            if (len + size > grapheme.bytes.len) {
                grapheme.too_long = true;
                grapheme.len = 0;
                return grapheme;
            }
            const encoded = std.unicode.utf8Encode(cp, grapheme.bytes[len..][0..4]) catch
                std.unicode.utf8Encode(0xfffd, grapheme.bytes[len..][0..4]) catch unreachable;
            len += encoded;
        }
        grapheme.len = @intCast(len);
        return grapheme;
    }
};

const Span = struct { start: u32, len: u16 };

pub const Buffer = struct {
    cols: u16 = 0,
    rows: u16 = 0,
    cells: std.MultiArrayList(Cell) = .empty,
    /// Clusters: a length byte, then the bytes. Fixed capacity.
    graphemes: std.ArrayList(u8) = .empty,
    /// The URL of link id `n` is `link_spans[n - 1]` in `link_bytes`. Fixed capacity.
    link_spans: std.ArrayList(Span) = .empty,
    link_bytes: std.ArrayList(u8) = .empty,
    clip: Clip = .{},

    pub fn init(gpa: std.mem.Allocator, cols: u16, rows: u16) error{OutOfMemory}!Buffer {
        var buffer: Buffer = .{};
        errdefer buffer.deinit(gpa);
        buffer.graphemes = try .initCapacity(gpa, GRAPHEME_STORE_BYTES_MAX);
        buffer.link_spans = try .initCapacity(gpa, LINKS_MAX);
        buffer.link_bytes = try .initCapacity(gpa, LINK_STORE_BYTES_MAX);
        try buffer.resize(gpa, cols, rows);
        return buffer;
    }

    pub fn deinit(buffer: *Buffer, gpa: std.mem.Allocator) void {
        buffer.cells.deinit(gpa);
        buffer.graphemes.deinit(gpa);
        buffer.link_spans.deinit(gpa);
        buffer.link_bytes.deinit(gpa);
        buffer.* = undefined;
    }

    /// A new size; the cells become blank.
    pub fn resize(buffer: *Buffer, gpa: std.mem.Allocator, cols: u16, rows: u16) error{OutOfMemory}!void {
        assert(cols <= COLS_MAX);
        assert(rows <= ROWS_MAX);
        try buffer.cells.resize(gpa, @as(usize, cols) * rows);
        buffer.cols = cols;
        buffer.rows = rows;
        buffer.clear();
    }

    /// All cells blank with the default style; the stores empty; the clip is the screen.
    pub fn clear(buffer: *Buffer) void {
        const cells = buffer.cells.slice();
        @memset(cells.items(.text), .blank);
        @memset(cells.items(.width), 1);
        @memset(cells.items(.style), .{});
        buffer.graphemes.clearRetainingCapacity();
        buffer.link_spans.clearRetainingCapacity();
        buffer.link_bytes.clearRetainingCapacity();
        buffer.clip = buffer.screen();
    }

    pub fn screen(buffer: *const Buffer) Clip {
        return .{ .right = buffer.cols, .bottom = buffer.rows };
    }

    pub fn set_clip(buffer: *Buffer, clip: Clip) void {
        buffer.clip = clip.intersect(buffer.screen());
    }

    pub fn index(buffer: *const Buffer, x: u16, y: u16) u32 {
        assert(x < buffer.cols);
        assert(y < buffer.rows);
        return @as(u32, y) * buffer.cols + x;
    }

    pub fn cell(buffer: *const Buffer, x: u16, y: u16) Cell {
        return buffer.cells.get(buffer.index(x, y));
    }

    /// The bytes of a cluster in the shared store.
    pub fn cluster_bytes(buffer: *const Buffer, text: Text) []const u8 {
        const offset = text.cluster_offset();
        const len = buffer.graphemes.items[offset];
        return buffer.graphemes.items[offset + 1 ..][0..len];
    }

    /// The UTF-8 bytes of a text; `scratch` holds a single codepoint.
    pub fn text_bytes(buffer: *const Buffer, text: Text, scratch: *[4]u8) []const u8 {
        assert(text != .tail);
        if (text.is_cluster()) return buffer.cluster_bytes(text);
        const len = std.unicode.utf8Encode(text.as_codepoint(), scratch) catch unreachable;
        return scratch[0..len];
    }

    pub fn link_url(buffer: *const Buffer, link: LinkId) ?[]const u8 {
        if (link == .none) return null;
        const span = buffer.link_spans.items[@backingInt(link) - 1];
        return buffer.link_bytes.items[span.start..][0..span.len];
    }

    /// The link id of a URL: the same URL gives the same id. A URL with bytes outside 0x20 to
    /// 0x7e, an empty or a too long one, or a full table gives no link.
    pub fn add_link(buffer: *Buffer, url: []const u8) LinkId {
        if (url.len == 0 or url.len > URL_BYTES_MAX) return .none;
        for (url) |byte| {
            if (byte < 0x20 or byte > 0x7e) return .none;
        }
        for (buffer.link_spans.items, 0..) |span, position| {
            const known = buffer.link_bytes.items[span.start..][0..span.len];
            if (std.mem.eql(u8, known, url)) return @fromBackingInt(@as(u16, @intCast(position + 1)));
        }
        if (buffer.link_spans.items.len == LINKS_MAX) return .none;
        if (buffer.link_bytes.unusedCapacitySlice().len < url.len) return .none;
        const start: u32 = @intCast(buffer.link_bytes.items.len);
        buffer.link_bytes.appendSliceAssumeCapacity(url);
        buffer.link_spans.appendAssumeCapacity(.{ .start = start, .len = @intCast(url.len) });
        return @fromBackingInt(@as(u16, @intCast(buffer.link_spans.items.len)));
    }

    /// Blanks the other half of a wide grapheme at `position`, before a write there.
    fn release(buffer: *Buffer, position: u32) void {
        const cells = buffer.cells.slice();
        const texts = cells.items(.text);
        const widths = cells.items(.width);
        switch (widths[position]) {
            0 => {
                assert(position > 0);
                texts[position - 1] = .blank;
                widths[position - 1] = 1;
            },
            2 => {
                assert(position + 1 < texts.len);
                texts[position + 1] = .blank;
                widths[position + 1] = 1;
            },
            else => {},
        }
    }

    fn set(buffer: *Buffer, position: u32, text: Text, width: u8, style: Style) void {
        const cells = buffer.cells.slice();
        cells.items(.text)[position] = text;
        cells.items(.width)[position] = width;
        cells.items(.style)[position] = style;
    }

    /// Writes a text of width 1 or 2 at x, y, inside the clip. A wide grapheme with one half
    /// outside the clip (or the screen) becomes a blank in the half inside. A write over
    /// either half of a wide grapheme blanks the other half, also outside the clip.
    pub fn put(buffer: *Buffer, x: i32, y: i32, text: Text, width: u2, style: Style) void {
        assert(width == 1 or width == 2);
        assert(text != .tail);
        const clip = buffer.clip;
        const head_in = clip.contains(x, y);
        if (width == 1) {
            if (!head_in) return;
            const position = buffer.index(@intCast(x), @intCast(y));
            buffer.release(position);
            buffer.set(position, text, 1, style);
            return;
        }
        const tail_in = clip.contains(x + 1, y);
        if (head_in and tail_in) {
            const position = buffer.index(@intCast(x), @intCast(y));
            buffer.release(position);
            buffer.release(position + 1);
            buffer.set(position, text, 2, style);
            buffer.set(position + 1, .tail, 0, style);
        } else if (head_in) {
            buffer.put(x, y, .blank, 1, style);
        } else if (tail_in) {
            buffer.put(x + 1, y, .blank, 1, style);
        }
    }

    /// Stores a grapheme and writes it at x, y. A cluster that does not fit the shared store
    /// or a cell becomes blanks of its width.
    pub fn put_grapheme(buffer: *Buffer, x: i32, y: i32, grapheme: *const Grapheme, style: Style) void {
        assert(grapheme.width == 1 or grapheme.width == 2);
        const text: Text = text: {
            if (grapheme.too_long) break :text .blank;
            if (grapheme.codepoints == 1) break :text .codepoint(grapheme.first);
            const offset: u32 = @intCast(buffer.graphemes.items.len);
            if (buffer.graphemes.unusedCapacitySlice().len < @as(usize, grapheme.len) + 1) break :text .blank;
            buffer.graphemes.appendAssumeCapacity(grapheme.len);
            buffer.graphemes.appendSliceAssumeCapacity(grapheme.slice());
            break :text .cluster(offset);
        };
        if (text == .blank and grapheme.width == 2) {
            buffer.put(x, y, .blank, 1, style);
            buffer.put(x + 1, y, .blank, 1, style);
            return;
        }
        buffer.put(x, y, text, grapheme.width, style);
    }

    /// Writes UTF-8 text from x, y to the right, one grapheme per step; returns the columns
    /// it took (also the clipped ones). Graphemes in the clip only; no wrap.
    pub fn write_text(buffer: *Buffer, x: i32, y: i32, text: []const u8, style: Style, method: WidthMethod) i32 {
        if (is_printable_ascii(text)) {
            var column = x;
            for (text) |byte| {
                if (column >= buffer.clip.right) break;
                buffer.put(column, y, .codepoint(byte), 1, style);
                column += 1;
            }
            return column - x;
        }
        var segmenter: Segmenter = .{ .text = text, .method = method };
        var column = x;
        // Each grapheme takes at least one byte.
        for (0..text.len) |_| {
            const grapheme = segmenter.next() orelse break;
            if (column >= buffer.clip.right) break;
            buffer.put_grapheme(column, y, &grapheme, style);
            column += grapheme.width;
        }
        return column - x;
    }

    /// Blank cells with `style` over a box, inside the clip.
    pub fn fill(buffer: *Buffer, box: Clip, style: Style) void {
        const area = box.intersect(buffer.clip);
        var y = area.top;
        while (y < area.bottom) : (y += 1) {
            var x = area.left;
            while (x < area.right) : (x += 1) buffer.put(x, y, .blank, 1, style);
        }
    }

    /// The terminal scrolled up by `count` rows: the rows move up, and the rows at the bottom
    /// become blank.
    pub fn scroll_up(buffer: *Buffer, count: u32) void {
        const shift: usize = @min(count, buffer.rows);
        if (shift == 0) return;
        const cells = buffer.cells.slice();
        const total = cells.len;
        const moved = @as(usize, buffer.cols) * shift;
        const texts = cells.items(.text);
        const widths = cells.items(.width);
        const styles = cells.items(.style);
        @memmove(texts[0 .. total - moved], texts[moved..]);
        @memmove(widths[0 .. total - moved], widths[moved..]);
        @memmove(styles[0 .. total - moved], styles[moved..]);
        @memset(texts[total - moved ..], .blank);
        @memset(widths[total - moved ..], 1);
        @memset(styles[total - moved ..], .{});
    }

    /// Two cells show the same thing: equal text (clusters by bytes), width and style (links
    /// by URL).
    pub fn same_cell(a: *const Buffer, a_position: u32, b: *const Buffer, b_position: u32) bool {
        const a_cells = a.cells.slice();
        const b_cells = b.cells.slice();
        if (a_cells.items(.width)[a_position] != b_cells.items(.width)[b_position]) return false;
        const a_style = a_cells.items(.style)[a_position];
        const b_style = b_cells.items(.style)[b_position];
        if (!a_style.without_link().eql(b_style.without_link())) return false;
        const a_text = a_cells.items(.text)[a_position];
        const b_text = b_cells.items(.text)[b_position];
        if (a_text.is_cluster() and b_text.is_cluster()) {
            if (!std.mem.eql(u8, a.cluster_bytes(a_text), b.cluster_bytes(b_text))) return false;
        } else if (a_text != b_text) return false;
        if (a_style.link == .none and b_style.link == .none) return true;
        const a_url = a.link_url(a_style.link) orelse return false;
        const b_url = b.link_url(b_style.link) orelse return false;
        return std.mem.eql(u8, a_url, b_url);
    }
};
