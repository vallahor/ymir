const std = @import("std");
const font = @import("font.zig");
const paint = @import("paint.zig");
const runs = @import("measure_cache.zig");
const ymui = @import("ymui");
const metrics = ymui.metrics;

const Fixture = struct {
    fonts: font.Fonts,
    scale: paint.Scale,
    state: paint.MeasureState,
    cache: runs.Cache = .{},
    para: runs.ParaCache,

    fn create(gpa: std.mem.Allocator) !*Fixture {
        const f = try gpa.create(Fixture);
        errdefer gpa.destroy(f);
        const fonts: font.Fonts = try .init();
        const scale: paint.Scale = .{ .logical = .{ .width = 800, .height = 600 }, .density = 1.5 };
        const para: runs.ParaCache = try .init(gpa);
        f.* = .{
            .fonts = fonts,
            .scale = scale,
            .state = .of(&fonts, scale),
            .para = para,
        };
        return f;
    }

    fn destroy(f: *Fixture, gpa: std.mem.Allocator) void {
        f.para.deinit(gpa);
        gpa.destroy(f);
    }

    fn checked(f: *Fixture, label: metrics.LabelType, text: []const u8) !runs.Result {
        const result = f.cache.measure(&f.state, &f.fonts, label, text, f.scale);
        const expected = paint.measure_label(&f.fonts, label, text, f.scale);
        try std.testing.expectEqual(expected, result.size);
        return result;
    }

    pub fn measure_text(f: *Fixture, role: metrics.TextRole, text: []const u8) metrics.Size {
        return f.cache.measure(&f.state, &f.fonts, .{ .role = role }, text, f.scale).size;
    }

    pub fn fit_from(
        f: *Fixture,
        label: metrics.LabelType,
        text: []const u8,
        from_byte: usize,
        max_width: f32,
    ) ymui.context.FitResult {
        return f.para.fit_from(&f.state, &f.fonts, label, text, from_byte, max_width, f.scale).fit;
    }
};

test "gui measure cache: repeated real runs agree for every role, fallback and icon text" {
    const gpa = std.testing.allocator;
    const f = try Fixture.create(gpa);
    defer f.destroy(gpa);
    const text = "A⠋界\u{fe0f}\u{e151}";
    for (std.enums.values(metrics.TextRole)) |role| {
        for (std.enums.values(metrics.TypeStyle)) |style| {
            const label: metrics.LabelType = .{ .role = role, .style = style };
            try std.testing.expectEqual(.miss, (try f.checked(label, text)).outcome);
            try std.testing.expectEqual(.hit, (try f.checked(label, text)).outcome);
        }
    }
}

test "gui measure cache: snap a complete label, not the advances of its fragments" {
    const gpa = std.testing.allocator;
    const f = try Fixture.create(gpa);
    defer f.destroy(gpa);
    for ([_]f32{ 1, 1.5, 2 }) |d| {
        f.scale.density = d;
        f.state.update(&f.fonts, f.scale);
        const layout = metrics.Metrics.pixels(f.scale.logical, 1).with_density(d);
        var fractional = false;
        for ([_][]const u8{ "W", "AV", "Wi Wi", "i" }) |word| {
            const raw = (try f.checked(.{}, word)).size.width;
            try std.testing.expectEqual(.hit, (try f.checked(.{}, word)).outcome);
            const px = raw * d;
            if (px != @round(px)) fractional = true;
            try std.testing.expectApproxEqAbs(@ceil(px - 0.01), layout.text_width(raw) * d, 0.0001);
        }
        try std.testing.expect(fractional);
    }
}

test "gui measure cache: streaming edits own their bytes and oversized runs bypass" {
    const gpa = std.testing.allocator;
    const f = try Fixture.create(gpa);
    defer f.destroy(gpa);
    var buffer: [runs.RUN_BYTES_MAX + 1]u8 = @splat('a');
    for (0..runs.RUN_BYTES_MAX + 1) |len| {
        try std.testing.expectEqual(.miss, (try f.checked(.{}, buffer[0..len])).outcome);
        try std.testing.expectEqual(.hit, (try f.checked(.{}, buffer[0..len])).outcome);
    }
    for (0..2) |_| try std.testing.expectEqual(.bypass, (try f.checked(.{}, &buffer)).outcome);
    buffer[0] = 'i';
    const original: [runs.RUN_BYTES_MAX]u8 = @splat('a');
    try std.testing.expectEqual(.hit, (try f.checked(.{}, &original)).outcome);
    try std.testing.expectEqual(.miss, (try f.checked(.{}, buffer[0..runs.RUN_BYTES_MAX])).outcome);
}

