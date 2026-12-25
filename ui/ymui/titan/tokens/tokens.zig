//! Titan design tokens in three levels. Level 1 holds raw values (palette and scales), level 2
//! gives them semantic names (roles), level 3 holds the values of components (control sizes).
//! `ThemeSource` is the editable data; `CompiledTheme` is the frozen result for one `ThemeEnv`
//! (mode, density, unit), with every alias resolved and every number in the unit of the frame.

const std = @import("std");
const ymui = @import("ymui");
const assert = std.debug.assert;

pub const Rgba = ymui.command.Rgba;
pub const Unit = ymui.metrics.Unit;

/// The longest chain of color aliases (`@role` to `@role`) that a theme may hold.
pub const MAX_ALIAS_DEPTH: u32 = 16;
/// The number of steps in each level-1 scale.
pub const SCALE_STEPS: u32 = 8;
/// Logical pixels per terminal cell, used to round pixel tokens to cells.
pub const PIXELS_PER_CELL: f32 = 8;

pub fn rgb(hex: u24) Rgba {
    return .{ .r = @truncate(hex >> 16), .g = @truncate(hex >> 8), .b = @truncate(hex), .a = 255 };
}

pub fn rgba(hex: u32) Rgba {
    return .{
        .r = @truncate(hex >> 24),
        .g = @truncate(hex >> 16),
        .b = @truncate(hex >> 8),
        .a = @truncate(hex),
    };
}

/// Mixes `b` into `a`: `percent` 0 gives `a`, 100 gives `b`.
pub fn mix(a: Rgba, b: Rgba, percent: u8) Rgba {
    assert(percent <= 100);
    const p: u32 = percent;
    const q: u32 = 100 - p;
    return .{
        .r = @intCast(@divTrunc(@as(u32, a.r) * q + @as(u32, b.r) * p, 100)),
        .g = @intCast(@divTrunc(@as(u32, a.g) * q + @as(u32, b.g) * p, 100)),
        .b = @intCast(@divTrunc(@as(u32, a.b) * q + @as(u32, b.b) * p, 100)),
        .a = @intCast(@divTrunc(@as(u32, a.a) * q + @as(u32, b.a) * p, 100)),
    };
}

pub fn rgba_eql(a: Rgba, b: Rgba) bool {
    return a.r == b.r and a.g == b.g and a.b == b.b and a.a == b.a;
}

// ---------------------------------------------------------------- Level 1: primitives

pub const PrimitiveColor = enum(u8) {
    white,
    black,
    gray_50,
    gray_100,
    gray_200,
    gray_300,
    gray_400,
    gray_500,
    gray_600,
    gray_700,
    gray_800,
    gray_900,
    gray_950,
    blue_300,
    blue_400,
    blue_500,
    blue_600,
    blue_700,
    red_400,
    red_500,
    red_600,
    green_400,
    green_500,
    green_600,
    amber_400,
    amber_500,
    violet_400,
    violet_500,
};

pub const Palette = std.EnumArray(PrimitiveColor, Rgba);

pub const palette_default: Palette = .init(.{
    .white = rgb(0xffffff),
    .black = rgb(0x000000),
    .gray_50 = rgb(0xf7f7f8),
    .gray_100 = rgb(0xeeeef0),
    .gray_200 = rgb(0xdcdce0),
    .gray_300 = rgb(0xc2c2c8),
    .gray_400 = rgb(0x9a9aa3),
    .gray_500 = rgb(0x74747e),
    .gray_600 = rgb(0x55555e),
    .gray_700 = rgb(0x3c3c44),
    .gray_800 = rgb(0x2a2a31),
    .gray_900 = rgb(0x1c1c21),
    .gray_950 = rgb(0x121215),
    .blue_300 = rgb(0x93b4ff),
    .blue_400 = rgb(0x6b96ff),
    .blue_500 = rgb(0x4677f5),
    .blue_600 = rgb(0x335fd6),
    .blue_700 = rgb(0x274aa8),
    .red_400 = rgb(0xf27a7a),
    .red_500 = rgb(0xe05252),
    .red_600 = rgb(0xc23a3a),
    .green_400 = rgb(0x5fd08a),
    .green_500 = rgb(0x37b36a),
    .green_600 = rgb(0x278f52),
    .amber_400 = rgb(0xf5c057),
    .amber_500 = rgb(0xe0a22e),
    .violet_400 = rgb(0xa98bff),
    .violet_500 = rgb(0x8a66f0),
});

