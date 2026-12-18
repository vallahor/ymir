//! The painter's command translation on a recorder backend: no window and no SDL. A line per
//! backend call, in physical pixels.

const std = @import("std");
const ymui = @import("ymui");
const titan = @import("titan");
const paint = @import("paint.zig");
const font = @import("font.zig");
const settings = @import("settings.zig");

const gpa = std.testing.allocator;
const Frame = ymui.Frame;
const Command = ymui.Command;
const Rgba = ymui.command.Rgba;
const PixelRect = paint.PixelRect;

/// A line per backend call. With `images` off, the uploads and the images are only counted:
/// their atlas places depend on the order of the glyphs.
const Recorder = struct {
    output: std.Io.Writer.Allocating,
    images: bool = true,
    image_count: u32 = 0,
    /// The image targets, in order, for the text tests.
    targets: std.ArrayList(PixelRect) = .empty,

    pub const Error = std.Io.Writer.Error || error{OutOfMemory};

    fn init() Recorder {
        return .{ .output = .init(gpa) };
    }

    fn deinit(r: *Recorder) void {
        r.targets.deinit(gpa);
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

    pub fn flush(r: *Recorder) Error!void {
        try r.output.writer.writeAll("flush\n");
    }

    pub fn upload(r: *Recorder, _: *const font.Atlas, area: font.Area) Error!void {
        if (!r.images) return;
        try r.output.writer.print(
            "upload {d},{d} {d}x{d}\n",
            .{ area.x, area.y, area.width, area.height },
        );
    }

    pub fn image(r: *Recorder, source: font.Area, target: PixelRect, color: Rgba) Error!void {
        r.image_count += 1;
        try r.targets.append(gpa, target);
        if (!r.images) return;
        try r.output.writer.print("image {d},{d} {d}x{d} <- {d},{d} ", .{
            target.x, target.y, target.width, target.height, source.x, source.y,
        });
        try r.output.writer.print("#{x:0>2}{x:0>2}{x:0>2}{x:0>2}\n", .{
            color.r, color.g, color.b, color.a,
        });
    }
};

/// The fonts and an empty atlas.
const Fixture = struct {
    fonts: font.Fonts,
    atlas: font.Atlas,

    fn init() !Fixture {
        return .{ .fonts = try .init(), .atlas = try .init(gpa) };
    }

    fn deinit(f: *Fixture) void {
        f.atlas.deinit(gpa);
    }

    fn resources(f: *Fixture) paint.Resources {
        return .{ .fonts = &f.fonts, .atlas = &f.atlas };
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
    const data = [_]ymui.command.UserData{ .{ .mods = .{ .bold = true } }, .{ .icon = .close } };
    const frame: Frame = .{
        .metrics = .pixels(.{ .width = 400, .height = 300 }, 1),
        .commands = &commands,
        .data = &data,
        .text = "hib",
        .extras = .{ .caret = .{ .box = .{ .x = 5, .y = 5, .width = 1, .height = 10 } } },
    };
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    var recorder: Recorder = .init();
    defer recorder.deinit();
    recorder.images = false;
    try paint.paint(&frame, &recorder, fixture.resources(), scale_of(2), RED);
    // Each letter, including the bold-marked one, draws once. The icon replaces its text.
    try std.testing.expectEqualStrings(
        \\fill 2,4 20x10 #ff0000ff
        \\fill 0,0 20x4 #ffffffff
        \\fill 0,4 2x16 #ffffffff
        \\fill 18,4 2x16 #ffffffff
        \\clip 0,0 100x100
        \\clip 80,80 20x20
        \\clip 0,0 100x100
        \\clip none
        \\fill 4,4 6x6 #ff0000ff
        \\fill 10,10 2x20 #ff0000ff
        \\
    , recorder.written());
    try std.testing.expectEqual(4, recorder.image_count);
}

test "gui paint: a two-device-pixel bar uses its field font inside the full IME slot" {
    const slot: ymui.metrics.Rect = .{ .x = 8.25, .y = 4.5, .width = 1, .height = 40 };
    var f: Fixture = try .init();
    defer f.deinit();
    for ([_]f32{ 1, 2 }) |d| {
        for ([_]ymui.metrics.TextRole{ .ui, .small, .mono, .h1 }) |role| {
            const frame: Frame = .{
                .metrics = .pixels(.{ .width = 200, .height = 100 }, 1),
                .commands = &.{},
                .data = &.{},
                .text = "",
                .extras = .{ .caret = .{ .box = slot, .role = role } },
            };
            const height = @ceil(f.fonts.sized(role, d).line);
            var expected: Recorder = .init();
            defer expected.deinit();
            try expected.fill(.{
                .x = @intFromFloat(@round(slot.x * d)),
                .y = @intFromFloat(@round((slot.y + slot.height / 2) * d - height / 2)),
                .width = 2,
                .height = @intFromFloat(height),
            }, WHITE);
            var r: Recorder = .init();
            defer r.deinit();
            try paint.paint(&frame, &r, f.resources(), scale_of(d), WHITE);
            try std.testing.expectEqualStrings(expected.written(), r.written());
            try std.testing.expectEqual(slot, frame.extras.caret.?.box);
        }
    }
}

fn draw_custom(recorder: *Recorder, effect: @FieldType(Command.Kind, "custom")) !void {
    const command: Command = .{
        .box = .{ .x = 10, .y = 10, .width = 72, .height = 20 },
        .kind = .{ .custom = effect },
    };
    const frame: Frame = .{
        .metrics = .pixels(.{ .width = 100, .height = 100 }, 1),
        .commands = &.{command},
        .data = &.{},
        .text = "A",
    };
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    try paint.paint(&frame, recorder, fixture.resources(), scale_of(1), CLEAR);
}

test "gui custom dispatch: a plain custom color emits no paint" {
    var recorder: Recorder = .init();
    defer recorder.deinit();
    try draw_custom(&recorder, .{ .color = RED });
    try std.testing.expectEqualStrings("", recorder.written());
}

test "gui custom dispatch: the shimmer paints its glyph through nine clips" {
    var recorder: Recorder = .init();
    defer recorder.deinit();
    try draw_custom(&recorder, .{ .shimmer = .{
        .sweep = .{ .width = 72, .phase = 0.5 },
        .text = .{ .start = 0, .len = 1 },
        .base = WHITE,
        .peak = RED,
    } });
    try std.testing.expectEqual(9, recorder.image_count);
    try std.testing.expectEqual(9, std.mem.count(u8, recorder.written(), "clip none\n"));
    try std.testing.expect(std.mem.startsWith(u8, recorder.written(), "clip 10,10 8x20\n"));
}

test "composer hill: the face emits its custom command before the dots" {
    const Face = struct {
        pub fn run(_: @This(), ctx: *ymui.Context) !void {
            _ = try ymui.box_begin(ctx, @src(), .{
                .width = .{ .fixed = 32 },
                .height = .{ .fixed = 20 },
                .composer_hill = .{
                    .scale = 1,
                    .color = .{ .r = 255, .g = 255, .b = 255, .a = 6 },
                },
            });
            _ = try ymui.label(ctx, @src(), "…", .{});
            ymui.box_end(ctx);
        }
    };
    const ctx = try ymui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var screen: ymui.testing.Testing = .init(gpa, .pixels(.{ .width = 100, .height = 100 }, 1));
    defer screen.deinit();
    const frame = try ymui.renderer.run_frame(ctx, &screen, Face{});
    try std.testing.expectEqual(2, frame.commands.len);
    try std.testing.expect(frame.commands[0].kind == .custom);
    try std.testing.expect(frame.commands[0].kind.custom == .composer_hill);
    try std.testing.expect(frame.commands[1].kind == .text);
    try std.testing.expectEqualStrings("…", frame.bytes(frame.commands[1].kind.text.text));
}

test "composer hill: one clipped smooth union ends at the composer top" {
    // At row 38 the circle and the hairline both miss the left foot. Only their smooth union
    // paints the ramp. Row 39 crosses the hairline's end; rows 40 and 41 are below the clip.
    var commands = [_]Command{
        .{ .box = .{ .x = 13, .y = 38, .width = 13, .height = 4 }, .kind = .{
            .scissor_start = .{ .horizontal = true, .vertical = true },
        } },
        .{ .box = .{ .x = 24, .y = 20, .width = 32, .height = 20 }, .kind = .{
            .custom = .{ .composer_hill = .{
                .scale = 1,
                .color = .{ .r = 255, .g = 255, .b = 255, .a = 12 },
            } },
        } },
        .{ .box = .{}, .kind = .scissor_end },
    };
    const frame: Frame = .{
        .metrics = .pixels(.{ .width = 100, .height = 100 }, 1),
        .commands = &commands,
        .data = &.{},
        .text = "",
    };
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    var recorder: Recorder = .init();
    defer recorder.deinit();
    try paint.paint(&frame, &recorder, fixture.resources(), scale_of(1), CLEAR);
    try std.testing.expectEqualStrings(
        \\clip 13,38 13x4
        \\fill 17,38 1x1 #ffffff01
        \\fill 18,38 1x1 #ffffff03
        \\fill 19,38 1x1 #ffffff05
        \\fill 20,38 1x1 #ffffff07
        \\fill 21,38 1x1 #ffffff0a
        \\fill 22,38 4x1 #ffffff0c
        \\fill 15,39 11x1 #ffffff0c
        \\clip none
        \\
    , recorder.written());

    commands[1].kind.custom.composer_hill.color.a = 6;
    commands[0].box = .{ .x = 39, .y = 19, .width = 2, .height = 2 };
    var normal: Recorder = .init();
    defer normal.deinit();
    try paint.paint(&frame, &normal, fixture.resources(), scale_of(1), CLEAR);
    try std.testing.expectEqualStrings(
        "clip 39,19 2x2\nfill 39,20 2x1 #ffffff06\nclip none\n",
        normal.written(),
    );
}

test "popup drag: the GUI shadow paints outside the card before the fill" {
    const box: ymui.metrics.Rect = .{ .x = 30, .y = 30, .width = 30, .height = 20 };
    const commands = [_]Command{
        .{ .box = box, .kind = .{ .custom = .{ .popup_shadow = .{
            .color = .{ .a = 110 },
            .offset_y = 6,
            .blur = 12,
            .radius = 4,
        } } } },
        .{ .box = box, .kind = .{ .rectangle = .{ .color = RED } } },
    };
    const frame: Frame = .{
        .metrics = .pixels(.{ .width = 100, .height = 100 }, 1),
        .commands = &commands,
        .data = &.{},
        .text = "",
    };
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    var recorder: Recorder = .init();
    defer recorder.deinit();
    try paint.paint(&frame, &recorder, fixture.resources(), scale_of(1), CLEAR);
    const ink = recorder.written();
    const shadow = std.mem.find(u8, ink, "#0000000d") orelse return error.MissingShadow;
    const card = std.mem.find(u8, ink, "fill 30,30 30x20") orelse return error.MissingCard;
    try std.testing.expect(shadow < card);
}

test "gui paint: only crossed text fills the span midpoint under the active clip" {
    const box: ymui.metrics.Rect = .{ .x = 2, .y = 4, .width = 30, .height = 10.5 };
    const clip: ymui.metrics.Rect = .{ .x = 5, .y = 4, .width = 15, .height = 12 };
    const crossed: Command = .{
        .box = box,
        .data = @fromBackingInt(0),
        .kind = .{ .text = .{ .text = .{ .start = 0, .len = 1 }, .color = RED } },
    };
    var plain = crossed;
    plain.data = .none;
    const frame: Frame = .{
        .metrics = .pixels(.{ .width = 400, .height = 300 }, 1),
        .commands = &.{
            .{
                .box = clip,
                .kind = .{ .scissor_start = .{ .horizontal = true, .vertical = true } },
            },
            crossed,
            .{ .box = clip, .kind = .scissor_end },
            plain,
        },
        .data = &.{.{ .mods = .{ .strike = true } }},
        .text = "x",
    };
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    var recorder: Recorder = .init();
    defer recorder.deinit();
    recorder.images = false;
    try paint.paint(&frame, &recorder, fixture.resources(), scale_of(2), WHITE);
    try std.testing.expectEqual(2, recorder.image_count);
    try std.testing.expectEqualStrings(
        \\clip 10,8 30x24
        \\fill 4,18 60x2 #ff0000ff
        \\clip none
        \\
    , recorder.written());
}

test "gui paint: a scissor end with no start and a clip past the depth limit are errors" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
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
        paint.paint(&frame, &recorder, fixture.resources(), scale_of(1), RED),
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
        paint.paint(&deep_frame, &recorder, fixture.resources(), scale_of(1), RED),
    );
}

test "gui paint: an open clip is closed at the end of the frame" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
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
    try paint.paint(&frame, &recorder, fixture.resources(), scale_of(1), RED);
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

