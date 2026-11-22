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

/// The coverage of the atlas pixel at (x, y) of an entry's area.
fn coverage_at(atlas: *const Atlas, area: font.Area, x: u16, y: u16) u8 {
    return atlas.pixels[(@as(usize, area.y) + y) * font.ATLAS_SIDE + area.x + x];
}

test "gui font: a glyph missing from the face comes from another face" {
    const fonts: Fonts = try .init();
    // The sans faces have no box drawing; the code face has it.
    const line = fonts.glyph(.sans, 0x2502);
    try std.testing.expectEqual(font.Face.mono, line.font.face);
    try std.testing.expect(fonts.glyph(.sans, 0x2713) == .font);
}

test "gui font: a codepoint no face has is a tofu box, two cells wide for a wide one" {
    const fonts: Fonts = try .init();
    // Private use: one cell. 日 and an emoji: two cells. No face has them.
    const narrow = fonts.glyph(.sans, 0xe000);
    try std.testing.expectEqual(font.Glyph{ .tofu = .one }, narrow);
    try std.testing.expectEqual(font.Glyph{ .tofu = .two }, fonts.glyph(.mono, 0x65e5));
    try std.testing.expectEqual(font.Glyph{ .tofu = .two }, fonts.glyph(.sans, 0x1f600));
    // A cell is the advance of a code glyph.
    const cell = fonts.cell(20);
    const code_a = fonts.glyph(.mono, 'a');
    try std.testing.expectApproxEqAbs(fonts.advance(code_a, 20), cell, 0.001);
    try std.testing.expectApproxEqAbs(cell, fonts.advance(narrow, 20), 0.001);
    try std.testing.expectApproxEqAbs(2 * cell, fonts.advance(.{ .tofu = .two }, 20), 0.001);
    // The box is an outline: its edge has coverage, its middle has none.
    var atlas: Atlas = try .init(gpa);
    defer atlas.deinit(gpa);
    const entry = atlas.glyph(&fonts, narrow, 20);
    try std.testing.expect(!entry.area.is_empty());
    try std.testing.expect(inside(entry.area));
    const middle_x = entry.area.width / 2;
    const middle_y = entry.area.height / 2;
    try std.testing.expectEqual(0, coverage_at(&atlas, entry.area, middle_x, middle_y));
    var edge: u32 = 0;
    for (0..entry.area.height) |row| {
        edge = @max(edge, coverage_at(&atlas, entry.area, middle_x, @intCast(row)));
    }
    try std.testing.expectEqual(255, edge);
    // It sits on the baseline, above it: its top is above the pen.
    try std.testing.expect(entry.offset_y < 0);
    const wide = atlas.glyph(&fonts, .{ .tofu = .two }, 20);
    try std.testing.expect(wide.area.width > entry.area.width + 8);
}

test "gui font: the UI symbols no face has draw as shapes, never another letter" {
    const fonts: Fonts = try .init();
    // ⌕, the search icon, is not a slash.
    const search = fonts.glyph(.sans, 0x2315);
    try std.testing.expectEqual(font.Glyph{ .symbol = .search }, search);
    try std.testing.expect(!std.meta.eql(fonts.glyph(.sans, '/'), search));
    try std.testing.expectEqual(font.Glyph{ .symbol = .half_disc }, fonts.glyph(.sans, 0x25d0));
    // ⠋, a frame of the spinner: dots 1, 2, 4.
    try std.testing.expectEqual(font.Glyph{ .braille = 0x0b }, fonts.glyph(.sans, 0x280b));
    var atlas: Atlas = try .init(gpa);
    defer atlas.deinit(gpa);
    const search_entry = atlas.glyph(&fonts, search, 28);
    try std.testing.expect(!search_entry.area.is_empty());
    try std.testing.expect(inside(search_entry.area));
    const half = atlas.glyph(&fonts, .{ .symbol = .half_disc }, 28);
    // The left half is full, the right half is clear inside the ring.
    const center_y = half.area.height / 2;
    const middle_x = half.area.width / 2;
    try std.testing.expectEqual(255, coverage_at(&atlas, half.area, middle_x - 3, center_y));
    try std.testing.expectEqual(0, coverage_at(&atlas, half.area, middle_x + 3, center_y));
    // The blank pattern has no dots: no pixels, one cell of advance.
    try std.testing.expect(atlas.glyph(&fonts, .{ .braille = 0 }, 28).area.is_empty());
    try std.testing.expectApproxEqAbs(fonts.cell(28), fonts.advance(.{ .braille = 0 }, 28), 0.001);
    // All eight dots: two columns of four.
    const full = atlas.glyph(&fonts, .{ .braille = 0xff }, 28);
    try std.testing.expect(full.area.height > full.area.width);
}

