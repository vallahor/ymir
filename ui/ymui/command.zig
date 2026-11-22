//! The output of a frame: Clay's render commands with our user data, and the dispatch that
//! sends each command to a renderer. The user data holds what Clay does not know: the element
//! id, the text role, the modifiers and the color tokens. A command names its user data by an
//! index into the frame's data list.

const std = @import("std");
const metrics = @import("metrics.zig");
const event = @import("event.zig");
const Id = @import("id.zig").Id;
const style = @import("style.zig");

const Rect = metrics.Rect;
const Span = event.Span;

pub const Rgba = struct {
    r: u8 = 0,
    g: u8 = 0,
    b: u8 = 0,
    a: u8 = 0,
};

/// The colors of the screens. A theme gives each one its RGBA.
pub const ColorToken = enum(u8) {
    none,
    background,
    surface,
    raised,
    border,
    text,
    muted,
    accent,
    focus,
    danger,
    success,
    warning,
    /// The fill of a chosen or pressed element, and of the focused row of a list.
    selection,
    /// The fill of the selected text in a text input: it stays apart from the `selection`
    /// fill of a chosen or focused row around the input.
    text_selection,
    diff_add,
    diff_remove,
    /// The fill under the pointer.
    hover,
    /// Text that stands out: a hovered, chosen or focused element.
    strong,
    /// The text of a disabled element.
    faint,
    /// The dim fill under a modal.
    scrim,
};

pub const Theme = struct {
    colors: std.EnumArray(ColorToken, Rgba),
    styles: std.EnumArray(style.StyleId, style.Style) = style.defaults,

    /// The one theme for now: a dark theme. Themes from JSON files come later.
    pub const default: Theme = .{ .colors = .init(.{
        .none = .{},
        .background = .{ .r = 0x16, .g = 0x18, .b = 0x1d, .a = 0xff },
        .surface = .{ .r = 0x1e, .g = 0x21, .b = 0x27, .a = 0xff },
        .raised = .{ .r = 0x27, .g = 0x2b, .b = 0x33, .a = 0xff },
        .border = .{ .r = 0x3b, .g = 0x41, .b = 0x4d, .a = 0xff },
        .text = .{ .r = 0xd8, .g = 0xdc, .b = 0xe3, .a = 0xff },
        .muted = .{ .r = 0x8a, .g = 0x92, .b = 0xa0, .a = 0xff },
        .accent = .{ .r = 0x5f, .g = 0x9e, .b = 0xf5, .a = 0xff },
        .focus = .{ .r = 0x7a, .g = 0xb4, .b = 0xff, .a = 0xff },
        .danger = .{ .r = 0xe8, .g = 0x6b, .b = 0x6b, .a = 0xff },
        .success = .{ .r = 0x7c, .g = 0xc4, .b = 0x7f, .a = 0xff },
        .warning = .{ .r = 0xe5, .g = 0xb8, .b = 0x5c, .a = 0xff },
        .selection = .{ .r = 0x2c, .g = 0x40, .b = 0x5e, .a = 0xff },
        .text_selection = .{ .r = 0x3e, .g = 0x5f, .b = 0x96, .a = 0xff },
        .diff_add = .{ .r = 0x1f, .g = 0x3d, .b = 0x2a, .a = 0xff },
        .diff_remove = .{ .r = 0x4a, .g = 0x22, .b = 0x26, .a = 0xff },
        .hover = .{ .r = 0x2f, .g = 0x35, .b = 0x40, .a = 0xff },
        .strong = .{ .r = 0xf2, .g = 0xf4, .b = 0xf8, .a = 0xff },
        .faint = .{ .r = 0x5c, .g = 0x63, .b = 0x70, .a = 0xff },
        .scrim = .{ .r = 0x0b, .g = 0x0c, .b = 0x0f, .a = 0xa0 },
    }) };

    /// A dark theme for low vision: each text has a contrast of at least 7:1 with the fill
    /// under it (WCAG level AAA), a disabled text at least 4.5:1, and the borders and the focus
    /// ring at least 3:1 with the background. The test below checks every style and state.
    pub const high_contrast: Theme = .{
        .colors = .init(.{
            .none = .{},
            .background = .{ .r = 0x00, .g = 0x00, .b = 0x00, .a = 0xff },
            .surface = .{ .r = 0x0d, .g = 0x0d, .b = 0x0d, .a = 0xff },
            .raised = .{ .r = 0x1a, .g = 0x1a, .b = 0x1a, .a = 0xff },
            .border = .{ .r = 0xc0, .g = 0xc0, .b = 0xc0, .a = 0xff },
            .text = .{ .r = 0xff, .g = 0xff, .b = 0xff, .a = 0xff },
            .muted = .{ .r = 0xe0, .g = 0xe0, .b = 0xe0, .a = 0xff },
            .accent = .{ .r = 0x66, .g = 0xd9, .b = 0xff, .a = 0xff },
            .focus = .{ .r = 0xff, .g = 0xd4, .b = 0x00, .a = 0xff },
            .danger = .{ .r = 0xff, .g = 0x80, .b = 0x80, .a = 0xff },
            .success = .{ .r = 0x80, .g = 0xff, .b = 0x80, .a = 0xff },
            .warning = .{ .r = 0xff, .g = 0xd4, .b = 0x00, .a = 0xff },
            .selection = .{ .r = 0x00, .g = 0x3a, .b = 0x80, .a = 0xff },
            .text_selection = .{ .r = 0x00, .g = 0x48, .b = 0xb0, .a = 0xff },
            .diff_add = .{ .r = 0x00, .g = 0x3a, .b = 0x00, .a = 0xff },
            .diff_remove = .{ .r = 0x5a, .g = 0x00, .b = 0x00, .a = 0xff },
            .hover = .{ .r = 0x26, .g = 0x26, .b = 0x26, .a = 0xff },
            .strong = .{ .r = 0xff, .g = 0xff, .b = 0xff, .a = 0xff },
            .faint = .{ .r = 0xb0, .g = 0xb0, .b = 0xb0, .a = 0xff },
            .scrim = .{ .r = 0x00, .g = 0x00, .b = 0x00, .a = 0xc0 },
        }),
        .styles = high_contrast_styles,
    };

    /// The track of a switch (the border color, or the accent when on) is light in the
    /// high-contrast theme: its knob shows in the background color, not in a light text color.
    const high_contrast_styles = styles: {
        var styles = style.defaults;
        var toggle = styles.get(.toggle);
        toggle.looks.set(.normal, .{ .fill = .border, .text = .background });
        toggle.looks.set(.hover, .{ .text = .background });
        toggle.looks.set(.on, .{ .fill = .accent, .text = .background });
        styles.set(.toggle, toggle);
        break :styles styles;
    };

    pub fn rgba(theme: *const Theme, token: ColorToken) Rgba {
        return theme.colors.get(token);
    }

    pub fn style_of(theme: *const Theme, id: style.StyleId) *const style.Style {
        return theme.styles.getPtrConst(id);
    }
};

