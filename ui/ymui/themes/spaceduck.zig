//! Spaceduck, by Guillermo Rodriguez, from the gpui-kit data.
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

pub const SPACEDUCK: themes.Preset = .{
    .name = "Spaceduck",
    .tone = .dark,
    .colors = .init(.{
        .none = .{}, // No color.
        .background = hex("#0f111b"), // background
        .surface = hex("#003a5b"), // panel.background
        .raised = hex("#242547"), // secondary.background
        .border = hex("#272c42"), // border
        .text = hex("#a3a49d"), // foreground
        .muted = hex("#6f8394"), // #4b6479 lightened for 3.0:1 on surfaces.
        .accent = hex("#089cc5"), // primary.background
        .focus = hex("#089cc5"), // list.active.border
        .danger = hex("#e33400"), // error
        .success = hex("#5ccc96"), // success
        .warning = hex("#f2ce00"), // warning
        .selection = hex("#014162"), // list.active.background over surface
        .text_selection = hex("#0d384b"), // list.active.border at 28% over input
        .diff_add = hex("#1b2f2f"), // success at 16% over code
        .diff_remove = hex("#311717"), // danger at 16% over code
        .hover = hex("#242547"), // secondary.hover.background
        .strong = hex("#ecf0c1"), // editor.foreground
        .faint = hex("#4b6479"), // hidden
        .scrim = .{ .a = 0x80 }, // Half-black modal overlay.
        .input = hex("#0f111b"), // editor.background
        .bubble = hex("#003a5b"), // surface
        .code = hex("#0f111b"), // editor fill, same as input
        .tab_hover = hex("#242547"), // hover
        .border_focus = hex("#272c42"), // input.border
        .faint_text = hex("#ecf0c1"), // Same readable ink as strong.
        .off = hex("#24303a"), // scrollbar.thumb.background
        .splitter = hex("#272c42"), // border
        .pane_border = .{}, // No pane outline.
        .title_bar = .{},
        .tab_bar = .{},
        .tab_active = .{},
        .border_variant = .{},
        .tab_outline = .{},
        .clear = .{}, // Transparent override.
        .line_number = hex("#6f8394"),
        .line_number_active = hex("#089cc5"),
        .line_active_bg = hex("#014162"),
        .danger_text = .{}, // themes.theme mixes it from muted and danger.
        .accent_text = .{}, // themes.follow_accent sets the three.
        .accent_ink = .{},
        .accent_active = .{},
        .tool = hex("#00a3cc"), // type/info cyan
    }),
    .code = themes.code_colors(.{
        .none = .{}, // Use the UI color token.
        .plain = hex("#ecf0c1"), // embedded
        .keyword = hex("#c86d8c"), // keyword
        .keyword_control = hex("#c86d8c"), // keyword
        .keyword_import = hex("#c86d8c"), // keyword
        .type = hex("#089cc5"), // type
        .function = hex("#089cc5"), // function
        .constant = hex("#e33400"), // constant
        .constant_builtin = hex("#e33400"), // constant
        .string = hex("#5ccc96"), // string
        .string_escape = hex("#5ccc96"), // string.escape
        .number = hex("#f2ce00"), // number
        .boolean = hex("#f2ce00"), // boolean
        .comment = hex("#4b6479"), // comment
        .punctuation = hex("#ecf0c1"), // editor.foreground
        .punct_bracket = hex("#ecf0c1"), // editor.foreground
        .variable_builtin = hex("#c86d8c"), // variable.special
        .property = hex("#ecf0c1"), // property
        .attribute = hex("#f2ce00"), // attribute
    }),
};
