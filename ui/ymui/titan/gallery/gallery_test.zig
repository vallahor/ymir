//! The gallery in both metric sets: golden frames, and the conformance check: one script of keys
//! and clicks by tag runs with the cell metrics and with the pixel metrics, and the focus order,
//! the actions and the visible text in reading order are equal. Only the boxes differ.

const std = @import("std");
const metrics = @import("ymui").metrics;
const context = @import("ymui").context;
const gallery_file = @import("gallery.zig");
const conformance = @import("conformance.zig");
const Testing = @import("ymui").testing.Testing;

const Context = context.Context;
const Metrics = metrics.Metrics;
const Gallery = gallery_file.Gallery;
const gpa = std.testing.allocator;

const cell_metrics: Metrics = .cells(64, 32);
const pixel_metrics: Metrics = .pixels(.{ .width = 720, .height = 560 }, 1);

fn expect_golden(frame_metrics: Metrics, golden: []const u8) !void {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, frame_metrics);
    defer t.deinit();
    var gallery: Gallery = .{};
    _ = try t.settle(ctx, &gallery);
    try std.testing.expectEqualStrings(golden, t.recorded());
}

test "ymui gallery: the golden frame in cells" {
    try expect_golden(cell_metrics, @embedFile("../testdata/gallery_cells.txt"));
}

test "ymui gallery: the golden frame in pixels" {
    // Vertical field insets use physical pixels; side insets use logical points.
    try expect_golden(pixel_metrics, @embedFile("../testdata/gallery_pixels.txt"));
    const golden_2x = @embedFile("../testdata/gallery_pixels_2x.txt");
    try expect_golden(pixel_metrics.with_density(2), golden_2x);
}

test "ymui gallery: both text button hit boxes contain the full horizontal insets" {
    const logical: Metrics = .pixels(.{ .width = 1400, .height = 900 }, 1);
    for ([_]f32{ 1, 2 }) |density| {
        const ctx = try Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var t: Testing = .init(gpa, logical.with_density(density));
        defer t.deinit();
        var gallery: Gallery = .{};
        _ = try t.settle(ctx, &gallery);
        const frame = try @import("ymui").renderer.run_frame(ctx, &t, &gallery);
        // The transparent controls have hit boxes even where they paint no background.
        const Target = struct { []const u8, f32, f32, f32, f32 };
        const controls = [_]Target{
            .{ "save", 24, 122, 56, 28 },  .{ "cancel", 90, 122, 72, 28 },
            .{ "off", 172, 122, 48, 28 },  .{ "add", 230, 124, 24, 24 },
            .{ "wrap", 24, 168, 124, 20 }, .{ "compact", 158, 171, 69, 14 },
            .{ "mode", 24, 202, 160, 28 },
        };
        // The field inset is 6 physical pixels, so the fields and the rows below them move.
        const rows_1x = [_]Target{
            .{ "name", 24, 236, 1352, 28 },   .{ "notes", 24, 270, 1352, 60 },
            .{ "item_1", 24, 336, 1336, 32 }, .{ "item_2", 24, 368, 1336, 32 },
            .{ "item_3", 24, 400, 1336, 32 },
        };
        const rows_2x = [_]Target{
            .{ "name", 24, 236, 1352, 22 },   .{ "notes", 24, 264, 1352, 54 },
            .{ "item_1", 24, 324, 1336, 32 }, .{ "item_2", 24, 356, 1336, 32 },
            .{ "item_3", 24, 388, 1336, 32 },
        };
        const rows: []const Target = if (density == 1) &rows_1x else &rows_2x;
        for ([_][]const Target{ &controls, rows }) |targets| {
            for (targets) |target| {
                const tag, const x, const y, const width, const height = target;
                const id = ctx.find_tag(tag) orelse return error.TagNotFound;
                const box = ctx.box_of(id) orelse return error.BoxNotFound;
                const rect: metrics.Rect = .{ .x = x, .y = y, .width = width, .height = height };
                try std.testing.expectEqual(rect, box);
            }
        }
        for ([_][]const u8{ "save", "cancel" }, [_][]const u8{ "Save", "Cancel" }) |tag, label| {
            const id = ctx.find_tag(tag) orelse return error.TagNotFound;
            const box = ctx.box_of(id) orelse return error.BoxNotFound;
            try std.testing.expectEqual(28, box.height);
            for (frame.commands) |item| {
                if (item.kind != .text) continue;
                if (!std.mem.eql(u8, frame.bytes(item.kind.text.text), label)) continue;
                try std.testing.expectEqual(12, item.box.x - box.x);
                try std.testing.expectEqual(12, box.x + box.width - item.box.x - item.box.width);
                try std.testing.expectEqual(box.center().y, item.box.center().y);
                break;
            } else return error.LabelNotFound;
        }
    }
}

