//! The built-in themes: an id per preset and a table of palettes, all comptime data. A preset
//! gives each UI color (`ColorToken`) and each code color (`CodeRole`) its RGBA. The id of the
//! chosen preset is the `theme` setting; a front end converts its text to an id where it comes
//! in (`parse`) and keeps the id.
//!
//! A palette from another project maps to the roles by the rule of its family, which comes
//! from the project's own style guide; the comment of each family states it. The licences are
//! in licenses/ and THIRD_PARTY.md.

const std = @import("std");
const command = @import("command.zig");

const Rgba = command.Rgba;
const ColorToken = command.ColorToken;
const CodeRole = command.CodeRole;
const Theme = command.Theme;

pub const Colors = std.EnumArray(ColorToken, Rgba);
pub const Code = std.EnumArray(CodeRole, Rgba);

/// The presets, in the order a list shows them.
/// The three canonical Titan L3 themes from spec 1.1 (`Targino Dark`, `Classic Dark`,
/// `Ymir Light`). `targino` is also a `ThemeId`; `classic_dark` and `ymir_light` remain
/// off `ThemeId` until `server/src/settings/table.zig` adds them to `THEME_VALUES`.
pub const CanonicalTheme = enum(u8) {
    targino,
    classic_dark,
    ymir_light,
};

pub const ThemeId = enum(u8) {
    terminal,
    targino,
    catppuccin_mocha,
    catppuccin_macchiato,
    catppuccin_frappe,
    catppuccin_latte,
    rose_pine,
    rose_pine_moon,
    rose_pine_dawn,
    nord,
    dracula,
    kanagawa_wave,
    everforest_dark,
    one_dark,
    solarized_dark,
    solarized_light,
    github_dark,
    github_light,
    tokyo_night,
    tokyo_night_storm,
    tokyo_night_day,
    gruvbox_dark,
    gruvbox_light,
    alduin,
    asciinema,
    aurora_light,
    ayu_dark,
    ayu_light,
    everforest_light,
    fahrenheit,
    flexoki_dark,
    flexoki_light,
    harper,
    hybrid_dark,
    hybrid_light,
    jellybeans,
    macos_classic_dark,
    macos_classic_light,
    mellifluous_dark,
    mellifluous_light,
    molokai_dark,
    molokai_light,
    spaceduck,
    tokyo_moon,
    twilight,
};

/// A dark theme has light text on a dark canvas; a light theme the reverse.
pub const Tone = enum(u8) { dark, light };

/// The front ends that list a preset: `terminal_only` uses the terminal's own colors, which a
/// window does not have.
pub const Reach = enum(u8) { all, terminal_only };

/// The kind of front end that shows a theme.
pub const Host = enum(u8) { terminal, window };

/// The preset a front end shows when the setting names none, or one it does not list.
pub fn default_of(host: Host) ThemeId {
    return switch (host) {
        .terminal => .terminal,
        .window => .targino,
    };
}

/// A front end of `host` lists the preset `id`.
pub fn listed(id: ThemeId, host: Host) bool {
    return switch (preset(id).reach) {
        .all => true,
        .terminal_only => host == .terminal,
    };
}

pub const Preset = struct {
    name: []const u8,
    tone: Tone,
    reach: Reach = .all,
    source: command.ColorSource = .rgb,
    panel_fill: ColorToken = .surface,
    title_fill: ColorToken = .code,
    diff_add_gutter: ?Rgba = null,
    diff_remove_gutter: ?Rgba = null,
    diff_line_number: ?Rgba = null,
    diff_selection_bg: ?Rgba = null,
    diff_add_ink: ?Rgba = null,
    diff_remove_ink: ?Rgba = null,
    diff_fills: DiffFills = .mixed,
    notice_success_border: ?Rgba = null,
    session_current_ink: ?Rgba = null,
    semantic_tokens: ?SemanticTokens = null,
    colors: Colors,
    code: Code,
};

/// Complete Titan L3 semantic token set for a theme (surfaces, ink hierarchy, borders, accents,
/// buttons, toggles, opaque semantic badges, diff gutters, status strip, context ring, gauge,
/// popovers, and inline/image chips). Every canonical theme (`targino`, `classic_dark`,
/// `ymir_light`) supplies exact curated tokens; other presets derive compliant tokens.
pub const SemanticTokens = struct {
    // Surfaces
    bg: Rgba,
    canvas: Rgba,
    surface: Rgba,
    sidebar_bg: Rgba,
    surface_2: Rgba,
    raised: Rgba,
    code: Rgba,
    input: Rgba,
    bubble: Rgba,
    hover: Rgba,
    selection: Rgba,
    text_selection: Rgba,

    // Borders
    border: Rgba,
    border_soft: Rgba,
    border_focus: Rgba,
    rail: Rgba,

    // Inks
    strong: Rgba,
    text: Rgba,
    muted: Rgba,
    faint: Rgba,
    /// Calm slate-blue identifier ink for `#id` cells and references (never bright pink).
    ink_id: Rgba,

    // Accents & semantic status
    accent: Rgba,
    accent_fill: Rgba,
    accent_active: Rgba,
    accent_ink: Rgba,
    accent_soft: Rgba,
    session_current: Rgba,
    tool: Rgba,
    tool_soft: Rgba,
    tool_border: Rgba,
    success: Rgba,
    success_soft: Rgba,
    warning: Rgba,
    warning_soft: Rgba,
    danger: Rgba,
    danger_soft: Rgba,
    purple: Rgba,
    purple_soft: Rgba,

    // Buttons
    btn_primary_bg: Rgba,
    btn_primary_border: Rgba,
    btn_primary_fg: Rgba,
    btn_primary_hover_bg: Rgba,
    btn_primary_hover_border: Rgba,
    btn_primary_hover_fg: Rgba,
    btn_primary_kbd_bg: Rgba,
    btn_primary_kbd_border: Rgba,
    btn_primary_kbd_fg: Rgba,

    btn_sec_bg: Rgba,
    btn_sec_border: Rgba,
    btn_sec_fg: Rgba,
    btn_sec_hover_bg: Rgba,
    btn_sec_hover_border: Rgba,
    btn_sec_hover_fg: Rgba,

    btn_subtle_fg: Rgba,
    btn_subtle_hover_bg: Rgba,
    btn_subtle_hover_fg: Rgba,

    btn_danger_bg: Rgba,
    btn_danger_border: Rgba,
    btn_danger_fg: Rgba,
    btn_danger_hover_bg: Rgba,
    btn_danger_hover_border: Rgba,
    btn_danger_hover_fg: Rgba,

    btn_warn_bg: Rgba,
    btn_warn_border: Rgba,
    btn_warn_fg: Rgba,
    btn_warn_hover_bg: Rgba,
    btn_warn_hover_border: Rgba,
    btn_warn_hover_fg: Rgba,

    // Toggle switch (plum-slate / blue-slate active track; never green)
    toggle_off_bg: Rgba,
    toggle_off_border: Rgba,
    toggle_off_knob: Rgba,
    toggle_on_bg: Rgba,
    toggle_on_border: Rgba,
    toggle_on_knob: Rgba,

    // Opaque semantic badges (never shift color over selected rows)
    badge_neutral_bg: Rgba,
    badge_neutral_border: Rgba,
    badge_neutral_fg: Rgba,
    badge_accent_bg: Rgba,
    badge_accent_border: Rgba,
    badge_accent_fg: Rgba,
    badge_success_bg: Rgba,
    badge_success_border: Rgba,
    badge_success_fg: Rgba,
    badge_warn_bg: Rgba,
    badge_warn_border: Rgba,
    badge_warn_fg: Rgba,
    badge_danger_bg: Rgba,
    badge_danger_border: Rgba,
    badge_danger_fg: Rgba,

    // Diff & gutter
    diff_add: Rgba,
    diff_mod: Rgba,
    diff_del: Rgba,
    diff_sel_bg: Rgba,
    diff_sel_bar: Rgba,
    diff_ln_color: Rgba,

    // Status strip, context ring, gauge & popover
    strip_fg: Rgba,
    ring_track: Rgba,
    ring_fill: Rgba,
    gauge_track: Rgba,
    gauge_fill: Rgba,
    gauge_tick: Rgba,
    popover_bg: Rgba,
    popover_border: Rgba,

    // Image / inline chip
    img_chip_bg: Rgba,
    img_chip_hover_bg: Rgba,
    img_chip_border: Rgba,
    img_chip_fg: Rgba,
    img_chip_icon: Rgba,
};

/// Where the diff line fills of a preset come from. `mixed`: the theme's green and red at
/// `DIFF_LINE_PERCENT` over the panel fill. `preset`: the preset's own `diff_add` and
/// `diff_remove`, from a source key.
pub const DiffFills = enum(u8) { mixed, preset };

/// The 16 ANSI colors as most terminals set them (xterm defaults). The `terminal` preset names
/// a terminal color by its value here; a terminal shows it as its index.
pub const ANSI_16 = [16]Rgba{
    rgb(0, 0, 0),       rgb(205, 0, 0),   rgb(0, 205, 0),   rgb(205, 205, 0),
    rgb(0, 0, 238),     rgb(205, 0, 205), rgb(0, 205, 205), rgb(229, 229, 229),
    rgb(127, 127, 127), rgb(255, 0, 0),   rgb(0, 255, 0),   rgb(255, 255, 0),
    rgb(92, 92, 255),   rgb(255, 0, 255), rgb(0, 255, 255), rgb(255, 255, 255),
};

/// The terminal's default color (SGR 39 and 49). Alpha 1, not 0: the layout keeps a fill of
/// this color, so a popup still covers what is under it.
const TERMINAL_DEFAULT: Rgba = .{ .a = 1 };

pub const PRESETS: std.EnumArray(ThemeId, Preset) = presets: {
    // Each preset fills two enum arrays at compile time.
    @setEvalBranchQuota(60_000);
    break :presets .init(.{
        .terminal = TERMINAL,
        .targino = TARGINO,
        .catppuccin_mocha = catppuccin(CATPPUCCIN_MOCHA, "Catppuccin Mocha", .dark),
        .catppuccin_macchiato = catppuccin(CATPPUCCIN_MACCHIATO, "Catppuccin Macchiato", .dark),
        .catppuccin_frappe = catppuccin(CATPPUCCIN_FRAPPE, "Catppuccin Frappé", .dark),
        .catppuccin_latte = catppuccin(CATPPUCCIN_LATTE, "Catppuccin Latte", .light),
        .rose_pine = rose_pine(ROSE_PINE_MAIN, "Rosé Pine", .dark),
        .rose_pine_moon = rose_pine(ROSE_PINE_MOON, "Rosé Pine Moon", .dark),
        .rose_pine_dawn = rose_pine(ROSE_PINE_DAWN, "Rosé Pine Dawn", .light),
        .nord = NORD,
        .dracula = DRACULA,
        .kanagawa_wave = KANAGAWA_WAVE,
        .everforest_dark = EVERFOREST_DARK,
        .one_dark = ONE_DARK,
        .solarized_dark = solarized(SOLARIZED_DARK, "Solarized Dark", .dark),
        .solarized_light = solarized(SOLARIZED_LIGHT, "Solarized Light", .light),
        .github_dark = github(GITHUB_DARK, "GitHub Dark", .dark),
        .github_light = github(GITHUB_LIGHT, "GitHub Light", .light),
        .tokyo_night = tokyo_night(TOKYO_NIGHT_NIGHT, "Tokyo Night", .dark),
        .tokyo_night_storm = tokyo_night(TOKYO_NIGHT_STORM, "Tokyo Night Storm", .dark),
        .tokyo_night_day = tokyo_night(TOKYO_NIGHT_DAY, "Tokyo Night Day", .light),
        .gruvbox_dark = gruvbox(GRUVBOX_DARK, "Gruvbox Dark", .dark),
        .gruvbox_light = gruvbox(GRUVBOX_LIGHT, "Gruvbox Light", .light),
        .alduin = alduin.ALDUIN,
        .asciinema = asciinema.ASCIINEMA,
        .aurora_light = aurora.AURORA_LIGHT,
        .ayu_dark = ayu.DARK,
        .ayu_light = ayu.LIGHT,
        .everforest_light = everforest.EVERFOREST_LIGHT,
        .fahrenheit = fahrenheit.FAHRENHEIT,
        .flexoki_dark = flexoki.FLEXOKI_DARK,
        .flexoki_light = flexoki.FLEXOKI_LIGHT,
        .harper = harper.HARPER,
        .hybrid_dark = hybrid.HYBRID_DARK,
        .hybrid_light = hybrid.HYBRID_LIGHT,
        .jellybeans = jellybeans.JELLYBEANS,
        .macos_classic_dark = macos_classic.MACOS_CLASSIC_DARK,
        .macos_classic_light = macos_classic.MACOS_CLASSIC_LIGHT,
        .mellifluous_dark = mellifluous.MELLIFLUOUS_DARK,
        .mellifluous_light = mellifluous.MELLIFLUOUS_LIGHT,
        .molokai_dark = molokai.MOLOKAI_DARK,
        .molokai_light = molokai.MOLOKAI_LIGHT,
        .spaceduck = spaceduck.SPACEDUCK,
        .tokyo_moon = tokyonight.TOKYO_MOON,
        .twilight = twilight.TWILIGHT,
    });
};

pub fn preset(id: ThemeId) *const Preset {
    return PRESETS.getPtrConst(id);
}

/// Preset definition for one of the three canonical Titan themes (spec 1.1).
pub fn canonical_preset(id: CanonicalTheme) *const Preset {
    return switch (id) {
        .targino => &TARGINO,
        .classic_dark => &CLASSIC_DARK,
        .ymir_light => &YMIR_LIGHT,
    };
}

/// Built `Theme` for one of the three canonical Titan themes (spec 1.1).
pub fn canonical_theme(id: CanonicalTheme) Theme {
    return theme_from_preset(canonical_preset(id));
}

/// Contrast-adjusted `Theme` for one of the three canonical Titan themes (spec 1.1).
pub fn canonical_theme_at_contrast(id: CanonicalTheme, percent: i32) Theme {
    return apply_contrast(canonical_theme(id), percent);
}

/// Complete curated semantic token table for one of the three canonical Titan themes (spec 1.1).
pub fn canonical_tokens(id: CanonicalTheme) SemanticTokens {
    return switch (id) {
        .targino => TARGINO_TOKENS,
        .classic_dark => CLASSIC_DARK_TOKENS,
        .ymir_light => YMIR_LIGHT_TOKENS,
    };
}

/// The complete semantic token table of preset `id`. `targino` returns its exact curated table;
/// other `ThemeId` presets derive policy-compliant tokens.
pub fn semantic_tokens(id: ThemeId) SemanticTokens {
    const chosen = preset(id);
    if (chosen.semantic_tokens) |tokens| return tokens;
    const built = theme(id);
    return derive_semantic_tokens(&built);
}

const CANONICAL_TARGINO_COLORS = theme_from_preset(&TARGINO).colors;
const CANONICAL_CLASSIC_DARK_COLORS = theme_from_preset(&CLASSIC_DARK).colors;
const CANONICAL_YMIR_LIGHT_COLORS = theme_from_preset(&YMIR_LIGHT).colors;

/// The complete semantic token table for a runtime `Theme`. Returns the exact canonical table when
/// `t.colors` matches an unmodified canonical theme; derives live tokens from `t.colors` whenever
/// contrast adjustments, user overrides, or non-canonical themes are active.
pub fn tokens_of(t: *const Theme) SemanticTokens {
    if (std.meta.eql(t.colors, CANONICAL_TARGINO_COLORS)) return TARGINO_TOKENS;
    if (std.meta.eql(t.colors, CANONICAL_CLASSIC_DARK_COLORS)) return CLASSIC_DARK_TOKENS;
    if (std.meta.eql(t.colors, CANONICAL_YMIR_LIGHT_COLORS)) return YMIR_LIGHT_TOKENS;
    return derive_semantic_tokens(t);
}

