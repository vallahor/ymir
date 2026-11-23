//! The output of a frame: Clay's render commands with our user data, and the dispatch that
//! sends each command to a renderer. The user data holds what Clay does not know: the element
//! id, the text role, the modifiers and the color tokens. A command names its user data by an
//! index into the frame's data list.

const std = @import("std");
const metrics = @import("metrics.zig");
const event = @import("event.zig");
const Id = @import("id.zig").Id;
const style = @import("style.zig");
const themes = @import("themes.zig");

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

/// The colors of code. A text with a code role takes the theme's color of the role; its
/// `ColorToken` stays the color it has where code roles do not count (the frame captures).
/// `none`: the text takes its `ColorToken`. The other roles are the server's highlight roles
/// (the roles of `x-ymir/highlight` on the wire), by the same names.
pub const CodeRole = enum(u8) {
    none,
    plain,
    keyword,
    /// The keywords that change the flow: `if`, `for`, `while`, `return`, `break`, `goto`.
    keyword_control,
    /// The keywords that bring in other code: `import`, `use`, `require`, `@import`.
    keyword_import,
    type,
    function,
    constant,
    /// The constants of the language: `nil`, `null`, `undefined`.
    constant_builtin,
    string,
    string_escape,
    number,
    boolean,
    comment,
    /// Delimiters and operators.
    punctuation,
    punct_bracket,
    /// `self`, `this`.
    variable_builtin,
    property,
    attribute,
};

/// Where the colors of a theme come from. `terminal`: the terminal's own colors. An alpha of
/// 0 is the terminal's default color, each other color is one of `themes.ANSI_16`, which a
/// terminal shows as its index, and a selection shows as an attribute, not as a fill.
pub const ColorSource = enum(u8) { rgb, terminal };

