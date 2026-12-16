//! In-memory VT100/xterm/CSI/OSC/SGR terminal emulator for `shared/pty.zig` and TUI model tests.
//! Stores cells in flat arrays owned by heap-allocated `Screen` pages (primary + alternate),
//! supporting wide characters, grapheme clusters (`?2027h`), OSC 66 explicit width, OSC 8
//! hyperlinks, SGR truecolor/256/16/underline styles, DECSET/DECRST modes, and resize.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const parser_mod = @import("parser.zig");
const unicode = @import("unicode.zig");

const Parser = parser_mod.Parser;
const CSI = parser_mod.CSI;
const Esc = parser_mod.Esc;

pub const COLS_MAX: u16 = 2048;
pub const ROWS_MAX: u16 = 2048;
const OSC_BUF_MAX: usize = 8192;
const GRAPHEME_EXTRA_MAX: usize = 32;

pub const sgr = struct {
    pub const Attribute = struct {
        pub const Underline = enum(u3) {
            none,
            single,
            double,
            curly,
            dotted,
            dashed,
        };
    };
};

pub const Style = struct {
    fg_color: Color = .{},
    bg_color: Color = .{},
    underline_color: Color = .{},
    flags: Flags = .{},

    pub const RGB = struct {
        r: u8,
        g: u8,
        b: u8,
    };

    pub const ColorValue = union(enum) {
        none,
        palette: u8,
        rgb: RGB,
    };

    pub const Color = struct {
        val: ColorValue = .none,

        pub fn value(self: Color) ColorValue {
            return self.val;
        }
    };

    pub const Flags = struct {
        bold: bool = false,
        faint: bool = false,
        italic: bool = false,
        blink: bool = false,
        inverse: bool = false,
        invisible: bool = false,
        strikethrough: bool = false,
        overline: bool = false,
        underline: sgr.Attribute.Underline = .none,
    };
};

pub const Cell = struct {
    pub const Wide = enum(u2) {
        narrow,
        wide,
        spacer_tail,
        spacer_head,
    };

    pub const ContentTag = enum(u2) {
        codepoint,
        codepoint_grapheme,
    };

    pub const CodepointData = struct {
        data: u21 = 0,
    };

    pub const Content = struct {
        codepoint: CodepointData = .{},
    };

    wide: Wide = .narrow,
    content_tag: ContentTag = .codepoint,
    content: Content = .{},
    style_val: Style = .{},
    hyperlink: bool = false,
    /// Index into `Page.grapheme_spans` (0 = none, 1-based).
    grapheme_slot: u32 = 0,
    /// Index into `Page.hyperlink_entries` (0 = none, 1-based).
    hyperlink_id: u32 = 0,

    pub fn hasGrapheme(self: *const Cell) bool {
        return self.content_tag == .codepoint_grapheme and self.grapheme_slot != 0;
    }
};

pub const HyperlinkId = u32;

const Span = struct {
    offset: u32,
    len: u32,
};

pub const UriSlice = struct {
    offset: u32,
    len: u32,

    pub fn slice(self: UriSlice, memory: []const u8) []const u8 {
        return memory[self.offset..][0..self.len];
    }
};

pub const HyperlinkEntry = struct {
    uri: UriSlice,
};

pub const HyperlinkSet = struct {
    entries: std.ArrayList(HyperlinkEntry) = .empty,

    pub fn get(self: *const HyperlinkSet, _: []const u8, id: HyperlinkId) HyperlinkEntry {
        assert(id > 0 and id <= self.entries.items.len);
        return self.entries.items[id - 1];
    }
};

pub const Page = struct {
    cols: u16,
    rows: u16,
    cells: std.ArrayList(Cell) = .empty,
    grapheme_cps: std.ArrayList(u21) = .empty,
    grapheme_spans: std.ArrayList(Span) = .empty,
    hyperlink_bytes: std.ArrayList(u8) = .empty,
    hyperlink_set: HyperlinkSet = .{},
    /// Slice view kept in sync with `hyperlink_bytes.items` for `entry.uri.slice(page.memory)`.
    memory: []const u8 = &.{},

    fn init(gpa: Allocator, cols: u16, rows: u16) Allocator.Error!Page {
        var page: Page = .{ .cols = cols, .rows = rows };
        const total: usize = @as(usize, cols) * @as(usize, rows);
        try page.cells.resize(gpa, total);
        @memset(page.cells.items, .{});
        return page;
    }

    fn deinit(self: *Page, gpa: Allocator) void {
        self.cells.deinit(gpa);
        self.grapheme_cps.deinit(gpa);
        self.grapheme_spans.deinit(gpa);
        self.hyperlink_bytes.deinit(gpa);
        self.hyperlink_set.entries.deinit(gpa);
    }

    fn clear_all(self: *Page) void {
        @memset(self.cells.items, .{});
        self.grapheme_cps.clearRetainingCapacity();
        self.grapheme_spans.clearRetainingCapacity();
        self.hyperlink_bytes.clearRetainingCapacity();
        self.hyperlink_set.entries.clearRetainingCapacity();
        self.memory = &.{};
    }

    fn resize(self: *Page, gpa: Allocator, new_cols: u16, new_rows: u16) Allocator.Error!void {
        const new_total: usize = @as(usize, new_cols) * @as(usize, new_rows);
        var next_cells: std.ArrayList(Cell) = .empty;
        errdefer next_cells.deinit(gpa);
        try next_cells.resize(gpa, new_total);
        @memset(next_cells.items, .{});

        const copy_rows = @min(self.rows, new_rows);
        const copy_cols = @min(self.cols, new_cols);
        for (0..copy_rows) |r| {
            const src_row = self.cells.items[r * self.cols ..][0..copy_cols];
            const dst_row = next_cells.items[r * new_cols ..][0..copy_cols];
            @memcpy(dst_row, src_row);
            // Never leave an orphaned wide head at the new right edge.
            if (copy_cols > 0 and dst_row[copy_cols - 1].wide == .wide) {
                dst_row[copy_cols - 1] = .{};
            }
        }
        self.cells.deinit(gpa);
        self.cells = next_cells;
        self.cols = new_cols;
        self.rows = new_rows;
    }

    fn cell_ptr(self: *Page, x: u16, y: u16) ?*Cell {
        if (x >= self.cols or y >= self.rows) return null;
        return &self.cells.items[@as(usize, y) * @as(usize, self.cols) + @as(usize, x)];
    }

    fn cell_const(self: *const Page, x: u16, y: u16) ?*const Cell {
        if (x >= self.cols or y >= self.rows) return null;
        return &self.cells.items[@as(usize, y) * @as(usize, self.cols) + @as(usize, x)];
    }

    pub fn lookupGrapheme(self: *const Page, cell: *const Cell) ?[]const u21 {
        const slot = cell.grapheme_slot;
        if (slot == 0 or slot > self.grapheme_spans.items.len) return null;
        const span = self.grapheme_spans.items[slot - 1];
        return self.grapheme_cps.items[span.offset..][0..span.len];
    }

    pub fn lookupHyperlink(self: *const Page, cell: *const Cell) ?HyperlinkId {
        if (!cell.hyperlink or cell.hyperlink_id == 0) return null;
        if (cell.hyperlink_id > self.hyperlink_set.entries.items.len) return null;
        return cell.hyperlink_id;
    }

    fn intern_hyperlink(self: *Page, gpa: Allocator, uri: []const u8) Allocator.Error!HyperlinkId {
        if (uri.len == 0) return 0;
        for (self.hyperlink_set.entries.items, 0..) |entry, i| {
            if (std.mem.eql(u8, entry.uri.slice(self.memory), uri)) {
                return @intCast(i + 1);
            }
        }
        const offset: u32 = @intCast(self.hyperlink_bytes.items.len);
        try self.hyperlink_bytes.appendSlice(gpa, uri);
        self.memory = self.hyperlink_bytes.items;
        try self.hyperlink_set.entries.append(gpa, .{
            .uri = .{ .offset = offset, .len = @intCast(uri.len) },
        });
        return @intCast(self.hyperlink_set.entries.items.len);
    }

    fn set_grapheme_extra(
        self: *Page,
        gpa: Allocator,
        cell: *Cell,
        extras: []const u21,
    ) Allocator.Error!void {
        if (extras.len == 0) {
            cell.content_tag = .codepoint;
            cell.grapheme_slot = 0;
            return;
        }
        const offset: u32 = @intCast(self.grapheme_cps.items.len);
        try self.grapheme_cps.appendSlice(gpa, extras);
        try self.grapheme_spans.append(gpa, .{
            .offset = offset,
            .len = @intCast(extras.len),
        });
        cell.content_tag = .codepoint_grapheme;
        cell.grapheme_slot = @intCast(self.grapheme_spans.items.len);
    }
};