fn derive_semantic_tokens(t: *const Theme) SemanticTokens {
    const light = t.tone == .light;
    const canvas = t.rgba(.background);
    const surface = t.rgba(.surface);
    const raised = t.rgba(.raised);
    const border = t.rgba(.border);
    const border_focus = t.rgba(.border_focus);
    const text = t.rgba(.text);
    const strong = t.rgba(.strong);
    const muted = t.rgba(.muted);
    const faint = t.rgba(.faint);
    const accent = t.rgba(.accent);
    const accent_text = t.rgba(.accent_text);
    const accent_ink = t.rgba(.accent_ink);
    const accent_active = t.rgba(.accent_active);
    const tool = t.rgba(.tool);
    const success = t.rgba(.success);
    const warning = t.rgba(.warning);
    const danger = t.rgba(.danger);
    const hover = t.rgba(.hover);
    const selection = t.rgba(.selection);
    const white = comptime hex("#ffffff");
    const ink_id = if (light) comptime hex("#2e5c8a") else comptime hex("#7eb0eb");
    const purple = if (light) comptime hex("#7a46a8") else comptime hex("#a584b8");
    const toggle_on_bg = if (light)
        comptime hex("#3d526b")
    else
        mix(surface, comptime hex("#4b637d"), 55);
    const toggle_on_border = if (light)
        mix(border_focus, comptime hex("#2c3f55"), 70)
    else
        mix(border_focus, comptime hex("#7a99b8"), 40);
    const toggle_on_knob = if (light) white else mix(strong, white, 40);
    return .{
        .bg = t.rgba(.title_bar),
        .canvas = canvas,
        .surface = surface,
        .sidebar_bg = mix(surface, t.rgba(.title_bar), 35),
        .surface_2 = raised,
        .raised = mix(raised, strong, 4),
        .code = t.rgba(.code),
        .input = t.rgba(.input),
        .bubble = t.rgba(.bubble),
        .hover = hover,
        .selection = selection,
        .text_selection = t.rgba(.text_selection),
        .border = border,
        .border_soft = mix(surface, border, 55),
        .border_focus = border_focus,
        .rail = border,
        .strong = strong,
        .text = text,
        .muted = muted,
        .faint = faint,
        .ink_id = ink_id,
        .accent = accent_text,
        .accent_fill = accent,
        .accent_active = accent_active,
        .accent_ink = accent_ink,
        .accent_soft = with_alpha(accent, if (light) 31 else 41),
        .session_current = t.session_current_ink orelse accent_text,
        .tool = tool,
        .tool_soft = with_alpha(tool, if (light) 31 else 38),
        .tool_border = with_alpha(tool, if (light) 77 else 87),
        .success = success,
        .success_soft = with_alpha(success, if (light) 31 else 36),
        .warning = warning,
        .warning_soft = with_alpha(warning, if (light) 36 else 38),
        .danger = danger,
        .danger_soft = with_alpha(danger, if (light) 31 else 36),
        .purple = purple,
        .purple_soft = with_alpha(purple, if (light) 31 else 41),
        .btn_primary_bg = mix(surface, accent, if (light) 16 else 28),
        .btn_primary_border = mix(border, accent, if (light) 55 else 50),
        .btn_primary_fg = if (light)
            mix(accent, comptime hex("#0e2440"), 35)
        else
            mix(strong, white, 55),
        .btn_primary_hover_bg = mix(surface, accent, if (light) 24 else 38),
        .btn_primary_hover_border = accent_text,
        .btn_primary_hover_fg = if (light) mix(accent, comptime hex("#0a1a30"), 50) else white,
        .btn_primary_kbd_bg = if (light) accent else mix(surface, accent, 48),
        .btn_primary_kbd_border = if (light) accent else mix(border, accent, 70),
        .btn_primary_kbd_fg = if (light) white else mix(strong, white, 60),
        .btn_sec_bg = if (light) white else mix(surface, raised, 60),
        .btn_sec_border = border,
        .btn_sec_fg = text,
        .btn_sec_hover_bg = hover,
        .btn_sec_hover_border = border_focus,
        .btn_sec_hover_fg = strong,
        .btn_subtle_fg = muted,
        .btn_subtle_hover_bg = hover,
        .btn_subtle_hover_fg = strong,
        .btn_danger_bg = mix(surface, danger, if (light) 12 else 18),
        .btn_danger_border = mix(border, danger, if (light) 45 else 48),
        .btn_danger_fg = danger,
        .btn_danger_hover_bg = mix(surface, danger, if (light) 20 else 28),
        .btn_danger_hover_border = danger,
        .btn_danger_hover_fg = if (light)
            mix(danger, comptime hex("#400a08"), 30)
        else
            mix(danger, white, 30),
        .btn_warn_bg = mix(surface, warning, if (light) 14 else 16),
        .btn_warn_border = mix(border, warning, 45),
        .btn_warn_fg = warning,
        .btn_warn_hover_bg = mix(surface, warning, if (light) 22 else 24),
        .btn_warn_hover_border = warning,
        .btn_warn_hover_fg = if (light)
            mix(warning, comptime hex("#3a2204"), 30)
        else
            mix(warning, white, 25),
        .toggle_off_bg = if (light) mix(surface, border, 45) else raised,
        .toggle_off_border = border,
        .toggle_off_knob = muted,
        .toggle_on_bg = toggle_on_bg,
        .toggle_on_border = toggle_on_border,
        .toggle_on_knob = toggle_on_knob,
        .badge_neutral_bg = raised,
        .badge_neutral_border = border,
        .badge_neutral_fg = muted,
        .badge_accent_bg = mix(surface, accent, if (light) 14 else 16),
        .badge_accent_border = mix(border, accent, 38),
        .badge_accent_fg = accent_text,
        .badge_success_bg = mix(surface, success, if (light) 14 else 16),
        .badge_success_border = mix(border, success, 38),
        .badge_success_fg = success,
        .badge_warn_bg = mix(surface, warning, if (light) 14 else 16),
        .badge_warn_border = mix(border, warning, 38),
        .badge_warn_fg = warning,
        .badge_danger_bg = mix(surface, danger, if (light) 14 else 16),
        .badge_danger_border = mix(border, danger, 42),
        .badge_danger_fg = danger,
        .diff_add = t.rgba(.diff_add),
        .diff_mod = mix(surface, warning, if (light) 16 else 14),
        .diff_del = t.rgba(.diff_remove),
        .diff_sel_bg = t.diff_selection_bg orelse selection,
        .diff_sel_bar = accent_text,
        .diff_ln_color = t.diff_line_number orelse t.rgba(.line_number),
        .strip_fg = muted,
        .ring_track = border,
        .ring_fill = muted,
        .gauge_track = mix(surface, border, 70),
        .gauge_fill = muted,
        .gauge_tick = strong,
        .popover_bg = if (light) white else surface,
        .popover_border = border_focus,
        .img_chip_bg = with_alpha(accent, if (light) 31 else 36),
        .img_chip_hover_bg = with_alpha(accent, if (light) 48 else 56),
        .img_chip_border = mix(border, accent, 45),
        .img_chip_fg = accent_text,
        .img_chip_icon = accent_text,
    };
}

/// The diff line fill: the theme's green or red at this percent over the panel fill. A user
/// decision (docs/lessons/decision/gui-diff-colors-light-red-green-tint-solid-sign-bar-syntax-c.md)
/// asks for 10 to 14 %; 10 keeps every Catppuccin Mocha syntax color at a contrast of 4.5 or
/// more. The chat cards and the Diff panel use these fills; their sign and bar are solid.
pub const DIFF_LINE_PERCENT: u8 = 10;

/// The danger in the body text of a failed tool's output, over the muted text. User decision
/// 12-02 (docs/lessons/decisions/a-failed-tool-s-output-body-is-danger-text-not-danger.md): the
/// body in full danger is too strong; the X and the exit mark keep danger.
pub const DANGER_TEXT_PERCENT: u8 = 40;

/// The `danger_text` color of a theme with these `muted` and `danger` colors.
pub fn danger_text(muted: Rgba, danger: Rgba) Rgba {
    return mix(muted, danger, DANGER_TEXT_PERCENT);
}

/// The accent roles that a palette can name, and the role each one repeats in a palette that
/// names none.
const ACCENT_ROLES = [_]struct { role: ColorToken, source: ColorToken }{
    .{ .role = .accent_text, .source = .accent },
    .{ .role = .accent_ink, .source = .strong },
    .{ .role = .accent_active, .source = .focus },
};

/// The palette names no accent roles: a change of their source colors must reach them.
pub fn follows_accent(colors: *const Colors) bool {
    for (ACCENT_ROLES) |pair| {
        if (!std.meta.eql(colors.get(pair.role), colors.get(pair.source))) return false;
    }
    return true;
}

/// Give the palette the accent roles of its own accent, strong and focus colors.
pub fn follow_accent(colors: *Colors) void {
    for (ACCENT_ROLES) |pair| colors.set(pair.role, colors.get(pair.source));
}

/// Builds a `Theme` from any `Preset` definition, filling derived UI roles.
pub fn theme_from_preset(chosen: *const Preset) Theme {
    var colors = chosen.colors;
    if (chosen.source == .rgb) {
        if (colors.get(.title_bar).a == 0) colors.set(.title_bar, colors.get(chosen.title_fill));
        if (colors.get(.tab_bar).a == 0) colors.set(.tab_bar, colors.get(.background));
        if (colors.get(.tab_active).a == 0) colors.set(.tab_active, colors.get(chosen.panel_fill));
        if (colors.get(.border_variant).a == 0) colors.set(.border_variant, colors.get(.border));
    }
    if (chosen.source == .rgb and chosen.diff_fills == .mixed) {
        const panel = colors.get(chosen.panel_fill);
        colors.set(.diff_add, mix(panel, colors.get(.success), DIFF_LINE_PERCENT));
        colors.set(.diff_remove, mix(panel, colors.get(.danger), DIFF_LINE_PERCENT));
    }
    if (chosen.source == .rgb) {
        colors.set(.danger_text, danger_text(colors.get(.muted), colors.get(.danger)));
        if (colors.get(.accent_text).a == 0) follow_accent(&colors);
    }
    return .{
        .colors = colors,
        .code = chosen.code,
        .source = chosen.source,
        .tone = chosen.tone,
        .panel_fill = chosen.panel_fill,
        .title_fill = chosen.title_fill,
        .diff_add_gutter = chosen.diff_add_gutter,
        .diff_remove_gutter = chosen.diff_remove_gutter,
        .diff_line_number = chosen.diff_line_number,
        .diff_selection_bg = chosen.diff_selection_bg,
        .diff_add_ink = chosen.diff_add_ink,
        .diff_remove_ink = chosen.diff_remove_ink,
        .notice_success_border = chosen.notice_success_border,
        .session_current_ink = chosen.session_current_ink,
    };
}

/// The theme of a preset, with the default styles.
pub fn theme(id: ThemeId) Theme {
    return theme_from_preset(preset(id));
}

/// Derive each adjustment from the chosen palette. Terminal colors are SGR indices, not RGB.
pub fn theme_at_contrast(id: ThemeId, percent: i32) Theme {
    return apply_contrast(theme(id), percent);
}

fn apply_contrast(base: Theme, percent: i32) Theme {
    var result = base;
    if (result.source == .terminal or percent == 100) return result;
    const pct = std.math.clamp(percent, 50, 200);
    const surface = result.rgba(.surface);
    const follows = follows_accent(&result.colors);
    for ([_]ColorToken{
        .text,           .strong,      .muted, .faint_text, .faint,    .border,
        .border_focus,   .focus,       .tool,  .off,        .splitter, .pane_border,
        .border_variant, .tab_outline,
    }) |role| {
        const color = result.colors.getPtr(role);
        if (color.a == 0) continue;
        inline for (.{ "r", "g", "b" }) |name| {
            const origin: i32 = @field(surface, name);
            const delta = @as(i32, @field(color, name)) - origin;
            const value = origin + @divFloor(delta * pct + 50, 100);
            @field(color, name) = @intCast(std.math.clamp(value, 0, 255));
        }
    }
    if (follows) follow_accent(&result.colors);
    return result;
}

/// The id of a setting's text; null: no preset has that id.
pub fn parse(text: []const u8) ?ThemeId {
    return std.meta.stringToEnum(ThemeId, text);
}

/// The text of an id in the `theme` setting.
pub fn id_name(id: ThemeId) []const u8 {
    return @tagName(id);
}

fn rgb(r: u8, g: u8, b: u8) Rgba {
    return .{ .r = r, .g = g, .b = b, .a = 0xff };
}

/// An opaque color from `#rrggbb`.
pub fn hex(comptime text: []const u8) Rgba {
    comptime {
        @setEvalBranchQuota(100_000);
        if (text.len != 7 or text[0] != '#') @compileError("not #rrggbb: " ++ text);
        const value = std.fmt.parseInt(u24, text[1..], 16) catch @compileError("not hex: " ++ text);
        return rgb(@truncate(value >> 16), @truncate(value >> 8), @truncate(value));
    }
}

/// `top` at `percent` over `base`, opaque, rounded to the nearest.
pub fn mix(base: Rgba, top: Rgba, percent: u8) Rgba {
    std.debug.assert(percent <= 100);
    const parts = [3][2]u8{ .{ base.r, top.r }, .{ base.g, top.g }, .{ base.b, top.b } };
    var out: [3]u8 = undefined;
    for (parts, &out) |part, *channel| {
        const sum = @as(u32, part[1]) * percent + @as(u32, part[0]) * (100 - percent);
        channel.* = @intCast(@divFloor(sum + 50, 100));
    }
    return rgb(out[0], out[1], out[2]);
}

fn with_alpha(color: Rgba, alpha: u8) Rgba {
    var result = color;
    result.a = alpha;
    return result;
}

/// The colors that a theme family names. A null role takes a color made from the others.
/// The `tool` token (tool row ink in the timeline) per theme. Each value comes from the theme's
/// own palette (its accent-2, info, or secondary syntax hue) so tool verbs stand apart from
/// `muted` while staying legible on the canvas:
///
/// | Theme               | Value      | Source in palette                  |
/// |---------------------|------------|------------------------------------|
/// | terminal            | ANSI_16[6] | ANSI cyan (info hue)               |
/// | targino             | #c58d5d    | nvim @function warm amber          |
/// | catppuccin_mocha    | #b4befe    | lavender (accent-2)                |
/// | catppuccin_macchiato| #b7bdf8    | lavender (accent-2)                |
/// | catppuccin_frappe   | #babbf1    | lavender (accent-2)                |
/// | catppuccin_latte    | #8839ef    | mauve (accent-2, >=4.5:1 on base)  |
/// | rose_pine           | #9ccfd8    | foam (info cyan)                   |
/// | rose_pine_moon      | #9ccfd8    | foam (info cyan)                   |
/// | rose_pine_dawn      | #286983    | pine (info teal, >=4.5:1 on base)  |
/// | nord                | #8fbcbb    | nord7 frost teal                   |
/// | dracula             | #8be9fd    | cyan (info hue)                    |
/// | kanagawa_wave       | #7aa89f    | wave_aqua2 (info teal)             |
/// | everforest_dark     | #83c092    | aqua (accent-2)                    |
/// | one_dark            | #56b6c2    | cyan (info hue)                    |
/// | solarized_dark      | #2aa198    | cyan (info hue)                    |
/// | solarized_light     | #cb4b16    | orange (accent-2, high contrast)   |
/// | github_dark         | #79c0ff    | syntax_constant (info blue-2)      |
/// | github_light        | #0550ae    | syntax_constant (info blue-2)      |
/// | tokyo_night         | #7dcfff    | cyan (info hue)                    |
/// | tokyo_night_storm   | #7dcfff    | cyan (info hue)                    |
/// | tokyo_night_day     | #006a83    | blue5 (deep cyan, >=4.5:1 on bg)   |
/// | gruvbox_dark        | #8ec07c    | aqua (accent-2)                    |
/// | gruvbox_light       | #8f3f71    | purple (accent-2, >=4.5:1 on bg)   |
/// | alduin              | #be9a52    | attribute gold                     |
/// | asciinema           | #54e1b9    | function mint-teal                 |
/// | aurora_light        | #6f42c1    | type purple                        |
/// | ayu_dark            | #d2a6ff    | constant lavender                  |
/// | ayu_light           | #a37acc    | constant lavender                  |
/// | everforest_light    | #5f6d75    | embedded slate-blue                |
/// | fahrenheit          | #cda074    | type warm sand                     |
/// | flexoki_dark        | #4385be    | attribute info blue                |
/// | flexoki_light       | #205ea6    | attribute info blue                |
/// | harper              | #f8b63f    | function gold                      |
/// | hybrid_dark         | #be9a52    | attribute gold                     |
/// | hybrid_light        | #5f1c51    | keyword/type plum                  |
/// | jellybeans          | #be9a52    | attribute gold                     |
/// | macos_classic_dark  | #7faef9    | attribute sky blue                 |
/// | macos_classic_light | #6f42c1    | type purple                        |
/// | mellifluous_dark    | #d19a66    | function amber                     |
/// | mellifluous_light   | #5a6599    | accent indigo                      |
/// | molokai_dark        | #be9a52    | attribute gold                     |
/// | molokai_light       | #7058be    | constant violet                    |
/// | spaceduck           | #00a3cc    | type/info cyan                     |
/// | tokyo_moon          | #86e1fc    | type/info cyan                     |
/// | twilight            | #afb97a    | success sage                       |
const BaseColors = struct {
    none: Rgba,
    background: Rgba,
    surface: Rgba,
    raised: Rgba,
    border: Rgba,
    text: Rgba,
    muted: Rgba,
    accent: Rgba,
    tool: Rgba,
    focus: Rgba,
    danger: Rgba,
    success: Rgba,
    warning: Rgba,
    selection: Rgba,
    text_selection: Rgba,
    diff_add: Rgba,
    diff_remove: Rgba,
    hover: Rgba,
    strong: Rgba,
    faint: Rgba,
    scrim: Rgba,
    input: ?Rgba = null,
    bubble: ?Rgba = null,
    code: ?Rgba = null,
    border_focus: ?Rgba = null,
    faint_text: ?Rgba = null,
    line_number: ?Rgba = null,
    line_number_active: ?Rgba = null,
    line_active_bg: ?Rgba = null,
    pane_border: ?Rgba = null,
    title_bar: ?Rgba = null,
    tab_bar: ?Rgba = null,
    tab_active: ?Rgba = null,
    border_variant: ?Rgba = null,
    tab_outline: ?Rgba = null,
    accent_text: ?Rgba = null,
    accent_ink: ?Rgba = null,
    accent_active: ?Rgba = null,
};