// A source-side record: use the resolved drawing commands, not style declarations or a bitmap.
fn record_control(
    writer: *std.Io.Writer,
    frame: *const @import("ymui").command.Frame,
    box: metrics.Rect,
    id: @import("ymui").id.Id,
    children: bool,
) !void {
    for (frame.commands) |*item| {
        const data = frame.user_data(item) orelse continue;
        if (data.id != id) {
            if (!children or !box.contains(item.box.center())) continue;
            if (item.box.width > box.width or item.box.height > box.height) continue;
        }
        const color = switch (item.kind) {
            .rectangle => |fill| fill.color,
            .border => |stroke| stroke.color,
            else => continue,
        };
        try writer.print(" {t}:#{x:0>2}{x:0>2}{x:0>2}{x:0>2}", .{
            item.kind, color.r, color.g, color.b, color.a,
        });
        if (item.kind == .border) {
            const sides = item.kind.border.width;
            try std.testing.expectEqual(sides.left, sides.right);
            try std.testing.expectEqual(sides.left, sides.top);
            try std.testing.expectEqual(sides.left, sides.bottom);
            try writer.print("/{d}", .{sides.left});
        }
    }
    try writer.writeByte('\n');
}

test "ymui gallery: resolved control paint in normal, hot and keyboard focus states" {
    const Layer = enum { page, popup, modal, toast };
    const targets = [_]struct { []const u8, Layer }{
        .{ "save", .page },   .{ "cancel", .page },     .{ "off", .page },
        .{ "add", .page },    .{ "menu", .page },       .{ "close", .page },
        .{ "wrap", .page },   .{ "compact", .page },    .{ "mode", .page },
        .{ "name", .page },   .{ "notes", .page },      .{ "item_1", .page },
        .{ "item_2", .page }, .{ "menu_card", .popup }, .{ "copy", .popup },
        .{ "modal", .modal }, .{ "modal_ok", .modal },  .{ "modal_cancel", .modal },
        .{ "toast", .toast },
    };
    for ([_]f32{ 1, 2 }) |density| {
        var record: std.Io.Writer.Allocating = .init(gpa);
        defer record.deinit();
        for (targets) |target| {
            const tag, const layer = target;
            // The record holds the colors of this theme; the default theme is Targino.
            const ctx = try Context.create(gpa, .{
                .theme = @import("ymui").themes.theme(.catppuccin_mocha),
                .reduce_motion = true,
            });
            defer ctx.destroy(gpa);
            var t: Testing = .init(gpa, pixel_metrics.with_density(density));
            defer t.deinit();
            var gallery: Gallery = .{ .menu_open = layer == .popup, .modal_open = layer == .modal };
            _ = try t.settle(ctx, &gallery);
            const id = ctx.find_tag(tag) orelse return error.TagNotFound;
            const State = enum { normal, hot, focus };
            for (std.enums.values(State)) |state| {
                switch (state) {
                    .normal => {},
                    .hot => try t.move_to(ctx, tag),
                    .focus => {
                        try t.push(.{ .motion = .{ .position = .{ .x = 0, .y = 0 } } });
                        ctx.focus_from_keyboard(id, @src());
                    },
                }
                _ = try t.settle(ctx, &gallery);
                const frame = try @import("ymui").renderer.run_frame(ctx, &t, &gallery);
                const box = ctx.box_of(id) orelse return error.BoxNotFound;
                const children = for (frame.data) |data| {
                    if (data.id == id) {
                        break data.semantic == .toggle or data.semantic == .segmented;
                    }
                } else false;
                try record.writer.print("{s} {t}", .{ tag, state });
                try record_control(&record.writer, &frame, box, id, children);
            }
        }
        const expected = @embedFile("../testdata/gallery_styles.txt");
        try std.testing.expectEqualStrings(expected, record.written());
    }
}

const ChatGallery = @import("gallery_kit.zig");
const Button = @import("../controls/kit_button.zig");

