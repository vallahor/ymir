//! Styles per state. A style gives a look (fill, text and border color tokens) for the normal
//! state and one for each other state; a `.none` token in a look keeps the color of the looks
//! under it. `resolve` is the one place that turns the states of an element into colors, so a
//! theme reaches every component through its style table.
//!
//! The precedence, from low to high: normal, hover, active, focus, on, invalid, disabled. A
//! disabled element drops hover and active.

const std = @import("std");
const metrics = @import("metrics.zig");
const command = @import("command.zig");

const ColorToken = command.ColorToken;

pub const State = enum(u8) { normal, hover, active, focus, on, invalid, disabled };

/// The states of an element in one frame. `focus` is the focus look: the focus ring of a tab
/// stop (after Tab only), or the focus of a text field.
pub const States = bitpack struct(u8) {
    hover: bool = false,
    active: bool = false,
    on: bool = false,
    focus: bool = false,
    disabled: bool = false,
    /// The value is not valid: a form field shows its error look.
    invalid: bool = false,
    _padding: u2 = 0,
};

/// The colors of one state; `.none` keeps the color of the states under it.
pub const Look = struct {
    fill: ColorToken = .none,
    text: ColorToken = .none,
    border: ColorToken = .none,
    fill_opacity: u8 = 255,
    text_opacity: u8 = 255,

    /// `look` with the set tokens of `over`.
    pub fn with(look: Look, over: Look) Look {
        return .{
            .fill = if (over.fill == .none) look.fill else over.fill,
            .text = if (over.text == .none) look.text else over.text,
            .border = if (over.border == .none) look.border else over.border,
            .fill_opacity = if (over.fill == .none) look.fill_opacity else over.fill_opacity,
            .text_opacity = if (over.text == .none) look.text_opacity else over.text_opacity,
        };
    }
};

pub const Style = struct {
    looks: std.EnumArray(State, Look),
    /// Animate the hover fill of buttons and list rows that use this style.
    hover_fade: bool = false,
    /// A field swaps its hairline for the thicker focus edge. Other controls stay thin.
    border: metrics.BorderKind = .none,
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
        if (states.focus) result = result.with(style.look(.focus));
        if (states.on) result = result.with(style.look(.on));
        if (states.invalid) result = result.with(style.look(.invalid));
        if (states.disabled) result = result.with(style.look(.disabled));
        return result;
    }

    /// Pixel edges overlay the shape. Cell edges need space next to the label.
    pub fn border_kind(
        style: *const Style,
        frame_metrics: *const metrics.Metrics,
        padding: metrics.Space,
        states: States,
    ) metrics.BorderKind {
        if (style.border == .hairline and states.focus) return .focus;
        if (style.border != .none) return style.border;
        if (style.resolve(states).border == .none) return .none;
        if (frame_metrics.unit == .pixel) return .thin;
        if (frame_metrics.space(padding) >= frame_metrics.border(.thin)) return .thin;
        return .none;
    }
};

/// The styles of the components. A theme holds one style for each.
pub const StyleId = enum(u8) {
    /// A framed button: the default action look.
    filled,
    tinted,
    transparent,
    /// No fill until hovered: a quiet action.
    subtle,
    /// A subtle button with a muted glyph.
    icon,
    /// A row of a list: the selected row is `on`.
    list,
    /// The track of a toggle: `on` fills it with the accent.
    toggle_track_look,
    /// The frame of a segmented control.
    segmented,
    /// One option of a segmented control: the chosen one is `on`.
    segment,
    /// A text field.
    input,
    /// A destructive action: a tint with danger ink.
    danger,
    /// An action in the text: accent text, no fill.
    link,
    /// The box of a checkbox or the circle of a radio: `on` fills it with the accent.
    check,
    /// A slider: the fill is the track, the text is the thumb; `on` is the filled part.
    slider,
    /// One tab of a tab bar: the chosen one is `on` with an accent line.
    tabs_item_look,
    /// A small framed label: badges, tags and key caps.
    chip,
    /// A row of a menu: the highlighted row is `on`.
    menu_item,
    /// A header cell of a table: the sorted column is `on`.
    table_header,
    /// A row of a table: the selected row is `on`.
    table_row,
    /// A framed group of content.
    card,
};

/// The text token of these looks paints a knob, not text: text contrast is no rule for them.
pub fn paints_knob(id: StyleId) bool {
    return switch (id) {
        .toggle_track_look, .slider => true,
        else => false,
    };
}