/// Fill the chrome roles from each family's palette once, not for each drawn element.
fn semantic_colors(base: BaseColors) Colors {
    @setEvalBranchQuota(10_000);
    const terminal = base.surface.a != 255;
    var colors: Colors = undefined;
    inline for (std.enums.values(ColorToken)) |token| {
        const color: Rgba = switch (token) {
            .clear => .{},
            .pane_border => base.pane_border orelse .{},
            .title_bar => base.title_bar orelse (base.code orelse
                if (terminal) base.surface else mix(base.surface, base.text, 4)),
            .tab_bar => base.tab_bar orelse base.background,
            .tab_active => base.tab_active orelse base.surface,
            .border_variant => base.border_variant orelse base.border,
            .tab_outline => base.tab_outline orelse .{},
            .input => base.input orelse base.surface,
            .faint_text => base.faint_text orelse if (terminal) base.text else base.muted,
            .border_focus => base.border_focus orelse if (terminal)
                ANSI_16[7]
            else
                mix(base.border, base.text, 15),
            .bubble => base.bubble orelse if (terminal) base.surface else mix(base.surface, base.text, 6),
            .code => base.code orelse if (terminal) base.surface else mix(base.surface, base.text, 4),
            .tab_hover => if (terminal) base.hover else mix(base.surface, base.text, 3),
            .off => if (terminal) base.faint else mix(base.surface, base.text, 56),
            .splitter => if (terminal) base.border else mix(base.surface, base.text, 28),
            .line_number => base.line_number orelse base.muted,
            .line_number_active => base.line_number_active orelse base.accent,
            .line_active_bg => base.line_active_bg orelse base.selection,
            // A terminal color is an ANSI index, which a mix has not; `theme` mixes the others.
            .danger_text => base.danger,
            .accent_text => base.accent_text orelse base.accent,
            .accent_ink => base.accent_ink orelse base.strong,
            .accent_active => base.accent_active orelse base.focus,
            else => @field(base, @tagName(token)),
        };
        colors.set(token, color);
    }
    return colors;
}

/// The base syntax roles a preset names. Optional fine-grained roles fall back to their parent
/// group so themes without an explicit entry keep their existing palette.
pub const BaseCode = struct {
    none: Rgba,
    plain: Rgba,
    keyword: Rgba,
    keyword_control: Rgba,
    keyword_import: Rgba,
    type: Rgba,
    function: Rgba,
    constant: Rgba,
    constant_builtin: Rgba,
    string: Rgba,
    string_escape: Rgba,
    number: Rgba,
    boolean: Rgba,
    comment: Rgba,
    punctuation: Rgba,
    punct_bracket: Rgba,
    variable_builtin: Rgba,
    property: Rgba,
    attribute: Rgba,
    operator: ?Rgba = null,
    keyword_operator: ?Rgba = null,
    keyword_directive: ?Rgba = null,
    punct_delimiter: ?Rgba = null,
    punct_special: ?Rgba = null,
    string_special: ?Rgba = null,
    function_macro: ?Rgba = null,
    namespace: ?Rgba = null,
    module: ?Rgba = null,
    label: ?Rgba = null,
    macro: ?Rgba = null,
    todo: ?Rgba = null,
    debug: ?Rgba = null,
    lifetime: ?Rgba = null,
    text_literal: ?Rgba = null,
    text_uri: ?Rgba = null,
    parameter: ?Rgba = null,
    parameter_reference: ?Rgba = null,
    tag: ?Rgba = null,
    tag_delimiter: ?Rgba = null,
    tag_attribute: ?Rgba = null,
    tag_tsx: ?Rgba = null,
};

/// Resolve every `CodeRole` from `base`, using the longest-prefix parent fallback when unset.
pub fn code_colors(base: BaseCode) Code {
    @setEvalBranchQuota(10_000);
    var out: Code = undefined;
    inline for (std.enums.values(CodeRole)) |role| {
        const color: Rgba = switch (role) {
            .operator => base.operator orelse base.punctuation,
            .keyword_operator => base.keyword_operator orelse base.keyword,
            .keyword_directive => base.keyword_directive orelse base.keyword,
            .punct_delimiter => base.punct_delimiter orelse base.punctuation,
            .punct_special => base.punct_special orelse base.punctuation,
            .string_special => base.string_special orelse base.string,
            .function_macro => base.function_macro orelse base.function,
            .namespace => base.namespace orelse base.type,
            .module => base.module orelse base.type,
            .label => base.label orelse base.keyword,
            .macro => base.macro orelse (base.function_macro orelse base.function),
            .todo => base.todo orelse base.comment,
            .debug => base.debug orelse base.keyword_control,
            .lifetime => base.lifetime orelse base.keyword,
            .text_literal => base.text_literal orelse base.string,
            .text_uri => base.text_uri orelse base.string,
            .parameter => base.parameter orelse base.plain,
            .parameter_reference => base.parameter_reference orelse
                (base.parameter orelse base.plain),
            .tag => base.tag orelse base.keyword,
            .tag_delimiter => base.tag_delimiter orelse base.punct_bracket,
            .tag_attribute => base.tag_attribute orelse base.attribute,
            .tag_tsx => base.tag_tsx orelse (base.tag orelse base.type),
            else => @field(base, @tagName(role)),
        };
        out.set(role, color);
    }
    return out;
}

/// The terminal's own colors: the canvas, the text and the surfaces are the terminal's
/// default; the accents, the diff fills and the code are ANSI colors; a selection is a fill
/// that a terminal shows in reverse video, and the focus fill (`hover`) has no color, which a
/// terminal shows as an underline.
const TERMINAL: Preset = .{
    .name = "Terminal",
    .tone = .dark,
    .reach = .terminal_only,
    .source = .terminal,
    .colors = semantic_colors(.{
        .none = Rgba{},
        .background = TERMINAL_DEFAULT,
        .surface = TERMINAL_DEFAULT,
        .raised = TERMINAL_DEFAULT,
        .border = ANSI_16[8],
        .text = TERMINAL_DEFAULT,
        .muted = ANSI_16[8],
        .accent = ANSI_16[4],
        .tool = ANSI_16[6],
        .focus = ANSI_16[6],
        .danger = ANSI_16[1],
        .success = ANSI_16[2],
        .warning = ANSI_16[3],
        .selection = ANSI_16[7],
        .text_selection = ANSI_16[4],
        .diff_add = ANSI_16[2],
        .diff_remove = ANSI_16[1],
        .hover = TERMINAL_DEFAULT,
        .strong = TERMINAL_DEFAULT,
        .faint = ANSI_16[8],
        .scrim = TERMINAL_DEFAULT,
    }),
    .code = code_colors(.{
        .none = .{},
        .plain = TERMINAL_DEFAULT,
        .keyword = ANSI_16[5],
        .keyword_control = ANSI_16[5],
        .keyword_import = ANSI_16[5],
        .type = ANSI_16[3],
        .function = ANSI_16[4],
        .constant = ANSI_16[3],
        .constant_builtin = ANSI_16[3],
        .string = ANSI_16[2],
        .string_escape = ANSI_16[6],
        .number = ANSI_16[3],
        .boolean = ANSI_16[3],
        .comment = ANSI_16[8],
        .punctuation = TERMINAL_DEFAULT,
        .punct_bracket = TERMINAL_DEFAULT,
        .variable_builtin = ANSI_16[6],
        .property = TERMINAL_DEFAULT,
        .attribute = ANSI_16[6],
    }),
};

/// Semantic token table for canonical Targino Dark (spec 1.1 / `tokens.css`).
/// `muted` (#8d817e, recorded user decision 2026-12-22) and `warning` (#af7c55, `tokens.css:104`)
/// stay aligned with `tokens.css`; `faint` (#877f86) clears WCAG AA across primary surfaces while
/// preserving a four-step ink hierarchy (`strong > text > muted > faint`). `warning_soft` uses
/// alpha 28 (~11%) so `warning` on `warning_soft` over canvas hits 4.63:1 (>= 4.5:1 WCAG AA).
const TARGINO_TOKENS: SemanticTokens = .{
    .bg = hex("#191319"),
    .canvas = hex("#121112"),
    .surface = hex("#121112"),
    .sidebar_bg = hex("#141015"),
    .surface_2 = hex("#191319"),
    .raised = hex("#1e161f"),
    .code = hex("#121112"),
    .input = hex("#121112"),
    .bubble = hex("#191319"),
    .hover = hex("#20151f"),
    .selection = hex("#291c28"),
    .text_selection = hex("#2d1524"),
    .border = hex("#382536"),
    .border_soft = hex("#261b25"),
    .border_focus = hex("#715569"),
    .rail = hex("#382536"),
    .strong = hex("#c2adb0"),
    .text = hex("#a98d92"),
    .muted = hex("#8d817e"), // user 12-22 & tokens.css:91 (5.00:1 on canvas, 4.68:1 on raised)
    .faint = hex("#877f86"), // 4.85:1 on canvas, 4.55:1 on raised; distinct step below muted
    .ink_id = hex("#95b1c8"),
    .accent = hex("#c07585"),
    .accent_fill = hex("#995464"),
    .accent_active = hex("#7d4351"),
    .accent_ink = hex("#ffffff"),
    .accent_soft = with_alpha(hex("#995464"), 46),
    .session_current = hex("#d16d8a"),
    .tool = hex("#c58d5d"),
    .tool_soft = with_alpha(hex("#c58d5d"), 41),
    .tool_border = with_alpha(hex("#c58d5d"), 87),
    .success = hex("#82af5f"),
    .success_soft = with_alpha(hex("#82af5f"), 36),
    .warning = hex("#af7c55"), // tokens.css:104 (5.24:1 on canvas, 4.63:1 on warning_soft)
    .warning_soft = with_alpha(hex("#af7c55"), 28),
    .danger = hex("#e2786e"),
    .danger_soft = with_alpha(hex("#e2786e"), 36),
    .purple = hex("#a584b8"),
    .purple_soft = with_alpha(hex("#806292"), 46),
    .btn_primary_bg = hex("#2d1524"),
    .btn_primary_border = hex("#715569"),
    .btn_primary_fg = hex("#f0e6e8"),
    .btn_primary_hover_bg = hex("#3b1c2f"),
    .btn_primary_hover_border = hex("#946880"),
    .btn_primary_hover_fg = hex("#f8f0f2"),
    .btn_primary_kbd_bg = hex("#4d2232"),
    .btn_primary_kbd_border = hex("#8a4a5e"),
    .btn_primary_kbd_fg = hex("#f0e6e8"),
    .btn_sec_bg = hex("#1c151c"),
    .btn_sec_border = hex("#382536"),
    .btn_sec_fg = hex("#c2adb0"),
    .btn_sec_hover_bg = hex("#251a25"),
    .btn_sec_hover_border = hex("#5f4558"),
    .btn_sec_hover_fg = hex("#ede2e4"),
    .btn_subtle_fg = hex("#8d817e"),
    .btn_subtle_hover_bg = hex("#20151f"),
    .btn_subtle_hover_fg = hex("#c2adb0"),
    .btn_danger_bg = hex("#2a1514"),
    .btn_danger_border = hex("#6b2d29"),
    .btn_danger_fg = hex("#e86b5e"),
    .btn_danger_hover_bg = hex("#3b1b19"),
    .btn_danger_hover_border = hex("#9c403a"),
    .btn_danger_hover_fg = hex("#ff9489"),
    .btn_warn_bg = hex("#241b14"),
    .btn_warn_border = hex("#573d26"),
    .btn_warn_fg = hex("#c58d5d"),
    .btn_warn_hover_bg = hex("#322419"),
    .btn_warn_hover_border = hex("#825b39"),
    .btn_warn_hover_fg = hex("#deb083"),
    .toggle_off_bg = hex("#1c151c"),
    .toggle_off_border = hex("#362534"),
    .toggle_off_knob = hex("#6f6266"),
    .toggle_on_bg = hex("#3e293b"),
    .toggle_on_border = hex("#7a5b73"),
    .toggle_on_knob = hex("#f0e6e8"),
    .badge_neutral_bg = hex("#1c151c"),
    .badge_neutral_border = hex("#312130"),
    .badge_neutral_fg = hex("#9f8a8f"),
    .badge_accent_bg = hex("#251c1f"),
    .badge_accent_border = hex("#4a3137"),
    .badge_accent_fg = hex("#c88493"),
    .badge_success_bg = hex("#16231a"),
    .badge_success_border = hex("#2c4a2f"),
    .badge_success_fg = hex("#82af5f"),
    .badge_warn_bg = hex("#241b14"),
    .badge_warn_border = hex("#4e3621"),
    .badge_warn_fg = hex("#c58d5d"),
    .badge_danger_bg = hex("#2a1514"),
    .badge_danger_border = hex("#6b2d29"),
    .badge_danger_fg = hex("#e87a70"),
    .diff_add = hex("#14221d"),
    .diff_mod = hex("#261f1a"),
    .diff_del = hex("#2e151b"),
    .diff_sel_bg = hex("#2d1524"),
    .diff_sel_bar = hex("#c07585"),
    .diff_ln_color = hex("#493441"),
    .strip_fg = hex("#9a878b"),
    .ring_track = hex("#4a3746"),
    .ring_fill = hex("#968488"),
    .gauge_track = hex("#3b2a39"),
    .gauge_fill = hex("#9e9094"),
    .gauge_tick = hex("#dfd3d5"),
    .popover_bg = hex("#141114"),
    .popover_border = hex("#594456"),
    .img_chip_bg = with_alpha(hex("#995464"), 36),
    .img_chip_hover_bg = with_alpha(hex("#995464"), 56),
    .img_chip_border = hex("#4c2d37"),
    .img_chip_fg = hex("#c2adb0"), // Targino strong ink (>= 7.3:1 on img_chip_hover_bg)
    .img_chip_icon = hex("#c07585"), // Targino accent rose (harmonizes with theme, never alien blue)
};