pub const Primitives = struct {
    palette: Palette = palette_default,
    /// Spacing scale in logical pixels, indexed by `SpaceToken`.
    space_px: [SCALE_STEPS]f32 = .{ 0, 2, 4, 8, 12, 16, 24, 32 },
    /// Radius scale in logical pixels, indexed by `RadiusToken`; the last step is "full".
    radius_px: [SCALE_STEPS]f32 = .{ 0, 2, 4, 6, 8, 12, 16, 9999 },
    /// Type scale (em size) in logical pixels.
    type_em_px: [SCALE_STEPS]f32 = .{ 11, 12, 13, 14, 16, 18, 20, 24 },
    /// Motion scale in milliseconds.
    motion_ms: [SCALE_STEPS]u16 = .{ 0, 80, 120, 160, 200, 240, 320, 480 },
};

// ---------------------------------------------------------------- Level 2: semantic roles

pub const ColorRole = enum(u8) {
    canvas,
    surface,
    surface_raised,
    surface_sunken,
    border_default,
    border_strong,
    border_focus,
    ink,
    ink_muted,
    ink_faint,
    ink_on_accent,
    accent_bg,
    accent_bg_hover,
    accent_bg_active,
    accent_fg,
    accent_border,
    neutral_bg,
    neutral_bg_hover,
    neutral_bg_active,
    subtle_bg_hover,
    subtle_bg_active,
    danger_bg,
    danger_bg_hover,
    danger_fg,
    success_bg,
    success_fg,
    warning_bg,
    warning_fg,
    info_icon,
    focus_ring,
    disabled_bg,
    disabled_ink,
    ink_id,
    tool_fg,
    tool_soft,
    tool_border,
    btn_primary_kbd_bg,
    btn_primary_kbd_border,
    btn_primary_kbd_fg,
    toggle_off_bg,
    toggle_off_border,
    toggle_off_knob,
    toggle_on_bg,
    toggle_on_border,
    toggle_on_knob,
    badge_neutral_bg,
    badge_neutral_border,
    badge_neutral_fg,
    badge_accent_bg,
    badge_accent_border,
    badge_accent_fg,
    badge_success_bg,
    badge_success_border,
    badge_success_fg,
    badge_warn_bg,
    badge_warn_border,
    badge_warn_fg,
    badge_danger_bg,
    badge_danger_border,
    badge_danger_fg,
    diff_add,
    diff_mod,
    diff_del,
    strip_fg,
    ring_track,
    ring_fill,
    gauge_track,
    gauge_fill,
    gauge_tick,
    popover_bg,
    popover_border,
    transparent,
};

/// Index `i` reads step `i` of `Primitives.space_px`.
pub const SpaceToken = enum(u8) { none, xxs, xs, sm, md, lg, xl, xxl };
/// Index `i` reads step `i` of `Primitives.radius_px`.
pub const RadiusToken = enum(u8) { none, xs, sm, md, lg, xl, xxl, full };
pub const BorderToken = enum(u8) { none, thin, thick, focus };
pub const TypeRole = enum(u8) {
    caption,
    body,
    label,
    label_strong,
    heading_sm,
    heading_md,
    heading_lg,
    code,
};
pub const ElevationToken = enum(u8) { flat, raised, overlay };
pub const MotionRole = enum(u8) { instant, press, fade, slide };
pub const FontFamily = enum(u8) { ui, mono };
pub const FontWeight = enum(u8) { regular, medium, semibold, bold };
pub const Easing = enum(u8) { linear, ease_out, ease_in_out };

pub const TextDecor = bitpack struct(u8) {
    underline: bool = false,
    strike: bool = false,
    italic: bool = false,
    _padding: u5 = 0,
};

pub const ResolvedTypography = struct {
    family: FontFamily = .ui,
    em_px: f32 = 13,
    line_height_px: f32 = 18,
    weight: FontWeight = .regular,
    letter_spacing: f32 = 0,
    decor: TextDecor = .{},
    tui_bold: bool = false,
    tui_dim: bool = false,
};

pub const Shadow = struct {
    offset_y: f32 = 0,
    blur: f32 = 0,
    color: Rgba = .{},

    pub const none: Shadow = .{};
};

pub const MotionCurve = struct {
    duration_ms: u16 = 0,
    easing: Easing = .linear,

    pub const instant: MotionCurve = .{};
};

/// One color value in a theme source: a palette entry, an alias of another role, or a literal.
pub const ColorValue = union(enum) {
    primitive: PrimitiveColor,
    alias: ColorRole,
    literal: Rgba,
};

pub const ModeColors = std.EnumArray(ColorRole, ColorValue);

pub const TypeSpec = struct {
    /// Step of `Primitives.type_em_px`.
    step: u8,
    weight: FontWeight = .regular,
    family: FontFamily = .ui,
};

// ---------------------------------------------------------------- Level 3: components

pub const ControlSize = enum(u8) { xs, sm, md, lg };

