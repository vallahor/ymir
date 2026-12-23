//! Hybrid, by Andrew Wong, from the gpui-kit data.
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

pub const HYBRID_DARK: themes.Preset = .{
    .name = "Hybrid Dark",
    .tone = .dark,
    .colors = .init(.{
        .none = .{}, // No color.
        .background = hex("#1d1f21"), // background
        .surface = hex("#1d1f21"), // panel.background
        .raised = hex("#303336"), // secondary.background
        .border = hex("#34373c"), // border
        .text = hex("#e8e8e8"), // foreground
        .muted = hex("#878787"), // muted.foreground
        .accent = hex("#15678a"), // primary.background
        .focus = hex("#15678a"), // list.active.border
        .danger = hex("#8a1515"), // base.red
        .success = hex("#7c8a15"), // base.green
        .warning = hex("#8a7c15"), // base.yellow
        .selection = hex("#1c2428"), // list.active.background over surface
        .text_selection = hex("#061d27"), // list.active.border at 28% over input
        .diff_add = hex("#0c4619"), // created.background
        .diff_remove = hex("#46190c"), // deleted.background
        .hover = hex("#373b3e"), // secondary.hover.background
        .strong = hex("#dddddd"), // editor.foreground
        .faint = hex("#9e9e9e"), // hidden
        .scrim = .{ .a = 0x80 }, // Half-black modal overlay.
        .input = hex("#000000"), // editor.background
        .bubble = hex("#1d1f21"), // surface
        .code = hex("#000000"), // editor fill, same as input
        .tab_hover = hex("#373b3e"), // hover
        .border_focus = hex("#34373c"), // input.border
        .faint_text = hex("#dddddd"), // Same readable ink as strong.
        .off = hex("#5f5f5f"), // scrollbar.thumb.background
        .splitter = hex("#34373c"), // border
        .pane_border = .{}, // No pane outline.
        .title_bar = .{},
        .tab_bar = .{},
        .tab_active = .{},
        .border_variant = .{},
        .tab_outline = .{},
        .clear = .{}, // Transparent override.
        .line_number = hex("#878787"),
        .line_number_active = hex("#15678a"),
        .line_active_bg = hex("#1c2428"),
        .danger_text = .{}, // themes.theme mixes it from muted and danger.
        .accent_text = .{}, // themes.follow_accent sets the three.
        .accent_ink = .{},
        .accent_active = .{},
        .tool = hex("#be9a52"), // attribute gold
    }),
    .code = themes.code_colors(.{
        .none = .{}, // Use the UI color token.
        .plain = hex("#caccca"), // embedded
        .keyword = hex("#e19773"), // keyword
        .keyword_control = hex("#e19773"), // keyword
        .keyword_import = hex("#e19773"), // keyword
        .type = hex("#a86d3b"), // type
        .function = hex("#e1d797"), // function
        .constant = hex("#e1d797"), // constant
        .constant_builtin = hex("#e1d797"), // constant
        .string = hex("#76ba53"), // string
        .string_escape = hex("#76ba53"), // string.escape
        .number = hex("#e19773"), // number
        .boolean = hex("#e1d797"), // boolean
        .comment = hex("#9e9e9e"), // comment
        .punctuation = hex("#dddddd"), // editor.foreground
        .punct_bracket = hex("#dddddd"), // editor.foreground
        .variable_builtin = hex("#e19773"), // variable.special
        .property = hex("#caccca"), // property
        .attribute = hex("#be9a52"), // attribute
    }),
};

pub const HYBRID_LIGHT: themes.Preset = .{
    .name = "Hybrid Light",
    .tone = .light,
    .colors = .init(.{
        .none = .{}, // No color.
        .background = hex("#e4e4e4"), // background
        .surface = hex("#d7d7d7"), // muted.background
        .raised = hex("#d0d0d0"), // secondary.background
        .border = hex("#cacaca"), // border
        .text = hex("#1c1c1c"), // foreground
        .muted = hex("#5f5f5f"), // muted.foreground
        .accent = hex("#005f87"), // primary.background
        .focus = hex("#79792c"), // list.active.border
        .danger = hex("#ff5f5f"), // error
        .success = hex("#005f00"), // success
        .warning = hex("#948000"), // warning
        .selection = hex("#cbcbc2"), // list.active.background over surface
        .text_selection = hex("#c6c6b0"), // list.active.border at 28% over input
        .diff_add = hex("#c0cfc0"), // success at 16% over code
        .diff_remove = hex("#e8cfcf"), // danger at 16% over code
        .hover = hex("#d5d5d5"), // list.hover.background
        .strong = hex("#1c1c1c"), // editor.foreground
        .faint = hex("#9e9e9e"), // hidden
        .scrim = .{ .a = 0x80 }, // Half-black modal overlay.
        .input = hex("#e4e4e4"), // editor.background
        .bubble = hex("#d7d7d7"), // surface
        .code = hex("#e4e4e4"), // editor fill, same as input
        .tab_hover = hex("#d5d5d5"), // hover
        .border_focus = hex("#cacaca"), // input.border
        .faint_text = hex("#1c1c1c"), // Same readable ink as strong.
        .off = hex("#8f8f8f"), // scrollbar.thumb.background
        .splitter = hex("#cacaca"), // border
        .pane_border = .{}, // No pane outline.
        .title_bar = .{},
        .tab_bar = .{},
        .tab_active = .{},
        .border_variant = .{},
        .tab_outline = .{},
        .clear = .{}, // Transparent override.
        .line_number = hex("#5f5f5f"),
        .line_number_active = hex("#005f87"),
        .line_active_bg = hex("#cbcbc2"),
        .danger_text = .{}, // themes.theme mixes it from muted and danger.
        .accent_text = .{}, // themes.follow_accent sets the three.
        .accent_ink = .{},
        .accent_active = .{},
        .tool = hex("#5f1c51"), // keyword/type plum
    }),
    .code = themes.code_colors(.{
        .none = .{}, // Use the UI color token.
        .plain = hex("#1c1c1c"), // embedded
        .keyword = hex("#5f1c51"), // keyword
        .keyword_control = hex("#5f1c51"), // keyword
        .keyword_import = hex("#5f1c51"), // keyword
        .type = hex("#5f1c51"), // type
        .function = hex("#005f87"), // function
        .constant = hex("#005f87"), // constant
        .constant_builtin = hex("#005f87"), // constant
        .string = hex("#005f00"), // string
        .string_escape = hex("#005f00"), // string.escape
        .number = hex("#005f00"), // number
        .boolean = hex("#005f00"), // boolean
        .comment = hex("#5f5f5f"), // comment
        .punctuation = hex("#1c1c1c"), // editor.foreground
        .punct_bracket = hex("#1c1c1c"), // editor.foreground
        .variable_builtin = hex("#5f1c51"), // variable.special
        .property = hex("#1c1c1c"), // property
        .attribute = hex("#948000"), // attribute
    }),
};
