//! An image viewport. Until the render command has a source handle, show alt text.
const std = @import("std");
const context = @import("context.zig");
const element = @import("element.zig");
const command = @import("command.zig");
const metrics = @import("metrics.zig");
const Key = @import("id.zig").Key;

pub const ImageId = enum(u32) { _ };
pub const Fit = enum { contain, cover, stretch };

pub const ImageOptions = struct {
    key: Key = .none,
    tag: []const u8 = "",
    source: ?ImageId = null,
    source_size: ?metrics.Size = null,
    fit: Fit = .contain,
    alt: []const u8 = "",
    loading: bool = false,
    width: ?f32 = null,
    height: ?f32 = null,
    disabled: bool = false,
    tab_index: u16 = 0,
};

pub const Placement = struct {
    /// The destination in viewport-local coordinates.
    box: metrics.Rect,
    /// The portion of the source to draw, with coordinates between 0 and 1.
    uv: metrics.Rect = .{ .x = 0, .y = 0, .width = 1, .height = 1 },
};

/// Fit the source at the center. A cover crop does not paint outside the viewport.
pub fn placement(view: metrics.Size, source: metrics.Size, fit: Fit) ?Placement {
    if (!valid_size(view) or !valid_size(source)) return null;
    var result: Placement = .{ .box = .{
        .x = 0,
        .y = 0,
        .width = view.width,
        .height = view.height,
    } };
    const scale_x = @as(f64, view.width) / source.width;
    const scale_y = @as(f64, view.height) / source.height;
    switch (fit) {
        .stretch => {},
        .contain => {
            const scale = @min(scale_x, scale_y);
            result.box.width = @floatCast(source.width * scale);
            result.box.height = @floatCast(source.height * scale);
            result.box.x = (view.width - result.box.width) / 2;
            result.box.y = (view.height - result.box.height) / 2;
        },
        .cover => {
            const scale = @max(scale_x, scale_y);
            result.uv.width = @floatCast(scale_x / scale);
            result.uv.height = @floatCast(scale_y / scale);
            result.uv.x = (1 - result.uv.width) / 2;
            result.uv.y = (1 - result.uv.height) / 2;
        },
    }
    return result;
}

fn valid_size(size: metrics.Size) bool {
    return std.math.isFinite(size.width) and size.width > 0 and
        std.math.isFinite(size.height) and size.height > 0;
}

/// Draw the loading placeholder or alt-text fallback. Return the fitted box if the caller
/// supplied source dimensions and a handle; the current renderer cannot draw that handle.
pub fn image(
    ctx: *context.Context,
    src: std.lang.SourceLocation,
    options: ImageOptions,
) context.Error!?Placement {
    const size: metrics.Size = .{
        .width = options.width orelse ctx.metrics.line * 8,
        .height = options.height orelse ctx.metrics.line * 3,
    };
    std.debug.assert(valid_size(size));
    const icon: command.Icon = if (options.loading) .loader_circle else .layout_grid;
    const caption = if (options.loading) "Loading image" else if (options.alt.len != 0)
        options.alt
    else
        "Image unavailable";
    _ = try element.box_begin(ctx, src, .{
        .key = options.key,
        .tag = options.tag,
        .semantic = .image,
        .accessible_label = caption,
        .width = .{ .fixed = size.width },
        .height = .{ .fixed = size.height },
        .fill = if (options.loading) .raised else .surface,
        .radius = .card,
        .clip_x = true,
        .clip_y = true,
        .align_x = .center,
        .align_y = .center,
        .gap = .sm,
    });
    defer element.box_end(ctx);
    const color: command.ColorToken = if (options.disabled) .faint else .muted;
    if (ctx.metrics.unit == .pixel) _ = try element.label(ctx, @src(), icon.glyph(), .{
        .icon = icon,
        .color = color,
        .wrap = .none,
    });
    _ = try element.label(ctx, @src(), caption, .{ .color = color, .wrap = .none });
    if (options.loading or options.source == null) return null;
    return placement(size, options.source_size orelse return null, options.fit);
}
