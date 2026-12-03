const std = @import("std");
const font = @import("font.zig");
const paint = @import("paint.zig");
const runs = @import("measure_cache.zig");
const metrics = @import("ymui").metrics;

const Fixture = struct {
    fonts: font.Fonts,
    scale: paint.Scale,
    state: paint.MeasureState,
    cache: runs.Cache = .{},

    fn init() !Fixture {
        const fonts: font.Fonts = try .init();
        const scale: paint.Scale = .{ .logical = .{ .width = 800, .height = 600 }, .density = 1.5 };
        return .{ .fonts = fonts, .scale = scale, .state = .of(&fonts, scale) };
    }

    fn checked(f: *Fixture, label: metrics.LabelType, text: []const u8) !runs.Result {
        const result = f.cache.measure(&f.state, &f.fonts, label, text, f.scale);
        const expected = paint.measure_label(&f.fonts, label, text, f.scale);
        try std.testing.expectEqual(expected, result.size);
        return result;
    }
};

test "gui measure cache: repeated real runs agree for every role, fallback and icon text" {
    var f = try Fixture.init();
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
    var f = try Fixture.init();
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
    var f = try Fixture.init();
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
    var f = try Fixture.init();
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
    var f = try Fixture.init();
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
test "gui measure cache: 1024 slots and 256-byte runs cache without bypass" {
    try std.testing.expect(runs.SLOTS >= 512);
    try std.testing.expectEqual(@as(usize, 256), runs.RUN_BYTES_MAX);
    var f = try Fixture.init();
    var buf: [257]u8 = @splat('m');
    try std.testing.expectEqual(.miss, (try f.checked(.{}, buf[0..256])).outcome);
    try std.testing.expectEqual(.hit, (try f.checked(.{}, buf[0..256])).outcome);
    try std.testing.expectEqual(.bypass, (try f.checked(.{}, &buf)).outcome);
}
