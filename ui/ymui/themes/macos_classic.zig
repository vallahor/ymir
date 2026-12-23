//! macOS Classic, by huacnlee, from the gpui-kit data.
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

pub const MACOS_CLASSIC_DARK: themes.Preset = .{
    .name = "macOS Classic Dark",
    .tone = .dark,
    .colors = .init(.{
        .none = .{}, // No color.
        .background = hex("#131313"), // background
        .surface = hex("#202020"), // muted.background
        .raised = hex("#353535"), // secondary.background
        .border = hex("#303030"), // border
        .text = hex("#dedede"), // foreground
        .muted = hex("#9d9d9d"), // muted.foreground
        .accent = hex("#077cfd"), // primary.background
        .focus = hex("#077cfd"), // ring
        .danger = hex("#ff5257"), // base.red
        .success = hex("#30d158"), // base.green
        .warning = hex("#ffc600"), // base.yellow
        .selection = hex("#1d252f"), // list.active.background over surface
        .text_selection = hex("#3f638b"), // selection.background
        .diff_add = hex("#0c4619"), // created.background
        .diff_remove = hex("#46190c"), // deleted.background
        .hover = hex("#2d2d2d"), // secondary.hover.background over surface
        .strong = hex("#caccca"), // editor.foreground
        .faint = hex("#9e9e9e"), // hidden
        .scrim = .{ .a = 0x80 }, // Half-black modal overlay.
        .input = hex("#131313"), // editor.background
        .bubble = hex("#202020"), // surface
        .code = hex("#131313"), // editor fill, same as input
        .tab_hover = hex("#2d2d2d"), // hover
        .border_focus = hex("#077cfd"), // focus
        .faint_text = hex("#caccca"), // Same readable ink as strong.
        .off = hex("#393939"), // switch.background
        .splitter = hex("#303030"), // border
        .pane_border = .{}, // No pane outline.
        .title_bar = .{},
        .tab_bar = .{},
        .tab_active = .{},
        .border_variant = .{},
        .tab_outline = hex("#303030"), // border: the notebook tab outline is on
        .clear = .{}, // Transparent override.
        .line_number = hex("#9d9d9d"),
        .line_number_active = hex("#077cfd"),
        .line_active_bg = hex("#1d252f"),
        .danger_text = .{}, // themes.theme mixes it from muted and danger.
        .accent_text = .{}, // themes.follow_accent sets the three.
        .accent_ink = .{},
        .accent_active = .{},
        .tool = hex("#7faef9"), // attribute sky blue
    }),
    .code = themes.code_colors(.{
        .none = .{}, // Use the UI color token.
        .plain = hex("#caccca"), // embedded
        .keyword = hex("#87b1f6"), // keyword
        .keyword_control = hex("#87b1f6"), // keyword
        .keyword_import = hex("#87b1f6"), // keyword
        .type = hex("#cba6f7"), // type
        .function = hex("#b3c5f3"), // function
        .constant = hex("#cc9e00"), // constant
        .constant_builtin = hex("#cc9e00"), // constant
        .string = hex("#a3e09f"), // string
        .string_escape = hex("#68dc7c"), // string.escape
        .number = hex("#cc9e00"), // number
        .boolean = hex("#cc9e00"), // boolean
        .comment = hex("#9d9d9d"), // comment
        .punctuation = hex("#caccca"), // editor.foreground
        .punct_bracket = hex("#caccca"), // editor.foreground
        .variable_builtin = hex("#419cff"), // variable.special
        .property = hex("#bcc4e0"), // property
        .attribute = hex("#7faef9"), // attribute
    }),
};

pub const MACOS_CLASSIC_LIGHT: themes.Preset = .{
    .name = "macOS Classic Light",
    .tone = .light,
    .colors = .init(.{
        .none = .{}, // No color.
        .background = hex("#f9f9f9"), // background
        .surface = hex("#eaeaea"), // muted.background
        .raised = hex("#e0e0e0"), // secondary.background
        .border = hex("#d2d2d2"), // border
        .text = hex("#000000"), // foreground
        .muted = hex("#707070"), // muted.foreground
        .accent = hex("#0060de"), // primary.background
        .focus = hex("#0060de"), // ring
        .danger = hex("#d21f07"), // base.red
        .success = hex("#319a00"), // base.green
        .warning = hex("#b59a00"), // warning
        .selection = hex("#d7dfe9"), // list.active.background over surface
        .text_selection = hex("#b8d2f6"), // list.active.border at 28% over input
        .diff_add = hex("#deefd6"), // success at 16% over code
        .diff_remove = hex("#f8dbd7"), // danger at 16% over code
        .hover = hex("#e7e7e7"), // list.hover.background
        .strong = hex("#000000"), // editor.foreground
        .faint = hex("#6d6d6d"), // hidden
        .scrim = .{ .a = 0x80 }, // Half-black modal overlay.
        .input = hex("#ffffff"), // editor.background
        .bubble = hex("#eaeaea"), // surface
        .code = hex("#ffffff"), // editor fill, same as input
        .tab_hover = hex("#e7e7e7"), // hover
        .border_focus = hex("#0060de"), // focus
        .faint_text = hex("#000000"), // Same readable ink as strong.
        .off = hex("#c8c8c8"), // scrollbar.thumb.background
        .splitter = hex("#d2d2d2"), // border
        .pane_border = .{}, // No pane outline.
        .title_bar = .{},
        .tab_bar = .{},
        .tab_active = .{},
        .border_variant = .{},
        .tab_outline = .{},
        .clear = .{}, // Transparent override.
        .line_number = hex("#707070"),
        .line_number_active = hex("#0060de"),
        .line_active_bg = hex("#d7dfe9"),
        .danger_text = .{}, // themes.theme mixes it from muted and danger.
        .accent_text = .{}, // themes.follow_accent sets the three.
        .accent_ink = .{},
        .accent_active = .{},
        .tool = hex("#6f42c1"), // type purple
    }),
    .code = themes.code_colors(.{
        .none = .{}, // Use the UI color token.
        .plain = hex("#333333"), // variable
        .keyword = hex("#0433ff"), // keyword
        .keyword_control = hex("#0433ff"), // keyword
        .keyword_import = hex("#0433ff"), // keyword
        .type = hex("#6f42c1"), // type
        .function = hex("#0000a2"), // function
        .constant = hex("#c5060b"), // constant
        .constant_builtin = hex("#c5060b"), // constant
        .string = hex("#036a07"), // string
        .string_escape = hex("#036a07"), // string.escape
        .number = hex("#0433ff"), // number
        .boolean = hex("#c5060b"), // boolean
        .comment = hex("#007fff"), // comment
        .punctuation = hex("#000000"), // editor.foreground
        .punct_bracket = hex("#000000"), // editor.foreground
        .variable_builtin = hex("#c5060b"), // variable.special
        .property = hex("#333333"), // property
        .attribute = hex("#957931"), // attribute
    }),
};
