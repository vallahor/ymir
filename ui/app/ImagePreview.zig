//! Open an image from a chip or transcript without moving the edit caret.
const ImagePreview = @This();
const std = @import("std");
const ymui = @import("ymui");
const Images = @import("Images.zig");
const ImagePipeline = @import("ImagePipeline.zig");
const Allocator = std.mem.Allocator;
const Error = ymui.context.Error;
pub const DrawError = Error || Allocator.Error;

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
/// `piece` is the line of `whole` to draw: an image is "Image n", its number in the whole text.
pub fn draw_queue(
    preview: *ImagePreview,
    ctx: *ymui.Context,
    images: *const Images,
    whole: []const u8,
    piece: ymui.text_wrap.Piece,
) Error!void {
    const mention = @import("mention.zig");
    const text = whole[piece.start..piece.end];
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
        if (ctx.metrics.unit == .pixel) {
            // reference: src/gui/app_queue.odin:481-519: a queued "[Image #n]" is the
            // chip of a sent message.
            const id = try ctx.make_id(@src(), .{ .number = chip.start });
            preview.add(id, image);
            const number = images.ordinal(whole[0 .. piece.start + chip.end], image) orelse 1;
            const marker: Images.SentMarker = .{ .start = 0, .end = 0, .number = number };
            var buffer: [9]u8 = undefined;
            const name = marker.label(&buffer);
            try Images.draw_chip(ctx, id, name, .{
                .pitch = ctx.metrics.line,
                .advance = Images.sent_advance(ctx.measure.?, ctx.metrics.density, name),
                .ink = .strong,
                .tag = "queue_image_chip",
            });
        } else {
            const id = try ymui.box_begin(ctx, @src(), .{
                .key = .{ .number = chip.start },
                .fill = .raised,
            });
            preview.add(id, image);
            _ = try ymui.label(ctx, @src(), "Image", .{ .color = .accent, .wrap = .none });
            ymui.box_end(ctx);
        }
        copied = chip.end;
    }
    if (copied < text.len) _ = try ymui.label(ctx, @src(), text[copied..], .{ .wrap = .none });
}

