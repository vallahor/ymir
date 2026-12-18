//! The system appearance (light, dark, high contrast) and the accent color, as a closed set.
//! Titan reads no OS state: the host passes what it read, and a headless test sets an
//! override. With neither, the comptime defaults apply.

const std = @import("std");
const tokens = @import("tokens.zig");

pub const SystemAppearance = enum(u8) {
    light,
    dark,
    high_contrast_light,
    high_contrast_dark,

    pub fn mode(appearance: SystemAppearance) tokens.ThemeMode {
        return switch (appearance) {
            .light, .high_contrast_light => .light,
            .dark, .high_contrast_dark => .dark,
        };
    }

    pub fn contrast(appearance: SystemAppearance) tokens.Contrast {
        return switch (appearance) {
            .light, .dark => .normal,
            .high_contrast_light, .high_contrast_dark => .high,
        };
    }

    /// `base` with the mode and contrast of the appearance.
    pub fn env(appearance: SystemAppearance, base: tokens.ThemeEnv) tokens.ThemeEnv {
        var result = base;
        result.mode = appearance.mode();
        result.contrast = appearance.contrast();
        return result;
    }
};

/// What the host read from the system, with overrides for headless tests.
pub const SystemProbe = struct {
    /// Set by the host from the OS, or null when unknown.
    host_appearance: ?SystemAppearance = null,
    host_accent: ?tokens.Rgba = null,
    /// Set by tests; wins over the host values.
    override_appearance: ?SystemAppearance = null,
    override_accent: ?tokens.Rgba = null,

    pub const default_appearance: SystemAppearance = .dark;
    pub const default_accent: ?tokens.Rgba = null;

    pub fn appearance(probe: SystemProbe) SystemAppearance {
        return probe.override_appearance orelse probe.host_appearance orelse default_appearance;
    }

    pub fn accent(probe: SystemProbe) ?tokens.Rgba {
        return probe.override_accent orelse probe.host_accent orelse default_accent;
    }

    /// Writes the accent color (when one is known) into the accent roles of both modes.
    pub fn apply_accent(probe: SystemProbe, source: *tokens.ThemeSource) void {
        const color = probe.accent() orelse return;
        for (std.enums.values(tokens.ThemeMode)) |theme_mode| {
            const colors = source.colors.getPtr(theme_mode);
            const toward: tokens.Rgba = if (theme_mode == .dark)
                tokens.rgb(0xffffff)
            else
                tokens.rgb(0x000000);
            colors.set(.accent_bg, .{ .literal = color });
            colors.set(.accent_bg_hover, .{ .literal = tokens.mix(color, toward, 15) });
            colors.set(
                .accent_bg_active,
                .{ .literal = tokens.mix(color, tokens.rgb(0x000000), 20) },
            );
            colors.set(.accent_border, .{ .literal = tokens.mix(color, toward, 25) });
            colors.set(.focus_ring, .{ .literal = color });
        }
    }
};

test "titan: system appearance maps to the theme env" {
    const probe: SystemProbe = .{
        .host_appearance = .light,
        .override_appearance = .high_contrast_dark,
    };
    const env = probe.appearance().env(.{});
    try std.testing.expectEqual(tokens.ThemeMode.dark, env.mode);
    try std.testing.expectEqual(tokens.Contrast.high, env.contrast);
    try std.testing.expectEqual(SystemAppearance.dark, (SystemProbe{}).appearance());
}

test "titan: system accent hook changes the compiled accent" {
    var source: tokens.ThemeSource = .{};
    const probe: SystemProbe = .{ .override_accent = tokens.rgb(0xff8800) };
    probe.apply_accent(&source);
    const theme = try tokens.CompiledTheme.compile(&source, .{});
    try std.testing.expect(tokens.rgba_eql(tokens.rgb(0xff8800), theme.color(.accent_bg)));
    try std.testing.expect(tokens.rgba_eql(tokens.rgb(0xff8800), theme.color(.border_focus)));
}