test "gui measure cache: resize retains sizes, display and font changes invalidate" {
    const gpa = std.testing.allocator;
    const f = try Fixture.create(gpa);
    defer f.destroy(gpa);
    const text = "resize";
    try std.testing.expectEqual(.miss, (try f.checked(.{}, text)).outcome);
    f.scale.logical.width += 200;
    f.state.update(&f.fonts, f.scale);
    try std.testing.expectEqual(.hit, (try f.checked(.{}, text)).outcome);
    f.scale.density = 2;
    f.state.update(&f.fonts, f.scale);
    try std.testing.expectEqual(.miss, (try f.checked(.{}, text)).outcome);
    f.fonts.roles.set(.ui, .{ .face = .sans, .size = 18 });
    f.state.update(&f.fonts, f.scale);
    try std.testing.expectEqual(.miss, (try f.checked(.{}, text)).outcome);
    try std.testing.expectEqual(.hit, (try f.checked(.{}, text)).outcome);
}

// no reference test: the reference app has no element API
// (git grep -n "fn div" a0301b53d -- src: 0 hits)
test "gui measure cache: equal-length keys that collide never give a false hit" {
    const gpa = std.testing.allocator;
    const f = try Fixture.create(gpa);
    defer f.destroy(gpa);
    // One more distinct key than slots forces eviction without relying on a specific hash.
    var misses: usize = 0;
    for (0..2) |pass| {
        for (0..runs.SLOTS + 1) |i| {
            const key = [_]u8{ @intCast('!' + (i / 64)), @intCast('!' + (i % 64)) };
            const result = try f.checked(.{}, &key);
            if (pass == 0) try std.testing.expectEqual(.miss, result.outcome);
            if (pass == 1 and result.outcome == .miss) misses += 1;
            try std.testing.expectEqual(.hit, (try f.checked(.{}, &key)).outcome);
        }
    }
    try std.testing.expect(misses >= 2);
}

// no reference test: the reference app has no element API
// (git grep -n "fn div" a0301b53d -- src: 0 hits)
test "gui measure cache: 4096 slots and 256-byte runs cache without bypass" {
    try std.testing.expect(runs.SLOTS >= 4096);
    try std.testing.expectEqual(@as(usize, 256), runs.RUN_BYTES_MAX);
    const gpa = std.testing.allocator;
    const f = try Fixture.create(gpa);
    defer f.destroy(gpa);
    var buf: [257]u8 = @splat('m');
    try std.testing.expectEqual(.miss, (try f.checked(.{}, buf[0..256])).outcome);
    try std.testing.expectEqual(.hit, (try f.checked(.{}, buf[0..256])).outcome);
    try std.testing.expectEqual(.bypass, (try f.checked(.{}, &buf)).outcome);
}

test "gui para cache: fit_from reuses cached advances across widths and matches uncached" {
    const gpa = std.testing.allocator;
    const f = try Fixture.create(gpa);
    defer f.destroy(gpa);

    const samples = [_][]const u8{
        "The quick brown fox jumps over the lazy dog while resizing a timeline column.",
        "Alpha  beta   gamma delta epsilon zeta eta theta iota kappa lambda",
        "A⠋界\u{fe0f}\u{e151} mixed fallback text with emoji \u{1f44d}\u{1f3fd} and words",
        "supercalifragilisticexpialidocious_long_identifier_without_spaces",
    };

    const UncachedOnly = struct {
        f: *Fixture,
        pub fn measure_text(u: *@This(), role: metrics.TextRole, bytes: []const u8) metrics.Size {
            return paint.measure(&u.f.fonts, role, bytes, u.f.scale);
        }
    };
    var uncached_m: UncachedOnly = .{ .f = f };

    var uncached_pieces: std.ArrayList(ymui.text_wrap.Piece) = .empty;
    defer uncached_pieces.deinit(gpa);
    var cached_pieces: std.ArrayList(ymui.text_wrap.Piece) = .empty;
    defer cached_pieces.deinit(gpa);

    for (samples) |sample| {
        const label: metrics.LabelType = .{ .role = .ui };
        const first = f.para.fit_from(&f.state, &f.fonts, label, sample, 0, 120, f.scale);
        try std.testing.expectEqual(runs.ParaOutcome.miss, first.outcome);
        const exact = paint.fit_from_uncached(&f.fonts, label, sample, 0, 120, f.scale);
        try std.testing.expectEqual(exact.len, first.fit.len);
        try std.testing.expectApproxEqAbs(exact.width, first.fit.width, 0.001);

        // Subsequent widths hit the cached paragraph without re-shaping.
        for ([_]f32{ 60, 90, 140, 220, 360 }) |w| {
            const hit = f.para.fit_from(&f.state, &f.fonts, label, sample, 0, w, f.scale);
            try std.testing.expectEqual(runs.ParaOutcome.hit, hit.outcome);
            const exp = paint.fit_from_uncached(&f.fonts, label, sample, 0, w, f.scale);
            try std.testing.expectEqual(exp.len, hit.fit.len);
            try std.testing.expectApproxEqAbs(exp.width, hit.fit.width, 0.001);

            uncached_pieces.clearRetainingCapacity();
            cached_pieces.clearRetainingCapacity();
            try ymui.text_wrap.wrap_plain(gpa, .of(&uncached_m), sample, w, &uncached_pieces);
            try ymui.text_wrap.wrap_plain(gpa, .of(f), sample, w, &cached_pieces);
            // Every piece produced by cached wrapping fits within the width (within sub-pixel
            // cross-boundary kerning tolerance) and covers the same non-space words.
            try std.testing.expectEqual(uncached_pieces.items.len, cached_pieces.items.len);
            for (uncached_pieces.items, cached_pieces.items) |u_piece, c_piece| {
                try std.testing.expectEqual(u_piece, c_piece);
            }
        }
    }
}