pub const PageNode = struct {
    page_ptr: *const Page,

    pub fn page(self: PageNode) *const Page {
        return self.page_ptr;
    }
};

pub const CellRef = struct {
    cell: *const Cell,
    node: PageNode,

    pub fn style(self: CellRef) Style {
        return self.cell.style_val;
    }
};

pub const ActiveCoord = struct {
    x: u16,
    y: u16,
};

pub const Pin = union(enum) {
    active: ActiveCoord,
};

pub const Pages = struct {
    data: Page,

    pub fn getCell(self: *const Pages, pin: Pin) ?CellRef {
        return switch (pin) {
            .active => |coord| {
                const c = self.data.cell_const(coord.x, coord.y) orelse return null;
                return .{
                    .cell = c,
                    .node = .{ .page_ptr = &self.data },
                };
            },
        };
    }
};

const SavedCursor = struct {
    x: u16 = 0,
    y: u16 = 0,
    style: Style = .{},
    pending_wrap: bool = false,
};

pub const Cursor = struct {
    x: u16 = 0,
    y: u16 = 0,
};

const SCROLLBACK_LINES_MAX: usize = 256;

pub const Screen = struct {
    pages: Pages,
    cursor: Cursor = .{},
    pending_wrap: bool = false,
    scroll_top: u16 = 0,
    scroll_bottom: u16 = 0,
    saved: SavedCursor = .{},
    prev_cell: ?ActiveCoord = null,
    prev_cp: u21 = 0,
    cluster_state: unicode.ClusterState = .{},
    scrollback: std.ArrayList([]u8) = .empty,

    fn create(gpa: Allocator, cols: u16, rows: u16) Allocator.Error!*Screen {
        const scr = try gpa.create(Screen);
        errdefer gpa.destroy(scr);
        scr.* = .{
            .pages = .{ .data = try Page.init(gpa, cols, rows) },
            .scroll_top = 0,
            .scroll_bottom = if (rows > 0) rows - 1 else 0,
        };
        return scr;
    }

    fn destroy(self: *Screen, gpa: Allocator) void {
        self.clear_scrollback(gpa);
        self.scrollback.deinit(gpa);
        self.pages.data.deinit(gpa);
        gpa.destroy(self);
    }

    fn clear_scrollback(self: *Screen, gpa: Allocator) void {
        for (self.scrollback.items) |line| gpa.free(line);
        self.scrollback.clearRetainingCapacity();
    }

    fn reset_prev(self: *Screen) void {
        self.prev_cell = null;
        self.prev_cp = 0;
        self.cluster_state = .{};
    }

    fn push_scrollback_row(self: *Screen, gpa: Allocator, row: u16) void {
        const line = format_row(gpa, &self.pages.data, row) catch return;
        if (self.scrollback.items.len >= SCROLLBACK_LINES_MAX) {
            gpa.free(self.scrollback.orderedRemove(0));
        }
        self.scrollback.append(gpa, line) catch {
            gpa.free(line);
        };
    }

    pub const DumpOptions = struct {
        screen: struct {} = .{},
    };

    pub fn dumpStringAlloc(
        self: *const Screen,
        gpa: Allocator,
        _: DumpOptions,
    ) Allocator.Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        var first = true;
        for (self.scrollback.items) |line| {
            if (!first) try out.append(gpa, '\n');
            first = false;
            try out.appendSlice(gpa, line);
        }
        const active = try format_page_plain(gpa, &self.pages.data);
        defer gpa.free(active);
        if (active.len > 0) {
            if (!first) try out.append(gpa, '\n');
            try out.appendSlice(gpa, active);
        }
        return out.toOwnedSlice(gpa);
    }
};

fn format_row(gpa: Allocator, page: *const Page, row: u16) Allocator.Error![]u8 {
    var line: std.ArrayList(u8) = .empty;
    errdefer line.deinit(gpa);
    var utf8_buf: [4]u8 = undefined;
    var last_non_space: usize = 0;
    for (0..page.cols) |c| {
        const cell = page.cell_const(@intCast(c), row).?;
        if (cell.wide == .spacer_tail or cell.wide == .spacer_head) continue;
        const cp = cell.content.codepoint.data;
        if (cp == 0) {
            try line.append(gpa, ' ');
        } else {
            const n = std.unicode.utf8Encode(cp, &utf8_buf) catch 0;
            try line.appendSlice(gpa, utf8_buf[0..n]);
            if (cell.hasGrapheme()) {
                if (page.lookupGrapheme(cell)) |extras| {
                    for (extras) |ecp| {
                        const en = std.unicode.utf8Encode(ecp, &utf8_buf) catch 0;
                        try line.appendSlice(gpa, utf8_buf[0..en]);
                    }
                }
            }
            if (cp != ' ') last_non_space = line.items.len;
        }
    }
    line.shrinkRetainingCapacity(last_non_space);
    return line.toOwnedSlice(gpa);
}