// no reference test: `git grep -i 'add message' a0301b53d -- '*_test.odin'` finds none
test "ymui gallery chat: Add message uses standard button insets" {
    const logical: Metrics = .pixels(.{ .width = 1280, .height = 800 }, 1);
    for ([_]f32{ 1, 2 }) |density| {
        const ctx = try Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var setup: Testing = .init(gpa, logical.with_density(density));
        defer setup.deinit();
        var chat: ChatGallery = .{ .page = .chat };
        _ = try setup.settle(ctx, &chat);
        const frame = try @import("ymui").renderer.run_frame(ctx, &setup, &chat);
        const label = try label_box(ctx, "Add message");
        var icon: ?metrics.Rect = null;
        var button: ?metrics.Rect = null;
        for (frame.commands) |item| {
            const data = frame.user_data(&item) orelse continue;
            if (item.kind == .text and data.icon == .plus) icon = item.box;
            if (item.kind != .rectangle or data.semantic != .button) continue;
            if (std.mem.eql(u8, frame.bytes(data.label), "Add message")) button = item.box;
        }
        const box = button orelse return error.BoxNotFound;
        const glyph = icon orelse return error.LabelNotFound;
        // A framed button adds its resting border to the side padding (f705cf4e), so the
        // clear inset inside the stroke stays gap(.md).
        const resting = ctx.options.theme.style_of(Button.Variant.secondary.style()).border;
        const stroke: f32 = @floatFromInt(ctx.metrics.border(resting));
        const inset = ctx.metrics.gap(.md) + stroke;
        try std.testing.expectEqual(inset, glyph.x - box.x);
        try std.testing.expectEqual(inset, box.x + box.width - label.x - label.width);
        try std.testing.expectEqual(ctx.metrics.control_height(.medium), box.height);
        try std.testing.expectApproxEqAbs(box.center().y, label.center().y, 0.5);
    }
}

test "ymui gallery chat: a sent bubble does not draw a detached tail" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var setup: Testing = .init(gpa, .pixels(.{ .width = 1280, .height = 800 }, 1));
    defer setup.deinit();
    var chat: ChatGallery = .{ .page = .chat };
    _ = try setup.settle(ctx, &chat);
    const frame = try @import("ymui").renderer.run_frame(ctx, &setup, &chat);
    const body = try label_box(ctx, "Check the upload, please.");
    const status = try label_box(ctx, "Sent");
    var bubble: ?metrics.Rect = null;
    for (frame.commands) |item| {
        if (item.kind == .text) {
            const words = frame.bytes(item.kind.text.text);
            try std.testing.expect(!std.mem.eql(u8, words, "◢"));
            try std.testing.expect(!std.mem.eql(u8, words, "◣"));
        }
        if (item.kind != .rectangle) continue;
        const data = frame.user_data(&item) orelse continue;
        if (data.radius == .bubble and item.box.contains(body.center())) bubble = item.box;
    }
    const box = bubble orelse return error.BoxNotFound;
    try std.testing.expect(body.x >= box.x);
    try std.testing.expect(body.y >= box.y);
    try std.testing.expect(body.x + body.width <= box.x + box.width);
    try std.testing.expect(body.y + body.height <= box.y + box.height);
    try std.testing.expect(status.y >= box.y + box.height);
}

test "ymui gallery chat: the command card frames the right action and result" {
    const logical: Metrics = .pixels(.{ .width = 1280, .height = 800 }, 1);
    for ([_]f32{ 1, 2 }) |density| {
        const ctx = try Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var setup: Testing = .init(gpa, logical.with_density(density));
        defer setup.deinit();
        var chat: ChatGallery = .{ .page = .chat };
        _ = try setup.settle(ctx, &chat);
        const frame = try @import("ymui").renderer.run_frame(ctx, &setup, &chat);
        const card = try tagged_box(ctx, "chat_command_card");
        const copy = try tagged_box(ctx, "chat_copy_command");
        const code = try label_box(ctx, "zig build check");
        const success = try label_box(ctx, "Success");
        const status = try label_box(ctx, "Build check passed");
        const inset = ctx.metrics.gap(.sm);
        try std.testing.expectEqual(inset, card.x + card.width - copy.x - copy.width);
        try std.testing.expectEqual(inset, code.x - card.x);
        try std.testing.expect(copy.y >= card.y);
        try std.testing.expect(copy.y + copy.height <= code.y);
        try std.testing.expect(success.y >= code.y + code.height);
        try std.testing.expectApproxEqAbs(success.center().y, status.center().y, 1);
        try std.testing.expect(status.y + status.height < card.y + card.height);
        const id = ctx.find_tag("chat_command_card").?;
        for (frame.commands) |item| {
            if (item.kind != .border) continue;
            const data = frame.user_data(&item) orelse continue;
            if (data.id != id) continue;
            try std.testing.expectEqual(card, item.box);
            break;
        } else return error.CardBorderNotFound;
    }
}