/// Button visual variants mapped to `StyleId`.
pub const ButtonVariant = enum(u8) {
    /// The main action: the accent fill.
    primary,
    /// A framed button: the default.
    secondary,
    /// No fill until hovered.
    subtle,
    /// A destructive action.
    danger,
    /// A quiet button with a muted glyph.
    icon,
    /// An action in the text: accent text, underlined while hovered.
    link,

    pub fn style(variant: ButtonVariant) StyleId {
        return switch (variant) {
            .primary => .tinted,
            .secondary => .filled,
            .subtle => .subtle,
            .danger => .danger,
            .icon => .icon,
            .link => .link,
        };
    }

    /// The variant whose style is `style_id`; a style of no variant reads as secondary.
    pub fn of(style_id: StyleId) ButtonVariant {
        return switch (style_id) {
            .tinted => .primary,
            .filled => .secondary,
            .subtle => .subtle,
            .danger => .danger,
            .icon => .icon,
            .link => .link,
            else => .secondary,
        };
    }
};

/// The looks of a style; a state that it does not name has no own look.
fn looks(values: std.enums.EnumFieldStruct(State, Look, @as(?Look, .{}))) std.EnumArray(State, Look) {
    return .initDefault(@as(?Look, .{}), values);
}

/// The style table of the default theme.
pub const defaults: std.EnumArray(StyleId, Style) = .init(.{
    .filled = .{
        .looks = looks(.{
            .normal = .{ .fill = .input, .text = .strong, .border = .border },
            .hover = .{ .fill = .hover, .border = .border_focus },
            .active = .{ .fill = .selection },
            .on = .{ .fill = .selection, .text = .strong },
            .focus = .{ .border = .focus },
            .disabled = .{ .text = .faint, .border = .border },
        }),
        .border = .thin,
        .radius = .round,
    },
    .tinted = .{
        .looks = looks(.{
            .normal = .{ .fill = .accent, .text = .accent_ink },
            .hover = .{ .border = .strong },
            .active = .{ .fill = .accent_active },
            .focus = .{ .border = .strong },
            // Keep the tint low and the label readable when the primary action is off.
            .disabled = .{ .fill = .selection, .text = .text },
        }),
        .radius = .round,
    },
    .transparent = .{
        .looks = looks(.{
            .normal = .{ .text = .muted },
            .hover = .{ .text = .strong },
            .active = .{ .text = .text },
            .on = .{ .text = .accent_text },
            .focus = .{ .border = .focus },
            .disabled = .{ .text = .faint },
        }),
    },
    .subtle = .{
        .looks = looks(.{
            .normal = .{ .text = .text },
            .hover = .{ .fill = .hover, .text = .strong },
            .active = .{ .fill = .selection },
            .on = .{ .fill = .selection, .text = .strong },
            .focus = .{ .border = .focus },
            .disabled = .{ .text = .faint },
        }),
        .radius = .round,
    },
    .icon = .{
        .looks = looks(.{
            .normal = .{ .text = .muted },
            .hover = .{ .fill = .hover, .text = .strong },
            .active = .{ .fill = .selection, .text = .strong },
            .on = .{ .fill = .selection, .text = .strong },
            .focus = .{ .border = .focus },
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
            .focus = .{ .border = .focus },
            .disabled = .{ .text = .faint },
        }),
        .radius = .round,
    },
    .toggle_track_look = .{
        .looks = looks(.{
            .normal = .{ .fill = .border, .text = .strong },
            .hover = .{ .fill = .border_focus },
            .focus = .{ .border = .focus },
            .on = .{ .fill = .accent, .text = .strong },
            .disabled = .{ .fill = .border, .text = .faint },
        }),
        .radius = .pill,
    },
    .segmented = .{
        .looks = looks(.{
            .normal = .{ .fill = .input, .border = .border },
            .focus = .{ .border = .focus },
            .disabled = .{ .border = .border },
        }),
        .border = .thin,
        .radius = .group,
    },
    .segment = .{
        .looks = looks(.{
            .normal = .{ .text = .muted },
            .hover = .{ .fill = .hover },
            .active = .{ .fill = .selection, .text = .text },
            .on = .{ .fill = .selection, .text = .strong },
            .disabled = .{ .text = .faint },
        }),
        .radius = .inner,
    },
    .input = .{
        .looks = looks(.{
            .normal = .{ .fill = .input, .text = .text, .border = .border },
            .hover = .{ .border = .border_focus },
            .focus = .{ .border = .focus },
            .invalid = .{ .border = .danger },
            .disabled = .{ .text = .faint },
        }),
        .border = .hairline,
        .radius = .field,
    },
    .danger = .{
        .looks = looks(.{
            // Danger ink on a danger tint is below 4.5:1 above 23%. The hover (27%) and the
            // pressed tint (35%) take the strong ink; above 35% that ink is too low also.
            .normal = .{ .fill = .danger, .text = .danger, .fill_opacity = 51 },
            .hover = .{ .fill = .danger, .text = .strong, .fill_opacity = 70 },
            .active = .{ .fill = .danger, .text = .strong, .fill_opacity = 90 },
            .on = .{ .fill = .danger, .text = .strong, .fill_opacity = 90 },
            .focus = .{ .border = .focus },
            // The disabled fill uses 15% of the normal tint; muted ink keeps readable contrast.
            .disabled = .{
                .fill = .danger,
                .fill_opacity = 8,
                .text = .muted,
                .text_opacity = 180,
            },
        }),
        .radius = .round,
    },
    .link = .{
        .looks = looks(.{
            .normal = .{ .text = .accent_text },
            .hover = .{ .text = .strong },
            .active = .{ .text = .text },
            .focus = .{ .text = .strong, .border = .focus },
            .disabled = .{ .text = .faint },
        }),
    },
    .check = .{
        .looks = looks(.{
            .normal = .{ .fill = .surface, .text = .strong, .border = .border },
            .hover = .{ .border = .muted },
            .on = .{ .fill = .accent, .text = .accent_ink, .border = .accent },
            .focus = .{ .border = .focus },
            .invalid = .{ .border = .danger },
            .disabled = .{ .fill = .raised, .text = .faint, .border = .border },
        }),
        .border = .thin,
        .radius = .checkbox,
    },
    .slider = .{
        .looks = looks(.{
            .normal = .{ .fill = .border, .text = .strong },
            .hover = .{ .fill = .muted },
            .on = .{ .fill = .accent },
            .focus = .{ .border = .focus },
            .disabled = .{ .fill = .raised, .text = .faint },
        }),
        .radius = .pill,
    },
    .tabs_item_look = .{
        .looks = looks(.{
            .normal = .{ .text = .muted },
            .hover = .{ .fill = .hover, .text = .text },
            .active = .{ .fill = .selection, .text = .text },
            .on = .{ .text = .strong, .border = .accent },
            .focus = .{ .border = .focus },
            .disabled = .{ .text = .faint },
        }),
        .radius = .round,
    },
    .chip = .{
        .looks = looks(.{
            .normal = .{ .fill = .raised, .text = .text, .border = .border },
            .hover = .{ .fill = .hover },
            .active = .{ .fill = .selection },
            .on = .{ .fill = .selection, .text = .strong },
            .focus = .{ .border = .focus },
            .disabled = .{ .text = .faint },
        }),
        .border = .thin,
        .radius = .chip,
    },
    .menu_item = .{
        .looks = looks(.{
            .normal = .{ .text = .text },
            .hover = .{ .fill = .hover, .text = .strong },
            .active = .{ .fill = .selection },
            .on = .{ .fill = .selection, .text = .strong },
            .focus = .{ .fill = .hover, .text = .strong },
            .disabled = .{ .text = .faint },
        }),
        .radius = .round,
    },
    .table_header = .{
        .looks = looks(.{
            .normal = .{ .fill = .surface, .text = .muted, .border = .border },
            .hover = .{ .text = .text },
            .on = .{ .text = .strong },
            .focus = .{ .border = .focus },
        }),
    },
    .table_row = .{
        .looks = looks(.{
            .normal = .{ .text = .text },
            .hover = .{ .fill = .hover },
            .on = .{ .fill = .selection, .text = .strong },
            .focus = .{ .border = .focus },
            .disabled = .{ .text = .faint },
        }),
    },
    .card = .{
        .looks = looks(.{
            .normal = .{ .fill = .surface, .text = .text, .border = .border },
            .hover = .{ .border = .muted },
            .focus = .{ .border = .focus },
        }),
        .border = .thin,
        .radius = .card,
    },
});

