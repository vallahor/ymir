//! The pixel painter: the commands of a ymui frame as fills, clips and text on a backend, in
//! physical pixels. The painter decides every coordinate; a backend only draws (the SDL
//! renderer in `window.zig`, a recorder in the tests).
//!
//! Text: the 8 × 8 bitmap font that SDL3 has built in (`SDL_RenderDebugText`), drawn at an
//! integer scale, so it needs no font file and no other library. It draws ASCII; other
//! codepoints draw as one cell each. A font with shaping comes with the painter parts (G-R2).
//! Corners are square for now: the radius comes with the shapes (G-R2).

const std = @import("std");
const ymui = @import("ymui");

const assert = std.debug.assert;
const Frame = ymui.Frame;
const Command = ymui.Command;
const Rect = ymui.metrics.Rect;
const Size = ymui.metrics.Size;
const TextRole = ymui.metrics.TextRole;
const Rgba = ymui.command.Rgba;
const Icon = ymui.command.Icon;
const Caret = ymui.command.Caret;

/// The cell of SDL's built-in font, in its own pixels.
pub const GLYPH_PIXELS = 8;
/// The deepest nesting of clips: Clay nests one per scroll area.
pub const CLIP_DEPTH_MAX = 32;
/// The width of a bar caret and the height of an underline caret, in logical pixels.
pub const CARET_PIXELS: f32 = 2;
/// A coordinate past this many physical pixels is cut: Clay gives finite boxes, so this only
/// guards the cast.
const COORDINATE_MAX: f32 = 1 << 24;

/// The window's scales.
pub const Scale = struct {
    /// The window in logical pixels (SDL window coordinates): the layout unit.
    logical: Size,
    /// Physical pixels per logical pixel: 2 on a Retina display.
    density: f32 = 1,
    /// The scale of the ui tokens (spacing, the line): the display's content scale.
    ui: f32 = 1,

    /// From the window size in logical and in physical pixels, and the display scale (the
    /// density times the content scale). A zero or unknown value counts as 1.
    pub fn of(logical: Size, physical_width: f32, display_scale: f32) Scale {
        const sized = logical.width > 0 and physical_width > 0;
        const density = if (sized) physical_width / logical.width else 1;
        const ui = if (display_scale > 0) display_scale / density else 1;
        return .{ .logical = logical, .density = density, .ui = @max(ui, 0.25) };
    }
};

/// A rectangle in physical pixels.
pub const PixelRect = struct {
    x: i32,
    y: i32,
    width: i32,
    height: i32,

    pub fn is_empty(rect: PixelRect) bool {
        return rect.width <= 0 or rect.height <= 0;
    }

    pub fn intersect(a: PixelRect, b: PixelRect) PixelRect {
        const x0 = @max(a.x, b.x);
        const y0 = @max(a.y, b.y);
        const x1 = @min(a.x + a.width, b.x + b.width);
        const y1 = @min(a.y + a.height, b.y + b.height);
        return .{ .x = x0, .y = y0, .width = @max(x1 - x0, 0), .height = @max(y1 - y0, 0) };
    }
};

fn to_pixel(value: f32, density: f32) i32 {
    return @intFromFloat(@round(std.math.clamp(value * density, -COORDINATE_MAX, COORDINATE_MAX)));
}

/// The physical pixels of a logical box: each edge rounds on its own, so boxes that touch in
/// logical pixels touch in physical pixels.
pub fn pixel_rect(box: Rect, density: f32) PixelRect {
    const x0 = to_pixel(box.x, density);
    const y0 = to_pixel(box.y, density);
    const x1 = to_pixel(box.x + box.width, density);
    const y1 = to_pixel(box.y + box.height, density);
    return .{ .x = x0, .y = y0, .width = x1 - x0, .height = y1 - y0 };
}

/// The size of a role's text against the ui font size.
fn role_size(role: TextRole) f32 {
    return switch (role) {
        .ui, .mono, .bold => 1.5,
        .small => 1.25,
        .h1 => 2.5,
        .h2 => 2,
        .h3 => 1.75,
    };
}