test "ymui gallery chat: upload glyphs and track share the card insets" {
    const logical: Metrics = .pixels(.{ .width = 1280, .height = 800 }, 1);
    for ([_]f32{ 1, 2 }) |density| {
        const ctx = try Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var setup: Testing = .init(gpa, logical.with_density(density));
        defer setup.deinit();
        var chat: ChatGallery = .{ .page = .chat };
        _ = try setup.settle(ctx, &chat);
        const frame = try @import("ymui").renderer.run_frame(ctx, &setup, &chat);
        const card = try tagged_box(ctx, "chat_attachment");
        const remove = try tagged_box(ctx, "attachment_remove");
        const bar = try tagged_box(ctx, "attachment_progress");
        const name = try label_box(ctx, "notes.txt");
        const size = try label_box(ctx, "4096");
        const unit = try label_box(ctx, "B");
        var file: ?metrics.Rect = null;
        var close: ?metrics.Rect = null;
        for (frame.commands) |item| {
            if (item.kind != .text or !card.contains(item.box.center())) continue;
            const data = frame.user_data(&item) orelse continue;
            if (data.icon == .file) file = item.box;
            if (data.icon == .close) close = item.box;
        }
        const leading = file orelse return error.LabelNotFound;
        const trailing = close orelse return error.LabelNotFound;
        const inset = ctx.metrics.gap(.md);
        const right = card.x + card.width;
        try std.testing.expectEqual(inset, leading.x - card.x);
        try std.testing.expectEqual(inset, right - trailing.x - trailing.width);
        try std.testing.expectEqual(inset, right - remove.x - remove.width);
        try std.testing.expect(leading.x + leading.width < name.x);
        try std.testing.expect(name.x + name.width < remove.x);
        try std.testing.expect(size.y >= remove.y + remove.height);
        const center = (size.x + unit.x + unit.width) / 2;
        try std.testing.expectApproxEqAbs(card.center().x, center, 1);
        try std.testing.expect(bar.y >= size.y + size.height);
        try std.testing.expectEqual(inset, bar.x - card.x);
        try std.testing.expectEqual(inset, right - bar.x - bar.width);
    }
}

test "ymui gallery content: the input add-ons keep independent actions" {
    const logical: Metrics = .pixels(.{ .width = 820, .height = 700 }, 1);
    for ([_]f32{ 1, 2 }) |density| {
        const ctx = try Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var setup: Testing = .init(gpa, logical.with_density(density));
        defer setup.deinit();
        var content: ChatGallery = .{ .page = .content };
        _ = try setup.settle(ctx, &content);
        _ = try label_box(ctx, "oxo");
        _ = try label_box(ctx, "3 chars");
        try setup.click_tag(ctx, "input_clear");
        _ = try setup.settle(ctx, &content);
        try std.testing.expectEqual(0, content.content_addon_length);
        try std.testing.expect(!content.content_addon_submitted);
        _ = try label_box(ctx, "0 chars");
        try setup.click_tag(ctx, "content_addon_menu");
        _ = try setup.settle(ctx, &content);
        try setup.click_tag(ctx, "content_addon_sample");
        _ = try setup.settle(ctx, &content);
        try std.testing.expectEqual(3, content.content_addon_length);
        try std.testing.expect(!content.content_addon_submitted);
        _ = try label_box(ctx, "oxo");
        try setup.click_tag(ctx, "content_addon_submit");
        _ = try setup.settle(ctx, &content);
        try std.testing.expect(content.content_addon_submitted);
        try std.testing.expectEqual(3, content.content_addon_length);
    }
}

test "ymui gallery choices: multi-pick, filter and footer are independent" {
    const m: Metrics = .pixels(.{ .width = 820, .height = 700 }, 1);
    for ([_]f32{ 1, 2 }) |density| {
        const ctx = try Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var t: Testing = .init(gpa, m.with_density(density));
        defer t.deinit();
        var choices: ChatGallery = .{ .page = .choices };
        _ = try t.settle(ctx, &choices);
        _ = try label_box(ctx, "Items: 2");
        try t.click_tag(ctx, "combo_plants");
        _ = try t.settle(ctx, &choices);
        _ = try label_box(ctx, "Trees");
        _ = try label_box(ctx, "Flowers");
        try t.click_tag(ctx, "combo_plants.1");
        _ = try t.settle(ctx, &choices);
        try std.testing.expect(!choices.choice_selection.isSet(1));
        try t.press_key(.down, .{});
        try t.press_key(.enter, .{});
        _ = try t.settle(ctx, &choices);
        try std.testing.expect(choices.choice_selection.isSet(2));
        try std.testing.expectEqual(3, choices.choice_selection.count());
        try std.testing.expect(ctx.find_tag("combo_plants.list") != null);
        try t.click_tag(ctx, "combo_plants.2");
        _ = try t.settle(ctx, &choices);
        try std.testing.expect(!choices.choice_selection.isSet(2));
        try t.write_text("rose");
        _ = try t.settle(ctx, &choices);
        _ = try label_box(ctx, "Flowers");
        try std.testing.expect(ctx.find_tag("combo_plants.0") == null);
        try std.testing.expect(ctx.find_tag("combo_plants.3") != null);
        const before = choices.choice_selection;
        try t.click_tag(ctx, "combo_plants.footer");
        _ = try t.settle(ctx, &choices);
        try std.testing.expect(choices.choice_done);
        try std.testing.expectEqual(before, choices.choice_selection);
        try std.testing.expect(ctx.find_tag("combo_plants.list") == null);
        try std.testing.expectEqual(ctx.find_tag("combo_plants").?, ctx.focus);
        try t.click_tag(ctx, "combo_plants");
        _ = try t.settle(ctx, &choices);
        try std.testing.expectEqual(0, choices.choice_query_len);
        try t.click_tag(ctx, "combo_plants.clear");
        _ = try t.settle(ctx, &choices);
        try std.testing.expectEqual(0, choices.choice_selection.count());
        try std.testing.expect(ctx.find_tag("combo_plants.clear") == null);
        try std.testing.expect(ctx.find_tag("combo_plants.list") == null);
        _ = try label_box(ctx, "Items: 0");
    }
}