test "gui paint: the measure follows the role's font at the physical size" {
    const fonts: font.Fonts = try .init();
    const scale = scale_of(2);
    const hello = paint.measure(&fonts, .ui, "hello", scale);
    try std.testing.expect(hello.width > 0);
    // The line of the metrics is the least height.
    try std.testing.expect(hello.height >= 20);
    try std.testing.expect(
        paint.measure(&fonts, .h1, "a", scale).width > paint.measure(
            &fonts,
            .small,
            "a",
            scale,
        ).width,
    );
    try std.testing.expectEqual(0, paint.measure(&fonts, .ui, "", scale).width);
    // A control character has no width; a byte that is not UTF-8 is the fallback glyph.
    try std.testing.expectEqual(0, paint.measure(&fonts, .ui, "\x07", scale).width);
    try std.testing.expect(paint.measure(&fonts, .ui, "\xff", scale).width > 0);
    // Code is monospaced: each glyph has the same advance.
    const one = paint.measure(&fonts, .mono, "i", scale).width;
    try std.testing.expectApproxEqAbs(
        4 * one,
        paint.measure(&fonts, .mono, "iWm.", scale).width,
        0.01,
    );
    // At density 1 the text is half as wide in physical pixels, the same in logical ones up
    // to the rounding of the em size.
    const low = paint.measure(&fonts, .ui, "hello", scale_of(1));
    try std.testing.expectApproxEqAbs(hello.width, low.width, hello.width * 0.08);
}

/// Each glyph's image starts where the measure of the text before it ends: the layout, the
/// caret and the drawn text agree.
fn expect_parity(density: f32, role: ymui.metrics.TextRole, text: []const u8) !void {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const box: ymui.metrics.Rect = .{ .x = 3, .y = 5, .width = 300, .height = 24 };
    const commands = [_]Command{
        .{
            .box = box,
            .data = @fromBackingInt(0),
            .kind = .{
                .text = .{ .text = .{ .start = 0, .len = @intCast(text.len) }, .color = WHITE },
            },
        },
    };
    const data = [_]ymui.command.UserData{.{ .role = role }};
    const frame: Frame = .{
        .metrics = .pixels(.{ .width = 400, .height = 300 }, 1),
        .commands = &commands,
        .data = &data,
        .text = text,
    };
    var recorder: Recorder = .init();
    defer recorder.deinit();
    const scale = scale_of(density);
    try paint.paint(&frame, &recorder, fixture.resources(), scale, RED);

    const fonts = &fixture.fonts;
    const sized = fonts.sized(role, density);
    const left = box.x * density;
    var image_index: usize = 0;
    var index: usize = 0;
    var previous: ?font.Glyph = null;
    for (0..text.len) |_| {
        if (index >= text.len) break;
        const codepoint, const len = font.decode(text[index..]);
        const before = paint.measure(fonts, role, text[0..index], scale).width * density;
        index += len;
        if (font.is_invisible(codepoint)) continue;
        const item = fonts.glyph(sized.face, codepoint);
        // A kerned pair: the glyph starts the kerning after the measure of the text before it.
        const kern = if (previous) |left_glyph| fonts.kern(left_glyph, item, sized.pixels) else 0;
        previous = item;
        const pen = font.GlyphPen.at(left + (before + kern));
        const image = fixture.atlas.glyph_at(fonts, item, sized.pixels, pen);
        const entry = image.entry;
        if (entry.area.is_empty()) continue;
        const target = recorder.targets.items[image_index];
        image_index += 1;
        try std.testing.expectEqual(
            image.x,
            target.x - entry.offset_x,
        );
        try std.testing.expectEqual(@as(i32, entry.area.width), target.width);
    }
    try std.testing.expectEqual(recorder.targets.items.len, image_index);
}

test "gui paint: each glyph starts where the measure of the text before it ends" {
    try expect_parity(2, .ui, "Hello, wörld ✓ — 日");
    try expect_parity(1, .ui, "Hello, wörld ✓ — 日");
    try expect_parity(2, .mono, "fn main() { return 0; }");
    try expect_parity(2, .h1, "Heading");
    // Kerned pairs, a symbol shape and tofu boxes.
    try expect_parity(1, .ui, "AVA To Wave ⌕ ◐ ⠋ \u{e000}日");
    try expect_parity(2, .bold, "AVA To Wave");
}

test "gui paint: each role draws one marked glyph on its measured cap baseline" {
    const box: ymui.metrics.Rect = .{ .x = 2, .y = 4.25, .width = 30, .height = 27.5 };
    var f: Fixture = try .init();
    defer f.deinit();
    for (std.enums.values(ymui.metrics.TextRole)) |role| {
        for ([_]f32{ 1, 2 }) |d| {
            const sized = f.fonts.sized(role, d);
            const expected_face: font.Face = switch (role) {
                .bold, .h1, .h2, .h3 => .sans_bold,
                .ui, .small => .sans,
                .medium => .sans_medium,
                .mono => .mono,
            };
            try std.testing.expectEqual(expected_face, sized.face);
            const frame: Frame = .{
                .metrics = .pixels(.{ .width = 80, .height = 60 }, 1),
                .commands = &.{.{ .box = box, .data = @fromBackingInt(0), .kind = .{
                    .text = .{ .text = .{ .start = 0, .len = 1 }, .color = WHITE },
                } }},
                .data = &.{.{ .role = role, .mods = .{ .bold = true } }},
                .text = "H",
            };
            var r: Recorder = .init();
            defer r.deinit();
            try paint.paint(&frame, &r, f.resources(), scale_of(d), CLEAR);
            try std.testing.expectEqual(1, r.image_count);
            const glyph = f.fonts.glyph(sized.face, 'H');
            const pen = font.GlyphPen.at(box.x * d);
            const image = f.atlas.glyph_at(&f.fonts, glyph, sized.pixels, pen);
            const baseline = @floor(box.y * d + (box.height * d + sized.cap) / 2 + 0.01);
            const band = paint.cap_ink(&f.fonts, .{ .role = role }, box, scale_of(d)).?;
            try std.testing.expectApproxEqAbs(baseline, (box.y + band.bottom) * d, 0.0001);
            try std.testing.expectApproxEqAbs(sized.cap, (band.bottom - band.top) * d, 0.0001);
            const top = r.targets.items[0].y - image.entry.offset_y;
            try std.testing.expectEqual(@as(i32, @intFromFloat(baseline)), top);
        }
    }
}

const FormsMeasure = struct {
    fonts: *const font.Fonts,
    scale: paint.Scale,

    pub fn measure_text(
        m: *FormsMeasure,
        role: ymui.metrics.TextRole,
        bytes: []const u8,
    ) ymui.metrics.Size {
        return paint.measure(m.fonts, role, bytes, m.scale);
    }

    pub fn measure_label(
        m: *FormsMeasure,
        kind: ymui.metrics.LabelType,
        bytes: []const u8,
    ) ymui.metrics.Size {
        return paint.measure_label(m.fonts, kind, bytes, m.scale);
    }
};

const FormsPart = enum { placeholder, value, status, icon };

fn form_command(frame: Frame, part: FormsPart) !Command {
    for (frame.commands) |command| {
        if (command.kind != .text) continue;
        const data = frame.user_data(&command) orelse continue;
        if (part == .icon) {
            if (data.icon == .circle_alert) return command;
            continue;
        }
        const label = switch (part) {
            .placeholder => "name@example.com",
            .value => "name",
            .status => "Enter a work email address.",
            .icon => unreachable,
        };
        if (std.mem.eql(u8, label, frame.bytes(command.kind.text.text))) return command;
    }
    return error.MissingFormsText;
}

fn form_targets(
    fixture: *Fixture,
    frame: Frame,
    command: Command,
    scale: paint.Scale,
    targets: *Recorder,
) !void {
    var one = frame;
    one.commands = &.{command};
    try paint.paint(&one, targets, fixture.resources(), scale, CLEAR);
}

fn quad_middle(quad: PixelRect) f32 {
    return @as(f32, @floatFromInt(quad.y)) + @as(f32, @floatFromInt(quad.height)) / 2;
}

fn expect_forms_ink(text_part: FormsPart) !void {
    const logical: ymui.metrics.Size = .{ .width = 1280, .height = 800 };
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    for ([_]f32{ 1, 2 }) |density| {
        const ctx = try ymui.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var kit: titan.GalleryKit = .{ .page = .forms };
        if (text_part == .value) {
            @memcpy(kit.forms_email[0..4], "name");
            kit.forms_email_len = 4;
        }
        var measure: FormsMeasure = .{
            .fonts = &fixture.fonts,
            .scale = .{ .logical = logical, .density = density },
        };
        const pixels = ymui.Metrics.pixels(logical, 1).with_density(density);
        const events: ymui.EventList = .empty;
        try ymui.context.begin(ctx, .{
            .metrics = pixels,
            .events = &events,
            .measure = .of(&measure),
        });
        try kit.run(ctx);
        const frame = try ymui.context.end(ctx);
        var glyphs: Recorder = .init();
        defer glyphs.deinit();
        const caption = try form_command(frame, text_part);
        try form_targets(&fixture, frame, caption, measure.scale, &glyphs);
        if (text_part == .status) {
            var icon: Recorder = .init();
            defer icon.deinit();
            try form_targets(&fixture, frame, try form_command(frame, .icon), measure.scale, &icon);
            try std.testing.expectEqual(1, icon.targets.items.len);
            try std.testing.expect(glyphs.targets.items.len >= 2);
            // The glyph quads of E and n sample the cap and x-height bands, not descenders.
            const cap = quad_middle(glyphs.targets.items[0]);
            const lower = quad_middle(glyphs.targets.items[1]);
            const middle = quad_middle(icon.targets.items[0]);
            try std.testing.expectApproxEqAbs((cap + lower) / 2, middle, 0.5);
        } else {
            const id = ctx.find_tag("forms_email") orelse return error.MissingField;
            const box = ctx.box_of(id) orelse return error.MissingField;
            try std.testing.expect(glyphs.targets.items.len > 0);
            // The first n has neither an ascender nor a descender.
            const middle = quad_middle(glyphs.targets.items[0]);
            try std.testing.expectApproxEqAbs(box.center().y * density, middle, 0.5);
        }
    }
}

test "gui paint: Forms email ink shares the field center at both densities" {
    try expect_forms_ink(.placeholder);
    try expect_forms_ink(.value);
}

test "gui paint: Forms error icon ink shares the adjacent text middle at both densities" {
    try expect_forms_ink(.status);
}

fn expect_title_ink(
    fixture: *Fixture,
    frame: Frame,
    scale: paint.Scale,
    title: []const u8,
    icon: ymui.command.Icon,
) !void {
    const caption = match: {
        for (frame.commands) |command| {
            if (command.kind != .text) continue;
            if (std.mem.eql(u8, title, frame.bytes(command.kind.text.text))) break :match command;
        }
        return error.MissingTitle;
    };
    var nearest: ?Command = null;
    var distance = std.math.inf(f32);
    for (frame.commands) |command| {
        if (command.kind != .text or command.box.x >= caption.box.x) continue;
        const data = frame.user_data(&command) orelse continue;
        if (data.icon != icon) continue;
        const gap = @abs(command.box.center().y - caption.box.center().y);
        if (gap >= distance) continue;
        distance = gap;
        nearest = command;
    }
    var title_quads: Recorder = .init();
    defer title_quads.deinit();
    var icon_quads: Recorder = .init();
    defer icon_quads.deinit();
    try form_targets(fixture, frame, caption, scale, &title_quads);
    try form_targets(fixture, frame, nearest orelse return error.MissingIcon, scale, &icon_quads);
    try std.testing.expect(title_quads.targets.items.len >= 2);
    try std.testing.expectEqual(1, icon_quads.targets.items.len);
    // The samples start with a capital and a lowercase glyph without an ascender or descender.
    const cap = quad_middle(title_quads.targets.items[0]);
    const lower = quad_middle(title_quads.targets.items[1]);
    const middle = quad_middle(icon_quads.targets.items[0]);
    try std.testing.expectApproxEqAbs((cap + lower) / 2, middle, 1);
}

fn title_ink_rows(ctx: *ymui.Context) !void {
    _ = try ymui.element.box_begin(ctx, @src(), .{ .width = .grow, .direction = .column });
    defer ctx.close();
    _ = try titan.Alert.new(.info).description("Entry only").icon(.info).show(ctx, @src());
    _ = try ymui.list_item(ctx, @src(), "Lane title", .{ .icon = .file });
    const sidebar = try titan.sidebar_begin(ctx, @src(), .{ .height = .fit });
    _ = try titan.sidebar.sidebar_item(ctx, @src(), sidebar, "Rail title", .{ .icon = .folder });
    titan.sidebar_end(ctx);
    var tree: titan.trees.State = .{};
    _ = try titan.tree(ctx, @src(), &.{.{ .label = "Node title", .icon = .settings }}, &tree, .{});
    var table: titan.DataTable = undefined;
    var state: titan.DataTable.State = .{};
    try titan.data_table_begin(ctx, @src(), &table, &.{.{ .heading = "Entry" }}, &.{}, &state, .{
        .sort = .{ .column = 0, .direction = .ascending },
    });
    _ = try table.data_table_end(ctx);
    var open = true;
    _ = try titan.AlertDialog.new("Confirm\nBefore you close the window.")
        .dialog(titan.Dialog.new().width(220))
        .show(ctx, @src(), &open);
}

