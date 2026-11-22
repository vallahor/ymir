//! The painter's command translation on a recorder backend: no window and no SDL. A line per
//! backend call, in physical pixels.

const std = @import("std");
const ymui = @import("ymui");
const paint = @import("paint.zig");

const gpa = std.testing.allocator;
const Frame = ymui.Frame;
const Command = ymui.Command;
const Rgba = ymui.command.Rgba;
const PixelRect = paint.PixelRect;

const Recorder = struct {
    output: std.Io.Writer.Allocating,

    pub const Error = std.Io.Writer.Error;

    fn init() Recorder {
        return .{ .output = .init(gpa) };
    }

    fn deinit(r: *Recorder) void {
        r.output.deinit();
    }

    fn written(r: *Recorder) []const u8 {
        return r.output.written();
    }

    pub fn fill(r: *Recorder, rect: PixelRect, color: Rgba) Error!void {
        try r.output.writer.print("fill {d},{d} {d}x{d} #{x:0>2}{x:0>2}{x:0>2}{x:0>2}\n", .{
            rect.x, rect.y, rect.width, rect.height, color.r, color.g, color.b, color.a,
        });
    }

    pub fn clip(r: *Recorder, rect: ?PixelRect) Error!void {
        const item = rect orelse return r.output.writer.writeAll("clip none\n");
        try r.output.writer.print(
            "clip {d},{d} {d}x{d}\n",
            .{ item.x, item.y, item.width, item.height },
        );
    }

    pub fn text(
        r: *Recorder,
        x: i32,
        y: i32,
        glyph_scale: u8,
        color: Rgba,
        bytes: []const u8,
    ) Error!void {
        try r.output.writer.print("text {d},{d} x{d} #{x:0>2}{x:0>2}{x:0>2}{x:0>2} {s}\n", .{
            x, y, glyph_scale, color.r, color.g, color.b, color.a, bytes,
        });
    }
};

const RED: Rgba = .{ .r = 0xff, .a = 0xff };
const WHITE: Rgba = .{ .r = 0xff, .g = 0xff, .b = 0xff, .a = 0xff };
const CLEAR: Rgba = .{ .r = 0xff };

fn scale_of(density: f32) paint.Scale {
    return .{ .logical = .{ .width = 400, .height = 300 }, .density = density };
}

