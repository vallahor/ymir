//! Flexoki, by kepano, from the gpui-kit data.
//! The source and licence are in THIRD_PARTY.md.
//!
//! Map by use: page, panel (or muted fill), and secondary fill for surfaces; editor fill
//! for input and code; panel for bubbles. Use primary for accent, ring or active border
//! for focus, and the nearest status or base color for each status. Composite translucent
//! fills over their surfaces. For missing text selection and diff fills, tint with the
//! active border or status ink. Use readable editor ink for strong and faint text, or
//! fall back to UI text. Use hidden ink or line numbers for disabled text, use a switch
//! fill or scrollbar thumb for off, and use the border for splitter. Leave pane edges unset.
//! Map syntax groups by name. The entries name the nearest source for each gap: keyword
//! for control and import, constant for builtin constants, and editor ink if no more
//! specific syntax ink is set.

const themes = @import("../themes.zig");
const hex = themes.hex;

pub const FLEXOKI_DARK: themes.Preset = .{
    .name = "Flexoki Dark",
    .tone = .dark,
    .colors = .init(.{
        .none = .{}, // No color.
        .background = hex("#100f0f"), // background
        .surface = hex("#1c1b1a"), // panel.background
        .raised = hex("#232221"), // secondary.background
        .border = hex("#282726"), // border
        .text = hex("#cecdc3"), // foreground
        .muted = hex("#878580"), // muted.foreground
        .accent = hex("#24837b"), // primary.background
        .focus = hex("#ad8301"), // ring
        .danger = hex("#af3029"), // base.red
        .success = hex("#66800b"), // base.green
        .warning = hex("#ad8301"), // base.yellow
        .selection = hex("#2b261a"), // list.active.background over surface
        .text_selection = hex("#6a5412"), // selection.background over input
        .diff_add = hex("#1e210e"), // success at 16% over code
        .diff_remove = hex("#291413"), // danger at 16% over code
        .hover = hex("#232221"), // secondary.hover.background
        .strong = hex("#cecdc3"), // editor.foreground
        .faint = hex("#575653"), // hidden
        .scrim = .{ .a = 0x80 }, // Half-black modal overlay.
        .input = hex("#100f0f"), // editor.background
        .bubble = hex("#1c1b1a"), // surface
        .code = hex("#100f0f"), // editor fill, same as input
        .tab_hover = hex("#232221"), // hover
        .border_focus = hex("#282726"), // input.border
        .faint_text = hex("#cecdc3"), // Same readable ink as strong.
        .off = hex("#282726"), // scrollbar.thumb.background
        .splitter = hex("#282726"), // border
        .pane_border = .{}, // No pane outline.
        .title_bar = .{},
        .tab_bar = .{},
        .tab_active = .{},
        .border_variant = .{},
        .tab_outline = .{},
        .clear = .{}, // Transparent override.
        .line_number = hex("#878580"),
        .line_number_active = hex("#24837b"),
        .line_active_bg = hex("#2b261a"),
        .danger_text = .{}, // themes.theme mixes it from muted and danger.
        .accent_text = .{}, // themes.follow_accent sets the three.
        .accent_ink = .{},
        .accent_active = .{},
        .tool = hex("#4385be"), // attribute info blue
    }),
    .code = themes.code_colors(.{
        .none = .{}, // Use the UI color token.
        .plain = hex("#878580"), // embedded
        .keyword = hex("#879a39"), // keyword
        .keyword_control = hex("#879a39"), // keyword
        .keyword_import = hex("#879a39"), // keyword
        .type = hex("#d0a215"), // type
        .function = hex("#da702c"), // function
        .constant = hex("#ce5d97"), // constant
        .constant_builtin = hex("#ce5d97"), // constant
        .string = hex("#3aa99f"), // string
        .string_escape = hex("#3aa99f"), // string.escape
        .number = hex("#8b7ec8"), // number
        .boolean = hex("#da702c"), // boolean
        .comment = hex("#575653"), // comment
        .punctuation = hex("#cecdc3"), // editor.foreground
        .punct_bracket = hex("#cecdc3"), // editor.foreground
        .variable_builtin = hex("#4385be"), // variable.special
        .property = hex("#da702c"), // property
        .attribute = hex("#4385be"), // attribute
    }),
};

pub const FLEXOKI_LIGHT: themes.Preset = .{
    .name = "Flexoki Light",
    .tone = .light,
    .colors = .init(.{
        .none = .{}, // No color.
        .background = hex("#fffcf0"), // background
        .surface = hex("#f2f0e5"), // muted.background
        .raised = hex("#f2f0e5"), // secondary.background
        .border = hex("#e6e4d9"), // border
        .text = hex("#100f0f"), // foreground
        .muted = hex("#6f6e69"), // muted.foreground
        .accent = hex("#3aa99f"), // primary.background
        .focus = hex("#d0a215"), // ring
        .danger = hex("#af3029"), // error
        .success = hex("#66800b"), // success
        .warning = hex("#ad8301"), // warning
        .selection = hex("#eee6cb"), // list.active.background over surface
        .text_selection = hex("#e9d28a"), // selection.background over input
        .diff_add = hex("#edeecf"), // created.background
        .diff_remove = hex("#ffe1d5"), // deleted.background
        .hover = hex("#e6e4d9"), // secondary.hover.background
        .strong = hex("#100f0f"), // editor.foreground
        .faint = hex("#b7b5ac"), // hidden
        .scrim = .{ .a = 0x80 }, // Half-black modal overlay.
        .input = hex("#fffcf0"), // editor.background
        .bubble = hex("#f2f0e5"), // surface
        .code = hex("#fffcf0"), // editor fill, same as input
        .tab_hover = hex("#e6e4d9"), // hover
        .border_focus = hex("#e6e4d9"), // input.border
        .faint_text = hex("#100f0f"), // Same readable ink as strong.
        .off = hex("#e6e4d9"), // scrollbar.thumb.background
        .splitter = hex("#e6e4d9"), // border
        .pane_border = .{}, // No pane outline.
        .title_bar = .{},
        .tab_bar = .{},
        .tab_active = .{},
        .border_variant = .{},
        .tab_outline = .{},
        .clear = .{}, // Transparent override.
        .line_number = hex("#6f6e69"),
        .line_number_active = hex("#3aa99f"),
        .line_active_bg = hex("#eee6cb"),
        .danger_text = .{}, // themes.theme mixes it from muted and danger.
        .accent_text = .{}, // themes.follow_accent sets the three.
        .accent_ink = .{},
        .accent_active = .{},
        .tool = hex("#205ea6"), // attribute info blue
    }),
    .code = themes.code_colors(.{
        .none = .{}, // Use the UI color token.
        .plain = hex("#5c6773"), // embedded
        .keyword = hex("#66800b"), // keyword
        .keyword_control = hex("#66800b"), // keyword
        .keyword_import = hex("#66800b"), // keyword
        .type = hex("#ad8301"), // type
        .function = hex("#bc5215"), // function
        .constant = hex("#f07171"), // constant
        .constant_builtin = hex("#f07171"), // constant
        .string = hex("#24837b"), // string
        .string_escape = hex("#24837b"), // string.escape
        .number = hex("#5e409d"), // number
        .boolean = hex("#bc5215"), // boolean
        .comment = hex("#b7b5ac"), // comment
        .punctuation = hex("#100f0f"), // editor.foreground
        .punct_bracket = hex("#100f0f"), // editor.foreground
        .variable_builtin = hex("#205ea6"), // variable.special
        .property = hex("#bc5215"), // property
        .attribute = hex("#205ea6"), // attribute
    }),
};
