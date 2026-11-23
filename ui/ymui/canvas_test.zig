const std = @import("std");
const Canvas = @import("canvas.zig");
const context = @import("context.zig");
const command = @import("command.zig");
const cells = @import("cells.zig");
const renderer = @import("renderer.zig");
const Metrics = @import("metrics.zig").Metrics;
const Testing = @import("testing.zig").Testing;
const gpa = std.testing.allocator;

const Screen = struct {
    mode: enum { basic, transform, limits, braille } = .basic,
    width: f32 = 24,

    pub fn run(screen: Screen, ctx: *context.Context) Canvas.Error!void {
        const canvas = try Canvas.canvas_begin(ctx, @src(), .{
            .width = .{ .fixed = screen.width },
            .height = .{ .fixed = 12 },
            .tag = "drawing",
            .label = "Channel levels",
        });
        defer Canvas.canvas_end(ctx);
        switch (screen.mode) {
            .basic => {
                try canvas.draw_rect(.{ .width = 8, .height = 4 }, .{ .fill = .raised });
                try canvas.line(.{ .x = 1, .y = 1 }, .{ .x = 5, .y = 5 }, .{
                    .color = .accent,
                    .width = 2,
                    .dash = .{ .on = 3, .off = 1 },
                });
                try canvas.text(.{ .x = 8, .y = 3 }, "Axis", .{ .role = .small });
            },
            .transform => {
                try canvas.transform_push();
                defer canvas.transform_pop();
                try canvas.translate(4, 2);
                try canvas.scale(2, 2);
                try canvas.clip_push(.{ .x = 1, .y = 1, .width = 4, .height = 3 });
                defer canvas.clip_pop();
                try canvas.line(.{ .x = 0, .y = 1 }, .{ .x = 5, .y = 1 }, .{});
            },
            .limits => try limits(canvas),
            .braille => {
                try canvas.polygon(&.{
                    .{ .x = 0, .y = 0 }, .{ .x = 1, .y = 0 },
                    .{ .x = 1, .y = 1 }, .{ .x = 0, .y = 1 },
                }, .{ .fill = .accent });
                try canvas.polygon(&.{
                    .{ .x = 0, .y = 0 },      .{ .x = 0.5, .y = 0 },
                    .{ .x = 0.5, .y = 0.25 }, .{ .x = 0, .y = 0.25 },
                }, .{ .fill = .danger });
            },
        }
    }
};

fn limits(canvas: Canvas) Canvas.Error!void {
    const points: [Canvas.POINTS_MAX + 1]Canvas.Point = @splat(.{ .x = 1, .y = 1 });
    if (canvas.polyline(&points, .{})) |_| unreachable else |err| {
        std.testing.expectEqual(error.CanvasFull, err) catch unreachable;
    }
    try canvas.polyline(points[0..Canvas.POINTS_MAX], .{});
    if (canvas.polyline(points[0..2], .{})) |_| unreachable else |err| {
        std.testing.expectEqual(error.CanvasFull, err) catch unreachable;
    }
    for (1..Canvas.OPS_MAX) |_| try canvas.draw_rect(.{ .width = 2, .height = 2 }, .{});
    if (canvas.draw_rect(.{ .width = 2, .height = 2 }, .{})) |_| unreachable else |err| {
        std.testing.expectEqual(error.CanvasFull, err) catch unreachable;
    }
}

test "ymui canvas: first layout requests a refresh and has no paint" {
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var target: Testing = .init(gpa, .cells(40, 20));
    defer target.deinit();
    const frame = try renderer.run_frame(ctx, &target, Screen{});
    try std.testing.expect(frame.refresh != null);
    try std.testing.expectEqual(0, frame.commands.len);
    try std.testing.expectEqual(0, frame.shapes.len);
    const id = ctx.find_tag("drawing").?;
    try std.testing.expectEqual(24, ctx.box_of(id).?.width);
    try std.testing.expectEqual(.image, frame.data[0].semantic);
    try std.testing.expectEqualStrings("Channel levels", frame.bytes(frame.data[0].label));
}

test "ymui canvas: record native rectangle and text and a path in cells and pixels" {
    for ([_]Metrics{ .cells(40, 20), .pixels(.{ .width = 240, .height = 120 }, 1) }) |metrics| {
        const ctx = try context.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var target: Testing = .init(gpa, metrics);
        defer target.deinit();
        _ = try renderer.run_frame(ctx, &target, Screen{});
        const frame = try renderer.run_frame(ctx, &target, Screen{});
        try std.testing.expect(frame.refresh == null);
        try std.testing.expectEqualSlices(command.ShapeKind, &.{.line}, &.{frame.shapes[0].kind});
        try std.testing.expectEqualSlices(Canvas.Point, &.{
            .{ .x = 1, .y = 1 }, .{ .x = 5, .y = 5 },
        }, frame.shape_points);
        const out = target.recorded();
        try std.testing.expect(std.mem.find(u8, out, "rectangle 0,0 8x4 color=raised") != null);
        try std.testing.expect(std.mem.find(u8, out, "shape line 0,0 6x6 points=2") != null);
        try std.testing.expect(std.mem.find(u8, out, "stroke=accent width=2") != null);
        try std.testing.expect(std.mem.find(u8, out, "dash=3,1") != null);
        try std.testing.expect(std.mem.find(u8, out, "role=small color=text \"Axis\"") != null);
    }
}

test "ymui canvas: clip and transform place local coordinates" {
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var target: Testing = .init(gpa, .cells(40, 20));
    defer target.deinit();
    const screen: Screen = .{ .mode = .transform };
    _ = try renderer.run_frame(ctx, &target, screen);
    const frame = try renderer.run_frame(ctx, &target, screen);
    try std.testing.expectEqual(5, frame.commands.len);
    try std.testing.expectEqual(.scissor_start, std.meta.activeTag(frame.commands[1].kind));
    try std.testing.expectEqual(
        Canvas.Rect{ .x = 6, .y = 4, .width = 8, .height = 6 },
        frame.commands[1].box,
    );
    try std.testing.expectEqual(
        Canvas.Rect{ .x = 3, .y = 3, .width = 12, .height = 2 },
        frame.commands[2].box,
    );
    try std.testing.expectEqual(.scissor_end, std.meta.activeTag(frame.commands[3].kind));
}

test "ymui canvas: exact operation and point limits fit and the next operation fails" {
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var target: Testing = .init(gpa, .cells(40, 20));
    defer target.deinit();
    const screen: Screen = .{ .mode = .limits };
    _ = try renderer.run_frame(ctx, &target, screen);
    const frame = try renderer.run_frame(ctx, &target, screen);
    try std.testing.expectEqual(Canvas.POINTS_MAX, frame.shape_points.len);
    try std.testing.expectEqual(1, frame.shapes.len);
}

test "ymui canvas: braille fills all eight dots and uses their most common color" {
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var target: Testing = .init(gpa, .cells(40, 20));
    defer target.deinit();
    const screen: Screen = .{ .mode = .braille };
    _ = try renderer.run_frame(ctx, &target, screen);
    const frame = try renderer.run_frame(ctx, &target, screen);
    var clips: cells.ShapeClips = .{};
    clips.push(frame.commands[0].box);
    var run = cells.Braille.init(&frame, 1, &clips);
    const glyph = run.next(&frame, 1, &clips).?;
    try std.testing.expectEqual(@as(u21, '⣿'), glyph.codepoint);
    try std.testing.expectEqual(ctx.options.theme.rgba(.accent), glyph.color);
    try std.testing.expect(run.next(&frame, 1, &clips) == null);
}