/// Targino, the owner's theme (no third-party licence applies). The code colors are the
/// tree-sitter groups of targino.nvim (https://github.com/vallahor/targino.nvim,
/// lua/targino/init.lua at de5677577bc006752afd2ad83eaa8237bd09a18a); the UI colors are the
/// keys of the owner's Zed theme "Targino Dark Theme". The comment of each value names its
/// source key. The danger, success and warning colors have no source key: they are the
/// theme's own adaptation. The diff fills and inks are the Zed keys (user 12-01): a hunk
/// background is composited over editor.background, as Zed draws it. The scrim has no value in
/// the sources: it is the canvas, dimmed.
/// The comment and control keyword colors are dark on purpose and stay as the source has them.
const TARGINO: Preset = .{
    .name = "Targino",
    .tone = .dark,
    .panel_fill = .background,
    .title_fill = .title_bar,
    .session_current_ink = hex("#d16d8a"),
    .diff_add_gutter = hex("#213f1c"),
    .diff_remove_gutter = hex("#502533"),
    .diff_selection_bg = hex("#2d1524"), // nvim Visual bg (init.lua:77)
    .diff_line_number = hex("#493441"), // zed editor.line_number
    .diff_add_ink = hex("#1a563f"), // zed version_control.added
    .diff_remove_ink = hex("#9d2640"), // zed version_control.deleted
    .diff_fills = .preset,
    .notice_success_border = hex("#887589"),
    .semantic_tokens = TARGINO_TOKENS,
    // User decision 12-02 (Option A). The window background outside the panes (the title bar,
    // the tab strip, the gutters) is the title bar color of the reference Targino
    // (src/themes/presets.odin:123 at a0301b53d, zed title_bar.background #191319). The
    // active tab takes the content background (user 12-02: the tab and the pane under it are
    // one surface). No pane outline and no tab outline.
    .colors = semantic_colors(.{
        .none = Rgba{},
        .background = hex("#121112"), // zed background and panel.background
        .input = hex("#121112"), // zed editor.background
        .code = hex("#121112"),
        .bubble = hex("#191319"), // zed elevated_surface.background
        .surface = hex("#121112"), // zed panel.background
        .raised = hex("#191319"), // zed elevated_surface.background
        .title_bar = hex("#191319"), // zed title_bar.background
        .tab_bar = hex("#191319"), // zed tab_bar.background
        .tab_active = hex("#121112"), // the content background (user 12-02)
        .border = hex("#382536"), // zed border
        .border_variant = hex("#382536"), // repeats border
        .border_focus = hex("#715569"), // zed panel.focused_border
        .text = hex("#a98d92"), // zed text
        .muted = hex("#8d817e"), // user 12-22: 5.0:1 on the canvas (zed text.muted is 3.97:1)
        .accent = hex("#995464"), // zed text.accent
        // User 12-22 (docs/lessons/decisions/targino-readable-ink-option-a.md): 5.5:1 on the
        // canvas; white is 5.5:1 on the accent fill and 7.5:1 on the pressed fill.
        .accent_text = hex("#c07585"),
        .accent_ink = hex("#ffffff"),
        .accent_active = hex("#7d4351"),
        .tool = hex("#c58d5d"), // nvim @function warm amber (6.59:1 on canvas)
        .focus = hex("#a98d92"), // zed text: a focus ring (border.focused is too faint)
        .danger = hex("#e2786e"), // warm coral-red (spec 1.1: never pink on danger)
        .success = hex("#82af5f"),
        .warning = hex("#af7c55"),
        .selection = hex("#291c28"), // zed element.selected
        // zed element.selection_background; nvim Visual bg (init.lua:77)
        .text_selection = hex("#2d1524"),
        .diff_add = hex("#14221d"), // zed editor.diff_hunk.added.background #1a563f40
        .diff_remove = hex("#2e151b"), // zed editor.diff_hunk.deleted.background #9d264033
        .hover = hex("#20151f"), // zed element.hover
        .strong = hex("#c2adb0"), // zed terminal.bright_foreground
        .faint = hex("#5d595d"), // zed icon.disabled, text.disabled (matches GUI goldens & TUI)
        .scrim = with_alpha(hex("#121112"), 0xa0),
        .line_number = hex("#493441"), // nvim LineNr, LineNrAbove, LineNrBelow (init.lua:42-44)
        .line_number_active = hex("#a1495c"), // nvim CursorLineNr fg (init.lua:45)
        .line_active_bg = hex("#291c28"), // nvim CursorLine, CursorLineNr bg (init.lua:27,45)
    }),
    .code = code_colors(.{
        .none = .{},
        .plain = hex("#a98d92"), // nvim Normal, @variable (init.lua:14,214)
        .keyword = hex("#a1495c"), // nvim @keyword, @keyword.function (init.lua:208-209)
        .keyword_control = hex("#794966"), // nvim @keyword.return/.conditional/.repeat (210,250)
        .keyword_import = hex("#96674e"), // nvim @keyword.import/@include/@define (200-203,259)
        .type = hex("#806292"), // nvim @type, @type.builtin, @constructor (225,227-229,234)
        .function = hex("#c58d5d"), // nvim @function/.call/.builtin/@method (230,232,264-265)
        .constant = hex("#a8899c"), // nvim @constant, @constant.macro (init.lua:243,245)
        .constant_builtin = hex("#9b668f"), // nvim @constant.builtin (init.lua:244)
        .string = hex("#b16d8a"), // nvim @string, @character, @string.regex (init.lua:202,204-205)
        .string_escape = hex("#794966"), // nvim @string.escape (init.lua:206)
        .number = hex("#d16d8a"), // nvim @number, @float (init.lua:240-241)
        .boolean = hex("#d16d8a"), // nvim @boolean (init.lua:242)
        .comment = hex("#445544"), // nvim @comment (init.lua:263)
        .punctuation = hex("#794966"), // nvim @punctuation.delimiter, .special (init.lua:246,248)
        .punct_bracket = hex("#95667c"), // nvim @punctuation.bracket (init.lua:247)
        .variable_builtin = hex("#806292"), // nvim @variable.builtin (init.lua:215)
        .property = hex("#926c83"), // nvim @property, @field, @variable.member (216,235-237)
        .attribute = hex("#a8899c"), // nvim @attribute (init.lua:219)
        .operator = hex("#794966"), // nvim @operator (init.lua:249)
        .keyword_operator = hex("#794966"), // nvim @keyword.operator (init.lua:212)
        .keyword_directive = hex("#95667c"), // nvim @keyword.directive (init.lua:213)
        .punct_delimiter = hex("#794966"), // nvim @punctuation.delimiter (init.lua:246)
        .punct_special = hex("#794966"), // nvim @punctuation.special (init.lua:248)
        .string_special = hex("#95667c"), // nvim @string.special (init.lua:207)
        .function_macro = hex("#9b668f"), // nvim @function.macro (init.lua:231)
        .namespace = hex("#8f5e7b"), // nvim @namespace (init.lua:224)
        .module = hex("#806292"), // nvim @module (init.lua:226)
        .label = hex("#96516e"), // nvim @label (init.lua:256)
        .macro = hex("#926c83"), // nvim @macro (init.lua:257)
        .todo = hex("#af655a"), // nvim @todo (init.lua:258)
        .debug = hex("#794966"), // nvim @debug (init.lua:260)
        .lifetime = hex("#9b668f"), // nvim @storageclass.lifetime (init.lua:262)
        .text_literal = hex("#9f8d8c"), // nvim @text.literal (init.lua:267)
        .text_uri = hex("#b16d8a"), // nvim @text.uri (init.lua:223)
        .parameter = hex("#a98d92"), // nvim @variable.parameter (init.lua:238)
        .parameter_reference = hex("#9f8d8c"), // nvim @variable.parameter.reference (init.lua:239)
        .tag = hex("#a1495c"), // nvim @tag, @tag.builtin (init.lua:270-271)
        .tag_delimiter = hex("#95667c"), // nvim @tag.delimiter (init.lua:217)
        .tag_attribute = hex("#926c83"), // nvim @tag.attribute (init.lua:273)
        .tag_tsx = hex("#c58d5d"), // nvim @tag.tsx (init.lua:272)
    }),
};

/// Semantic token table for canonical Classic Dark (spec 1.1 / `tokens.css`).
/// `muted` (#8f9891) matches `tokens.css` (6.20:1 on canvas, 5.07:1 on selection). `faint`
/// (#7d8683 vs `tokens.css` #626966 at 3.28:1) is lifted to hit WCAG AA (>= 4.5:1 on canvas,
/// surface_2, and raised) while staying cleanly below `muted`; `accent_active` (#3a5b82 vs
/// `tokens.css` #5685bd) keeps white `accent_ink` at 7.0:1 instead of 3.83:1.
const CLASSIC_DARK_TOKENS: SemanticTokens = .{
    .bg = hex("#060706"),
    .canvas = hex("#0f1516"),
    .surface = hex("#0f1516"),
    .sidebar_bg = hex("#0c1112"),
    .surface_2 = hex("#131a1b"),
    .raised = hex("#161c1d"),
    .code = hex("#0b1011"),
    .input = hex("#0b0e0e"),
    .bubble = hex("#1b2022"),
    .hover = hex("#192021"),
    .selection = hex("#1f2829"),
    .text_selection = hex("#1c2f44"),
    .border = hex("#22292a"),
    .border_soft = hex("#1a2122"),
    .border_focus = hex("#3b4648"),
    .rail = hex("#262e30"),
    .strong = hex("#e3eae3"),
    .text = hex("#c8cac6"),
    .muted = hex("#8f9891"), // tokens.css (6.20:1 on canvas, 5.07:1 on selection)
    .faint = hex("#7d8683"), // lifted from tokens.css #626966 (4.92:1 canvas, 4.61:1 raised)
    .ink_id = hex("#7eb0eb"),
    .accent = hex("#6ca0e0"),
    .accent_fill = hex("#47688f"),
    .accent_active = hex("#3a5b82"), // darkened from #5685bd so white ink hits 7.0:1 >= 4.5:1
    .accent_ink = hex("#ffffff"),
    .accent_soft = with_alpha(hex("#6ca0e0"), 36),
    .session_current = hex("#6ca0e0"),
    .tool = hex("#5cbec8"),
    .tool_soft = with_alpha(hex("#5cbec8"), 36),
    .tool_border = with_alpha(hex("#5cbec8"), 87),
    .success = hex("#4ba86e"),
    .success_soft = with_alpha(hex("#4ba86e"), 36),
    .warning = hex("#d6a038"),
    .warning_soft = with_alpha(hex("#d6a038"), 36),
    .danger = hex("#d67670"),
    .danger_soft = with_alpha(hex("#d67670"), 36),
    .purple = hex("#a58cd4"),
    .purple_soft = with_alpha(hex("#a58cd4"), 36),
    .btn_primary_bg = hex("#1a2838"),
    .btn_primary_border = hex("#43668c"),
    .btn_primary_fg = hex("#e3edf8"),
    .btn_primary_hover_bg = hex("#22354a"),
    .btn_primary_hover_border = hex("#6ca0e0"),
    .btn_primary_hover_fg = hex("#f3f7fc"),
    .btn_primary_kbd_bg = hex("#263d57"),
    .btn_primary_kbd_border = hex("#5580b0"),
    .btn_primary_kbd_fg = hex("#e3edf8"),
    .btn_sec_bg = hex("#141c1d"),
    .btn_sec_border = hex("#262f31"),
    .btn_sec_fg = hex("#c8cac6"),
    .btn_sec_hover_bg = hex("#1c2526"),
    .btn_sec_hover_border = hex("#3d4b4d"),
    .btn_sec_hover_fg = hex("#edf2ed"),
    .btn_subtle_fg = hex("#8f9891"),
    .btn_subtle_hover_bg = hex("#192021"),
    .btn_subtle_hover_fg = hex("#e3eae3"),
    .btn_danger_bg = hex("#291615"),
    .btn_danger_border = hex("#63302c"),
    .btn_danger_fg = hex("#e86f64"),
    .btn_danger_hover_bg = hex("#3a1d1b"),
    .btn_danger_hover_border = hex("#94443e"),
    .btn_danger_hover_fg = hex("#ff9b92"),
    .btn_warn_bg = hex("#241e12"),
    .btn_warn_border = hex("#59461f"),
    .btn_warn_fg = hex("#d6a038"),
    .btn_warn_hover_bg = hex("#302817"),
    .btn_warn_hover_border = hex("#82652a"),
    .btn_warn_hover_fg = hex("#e6ba63"),
    .toggle_off_bg = hex("#151c1d"),
    .toggle_off_border = hex("#263032"),
    .toggle_off_knob = hex("#6e7872"),
    .toggle_on_bg = hex("#26384a"),
    .toggle_on_border = hex("#557ca6"),
    .toggle_on_knob = hex("#ebf2fa"),
    .badge_neutral_bg = hex("#151c1d"),
    .badge_neutral_border = hex("#252e30"),
    .badge_neutral_fg = hex("#98a29b"),
    .badge_accent_bg = hex("#182330"),
    .badge_accent_border = hex("#314b69"),
    .badge_accent_fg = hex("#7eb0eb"),
    .badge_success_bg = hex("#13241a"),
    .badge_success_border = hex("#264d36"),
    .badge_success_fg = hex("#4ba86e"),
    .badge_warn_bg = hex("#241e12"),
    .badge_warn_border = hex("#4d3c1c"),
    .badge_warn_fg = hex("#d6a038"),
    .badge_danger_bg = hex("#261818"),
    .badge_danger_border = hex("#54302e"),
    .badge_danger_fg = hex("#d67670"),
    .diff_add = hex("#14221c"),
    .diff_mod = hex("#241f18"),
    .diff_del = hex("#201b1b"),
    .diff_sel_bg = hex("#1c2a3a"),
    .diff_sel_bar = hex("#6ca0e0"),
    .diff_ln_color = hex("#626966"),
    .strip_fg = hex("#8f9891"),
    .ring_track = hex("#263133"),
    .ring_fill = hex("#8f9891"),
    .gauge_track = hex("#222d2f"),
    .gauge_fill = hex("#8f9891"),
    .gauge_tick = hex("#dce4de"),
    .popover_bg = hex("#0f1516"),
    .popover_border = hex("#2e3a3d"),
    .img_chip_bg = with_alpha(hex("#6ca0e0"), 36),
    .img_chip_hover_bg = with_alpha(hex("#6ca0e0"), 56),
    .img_chip_border = hex("#314b69"),
    .img_chip_fg = hex("#9cc0eb"),
    .img_chip_icon = hex("#6ca0e0"),
};

/// Canonical Classic Dark preset (Everforest / Slate, spec 1.1).
pub const CLASSIC_DARK: Preset = .{
    .name = "Classic Dark",
    .tone = .dark,
    .panel_fill = .background,
    .title_fill = .title_bar,
    .session_current_ink = hex("#6ca0e0"),
    .diff_add_gutter = hex("#1d3b2b"),
    .diff_remove_gutter = hex("#462324"),
    .diff_selection_bg = hex("#1c2a3a"),
    .diff_line_number = hex("#626966"),
    .diff_add_ink = hex("#4ba86e"),
    .diff_remove_ink = hex("#d67670"),
    .diff_fills = .preset,
    .semantic_tokens = CLASSIC_DARK_TOKENS,
    .colors = semantic_colors(.{
        .none = Rgba{},
        .background = hex("#0f1516"),
        .surface = hex("#0f1516"),
        .raised = hex("#161c1d"),
        .title_bar = hex("#060706"),
        .tab_bar = hex("#060706"),
        .tab_active = hex("#0f1516"),
        .input = hex("#0b0e0e"),
        .code = hex("#0b1011"),
        .bubble = hex("#1b2022"),
        .border = hex("#22292a"),
        .border_variant = hex("#1a2122"),
        .border_focus = hex("#3b4648"),
        .text = hex("#c8cac6"),
        .muted = hex("#8f9891"),
        .accent = hex("#47688f"),
        .accent_text = hex("#6ca0e0"),
        .accent_ink = hex("#ffffff"),
        .accent_active = hex("#3a5b82"),
        .tool = hex("#5cbec8"),
        .focus = hex("#6ca0e0"),
        .danger = hex("#d67670"),
        .success = hex("#4ba86e"),
        .warning = hex("#d6a038"),
        .selection = hex("#1f2829"),
        .text_selection = hex("#1c2f44"),
        .diff_add = hex("#14221c"),
        .diff_remove = hex("#201b1b"),
        .hover = hex("#192021"),
        .strong = hex("#e3eae3"),
        .faint = hex("#7d8683"),
        .scrim = with_alpha(hex("#060706"), 0xa0),
        .line_number = hex("#626966"),
        .line_number_active = hex("#6ca0e0"),
        .line_active_bg = hex("#192021"),
    }),
    .code = code_colors(.{
        .none = .{},
        .plain = hex("#c8cac6"),
        .keyword = hex("#a58cd4"),
        .keyword_control = hex("#a58cd4"),
        .keyword_import = hex("#5cbec8"),
        .type = hex("#d6a038"),
        .function = hex("#6ca0e0"),
        .constant = hex("#5cbec8"),
        .constant_builtin = hex("#a58cd4"),
        .string = hex("#4ba86e"),
        .string_escape = hex("#d6a038"),
        .number = hex("#d6a038"),
        .boolean = hex("#d6a038"),
        .comment = hex("#626966"),
        .punctuation = hex("#8f9891"),
        .punct_bracket = hex("#c8cac6"),
        .variable_builtin = hex("#5cbec8"),
        .property = hex("#7eb0eb"),
        .attribute = hex("#a58cd4"),
    }),
};

