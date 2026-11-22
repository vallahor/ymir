const std = @import("std");
const font = @import("font.zig");

test "gui font: native outline phases change coverage but not the logical advance" {
    if (!@import("system_font.zig").available) return error.SkipZigTest;
    var fonts = try font.Fonts.init_system();
    defer fonts.deinit();
    var atlas = try font.Atlas.init(std.testing.allocator);
    defer atlas.deinit(std.testing.allocator);
    const item = fonts.glyph(.sans, 'H');
    const advance = fonts.advance(item, 20);
    const first = atlas.glyph_at(&fonts, item, 20, .at(-0.125)); // carries into pixel zero
    const second = atlas.glyph_at(&fonts, item, 20, .at(0.25));
    try std.testing.expectEqual(0, first.x);
    try std.testing.expectEqual(0, second.x);
    try std.testing.expectEqual(first.entry, atlas.glyph(&fonts, item, 20));
    try std.testing.expectEqual(advance, fonts.advance(item, 20));
    const a = first.entry.area;
    const b = second.entry.area;
    try std.testing.expect(!a.is_empty() and !b.is_empty());
    var different = a.width != b.width or first.entry.offset_x != second.entry.offset_x;
    try std.testing.expectEqual(a.height, b.height);
    for (0..a.height) |row| {
        const i = (a.y + row) * font.ATLAS_SIDE + a.x;
        const j = (b.y + row) * font.ATLAS_SIDE + b.x;
        const row_a = atlas.pixels[i..][0..a.width];
        const row_b = atlas.pixels[j..][0..b.width];
        if (!std.mem.eql(u8, row_a, row_b)) different = true;
        try std.testing.expectEqual(0, atlas.pixels[j]);
        try std.testing.expectEqual(0, atlas.pixels[j + b.width - 1]);
    }
    try std.testing.expect(different);
}

test "gui font: native text uses the system face and its CJK fallback in the atlas" {
    if (!@import("system_font.zig").available) return error.SkipZigTest;
    var fonts = try font.Fonts.init_system();
    defer fonts.deinit();
    const small = fonts.sized(.small, 1);
    try std.testing.expect(small.cap > small.x_height and small.x_height > 0);
    try std.testing.expectEqual(2 * small.cap, fonts.sized(.small, 2).cap);
    var atlas = try font.Atlas.init(std.testing.allocator);
    defer atlas.deinit(std.testing.allocator);
    for ([_]u21{ 'A', '日', '⌘', '😀' }) |scalar| {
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
    var run: font.Run = .{ .fonts = &fonts, .sized = fonts.sized(.ui, 1), .bytes = "👩‍💻" };
    const joined = run.next().?.glyph;
    try std.testing.expect(joined == .font);
    try std.testing.expect(joined.font.index > 0xffff);
    try std.testing.expect(!atlas.glyph(&fonts, joined, 20).area.is_empty());
    try std.testing.expect(run.next() == null);
    try std.testing.expectEqual(font.Glyph{ .tofu = .one }, fonts.glyph(.sans, 0x10ffff));
}
