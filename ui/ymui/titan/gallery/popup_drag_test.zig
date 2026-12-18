const std = @import("std");
const ui = @import("../root.zig");
const Testing = ui.testing.Testing;
const gpa = std.testing.allocator;
const expect = std.testing.expect;
const equal = std.testing.expectEqual;
const scales = [_]ui.Metrics{ .cells(64, 32), .pixels(.{ .width = 720, .height = 560 }, 1) };

const Popup = struct {
    mode: ui.context.Occlusion = .except_scroll,
    pub fn run(screen: Popup, ctx: *ui.Context) ui.context.Error!void {
        _ = try ui.box_begin(ctx, @src(), .{
            .width = .grow,
            .height = .grow,
            .align_x = .end,
            .align_y = .end,
        });
        _ = try ui.box_begin(ctx, @src(), .{
            .width = .{ .fixed = 2 },
            .height = .{ .fixed = 2 },
            .tag = "anchor",
        });
        _ = try ui.Overlay.new()
            .occlusion(screen.mode)
            .card(.{
                .tag = "card",
                .width = .{ .fixed = 12 },
                .height = .{ .fixed = 5 },
                .fill = .raised,
                .radius = .round,
            })
            .begin(ctx, @src());
        ui.Overlay.end(ctx);
        ui.box_end(ctx);
        ui.box_end(ctx);
    }
};

test "popup drag: placement flips and snaps; the shadow precedes its card" {
    for (scales) |metrics| {
        const ctx = try ui.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var t: Testing = .init(gpa, metrics);
        defer t.deinit();
        _ = try t.settle(ctx, Popup{});
        const frame = try ui.renderer.run_frame(ctx, &t, Popup{});
        const card = ctx.box_of(ctx.find_tag("card").?).?;
        try equal(metrics.size.width - 12, card.x);
        try equal(metrics.size.height - 2 - 5, card.y);
        var seen: u32 = 0;
        for (frame.commands, 0..) |item, i| {
            if (item.kind != .custom or item.kind.custom != .popup_shadow) continue;
            seen += 1;
            const fill = frame.commands[i + 1];
            try expect(fill.kind == .rectangle);
            try equal(card, item.box);
            try equal(fill.data, item.data);
            try equal(fill.z, item.z);
            try equal(fill.kind.rectangle.radius, item.kind.custom.popup_shadow.radius);
            try equal(110, item.kind.custom.popup_shadow.color.a);
        }
        try equal(1, seen);
    }
}

test "popup drag: only the wheel passes through an except-scroll card" {
    const ctx = try ui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, scales[0]);
    defer t.deinit();
    for ([_]ui.context.Occlusion{ .block, .except_scroll }) |mode| {
        _ = try t.settle(ctx, Popup{ .mode = mode });
        const point = try Testing.center_of(ctx, "card");
        const target: ui.context.Target = .{
            .id = @fromBackingInt(1),
            .box = .{ .width = 64, .height = 32 },
        };
        const motion: ui.Event = .{ .data = .{ .motion = .{ .position = point } } };
        try equal(ui.context.Match.occluded, ctx.match(&motion, target, @src()));
        const wheel: ui.Event = .{ .data = .{ .wheel = .{
            .position = point,
            .delta = .{ .x = 0, .y = 1 },
        } } };
        ctx.capture_set(@fromBackingInt(2));
        const expected: ui.context.Match = if (mode == .block) .occluded else .yes;
        try equal(expected, ctx.match(&wheel, target, @src()));
        try equal(ui.context.Match.captured, ctx.match(&motion, target, @src()));
        ctx.capture_release(@fromBackingInt(2));
    }
}

test "popup drag: capture crosses the threshold, previews above layers and drops only the matching payload" {
    for (scales) |metrics| {
        const ctx = try ui.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var t: Testing = .init(gpa, metrics);
        defer t.deinit();
        var gallery: ui.gallery.Gallery = .{ .drag_demo = true };
        _ = try t.settle(ctx, &gallery);
        const start = try Testing.center_of(ctx, "drag_source");
        const end = try Testing.center_of(ctx, "drop_zone");
        try t.push(.{ .mouse = .{ .button = .left, .action = .press, .position = start } });
        const jitter: f32 = if (metrics.unit == .pixel) 4 else 0;
        try t.push(.{ .motion = .{ .position = .{ .x = start.x + jitter, .y = start.y } } });
        _ = try ui.renderer.run_frame(ctx, &t, &gallery);
        try equal(ctx.find_tag("drag_source").?, ctx.capture);
        try expect(ctx.drag.phase == .armed);
        try equal(null, ctx.find_tag("drag_preview"));
        try t.push(.{ .motion = .{ .position = end } });
        const frame = try ui.renderer.run_frame(ctx, &t, &gallery);
        try expect(ctx.drag.phase == .moving);
        try expect(ctx.find_tag("drag_preview") != null);
        try equal(ui.layer.Layer.drag_preview.z(), frame.commands[frame.commands.len - 1].z);
        const zone = ctx.target_of(ctx.find_tag("drop_zone").?).?;
        try expect(!ui.drag.over(ctx, @src(), zone, .splitter));
        try expect(ui.drag.over(ctx, @src(), zone, .tab));
        try equal(null, ui.drag.take(ctx, @src(), zone, .tab));
        try t.push(.{ .mouse = .{ .button = .left, .action = .release, .position = end } });
        _ = try t.settle(ctx, &gallery);
        try expect(gallery.copied);
        try equal(ui.Id.none, ctx.capture);
        try expect(ctx.drag.phase == .idle);
        try equal(null, ctx.find_tag("drag_preview"));
    }
}