test "gui paint: kit title icons share the first line ink middle at both densities" {
    const logical: ymui.metrics.Size = .{ .width = 1280, .height = 800 };
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    for ([_]f32{ 1, 2 }) |density| {
        const ctx = try ymui.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var measure: FormsMeasure = .{
            .fonts = &fixture.fonts,
            .scale = .{ .logical = logical, .density = density },
        };
        const events: ymui.EventList = .empty;
        const params: ymui.context.Input = .{
            .metrics = ymui.Metrics.pixels(logical, 1).with_density(density),
            .events = &events,
            .measure = .of(&measure),
        };
        try ymui.context.begin(ctx, params);
        var kit: titan.GalleryKit = .{ .page = .structure };
        try kit.run(ctx);
        const structure = try ymui.context.end(ctx);
        try expect_title_ink(&fixture, structure, measure.scale, "Unsaved changes", .triangle_alert);
        try expect_title_ink(&fixture, structure, measure.scale, "Details", .chevron_right);
        try ymui.context.begin(ctx, params);
        try title_ink_rows(ctx);
        const rows = try ymui.context.end(ctx);
        try expect_title_ink(&fixture, rows, measure.scale, "Entry only", .info);
        try expect_title_ink(&fixture, rows, measure.scale, "Lane title", .file);
        try expect_title_ink(&fixture, rows, measure.scale, "Node title", .settings);
        try expect_title_ink(&fixture, rows, measure.scale, "Rail title", .folder);
        try expect_title_ink(&fixture, rows, measure.scale, "Entry", .chevron_up);
        try expect_title_ink(&fixture, rows, measure.scale, "Confirm", .circle_alert);
    }
}

fn subagent_arrow_row(ctx: *ymui.Context) !void {
    _ = try ymui.row_begin(ctx, @src(), .{ .width = .grow, .height = .fit, .align_y = .center });
    _ = try ymui.box_begin(ctx, @src(), .{
        .width = .{ .fixed = 14 },
        .height = .{ .fixed = 14 },
        .align_x = .center,
        .align_y = .center,
    });
    const arrow = try ymui.label(ctx, @src(), ymui.command.Icon.corner_down_right.glyph(), .{
        .icon = .corner_down_right,
        .icon_size = .small,
        .wrap = .none,
    });
    ymui.box_end(ctx);
    const title = try ymui.label(ctx, @src(), "Hello subagent", .{ .role = .small, .wrap = .none });
    ctx.align_icon_to_capital(arrow, title);
    ymui.row_end(ctx);
}

// reference: src/gui/app_sidebar.odin:599-612 (the arrow moves by the ink center of "H" in the
// Small font compared with its own ink center, rounded to a whole pixel)
test "gui paint: the subagent arrow ink centers on the capital ink of its title" {
    const logical: ymui.metrics.Size = .{ .width = 1280, .height = 800 };
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    for ([_]f32{ 1, 2 }) |density| {
        const ctx = try ymui.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var measure: FormsMeasure = .{
            .fonts = &fixture.fonts,
            .scale = .{ .logical = logical, .density = density },
        };
        const events: ymui.EventList = .empty;
        try ymui.context.begin(ctx, .{
            .metrics = ymui.Metrics.pixels(logical, 1).with_density(density),
            .events = &events,
            .measure = .of(&measure),
        });
        try subagent_arrow_row(ctx);
        const frame = try ymui.context.end(ctx);
        var title: ?Command = null;
        var arrow: ?Command = null;
        for (frame.commands) |command| {
            if (command.kind != .text) continue;
            const data = frame.user_data(&command) orelse continue;
            if (data.icon == .corner_down_right) arrow = command;
            if (std.mem.eql(u8, "Hello subagent", frame.bytes(command.kind.text.text))) {
                title = command;
            }
        }
        var title_quads: Recorder = .init();
        defer title_quads.deinit();
        var arrow_quads: Recorder = .init();
        defer arrow_quads.deinit();
        const scale = measure.scale;
        const title_command = title orelse return error.MissingTitle;
        const arrow_command = arrow orelse return error.MissingIcon;
        try form_targets(&fixture, frame, title_command, scale, &title_quads);
        try form_targets(&fixture, frame, arrow_command, scale, &arrow_quads);
        try std.testing.expectEqual(1, arrow_quads.targets.items.len);
        // The first quad is the "H": its ink spans the capital band.
        const capital = quad_middle(title_quads.targets.items[0]);
        try std.testing.expectApproxEqAbs(capital, quad_middle(arrow_quads.targets.items[0]), 1);
    }
}

test "gui paint: Diff label uses its declared icon size inside a larger box" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const commands = [_]Command{.{
        .box = .{ .x = 1, .y = 2, .width = 40, .height = 40 },
        .data = @fromBackingInt(0),
        .kind = .{ .text = .{ .text = .{ .start = 0, .len = 1 }, .color = WHITE } },
    }};
    for ([_]ymui.command.IconSize{ .small, .medium }, [_]i32{ 24, 28 }) |size, pixels| {
        const frame: Frame = .{
            .metrics = .pixels(.{ .width = 400, .height = 300 }, 1),
            .commands = &commands,
            .data = &.{.{ .icon = .close, .icon_size = size }},
            .text = "x",
        };
        var recorder: Recorder = .init();
        defer recorder.deinit();
        try paint.paint(&frame, &recorder, fixture.resources(), scale_of(2), RED);
        const cp = @import("icon.zig").codepoint(.close);
        const glyph = fixture.atlas.icon(&fixture.fonts, .lucide, cp, @intCast(pixels));
        const small = fixture.fonts.sized(.small, 2);
        const bias = if (size == .small) @max(0, small.cap - small.x_height) / 4 else 0;
        const baseline: i32 = @intFromFloat(@floor(44 + glyph.ink_center + bias + 0.01));
        try std.testing.expectEqual(1, recorder.targets.items.len);
        try std.testing.expectEqual(PixelRect{
            .x = 2 + @divFloor(80 - pixels, 2) + glyph.offset_x,
            .y = baseline + glyph.offset_y,
            .width = glyph.area.width,
            .height = glyph.area.height,
        }, recorder.targets.items[0]);
    }
}

/// The ink center of an atlas entry, from the pen on the baseline.
fn ink_centroid(atlas: *const font.Atlas, entry: font.Entry) [2]f32 {
    var sum: [3]f32 = @splat(0);
    for (0..entry.area.height) |row| {
        const start = (@as(usize, entry.area.y) + row) * font.ATLAS_SIDE + entry.area.x;
        for (atlas.pixels[start..][0..entry.area.width], 0..) |pixel, column| {
            const weight: f32 = @floatFromInt(pixel);
            sum[0] += weight * (@as(f32, @floatFromInt(column)) + 0.5);
            sum[1] += weight * (@as(f32, @floatFromInt(row)) + 0.5);
            sum[2] += weight;
        }
    }
    std.debug.assert(sum[2] > 0);
    return .{
        @as(f32, @floatFromInt(entry.offset_x)) + sum[0] / sum[2],
        @as(f32, @floatFromInt(entry.offset_y)) + sum[1] / sum[2],
    };
}

test "gui paint: a turned icon draws its bitmap turned clockwise about the slot center" {
    try std.testing.expectEqual(0, paint.turn_of(0));
    try std.testing.expectEqual(8, paint.turn_of(std.math.pi / 2.0));
    try std.testing.expectEqual(0, paint.turn_of(2 * std.math.pi));
    try std.testing.expectEqual(24, paint.turn_of(-std.math.pi / 2.0));
    try std.testing.expectEqual(0, paint.turn_of(std.math.nan(f32)));
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const commands = [_]Command{.{
        .box = .{ .x = 10, .y = 10, .width = 40, .height = 40 },
        .data = @fromBackingInt(0),
        .kind = .{ .text = .{ .text = .{ .start = 0, .len = 1 }, .color = WHITE } },
    }};
    const frame: Frame = .{
        .metrics = .pixels(.{ .width = 400, .height = 300 }, 1),
        .commands = &commands,
        .data = &.{.{
            .icon = .loader_circle,
            .icon_size = .medium,
            .rotation = std.math.pi / 2.0,
        }},
        .text = "x",
    };
    var recorder: Recorder = .init();
    defer recorder.deinit();
    try paint.paint(&frame, &recorder, fixture.resources(), scale_of(2), RED);
    const cp = @import("icon.zig").codepoint(.loader_circle);
    const turned = fixture.atlas.icon_turned(&fixture.fonts, cp, 28, 8);
    const plain = fixture.atlas.icon(&fixture.fonts, .lucide, cp, 28);
    // The slot center is 60,60 in pixels; the pen is 14 to its left.
    const baseline: i32 = @intFromFloat(@floor(60 + turned.ink_center + 0.01));
    try std.testing.expectEqual(1, recorder.targets.items.len);
    try std.testing.expectEqual(PixelRect{
        .x = 46 + turned.offset_x,
        .y = baseline + turned.offset_y,
        .width = turned.area.width,
        .height = turned.area.height,
    }, recorder.targets.items[0]);
    // The ink turns a quarter clockwise about the center (14, -ink_center): x, y to -y, x.
    const center: [2]f32 = .{ 14, -plain.ink_center };
    const before = ink_centroid(&fixture.atlas, plain);
    const after = ink_centroid(&fixture.atlas, turned);
    const from: [2]f32 = .{ before[0] - center[0], before[1] - center[1] };
    try std.testing.expect(@abs(from[0]) + @abs(from[1]) > 1);
    try std.testing.expectApproxEqAbs(-from[1], after[0] - center[0], 0.75);
    try std.testing.expectApproxEqAbs(from[0], after[1] - center[1], 0.75);
}

test "gui paint: Diff label measures and draws the same compact mono run" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const kind: ymui.metrics.LabelType = .{ .role = .mono, .style = .stat };
    const scale = scale_of(2);
    const fonts = &fixture.fonts;
    const size = paint.measure_label(fonts, kind, "+3", scale);
    const sized = fonts.label_font(kind, 1, 2);
    try std.testing.expectEqual(font.Face.mono, sized.face);
    try std.testing.expectEqual(22, sized.pixels);
    try std.testing.expectEqual(17, size.height);
    const commands = [_]Command{.{
        .box = .{ .width = size.width, .height = size.height },
        .data = @fromBackingInt(0),
        .kind = .{ .text = .{ .text = .{ .start = 0, .len = 2 }, .color = WHITE } },
    }};
    const frame: Frame = .{
        .metrics = .pixels(.{ .width = 400, .height = 300 }, 1),
        .commands = &commands,
        .data = &.{.{ .role = kind.role, .type_style = kind.style }},
        .text = "+3",
    };
    var recorder: Recorder = .init();
    defer recorder.deinit();
    try paint.paint(&frame, &recorder, fixture.resources(), scale, RED);
    try std.testing.expectEqual(2, recorder.targets.items.len);
    var run: font.Run = .{ .fonts = fonts, .sized = sized, .bytes = "+3" };
    for (recorder.targets.items) |actual| {
        const placed = run.next() orelse return error.MissingGlyph;
        const image = fixture.atlas.glyph_at(fonts, placed.glyph, sized.pixels, .at(placed.x));
        const entry = image.entry;
        const origin = image.x;
        try std.testing.expectEqual(origin + entry.offset_x, actual.x);
        try std.testing.expectEqual(@as(i32, entry.area.width), actual.width);
        try std.testing.expectEqual(@as(i32, entry.area.height), actual.height);
    }
    try std.testing.expect(run.next() == null);
    try std.testing.expectEqual(run.pen / scale.density, size.width);
}

fn code_label_targets(
    fixture: *Fixture,
    scale: paint.Scale,
    size: ymui.metrics.Size,
) ![2]PixelRect {
    const frame: Frame = .{
        .metrics = .pixels(scale.logical, scale.ui),
        .commands = &.{.{
            .box = .{ .width = size.width, .height = size.height },
            .data = @fromBackingInt(0),
            .kind = .{ .text = .{ .text = .{ .start = 0, .len = 2 }, .color = WHITE } },
        }},
        .data = &.{.{ .role = .mono }},
        .text = "HH",
    };
    var recorder: Recorder = .init();
    defer recorder.deinit();
    try paint.paint(&frame, &recorder, fixture.resources(), scale, RED);
    try std.testing.expectEqual(2, recorder.targets.items.len);
    return recorder.targets.items[0..2].*;
}