/// The icons of the components. A renderer with an icon font draws the icon; the others draw
/// the text of the command, which is the icon's glyph.
pub const Icon = enum(u8) {
    none,
    close,
    menu,
    plus,
    minus,
    check,
    search,
    chevron_left,
    chevron_right,
    chevron_up,
    chevron_down,

    /// One cell wide in a terminal.
    pub fn glyph(icon: Icon) []const u8 {
        return switch (icon) {
            .none => "",
            .close => "×",
            .menu => "≡",
            .plus => "+",
            .minus => "−",
            .check => "✓",
            .search => "⌕",
            .chevron_left => "‹",
            .chevron_right => "›",
            .chevron_up => "▴",
            .chevron_down => "▾",
        };
    }
};

/// What an element is to a screen reader. The accessible name of an element is the text of
/// the labels in its box; a box with no semantic is a part of the layout only.
pub const Semantic = enum(u8) { none, button, toggle, list_item, segmented, text_field };

/// What a command carries beyond Clay's data. A box and its texts each have one.
pub const UserData = struct {
    id: Id = .none,
    semantic: Semantic = .none,
    role: metrics.TextRole = .ui,
    mods: metrics.Modifiers = .{},
    /// The text color of a text; the fill of a box.
    color: ColorToken = .none,
    border_color: ColorToken = .none,
    border: metrics.BorderKind = .none,
    radius: metrics.Radius = .none,
    link: Span = .empty,
    icon: Icon = .none,
    /// The test tag of the element (G9), in the frame's text.
    tag: Span = .empty,
};

pub const DataIndex = enum(u32) { none = std.math.maxInt(u32), _ };

pub const Sides = struct {
    left: u16 = 0,
    right: u16 = 0,
    top: u16 = 0,
    bottom: u16 = 0,
};

