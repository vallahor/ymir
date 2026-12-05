//! The dispatch of a frame's render commands into a cell buffer (14-tui section 3): a
//! rectangle fills cells, a border draws box drawing characters, a text writes graphemes with
//! the SGR of its role, a scissor sets the buffer clip. The user data gives the role, the
//! modifiers, the link, the border kind and the radius.

const std = @import("std");
const ymui = @import("ymui");
const cells = @import("cells.zig");

const assert = std.debug.assert;
const command = ymui.command;
const Frame = command.Frame;
const Command = command.Command;
const Rgba = command.Rgba;
const Buffer = cells.Buffer;
const Clip = cells.Clip;
const Style = cells.Style;
const CellRect = ymui.cells.CellRect;

/// Scissors nested deeper than this clip everything inside them.
pub const CLIP_DEPTH_MAX = 64;
/// An image draws as this text: the terminal graphics come later.
pub const IMAGE_PLACEHOLDER = "[image]";

pub const Options = struct {
    method: cells.WidthMethod = .grapheme_cluster,
    /// The colors a translucent rectangle mixes with where a cell has the terminal's default
    /// color: the theme's text and background.
    foreground: Rgba = command.Theme.default.rgba(.text),
    background: Rgba = command.Theme.default.rgba(.background),
};

/// Draws the commands of `frame` into `buffer`, in order, over what it holds.
pub fn paint(frame: *const Frame, buffer: *Buffer, options: Options) void {
    var painter: Painter = .{ .buffer = buffer, .options = options, .source = frame.source };
    buffer.set_clip(buffer.screen());
    command.dispatch(frame, &painter) catch |err| switch (err) {};
    buffer.set_clip(buffer.screen());
}

/// The SGR attributes of a text role: H1 is bold and underlined, H2, H3 and Bold are bold,
/// Small is dim; Ui and Mono have none.
pub fn role_mods(role: ymui.metrics.TextRole) cells.Mods {
    return switch (role) {
        .ui, .medium, .mono => .{},
        .small => .{ .dim = true },
        .bold, .h2, .h3 => .{ .bold = true },
        .h1 => .{ .bold = true, .underline = .single },
    };
}

/// The mods of a text: its role's, plus the modifiers of its user data.
pub fn text_mods(role: ymui.metrics.TextRole, modifiers: ymui.metrics.Modifiers) cells.Mods {
    var mods = role_mods(role);
    if (modifiers.bold) mods.bold = true;
    if (modifiers.italic) mods.italic = true;
    if (modifiers.strike) mods.strike = true;
    if (modifiers.underline and mods.underline == .none) mods.underline = .single;
    return mods;
}

fn rgb(color: Rgba) cells.Color {
    return .rgb(color.r, color.g, color.b);
}

/// A color of the frame as a cell color. With the terminal's own colors, a color that is not
/// opaque is the terminal's default color (SGR 39 and 49) and a color of `themes.ANSI_16` is
/// its index.
fn cell_color(source: command.ColorSource, color: Rgba) cells.Color {
    switch (source) {
        .rgb => return rgb(color),
        .terminal => {
            if (color.a != 0xff) return .default;
            for (ymui.themes.ANSI_16, 0..) |ansi, index| {
                if (ansi.r == color.r and ansi.g == color.g and ansi.b == color.b) {
                    return .palette(@intCast(index));
                }
            }
            return rgb(color);
        },
    }
}

/// The mods of a fill with the terminal's own colors: the selection is reverse video, the
/// focus bold and the hover underlined; the other fills have none.
fn terminal_fill_mods(token: command.ColorToken) cells.Mods {
    return switch (token) {
        .selection, .text_selection, .line_active_bg => .{ .reverse = true },
        .focus => .{ .bold = true },
        .input, .bubble, .code, .tab_hover, .border_focus, .faint_text => .{},
        .off, .splitter, .pane_border, .title_bar, .tab_bar, .tab_active, .border_variant => .{},
        .tab_outline => .{},
        .clear, .line_number, .line_number_active => .{},
        .hover => .{ .underline = .single },
        .none, .background, .surface, .raised, .border, .text, .muted, .accent => .{},
        .danger, .success, .warning, .diff_add, .diff_remove, .strong, .faint, .scrim => .{},
        .danger_text, .tool => .{},
    };
}

/// `top` over `base` with the alpha of `top`.
fn mix(base: Rgba, top: Rgba) cells.Color {
    const alpha: u32 = top.a;
    const parts = [3][2]u8{ .{ base.r, top.r }, .{ base.g, top.g }, .{ base.b, top.b } };
    var out: [3]u8 = undefined;
    for (parts, &out) |part, *channel| {
        const sum = @as(u32, part[1]) * alpha + @as(u32, part[0]) * (255 - alpha);
        channel.* = @intCast(@divFloor(sum + 127, 255));
    }
    return .rgb(out[0], out[1], out[2]);
}

fn rgba_of(color: cells.Color, fallback: Rgba) Rgba {
    return switch (color.kind) {
        .rgb => .{ .r = color.r, .g = color.g, .b = color.b, .a = 0xff },
        .default, .palette => fallback,
    };
}

