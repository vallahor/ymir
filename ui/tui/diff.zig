//! The diff of two cell buffers into terminal bytes: only the changed cells, the cursor moved
//! only when it is not already there, one SGR with the changes, OSC 8 links, all inside
//! synchronized output. The color depth applies here, in `resolve`, and nowhere else.

const std = @import("std");
const cells = @import("cells.zig");
const assert = std.debug.assert;

const Buffer = cells.Buffer;
const Color = cells.Color;
const Style = cells.Style;
const Writer = std.Io.Writer;

pub const SYNC_BEGIN = "\x1b[?2026h";
pub const SYNC_END = "\x1b[?2026l";
pub const SGR_RESET = "\x1b[0m";
/// Reset SGR, then erase the screen: the terminal then matches a blank front buffer.
pub const CLEAR = "\x1b[0m\x1b[2J";
const LINK_CLOSE = "\x1b]8;;\x1b\\";
/// The parameters of one SGR: every attribute and three truecolor colors fit.
const SGR_PARAMS_BYTES_MAX = 128;

pub const Depth = enum(u8) {
    truecolor,
    palette_256,
    palette_16,
    /// NO_COLOR: attributes only.
    none,
};

pub const Options = struct {
    depth: Depth = .truecolor,
    method: cells.WidthMethod = .grapheme_cluster,
    /// Reset SGR and erase the screen first; the front buffer must be blank.
    clear: bool = false,
    /// Put the frame in `CSI ?2026h` … `CSI ?2026l`. Off when the caller adds bytes (the
    /// caret) inside its own pair.
    sync: bool = true,
};

pub const Stats = struct {
    /// Cells written (a wide grapheme counts once).
    cells: u32 = 0,
    cursor_moves: u32 = 0,
    sgr: u32 = 0,
};

/// True for GNU `screen` (`TERM=screen`, `screen.*`, or `screen-*`).
pub fn is_gnu_screen(term: []const u8) bool {
    return std.mem.eql(u8, term, "screen") or
        std.mem.startsWith(u8, term, "screen.") or
        std.mem.startsWith(u8, term, "screen-");
}

const TruecolorProgram = enum { ghostty, @"iTerm.app", WezTerm, vscode };
const Colorterm = enum { truecolor, @"24bit" };

/// The color depth from the environment: NO_COLOR gives none; COLORTERM truecolor or 24bit
/// gives truecolor; GNU `screen` without explicit COLORTERM falls back to 256 colors; a
/// TERM_PROGRAM known for truecolor gives truecolor; a TERM with truecolor or 256color gives
/// that depth; else 16.
pub fn depth_from_environment(
    no_color: ?[]const u8,
    colorterm: ?[]const u8,
    term: ?[]const u8,
    term_program: ?[]const u8,
) Depth {
    if (no_color) |value| {
        if (value.len > 0) return .none;
    }
    if (colorterm) |value| {
        if (std.meta.stringToEnum(Colorterm, value) != null) return .truecolor;
    }
    if (term) |value| {
        if (is_gnu_screen(value)) return .palette_256;
    }
    if (term_program) |value| {
        if (std.meta.stringToEnum(TruecolorProgram, value) != null) return .truecolor;
    }
    if (term) |value| {
        if (std.mem.find(u8, value, "truecolor") != null) return .truecolor;
        if (std.mem.find(u8, value, "256color") != null) return .palette_256;
    }
    return .palette_16;
}

/// The setting that forces a color depth over the environment.
pub const DEPTH_SETTING = "YMIR_TUI_COLORS";

const depth_settings: std.StaticStringMap(Depth) = .initComptime(.{
    .{ "truecolor", .truecolor },
    .{ "256", .palette_256 },
    .{ "16", .palette_16 },
    .{ "none", .none },
});

/// The depth that `DEPTH_SETTING` forces: truecolor, 256, 16 or none. Null: an unknown value.
pub fn depth_from_setting(value: []const u8) ?Depth {
    return depth_settings.get(value);
}