test "gui paint: each command kind at density 2, in the frame's order" {
    const commands = [_]Command{
        .{
            .box = .{ .x = 1, .y = 2, .width = 10, .height = 5 },
            .kind = .{ .rectangle = .{ .color = RED } },
        },
        // A transparent fill draws nothing.
        .{
            .box = .{ .x = 0, .y = 0, .width = 10, .height = 5 },
            .kind = .{ .rectangle = .{ .color = CLEAR } },
        },
        .{ .box = .{ .x = 0, .y = 0, .width = 10, .height = 10 }, .kind = .{ .border = .{
            .color = WHITE,
            .width = .{ .left = 1, .right = 1, .top = 2 },
        } } },
        .{
            .box = .{ .x = 0, .y = 0, .width = 50, .height = 50 },
            .kind = .{ .scissor_start = .{ .horizontal = true, .vertical = true } },
        },
        // The inner clip is cut to the outer one.
        .{
            .box = .{ .x = 40, .y = 40, .width = 20, .height = 20 },
            .kind = .{ .scissor_start = .{ .horizontal = true, .vertical = true } },
        },
        .{
            .box = .{ .x = 0, .y = 0, .width = 20, .height = 10 },
            .kind = .{ .text = .{ .text = .{ .start = 0, .len = 2 }, .color = WHITE } },
        },
        .{
            .box = .{ .x = 0, .y = 20, .width = 20, .height = 10 },
            .data = @fromBackingInt(0),
            .kind = .{ .text = .{ .text = .{ .start = 2, .len = 1 }, .color = WHITE } },
        },
        .{
            .box = .{ .x = 30, .y = 20, .width = 10, .height = 10 },
            .data = @fromBackingInt(1),
            .kind = .{ .text = .{ .text = .{ .start = 2, .len = 1 }, .color = WHITE } },
        },
        .{ .box = .{ .x = 0, .y = 0, .width = 50, .height = 50 }, .kind = .scissor_end },
        .{
            .box = .{ .x = 0, .y = 0, .width = 50, .height = 50 },
            .kind = .{ .overlay_start = .{ .color = RED } },
        },
        .{ .box = .{ .x = 0, .y = 0, .width = 50, .height = 50 }, .kind = .overlay_end },
        .{ .box = .{ .x = 0, .y = 0, .width = 50, .height = 50 }, .kind = .scissor_end },
        .{
            .box = .{ .x = 2, .y = 2, .width = 3, .height = 3 },
            .kind = .{ .image = .{ .color = RED } },
        },
    };
    const data = [_]ymui.command.UserData{ .{ .role = .bold }, .{ .icon = .close } };
    const frame: Frame = .{
        .metrics = .pixels(.{ .width = 400, .height = 300 }, 1),
        .commands = &commands,
        .data = &data,
        .text = "hib",
        .extras = .{ .caret = .{ .box = .{ .x = 5, .y = 5, .width = 1, .height = 10 } } },
    };
    var recorder: Recorder = .init();
    defer recorder.deinit();
    try paint.paint(&frame, &recorder, scale_of(2), RED);
    // The text roles at density 2: the ui and bold font at scale 3 (24 pixels high), centered
    // in a 20-pixel box. Bold draws twice, one pixel apart; an icon draws its ASCII text.
    try std.testing.expectEqualStrings(
        \\fill 2,4 20x10 #ff0000ff
        \\fill 0,0 20x4 #ffffffff
        \\fill 0,4 2x16 #ffffffff
        \\fill 18,4 2x16 #ffffffff
        \\clip 0,0 100x100
        \\clip 80,80 20x20
        \\text 0,-2 x3 #ffffffff hi
        \\text 0,38 x3 #ffffffff b
        \\text 1,38 x3 #ffffffff b
        \\text 60,38 x3 #ffffffff x
        \\clip 0,0 100x100
        \\clip none
        \\fill 4,4 6x6 #ff0000ff
        \\fill 10,10 4x20 #ff0000ff
        \\
    , recorder.written());
}

test "gui paint: a scissor end with no start and a clip past the depth limit are errors" {
    var recorder: Recorder = .init();
    defer recorder.deinit();
    const box: ymui.metrics.Rect = .{ .x = 0, .y = 0, .width = 10, .height = 10 };
    const unbalanced = [_]Command{.{ .box = box, .kind = .scissor_end }};
    const frame: Frame = .{
        .metrics = .pixels(.{ .width = 10, .height = 10 }, 1),
        .commands = &unbalanced,
        .data = &.{},
        .text = "",
    };
    try std.testing.expectError(
        error.ClipUnbalanced,
        paint.paint(&frame, &recorder, scale_of(1), RED),
    );

    const start: Command = .{
        .box = box,
        .kind = .{ .scissor_start = .{ .horizontal = true, .vertical = true } },
    };
    const deep: [paint.CLIP_DEPTH_MAX + 1]Command = @splat(start);
    const deep_frame: Frame = .{
        .metrics = frame.metrics,
        .commands = &deep,
        .data = &.{},
        .text = "",
    };
    try std.testing.expectError(
        error.ClipTooDeep,
        paint.paint(&deep_frame, &recorder, scale_of(1), RED),
    );
}