test "gui paint: Code font receiver changes code measure and paint in one generation" {
    const testing = std.testing;
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const fonts = &fixture.fonts;
    const scale = scale_of(2);
    var state: paint.MeasureState = .of(fonts, scale);
    const original_roles = fonts.roles;
    const stat: ymui.metrics.LabelType = .{ .role = .mono, .style = .stat };
    const stat_size = paint.measure_label(fonts, stat, "+3", scale);
    const stat_font = fonts.label_font(stat, scale.ui, scale.density);
    const original = paint.measure(fonts, .mono, "HH", scale);
    const original_targets = try code_label_targets(&fixture, scale, original);

    for ([_]i32{ 13, 10, 20, 20, 13 }, [_]u32{ 0, 1, 2, 2, 3 }) |size, generation| {
        fonts.set_code_size(size);
        state.update(fonts, scale);
        try testing.expectEqual(generation, state.generation);
        try testing.expectEqual(stat_size, paint.measure_label(fonts, stat, "+3", scale));
        try testing.expectEqual(stat_font, fonts.label_font(stat, scale.ui, scale.density));
        var roles = fonts.roles;
        roles.set(.mono, original_roles.get(.mono));
        try testing.expectEqual(original_roles, roles);

        const measured = paint.measure(fonts, .mono, "HH", scale);
        const targets = try code_label_targets(&fixture, scale, measured);
        const step = targets[1].x - targets[0].x;
        const original_step = original_targets[1].x - original_targets[0].x;
        switch (size) {
            10 => {
                try testing.expect(measured.width < original.width);
                try testing.expect(measured.height < original.height);
                try testing.expect(step < original_step);
                try testing.expect(targets[0].height < original_targets[0].height);
            },
            20 => {
                try testing.expect(measured.width > original.width);
                try testing.expect(measured.height > original.height);
                try testing.expect(step > original_step);
                try testing.expect(targets[0].height > original_targets[0].height);
            },
            else => {
                try testing.expectEqual(original, measured);
                try testing.expectEqualSlices(PixelRect, &original_targets, &targets);
            },
        }
    }
}

test "gui paint: kerning narrows the measure, and the measure is the drawn width" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const fonts = &fixture.fonts;
    const scale = scale_of(2);
    const pair = paint.measure(fonts, .ui, "AV", scale).width;
    const apart = paint.measure(fonts, .ui, "A", scale).width +
        paint.measure(fonts, .ui, "V", scale).width;
    try std.testing.expect(pair < apart);
    // The code face does not kern.
    const code_pair = paint.measure(fonts, .mono, "AV", scale).width;
    const code_apart = paint.measure(fonts, .mono, "A", scale).width +
        paint.measure(fonts, .mono, "V", scale).width;
    try std.testing.expectApproxEqAbs(code_apart, code_pair, 0.001);
}

/// The emoji sequences and the cells a terminal gives each (the grapheme cluster width of the
/// TUI's cells test): the GUI draws each sequence as one tofu that wide.
const EMOJI_CELLS = [_]struct { []const u8, u8 }{
    .{ "\u{1f469}\u{200d}\u{1f4bb}", 2 },
    .{ "\u{1f468}\u{200d}\u{1f469}\u{200d}\u{1f467}", 2 },
    .{ "\u{1f468}\u{1f3fb}\u{200d}\u{2764}\u{fe0f}\u{200d}\u{1f48b}\u{200d}\u{1f468}\u{1f3fc}", 2 },
    .{ "\u{1f1ef}\u{1f1f5}", 2 },
    .{ "\u{1f1ef}\u{1f1f5}\u{1f1fa}\u{1f1f8}", 4 },
    .{ "1\u{fe0f}\u{20e3}", 2 },
    .{ "\u{1f44d}\u{1f3fd}", 2 },
    .{ "\u{2764}\u{fe0f}", 2 },
    .{ "\u{1f3f4}\u{e0067}\u{e0062}\u{e0065}\u{e006e}\u{e0067}\u{e007f}", 2 },
};

test "gui paint: an emoji sequence draws as one tofu of the terminal's cells" {
    const fonts: font.Fonts = try .init();
    for ([_]f32{ 1, 2 }) |density| {
        const scale = scale_of(density);
        const sized = fonts.sized(.ui, density);
        const cell = fonts.cell(sized.pixels) / density;
        for (EMOJI_CELLS) |entry| {
            const text, const cells = entry;
            const width = paint.measure(&fonts, .ui, text, scale).width;
            try std.testing.expectApproxEqAbs(@as(f32, @floatFromInt(cells)) * cell, width, 0.01);
            // One glyph per two cells, each a tofu of two cells.
            var run: font.Run = .{ .fonts = &fonts, .sized = sized, .bytes = text };
            var glyphs: u32 = 0;
            while (run.next()) |placed| {
                try std.testing.expectEqual(font.Glyph{ .tofu = .two }, placed.glyph);
                glyphs += 1;
            }
            try std.testing.expectEqual(cells / 2, glyphs);
        }
    }
    // U+200D between two letters joins nothing: two glyphs of the face.
    const sized = fonts.sized(.ui, 1);
    var run: font.Run = .{ .fonts = &fonts, .sized = sized, .bytes = "a\u{200d}b" };
    try std.testing.expect(run.next().?.glyph == .font);
    try std.testing.expect(run.next().?.glyph == .font);
    try std.testing.expectEqual(null, run.next());
}

/// The GUI text measure at a scale, for the wrap.
const WrapMeasure = struct {
    fonts: *const font.Fonts,
    scale: paint.Scale,

    pub fn measure_text(
        m: *WrapMeasure,
        role: ymui.metrics.TextRole,
        text: []const u8,
    ) ymui.metrics.Size {
        return paint.measure(m.fonts, role, text, m.scale);
    }
};

test "gui paint: each wrapped line measures at most the width as drawn; the next word does not fit" {
    const fonts: font.Fonts = try .init();
    const text_wrap = ymui.text_wrap;
    const text = "AVA To Wave, Ty. Yo AWAY! LTA Pa Va We Yo To Av. Tw Ty Fa Po Te " ++
        "Wo Yu Ke Ry Vo AT TA LY. Ta Ve Wa Yo P. V. W. Y. " ++
        "\u{1f469}\u{200d}\u{1f4bb} 1\u{fe0f}\u{20e3} " ++
        "AVAVAVAVAVAVAVAVAVAVAVAVAVAVAVAVAVAVAVAV To.";
    for ([_]f32{ 1, 2 }) |density| {
        var measure_state: WrapMeasure = .{ .fonts = &fonts, .scale = scale_of(density) };
        const measure: ymui.context.MeasureText = .of(&measure_state);
        var pieces: std.ArrayList(text_wrap.Piece) = .empty;
        defer pieces.deinit(gpa);
        var width: f32 = 40;
        while (width < 500) : (width += 7) {
            pieces.clearRetainingCapacity();
            try text_wrap.wrap_plain(gpa, measure, text, width, &pieces);
            for (pieces.items, 0..) |piece, index| {
                const line = text[piece.start..piece.end];
                const drawn = paint.measure(&fonts, .ui, line, measure_state.scale).width;
                // A piece of one grapheme may be wider than the width; any other fits.
                if (std.mem.findScalar(u8, line, ' ') != null or drawn > width) {
                    const one = text_wrap.cut_start(measure, .ui, line, 0.001) == line.len;
                    if (!one) try std.testing.expect(drawn <= width + 0.001);
                }
                if (index + 1 == pieces.items.len) continue;
                // A break at a space: the line with the next word is wider than the width.
                const next = pieces.items[index + 1];
                if (next.start == piece.end) continue;
                const word_end = std.mem.findScalarPos(u8, text, next.start, ' ') orelse text.len;
                const with_next = text[piece.start..word_end];
                const longer = paint.measure(&fonts, .ui, with_next, measure_state.scale);
                try std.testing.expect(longer.width > width);
            }
        }
    }
}

/// A backend that draws late, as a GPU does: an image reads the texture when the queued draws
/// run (at `flush` or at the end of the frame), not when it is sent. An upload writes the
/// texture at once. An image whose texture pixels changed between its send and its draw counts
/// as wrong.
const LateBackend = struct {
    texture: []u8,
    queued: std.ArrayList(Queued) = .empty,
    images: u32 = 0,
    uploads: u32 = 0,
    flushes: u32 = 0,
    wrong: u32 = 0,
    fail: ?Failure = null,
    last_upload: ?font.Area = null,

    const Failure = enum { flush, upload };

    const Queued = struct { area: font.Area, sum: u64 };

    pub const Error = error{ OutOfMemory, InjectedFailure };

    fn init() !LateBackend {
        // One texture per coverage page, one after another.
        const texture = try gpa.alloc(u8, PAGE_BYTES * font.ATLAS_PAGES_MAX);
        @memset(texture, 0);
        return .{ .texture = texture };
    }

    const PAGE_BYTES = font.ATLAS_SIDE * font.ATLAS_SIDE;

    fn deinit(b: *LateBackend) void {
        b.queued.deinit(gpa);
        gpa.free(b.texture);
    }

    fn sum_of(b: *const LateBackend, area: font.Area) u64 {
        var sum: u64 = 0;
        for (0..area.height) |row| {
            const start = @as(usize, area.page) * PAGE_BYTES +
                (@as(usize, area.y) + row) * font.ATLAS_SIDE + area.x;
            for (b.texture[start..][0..area.width]) |pixel| sum += pixel;
        }
        return sum;
    }

    pub fn fill(_: *LateBackend, _: PixelRect, _: Rgba) Error!void {}
    pub fn clip(_: *LateBackend, _: ?PixelRect) Error!void {}

    pub fn upload(b: *LateBackend, atlas: *const font.Atlas, area: font.Area) Error!void {
        if (b.fail == .upload) return error.InjectedFailure;
        b.uploads += 1;
        b.last_upload = area;
        const pixels = atlas.page_pixels(area.page);
        const page_start = @as(usize, area.page) * PAGE_BYTES;
        for (0..area.height) |row| {
            const start = (@as(usize, area.y) + row) * font.ATLAS_SIDE + area.x;
            @memcpy(
                b.texture[page_start + start ..][0..area.width],
                pixels[start..][0..area.width],
            );
        }
    }

    pub fn image(b: *LateBackend, source: font.Area, _: PixelRect, _: Rgba) Error!void {
        b.images += 1;
        try b.queued.append(gpa, .{ .area = source, .sum = b.sum_of(source) });
    }

    pub fn flush(b: *LateBackend) Error!void {
        b.flushes += 1;
        if (b.fail == .flush) return error.InjectedFailure;
        for (b.queued.items) |item| b.wrong += @intFromBool(b.sum_of(item.area) != item.sum);
        b.queued.clearRetainingCapacity();
    }
};

fn expect_upload_retry(failure: LateBackend.Failure) !void {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    var backend: LateBackend = try .init();
    defer backend.deinit();
    const radius = font.RADIUS_PIXELS_MAX;
    if (failure == .flush) {
        // Fill the shelves of every page with rings: the disc below takes the least recently
        // used page during paint, and that page changes at issued coordinates.
        const slots = font.ATLAS_SIDE / (2 * radius + 1);
        for (0..slots * slots * font.ATLAS_PAGES_MAX) |i| {
            _ = fixture.atlas.ring(radius, @intCast(i + 1));
        }
        try std.testing.expectEqual(0, fixture.atlas.page_evictions);
        // The pages are on the texture already.
        while (fixture.atlas.take_dirty()) |_| {}
        @memset(backend.texture, 99); // Even unused texture pixels must be cleared on retry.
    }
    const commands = [_]Command{.{
        .box = .{ .width = 2 * radius, .height = 2 * radius },
        .kind = .{ .rectangle = .{ .color = RED, .radius = radius } },
    }};
    const frame: Frame = .{
        .metrics = .pixels(.{ .width = 300, .height = 300 }, 1),
        .commands = &commands,
        .data = &.{},
        .text = "",
    };
    backend.fail = failure;
    try std.testing.expectError(
        error.InjectedFailure,
        paint.paint(&frame, &backend, fixture.resources(), scale_of(1), RED),
    );
    try std.testing.expectEqual(0, backend.images);
    backend.fail = null;
    try paint.paint(&frame, &backend, fixture.resources(), scale_of(1), RED);
    const side = if (failure == .flush) @as(u16, font.ATLAS_SIDE) else 2 * radius;
    const expected: font.Area = .{ .width = side, .height = side };
    try std.testing.expectEqual(@as(?font.Area, expected), backend.last_upload);
    try std.testing.expectEqualSlices(
        u8,
        fixture.atlas.pixels,
        backend.texture[0..LateBackend.PAGE_BYTES],
    );
    try std.testing.expectEqual(null, fixture.atlas.next_dirty());
    if (failure == .flush) try std.testing.expectEqual(1, fixture.atlas.page_evictions);
    try std.testing.expectEqual(0, fixture.atlas.resets);
    if (failure == .flush) try std.testing.expectEqual(2, backend.flushes);
}

test "gui paint: retry atlas transfer after failed flush" {
    try expect_upload_retry(.flush);
}

test "gui paint: retry atlas transfer after failed upload" {
    try expect_upload_retry(.upload);
}

