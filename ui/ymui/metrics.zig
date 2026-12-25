//! The units of a frame. Levi has no unit of its own: each renderer gives a Metrics value at the
//! start of a frame (cells for the TUI, logical pixels for the GUI), and the ui layer turns the
//! tokens of the elements (spacing, borders, radius) into numbers with it. Screens and
//! components use the tokens only.

const std = @import("std");
const event = @import("event.zig");
const levi = @import("levi");

pub const Unit = enum(u8) { cell, pixel };

/// The spacing scale.
pub const Space = enum(u8) {
    none,
    xs,
    sm,
    md,
    lg,
    xl,
    tab_gap,
    toolbar_pad,
    row_gap,
    picker_lead,
    picker_tail,
    label_overhang,
    file_icon_gap,
    text_pad,
    /// Separation of a name and its secondary label, including room for the glyph bearing.
    label_gap,
    compact_height,
    section_pad,
    /// Page and dialog padding.
    xxl,
    xxxl,
    /// The logical horizontal inset of a single-line field.
    field_side_pad,
    /// Vertical gap between adjacent list and menu rows so row fills never touch.
    menu_row_gap,
    /// Inset between a menu or popover edge and its row hover or selected fills.
    menu_hover_inset,
};

/// The height of a control (a button, a field, a row of a menu): 18, 22, 28 and 32 logical
/// pixels at scale 1, one line in cells.
pub const ControlSize = enum(u8) {
    compact,
    default,
    medium,
    large,

    pub const xs: ControlSize = .compact;
    pub const sm: ControlSize = .default;
    pub const md: ControlSize = .medium;
    pub const lg: ControlSize = .large;
};

/// The width of a control in a settings row or a form, by what it holds.
pub const ControlWidth = enum(u8) {
    /// A number of a few digits.
    number,
    /// One short word: a select of modes.
    short,
    /// A name: the default select.
    medium,
    /// A long name or a model id.
    long,
    /// A path, a URL or a command.
    field,
};

/// A border: none, a thin line, or the focus ring.
pub const BorderKind = enum(u8) { none, thin, focus, hairline };

/// Corners: square, or round (╭ ╮ ╰ ╯ in cells).
pub const Radius = enum(u8) {
    none,
    round,
    card,
    group,
    inner,
    pill,
    bubble,
    chip,
    checkbox,
    field,
};

/// The text role picks a font in pixels and SGR attributes in cells.
pub const TextRole = enum(u8) { ui, mono, small, bold, h1, h2, h3, medium };

/// Compact labels have an explicit em and line in logical points at scale one.
pub const TypeStyle = enum(u3) {
    normal,
    body,
    caption,
    stat,
    /// Use the role's font box without extra leading.
    editor,

    pub const Points = struct { em: f32, line: f32 };

    pub fn points(style: TypeStyle) ?Points {
        return switch (style) {
            .normal, .editor => null,
            .body => .{ .em = 14, .line = 22 },
            .caption => .{ .em = 12, .line = 18 },
            .stat => .{ .em = 11, .line = 17 },
        };
    }
};

pub const LabelType = struct { role: TextRole = .ui, style: TypeStyle = .normal };

pub const Modifiers = bitpack struct(u8) {
    bold: bool = false,
    italic: bool = false,
    underline: bool = false,
    strike: bool = false,
    _padding: u4 = 0,
};

pub const Point = event.Point;
pub const Size = event.Size;

pub const Rect = struct {
    x: f32 = 0,
    y: f32 = 0,
    width: f32 = 0,
    height: f32 = 0,

    /// The left and top edges are in the box, the right and bottom edges are not.
    pub fn contains(rect: Rect, point: Point) bool {
        if (point.x < rect.x) return false;
        if (point.y < rect.y) return false;
        if (point.x >= rect.x + rect.width) return false;
        return point.y < rect.y + rect.height;
    }

    pub fn center(rect: Rect) Point {
        return .{ .x = rect.x + rect.width / 2, .y = rect.y + rect.height / 2 };
    }
};

/// What a renderer can do beyond the required calls (its `support_*` declarations).
pub const Support = bitpack struct(u8) {
    mouse: bool = false,
    hover: bool = false,
    overlay_color: bool = false,
    images: bool = false,
    ime_rect: bool = false,
    open_url: bool = false,
    accessibility: bool = false,
    _padding: u1 = 0,
};

