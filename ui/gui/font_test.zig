//! The fonts, the runs and the atlas: no window and no SDL.

const std = @import("std");
const font = @import("font.zig");

const gpa = std.testing.allocator;
const Fonts = font.Fonts;
const Atlas = font.Atlas;

fn inside(area: font.Area) bool {
    return area.x + area.width <= font.ATLAS_SIDE and area.y + area.height <= font.ATLAS_SIDE;
}

test "gui font: each role has its face and size, at the physical size" {
    const fonts: Fonts = try .init();
    const ui = fonts.sized(.ui, 1);
    try std.testing.expectEqual(font.Face.sans, ui.face);
    try std.testing.expectEqual(14, ui.pixels);
    try std.testing.expectEqual(font.Face.mono, fonts.sized(.mono, 1).face);
    try std.testing.expectEqual(font.Face.sans_bold, fonts.sized(.bold, 1).face);
    try std.testing.expect(fonts.sized(.h1, 1).pixels > fonts.sized(.h2, 1).pixels);
    try std.testing.expect(fonts.sized(.h2, 1).pixels > fonts.sized(.h3, 1).pixels);
    try std.testing.expect(fonts.sized(.h3, 1).pixels > ui.pixels);
    try std.testing.expect(fonts.sized(.small, 1).pixels < ui.pixels);
    // HiDPI: twice the pixels at density 2, not a scaled bitmap.
    try std.testing.expectEqual(28, fonts.sized(.ui, 2).pixels);
    try std.testing.expect(ui.line > ui.ascent and ui.ascent > 0);
    // The size range holds at any scale.
    try std.testing.expectEqual(font.PIXELS_MAX, fonts.sized(.h1, 100).pixels);
    try std.testing.expectEqual(font.PIXELS_MIN, fonts.sized(.small, 0.01).pixels);
}

test "gui font: UTF-8 decodes, and a bad byte is U+FFFD of one byte" {
    try std.testing.expectEqual(.{ @as(u21, 'a'), @as(u3, 1) }, font.decode("ab"));
    try std.testing.expectEqual(.{ @as(u21, 0xe9), @as(u3, 2) }, font.decode("é"));
    try std.testing.expectEqual(.{ @as(u21, 0x2713), @as(u3, 3) }, font.decode("✓"));
    try std.testing.expectEqual(.{ @as(u21, 0xfffd), @as(u3, 1) }, font.decode("\xff"));
    // A sequence cut by the end of the text.
    try std.testing.expectEqual(.{ @as(u21, 0xfffd), @as(u3, 1) }, font.decode("\xe2\x9c"));
}

test "gui font: a run skips control characters and stops at its limit" {
    const fonts: Fonts = try .init();
    const sized = fonts.sized(.ui, 1);
    var run: font.Run = .{ .fonts = &fonts, .sized = sized, .bytes = "a\x07\tb" };
    var count: u32 = 0;
    while (run.next()) |_| count += 1;
    try std.testing.expectEqual(2, count);

    const long: [font.RUN_CODEPOINTS_MAX + 10]u8 = @splat('x');
    var long_run: font.Run = .{ .fonts = &fonts, .sized = sized, .bytes = &long };
    var long_count: u32 = 0;
    while (long_run.next()) |_| long_count += 1;
    try std.testing.expectEqual(font.RUN_CODEPOINTS_MAX, long_count);
}

test "gui font: a missing glyph comes from another face or is the fallback box" {
    const fonts: Fonts = try .init();
    // No bundled face has U+E000 (private use) or 日: the fallback glyph of the asked face.
    const missing = fonts.glyph(.mono, 0xe000);
    try std.testing.expectEqual(font.Glyph{ .face = .mono, .index = 0 }, missing);
    try std.testing.expectEqual(
        font.Glyph{ .face = .sans, .index = 0 },
        fonts.glyph(.sans, 0x65e5),
    );
    try std.testing.expect(fonts.advance(missing, 20) > 0);
    var atlas: Atlas = try .init(gpa);
    defer atlas.deinit(gpa);
    // The fallback glyph is a box: it has pixels.
    const entry = atlas.glyph(&fonts, missing, 20);
    try std.testing.expect(!entry.area.is_empty());
    // The search icon has no glyph in any face: it draws as a slash.
    try std.testing.expectEqual(fonts.glyph(.sans, '/'), fonts.glyph(.sans, 0x2315));
    const check = fonts.glyph(.sans, 0x2713);
    try std.testing.expect(check.index != 0);
}

