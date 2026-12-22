//! Window palettes and color roles used by theme files.
const std = @import("std");
const titan = @import("titan");
const Theme = titan.command.Theme;
const Rgba = titan.command.Rgba;

pub const CLASSIC_ID = "classic";
pub const CLASSIC_LABEL = "Classic (default)";

pub fn classic() Theme {
    return .{
        .colors = .init(.{
            .none = .{},
            .background = rgb(6, 7, 6),
            .surface = rgb(15, 21, 22),
            .raised = rgb(6, 7, 6),
            .border = rgb(36, 41, 42),
            .text = rgb(197, 197, 194),
            .muted = rgb(146, 154, 146),
            .accent = rgb(108, 160, 224),
            .focus = rgb(71, 104, 143),
            .danger = rgb(214, 118, 112),
            .success = rgb(75, 168, 110),
            .warning = rgb(214, 160, 56),
            .selection = rgb(31, 38, 38),
            .text_selection = rgb(42, 70, 108),
            .diff_add = rgb(20, 34, 28),
            .diff_remove = rgb(32, 27, 27),
            .hover = rgb(26, 32, 33),
            .strong = rgb(223, 230, 223),
            .faint = rgb(101, 102, 100),
            .scrim = Theme.default.rgba(.scrim),
            .input = rgb(14, 15, 14),
            .bubble = rgb(31, 33, 35),
            .code = rgb(22, 28, 29),
            .tab_hover = rgb(22, 24, 22),
            .border_focus = rgb(58, 65, 66),
            .faint_text = rgb(135, 136, 133),
            .off = rgb(122, 128, 122),
            .splitter = rgb(74, 79, 76),
            .pane_border = .{},
            .title_bar = rgb(22, 28, 29),
            .tab_bar = rgb(6, 7, 6),
            .tab_active = rgb(15, 21, 22),
            .border_variant = rgb(36, 41, 42),
            .tab_outline = .{},
            .clear = .{},
            .line_number = rgb(146, 154, 146),
            .line_number_active = rgb(108, 160, 224),
            .line_active_bg = rgb(31, 38, 38),
            .danger_text = titan.themes.danger_text(rgb(146, 154, 146), rgb(214, 118, 112)),
            .accent_text = rgb(108, 160, 224),
            .accent_ink = rgb(223, 230, 223),
            .accent_active = rgb(71, 104, 143),
            .tool = rgb(92, 190, 200),
        }),
        .code = titan.themes.code_colors(.{
            .none = .{},
            .plain = .{},
            .keyword = rgb(198, 146, 230),
            .keyword_control = rgb(198, 146, 230),
            .keyword_import = rgb(198, 146, 230),
            .type = rgb(229, 192, 123),
            .function = rgb(110, 178, 245),
            .constant = rgb(215, 158, 108),
            .constant_builtin = rgb(215, 158, 108),
            .string = rgb(152, 200, 121),
            .string_escape = rgb(152, 200, 121),
            .number = rgb(215, 158, 108),
            .boolean = rgb(215, 158, 108),
            .comment = rgb(131, 140, 154),
            .punctuation = rgb(150, 156, 166),
            .punct_bracket = rgb(150, 156, 166),
            .variable_builtin = rgb(215, 158, 108),
            .property = .{},
            .attribute = rgb(92, 190, 200),
        }),
        .panel_fill = .background,
        .diff_add_gutter = rgb(24, 45, 35),
        .diff_remove_gutter = rgb(44, 31, 31),
    };
}

