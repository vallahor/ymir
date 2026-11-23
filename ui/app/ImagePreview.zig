//! Open an image from a chip without moving the edit caret.
const ImagePreview = @This();
const ymui = @import("ymui");
const Images = @import("Images.zig");
const Error = ymui.context.Error;

const Target = struct { id: ymui.Id, image: Images.ImageId };
pub const Display = struct { source: ymui.command.ImageId, size: ymui.metrics.Size };

const TARGETS_MAX = 64;
targets: [TARGETS_MAX]Target = undefined,
count: u8 = 0,
menu: ?Target = null,
request: ?Images.ImageId = null,
shown: bool = false,
active: ?Images.ImageId = null,
pixels: [Images.STORAGE_COUNT_MAX]?Display = @splat(null),

pub fn add(preview: *ImagePreview, id: ymui.Id, image: Images.ImageId) void {
    if (preview.count == preview.targets.len) return;
    preview.targets[preview.count] = .{ .id = id, .image = image };
    preview.count += 1;
}

pub fn take_input(preview: *ImagePreview, ctx: *ymui.Context, available: bool) bool {
    defer preview.count = 0;
    if (!available) {
        preview.menu = null;
        return false;
    }
    if (preview.menu != null) return true;
    for (ctx.frame_events()) |*event| {
        if (event.handled or event.data != .mouse) continue;
        const mouse = event.data.mouse;
        if (mouse.button != .right or mouse.action != .press) continue;
        for (preview.targets[0..preview.count]) |chip| {
            const target = ctx.target_of(chip.id) orelse continue;
            if (ctx.match(event, target, @src()) != .yes) continue;
            ctx.handle(event, @src());
            preview.menu = chip;
            ctx.refresh(@src());
            return true;
        }
    }
    return false;
}

pub fn draw_menu(preview: *ImagePreview, ctx: *ymui.Context) Error!void {
    const chip = preview.menu orelse return;
    var open = true;
    const result = try ymui.menu(ctx, @src(), chip.id, &open, &.{
        .{ .label = "Open in panel" },
    }, .{ .side = .above });
    if (result.picked != null) preview.request = chip.image;
    if (!open) preview.menu = null;
}

/// The queue keeps the editor's text and attachment IDs. Only the labels differ here.
pub fn draw_queue(
    preview: *ImagePreview,
    ctx: *ymui.Context,
    images: *const Images,
    text: []const u8,
) Error!void {
    const mention = @import("mention.zig");
    var from: u32 = 0;
    var copied: u32 = 0;
    for (0..text.len) |_| {
        const chip = mention.chip_next(text, from) orelse break;
        from = chip.end;
        const image = images.image_id(text[chip.start..chip.end]) orelse continue;
        if (copied < chip.start) _ = try ymui.label(ctx, @src(), text[copied..chip.start], .{
            .key = .{ .number = copied },
            .wrap = .none,
        });
        const id = try ymui.box_begin(ctx, @src(), .{
            .key = .{ .number = chip.start },
            .fill = .raised,
        });
        preview.add(id, image);
        _ = try ymui.label(ctx, @src(), "Image", .{ .color = .accent, .wrap = .none });
        ymui.box_end(ctx);
        copied = chip.end;
    }
    if (copied < text.len) _ = try ymui.label(ctx, @src(), text[copied..], .{ .wrap = .none });
}

pub fn draw(preview: *ImagePreview, ctx: *ymui.Context, width: f32) Error!void {
    _ = try ymui.row_begin(ctx, @src(), .{ .width = .grow, .padding = .md, .align_y = .center });
    _ = try ymui.label(ctx, @src(), "Image", .{});
    try ymui.spacer(ctx, @src(), .none);
    _ = try ymui.label(ctx, @src(), "Fit", .{ .role = .small });
    if (try ymui.button(ctx, @src(), "Close", .{ .style = .subtle })) {
        preview.shown = false;
        ctx.refresh(@src());
    }
    ymui.row_end(ctx);
    const body_width = @max(1, width);
    const display = if (preview.active) |id| preview.pixels[@backingInt(id)] else null;
    _ = try ymui.image(ctx, @src(), .{
        .width = body_width,
        .height = @max(1, @min(body_width, ctx.metrics.size.height / 2)),
        .source = if (display) |pixels| pixels.source else null,
        .source_size = if (display) |pixels| pixels.size else null,
        .alt = "Image preview unavailable",
    });
}