const testing = std.testing;

test "ymui style: the looks stack from normal to disabled" {
    const list = defaults.get(.list);
    try testing.expectEqual(Look{ .text = .text }, list.resolve(.{}));
    try testing.expectEqual(Look{ .fill = .hover, .text = .text }, list.resolve(.{ .hover = true }));
    try testing.expectEqual(
        Look{ .fill = .selection, .text = .strong },
        list.resolve(.{ .on = true, .hover = true }),
    );
    // Selection supplies the fill. Focus supplies only the edge.
    try testing.expectEqual(
        Look{ .fill = .selection, .text = .strong, .border = .focus },
        list.resolve(.{ .on = true, .focus = true }),
    );
    // Disabled drops hover and active, and keeps on.
    try testing.expectEqual(
        Look{ .fill = .selection, .text = .faint },
        list.resolve(.{ .on = true, .hover = true, .active = true, .disabled = true }),
    );
    var restyled = list;
    restyled.looks.set(.focus, .{ .border = .focus, .fill = .input });
    const combined = restyled.resolve(.{ .focus = true, .on = true });
    try testing.expectEqual(ColorToken.selection, combined.fill);
    try testing.expectEqual(ColorToken.focus, combined.border);
    const filled = defaults.get(.filled);
    try testing.expectEqual(ColorToken.border_focus, filled.resolve(.{ .hover = true }).border);
}

