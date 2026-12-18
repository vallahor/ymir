const std = @import("std");
const context = @import("context.zig");
const metrics = @import("metrics.zig");
const renderer = @import("renderer.zig");
const Testing = @import("testing.zig").Testing;

const Context = context.Context;
const Rect = metrics.Rect;

test "levi_frame: between_children borders and overlay_color emit in order" {
    const gpa = std.testing.allocator;

    const Screen = struct {
        pub fn run(_: @This(), ctx: *Context) context.Error!void {
            const root = try ctx.make_id(@src(), .none);
            try ctx.open(root, .{
                .layout = .{
                    .sizing = .{
                        .width = .{
                            .type = .fixed,
                            .size = .{ .min_max = .{ .min = 20, .max = 20 } },
                        },
                        .height = .{
                            .type = .fixed,
                            .size = .{ .min_max = .{ .min = 4, .max = 4 } },
                        },
                    },
                    .child_gap = 2,
                    .layout_direction = .left_to_right,
                },
                .overlay_color = .{ .r = 10, .g = 20, .b = 30, .a = 128 },
                .border = .{
                    .color = .{ .r = 255, .g = 255, .b = 255, .a = 255 },
                    .width = .{ .between_children = 1 },
                },
            }, .{ .border_color = .border });
            defer ctx.close();
            for (0..2) |i| {
                const cid = try ctx.make_id(@src(), .{ .number = i });
                try ctx.open(cid, .{
                    .layout = .{ .sizing = .{
                        .width = .{
                            .type = .fixed,
                            .size = .{ .min_max = .{ .min = 8, .max = 8 } },
                        },
                        .height = .{
                            .type = .fixed,
                            .size = .{ .min_max = .{ .min = 4, .max = 4 } },
                        },
                    } },
                }, .{});
                ctx.close();
            }
        }
    };

    const ctx = try Context.create(gpa, .{ .backend = .levi });
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(40, 10));
    defer t.deinit();

    const frame = try renderer.run_frame(ctx, &t, Screen{});
    try std.testing.expectEqual(@as(usize, 3), frame.commands.len);
    try std.testing.expect(frame.commands[0].kind == .overlay_start);
    try std.testing.expect(frame.commands[1].kind == .rectangle);
    try std.testing.expectEqual(@as(f32, 1), frame.commands[1].box.width);
    try std.testing.expect(frame.commands[2].kind == .overlay_end);
}

test "levi_frame: floating z-order, attach points, and clip_to attached_parent" {
    const gpa = std.testing.allocator;

    const Screen = struct {
        pub fn run(_: @This(), ctx: *Context) context.Error!void {
            const clip = try ctx.make_id(@src(), .none);
            try ctx.open(clip, .{
                .layout = .{ .sizing = .{
                    .width = .{
                        .type = .fixed,
                        .size = .{ .min_max = .{ .min = 30, .max = 30 } },
                    },
                    .height = .{
                        .type = .fixed,
                        .size = .{ .min_max = .{ .min = 10, .max = 10 } },
                    },
                } },
                .clip = .{ .horizontal = true, .vertical = true },
            }, .{});
            defer ctx.close();

            const high = try ctx.make_id(@src(), .{ .text = "high" });
            try ctx.open(high, .{
                .layout = .{ .sizing = .{
                    .width = .{
                        .type = .fixed,
                        .size = .{ .min_max = .{ .min = 6, .max = 6 } },
                    },
                    .height = .{
                        .type = .fixed,
                        .size = .{ .min_max = .{ .min = 2, .max = 2 } },
                    },
                } },
                .background_color = .{ .a = 255 },
                .floating = .{
                    .z_index = 20,
                    .attach_to = .parent,
                    .attach_points = .{ .element = .right_bottom, .parent = .right_bottom },
                    .clip_to = .attached_parent,
                },
            }, .{ .color = .raised });
            ctx.close();

            const low = try ctx.make_id(@src(), .{ .text = "low" });
            try ctx.open(low, .{
                .layout = .{ .sizing = .{
                    .width = .{
                        .type = .fixed,
                        .size = .{ .min_max = .{ .min = 4, .max = 4 } },
                    },
                    .height = .{
                        .type = .fixed,
                        .size = .{ .min_max = .{ .min = 2, .max = 2 } },
                    },
                } },
                .background_color = .{ .a = 255 },
                .floating = .{
                    .z_index = 10,
                    .attach_to = .root,
                    .attach_points = .{ .element = .left_top, .parent = .left_top },
                    .offset = .{ .x = 2, .y = 3 },
                },
            }, .{ .color = .surface });
            ctx.close();
        }
    };

    const ctx = try Context.create(gpa, .{ .backend = .levi });
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(40, 20));
    defer t.deinit();

    const frame = try renderer.run_frame(ctx, &t, Screen{});
    // Expected order: clip scissor_start/end, low rect (z=10), high scissor/rect/scissor (z=20).
    try std.testing.expectEqual(@as(usize, 6), frame.commands.len);
    try std.testing.expectEqual(@as(i16, 10), frame.commands[2].z);
    try std.testing.expectEqual(
        Rect{ .x = 2, .y = 3, .width = 4, .height = 2 },
        frame.commands[2].box,
    );
    try std.testing.expect(frame.commands[3].kind == .scissor_start);
    try std.testing.expectEqual(
        Rect{ .x = 0, .y = 0, .width = 30, .height = 10 },
        frame.commands[3].box,
    );
    try std.testing.expectEqual(@as(i16, 20), frame.commands[4].z);
    try std.testing.expectEqual(
        Rect{ .x = 24, .y = 8, .width = 6, .height = 2 },
        frame.commands[4].box,
    );
    try std.testing.expect(frame.commands[5].kind == .scissor_end);
}
