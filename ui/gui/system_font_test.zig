const std = @import("std");
const font = @import("font.zig");

test "gui font: native optical size follows logical size, not density" {
    // skip: the expectations are measured on the CoreText faces (macOS only).
    if (@import("system_font.zig").backend != .core_text) return error.SkipZigTest;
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
    // skip: the expectations are measured on the CoreText faces (macOS only).
    if (@import("system_font.zig").backend != .core_text) return error.SkipZigTest;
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
    // skip: the expectations are measured on the CoreText faces (macOS only).
    if (@import("system_font.zig").backend != .core_text) return error.SkipZigTest;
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
    // skip: the expectations are measured on the CoreText faces (macOS only).
    if (@import("system_font.zig").backend != .core_text) return error.SkipZigTest;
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
        try std.testing.expect(!area.is_empty());
        var covered: u32 = 0;
        switch (area.kind) {
            .alpha => {
                for (0..area.height) |row| {
                    const start = (area.y + row) * font.ATLAS_SIDE + area.x;
                    for (atlas.pixels[start..][0..area.width]) |pixel| covered += pixel;
                }
            },
            .color => {
                const color_pixels = atlas.color_pixels.?;
                for (0..area.height) |row| {
                    const start = ((@as(usize, area.y) + row) * font.COLOR_ATLAS_SIDE + area.x) * 4;
                    for (0..area.width) |col| covered += color_pixels[start + col * 4 + 3];
                }
            },
        }
        try std.testing.expect(covered > 0);
    }
    var run: font.Run = .{ .fonts = &fonts, .sized = fonts.sized(.ui, 1), .bytes = "👩‍💻" };
    const joined = run.next().?.glyph;
    try std.testing.expect(joined == .font);
    try std.testing.expect(joined.font.index > 0xffff);
    const joined_area = atlas.glyph(&fonts, joined, 20).area;
    try std.testing.expect(!joined_area.is_empty());
    try std.testing.expectEqual(font.AtlasKind.color, joined_area.kind);
    try std.testing.expect(run.next() == null);
    try std.testing.expectEqual(font.Glyph{ .tofu = .one }, fonts.glyph(.sans, 0x10ffff));
}

test "gui font: CoreText advance cache hits and returns identical advances" {
    // skip: the expectations are measured on the CoreText faces (macOS only).
    if (@import("system_font.zig").backend != .core_text) return error.SkipZigTest;
    var fonts = try font.Fonts.init_system();
    defer fonts.deinit();

    const item_a = fonts.glyph(.sans, 'A');
    const item_m = fonts.glyph(.sans, 'M');
    const before = fonts.advance_stats();

    const adv_a1 = fonts.advance(item_a, 14);
    try std.testing.expect(adv_a1 > 0);
    const after_miss = fonts.advance_stats();
    try std.testing.expectEqual(before.misses + 1, after_miss.misses);
    try std.testing.expectEqual(before.hits, after_miss.hits);

    // Same glyph and size hits the direct-mapped cache and returns an identical advance.
    const adv_a2 = fonts.advance(item_a, 14);
    try std.testing.expectEqual(adv_a1, adv_a2);
    const after_hit = fonts.advance_stats();
    try std.testing.expectEqual(after_miss.misses, after_hit.misses);
    try std.testing.expectEqual(after_miss.hits + 1, after_hit.hits);

    // A different pixel size for the same glyph reuses the cached em advance and scales linearly.
    const adv_a_2x = fonts.advance(item_a, 28);
    try std.testing.expectApproxEqAbs(adv_a1 * 2, adv_a_2x, 0.0001);
    const after_scale_hit = fonts.advance_stats();
    try std.testing.expectEqual(after_hit.misses, after_scale_hit.misses);
    try std.testing.expectEqual(after_hit.hits + 1, after_scale_hit.hits);

    // Distinct glyph populates its own slot and hits on repeat.
    const adv_m1 = fonts.advance(item_m, 14);
    const adv_m2 = fonts.advance(item_m, 14);
    try std.testing.expectEqual(adv_m1, adv_m2);
    try std.testing.expect(adv_m1 > adv_a1);
    const after_m = fonts.advance_stats();
    try std.testing.expectEqual(after_scale_hit.misses + 1, after_m.misses);
    try std.testing.expectEqual(after_scale_hit.hits + 1, after_m.hits);

    // Changing the UI font family clears the advance cache.
    const changed = fonts.set_family(false, "Helvetica");
    if (changed.changed) {
        const next_a = fonts.glyph(.sans, 'A');
        const before_reload = fonts.advance_stats();
        const adv_h1 = fonts.advance(next_a, 14);
        const adv_h2 = fonts.advance(next_a, 14);
        try std.testing.expect(adv_h1 > 0);
        try std.testing.expectEqual(adv_h1, adv_h2);
        const after_reload = fonts.advance_stats();
        try std.testing.expectEqual(before_reload.misses + 1, after_reload.misses);
        try std.testing.expectEqual(before_reload.hits + 1, after_reload.hits);
    }
}