test "gui paint: a frame with more glyphs than the atlas holds draws each one from its pixels" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    // Latin, Greek and Cyrillic in every role: more glyph entries than the atlas holds.
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    const ranges = [_][2]u21{
        .{ 0x21, 0x7e }, .{ 0xa1, 0x24f }, .{ 0x370, 0x4ff }, .{ 0x1e00, 0x1eff },
    };
    for (ranges) |range| {
        for (range[0]..range[1] + 1) |codepoint| {
            var bytes: [4]u8 = undefined;
            const len = try std.unicode.utf8Encode(@intCast(codepoint), &bytes);
            try text.appendSlice(gpa, bytes[0..len]);
        }
    }
    const roles = std.enums.values(ymui.metrics.TextRole);
    var commands: [roles.len]Command = undefined;
    var data: [roles.len]ymui.command.UserData = undefined;
    for (roles, &commands, &data, 0..) |role, *command, *item, index| {
        command.* = .{
            .box = .{ .x = 0, .y = @floatFromInt(index * 30), .width = 300, .height = 24 },
            .data = @fromBackingInt(@as(u32, @intCast(index))),
            .kind = .{
                .text = .{
                    .text = .{ .start = 0, .len = @intCast(text.items.len) },
                    .color = WHITE,
                },
            },
        };
        item.* = .{ .role = role };
    }
    const frame: Frame = .{
        .metrics = .pixels(.{ .width = 400, .height = 300 }, 1),
        .commands = &commands,
        .data = &data,
        .text = text.items,
    };
    var backend: LateBackend = try .init();
    defer backend.deinit();
    // Paint across distinct scales so unique glyph entries exceed ENTRIES_MAX (16384).
    for ([_]f32{ 1.0, 1.25, 1.5, 1.75 }) |density| {
        try paint.paint(&frame, &backend, fixture.resources(), scale_of(density), RED);
    }
    // The end of the frame draws what is left.
    try backend.flush();
    try std.testing.expect(backend.images > font.ENTRIES_MAX);
    // Full pages give up their entries one page at a time: the atlas never starts empty.
    try std.testing.expectEqual(0, fixture.atlas.resets);
    try std.testing.expect(fixture.atlas.page_evictions >= 1);
    // A flush before each upload after evictions (several can share one), and the end's.
    try std.testing.expect(backend.flushes >= 2);
    try std.testing.expect(backend.flushes <= fixture.atlas.page_evictions + 1);
    try std.testing.expectEqual(0, backend.wrong);
}

test "gui paint: text run batches atlas upload and flushes cleanly on mid-run reset" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    var backend: LateBackend = try .init();
    defer backend.deinit();

    // 1. A single run with 20 new distinct glyphs uploads the atlas ONCE, not 20 times.
    const sample = "abcdefghijklmnopqrst";
    const single_cmd = [_]Command{.{
        .box = .{ .x = 0, .y = 0, .width = 400, .height = 24 },
        .kind = .{ .text = .{ .text = .{ .start = 0, .len = sample.len }, .color = WHITE } },
    }};
    const single_frame: Frame = .{
        .metrics = .pixels(.{ .width = 400, .height = 100 }, 1),
        .commands = &single_cmd,
        .data = &.{},
        .text = sample,
    };
    try paint.paint(&single_frame, &backend, fixture.resources(), scale_of(1), RED);
    try backend.flush();
    try std.testing.expectEqual(@as(u32, 1), backend.uploads);
    try std.testing.expectEqual(@as(u32, sample.len), backend.images);
    try std.testing.expectEqual(@as(u32, 0), backend.wrong);

    // 2. Same check through the PlacedRuns cache path (`paint_placed_slice`).
    var fixture_cached: Fixture = try .init();
    defer fixture_cached.deinit();
    var placed_runs: paint.PlacedRunCache = try .init(gpa);
    defer placed_runs.deinit(gpa);
    var res_cached = fixture_cached.resources();
    res_cached.placed_runs = &placed_runs;
    var backend_cached: LateBackend = try .init();
    defer backend_cached.deinit();
    try paint.paint(&single_frame, &backend_cached, res_cached, scale_of(1), RED);
    try backend_cached.flush();
    try std.testing.expectEqual(@as(u32, 1), backend_cached.uploads);
    try std.testing.expectEqual(@as(u32, sample.len), backend_cached.images);
    try std.testing.expectEqual(@as(u32, 0), backend_cached.wrong);

    // 3. Mid-run atlas reset: fill entry table to ENTRIES_MAX - 4 so a 20-glyph run resets
    //    mid-batch. Earlier queued images must flush before the reset texture uploads, and
    //    every glyph of the run must render with exact pixels (zero corruption).
    var fixture_reset: Fixture = try .init();
    defer fixture_reset.deinit();
    var backend_reset: LateBackend = try .init();
    defer backend_reset.deinit();

    // First draw a prior command so backend_reset has queued images from generation 0.
    const prior_text = "XYZ";
    const prior_cmd = [_]Command{.{
        .box = .{ .x = 0, .y = 0, .width = 200, .height = 24 },
        .kind = .{ .text = .{ .text = .{ .start = 0, .len = prior_text.len }, .color = WHITE } },
    }};
    const prior_frame: Frame = .{
        .metrics = .pixels(.{ .width = 400, .height = 100 }, 1),
        .commands = &prior_cmd,
        .data = &.{},
        .text = prior_text,
    };
    try paint.paint(&prior_frame, &backend_reset, fixture_reset.resources(), scale_of(1), RED);
    try std.testing.expectEqual(@as(u32, 1), backend_reset.uploads);
    try std.testing.expectEqual(@as(u32, 0), backend_reset.flushes);

    // Fill the atlas to ENTRIES_MAX - 4 entries using sizes disjoint from scale_of(1) ui (14px)
    // so every glyph in `sample` is a cache miss and triggers a mid-run reset.
    var filled: usize = fixture_reset.atlas.entries.count();
    outer: for (6..25) |pixels_usize| {
        const px: u16 = @intCast(pixels_usize);
        if (px == 14) continue;
        for (1..1500) |gidx| {
            if (filled >= font.ENTRIES_MAX - 4) break :outer;
            const item: font.Glyph = .{ .font = .{ .face = .sans, .index = @intCast(gidx) } };
            _ = fixture_reset.atlas.glyph(&fixture_reset.fonts, item, px);
            filled = fixture_reset.atlas.entries.count();
        }
    }
    try std.testing.expectEqual(@as(u32, 0), fixture_reset.atlas.resets);
    // The pages are on the texture already.
    while (fixture_reset.atlas.take_dirty()) |_| {}

    // Paint the 20-glyph run: it hits ENTRIES_MAX mid-run, the least recently used page gives
    // up its entries, prior images flush, and all 20 glyphs re-resolve before one upload of
    // the emptied page (and of the page the run lands on, when that is another).
    try paint.paint(&single_frame, &backend_reset, fixture_reset.resources(), scale_of(1), RED);
    try backend_reset.flush();
    try std.testing.expectEqual(@as(u32, 0), fixture_reset.atlas.resets);
    try std.testing.expectEqual(@as(u32, 1), fixture_reset.atlas.page_evictions);
    try std.testing.expectEqual(@as(u32, 2), backend_reset.flushes);
    try std.testing.expect(backend_reset.uploads >= 2 and backend_reset.uploads <= 3);
    try std.testing.expectEqual(@as(u32, prior_text.len + sample.len), backend_reset.images);
    try std.testing.expectEqual(@as(u32, 0), backend_reset.wrong);
}

test "gui paint: the measure generation changes with the density, the ui scale or the fonts" {
    var fonts: font.Fonts = try .init();
    const base = scale_of(1);
    var state: paint.MeasureState = .of(&fonts, base);
    state.update(&fonts, base);
    try std.testing.expectEqual(0, state.generation);
    // Another window size measures the same.
    state.update(&fonts, .{ .logical = .{ .width = 800, .height = 600 } });
    try std.testing.expectEqual(0, state.generation);
    // A new density measures the same text to another width: a new generation.
    try std.testing.expect(paint.measure(&fonts, .ui, "save", scale_of(1.5)).width !=
        paint.measure(&fonts, .ui, "save", base).width);
    state.update(&fonts, scale_of(1.5));
    try std.testing.expectEqual(1, state.generation);
    state.update(&fonts, .{ .logical = base.logical, .density = 1.5, .ui = 1.25 });
    try std.testing.expectEqual(2, state.generation);
    fonts.roles.set(.ui, .{ .face = .sans, .size = 16 });
    state.update(&fonts, .{ .logical = base.logical, .density = 1.5, .ui = 1.25 });
    try std.testing.expectEqual(3, state.generation);
    state.update(&fonts, .{ .logical = base.logical, .density = 1.5, .ui = 1.25 });
    try std.testing.expectEqual(3, state.generation);
    // A font scale (`--font-scale`) grows the ui scale: a new generation.
    const display: settings.Display = .{ .font_scale_percent = 150 };
    state.update(&fonts, display.scaled(.{ .logical = base.logical, .density = 1.5, .ui = 1.25 }));
    try std.testing.expectEqual(4, state.generation);
}

test "gui paint: a family change shapes the cached runs again from the new face" {
    var fonts = try font.Fonts.init_system();
    defer fonts.deinit();
    // CoreText supplies the families. The bundled faces have one family each.
    if (fonts.native == null) return error.SkipZigTest;
    var atlas: font.Atlas = try .init(gpa);
    defer atlas.deinit(gpa);
    var cache: paint.PlacedRunCache = try .init(gpa);
    defer cache.deinit(gpa);
    const scale = scale_of(2);
    var state: paint.MeasureState = .of(&fonts, scale);
    const text = "Hamburgefonstiv";
    const commands = [_]Command{.{
        .box = .{ .x = 4, .y = 8, .width = 300, .height = 22 },
        .data = @fromBackingInt(0),
        .kind = .{ .text = .{ .text = .{ .start = 0, .len = text.len }, .color = WHITE } },
    }};
    const data = [_]ymui.command.UserData{.{ .role = .ui }};
    const frame: Frame = .{
        .metrics = .pixels(.{ .width = 400, .height = 300 }, 1),
        .commands = &commands,
        .data = &data,
        .text = text,
    };
    const resources: paint.Resources = .{ .fonts = &fonts, .atlas = &atlas, .placed_runs = &cache };
    var system_run: Recorder = .init();
    defer system_run.deinit();
    try paint.paint(&frame, &system_run, resources, scale, RED);
    cache.finish_frame();

    // The window's frame order: set the family, reset the atlas, then begin the frame.
    const picked = fonts.set_family(false, "Courier");
    try std.testing.expect(picked.found);
    try std.testing.expect(picked.changed);
    atlas.reset();
    const before = state.generation;
    state.update(&fonts, scale);
    if (state.generation != before) cache.clear();
    var cached: Recorder = .init();
    defer cached.deinit();
    try paint.paint(&frame, &cached, resources, scale, RED);

    // The same text from a new face set with that family and no run cache.
    var fresh = try font.Fonts.init_system();
    defer fresh.deinit();
    _ = fresh.set_family(false, "Courier");
    var fresh_atlas: font.Atlas = try .init(gpa);
    defer fresh_atlas.deinit(gpa);
    var uncached: Recorder = .init();
    defer uncached.deinit();
    try paint.paint(&frame, &uncached, .{ .fonts = &fresh, .atlas = &fresh_atlas }, scale, RED);

    try std.testing.expect(uncached.targets.items.len > 0);
    try std.testing.expectEqualSlices(PixelRect, uncached.targets.items, cached.targets.items);
    try std.testing.expect(!std.mem.eql(
        u8,
        std.mem.sliceAsBytes(system_run.targets.items),
        std.mem.sliceAsBytes(cached.targets.items),
    ));
    try std.testing.expect(state.generation != before);
}

test "gui paint: a fill with a radius takes its corners from a disc mask" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const commands = [_]Command{
        .{
            .box = .{ .x = 0, .y = 0, .width = 40, .height = 20 },
            .kind = .{ .rectangle = .{ .color = RED, .radius = 6 } },
        },
        // The radius is cut to half of the shorter side: 2 pixels.
        .{
            .box = .{ .x = 0, .y = 30, .width = 10, .height = 2 },
            .kind = .{ .rectangle = .{ .color = RED, .radius = 6, .square_bottom = true } },
        },
    };
    const frame: Frame = .{
        .metrics = .pixels(.{ .width = 400, .height = 300 }, 1),
        .commands = &commands,
        .data = &.{},
        .text = "",
    };
    var recorder: Recorder = .init();
    defer recorder.deinit();
    try paint.paint(&frame, &recorder, fixture.resources(), scale_of(2), RED);
    // A radius of 6 at density 2: a 24-pixel disc, its quarters at the corners, three fills.
    try std.testing.expectEqualStrings(
        \\upload 0,0 24x24
        \\image 0,0 12x12 <- 0,0 #ff0000ff
        \\image 68,0 12x12 <- 12,0 #ff0000ff
        \\image 0,28 12x12 <- 0,12 #ff0000ff
        \\image 68,28 12x12 <- 12,12 #ff0000ff
        \\fill 12,0 56x12 #ff0000ff
        \\fill 0,12 80x16 #ff0000ff
        \\fill 12,28 56x12 #ff0000ff
        \\upload 25,0 4x4
        \\image 0,60 2x2 <- 25,0 #ff0000ff
        \\image 18,60 2x2 <- 27,0 #ff0000ff
        \\fill 0,62 2x2 #ff0000ff
        \\fill 18,62 2x2 #ff0000ff
        \\fill 2,60 16x2 #ff0000ff
        \\fill 2,62 16x2 #ff0000ff
        \\
    , recorder.written());
    // The disc: clear at the far corner, full near the center, antialiased on the edge.
    const pixels = fixture.atlas.pixels;
    try std.testing.expectEqual(0, pixels[0]);
    try std.testing.expectEqual(255, pixels[11 * font.ATLAS_SIDE + 11]);
    const edge = pixels[3 * font.ATLAS_SIDE + 3];
    try std.testing.expect(edge > 0 and edge < 255);
}

