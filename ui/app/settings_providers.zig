//! Settings > Providers: each provider, its key state and the action that sets its key.
const std = @import("std");
const ymui = @import("ymui");
const palette_file = @import("palette.zig");
const Status = @import("status.zig").Status;

pub const Error = ymui.context.Error || std.mem.Allocator.Error;

/// Draws the page in the Settings content column. The app's write handler takes the action.
pub fn draw(
    ctx: *ymui.Context,
    palette: *palette_file.Palette,
    status: *const Status,
) Error!?palette_file.Action {
    _ = palette;
    _ = status;
    _ = try ymui.label(ctx, @src(), "Providers", .{ .role = .bold });
    return null;
}
