const std = @import("std");
const font = @import("font.zig");

test "gui font: native optical size follows logical size, not density" {
    // skip: OS system font fallback unavailable on this platform.
    if (!@import("system_font.zig").available) return error.SkipZigTest;
    var fonts = try font.Fonts.init_system();
    defer fonts.deinit();
    const small = fonts.sized(.small, 1);
    const retina = fonts.sized(.small, 2);
    try std.testing.expect(small.slot != 0);
    try std.testing.expectEqual(small.slot, retina.slot);
    try std.testing.expectEqual(small.pixels * 2, retina.pixels);
    const larger = fonts.sized_scaled(.small, 2, 1);
    try std.testing.expectEqual(retina.pixels, larger.pixels);
    try std.testing.expect(retina.slot != larger.slot);
    var a: font.Run = .{ .fonts = &fonts, .sized = retina, .bytes = "A" };
    var b: font.Run = .{ .fonts = &fonts, .sized = larger, .bytes = "A" };
    // At equal raster size the atlas must still distinguish the two optical outlines.
    try std.testing.expectEqual(retina.slot, a.next().?.glyph.font.index >> 16);
    try std.testing.expectEqual(larger.slot, b.next().?.glyph.font.index >> 16);
    const scale: @import("paint.zig").Scale = .{
        .logical = .{ .width = 100, .height = 50 },
        .density = 2,
    };
    const measured = @import("paint.zig").measure(&fonts, .small, "A", scale);
    try std.testing.expectEqual(a.pen / scale.density, measured.width);
    const frame = @import("ymui").Metrics.pixels(scale.logical, scale.ui);
    const metrics = frame.with_density(scale.density);
    const label = metrics.text_width(measured.width);
    try std.testing.expectEqual(@ceil(a.pen - 0.01) / scale.density, label);
}

test "gui font: native pairs move the painted origin and measured pen together" {
    // skip: OS system font fallback unavailable on this platform.
    if (!@import("system_font.zig").available) return error.SkipZigTest;
    var fonts = try font.Fonts.init_system();
    defer fonts.deinit();
    for ([_]bool{ false, true }) |mono| {
        const sized = fonts.sized(if (mono) .mono else .small, 2);
        try std.testing.expect(sized.slot != 0);
        var run: font.Run = .{ .fonts = &fonts, .sized = sized, .bytes = "To" };
        _ = run.next().?;
        const nominal = run.pen;
        const second = run.next().?;
        if (mono) {
            try std.testing.expectEqual(nominal, second.x);
        } else {
            try std.testing.expect(second.x < nominal);
        }
        try std.testing.expectEqual(second.x + fonts.advance(second.glyph, sized.pixels), run.pen);
    }
}

test "gui font: native outline phases change coverage but not the logical advance" {
    // skip: OS system font fallback unavailable on this platform.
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
    // skip: OS system font fallback unavailable on this platform.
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