// no reference test: the reference dashes the queued bubble with its own painter
// (app_queue.odin:534, `dash = 4 * S`); this checks the GUI painter's dashed border.
test "gui paint: a dashed border strokes dashes with gaps along its edge and no fills" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const commands = [_]Command{.{
        .box = .{ .x = 0, .y = 0, .width = 60, .height = 48 },
        .kind = .{ .border = .{
            .color = WHITE,
            .width = .{ .left = 1, .right = 1, .top = 1, .bottom = 1 },
            .radius = 6,
            .dash = .{ .on = 4, .off = 4 },
        } },
    }};
    const frame: Frame = .{
        .metrics = .pixels(.{ .width = 400, .height = 300 }, 1),
        .commands = &commands,
        .data = &.{},
        .text = "",
    };
    var recorder: Recorder = .init();
    defer recorder.deinit();
    try paint.paint(&frame, &recorder, fixture.resources(), scale_of(1), RED);
    const out = recorder.written();
    try std.testing.expectEqual(null, std.mem.find(u8, out, "fill "));
    const at = std.mem.find(u8, out, "<- ") orelse return error.NoImage;
    const rest = out[at + 3 ..];
    const comma = std.mem.findScalar(u8, rest, ',') orelse return error.NoImage;
    const space = std.mem.findScalar(u8, rest, ' ') orelse return error.NoImage;
    const sx = try std.fmt.parseInt(usize, rest[0..comma], 10);
    const sy = try std.fmt.parseInt(usize, rest[comma + 1 .. space], 10);
    // Top and bottom straight edges: lit dashes and empty gaps.
    for ([_]usize{ 0, 45 }) |base_row| {
        var dashed = false;
        for (base_row..base_row + 3) |row| {
            var on: u32 = 0;
            var off: u32 = 0;
            for (12..48) |x| {
                const alpha = fixture.atlas.pixels[(sy + row) * font.ATLAS_SIDE + sx + x];
                if (alpha > 128) on += 1;
                if (alpha == 0) off += 1;
            }
            dashed = dashed or (on >= 8 and off >= 8);
        }
        try std.testing.expect(dashed);
    }
    // Left and right straight edges: lit dashes and empty gaps.
    for ([_]usize{ 0, 57 }) |base_col| {
        var dashed = false;
        for (base_col..base_col + 3) |col| {
            var on: u32 = 0;
            var off: u32 = 0;
            for (10..38) |y| {
                const alpha = fixture.atlas.pixels[(sy + y) * font.ATLAS_SIDE + sx + col];
                if (alpha > 128) on += 1;
                if (alpha == 0) off += 1;
            }
            dashed = dashed or (on >= 8 and off >= 8);
        }
        try std.testing.expect(dashed);
    }
}

test "gui paint: a child at its parent's edge draws over the assembled surface" {
    const Screen = struct {
        pub fn run(_: *@This(), ctx: *ymui.Context) !void {
            _ = try ymui.box_begin(ctx, @src(), .{
                .width = .{ .fixed = 20 },
                .height = .{ .fixed = 16 },
                .clip_y = true,
                .fill = .surface,
                .border = .thin,
                .border_color = .accent,
                .overlay_border = true,
            });
            _ = try ymui.box_begin(ctx, @src(), .{
                .width = .grow,
                .height = .grow,
                .clip_y = true,
                .fill = .raised,
                .border = .focus,
                .border_color = .focus,
                .overlay_border = true,
            });
            _ = try ymui.box_begin(ctx, @src(), .{
                .width = .{ .fixed = 3 },
                .height = .grow,
                .fill = .danger,
            });
            ymui.box_end(ctx);
            ymui.box_end(ctx);
            ymui.box_end(ctx);
        }
    };
    var screen: Screen = .{};
    const ctx = try ymui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: ymui.testing.Testing = .init(gpa, .pixels(.{ .width = 80, .height = 64 }, 1));
    defer t.deinit();
    const frame = try ymui.renderer.run_frame(ctx, &t, &screen);
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    var actual: Recorder = .init();
    defer actual.deinit();
    try paint.paint(&frame, &actual, fixture.resources(), scale_of(2), CLEAR);

    const theme = &ctx.options.theme;
    const box: PixelRect = .{ .x = 0, .y = 0, .width = 40, .height = 32 };
    var expected: Recorder = .init();
    defer expected.deinit();
    try expected.clip(box);
    try expected.fill(box, theme.rgba(.accent));
    try expected.fill(.{ .x = 2, .y = 2, .width = 36, .height = 28 }, theme.rgba(.surface));
    try expected.clip(box);
    try expected.fill(box, theme.rgba(.focus));
    try expected.fill(.{ .x = 4, .y = 4, .width = 32, .height = 24 }, theme.rgba(.raised));
    try expected.fill(.{ .x = 0, .y = 0, .width = 6, .height = 32 }, theme.rgba(.danger));
    try expected.clip(box);
    try expected.clip(null);
    try std.testing.expectEqualStrings(expected.written(), actual.written());
}

/// Coverage before source-over blending. Keep the base and stroke separate so a second
/// translucent pass cannot hide behind a correct final color. No window or SDL texture.
const StrokeCoverage = struct {
    const SIDE = 48;
    const STROKE: Rgba = .{ .r = 39, .g = 66, .b = 93, .a = 128 };
    pub const Error = error{ WrongColor, OutsideProbe, RepeatedInk, WrongOrder, ScaledMask };

    atlas: *const font.Atlas,
    base: [SIDE][SIDE]u8 = @splat(@splat(0)),
    edge: [SIDE][SIDE]u8 = @splat(@splat(0)),
    started_base: bool = false,

    pub fn clip(_: *StrokeCoverage, _: ?PixelRect) Error!void {}
    pub fn flush(_: *StrokeCoverage) Error!void {}
    pub fn upload(_: *StrokeCoverage, _: *const font.Atlas, _: font.Area) Error!void {}

    pub fn fill(c: *StrokeCoverage, target: PixelRect, color: Rgba) Error!void {
        try c.record(null, target, color);
    }

    pub fn image(c: *StrokeCoverage, source: font.Area, target: PixelRect, color: Rgba) Error!void {
        if (source.width != target.width or source.height != target.height) return error.ScaledMask;
        try c.record(source, target, color);
    }

    fn record(c: *StrokeCoverage, source: ?font.Area, target: PixelRect, color: Rgba) Error!void {
        const layer = if (std.meta.eql(color, STROKE)) edge: {
            if (c.started_base) return error.WrongOrder;
            break :edge &c.edge;
        } else if (std.meta.eql(color, RED)) base: {
            c.started_base = true;
            break :base &c.base;
        } else return error.WrongColor;
        if (target.x < 0 or target.y < 0 or target.x + target.width > SIDE or
            target.y + target.height > SIDE) return error.OutsideProbe;
        const x: usize = @intCast(target.x);
        const y: usize = @intCast(target.y);
        for (0..@intCast(target.height)) |row| {
            for (0..@intCast(target.width)) |column| {
                const alpha = if (source) |s|
                    c.atlas.pixels[(s.y + row) * font.ATLAS_SIDE + s.x + column]
                else
                    255;
                if (alpha == 0) continue;
                const cell = &layer[y + row][x + column];
                if (cell.* != 0) return error.RepeatedInk;
                cell.* = alpha;
            }
        }
    }
};

/// Coverage of one rounded box at a pixel center, from distances to the two nearest sides.
/// The opaque inset obscures the outer color inside its contour.
fn box_fraction(horizontal: f32, vertical: f32, radius: f32) f32 {
    if (@min(horizontal, vertical) < 0) return 0;
    if (@max(horizontal, vertical) >= radius) return 1;
    const dx = radius - horizontal;
    const dy = radius - vertical;
    return std.math.clamp(radius + 0.5 - @sqrt(dx * dx + dy * dy), 0, 1);
}

test "gui paint: an opaque inset covers one outer surface at integer and fractional origins" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const boxes = [_]ymui.metrics.Rect{
        .{ .x = 2, .y = 3, .width = 20, .height = 16 },
        .{ .x = 2.25, .y = 3.75, .width = 20.5, .height = 16.5 },
    };
    // Left, top, right, bottom after snapping each edge, not the origin and size.
    const Case = struct { box: usize, density: f32, bounds: [4]f32 };
    const cases = [_]Case{
        .{ .box = 0, .density = 1, .bounds = .{ 2, 3, 22, 19 } },
        .{ .box = 0, .density = 2, .bounds = .{ 4, 6, 44, 38 } },
        .{ .box = 1, .density = 1, .bounds = .{ 2, 4, 23, 20 } },
        .{ .box = 1, .density = 2, .bounds = .{ 5, 8, 46, 41 } },
    };
    for (cases) |case| {
        for ([_]u16{ 1, 2 }) |width| {
            for ([_]f32{ 0, 6 }) |radius| {
                const sides: ymui.command.Sides = .{
                    .left = width,
                    .right = width,
                    .top = width,
                    .bottom = width,
                };
                const box = boxes[case.box];
                const frame: Frame = .{
                    .metrics = .pixels(.{ .width = 48, .height = 48 }, 1),
                    .commands = &.{
                        .{ .box = box, .surface_distance = 1, .kind = .{ .rectangle = .{
                            .color = RED,
                            .radius = radius,
                        } } },
                        .{ .box = box, .surface_distance = 1, .kind = .{ .border = .{
                            .color = StrokeCoverage.STROKE,
                            .width = sides,
                            .radius = radius,
                        } } },
                    },
                    .data = &.{},
                    .text = "",
                };
                var ink: StrokeCoverage = .{ .atlas = &fixture.atlas };
                try paint.paint(&frame, &ink, fixture.resources(), scale_of(case.density), CLEAR);
                const r = radius * case.density;
                const w = @as(f32, @floatFromInt(width)) * case.density;
                const left, const top, const right, const bottom = case.bounds;
                for (0..StrokeCoverage.SIDE) |row| {
                    const y = @as(f32, @floatFromInt(row)) + 0.5;
                    const dy = @min(y - top, bottom - y);
                    for (0..StrokeCoverage.SIDE) |column| {
                        const x = @as(f32, @floatFromInt(column)) + 0.5;
                        const dx = @min(x - left, right - x);
                        const outer = box_fraction(dx, dy, r);
                        const inner = box_fraction(dx - w, dy - w, @max(0, r - w));
                        const base: u8 = @intFromFloat(@round(255 * inner));
                        const edge: u8 = @intFromFloat(@round(255 * outer));
                        try std.testing.expectEqual(base, ink.base[row][column]);
                        try std.testing.expectEqual(edge, ink.edge[row][column]);
                    }
                }
            }
        }
    }
}

test "gui paint: an unpaired border of one width follows the box radius with ring corners" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const even: ymui.command.Sides = .{ .left = 1, .right = 1, .top = 1, .bottom = 1 };
    const commands = [_]Command{.{
        .box = .{ .x = 0, .y = 0, .width = 40, .height = 20 },
        .kind = .{ .border = .{ .color = WHITE, .width = even, .radius = 6 } },
    }};
    const frame: Frame = .{
        .metrics = .pixels(.{ .width = 400, .height = 300 }, 1),
        .commands = &commands,
        .data = &.{},
        .text = "",
    };
    var recorder: Recorder = .init();
    defer recorder.deinit();
    try paint.paint(&frame, &recorder, fixture.resources(), scale_of(2), RED);
    // A radius of 6 at density 2: a 24-pixel ring of a 2-pixel line, its quarters at the
    // corners, and the four straight sides between them.
    try std.testing.expectEqualStrings(
        \\upload 0,0 24x24
        \\image 0,0 12x12 <- 0,0 #ffffffff
        \\image 68,0 12x12 <- 12,0 #ffffffff
        \\image 0,28 12x12 <- 0,12 #ffffffff
        \\image 68,28 12x12 <- 12,12 #ffffffff
        \\fill 12,0 56x2 #ffffffff
        \\fill 12,38 56x2 #ffffffff
        \\fill 0,12 2x16 #ffffffff
        \\fill 78,12 2x16 #ffffffff
        \\
    , recorder.written());
    // The ring: clear at the far corner and inside the line, near full on the line.
    const pixels = fixture.atlas.pixels;
    try std.testing.expectEqual(0, pixels[0]);
    try std.testing.expectEqual(0, pixels[11 * font.ATLAS_SIDE + 11]);
    try std.testing.expect(pixels[11 * font.ATLAS_SIDE + 0] > 240);
    try std.testing.expect(pixels[0 * font.ATLAS_SIDE + 11] > 240);
}

