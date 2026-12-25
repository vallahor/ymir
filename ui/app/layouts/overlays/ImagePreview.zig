//! Open an image from a chip or transcript without moving the edit caret.
const ImagePreview = @This();
const std = @import("std");
const titan = @import("titan");
const Images = @import("../../services/Images.zig");
const ImagePipeline = @import("../../services/ImagePipeline.zig");
const elements = titan.elements;
const div = elements.div;
const text_of = elements.text;
const diff_view = @import("../../pages/diff/diff_view.zig");
const Allocator = std.mem.Allocator;
const Error = titan.context.Error;
pub const DrawError = Error || Allocator.Error;

const Target = struct { id: titan.Id, image: Images.ImageId };
pub const Display = struct { source: titan.command.ImageId, size: titan.metrics.Size };

const TARGETS_MAX = 64;
targets: [TARGETS_MAX]Target = undefined,
count: u8 = 0,
menu: ?Target = null,
request: ?Images.ImageId = null,
shown: bool = false,
active: ?Images.ImageId = null,
pixels: [Images.STORAGE_COUNT_MAX]?Display = @splat(null),
owned_ids: [32]titan.Id = @splat(.none),
owned_count: u8 = 0,

pub fn add(preview: *ImagePreview, id: titan.Id, image: Images.ImageId) void {
    if (preview.count == preview.targets.len) return;
    preview.targets[preview.count] = .{ .id = id, .image = image };
    preview.count += 1;
}

