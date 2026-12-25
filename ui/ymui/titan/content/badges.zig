//! Small status labels: the tone of a badge and a progress bar, and the chip look that Badge,
//! KeyHint and Tag share.

const command = @import("ymui").command;
const context = @import("ymui").context;
const element = @import("ymui").element;
const themes = @import("ymui").themes;

const Context = context.Context;
const ColorToken = command.ColorToken;
const Rgba = command.Rgba;

/// The icon size shared by every chip across the kit and screens (12 logical px at scale 1).
pub const CHIP_ICON_SIZE: command.IconSize = .small;

/// Unified inline chip height in logical pixels at scale 1 (spec 1.2).
pub const INLINE_CHIP_HEIGHT_PX: f32 = 22;

/// Unified inline chip kinds across composer, timeline, attachments, and mentions (spec 1.2).
pub const ChipKind = enum(u8) {
    image,
    file,
    symbol,
    diff,
    paste,
    quote,
    subagent,
    workflow,
    secret,
    text,
    forge,
    session,

    /// Semantic 12px icon glyph for each inline chip kind.
    pub fn icon(kind: ChipKind) command.Icon {
        return switch (kind) {
            .image => .layout_grid,
            .file => .file,
            .symbol => .box,
            .diff => .file_diff,
            .paste => .copy,
            .quote => .message_square,
            .subagent => .cpu,
            .workflow => .zap,
            .secret => .shield,
            .text => .paperclip,
            .forge => .git_pull_request,
            .session => .layers,
        };
    }

    /// Semantic icon color resolved from the active theme's `SemanticTokens`.
    pub fn icon_color(kind: ChipKind, sem: themes.SemanticTokens) Rgba {
        return switch (kind) {
            .image => sem.img_chip_icon,
            .file => sem.accent,
            .symbol => sem.tool,
            .diff => sem.warning,
            .paste => sem.muted,
            .quote => sem.purple,
            .subagent => sem.purple,
            .workflow => sem.accent,
            .secret => sem.warning,
            .text => sem.muted,
            .forge => sem.success,
            .session => sem.session_current,
        };
    }

    /// Fallback semantic badge tone when rendering in cell mode.
    pub fn tone(kind: ChipKind) Tone {
        return switch (kind) {
            .image, .file, .workflow, .session => .accent,
            .symbol, .diff, .secret => .warning,
            .forge => .success,
            .paste, .quote, .subagent, .text => .neutral,
        };
    }
};

/// Resolution and expansion state of a unified inline chip (spec 1.2).
pub const ChipState = enum(u8) {
    normal,
    eager,
    deferred,
    failed,
};

/// Opaque background, border, and foreground triple for semantic badges and pills.
pub const BadgeColors = struct {
    bg: Rgba,
    border: Rgba,
    fg: Rgba,
};

/// Resolves opaque semantic badge colors for `tone` from the active theme tokens.
pub fn badge_colors(tone: Tone, sem: themes.SemanticTokens) BadgeColors {
    return switch (tone) {
        .neutral => .{
            .bg = sem.badge_neutral_bg,
            .border = sem.badge_neutral_border,
            .fg = sem.badge_neutral_fg,
        },
        .accent => .{
            .bg = sem.badge_accent_bg,
            .border = sem.badge_accent_border,
            .fg = sem.badge_accent_fg,
        },
        .success => .{
            .bg = sem.badge_success_bg,
            .border = sem.badge_success_border,
            .fg = sem.badge_success_fg,
        },
        .warning => .{
            .bg = sem.badge_warn_bg,
            .border = sem.badge_warn_border,
            .fg = sem.badge_warn_fg,
        },
        .danger => .{
            .bg = sem.badge_danger_bg,
            .border = sem.badge_danger_border,
            .fg = sem.badge_danger_fg,
        },
    };
}

/// Theme-scoped eager/tool micro-badge colors (prevents cyan-on-amber clashes in Classic Dark).
pub fn tool_badge_colors(sem: themes.SemanticTokens) BadgeColors {
    return .{
        .bg = sem.tool_soft,
        .border = sem.tool_border,
        .fg = sem.tool,
    };
}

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

/// Unified inline chip height: 22 logical px at scale 1 in pixels and one line in cells (spec 1.2).
pub fn inline_chip_height(ctx: *const Context) element.Sizing {
    return switch (ctx.metrics.unit) {
        .cell => .fit,
        .pixel => .{ .fixed = ctx.metrics.inline_chip_height() },
    };
}
