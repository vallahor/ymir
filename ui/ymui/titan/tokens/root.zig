//! Titan tokens: three token levels, the runtime theme loader and the system appearance.
//! It imports only `std`, `ymui`, `levi` and other Titan files (`zig build layer_check`).

const std = @import("std");

pub const tokens = @import("tokens.zig");
pub const loader = @import("loader.zig");
pub const system_appearance = @import("system_appearance.zig");

pub const Rgba = tokens.Rgba;
pub const rgb = tokens.rgb;
pub const rgba = tokens.rgba;
pub const mix = tokens.mix;
pub const rgba_eql = tokens.rgba_eql;
pub const PrimitiveColor = tokens.PrimitiveColor;
pub const Palette = tokens.Palette;
pub const Primitives = tokens.Primitives;
pub const ColorRole = tokens.ColorRole;
pub const SpaceToken = tokens.SpaceToken;
pub const RadiusToken = tokens.RadiusToken;
pub const BorderToken = tokens.BorderToken;
pub const TypeRole = tokens.TypeRole;
pub const ElevationToken = tokens.ElevationToken;
pub const MotionRole = tokens.MotionRole;
pub const FontFamily = tokens.FontFamily;
pub const FontWeight = tokens.FontWeight;
pub const TextDecor = tokens.TextDecor;
pub const ResolvedTypography = tokens.ResolvedTypography;
pub const Shadow = tokens.Shadow;
pub const MotionCurve = tokens.MotionCurve;
pub const ColorValue = tokens.ColorValue;
pub const ModeColors = tokens.ModeColors;
pub const ControlSize = tokens.ControlSize;
pub const ComponentTokens = tokens.ComponentTokens;
pub const ThemeMode = tokens.ThemeMode;
pub const Density = tokens.Density;
pub const Contrast = tokens.Contrast;
pub const Unit = tokens.Unit;
pub const ThemeEnv = tokens.ThemeEnv;
pub const ThemeSource = tokens.ThemeSource;
pub const SemanticTokens = tokens.SemanticTokens;
pub const targino_dark_source = tokens.targino_dark_source;
pub const CompiledTheme = tokens.CompiledTheme;
pub const CoreTokens = tokens.CoreTokens;
pub const SystemAppearance = system_appearance.SystemAppearance;
pub const SystemProbe = system_appearance.SystemProbe;

test {
    std.testing.refAllDecls(@This());
}
