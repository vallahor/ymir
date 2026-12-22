//! Molokai, by Tomas Restrepo, from the gpui-kit data.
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

pub const MOLOKAI_DARK: themes.Preset = .{
    .name = "Molokai Dark",
    .tone = .dark,
    .colors = .init(.{
        .none = .{}, // No color.
        .background = hex("#1b1d1e"), // background
        .surface = hex("#1b1d1e"), // panel.background
        .raised = hex("#292c2e"), // secondary.background
        .border = hex("#393939"), // border
        .text = hex("#f8f8f2"), // foreground
        .muted = hex("#75746f"), // #5b5a54 lightened for 3.0:1 on surfaces.
        .accent = hex("#dc1860"), // primary.background
        .focus = hex("#91224b"), // list.active.border over surface
        .danger = hex("#dc1860"), // base.red
        .success = hex("#82cc0a"), // base.green
        .warning = hex("#807607"), // base.yellow
        .selection = hex("#2a1e24"), // list.active.background over surface
        .text_selection = hex("#290a15"), // list.active.border over surface at 28% over input
        .diff_add = hex("#0c4619"), // created.background
        .diff_remove = hex("#46190c"), // deleted.background
        .hover = hex("#282b2c"), // secondary.hover.background over surface
        .strong = hex("#dddddd"), // editor.foreground
        .faint = hex("#9e9e9e"), // hidden
        .scrim = .{ .a = 0x80 }, // Half-black modal overlay.
        .input = hex("#000000"), // editor.background
        .bubble = hex("#1b1d1e"), // surface
        .code = hex("#000000"), // editor fill, same as input
        .tab_hover = hex("#282b2c"), // hover
        .border_focus = hex("#3b3b3b"), // input.border
        .faint_text = hex("#dddddd"), // Same readable ink as strong.
        .off = hex("#4b4b4b"), // scrollbar.thumb.background
        .splitter = hex("#393939"), // border
        .pane_border = .{}, // No pane outline.
        .title_bar = .{},
        .tab_bar = .{},
        .tab_active = .{},
        .border_variant = .{},
        .tab_outline = .{},
        .clear = .{}, // Transparent override.
        .line_number = hex("#75746f"),
        .line_number_active = hex("#dc1860"),
        .line_active_bg = hex("#2a1e24"),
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

pub const MOLOKAI_LIGHT: themes.Preset = .{
    .name = "Molokai Light",
    .tone = .light,
    .colors = .init(.{
        .none = .{}, // No color.
        .background = hex("#fefaf9"), // background
        .surface = hex("#fefaf9"), // panel.background
        .raised = hex("#e4deda"), // secondary.background
        .border = hex("#e4deda"), // border
        .text = hex("#0a0a0a"), // foreground
        .muted = hex("#767676"), // muted.foreground
        .accent = hex("#e14774"), // primary.background
        .focus = hex("#a0a0ab"), // ring
        .danger = hex("#e14775"), // error
        .success = hex("#269d69"), // success
        .warning = hex("#cc7a0a"), // warning
        .selection = hex("#fceef0"), // list.active.background over surface
        .text_selection = hex("#f9d9e0"), // list.active.border over surface at 28% over input
        .diff_add = hex("#dbebe2"), // success at 16% over code
        .diff_remove = hex("#f9dde4"), // danger at 16% over code
        .hover = hex("#eee9e6"), // secondary.hover.background over surface
        .strong = hex("#0a0a0a"), // editor.foreground
        .faint = hex("#767676"), // hidden
        .scrim = .{ .a = 0x80 }, // Half-black modal overlay.
        .input = hex("#fefaf9"), // editor.background
        .bubble = hex("#fefaf9"), // surface
        .code = hex("#f1ecea"), // Halfway from the panel fill to its border.
        .tab_hover = hex("#eee9e6"), // hover
        .border_focus = hex("#e4deda"), // input.border
        .faint_text = hex("#0a0a0a"), // Same readable ink as strong.
        .off = hex("#adadb0"), // scrollbar.thumb.background
        .splitter = hex("#e4deda"), // border
        .pane_border = .{}, // No pane outline.
        .title_bar = .{},
        .tab_bar = .{},
        .tab_active = .{},
        .border_variant = .{},
        .tab_outline = .{},
        .clear = .{}, // Transparent override.
        .line_number = hex("#767676"),
        .line_number_active = hex("#e14774"),
        .line_active_bg = hex("#fceef0"),
        .danger_text = .{}, // themes.theme mixes it from muted and danger.
        .accent_text = .{}, // themes.follow_accent sets the three.
        .accent_ink = .{},
        .accent_active = .{},
        .tool = hex("#7058be"), // constant violet
    }),
    .code = themes.code_colors(.{
        .none = .{}, // Use the UI color token.
        .plain = hex("#1c8ca8"), // embedded
        .keyword = hex("#e14775"), // keyword
        .keyword_control = hex("#e14775"), // keyword
        .keyword_import = hex("#e14775"), // keyword
        .type = hex("#1c8ca8"), // type
        .function = hex("#e14775"), // function
        .constant = hex("#7058be"), // constant
        .constant_builtin = hex("#7058be"), // constant
        .string = hex("#269d69"), // string
        .string_escape = hex("#7058be"), // string.escape
        .number = hex("#cc7a0a"), // number
        .boolean = hex("#cc7a0a"), // boolean
        .comment = hex("#767676"), // comment
        .punctuation = hex("#0a0a0a"), // editor.foreground
        .punct_bracket = hex("#0a0a0a"), // editor.foreground
        .variable_builtin = hex("#e14775"), // variable.special
        .property = hex("#7058be"), // property
        .attribute = hex("#e14775"), // attribute
    }),
};
