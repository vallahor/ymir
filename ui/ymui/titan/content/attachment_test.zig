const std = @import("std");
const context = @import("ymui").context;
const command = @import("ymui").command;
const element = @import("ymui").element;
const renderer = @import("ymui").renderer;
const metrics = @import("ymui").metrics;
const attachment = @import("attachment.zig");
const Testing = @import("ymui").testing.Testing;
const gpa = std.testing.allocator;

const Screen = struct {
    result: *attachment.Result,
    name: []const u8 = "a.txt",
    interactive: bool = false,
    disabled: bool = false,
    state: attachment.State = .done,
    variant: attachment.Variant = .chip,
    preview: ?attachment.Preview = null,
    content: ?attachment.Content = null,
    description: []const u8 = "",
    size: ?u64 = 1024,
    width: element.Sizing = .fit,
    retryable: bool = true,

    pub fn run(screen: Screen, ctx: *context.Context) context.Error!void {
        screen.result.* = try attachment.attachment(ctx, @src(), screen.name, .{
            .tag = "file",
            .size = screen.size,
            .description = screen.description,
            .width = screen.width,
            .state = screen.state,
            .variant = screen.variant,
            .preview = screen.preview,
            .content = screen.content,
            .openable = screen.interactive,
            .removable = screen.interactive,
            .retryable = screen.interactive and screen.retryable,
            .disabled = screen.disabled,
        });
    }
};

fn geometry(frame_metrics: metrics.Metrics, width: f32, height: f32) !void {
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var setup: Testing = .init(gpa, frame_metrics);
    defer setup.deinit();
    var result: attachment.Result = .{};
    _ = try setup.settle(ctx, Screen{ .result = &result });
    const box = ctx.box_of(ctx.find_tag("file").?).?;
    try std.testing.expectEqual(width, box.width);
    try std.testing.expectEqual(height, box.height);
    try std.testing.expect(std.mem.find(u8, setup.recorded(), "\"1024 B\"") != null);
    try std.testing.expect(std.mem.find(u8, setup.recorded(), "\"▯\"") != null);
    _ = try setup.settle(ctx, Screen{ .result = &result, .state = .{ .uploading = 0.5 } });
    try std.testing.expect(ctx.find_tag("attachment_progress") != null);
}

test "ymui attachment: file, size and progress in cells" {
    try geometry(.cells(48, 12), 10, 4);
}

test "ymui attachment: file, size and progress in pixels" {
    try geometry(.pixels(.{ .width = 320, .height = 200 }, 1), 66, 40);
}

test "ymui attachment: three upload rows share insets and center the size" {
    const logical: metrics.Metrics = .pixels(.{ .width = 320, .height = 200 }, 1);
    for ([_]f32{ 1, 2 }) |density| {
        const ctx = try context.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var setup: Testing = .init(gpa, logical.with_density(density));
        defer setup.deinit();
        var result: attachment.Result = .{};
        const screen: Screen = .{
            .result = &result,
            .state = .{ .uploading = 0.6 },
            .interactive = true,
            .variant = .card,
        };
        _ = try setup.settle(ctx, screen);
        const frame = try renderer.run_frame(ctx, &setup, screen);
        const card = ctx.box_of(ctx.find_tag("file").?).?;
        const remove = ctx.box_of(ctx.find_tag("attachment_remove").?).?;
        const track = ctx.box_of(ctx.find_tag("attachment_progress").?).?;
        const inset = ctx.metrics.gap(.md);
        try std.testing.expectEqual(inset, remove.y - card.y);
        try std.testing.expectEqual(inset, card.x + card.width - remove.x - remove.width);
        try std.testing.expectEqual(inset, track.x - card.x);
        try std.testing.expectEqual(inset, card.x + card.width - track.x - track.width);
        try std.testing.expectEqual(inset, card.y + card.height - track.y - track.height);
        var media: ?metrics.Rect = null;
        var name: ?metrics.Rect = null;
        var size: ?metrics.Rect = null;
        var unit: ?metrics.Rect = null;
        for (frame.commands) |item| {
            if (item.kind != .text) continue;
            const data = frame.user_data(&item) orelse continue;
            if (data.icon == .file) media = item.box;
            const bytes = frame.bytes(item.kind.text.text);
            if (std.mem.eql(u8, bytes, "a.txt")) name = item.box;
            if (std.mem.eql(u8, bytes, "1024")) size = item.box;
            if (std.mem.eql(u8, bytes, "B")) unit = item.box;
        }
        const glyph = media orelse return error.LabelNotFound;
        const title = name orelse return error.LabelNotFound;
        const amount = size orelse return error.LabelNotFound;
        const measurement = unit orelse return error.LabelNotFound;
        try std.testing.expectEqual(inset, glyph.x - card.x);
        try std.testing.expect(glyph.x + glyph.width < title.x);
        try std.testing.expect(title.x + title.width < remove.x);
        try std.testing.expectApproxEqAbs(remove.center().y, title.center().y, 1);
        try std.testing.expectApproxEqAbs(remove.center().y, glyph.center().y, 1);
        try std.testing.expect(amount.y >= remove.y + remove.height);
        try std.testing.expectApproxEqAbs(amount.center().y, measurement.center().y, 1);
        try std.testing.expect(amount.x + amount.width < measurement.x);
        const left_gap = amount.x - track.x;
        const right_gap = track.x + track.width - measurement.x - measurement.width;
        try std.testing.expectApproxEqAbs(left_gap, right_gap, 1);
        try std.testing.expect(track.y >= amount.y + amount.height + ctx.metrics.gap(.sm));
        try std.testing.expect(track.y >= measurement.y + measurement.height);
    }
}

