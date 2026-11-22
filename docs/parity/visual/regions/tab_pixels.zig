//! Test the final SDL surface. A single rounded-rect command cannot describe a folder tab.
const std = @import("std");
const Image = @import("gui").png.Image;
const a = @import("inspect.zig");

pub const State = enum { active, hover, idle };
const Color = [3]u8;
// Approved Mocha palette: base, mantle, overlay2 at 10% over base (opaque).
const strip: Color = .{ 30, 30, 46 };
const panel: Color = .{ 24, 24, 37 };
const hover: Color = .{ 42, 42, 59 };
const density = 2;

fn px(pt: f32) i32 {
    return @intFromFloat(@round(pt * density));
}

fn color(image: Image, x: i32, y: i32) Color {
    return image.pixel(@intCast(x), @intCast(y))[0..3].*;
}

// Horizontal and vertical mirror signs point into the sample from its corner vertex.
// For a foot, the circle contains the strip, not the panel (app_tabs.odin:546–552).
fn arc_error(
    image: Image,
    x: i32,
    y: i32,
    dx: i32,
    dy: i32,
    radius_pt: u8,
    inside: Color,
    outside: Color,
) f32 {
    const radius = radius_pt * density;
    const rf: f32 = @floatFromInt(radius);
    var error_sum: f32 = 0;
    for (0..radius) |i| for (0..radius) |j| {
        const sx = @as(f32, @floatFromInt(i)) + 0.5 - rf;
        const sy = @as(f32, @floatFromInt(j)) + 0.5 - rf;
        const coverage = std.math.clamp(rf + 0.5 - @sqrt(sx * sx + sy * sy), 0, 1);
        const actual = color(
            image,
            x + @as(i32, @intCast(i)) * dx - @intFromBool(dx < 0),
            y + @as(i32, @intCast(j)) * dy - @intFromBool(dy < 0),
        );
        var max_error: f32 = 0;
        var contrast: f32 = 0;
        for (actual, inside, outside) |got, on, off| {
            const base: f32 = @floatFromInt(off);
            const delta = @as(f32, @floatFromInt(on)) - base;
            max_error = @max(
                max_error,
                @abs(@as(f32, @floatFromInt(got)) - (base + coverage * delta)),
            );
            contrast = @max(contrast, @abs(delta));
        }
        error_sum += max_error / contrast;
    };
    return error_sum / (density * density);
}

fn square_base(image: Image, x: i32, y: i32, dx: i32) bool {
    for (0..6 * density) |i| for (0..6 * density) |j| {
        if (!std.meta.eql(panel, color(
            image,
            x + @as(i32, @intCast(i)) * dx,
            y - 1 - @as(i32, @intCast(j)),
        ))) return false;
    };
    return true;
}

// Positive control: measure the real, pinned Odin frame, separately from the candidate's score.
// Its Main ends at physical x=615, not 616 (the draw dump rounded its width in points).
pub fn reference_control() !void {
    const png = @import("gui").png;
    const gpa = std.testing.allocator;
    var image = try png.decode(gpa, @embedFile("../reference/scene.png"));
    defer image.deinit(gpa);
    try std.testing.expectEqual(2800, image.width);
    try std.testing.expectEqual(1800, image.height);
    const bg: Color = .{ 6, 7, 6 };
    const fill: Color = .{ 15, 21, 22 };
    try std.testing.expect(arc_error(image, 520, 68, 1, 1, 6, fill, bg) <= 1);
    try std.testing.expect(arc_error(image, 615, 68, -1, 1, 6, fill, bg) <= 1);
    try std.testing.expect(arc_error(image, 615, 128, 1, -1, 5, bg, fill) <= 1);
}

pub fn inspect(
    r: *a.Report,
    d: *a.Driver,
    ctx: *const a.Context,
    comptime id: []const u8,
    tab: ?a.Rect,
    comptime state: State,
    first: bool,
) !void {
    const t = tab orelse return r.flag(id ++ ".paint-target", false);
    // Both test scenes have an unclipped tab, left of the launcher. Never read another pane.
    const center = a.bounds(ctx, "center_tabs") orelse return r.flag(id ++ ".strip", false);
    const target = t.x >= center.x and t.x + t.width + 5 < center.x + center.width and
        t.y == center.y + 2 and t.height == 30 and t.width >= 20 and
        (if (first) t.x == center.x else t.x >= center.x + 5);
    r.flag(id ++ ".paint-target", target);
    if (!target) return;
    var image = try d.inner.capture(std.testing.allocator);
    defer image.deinit(std.testing.allocator);
    const left = px(t.x);
    const right = px(t.x + t.width);
    const top = px(t.y);
    const bottom = px(t.y + t.height);
    const in_frame = image.width == 2800 and image.height == 1800 and left >= 10 and
        right + 10 <= 2800 and top >= 0 and bottom + 4 < 1800;
    r.flag(id ++ ".frame", in_frame);
    if (!in_frame) return;
    const ink = switch (state) {
        .active => panel,
        .hover => hover,
        .idle => strip,
    };
    // The 10 pt left padding precedes any label, icon or close button.
    r.flag(id ++ ".body-color", std.meta.eql(ink, color(image, left + px(4), top + px(15))));
    inline for (.{ false, true }) |right_side| {
        const side = if (right_side) ".right" else ".left";
        const x = if (right_side) right else left;
        const dx: i32 = if (right_side) -1 else 1;
        const edge = if (right_side) x - 1 else x;
        switch (state) {
            .active => {
                r.number(
                    id ++ side ++ ".top-r6-error-pt2",
                    0,
                    arc_error(image, x, top, dx, 1, 6, panel, strip),
                    1,
                );
                r.flag(id ++ side ++ ".square-base", square_base(image, edge, bottom, dx));
                if (first and !right_side) {
                    r.flag(
                        id ++ side ++ ".card-join",
                        std.meta.eql(panel, color(image, edge, bottom + 1)),
                    );
                } else {
                    // Mirror a convex mask into the outside foot: its circle center is
                    // at (x - dx * 5 pt, bottom - 5 pt), the diagonally opposite vertex.
                    r.number(
                        id ++ side ++ ".foot-r5-error-pt2",
                        0,
                        arc_error(image, x, bottom, -dx, -1, 5, strip, panel),
                        1,
                    );
                }
            },
            .hover => {
                r.number(
                    id ++ side ++ ".pill-top-r5-error-pt2",
                    0,
                    arc_error(image, x, top + px(2), dx, 1, 5, hover, strip),
                    1,
                );
                r.number(
                    id ++ side ++ ".pill-bottom-r5-error-pt2",
                    0,
                    arc_error(image, x, top + px(27), dx, -1, 5, hover, strip),
                    1,
                );
            },
            .idle => {
                r.flag(
                    id ++ side ++ ".no-pill",
                    std.meta.eql(strip, color(image, edge, top + px(15))),
                );
            },
        }
    }
    if (state != .active) {
        const middle = @divFloor(left + right, 2);
        r.flag(id ++ ".top-gap", std.meta.eql(strip, color(image, middle, top + 1)));
        r.flag(id ++ ".bottom-gap", std.meta.eql(strip, color(image, middle, bottom - 1)));
    }
}
