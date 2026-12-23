//! Asciinema, by asciinema.org, from the gpui-kit data.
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

pub const ASCIINEMA: themes.Preset = .{
    .name = "Asciinema",
    .tone = .dark,
    .colors = .init(.{
        .none = .{}, // No color.
        .background = hex("#121314"), // background
        .surface = hex("#181919"), // panel.background
        .raised = hex("#181919"), // secondary.background
        .border = hex("#303030"), // border
        .text = hex("#cccccc"), // foreground
        .muted = hex("#6d6d6d"), // muted.foreground
        .accent = hex("#26b0d7"), // primary.background
        .focus = hex("#5d5d5d"), // ring
        .danger = hex("#dd3c69"), // error
        .success = hex("#4ebf22"), // base.green
        .warning = hex("#ddaf3c"), // base.yellow
        .selection = hex("#1b272b"), // Add accent to separate active fill from hover and focus.
        .text_selection = hex("#464748"), // list.active.border at 28% over input
        .diff_add = hex("#1c2f16"), // success at 16% over code
        .diff_remove = hex("#321a22"), // danger at 16% over code
        .hover = hex("#1c1d1d"), // secondary.hover.background over surface
        .strong = hex("#cccccc"), // editor.foreground
        .faint = hex("#6d6d6d"), // hidden
        .scrim = .{ .a = 0x80 }, // Half-black modal overlay.
        .input = hex("#121314"), // editor.background
        .bubble = hex("#181919"), // surface
        .code = hex("#121314"), // editor fill, same as input
        .tab_hover = hex("#1c1d1d"), // hover
        .border_focus = hex("#3a3a3a"), // input.border
        .faint_text = hex("#cccccc"), // Same readable ink as strong.
        .off = hex("#2a2a2a"), // scrollbar.thumb.background
        .splitter = hex("#303030"), // border
        .pane_border = .{}, // No pane outline.
        .title_bar = .{},
        .tab_bar = .{},
        .tab_active = .{},
        .border_variant = .{},
        .tab_outline = .{},
        .clear = .{}, // Transparent override.
        .line_number = hex("#6d6d6d"),
        .line_number_active = hex("#26b0d7"),
        .line_active_bg = hex("#1b272b"),
        .danger_text = .{}, // themes.theme mixes it from muted and danger.
        .accent_text = .{}, // themes.follow_accent sets the three.
        .accent_ink = .{},
        .accent_active = .{},
        .tool = hex("#54e1b9"), // function mint-teal
    }),
    .code = themes.code_colors(.{
        .none = .{}, // Use the UI color token.
        .plain = hex("#cccccc"), // embedded
        .keyword = hex("#dd3c69"), // keyword
        .keyword_control = hex("#dd3c69"), // keyword
        .keyword_import = hex("#dd3c69"), // keyword
        .type = hex("#26b0d7"), // type
        .function = hex("#54e1b9"), // function
        .constant = hex("#b954e1"), // constant
        .constant_builtin = hex("#b954e1"), // constant
        .string = hex("#4ebf22"), // string
        .string_escape = hex("#54e1b9"), // string.escape
        .number = hex("#b954e1"), // number
        .boolean = hex("#b954e1"), // boolean
        .comment = hex("#5d5d5d"), // comment
        .punctuation = hex("#cccccc"), // editor.foreground
        .punct_bracket = hex("#cccccc"), // editor.foreground
        .variable_builtin = hex("#dd3c69"), // variable.special
        .property = hex("#cccccc"), // property
        .attribute = hex("#ddaf3c"), // attribute
    }),
};