fn format_page_plain(gpa: Allocator, page: *const Page) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var last_row: usize = 0;
    var has_any = false;
    for (0..page.rows) |r| {
        var row_non_empty = false;
        for (0..page.cols) |c| {
            const cell = page.cell_const(@intCast(c), @intCast(r)).?;
            if (cell.wide == .spacer_tail or cell.wide == .spacer_head) continue;
            const cp = cell.content.codepoint.data;
            if (cp != 0 and cp != ' ') {
                row_non_empty = true;
                break;
            }
        }
        if (row_non_empty) {
            last_row = r;
            has_any = true;
        }
    }
    if (!has_any) return out.toOwnedSlice(gpa);
    for (0..last_row + 1) |r| {
        if (r > 0) try out.append(gpa, '\n');
        const line = try format_row(gpa, page, @intCast(r));
        defer gpa.free(line);
        try out.appendSlice(gpa, line);
    }
    return out.toOwnedSlice(gpa);
}
pub const ScreenKey = enum {
    primary,
    alternate,
};

pub const Screens = struct {
    active_key: ScreenKey = .primary,
    active: *Screen,
    primary: *Screen,
    alternate: *Screen,
};

pub const Mode = enum {
    cursor_visible,
    bracketed_paste,
    focus_event,
    mouse_event_x10,
    mouse_event_normal,
    mouse_event_button,
    mouse_event_any,
    grapheme_cluster,
    auto_wrap,
    origin,
    sync_output,
};

pub const Modes = struct {
    cursor_visible: bool = true,
    bracketed_paste: bool = false,
    focus_event: bool = false,
    mouse_event_x10: bool = false,
    mouse_event_normal: bool = false,
    mouse_event_button: bool = false,
    mouse_event_any: bool = false,
    grapheme_cluster: bool = false,
    auto_wrap: bool = true,
    origin: bool = false,
    sync_output: bool = false,

    pub fn get(self: *const Modes, mode: Mode) bool {
        return switch (mode) {
            .cursor_visible => self.cursor_visible,
            .bracketed_paste => self.bracketed_paste,
            .focus_event => self.focus_event,
            .mouse_event_x10 => self.mouse_event_x10,
            .mouse_event_normal => self.mouse_event_normal,
            .mouse_event_button => self.mouse_event_button,
            .mouse_event_any => self.mouse_event_any,
            .grapheme_cluster => self.grapheme_cluster,
            .auto_wrap => self.auto_wrap,
            .origin => self.origin,
            .sync_output => self.sync_output,
        };
    }
};

pub const Options = struct {
    cols: u16,
    rows: u16,
};

pub const Stream = struct {
    terminal: *Terminal,
    parser: Parser = .init(),
    utf8_buf: [4]u8 = undefined,
    utf8_len: u8 = 0,
    utf8_need: u8 = 0,
    osc_buf: [OSC_BUF_MAX]u8 = undefined,
    osc_len: usize = 0,
    osc_overflow: bool = false,

    pub fn deinit(self: *Stream) void {
        self.parser.deinit();
    }

    pub fn nextSlice(self: *Stream, bytes: []const u8) void {
        for (bytes) |byte| self.next(byte);
    }

    pub fn next(self: *Stream, byte: u8) void {
        // UTF-8 multi-byte continuation in ground state.
        if (self.parser.state == .ground and self.utf8_need > 0) {
            if ((byte & 0xC0) == 0x80) {
                self.utf8_buf[self.utf8_len] = byte;
                self.utf8_len += 1;
                if (self.utf8_len == self.utf8_need) {
                    const cp = std.unicode.utf8Decode(self.utf8_buf[0..self.utf8_len]) catch 0xFFFD;
                    self.utf8_len = 0;
                    self.utf8_need = 0;
                    self.terminal.put_codepoint(cp);
                }
                return;
            }
            // Broken UTF-8 sequence: emit replacement and reprocess current byte.
            self.utf8_len = 0;
            self.utf8_need = 0;
            self.terminal.put_codepoint(0xFFFD);
        }

        if (self.parser.state == .ground and byte >= 0x80) {
            const need = std.unicode.utf8ByteSequenceLength(byte) catch {
                self.terminal.put_codepoint(0xFFFD);
                return;
            };
            if (need <= 1) {
                self.terminal.put_codepoint(0xFFFD);
                return;
            }
            self.utf8_buf[0] = byte;
            self.utf8_len = 1;
            self.utf8_need = need;
            return;
        }

        const actions = self.parser.next(byte);
        for (actions) |maybe| {
            const action = maybe orelse continue;
            switch (action) {
                .print => |ch| self.terminal.put_codepoint(ch),
                .execute => |c0| self.terminal.execute_c0(c0),
                .esc_dispatch => |esc| self.terminal.dispatch_esc(esc),
                .csi_dispatch => |csi| self.terminal.dispatch_csi(csi),
                .osc_start => {
                    self.osc_len = 0;
                    self.osc_overflow = false;
                },
                .osc_put => |b| {
                    if (self.osc_len < self.osc_buf.len) {
                        self.osc_buf[self.osc_len] = b;
                        self.osc_len += 1;
                    } else {
                        self.osc_overflow = true;
                    }
                },
                .osc_end => {
                    if (!self.osc_overflow) {
                        self.terminal.dispatch_osc(self.osc_buf[0..self.osc_len]);
                    }
                    self.osc_len = 0;
                    self.osc_overflow = false;
                },
                .dcs_hook, .dcs_put, .dcs_unhook => {},
            }
        }
    }
};

