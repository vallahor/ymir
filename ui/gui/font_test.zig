//! The fonts, the runs and the atlas: no window and no SDL.

const std = @import("std");
const font = @import("font.zig");

const gpa = std.testing.allocator;
const Fonts = font.Fonts;
const Atlas = font.Atlas;

fn inside(area: font.Area) bool {
    const side: u32 = switch (area.kind) {
        .alpha => font.ATLAS_SIDE,
        .color => font.COLOR_ATLAS_SIDE,
    };
    return @as(u32, area.x) + area.width <= side and @as(u32, area.y) + area.height <= side;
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
    try std.testing.expect(ui.cap > ui.x_height and ui.x_height > 0);
    try std.testing.expectEqual(2 * ui.cap, fonts.sized(.ui, 2).cap);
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

test "gui font: every action icon has ink and every file layer has an atlas entry" {
    const fonts: Fonts = try .init();
    var atlas: Atlas = try .init(gpa);
    defer atlas.deinit(gpa);
    const map = @import("icon.zig");
    for (std.enums.values(@import("ymui").command.Icon)) |icon| {
        if (icon == .none) continue;
        const entry = atlas.icon(&fonts, .lucide, map.codepoint(icon), 16);
        try std.testing.expect(!entry.area.is_empty());
        try std.testing.expect(inside(entry.area));
    }
    const layers = @import("file_layers.zig");
    for (0..layers.COLORS.len) |i| {
        const codepoint = layers.FIRST + @as(u21, @intCast(i));
        const entry = atlas.icon(&fonts, .files, codepoint, 16);
        try std.testing.expect(!entry.area.is_empty());
        try std.testing.expect(inside(entry.area));
    }
    const hierarchy = [_]struct { icon: @import("ymui").command.Icon, cp: u21 }{
        .{ .icon = .layers_2, .cp = 0xe905 },
        .{ .icon = .pyramid, .cp = 0xe906 },
        .{ .icon = .diamond, .cp = 0xe907 },
        .{ .icon = .square, .cp = 0xe908 },
        .{ .icon = .circle, .cp = 0xe909 },
        .{ .icon = .triangle, .cp = 0xe90a },
        .{ .icon = .minus, .cp = 0xe90b },
    };
    for (hierarchy) |item| {
        try std.testing.expectEqual(item.cp, map.codepoint(item.icon));
        const entry = atlas.icon(&fonts, .lucide, item.cp, 16);
        try std.testing.expect(!entry.area.is_empty());
        try std.testing.expect(inside(entry.area));
    }
    try std.testing.expectEqual(
        font.Glyph{ .tofu = .one },
        fonts.glyph(.sans, map.codepoint(.search)),
    );
}

test "gui font: the bundled fallback draws braille patterns in one cell" {
    const fonts = try Fonts.init();
    var atlas = try Atlas.init(gpa);
    defer atlas.deinit(gpa);
    try std.testing.expectEqual(font.Glyph{ .braille = 0x0b }, fonts.glyph(.sans, 0x280b));
    try std.testing.expect(atlas.glyph(&fonts, .{ .braille = 0 }, 28).area.is_empty());
    try std.testing.expectApproxEqAbs(fonts.cell(28), fonts.advance(.{ .braille = 0 }, 28), 0.001);
    const full = atlas.glyph(&fonts, .{ .braille = 0xff }, 28);
    try std.testing.expect(full.area.height > full.area.width);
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
    try std.testing.expectEqual(1, atlas.misses);
    try std.testing.expectEqual(null, atlas.take_dirty());
    // Another size is another entry; a space has no pixels.
    try std.testing.expect(!std.meta.eql(first.area, atlas.glyph(&fonts, glyph_a, 40).area));
    try std.testing.expect(atlas.glyph(&fonts, fonts.glyph(.sans, ' '), 20).area.is_empty());
    try std.testing.expectEqual(3, atlas.entries.count());
    try std.testing.expectEqual(3, atlas.misses);
    // The bitmap has the glyph's coverage.
    var covered: u32 = 0;
    for (0..first.area.height) |row| {
        const start = (@as(usize, first.area.y) + row) * font.ATLAS_SIDE + first.area.x;
        for (atlas.pixels[start..][0..first.area.width]) |pixel| covered += @intFromBool(pixel > 0);
    }
    try std.testing.expect(covered > 10);
}

test "gui font: full pages grow the atlas, then the least recently used page gives way" {
    const fonts: Fonts = try .init();
    var atlas: Atlas = try .init(gpa);
    defer atlas.deinit(gpa);
    // Large glyphs fill a page after a few dozen.
    var index: u32 = 1;
    for (0..4000) |_| {
        const item: font.Glyph = .{ .font = .{ .face = .sans, .index = index } };
        const entry = atlas.glyph(&fonts, item, font.PIXELS_MAX);
        try std.testing.expect(inside(entry.area));
        try std.testing.expect(entry.area.page < atlas.page_count);
        index += 1;
        if (atlas.page_evictions > 0) break;
    }
    try std.testing.expectEqual(0, atlas.resets);
    try std.testing.expectEqual(1, atlas.page_evictions);
    try std.testing.expectEqual(font.ATLAS_PAGES_MAX, atlas.page_count);
    // The page used least recently goes up whole again; the other pages keep their entries.
    var evicted: ?u8 = null;
    for (0..atlas.page_count) |page_index| {
        const page: u8 = @intCast(page_index);
        if (std.meta.eql(atlas.page_dirty[page], font.Atlas.full_page(page))) {
            try std.testing.expectEqual(null, evicted);
            evicted = page;
        }
    }
    const page = evicted orelse return error.NoPageEvicted;
    try std.testing.expect(atlas.entries.count() > 1);
    var on_page: u32 = 0;
    var it = atlas.entries.valueIterator();
    while (it.next()) |entry| {
        if (!entry.area.is_empty()) on_page += @intFromBool(entry.area.page == page);
    }
    // Only the glyph that needed the room.
    try std.testing.expectEqual(1, on_page);
}

test "gui font: a full entry table empties the least recently used page, not the atlas" {
    const fonts: Fonts = try .init();
    var atlas: Atlas = try .init(gpa);
    defer atlas.deinit(gpa);
    // Small glyphs: the table is full long before the pages.
    var added: u32 = 0;
    for (6..18) |pixels_usize| {
        const pixels: u16 = @intCast(pixels_usize);
        for (1..1500) |index| {
            if (added > font.ENTRIES_MAX) break;
            const item: font.Glyph = .{ .font = .{ .face = .sans, .index = @intCast(index) } };
            _ = atlas.glyph(&fonts, item, pixels);
            added += 1;
            try std.testing.expect(atlas.entries.count() <= font.ENTRIES_MAX);
        }
    }
    try std.testing.expectEqual(font.ENTRIES_MAX + 1, added);
    try std.testing.expectEqual(0, atlas.resets);
    try std.testing.expect(atlas.page_evictions > 0);
    try std.testing.expect(atlas.entries.count() > 1);
}

test "gui font: 1000 turns of mixed text keep the atlas and upload only dirty boxes" {
    // The OS faces draw CJK and color emoji; the bundled faces alone give only tofu boxes.
    var fonts: Fonts = try .init_system();
    defer fonts.deinit();
    const native = fonts.native != null;
    var atlas: Atlas = try .init(gpa);
    defer atlas.deinit(gpa);
    const sizes = [_]u16{ 13, 14, 16, 20, 28 };
    var color_glyphs: u32 = 0;
    for (0..1000) |turn| {
        // Each turn: ASCII prose, a run of CJK ideographs, and emoji, at a turn-dependent size.
        const pixels = sizes[turn % sizes.len];
        for (0..24) |i| {
            const ascii: u21 = @intCast(0x21 + (turn * 7 + i) % 94);
            const cjk: u21 = @intCast(0x4e00 + (turn * 13 + i) % 3000);
            const emoji: u21 = @intCast(0x1f600 + (turn + i) % 80);
            for ([_]u21{ ascii, cjk, emoji }) |codepoint| {
                const item = fonts.glyph(.sans, codepoint);
                if (native and codepoint != ascii) try std.testing.expect(item != .tofu);
                const entry = atlas.glyph(&fonts, item, pixels);
                try std.testing.expect(inside(entry.area));
                if (entry.area.kind == .color) color_glyphs += 1;
            }
        }
        // The window uploads each frame.
        while (atlas.take_dirty()) |_| {}
        _ = atlas.take_color_dirty();
    }
    try std.testing.expectEqual(0, atlas.resets);
    try std.testing.expect(atlas.page_count <= font.ATLAS_PAGES_MAX);
    if (native) {
        // Thousands of distinct ideographs at five sizes do not fit one page.
        try std.testing.expect(atlas.page_count > 1);
        try std.testing.expect(color_glyphs > 0);
    }
    // One new glyph sends a box much smaller than its page.
    const entry = atlas.glyph(&fonts, fonts.glyph(.sans, 'Q'), 33);
    try std.testing.expect(!entry.area.is_empty());
    const dirty = atlas.take_dirty().?;
    try std.testing.expectEqual(entry.area.page, dirty.page);
    try std.testing.expect(@as(u32, dirty.width) * dirty.height <
        @as(u32, font.ATLAS_SIDE) * font.ATLAS_SIDE);
    try std.testing.expectEqual(null, atlas.next_dirty());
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