/// The 16 base colors as most terminals set them (xterm defaults).
const BASE_16 = [16][3]u8{
    .{ 0, 0, 0 },       .{ 205, 0, 0 },   .{ 0, 205, 0 },   .{ 205, 205, 0 },
    .{ 0, 0, 238 },     .{ 205, 0, 205 }, .{ 0, 205, 205 }, .{ 229, 229, 229 },
    .{ 127, 127, 127 }, .{ 255, 0, 0 },   .{ 0, 255, 0 },   .{ 255, 255, 0 },
    .{ 92, 92, 255 },   .{ 255, 0, 255 }, .{ 0, 255, 255 }, .{ 255, 255, 255 },
};
const CUBE_LEVELS = [6]u8{ 0, 95, 135, 175, 215, 255 };

fn distance(a: [3]u8, b: [3]u8) u32 {
    var sum: u32 = 0;
    for (a, b) |x, y| {
        const d: i32 = @as(i32, x) - y;
        sum += @intCast(d * d);
    }
    return sum;
}

fn palette_rgb(index: u8) [3]u8 {
    if (index < 16) return BASE_16[index];
    if (index >= 232) {
        const level: u8 = 8 + 10 * (index - 232);
        return .{ level, level, level };
    }
    const cube = index - 16;
    return .{ CUBE_LEVELS[cube / 36], CUBE_LEVELS[(cube / 6) % 6], CUBE_LEVELS[cube % 6] };
}

fn cube_level(value: u8) u8 {
    if (value < 48) return 0;
    if (value < 115) return 1;
    return @intCast((@as(u32, value) - 35) / 40);
}

/// The least chroma (brightest channel minus darkest) of a color with a clear hue.
const CHROMA_MIN = 24;

/// A color with a clear hue: its chroma is at least `CHROMA_MIN` and 30 % of its brightest
/// channel. The nearest color by distance turns a dark hue (the fill of a diff line) into a
/// gray; such a color keeps its hue at 256 and at 16 colors.
fn is_chromatic(rgb: [3]u8) bool {
    const high: u32 = @max(rgb[0], rgb[1], rgb[2]);
    const low: u32 = @min(rgb[0], rgb[1], rgb[2]);
    const chroma = high - low;
    return chroma >= CHROMA_MIN and chroma * 10 >= high * 3;
}

/// The base color of a hue: red, yellow, green, cyan, blue or magenta, in steps of 60
/// degrees from red; the bright one (8 to 15) when the brightest channel is 160 or more.
fn hue_16(rgb: [3]u8) u8 {
    const r: i32 = rgb[0];
    const g: i32 = rgb[1];
    const b: i32 = rgb[2];
    const high = @max(r, g, b);
    const chroma = high - @min(r, g, b);
    assert(chroma > 0);
    var hue: i32 = if (high == r)
        @divTrunc(60 * (g - b), chroma)
    else if (high == g)
        @divTrunc(60 * (b - r), chroma) + 120
    else
        @divTrunc(60 * (r - g), chroma) + 240;
    if (hue < 0) hue += 360;
    const sector: usize = @intCast(@mod(@divFloor(hue + 30, 60), 6));
    const base = [6]u8{ 1, 3, 2, 6, 4, 5 };
    const bright: u8 = if (high >= 160) 8 else 0;
    return base[sector] + bright;
}

fn nearest_256(rgb: [3]u8) u8 {
    const r = cube_level(rgb[0]);
    const g = cube_level(rgb[1]);
    const b = cube_level(rgb[2]);
    const cube_index: u8 = 16 + 36 * r + 6 * g + b;
    if (is_chromatic(rgb)) return cube_index;
    const average: u32 = (@as(u32, rgb[0]) + rgb[1] + rgb[2]) / 3;
    const gray_step: u8 = if (average < 8) 0 else @intCast(@min(23, (average - 8 + 5) / 10));
    const gray_index: u8 = 232 + gray_step;
    if (distance(palette_rgb(gray_index), rgb) < distance(palette_rgb(cube_index), rgb)) return gray_index;
    return cube_index;
}

/// A color with a clear hue gets the base color of its hue; another color the nearest of
/// black, white and their bright pair.
fn nearest_16(rgb: [3]u8) u8 {
    if (is_chromatic(rgb)) return hue_16(rgb);
    const grays = [4]u8{ 0, 8, 7, 15 };
    var best: u8 = 0;
    var best_distance: u32 = std.math.maxInt(u32);
    for (grays) |index| {
        const d = distance(BASE_16[index], rgb);
        if (d < best_distance) {
            best = index;
            best_distance = d;
        }
    }
    return best;
}