/// Semantic token table for canonical Ymir Light (spec 1.1 / `tokens.css`).
/// `muted` (#58635b) matches `tokens.css` (5.92:1 on canvas, 4.83:1 on selection). `faint`
/// (#5f6a62 vs #636e66 at 4.40:1 on raised), `accent` (#2560a8 vs #2c6cb8), `tool` (#8e521e vs
/// #9a5b25), and `danger` (#ab3c36 vs #bc4842) are darkened slightly so raised-surface text and
/// soft-pill badges pass WCAG AA (>= 4.5:1) on Ymir Light canvas (#f7f9f6).
const YMIR_LIGHT_TOKENS: SemanticTokens = .{
    .bg = hex("#ebeee8"),
    .canvas = hex("#f7f9f6"),
    .surface = hex("#f7f9f6"),
    .sidebar_bg = hex("#f2f4f7"),
    .surface_2 = hex("#eff3ee"),
    .raised = hex("#e6ebe5"),
    .code = hex("#eef2ec"),
    .input = hex("#ffffff"),
    .bubble = hex("#e6ece6"),
    .hover = hex("#e5ebe4"),
    .selection = hex("#dce4de"),
    .text_selection = hex("#c5daf2"),
    .border = hex("#cfd6cf"),
    .border_soft = hex("#dce2dc"),
    .border_focus = hex("#93a397"),
    .rail = hex("#c4ccc5"),
    .strong = hex("#121714"),
    .text = hex("#272e29"),
    .muted = hex("#58635b"), // tokens.css (5.92:1 on canvas, 4.83:1 on selection)
    .faint = hex("#5f6a62"), // darkened from tokens.css #636e66 (5.36:1 canvas, 4.67:1 raised)
    .ink_id = hex("#2e5c8a"),
    .accent = hex("#2560a8"), // WCAG AA >= 4.5:1 on accent_soft (darkened from #2c6cb8)
    .accent_fill = hex("#2560a8"),
    .accent_active = hex("#205494"),
    .accent_ink = hex("#ffffff"),
    .accent_soft = with_alpha(hex("#2560a8"), 31),
    .session_current = hex("#2560a8"),
    .tool = hex("#8e521e"), // WCAG AA >= 4.5:1 on tool_soft (darkened from #9a5b25)
    .tool_soft = with_alpha(hex("#8e521e"), 31),
    .tool_border = with_alpha(hex("#8e521e"), 77),
    .success = hex("#1f6e3f"),
    .success_soft = with_alpha(hex("#1f6e3f"), 31),
    .warning = hex("#8f5c0e"),
    .warning_soft = with_alpha(hex("#a87314"), 36),
    .danger = hex("#ab3c36"), // WCAG AA >= 4.5:1 on danger_soft (darkened from #bc4842)
    .danger_soft = with_alpha(hex("#ab3c36"), 31),
    .purple = hex("#7a46a8"),
    .purple_soft = with_alpha(hex("#7a46a8"), 31),
    .btn_primary_bg = hex("#e3edf9"),
    .btn_primary_border = hex("#6697cf"),
    .btn_primary_fg = hex("#1d4e89"),
    .btn_primary_hover_bg = hex("#d3e3f6"),
    .btn_primary_hover_border = hex("#2c6cb8"),
    .btn_primary_hover_fg = hex("#143a68"),
    .btn_primary_kbd_bg = hex("#2c6cb8"),
    .btn_primary_kbd_border = hex("#2c6cb8"),
    .btn_primary_kbd_fg = hex("#ffffff"),
    .btn_sec_bg = hex("#ffffff"),
    .btn_sec_border = hex("#cfd6cf"),
    .btn_sec_fg = hex("#272e29"),
    .btn_sec_hover_bg = hex("#edf2ec"),
    .btn_sec_hover_border = hex("#93a397"),
    .btn_sec_hover_fg = hex("#121714"),
    .btn_subtle_fg = hex("#58635b"),
    .btn_subtle_hover_bg = hex("#e5ebe4"),
    .btn_subtle_hover_fg = hex("#121714"),
    .btn_danger_bg = hex("#fdeceb"),
    .btn_danger_border = hex("#e5a9a4"),
    .btn_danger_fg = hex("#bf2e24"),
    .btn_danger_hover_bg = hex("#fadad7"),
    .btn_danger_hover_border = hex("#cf6b63"),
    .btn_danger_hover_fg = hex("#991e16"),
    .btn_warn_bg = hex("#f8eedc"),
    .btn_warn_border = hex("#dbb777"),
    .btn_warn_fg = hex("#87590e"),
    .btn_warn_hover_bg = hex("#f2e2c6"),
    .btn_warn_hover_border = hex("#a87314"),
    .btn_warn_hover_fg = hex("#664208"),
    .toggle_off_bg = hex("#dde2da"),
    .toggle_off_border = hex("#c2cbc0"),
    .toggle_off_knob = hex("#6f786e"),
    .toggle_on_bg = hex("#3d526b"),
    .toggle_on_border = hex("#2c3f55"),
    .toggle_on_knob = hex("#ffffff"),
    .badge_neutral_bg = hex("#eef2ec"),
    .badge_neutral_border = hex("#cfd6cf"),
    .badge_neutral_fg = hex("#4b554e"),
    .badge_accent_bg = hex("#e4eef9"),
    .badge_accent_border = hex("#bfd4ee"),
    .badge_accent_fg = hex("#1f5394"),
    .badge_success_bg = hex("#e3f2e8"),
    .badge_success_border = hex("#b3dac0"),
    .badge_success_fg = hex("#226b41"),
    .badge_warn_bg = hex("#f8eedc"),
    .badge_warn_border = hex("#e1c48b"),
    .badge_warn_fg = hex("#87590e"),
    .badge_danger_bg = hex("#fae8e7"),
    .badge_danger_border = hex("#e3b0ad"),
    .badge_danger_fg = hex("#9f2d27"),
    .diff_add = hex("#e1f1e6"),
    .diff_mod = hex("#f7edd4"),
    .diff_del = hex("#f6e2e1"),
    .diff_sel_bg = hex("#e2ecf8"),
    .diff_sel_bar = hex("#2c6cb8"),
    .diff_ln_color = hex("#64748b"),
    .strip_fg = hex("#58635b"),
    .ring_track = hex("#d4dcd4"),
    .ring_fill = hex("#526158"),
    .gauge_track = hex("#d9e0d9"),
    .gauge_fill = hex("#58635b"),
    .gauge_tick = hex("#121714"),
    .popover_bg = hex("#ffffff"),
    .popover_border = hex("#c4ccc5"),
    .img_chip_bg = hex("#e8f0fa"),
    .img_chip_hover_bg = hex("#d9e7f7"),
    .img_chip_border = hex("#c1d5ee"),
    .img_chip_fg = hex("#1d4e89"),
    .img_chip_icon = hex("#2c6cb8"),
};

/// Canonical Ymir Light preset (spec 1.1).
pub const YMIR_LIGHT: Preset = .{
    .name = "Ymir Light",
    .tone = .light,
    .panel_fill = .background,
    .title_fill = .title_bar,
    .session_current_ink = hex("#2560a8"),
    .diff_add_gutter = hex("#c7e7d0"),
    .diff_remove_gutter = hex("#efc7c4"),
    .diff_selection_bg = hex("#e2ecf8"),
    .diff_line_number = hex("#64748b"),
    .diff_add_ink = hex("#1f6e3f"),
    .diff_remove_ink = hex("#ab3c36"),
    .diff_fills = .preset,
    .semantic_tokens = YMIR_LIGHT_TOKENS,
    .colors = semantic_colors(.{
        .none = Rgba{},
        .background = hex("#f7f9f6"),
        .surface = hex("#f7f9f6"),
        .raised = hex("#e6ebe5"),
        .title_bar = hex("#ebeee8"),
        .tab_bar = hex("#ebeee8"),
        .tab_active = hex("#f7f9f6"),
        .input = hex("#ffffff"),
        .code = hex("#eef2ec"),
        .bubble = hex("#e6ece6"),
        .border = hex("#cfd6cf"),
        .border_variant = hex("#dce2dc"),
        .border_focus = hex("#93a397"),
        .text = hex("#272e29"),
        .muted = hex("#58635b"),
        .accent = hex("#2560a8"),
        .accent_text = hex("#2560a8"),
        .accent_ink = hex("#ffffff"),
        .accent_active = hex("#205494"),
        .tool = hex("#8e521e"),
        .focus = hex("#2560a8"),
        .danger = hex("#ab3c36"),
        .success = hex("#1f6e3f"),
        .warning = hex("#8f5c0e"),
        .selection = hex("#dce4de"),
        .text_selection = hex("#c5daf2"),
        .diff_add = hex("#e1f1e6"),
        .diff_remove = hex("#f6e2e1"),
        .hover = hex("#e5ebe4"),
        .strong = hex("#121714"),
        .faint = hex("#5f6a62"),
        .scrim = with_alpha(hex("#121714"), 0x50),
        .line_number = hex("#64748b"),
        .line_number_active = hex("#2560a8"),
        .line_active_bg = hex("#e5ebe4"),
    }),
    .code = code_colors(.{
        .none = .{},
        .plain = hex("#272e29"),
        .keyword = hex("#7a46a8"),
        .keyword_control = hex("#7a46a8"),
        .keyword_import = hex("#9a5b25"),
        .type = hex("#2e5c8a"),
        .function = hex("#2c6cb8"),
        .constant = hex("#9a5b25"),
        .constant_builtin = hex("#7a46a8"),
        .string = hex("#1f6e3f"),
        .string_escape = hex("#8f5c0e"),
        .number = hex("#9a5b25"),
        .boolean = hex("#9a5b25"),
        .comment = hex("#636e66"),
        .punctuation = hex("#58635b"),
        .punct_bracket = hex("#272e29"),
        .variable_builtin = hex("#2e5c8a"),
        .property = hex("#2c6cb8"),
        .attribute = hex("#7a46a8"),
    }),
};

/// The colors of one Catppuccin flavor, by their names in palette.json.
pub const CatppuccinPalette = struct {
    rosewater: Rgba,
    pink: Rgba,
    mauve: Rgba,
    red: Rgba,
    peach: Rgba,
    yellow: Rgba,
    green: Rgba,
    blue: Rgba,
    lavender: Rgba,
    text: Rgba,
    subtext0: Rgba,
    overlay2: Rgba,
    overlay1: Rgba,
    overlay0: Rgba,
    surface1: Rgba,
    base: Rgba,
    mantle: Rgba,
    crust: Rgba,
};

/// Catppuccin (MIT): https://github.com/catppuccin/palette/blob/
/// 07d02aa110ef9eb7e7427afca5c73ba9cf7f8ebd/palette.json (v1.8.0), the four flavors.
const CATPPUCCIN_MOCHA: CatppuccinPalette = .{
    .rosewater = hex("#f5e0dc"),
    .pink = hex("#f5c2e7"),
    .mauve = hex("#cba6f7"),
    .red = hex("#f38ba8"),
    .peach = hex("#fab387"),
    .yellow = hex("#f9e2af"),
    .green = hex("#a6e3a1"),
    .blue = hex("#89b4fa"),
    .lavender = hex("#b4befe"),
    .text = hex("#cdd6f4"),
    .subtext0 = hex("#a6adc8"),
    .overlay2 = hex("#9399b2"),
    .overlay1 = hex("#7f849c"),
    .overlay0 = hex("#6c7086"),
    .surface1 = hex("#45475a"),
    .base = hex("#1e1e2e"),
    .mantle = hex("#181825"),
    .crust = hex("#11111b"),
};

const CATPPUCCIN_MACCHIATO: CatppuccinPalette = .{
    .rosewater = hex("#f4dbd6"),
    .pink = hex("#f5bde6"),
    .mauve = hex("#c6a0f6"),
    .red = hex("#ed8796"),
    .peach = hex("#f5a97f"),
    .yellow = hex("#eed49f"),
    .green = hex("#a6da95"),
    .blue = hex("#8aadf4"),
    .lavender = hex("#b7bdf8"),
    .text = hex("#cad3f5"),
    .subtext0 = hex("#a5adcb"),
    .overlay2 = hex("#939ab7"),
    .overlay1 = hex("#8087a2"),
    .overlay0 = hex("#6e738d"),
    .surface1 = hex("#494d64"),
    .base = hex("#24273a"),
    .mantle = hex("#1e2030"),
    .crust = hex("#181926"),
};

const CATPPUCCIN_FRAPPE: CatppuccinPalette = .{
    .rosewater = hex("#f2d5cf"),
    .pink = hex("#f4b8e4"),
    .mauve = hex("#ca9ee6"),
    .red = hex("#e78284"),
    .peach = hex("#ef9f76"),
    .yellow = hex("#e5c890"),
    .green = hex("#a6d189"),
    .blue = hex("#8caaee"),
    .lavender = hex("#babbf1"),
    .text = hex("#c6d0f5"),
    .subtext0 = hex("#a5adce"),
    .overlay2 = hex("#949cbb"),
    .overlay1 = hex("#838ba7"),
    .overlay0 = hex("#737994"),
    .surface1 = hex("#51576d"),
    .base = hex("#303446"),
    .mantle = hex("#292c3c"),
    .crust = hex("#232634"),
};

const CATPPUCCIN_LATTE: CatppuccinPalette = .{
    .rosewater = hex("#dc8a78"),
    .pink = hex("#ea76cb"),
    .mauve = hex("#8839ef"),
    .red = hex("#d20f39"),
    .peach = hex("#fe640b"),
    .yellow = hex("#df8e1d"),
    .green = hex("#40a02b"),
    .blue = hex("#1e66f5"),
    .lavender = hex("#7287fd"),
    .text = hex("#4c4f69"),
    .subtext0 = hex("#6c6f85"),
    .overlay2 = hex("#7c7f93"),
    .overlay1 = hex("#8c8fa1"),
    .overlay0 = hex("#9ca0b0"),
    .surface1 = hex("#bcc0cc"),
    .base = hex("#eff1f5"),
    .mantle = hex("#e6e9ef"),
    .crust = hex("#dce0e8"),
};

/// The Catppuccin rule, from its style guide (docs/style-guide.md of catppuccin/catppuccin):
/// the canvas is `base`, panes `mantle`, surface elements `surface0` and `surface1`, the
/// divider and hot border `text` at 9 and 23 percent over `mantle`, the body text `text`,
/// labels `subtext0`, links `blue`, the focus ring `blue` at 60 percent over `mantle`,
/// the cursor `rosewater`, success `green`, warnings `yellow`,
/// errors `red`, the selection `overlay2` at 25 % (the guide: 20 to 30 %), the scrim
/// `crust`. The code: keywords `mauve`, strings `green`, escape sequences `pink`, numbers,
/// booleans and constants `peach`, types and attributes `yellow`, functions `blue`, builtins
/// `red`, properties `lavender`, comments, punctuation and brackets `overlay2`, the rest
/// `text`. The guide has no value for
/// the hover fill, the selected text of an input and the diff fills: they are `overlay2` at
/// 10 % (below the selection, so the two stay apart in Latte too), `overlay2` at 40 %, and
/// `green` and `red` at 15 %.
fn catppuccin(palette: CatppuccinPalette, name: []const u8, tone: Tone) Preset {
    return .{
        .name = name,
        .tone = tone,
        .colors = semantic_colors(.{
            .none = Rgba{},
            .background = palette.base,
            .surface = palette.mantle,
            .raised = palette.surface1,
            .border = mix(palette.mantle, palette.text, 9),
            .text = palette.text,
            .muted = palette.subtext0,
            .accent = palette.blue,
            .tool = if (tone == .light) palette.mauve else palette.lavender,
            .focus = mix(palette.mantle, palette.blue, 60),
            .border_focus = mix(palette.mantle, palette.text, 23),
            .faint_text = palette.overlay2,
            .input = mix(palette.crust, palette.mantle, 50),
            .danger = palette.red,
            .success = palette.green,
            .warning = palette.yellow,
            .selection = mix(palette.base, palette.overlay2, 25),
            .text_selection = mix(palette.base, palette.overlay2, 40),
            .diff_add = mix(palette.base, palette.green, 15),
            .diff_remove = mix(palette.base, palette.red, 15),
            .hover = mix(palette.base, palette.overlay2, 10),
            .strong = palette.rosewater,
            .faint = palette.overlay0,
            .scrim = with_alpha(palette.crust, 0xa0),
        }),
        .code = code_colors(.{
            .none = .{},
            .plain = palette.text,
            .keyword = palette.mauve,
            .keyword_control = palette.mauve,
            .keyword_import = palette.mauve,
            .type = palette.yellow,
            .function = palette.blue,
            .constant = palette.peach,
            .constant_builtin = palette.peach,
            .string = palette.green,
            .string_escape = palette.pink,
            .number = palette.peach,
            .boolean = palette.peach,
            .comment = palette.overlay2,
            .punctuation = palette.overlay2,
            .punct_bracket = palette.overlay2,
            .variable_builtin = palette.red,
            .property = palette.lavender,
            .attribute = palette.yellow,
        }),
    };
}

