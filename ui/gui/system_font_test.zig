const std = @import("std");
const font = @import("font.zig");

test "gui font: native text uses the system face and its CJK fallback in the atlas" {
    if (!@import("system_font.zig").available) return error.SkipZigTest;
    var fonts = try font.Fonts.init_system();
    defer fonts.deinit();
    var atlas = try font.Atlas.init(std.testing.allocator);
    defer atlas.deinit(std.testing.allocator);
    for ([_]u21{ 'A', '日' }) |scalar| {
        const item = fonts.glyph(.sans, scalar);
        try std.testing.expect(item == .font);
        try std.testing.expect(item.font.index > 0xffff);
        try std.testing.expect(fonts.advance(item, 20) > 0);
        const area = atlas.glyph(&fonts, item, 20).area;
        var covered: u32 = 0;
        for (0..area.height) |row| {
            const start = (area.y + row) * font.ATLAS_SIDE + area.x;
            for (atlas.pixels[start..][0..area.width]) |pixel| covered += pixel;
        }
        try std.testing.expect(covered > 0);
    }
    try std.testing.expectEqual(font.Glyph{ .tofu = .one }, fonts.glyph(.sans, 0x10ffff));
}
