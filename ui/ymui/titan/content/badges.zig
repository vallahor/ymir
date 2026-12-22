//! Small status labels: the tone of a badge and a progress bar, and the chip look that Badge,
//! KeyHint and Tag share.

const command = @import("ymui").command;
const context = @import("ymui").context;
const element = @import("ymui").element;

const Context = context.Context;
const ColorToken = command.ColorToken;

/// The icon size shared by every chip across the kit and screens (12 logical px at scale 1).
pub const CHIP_ICON_SIZE: command.IconSize = .small;

/// The meaning of a badge or a progress bar; each tone but `neutral` is a theme token.
pub const Tone = enum(u8) { neutral, accent, success, warning, danger };

/// The color token of a tone: `neutral` is muted.
pub fn tone_color(tone: Tone) ColorToken {
    return switch (tone) {
        .neutral => .muted,
        .accent => .accent,
        .success => .success,
        .warning => .warning,
        .danger => .danger,
    };
}
/// The color of text in a tone: the accent fill is too dark for text in some themes.
pub fn tone_ink(tone: Tone) ColorToken {
    return if (tone == .accent) .accent_text else tone_color(tone);
}

/// The chip look. A frame takes a whole cell on each side in a terminal: there the raised fill
/// alone marks the chip, so it stays one line high.
pub fn chip_look(ctx: *const Context, disabled: bool) element.Resolved {
    var look = element.resolve(ctx, .chip, .none, .{ .disabled = disabled });
    if (ctx.metrics.unit == .cell) look.border = .none;
    return look;
}

/// A chip is as high as a compact control in pixels and one line in cells.
pub fn chip_height(ctx: *const Context) element.Sizing {
    return switch (ctx.metrics.unit) {
        .cell => .fit,
        .pixel => .{ .fixed = ctx.metrics.control_height(.compact) },
    };
}