test "gui font: the toolbar icons no face has draw as shapes inside their cell" {
    const fonts: Fonts = try .init();
    var atlas: Atlas = try .init(gpa);
    defer atlas.deinit(gpa);
    const icons = [_]struct { []const u8, font.Symbol }{
        .{ "⤢", .expand },
        .{ "↻", .refresh },
        .{ "⊟", .collapse_all },
        .{ "⊞", .expand_all },
        .{ "☰", .stacked },
        .{ "◫", .split },
        .{ "↩", .wrap },
        .{ "⊢", .tree },
        .{ "⧉", .copy },
        .{ "▯", .file },
    };
    for (icons) |icon| {
        const codepoint, _ = font.decode(icon[0]);
        const glyph = fonts.glyph(.sans, codepoint);
        try std.testing.expectEqual(font.Glyph{ .symbol = icon[1] }, glyph);
        const entry = atlas.glyph(&fonts, glyph, 28);
        try std.testing.expect(!entry.area.is_empty());
        try std.testing.expect(inside(entry.area));
        // The cell, plus the stroke and one pixel of edge on each side.
        const cell_max: u16 = @intFromFloat(@ceil(fonts.cell(28)));
        try std.testing.expect(entry.area.width <= cell_max + 6);
    }
    // The refresh ring is closed on its left side.
    const ring = atlas.glyph(&fonts, .{ .symbol = .refresh }, 28);
    var left: u32 = 0;
    for (0..ring.area.width / 3) |column| {
        left = @max(left, coverage_at(&atlas, ring.area, @intCast(column), ring.area.height / 2));
    }
    try std.testing.expect(left > 128);
}

test "gui font: format characters and variation selectors have no glyph and no width" {
    const fonts: Fonts = try .init();
    const sized = fonts.sized(.ui, 1);
    var run: font.Run = .{ .fonts = &fonts, .sized = sized, .bytes = "a\u{200d}b\u{fe0f}\u{200b}" };
    var count: u32 = 0;
    while (run.next()) |_| count += 1;
    try std.testing.expectEqual(2, count);
    try std.testing.expect(font.is_invisible(0x85));
    try std.testing.expect(!font.is_invisible(0xa0));
    try std.testing.expectEqual(font.Cells.one, font.cells_of('a'));
    try std.testing.expectEqual(font.Cells.two, font.cells_of(0xac00));
    try std.testing.expectEqual(font.Cells.two, font.cells_of(0x20000));
    try std.testing.expectEqual(font.Cells.one, font.cells_of(0x10ffff));
}

/// The width of `text` in physical pixels: the pen after its run.
fn run_width(fonts: *const Fonts, sized: font.Sized, text: []const u8) f32 {
    var run: font.Run = .{ .fonts = fonts, .sized = sized, .bytes = text };
    while (run.next()) |_| {}
    return run.pen;
}

test "gui font: the sans faces kern a pair; the code face does not" {
    const fonts: Fonts = try .init();
    for ([_]font.Sized{ fonts.sized(.ui, 1), fonts.sized(.bold, 2), fonts.sized(.h1, 2) }) |sized| {
        const a = fonts.advance(fonts.glyph(sized.face, 'A'), sized.pixels);
        const v = fonts.advance(fonts.glyph(sized.face, 'V'), sized.pixels);
        // "AV" is narrower than the advances of A and V; "To" by more.
        try std.testing.expect(run_width(&fonts, sized, "AV") < a + v);
        const t = fonts.advance(fonts.glyph(sized.face, 'T'), sized.pixels);
        const o = fonts.advance(fonts.glyph(sized.face, 'o'), sized.pixels);
        try std.testing.expect(run_width(&fonts, sized, "To") < t + o - 0.5);
        // A pair with no kerning is the sum of its advances.
        const n = fonts.advance(fonts.glyph(sized.face, 'n'), sized.pixels);
        try std.testing.expectApproxEqAbs(2 * n, run_width(&fonts, sized, "nn"), 0.001);
    }
    const code = fonts.sized(.mono, 2);
    const a = fonts.advance(fonts.glyph(.mono, 'A'), code.pixels);
    const v = fonts.advance(fonts.glyph(.mono, 'V'), code.pixels);
    try std.testing.expectApproxEqAbs(a + v, run_width(&fonts, code, "AV"), 0.001);
    // No kerning across faces or with a shape.
    const sans_a = fonts.glyph(.sans, 'A');
    try std.testing.expectEqual(0, fonts.kern(sans_a, fonts.glyph(.mono, 'V'), 20));
    try std.testing.expectEqual(0, fonts.kern(sans_a, .{ .tofu = .one }, 20));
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
        const item: font.Glyph = .{ .font = .{ .face = .sans, .index = index } };
        const entry = atlas.glyph(&fonts, item, font.PIXELS_MAX);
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
            const item: font.Glyph = .{ .font = .{ .face = .sans, .index = @intCast(index) } };
            _ = atlas.glyph(&fonts, item, pixels);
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
