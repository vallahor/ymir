//! The vertical spacing of the graphical workspace, in logical pixels at UI scale 1.
const Spacing = @This();
const titan = @import("titan");

scale: i32 = 100,
message: i32 = 8,
footer: i32 = 14,
reply: i32 = 4,
run: i32 = 8,
tool_row: i32 = 2,
notice: i32 = 3,
queue: i32 = 12,
subagent_row: i32 = 24,
sidebar_icon: i32 = 14,
pub const DEFAULT: Spacing = .{};
pub const SCALE_MIN = 25;
pub const SCALE_MAX = 200;
pub const GAP_MAX = 40;
pub const SUBAGENT_ROW_MIN = 18;
pub const SUBAGENT_ROW_MAX = 40;
pub const SIDEBAR_ICON_MIN = 10;
pub const SIDEBAR_ICON_MAX = 20;
pub const UI_FONT_DEFAULT = 14;
pub const UI_FONT_MIN = 11;
pub const UI_FONT_MAX = 20;
pub const CODE_FONT_DEFAULT = 13;
pub const CODE_FONT_MIN = 10;
pub const CODE_FONT_MAX = 20;

pub const Gap = enum { message, footer, reply, run, tool_row, notice, queue };

pub fn value(spacing: Spacing, gap: Gap) i32 {
    return switch (gap) {
        inline else => |kind| @field(spacing, @tagName(kind)),
    };
}

pub fn set(spacing: *Spacing, gap: Gap, logical_pixels: i32) void {
    switch (gap) {
        inline else => |kind| @field(spacing, @tagName(kind)) = logical_pixels,
    }
}

/// Apply the difference from the default gap to an existing frame height. The base can
/// contain parts that are not part of the gap, such as the line under a queue header.
pub fn height(spacing: Spacing, metrics: *const titan.Metrics, gap: Gap, base: f32) f32 {
    if (metrics.unit == .cell) return base;
    const initial: f32 = @floatFromInt(DEFAULT.value(gap));
    return @max(0, base + spacing.pixels(metrics, gap) - initial * (metrics.line / 20));
}

/// A gap that has its own box, in frame units. Cells do not add pixel gaps.
pub fn pixels(spacing: Spacing, metrics: *const titan.Metrics, gap: Gap) f32 {
    if (metrics.unit == .cell) return 0;
    const scaled: f32 = @floatFromInt(spacing.value(gap) * spacing.scale);
    return scaled / 100 * (metrics.line / 20);
}

/// Subagent rows do not use the gap scale.
pub fn subagent_height(spacing: Spacing, metrics: *const titan.Metrics, base: f32) f32 {
    if (metrics.unit == .cell) return base;
    const change: f32 = @floatFromInt(spacing.subagent_row - DEFAULT.subagent_row);
    return base + change * (metrics.line / 20);
}