pub const ComponentSource = struct {
    control_height_px: std.EnumArray(ControlSize, f32) = .init(.{
        .xs = 20,
        .sm = 24,
        .md = 28,
        .lg = 32,
    }),
    control_pad_x: std.EnumArray(ControlSize, SpaceToken) = .init(.{
        .xs = .xs,
        .sm = .sm,
        .md = .md,
        .lg = .lg,
    }),
    control_pad_y: std.EnumArray(ControlSize, SpaceToken) = .init(.{
        .xs = .none,
        .sm = .xxs,
        .md = .xs,
        .lg = .xs,
    }),
    control_radius: std.EnumArray(ControlSize, RadiusToken) = .init(.{
        .xs = .sm,
        .sm = .sm,
        .md = .md,
        .lg = .md,
    }),
    control_gap: std.EnumArray(ControlSize, SpaceToken) = .init(.{
        .xs = .xxs,
        .sm = .xs,
        .md = .sm,
        .lg = .sm,
    }),
    control_type: std.EnumArray(ControlSize, TypeRole) = .init(.{
        .xs = .caption,
        .sm = .label,
        .md = .label,
        .lg = .body,
    }),
};

pub const ComponentTokens = struct {
    control_height: std.EnumArray(ControlSize, f32),
    control_pad_x: std.EnumArray(ControlSize, f32),
    control_pad_y: std.EnumArray(ControlSize, f32),
    control_radius: std.EnumArray(ControlSize, RadiusToken),
    control_gap: std.EnumArray(ControlSize, f32),
    control_type: std.EnumArray(ControlSize, TypeRole),
};

// ---------------------------------------------------------------- environment

pub const ThemeMode = enum(u8) { dark, light };
pub const Density = enum(u8) { compact, default, comfortable };
pub const Contrast = enum(u8) { normal, high };

/// The inputs that pick one compiled form of a theme source.
pub const ThemeEnv = struct {
    mode: ThemeMode = .dark,
    density: Density = .default,
    unit: Unit = .pixel,
    contrast: Contrast = .normal,
    ui_scale: f32 = 1,
    rem_px: f32 = 16,

    pub fn eql(a: ThemeEnv, b: ThemeEnv) bool {
        return a.mode == b.mode and a.density == b.density and a.unit == b.unit and
            a.contrast == b.contrast and a.ui_scale == b.ui_scale and a.rem_px == b.rem_px;
    }
};

pub const default_dark_colors: ModeColors = .init(.{
    .canvas = .{ .primitive = .gray_950 },
    .surface = .{ .primitive = .gray_900 },
    .surface_raised = .{ .primitive = .gray_800 },
    .surface_sunken = .{ .primitive = .black },
    .border_default = .{ .primitive = .gray_700 },
    .border_strong = .{ .primitive = .gray_500 },
    .border_focus = .{ .alias = .focus_ring },
    .ink = .{ .primitive = .gray_50 },
    .ink_muted = .{ .primitive = .gray_400 },
    .ink_faint = .{ .primitive = .gray_600 },
    .ink_on_accent = .{ .primitive = .white },
    .accent_bg = .{ .primitive = .blue_500 },
    .accent_bg_hover = .{ .primitive = .blue_400 },
    .accent_bg_active = .{ .primitive = .blue_600 },
    .accent_fg = .{ .primitive = .blue_300 },
    .accent_border = .{ .primitive = .blue_400 },
    .neutral_bg = .{ .primitive = .gray_800 },
    .neutral_bg_hover = .{ .primitive = .gray_700 },
    .neutral_bg_active = .{ .primitive = .gray_600 },
    .subtle_bg_hover = .{ .primitive = .gray_800 },
    .subtle_bg_active = .{ .primitive = .gray_700 },
    .danger_bg = .{ .primitive = .red_500 },
    .danger_bg_hover = .{ .primitive = .red_400 },
    .danger_fg = .{ .primitive = .red_400 },
    .success_bg = .{ .primitive = .green_500 },
    .success_fg = .{ .primitive = .green_400 },
    .warning_bg = .{ .primitive = .amber_500 },
    .warning_fg = .{ .primitive = .amber_400 },
    .info_icon = .{ .alias = .accent_fg },
    .focus_ring = .{ .primitive = .blue_400 },
    .disabled_bg = .{ .primitive = .gray_800 },
    .disabled_ink = .{ .primitive = .gray_600 },
    .ink_id = .{ .primitive = .blue_400 },
    .tool_fg = .{ .primitive = .amber_400 },
    .tool_soft = .{ .literal = rgba(0xfbbf2426) },
    .tool_border = .{ .literal = rgba(0xfbbf2457) },
    .btn_primary_kbd_bg = .{ .primitive = .blue_700 },
    .btn_primary_kbd_border = .{ .primitive = .blue_400 },
    .btn_primary_kbd_fg = .{ .primitive = .white },
    .toggle_off_bg = .{ .primitive = .gray_800 },
    .toggle_off_border = .{ .primitive = .gray_700 },
    .toggle_off_knob = .{ .primitive = .gray_400 },
    .toggle_on_bg = .{ .literal = rgb(0x2c4159) },
    .toggle_on_border = .{ .primitive = .blue_500 },
    .toggle_on_knob = .{ .primitive = .white },
    .badge_neutral_bg = .{ .primitive = .gray_800 },
    .badge_neutral_border = .{ .primitive = .gray_700 },
    .badge_neutral_fg = .{ .primitive = .gray_300 },
    .badge_accent_bg = .{ .literal = rgb(0x172536) },
    .badge_accent_border = .{ .primitive = .blue_700 },
    .badge_accent_fg = .{ .primitive = .blue_300 },
    .badge_success_bg = .{ .literal = rgb(0x13261b) },
    .badge_success_border = .{ .primitive = .green_600 },
    .badge_success_fg = .{ .primitive = .green_400 },
    .badge_warn_bg = .{ .literal = rgb(0x291f0d) },
    .badge_warn_border = .{ .primitive = .amber_500 },
    .badge_warn_fg = .{ .primitive = .amber_400 },
    .badge_danger_bg = .{ .literal = rgb(0x2b1515) },
    .badge_danger_border = .{ .primitive = .red_600 },
    .badge_danger_fg = .{ .primitive = .red_400 },
    .diff_add = .{ .literal = rgb(0x14241c) },
    .diff_mod = .{ .literal = rgb(0x262014) },
    .diff_del = .{ .literal = rgb(0x291616) },
    .strip_fg = .{ .primitive = .gray_400 },
    .ring_track = .{ .primitive = .gray_700 },
    .ring_fill = .{ .primitive = .gray_400 },
    .gauge_track = .{ .primitive = .gray_800 },
    .gauge_fill = .{ .primitive = .gray_400 },
    .gauge_tick = .{ .primitive = .gray_200 },
    .popover_bg = .{ .primitive = .gray_900 },
    .popover_border = .{ .primitive = .gray_700 },
    .transparent = .{ .literal = .{} },
});

