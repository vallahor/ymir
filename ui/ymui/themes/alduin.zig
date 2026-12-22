//! Alduin, by AlessandroYorba, from the gpui-kit data.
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

pub const ALDUIN: themes.Preset = .{
    .name = "Alduin",
    .tone = .dark,
    .colors = .init(.{
        .none = .{}, // No color.
        .background = hex("#1c1c1c"), // background
        .surface = hex("#282828"), // panel.background
        .raised = hex("#282828"), // secondary.background
        .border = hex("#3a3a3a"), // border
        .text = hex("#9e9e9e"), // foreground
        .muted = hex("#878787"), // muted.foreground
        .accent = hex("#458588"), // primary.background
        .focus = hex("#9e9e9e"), // ring
        .danger = hex("#8b5f61"), // error
        .success = hex("#7a875f"), // base.green
        .warning = hex("#9d906c"), // base.yellow
        .selection = hex("#262626"), // list.active.background
        .text_selection = hex("#2c2c2c"), // list.active.border at 28% over input
        .diff_add = hex("#14160f"), // success at 16% over code
        .diff_remove = hex("#160f10"), // danger at 16% over code
        .hover = hex("#302e2d"), // secondary.hover.background over surface
        .strong = hex("#dddddd"), // editor.foreground
        .faint = hex("#9e9e9e"), // hidden
        .scrim = .{ .a = 0x80 }, // Half-black modal overlay.
        .input = hex("#000000"), // editor.background
        .bubble = hex("#282828"), // surface
        .code = hex("#000000"), // editor fill, same as input
        .tab_hover = hex("#302e2d"), // hover
        .border_focus = hex("#504945"), // input.border
        .faint_text = hex("#dddddd"), // Same readable ink as strong.
        .off = hex("#504945"), // scrollbar.thumb.background
        .splitter = hex("#3a3a3a"), // border
        .pane_border = .{}, // No pane outline.
        .title_bar = .{},
        .tab_bar = .{},
        .tab_active = .{},
        .border_variant = .{},
        .tab_outline = .{},
        .clear = .{}, // Transparent override.
        .line_number = hex("#878787"),
        .line_number_active = hex("#458588"),
        .line_active_bg = hex("#262626"),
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
