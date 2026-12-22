//! Ayu Dark and Light, from the Zed Industries palettes in the gpui-kit data.
//! The source and licence are in THIRD_PARTY.md.
//!
//! Use the page and foreground for canvas and text; use panel (or muted background when
//! the panel is absent), secondary, and editor fills for other surfaces. Use primary for
//! accent, ring for focus, and the editor's error, success, warning, created and deleted
//! colors for status and diff. Composite the translucent active list and secondary hover
//! fills over the panel. For missing text selection, use the active list border at 28%
//! over the input. Use editor foreground for strong and faint text, scrollbar thumb
//! for off, and border for splitter. Leave the pane outline unset. Use a half-black scrim.
//! Map code to the matching syntax groups; control/import fall back to keyword, builtin
//! constants to constant, builtin variables to variable, and plain to primary.

const themes = @import("../themes.zig");
const Rgba = @import("../command.zig").Rgba;
const hex = themes.hex;
const mix = themes.mix;

const Palette = struct {
    background: Rgba,
    surface: Rgba,
    secondary: Rgba,
    hover: Rgba,
    hover_percent: u8,
    border: Rgba,
    input_border: Rgba,
    text: Rgba,
    muted: Rgba,
    accent: Rgba,
    tool: Rgba,
    ring: Rgba,
    danger: Rgba,
    success: Rgba,
    warning: Rgba,
    active_border: Rgba,
    diff_add: Rgba,
    diff_remove: Rgba,
    hidden: Rgba,
    editor: Rgba,
    editor_text: Rgba,
    thumb: Rgba,
};

fn colors(palette: *const Palette) themes.Colors {
    const hover = mix(palette.surface, palette.hover, palette.hover_percent);
    return .init(.{
        .none = .{},
        .background = palette.background,
        .surface = palette.surface,
        .raised = palette.secondary,
        .border = palette.border,
        .text = palette.text,
        .muted = palette.muted,
        .accent = palette.accent,
        .focus = palette.ring,
        .danger = palette.danger,
        .success = palette.success,
        .warning = palette.warning,
        .selection = mix(palette.surface, palette.active_border, 13),
        .text_selection = mix(palette.editor, palette.active_border, 28),
        .diff_add = palette.diff_add,
        .diff_remove = palette.diff_remove,
        .hover = hover,
        .strong = palette.editor_text,
        .faint = palette.hidden,
        .scrim = .{ .a = 0x80 },
        .input = palette.editor,
        .bubble = palette.surface,
        .code = palette.editor,
        .tab_hover = hover,
        .border_focus = palette.input_border,
        .faint_text = palette.editor_text,
        .off = mix(palette.surface, palette.thumb, 30),
        .splitter = palette.border,
        .pane_border = .{},
        .title_bar = .{},
        .tab_bar = .{},
        .tab_active = .{},
        .border_variant = .{},
        .tab_outline = .{},
        .clear = .{},
        .line_number = palette.muted,
        .line_number_active = palette.accent,
        .line_active_bg = mix(palette.surface, palette.active_border, 13),
        .danger_text = .{}, // themes.theme mixes it from muted and danger.
        .accent_text = .{}, // themes.follow_accent sets the three.
        .accent_ink = .{},
        .accent_active = .{},
        .tool = palette.tool,
    });
}

const Syntax = struct {
    primary: Rgba,
    keyword: Rgba,
    type: Rgba,
    function: Rgba,
    constant: Rgba,
    string: Rgba,
    escape: Rgba,
    number: Rgba,
    boolean: Rgba,
    comment: Rgba,
    punctuation: Rgba,
    bracket: Rgba,
    variable: Rgba,
    property: Rgba,
    attribute: Rgba,
};