test "gui font: color emoji rasterizes RGBA32 into dedicated color atlas and releases cleanly" {
    // skip: the expectations are measured on the CoreText faces (macOS only).
    if (@import("system_font.zig").backend != .core_text) return error.SkipZigTest;
    var fonts = try font.Fonts.init_system();
    defer fonts.deinit();
    var atlas = try font.Atlas.init(std.testing.allocator);
    defer atlas.deinit(std.testing.allocator);

    // Monochrome text stays in the compact 1-byte/px alpha atlas; color atlas stays unallocated.
    const letter = fonts.glyph(.sans, 'A');
    const letter_entry = atlas.glyph(&fonts, letter, 20);
    try std.testing.expectEqual(font.AtlasKind.alpha, letter_entry.area.kind);
    try std.testing.expect(atlas.color_pixels == null);
    try std.testing.expect(atlas.take_color_dirty() == null);
    _ = atlas.take_dirty();

    // Color emoji allocates the RGBA32 color atlas and writes non-monochrome pixels.
    const emoji = fonts.glyph(.sans, '😀');
    const emoji_entry = atlas.glyph(&fonts, emoji, 24);
    try std.testing.expectEqual(font.AtlasKind.color, emoji_entry.area.kind);
    try std.testing.expect(!emoji_entry.area.is_empty());
    try std.testing.expect(atlas.color_pixels != null);
    try std.testing.expect(atlas.take_dirty() == null);
    const color_dirty = atlas.take_color_dirty().?;
    try std.testing.expectEqual(font.AtlasKind.color, color_dirty.kind);

    const buf = atlas.color_pixels.?;
    var chromatic_pixels: u32 = 0;
    for (0..emoji_entry.area.height) |row| {
        const start = ((@as(usize, emoji_entry.area.y) + row) * font.COLOR_ATLAS_SIDE +
            emoji_entry.area.x) * 4;
        for (0..emoji_entry.area.width) |col| {
            const px = buf[start + col * 4 ..][0..4];
            if (px[3] > 200 and (px[0] != px[1] or px[1] != px[2])) {
                chromatic_pixels += 1;
            }
        }
    }
    try std.testing.expect(chromatic_pixels > 16);

    // DPR 2x size creates a distinct larger color entry.
    const emoji_2x = atlas.glyph(&fonts, emoji, 48);
    try std.testing.expectEqual(font.AtlasKind.color, emoji_2x.area.kind);
    try std.testing.expect(emoji_2x.area.width > emoji_entry.area.width);

    // Releasing the color atlas drops color entries, frees its backing buffer, keeps alpha entries.
    const gen_before = atlas.coverage_generation;
    try std.testing.expect(atlas.release_color());
    try std.testing.expect(atlas.color_pixels == null);
    try std.testing.expect(atlas.coverage_generation > gen_before);
    try std.testing.expectEqual(letter_entry, atlas.glyph(&fonts, letter, 20));
    try std.testing.expect(!atlas.release_color());

    // Asking for the emoji again re-allocates and rasterizes cleanly.
    const reloaded = atlas.glyph(&fonts, emoji, 24);
    try std.testing.expectEqual(font.AtlasKind.color, reloaded.area.kind);
    try std.testing.expect(!reloaded.area.is_empty());
    try std.testing.expect(atlas.color_pixels != null);

    // Reset clears both atlases and marks both for full upload.
    atlas.reset();
    const expected_dirty: font.Area = .{
        .width = font.COLOR_ATLAS_SIDE,
        .height = font.COLOR_ATLAS_SIDE,
        .kind = .color,
    };
    try std.testing.expectEqual(expected_dirty, atlas.take_color_dirty().?);
}

test "gui font: CoreText gives and draws glyphs for Arabic, Hebrew, Devanagari, CJK and emoji" {
    const system = @import("system_font.zig");
    // skip: the multi-script cascade checked here is the CoreText one (macOS only).
    if (system.backend != .core_text) return error.SkipZigTest;
    const set = system.ym_fonts_open() orelse return error.NoNativeFaces;
    defer system.ym_fonts_close(set);
    const slot = system.ym_fonts_face(set, 1, 14);
    try std.testing.expect(slot != 0);
    const scalars = [_]u21{
        0x0628, // Arabic beh
        0x05d0, // Hebrew alef
        0x0915, // Devanagari ka
        0x65e5, // CJK ideograph "sun"
        0x1f600, // grinning face emoji
    };
    for (scalars) |scalar| {
        const key = system.ym_fonts_lookup(set, slot, scalar);
        try std.testing.expect(key != 0);
        try std.testing.expect(system.ym_fonts_advance(set, key, 28) > 0);
        var format: system.DrawFormat = .alpha;
        var box: [4]i16 = undefined;
        const pixels = system.ym_fonts_draw(set, key, 28, 128, 0, &format, &box);
        try std.testing.expect(pixels != null);
        try std.testing.expect(box[2] > 0 and box[3] > 0);
        if (scalar == 0x1f600) try std.testing.expectEqual(system.DrawFormat.rgba, format);
    }
    // A joined emoji and a Devanagari conjunct each shape to one glyph.
    const joined = "\u{1f469}\u{200d}\u{1f4bb}";
    const key = system.ym_fonts_sequence(set, slot, joined.ptr, joined.len);
    try std.testing.expect(key != 0);
    var format: system.DrawFormat = .alpha;
    var box: [4]i16 = undefined;
    try std.testing.expect(system.ym_fonts_draw(set, key, 28, 128, 0, &format, &box) != null);
    try std.testing.expectEqual(system.DrawFormat.rgba, format);
}