test "gui paint: an open clip is closed at the end of the frame" {
    var recorder: Recorder = .init();
    defer recorder.deinit();
    const commands = [_]Command{
        .{
            .box = .{ .x = 1, .y = 1, .width = 4, .height = 4 },
            .kind = .{ .scissor_start = .{ .horizontal = true, .vertical = true } },
        },
    };
    const frame: Frame = .{
        .metrics = .pixels(.{ .width = 10, .height = 10 }, 1),
        .commands = &commands,
        .data = &.{},
        .text = "",
    };
    try paint.paint(&frame, &recorder, scale_of(1), RED);
    try std.testing.expectEqualStrings("clip 1,1 4x4\nclip none\n", recorder.written());
}

test "gui paint: boxes that touch in logical pixels touch in physical pixels at density 1.5" {
    const left = paint.pixel_rect(.{ .x = 0.5, .y = 0, .width = 3.3, .height = 1 }, 1.5);
    const right = paint.pixel_rect(.{ .x = 3.8, .y = 0, .width = 2, .height = 1 }, 1.5);
    try std.testing.expectEqual(left.x + left.width, right.x);
    try std.testing.expect(!left.is_empty());
    try std.testing.expect(
        paint.pixel_rect(.{ .x = 0, .y = 0, .width = 0.2, .height = 1 }, 1).is_empty(),
    );
}

test "gui paint: the scales of a Retina window, a scaled display and an unknown size" {
    const logical: ymui.metrics.Size = .{ .width = 800, .height = 600 };
    const retina: paint.Scale = .of(logical, 1600, 2);
    try std.testing.expectEqual(2, retina.density);
    try std.testing.expectEqual(1, retina.ui);
    // A display at 150 % with no high density: the ui tokens grow, the pixels stay.
    const scaled: paint.Scale = .of(logical, 800, 1.5);
    try std.testing.expectEqual(1, scaled.density);
    try std.testing.expectEqual(1.5, scaled.ui);
    const unknown: paint.Scale = .of(.{ .width = 0, .height = 0 }, 0, 0);
    try std.testing.expectEqual(1, unknown.density);
    try std.testing.expectEqual(1, unknown.ui);
}

test "gui paint: the measure counts one cell per codepoint at the role's scale" {
    const scale = scale_of(2);
    const ascii = paint.measure(.ui, "hello", scale);
    const accented = paint.measure(.ui, "héllo", scale);
    try std.testing.expectEqual(ascii.width, accented.width);
    // Scale 3 at density 2: 24 physical pixels, 12 logical pixels per cell.
    try std.testing.expectEqual(60, ascii.width);
    try std.testing.expect(ascii.height >= 12);
    try std.testing.expect(
        paint.measure(.h1, "a", scale).width > paint.measure(.small, "a", scale).width,
    );
    try std.testing.expectEqual(0, paint.measure(.ui, "", scale).width);
}

test "gui paint: a prefix never cuts a codepoint and stops at a NUL" {
    try std.testing.expectEqualStrings("ab", paint.utf8_prefix("abé", 3));
    try std.testing.expectEqualStrings("abé", paint.utf8_prefix("abé", 4));
    try std.testing.expectEqualStrings("a", paint.utf8_prefix("a\x00b", 8));
    try std.testing.expectEqualStrings("", paint.utf8_prefix("€", 2));
}

test "gui paint: the gallery frame paints with balanced clips" {
    const ctx = try ymui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: ymui.testing.Testing = .init(gpa, .pixels(.{ .width = 720, .height = 560 }, 1));
    defer t.deinit();
    var screen: ymui.gallery.Gallery = .{};
    const frame = try ymui.renderer.run_frame(ctx, &t, &screen);
    var recorder: Recorder = .init();
    defer recorder.deinit();
    try paint.paint(&frame, &recorder, scale_of(1), RED);
    const written = recorder.written();
    try std.testing.expect(std.mem.count(u8, written, "\ntext ") > 10);
    try std.testing.expect(std.mem.count(u8, written, "fill ") > 10);
    try std.testing.expect(std.mem.count(u8, written, "clip none\n") > 0);
}