/// The colors of one Rosé Pine variant, by their names in the source.
pub const RosePinePalette = struct {
    base: Rgba,
    surface: Rgba,
    overlay: Rgba,
    muted: Rgba,
    subtle: Rgba,
    text: Rgba,
    love: Rgba,
    gold: Rgba,
    rose: Rgba,
    pine: Rgba,
    foam: Rgba,
    iris: Rgba,
    highlight_low: Rgba,
    highlight_med: Rgba,
};

/// Rosé Pine (MIT): https://github.com/rose-pine/neovim/blob/
/// ff483051a47e27d84bdef47703538df1ed9f4a47/lua/rose-pine/palette.lua, the variants main,
/// moon and dawn.
const ROSE_PINE_MAIN: RosePinePalette = .{
    .base = hex("#191724"),
    .surface = hex("#1f1d2e"),
    .overlay = hex("#26233a"),
    .muted = hex("#6e6a86"),
    .subtle = hex("#908caa"),
    .text = hex("#e0def4"),
    .love = hex("#eb6f92"),
    .gold = hex("#f6c177"),
    .rose = hex("#ebbcba"),
    .pine = hex("#31748f"),
    .foam = hex("#9ccfd8"),
    .iris = hex("#c4a7e7"),
    .highlight_low = hex("#21202e"),
    .highlight_med = hex("#403d52"),
};

const ROSE_PINE_MOON: RosePinePalette = .{
    .base = hex("#232136"),
    .surface = hex("#2a273f"),
    .overlay = hex("#393552"),
    .muted = hex("#6e6a86"),
    .subtle = hex("#908caa"),
    .text = hex("#e0def4"),
    .love = hex("#eb6f92"),
    .gold = hex("#f6c177"),
    .rose = hex("#ea9a97"),
    .pine = hex("#3e8fb0"),
    .foam = hex("#9ccfd8"),
    .iris = hex("#c4a7e7"),
    .highlight_low = hex("#2a283e"),
    .highlight_med = hex("#44415a"),
};

const ROSE_PINE_DAWN: RosePinePalette = .{
    .base = hex("#faf4ed"),
    .surface = hex("#fffaf3"),
    .overlay = hex("#f2e9e1"),
    .muted = hex("#9893a5"),
    .subtle = hex("#797593"),
    .text = hex("#464261"),
    .love = hex("#b4637a"),
    .gold = hex("#ea9d34"),
    .rose = hex("#d7827e"),
    .pine = hex("#286983"),
    .foam = hex("#56949f"),
    .iris = hex("#907aa9"),
    .highlight_low = hex("#f4ede8"),
    .highlight_med = hex("#dfdad9"),
};

/// The Rosé Pine rule, from the groups of rose-pine/neovim at the same commit
/// (lua/rose-pine/config.lua and lua/rose-pine.lua): the canvas is `base` (Normal), panels
/// `surface` (groups.panel), raised elements `overlay` (PmenuSel), the border `muted`
/// (groups.border), the text `text`, the dim text `subtle` (Pmenu, StatusLine), the faint
/// text `muted` (NonText), the link `iris` (groups.link), errors `love`, warnings `gold`,
/// success and additions `foam` (groups.git_add), the selection `iris` at 15 % (Visual), the
/// hover `highlight_low`, the selected text of an input `highlight_med`, the diff fills
/// `foam` and `love` at 20 % (DiffAdd, DiffDelete). The code: keywords and control keywords
/// `pine`, types and properties `foam`, functions and booleans `rose`, strings, numbers and
/// constants `gold`, escape sequences `pine`, builtin constants and variables `love`,
/// attributes `iris`, comments, punctuation and brackets `subtle`, the rest `text`. The
/// sources have no focus ring or strong text: they are `rose` and
/// `text`; the scrim is `base`, dimmed.
fn rose_pine(palette: RosePinePalette, name: []const u8, tone: Tone) Preset {
    return .{
        .name = name,
        .tone = tone,
        .colors = semantic_colors(.{
            .none = Rgba{},
            .background = palette.base,
            .surface = palette.surface,
            .raised = palette.overlay,
            .border = palette.muted,
            .text = palette.text,
            .muted = palette.subtle,
            .accent = palette.iris,
            .tool = if (tone == .light) palette.pine else palette.foam,
            .focus = palette.rose,
            .danger = palette.love,
            .success = palette.foam,
            .warning = palette.gold,
            .selection = mix(palette.base, palette.iris, 15),
            .text_selection = palette.highlight_med,
            .diff_add = mix(palette.base, palette.foam, 20),
            .diff_remove = mix(palette.base, palette.love, 20),
            .hover = palette.highlight_low,
            .strong = palette.text,
            .faint = palette.muted,
            .scrim = with_alpha(palette.base, 0xa0),
        }),
        .code = code_colors(.{
            .none = .{},
            .plain = palette.text,
            .keyword = palette.pine,
            .keyword_control = palette.pine,
            .keyword_import = palette.pine,
            .type = palette.foam,
            .function = palette.rose,
            .constant = palette.gold,
            .constant_builtin = palette.love,
            .string = palette.gold,
            .string_escape = palette.pine,
            .number = palette.gold,
            .boolean = palette.rose,
            .comment = palette.subtle,
            .punctuation = palette.subtle,
            .punct_bracket = palette.subtle,
            .variable_builtin = palette.love,
            .property = palette.foam,
            .attribute = palette.iris,
        }),
    };
}

/// Nord (MIT): https://github.com/nordtheme/nord/blob/
/// 1cef71605416a222e57225b544540ce0fcec18d4/src/nord.css. The rule is the use that the
/// comment of each color states there: `nord0` the canvas, `nord1` UI elements such as status
/// bars, `nord2` the selection and line highlight, `nord3` comments and disabled elements,
/// `nord4` the text, variables and constants, `nord6` the brightest text, `nord7` types,
/// `nord8` the accent, primary UI elements and functions, `nord9` keywords, operators and
/// punctuation, `nord11` errors and deletions, `nord12` annotations and decorators
/// (attributes), `nord13` warnings and escape characters, `nord14` strings, success and
/// additions, `nord15` numbers. Booleans, builtin constants and `self` are keywords
/// (`nord9`); brackets and properties are text (`nord4`). Nord has no color for dim text that
/// `nord0` keeps
/// readable (`nord3` is too dark): it is `nord4` at 60 % over `nord0`. The hover is `nord1`,
/// the selected text of an input `nord3`, the diff fills `nord14` and `nord11` at 15 %, the
/// scrim `nord0`, dimmed.
const NORD: Preset = nord: {
    const nord0 = hex("#2e3440");
    const nord1 = hex("#3b4252");
    const nord2 = hex("#434c5e");
    const nord3 = hex("#4c566a");
    const nord4 = hex("#d8dee9");
    const nord6 = hex("#eceff4");
    const nord7 = hex("#8fbcbb");
    const nord8 = hex("#88c0d0");
    const nord9 = hex("#81a1c1");
    const nord11 = hex("#bf616a");
    const nord12 = hex("#d08770");
    const nord13 = hex("#ebcb8b");
    const nord14 = hex("#a3be8c");
    const nord15 = hex("#b48ead");
    break :nord .{
        .name = "Nord",
        .tone = .dark,
        .colors = semantic_colors(.{
            .none = Rgba{},
            .background = nord0,
            .surface = nord1,
            .raised = nord2,
            .border = nord3,
            .text = nord4,
            .muted = mix(nord0, nord4, 60),
            .accent = nord8,
            .tool = nord7,
            .focus = nord8,
            .danger = nord11,
            .success = nord14,
            .warning = nord13,
            .selection = nord2,
            .text_selection = nord3,
            .diff_add = mix(nord0, nord14, 15),
            .diff_remove = mix(nord0, nord11, 15),
            .hover = nord1,
            .strong = nord6,
            .faint = nord3,
            .scrim = with_alpha(nord0, 0xa0),
        }),
        .code = code_colors(.{
            .none = .{},
            .plain = nord4,
            .keyword = nord9,
            .keyword_control = nord9,
            .keyword_import = nord9,
            .type = nord7,
            .function = nord8,
            .constant = nord4,
            .constant_builtin = nord9,
            .string = nord14,
            .string_escape = nord13,
            .number = nord15,
            .boolean = nord9,
            .comment = nord3,
            .punctuation = nord9,
            .punct_bracket = nord4,
            .variable_builtin = nord9,
            .property = nord4,
            .attribute = nord12,
        }),
    };
};

/// Dracula (MIT): https://github.com/dracula/visual-studio-code/blob/
/// b50e62e320906d5f57a8bf05fd6ddf23b890d6dd/src/dracula.yml. The rule is the keys of that
/// file: the canvas is BG (editor.background), panels BGDark (sideBar.background), raised
/// elements BGLight (dropdown.background), the border SELECTION (editor.lineHighlightBorder),
/// the focus ring COMMENT (focusBorder), the text FG, the dim and faint text COMMENT
/// (editorLineNumber.foreground), the accent PURPLE (panel.border), errors RED
/// (errorForeground), warnings CYAN (editorWarning.foreground), the selection SELECTION
/// (list.activeSelectionBackground), the hover LineHighlight #44475A75 over BG, 46 %
/// (list.hoverBackground), the diff fills GREEN at 0x20 and RED at 0x50 over BG, 13 % and
/// 31 % (diffEditor.insertedTextBackground, removedTextBackground), the strong text WHITE.
/// The code: keywords, storage, operators and escape sequences PINK, types CYAN, functions and
/// attributes (decorators) GREEN, strings YELLOW, numbers, booleans, constants and `this`
/// PURPLE, comments COMMENT, brackets and properties FG. The source has no success color and
/// no selected text of an input apart from the selection: they are GREEN and COMMENT at 50 %
/// over BG. The scrim is BGDarker, dimmed.
const DRACULA: Preset = dracula: {
    const bg = hex("#282a36");
    const fg = hex("#f8f8f2");
    const selection = hex("#44475a");
    const comment = hex("#6272a4");
    const cyan = hex("#8be9fd");
    const green = hex("#50fa7b");
    const pink = hex("#ff79c6");
    const purple = hex("#bd93f9");
    const red = hex("#ff5555");
    const yellow = hex("#f1fa8c");
    const white = hex("#ffffff");
    const bg_light = hex("#343746");
    const bg_dark = hex("#21222c");
    const bg_darker = hex("#191a21");
    break :dracula .{
        .name = "Dracula",
        .tone = .dark,
        .colors = semantic_colors(.{
            .none = Rgba{},
            .background = bg,
            .surface = bg_dark,
            .raised = bg_light,
            .border = selection,
            .text = fg,
            .muted = comment,
            .accent = purple,
            .tool = cyan,
            .focus = comment,
            .danger = red,
            .success = green,
            .warning = cyan,
            .selection = selection,
            .text_selection = mix(bg, comment, 50),
            .diff_add = mix(bg, green, 13),
            .diff_remove = mix(bg, red, 31),
            .hover = mix(bg, selection, 46),
            .strong = white,
            .faint = comment,
            .scrim = with_alpha(bg_darker, 0xa0),
        }),
        .code = code_colors(.{
            .none = .{},
            .plain = fg,
            .keyword = pink,
            .keyword_control = pink,
            .keyword_import = pink,
            .type = cyan,
            .function = green,
            .constant = purple,
            .constant_builtin = purple,
            .string = yellow,
            .string_escape = pink,
            .number = purple,
            .boolean = purple,
            .comment = comment,
            .punctuation = pink,
            .punct_bracket = fg,
            .variable_builtin = purple,
            .property = fg,
            .attribute = green,
        }),
    };
};

/// Kanagawa Wave (MIT): https://github.com/rebelot/kanagawa.nvim/blob/
/// bb85e4bfc8d89b0e62c8fa53ccdd13d12e2f77b3/lua/kanagawa/colors.lua for the colors and
/// lua/kanagawa/themes.lua (`wave`) for the rule: the canvas is ui.bg, panels ui.bg_dim,
/// raised elements ui.bg_p1, the border ui.float.fg_border, the text ui.fg, the dim text
/// ui.fg_dim, the faint text ui.nontext, the accent syn.fun, the focus ring ui.special, errors
/// diag.error, success diag.ok, warnings diag.warning, the selection ui.bg_visual, the
/// selected text of an input ui.bg_search, the hover ui.bg_p2, the diff fills diff.add and
/// diff.delete, the scrim ui.float.bg. The code: keywords syn.keyword, control keywords
/// syn.statement, imports syn.preproc, types syn.type, functions syn.fun, strings
/// syn.string, escape sequences syn.regex, numbers syn.number, booleans and constants
/// syn.constant, builtin variables syn.special2, properties syn.identifier, attributes
/// syn.constant, comments syn.comment, punctuation and brackets syn.punct. The theme has no
/// strong text apart from ui.fg: it is ui.fg.
const KANAGAWA_WAVE: Preset = kanagawa: {
    const sumi_ink0 = hex("#16161d");
    const sumi_ink1 = hex("#181820");
    const sumi_ink3 = hex("#1f1f28");
    const sumi_ink4 = hex("#2a2a37");
    const sumi_ink5 = hex("#363646");
    const sumi_ink6 = hex("#54546d");
    const wave_blue1 = hex("#223249");
    const wave_blue2 = hex("#2d4f67");
    const winter_green = hex("#2b3328");
    const winter_red = hex("#43242b");
    const samurai_red = hex("#e82424");
    const ronin_yellow = hex("#ff9e3b");
    const old_white = hex("#c8c093");
    const fuji_white = hex("#dcd7ba");
    const fuji_gray = hex("#727169");
    const oni_violet = hex("#957fb8");
    const crystal_blue = hex("#7e9cd8");
    const spring_violet1 = hex("#938aa9");
    const spring_violet2 = hex("#9cabca");
    const wave_aqua2 = hex("#7aa89f");
    const wave_red = hex("#e46876");
    const carp_yellow = hex("#e6c384");
    const boat_yellow2 = hex("#c0a36e");
    const spring_green = hex("#98bb6c");
    const sakura_pink = hex("#d27e99");
    const surimi_orange = hex("#ffa066");
    break :kanagawa .{
        .name = "Kanagawa Wave",
        .tone = .dark,
        .colors = semantic_colors(.{
            .none = Rgba{},
            .background = sumi_ink3,
            .surface = sumi_ink1,
            .raised = sumi_ink4,
            .border = sumi_ink6,
            .text = fuji_white,
            .muted = old_white,
            .accent = crystal_blue,
            .tool = wave_aqua2,
            .focus = spring_violet1,
            .danger = samurai_red,
            .success = spring_green,
            .warning = ronin_yellow,
            .selection = wave_blue1,
            .text_selection = wave_blue2,
            .diff_add = winter_green,
            .diff_remove = winter_red,
            .hover = sumi_ink5,
            .strong = fuji_white,
            .faint = sumi_ink6,
            .scrim = with_alpha(sumi_ink0, 0xa0),
        }),
        .code = code_colors(.{
            .none = .{},
            .plain = fuji_white,
            .keyword = oni_violet,
            .keyword_control = oni_violet,
            .keyword_import = wave_red,
            .type = wave_aqua2,
            .function = crystal_blue,
            .constant = surimi_orange,
            .constant_builtin = surimi_orange,
            .string = spring_green,
            .string_escape = boat_yellow2,
            .number = sakura_pink,
            .boolean = surimi_orange,
            .comment = fuji_gray,
            .punctuation = spring_violet2,
            .punct_bracket = spring_violet2,
            .variable_builtin = wave_red,
            .property = carp_yellow,
            .attribute = surimi_orange,
        }),
    };
};

