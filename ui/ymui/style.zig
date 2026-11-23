//! Styles per state. A style gives a look (fill, text and border color tokens) for the normal
//! state and one for each other state; a `.none` token in a look keeps the color of the looks
//! under it. `resolve` is the one place that turns the states of an element into colors, so a
//! theme reaches every component through its style table.
//!
//! The precedence, from low to high: normal, hover, active, on, focus, disabled. A disabled
//! element drops hover and active.

const std = @import("std");
const metrics = @import("metrics.zig");
const command = @import("command.zig");

const ColorToken = command.ColorToken;

pub const State = enum(u8) { normal, hover, active, on, focus, disabled };

/// The states of an element in one frame. `focus` is the focus look: the focus ring of a tab
/// stop (after Tab only), or the focus of a text field.
pub const States = packed struct(u8) {
    hover: bool = false,
    active: bool = false,
    on: bool = false,
    focus: bool = false,
    disabled: bool = false,
    _padding: u3 = 0,
};

/// The colors of one state; `.none` keeps the color of the states under it.
pub const Look = struct {
    fill: ColorToken = .none,
    text: ColorToken = .none,
    border: ColorToken = .none,

    /// `look` with the set tokens of `over`.
    pub fn with(look: Look, over: Look) Look {
        return .{
            .fill = if (over.fill == .none) look.fill else over.fill,
            .text = if (over.text == .none) look.text else over.text,
            .border = if (over.border == .none) look.border else over.border,
        };
    }
};

pub const Style = struct {
    looks: std.EnumArray(State, Look),
    /// Animate the hover fill of buttons and list rows that use this style.
    hover_fade: bool = false,
    border: metrics.BorderKind = .none,
    /// Only fields replace their normal frame with the wider editing ring.
    ring: metrics.BorderKind = .thin,
    radius: metrics.Radius = .none,

    pub fn look(style: *const Style, state: State) Look {
        return style.looks.get(state);
    }

    /// The colors of an element in `states`.
    pub fn resolve(style: *const Style, states: States) Look {
        var result = style.look(.normal);
        if (!states.disabled) {
            if (states.hover) result = result.with(style.look(.hover));
            if (states.active) result = result.with(style.look(.active));
        }
        if (states.on) result = result.with(style.look(.on));
        if (states.focus) result = result.with(style.look(.focus));
        if (states.disabled) result = result.with(style.look(.disabled));
        return result;
    }

    /// The border kind of an element in `states` with `padding`: the ring is a border kind,
    /// and it never moves the content. A framed style swaps its frame for the ring; a style
    /// without a frame draws the ring only when the padding is as wide as the ring.
    pub fn border_kind(
        style: *const Style,
        frame_metrics: *const metrics.Metrics,
        padding: metrics.Space,
        states: States,
    ) metrics.BorderKind {
        if (!states.focus or states.disabled) return style.border;
        const ring = if (frame_metrics.unit == .cell) .focus else style.ring;
        if (style.border != .none) return ring;
        if (frame_metrics.border(ring) <= frame_metrics.space(padding)) return ring;
        return .none;
    }
};

/// The styles of the components. A theme holds one style for each.
pub const StyleId = enum(u8) {
    /// A framed button: the default action look.
    filled,
    /// No fill until hovered: a quiet action.
    subtle,
    /// A subtle button with a muted glyph.
    icon,
    /// A row of a list: the selected row is `on`.
    list,
    /// The track of a toggle: `on` fills it with the accent.
    toggle,
    /// The frame of a segmented control.
    segmented,
    /// One option of a segmented control: the chosen one is `on`.
    segment,
    /// A text field.
    input,
};

/// The looks of a style; a state that it does not name has no own look.
fn looks(values: std.enums.EnumFieldStruct(State, Look, @as(?Look, .{}))) std.EnumArray(State, Look) {
    return .initDefault(@as(?Look, .{}), values);
}