pub const Terminal = struct {
    gpa: Allocator,
    cols: u16,
    rows: u16,
    screens: Screens,
    modes: Modes = .{},
    pen_style: Style = .{},
    active_hyperlink: std.ArrayList(u8) = .empty,

    pub fn init(_: std.Io, gpa: Allocator, options: Options) Allocator.Error!Terminal {
        const cols: u16 = @max(@as(u16, 1), @min(options.cols, COLS_MAX));
        const rows: u16 = @max(@as(u16, 1), @min(options.rows, ROWS_MAX));
        const primary = try Screen.create(gpa, cols, rows);
        errdefer primary.destroy(gpa);
        const alternate = try Screen.create(gpa, cols, rows);
        return .{
            .gpa = gpa,
            .cols = cols,
            .rows = rows,
            .screens = .{
                .active_key = .primary,
                .active = primary,
                .primary = primary,
                .alternate = alternate,
            },
        };
    }

    pub fn deinit(self: *Terminal, gpa: Allocator) void {
        self.active_hyperlink.deinit(gpa);
        self.screens.alternate.destroy(gpa);
        self.screens.primary.destroy(gpa);
    }

    pub fn vtStream(self: *Terminal) Stream {
        return .{ .terminal = self };
    }

    pub fn resize(self: *Terminal, gpa: Allocator, options: Options) Allocator.Error!void {
        const cols: u16 = @max(@as(u16, 1), @min(options.cols, COLS_MAX));
        const rows: u16 = @max(@as(u16, 1), @min(options.rows, ROWS_MAX));
        try self.screens.primary.pages.data.resize(gpa, cols, rows);
        try self.screens.alternate.pages.data.resize(gpa, cols, rows);
        self.cols = cols;
        self.rows = rows;
        for ([_]*Screen{ self.screens.primary, self.screens.alternate }) |scr| {
            scr.cursor.x = @min(scr.cursor.x, cols - 1);
            scr.cursor.y = @min(scr.cursor.y, rows - 1);
            scr.scroll_top = 0;
            scr.scroll_bottom = rows - 1;
            scr.pending_wrap = false;
            scr.reset_prev();
        }
    }

    pub fn plainString(self: *const Terminal, gpa: Allocator) Allocator.Error![]u8 {
        const page = &self.screens.active.pages.data;
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(gpa);

        // Find last non-empty row.
        var last_row: usize = 0;
        var has_any = false;
        for (0..self.rows) |r| {
            var row_non_empty = false;
            for (0..self.cols) |c| {
                const cell = page.cell_const(@intCast(c), @intCast(r)).?;
                if (cell.wide == .spacer_tail or cell.wide == .spacer_head) continue;
                const cp = cell.content.codepoint.data;
                if (cp != 0 and cp != ' ') {
                    row_non_empty = true;
                    break;
                }
            }
            if (row_non_empty) {
                last_row = r;
                has_any = true;
            }
        }
        if (!has_any) return out.toOwnedSlice(gpa);

        var utf8_buf: [4]u8 = undefined;
        for (0..last_row + 1) |r| {
            line.clearRetainingCapacity();
            var last_non_space: usize = 0;
            for (0..self.cols) |c| {
                const cell = page.cell_const(@intCast(c), @intCast(r)).?;
                if (cell.wide == .spacer_tail or cell.wide == .spacer_head) continue;
                const cp = cell.content.codepoint.data;
                if (cp == 0) {
                    try line.append(gpa, ' ');
                } else {
                    const n = std.unicode.utf8Encode(cp, &utf8_buf) catch 0;
                    try line.appendSlice(gpa, utf8_buf[0..n]);
                    if (cell.hasGrapheme()) {
                        if (page.lookupGrapheme(cell)) |extras| {
                            for (extras) |ecp| {
                                const en = std.unicode.utf8Encode(ecp, &utf8_buf) catch 0;
                                try line.appendSlice(gpa, utf8_buf[0..en]);
                            }
                        }
                    }
                    if (cp != ' ') last_non_space = line.items.len;
                }
            }
            if (r > 0) try out.append(gpa, '\n');
            try out.appendSlice(gpa, line.items[0..last_non_space]);
        }
        return out.toOwnedSlice(gpa);
    }

    fn active_screen(self: *Terminal) *Screen {
        return self.screens.active;
    }

    fn clear_cell_preserving_wide_invariant(page: *Page, x: u16, y: u16) void {
        const cell = page.cell_ptr(x, y) orelse return;
        switch (cell.wide) {
            .wide => {
                if (x + 1 < page.cols) {
                    const right = page.cell_ptr(x + 1, y).?;
                    if (right.wide == .spacer_tail) right.* = .{};
                }
            },
            .spacer_tail => {
                if (x > 0) {
                    const left = page.cell_ptr(x - 1, y).?;
                    if (left.wide == .wide) left.* = .{};
                }
            },
            .narrow, .spacer_head => {},
        }
        cell.* = .{};
    }

    fn scroll_up(self: *Terminal, top: u16, bottom: u16, count: u16) void {
        const scr = self.active_screen();
        const page = &scr.pages.data;
        if (top > bottom or bottom >= page.rows or count == 0) return;
        const height: u16 = bottom - top + 1;
        const shift: u16 = @min(count, height);
        const cols: usize = page.cols;
        if (top == 0 and self.screens.active_key == .primary) {
            for (0..shift) |i| scr.push_scrollback_row(self.gpa, @intCast(i));
        }
        if (shift < height) {
            var r: u16 = top;
            while (r + shift <= bottom) : (r += 1) {
                const dst = page.cells.items[@as(usize, r) * cols ..][0..cols];
                const src = page.cells.items[@as(usize, r + shift) * cols ..][0..cols];
                @memcpy(dst, src);
            }
        }
        var clear_r: u16 = bottom + 1 - shift;
        while (clear_r <= bottom) : (clear_r += 1) {
            const dst = page.cells.items[@as(usize, clear_r) * cols ..][0..cols];
            @memset(dst, .{});
        }
        scr.reset_prev();
    }

    fn scroll_down(self: *Terminal, top: u16, bottom: u16, count: u16) void {
        const scr = self.active_screen();
        const page = &scr.pages.data;
        if (top > bottom or bottom >= page.rows or count == 0) return;
        const height: u16 = bottom - top + 1;
        const shift: u16 = @min(count, height);
        const cols: usize = page.cols;
        if (shift < height) {
            var r: u16 = bottom;
            while (r >= top + shift) : (r -= 1) {
                const dst = page.cells.items[@as(usize, r) * cols ..][0..cols];
                const src = page.cells.items[@as(usize, r - shift) * cols ..][0..cols];
                @memcpy(dst, src);
                if (r == top + shift) break;
            }
        }
        var clear_r: u16 = top;
        while (clear_r < top + shift) : (clear_r += 1) {
            const dst = page.cells.items[@as(usize, clear_r) * cols ..][0..cols];
            @memset(dst, .{});
        }
        scr.reset_prev();
    }

    fn linefeed(self: *Terminal) void {
        const scr = self.active_screen();
        scr.pending_wrap = false;
        scr.reset_prev();
        if (scr.cursor.y == scr.scroll_bottom) {
            self.scroll_up(scr.scroll_top, scr.scroll_bottom, 1);
        } else if (scr.cursor.y + 1 < self.rows) {
            scr.cursor.y += 1;
        }
    }

    fn reverse_index(self: *Terminal) void {
        const scr = self.active_screen();
        scr.pending_wrap = false;
        scr.reset_prev();
        if (scr.cursor.y == scr.scroll_top) {
            self.scroll_down(scr.scroll_top, scr.scroll_bottom, 1);
        } else if (scr.cursor.y > 0) {
            scr.cursor.y -= 1;
        }
    }

    fn execute_c0(self: *Terminal, byte: u8) void {
        const scr = self.active_screen();
        switch (byte) {
            0x08 => { // BS
                scr.pending_wrap = false;
                scr.reset_prev();
                if (scr.cursor.x > 0) scr.cursor.x -= 1;
            },
            0x09 => { // HT
                scr.pending_wrap = false;
                scr.reset_prev();
                const next_stop: u16 = ((scr.cursor.x / 8) + 1) * 8;
                scr.cursor.x = @min(next_stop, self.cols - 1);
            },
            0x0A, 0x0B, 0x0C => self.linefeed(),
            0x0D => { // CR
                scr.pending_wrap = false;
                scr.reset_prev();
                scr.cursor.x = 0;
            },
            else => {},
        }
    }

    fn try_append_grapheme(self: *Terminal, cp: u21) bool {
        const scr = self.active_screen();
        const prev_coord = scr.prev_cell orelse return false;
        const page = &scr.pages.data;
        const cell = page.cell_ptr(prev_coord.x, prev_coord.y) orelse return false;

        const join = if (self.modes.grapheme_cluster)
            scr.cluster_state.should_join(scr.prev_cp, cp)
        else
            unicode.codepointWidth(cp) == 0;
        if (!join) return false;

        var buf: [GRAPHEME_EXTRA_MAX + 1]u21 = undefined;
        buf[0] = cell.content.codepoint.data;
        var count: usize = 1;
        if (cell.hasGrapheme()) {
            if (page.lookupGrapheme(cell)) |existing| {
                const take = @min(existing.len, GRAPHEME_EXTRA_MAX - 1);
                @memcpy(buf[1..][0..take], existing[0..take]);
                count += take;
            }
        }
        if (count < buf.len) {
            buf[count] = cp;
            count += 1;
            page.set_grapheme_extra(self.gpa, cell, buf[1..count]) catch return true;
        }
        scr.prev_cp = cp;

        // Under mode 2027, VS16 / keycap / ZWJ can widen a previously narrow cell from 1 to 2.
        if (self.modes.grapheme_cluster and cell.wide == .narrow) {
            const measured = unicode.graphemeWidth(u21, buf[0..count]);
            if (measured.width == 2 and prev_coord.x + 1 < self.cols) {
                clear_cell_preserving_wide_invariant(page, prev_coord.x + 1, prev_coord.y);
                cell.wide = .wide;
                const tail = page.cell_ptr(prev_coord.x + 1, prev_coord.y).?;
                tail.* = .{
                    .wide = .spacer_tail,
                    .style_val = cell.style_val,
                    .hyperlink = cell.hyperlink,
                    .hyperlink_id = cell.hyperlink_id,
                };
                if (prev_coord.x + 2 >= self.cols) {
                    scr.cursor.x = self.cols - 1;
                    scr.pending_wrap = true;
                } else {
                    scr.cursor.x = prev_coord.x + 2;
                    scr.pending_wrap = false;
                }
            }
        }
        return true;
    }

    fn write_cell_cluster(self: *Terminal, cps: []const u21, width: u2) void {
        if (cps.len == 0 or width == 0) return;
        const scr = self.active_screen();
        const page = &scr.pages.data;

        if (scr.pending_wrap) {
            if (self.modes.auto_wrap) {
                scr.cursor.x = 0;
                self.linefeed();
            } else {
                scr.pending_wrap = false;
            }
        }

        const effective_width: u2 = if (width == 2 and self.cols >= 2) 2 else 1;
        if (effective_width == 2 and scr.cursor.x + 1 >= self.cols) {
            if (self.modes.auto_wrap) {
                clear_cell_preserving_wide_invariant(page, scr.cursor.x, scr.cursor.y);
                const head_pad = page.cell_ptr(scr.cursor.x, scr.cursor.y).?;
                head_pad.* = .{
                    .wide = .spacer_head,
                    .style_val = self.pen_style,
                };
                scr.cursor.x = 0;
                self.linefeed();
            } else {
                scr.cursor.x = self.cols - 2;
            }
        }

        const x = scr.cursor.x;
        const y = scr.cursor.y;
        const link_id = if (self.active_hyperlink.items.len > 0)
            page.intern_hyperlink(self.gpa, self.active_hyperlink.items) catch 0
        else
            0;

        clear_cell_preserving_wide_invariant(page, x, y);
        if (effective_width == 2) {
            clear_cell_preserving_wide_invariant(page, x + 1, y);
        }

        const head = page.cell_ptr(x, y).?;
        head.* = .{
            .wide = if (effective_width == 2) .wide else .narrow,
            .content_tag = .codepoint,
            .content = .{ .codepoint = .{ .data = cps[0] } },
            .style_val = self.pen_style,
            .hyperlink = link_id != 0,
            .hyperlink_id = link_id,
        };
        if (cps.len > 1) {
            page.set_grapheme_extra(self.gpa, head, cps[1..]) catch |err| switch (err) {
                error.OutOfMemory => {},
            };
        }
        if (effective_width == 2) {
            const tail = page.cell_ptr(x + 1, y).?;
            tail.* = .{
                .wide = .spacer_tail,
                .style_val = self.pen_style,
                .hyperlink = link_id != 0,
                .hyperlink_id = link_id,
            };
        }

        scr.prev_cell = .{ .x = x, .y = y };
        scr.prev_cp = cps[cps.len - 1];
        scr.cluster_state = unicode.ClusterState.start(cps[0]);
        for (cps[1..]) |next_cp| {
            _ = scr.cluster_state.should_join(cps[0], next_cp);
        }

        if (x + effective_width >= self.cols) {
            scr.cursor.x = self.cols - 1;
            scr.pending_wrap = true;
        } else {
            scr.cursor.x = x + effective_width;
            scr.pending_wrap = false;
        }
    }

    fn put_codepoint(self: *Terminal, cp: u21) void {
        if (cp < 0x20 or (cp >= 0x7F and cp <= 0x9F)) return;
        if (self.try_append_grapheme(cp)) return;

        const width = unicode.codepointWidth(cp);
        if (width == 0) return;
        const single = [_]u21{cp};
        self.write_cell_cluster(&single, width);
    }

    fn dispatch_esc(self: *Terminal, esc: Esc) void {
        if (esc.intermediates.len != 0) return;
        const scr = self.active_screen();
        switch (esc.final) {
            '7' => { // DECSC
                scr.saved = .{
                    .x = scr.cursor.x,
                    .y = scr.cursor.y,
                    .style = self.pen_style,
                    .pending_wrap = scr.pending_wrap,
                };
            },
            '8' => { // DECRC
                scr.cursor.x = @min(scr.saved.x, self.cols - 1);
                scr.cursor.y = @min(scr.saved.y, self.rows - 1);
                self.pen_style = scr.saved.style;
                scr.pending_wrap = scr.saved.pending_wrap;
                scr.reset_prev();
            },
            'D' => self.linefeed(),
            'E' => {
                scr.cursor.x = 0;
                self.linefeed();
            },
            'M' => self.reverse_index(),
            'c' => { // RIS
                self.screens.primary.pages.data.clear_all();
                self.screens.alternate.pages.data.clear_all();
                self.screens.active_key = .primary;
                self.screens.active = self.screens.primary;
                self.modes = .{};
                self.pen_style = .{};
                self.active_hyperlink.clearRetainingCapacity();
                for ([_]*Screen{ self.screens.primary, self.screens.alternate }) |s| {
                    s.cursor.x = 0;
                    s.cursor.y = 0;
                    s.pending_wrap = false;
                    s.scroll_top = 0;
                    s.scroll_bottom = self.rows - 1;
                    s.saved = .{};
                    s.reset_prev();
                }
            },
            else => {},
        }
    }

    fn param_or(csi: CSI, idx: usize, default: u16) u16 {
        if (idx >= csi.params.len) return default;
        const v = csi.params[idx];
        return if (v == 0) default else v;
    }

    fn erase_range(page: *Page, row: u16, start_x: u16, end_x: u16, style: Style) void {
        if (row >= page.rows or start_x >= end_x) return;
        const clamped_end = @min(end_x, page.cols);
        var x = start_x;
        while (x < clamped_end) : (x += 1) {
            clear_cell_preserving_wide_invariant(page, x, row);
            const cell = page.cell_ptr(x, row).?;
            cell.style_val = style;
        }
    }

    fn set_private_mode(self: *Terminal, mode: u16, enabled: bool) void {
        switch (mode) {
            6 => {
                self.modes.origin = enabled;
                const scr = self.active_screen();
                scr.cursor.x = 0;
                scr.cursor.y = if (enabled) scr.scroll_top else 0;
                scr.pending_wrap = false;
                scr.reset_prev();
            },
            7 => self.modes.auto_wrap = enabled,
            25 => self.modes.cursor_visible = enabled,
            9 => self.modes.mouse_event_x10 = enabled,
            1000 => self.modes.mouse_event_normal = enabled,
            1002 => self.modes.mouse_event_button = enabled,
            1003 => self.modes.mouse_event_any = enabled,
            1004 => self.modes.focus_event = enabled,
            2004 => self.modes.bracketed_paste = enabled,
            2026 => self.modes.sync_output = enabled,
            2027 => self.modes.grapheme_cluster = enabled,
            1048 => {
                const scr = self.active_screen();
                if (enabled) {
                    scr.saved = .{
                        .x = scr.cursor.x,
                        .y = scr.cursor.y,
                        .style = self.pen_style,
                        .pending_wrap = scr.pending_wrap,
                    };
                } else {
                    scr.cursor.x = @min(scr.saved.x, self.cols - 1);
                    scr.cursor.y = @min(scr.saved.y, self.rows - 1);
                    self.pen_style = scr.saved.style;
                    scr.pending_wrap = scr.saved.pending_wrap;
                    scr.reset_prev();
                }
            },
            47, 1047, 1049 => {
                if (enabled) {
                    if (mode == 1049) {
                        const p = self.screens.primary;
                        p.saved = .{
                            .x = p.cursor.x,
                            .y = p.cursor.y,
                            .style = self.pen_style,
                            .pending_wrap = p.pending_wrap,
                        };
                    }
                    self.screens.active_key = .alternate;
                    self.screens.active = self.screens.alternate;
                    self.screens.alternate.pages.data.clear_all();
                    self.screens.alternate.cursor.x = 0;
                    self.screens.alternate.cursor.y = 0;
                    self.screens.alternate.pending_wrap = false;
                    self.screens.alternate.reset_prev();
                } else {
                    self.screens.active_key = .primary;
                    self.screens.active = self.screens.primary;
                    if (mode == 1049) {
                        const p = self.screens.primary;
                        p.cursor.x = @min(p.saved.x, self.cols - 1);
                        p.cursor.y = @min(p.saved.y, self.rows - 1);
                        self.pen_style = p.saved.style;
                        p.pending_wrap = p.saved.pending_wrap;
                    }
                    self.screens.primary.reset_prev();
                }
            },
            else => {},
        }
    }

    fn dispatch_csi(self: *Terminal, csi: CSI) void {
        if (csi.intermediates.len == 1 and csi.intermediates[0] == '?') {
            if (csi.final == 'h' or csi.final == 'l') {
                const enabled = csi.final == 'h';
                for (csi.params) |mode| self.set_private_mode(mode, enabled);
            }
            return;
        }
        if (csi.intermediates.len != 0) return;

        const scr = self.active_screen();
        const page = &scr.pages.data;
        switch (csi.final) {
            'A' => { // CUU
                scr.pending_wrap = false;
                scr.reset_prev();
                const n = param_or(csi, 0, 1);
                scr.cursor.y -|= n;
            },
            'B' => { // CUD
                scr.pending_wrap = false;
                scr.reset_prev();
                const n = param_or(csi, 0, 1);
                scr.cursor.y = @min(scr.cursor.y +| n, self.rows - 1);
            },
            'C' => { // CUF
                scr.pending_wrap = false;
                scr.reset_prev();
                const n = param_or(csi, 0, 1);
                scr.cursor.x = @min(scr.cursor.x +| n, self.cols - 1);
            },
            'D' => { // CUB
                scr.pending_wrap = false;
                scr.reset_prev();
                const n = param_or(csi, 0, 1);
                scr.cursor.x -|= n;
            },
            'E' => { // CNL
                scr.pending_wrap = false;
                scr.reset_prev();
                const n = param_or(csi, 0, 1);
                scr.cursor.y = @min(scr.cursor.y +| n, self.rows - 1);
                scr.cursor.x = 0;
            },
            'F' => { // CPL
                scr.pending_wrap = false;
                scr.reset_prev();
                const n = param_or(csi, 0, 1);
                scr.cursor.y -|= n;
                scr.cursor.x = 0;
            },
            'G', '`' => { // CHA
                scr.pending_wrap = false;
                scr.reset_prev();
                const col = param_or(csi, 0, 1) - 1;
                scr.cursor.x = @min(col, self.cols - 1);
            },
            'd' => { // VPA
                scr.pending_wrap = false;
                scr.reset_prev();
                const row = param_or(csi, 0, 1) - 1;
                scr.cursor.y = @min(row, self.rows - 1);
            },
            'H', 'f' => { // CUP / HVP
                scr.pending_wrap = false;
                scr.reset_prev();
                const row = param_or(csi, 0, 1) - 1;
                const col = param_or(csi, 1, 1) - 1;
                scr.cursor.y = @min(row, self.rows - 1);
                scr.cursor.x = @min(col, self.cols - 1);
            },
            'J' => { // ED
                scr.pending_wrap = false;
                scr.reset_prev();
                const mode: u16 = if (csi.params.len > 0) csi.params[0] else 0;
                const erase_style: Style = .{ .bg_color = self.pen_style.bg_color };
                switch (mode) {
                    0 => {
                        erase_range(page, scr.cursor.y, scr.cursor.x, self.cols, erase_style);
                        var r: u16 = scr.cursor.y + 1;
                        while (r < self.rows) : (r += 1) {
                            erase_range(page, r, 0, self.cols, erase_style);
                        }
                    },
                    1 => {
                        var r: u16 = 0;
                        while (r < scr.cursor.y) : (r += 1) {
                            erase_range(page, r, 0, self.cols, erase_style);
                        }
                        erase_range(page, scr.cursor.y, 0, scr.cursor.x + 1, erase_style);
                    },
                    2, 3 => {
                        if (self.pen_style.bg_color.val == .none) {
                            page.clear_all();
                        } else {
                            for (0..self.rows) |r| {
                                erase_range(page, @intCast(r), 0, self.cols, erase_style);
                            }
                        }
                    },
                    else => {},
                }
            },
            'K' => { // EL
                scr.pending_wrap = false;
                scr.reset_prev();
                const mode: u16 = if (csi.params.len > 0) csi.params[0] else 0;
                const erase_style: Style = .{ .bg_color = self.pen_style.bg_color };
                switch (mode) {
                    0 => erase_range(page, scr.cursor.y, scr.cursor.x, self.cols, erase_style),
                    1 => erase_range(page, scr.cursor.y, 0, scr.cursor.x + 1, erase_style),
                    2 => erase_range(page, scr.cursor.y, 0, self.cols, erase_style),
                    else => {},
                }
            },
            'X' => { // ECH
                scr.pending_wrap = false;
                scr.reset_prev();
                const n = param_or(csi, 0, 1);
                const erase_style: Style = .{ .bg_color = self.pen_style.bg_color };
                erase_range(page, scr.cursor.y, scr.cursor.x, scr.cursor.x +| n, erase_style);
            },
            'L' => { // IL
                if (scr.cursor.y >= scr.scroll_top and scr.cursor.y <= scr.scroll_bottom) {
                    self.scroll_down(scr.cursor.y, scr.scroll_bottom, param_or(csi, 0, 1));
                }
            },
            'M' => { // DL
                if (scr.cursor.y >= scr.scroll_top and scr.cursor.y <= scr.scroll_bottom) {
                    self.scroll_up(scr.cursor.y, scr.scroll_bottom, param_or(csi, 0, 1));
                }
            },
            'S' => self.scroll_up(scr.scroll_top, scr.scroll_bottom, param_or(csi, 0, 1)),
            'T' => self.scroll_down(scr.scroll_top, scr.scroll_bottom, param_or(csi, 0, 1)),
            'r' => { // DECSTBM
                const top = param_or(csi, 0, 1) - 1;
                const bottom = @min(param_or(csi, 1, self.rows) - 1, self.rows - 1);
                if (top < bottom) {
                    scr.scroll_top = top;
                    scr.scroll_bottom = bottom;
                } else {
                    scr.scroll_top = 0;
                    scr.scroll_bottom = self.rows - 1;
                }
                scr.cursor.x = 0;
                scr.cursor.y = 0;
                scr.pending_wrap = false;
                scr.reset_prev();
            },
            's' => {
                scr.saved = .{
                    .x = scr.cursor.x,
                    .y = scr.cursor.y,
                    .style = self.pen_style,
                    .pending_wrap = scr.pending_wrap,
                };
            },
            'u' => {
                scr.cursor.x = @min(scr.saved.x, self.cols - 1);
                scr.cursor.y = @min(scr.saved.y, self.rows - 1);
                self.pen_style = scr.saved.style;
                scr.pending_wrap = scr.saved.pending_wrap;
                scr.reset_prev();
            },
            'm' => self.apply_sgr(csi),
            else => {},
        }
    }

    fn has_subparam(csi: CSI, idx: usize) bool {
        if (idx >= 32) return false;
        return (csi.params_sep & (@as(u32, 1) << @intCast(idx))) != 0;
    }

    fn parse_extended_color(csi: CSI, idx: *usize) ?Style.Color {
        const i = idx.*;
        const sub = has_subparam(csi, i);
        if (i + 1 >= csi.params.len) return null;
        const kind = csi.params[i + 1];
        if (kind == 5) {
            if (i + 2 >= csi.params.len) return null;
            const pal: u8 = @truncate(csi.params[i + 2]);
            idx.* = i + 2;
            return .{ .val = .{ .palette = pal } };
        }
        if (kind == 2) {
            // Colon form `38:2:cs:r:g:b` (6 params) or `38:2:r:g:b` (5 params);
            // semicolon form `38;2;r;g;b` (5 params).
            if (sub and i + 5 < csi.params.len and has_subparam(csi, i + 1) and
                has_subparam(csi, i + 2) and has_subparam(csi, i + 3) and has_subparam(csi, i + 4))
            {
                const r: u8 = @truncate(csi.params[i + 3]);
                const g: u8 = @truncate(csi.params[i + 4]);
                const b: u8 = @truncate(csi.params[i + 5]);
                idx.* = i + 5;
                return .{ .val = .{ .rgb = .{ .r = r, .g = g, .b = b } } };
            }
            if (i + 4 < csi.params.len) {
                const r: u8 = @truncate(csi.params[i + 2]);
                const g: u8 = @truncate(csi.params[i + 3]);
                const b: u8 = @truncate(csi.params[i + 4]);
                idx.* = i + 4;
                return .{ .val = .{ .rgb = .{ .r = r, .g = g, .b = b } } };
            }
        }
        return null;
    }

    fn apply_sgr(self: *Terminal, csi: CSI) void {
        if (csi.params.len == 0) {
            self.pen_style = .{};
            return;
        }
        var i: usize = 0;
        while (i < csi.params.len) : (i += 1) {
            const p = csi.params[i];
            switch (p) {
                0 => self.pen_style = .{},
                1 => self.pen_style.flags.bold = true,
                2 => self.pen_style.flags.faint = true,
                3 => self.pen_style.flags.italic = true,
                4 => {
                    if (has_subparam(csi, i) and i + 1 < csi.params.len) {
                        i += 1;
                        self.pen_style.flags.underline = switch (csi.params[i]) {
                            0 => .none,
                            1 => .single,
                            2 => .double,
                            3 => .curly,
                            4 => .dotted,
                            5 => .dashed,
                            else => .single,
                        };
                    } else {
                        self.pen_style.flags.underline = .single;
                    }
                },
                5, 6 => self.pen_style.flags.blink = true,
                7 => self.pen_style.flags.inverse = true,
                8 => self.pen_style.flags.invisible = true,
                9 => self.pen_style.flags.strikethrough = true,
                21 => self.pen_style.flags.underline = .double,
                22 => {
                    self.pen_style.flags.bold = false;
                    self.pen_style.flags.faint = false;
                },
                23 => self.pen_style.flags.italic = false,
                24 => self.pen_style.flags.underline = .none,
                25 => self.pen_style.flags.blink = false,
                27 => self.pen_style.flags.inverse = false,
                28 => self.pen_style.flags.invisible = false,
                29 => self.pen_style.flags.strikethrough = false,
                30...37 => self.pen_style.fg_color = .{ .val = .{ .palette = @intCast(p - 30) } },
                38 => {
                    if (parse_extended_color(csi, &i)) |color| self.pen_style.fg_color = color;
                },
                39 => self.pen_style.fg_color = .{},
                40...47 => self.pen_style.bg_color = .{ .val = .{ .palette = @intCast(p - 40) } },
                48 => {
                    if (parse_extended_color(csi, &i)) |color| self.pen_style.bg_color = color;
                },
                49 => self.pen_style.bg_color = .{},
                53 => self.pen_style.flags.overline = true,
                55 => self.pen_style.flags.overline = false,
                58 => {
                    if (parse_extended_color(csi, &i)) |color| {
                        self.pen_style.underline_color = color;
                    }
                },
                59 => self.pen_style.underline_color = .{},
                90...97 => {
                    self.pen_style.fg_color = .{ .val = .{ .palette = @intCast(p - 90 + 8) } };
                },
                100...107 => {
                    self.pen_style.bg_color = .{ .val = .{ .palette = @intCast(p - 100 + 8) } };
                },
                else => {},
            }
        }
    }

    const OscCommand = enum { @"8", @"66" };

    fn dispatch_osc(self: *Terminal, payload: []const u8) void {
        const sep = std.mem.findScalar(u8, payload, ';') orelse return;
        const cmd = std.meta.stringToEnum(OscCommand, payload[0..sep]) orelse return;
        const rest = payload[sep + 1 ..];

        switch (cmd) {
            .@"8" => {
                // OSC 8 ; params ; uri
                const sep2 = std.mem.findScalar(u8, rest, ';') orelse return;
                const uri = rest[sep2 + 1 ..];
                self.active_hyperlink.clearRetainingCapacity();
                if (uri.len > 0) {
                    self.active_hyperlink.appendSlice(self.gpa, uri) catch |err| switch (err) {
                        error.OutOfMemory => {},
                    };
                }
            },
            .@"66" => {
                // Kitty text sizing / explicit width: OSC 66 ; w=N ; text
                const sep2 = std.mem.findScalar(u8, rest, ';') orelse return;
                const meta = rest[0..sep2];
                const text = rest[sep2 + 1 ..];
                var width: u2 = 1;
                var it = std.mem.splitScalar(u8, meta, ':');
                while (it.next()) |kv| {
                    if (std.mem.startsWith(u8, kv, "w=")) {
                        const parsed = std.fmt.parseInt(u8, kv[2..], 10) catch 1;
                        width = if (parsed >= 2) 2 else 1;
                    }
                }
                var cps: [GRAPHEME_EXTRA_MAX + 1]u21 = undefined;
                var count: usize = 0;
                var view = std.unicode.Utf8View.init(text) catch return;
                var iter = view.iterator();
                while (iter.nextCodepoint()) |cp| {
                    if (count < cps.len) {
                        cps[count] = cp;
                        count += 1;
                    }
                }
                if (count > 0) self.write_cell_cluster(cps[0..count], width);
            },
        }
    }
};

