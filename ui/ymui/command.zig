//! The output of a frame: Levi's render commands with our user data, and the dispatch that
//! sends each command to a renderer. The user data holds what Levi does not know: the element
//! id, the text role, the modifiers and the color tokens. A command names its user data by an
//! index into the frame's data list.

const std = @import("std");
const metrics = @import("metrics.zig");
const event = @import("event.zig");
const Id = @import("id.zig").Id;
const style = @import("style.zig");
const themes = @import("themes.zig");
const cells = @import("cells.zig");
const renderer = @import("renderer.zig");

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
    input,
    bubble,
    code,
    tab_hover,
    border_focus,
    faint_text,
    off,
    splitter,
    /// Alpha zero leaves the pane outline unset.
    pane_border,
    /// Outer window chrome (title bar, status bar); Zed title_bar.background.
    title_bar,
    /// Tab strip behind inactive tabs; Zed tab_bar.background.
    tab_bar,
    /// Active tab fill; Zed tab.active_background.
    tab_active,
    /// Subtle internal divider inside modals, lists and toolbars; Zed border.variant.
    border_variant,
    /// The notebook outline of the active tab and the line along the strip bottom under the
    /// other tabs, one physical pixel. Alpha zero turns the outline off for the theme.
    tab_outline,
    /// Unlike none in a Look, clear overrides the lower fill.
    clear,
    /// Dim line numbers in a code gutter.
    line_number,
    /// The cursor or active line number in a code gutter.
    line_number_active,
    /// The background fill of the cursor or active line in a code view.
    line_active_bg,
    /// The body text of a failed tool's output: muted text with some danger, softer than danger
    /// (user decision 12-02). `themes.danger_text` makes it.
    danger_text,
    /// Tool row ink in the timeline (tool verb, plan summary, thinking label).
    tool,
    /// Accent text: links, file names and names. `accent` is a fill, too dark for text in some
    /// themes (docs/lessons/decisions/targino-readable-ink-option-a.md).
    accent_text,
    /// The label and the icon on an accent fill.
    accent_ink,
    /// The accent fill of a pressed control.
    accent_active,

    /// The color of a state for its words: `accent` is a fill, so words take `accent_text`.
    pub fn text_ink(token: ColorToken) ColorToken {
        return if (token == .accent) .accent_text else token;
    }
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
    operator,
    keyword_operator,
    keyword_directive,
    punct_delimiter,
    punct_special,
    string_special,
    function_macro,
    namespace,
    module,
    label,
    macro,
    todo,
    debug,
    lifetime,
    text_literal,
    text_uri,
    parameter,
    parameter_reference,
    tag,
    tag_delimiter,
    tag_attribute,
    tag_tsx,
};

/// Where the colors of a theme come from. `terminal`: the terminal's own colors. An alpha of
/// 0 is the terminal's default color, each other color is one of `themes.ANSI_16`, which a
/// terminal shows as its index, and a selection shows as an attribute, not as a fill.
pub const ColorSource = enum(u8) { rgb, terminal };