/// The style table of the default theme.
pub const defaults: std.EnumArray(StyleId, Style) = .init(.{
    .filled = .{
        .looks = looks(.{
            .normal = .{ .fill = .surface, .text = .text, .border = .border },
            .hover = .{ .fill = .hover, .text = .strong, .border = .border_hot },
            .active = .{ .fill = .selection },
            .on = .{ .fill = .selection, .text = .strong },
            .focus = .{ .border = .focus_ring, .text = .strong },
            .disabled = .{ .fill = .surface, .text = .faint },
        }),
        .border = .thin,
        .radius = .round,
    },
    .subtle = .{
        .looks = looks(.{
            .normal = .{ .text = .text },
            .hover = .{ .fill = .hover, .text = .strong },
            .active = .{ .fill = .selection },
            .on = .{ .fill = .selection, .text = .strong },
            .focus = .{ .text = .strong, .border = .focus_ring },
            .disabled = .{ .text = .faint },
        }),
        .radius = .round,
    },
    .icon = .{
        .looks = looks(.{
            .normal = .{ .text = .muted },
            .hover = .{ .fill = .hover, .text = .strong },
            .active = .{ .fill = .selection },
            .on = .{ .fill = .selection, .text = .strong },
            .focus = .{ .text = .strong, .border = .focus_ring },
            .disabled = .{ .text = .faint },
        }),
        .radius = .round,
    },
    .list = .{
        .looks = looks(.{
            .normal = .{ .text = .text },
            .hover = .{ .fill = .hover },
            .active = .{ .fill = .selection },
            .on = .{ .fill = .selection, .text = .strong },
            .focus = .{ .text = .strong, .border = .focus_ring },
            .disabled = .{ .text = .faint },
        }),
        .radius = .round,
    },
    .toggle = .{
        .looks = looks(.{
            .normal = .{ .fill = .border, .text = .muted },
            .hover = .{ .fill = .border_hot },
            .on = .{ .fill = .accent, .text = .strong },
            .focus = .{ .border = .focus_ring },
            .disabled = .{ .fill = .border, .text = .faint },
        }),
        .radius = .round,
    },
    .segmented = .{
        .looks = looks(.{
            .normal = .{ .fill = .surface, .border = .border },
            .disabled = .{ .border = .border },
        }),
        .border = .thin,
        .radius = .round,
    },
    .segment = .{
        .looks = looks(.{
            .normal = .{ .text = .muted },
            .focus = .{ .border = .focus_ring },
            .hover = .{ .fill = .hover, .text = .text },
            .active = .{ .fill = .selection },
            .on = .{ .fill = .selection, .text = .strong },
            .disabled = .{ .text = .faint },
        }),
    },
    .input = .{
        .looks = looks(.{
            .normal = .{ .fill = .surface, .text = .text, .border = .border },
            .focus = .{ .border = .focus_ring },
            .disabled = .{ .text = .faint },
        }),
        .border = .thin,
        .ring = .focus,
    },
});

const testing = std.testing;

test "ymui style: the looks stack from normal to disabled" {
    const list = defaults.get(.list);
    try testing.expectEqual(Look{ .text = .text }, list.resolve(.{}));
    try testing.expectEqual(Look{ .fill = .hover, .text = .text }, list.resolve(.{ .hover = true }));
    try testing.expectEqual(Look{ .fill = .selection, .text = .strong }, list.resolve(.{ .on = true, .hover = true }));
    // The focus look is over the selected look.
    try testing.expectEqual(
        Look{ .fill = .selection, .text = .strong, .border = .focus_ring },
        list.resolve(.{ .on = true, .focus = true }),
    );
    // Disabled drops hover and active, and keeps on.
    try testing.expectEqual(
        Look{ .fill = .selection, .text = .faint },
        list.resolve(.{ .on = true, .hover = true, .active = true, .disabled = true }),
    );
    const filled = defaults.get(.filled);
    try testing.expectEqual(ColorToken.border_hot, filled.resolve(.{ .hover = true }).border);
}

test "ymui style: the ring is a border kind that never moves the content" {
    const cells: metrics.Metrics = .cells(20, 5);
    const pixels: metrics.Metrics = .pixels(.{ .width = 100, .height = 100 }, 1);
    const filled = defaults.get(.filled);
    const list = defaults.get(.list);
    // A framed style swaps its frame for the ring, in both metric sets.
    try testing.expectEqual(metrics.BorderKind.thin, filled.border_kind(&cells, .xs, .{}));
    try testing.expectEqual(metrics.BorderKind.focus, filled.border_kind(&cells, .xs, .{ .focus = true }));
    const filled_focus = filled.border_kind(&pixels, .xs, .{ .focus = true });
    try testing.expectEqual(metrics.BorderKind.thin, filled_focus);
    // A style without a frame: a ring in pixels (the padding holds it), its colors only in cells.
    const list_focus = list.border_kind(&pixels, .xs, .{ .focus = true });
    try testing.expectEqual(metrics.BorderKind.thin, list_focus);
    try testing.expectEqual(metrics.BorderKind.none, list.border_kind(&cells, .xs, .{ .focus = true }));
    try testing.expectEqual(metrics.BorderKind.none, list.border_kind(&pixels, .xs, .{}));
}