test "terminal: basic text, SGR truecolor/underline, OSC 8 link, alt screen, modes" {
    const gpa = std.testing.allocator;
    var term = try Terminal.init(std.testing.io, gpa, .{ .cols = 10, .rows = 3 });
    defer term.deinit(gpa);
    var stream = term.vtStream();
    defer stream.deinit();

    stream.nextSlice("\x1b[?2027h\x1b[1;4:3;38;2;10;20;30;58:2::40:50:60m");
    stream.nextSlice("\x1b]8;id=1;https://ziglang.org\x1b\\Hi\u{2764}\u{fe0f}");
    stream.nextSlice("\x1b]8;;\x1b\\\x1b[0m");

    const c0 = term.screens.active.pages.getCell(.{ .active = .{ .x = 0, .y = 0 } }).?;
    try std.testing.expectEqual(@as(u21, 'H'), c0.cell.content.codepoint.data);
    try std.testing.expect(c0.style().flags.bold);
    try std.testing.expectEqual(sgr.Attribute.Underline.curly, c0.style().flags.underline);
    const want_fg: Style.ColorValue = .{ .rgb = .{ .r = 10, .g = 20, .b = 30 } };
    const want_ul: Style.ColorValue = .{ .rgb = .{ .r = 40, .g = 50, .b = 60 } };
    try std.testing.expectEqual(want_fg, c0.style().fg_color.value());
    try std.testing.expectEqual(want_ul, c0.style().underline_color.value());
    try std.testing.expect(c0.cell.hyperlink);
    const link_id = c0.node.page().lookupHyperlink(c0.cell).?;
    const page = c0.node.page();
    const entry = page.hyperlink_set.get(page.memory, link_id);
    try std.testing.expectEqualStrings("https://ziglang.org", entry.uri.slice(page.memory));
    const heart = term.screens.active.pages.getCell(.{ .active = .{ .x = 2, .y = 0 } }).?;
    try std.testing.expectEqual(Cell.Wide.wide, heart.cell.wide);
    try std.testing.expect(heart.cell.hasGrapheme());

    const plain = try term.plainString(gpa);
    defer gpa.free(plain);
    try std.testing.expectEqualStrings("Hi\u{2764}\u{fe0f}", plain);
}
