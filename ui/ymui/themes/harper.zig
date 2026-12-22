//! Harper, by iTerm2-Color-Schemes, from the gpui-kit data.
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
//! The adapted palette values in this file are licensed under CC BY-SA 4.0.

const themes = @import("../themes.zig");
const hex = themes.hex;

pub const HARPER: themes.Preset = .{
    .name = "Harper",
    .tone = .dark,
    .colors = .init(.{
        .none = .{}, // No color.
        .background = hex("#010101"), // background
        .surface = hex("#003a5b"), // panel.background
        .raised = hex("#1b1b1b"), // secondary.background
        .border = hex("#333333"), // border
        .text = hex("#a8a49d"), // foreground
        .muted = hex("#837f7b"), // #726e69 lightened for 3.0:1 on surfaces.
        .accent = hex("#b196c6"), // primary.background
        .focus = hex("#6a719b"), // list.active.border over surface
        .danger = hex("#ff5874"), // error
        .success = hex("#489e48"), // success
        .warning = hex("#f8b63f"), // warning
        .selection = hex("#184669"), // list.active.background over surface
        .text_selection = hex("#1e202c"), // list.active.border over surface at 28% over input
        .diff_add = hex("#0c1a0c"), // success at 16% over code
        .diff_remove = hex("#2a0f13"), // danger at 16% over code
        .hover = hex("#152c39"), // secondary.hover.background over surface
        .strong = hex("#a8a49d"), // editor.foreground
        .faint = hex("#726e69"), // hidden
        .scrim = .{ .a = 0x80 }, // Half-black modal overlay.
        .input = hex("#010101"), // editor.background
        .bubble = hex("#003a5b"), // surface
        .code = hex("#010101"), // editor fill, same as input
        .tab_hover = hex("#152c39"), // hover
        .border_focus = hex("#333333"), // input.border
        .faint_text = hex("#a8a49d"), // Same readable ink as strong.
        .off = hex("#726e69"), // scrollbar.thumb.background
        .splitter = hex("#333333"), // border
        .pane_border = .{}, // No pane outline.
        .title_bar = .{},
        .tab_bar = .{},
        .tab_active = .{},
        .border_variant = .{},
        .tab_outline = .{},
        .clear = .{}, // Transparent override.
        .line_number = hex("#837f7b"),
        .line_number_active = hex("#b196c6"),
        .line_active_bg = hex("#184669"),
        .danger_text = .{}, // themes.theme mixes it from muted and danger.
        .accent_text = .{}, // themes.follow_accent sets the three.
        .accent_ink = .{},
        .accent_active = .{},
        .tool = hex("#f8b63f"), // function gold
    }),
    .code = themes.code_colors(.{
        .none = .{}, // Use the UI color token.
        .plain = hex("#a8a49d"), // embedded
        .keyword = hex("#ff5874"), // keyword
        .keyword_control = hex("#ff5874"), // keyword
        .keyword_import = hex("#ff5874"), // keyword
        .type = hex("#b296c6"), // type
        .function = hex("#f8b63f"), // function
        .constant = hex("#f8b63f"), // constant
        .constant_builtin = hex("#f8b63f"), // constant
        .string = hex("#489e48"), // string
        .string_escape = hex("#489e48"), // string.escape
        .number = hex("#ff5874"), // number
        .boolean = hex("#f8b63f"), // boolean
        .comment = hex("#726e69"), // comment
        .punctuation = hex("#a8a49d"), // editor.foreground
        .punct_bracket = hex("#a8a49d"), // editor.foreground
        .variable_builtin = hex("#ff5874"), // variable.special
        .property = hex("#a8a49d"), // property
        .attribute = hex("#b296c6"), // attribute
    }),
};
