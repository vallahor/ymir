const std = @import("std");
const ymui = @import("ymui");
const paint = @import("paint.zig");
const png = @import("png.zig");
const font = @import("font.zig");
const ImageStore = @import("image_store.zig");
const gpa = std.testing.allocator;
const RED: [4]u8 = .{ 255, 0, 0, 255 };
const GREEN: [4]u8 = .{ 0, 255, 0, 255 };
const BLUE: [4]u8 = .{ 0, 0, 255, 255 };
const EMPTY: [4]u8 = @splat(0);

fn sample_png() (std.Io.Writer.Error || error{OutOfMemory})!std.Io.Writer.Allocating {
    var pixels = RED ++ GREEN ++ BLUE;
    var output: std.Io.Writer.Allocating = .init(gpa);
    errdefer output.deinit();
    try png.encode(gpa, .{ .width = 3, .height = 1, .pixels = &pixels }, &output.writer);
    return output;
}

const Pixels = struct {
    const Rgba = ymui.command.Rgba;
    const Rect = paint.PixelRect;
    const VIEW: Rect = .{ .x = 0, .y = 0, .width = 4, .height = 1 };
    pub const Error = error{};
    clip_rect: Rect = VIEW,
    row: [4][4]u8 = @splat(EMPTY),

    pub fn clip(target: *Pixels, rect: ?Rect) Error!void {
        target.clip_rect = if (rect) |part| VIEW.intersect(part) else VIEW;
    }
    pub fn fill(target: *Pixels, rect: Rect, color: Rgba) Error!void {
        const visible = target.clip_rect.intersect(rect);
        for (0..target.row.len) |x| {
            if (inside(visible, x)) target.row[x] = .{ color.r, color.g, color.b, color.a };
        }
    }
    pub fn flush(_: *Pixels) Error!void {}
    pub fn upload(_: *Pixels, _: *const font.Atlas, _: font.Area) Error!void {}
    pub fn image(_: *Pixels, _: font.Area, _: Rect, _: Rgba) Error!void {}

    pub fn draw_source(
        target: *Pixels,
        images: paint.Images,
        id: ImageStore.ImageId,
        uv: ymui.metrics.Rect,
        rect: Rect,
    ) Error!bool {
        const source = images.store.resolve(images.gpa, id) orelse return false;
        const crop = paint.source_rect(source.dimensions, uv) orelse return false;
        const visible = target.clip_rect.intersect(rect);
        for (0..target.row.len) |x| {
            if (!inside(visible, x)) continue;
            const offset: f32 = @floatFromInt(@as(i32, @intCast(x)) - rect.x);
            const width: f32 = @floatFromInt(rect.width);
            const column: usize = @intFromFloat(crop.x + (offset + 0.5) * crop.width / width);
            target.row[x] = source.texture.rgba[column * 4 ..][0..4].*;
        }
        return true;
    }

    fn inside(rect: Rect, x: usize) bool {
        return rect.height == 1 and x >= rect.x and x < rect.x + rect.width;
    }
};

const Screen = struct {
    image: ymui.command.Image,

    pub fn run(screen: Screen, ctx: *ymui.Context) ymui.context.Error!void {
        _ = try ymui.element.box_begin(ctx, @src(), .{
            .width = .{ .fixed = 3 },
            .height = .{ .fixed = 1 },
            .clip_x = true,
            .clip_y = true,
        });
        defer ctx.close();
        const box = ymui.element.box_declaration(ctx, .{
            .width = .{ .fixed = 4 },
            .height = .{ .fixed = 1 },
        });
        try ctx.open(try ctx.make_id(@src(), .none), box, .{ .image = screen.image });
        ctx.close();
    }
};

test "gui image_store: paint a registered PNG crop through the Clay clip" {
    var encoded = try sample_png();
    defer encoded.deinit();
    var store: ImageStore = .init(.{});
    defer store.deinit(gpa);
    const source = try store.register(gpa, encoded.written());

    const ctx = try ymui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    const logical: ymui.metrics.Size = .{ .width = 4, .height = 1 };
    var testing: ymui.testing.Testing = .init(gpa, .pixels(logical, 1));
    defer testing.deinit();
    const image: ymui.command.Image = .{
        .source = source,
        .uv = .{ .x = 1.0 / 3.0, .width = 2.0 / 3.0, .height = 1 },
    };
    const frame = try ymui.renderer.run_frame(ctx, &testing, Screen{ .image = image });
    var count: u32 = 0;
    for (frame.commands) |item| {
        if (item.kind != .image) continue;
        count += 1;
        try std.testing.expectEqual(image, item.kind.image);
    }
    try std.testing.expectEqual(1, count);

    var target: Pixels = .{};
    try paint.paint(&frame, &target, .{
        .fonts = undefined,
        .atlas = undefined,
        .images = .{ .store = &store, .gpa = gpa },
    }, .{ .logical = logical }, .{});
    try std.testing.expectEqual([4][4]u8{ GREEN, GREEN, BLUE, EMPTY }, target.row);
}