test "gui paint: unpaired borders of mixed widths or no radius use disjoint square strips" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const even: ymui.command.Sides = .{ .left = 1, .right = 1, .top = 1, .bottom = 1 };
    const commands = [_]Command{
        .{
            .box = .{ .x = 0, .y = 0, .width = 40, .height = 20 },
            .kind = .{ .border = .{ .color = WHITE, .width = even } },
        },
        // Sides of more than one width keep square corners.
        .{
            .box = .{ .x = 0, .y = 0, .width = 10, .height = 10 },
            .kind = .{
                .border = .{ .color = WHITE, .width = .{ .top = 2, .left = 1 }, .radius = 6 },
            },
        },
    };
    const frame: Frame = .{
        .metrics = .pixels(.{ .width = 400, .height = 300 }, 1),
        .commands = &commands,
        .data = &.{},
        .text = "",
    };
    var recorder: Recorder = .init();
    defer recorder.deinit();
    try paint.paint(&frame, &recorder, fixture.resources(), scale_of(2), RED);
    try std.testing.expectEqualStrings(
        \\fill 0,0 80x2 #ffffffff
        \\fill 0,38 80x2 #ffffffff
        \\fill 0,2 2x36 #ffffffff
        \\fill 78,2 2x36 #ffffffff
        \\fill 0,0 20x4 #ffffffff
        \\fill 0,4 2x16 #ffffffff
        \\
    , recorder.written());
    try std.testing.expectEqual(0, recorder.image_count);
}

test "gui paint: snapped capsule quarters fit odd and even short sides" {
    var f: Fixture = try .init();
    defer f.deinit();
    for ([_]f32{ 2.5, 2.75 }, [_]i32{ 2, 3 }) |height, radius| {
        const box: ymui.metrics.Rect = .{ .x = 1, .y = 0.125, .width = 12, .height = height };
        const frame: Frame = .{
            .metrics = .pixels(.{ .width = 24, .height = 12 }, 1),
            .commands = &.{.{
                .box = box,
                .kind = .{ .rectangle = .{ .color = RED, .radius = 100 } },
            }},
            .data = &.{},
            .text = "",
        };
        var r: Recorder = .init();
        defer r.deinit();
        try paint.paint(&frame, &r, f.resources(), scale_of(2), CLEAR);
        try std.testing.expectEqual(4, r.targets.items.len);
        for (r.targets.items) |quarter| {
            try std.testing.expectEqual(radius, quarter.width);
            try std.testing.expectEqual(radius, quarter.height);
        }
    }
}

test "gui paint: a field hairline insets its fill by one device pixel" {
    const box: ymui.metrics.Rect = .{ .x = 1.25, .y = 1.25, .width = 20, .height = 16 };
    const id: ymui.command.DataIndex = @fromBackingInt(0);
    const frame: Frame = .{
        .metrics = .pixels(.{ .width = 80, .height = 64 }, 1),
        .data = &.{.{ .border = .hairline }},
        .text = "",
        .commands = &.{
            .{
                .box = box,
                .data = id,
                .surface_distance = 1,
                .kind = .{ .rectangle = .{ .color = RED } },
            },
            .{ .box = box, .data = id, .surface_distance = 1, .kind = .{ .border = .{
                .color = WHITE,
                .width = .{ .left = 1, .right = 1, .top = 1, .bottom = 1 },
            } } },
            .{
                .box = box,
                .data = id,
                .kind = .{ .border = .{ .color = RED, .width = .{ .left = 1 } } },
            },
        },
    };
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    var r: Recorder = .init();
    defer r.deinit();
    try paint.paint(&frame, &r, fixture.resources(), scale_of(2), CLEAR);
    try std.testing.expectEqualStrings("fill 3,3 40x32 #ffffffff\n" ++
        "fill 4,4 38x30 #ff0000ff\nfill 3,3 1x32 #ff0000ff\n", r.written());
}

test "gui paint: a prefix never cuts a codepoint and stops at a NUL" {
    try std.testing.expectEqualStrings("ab", paint.utf8_prefix("abé", 3));
    try std.testing.expectEqualStrings("abé", paint.utf8_prefix("abé", 4));
    try std.testing.expectEqualStrings("a", paint.utf8_prefix("a\x00b", 8));
    try std.testing.expectEqualStrings("", paint.utf8_prefix("€", 2));
}

test "gui paint: a drawn missing-glyph box counts when the resources take the count" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    // U+1F600 has no face: one box; the letters count nothing.
    const text = "a\u{1f600}b";
    const commands = [_]Command{
        .{
            .box = .{ .x = 3, .y = 5, .width = 300, .height = 24 },
            .data = @fromBackingInt(0),
            .kind = .{
                .text = .{ .text = .{ .start = 0, .len = @intCast(text.len) }, .color = WHITE },
            },
        },
    };
    const data = [_]ymui.command.UserData{.{ .role = .ui }};
    const frame: Frame = .{
        .metrics = .pixels(.{ .width = 400, .height = 300 }, 1),
        .commands = &commands,
        .data = &data,
        .text = text,
    };
    var recorder: Recorder = .init();
    defer recorder.deinit();
    var boxes: u32 = 0;
    var resources = fixture.resources();
    resources.notdef_drawn = &boxes;
    try paint.paint(&frame, &recorder, resources, scale_of(1), RED);
    try std.testing.expectEqual(1, boxes);
    // Without the count the paint is the same and counts nothing.
    try paint.paint(&frame, &recorder, fixture.resources(), scale_of(1), RED);
    try std.testing.expectEqual(1, boxes);
}

// no reference test: the reference app has no element API
// (git grep -n "fn div" a0301b53d -- src: 0 hits)
test "gui paint: placed run cache hits across color changes and evicts after one unused frame" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    var cache: paint.PlacedRunCache = try .init(gpa);
    defer cache.deinit(gpa);

    const text = "Hover label 42";
    const sized = fixture.fonts.label_font(.{ .role = .ui }, 1, 2);

    // Frame 0: miss, then hit in current frame.
    const first = cache.get_or_shape(&fixture.fonts, sized, text).?;
    try std.testing.expectEqual(.miss, first.outcome);
    const second = cache.get_or_shape(&fixture.fonts, sized, text).?;
    try std.testing.expectEqual(.hit_current, second.outcome);
    cache.finish_frame();

    // Frame 1: promoted from previous frame.
    const third = cache.get_or_shape(&fixture.fonts, sized, text).?;
    try std.testing.expectEqual(.hit_previous, third.outcome);
    cache.finish_frame();

    // Frame 2: still present because frame 1 promoted it.
    const fourth = cache.get_or_shape(&fixture.fonts, sized, text).?;
    try std.testing.expectEqual(.hit_previous, fourth.outcome);
    cache.finish_frame();

    // Frame 3: unused; finish_frame drops it from previous.
    cache.finish_frame();

    // Frame 4: evicted -> miss again.
    const fifth = cache.get_or_shape(&fixture.fonts, sized, text).?;
    try std.testing.expectEqual(.miss, fifth.outcome);
}

// no reference test: the reference app has no element API
// (git grep -n "fn div" a0301b53d -- src: 0 hits)
test "gui paint: placed run cache matches uncached across colors, clips and bypass" {
    var fixture_uncached: Fixture = try .init();
    defer fixture_uncached.deinit();
    var fixture_cached: Fixture = try .init();
    defer fixture_cached.deinit();
    var cache: paint.PlacedRunCache = try .init(gpa);
    defer cache.deinit(gpa);

    const short_text = "Skills (0) AV Wi";
    const long_len = paint.PlacedRunCache.RUN_BYTES_MAX + 12;
    var full_buf: [short_text.len + 1 + long_len]u8 = undefined;
    @memcpy(full_buf[0..short_text.len], short_text);
    full_buf[short_text.len] = 0;
    @memset(full_buf[short_text.len + 1 ..], 'x');
    const full_text: []const u8 = &full_buf;
    const short_len = short_text.len;
    const long_start = short_len + 1;
    var commands = [_]Command{
        .{
            .box = .{ .x = 0, .y = 0, .width = 80, .height = 200 },
            .kind = .{ .scissor_start = .{ .horizontal = true, .vertical = true } },
        },
        .{
            .box = .{ .x = 4, .y = 8, .width = 120, .height = 22 },
            .data = @fromBackingInt(0),
            .kind = .{ .text = .{
                .text = .{ .start = 0, .len = short_len },
                .color = WHITE,
            } },
        },
        .{
            .box = .{ .x = 4, .y = 40, .width = 120, .height = 22 },
            .data = @fromBackingInt(1),
            .kind = .{ .text = .{
                .text = .{ .start = long_start, .len = long_len },
                .color = WHITE,
            } },
        },
        .{ .box = .{}, .kind = .scissor_end },
    };
    const data = [_]ymui.command.UserData{ .{ .role = .ui }, .{ .role = .mono } };
    const colors = [_]Rgba{ WHITE, RED, .{ .r = 40, .g = 200, .b = 120, .a = 255 } };
    for (colors) |color| {
        commands[1].kind.text.color = color;
        commands[2].kind.text.color = color;
        const frame: Frame = .{
            .metrics = .pixels(.{ .width = 400, .height = 300 }, 1),
            .commands = &commands,
            .data = &data,
            .text = full_text,
        };
        var rec_uncached: Recorder = .init();
        defer rec_uncached.deinit();
        var rec_cached: Recorder = .init();
        defer rec_cached.deinit();
        var res_cached = fixture_cached.resources();
        res_cached.placed_runs = &cache;
        try paint.paint(&frame, &rec_uncached, fixture_uncached.resources(), scale_of(2), RED);
        try paint.paint(&frame, &rec_cached, res_cached, scale_of(2), RED);
        cache.finish_frame();
        try std.testing.expectEqualStrings(rec_uncached.written(), rec_cached.written());
    }
}

const GpuProbe = struct {
    const gpu_shapes = @import("gpu_shapes.zig");
    const FadeEvent = struct {
        kind: enum { start, end, reset },
        region: PixelRect = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
        alpha: u8 = 0,
    };

    active: bool,
    fills: u32 = 0,
    images: u32 = 0,
    shadows: u32 = 0,
    cmds: std.ArrayList(gpu_shapes.Cmd) = .empty,
    fades: std.ArrayList(FadeEvent) = .empty,

    pub const Error = error{OutOfMemory};

    fn deinit(b: *GpuProbe) void {
        b.cmds.deinit(gpa);
        b.fades.deinit(gpa);
    }

    pub fn gpu_active(b: *const GpuProbe) bool {
        return b.active;
    }

    pub fn gpu_shape(b: *GpuProbe, cmd: gpu_shapes.Cmd, _: PixelRect) Error!void {
        try b.cmds.append(gpa, cmd);
    }

    pub fn fill(b: *GpuProbe, _: PixelRect, _: Rgba) Error!void {
        b.fills += 1;
    }

    pub fn clip(_: *GpuProbe, _: ?PixelRect) Error!void {}
    pub fn flush(_: *GpuProbe) Error!void {}
    pub fn upload(_: *GpuProbe, _: *const font.Atlas, _: font.Area) Error!void {}

    pub fn image(b: *GpuProbe, _: font.Area, _: PixelRect, _: Rgba) Error!void {
        b.images += 1;
    }

    pub fn shadow(
        b: *GpuProbe,
        _: @import("toast_shadow.zig").Shape,
        _: PixelRect,
        _: Rgba,
    ) Error!void {
        b.shadows += 1;
    }

    pub fn fade_start(b: *GpuProbe, region: PixelRect, alpha: u8) Error!void {
        try b.fades.append(gpa, .{ .kind = .start, .region = region, .alpha = alpha });
    }

    pub fn fade_end(b: *GpuProbe) Error!void {
        try b.fades.append(gpa, .{ .kind = .end });
    }

    pub fn fade_reset(b: *GpuProbe) Error!void {
        try b.fades.append(gpa, .{ .kind = .reset });
    }
};