test "ymui gallery choices: the select empty state keeps the value and returns focus" {
    const m: Metrics = .pixels(.{ .width = 820, .height = 700 }, 1);
    for ([_]f32{ 1, 2 }) |density| {
        const ctx = try Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var t: Testing = .init(gpa, m.with_density(density));
        defer t.deinit();
        var choices: ChatGallery = .{ .page = .choices };
        _ = try t.settle(ctx, &choices);
        _ = try label_box(ctx, "Current: Dark");
        try t.click_tag(ctx, "select_search_theme");
        _ = try t.settle(ctx, &choices);
        _ = try label_box(ctx, "Standard");
        _ = try label_box(ctx, "Variants");
        try t.click_tag(ctx, "select_search_theme.1");
        _ = try t.settle(ctx, &choices);
        try std.testing.expectEqual(0, choices.choice_theme);
        try t.write_text("qz");
        _ = try t.settle(ctx, &choices);
        _ = try tagged_box(ctx, "select_search_theme.empty");
        try t.press_key(.enter, .{});
        _ = try t.settle(ctx, &choices);
        try std.testing.expectEqual(0, choices.choice_theme);
        try std.testing.expect(ctx.find_tag("select_search_theme.list") != null);
        try t.press_key(.escape, .{});
        _ = try t.settle(ctx, &choices);
        try std.testing.expect(ctx.find_tag("select_search_theme.list") == null);
        try std.testing.expectEqual(ctx.find_tag("select_search_theme").?, ctx.focus);
        _ = try label_box(ctx, "Current: Dark");
        try t.press_key(.down, .{});
        _ = try t.settle(ctx, &choices);
        try std.testing.expectEqual(0, choices.choice_theme_query_len);
        try t.press_key(.down, .{});
        try t.press_key(.enter, .{});
        _ = try t.settle(ctx, &choices);
        try std.testing.expectEqual(2, choices.choice_theme);
        _ = try label_box(ctx, "Current: Dim");
        try t.click_tag(ctx, "select_search_theme.clear");
        _ = try t.settle(ctx, &choices);
        try std.testing.expectEqual(std.math.maxInt(u32), choices.choice_theme);
        try std.testing.expect(ctx.find_tag("select_search_theme.clear") == null);
        _ = try label_box(ctx, "No theme selected");
    }
}

test "ymui gallery forms: the email text and caret share the field center" {
    const logical: Metrics = .pixels(.{ .width = 1280, .height = 800 }, 1);
    for ([_]f32{ 1, 2 }) |density| {
        const ctx = try Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var setup: Testing = .init(gpa, logical.with_density(density));
        defer setup.deinit();
        var forms: ChatGallery = .{ .page = .forms };
        _ = try setup.settle(ctx, &forms);
        const renderer = @import("ymui").renderer;
        const before = try renderer.run_frame(ctx, &setup, &forms);
        const field = try tagged_box(ctx, "forms_email");
        const placeholder = try label_box(ctx, "name@example.com");
        try std.testing.expectApproxEqAbs(field.center().y, placeholder.center().y, 0.5 / density);
        try expect_email_error_center(ctx, &before, density);
        try setup.click_tag(ctx, "forms_email");
        try setup.type_char('a');
        const after = try renderer.run_frame(ctx, &setup, &forms);
        const value = try label_box(ctx, "a");
        const caret = after.extras.caret orelse return error.CaretNotFound;
        try std.testing.expectEqual(placeholder.height, value.height);
        try std.testing.expectApproxEqAbs(placeholder.y, value.y, 0.5 / density);
        try std.testing.expectApproxEqAbs(field.center().y, value.center().y, 0.5 / density);
        try std.testing.expectApproxEqAbs(value.center().y, caret.box.center().y, 0.5 / density);
    }
}