test "ymui attachment: remove and retry do not also open the card" {
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var setup: Testing = .init(gpa, .cells(48, 12));
    defer setup.deinit();
    var result: attachment.Result = .{};
    var screen: Screen = .{ .result = &result, .state = .failed, .interactive = true };
    _ = try setup.settle(ctx, screen);
    try setup.click_tag(ctx, "attachment_retry");
    _ = try setup.settle(ctx, screen);
    try std.testing.expectEqual(attachment.Result{ .retried = true }, result);
    try setup.click_tag(ctx, "attachment_remove");
    _ = try setup.settle(ctx, screen);
    try std.testing.expectEqual(attachment.Result{ .removed = true }, result);
    try setup.click(.{ .x = 2, .y = 1 });
    _ = try setup.settle(ctx, screen);
    try std.testing.expectEqual(attachment.Result{ .opened = true }, result);
    screen.disabled = true;
    try setup.click_tag(ctx, "attachment_remove");
    _ = try setup.settle(ctx, screen);
    try std.testing.expectEqual(attachment.Result{}, result);
}
const PREVIEW: attachment.Preview = .{
    .source = @fromBackingInt(2),
    .source_size = .{ .width = 120, .height = 60 },
    .alt = "Paint sample",
};

fn content(ctx: *context.Context, state: attachment.ContentState) context.Error!void {
    const color: command.ColorToken = if (state.state == .failed) .danger else state.color;
    _ = try element.label(ctx, @src(), "Annotated", .{ .color = color, .wrap = .none });
}

fn overfull_content(ctx: *context.Context, state: attachment.ContentState) context.Error!void {
    try content(ctx, state);
    _ = try element.box_begin(ctx, @src(), .{ .height = .{ .fixed = 3 * ctx.metrics.line } });
    element.box_end(ctx);
}

test "ymui attachment: a preview crops in pixels and falls back to the file icon in cells" {
    const modes = [_]metrics.Metrics{
        .cells(48, 16),
        .pixels(.{ .width = 320, .height = 200 }, 1),
        .pixels(.{ .width = 320, .height = 200 }, 2),
    };
    for (modes) |frame_metrics| {
        const ctx = try context.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var setup: Testing = .init(gpa, frame_metrics);
        defer setup.deinit();
        var result: attachment.Result = .{};
        const screen: Screen = .{
            .result = &result,
            .preview = PREVIEW,
            .content = .{ .draw = overfull_content },
            .state = .failed,
        };
        _ = try setup.settle(ctx, screen);
        const frame = try renderer.run_frame(ctx, &setup, screen);
        const slot_id = ctx.find_tag("attachment_content").?;
        try std.testing.expectEqual(2 * frame_metrics.line, ctx.box_of(slot_id).?.height);
        const record = setup.recorded();
        try std.testing.expect(std.mem.find(u8, record, "color=danger \"Annotated\"") != null);
        try std.testing.expect(std.mem.find(u8, record, "\"Failed\"") != null);
        const preview = ctx.find_tag("attachment_preview");
        if (frame_metrics.unit == .cell) {
            try std.testing.expectEqual(null, preview);
            try std.testing.expect(std.mem.find(u8, record, "icon=file") != null);
            continue;
        }
        try std.testing.expect(preview != null);
        const box = ctx.box_of(preview.?).?;
        try std.testing.expectEqual(2 * frame_metrics.line, box.width);
        try std.testing.expectEqual(2 * frame_metrics.line, box.height);
        try expect_preview(frame, box);
    }
}