pub const default_light_colors: ModeColors = .init(.{
    .canvas = .{ .primitive = .gray_50 },
    .surface = .{ .primitive = .white },
    .surface_raised = .{ .primitive = .white },
    .surface_sunken = .{ .primitive = .gray_100 },
    .border_default = .{ .primitive = .gray_200 },
    .border_strong = .{ .primitive = .gray_400 },
    .border_focus = .{ .alias = .focus_ring },
    .ink = .{ .primitive = .gray_950 },
    .ink_muted = .{ .primitive = .gray_600 },
    .ink_faint = .{ .primitive = .gray_400 },
    .ink_on_accent = .{ .primitive = .white },
    .accent_bg = .{ .primitive = .blue_600 },
    .accent_bg_hover = .{ .primitive = .blue_500 },
    .accent_bg_active = .{ .primitive = .blue_700 },
    .accent_fg = .{ .primitive = .blue_600 },
    .accent_border = .{ .primitive = .blue_500 },
    .neutral_bg = .{ .primitive = .gray_100 },
    .neutral_bg_hover = .{ .primitive = .gray_200 },
    .neutral_bg_active = .{ .primitive = .gray_300 },
    .subtle_bg_hover = .{ .primitive = .gray_100 },
    .subtle_bg_active = .{ .primitive = .gray_200 },
    .danger_bg = .{ .primitive = .red_600 },
    .danger_bg_hover = .{ .primitive = .red_500 },
    .danger_fg = .{ .primitive = .red_600 },
    .success_bg = .{ .primitive = .green_600 },
    .success_fg = .{ .primitive = .green_600 },
    .warning_bg = .{ .primitive = .amber_500 },
    .warning_fg = .{ .primitive = .amber_500 },
    .info_icon = .{ .alias = .accent_fg },
    .focus_ring = .{ .primitive = .blue_500 },
    .disabled_bg = .{ .primitive = .gray_100 },
    .disabled_ink = .{ .primitive = .gray_400 },
    .ink_id = .{ .primitive = .blue_700 },
    .tool_fg = .{ .literal = rgb(0x8e521e) },
    .tool_soft = .{ .literal = rgba(0x8e521e1f) },
    .tool_border = .{ .literal = rgba(0x8e521e4d) },
    .btn_primary_kbd_bg = .{ .primitive = .blue_600 },
    .btn_primary_kbd_border = .{ .primitive = .blue_600 },
    .btn_primary_kbd_fg = .{ .primitive = .white },
    .toggle_off_bg = .{ .primitive = .gray_200 },
    .toggle_off_border = .{ .primitive = .gray_300 },
    .toggle_off_knob = .{ .primitive = .gray_600 },
    .toggle_on_bg = .{ .literal = rgb(0x3d526b) },
    .toggle_on_border = .{ .literal = rgb(0x2c3f55) },
    .toggle_on_knob = .{ .primitive = .white },
    .badge_neutral_bg = .{ .primitive = .gray_100 },
    .badge_neutral_border = .{ .primitive = .gray_200 },
    .badge_neutral_fg = .{ .primitive = .gray_600 },
    .badge_accent_bg = .{ .literal = rgb(0xe4eef9) },
    .badge_accent_border = .{ .literal = rgb(0xbfd4ee) },
    .badge_accent_fg = .{ .primitive = .blue_700 },
    .badge_success_bg = .{ .literal = rgb(0xe3f2e8) },
    .badge_success_border = .{ .literal = rgb(0xb3dac0) },
    .badge_success_fg = .{ .primitive = .green_600 },
    .badge_warn_bg = .{ .literal = rgb(0xf8eedc) },
    .badge_warn_border = .{ .literal = rgb(0xe1c48b) },
    .badge_warn_fg = .{ .literal = rgb(0x87590e) },
    .badge_danger_bg = .{ .literal = rgb(0xfae8e7) },
    .badge_danger_border = .{ .literal = rgb(0xe3b0ad) },
    .badge_danger_fg = .{ .primitive = .red_600 },
    .diff_add = .{ .literal = rgb(0xe1f1e6) },
    .diff_mod = .{ .literal = rgb(0xf7edd4) },
    .diff_del = .{ .literal = rgb(0xf6e2e1) },
    .strip_fg = .{ .primitive = .gray_600 },
    .ring_track = .{ .primitive = .gray_200 },
    .ring_fill = .{ .primitive = .gray_600 },
    .gauge_track = .{ .primitive = .gray_200 },
    .gauge_fill = .{ .primitive = .gray_600 },
    .gauge_tick = .{ .primitive = .gray_950 },
    .popover_bg = .{ .primitive = .white },
    .popover_border = .{ .primitive = .gray_300 },
    .transparent = .{ .literal = .{} },
});