fn code(syntax: *const Syntax) themes.Code {
    return themes.code_colors(.{
        .none = .{},
        .plain = syntax.primary,
        .keyword = syntax.keyword,
        .keyword_control = syntax.keyword,
        .keyword_import = syntax.keyword,
        .type = syntax.type,
        .function = syntax.function,
        .constant = syntax.constant,
        .constant_builtin = syntax.constant,
        .string = syntax.string,
        .string_escape = syntax.escape,
        .number = syntax.number,
        .boolean = syntax.boolean,
        .comment = syntax.comment,
        .punctuation = syntax.punctuation,
        .punct_bracket = syntax.bracket,
        .variable_builtin = syntax.variable,
        .property = syntax.property,
        .attribute = syntax.attribute,
    });
}

pub const DARK: themes.Preset = .{
    .name = "Ayu Dark",
    .tone = .dark,
    .colors = colors(&.{
        .background = hex("#0d1016"),
        .surface = hex("#16191f"),
        .secondary = hex("#1f2127"),
        .hover = hex("#26282f"),
        .hover_percent = 60,
        .border = hex("#292a2c"),
        .input_border = hex("#2d2f34"),
        .text = hex("#b3b1ad"),
        .muted = hex("#716f6d"), // Lighten #52514f for 3:1 on raised surfaces.
        .accent = hex("#5ac1fe"),
        .tool = hex("#d2a6ff"), // constant lavender
        .ring = hex("#ffb454"),
        .danger = hex("#ef7177"),
        .success = hex("#aad84c"),
        .warning = hex("#feb454"),
        .active_border = hex("#36a3d9"),
        .diff_add = hex("#294113"),
        .diff_remove = hex("#48161b"),
        .hidden = hex("#696a6a"),
        .editor = hex("#0d1016"),
        .editor_text = hex("#bfbdb6"),
        .thumb = hex("#bfbdb6"),
    }),
    .code = code(&.{
        .primary = hex("#bfbdb6"),
        .keyword = hex("#ff8f3f"),
        .type = hex("#59c2ff"),
        .function = hex("#ffb353"),
        .constant = hex("#d2a6ff"),
        .string = hex("#a9d94b"),
        .escape = hex("#8c8b88"),
        .number = hex("#d2a6ff"),
        .boolean = hex("#d2a6ff"),
        .comment = hex("#8c8b88"),
        .punctuation = hex("#a6a5a0"),
        .bracket = hex("#a6a5a0"),
        .variable = hex("#bfbdb6"),
        .property = hex("#5ac1fe"),
        .attribute = hex("#5ac1fe"),
    }),
};

pub const LIGHT: themes.Preset = .{
    .name = "Ayu Light",
    .tone = .light,
    .colors = colors(&.{
        .background = hex("#fcfcfc"),
        .surface = hex("#f3f4f5"),
        .secondary = hex("#ececed"),
        .hover = hex("#e0e0e0"),
        .hover_percent = 100,
        .border = hex("#cfd1d2"),
        .input_border = hex("#d9dce3"),
        .text = hex("#5c6166"),
        .muted = hex("#80868c"), // Darken #99a0a6 for 3:1 on raised surfaces.
        .accent = hex("#55b4d3"),
        .tool = hex("#a37acc"), // constant lavender
        .ring = hex("#ff9940"),
        .danger = hex("#ef7271"),
        .success = hex("#85b304"),
        .warning = hex("#f1ad49"),
        .active_border = hex("#55b4d4"),
        .diff_add = hex("#e9efd2"),
        .diff_remove = hex("#ffe3e1"),
        .hidden = hex("#a9acae"),
        .editor = hex("#fcfcfc"),
        .editor_text = hex("#5c6773"),
        .thumb = hex("#5c6166"),
    }),
    .code = code(&.{
        .primary = hex("#5c6166"),
        .keyword = hex("#fa8d3e"),
        .type = hex("#389ee6"),
        .function = hex("#f2ad48"),
        .constant = hex("#a37acc"),
        .string = hex("#86b300"),
        .escape = hex("#898d90"),
        .number = hex("#a37acc"),
        .boolean = hex("#a37acc"),
        .comment = hex("#898d90"),
        .punctuation = hex("#73777b"),
        .bracket = hex("#73777b"),
        .variable = hex("#5c6166"),
        .property = hex("#3b9ee5"),
        .attribute = hex("#3b9ee5"),
    }),
};