test "gui paint: GPU SDF routing vs software fallback for rects, borders, shadows, and fades" {
    const gpu_shapes = @import("gpu_shapes.zig");
    const blue: Rgba = .{ .r = 20, .g = 80, .b = 220, .a = 200 };
    const border_rgba: Rgba = .{ .r = 255, .g = 255, .b = 255, .a = 90 };
    const shadow_rgba: Rgba = .{ .r = 0, .g = 0, .b = 0, .a = 80 };

    const commands = [_]Command{
        // Rounded fill only.
        .{
            .box = .{ .x = 10, .y = 10, .width = 80, .height = 30 },
            .kind = .{ .rectangle = .{ .color = blue, .radius = 8, .square_bottom = true } },
        },
        // Paired bordered rounded rect (surface_distance = 1): single GPU quad, no double-blend.
        .{
            .box = .{ .x = 10, .y = 50, .width = 100, .height = 40 },
            .surface_distance = 1,
            .kind = .{ .rectangle = .{ .color = blue, .radius = 10 } },
        },
        .{
            .box = .{ .x = 10, .y = 50, .width = 100, .height = 40 },
            .surface_distance = 1,
            .kind = .{ .border = .{
                .color = border_rgba,
                .width = .{ .left = 1, .right = 1, .top = 1, .bottom = 1 },
                .radius = 10,
            } },
        },
        // Unpaired dashed rounded border.
        .{
            .box = .{ .x = 10, .y = 100, .width = 80, .height = 30 },
            .kind = .{ .border = .{
                .color = border_rgba,
                .width = .{ .left = 1, .right = 1, .top = 1, .bottom = 1 },
                .radius = 6,
                .dash = .{ .on = 4, .off = 2 },
            } },
        },
        // Popup shadow on a menu/popover layer (non-toast z): GPU Gaussian SDF shadow!
        .{
            .box = .{ .x = 20, .y = 140, .width = 120, .height = 50 },
            .z = ymui.layer.Layer.menu.z(),
            .kind = .{ .custom = .{ .popup_shadow = .{
                .color = shadow_rgba,
                .radius = 8,
                .blur = 6,
                .offset_y = 3,
            } } },
        },
        // Toast shadow: GPU Gaussian SDF shadow when active, ShadowPainter when software.
        .{
            .box = .{ .x = 20, .y = 200, .width = 120, .height = 36 },
            .z = ymui.layer.Layer.toast.z(),
            .kind = .{ .custom = .{ .popup_shadow = .{
                .color = shadow_rgba,
                .radius = 8,
                .blur = 4,
                .offset_y = 2,
            } } },
        },
        // Group opacity fade layer.
        .{
            .box = .{ .x = 5, .y = 5, .width = 50, .height = 40 },
            .kind = .{ .overlay_start = .{ .color = .{ .r = 255, .g = 255, .b = 255, .a = 128 } } },
        },
        .{
            .box = .{ .x = 10, .y = 10, .width = 20, .height = 20 },
            .kind = .{ .rectangle = .{ .color = RED } },
        },
        .{ .box = .{}, .kind = .overlay_end },
    };

    const frame: Frame = .{
        .metrics = .pixels(.{ .width = 400, .height = 300 }, 1),
        .commands = &commands,
        .data = &.{},
        .text = "",
    };

    var fixture: Fixture = try .init();
    defer fixture.deinit();

    // GPU active path: single-quad SDF commands for rounded rects, borders, and ALL shadows.
    var gpu_probe: GpuProbe = .{ .active = true };
    defer gpu_probe.deinit();
    try paint.paint(&frame, &gpu_probe, fixture.resources(), scale_of(2), RED);
    try std.testing.expectEqual(@as(usize, 5), gpu_probe.cmds.items.len);
    try std.testing.expectEqual(@as(u32, 0), gpu_probe.images);
    try std.testing.expectEqual(@as(u32, 0), gpu_probe.shadows);
    // 1 square rect inside overlay_start used plain fill.
    try std.testing.expectEqual(@as(u32, 1), gpu_probe.fills);

    // Verify rounded rect with square_bottom.
    try std.testing.expectEqual([4]u8{ 16, 16, 0, 0 }, gpu_probe.cmds.items[0].radii);
    try std.testing.expectEqual(gpu_shapes.FillKind.solid, gpu_probe.cmds.items[0].fill);
    // Verify paired bordered rounded rect has both fill and inside stroke in one command.
    try std.testing.expectEqual(gpu_shapes.FillKind.solid, gpu_probe.cmds.items[1].fill);
    try std.testing.expectEqual(@as(f32, 2), gpu_probe.cmds.items[1].stroke);
    try std.testing.expectEqual(
        gpu_shapes.StrokePlace.inside,
        gpu_probe.cmds.items[1].flags.stroke_place,
    );
    // Verify dashed border.
    try std.testing.expect(gpu_probe.cmds.items[2].flags.dashed);
    try std.testing.expectEqual(@as(f32, 8), gpu_probe.cmds.items[2].param);
    try std.testing.expectEqual(@as(f32, 4), gpu_probe.cmds.items[2].ext[0]);
    // Verify both popup AND toast shadows emitted analytic OP_SHADOW commands.
    try std.testing.expectEqual(gpu_shapes.Op.shadow, gpu_probe.cmds.items[3].op);
    try std.testing.expectEqual(@as(f32, 12), gpu_probe.cmds.items[3].blur);
    try std.testing.expectEqual(gpu_shapes.Op.shadow, gpu_probe.cmds.items[4].op);
    try std.testing.expectEqual(@as(f32, 8), gpu_probe.cmds.items[4].blur);

    // Verify fade_start / fade_end / fade_reset calls.
    try std.testing.expectEqual(@as(usize, 3), gpu_probe.fades.items.len);
    try std.testing.expectEqual(@as(u8, 128), gpu_probe.fades.items[0].alpha);
    try std.testing.expectEqual(
        PixelRect{ .x = 10, .y = 10, .width = 100, .height = 80 },
        gpu_probe.fades.items[0].region,
    );

    // Software fallback path: zero GPU commands, uses atlas corners, bands, and ShadowPainter.
    var sw_probe: GpuProbe = .{ .active = false };
    defer sw_probe.deinit();
    try paint.paint(&frame, &sw_probe, fixture.resources(), scale_of(2), RED);
    try std.testing.expectEqual(@as(usize, 0), sw_probe.cmds.items.len);
    try std.testing.expect(sw_probe.images > 0);
    try std.testing.expect(sw_probe.fills > 1);
    try std.testing.expectEqual(@as(u32, 1), sw_probe.shadows);
}

test "gui paint: GPU linear/radial gradients and SDF shape conversion with fallback" {
    const gpu_shapes = @import("gpu_shapes.zig");
    var fixture: Fixture = try .init();
    defer fixture.deinit();

    var gpu_probe: GpuProbe = .{ .active = true };
    defer gpu_probe.deinit();
    var p: paint.Painter(GpuProbe) = .{
        .backend = &gpu_probe,
        .resources = fixture.resources(),
        .scale = scale_of(2),
    };
    const box: ymui.metrics.Rect = .{ .x = 10, .y = 20, .width = 100, .height = 40 };
    try p.fill_linear(box, 6, RED, WHITE, .{ .x = 10, .y = 20 }, .{ .x = 110, .y = 60 });
    try p.fill_radial(box, 6, RED, WHITE, .{ .x = 60, .y = 40 }, 30);
    try std.testing.expectEqual(@as(usize, 2), gpu_probe.cmds.items.len);
    try std.testing.expectEqual(gpu_shapes.FillKind.linear, gpu_probe.cmds.items[0].fill);
    try std.testing.expectEqual(gpu_shapes.FillKind.radial, gpu_probe.cmds.items[1].fill);

    // Software fallback turns gradients into solid rounded fills.
    var sw_probe: GpuProbe = .{ .active = false };
    defer sw_probe.deinit();
    var p_sw: paint.Painter(GpuProbe) = .{
        .backend = &sw_probe,
        .resources = fixture.resources(),
        .scale = scale_of(2),
    };
    try p_sw.fill_linear(box, 6, RED, WHITE, .{ .x = 10, .y = 20 }, .{ .x = 110, .y = 60 });
    try std.testing.expectEqual(@as(usize, 0), sw_probe.cmds.items.len);
    try std.testing.expect(sw_probe.images > 0 or sw_probe.fills > 0);

    // SDF shape conversions: line -> capsule, 3-point polygon -> triangle, polyline -> null.
    const origin: ymui.metrics.Point = .{ .x = 10, .y = 20 };
    const line_pts = [_]ymui.metrics.Point{ .{ .x = 0, .y = 0 }, .{ .x = 20, .y = 10 } };
    const line_cmd = paint.try_gpu_shape(origin, .{
        .kind = .line,
        .points = .empty,
        .paint = .{ .width = 3 },
        .fill = .{},
        .stroke = RED,
    }, &line_pts, 2).?;
    try std.testing.expectEqual(gpu_shapes.ShapeKind.capsule, line_cmd.shape);
    try std.testing.expectEqual(@as(f32, 3), line_cmd.param);

    const tri_pts = [_]ymui.metrics.Point{
        .{ .x = 0, .y = 0 },
        .{ .x = 10, .y = 0 },
        .{ .x = 5, .y = 10 },
    };
    const tri_cmd = paint.try_gpu_shape(origin, .{
        .kind = .polygon,
        .points = .empty,
        .paint = .{ .width = 1 },
        .fill = RED,
        .stroke = WHITE,
    }, &tri_pts, 1).?;
    try std.testing.expectEqual(gpu_shapes.ShapeKind.triangle, tri_cmd.shape);

    // Dashed curves return null so they use the CPU rasterizer.
    try std.testing.expectEqual(@as(?gpu_shapes.Cmd, null), paint.try_gpu_shape(origin, .{
        .kind = .line,
        .points = .empty,
        .paint = .{ .width = 2, .dash = .{ .on = 4, .off = 4 } },
        .fill = .{},
        .stroke = RED,
    }, &line_pts, 1));
}
test "gui paint: GPU batch flushes cleanly across frame_scissor and scissor boundaries" {
    const gpu_shapes = @import("gpu_shapes.zig");
    const BatchProbe = struct {
        const Self = @This();
        pub const Error = error{OutOfMemory};
        const Event = enum { batch, clip, frame_scissor };

        events: std.ArrayList(Event) = .empty,
        batch_sizes: std.ArrayList(usize) = .empty,

        fn deinit(b: *Self) void {
            b.events.deinit(gpa);
            b.batch_sizes.deinit(gpa);
        }

        pub fn gpu_active(_: *const Self) bool {
            return true;
        }

        pub fn gpu_shape(_: *Self, _: gpu_shapes.Cmd, _: PixelRect) Error!void {
            unreachable;
        }

        pub fn gpu_shape_batch(
            b: *Self,
            cmds: []const gpu_shapes.Cmd,
            _: []const PixelRect,
        ) Error!void {
            try b.events.append(gpa, .batch);
            try b.batch_sizes.append(gpa, cmds.len);
        }

        pub fn frame_scissor(b: *Self) void {
            b.events.append(gpa, .frame_scissor) catch unreachable;
        }

        pub fn fill(_: *Self, _: PixelRect, _: Rgba) Error!void {}
        pub fn clip(b: *Self, _: ?PixelRect) Error!void {
            try b.events.append(gpa, .clip);
        }
        pub fn flush(_: *Self) Error!void {}
        pub fn upload(_: *Self, _: *const font.Atlas, _: font.Area) Error!void {}
        pub fn image(_: *Self, _: font.Area, _: PixelRect, _: Rgba) Error!void {}
    };

    const NoHookBatchProbe = struct {
        const Self = @This();
        pub const Error = error{OutOfMemory};

        batches: usize = 0,
        shapes: usize = 0,
        clips: usize = 0,

        pub fn gpu_active(_: *const Self) bool {
            return true;
        }

        pub fn gpu_shape(_: *Self, _: gpu_shapes.Cmd, _: PixelRect) Error!void {
            unreachable;
        }

        pub fn gpu_shape_batch(
            b: *Self,
            cmds: []const gpu_shapes.Cmd,
            _: []const PixelRect,
        ) Error!void {
            b.batches += 1;
            b.shapes += cmds.len;
        }

        pub fn fill(_: *Self, _: PixelRect, _: Rgba) Error!void {}
        pub fn clip(b: *Self, _: ?PixelRect) Error!void {
            b.clips += 1;
        }
        pub fn flush(_: *Self) Error!void {}
        pub fn upload(_: *Self, _: *const font.Atlas, _: font.Area) Error!void {}
        pub fn image(_: *Self, _: font.Area, _: PixelRect, _: Rgba) Error!void {}
    };

    var fixture: Fixture = try .init();
    defer fixture.deinit();

    const blue: Rgba = .{ .r = 20, .g = 80, .b = 220, .a = 200 };
    const commands = [_]Command{
        .{
            .box = .{ .x = 10, .y = 10, .width = 80, .height = 30 },
            .kind = .{ .rectangle = .{ .color = blue, .radius = 8 } },
        },
        .{
            .box = .{ .x = 0, .y = 0, .width = 200, .height = 200 },
            .kind = .{ .scissor_start = .{ .horizontal = true, .vertical = true } },
        },
        .{
            .box = .{ .x = 20, .y = 50, .width = 80, .height = 30 },
            .kind = .{ .rectangle = .{ .color = RED, .radius = 8 } },
        },
        .{
            .box = .{ .x = 0, .y = 0, .width = 200, .height = 200 },
            .kind = .scissor_end,
        },
    };
    const frame: Frame = .{
        .metrics = .pixels(.{ .width = 400, .height = 300 }, 1),
        .commands = &commands,
        .data = &.{},
        .text = "",
    };

    var hook_probe: BatchProbe = .{};
    defer hook_probe.deinit();
    try paint.paint(&frame, &hook_probe, fixture.resources(), scale_of(2), RED);
    try std.testing.expectEqualSlices(BatchProbe.Event, &.{
        .batch,
        .frame_scissor,
        .clip,
        .batch,
        .frame_scissor,
        .clip,
    }, hook_probe.events.items);
    try std.testing.expectEqualSlices(usize, &.{ 1, 1 }, hook_probe.batch_sizes.items);

    var no_hook_probe: NoHookBatchProbe = .{};
    try paint.paint(&frame, &no_hook_probe, fixture.resources(), scale_of(2), RED);
    try std.testing.expectEqual(@as(usize, 2), no_hook_probe.batches);
    try std.testing.expectEqual(@as(usize, 2), no_hook_probe.shapes);
    try std.testing.expectEqual(@as(usize, 2), no_hook_probe.clips);
}
