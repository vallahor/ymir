//! Composite a soft, rounded card shadow with the painter's normal clipped fills.
const ymui = @import("ymui");

pub fn paint(p: anytype, frame: *const ymui.Frame, item: *const ymui.Command, shadow: ymui.command.PopupShadow) @TypeOf(p.*).Error!void {
    // The nested bands approximate a soft edge without an offscreen texture.
    const bands = 8;
    for (0..bands) |i| {
        const spread = shadow.blur * @as(f32, @floatFromInt(bands - 1 - i)) / bands;
        var band = item.*;
        band.box.x -= spread;
        band.box.y += shadow.offset_y - spread;
        band.box.width += 2 * spread;
        band.box.height += 2 * spread;
        var color = shadow.color;
        // Each layer adds an equal share of final opacity over the preceding ones.
        const alpha: u32 = color.a;
        color.a = @intCast(@divTrunc(255 * alpha, 255 * bands - @as(u32, @intCast(i)) * alpha));
        band.kind = .{ .rectangle = .{ .color = color, .radius = shadow.radius + spread } };
        try p.rectangle(frame, &band, band.kind.rectangle);
    }
}