fn expect_preview(frame: command.Frame, box: metrics.Rect) !void {
    for (frame.commands) |item| {
        if (item.kind != .image) continue;
        const payload = item.kind.image;
        try std.testing.expectEqual(box, item.box);
        try std.testing.expectEqual(PREVIEW.source, payload.source.?);
        try std.testing.expectEqual(0.25, payload.uv.x);
        try std.testing.expectEqual(0.5, payload.uv.width);
        try std.testing.expectEqualStrings(PREVIEW.alt, frame.bytes(payload.fallback.?.text));
        return;
    }
    return error.MissingPreview;
}

test "ymui attachment: rich cards keep independent pointer actions" {
    const frame_metrics: metrics.Metrics = .pixels(.{ .width = 320, .height = 240 }, 1);
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var setup: Testing = .init(gpa, frame_metrics);
    defer setup.deinit();
    var result: attachment.Result = .{};
    var screen: Screen = .{
        .result = &result,
        .interactive = true,
        .state = .failed,
        .variant = .card,
        .preview = PREVIEW,
        .content = .{ .draw = content },
    };
    _ = try setup.settle(ctx, screen);
    try setup.click_tag(ctx, "attachment_retry");
    _ = try setup.settle(ctx, screen);
    try std.testing.expectEqual(attachment.Result{ .retried = true }, result);
    try setup.click_tag(ctx, "attachment_remove");
    _ = try setup.settle(ctx, screen);
    try std.testing.expectEqual(attachment.Result{ .removed = true }, result);
    try setup.click_tag(ctx, "attachment_preview");
    _ = try setup.settle(ctx, screen);
    try std.testing.expectEqual(attachment.Result{ .opened = true }, result);
    screen.disabled = true;
    _ = try setup.settle(ctx, screen);
    try setup.click_tag(ctx, "attachment_preview");
    _ = try setup.settle(ctx, screen);
    try std.testing.expectEqual(attachment.Result{}, result);
}

test "ymui attachment: media card centers the header and ends after one caption line" {
    for ([_]f32{ 1, 2 }) |density| {
        const logical: metrics.Metrics = .pixels(.{ .width = 320, .height = 200 }, 1);
        const ctx = try context.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var setup: Testing = .init(gpa, logical.with_density(density));
        defer setup.deinit();
        var result: attachment.Result = .{};
        const screen: Screen = .{
            .result = &result,
            .name = "color-bands.png",
            .variant = .card,
            .size = null,
            .description = "120 × 60 px",
            .preview = PREVIEW,
            .content = .{ .draw = content, .align_x = .center },
            .interactive = true,
        };
        const frame = try renderer.run_frame(ctx, &setup, screen);
        const card = ctx.box_of(ctx.find_tag("file").?).?;
        const preview = ctx.box_of(ctx.find_tag("attachment_preview").?).?;
        const remove = ctx.box_of(ctx.find_tag("attachment_remove").?).?;
        const slot = ctx.box_of(ctx.find_tag("attachment_content").?).?;
        const title = try text_box(frame, screen.name, .strong, .ui);
        const dimensions = try text_box(frame, "120 × 60 px", .text, .ui);
        const caption = try text_box(frame, "Annotated", .text, .ui);
        const inset = ctx.metrics.gap(.md);
        try std.testing.expectEqual(inset, preview.x - card.x);
        try std.testing.expectEqual(inset, preview.y - card.y);
        try std.testing.expectEqual(inset, remove.y - card.y);
        try std.testing.expectEqual(ctx.metrics.gap(.xs), right(card) - right(remove));
        try std.testing.expectEqual(ctx.metrics.gap(.picker_tail), bottom(card) - bottom(slot));
        try std.testing.expectEqual(right(preview) + ctx.metrics.gap(.sm), title.x);
        try std.testing.expectEqual(ctx.metrics.gap(.sm), remove.x - right(title));
        try std.testing.expectEqual(title.x, dimensions.x);
        try std.testing.expectEqual(bottom(title), dimensions.y);
        const details_center = (title.y + bottom(dimensions)) / 2;
        try std.testing.expectApproxEqAbs(preview.center().y, details_center, 0.5);
        try std.testing.expectApproxEqAbs(card.center().x, caption.center().x, 0.5);
        try std.testing.expectEqual(caption.height, slot.height);
        try std.testing.expectEqual(ctx.metrics.gap(.sm), slot.y - bottom(preview));
    }
}