test "gui font: the atlas fills when a glyph is first asked for" {
    const fonts: Fonts = try .init();
    var atlas: Atlas = try .init(gpa);
    defer atlas.deinit(gpa);
    try std.testing.expectEqual(0, atlas.entries.count());
    try std.testing.expectEqual(null, atlas.take_dirty());
    const glyph_a = fonts.glyph(.sans, 'A');
    const first = atlas.glyph(&fonts, glyph_a, 20);
    try std.testing.expect(!first.area.is_empty());
    try std.testing.expectEqual(first.area, atlas.take_dirty().?);
    // The second ask finds it: nothing new to upload.
    try std.testing.expectEqual(first, atlas.glyph(&fonts, glyph_a, 20));
    try std.testing.expectEqual(null, atlas.take_dirty());
    // Another size is another entry; a space has no pixels.
    try std.testing.expect(!std.meta.eql(first.area, atlas.glyph(&fonts, glyph_a, 40).area));
    try std.testing.expect(atlas.glyph(&fonts, fonts.glyph(.sans, ' '), 20).area.is_empty());
    try std.testing.expectEqual(3, atlas.entries.count());
    // The bitmap has the glyph's coverage.
    var covered: u32 = 0;
    for (0..first.area.height) |row| {
        const start = (@as(usize, first.area.y) + row) * font.ATLAS_SIDE + first.area.x;
        for (atlas.pixels[start..][0..first.area.width]) |pixel| covered += @intFromBool(pixel > 0);
    }
    try std.testing.expect(covered > 10);
}

test "gui font: a full bitmap starts the atlas empty, and every entry stays inside" {
    const fonts: Fonts = try .init();
    var atlas: Atlas = try .init(gpa);
    defer atlas.deinit(gpa);
    // Large glyphs fill the bitmap after a few hundred.
    var index: u32 = 1;
    for (0..2000) |_| {
        const entry = atlas.glyph(&fonts, .{ .face = .sans, .index = index }, font.PIXELS_MAX);
        try std.testing.expect(inside(entry.area));
        index += 1;
        if (atlas.resets > 0) break;
    }
    try std.testing.expectEqual(1, atlas.resets);
    // After the reset the whole bitmap goes up again, and the table holds the new glyph only.
    try std.testing.expectEqual(
        font.Area{ .width = font.ATLAS_SIDE, .height = font.ATLAS_SIDE },
        atlas.take_dirty().?,
    );
    try std.testing.expectEqual(1, atlas.entries.count());
}

test "gui font: a full entry table starts the atlas empty" {
    const fonts: Fonts = try .init();
    var atlas: Atlas = try .init(gpa);
    defer atlas.deinit(gpa);
    // Small glyphs: the table is full long before the bitmap.
    var added: u32 = 0;
    for ([_]u16{ 6, 7, 8 }) |pixels| {
        for (1..1500) |index| {
            if (added > font.ENTRIES_MAX) break;
            _ = atlas.glyph(&fonts, .{ .face = .sans, .index = @intCast(index) }, pixels);
            added += 1;
            try std.testing.expect(atlas.entries.count() <= font.ENTRIES_MAX);
        }
    }
    try std.testing.expectEqual(font.ENTRIES_MAX + 1, added);
    try std.testing.expectEqual(1, atlas.resets);
    try std.testing.expectEqual(1, atlas.entries.count());
}

test "gui font: the ring and disc coverage" {
    try std.testing.expectEqual(255, font.ring_coverage(10, null, 0));
    try std.testing.expectEqual(0, font.ring_coverage(10, null, 11));
    try std.testing.expectEqual(128, font.ring_coverage(10, null, 10));
    // A ring of width 2: clear inside, full on the line.
    try std.testing.expectEqual(0, font.ring_coverage(10, 2, 5));
    try std.testing.expectEqual(255, font.ring_coverage(10, 2, 9));
    var atlas: Atlas = try .init(gpa);
    defer atlas.deinit(gpa);
    const disc = atlas.disc(font.RADIUS_PIXELS_MAX);
    try std.testing.expectEqual(2 * font.RADIUS_PIXELS_MAX, disc.area.width);
    try std.testing.expect(inside(disc.area));
    // One mask per radius and width.
    try std.testing.expectEqual(disc, atlas.disc(font.RADIUS_PIXELS_MAX));
    try std.testing.expect(!std.meta.eql(atlas.ring(8, 1).area, atlas.ring(8, 2).area));
}