pub const UiRole = enum {
    canvas,
    surface,
    panel,
    text,
    strong,
    dim,
    faint_text,
    faint_ui,
    border,
    border_focus,
    focus,
    hover,
    sel,
    bubble,
    input,
    code,
    select,
    accent,
    tool,
    danger,
    add,
    warn,
    add_bg,
    del_bg,
    off,
    splitter,
    tab_hover,
    add_gut,
    del_gut,
    diff_select_gut,
    pane_border,
    title_bar,
    tab_bar,
    tab_active,
    border_variant,
    tab_outline,

    pub fn apply(role: UiRole, theme: *Theme, color: Rgba) void {
        const token: titan.command.ColorToken = switch (role) {
            .panel => blk: {
                theme.panel_fill = .raised;
                break :blk .raised;
            },
            .add_gut => {
                theme.diff_add_gutter = color;
                return;
            },
            .del_gut => {
                theme.diff_remove_gutter = color;
                return;
            },
            // A selected line has one color, its numbers too (user decision 12-02).
            .diff_select_gut => {
                theme.diff_selection_bg = color;
                return;
            },
            .canvas => .background,
            .dim => .muted,
            .faint_ui => .faint,
            .sel => .selection,
            .select => .text_selection,
            .add => .success,
            .warn => .warning,
            .add_bg => .diff_add,
            .del_bg => .diff_remove,
            inline else => |same| @field(titan.command.ColorToken, @tagName(same)),
        };
        theme.colors.set(token, color);
    }

    pub fn read(role: UiRole, theme: *const Theme) Rgba {
        return switch (role) {
            .panel => theme.rgba(theme.panel_fill),
            .add_gut => theme.diff_add_gutter orelse .{},
            .del_gut => theme.diff_remove_gutter orelse .{},
            .diff_select_gut => theme.diff_selection_bg orelse .{},
            .canvas => theme.rgba(.background),
            .dim => theme.rgba(.muted),
            .faint_ui => theme.rgba(.faint),
            .sel => theme.rgba(.selection),
            .select => theme.rgba(.text_selection),
            .add => theme.rgba(.success),
            .warn => theme.rgba(.warning),
            .add_bg => theme.rgba(.diff_add),
            .del_bg => theme.rgba(.diff_remove),
            inline else => |same| theme.rgba(@field(titan.command.ColorToken, @tagName(same))),
        };
    }

    pub fn label(role: UiRole) []const u8 {
        return switch (role) {
            .canvas => "Canvas",
            .surface => "Surface",
            .panel => "Panel",
            .text => "Text",
            .strong => "Strong text",
            .dim => "Muted text",
            .faint_text => "Faint text",
            .faint_ui => "Faint UI",
            .border => "Border",
            .border_focus => "Focus border",
            .focus => "Focus ring",
            .hover => "Hover",
            .sel => "Selection",
            .bubble => "Bubble",
            .input => "Input",
            .code => "Code background",
            .select => "Text selection",
            .accent => "Accent",
            .tool => "Tool",
            .danger => "Danger",
            .add => "Success",
            .warn => "Warning",
            .add_bg => "Diff add",
            .del_bg => "Diff remove",
            .off => "Off",
            .splitter => "Splitter",
            .tab_hover => "Tab hover",
            .add_gut => "Diff add gutter",
            .del_gut => "Diff remove gutter",
            .diff_select_gut => "Diff select gutter",
            .pane_border => "Pane border",
            .title_bar => "Title bar",
            .tab_bar => "Tab bar",
            .tab_active => "Active tab",
            .border_variant => "Subtle divider",
            .tab_outline => "Tab outline",
        };
    }
};

pub const CODE_ROLE = std.StaticStringMap(titan.command.CodeRole).initComptime(.{
    .{ "plain", .plain },
    .{ "keyword", .keyword },
    .{ "keyword_control", .keyword_control },
    .{ "keyword_import", .keyword_import },
    .{ "type", .type },
    .{ "func", .function },
    .{ "constant", .constant },
    .{ "constant_builtin", .constant_builtin },
    .{ "string", .string },
    .{ "string_escape", .string_escape },
    .{ "number", .number },
    .{ "boolean", .boolean },
    .{ "comment", .comment },
    .{ "punct", .punctuation },
    .{ "punct_bracket", .punct_bracket },
    .{ "variable_builtin", .variable_builtin },
    .{ "property", .property },
    .{ "attr", .attribute },
    .{ "operator", .operator },
    .{ "keyword_operator", .keyword_operator },
    .{ "keyword_directive", .keyword_directive },
    .{ "punct_delimiter", .punct_delimiter },
    .{ "punct_special", .punct_special },
    .{ "string_special", .string_special },
    .{ "function_macro", .function_macro },
    .{ "namespace", .namespace },
    .{ "module", .module },
    .{ "label", .label },
    .{ "macro", .macro },
    .{ "todo", .todo },
    .{ "debug", .debug },
    .{ "lifetime", .lifetime },
    .{ "text_literal", .text_literal },
    .{ "text_uri", .text_uri },
    .{ "parameter", .parameter },
    .{ "parameter_reference", .parameter_reference },
    .{ "tag", .tag },
    .{ "tag_delimiter", .tag_delimiter },
    .{ "tag_attribute", .tag_attribute },
    .{ "tag_tsx", .tag_tsx },
});

fn rgb(r: u8, g: u8, b: u8) Rgba {
    return .{ .r = r, .g = g, .b = b, .a = 255 };
}
