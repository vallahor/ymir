//! The display settings of the GUI from its flags: reduced motion and the font scale. The font
//! scale multiplies the display's UI scale, so the text, the spacing and the line grow together
//! and the layout keeps its proportions.

const std = @import("std");
const builtin = @import("builtin");
const ymui = @import("ymui");
const paint = @import("paint.zig");

pub const FONT_SCALE_PERCENT_MIN = 50;
pub const FONT_SCALE_PERCENT_MAX = 300;

pub const Display = struct {
    reduce_motion: bool = false,
    log_drag: bool = false,
    /// macOS: the content under a transparent title bar (`titlebar.zig`); off with
    /// YMIR_TITLEBAR=0.
    unified_title: bool = true,
    hover_fades: bool = false,
    chat_rich_blocks: bool = true,
    font_scale_percent: u16 = 100,

    /// The options of the ymui context: the element budget of a window and reduced motion.
    pub fn context_options(display: Display) ymui.context.Options {
        var options: ymui.context.Options = .window;
        options.reduce_motion = display.reduce_motion;
        options.log_drag = display.log_drag;
        // The window never ends on a full element budget: it draws what fits.
        options.draw_on_overflow = true;
        for (&options.theme.styles.values) |*style| style.hover_fade = display.hover_fades;
        return options;
    }

    /// `scale` with the font scale on its UI scale; the window size and density stay.
    pub fn scaled(display: Display, scale: paint.Scale) paint.Scale {
        assert(display.font_scale_percent >= FONT_SCALE_PERCENT_MIN);
        assert(display.font_scale_percent <= FONT_SCALE_PERCENT_MAX);
        var result = scale;
        result.ui = scale.ui * @as(f32, @floatFromInt(display.font_scale_percent)) / 100;
        return result;
    }
};

const assert = std.debug.assert;
extern "c" fn ym_system_reduce_motion() c_int;

/// Read the accessibility default for a native window, not for a scripted run.
pub fn system_reduce_motion() bool {
    return switch (builtin.os.tag) {
        .macos => ym_system_reduce_motion() != 0,
        else => false,
    };
}

/// The percent of `--font-scale`, from FONT_SCALE_PERCENT_MIN to FONT_SCALE_PERCENT_MAX.
pub fn font_scale_of(text: []const u8) error{Usage}!u16 {
    const percent = std.fmt.parseInt(u16, text, 10) catch return error.Usage;
    if (percent < FONT_SCALE_PERCENT_MIN or percent > FONT_SCALE_PERCENT_MAX) return error.Usage;
    return percent;
}

test "gui settings: the font scale takes a percent in its limits" {
    try std.testing.expectEqual(125, try font_scale_of("125"));
    try std.testing.expectEqual(50, try font_scale_of("50"));
    try std.testing.expectEqual(300, try font_scale_of("300"));
    try std.testing.expectError(error.Usage, font_scale_of("49"));
    try std.testing.expectError(error.Usage, font_scale_of("301"));
    try std.testing.expectError(error.Usage, font_scale_of("1.5"));
    try std.testing.expectError(error.Usage, font_scale_of(""));
}

test "gui settings: the context has the element budget of a window and draws what fits" {
    const options = (Display{ .reduce_motion = true }).context_options();
    try std.testing.expectEqual(ymui.context.WINDOW_ELEMENTS_MAX, options.elements_max);
    try std.testing.expect(options.commands_max >= options.elements_max);
    try std.testing.expect(options.layout_elements_max >= options.elements_max);
    try std.testing.expect(options.draw_on_overflow);
    try std.testing.expect(options.reduce_motion);
}

test "gui settings: the font scale grows the UI scale, the line and the spacing, not the window" {
    const base: paint.Scale = .{
        .logical = .{ .width = 800, .height = 600 },
        .density = 2,
        .ui = 1.5,
    };
    const display: Display = .{ .font_scale_percent = 150 };
    const scale = display.scaled(base);
    try std.testing.expectEqual(2.25, scale.ui);
    try std.testing.expectEqual(2, scale.density);
    try std.testing.expectEqual(800, scale.logical.width);
    const metrics: ymui.Metrics = .pixels(scale.logical, scale.ui);
    try std.testing.expectEqual(45, metrics.line);
    try std.testing.expectEqual(18, metrics.space(.md));
    // 100 percent changes nothing.
    try std.testing.expectEqual(base, (Display{}).scaled(base));
}
