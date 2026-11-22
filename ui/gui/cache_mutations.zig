//! Each pass owns SDL until shutdown. Only two full-paint captures outlive a pass.
const std = @import("std");
const gui = @import("gui");
const ymui = @import("ymui");
const testing = std.testing;
const gpa = testing.allocator;
const Command = ymui.command.Command;
const Rect = ymui.metrics.Rect;
const Color = ymui.command.Rgba;
const Image = gui.png.Image;
const Renderer = gui.window.Renderer;
const Mode = @FieldType(gui.window.Options, "paint_mode");
const Case = enum { moved, removed, clip, overlay, popup, font, theme, scale };

const BLUE: Color = .{ .b = 240, .a = 255 };
const RED: Color = .{ .r = 220, .a = 255 };
const WHITE: Color = .{ .r = 255, .g = 255, .b = 255, .a = 255 };
const LABEL = "Cache";

fn rect(x: f32, y: f32, width: f32, height: f32) Rect {
    return .{ .x = x, .y = y, .width = width, .height = height };
}

fn fill(box: Rect, color: Color) Command {
    return .{ .box = box, .kind = .{ .rectangle = .{ .color = color } } };
}

fn label(box: Rect) Command {
    return .{ .box = box, .kind = .{ .text = .{
        .text = .{ .start = 0, .len = LABEL.len },
        .color = WHITE,
    } } };
}

fn draw(r: *Renderer, case: Case, changed: bool) !void {
    if (changed) switch (case) {
        .font => r.fonts.roles.set(.ui, .{ .face = .mono, .size = 20 }),
        .theme => r.theme.colors.set(.background, BLUE),
        .scale => r.scale.ui = 1.5,
        else => {},
    };
    try r.begin_frame();
    var storage: [5]Command = undefined;
    var scene: std.ArrayList(Command) = .initBuffer(&storage);
    // A tiled backplate remains under the object, clip and popup. The overlay stays
    // in place as the backplate changes, so it must be blended onto the new pixels.
    const base = if (case == .overlay and changed) RED else BLUE;
    scene.appendAssumeCapacity(fill(rect(12, 16, 204, 72), base));
    switch (case) {
        .moved, .removed => if (case != .removed or !changed) {
            scene.appendAssumeCapacity(fill(rect(if (changed) 166 else 22, 26, 20, 18), RED));
        },
        .clip => {
            scene.appendAssumeCapacity(.{
                .box = rect(34, 20, if (changed) 58 else 22, 31),
                .kind = .{ .scissor_start = .{ .horizontal = true, .vertical = true } },
            });
            scene.appendAssumeCapacity(fill(rect(16, 17, 150, 62), RED));
            scene.appendAssumeCapacity(.{ .box = .{}, .kind = .scissor_end });
        },
        .overlay => scene.appendAssumeCapacity(fill(rect(52, 22, 60, 48), .{ .g = 240, .a = 128 })),
        .popup => if (!changed) {
            scene.appendAssumeCapacity(fill(rect(50, 36, 100, 56), RED));
            scene.appendAssumeCapacity(label(rect(58, 42, 84, 24)));
        },
        .font, .scale => scene.appendAssumeCapacity(label(rect(20, 30, 150, 32))),
        .theme => {},
    }
    try r.end_frame(&.{
        .metrics = r.metrics(),
        .commands = scene.items,
        .text = LABEL,
        .data = &.{},
    });
}

fn pass(case: Case, mode: Mode, reference: *[2]?Image) !void {
    var renderer: Renderer = undefined;
    try renderer.init(gpa, testing.io, .{
        .width = 320,
        .height = 192,
        .target = .offscreen,
        .paint_mode = mode,
    });
    defer renderer.deinit();
    for (reference, 0..) |*slot, step| {
        errdefer std.debug.print("{t}: {t} frame {d}\n", .{ case, mode, step });
        try draw(&renderer, case, step == 1);
        var image = try renderer.capture(gpa);
        if (mode == .full) {
            slot.* = image;
            continue;
        }
        defer image.deinit(gpa);
        const expected = slot.*.?;
        try testing.expectEqual(expected.width, image.width);
        try testing.expectEqual(expected.height, image.height);
        try testing.expectEqualSlices(u8, expected.pixels, image.pixels);
        const work = renderer.last_paint;
        try testing.expect(!work.fallback);
        try testing.expectEqual(1, work.composites);
        try testing.expect(work.total_tiles > 1);
        if (step == 0 or case == .font or case == .scale or case == .theme) {
            try testing.expectEqual(work.total_tiles, work.dirty_tiles);
        } else {
            try testing.expect(work.dirty_tiles > 0);
            try testing.expect(work.dirty_tiles < work.total_tiles);
            // Bottom-right is outside even the backplate. It must stay clean.
            const last_col = renderer.grid.columns - 1;
            try testing.expect(!renderer.grid.is_dirty(last_col, renderer.grid.rows - 1));
        }
    }
}

fn run(case: Case) !void {
    var reference: [2]?Image = @splat(null);
    defer for (&reference) |*slot| {
        if (slot.*) |*image| image.deinit(gpa);
    };
    try pass(case, .full, &reference);
    const before = reference[0].?;
    const after = reference[1].?;
    try testing.expect(!std.mem.eql(u8, before.pixels, after.pixels));
    switch (case) {
        .moved, .removed => {
            try testing.expectEqual(RED.r, before.pixel(30, 32)[0]);
            try testing.expectEqual(BLUE.b, after.pixel(30, 32)[2]);
            if (case == .moved) {
                try testing.expectEqual(BLUE.b, before.pixel(174, 32)[2]);
                try testing.expectEqual(RED.r, after.pixel(174, 32)[0]);
            }
        },
        .clip => {
            try testing.expectEqual(BLUE.b, before.pixel(74, 32)[2]);
            try testing.expectEqual(RED.r, after.pixel(74, 32)[0]);
            try testing.expectEqual(BLUE.b, after.pixel(96, 32)[2]);
        },
        .overlay => {
            const old = before.pixel(68, 32);
            const new = after.pixel(68, 32);
            try testing.expect(old[2] > 0 and old[2] < BLUE.b);
            try testing.expect(new[0] > 0 and new[0] < RED.r);
            try testing.expect(old[1] > 0 and new[1] == old[1]);
        },
        .popup => {
            try testing.expectEqual(RED.r, before.pixel(136, 78)[0]);
            try testing.expectEqual(BLUE.b, after.pixel(136, 78)[2]);
        },
        .font, .theme, .scale => {},
    }
    try pass(case, .cached, &reference);
}

test "cached SDL: a moved element restores its old bounds and paints its new bounds" {
    try run(.moved);
}

test "cached SDL: a removed element reveals its backplate" {
    try run(.removed);
}

test "cached SDL: a wider clip reveals only the newly exposed fill" {
    try run(.clip);
}

test "cached SDL: a translucent overlay blends with its changed backplate" {
    try run(.overlay);
}

test "cached SDL: popup dismissal reveals the covered content" {
    try run(.popup);
}

test "cached SDL: a font change repaints every tile" {
    try run(.font);
}

test "cached SDL: a theme background change repaints every tile" {
    try run(.theme);
}

test "cached SDL: a UI scale change repaints every tile" {
    try run(.scale);
}