/// Base layout dimensions for formatted text, before the UI scale. The table bearing
/// is in device pixels, and tab width is in monospace cells.
pub const RichText = struct {
    pub const FENCE_HEADER = 34;
    pub const FENCE_PAD_X = 14;
    pub const FENCE_PAD_Y = 12;
    pub const MONO_PITCH = 19.5;
    pub const TAB_COLUMNS = 4;
    pub const TABLE_PAD_X = 12;
    pub const TABLE_PAD_Y = 6;
    pub const TABLE_BEARING = 2;
    pub const TABLE_COL_MIN_CAP = 120;
    pub const LIST_INDENT = 24;
    pub const LIST_MARK_X = 4;
    pub const FILE_PAD = 6;
    pub const FILE_ICON_SLOT = 20;
    pub const CODE_PAD = 5;
    pub const CHIP_INSET_Y = 2;
    pub const CODE_FILL_ALPHA = 26;
};

/// Logical pixel defaults for conversation rows. Device density is applied by the renderer,
/// not here. Keep fractional line boxes: rounding each tool pitch makes a long run drift.
pub const ChatSpacing = struct {
    message: f32 = 8,
    footer: f32 = 14,
    reply: f32 = 4,
    run: f32 = 8,
    tool_row: f32 = 2,
    work_disclosure_lane: f32 = 14,
    notice: f32 = 3,
    queue: f32 = 12,
    subagent_row: f32 = 24,
    bubble_inner: f32 = 8,
    own_neighbor: f32 = 4,
    block: f32 = 10,
    heading_lead: f32 = 6,
    item: f32 = 4,
    // Body and action rows include their leading. The H2 line includes six points of leading.
    body_line: f32 = 21.5,
    action_line: f32 = 18.5,
    heading_line: [3]f32 = .{ 31, 27.5, 24 },

    fn pixels(scale: f32) ChatSpacing {
        var result: ChatSpacing = .{};
        inline for (@typeInfo(ChatSpacing).@"struct".field_names) |name| {
            const field = &@field(result, name);
            if (@TypeOf(field.*) == f32) field.* *= scale else for (field) |*height| {
                height.* *= scale;
            }
        }
        return result;
    }
};