fn edge(value: i32) u16 {
    return @intCast(std.math.clamp(value, 0, std.math.maxInt(u16)));
}

/// The clip of a box on the grid; a box off the grid gives an empty clip.
pub fn clip_of(rect: CellRect) Clip {
    return .{
        .left = edge(rect.x),
        .top = edge(rect.y),
        .right = edge(rect.x +| @max(rect.width, 0)),
        .bottom = edge(rect.y +| @max(rect.height, 0)),
    };
}

const BoxGlyphs = struct {
    corners: ymui.cells.Corners,
    horizontal: u21,
    vertical: u21,
};

/// The glyphs of a border: heavy lines go with the heavy corners of a square focus ring.
pub fn box_glyphs(radius: ymui.metrics.Radius, border: ymui.metrics.BorderKind) BoxGlyphs {
    const heavy = radius == .none and border == .focus;
    return .{
        .corners = ymui.cells.corners(radius, border),
        .horizontal = if (heavy) '━' else '─',
        .vertical = if (heavy) '┃' else '│',
    };
}

const Painter = struct {
    buffer: *Buffer,
    options: Options,
    source: command.ColorSource,
    clips: [CLIP_DEPTH_MAX]Clip = undefined,
    clips_len: u32 = 0,
    /// Scissors past the limit; while there are any, the clip is empty.
    clips_over: u32 = 0,
    clip_at_limit: Clip = .{},

    pub const Error = error{};

    fn data_of(frame: *const Frame, item: *const Command) command.UserData {
        return if (frame.user_data(item)) |data| data.* else .{};
    }

    /// The fill under a grapheme of `width` at x, y: of its first cell in the clip, in `style`.
    fn put_fill(painter: *const Painter, x: i32, y: i32, width: u2, style: *Style) void {
        const buffer = painter.buffer;
        for (0..width) |offset| {
            const column = x + @as(i32, @intCast(offset));
            if (buffer.clip.contains(column, y)) {
                const under = buffer.cell(@intCast(column), @intCast(y)).style;
                style.bg = under.bg;
                style.mods.selection = under.mods.selection;
                if (painter.source == .rgb) return;
                // The mods of a fill in the terminal's own colors.
                if (under.mods.reverse) style.mods.reverse = true;
                if (under.mods.bold) style.mods.bold = true;
                if (style.mods.underline == .none) style.mods.underline = under.mods.underline;
                return;
            }
        }
        style.bg = .default;
        style.mods.selection = false;
    }

    pub fn rectangle(
        painter: *Painter,
        frame: *const Frame,
        item: *const Command,
        payload: anytype,
    ) Error!void {
        const color: Rgba = payload.color;
        const area = clip_of(ymui.cells.round_edges(item.box));
        if (frame.source == .terminal) {
            // No surface fills: a surface clears its cells to the terminal's default color.
            const token = data_of(frame, item).color;
            // No scrim: a fill of the whole screen would clear what is under a modal.
            switch (token) {
                .none, .scrim => return,
                else => {},
            }
            const mods = terminal_fill_mods(token);
            const plain = @as(u16, @bitCast(mods)) == 0;
            const bg: cells.Color = if (plain) cell_color(.terminal, color) else .default;
            painter.buffer.fill(area, .{ .bg = bg, .mods = mods });
            return;
        }
        if (color.a == 0) return;
        if (color.a == 0xff) {
            const selection = data_of(frame, item).color == .selection;
            painter.buffer.fill(area, .{ .bg = rgb(color), .mods = .{ .selection = selection } });
            return;
        }
        // A translucent fill keeps the text and mixes its color into both colors of a cell.
        const buffer = painter.buffer;
        const box = area.intersect(buffer.clip);
        const styles = buffer.cells.slice().items(.style);
        var y = box.top;
        while (y < box.bottom) : (y += 1) {
            var x = box.left;
            while (x < box.right) : (x += 1) {
                const style = &styles[buffer.index(x, y)];
                style.fg = mix(rgba_of(style.fg, painter.options.foreground), color);
                style.bg = mix(rgba_of(style.bg, painter.options.background), color);
            }
        }
    }

    pub fn border(painter: *Painter, frame: *const Frame, item: *const Command, payload: anytype) Error!void {
        const color: Rgba = payload.color;
        if (color.a == 0) return;
        const sides: command.Sides = payload.width;
        const data = data_of(frame, item);
        const rect = ymui.cells.round_edges(item.box);
        if (rect.width <= 0 or rect.height <= 0) return;
        const glyphs = box_glyphs(data.radius, data.border);
        const right = rect.x + rect.width - 1;
        const bottom = rect.y + rect.height - 1;
        const clip = painter.buffer.clip;
        // Only the columns and rows in the clip: a box can be far larger than the screen.
        const first_x = @max(rect.x, @as(i32, clip.left));
        const last_x = @min(right, @as(i32, clip.right) - 1);
        const first_y = @max(rect.y, @as(i32, clip.top));
        const last_y = @min(bottom, @as(i32, clip.bottom) - 1);
        if (first_x > last_x or first_y > last_y) return;
        var y = first_y;
        while (y <= last_y) : (y += 1) {
            const on_top = sides.top > 0 and y == rect.y;
            const on_bottom = sides.bottom > 0 and y == bottom;
            var x = first_x;
            while (x <= last_x) : (x += 1) {
                const on_left = sides.left > 0 and x == rect.x;
                const on_right = sides.right > 0 and x == right;
                const glyph: u21 = if (on_top and on_left)
                    glyphs.corners.top_left
                else if (on_top and on_right)
                    glyphs.corners.top_right
                else if (on_bottom and on_left)
                    glyphs.corners.bottom_left
                else if (on_bottom and on_right)
                    glyphs.corners.bottom_right
                else if (on_top or on_bottom)
                    glyphs.horizontal
                else if (on_left or on_right)
                    glyphs.vertical
                else {
                    // Inside: jump to the right edge.
                    if (x < right) x = right - 1;
                    continue;
                };
                var style: Style = .{ .fg = cell_color(frame.source, color) };
                painter.put_fill(x, y, 1, &style);
                painter.buffer.put(x, y, .codepoint(glyph), 1, style);
            }
        }
    }

    fn write(painter: *Painter, x: i32, y: i32, bytes: []const u8, style: Style) void {
        const buffer = painter.buffer;
        var segmenter: cells.Segmenter = .{ .text = bytes, .method = painter.options.method };
        var column = x;
        // Each grapheme takes at least one byte.
        for (0..bytes.len) |_| {
            if (column >= buffer.clip.right) return;
            const grapheme = segmenter.next() orelse return;
            var cell_style = style;
            painter.put_fill(column, y, grapheme.width, &cell_style);
            buffer.put_grapheme(column, y, &grapheme, cell_style);
            column += grapheme.width;
        }
    }

    pub fn text(painter: *Painter, frame: *const Frame, item: *const Command, payload: anytype) Error!void {
        const data = data_of(frame, item);
        const color: Rgba = payload.color;
        var style: Style = .{ .mods = text_mods(data.role, data.mods) };
        // A text with no color takes the terminal's default.
        if (color.a > 0) style.fg = cell_color(frame.source, color);
        // The terminal's own colors have no strong text color: it is bold.
        if (frame.source == .terminal and data.color == .strong) style.mods.bold = true;
        if (data.link.len > 0) style.link = painter.buffer.add_link(frame.bytes(data.link));
        const rect = ymui.cells.round_edges(item.box);
        painter.write(rect.x, rect.y, frame.bytes(payload.text), style);
    }

    pub fn image(painter: *Painter, _: *const Frame, item: *const Command, _: anytype) Error!void {
        const rect = ymui.cells.round_edges(item.box);
        const saved = painter.buffer.clip;
        painter.buffer.set_clip(clip_of(rect).intersect(saved));
        painter.write(rect.x, rect.y, IMAGE_PLACEHOLDER, .{ .mods = .{ .dim = true } });
        painter.buffer.clip = saved;
    }

    pub fn scissor_start(painter: *Painter, _: *const Frame, item: *const Command, _: anytype) Error!void {
        const buffer = painter.buffer;
        if (painter.clips_over > 0 or painter.clips_len == CLIP_DEPTH_MAX) {
            if (painter.clips_over == 0) painter.clip_at_limit = buffer.clip;
            painter.clips_over += 1;
            buffer.clip = .{};
            return;
        }
        painter.clips[painter.clips_len] = buffer.clip;
        painter.clips_len += 1;
        buffer.set_clip(clip_of(ymui.cells.round_edges(item.box)).intersect(buffer.clip));
    }

    /// An end without a start does nothing.
    pub fn scissor_end(painter: *Painter, _: *const Frame, _: *const Command, _: anytype) Error!void {
        if (painter.clips_over > 0) {
            painter.clips_over -= 1;
            if (painter.clips_over == 0) painter.buffer.clip = painter.clip_at_limit;
            return;
        }
        if (painter.clips_len == 0) return;
        painter.clips_len -= 1;
        painter.buffer.clip = painter.clips[painter.clips_len];
    }

    /// The TUI has no overlay color (no `support_overlay_color`): the commands inside draw as
    /// they are.
    pub fn overlay_start(_: *Painter, _: *const Frame, _: *const Command, _: anytype) Error!void {}
    pub fn overlay_end(_: *Painter, _: *const Frame, _: *const Command, _: anytype) Error!void {}

    /// No custom drawing in cells yet: nothing.
    pub fn custom(
        painter: *Painter,
        frame: *const Frame,
        item: *const Command,
        effect: @FieldType(Command.Kind, "custom"),
    ) Error!void {
        switch (effect) {
            .color, .shimmer, .composer_hill => {},
            .popup_shadow => |shadow| {
                // Leave the terminal palette and its unknown default background alone.
                if (frame.source == .terminal) return;
                var shade = item.*;
                shade.box.y += shadow.offset_y;
                try painter.rectangle(frame, &shade, .{ .color = shadow.color });
            },
        }
    }
};