pub const Theme = struct {
    colors: std.EnumArray(ColorToken, Rgba),
    code: std.EnumArray(CodeRole, Rgba),
    source: ColorSource = .rgb,
    tone: themes.Tone = .dark,
    panel_fill: ColorToken = .surface,
    /// The title bar, text fields, and inset chat surfaces share this fill.
    title_fill: ColorToken = .code,
    diff_add_gutter: ?Rgba = null,
    diff_remove_gutter: ?Rgba = null,
    diff_line_number: ?Rgba = null,
    /// The solid bar, the sign and the line number of an added line. Unset: the success color.
    diff_add_ink: ?Rgba = null,
    /// The solid bar, the sign and the line number of a removed line. Unset: the danger color.
    diff_remove_ink: ?Rgba = null,
    /// When unset, a current session uses the focus color.
    session_current_ink: ?Rgba = null,
    /// A selected Diff line, its numbers too. When unset, the row selection color.
    diff_selection_bg: ?Rgba = null,
    /// When unset, a success notice uses the global success color.
    notice_success_border: ?Rgba = null,
    styles: std.EnumArray(style.StyleId, style.Style) = style.defaults,

    /// The theme of a window: Targino.
    pub const default: Theme = themes.theme(.targino);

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
    arrow_down,
    play,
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
    settings,
    layout_grid,
    keyboard,
    zap,
    cpu,
    shield,
    box,
    circle_check,
    circle_alert,
    sparkles,
    package,
    layers,
    folders,
    git_pull_request,
    archive,
    wrench,
    info,
    rotate_ccw,
    triangle_alert,
    pencil,
    corner_down_right,
    diamond,
    // The tool rows' icons: reference src/gui/app_tools.odin:139-327.
    file_plus,
    message_circle_question,
    globe,
    list_todo,
    send,
    timer,
    alarm_clock,
    clock,
    lock,
    link,
    history,
    bot,
    bug,
    flask_conical,
    flask_conical_off,
    hammer,
    git_branch,
    container,
    download,
    image,
    /// reference: src/ui/icons.odin:82 (Brain: a thinking row)
    brain,
    /// The oracle role (lesson 326); a glyph that `zig build icon_glyphs` adds.
    triangle,
    /// Symbol mention icon (reference: src/ui/icons.odin:18, 151).
    at_sign,
    /// A small filled dot (tool row and fold summary marker); added by `zig build icon_glyphs`.
    dot,
    /// Three vertical bars (usage screen trigger); added by `zig build icon_glyphs`.
    chart_no_axes_column,
    /// Two stacked isometric planes (workflow role); added by `zig build icon_glyphs`.
    layers_2,
    /// A horizontal stroke (zoom out); added by `zig build icon_glyphs`.
    minus,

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
            .diamond,
            .layers_2,
            .plus,
            .minus,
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
            .arrow_down => "↓",
            .play => "▶",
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
            .diamond => "◇",
            .square => "■",
            .square_pen => "✎",
            .terminal => ">",
            .settings => "⚙",
            .layout_grid => "▦",
            .keyboard => "⌨",
            .zap => "ϟ",
            .cpu => "▣",
            .shield => "◈",
            .box => "□",
            .circle_check => "✓",
            .circle_alert => "!",
            .sparkles => "✦",
            .package => "▤",
            .layers => "≣",
            .folders => "▰",
            .git_pull_request => "⇄",
            .archive => "▭",
            .wrench => "⊸",
            .info => "ℹ",
            .rotate_ccw => "↺",
            .triangle_alert => "▲",
            .pencil => "✏",
            .corner_down_right => "↳",
            .file_plus => "+",
            .message_circle_question => "?",
            .globe => "◍",
            .list_todo => "☐",
            .send => "➤",
            .timer => "◷",
            .alarm_clock => "◴",
            .clock => "◷",
            .lock => "⚿",
            .link => "∞",
            .history => "↶",
            .bot => "☺",
            .bug => "✱",
            .flask_conical => "⚗",
            .flask_conical_off => "⚗",
            .hammer => "⚒",
            .git_branch => "⑂",
            .container => "▣",
            .download => "↓",
            .image => "▣",
            .brain => "◎",
            .triangle => "△",
            .at_sign => "@",
            .dot => "●",
            .chart_no_axes_column => "⫴",
            .layers_2 => "⧉",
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

/// Layout and decoration need no accessibility node. Named groups and text do.
pub const Semantic = enum(u8) {
    none,
    button,
    toggle,
    list_item,
    segmented,
    text_field,
    group,
    text,
    link,
    choice,
    checkbox,
    radio,
    slider,
    tab,
    menu,
    menu_item,
    dialog,
    heading,
    image,
    table,
    row,
    cell,
    tree_item,
    progress,
    status,

    /// A role that a person acts on with the pointer.
    pub fn is_control(role: Semantic) bool {
        return switch (role) {
            .button,
            .toggle,
            .list_item,
            .segmented,
            .text_field,
            .link,
            .choice,
            .checkbox,
            .radio,
            .slider,
            .tab,
            .menu_item,
            .tree_item,
            => true,
            .none,
            .group,
            .text,
            .menu,
            .dialog,
            .heading,
            .image,
            .table,
            .row,
            .cell,
            .progress,
            .status,
            => false,
        };
    }

    /// Whether the hit area of the role grows (`hit_area`). A link stands in a line of text,
    /// and the lines around it are text to select.
    pub fn grows(role: Semantic) bool {
        return role != .link and role.is_control();
    }
};

/// Stored semantic accessibility state flags for an element in one frame.
pub const SemanticState = bitpack struct(u8) {
    /// Checked or active toggle state (toggle, checkbox, toggle button).
    on: bool = false,
    /// Selected item state (tab, radio, choice, list item, menu item, tree item).
    selected: bool = false,
    /// Control is disabled and does not accept input.
    disabled: bool = false,
    /// Element currently holds keyboard focus.
    focused: bool = false,
    /// Disclosure, collapsible section, tree item, or menu trigger is expanded.
    expanded: bool = false,
    /// Input value failed validation.
    invalid: bool = false,
    _padding: u2 = 0,
};
/// A complete label reserves whole device pixels. Adjacent spans use fractional
/// advances so a color or emphasis change does not move the rest of the line.
pub const TextWidth = enum { label, advance };

/// Optional ink alignment to a control or to the first line of a text label.
pub const InkAnchor = union(enum) {
    none,
    input: Id,
    input_mask: Id,
    adjacent_text: struct {
        id: Id,
        line_height: f32,
        kind: ?metrics.LabelType = null,
        center: InkCenter = .bands,
    },
    /// The icon's ink center takes the vertical middle of this box.
    box: Id,
};

/// The ink an icon's ink center matches: the middle between the capital and lowercase
/// bands, the middle of a capital letter, or the middle of the slot itself.
pub const InkCenter = enum(u2) { bands, capital, middle };

pub const InkSlot = struct {
    /// Offset from the emitted line box so a retained view can move both together.
    offset_y: f32,
    height: f32,
    kind: ?metrics.LabelType = null,
    center: InkCenter = .bands,
};

/// How a rounded box opens onto a surface below it.
pub const BottomJoin = enum(u8) { none, curved, flush_left };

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

/// A band of `color` under the bytes `start..end` of one text.
pub const TextMark = extern struct {
    start: u32,
    end: u32,
    /// The backing integer of a `ColorToken`.
    token: u32,

    pub fn init(start: usize, end: usize, color: ColorToken) TextMark {
        std.debug.assert(start < end);
        return .{
            .start = @intCast(start),
            .end = @intCast(end),
            .token = @backingInt(color),
        };
    }
};

/// The marks of one text while its label is built; marks past the limit are not painted.
pub const TextMarkList = struct {
    items: [256]TextMark = undefined,
    len: u32 = 0,

    pub fn add(list: *TextMarkList, start: usize, end: usize, color: ColorToken) void {
        if (start >= end or list.len == list.items.len) return;
        list.items[list.len] = .init(start, end, color);
        list.len += 1;
    }

    pub fn slice(list: *const TextMarkList) []const TextMark {
        return list.items[0..list.len];
    }
};
/// What a command carries beyond Levi's data. A box and its texts each have one.
pub const UserData = struct {
    id: Id = .none,
    parent: Id = .none,
    semantic: Semantic = .none,
    semantic_state: SemanticState = .{},
    label: Span = .empty,
    /// Stored accessible value (for example, text field contents) in `frame.text`.
    value: Span = .empty,
    states: style.States = .{},
    role: metrics.TextRole = .ui,
    type_style: metrics.TypeStyle = .normal,
    mods: metrics.Modifiers = .{},
    /// The text color of a text; the fill of a box.
    color: ColorToken = .none,
    /// The code role of a text: its color comes from the theme's code colors.
    code: CodeRole = .none,
    text_opacity: u8 = 255,
    border_color: ColorToken = .none,
    border: metrics.BorderKind = .none,
    radius: metrics.Radius = .none,
    join: BottomJoin = .none,
    popup_shadow: bool = false,
    composer_hill: ?ComposerHill = null,
    /// A run keeps its full hit box and line height while its surface sits inside the line.
    paint_inset_y: f32 = 0,
    /// Align the surface to logical points without moving its text or hit target.
    snap_fill_origin: bool = false,
    fill_alpha_max: u8 = 255,
    /// Between hover endpoints, the fill lies between two theme colors.
    fill_override: ?Rgba = null,
    ink_override: ?Rgba = null,
    border_override: ?Rgba = null,
    /// A dashed border: the on and off lengths along its outline, in the frame's unit.
    border_dash: ?Dash = null,
    shine: ?Sweep = null,
    image: ?ImageLayout = null,
    contents: Span = .empty,
    text_width: TextWidth = .label,
    ink_anchor: InkAnchor = .none,
    link: Span = .empty,
    /// The `TextMark` bands under a text, as bytes in the frame's text.
    marks: Span = .empty,
    icon: Icon = .none,
    icon_size: IconSize = .normal,
    /// Custom icon em size in logical pixels at UI scale 1 (0 uses `icon_size`).
    icon_pixels: f32 = 0,
    /// A clockwise turn of the icon about its center, in radians. A terminal ignores it.
    rotation: f32 = 0,
    file_icon: ?FileIcon = null,
    /// The test tag of the element (G9), in the frame's text.
    tag: Span = .empty,

    /// Icon em size in logical pixels at UI scale 1.
    pub fn icon_em(data: UserData) f32 {
        return if (data.icon_pixels > 0) data.icon_pixels else data.icon_size.pixels(data.icon);
    }
};

/// An opaque key into the image store of the renderer. The kit never reads its bytes.
pub const ImageId = enum(u32) { _ };

pub const FULL_UV: Rect = .{ .width = 1, .height = 1 };

pub const ImageMask = enum(u8) { none, circle };

pub const Image = struct {
    color: Rgba = .{},
    source: ?ImageId = null,
    /// The source crop in normalized coordinates, from the top left.
    uv: Rect = FULL_UV,
    mask: ImageMask = .none,
    fallback: ?ImageFallback = null,
};

pub const ImageFallback = struct {
    /// The full viewport, before fitting the image.
    box: Rect = .{},
    text: Span,
    text_size: metrics.Size,
    text_color: Rgba,
    radius: f32,
};

pub const ImageLayout = struct {
    payload: Image,
    /// Destination relative to the viewport. Null keeps the entire viewport.
    box: ?Rect = null,
};

pub const DataIndex = enum(u32) { none = std.math.maxInt(u32), _ };

pub const Sides = struct {
    left: u16 = 0,
    right: u16 = 0,
    top: u16 = 0,
    bottom: u16 = 0,
};

/// The face box centers the hill; it spans the circle top to the composer top.
pub const ComposerHill = struct { scale: f32, color: Rgba };

/// The renderer composites this effect before the card fill.
pub const PopupShadow = struct { color: Rgba, radius: f32, blur: f32, offset_y: f32 };

pub const Command = struct {
    /// In the unit of the frame's metrics, as Levi computed it (not rounded).
    box: Rect,
    z: i16 = 0,
    data: DataIndex = .none,
    kind: Kind,
    /// Distance to the paired border (forward) or fill (backward). Zero means unpaired.
    surface_distance: u32 = 0,

    pub const Kind = union(enum) {
        rectangle: struct {
            color: Rgba,
            radius: f32 = 0,
            square_bottom: bool = false,
            join_radius: f32 = 0,
            flush_left: f32 = 0,
        },
        border: struct { color: Rgba, width: Sides, radius: f32 = 0, dash: ?Dash = null },
        text: struct { text: Span, color: Rgba, ink_slot: ?InkSlot = null },
        image: Image,
        scissor_start: struct { horizontal: bool, vertical: bool },
        scissor_end,
        overlay_start: struct { color: Rgba },
        overlay_end,
        shape: ShapeIndex,
        custom: union(enum) {
            color: Rgba,
            shimmer: Shimmer,
            popup_shadow: PopupShadow,
            composer_hill: ComposerHill,
        },
    };
};

pub const ShapeIndex = enum(u32) { _ };
pub const ShapeKind = enum(u8) { rect, line, polyline, polygon, circle, arc };
pub const Dash = struct { on: f32, off: f32 };
pub const ShapePaint = struct {
    fill: ColorToken = .none,
    stroke: ColorToken = .none,
    fill_rgba: ?Rgba = null,
    stroke_rgba: ?Rgba = null,
    alpha: f32 = 1,
    width: f32 = 1,
    closed: bool = false,
    dash: ?Dash = null,
};

pub const Shape = struct {
    kind: ShapeKind,
    /// Points relative to the origin of the command box, in the frame's unit.
    points: Span,
    paint: ShapePaint,
    fill: Rgba,
    stroke: Rgba,
};

pub fn record_shape(
    writer: *std.Io.Writer,
    frame: *const Frame,
    item: *const Command,
    index: ShapeIndex,
) std.Io.Writer.Error!void {
    const shape = frame.shape(index);
    const box = item.box;
    try writer.print("shape {t} {d},{d} {d}x{d} points={d}", .{
        shape.kind, box.x, box.y, box.width, box.height, shape.points.len,
    });
    const paint = shape.paint;
    try writer.print(" fill={t} alpha={d} stroke={t} width={d} closed={}", .{
        paint.fill, paint.alpha, paint.stroke, paint.width, paint.closed,
    });
    if (paint.dash) |dash| try writer.print(" dash={d},{d}", .{ dash.on, dash.off });
    if (item.z != 0) try writer.print(" z={d}", .{item.z});
    try writer.writeByte('\n');
}

/// The highlight moves one band width before the first glyph and leaves at the last glyph.
pub const Sweep = struct {
    phase: f32,
    width: f32,

    pub fn left(sweep: Sweep, text_width: f32) f32 {
        return (text_width + sweep.width) * sweep.phase - sweep.width;
    }
};

/// The bounded paint list of one custom effect. A clipped label keeps its original box.
pub const PaintBand = union(enum) {
    fill: struct { box: Rect, ink: @FieldType(Command.Kind, "rectangle") },
    label: struct { box: Rect, clip: Rect, ink: @FieldType(Command.Kind, "text") },
};
pub const PaintBands = [9]PaintBand;

/// A second draw of the same shaped label, through nine narrow clips. This changes only
/// its ink; line breaking, glyph positions, accessibility and hit testing stay unchanged.
pub const Shimmer = struct {
    sweep: Sweep,
    text: Span,
    base: Rgba,
    peak: Rgba,

    pub fn bands(shine: Shimmer, box: Rect, out: *PaintBands) []const PaintBand {
        const left = box.x + shine.sweep.left(box.width);
        const slices = [_]u8{ 22, 67, 100, 100, 100, 100, 100, 67, 22 };
        comptime std.debug.assert(slices.len == out.len);
        const width = shine.sweep.width / slices.len;
        var count: u8 = 0;
        for (slices, 0..) |percent, i| {
            const start = left + @as(f32, @floatFromInt(i)) * width;
            const x = @max(box.x, start);
            const end = @min(box.x + box.width, start + width);
            if (end <= x) continue;
            out[count] = .{ .label = .{
                .box = box,
                .clip = .{ .x = x, .y = box.y, .width = end - x, .height = box.height },
                .ink = .{
                    .text = shine.text,
                    .color = themes.mix(shine.base, shine.peak, percent),
                },
            } };
            count += 1;
        }
        return out[0..count];
    }
};

test "ymui shimmer: nine clipped draws keep one label origin and a bright core" {
    const shine: Shimmer = .{
        .sweep = .{ .width = 72, .phase = 0.5 },
        .base = .{ .a = 255 },
        .peak = .{ .r = 100, .a = 255 },
        .text = .{ .start = 0, .len = 7 },
    };
    const box: Rect = .{ .width = 72, .height = 20 };
    const red = [_]u8{ 22, 67, 100, 100, 100, 100, 100, 67, 22 };
    var storage: PaintBands = undefined;
    const bands = shine.bands(box, &storage);
    try std.testing.expectEqual(red.len, bands.len);
    for (bands, red, 0..) |band, r, i| switch (band) {
        .fill => return error.UnexpectedFill,
        .label => |label| {
            try std.testing.expectEqual(box, label.box);
            try std.testing.expectEqual(@as(f32, @floatFromInt(8 * i)), label.clip.x);
            try std.testing.expectEqual(8, label.clip.width);
            try std.testing.expectEqual(shine.text, label.ink.text);
            try std.testing.expectEqual(r, label.ink.color.r);
        },
    };
}

pub const CaretShape = enum(u8) { bar, block, underline };
pub const PointerShape = enum(u8) {
    default,
    text,
    hand,
    grab,
    resize_horizontal,
    resize_vertical,
    resize_nwse,
};

pub const Caret = struct {
    box: Rect,
    shape: CaretShape = .bar,
    role: metrics.TextRole = .ui,
};

/// What goes next to the commands: the caret of the focused text field, the pointer shape and
/// the title.
pub const Extras = struct {
    caret: ?Caret = null,
    pointer: PointerShape = .default,
    title: ?Span = null,
    /// Text to put on the clipboard (a copy in a text input).
    clipboard: ?Span = null,
    /// The parts of the frame where a press drags the window (the empty title strip).
    drag: WindowDrag = .{},
};

/// The rectangles, in layout units, where a press moves the window instead of the frame.
pub const WindowDrag = struct {
    pub const rects_max = 8;

    rects: [rects_max]Rect = undefined,
    count: u8 = 0,

    pub fn add(drag: *WindowDrag, rect: Rect) void {
        std.debug.assert(drag.count < rects_max);
        drag.rects[drag.count] = rect;
        drag.count += 1;
    }

    pub fn slice(drag: *const WindowDrag) []const Rect {
        return drag.rects[0..drag.count];
    }

    pub fn contains(drag: *const WindowDrag, point: metrics.Point) bool {
        for (drag.slice()) |rect| {
            if (point.x >= rect.x and point.x < rect.x + rect.width and
                point.y >= rect.y and point.y < rect.y + rect.height) return true;
        }
        return false;
    }
};

/// A logical viewport and its scroll displacement: content y = screen y + offset_y.
pub const ScrollHint = struct {
    box: metrics.Rect,
    offset_y: f32,
};

/// Bounded fixed-capacity list of concurrent scroll regions for one frame (up to 4 regions:
/// e.g. timeline, sidebar, diff/files, docked subagent).
pub const ScrollHints = struct {
    pub const MAX_REGIONS: usize = 4;

    items: [MAX_REGIONS]ScrollHint = undefined,
    count: u8 = 0,

    pub fn add(hints: *ScrollHints, hint: ScrollHint) void {
        if (hints.count >= MAX_REGIONS) return;
        hints.items[hints.count] = hint;
        hints.count += 1;
    }

    pub fn slice(hints: *const ScrollHints) []const ScrollHint {
        return hints.items[0..hints.count];
    }

    pub fn first(hints: *const ScrollHints) ?ScrollHint {
        return if (hints.count > 0) hints.items[0] else null;
    }

    pub fn single(hint: ScrollHint) ScrollHints {
        var list: ScrollHints = .{};
        list.add(hint);
        return list;
    }
};

/// Pointer filter snapshot from a frame's hover probes. Window event loops use it to drop
/// static-background mouse motion without waking or redrawing.
pub const MotionFilter = struct {
    hover_rects: []const metrics.Rect = &.{},
    track_rects: []const metrics.Rect = &.{},
    motion_all: bool = true,
    mods: event.Modifiers = .none,
    pointer: metrics.Point = .{ .x = -1, .y = -1 },
};

/// One frame: valid until the next `begin` of its context.
pub const Frame = struct {
    metrics: metrics.Metrics,
    commands: []const Command,
    data: []const UserData,
    shapes: []const Shape = &.{},
    shape_points: []const metrics.Point = &.{},
    /// The bytes that the spans index: the events' text, the labels, the title.
    text: []const u8,
    extras: Extras = .{},
    scroll_hints: ScrollHints = .{},
    /// Hover and tracking regions exported from the frame for mouse motion filtering.
    motion_filter: MotionFilter = .{},
    /// Where the colors of the frame come from: the theme's source.
    source: ColorSource = .rgb,
    /// The color of the caret: the text color of the frame's theme, as the reference draws it.
    caret_color: Rgba = Theme.default.colors.get(.text),
    /// The call that asked for the next frame, if one did.
    refresh: ?std.lang.SourceLocation = null,
    /// The time (ms, the clock of the input) when a frame is due, if one is.
    wake_at_ms: ?u64 = null,
    /// The first duplicate id not in the named legacy list. Not part of the frame record.
    duplicate_source: ?std.lang.SourceLocation = null,
    /// The first SettingsRow opened inside another SettingsRow. Not part of the frame record.
    nested_settings_row_source: ?std.lang.SourceLocation = null,
    /// The first Toggle with an empty label outside a titled SettingsRow. Not in the frame record.
    unnamed_toggle_source: ?std.lang.SourceLocation = null,
    /// Total layout nodes processed in this frame (for perf HUD and baseline benches).
    layout_nodes: u32 = 0,

    pub fn shape(frame: *const Frame, index: ShapeIndex) Shape {
        return frame.shapes[@backingInt(index)];
    }
    pub fn points(frame: *const Frame, span: Span) []const metrics.Point {
        return frame.shape_points[span.start..][0..span.len];
    }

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
        if (comptime std.mem.eql(u8, name, "shape")) continue;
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
    const braille = !@hasDecl(Target, "shape") and frame.metrics.unit == .cell and
        frame.shapes.len > 0;
    var clips: cells.ShapeClips = .{};
    var image_clips: ImageClips = .init(frame.metrics.size);
    var through: usize = 0;
    for (frame.commands, 0..) |*command, i| {
        if (i < through) continue;
        if (braille) switch (command.kind) {
            .scissor_start => clips.push(command.box),
            .scissor_end => clips.pop(),
            else => {},
        };
        if (frame.metrics.unit == .pixel) switch (command.kind) {
            .scissor_start => image_clips.push(command.box),
            .scissor_end => image_clips.pop(),
            else => {},
        };
        // Custom paint can add its own clips. Only this loop sees frame command boundaries.
        if (@hasDecl(Target, "frame_scissor")) switch (command.kind) {
            .scissor_start, .scissor_end => {
                const Ret = @typeInfo(@TypeOf(Target.frame_scissor)).@"fn".return_type.?;
                if (@typeInfo(Ret) == .error_union) {
                    try target.frame_scissor();
                } else {
                    target.frame_scissor();
                }
            },
            else => {},
        };
        switch (command.kind) {
            .image => |image| {
                if (frame.metrics.unit == .cell) {
                    if (renderer.image_fallback(command, image, .cell)) |fallback| {
                        try target.rectangle(frame, &fallback.fill, fallback.fill.kind.rectangle);
                        const axes = fallback.clip.kind.scissor_start;
                        try target.scissor_start(frame, &fallback.clip, axes);
                        try target.text(frame, &fallback.caption, fallback.caption.kind.text);
                        try target.scissor_end(frame, &fallback.clip, {});
                        continue;
                    }
                }
                if (image.mask == .circle and frame.metrics.unit == .pixel) {
                    const bands = renderer.CircleBands.init(command.box, frame.metrics.density);
                    const viewport = image_clips.bounds();
                    for (0..bands.count) |row| {
                        const box = renderer.intersection(viewport, bands.at(@intCast(row)));
                        if (box.width <= 0 or box.height <= 0) continue;
                        // SDL software blits cannot scale a texture that still needs clipping.
                        // Trim the source and destination together; the scissor masks fallback.
                        var cropped = image;
                        cropped.uv = renderer.crop_uv(image.uv, command.box, box);
                        var item = command.*;
                        item.box = box;
                        item.kind = .{ .image = cropped };
                        const clip: Command = .{ .box = box, .z = command.z, .kind = .{
                            .scissor_start = .{ .horizontal = true, .vertical = true },
                        } };
                        try target.scissor_start(frame, &clip, clip.kind.scissor_start);
                        try target.image(frame, &item, cropped);
                        try target.scissor_end(frame, &clip, {});
                    }
                } else {
                    try target.image(frame, command, image);
                }
            },
            .shape => |index| if (@hasDecl(Target, "shape")) {
                try target.shape(frame, command, index);
            } else if (braille) {
                var run = cells.Braille.init(frame, i, &clips);
                through = run.through;
                for (0..cells.Braille.GLYPHS_MAX) |_| {
                    const glyph = run.next(frame, i, &clips) orelse break;
                    var bytes: [3]u8 = undefined;
                    const len = std.unicode.utf8Encode(glyph.codepoint, &bytes) catch unreachable;
                    var label_frame = frame.*;
                    label_frame.text = bytes[0..len];
                    const label: Command = .{
                        .box = .{ .x = glyph.point.x, .y = glyph.point.y, .width = 1, .height = 1 },
                        .z = command.z,
                        .kind = .{ .text = .{
                            .text = .{ .start = 0, .len = len },
                            .color = glyph.color,
                        } },
                    };
                    try target.text(&label_frame, &label, label.kind.text);
                }
            },
            inline else => |payload, tag| try @field(Target, @tagName(tag))(target, frame, command, payload),
        }
    }
}

const ImageClips = struct {
    const DEPTH_MAX = 64;

    stack: [DEPTH_MAX]Rect = undefined,
    depth: u32 = 0,
    viewport: Rect,

    fn init(size: metrics.Size) ImageClips {
        return .{ .viewport = .{ .width = size.width, .height = size.height } };
    }

    fn bounds(clips: *const ImageClips) Rect {
        if (clips.depth == 0) return clips.viewport;
        if (clips.depth > DEPTH_MAX) return .{};
        return clips.stack[clips.depth - 1];
    }

    fn push(clips: *ImageClips, box: Rect) void {
        if (clips.depth < DEPTH_MAX) {
            clips.stack[clips.depth] = renderer.intersection(clips.bounds(), box);
        }
        clips.depth += 1;
    }

    fn pop(clips: *ImageClips) void {
        clips.depth -|= 1;
    }
};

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