/// Builds a `ModeColors` table from a `ymui.themes.SemanticTokens` preset.
/// Solid recipe fills (`accent_bg`, `danger_bg`, `success_bg`, `warning_bg`) are chosen so every
/// `recipes.zig` pairing (`ink_on_accent` on accent/danger/success, `canvas` on warning) meets
/// WCAG AA (>= 4.5:1) in both dark and light modes.
pub fn mode_colors_from_semantic(sem: ymui.themes.SemanticTokens) ModeColors {
    const is_light = sem.canvas.r > 127 and sem.canvas.g > 127 and sem.canvas.b > 127;
    const accent_bg_hover = if (is_light)
        sem.accent_active
    else
        ymui.themes.mix(sem.accent_fill, sem.accent_active, 50);
    return .init(.{
        .canvas = .{ .literal = sem.canvas },
        .surface = .{ .literal = sem.surface },
        .surface_raised = .{ .literal = sem.raised },
        .surface_sunken = .{ .literal = sem.bg },
        .border_default = .{ .literal = sem.border },
        .border_strong = .{ .literal = sem.border_focus },
        .border_focus = .{ .literal = sem.border_focus },
        .ink = .{ .literal = sem.text },
        .ink_muted = .{ .literal = sem.muted },
        .ink_faint = .{ .literal = sem.faint },
        .ink_on_accent = .{ .literal = sem.accent_ink },
        .accent_bg = .{ .literal = sem.accent_fill },
        .accent_bg_hover = .{ .literal = accent_bg_hover },
        .accent_bg_active = .{ .literal = sem.accent_active },
        .accent_fg = .{ .literal = sem.accent },
        .accent_border = .{ .literal = if (is_light) sem.accent_fill else sem.btn_primary_border },
        .neutral_bg = .{ .literal = sem.btn_sec_bg },
        .neutral_bg_hover = .{ .literal = sem.btn_sec_hover_bg },
        .neutral_bg_active = .{ .literal = sem.selection },
        .subtle_bg_hover = .{ .literal = sem.btn_subtle_hover_bg },
        .subtle_bg_active = .{ .literal = sem.selection },
        .danger_bg = .{ .literal = if (is_light) sem.danger else sem.btn_danger_bg },
        .danger_bg_hover = .{
            .literal = if (is_light) sem.btn_danger_hover_fg else sem.btn_danger_hover_bg,
        },
        .danger_fg = .{ .literal = sem.danger },
        .success_bg = .{ .literal = if (is_light) sem.success else sem.badge_success_bg },
        .success_fg = .{ .literal = sem.success },
        .warning_bg = .{ .literal = sem.warning },
        .warning_fg = .{ .literal = sem.warning },
        .info_icon = .{ .literal = sem.accent },
        .focus_ring = .{ .literal = sem.border_focus },
        .disabled_bg = .{ .literal = sem.surface_2 },
        .disabled_ink = .{ .literal = sem.faint },
        .ink_id = .{ .literal = sem.ink_id },
        .tool_fg = .{ .literal = sem.tool },
        .tool_soft = .{ .literal = sem.tool_soft },
        .tool_border = .{ .literal = sem.tool_border },
        .btn_primary_kbd_bg = .{ .literal = sem.btn_primary_kbd_bg },
        .btn_primary_kbd_border = .{ .literal = sem.btn_primary_kbd_border },
        .btn_primary_kbd_fg = .{ .literal = sem.btn_primary_kbd_fg },
        .toggle_off_bg = .{ .literal = sem.toggle_off_bg },
        .toggle_off_border = .{ .literal = sem.toggle_off_border },
        .toggle_off_knob = .{ .literal = sem.toggle_off_knob },
        .toggle_on_bg = .{ .literal = sem.toggle_on_bg },
        .toggle_on_border = .{ .literal = sem.toggle_on_border },
        .toggle_on_knob = .{ .literal = sem.toggle_on_knob },
        .badge_neutral_bg = .{ .literal = sem.badge_neutral_bg },
        .badge_neutral_border = .{ .literal = sem.badge_neutral_border },
        .badge_neutral_fg = .{ .literal = sem.badge_neutral_fg },
        .badge_accent_bg = .{ .literal = sem.badge_accent_bg },
        .badge_accent_border = .{ .literal = sem.badge_accent_border },
        .badge_accent_fg = .{ .literal = sem.badge_accent_fg },
        .badge_success_bg = .{ .literal = sem.badge_success_bg },
        .badge_success_border = .{ .literal = sem.badge_success_border },
        .badge_success_fg = .{ .literal = sem.badge_success_fg },
        .badge_warn_bg = .{ .literal = sem.badge_warn_bg },
        .badge_warn_border = .{ .literal = sem.badge_warn_border },
        .badge_warn_fg = .{ .literal = sem.badge_warn_fg },
        .badge_danger_bg = .{ .literal = sem.badge_danger_bg },
        .badge_danger_border = .{ .literal = sem.badge_danger_border },
        .badge_danger_fg = .{ .literal = sem.badge_danger_fg },
        .diff_add = .{ .literal = sem.diff_add },
        .diff_mod = .{ .literal = sem.diff_mod },
        .diff_del = .{ .literal = sem.diff_del },
        .strip_fg = .{ .literal = sem.strip_fg },
        .ring_track = .{ .literal = sem.ring_track },
        .ring_fill = .{ .literal = sem.ring_fill },
        .gauge_track = .{ .literal = sem.gauge_track },
        .gauge_fill = .{ .literal = sem.gauge_fill },
        .gauge_tick = .{ .literal = sem.gauge_tick },
        .popover_bg = .{ .literal = sem.popover_bg },
        .popover_border = .{ .literal = sem.popover_border },
        .transparent = .{ .literal = .{} },
    });
}