pub fn take_input(preview: *ImagePreview, ctx: *titan.Context, available: bool) bool {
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

pub fn draw_menu(preview: *ImagePreview, ctx: *titan.Context) Error!void {
    const chip = preview.menu orelse return;
    var open = true;
    const result = try titan.Menu.new().side(.above).show(ctx, @src(), chip.id, &open, &.{
        .{ .label = "Open in panel" },
    });
    if (result.picked != null) preview.request = chip.image;
    if (!open) preview.menu = null;
}

/// The queue keeps the editor's text and attachment IDs. Only the labels differ here.
/// `piece` is the line of `whole` to draw: an image is "Image n", its number in the whole text.
pub fn draw_queue(
    preview: *ImagePreview,
    ctx: *titan.Context,
    images: *const Images,
    whole: []const u8,
    piece: titan.text_wrap.Piece,
    color: titan.command.ColorToken,
) Error!void {
    const text = whole[piece.start..piece.end];
    var from: u32 = 0;
    var copied: u32 = 0;
    for (0..text.len) |_| {
        const chip = images.next_chip(text, from) orelse break;
        from = chip.end;
        const image = images.image_id(text[chip.start..chip.end]) orelse continue;
        if (copied < chip.start) _ = try titan.label(ctx, @src(), text[copied..chip.start], .{
            .key = .{ .number = copied },
            .color = color,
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
            const id = try ctx.make_id(@src(), .{ .number = chip.start });
            preview.add(id, image);
            var tree = elements.open(ctx);
            defer tree.close();
            try tree.lower(ctx, div().with_id(id).bg(.raised)
                .child(text_of("Image").text_color(.accent_text).whitespace_nowrap()));
        }
        copied = chip.end;
    }
    if (copied < text.len) _ = try titan.label(ctx, @src(), text[copied..], .{
        .color = color,
        .wrap = .none,
    });
}

/// Draw the image viewer panel: multi-tab strip, zoomable/pannable viewport,
/// Fit button, zoom readout and source link back to the transcript message.
/// reference: src/gui/app_images.odin:612 (`draw_image_view`)
pub fn draw(
    preview: *ImagePreview,
    gpa: Allocator,
    pipeline: *ImagePipeline,
    ctx: *titan.Context,
    width: f32,
) DrawError!void {
    if (pipeline.tabs.items.len > 0) {
        try draw_tabs(preview, gpa, pipeline, ctx, width);
        return;
    }
    {
        const row = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).w(.grow).p(.md)
            .items_center()
            .child(text_of("Image"))
            .child(div().w(.grow).h(.grow))
            .child(text_of("Fit").text_role(.small)));
        defer row.end(ctx);
        if (try titan.Button.wide(ctx, @src(), "Close", .{ .variant = .subtle })) {
            preview.shown = false;
            ctx.refresh(@src());
        }
    }
    const body_width = @max(1, width);
    const display = if (preview.active) |id| preview.pixels[@backingInt(id)] else null;
    _ = try titan.image(ctx, @src(), .{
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
    ctx: *titan.Context,
    width: f32,
) DrawError!void {
    const body_width = @max(1, width);
    var tree = elements.open(ctx);
    defer tree.close();
    var active_idx: usize = 0;
    for (pipeline.tabs.items, 0..) |tab, idx| {
        if (std.mem.eql(u8, tab.src, pipeline.panel)) {
            active_idx = idx;
            break;
        }
    }
    const tab_count = pipeline.tabs.items.len;
    const vp_id = try ctx.make_id(@src(), .none);
    try ctx.tabs.add(vp_id, 0);
    const overlay_above = has_overlay_above(preview, ctx);
    if (!overlay_above) {
        if (ctx.target_of(vp_id)) |vp_target| {
            _ = ctx.take_focus(vp_target);
        }
    }
    var switch_idx: ?usize = null;
    var close_idx: ?usize = null;
    // Keyboard stepping (←/→) and Escape close only when ImagePreview itself owns focus and
    // no menu or modal overlay is above it.
    if (!overlay_above and preview.owns_focus(ctx, vp_id)) {
        for (ctx.frame_events()) |*event| {
            if (event.handled or event.data != .key) continue;
            const key = event.data.key;
            if (!key.mods.is_none()) continue;
            switch (key.code) {
                .escape => if (key.action == .press) {
                    ctx.handle(event, @src());
                    preview.shown = false;
                    pipeline.panel_on = false;
                    if (preview.owns_focus(ctx, vp_id)) ctx.focus = .none;
                    ctx.refresh(@src());
                    return;
                },
                .left => if ((key.action == .press or key.action == .repeat) and
                    tab_count > 1 and active_idx > 0)
                {
                    ctx.handle(event, @src());
                    switch_idx = active_idx - 1;
                },
                .right => if ((key.action == .press or key.action == .repeat) and
                    tab_count > 1 and active_idx + 1 < tab_count)
                {
                    ctx.handle(event, @src());
                    switch_idx = active_idx + 1;
                },
                else => {},
            }
        }
    }
    preview.owned_count = 0;
    preview.record_owned(vp_id);
    // Top tab strip (switch tab, close tab, #N/M badge, prev/next, close panel).
    {
        try diff_view.strip_begin(ctx, .of(&ctx.metrics), "image_tabs");
        defer diff_view.strip_end(ctx);
        for (pipeline.tabs.items, 0..) |tab, idx| {
            var label_buf: [256]u8 = undefined;
            const tab_id = try ctx.make_id(@src(), .{ .number = idx });
            preview.record_owned(tab_id);
            try tree.lower(ctx, titan.components.Tab.new(
                pipeline.tab_name(&label_buf, tab.src),
                .{
                    .active = idx == active_idx,
                    .close_tag = "image_tab_close",
                    .join = if (idx == 0) .flush_left else .curved,
                },
            ).with_id(tab_id).tag("image_tab"));
            switch (titan.components.Tab.action(ctx, tab_id)) {
                .none => {},
                .select => switch_idx = idx,
                .close => close_idx = idx,
            }
        }
        try tree.lower(ctx, div().w(.grow).h(.grow));
        if (tab_count > 1) {
            const sem = titan.themes.tokens_of(&ctx.options.theme);
            var idx_buf: [24]u8 = undefined;
            const idx_text = std.mem.print(
                &idx_buf,
                "#{d} / {d}",
                .{ active_idx + 1, tab_count },
            ) catch "";
            try tree.lower(ctx, div().tag("image_index_badge").px(.xs).items_center()
                .rounded(.group)
                .bg(.surface).fill_override(sem.badge_neutral_bg)
                .border(.thin).border_color(.border)
                .border_override(sem.badge_neutral_border).overlay_border()
                .child(text_of(idx_text).text_role(.small).text_color(.muted)
                .whitespace_nowrap()));
            if (try titan.IconButton.button(ctx, @src(), .chevron_left, .{
                .tag = "image_prev",
                .accessible_label = "Previous image",
                .disabled = active_idx == 0,
            })) {
                switch_idx = active_idx -| 1;
            }
            if (ctx.find_tag("image_prev")) |id| preview.record_owned(id);
            if (try titan.IconButton.button(ctx, @src(), .chevron_right, .{
                .tag = "image_next",
                .accessible_label = "Next image",
                .disabled = active_idx + 1 >= tab_count,
            })) {
                switch_idx = @min(tab_count - 1, active_idx + 1);
            }
            if (ctx.find_tag("image_next")) |id| preview.record_owned(id);
        }
        if (try titan.Button.wide(ctx, @src(), "Close", .{ .variant = .subtle })) {
            preview.shown = false;
            pipeline.panel_on = false;
            if (preview.owns_focus(ctx, vp_id)) ctx.focus = .none;
            ctx.refresh(@src());
        }
    }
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
        ctx.focus = vp_id;
        ctx.refresh(@src());
    }
    const active_src = pipeline.panel;
    const entry = try pipeline.get(gpa, active_src, ctx.now_ms);
    const vp_h = @max(1, @min(body_width, ctx.metrics.size.height * 0.65));

    const scale = @max(1, ctx.metrics.density);
    var actual_zoom: f32 = 1;
    var placement: ?titan.images.Placement = null;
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

    {
        const viewport = try tree.begin(ctx, div().with_id(vp_id).tag("image_viewport")
            .w(.{ .fixed = body_width }).h(.{ .fixed = vp_h }).overflow_hidden().justify_center()
            .items_center());
        defer viewport.end(ctx);
        const unreadable = if (pipeline.dims_of(active_src)) |d| d == .unreadable else false;
        const loading = entry.loading and entry.source == null and !unreadable;
        _ = try titan.image(ctx, @src(), .{
            .width = body_width,
            .height = vp_h,
            .source = entry.source,
            .source_size = if (entry.width > 0 and entry.height > 0) .{
                .width = @floatFromInt(entry.width),
                .height = @floatFromInt(entry.height),
            } else null,
            .placement = placement,
            .loading = loading,
            .alt = if (entry.source == null) entry.failure_label() else "Image preview unavailable",
        });
    }

    // Bottom bar: source message link on left, Fit button + zoom percentage on right.
    var bar = try tree.begin(ctx, div().at(@src()).tag("image_bar").w(.grow).p(.sm).gap(.sm)
        .items_center());
    defer bar.end(ctx);
    var name_buf: [256]u8 = undefined;
    const named = pipeline.image_name(&name_buf, active_src);
    const caption = if (named) |n| n.name else pipeline.tab_name(&name_buf, active_src);
    const goto_target = if (named) |n| n.item else pipeline.panel_item;
    if (goto_target) |item| {
        const src_id = try ctx.make_id(@src(), .none);
        const src_hit = try titan.element.interact(ctx, @src(), src_id, .{ .tab = null });
        if (try titan.Button.draw(ctx, @src(), caption, .{
            .variant = .link,
            .size = .compact,
            .role = .small,
            .interaction = src_hit,
        })) {
            pipeline.goto_item(item);
            ctx.refresh(@src());
        }
        try titan.Tooltip.new(src_id).text("Go to its message").side(.above).show(ctx);
    } else {
        try bar.lower(ctx, text_of(caption).text_role(.small).text_color(.muted)
            .whitespace_nowrap());
    }
    if (entry.width > 0 and entry.height > 0) {
        var dim_buf: [32]u8 = undefined;
        const dim_text = std.mem.print(
            &dim_buf,
            "{d}×{d}",
            .{ entry.width, entry.height },
        ) catch "";
        try bar.lower(ctx, text_of(dim_text).tag("image_dims").text_role(.small)
            .text_color(.faint_text).whitespace_nowrap());
    }
    try bar.lower(ctx, div().w(.grow).h(.grow));
    if (try titan.Button.wide(ctx, @src(), "Fit", .{ .variant = .subtle })) {
        pipeline.zoom = 0;
        pipeline.at_x = 0;
        pipeline.at_y = 0;
        ctx.refresh(@src());
    }
    var pct_buf: [16]u8 = undefined;
    const pct: u32 = @intFromFloat(@max(1, @round(actual_zoom * 100)));
    const pct_text = std.mem.print(&pct_buf, "{d}%", .{pct}) catch "100%";
    try bar.lower(ctx, text_of(pct_text).text_role(.small).text_color(.muted).whitespace_nowrap());
}
fn record_owned(preview: *ImagePreview, id: titan.Id) void {
    if (id == .none or preview.owned_count >= preview.owned_ids.len) return;
    preview.owned_ids[preview.owned_count] = id;
    preview.owned_count += 1;
}

fn owns_focus(preview: *const ImagePreview, ctx: *const titan.Context, vp_id: titan.Id) bool {
    if (ctx.focus == .none) return false;
    if (ctx.focus == vp_id) return true;
    for (preview.owned_ids[0..preview.owned_count]) |id| {
        if (id != .none and ctx.focus == id) return true;
    }
    return false;
}
/// True while ImagePreview is open and owns keyboard focus.
pub fn is_focused(preview: *const ImagePreview, ctx: *const titan.Context) bool {
    if (!preview.shown or ctx.focus == .none) return false;
    for (preview.owned_ids[0..preview.owned_count]) |id| {
        if (id != .none and ctx.focus == id) return true;
    }
    return false;
}

fn has_overlay_above(preview: *const ImagePreview, ctx: *const titan.Context) bool {
    if (preview.menu != null) return true;
    if (ctx.menu_open()) return true;
    if (ctx.tabs.trap_count > 0) return true;
    for (ctx.occluders.items) |occ| {
        if (occ.layer == .menu or occ.layer == .modal) return true;
    }
    for (ctx.layer_ids.items) |entry| {
        if (entry.layer == .menu or entry.layer == .modal) return true;
    }
    return false;
}

fn handle_viewport_input(
    pipeline: *ImagePipeline,
    ctx: *titan.Context,
    box: titan.metrics.Rect,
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
