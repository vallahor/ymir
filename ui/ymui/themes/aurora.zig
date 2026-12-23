//! Aurora, by Longbridge, from the gpui-kit data.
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
//! For a gradient, use the midpoint of its two stops as the solid color.

const themes = @import("../themes.zig");
const hex = themes.hex;

pub const AURORA_LIGHT: themes.Preset = .{
    .name = "Aurora Light",
    .tone = .light,
    .colors = .init(.{
        .none = .{}, // No color.
        .background = hex("#ffffff"), // background
        .surface = hex("#f1f5f9"), // muted.background
        .raised = hex("#e2e8f0"), // secondary.background
        .border = hex("#e2e8f0"), // border
        .text = hex("#020617"), // foreground
        .muted = hex("#64748b"), // muted.foreground
        .accent = hex("#172033"), // primary.background midpoint
        .focus = hex("#0f172a"), // ring
        .danger = hex("#b91c1c"), // button.danger.foreground
        .success = hex("#15803d"), // button.success.foreground
        .warning = hex("#a16207"), // button.warning.foreground
        .selection = hex("#e7f0fa"), // list.active.background over surface
        .text_selection = hex("#55a0fc"), // selection.background
        .diff_add = hex("#daebe0"), // success at 16% over code
        .diff_remove = hex("#f4dbdb"), // danger at 16% over code
        .hover = hex("#f1f5f9"), // list.hover.background
        .strong = hex("#020617"), // editor.foreground
        .faint = hex("#94a3b8"), // editor.line_number
        .scrim = .{ .a = 0x0d }, // overlay
        .input = hex("#ffffff"), // editor.background
        .bubble = hex("#f1f5f9"), // surface
        .code = hex("#ffffff"), // editor fill, same as input
        .tab_hover = hex("#f1f5f9"), // hover
        .border_focus = hex("#e2e8f0"), // input.border
        .faint_text = hex("#020617"), // Same readable ink as strong.
        .off = hex("#d7dfe9"), // switch.background midpoint
        .splitter = hex("#e2e8f0"), // border
        .pane_border = .{}, // No pane outline.
        .title_bar = .{},
        .tab_bar = .{},
        .tab_active = .{},
        .border_variant = .{},
        .tab_outline = .{},
        .clear = .{}, // Transparent override.
        .line_number = hex("#64748b"),
        .line_number_active = hex("#172033"),
        .line_active_bg = hex("#e7f0fa"),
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
        .punctuation = hex("#020617"), // editor.foreground
        .punct_bracket = hex("#020617"), // editor.foreground
        .variable_builtin = hex("#c5060b"), // variable.special
        .property = hex("#333333"), // property
        .attribute = hex("#957931"), // attribute
    }),
};