/// The color the terminal gets at a depth.
pub fn resolve_color(color: Color, depth: Depth) Color {
    return switch (color.kind) {
        .default => color,
        .palette => switch (depth) {
            .truecolor, .palette_256 => color,
            .palette_16 => if (color.r < 16) color else .palette(nearest_16(palette_rgb(color.r))),
            .none => .default,
        },
        .rgb => switch (depth) {
            .truecolor => color,
            .palette_256 => .palette(nearest_256(.{ color.r, color.g, color.b })),
            .palette_16 => .palette(nearest_16(.{ color.r, color.g, color.b })),
            .none => .default,
        },
    };
}

/// The style the terminal gets: colors at the depth, no link, and an underline color only
/// while underlined. At 16 colors and with no colors, a cell on the selection fill is in
/// reverse video in the terminal's own colors: the fill of a selection and the fills around
/// it (the hover and focus fills, the selected text of an input) fall to the same few base
/// colors there.
pub fn resolve(style: Style, depth: Depth) Style {
    var result = style.without_link();
    result.mods.selection = false;
    result.fg = resolve_color(style.fg, depth);
    result.bg = resolve_color(style.bg, depth);
    result.underline_color = if (style.mods.underline == .none) .default else resolve_color(style.underline_color, depth);
    if (style.mods.selection) {
        switch (depth) {
            .truecolor, .palette_256 => {},
            .palette_16, .none => {
                result.mods.reverse = true;
                result.fg = .default;
                result.bg = .default;
            },
        }
    }
    return result;
}

const Params = struct {
    writer: Writer,

    fn add(params: *Params, comptime format: []const u8, arguments: anytype) void {
        if (params.writer.end > 0) params.writer.writeByte(';') catch unreachable;
        params.writer.print(format, arguments) catch unreachable;
    }
};

const ColorSlot = enum { fg, bg, underline };

fn add_color(params: *Params, slot: ColorSlot, color: Color) void {
    switch (color.kind) {
        .default => params.add("{d}", .{@as(u8, switch (slot) {
            .fg => 39,
            .bg => 49,
            .underline => 59,
        })}),
        .palette => switch (slot) {
            .fg, .bg => {
                const base: u8 = if (slot == .fg) 30 else 40;
                if (color.r < 8) {
                    params.add("{d}", .{base + color.r});
                } else if (color.r < 16) {
                    params.add("{d}", .{base + 60 + color.r - 8});
                } else {
                    params.add("{d};5;{d}", .{ base + 8, color.r });
                }
            },
            .underline => params.add("58:5:{d}", .{color.r}),
        },
        .rgb => switch (slot) {
            .fg => params.add("38;2;{d};{d};{d}", .{ color.r, color.g, color.b }),
            .bg => params.add("48;2;{d};{d};{d}", .{ color.r, color.g, color.b }),
            .underline => params.add("58:2::{d}:{d}:{d}", .{ color.r, color.g, color.b }),
        },
    }
}

fn add_underline(params: *Params, underline: cells.Underline) void {
    switch (underline) {
        .none => params.add("24", .{}),
        .single => params.add("4", .{}),
        .double => params.add("4:2", .{}),
        .curly => params.add("4:3", .{}),
        .dotted => params.add("4:4", .{}),
        .dashed => params.add("4:5", .{}),
    }
}

fn add_flag(params: *Params, from: bool, to: bool, on: u8, off: u8) void {
    if (from == to) return;
    params.add("{d}", .{if (to) on else off});
}