fn expect_email_error_center(
    ctx: *Context,
    frame: *const @import("ymui").command.Frame,
    density: f32,
) !void {
    const label = try label_box(ctx, "Enter a work email address.");
    for (frame.commands) |item| {
        const data = frame.user_data(&item) orelse continue;
        if (item.kind != .text or data.icon != .circle_alert) continue;
        try std.testing.expectApproxEqAbs(label.center().y, item.box.center().y, 0.5 / density);
        return;
    }
    return error.LabelNotFound;
}

test "ymui gallery structure: split pane titles have the card inset" {
    const logical: Metrics = .pixels(.{ .width = 1280, .height = 800 }, 1);
    for ([_]f32{ 1, 2 }) |density| {
        const ctx = try Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var setup: Testing = .init(gpa, logical.with_density(density));
        defer setup.deinit();
        var structure: ChatGallery = .{ .page = .structure };
        _ = try setup.settle(ctx, &structure);
        const first = try tagged_box(ctx, "structure_first_pane");
        const second = try tagged_box(ctx, "structure_second_pane");
        const divider = try tagged_box(ctx, "structure_divider");
        const first_title = try label_box(ctx, "First pane");
        const second_title = try label_box(ctx, "Second pane");
        const inset = ctx.metrics.gap(.md);
        try std.testing.expectEqual(inset, first_title.x - first.x);
        try std.testing.expectEqual(inset, second_title.x - second.x);
        try std.testing.expectEqual(inset, second_title.x - (divider.x + divider.width));
    }
}

test "ymui gallery structure: rich tab content gaps match" {
    const logical: Metrics = .pixels(.{ .width = 1280, .height = 800 }, 1);
    for ([_]f32{ 1, 2 }) |density| {
        const ctx = try Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var setup: Testing = .init(gpa, logical.with_density(density));
        defer setup.deinit();
        var structure: ChatGallery = .{ .page = .structure };
        _ = try setup.settle(ctx, &structure);
        const gap = ctx.metrics.gap(.md);
        const overview = try tagged_box(ctx, "structure_tabs.0");
        const activity = try tagged_box(ctx, "structure_tabs.2");
        const draft = try tagged_box(ctx, "structure_tabs.3");
        const overview_icon = try icon_box(ctx, overview, .folder);
        const draft_icon = try icon_box(ctx, draft, .folder);
        const close = try icon_box(ctx, draft, .close);
        const activity_badge = try rectangle(ctx, activity, 18, .selection);
        const draft_badge = try rectangle(ctx, draft, 18, .selection);
        const overview_text = try label_box(ctx, "Overview");
        const activity_text = try label_box(ctx, "Activity");
        const draft_text = try label_box(ctx, "Draft");
        try std.testing.expectEqual(gap, overview_text.x - (overview_icon.x + overview_icon.width));
        try std.testing.expectEqual(gap, draft_text.x - (draft_icon.x + draft_icon.width));
        try std.testing.expectEqual(
            gap,
            activity_badge.x - (activity_text.x + activity_text.width),
        );
        try std.testing.expectEqual(gap, draft_badge.x - (draft_text.x + draft_text.width));
        try std.testing.expectEqual(gap, close.x - (draft_badge.x + draft_badge.width));
    }
}

fn icon_box(ctx: *Context, area: metrics.Rect, icon: @import("ymui").command.Icon) !metrics.Rect {
    for (ctx.commands.items) |item| {
        if (item.kind != .text or item.data == .none) continue;
        if (!area.contains(item.box.center())) continue;
        if (ctx.data.items[@backingInt(item.data)].icon == icon) return item.box;
    }
    return error.IconNotFound;
}

fn tagged_box(ctx: *Context, tag: []const u8) !metrics.Rect {
    const id = ctx.find_tag(tag) orelse return error.TagNotFound;
    return ctx.box_of(id) orelse error.BoxNotFound;
}

fn label_box(ctx: *Context, label: []const u8) !metrics.Rect {
    for (ctx.commands.items) |item| {
        if (item.kind != .text) continue;
        if (std.mem.eql(u8, label, ctx.event_text(item.kind.text.text))) return item.box;
    }
    return error.LabelNotFound;
}

fn rectangle(
    ctx: *Context,
    area: metrics.Rect,
    width: f32,
    color: @import("ymui").command.ColorToken,
) !metrics.Rect {
    for (ctx.commands.items) |item| {
        if (item.kind != .rectangle or item.data == .none) continue;
        if (!area.contains(item.box.center()) or item.box.width != width) continue;
        if (ctx.data.items[@backingInt(item.data)].color == color) return item.box;
    }
    return error.RectangleNotFound;
}