/// Canonical ThemeSource for `Targino Dark` (dark mode) paired with `Ymir Light` (light mode).
pub fn targino_dark_source() ThemeSource {
    return .{
        .colors = .init(.{
            .dark = mode_colors_from_semantic(ymui.themes.canonical_tokens(.targino)),
            .light = mode_colors_from_semantic(ymui.themes.canonical_tokens(.ymir_light)),
        }),
    };
}

/// Canonical ThemeSource for `Classic Dark` (dark mode) paired with `Ymir Light` (light mode).
pub fn classic_dark_source() ThemeSource {
    return .{
        .colors = .init(.{
            .dark = mode_colors_from_semantic(ymui.themes.canonical_tokens(.classic_dark)),
            .light = mode_colors_from_semantic(ymui.themes.canonical_tokens(.ymir_light)),
        }),
    };
}

/// Canonical ThemeSource for `Ymir Light` (light mode; compile with `.mode = .light`) paired with
/// `Targino Dark` as the dark fallback in the two-mode table.
pub fn ymir_light_source() ThemeSource {
    return .{
        .colors = .init(.{
            .dark = mode_colors_from_semantic(ymui.themes.canonical_tokens(.targino)),
            .light = mode_colors_from_semantic(ymui.themes.canonical_tokens(.ymir_light)),
        }),
    };
}