/// The parameters that take the terminal from `from` to `to`, both resolved.
fn delta_params(params: *Params, from: Style, to: Style) void {
    const f = from.mods;
    const t = to.mods;
    // 22 removes bold and dim together: send it, then add back the one that stays.
    if ((f.bold and !t.bold) or (f.dim and !t.dim)) {
        params.add("22", .{});
        if (t.bold) params.add("1", .{});
        if (t.dim) params.add("2", .{});
    } else {
        add_flag(params, f.bold, t.bold, 1, 22);
        add_flag(params, f.dim, t.dim, 2, 22);
    }
    add_flag(params, f.italic, t.italic, 3, 23);
    add_flag(params, f.blink, t.blink, 5, 25);
    add_flag(params, f.reverse, t.reverse, 7, 27);
    add_flag(params, f.invisible, t.invisible, 8, 28);
    add_flag(params, f.strike, t.strike, 9, 29);
    add_flag(params, f.overline, t.overline, 53, 55);
    if (f.underline != t.underline) add_underline(params, t.underline);
    if (@as(u32, @bitCast(from.fg)) != @as(u32, @bitCast(to.fg))) add_color(params, .fg, to.fg);
    if (@as(u32, @bitCast(from.bg)) != @as(u32, @bitCast(to.bg))) add_color(params, .bg, to.bg);
    if (@as(u32, @bitCast(from.underline_color)) != @as(u32, @bitCast(to.underline_color))) {
        add_color(params, .underline, to.underline_color);
    }
}

/// Writes the shorter SGR of two: the changes only, or a reset and the whole style.
fn write_sgr(w: *Writer, from: Style, to: Style) Writer.Error!void {
    assert(!from.eql(to));
    var delta_bytes: [SGR_PARAMS_BYTES_MAX]u8 = undefined;
    var delta: Params = .{ .writer = .fixed(&delta_bytes) };
    delta_params(&delta, from, to);
    var reset_bytes: [SGR_PARAMS_BYTES_MAX]u8 = undefined;
    var reset: Params = .{ .writer = .fixed(&reset_bytes) };
    reset.add("0", .{});
    delta_params(&reset, .{}, to);
    const chosen = if (reset.writer.end < delta.writer.end) reset.writer.buffered() else delta.writer.buffered();
    try w.print("\x1b[{s}m", .{chosen});
}

/// The 32-bit FNV-1a of a URL: the OSC 8 id, so the parts of one link stay one link.
pub fn link_hash(url: []const u8) u32 {
    return std.hash.Fnv1a_32.hash(url);
}

fn write_link(w: *Writer, url: ?[]const u8) Writer.Error!void {
    const value = url orelse return w.writeAll(LINK_CLOSE);
    try w.print("\x1b]8;id={x:0>8};{s}\x1b\\", .{ link_hash(value), value });
}

const Pen = struct {
    x: u16 = 0,
    y: u16 = 0,
    /// False at the start of a frame and after a write that reached the last column
    /// (the terminal then waits to wrap).
    placed: bool = false,
    style: Style = .{},
    link: ?[]const u8 = null,
};

fn digits(value: u32) u32 {
    var count: u32 = 1;
    var rest = value;
    while (rest >= 10) : (rest /= 10) count += 1;
    return count;
}

/// The bytes of a relative move by `count` in one direction: `CSI C` or `CSI n C`.
fn relative_cost(count: u32) u32 {
    assert(count > 0);
    return 3 + if (count == 1) 0 else digits(count);
}

fn absolute_cost(x: u16, y: u16) u32 {
    if (x == 0 and y == 0) return 3;
    if (x == 0) return 3 + digits(y + 1);
    return 4 + digits(y + 1) + digits(x + 1);
}

fn write_relative(w: *Writer, count: u32, final: u8) Writer.Error!void {
    if (count == 1) return w.print("\x1b[{c}", .{final});
    try w.print("\x1b[{d}{c}", .{ count, final });
}

/// Moves the cursor to x, y with the shortest of CUP and a relative move.
fn move(w: *Writer, pen: *Pen, x: u16, y: u16, stats: *Stats) Writer.Error!void {
    if (pen.placed and pen.x == x and pen.y == y) return;
    stats.cursor_moves += 1;
    const absolute = absolute_cost(x, y);
    if (pen.placed and pen.y == y) {
        const count: u32 = if (x > pen.x) x - pen.x else pen.x - x;
        if (relative_cost(count) < absolute) {
            try write_relative(w, count, if (x > pen.x) 'C' else 'D');
            pen.x = x;
            return;
        }
    } else if (pen.placed and pen.x == x) {
        const count: u32 = if (y > pen.y) y - pen.y else pen.y - y;
        if (relative_cost(count) < absolute) {
            try write_relative(w, count, if (y > pen.y) 'B' else 'A');
            pen.y = y;
            return;
        }
    }
    if (x == 0 and y == 0) {
        try w.writeAll("\x1b[H");
    } else if (x == 0) {
        try w.print("\x1b[{d}H", .{y + 1});
    } else {
        try w.print("\x1b[{d};{d}H", .{ y + 1, x + 1 });
    }
    pen.x = x;
    pen.y = y;
    pen.placed = true;
}

