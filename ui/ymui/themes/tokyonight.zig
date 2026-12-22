//! Tokyo, by Folke Lemaitre, from the gpui-kit data.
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

pub const TOKYO_MOON: themes.Preset = .{
    .name = "Tokyo Moon",
    .tone = .dark,
    .colors = .init(.{
        .none = .{}, // No color.
        .background = hex("#222436"), // background
        .surface = hex("#2d3149"), // panel.background
        .raised = hex("#2d3149"), // secondary.background
        .border = hex("#323752"), // border
        .text = hex("#c0caf5"), // foreground
        .muted = hex("#757a93"), // #6e738d lightened for 3.0:1 on surfaces.
        .accent = hex("#82aaff"), // primary.background
        .focus = hex("#82aaff"), // ring
        .danger = hex("#ed8796"), // error
        .success = hex("#c3e88d"), // success
        .warning = hex("#ffc777"), // warning
        .selection = hex("#384161"), // list.active.background over surface
        .text_selection = hex("#3d4a6e"), // list.active.border at 28% over input
        .diff_add = hex("#3c4344"), // success at 16% over code
        .diff_remove = hex("#423445"), // danger at 16% over code
        .hover = hex("#31354f"), // secondary.hover.background
        .strong = hex("#c0caf5"), // editor.foreground
        .faint = hex("#6e738d"), // hidden
        .scrim = .{ .a = 0x80 }, // Half-black modal overlay.
        .input = hex("#222436"), // editor.background
        .bubble = hex("#2d3149"), // surface
        .code = hex("#222436"), // editor fill, same as input
        .tab_hover = hex("#31354f"), // hover
        .border_focus = hex("#444b6a"), // input.border
        .faint_text = hex("#c0caf5"), // Same readable ink as strong.
        .off = hex("#444b6a"), // scrollbar.thumb.background
        .splitter = hex("#323752"), // border
        .pane_border = .{}, // No pane outline.
        .title_bar = .{},
        .tab_bar = .{},
        .tab_active = .{},
        .border_variant = .{},
        .tab_outline = .{},
        .clear = .{}, // Transparent override.
        .line_number = hex("#757a93"),
        .line_number_active = hex("#82aaff"),
        .line_active_bg = hex("#384161"),
        .danger_text = .{}, // themes.theme mixes it from muted and danger.
        .accent_text = .{}, // themes.follow_accent sets the three.
        .accent_ink = .{},
        .accent_active = .{},
        .tool = hex("#86e1fc"), // type/info cyan
    }),
    .code = themes.code_colors(.{
        .none = .{}, // Use the UI color token.
        .plain = hex("#c0caf5"), // embedded
        .keyword = hex("#ed8796"), // keyword
        .keyword_control = hex("#ed8796"), // keyword
        .keyword_import = hex("#ed8796"), // keyword
        .type = hex("#86e1fc"), // type
        .function = hex("#82aaff"), // function
        .constant = hex("#82aaff"), // constant
        .constant_builtin = hex("#82aaff"), // constant
        .string = hex("#c3e88d"), // string
        .string_escape = hex("#86e1fc"), // string.escape
        .number = hex("#ffc777"), // number
        .boolean = hex("#c3e88d"), // boolean
        .comment = hex("#6e738d"), // comment
        .punctuation = hex("#c0caf5"), // editor.foreground
        .punct_bracket = hex("#c0caf5"), // editor.foreground
        .variable_builtin = hex("#ed8796"), // variable.special
        .property = hex("#c0caf5"), // property
        .attribute = hex("#ffc777"), // attribute
    }),
};