/// The editable data of a theme: what a theme file changes.
pub const ThemeSource = struct {
    primitives: Primitives = .{},
    colors: std.EnumArray(ThemeMode, ModeColors) = .init(.{
        .dark = default_dark_colors,
        .light = default_light_colors,
    }),
    border_px: std.EnumArray(BorderToken, f32) = .init(.{
        .none = 0,
        .thin = 1,
        .thick = 2,
        .focus = 2,
    }),
    type_roles: std.EnumArray(TypeRole, TypeSpec) = .init(.{
        .caption = .{ .step = 0 },
        .body = .{ .step = 3 },
        .label = .{ .step = 2, .weight = .medium },
        .label_strong = .{ .step = 2, .weight = .semibold },
        .heading_sm = .{ .step = 4, .weight = .semibold },
        .heading_md = .{ .step = 5, .weight = .semibold },
        .heading_lg = .{ .step = 7, .weight = .bold },
        .code = .{ .step = 2, .family = .mono },
    }),
    elevation_blur_px: std.EnumArray(ElevationToken, f32) = .init(.{
        .flat = 0,
        .raised = 6,
        .overlay = 16,
    }),
    motion_step: std.EnumArray(MotionRole, u8) = .init(.{
        .instant = 0,
        .press = 1,
        .fade = 3,
        .slide = 4,
    }),
    components: ComponentSource = .{},
};

pub const ResolveError = error{ AliasCycle, AliasTooDeep, ScaleStepOutOfRange };

/// Resolves the color of `role` through its alias chain (at most `MAX_ALIAS_DEPTH` links).
pub fn resolve_color(
    colors: *const ModeColors,
    palette: *const Palette,
    role: ColorRole,
) ResolveError!Rgba {
    var seen: std.EnumSet(ColorRole) = .empty;
    var current = role;
    var depth: u32 = 0;
    while (depth <= MAX_ALIAS_DEPTH) : (depth += 1) {
        if (seen.contains(current)) return error.AliasCycle;
        seen.insert(current);
        switch (colors.get(current)) {
            .primitive => |p| return palette.get(p),
            .literal => |c| return c,
            .alias => |next| current = next,
        }
    }
    return error.AliasTooDeep;
}

pub fn resolve_value(
    colors: *const ModeColors,
    palette: *const Palette,
    value: ColorValue,
) ResolveError!Rgba {
    return switch (value) {
        .primitive => |p| palette.get(p),
        .literal => |c| c,
        .alias => |role| resolve_color(colors, palette, role),
    };
}

pub const SemanticTokens = struct {
    colors: std.EnumArray(ColorRole, Rgba),
    space: std.EnumArray(SpaceToken, f32),
    radius: std.EnumArray(RadiusToken, f32),
    border: std.EnumArray(BorderToken, f32),
    typography: std.EnumArray(TypeRole, ResolvedTypography),
    elevation: std.EnumArray(ElevationToken, Shadow),
    motion: std.EnumArray(MotionRole, MotionCurve),
    /// One `rem` in the unit of the frame.
    rem_px: f32,
};