test "ymui attachment: failed card fits the name and shows only Remove" {
    for ([_]f32{ 1, 2 }) |density| {
        const logical: metrics.Metrics = .pixels(.{ .width = 320, .height = 200 }, 1);
        const ctx = try context.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var setup: Testing = .init(gpa, logical.with_density(density));
        defer setup.deinit();
        var result: attachment.Result = .{};
        const screen: Screen = .{
            .result = &result,
            .variant = .card,
            .state = .failed,
            .name = "notes.txt",
            .size = null,
            .interactive = true,
            .retryable = false,
        };
        const frame = try renderer.run_frame(ctx, &setup, screen);
        const card = ctx.box_of(ctx.find_tag("file").?).?;
        const remove = ctx.box_of(ctx.find_tag("attachment_remove").?).?;
        const badge = ctx.box_of(ctx.find_tag("attachment_failed").?).?;
        const icon = try text_box(frame, command.Icon.file.glyph(), .muted, .ui);
        const title = try text_box(frame, screen.name, .strong, .ui);
        const close = try icon_box(frame, .close);
        const inset = ctx.metrics.gap(.md);
        try std.testing.expectEqual(null, ctx.find_tag("attachment_retry"));
        const leading = ctx.metrics.gap(.toolbar_pad);
        const trailing = ctx.metrics.gap(.xs);
        try std.testing.expectEqual(leading, icon.x - card.x);
        try std.testing.expectEqual(ctx.metrics.gap(.picker_tail), remove.y - card.y);
        try std.testing.expectEqual(trailing, right(card) - right(remove));
        try std.testing.expectEqual(inset, bottom(card) - bottom(badge));
        try std.testing.expectEqual(ctx.metrics.gap(.sm), badge.y - bottom(remove));
        const gap = ctx.metrics.gap(.sm);
        try std.testing.expectEqual(gap, title.x - right(icon));
        try std.testing.expectEqual(gap, remove.x - right(title));
        const width = leading + trailing + icon.width + title.width + remove.width + 2 * gap;
        try std.testing.expectEqual(width, card.width);
        try std.testing.expectApproxEqAbs(remove.center().y, title.center().y, 0.5);
        try std.testing.expectApproxEqAbs(remove.center().y, icon.center().y, 0.5);
        try std.testing.expectApproxEqAbs(card.center().x, badge.center().x, 0.5);
        try std.testing.expect(remove.contains(close.center()));
        try setup.click_tag(ctx, "attachment_remove");
        _ = try setup.settle(ctx, screen);
        try std.testing.expectEqual(attachment.Result{ .removed = true }, result);
    }
}

fn icon_box(frame: command.Frame, icon: command.Icon) !metrics.Rect {
    for (frame.commands) |item| {
        const data = frame.user_data(&item) orelse continue;
        if (item.kind == .text and data.icon == icon) return item.box;
    }
    return error.IconNotFound;
}

fn right(box: metrics.Rect) f32 {
    return box.x + box.width;
}

fn bottom(box: metrics.Rect) f32 {
    return box.y + box.height;
}

fn text_box(
    frame: command.Frame,
    label: []const u8,
    color: command.ColorToken,
    role: metrics.TextRole,
) !metrics.Rect {
    for (frame.commands) |item| {
        if (item.kind != .text) continue;
        if (!std.mem.eql(u8, label, frame.bytes(item.kind.text.text))) continue;
        const data = frame.user_data(&item) orelse continue;
        try std.testing.expectEqual(color, data.color);
        try std.testing.expectEqual(role, data.role);
        return item.box;
    }
    return error.LabelNotFound;
}

test "chip icon size: attachment chip uses CHIP_ICON_SIZE for its icon" {
    const badge = @import("badges.zig");
    const expected = badge.CHIP_ICON_SIZE.pixels(.file);
    const frame_metrics: metrics.Metrics = .pixels(.{ .width = 320, .height = 120 }, 1);
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var setup: Testing = .init(gpa, frame_metrics);
    defer setup.deinit();
    var result: attachment.Result = .{};
    const screen: Screen = .{
        .result = &result,
        .variant = .chip,
    };
    _ = try setup.settle(ctx, screen);
    const frame = try renderer.run_frame(ctx, &setup, screen);
    const file_rect = try icon_box(frame, .file);
    try std.testing.expectEqual(expected, file_rect.width);
    try std.testing.expectEqual(expected, file_rect.height);
}