test "ymui style: fields alone replace their hairline with a wide ring" {
    const cells: metrics.Metrics = .cells(20, 5);
    const pixels: metrics.Metrics = .pixels(.{ .width = 100, .height = 100 }, 1);
    const focused: States = .{ .focus = true };
    const filled = defaults.get(.filled);
    const list = defaults.get(.list);
    const field = defaults.get(.input);
    try testing.expectEqual(metrics.BorderKind.thin, filled.border_kind(&pixels, .xs, focused));
    try testing.expectEqual(metrics.BorderKind.thin, list.border_kind(&pixels, .xs, focused));
    try testing.expectEqual(metrics.BorderKind.none, list.border_kind(&cells, .xs, focused));
    try testing.expectEqual(metrics.BorderKind.hairline, field.border_kind(&pixels, .xs, .{}));
    try testing.expectEqual(metrics.BorderKind.focus, field.border_kind(&pixels, .xs, focused));
}

test "ymui style: the renderer receives each control state without a focus fill" {
    const Context = @import("context.zig").Context;
    const element = @import("element.zig");
    const Screen = struct {
        id: StyleId,
        states: States,
        fill: ColorToken = .none,
        text: ColorToken,
        edge: ColorToken = .none,
        radius: metrics.Radius,

        pub fn run(screen: @This(), ctx: *Context) @import("context.zig").Error!void {
            const id = try ctx.make_id(@src(), .none);
            const resolved = element.resolve(ctx, screen.id, .md, screen.states);
            try element.styled_open(ctx, id, resolved, .{ .padding = .md });
            defer ctx.close();
            _ = try element.label(ctx, @src(), "Action", .{ .color = resolved.text() });
        }
    };
    const ctx = try Context.create(testing.allocator, .{});
    defer ctx.destroy(testing.allocator);
    const size: metrics.Size = .{ .width = 300, .height = 150 };
    var t: @import("testing.zig").Testing = .init(testing.allocator, .pixels(size, 1.5));
    defer t.deinit();
    const cases = [_]Screen{
        .{
            .id = .icon,
            .states = .{ .focus = true },
            .text = .muted,
            .edge = .focus,
            .radius = .round,
        },
        .{
            .id = .list,
            .states = .{ .on = true, .focus = true },
            .fill = .selection,
            .text = .strong,
            .edge = .focus,
            .radius = .round,
        },
        .{
            .id = .filled,
            .states = .{},
            .fill = .input,
            .text = .strong,
            .edge = .border,
            .radius = .round,
        },
        .{
            .id = .filled,
            .states = .{ .hover = true },
            .fill = .hover,
            .text = .strong,
            .edge = .border_focus,
            .radius = .round,
        },
        .{
            .id = .filled,
            .states = .{ .disabled = true, .hover = true },
            .fill = .input,
            .text = .faint,
            .edge = .border,
            .radius = .round,
        },
        .{
            .id = .tinted,
            .states = .{ .active = true },
            .fill = .accent_active,
            .text = .accent_ink,
            .radius = .round,
        },
        .{
            .id = .transparent,
            .states = .{ .on = true },
            .text = .accent_text,
            .radius = .none,
        },
        .{
            .id = .toggle_track_look,
            .states = .{ .hover = true },
            .fill = .border_focus,
            .text = .strong,
            .radius = .pill,
        },
        .{
            .id = .segmented,
            .states = .{},
            .fill = .input,
            .text = .text,
            .edge = .border,
            .radius = .group,
        },
        .{
            .id = .segment,
            .states = .{ .hover = true },
            .fill = .hover,
            .text = .muted,
            .radius = .inner,
        },
    };
    for (cases) |item| {
        const frame = try @import("renderer.zig").run_frame(ctx, &t, item);
        var fills: u32 = 0;
        var edges: u32 = 0;
        var labels: u32 = 0;
        const theme = &ctx.options.theme;
        for (frame.commands) |cmd| switch (cmd.kind) {
            .rectangle => |rect| {
                try testing.expectEqual(theme.rgba(item.fill), rect.color);
                try testing.expectEqual(frame.metrics.radius(item.radius), rect.radius);
                fills += 1;
            },
            .border => |edge| {
                try testing.expectEqual(theme.rgba(item.edge), edge.color);
                try testing.expectEqual(2, edge.width.left); // round(1.5) logical points
                edges += 1;
            },
            .text => |ink| {
                try testing.expectEqual(theme.rgba(item.text), ink.color);
                labels += 1;
            },
            else => {},
        };
        try testing.expectEqual(@intFromBool(item.fill != .none), fills);
        try testing.expectEqual(@intFromBool(item.edge != .none), edges);
        try testing.expectEqual(1, labels);
    }
}