/// The frozen core tokens for one `ThemeEnv`: every alias resolved, every length in the unit.
pub const CompiledTheme = struct {
    env: ThemeEnv,
    semantic: SemanticTokens,
    component: ComponentTokens,

    pub fn compile(source: *const ThemeSource, env: ThemeEnv) ResolveError!CompiledTheme {
        assert(env.ui_scale > 0);
        const cells = env.unit == .cell;
        const scale = env.ui_scale * density_factor(env.density);
        const prim = &source.primitives;
        const mode_colors = source.colors.getPtrConst(env.mode);

        var colors: std.EnumArray(ColorRole, Rgba) = undefined;
        for (std.enums.values(ColorRole)) |role| {
            colors.set(role, try resolve_color(mode_colors, &prim.palette, role));
        }
        if (env.contrast == .high) {
            colors.set(.border_default, colors.get(.border_strong));
            colors.set(.ink_muted, colors.get(.ink));
            colors.set(.border_focus, colors.get(.ink));
        }

        var space: std.EnumArray(SpaceToken, f32) = undefined;
        for (std.enums.values(SpaceToken), 0..) |token, i| {
            space.set(token, length(prim.space_px[i] * scale, cells));
        }
        var radius: std.EnumArray(RadiusToken, f32) = undefined;
        for (std.enums.values(RadiusToken), 0..) |token, i| {
            const px = prim.radius_px[i] * env.ui_scale;
            radius.set(token, if (cells) (if (px > 0) 1 else 0) else px);
        }
        var border: std.EnumArray(BorderToken, f32) = undefined;
        for (std.enums.values(BorderToken)) |token| {
            const px = source.border_px.get(token);
            border.set(token, if (cells) (if (px > 0) 1 else 0) else px * env.ui_scale);
        }
        var typography: std.EnumArray(TypeRole, ResolvedTypography) = undefined;
        for (std.enums.values(TypeRole)) |role| {
            const spec = source.type_roles.get(role);
            if (spec.step >= SCALE_STEPS) return error.ScaleStepOutOfRange;
            const em = prim.type_em_px[spec.step] * env.ui_scale;
            typography.set(role, .{
                .family = spec.family,
                .em_px = if (cells) 1 else em,
                .line_height_px = if (cells) 1 else @round(em * 1.4),
                .weight = spec.weight,
                .tui_bold = @backingInt(spec.weight) >= @backingInt(FontWeight.semibold),
            });
        }
        var elevation: std.EnumArray(ElevationToken, Shadow) = undefined;
        for (std.enums.values(ElevationToken)) |token| {
            const blur = source.elevation_blur_px.get(token);
            elevation.set(token, if (cells or blur == 0) .none else .{
                .offset_y = @round(blur / 3),
                .blur = blur * env.ui_scale,
                .color = .{ .a = if (env.mode == .dark) 120 else 48 },
            });
        }
        var motion: std.EnumArray(MotionRole, MotionCurve) = undefined;
        for (std.enums.values(MotionRole)) |role| {
            const step = source.motion_step.get(role);
            if (step >= SCALE_STEPS) return error.ScaleStepOutOfRange;
            motion.set(role, .{ .duration_ms = prim.motion_ms[step], .easing = .ease_out });
        }

        const comp = &source.components;
        var component: ComponentTokens = undefined;
        for (std.enums.values(ControlSize)) |size| {
            const raw_h = comp.control_height_px.get(size) + density_height_delta(env.density);
            const height_px = @max(@as(f32, 1), raw_h);
            component.control_height.set(size, if (cells) 1 else height_px * env.ui_scale);
            component.control_pad_x.set(size, space.get(comp.control_pad_x.get(size)));
            component.control_pad_y.set(
                size,
                if (cells) 0 else space.get(comp.control_pad_y.get(size)),
            );
            component.control_radius.set(size, comp.control_radius.get(size));
            component.control_gap.set(size, space.get(comp.control_gap.get(size)));
            component.control_type.set(size, comp.control_type.get(size));
        }
        return .{
            .env = env,
            .semantic = .{
                .colors = colors,
                .space = space,
                .radius = radius,
                .border = border,
                .typography = typography,
                .elevation = elevation,
                .motion = motion,
                .rem_px = if (cells) 1 else env.rem_px * env.ui_scale,
            },
            .component = component,
        };
    }

    pub fn color(theme: *const CompiledTheme, role: ColorRole) Rgba {
        return theme.semantic.colors.get(role);
    }
};

/// The compiled core tokens, as level-3 code names them.
pub const CoreTokens = CompiledTheme;

fn density_factor(density: Density) f32 {
    return switch (density) {
        .compact => 0.75,
        .default => 1,
        .comfortable => 1.25,
    };
}

fn density_height_delta(density: Density) f32 {
    return switch (density) {
        .compact => -4,
        .default => 0,
        .comfortable => 4,
    };
}

/// A pixel length in the unit of the frame: cells round to whole cells.
fn length(px: f32, cells: bool) f32 {
    if (!cells) return px;
    if (px == 0) return 0;
    return @max(1, @round(px / PIXELS_PER_CELL));
}

test "titan: tokens compile both modes and units" {
    const source: ThemeSource = .{};
    const dark = try CompiledTheme.compile(&source, .{});
    const light = try CompiledTheme.compile(&source, .{ .mode = .light });
    try std.testing.expect(!rgba_eql(dark.color(.canvas), light.color(.canvas)));
    try std.testing.expect(rgba_eql(dark.color(.border_focus), dark.color(.focus_ring)));
    const cells = try CompiledTheme.compile(&source, .{ .unit = .cell });
    try std.testing.expectEqual(1, cells.component.control_height.get(.md));
    try std.testing.expectEqual(28, dark.component.control_height.get(.md));
    const compact = try CompiledTheme.compile(&source, .{ .density = .compact });
    try std.testing.expect(compact.semantic.space.get(.md) < dark.semantic.space.get(.md));
}

test "titan: tokens reject alias cycles" {
    var source: ThemeSource = .{};
    source.colors.getPtr(.dark).set(.accent_bg, .{ .alias = .accent_fg });
    source.colors.getPtr(.dark).set(.accent_fg, .{ .alias = .accent_bg });
    try std.testing.expectError(error.AliasCycle, CompiledTheme.compile(&source, .{}));
}

test "titan: tokens mix colors" {
    const a = rgb(0x000000);
    const b = rgb(0xc8c8c8);
    try std.testing.expectEqual(100, mix(a, b, 50).r);
    try std.testing.expect(rgba_eql(a, mix(a, b, 0)));
}
