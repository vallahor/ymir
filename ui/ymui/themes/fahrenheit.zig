//! Fahrenheit, by iTerm2-Color-Schemes, from the gpui-kit data.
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

pub const FAHRENHEIT: themes.Preset = .{
    .name = "Fahrenheit",
    .tone = .dark,
    .colors = .init(.{
        .none = .{}, // No color.
        .background = hex("#000000"), // background
        .surface = hex("#1e1e1e"), // panel.background
        .raised = hex("#202020"), // secondary.background
        .border = hex("#252525"), // border
        .text = hex("#ffffce"), // foreground
        .muted = hex("#828282"), // muted.foreground
        .accent = hex("#720202"), // primary.background
        .focus = hex("#570101"), // ring
        .danger = hex("#723202"), // base.red
        .success = hex("#027225"), // base.green
        .warning = hex("#726302"), // base.yellow
        .selection = hex("#291a1a"), // list.active.background over surface
        .text_selection = hex("#200101"), // list.active.border at 28% over input
        .diff_add = hex("#001206"), // success at 16% over code
        .diff_remove = hex("#120800"), // danger at 16% over code
        .hover = hex("#111111"), // list.hover.background
        .strong = hex("#ffffce"), // editor.foreground
        .faint = hex("#828282"), // editor.line_number
        .scrim = .{ .a = 0x80 }, // Half-black modal overlay.
        .input = hex("#000000"), // editor.background
        .bubble = hex("#1e1e1e"), // surface
        .code = hex("#000000"), // editor fill, same as input
        .tab_hover = hex("#111111"), // hover
        .border_focus = hex("#252525"), // input.border
        .faint_text = hex("#ffffce"), // Same readable ink as strong.
        .off = hex("#3e3e3e"), // scrollbar.thumb.background
        .splitter = hex("#252525"), // border
        .pane_border = .{}, // No pane outline.
        .title_bar = .{},
        .tab_bar = .{},
        .tab_active = .{},
        .border_variant = .{},
        .tab_outline = .{},
        .clear = .{}, // Transparent override.
        .line_number = hex("#828282"),
        .line_number_active = hex("#720202"),
        .line_active_bg = hex("#291a1a"),
        .danger_text = .{}, // themes.theme mixes it from muted and danger.
        .accent_text = .{}, // themes.follow_accent sets the three.
        .accent_ink = .{},
        .accent_active = .{},
        .tool = hex("#cda074"), // type warm sand
    }),
    .code = themes.code_colors(.{
        .none = .{}, // Use the UI color token.
        .plain = hex("#dcdcdc"), // embedded
        .keyword = hex("#cb4a05"), // keyword
        .keyword_control = hex("#cb4a05"), // keyword
        .keyword_import = hex("#cb4a05"), // keyword
        .type = hex("#cda074"), // type
        .function = hex("#fd9f4d"), // function
        .constant = hex("#fd9f4d"), // constant
        .constant_builtin = hex("#fd9f4d"), // constant
        .string = hex("#cc734d"), // string
        .string_escape = hex("#cc734d"), // string.escape
        .number = hex("#cb4a05"), // number
        .boolean = hex("#fd9f4d"), // boolean
        .comment = hex("#828282"), // comment
        .punctuation = hex("#ffffce"), // editor.foreground
        .punct_bracket = hex("#ffffce"), // editor.foreground
        .variable_builtin = hex("#cb4a05"), // variable.special
        .property = hex("#dcdcdc"), // property
        .attribute = hex("#fecf75"), // attribute
    }),
};
