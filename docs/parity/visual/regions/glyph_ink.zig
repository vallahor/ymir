//! Measure visible ink, not the Clay line or the button that contains it.
const a = @import("inspect.zig");
const gui = @import("gui");
const Image = gui.png.Image;

const CROP_SIDE_MAX = 256;

fn light(image: Image, x: usize, y: usize) u16 {
    const c = image.pixel(@intCast(x), @intCast(y));
    return @as(u16, c[0]) + c[1] + c[2];
}

pub const Ink = struct { width: u16, height: u16, center_x_pt: f32, center_y_pt: f32 };

pub fn measure(image: Image, crop: a.Rect) ?Ink {
    const density: f32 = switch (image.width) {
        1920 => if (image.height == 1080) 1 else return null,
        2800 => if (image.height == 1800) 2 else return null,
        else => return null,
    };
    const b = gui.paint.pixel_rect(crop, density);
    if (b.width <= 0 or b.width > CROP_SIDE_MAX or b.height <= 0 or b.height > CROP_SIDE_MAX)
        return null;
    if (b.x < 0 or b.y < 0 or b.x + b.width > image.width or b.y + b.height > image.height)
        return null;
    const x0: usize = @intCast(b.x);
    const y0: usize = @intCast(b.y);
    const x1: usize = @intCast(b.x + b.width);
    const y1: usize = @intCast(b.y + b.height);
    var dark: u16 = 765;
    var bright: u16 = 0;
    for (y0..y1) |y| for (x0..x1) |x| {
        const value = light(image, x, y);
        dark = @min(dark, value);
        bright = @max(bright, value);
    };
    // Both themes paint light ink on dark ground. Reject an empty or shaded ground.
    if (bright - dark < 64) return null;
    var left = x1;
    var right = x0;
    var top = y1;
    var bottom = y0;
    for (y0..y1) |y| for (x0..x1) |x| {
        if (2 * light(image, x, y) < dark + bright) continue;
        left = @min(left, x);
        right = @max(right, x + 1);
        top = @min(top, y);
        bottom = @max(bottom, y + 1);
    };
    return .{
        .width = @intCast(right - left),
        .height = @intCast(bottom - top),
        .center_x_pt = @as(f32, @floatFromInt(left + right)) / (2 * density),
        .center_y_pt = @as(f32, @floatFromInt(top + bottom)) / (2 * density),
    };
}

pub fn center_offset(image: Image, strip: ?a.Rect, glyph: ?a.Rect) ?f32 {
    const s = strip orelse return null;
    const g = glyph orelse return null;
    if (!s.contains(g.center())) return null;
    const ink = measure(image, a.box(g.x, s.y, g.width, s.height)) orelse return null;
    return ink.center_y_pt - s.center().y;
}