test "gui para cache: resize retains entries, density/font changes invalidate, oversized bypasses" {
    const gpa = std.testing.allocator;
    const f = try Fixture.create(gpa);
    defer f.destroy(gpa);

    const text = "Paragraph invalidation and resize retention check.";
    const label: metrics.LabelType = .{ .role = .ui };
    try std.testing.expectEqual(
        runs.ParaOutcome.miss,
        f.para.fit_from(&f.state, &f.fonts, label, text, 0, 100, f.scale).outcome,
    );
    // Window resize alone retains the cached paragraph shaping.
    f.scale.logical.width += 240;
    f.state.update(&f.fonts, f.scale);
    try std.testing.expectEqual(
        runs.ParaOutcome.hit,
        f.para.fit_from(&f.state, &f.fonts, label, text, 0, 150, f.scale).outcome,
    );
    // Density change invalidates.
    f.scale.density = 2.0;
    f.state.update(&f.fonts, f.scale);
    try std.testing.expectEqual(
        runs.ParaOutcome.miss,
        f.para.fit_from(&f.state, &f.fonts, label, text, 0, 150, f.scale).outcome,
    );
    // Font role change invalidates.
    f.fonts.roles.set(.ui, .{ .face = .mono, .size = 18 });
    f.state.update(&f.fonts, f.scale);
    try std.testing.expectEqual(
        runs.ParaOutcome.miss,
        f.para.fit_from(&f.state, &f.fonts, label, text, 0, 150, f.scale).outcome,
    );
    try std.testing.expectEqual(
        runs.ParaOutcome.hit,
        f.para.fit_from(&f.state, &f.fonts, label, text, 0, 180, f.scale).outcome,
    );

    // Oversized paragraph past PARA_SHAPE_MAX bypasses cache cleanly and matches uncached fit.
    const big = try gpa.alloc(u8, runs.PARA_SHAPE_MAX + 32);
    defer gpa.free(big);
    @memset(big, 'x');
    const bypassed = f.para.fit_from(&f.state, &f.fonts, label, big, 0, 120, f.scale);
    try std.testing.expectEqual(runs.ParaOutcome.bypass, bypassed.outcome);
    const exact = paint.fit_from_uncached(&f.fonts, label, big, 0, 120, f.scale);
    try std.testing.expectEqual(exact.len, bypassed.fit.len);
    try std.testing.expectApproxEqAbs(exact.width, bypassed.fit.width, 0.001);
}

test "gui para cache: bounded FIFO eviction handles slot and byte ring wrap without false hits" {
    const gpa = std.testing.allocator;
    const f = try Fixture.create(gpa);
    defer f.destroy(gpa);

    // Fill past PARA_BYTES_MAX using 4 KiB paragraphs so the byte ring wraps multiple times.
    var buf: [4096]u8 = @splat('a');
    var saw_eviction = false;
    const total_inserts: usize = (runs.ParaCache.PARA_BYTES_MAX / buf.len) * 2 + 5;
    for (0..total_inserts) |i| {
        buf[0] = @intCast('A' + (i % 26));
        buf[1] = @intCast('a' + ((i / 26) % 26));
        const res = f.para.fit_from(&f.state, &f.fonts, .{}, &buf, 0, 200, f.scale);
        try std.testing.expectEqual(runs.ParaOutcome.miss, res.outcome);
        if (res.evicted) saw_eviction = true;
        const hit = f.para.fit_from(&f.state, &f.fonts, .{}, &buf, 0, 120, f.scale);
        try std.testing.expectEqual(runs.ParaOutcome.hit, hit.outcome);
        try std.testing.expectEqual(
            paint.fit_from_uncached(&f.fonts, .{}, &buf, 0, 120, f.scale).len,
            hit.fit.len,
        );
    }
    try std.testing.expect(saw_eviction);
    try std.testing.expect(f.para.count <= runs.ParaCache.PARA_SLOTS);

    // Fill past PARA_SLOTS using short paragraphs to test slot-count eviction too.
    var key: [16]u8 = @splat('k');
    var slot_evicted = false;
    for (0..runs.ParaCache.PARA_SLOTS + 32) |i| {
        key[0] = @intCast('!' + (i % 64));
        key[1] = @intCast('!' + (i / 64));
        const res = f.para.fit_from(&f.state, &f.fonts, .{}, &key, 0, 80, f.scale);
        try std.testing.expectEqual(runs.ParaOutcome.miss, res.outcome);
        if (res.evicted) slot_evicted = true;
    }
    try std.testing.expect(slot_evicted);
    try std.testing.expectEqual(@as(u16, runs.ParaCache.PARA_SLOTS), f.para.count);
}