test "ymui gallery: the knob moves inside its track and the selected segment fits its label" {
    const equal = std.testing.expectEqual;
    for ([_]f32{ 1, 2 }) |density| {
        const ctx = try Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var t: Testing = .init(gpa, pixel_metrics.with_density(density));
        defer t.deinit();
        var gallery: Gallery = .{};
        for ([_]bool{ true, false }) |on| {
            gallery.wrap = on;
            _ = try t.settle(ctx, &gallery);
            const row = try tagged_box(ctx, "wrap");
            const track = try rectangle(ctx, row, 36, if (on) .accent else .border);
            const knob = try rectangle(ctx, track, 16, .strong);
            try equal(20, track.height);
            try equal(16, knob.height);
            try equal(if (on) @as(f32, 18) else 2, knob.x - track.x);
            try equal(2, knob.y - track.y);
        }
        const frame = try tagged_box(ctx, "mode");
        const label = try label_box(ctx, "List");
        const segment = try rectangle(ctx, frame, label.width + 20, .selection);
        try equal(28, frame.height);
        try equal(24, segment.height);
        try equal(2, segment.y - frame.y);
        try equal(2, segment.x - frame.x);
        try equal(10, label.x - segment.x);
    }
}

test "ymui gallery: list, checkbox, menu, and modal at both densities" {
    const equal = std.testing.expectEqual;
    for ([_]f32{ 1, 2 }) |density| {
        const ctx = try Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var t: Testing = .init(gpa, pixel_metrics.with_density(density));
        defer t.deinit();
        var gallery: Gallery = .{};
        _ = try t.settle(ctx, &gallery);
        const save = try tagged_box(ctx, "save");
        const cancel = try tagged_box(ctx, "cancel");
        try equal(24, save.x);
        try equal(10, cancel.x - save.x - save.width);
        const list = try tagged_box(ctx, "item_1");
        try equal(32, list.height);
        try equal(8, (try label_box(ctx, "Item 1")).x - list.x);
        const check = try tagged_box(ctx, "compact");
        try equal(20, (try label_box(ctx, "Compact")).x - check.x);
        try t.click_tag(ctx, "compact");
        _ = try t.settle(ctx, &gallery);
        try std.testing.expect(gallery.compact);
        const mark = try label_box(ctx, @import("ymui").command.Icon.check.glyph());
        try equal(12, mark.width);
        try equal(check.x + 1, mark.x);
        try t.click_tag(ctx, "menu");
        _ = try t.settle(ctx, &gallery);
        const menu = try tagged_box(ctx, "menu_card");
        const row = try tagged_box(ctx, "copy");
        try equal(240, menu.width);
        try equal(138, menu.height); // Five 26-point rows plus 4 at each end.
        try equal(4, row.y - menu.y);
        try equal(26, row.height);
        try equal(10, (try label_box(ctx, "Copy")).x - row.x);
        const hint = try label_box(ctx, "Enter");
        try equal(10, row.x + row.width - hint.x - hint.width);
        try t.click_tag(ctx, "open_modal");
        _ = try t.settle(ctx, &gallery);
        const modal = try tagged_box(ctx, "modal");
        try equal(520, modal.width);
        try equal(18, (try label_box(ctx, "Discard the changes?")).x - modal.x);
        t.frame_metrics.size.width = 400;
        _ = try t.settle(ctx, &gallery);
        try equal(352, (try tagged_box(ctx, "modal")).width);
    }
}

test "ymui gallery: Saved keeps its box and gets one shadow, quiet border and thin close ring" {
    const equal = std.testing.expectEqual;
    for ([_]f32{ 1, 2 }) |density| {
        const ctx = try Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var t: Testing = .init(gpa, pixel_metrics.with_density(density));
        defer t.deinit();
        var gallery: Gallery = .{};
        _ = try t.settle(ctx, &gallery);
        const card = try tagged_box(ctx, "toast");
        const close = try tagged_box(ctx, "toast_close");
        try equal(metrics.Rect{ .x = 324, .y = 508, .width = 380, .height = 36 }, card);
        try equal(metrics.Rect{ .x = 672, .y = 508, .width = 20, .height = 36 }, close);
        try equal(336, (try label_box(ctx, "Saved")).x);
        ctx.focus_from_keyboard(ctx.find_tag("toast_close").?, @src());
        _ = try t.settle(ctx, &gallery);
        var shadows: u32 = 0;
        var outlines: u32 = 0;
        var rings: u32 = 0;
        for (ctx.commands.items, 0..) |item, i| {
            if (item.kind == .custom and item.kind.custom == .popup_shadow) {
                shadows += 1;
                const next = ctx.commands.items[i + 1];
                try std.testing.expect(next.kind == .rectangle);
                try equal(item.data, next.data);
                try equal(card, item.box);
                const shadow = item.kind.custom.popup_shadow;
                try equal(64, shadow.color.a);
                try equal(8, shadow.radius);
                try equal(4, shadow.blur);
                try equal(2, shadow.offset_y);
            }
            if (item.kind != .border) continue;
            if (std.meta.eql(item.box, card)) {
                outlines += 1;
                try equal(ctx.options.theme.rgba(.border_focus), item.kind.border.color);
                try equal(1, item.kind.border.width.left);
            } else if (std.meta.eql(item.box, close)) {
                rings += 1;
                try equal(ctx.options.theme.rgba(.focus), item.kind.border.color);
                try equal(1, item.kind.border.width.left);
            }
        }
        try equal(1, shadows);
        try equal(1, outlines);
        try equal(1, rings);
    }
}