pub const Metrics = struct {
    chat: ChatSpacing = .{},
    /// Physical pixels per layout point. Zero keeps the exact cell or test measure.
    density: f32 = 0,

    unit: Unit,
    /// The layout area of the frame, in the unit.
    size: Size,
    spacing: std.EnumArray(Space, u16),
    borders: std.EnumArray(BorderKind, u16),
    radii: std.EnumArray(Radius, f32),
    /// One text line in the unit: the step of one wheel line.
    line: f32,
    /// The width of a side panel (a session list) next to the main column.
    side_panel_width: f32,
    /// The narrowest frame that shows a side panel by default: narrower, the main column takes
    /// the whole frame.
    side_panel_frame_min: f32,
    /// The widest and tallest inset modal (such as Settings), in the unit.
    modal_max: Size,

    /// Pixel padding in layout points. Without a device scale, one point is one pixel.
    pub fn pixel_padding(m: *const Metrics, pixels_wide: f32) f32 {
        std.debug.assert(m.unit == .pixel);
        return if (m.density > 0) pixels_wide / m.density else pixels_wide;
    }

    pub fn text_width(m: Metrics, width: f32) f32 {
        return if (m.density > 0) @ceil(width * m.density - 0.01) / m.density else width;
    }

    /// A terminal of `columns` × `rows` cells.
    pub fn cells(columns: u16, rows: u16) Metrics {
        return .{
            .unit = .cell,
            .size = .{ .width = @floatFromInt(columns), .height = @floatFromInt(rows) },
            .spacing = .init(.{
                .none = 0,
                .xs = 0,
                .sm = 1,
                .md = 1,
                .lg = 2,
                .xl = 3,
                .tab_gap = 0,
                .toolbar_pad = 1,
                .row_gap = 1,
                .picker_lead = 1,
                .picker_tail = 1,
                .label_overhang = 0,
                .file_icon_gap = 0,
                .text_pad = 0,
                .label_gap = 1,
                .compact_height = 1,
                .section_pad = 2,
                .xxl = 3,
                .xxxl = 4,
                .field_side_pad = 0,
                .menu_row_gap = 0,
                .menu_hover_inset = 1,
            }),
            .borders = .init(.{ .none = 0, .thin = 1, .focus = 1, .hairline = 1 }),
            .radii = .init(.{
                .none = 0,
                .round = 1,
                .card = 1,
                .group = 1,
                .inner = 1,
                .pill = 1,
                .bubble = 1,
                .chip = 1,
                .checkbox = 1,
                .field = 1,
            }),
            .line = 1,
            .side_panel_width = 28,
            .side_panel_frame_min = 100,
            .modal_max = .{ .width = 120, .height = 40 },
        };
    }

    /// A window of `size` logical pixels at the UI `scale`.
    pub fn pixels(size: Size, scale: f32) Metrics {
        std.debug.assert(scale > 0);
        const base = [_]f32{
            0, 2, 4, 8, 12, 16, 3, 6, 10, 7, 5, 1, 6, 6, 9, 18, 24, 24, 32, 6, 2, 4,
        };
        var spacing: std.EnumArray(Space, u16) = .initFill(0);
        for (std.enums.values(Space), base) |token, value| {
            spacing.set(token, @intFromFloat(@round(value * scale)));
        }
        return .{
            .unit = .pixel,
            .chat = .pixels(scale),
            .size = size,
            .spacing = spacing,
            .borders = .init(.{
                .none = 0,
                .thin = @intFromFloat(@max(1, @round(scale))),
                .focus = @intFromFloat(@max(2, @round(2 * scale))),
                .hairline = 1,
            }),
            .radii = .init(.{
                .none = 0,
                .round = 6 * scale,
                .card = 8 * scale,
                .group = 7 * scale,
                .inner = 5 * scale,
                .pill = 16 * scale,
                .bubble = 10 * scale,
                .chip = 7 * scale,
                .checkbox = 3 * scale,
                .field = 4 * scale,
            }),
            .line = 20 * scale,
            .side_panel_width = 224 * scale,
            .side_panel_frame_min = 800 * scale,
            .modal_max = .{ .width = 960 * scale, .height = 720 * scale },
        };
    }

    pub fn with_density(frame: Metrics, density: f32) Metrics {
        std.debug.assert(density > 0);
        var result = frame;
        result.density = density;
        result.spacing.set(.text_pad, @intFromFloat(@round(6 / density)));
        return result;
    }

    pub fn space(metrics: *const Metrics, token: Space) u16 {
        return metrics.spacing.get(token);
    }

    /// A spacing token in layout coordinates, for a fixed-size gap or inset.
    pub fn gap(metrics: *const Metrics, token: Space) f32 {
        return @floatFromInt(metrics.space(token));
    }

    pub fn border(metrics: *const Metrics, kind: BorderKind) u16 {
        return metrics.borders.get(kind);
    }

    pub fn radius(metrics: *const Metrics, token: Radius) f32 {
        return metrics.radii.get(token);
    }

    /// The width of a control column in the unit; it follows the line (the UI scale).
    pub fn control_width(metrics: *const Metrics, width: ControlWidth) f32 {
        return switch (width) {
            .number => metrics.px(56, 7),
            .short => metrics.px(120, 14),
            .medium => metrics.px(160, 20),
            .long => metrics.px(240, 30),
            .field => metrics.px(336, 42),
        };
    }

    /// Unified inline chip height in logical pixels at scale 1 (spec 1.2).
    pub const INLINE_CHIP_HEIGHT: f32 = 22;

    /// Unified inline chip height in the frame's unit: 22 logical px at scale 1, one line in cells.
    pub fn inline_chip_height(metrics: *const Metrics) f32 {
        return switch (metrics.unit) {
            .cell => metrics.line,
            .pixel => INLINE_CHIP_HEIGHT * metrics.line / 20,
        };
    }

    /// The height of a control of `size` in the unit; it follows the line (the UI scale).
    pub fn control_height(metrics: *const Metrics, size: ControlSize) f32 {
        const pixels_at_line_20: f32 = switch (size) {
            .compact => 18,
            .default => 22,
            .medium => 28,
            .large => 32,
        };
        return switch (metrics.unit) {
            .cell => metrics.line,
            .pixel => pixels_at_line_20 * metrics.line / 20,
        };
    }

    /// A length in logical pixels (at line 20) in the frame's unit, rounded; `in_cells` in cells.
    pub fn px(metrics: *const Metrics, logical: f32, in_cells: f32) f32 {
        if (metrics.unit != .pixel) return in_cells;
        return @round(logical * metrics.line / 20);
    }

    /// `px` as a whole layout length (a padding or a gap).
    pub fn px_u16(metrics: *const Metrics, logical: f32, in_cells: f32) u16 {
        return @intFromFloat(@max(0, @min(65535, metrics.px(logical, in_cells))));
    }

    /// The frame is wide enough for a side panel next to the main column.
    pub fn side_panel_fits(metrics: *const Metrics) bool {
        return metrics.size.width >= metrics.side_panel_frame_min;
    }

    /// The whole text lines that `extent` holds.
    pub fn lines_in(metrics: *const Metrics, extent: f32) u16 {
        std.debug.assert(metrics.line > 0);
        const lines = @floor(@max(0, extent) / metrics.line);
        return @intFromFloat(@min(lines, std.math.maxInt(u16)));
    }
    /// Converts frame metrics into a pure Levi layout environment (`scale_factor` and `rem_px`).
    pub fn to_layout_env(metrics: *const Metrics) levi.LayoutEnv {
        return switch (metrics.unit) {
            .cell => .{ .scale_factor = 1.0, .rem_px = 1.0 },
            .pixel => .{
                .scale_factor = if (metrics.density > 0) metrics.density else 1.0,
                .rem_px = 16.0 * (metrics.line / 20.0),
            },
        };
    }
};