/// Writes the bytes that turn the screen from `front` into `back`; nothing when they are
/// equal. The terminal must show `front` with SGR reset and no open link, as each diff
/// leaves it. The cursor position is not known at the start.
pub fn diff(front: *const Buffer, back: *const Buffer, w: *Writer, options: Options) Writer.Error!Stats {
    assert(front.cols == back.cols);
    assert(front.rows == back.rows);
    var stats: Stats = .{};
    var pen: Pen = .{};
    var started = false;
    if (options.clear) {
        if (options.sync) try w.writeAll(SYNC_BEGIN);
        try w.writeAll(CLEAR);
        started = true;
    }
    const front_cells = front.cells.slice();
    const f_texts = front_cells.items(.text);
    const f_widths = front_cells.items(.width);
    const f_styles = front_cells.items(.style);
    const back_cells = back.cells.slice();
    const texts = back_cells.items(.text);
    const widths = back_cells.items(.width);
    const styles = back_cells.items(.style);
    const cols = back.cols;
    const fast_row_cmp = !options.clear and
        front.graphemes.items.len == 0 and back.graphemes.items.len == 0 and
        front.link_spans.items.len == 0 and back.link_spans.items.len == 0;
    for (0..back.rows) |row| {
        const y: u16 = @intCast(row);
        if (fast_row_cmp) {
            const row_start = row * cols;
            const row_end = row_start + cols;
            if (std.mem.eql(
                u8,
                std.mem.sliceAsBytes(f_texts[row_start..row_end]),
                std.mem.sliceAsBytes(texts[row_start..row_end]),
            ) and
                std.mem.eql(u8, f_widths[row_start..row_end], widths[row_start..row_end]) and
                std.mem.eql(
                    u8,
                    std.mem.sliceAsBytes(f_styles[row_start..row_end]),
                    std.mem.sliceAsBytes(styles[row_start..row_end]),
                ))
            {
                continue;
            }
        }
        for (0..cols) |column| {
            const x: u16 = @intCast(column);
            const position = back.index(x, y);
            const width = widths[position];
            // The tail of a wide cell: its head writes it.
            if (width == 0) continue;
            if (Buffer.same_cell(front, position, back, position)) continue;
            if (!started) {
                if (options.sync) try w.writeAll(SYNC_BEGIN);
                started = true;
            }
            try move(w, &pen, x, y, &stats);
            const style = resolve(styles[position], options.depth);
            if (!style.eql(pen.style)) {
                try write_sgr(w, pen.style, style);
                pen.style = style;
                stats.sgr += 1;
            }
            const url = back.link_url(styles[position].link);
            const same_link = if (url) |a| (if (pen.link) |b| std.mem.eql(u8, a, b) else false) else pen.link == null;
            if (!same_link) {
                try write_link(w, url);
                pen.link = url;
            }
            var scratch: [4]u8 = undefined;
            const text = texts[position];
            const bytes = back.text_bytes(text, &scratch);
            const explicit = options.method == .explicit and (width == 2 or text.is_cluster());
            if (explicit) {
                try w.print("\x1b]66;w={d};{s}\x1b\\", .{ width, bytes });
            } else {
                try w.writeAll(bytes);
            }
            stats.cells += 1;
            if (x + width >= cols) {
                pen.placed = false;
            } else {
                pen.x = x + width;
            }
        }
    }
    if (!started) return stats;
    if (pen.link != null) try w.writeAll(LINK_CLOSE);
    if (!pen.style.eql(.{})) try w.writeAll(SGR_RESET);
    if (options.sync) try w.writeAll(SYNC_END);
    return stats;
}