/// Everforest dark, medium contrast (MIT): https://github.com/sainnhe/everforest/blob/
/// 85a86eb62409e3ec88713bff3d1b9d7374e112e4/autoload/everforest.vim for the colors and
/// colors/everforest.vim for the rule: the canvas is bg0 (Normal), panels bg_dim
/// (NormalFloat), raised elements bg2 (Pmenu), the border bg4 (VertSplit), the text fg, the
/// dim text grey1 (StatusLine), the faint text grey0 (LineNr), the accent blue (Identifier),
/// the focus ring green (PmenuSel, TabLineSel), errors red (ErrorMsg), warnings yellow
/// (WarningMsg), success green, the selection bg_visual (Visual), the selected text of an
/// input bg3, the hover bg1 (CursorLine), the diff fills bg_green and bg_red (DiffAdd,
/// DiffDelete), the scrim bg_dim. The code: keywords and control keywords red (Keyword,
/// Conditional), imports, numbers, booleans, builtin constants, builtin variables and
/// attributes purple (Include, Number, Boolean), types and escape sequences yellow
/// (SpecialChar), functions and strings green, constants aqua, properties blue, comments
/// grey1, punctuation orange (Operator), brackets fg. The strong text is fg.
const EVERFOREST_DARK: Preset = everforest: {
    const bg_dim = hex("#232a2e");
    const bg0 = hex("#2d353b");
    const bg1 = hex("#343f44");
    const bg2 = hex("#3d484d");
    const bg3 = hex("#475258");
    const bg4 = hex("#4f585e");
    const bg_visual = hex("#543a48");
    const bg_red = hex("#514045");
    const bg_green = hex("#425047");
    const fg = hex("#d3c6aa");
    const red = hex("#e67e80");
    const orange = hex("#e69875");
    const yellow = hex("#dbbc7f");
    const green = hex("#a7c080");
    const aqua = hex("#83c092");
    const blue = hex("#7fbbb3");
    const purple = hex("#d699b6");
    const grey0 = hex("#7a8478");
    const grey1 = hex("#859289");
    break :everforest .{
        .name = "Everforest Dark",
        .tone = .dark,
        .colors = semantic_colors(.{
            .none = Rgba{},
            .background = bg0,
            .surface = bg_dim,
            .raised = bg2,
            .border = bg4,
            .text = fg,
            .muted = grey1,
            .accent = blue,
            .tool = aqua,
            .focus = green,
            .danger = red,
            .success = green,
            .warning = yellow,
            .selection = bg_visual,
            .text_selection = bg3,
            .diff_add = bg_green,
            .diff_remove = bg_red,
            .hover = bg1,
            .strong = fg,
            .faint = grey0,
            .scrim = with_alpha(bg_dim, 0xa0),
        }),
        .code = code_colors(.{
            .none = .{},
            .plain = fg,
            .keyword = red,
            .keyword_control = red,
            .keyword_import = purple,
            .type = yellow,
            .function = green,
            .constant = aqua,
            .constant_builtin = purple,
            .string = green,
            .string_escape = yellow,
            .number = purple,
            .boolean = purple,
            .comment = grey1,
            .punctuation = orange,
            .punct_bracket = fg,
            .variable_builtin = purple,
            .property = blue,
            .attribute = purple,
        }),
    };
};

/// One Dark (MIT): https://github.com/joshdick/onedark.vim/blob/
/// 47bec7a6196a843dad195d2666c3ac84c6e80c78/autoload/onedark.vim for the colors and
/// colors/onedark.vim for the rule: the canvas is background (Normal), panels cursor_grey
/// (StatusLine), raised elements menu_grey (Pmenu), the border vertsplit, the text
/// foreground, the faint text comment_grey (Folded), the accent and the focus ring blue
/// (PmenuSel), errors red, warnings yellow, success green, the selection visual_grey
/// (Visual), the hover cursor_grey (CursorLine), the scrim black. The code: keywords,
/// control keywords and operators purple, imports and functions blue (Include, Function),
/// types and attributes yellow, strings green, numbers, booleans, builtin constants and escape
/// sequences dark_yellow (Number, Boolean, SpecialChar), constants cyan, builtin variables and
/// properties red (Identifier), comments comment_grey, brackets foreground. The theme has no
/// dim text that
/// the canvas keeps readable (comment_grey is too dark): it is foreground at 70 % over
/// background. Its diff fills are full colors with black text: the fills here are green and
/// red at 15 %, the selected text of an input blue at 25 %. The strong text is foreground.
const ONE_DARK: Preset = one_dark: {
    const red = hex("#e06c75");
    const green = hex("#98c379");
    const yellow = hex("#e5c07b");
    const dark_yellow = hex("#d19a66");
    const blue = hex("#61afef");
    const purple = hex("#c678dd");
    const cyan = hex("#56b6c2");
    const black = hex("#282c34");
    const foreground = hex("#abb2bf");
    const background = hex("#282c34");
    const comment_grey = hex("#5c6370");
    const cursor_grey = hex("#2c323c");
    const visual_grey = hex("#3e4452");
    const menu_grey = hex("#3e4452");
    const vertsplit = hex("#3e4452");
    break :one_dark .{
        .name = "One Dark",
        .tone = .dark,
        .colors = semantic_colors(.{
            .none = Rgba{},
            .background = background,
            .surface = cursor_grey,
            .raised = menu_grey,
            .border = vertsplit,
            .text = foreground,
            .muted = mix(background, foreground, 70),
            .accent = blue,
            .tool = cyan,
            .focus = blue,
            .danger = red,
            .success = green,
            .warning = yellow,
            .selection = visual_grey,
            .text_selection = mix(background, blue, 25),
            .diff_add = mix(background, green, 15),
            .diff_remove = mix(background, red, 15),
            .hover = cursor_grey,
            .strong = foreground,
            .faint = comment_grey,
            .scrim = with_alpha(black, 0xa0),
        }),
        .code = code_colors(.{
            .none = .{},
            .plain = foreground,
            .keyword = purple,
            .keyword_control = purple,
            .keyword_import = blue,
            .type = yellow,
            .function = blue,
            .constant = cyan,
            .constant_builtin = dark_yellow,
            .string = green,
            .string_escape = dark_yellow,
            .number = dark_yellow,
            .boolean = dark_yellow,
            .comment = comment_grey,
            .punctuation = purple,
            .punct_bracket = foreground,
            .variable_builtin = red,
            .property = red,
            .attribute = yellow,
        }),
    };
};

/// The monotones of Solarized in the order of its `rebase` mixin: `rebase03` is the canvas,
/// `rebase0` the body text. A light mode passes the same tones in the reverse order.
pub const SolarizedBase = struct {
    rebase03: Rgba,
    rebase02: Rgba,
    rebase01: Rgba,
    rebase00: Rgba,
    rebase0: Rgba,
    rebase1: Rgba,
    rebase2: Rgba,
};

/// Solarized (MIT): https://github.com/altercation/solarized/blob/
/// 62f656a02f93c5190a8753159e34b385588d5ff3/README.md, the table of the 16 colors.
const SOLARIZED_BASE03 = hex("#002b36");
const SOLARIZED_BASE02 = hex("#073642");
const SOLARIZED_BASE01 = hex("#586e75");
const SOLARIZED_BASE00 = hex("#657b83");
const SOLARIZED_BASE0 = hex("#839496");
const SOLARIZED_BASE1 = hex("#93a1a1");
const SOLARIZED_BASE2 = hex("#eee8d5");
const SOLARIZED_BASE3 = hex("#fdf6e3");
const SOLARIZED_YELLOW = hex("#b58900");
const SOLARIZED_ORANGE = hex("#cb4b16");
const SOLARIZED_RED = hex("#dc322f");
const SOLARIZED_BLUE = hex("#268bd2");
const SOLARIZED_CYAN = hex("#2aa198");
const SOLARIZED_GREEN = hex("#859900");

/// The `.dark` mixin of the README.
const SOLARIZED_DARK: SolarizedBase = .{
    .rebase03 = SOLARIZED_BASE03,
    .rebase02 = SOLARIZED_BASE02,
    .rebase01 = SOLARIZED_BASE01,
    .rebase00 = SOLARIZED_BASE00,
    .rebase0 = SOLARIZED_BASE0,
    .rebase1 = SOLARIZED_BASE1,
    .rebase2 = SOLARIZED_BASE2,
};

/// The `.light` mixin of the README: the same tones in the reverse order.
const SOLARIZED_LIGHT: SolarizedBase = .{
    .rebase03 = SOLARIZED_BASE3,
    .rebase02 = SOLARIZED_BASE2,
    .rebase01 = SOLARIZED_BASE1,
    .rebase00 = SOLARIZED_BASE0,
    .rebase0 = SOLARIZED_BASE00,
    .rebase1 = SOLARIZED_BASE01,
    .rebase2 = SOLARIZED_BASE02,
};

/// The Solarized rule, from the README (the monotones) and from
/// vim-colors-solarized/colors/solarized.vim at the same commit (the highlight groups): the
/// canvas is `rebase03`, panels, raised elements and the hover `rebase02` (the background
/// highlights, CursorLine), the border and the faint text `rebase01` (the comments), the
/// selection `rebase01` (Visual, which is reverse video of `rebase01`). The body text
/// `rebase0` on the light canvas reaches a contrast of 4.1, below the 4.5 that ymir asks: the
/// text is the emphasized tone `rebase1` in both modes, the body tone `rebase0` is the dim
/// text, and `rebase2` the strong text. The accent is blue (Identifier), the focus ring cyan,
/// errors red, warnings yellow, success green. The README has no fill for the selected text
/// of an input or for the diff: they are blue at 25 %, and green and red at 15 %. The code:
/// keywords, control keywords and operators green (Statement), imports and attributes orange
/// (PreProc), types yellow (Type), functions, builtin variables and properties blue
/// (Identifier), strings, numbers, booleans and constants cyan (Constant), escape sequences red
/// (Special), comments `rebase01`, brackets and the rest `rebase0` (Normal). The scrim is
/// `rebase03`, dimmed.
fn solarized(base: SolarizedBase, name: []const u8, tone: Tone) Preset {
    return .{
        .name = name,
        .tone = tone,
        .colors = semantic_colors(.{
            .none = Rgba{},
            .background = base.rebase03,
            .surface = base.rebase02,
            .raised = base.rebase02,
            .border = base.rebase01,
            .text = base.rebase1,
            .muted = base.rebase0,
            .accent = SOLARIZED_BLUE,
            .tool = if (tone == .light) SOLARIZED_ORANGE else SOLARIZED_CYAN,
            .focus = SOLARIZED_CYAN,
            .danger = SOLARIZED_RED,
            .success = SOLARIZED_GREEN,
            .warning = SOLARIZED_YELLOW,
            .selection = base.rebase01,
            .text_selection = mix(base.rebase03, SOLARIZED_BLUE, 25),
            .diff_add = mix(base.rebase03, SOLARIZED_GREEN, 15),
            .diff_remove = mix(base.rebase03, SOLARIZED_RED, 15),
            .hover = base.rebase02,
            .strong = base.rebase2,
            .faint = base.rebase01,
            .scrim = with_alpha(base.rebase03, 0xa0),
        }),
        .code = code_colors(.{
            .none = .{},
            .plain = base.rebase0,
            .keyword = SOLARIZED_GREEN,
            .keyword_control = SOLARIZED_GREEN,
            .keyword_import = SOLARIZED_ORANGE,
            .type = SOLARIZED_YELLOW,
            .function = SOLARIZED_BLUE,
            .constant = SOLARIZED_CYAN,
            .constant_builtin = SOLARIZED_CYAN,
            .string = SOLARIZED_CYAN,
            .string_escape = SOLARIZED_RED,
            .number = SOLARIZED_CYAN,
            .boolean = SOLARIZED_CYAN,
            .comment = base.rebase01,
            .punctuation = SOLARIZED_GREEN,
            .punct_bracket = base.rebase0,
            .variable_builtin = SOLARIZED_BLUE,
            .property = SOLARIZED_BLUE,
            .attribute = SOLARIZED_ORANGE,
        }),
    };
}

/// The colors of one GitHub variant, by their names in github-nvim-theme: the primitives
/// (`canvas`, `fg`, `prettylights.syntax`) and the palette and spec keys of the variant.
pub const GitHubPalette = struct {
    canvas_default: Rgba,
    canvas_inset: Rgba,
    canvas_subtle: Rgba,
    /// `canvas.backdrop`, with its alpha.
    canvas_backdrop: Rgba,
    border_default: Rgba,
    fg_default: Rgba,
    fg_disabled: Rgba,
    /// spec.fg3: line numbers.
    fg3: Rgba,
    accent_fg: Rgba,
    danger_fg: Rgba,
    success_fg: Rgba,
    attention_fg: Rgba,
    /// spec.bg3: the cursor line.
    bg3: Rgba,
    /// spec.sel0: `accent.fg` at this percent over the canvas.
    selection_percent: u8,
    /// spec.diff.add and .delete: these colors at `diff_percent` over the canvas.
    diff_add: Rgba,
    diff_delete: Rgba,
    diff_percent: u8,
    syntax_comment: Rgba,
    syntax_constant: Rgba,
    syntax_entity: Rgba,
    syntax_keyword: Rgba,
    syntax_string: Rgba,
    syntax_variable: Rgba,
};

/// GitHub Dark Default (MIT): https://github.com/projekt0n/github-nvim-theme/blob/
/// c106c9472154d6b2c74b74565616b877ae8ed31d/lua/github-theme/palette/github_dark_default.lua
/// and palette/primitives/dark.lua.
const GITHUB_DARK: GitHubPalette = .{
    .canvas_default = hex("#0d1117"),
    .canvas_inset = hex("#010409"),
    .canvas_subtle = hex("#161b22"),
    .canvas_backdrop = with_alpha(hex("#010409"), 204), // rgba(1,4,9,0.8)
    .border_default = hex("#30363d"), // scale.gray[9]
    .fg_default = hex("#e6edf3"),
    .fg_disabled = hex("#484f58"),
    .fg3 = hex("#6e7681"), // scale.gray[5]
    .accent_fg = hex("#2f81f7"),
    .danger_fg = hex("#f85149"), // scale.red[5]
    .success_fg = hex("#3fb950"), // scale.green[4]
    .attention_fg = hex("#d29922"), // scale.yellow[4]
    .bg3 = hex("#484f58"), // scale.gray[6]
    .selection_percent = 30,
    .diff_add = hex("#238636"), // scale.green[6]
    .diff_delete = hex("#da3633"), // scale.red[6]
    .diff_percent = 15,
    .syntax_comment = hex("#8b949e"),
    .syntax_constant = hex("#79c0ff"),
    .syntax_entity = hex("#d2a8ff"),
    .syntax_keyword = hex("#ff7b72"),
    .syntax_string = hex("#a5d6ff"),
    .syntax_variable = hex("#ffa657"),
};

/// GitHub Light Default (MIT): the same repository and commit,
/// lua/github-theme/palette/github_light_default.lua and palette/primitives/light.lua.
const GITHUB_LIGHT: GitHubPalette = .{
    .canvas_default = hex("#ffffff"),
    .canvas_inset = hex("#f6f8fa"),
    .canvas_subtle = hex("#f6f8fa"),
    .canvas_backdrop = with_alpha(hex("#1f2328"), 128), // rgba(31,35,40,0.5)
    .border_default = hex("#d0d7de"), // scale.gray[3]
    .fg_default = hex("#1f2328"), // scale.black
    .fg_disabled = hex("#8c959f"),
    .fg3 = hex("#57606a"), // scale.gray[7]
    .accent_fg = hex("#0969da"), // scale.blue[6]
    .danger_fg = hex("#d1242f"),
    .success_fg = hex("#1a7f37"), // scale.green[6]
    .attention_fg = hex("#9a6700"), // scale.yellow[6]
    .bg3 = mix(hex("#ffffff"), hex("#0a3069"), 10), // scale.blue[9] at 0.1
    .selection_percent = 15,
    .diff_add = hex("#116329"), // scale.green[7]
    .diff_delete = hex("#a40e26"), // scale.red[7]
    .diff_percent = 30,
    .syntax_comment = hex("#57606a"),
    .syntax_constant = hex("#0550ae"),
    .syntax_entity = hex("#6639ba"),
    .syntax_keyword = hex("#cf222e"),
    .syntax_string = hex("#0a3069"),
    .syntax_variable = hex("#953800"),
};