pub const Command = struct {
    /// In the unit of the frame's metrics, as Clay computed it (not rounded).
    box: Rect,
    z: i16 = 0,
    data: DataIndex = .none,
    kind: Kind,

    pub const Kind = union(enum) {
        rectangle: struct { color: Rgba, radius: f32 = 0 },
        border: struct { color: Rgba, width: Sides, radius: f32 = 0 },
        text: struct { text: Span, color: Rgba },
        image: struct { color: Rgba },
        scissor_start: struct { horizontal: bool, vertical: bool },
        scissor_end,
        overlay_start: struct { color: Rgba },
        overlay_end,
        custom: struct { color: Rgba },
    };
};

pub const CaretShape = enum(u8) { bar, block, underline };
pub const PointerShape = enum(u8) { default, text, hand, grab, resize_horizontal, resize_vertical };

pub const Caret = struct {
    box: Rect,
    shape: CaretShape = .bar,
};

/// What goes next to the commands: the caret of the focused text field, the pointer shape and
/// the title.
pub const Extras = struct {
    caret: ?Caret = null,
    pointer: PointerShape = .default,
    title: ?Span = null,
    /// Text to put on the clipboard (a copy in a text input).
    clipboard: ?Span = null,
};

/// One frame: valid until the next `begin` of its context.
pub const Frame = struct {
    metrics: metrics.Metrics,
    commands: []const Command,
    data: []const UserData,
    /// The bytes that the spans index: the events' text, the labels, the title.
    text: []const u8,
    extras: Extras = .{},
    /// The call that asked for the next frame, if one did.
    refresh: ?std.lang.SourceLocation = null,
    /// The time (ms, the clock of the input) when a frame is due, if one is.
    wake_at_ms: ?u64 = null,

    pub fn bytes(frame: *const Frame, span: Span) []const u8 {
        std.debug.assert(span.start + span.len <= frame.text.len);
        return frame.text[span.start..][0..span.len];
    }

    pub fn user_data(frame: *const Frame, command: *const Command) ?*const UserData {
        if (command.data == .none) return null;
        return &frame.data[@backingInt(command.data)];
    }
};

/// The first command kind that `Target` has no handler for, or null.
pub fn missing_handler(comptime Target: type) ?[]const u8 {
    if (!@hasDecl(Target, "Error")) return "Error";
    for (@typeInfo(Command.Kind).@"union".field_names) |name| {
        if (!@hasDecl(Target, name)) return name;
    }
    return null;
}

/// Sends each command of `frame` to the handler of its kind on `target`, in order:
/// `fn KIND(target, frame: *const Frame, command: *const Command, payload) Error!void`.
pub fn dispatch(frame: *const Frame, target: anytype) @TypeOf(target.*).Error!void {
    const Target = @TypeOf(target.*);
    comptime if (missing_handler(Target)) |name| {
        @compileError("dispatch target " ++ @typeName(Target) ++ " has no `" ++ name ++ "`");
    };
    for (frame.commands) |*command| {
        switch (command.kind) {
            inline else => |payload, tag| try @field(Target, @tagName(tag))(target, frame, command, payload),
        }
    }
}

const Counter = struct {
    counts: std.EnumArray(std.meta.Tag(Command.Kind), u32) = .initFill(0),
    texts: [4][]const u8 = undefined,
    text_count: u32 = 0,

    pub const Error = error{};

    fn count(counter: *Counter, command: *const Command) void {
        const tag = std.meta.activeTag(command.kind);
        counter.counts.set(tag, counter.counts.get(tag) + 1);
    }

    pub fn rectangle(counter: *Counter, _: *const Frame, command: *const Command, _: anytype) Error!void {
        counter.count(command);
    }
    pub fn border(counter: *Counter, _: *const Frame, command: *const Command, _: anytype) Error!void {
        counter.count(command);
    }
    pub fn text(counter: *Counter, frame: *const Frame, command: *const Command, payload: anytype) Error!void {
        counter.count(command);
        counter.texts[counter.text_count] = frame.bytes(payload.text);
        counter.text_count += 1;
    }
    pub fn image(counter: *Counter, _: *const Frame, command: *const Command, _: anytype) Error!void {
        counter.count(command);
    }
    pub fn scissor_start(counter: *Counter, _: *const Frame, command: *const Command, _: anytype) Error!void {
        counter.count(command);
    }
    pub fn scissor_end(counter: *Counter, _: *const Frame, command: *const Command, _: anytype) Error!void {
        counter.count(command);
    }
    pub fn overlay_start(counter: *Counter, _: *const Frame, command: *const Command, _: anytype) Error!void {
        counter.count(command);
    }
    pub fn overlay_end(counter: *Counter, _: *const Frame, command: *const Command, _: anytype) Error!void {
        counter.count(command);
    }
    pub fn custom(counter: *Counter, _: *const Frame, command: *const Command, _: anytype) Error!void {
        counter.count(command);
    }
};