pub const Theme = struct {
    colors: std.EnumArray(ColorToken, Rgba),
    code: std.EnumArray(CodeRole, Rgba),
    source: ColorSource = .rgb,
    styles: std.EnumArray(style.StyleId, style.Style) = style.defaults,

    /// The theme of a window: Catppuccin Mocha.
    pub const default: Theme = themes.theme(.catppuccin_mocha);

    pub fn rgba(theme: *const Theme, token: ColorToken) Rgba {
        return theme.colors.get(token);
    }

    /// The color of a text: its code role's when it has one, else its token's.
    pub fn text_rgba(theme: *const Theme, token: ColorToken, role: CodeRole) Rgba {
        return if (role == .none) theme.colors.get(token) else theme.code.get(role);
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
    check,
    search,
    chevron_left,
    chevron_right,
    chevron_up,
    chevron_down,
    /// A panel with its left part marked: the sidebar's toggle.
    panel_left,
    /// A panel with its right part marked: the right pane's toggle.
    panel_right,
    /// Three dots: a menu of more actions.
    more,
    /// Two arrows out to opposite corners: a pane takes more room.
    expand,
    /// A turning arrow: load again.
    refresh,
    /// A box with a minus: close every section.
    collapse_all,
    /// A box with a plus: open every section.
    expand_all,
    /// A box of three rows: one column of lines.
    stacked,
    /// A box of two columns: the old side and the new side.
    split,
    /// An arrow that turns back to the line start: long lines wrap.
    wrap,
    /// The paragraph sign: the whitespace changes.
    whitespace,
    /// A stem with branches: the file tree.
    tree,
    /// Two boxes, one over the other: copy.
    copy,
    /// A page: a file.
    file,
    /// Plus and minus: a file's changes.
    file_diff,
    /// An arrow to the right: from one side to the other.
    arrow_right,

    arrow_up,
    circle,
    circle_dot,
    circle_x,
    eye,
    eye_off,
    folder,
    folder_plus,
    loader_circle,
    message_square,
    mic,
    oct_chevron_down,
    oct_chevron_right,
    oct_folder,
    oct_gear,
    oct_pin,
    oct_search,
    paperclip,
    pyramid,
    square,
    square_pen,
    terminal,

    /// The side of an icon cell at UI scale 1, in logical pixels.
    pub fn pixels(icon: Icon) f32 {
        return switch (icon) {
            .none => 0,
            .oct_folder,
            .oct_pin,
            .oct_search,
            .oct_chevron_right,
            .oct_chevron_down,
            .pyramid,
            .plus,
            .expand,
            => 14,
            else => 16,
        };
    }

    pub fn side(icon: Icon, frame_metrics: *const metrics.Metrics) f32 {
        return switch (frame_metrics.unit) {
            .cell => 1,
            .pixel => icon.pixels() * frame_metrics.line / 20,
        };
    }

    /// One cell wide in a terminal.
    pub fn glyph(icon: Icon) []const u8 {
        return switch (icon) {
            .arrow_up => "↑",
            .circle => "○",
            .circle_dot => "●",
            .circle_x => "✗",
            .eye => "◉",
            .eye_off => "⊘",
            .folder => "▱",
            .folder_plus => "⊞",
            .loader_circle => "◐",
            .message_square => "□",
            .mic => "♪",
            .oct_chevron_down => "▾",
            .oct_chevron_right => "›",
            .oct_folder => "▱",
            .oct_gear => "⚙",
            .oct_pin => "⌖",
            .oct_search => "⌕",
            .paperclip => "&",
            .pyramid => "△",
            .square => "■",
            .square_pen => "✎",
            .terminal => ">",
            .none => "",
            .close => "×",
            .menu => "≡",
            .plus => "+",
            .check => "✓",
            .search => "⌕",
            .chevron_left => "‹",
            .chevron_right => "›",
            .chevron_up => "▴",
            .chevron_down => "▾",
            .panel_left => "◧",
            .panel_right => "◨",
            .more => "⋯",
            .expand => "⤢",
            .refresh => "↻",
            .collapse_all => "⊟",
            .expand_all => "⊞",
            .stacked => "☰",
            .split => "◫",
            .wrap => "↩",
            .whitespace => "¶",
            .tree => "⊢",
            .copy => "⧉",
            .file => "▯",
            .file_diff => "±",
            .arrow_right => "→",
        };
    }
};

pub const FileIcon = @import("file_icon.zig").FileIcon;

/// What an element is to a screen reader. The accessible name of an element is the text of
/// the labels in its box; a box with no semantic is a part of the layout only.
pub const Semantic = enum(u8) { none, button, toggle, list_item, segmented, text_field };

/// The icon face size is independent of the button's hit target.
pub const IconSize = enum(u2) {
    normal,
    medium,
    small,

    pub fn pixels(size: IconSize, icon: Icon) f32 {
        return switch (size) {
            .normal => icon.pixels(),
            .medium => 14,
            .small => 12,
        };
    }
};
/// A complete label reserves whole device pixels. Adjacent spans use fractional
/// advances so a color or emphasis change does not move the rest of the line.
pub const TextWidth = enum { label, advance };

/// How a rounded box opens onto a surface below it.
pub const BottomJoin = enum(u8) { none, curved, flush_left };

/// What a command carries beyond Clay's data. A box and its texts each have one.
pub const UserData = struct {
    id: Id = .none,
    semantic: Semantic = .none,
    role: metrics.TextRole = .ui,
    type_style: metrics.TypeStyle = .normal,
    mods: metrics.Modifiers = .{},
    /// The text color of a text; the fill of a box.
    color: ColorToken = .none,
    /// The code role of a text: its color comes from the theme's code colors.
    code: CodeRole = .none,
    border_color: ColorToken = .none,
    border: metrics.BorderKind = .none,
    radius: metrics.Radius = .none,
    join: BottomJoin = .none,
    popup_shadow: bool = false,
    /// A run keeps its full hit box and line height while its surface sits inside the line.
    paint_inset_y: f32 = 0,
    /// Align the surface to logical points without moving its text or hit target.
    snap_fill_origin: bool = false,
    fill_alpha_max: u8 = 255,
    /// Between hover endpoints, the fill lies between two theme colors.
    fill_override: ?Rgba = null,
    shine: ?Sweep = null,
    contents: Span = .empty,
    text_width: TextWidth = .label,
    link: Span = .empty,
    icon: Icon = .none,
    icon_size: IconSize = .normal,
    file_icon: ?FileIcon = null,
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

/// The renderer composites this effect before the card fill.
pub const PopupShadow = struct { color: Rgba, radius: f32, blur: f32, offset_y: f32 };

pub const Command = struct {
    /// In the unit of the frame's metrics, as Clay computed it (not rounded).
    box: Rect,
    z: i16 = 0,
    data: DataIndex = .none,
    kind: Kind,

    pub const Kind = union(enum) {
        rectangle: struct {
            color: Rgba,
            radius: f32 = 0,
            square_bottom: bool = false,
            join_radius: f32 = 0,
            flush_left: f32 = 0,
        },
        border: struct { color: Rgba, width: Sides, radius: f32 = 0 },
        text: struct { text: Span, color: Rgba },
        image: struct { color: Rgba },
        scissor_start: struct { horizontal: bool, vertical: bool },
        scissor_end,
        overlay_start: struct { color: Rgba },
        overlay_end,
        custom: union(enum) { color: Rgba, shimmer: Shimmer, popup_shadow: PopupShadow },
    };
};

/// The highlight moves one band width before the first glyph and leaves at the last glyph.
pub const Sweep = struct {
    phase: f32,
    width: f32,

    pub fn left(sweep: Sweep, text_width: f32) f32 {
        return (text_width + sweep.width) * sweep.phase - sweep.width;
    }
};

/// A second draw of the same shaped label, through nine narrow clips. This changes only
/// its ink; line breaking, glyph positions, accessibility and hit testing stay unchanged.
pub const Shimmer = struct {
    sweep: Sweep,
    text: Span,
    base: Rgba,
    peak: Rgba,

    pub fn draw(shine: Shimmer, target: anytype, frame: *const Frame, item: *const Command) @TypeOf(target.*).Error!void {
        const left = item.box.x + shine.sweep.left(item.box.width);
        const slices = [_]u8{ 22, 67, 100, 100, 100, 100, 100, 67, 22 };
        const width = shine.sweep.width / slices.len;
        for (slices, 0..) |percent, i| {
            const start = left + @as(f32, @floatFromInt(i)) * width;
            const x = @max(item.box.x, start);
            const end = @min(item.box.x + item.box.width, start + width);
            if (end <= x) continue;
            const clip: Command = .{
                .box = .{ .x = x, .y = item.box.y, .width = end - x, .height = item.box.height },
                .kind = .{ .scissor_start = .{ .horizontal = true, .vertical = true } },
            };
            try target.scissor_start(frame, &clip, clip.kind.scissor_start);
            const label: Command = .{ .box = item.box, .data = item.data, .kind = .{ .text = .{
                .text = shine.text,
                .color = themes.mix(shine.base, shine.peak, percent),
            } } };
            try target.text(frame, &label, label.kind.text);
            const close: Command = .{ .box = clip.box, .kind = .scissor_end };
            try target.scissor_end(frame, &close, {});
        }
    }
};

test "ymui shimmer: nine clipped draws keep one label origin and a bright core" {
    const Sink = struct {
        count: u8 = 0,
        next_x: f32 = 0,
        clipped: bool = false,
        pub const Error = error{ TestUnexpectedResult, TestExpectedEqual };
        pub fn scissor_start(sink: *@This(), _: *const Frame, item: *const Command, _: anytype) Error!void {
            try std.testing.expect(!sink.clipped);
            sink.clipped = true;
            try std.testing.expectEqual(sink.next_x, item.box.x);
            try std.testing.expectEqual(8, item.box.width);
            sink.next_x += item.box.width;
        }
        pub fn text(sink: *@This(), frame: *const Frame, item: *const Command, ink: anytype) Error!void {
            try std.testing.expect(sink.clipped);
            try std.testing.expectEqual(0, item.box.x);
            try std.testing.expectEqualStrings("Working", frame.bytes(ink.text));
            const red = [_]u8{ 22, 67, 100, 100, 100, 100, 100, 67, 22 };
            try std.testing.expectEqual(red[sink.count], ink.color.r);
            sink.count += 1;
        }
        pub fn scissor_end(sink: *@This(), _: *const Frame, _: *const Command, _: void) Error!void {
            try std.testing.expect(sink.clipped);
            sink.clipped = false;
        }
    };
    const shine: Shimmer = .{
        .sweep = .{ .width = 72, .phase = 0.5 },
        .base = .{ .a = 255 },
        .peak = .{ .r = 100, .a = 255 },
        .text = .{ .start = 0, .len = 7 },
    };
    const item: Command = .{ .box = .{ .width = 72, .height = 20 }, .kind = .{ .custom = .{ .shimmer = shine } } };
    const frame: Frame = .{ .commands = &.{item}, .metrics = .pixels(.{ .width = 72, .height = 20 }, 1), .data = &.{}, .text = "Working" };
    var sink: Sink = .{};
    try shine.draw(&sink, &frame, &item);
    try std.testing.expectEqual(9, sink.count);
    try std.testing.expect(!sink.clipped);
}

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

/// A logical viewport and its scroll displacement: content y = screen y + offset_y.
pub const ScrollHint = struct {
    box: metrics.Rect,
    offset_y: f32,
};

/// One frame: valid until the next `begin` of its context.
pub const Frame = struct {
    metrics: metrics.Metrics,
    commands: []const Command,
    data: []const UserData,
    /// The bytes that the spans index: the events' text, the labels, the title.
    text: []const u8,
    extras: Extras = .{},
    scroll_hint: ?ScrollHint = null,
    /// Where the colors of the frame come from: the theme's source.
    source: ColorSource = .rgb,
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
        // Custom paint can add its own clips. Only this loop sees frame command boundaries.
        if (@hasDecl(Target, "frame_scissor")) switch (command.kind) {
            .scissor_start, .scissor_end => target.frame_scissor(),
            else => {},
        };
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
