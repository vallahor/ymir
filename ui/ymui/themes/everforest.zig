//! Everforest, by sainnhe, from the gpui-kit data.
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

pub const EVERFOREST_LIGHT: themes.Preset = .{
    .name = "Everforest Light",
    .tone = .light,
    .colors = .init(.{
        .none = .{}, // No color.
        .background = hex("#fefcee"), // background
        .surface = hex("#f1f0e2"), // muted.background
        .raised = hex("#eeeada"), // secondary.background
        .border = hex("#e7e5d4"), // border
        .text = hex("#5d6b73"), // #5f6d75 darkened for 4.5:1 on surfaces.
        .muted = hex("#828689"), // #959a9d darkened for 3.0:1 on surfaces.
        .accent = hex("#e69875"), // primary.background
        .focus = hex("#a7c080"), // list.active.border
        .danger = hex("#e67e80"), // error
        .success = hex("#a7c080"), // success
        .warning = hex("#dbbc7f"), // warning
        .selection = hex("#e6e9d4"), // list.active.background over surface
        .text_selection = hex("#e6ebcf"), // list.active.border at 28% over input
        .diff_add = hex("#f0f2dc"), // success at 16% over code
        .diff_remove = hex("#fae8dc"), // danger at 16% over code
        .hover = hex("#eeeada"), // raised
        .strong = hex("#5d6b73"), // text; editor foreground falls below 4.5:1
        .faint = hex("#959a9d"), // hidden
        .scrim = .{ .a = 0x80 }, // Half-black modal overlay.
        .input = hex("#fefcee"), // editor.background
        .bubble = hex("#f1f0e2"), // surface
        .code = hex("#fefcee"), // editor fill, same as input
        .tab_hover = hex("#eeeada"), // hover
        .border_focus = hex("#e7e5d4"), // input.border
        .faint_text = hex("#5d6b73"), // Same readable ink as strong.
        .off = hex("#d7d5c4"), // scrollbar.thumb.background
        .splitter = hex("#e7e5d4"), // border
        .pane_border = .{}, // No pane outline.
        .title_bar = .{},
        .tab_bar = .{},
        .tab_active = .{},
        .border_variant = .{},
        .tab_outline = .{},
        .clear = .{}, // Transparent override.
        .line_number = hex("#828689"),
        .line_number_active = hex("#e69875"),
        .line_active_bg = hex("#e6e9d4"),
        .danger_text = .{}, // themes.theme mixes it from muted and danger.
        .accent_text = .{}, // themes.follow_accent sets the three.
        .accent_ink = .{},
        .accent_active = .{},
        .tool = hex("#5f6d75"), // embedded slate-blue
    }),
    .code = themes.code_colors(.{
        .none = .{}, // Use the UI color token.
        .plain = hex("#5f6d75"), // embedded
        .keyword = hex("#e67e80"), // keyword
        .keyword_control = hex("#e67e80"), // keyword
        .keyword_import = hex("#e67e80"), // keyword
        .type = hex("#7fbbb3"), // type
        .function = hex("#a7c080"), // function
        .constant = hex("#e69875"), // constant
        .constant_builtin = hex("#e69875"), // constant
        .string = hex("#a7c080"), // string
        .string_escape = hex("#a7c080"), // string.escape
        .number = hex("#e69875"), // number
        .boolean = hex("#e69875"), // boolean
        .comment = hex("#959a9d"), // comment
        .punctuation = hex("#5f6d75"), // editor.foreground
        .punct_bracket = hex("#5f6d75"), // editor.foreground
        .variable_builtin = hex("#e67e80"), // variable.special
        .property = hex("#5f6d75"), // property
        .attribute = hex("#dbbc7f"), // attribute
    }),
};