/// The integer scale of the bitmap font for `role`, in physical pixels per font pixel.
pub fn glyph_scale(role: TextRole, scale: Scale) u8 {
    const wanted = @round(role_size(role) * scale.ui * scale.density);
    return @intFromFloat(std.math.clamp(wanted, 1, 32));
}

/// The cells of `text`: one per codepoint start; a byte that is not UTF-8 is a cell too.
pub fn cell_count(text: []const u8) u32 {
    var count: u32 = 0;
    for (text) |byte| {
        if (byte & 0xc0 != 0x80) count += 1;
    }
    return count;
}

/// The longest start of `text` that has at most `bytes_max` bytes, no NUL, and does not cut
/// a codepoint.
pub fn utf8_prefix(text: []const u8, bytes_max: usize) []const u8 {
    var end = @min(text.len, bytes_max);
    if (std.mem.findScalar(u8, text[0..end], 0)) |nul| end = nul;
    if (end == text.len) return text;
    // A continuation byte at the cut belongs to the codepoint before it: at most 3 steps back.
    for (0..3) |_| {
        if (end == 0 or text[end] & 0xc0 != 0x80) break;
        end -= 1;
    }
    return text[0..end];
}

/// The text measure in logical pixels: one line, the font's cells at the role's scale, and at
/// least the line of the metrics in height.
pub fn measure(role: TextRole, text: []const u8, scale: Scale) Size {
    const cell: f32 = @as(
        f32,
        @floatFromInt(@as(u32, GLYPH_PIXELS) * glyph_scale(role, scale)),
    ) / scale.density;
    const line = ymui.Metrics.pixels(scale.logical, scale.ui).line;
    return .{
        .width = @as(f32, @floatFromInt(cell_count(text))) * cell,
        .height = @max(line, cell * 1.25),
    };
}

/// The ASCII text of an icon: the bitmap font has no other glyphs.
pub fn icon_text(icon: Icon) []const u8 {
    return switch (icon) {
        .none => "",
        .close => "x",
        .menu => "=",
        .plus => "+",
        .minus => "-",
        .check => "*",
        .search => "/",
        .chevron_left => "<",
        .chevron_right => ">",
        .chevron_up => "^",
        .chevron_down => "v",
    };
}

/// Paints `frame` and its caret on `backend`, which has `fill(PixelRect, Rgba)`,
/// `clip(?PixelRect)`, `text(x, y, glyph_scale, Rgba, bytes)` and an `Error` set.
pub fn paint(
    frame: *const Frame,
    backend: anytype,
    scale: Scale,
    caret_color: Rgba,
) Painter(@TypeOf(backend.*)).Error!void {
    var painter: Painter(@TypeOf(backend.*)) = .{ .backend = backend, .scale = scale };
    try ymui.dispatch(frame, &painter);
    if (painter.depth != 0) try backend.clip(null);
    if (frame.extras.caret) |caret| try paint_caret(backend, caret, scale, caret_color);
}

fn paint_caret(backend: anytype, caret: Caret, scale: Scale, color: Rgba) !void {
    const box = pixel_rect(caret.box, scale.density);
    const thickness: i32 = @max(1, to_pixel(CARET_PIXELS, scale.density));
    const rect: PixelRect = switch (caret.shape) {
        .bar => .{ .x = box.x, .y = box.y, .width = thickness, .height = box.height },
        .block => box,
        .underline => .{
            .x = box.x,
            .y = box.y + box.height - thickness,
            .width = box.width,
            .height = thickness,
        },
    };
    if (!rect.is_empty()) try backend.fill(rect, color);
}