fn expect_measured_rows(frame_metrics: Metrics, compare: bool) !void {
    const ctx = try Context.create(gpa, .{ .view_compare = compare });
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, frame_metrics);
    defer t.deinit();
    var gallery: Gallery = .{};
    _ = try t.settle(ctx, &gallery);
    try t.click_tag(ctx, "menu");
    _ = try t.settle(ctx, &gallery);
    try t.click_tag(ctx, "switch_rows");
    _ = try t.settle(ctx, &gallery);
    try std.testing.expect(gallery.retained_rows);

    // The click frame can still contain the menu that delivered the click.
    _ = try t.settle(ctx, &gallery);
    const built = try gpa.dupe(u8, t.recorded());
    defer gpa.free(built);
    const before = ctx.views.total;
    _ = try t.settle(ctx, &gallery);
    try std.testing.expectEqualStrings(built, t.recorded());
    if (compare) {
        try std.testing.expect(ctx.views.total.compares > before.compares);
    } else {
        try std.testing.expect(ctx.views.total.replays > before.replays);
    }
    try std.testing.expectEqual(3, gallery.row_layouts.last_hits);
    try std.testing.expectEqual(0, gallery.row_layouts.last_measures);
    try std.testing.expect(std.mem.find(u8, built, "\"Retained row 3\"") != null);
    try std.testing.expect(std.mem.find(u8, built, "\"Retained row 4\"") == null);

    try t.push(.{ .wheel = .{
        .position = try Testing.center_of(ctx, "retained_rows"),
        .delta = .{ .x = 0, .y = 2 },
    } });
    _ = try t.settle(ctx, &gallery);
    try std.testing.expect(std.mem.find(u8, t.recorded(), "\"Retained row 1\"") == null);
    try std.testing.expect(std.mem.find(u8, t.recorded(), "\"Retained row 5\"") != null);
    try t.click_tag(ctx, "compact");
    _ = try t.settle(ctx, &gallery);
    try std.testing.expect(std.mem.find(u8, t.recorded(), "\"Row detail\"") == null);
    try std.testing.expect(std.mem.find(u8, t.recorded(), "\"Retained row 6\"") != null);
    try std.testing.expectEqual(0, ctx.views.total.mismatches);
}

test "ymui gallery: measure and replay visible rows in cells and pixels" {
    for ([_]Metrics{ cell_metrics, pixel_metrics }) |frame_metrics| {
        try expect_measured_rows(frame_metrics, false);
        try expect_measured_rows(frame_metrics, true);
    }
}

/// What a run of the script shows; equal for both metric sets.
const Trace = struct {
    text: std.Io.Writer.Allocating,
    clipboard: std.ArrayList(u8) = .empty,

    fn deinit(trace: *Trace) void {
        trace.text.deinit();
        trace.clipboard.deinit(gpa);
    }
};

fn run_script(frame_metrics: Metrics) !Trace {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, frame_metrics);
    defer t.deinit();
    var trace: Trace = .{ .text = .init(gpa) };
    errdefer trace.deinit();
    try conformance.run_gallery(ctx, &t, &t.script, &trace.text.writer);
    try trace.clipboard.appendSlice(gpa, t.clipboard_text());
    return trace;
}

test "ymui gallery: conformance, the same script gives the same focus, actions and text" {
    var cells = try run_script(cell_metrics);
    defer cells.deinit();
    var pixels = try run_script(pixel_metrics);
    defer pixels.deinit();
    try std.testing.expectEqualStrings(cells.text.written(), pixels.text.written());
    try std.testing.expectEqualStrings(cells.clipboard.items, pixels.clipboard.items);
    try std.testing.expectEqualStrings(conformance.gallery_trace, cells.text.written());
    try std.testing.expectEqualStrings(conformance.gallery_clipboard, cells.clipboard.items);
}
