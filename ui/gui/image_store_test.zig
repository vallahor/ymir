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
        const source = images.store.resolve(id) orelse return false;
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
        try ctx.open(try ctx.make_id(@src(), .none), box, .{
            .image = .{ .payload = screen.image },
        });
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

// One grayscale pixel, with a zero DC difference and no AC coefficients.
const JPEG = "\xff\xd8\xff\xdb\x00\x43\x00" ++
    @as([64]u8, @splat(1)) ++
    "\xff\xc0\x00\x0b\x08\x00\x01\x00\x01\x01\x01\x11\x00" ++
    "\xff\xc4\x00\x26\x00\x01" ++ @as([16]u8, @splat(0)) ++
    "\x10\x01" ++ @as([16]u8, @splat(0)) ++
    "\xff\xda\x00\x08\x01\x01\x00\x00\x3f\x00\x3f\xff\xd9";

test "gui image_store: JPEG decodes to opaque RGBA" {
    var store: ImageStore = .init(.{});
    defer store.deinit(gpa);
    const id = try store.register(gpa, JPEG);
    const view = store.resolve(id).?;
    try std.testing.expectEqual(ImageStore.Dimensions{ .width = 1, .height = 1 }, view.dimensions);
    try std.testing.expectEqualSlices(u8, &.{ 128, 128, 128, 255 }, view.texture.rgba);
}

test "gui image_store: Retina screenshot has drawable pixels" {
    var store: ImageStore = .init(.{});
    defer store.deinit(gpa);
    const id = try store.register(gpa, @embedFile("testdata/retina.png"));
    const view = store.resolve(id) orelse return error.ImageUnavailable;
    try std.testing.expectEqual(5120, view.dimensions.width);
    try std.testing.expectEqual(3200, view.dimensions.height);
    try std.testing.expectEqual(5120 * 3200 * 4, view.texture.rgba.len);
}

const NativeProbe = struct {
    destroyed: bool = false,

    fn destroy(handle: *anyopaque) void {
        const probe: *NativeProbe = @ptrCast(@alignCast(handle));
        std.debug.assert(!probe.destroyed);
        probe.destroyed = true;
    }
};

test "gui image_store: a cache hit refreshes the least recently used texture order" {
    // Two 12-byte textures fit. Touch the first so the second must be evicted.
    var encoded = try sample_png();
    defer encoded.deinit();
    var first: NativeProbe = .{};
    var second: NativeProbe = .{};
    var store: ImageStore = .init(.{ .texture_bytes_max = 24 });
    defer store.deinit(gpa);
    const a = try store.register(gpa, encoded.written());
    const b = try store.register(gpa, encoded.written());
    store.promote(gpa, a, .{ .handle = &first, .destroy = NativeProbe.destroy });
    store.promote(gpa, b, .{ .handle = &second, .destroy = NativeProbe.destroy });
    const hit = store.resolve(a).?.texture;
    try std.testing.expectEqual(@as(*anyopaque, &first), hit.native.handle);
    _ = try store.register(gpa, encoded.written());
    try std.testing.expectEqual(24, store.texture_bytes);
    try std.testing.expect(!first.destroyed);
    try std.testing.expect(second.destroyed);
    try std.testing.expect(store.info(b).? == .ready);
    try std.testing.expectEqual(null, store.resolve(b));
    try std.testing.expect(store.wanted.isSet(@backingInt(b)));
    store.adopt(gpa, b, try ImageStore.decode(store.limits, gpa, store.encoded_of(b)));
    const reloaded = store.resolve(b).?.texture.rgba;
    try std.testing.expectEqualSlices(u8, &(RED ++ GREEN ++ BLUE), reloaded);
    try std.testing.expect(first.destroyed);
    try std.testing.expectEqual(24, store.texture_bytes);
}

test "gui image_store: a texture no draw used for TEXTURE_IDLE_FRAMES frames is freed" {
    var encoded = try sample_png();
    defer encoded.deinit();
    var probe: NativeProbe = .{};
    var store: ImageStore = .init(.{});
    defer store.deinit(gpa);
    const idle = try store.register(gpa, encoded.written());
    const drawn = try store.register(gpa, encoded.written());
    store.promote(gpa, idle, .{ .handle = &probe, .destroy = NativeProbe.destroy });
    for (0..ImageStore.TEXTURE_IDLE_FRAMES) |_| {
        store.begin_frame(gpa);
        _ = store.resolve(drawn).?;
    }
    try std.testing.expect(!probe.destroyed);
    try std.testing.expectEqual(24, store.texture_bytes);
    store.begin_frame(gpa);
    try std.testing.expect(probe.destroyed);
    try std.testing.expectEqual(12, store.texture_bytes);
    // The id stays: the next draw does not decode the kept encoded bytes on its thread. It
    // marks the id, and a decode made elsewhere becomes the texture again.
    try std.testing.expectEqual(null, store.resolve(idle));
    try std.testing.expectEqual(12, store.texture_bytes);
    try std.testing.expect(store.wanted.isSet(@backingInt(idle)));
    store.adopt(gpa, idle, try ImageStore.decode(store.limits, gpa, store.encoded_of(idle)));
    try std.testing.expect(!store.wanted.isSet(@backingInt(idle)));
    const again = store.resolve(idle).?.texture.rgba;
    try std.testing.expectEqualSlices(u8, &(RED ++ GREEN ++ BLUE), again);
    try std.testing.expectEqual(24, store.texture_bytes);
}

test "gui image_store: a corrupt PNG is a persistent failed id" {
    var store: ImageStore = .init(.{});
    defer store.deinit(gpa);
    const id = try store.register(gpa, "\x89PNG\r\n\x1a\ntruncated");
    try std.testing.expectEqual(.decode, store.info(id).?.failed);
    try std.testing.expectEqual(null, store.resolve(id));
    try std.testing.expectEqual(.decode, store.info(id).?.failed);
    try std.testing.expectEqual(0, store.texture_bytes);
}

test "gui image_store: bound the dimensions and encoded and decoded bytes" {
    var encoded = try sample_png();
    defer encoded.deinit();
    const Cases = struct { limits: ImageStore.Limits, failure: ImageStore.Failure };
    const cases = [_]Cases{
        .{ .limits = .{ .width_max = 2 }, .failure = .dimension_limit },
        .{ .limits = .{ .height_max = 0 }, .failure = .dimension_limit },
        .{ .limits = .{ .encoded_bytes_max = 8 }, .failure = .encoded_limit },
        .{ .limits = .{ .decoded_bytes_max = 11 }, .failure = .decoded_limit },
        .{ .limits = .{ .texture_bytes_max = 11 }, .failure = .decoded_limit },
    };
    for (cases) |case| {
        var store: ImageStore = .init(case.limits);
        defer store.deinit(gpa);
        const id = try store.register(gpa, encoded.written());
        try std.testing.expectEqual(case.failure, store.info(id).?.failed);
        try std.testing.expectEqual(null, store.resolve(id));
        try std.testing.expectEqual(0, store.texture_bytes);
    }
    var store: ImageStore = .init(.{ .registered_bytes_max = 8 });
    defer store.deinit(gpa);
    try std.testing.expectError(error.EncodedStorageFull, store.register(gpa, encoded.written()));
}