/// The dispatch target of `paint`: one handler per command kind.
pub fn Painter(comptime Backend: type) type {
    return struct {
        const P = @This();

        /// Valid for one `paint` call.
        backend: *Backend,
        scale: Scale,
        clips: [CLIP_DEPTH_MAX]PixelRect = undefined,
        depth: u8 = 0,

        pub const Error = Backend.Error || error{ ClipTooDeep, ClipUnbalanced };

        pub fn rectangle(
            p: *P,
            _: *const Frame,
            command: *const Command,
            payload: anytype,
        ) Error!void {
            const rect = pixel_rect(command.box, p.scale.density);
            if (rect.is_empty() or payload.color.a == 0) return;
            try p.backend.fill(rect, payload.color);
        }

        /// Four bands inside the box; the top and bottom bands take the corners.
        pub fn border(
            p: *P,
            _: *const Frame,
            command: *const Command,
            payload: anytype,
        ) Error!void {
            if (payload.color.a == 0) return;
            const box = pixel_rect(command.box, p.scale.density);
            const width = payload.width;
            const top = band(width.top, p.scale.density);
            const bottom = band(width.bottom, p.scale.density);
            const left = band(width.left, p.scale.density);
            const right = band(width.right, p.scale.density);
            const middle = box.height - top - bottom;
            const bands = [_]PixelRect{
                .{ .x = box.x, .y = box.y, .width = box.width, .height = top },
                .{
                    .x = box.x,
                    .y = box.y + box.height - bottom,
                    .width = box.width,
                    .height = bottom,
                },
                .{ .x = box.x, .y = box.y + top, .width = left, .height = middle },
                .{
                    .x = box.x + box.width - right,
                    .y = box.y + top,
                    .width = right,
                    .height = middle,
                },
            };
            for (bands) |rect| {
                if (!rect.is_empty()) try p.backend.fill(rect, payload.color);
            }
        }

        /// The text starts at the box's left edge and sits in the middle of its height. Bold
        /// draws twice, one physical pixel apart.
        pub fn text(
            p: *P,
            frame: *const Frame,
            command: *const Command,
            payload: anytype,
        ) Error!void {
            const data = frame.user_data(command);
            const role: TextRole = if (data) |item| item.role else .ui;
            const icon: Icon = if (data) |item| item.icon else .none;
            const bold = role == .bold or (if (data) |item| item.mods.bold else false);
            const bytes = if (icon != .none) icon_text(icon) else frame.bytes(payload.text);
            if (bytes.len == 0 or payload.color.a == 0) return;
            const box = pixel_rect(command.box, p.scale.density);
            const glyph = glyph_scale(role, p.scale);
            const height: i32 = @as(i32, GLYPH_PIXELS) * glyph;
            const y = box.y + @divFloor(box.height - height, 2);
            try p.backend.text(box.x, y, glyph, payload.color, bytes);
            if (bold) try p.backend.text(box.x + 1, y, glyph, payload.color, bytes);
        }

        /// No images yet: the box shows its color.
        pub fn image(
            p: *P,
            frame: *const Frame,
            command: *const Command,
            payload: anytype,
        ) Error!void {
            return p.rectangle(frame, command, payload);
        }

        /// A clip is the box inside the clip around it.
        pub fn scissor_start(
            p: *P,
            _: *const Frame,
            command: *const Command,
            _: anytype,
        ) Error!void {
            if (p.depth >= CLIP_DEPTH_MAX) return error.ClipTooDeep;
            var rect = pixel_rect(command.box, p.scale.density);
            if (p.depth > 0) rect = rect.intersect(p.clips[p.depth - 1]);
            p.clips[p.depth] = rect;
            p.depth += 1;
            try p.backend.clip(rect);
        }

        pub fn scissor_end(p: *P, _: *const Frame, _: *const Command, _: anytype) Error!void {
            if (p.depth == 0) return error.ClipUnbalanced;
            p.depth -= 1;
            try p.backend.clip(if (p.depth > 0) p.clips[p.depth - 1] else null);
        }

        /// The renderer has no overlay color (no `support_overlay_color`): the commands inside
        /// draw as they are, as in the TUI.
        pub fn overlay_start(_: *P, _: *const Frame, _: *const Command, _: anytype) Error!void {}
        pub fn overlay_end(_: *P, _: *const Frame, _: *const Command, _: anytype) Error!void {}
        pub fn custom(_: *P, _: *const Frame, _: *const Command, _: anytype) Error!void {}
    };
}

/// A border side in physical pixels: at least one pixel when the side has a width.
fn band(width: u16, density: f32) i32 {
    if (width == 0) return 0;
    return @max(1, to_pixel(@floatFromInt(width), density));
}