test "ymui metrics: a complete label reserves its last device pixel" {
    var pixels = Metrics.pixels(.{ .width = 100, .height = 50 }, 1);
    pixels.density = 2;
    try std.testing.expectEqual(27.5, pixels.text_width(27.125));
    try std.testing.expectEqual(27.5, pixels.text_width(27.5001));
    try std.testing.expectEqual(0, pixels.text_width(0));
    try std.testing.expectEqual(27.125, Metrics.cells(100, 50).text_width(27.125));
}

test "ymui metrics: the cell and pixel scales" {
    const cells = Metrics.cells(80, 24);
    try std.testing.expectEqual(Unit.cell, cells.unit);
    try std.testing.expectEqual(80, cells.size.width);
    const cell_steps = [_]u16{
        0, 0, 1, 1, 2, 3, 0, 1, 1, 1, 1, 0, 0, 0, 1, 1, 2, 3, 4, 0, 0, 1,
    };
    const pixel_steps = [_]u16{
        0, 2, 4, 8, 12, 16, 3, 6, 10, 7, 5, 1, 6, 6, 9, 18, 24, 24, 32, 6, 2, 4,
    };
    const pixels = Metrics.pixels(.{ .width = 800, .height = 600 }, 1);
    const doubled = Metrics.pixels(.{ .width = 800, .height = 600 }, 2);
    for (std.enums.values(Space), cell_steps, pixel_steps) |token, cell_step, pixel_step| {
        try std.testing.expectEqual(cell_step, cells.space(token));
        try std.testing.expectEqual(pixel_step, pixels.space(token));
        try std.testing.expectEqual(pixel_step * 2, doubled.space(token));
    }
    try std.testing.expectEqual(1, cells.border(.thin));
    try std.testing.expectEqual(1, cells.border(.focus));
    try std.testing.expectEqual(2, pixels.border(.focus));
    try std.testing.expectEqual(8, pixels.radius(.card));
    try std.testing.expectEqual(7, pixels.radius(.group));
    try std.testing.expectEqual(5, pixels.radius(.inner));
    try std.testing.expectEqual(16, doubled.radius(.card));
    try std.testing.expectEqual(1, cells.line);
}

test "ymui metrics: a side panel fits from 100 columns, and from 800 pixels at scale 1" {
    try std.testing.expect(!Metrics.cells(99, 24).side_panel_fits());
    try std.testing.expect(Metrics.cells(100, 24).side_panel_fits());
    try std.testing.expect(!Metrics.pixels(.{ .width = 799, .height = 600 }, 1).side_panel_fits());
    try std.testing.expect(Metrics.pixels(.{ .width = 800, .height = 600 }, 1).side_panel_fits());
    try std.testing.expect(!Metrics.pixels(.{ .width = 1000, .height = 600 }, 2).side_panel_fits());
    try std.testing.expectEqual(24, Metrics.cells(80, 24).lines_in(24));
    try std.testing.expectEqual(2, Metrics.pixels(.{ .width = 800, .height = 600 }, 1).lines_in(59));
    try std.testing.expectEqual(0, Metrics.cells(80, 24).lines_in(-3));
}

test "ymui metrics: a rect holds its left and top edges only" {
    const rect: Rect = .{ .x = 1, .y = 1, .width = 2, .height = 2 };
    try std.testing.expect(rect.contains(.{ .x = 1, .y = 1 }));
    try std.testing.expect(rect.contains(.{ .x = 2.5, .y = 2.5 }));
    try std.testing.expect(!rect.contains(.{ .x = 3, .y = 1 }));
    try std.testing.expect(!rect.contains(.{ .x = 1, .y = 3 }));
    try std.testing.expect(!rect.contains(.{ .x = 0.5, .y = 1 }));
}
test "ymui metrics: to_layout_env maps GUI pixels and TUI cells" {
    const cells = Metrics.cells(80, 24).to_layout_env();
    try std.testing.expectEqual(@as(f32, 1.0), cells.scale_factor);
    try std.testing.expectEqual(@as(f32, 1.0), cells.rem_px);

    const gui1_m = Metrics.pixels(.{ .width = 800, .height = 600 }, 1.0).with_density(2.0);
    const gui1 = gui1_m.to_layout_env();
    try std.testing.expectEqual(@as(f32, 2.0), gui1.scale_factor);
    try std.testing.expectEqual(@as(f32, 16.0), gui1.rem_px);

    const gui15 = Metrics.pixels(.{ .width = 800, .height = 600 }, 1.5).to_layout_env();
    try std.testing.expectEqual(@as(f32, 1.0), gui15.scale_factor);
    try std.testing.expectEqual(@as(f32, 24.0), gui15.rem_px);
}