/// The GitHub rule, from the spec of github-nvim-theme (`generate_spec`): the canvas is
/// spec.bg1 (`canvas.default`), the text spec.fg1 (`fg.default`), the dim text spec.fg3 (line
/// numbers), the hover spec.bg3 (the cursor line), the selection spec.sel0 (`accent.fg` over
/// the canvas), the diff fills spec.diff.add and .delete, errors, warnings and success
/// spec.diag (`danger.fg`, `attention.fg`) and `success.fg`. The code is spec.syntax:
/// keywords, control keywords and imports `keyword`, types `variable`, functions and
/// attributes `entity`, strings `string`, numbers, booleans, constants, escape sequences,
/// operators, `this` and properties `constant`, comments `comment`, brackets `fg.default`.
/// The spec has
/// no panel, raised, border, focus, faint, strong or scrim color: they are `canvas.inset`,
/// `canvas.subtle`, `border.default`, `accent.fg`, `fg.disabled`, `fg.default` and
/// `canvas.backdrop`; the selected text of an input is `accent.fg` at 50 %. A blend of the
/// source is `mix` here, rounded to the nearest.
fn github(palette: GitHubPalette, name: []const u8, tone: Tone) Preset {
    const canvas = palette.canvas_default;
    return .{
        .name = name,
        .tone = tone,
        .colors = semantic_colors(.{
            .none = Rgba{},
            .background = canvas,
            .surface = palette.canvas_inset,
            .raised = palette.canvas_subtle,
            .border = palette.border_default,
            .text = palette.fg_default,
            .muted = palette.fg3,
            .accent = palette.accent_fg,
            .tool = palette.syntax_constant,
            .focus = palette.accent_fg,
            .danger = palette.danger_fg,
            .success = palette.success_fg,
            .warning = palette.attention_fg,
            .selection = mix(canvas, palette.accent_fg, palette.selection_percent),
            .text_selection = mix(canvas, palette.accent_fg, 50),
            .diff_add = mix(canvas, palette.diff_add, palette.diff_percent),
            .diff_remove = mix(canvas, palette.diff_delete, palette.diff_percent),
            .hover = palette.bg3,
            .strong = palette.fg_default,
            .faint = palette.fg_disabled,
            .scrim = palette.canvas_backdrop,
        }),
        .code = code_colors(.{
            .none = .{},
            .plain = palette.fg_default,
            .keyword = palette.syntax_keyword,
            .keyword_control = palette.syntax_keyword,
            .keyword_import = palette.syntax_keyword,
            .type = palette.syntax_variable,
            .function = palette.syntax_entity,
            .constant = palette.syntax_constant,
            .constant_builtin = palette.syntax_constant,
            .string = palette.syntax_string,
            .string_escape = palette.syntax_constant,
            .number = palette.syntax_constant,
            .boolean = palette.syntax_constant,
            .comment = palette.syntax_comment,
            .punctuation = palette.syntax_constant,
            .punct_bracket = palette.fg_default,
            .variable_builtin = palette.syntax_constant,
            .property = palette.syntax_constant,
            .attribute = palette.syntax_entity,
        }),
    };
}

/// The colors of a Tokyo Night style that the rule below reads, by their names in the source.
pub const TokyoNightPalette = struct {
    bg: Rgba,
    bg_dark: Rgba,
    bg_highlight: Rgba,
    bg_visual: Rgba,
    bg_search: Rgba,
    black: Rgba,
    blue: Rgba,
    blue1: Rgba,
    blue5: Rgba,
    comment: Rgba,
    cyan: Rgba,
    fg: Rgba,
    fg_dark: Rgba,
    fg_gutter: Rgba,
    green: Rgba,
    green1: Rgba,
    magenta: Rgba,
    orange: Rgba,
    purple: Rgba,
    red: Rgba,
    @"error": Rgba,
    warning: Rgba,
    diff_add: Rgba,
    diff_delete: Rgba,
};

/// Tokyo Night (Apache-2.0): https://github.com/folke/tokyonight.nvim/blob/
/// cdc07ac78467a233fd62c493de29a17e0cf2b2b6/extras/lua/tokyonight_night.lua, the `colors`
/// table with the computed values (`diff`, `bg_visual`, `black`, `error`).
const TOKYO_NIGHT_NIGHT: TokyoNightPalette = .{
    .bg = hex("#1a1b26"),
    .bg_dark = hex("#16161e"),
    .bg_highlight = hex("#292e42"),
    .bg_visual = hex("#283457"),
    .bg_search = hex("#3d59a1"),
    .black = hex("#15161e"),
    .blue = hex("#7aa2f7"),
    .blue1 = hex("#2ac3de"),
    .blue5 = hex("#89ddff"),
    .comment = hex("#565f89"),
    .cyan = hex("#7dcfff"),
    .fg = hex("#c0caf5"),
    .fg_dark = hex("#a9b1d6"),
    .fg_gutter = hex("#3b4261"),
    .green = hex("#9ece6a"),
    .green1 = hex("#73daca"),
    .magenta = hex("#bb9af7"),
    .orange = hex("#ff9e64"),
    .purple = hex("#9d7cd8"),
    .red = hex("#f7768e"),
    .@"error" = hex("#db4b4b"),
    .warning = hex("#e0af68"),
    .diff_add = hex("#243e4a"),
    .diff_delete = hex("#4a272f"),
};

/// Tokyo Night Storm: the same repository and commit, extras/lua/tokyonight_storm.lua.
const TOKYO_NIGHT_STORM: TokyoNightPalette = .{
    .bg = hex("#24283b"),
    .bg_dark = hex("#1f2335"),
    .bg_highlight = hex("#292e42"),
    .bg_visual = hex("#2e3c64"),
    .bg_search = hex("#3d59a1"),
    .black = hex("#1d202f"),
    .blue = hex("#7aa2f7"),
    .blue1 = hex("#2ac3de"),
    .blue5 = hex("#89ddff"),
    .comment = hex("#565f89"),
    .cyan = hex("#7dcfff"),
    .fg = hex("#c0caf5"),
    .fg_dark = hex("#a9b1d6"),
    .fg_gutter = hex("#3b4261"),
    .green = hex("#9ece6a"),
    .green1 = hex("#73daca"),
    .magenta = hex("#bb9af7"),
    .orange = hex("#ff9e64"),
    .purple = hex("#9d7cd8"),
    .red = hex("#f7768e"),
    .@"error" = hex("#db4b4b"),
    .warning = hex("#e0af68"),
    .diff_add = hex("#2b485a"),
    .diff_delete = hex("#52313f"),
};

/// Tokyo Night Day: the same repository and commit, extras/lua/tokyonight_day.lua (the source
/// computes Day from Night; the file holds the result).
const TOKYO_NIGHT_DAY: TokyoNightPalette = .{
    .bg = hex("#e1e2e7"),
    .bg_dark = hex("#d0d5e3"),
    .bg_highlight = hex("#c4c8da"),
    .bg_visual = hex("#b7c1e3"),
    .bg_search = hex("#7890dd"),
    .black = hex("#b4b5b9"),
    .blue = hex("#2e7de9"),
    .blue1 = hex("#188092"),
    .blue5 = hex("#006a83"),
    .comment = hex("#848cb5"),
    .cyan = hex("#007197"),
    .fg = hex("#3760bf"),
    .fg_dark = hex("#6172b0"),
    .fg_gutter = hex("#a8aecb"),
    .green = hex("#587539"),
    .green1 = hex("#387068"),
    .magenta = hex("#9854f1"),
    .orange = hex("#b15c00"),
    .purple = hex("#7847bd"),
    .red = hex("#f52a65"),
    .@"error" = hex("#c64343"),
    .warning = hex("#8c6c3e"),
    .diff_add = hex("#b7ced5"),
    .diff_delete = hex("#dababe"),
};

/// The Tokyo Night rule, from its highlight groups (the `highlights` table of the same files):
/// the canvas is bg (Normal), panels and raised elements bg_dark and bg_highlight (StatusLine,
/// Pmenu, CursorLine), the text fg, the dim text fg_dark, the faint text comment, the accent
/// blue (Title), the focus ring blue1 (FloatBorder), errors `error`, warnings `warning`,
/// success green, the selection bg_visual (Visual), the selected text of an input bg_search
/// (Search), the diff fills diff.add and diff.delete, the hover bg_highlight, the scrim black.
/// The source's border is black, which the canvas hides: the border here is fg_gutter
/// (LineNr). The code: keywords purple (@keyword), control keywords magenta (Conditional, which
/// is Statement), imports and attributes cyan (Include and PreProc), types and builtin
/// constants blue1 (Type, Special), functions blue, constants, numbers and booleans orange
/// (Constant), strings green, escape sequences magenta, comments comment, delimiters and
/// operators blue5, brackets fg_dark, builtin variables red, properties green1, the rest fg.
fn tokyo_night(palette: TokyoNightPalette, name: []const u8, tone: Tone) Preset {
    return .{
        .name = name,
        .tone = tone,
        .colors = semantic_colors(.{
            .none = Rgba{},
            .background = palette.bg,
            .surface = palette.bg_dark,
            .raised = palette.bg_highlight,
            .border = palette.fg_gutter,
            .text = palette.fg,
            .muted = palette.fg_dark,
            .accent = palette.blue,
            .tool = if (tone == .light) palette.blue5 else palette.cyan,
            .focus = palette.blue1,
            .danger = palette.@"error",
            .success = palette.green,
            .warning = palette.warning,
            .selection = palette.bg_visual,
            .text_selection = palette.bg_search,
            .diff_add = palette.diff_add,
            .diff_remove = palette.diff_delete,
            .hover = palette.bg_highlight,
            .strong = palette.fg,
            .faint = palette.comment,
            .scrim = with_alpha(palette.black, 0xa0),
        }),
        .code = code_colors(.{
            .none = .{},
            .plain = palette.fg,
            .keyword = palette.purple,
            .keyword_control = palette.magenta,
            .keyword_import = palette.cyan,
            .type = palette.blue1,
            .function = palette.blue,
            .constant = palette.orange,
            .constant_builtin = palette.blue1,
            .string = palette.green,
            .string_escape = palette.magenta,
            .number = palette.orange,
            .boolean = palette.orange,
            .comment = palette.comment,
            .punctuation = palette.blue5,
            .punct_bracket = palette.fg_dark,
            .variable_builtin = palette.red,
            .property = palette.green1,
            .attribute = palette.cyan,
        }),
    };
}

/// The colors of a Gruvbox mode after its choice of tones (`s:bg0` to `s:orange`), at medium
/// contrast.
pub const GruvboxPalette = struct {
    bg0: Rgba,
    bg1: Rgba,
    bg2: Rgba,
    bg3: Rgba,
    gray: Rgba,
    fg0: Rgba,
    fg1: Rgba,
    fg4: Rgba,
    red: Rgba,
    green: Rgba,
    yellow: Rgba,
    blue: Rgba,
    purple: Rgba,
    aqua: Rgba,
    orange: Rgba,
    /// dark0_hard: the darkest tone, for the scrim.
    shade: Rgba,
};

/// Gruvbox (MIT): https://github.com/gruvbox-community/gruvbox/blob/
/// 180ad85971343df68be3422a5630fa84e45a9ab2/colors/gruvbox.vim, the palette (`s:Color`) and
/// the dark tones (`if s:is_dark`): bg0 dark0, fg1 light1, the bright colors.
const GRUVBOX_DARK: GruvboxPalette = .{
    .bg0 = hex("#282828"),
    .bg1 = hex("#3c3836"),
    .bg2 = hex("#504945"),
    .bg3 = hex("#665c54"),
    .gray = hex("#928374"),
    .fg0 = hex("#fbf1c7"),
    .fg1 = hex("#ebdbb2"),
    .fg4 = hex("#a89984"),
    .red = hex("#fb4934"),
    .green = hex("#b8bb26"),
    .yellow = hex("#fabd2f"),
    .blue = hex("#83a598"),
    .purple = hex("#d3869b"),
    .aqua = hex("#8ec07c"),
    .orange = hex("#fe8019"),
    .shade = hex("#1d2021"),
};

/// Gruvbox light: the same file, the light tones: bg0 light0, fg1 dark1, the faded colors.
const GRUVBOX_LIGHT: GruvboxPalette = .{
    .bg0 = hex("#fbf1c7"),
    .bg1 = hex("#ebdbb2"),
    .bg2 = hex("#d5c4a1"),
    .bg3 = hex("#bdae93"),
    .gray = hex("#928374"),
    .fg0 = hex("#282828"),
    .fg1 = hex("#3c3836"),
    .fg4 = hex("#7c6f64"),
    .red = hex("#9d0006"),
    .green = hex("#79740e"),
    .yellow = hex("#b57614"),
    .blue = hex("#076678"),
    .purple = hex("#8f3f71"),
    .aqua = hex("#427b58"),
    .orange = hex("#af3a03"),
    .shade = hex("#1d2021"),
};

/// The Gruvbox rule, from the highlight groups of colors/gruvbox.vim: the canvas is bg0
/// (Normal), panels bg1 (CursorLine, Folded), raised elements bg2 (Pmenu), the border bg3
/// (VertSplit), the text fg1, the dim text fg4, the faint text gray (Comment), the strong
/// text fg0, the accent and the focus ring blue (PmenuSel), errors red, warnings yellow,
/// success green, the hover bg1. Its Visual is bg3 in reverse video and its diff and search
/// groups are full colors in reverse video: the selection here is bg3, the diff fills green
/// and red at 20 %, the selected text of an input blue at 40 %, the scrim dark0_hard. The code:
/// keywords and control keywords red (Keyword, Conditional), imports, attributes and
/// properties aqua (Include, PreProc, Field), types yellow, functions and strings green,
/// constants, numbers and booleans purple, escape sequences and builtin variables orange
/// (Special), comments gray, delimiters and brackets blue (Punctuation), the rest fg1
/// (Identifier).
fn gruvbox(palette: GruvboxPalette, name: []const u8, tone: Tone) Preset {
    return .{
        .name = name,
        .tone = tone,
        .colors = semantic_colors(.{
            .none = Rgba{},
            .background = palette.bg0,
            .surface = palette.bg1,
            .raised = palette.bg2,
            .border = palette.bg3,
            .text = palette.fg1,
            .muted = palette.fg4,
            .accent = palette.blue,
            .tool = if (tone == .light) palette.purple else palette.aqua,
            .focus = palette.blue,
            .danger = palette.red,
            .success = palette.green,
            .warning = palette.yellow,
            .selection = palette.bg3,
            .text_selection = mix(palette.bg0, palette.blue, 40),
            .diff_add = mix(palette.bg0, palette.green, 20),
            .diff_remove = mix(palette.bg0, palette.red, 20),
            .hover = palette.bg1,
            .strong = palette.fg0,
            .faint = palette.gray,
            .scrim = with_alpha(palette.shade, 0xa0),
        }),
        .code = code_colors(.{
            .none = .{},
            .plain = palette.fg1,
            .keyword = palette.red,
            .keyword_control = palette.red,
            .keyword_import = palette.aqua,
            .type = palette.yellow,
            .function = palette.green,
            .constant = palette.purple,
            .constant_builtin = palette.purple,
            .string = palette.green,
            .string_escape = palette.orange,
            .number = palette.purple,
            .boolean = palette.purple,
            .comment = palette.gray,
            .punctuation = palette.blue,
            .punct_bracket = palette.blue,
            .variable_builtin = palette.orange,
            .property = palette.aqua,
            .attribute = palette.aqua,
        }),
    };
}

comptime {
    std.debug.assert(@typeInfo(ThemeId).@"enum".field_names.len <= std.math.maxInt(u8));
}

const ayu = @import("themes/ayu.zig");
const alduin = @import("themes/alduin.zig");
const asciinema = @import("themes/asciinema.zig");
const aurora = @import("themes/aurora.zig");
const everforest = @import("themes/everforest.zig");
const fahrenheit = @import("themes/fahrenheit.zig");
const flexoki = @import("themes/flexoki.zig");
const harper = @import("themes/harper.zig");
const hybrid = @import("themes/hybrid.zig");
const jellybeans = @import("themes/jellybeans.zig");
const macos_classic = @import("themes/macos_classic.zig");
const mellifluous = @import("themes/mellifluous.zig");
const molokai = @import("themes/molokai.zig");
const spaceduck = @import("themes/spaceduck.zig");
const tokyonight = @import("themes/tokyonight.zig");
const twilight = @import("themes/twilight.zig");