/// Draw the image viewer panel: multi-tab strip, zoomable/pannable viewport,
/// Fit button, zoom readout and source link back to the transcript message.
/// reference: src/gui/app_images.odin:612 (`draw_image_view`)
pub fn draw(
    preview: *ImagePreview,
    gpa: Allocator,
    pipeline: *ImagePipeline,
    ctx: *ymui.Context,
    width: f32,
) DrawError!void {
    if (pipeline.tabs.items.len > 0) {
        try draw_tabs(preview, gpa, pipeline, ctx, width);
        return;
    }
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

fn draw_tabs(
    preview: *ImagePreview,
    gpa: Allocator,
    pipeline: *ImagePipeline,
    ctx: *ymui.Context,
    width: f32,
) DrawError!void {
    const body_width = @max(1, width);
    // Top tab strip (switch tab, close tab, close panel).
    _ = try ymui.row_begin(ctx, @src(), .{
        .tag = "image_tabs",
        .width = .grow,
        .padding = .sm,
        .gap = .xs,
        .align_y = .center,
        .clip_x = true,
    });
    var switch_idx: ?usize = null;
    var close_idx: ?usize = null;
    for (pipeline.tabs.items, 0..) |tab, idx| {
        const active = std.mem.eql(u8, tab.src, pipeline.panel);
        var label_buf: [256]u8 = undefined;
        const label = pipeline.tab_name(&label_buf, tab.src);
        const tab_id = try ctx.make_id(@src(), .{ .number = idx });
        const hit = try ymui.element.interact(ctx, @src(), tab_id, .{ .tab = null });
        if (hit.clicked) switch_idx = idx;
        try ymui.element.box_open(ctx, tab_id, .{
            .semantic = .button,
            .padding_x = .sm,
            .radius = .inner,
            .fill = if (active) .raised else if (hit.hovered) .hover else .none,
            .direction = .row,
            .gap = .xs,
            .align_y = .center,
        });
        _ = try ymui.label(ctx, @src(), label, .{
            .role = .small,
            .color = if (active) .text else .muted,
            .wrap = .none,
        });
        const close_id = try ctx.make_id(@src(), .{ .number = idx + 1024 });
        const close_hit = try ymui.element.interact(ctx, @src(), close_id, .{ .tab = null });
        if (close_hit.clicked) close_idx = idx;
        try ymui.element.box_open(ctx, close_id, .{
            .semantic = .button,
            .accessible_label = "Close tab",
            .padding_x = .xs,
            .radius = .inner,
            .fill = if (close_hit.hovered) .hover else .none,
        });
        _ = try ymui.label(ctx, @src(), ymui.command.Icon.close.glyph(), .{
            .icon = .close,
            .icon_size = .small,
            .color = if (close_hit.hovered) .text else .faint,
            .wrap = .none,
        });
        ymui.box_end(ctx);
        ymui.box_end(ctx);
    }
    try ymui.spacer(ctx, @src(), .none);
    if (try ymui.button(ctx, @src(), "Close", .{ .style = .subtle })) {
        preview.shown = false;
        pipeline.panel_on = false;
        ctx.refresh(@src());
    }
    ymui.row_end(ctx);

    if (close_idx) |idx| {
        const src = pipeline.tabs.items[idx].src;
        var copy_buf: [ImagePipeline.SRC_BYTES_MAX]u8 = undefined;
        const copy_len = @min(src.len, copy_buf.len);
        @memcpy(copy_buf[0..copy_len], src[0..copy_len]);
        try pipeline.tab_close(gpa, copy_buf[0..copy_len]);
        if (pipeline.tabs.items.len == 0) preview.shown = false;
        ctx.refresh(@src());
        return;
    }
    if (switch_idx) |idx| {
        try pipeline.tab_show(gpa, idx);
        ctx.refresh(@src());
    }

    const active_src = pipeline.panel;
    const entry = try pipeline.get(gpa, active_src, ctx.now_ms);
    const vp_h = @max(1, @min(body_width, ctx.metrics.size.height * 0.65));
    const vp_id = try ctx.make_id(@src(), .none);

    const scale = @max(1, ctx.metrics.density);
    var actual_zoom: f32 = 1;
    var placement: ?ymui.images.Placement = null;
    if (entry.source != null and entry.width > 0 and entry.height > 0) {
        const img_w: f32 = @floatFromInt(entry.width);
        const img_h: f32 = @floatFromInt(entry.height);
        const fit = ImagePipeline.fit_zoom(body_width, vp_h, img_w, img_h, scale);
        if (pipeline.zoom <= 0) {
            pipeline.at_x = img_w / 2;
            pipeline.at_y = img_h / 2;
        }
        if (ctx.box_of(vp_id)) |box| {
            handle_viewport_input(pipeline, ctx, box, img_w, img_h, fit, scale);
        }
        actual_zoom = if (pipeline.zoom > 0) pipeline.zoom else fit;
        const at_x = if (pipeline.zoom > 0) pipeline.at_x else img_w / 2;
        const at_y = if (pipeline.zoom > 0) pipeline.at_y else img_h / 2;
        placement = ImagePipeline.viewport_placement(
            body_width,
            vp_h,
            img_w,
            img_h,
            actual_zoom,
            at_x,
            at_y,
        );
    }

    try ymui.element.box_open(ctx, vp_id, .{
        .tag = "image_viewport",
        .width = .{ .fixed = body_width },
        .height = .{ .fixed = vp_h },
        .clip_x = true,
        .clip_y = true,
        .align_x = .center,
        .align_y = .center,
    });
    const unreadable = if (pipeline.dims_of(active_src)) |d| d == .unreadable else false;
    const loading = entry.loading and entry.source == null and !unreadable;
    _ = try ymui.image(ctx, @src(), .{
        .width = body_width,
        .height = vp_h,
        .source = entry.source,
        .source_size = if (entry.width > 0 and entry.height > 0) .{
            .width = @floatFromInt(entry.width),
            .height = @floatFromInt(entry.height),
        } else null,
        .placement = placement,
        .loading = loading,
        .alt = "Can't open this image",
    });
    ymui.box_end(ctx);

    // Bottom bar: source message link on left, Fit button + zoom percentage on right.
    _ = try ymui.row_begin(ctx, @src(), .{
        .tag = "image_bar",
        .width = .grow,
        .padding = .sm,
        .gap = .sm,
        .align_y = .center,
    });
    var name_buf: [256]u8 = undefined;
    const named = pipeline.image_name(&name_buf, active_src);
    const caption = if (named) |n| n.name else pipeline.tab_name(&name_buf, active_src);
    const goto_target = if (named) |n| n.item else pipeline.panel_item;
    if (goto_target) |item| {
        const src_id = try ctx.make_id(@src(), .none);
        const src_hit = try ymui.element.interact(ctx, @src(), src_id, .{ .tab = null });
        if (src_hit.clicked) {
            pipeline.goto_item(item);
            ctx.refresh(@src());
        }
        try ymui.element.box_open(ctx, src_id, .{
            .semantic = .button,
            .padding_x = .xs,
            .radius = .inner,
            .fill = if (src_hit.hovered) .hover else .none,
        });
        _ = try ymui.label(ctx, @src(), caption, .{
            .role = .small,
            .color = .accent,
            .wrap = .none,
        });
        ymui.box_end(ctx);
        try ymui.Tooltip.new(src_id).text("Go to its message").side(.above).show(ctx);
    } else {
        _ = try ymui.label(ctx, @src(), caption, .{
            .role = .small,
            .color = .muted,
            .wrap = .none,
        });
    }
    try ymui.spacer(ctx, @src(), .none);
    if (try ymui.button(ctx, @src(), "Fit", .{ .style = .subtle })) {
        pipeline.zoom = 0;
        pipeline.at_x = 0;
        pipeline.at_y = 0;
        ctx.refresh(@src());
    }
    var pct_buf: [16]u8 = undefined;
    const pct: u32 = @intFromFloat(@max(1, @round(actual_zoom * 100)));
    const pct_text = std.mem.print(&pct_buf, "{d}%", .{pct}) catch "100%";
    _ = try ymui.label(ctx, @src(), pct_text, .{
        .role = .small,
        .color = .muted,
        .wrap = .none,
    });
    ymui.row_end(ctx);
}

fn handle_viewport_input(
    pipeline: *ImagePipeline,
    ctx: *ymui.Context,
    box: ymui.metrics.Rect,
    img_w: f32,
    img_h: f32,
    fit: f32,
    scale: f32,
) void {
    for (ctx.frame_events()) |*event| {
        if (event.handled) continue;
        switch (event.data) {
            .wheel => |wheel| {
                if (!box.contains(wheel.position)) continue;
                const cur_zoom = if (pipeline.zoom > 0) pipeline.zoom else fit;
                const cur_x = if (pipeline.zoom > 0) pipeline.at_x else img_w / 2;
                const cur_y = if (pipeline.zoom > 0) pipeline.at_y else img_h / 2;
                const next = ImagePipeline.zoom_around_pointer(
                    .{ .zoom = cur_zoom, .at_x = cur_x, .at_y = cur_y },
                    wheel.position.x,
                    wheel.position.y,
                    box.x + box.width / 2,
                    box.y + box.height / 2,
                    -wheel.delta.y * 40 * scale,
                    fit,
                    scale,
                );
                pipeline.zoom = next.zoom;
                pipeline.at_x = next.at_x;
                pipeline.at_y = next.at_y;
                ctx.handle(event, @src());
                ctx.refresh(@src());
            },
            .mouse => |mouse| {
                if (mouse.button != .left) continue;
                if (mouse.action == .press) {
                    if (!box.contains(mouse.position)) continue;
                    ctx.handle(event, @src());
                    if (mouse.clicks >= 2) {
                        pipeline.zoom = 0;
                        pipeline.at_x = 0;
                        pipeline.at_y = 0;
                        pipeline.dragging = false;
                    } else {
                        pipeline.dragging = true;
                        pipeline.drag_last_x = mouse.position.x;
                        pipeline.drag_last_y = mouse.position.y;
                    }
                    ctx.refresh(@src());
                } else if (pipeline.dragging) {
                    pipeline.dragging = false;
                    ctx.handle(event, @src());
                    ctx.refresh(@src());
                }
            },
            .motion => |motion| {
                if (!pipeline.dragging) continue;
                const z = if (pipeline.zoom > 0) pipeline.zoom else fit;
                if (z > 0) {
                    pipeline.at_x -= (motion.position.x - pipeline.drag_last_x) / z;
                    pipeline.at_y -= (motion.position.y - pipeline.drag_last_y) / z;
                }
                pipeline.drag_last_x = motion.position.x;
                pipeline.drag_last_y = motion.position.y;
                ctx.handle(event, @src());
                ctx.refresh(@src());
            },
            else => {},
        }
    }
}
