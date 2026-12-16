//! Fit an image in a viewport. Keep the alt text available when pixels cannot draw.
const std = @import("std");
const context = @import("context.zig");
const element = @import("element.zig");
const command = @import("command.zig");
const metrics = @import("metrics.zig");
const Key = @import("id.zig").Key;

pub const ImageId = command.ImageId;
pub const Failure = enum {
    format,
    decode,
    encoded_limit,
    dimension_limit,
    decoded_limit,
    work_limit,
    pub fn label(failure: Failure) []const u8 {
        return switch (failure) {
            .format => "Unsupported image format",
            .decode => "Invalid image data",
            .encoded_limit => "Image file too large",
            .dimension_limit => "Image dimensions too large",
            .decoded_limit => "Too many image pixels",
            .work_limit => "Image needs too much memory",
        };
    }
};

pub const Fit = enum { contain, cover, fill, none };

pub const ImageOptions = struct {
    key: Key = .none,
    tag: []const u8 = "",
    source: ?ImageId = null,
    /// Source dimensions for aspect ratio and natural size. If absent, use the viewport size.
    source_size: ?metrics.Size = null,
    fit: Fit = .contain,
    /// Explicit destination and UV override (for zoomed/panned viewports).
    placement: ?Placement = null,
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
    uv: metrics.Rect = command.FULL_UV,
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
        .fill => {},
        .none => {
            result.box.width = @min(view.width, source.width);
            result.box.height = @min(view.height, source.height);
            result.box.x = (view.width - result.box.width) / 2;
            result.box.y = (view.height - result.box.height) / 2;
            result.uv.width = result.box.width / source.width;
            result.uv.height = result.box.height / source.height;
            result.uv.x = (1 - result.uv.width) / 2;
            result.uv.y = (1 - result.uv.height) / 2;
        },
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

/// Draw a source by handle, or a placeholder while loading. The returned placement is local
/// to the viewport. A renderer that cannot resolve the handle displays the alt text.
pub fn image(
    ctx: *context.Context,
    src: std.lang.SourceLocation,
    options: ImageOptions,
) context.Error!?Placement {
    const size: metrics.Size = .{
        .width = options.width orelse (ctx.metrics.line * 8),
        .height = options.height orelse (ctx.metrics.line * 3),
    };
    std.debug.assert(valid_size(size));
    const icon: command.Icon = if (options.loading) .loader_circle else .layout_grid;
    const caption = if (options.loading) "Loading image" else if (options.alt.len != 0)
        options.alt
    else
        "Image unavailable";
    const color: command.ColorToken = if (options.disabled) .faint else .muted;
    if (!options.loading) if (options.source) |source| {
        const chosen = options.placement orelse
            placement(size, options.source_size orelse size, options.fit);
        if (chosen) |fit| {
            try open_source(ctx, src, options, source, size, fit, caption, color);
            return fit;
        }
    };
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
    if (ctx.metrics.unit == .pixel) _ = try element.label(ctx, @src(), icon.glyph(), .{
        .icon = icon,
        .color = color,
        .wrap = .none,
    });
    _ = try element.label(ctx, @src(), caption, .{ .color = color, .wrap = .none });
    return null;
}

fn open_source(
    ctx: *context.Context,
    src: std.lang.SourceLocation,
    options: ImageOptions,
    source: ImageId,
    size: metrics.Size,
    fit: Placement,
    caption: []const u8,
    color: command.ColorToken,
) context.Error!void {
    const id = try ctx.make_id(src, options.key);
    const tag = try ctx.add_tag(id, options.tag);
    const label = try ctx.add_text(caption);
    const theme = &ctx.options.theme;
    const declaration = element.box_declaration(ctx, .{
        .width = .{ .fixed = size.width },
        .height = .{ .fixed = size.height },
    });
    try ctx.open(id, declaration, .{
        .semantic = .image,
        .tag = tag,
        .label = label,
        .color = .surface,
        .image = .{
            .box = fit.box,
            .payload = .{
                .source = source,
                .uv = fit.uv,
                .color = theme.rgba(.surface),
                .fallback = .{
                    .text = label,
                    .text_size = ctx.text_size(.ui, caption),
                    .text_color = theme.rgba(color),
                    .radius = ctx.metrics.radius(.card),
                },
            },
        },
    });
    ctx.close();
}
