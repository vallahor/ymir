//! Mellifluous, by Ramojus Lapinskas, from the gpui-kit data.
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

pub const MELLIFLUOUS_DARK: themes.Preset = .{
    .name = "Mellifluous Dark",
    .tone = .dark,
    .colors = .init(.{
        .none = .{}, // No color.
        .background = hex("#1a1a1a"), // background
        .surface = hex("#282c34"), // panel.background
        .raised = hex("#292929"), // secondary.background
        .border = hex("#444444"), // border
        .text = hex("#abb2bf"), // foreground
        .muted = hex("#828997"), // muted.foreground
        .accent = hex("#5a6599"), // primary.background
        .focus = hex("#5a6599"), // list.active.border
        .danger = hex("#e06c75"), // error
        .success = hex("#828040"), // success
        .warning = hex("#d19a66"), // warning
        .selection = hex("#2f3441"), // list.active.background over surface
        .text_selection = hex("#2c2f3e"), // list.active.border at 28% over input
        .diff_add = hex("#292929"), // created.background
        .diff_remove = hex("#1a1a1a"), // deleted.background
        .hover = hex("#292929"), // secondary.hover.background
        .strong = hex("#abb2bf"), // editor.foreground
        .faint = hex("#828997"), // hidden
        .scrim = .{ .a = 0x80 }, // Half-black modal overlay.
        .input = hex("#1a1a1a"), // editor.background
        .bubble = hex("#282c34"), // surface
        .code = hex("#1a1a1a"), // editor fill, same as input
        .tab_hover = hex("#292929"), // hover
        .border_focus = hex("#444444"), // input.border
        .faint_text = hex("#abb2bf"), // Same readable ink as strong.
        .off = hex("#444444"), // scrollbar.thumb.background
        .splitter = hex("#444444"), // border
        .pane_border = .{}, // No pane outline.
        .title_bar = .{},
        .tab_bar = .{},
        .tab_active = .{},
        .border_variant = .{},
        .tab_outline = .{},
        .clear = .{}, // Transparent override.
        .line_number = hex("#828997"),
        .line_number_active = hex("#5a6599"),
        .line_active_bg = hex("#2f3441"),
        .danger_text = .{}, // themes.theme mixes it from muted and danger.
        .accent_text = .{}, // themes.follow_accent sets the three.
        .accent_ink = .{},
        .accent_active = .{},
        .tool = hex("#d19a66"), // function amber
    }),
    .code = themes.code_colors(.{
        .none = .{}, // Use the UI color token.
        .plain = hex("#abb2bf"), // embedded
        .keyword = hex("#e06c75"), // keyword
        .keyword_control = hex("#e06c75"), // keyword
        .keyword_import = hex("#e06c75"), // keyword
        .type = hex("#929292"), // type
        .function = hex("#d19a66"), // function
        .constant = hex("#d19a66"), // constant
        .constant_builtin = hex("#d19a66"), // constant
        .string = hex("#828040"), // string
        .string_escape = hex("#828040"), // string.escape
        .number = hex("#e06c75"), // number
        .boolean = hex("#d19a66"), // boolean
        .comment = hex("#828997"), // comment
        .punctuation = hex("#abb2bf"), // editor.foreground
        .punct_bracket = hex("#abb2bf"), // editor.foreground
        .variable_builtin = hex("#e06c75"), // variable.special
        .property = hex("#abb2bf"), // property
        .attribute = hex("#929292"), // attribute
    }),
};

pub const MELLIFLUOUS_LIGHT: themes.Preset = .{
    .name = "Mellifluous Light",
    .tone = .light,
    .colors = .init(.{
        .none = .{}, // No color.
        .background = hex("#e7e7e7"), // background
        .surface = hex("#fafafa"), // panel.background
        .raised = hex("#d0d0d0"), // secondary.background
        .border = hex("#cacaca"), // border
        .text = hex("#383a42"), // foreground
        .muted = hex("#6f7480"), // #828997 darkened for 3.0:1 on surfaces.
        .accent = hex("#5a6599"), // primary.background
        .focus = hex("#5a6599"), // list.active.border
        .danger = hex("#e06c75"), // error
        .success = hex("#828040"), // success
        .warning = hex("#cbaa89"), // warning
        .selection = hex("#efeff3"), // list.active.background over surface
        .text_selection = hex("#c0c3d1"), // list.active.border at 28% over input
        .diff_add = hex("#d7d7cc"), // success at 16% over code
        .diff_remove = hex("#e6d3d5"), // danger at 16% over code
        .hover = hex("#d5d5d5"), // list.hover.background
        .strong = hex("#383a42"), // editor.foreground
        .faint = hex("#727272"), // hidden
        .scrim = .{ .a = 0x80 }, // Half-black modal overlay.
        .input = hex("#e7e7e7"), // editor.background
        .bubble = hex("#fafafa"), // surface
        .code = hex("#e7e7e7"), // editor fill, same as input
        .tab_hover = hex("#d5d5d5"), // hover
        .border_focus = hex("#5a6599"), // focus
        .faint_text = hex("#383a42"), // Same readable ink as strong.
        .off = hex("#c0c0c0"), // scrollbar.thumb.background
        .splitter = hex("#cacaca"), // border
        .pane_border = .{}, // No pane outline.
        .title_bar = .{},
        .tab_bar = .{},
        .tab_active = .{},
        .border_variant = .{},
        .tab_outline = .{},
        .clear = .{}, // Transparent override.
        .line_number = hex("#6f7480"),
        .line_number_active = hex("#5a6599"),
        .line_active_bg = hex("#efeff3"),
        .danger_text = .{}, // themes.theme mixes it from muted and danger.
        .accent_text = .{}, // themes.follow_accent sets the three.
        .accent_ink = .{},
        .accent_active = .{},
        .tool = hex("#5a6599"), // accent indigo
    }),
    .code = themes.code_colors(.{
        .none = .{}, // Use the UI color token.
        .plain = hex("#383a42"), // embedded
        .keyword = hex("#e06c75"), // keyword
        .keyword_control = hex("#e06c75"), // keyword
        .keyword_import = hex("#e06c75"), // keyword
        .type = hex("#727272"), // type
        .function = hex("#cbaa89"), // function
        .constant = hex("#cbaa89"), // constant
        .constant_builtin = hex("#cbaa89"), // constant
        .string = hex("#828040"), // string
        .string_escape = hex("#828040"), // string.escape
        .number = hex("#e06c75"), // number
        .boolean = hex("#cbaa89"), // boolean
        .comment = hex("#a0a0a0"), // comment
        .punctuation = hex("#383a42"), // editor.foreground
        .punct_bracket = hex("#383a42"), // editor.foreground
        .variable_builtin = hex("#e06c75"), // variable.special
        .property = hex("#383a42"), // property
        .attribute = hex("#727272"), // attribute
    }),
};