/// The relative luminance of an sRGB color (WCAG 2).
fn luminance(color: Rgba) f32 {
    var linear: [3]f32 = undefined;
    for (&linear, [_]u8{ color.r, color.g, color.b }) |*out, channel| {
        const value = @as(f32, @floatFromInt(channel)) / 255;
        out.* = if (value <= 0.04045) value / 12.92 else std.math.pow(f32, (value + 0.055) / 1.055, 2.4);
    }
    return 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2];
}

/// The contrast ratio of two colors (WCAG 2), from 1 to 21.
fn contrast(theme: *const Theme, a: ColorToken, b: ColorToken) f32 {
    const first = luminance(theme.rgba(a));
    const second = luminance(theme.rgba(b));
    return (@max(first, second) + 0.05) / (@min(first, second) + 0.05);
}

test "ymui command: the high-contrast theme keeps 7:1 for text, 4.5:1 disabled, 3:1 for edges" {
    const theme = &Theme.high_contrast;
    const grounds = [_]ColorToken{ .background, .surface, .raised };
    const texts = [_]ColorToken{ .text, .strong, .muted, .accent, .danger, .success, .warning, .focus };
    for (grounds) |ground| {
        for (texts) |text| try std.testing.expect(contrast(theme, text, ground) >= 7);
        try std.testing.expect(contrast(theme, .faint, ground) >= 4.5);
    }
    for ([_]ColorToken{ .text_selection, .selection, .diff_add, .diff_remove, .hover }) |fill| {
        try std.testing.expect(contrast(theme, .text, fill) >= 7);
    }
    // Every style in every mix of states: its text on its fill, its border on the page.
    for (std.enums.values(style.StyleId)) |style_id| {
        const item = theme.style_of(style_id);
        for (0..32) |bits| {
            const states: style.States = @bitCast(@as(u8, @intCast(bits)));
            const look = item.resolve(states);
            const fill: ColorToken = if (look.fill == .none) .background else look.fill;
            const text: ColorToken = if (look.text == .none) .text else look.text;
            const least: f32 = if (states.disabled) 4.5 else 7;
            try std.testing.expect(contrast(theme, text, fill) >= least);
            if (look.border != .none) try std.testing.expect(contrast(theme, look.border, .background) >= 3);
        }
    }
    try std.testing.expect(contrast(theme, .border, .background) >= 3);
    // The default theme is not held to these numbers: its muted text is under 7:1.
    try std.testing.expect(contrast(&Theme.default, .muted, .background) < 7);
}

test "ymui command: the dispatch calls the handler of each kind in order" {
    const color: Rgba = .{ .a = 0xff };
    const commands = [_]Command{
        .{ .box = .{}, .kind = .{ .scissor_start = .{ .horizontal = false, .vertical = true } } },
        .{ .box = .{}, .kind = .{ .rectangle = .{ .color = color } } },
        .{ .box = .{}, .kind = .{ .text = .{ .text = .{ .start = 0, .len = 2 }, .color = color } } },
        .{ .box = .{}, .kind = .{ .text = .{ .text = .{ .start = 2, .len = 3 }, .color = color } } },
        .{ .box = .{}, .kind = .scissor_end },
        .{ .box = .{}, .kind = .overlay_end },
    };
    const frame: Frame = .{
        .metrics = .cells(10, 2),
        .commands = &commands,
        .data = &.{},
        .text = "hiyou",
    };
    var counter: Counter = .{};
    try dispatch(&frame, &counter);
    try std.testing.expectEqual(1, counter.counts.get(.rectangle));
    try std.testing.expectEqual(2, counter.counts.get(.text));
    try std.testing.expectEqual(1, counter.counts.get(.scissor_start));
    try std.testing.expectEqual(1, counter.counts.get(.scissor_end));
    try std.testing.expectEqual(0, counter.counts.get(.border));
    try std.testing.expectEqualStrings("hi", counter.texts[0]);
    try std.testing.expectEqualStrings("you", counter.texts[1]);
}

test "ymui command: a dispatch target without a handler is named" {
    const NoBorder = struct {
        pub const Error = error{};
        pub fn rectangle() void {}
    };
    try std.testing.expectEqualStrings("border", comptime missing_handler(NoBorder).?);
    try std.testing.expectEqualStrings("Error", comptime missing_handler(struct {}).?);
    try std.testing.expectEqual(@as(?[]const u8, null), comptime missing_handler(Counter));
}
