const std = @import("std");
const context = @import("context.zig");
const command = @import("command.zig");
const metrics = @import("metrics.zig");
const renderer = @import("renderer.zig");
const label = @import("styled_label.zig");
const Testing = @import("testing.zig").Testing;

const gpa = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const Sample = struct {
    text: []const u8,
    options: label.Options = .{},

    pub fn run(sample: Sample, ctx: *context.Context) label.Error!void {
        _ = try label.label(ctx, @src(), sample.text, sample.options);
    }
};

test "ymui styled label: overlapping UTF-8 ranges merge and keep the secondary size" {
    const m: metrics.Metrics = .pixels(.{ .width = 320, .height = 200 }, 1);
    for ([_]f32{ 1, 2 }) |density| {
        const ctx = try context.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var t: Testing = .init(gpa, m.with_density(density));
        defer t.deinit();
        const frame = try renderer.run_frame(ctx, &t, Sample{
            .text = "Café noir",
            .options = .{
                .secondary = "note",
                .matches = &.{ .{ .start = 3, .end = 7 }, .{ .start = 0, .end = 5 } },
            },
        });
        const expected = [_][]const u8{ "Café n", "oir", " note" };
        const colors = [_]command.ColorToken{ .strong, .text, .muted };
        var count: u32 = 0;
        var right: f32 = 0;
        for (frame.commands) |*item| {
            if (item.kind != .text) continue;
            try expect(count < expected.len);
            try expectEqualStrings(expected[count], frame.bytes(item.kind.text.text));
            const data = frame.user_data(item).?;
            try expectEqual(colors[count], data.color);
            try expectEqual(if (count == 2) metrics.TextRole.small else .ui, data.role);
            if (count > 0) try std.testing.expectApproxEqAbs(right, item.box.x, 0.01);
            right = item.box.x + item.box.width;
            count += 1;
        }
        try expectEqual(expected.len, count);
        var exposed: u32 = 0;
        for (frame.data) |data| {
            if (data.semantic != .text) continue;
            try expectEqualStrings("Café noir note", frame.bytes(data.label));
            exposed += 1;
        }
        try expectEqual(1, exposed);
    }
}

test "ymui styled label: masking does not emit either source string" {
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(40, 12));
    defer t.deinit();
    const frame = try renderer.run_frame(ctx, &t, Sample{
        .text = "sëcret",
        .options = .{
            .secondary = "note",
            .masked = true,
            .matches = &.{.{ .start = 0, .end = 5 }},
        },
    });
    try expect(std.mem.find(u8, frame.text, "sëcret") == null);
    try expect(std.mem.find(u8, frame.text, "note") == null);
    var drawn: u32 = 0;
    for (frame.commands) |*item| {
        if (item.kind != .text) continue;
        const data = frame.user_data(item).?;
        try expectEqual(command.Semantic.none, data.semantic);
        try expectEqual(command.ColorToken.text, data.color);
        const bullets = "•••••••••••";
        try expectEqualStrings(bullets, frame.bytes(item.kind.text.text));
        drawn += 1;
    }
    try expectEqual(1, drawn);
    for (frame.data) |data| try expectEqual(command.Semantic.none, data.semantic);
}

test "ymui styled label: wrap and truncate fit the width" {
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(40, 12));
    defer t.deinit();
    const wrapped = try renderer.run_frame(ctx, &t, Sample{
        .text = "one two three",
        .options = .{ .layout = .{ .wrap = 8 }, .alignment = .end },
    });
    const lines = [_][]const u8{ "one two", "three" };
    var count: u32 = 0;
    var y: f32 = -1;
    for (wrapped.commands) |*item| {
        if (item.kind != .text) continue;
        try expect(count < lines.len);
        try expectEqualStrings(lines[count], wrapped.bytes(item.kind.text.text));
        try expect(item.box.y > y);
        try expectEqual(8, item.box.x + item.box.width);
        y = item.box.y;
        count += 1;
    }
    try expectEqual(lines.len, count);
    const cut = try renderer.run_frame(ctx, &t, Sample{
        .text = "éclair tail",
        .options = .{ .layout = .{ .truncate = 6 } },
    });
    var ellipses: u32 = 0;
    for (cut.commands) |*item| {
        if (item.kind != .text) continue;
        try expect(item.box.x + item.box.width <= 6);
        const text = cut.bytes(item.kind.text.text);
        try expect(std.unicode.utf8ValidateSlice(text));
        if (std.mem.eql(u8, text, "…")) ellipses += 1;
    }
    try expectEqual(1, ellipses);
}

test "ymui styled label: invalid UTF-8, ranges and widths return errors" {
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(40, 12));
    defer t.deinit();
    try std.testing.expectError(error.InvalidText, renderer.run_frame(ctx, &t, Sample{
        .text = "\xff",
    }));
    try std.testing.expectError(error.InvalidRange, renderer.run_frame(ctx, &t, Sample{
        .text = "é",
        .options = .{ .matches = &.{.{ .start = 0, .end = 1 }} },
    }));
    try std.testing.expectError(error.InvalidRange, renderer.run_frame(ctx, &t, Sample{
        .text = "é",
        .options = .{ .matches = &.{.{ .start = 1, .end = 2 }} },
    }));
    try std.testing.expectError(error.InvalidRange, renderer.run_frame(ctx, &t, Sample{
        .text = "é",
        .options = .{ .matches = &.{.{ .start = 0, .end = 3 }} },
    }));
    try std.testing.expectError(error.InvalidRange, renderer.run_frame(ctx, &t, Sample{
        .text = "é",
        .options = .{ .matches = &.{.{ .start = 2, .end = 0 }} },
    }));
    try std.testing.expectError(error.InvalidWidth, renderer.run_frame(ctx, &t, Sample{
        .text = "é",
        .options = .{ .layout = .{ .wrap = 0 } },
    }));
}
