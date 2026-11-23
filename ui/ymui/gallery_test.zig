//! The gallery in both metric sets: golden frames, and the conformance check: one script of keys
//! and clicks by tag runs with the cell metrics and with the pixel metrics, and the focus order,
//! the actions and the visible text in reading order are equal. Only the boxes differ.

const std = @import("std");
const metrics = @import("metrics.zig");
const context = @import("context.zig");
const gallery_file = @import("gallery.zig");
const conformance = @import("conformance.zig");
const Testing = @import("testing.zig").Testing;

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
    try expect_golden(cell_metrics, @embedFile("testdata/gallery_cells.txt"));
}

test "ymui gallery: the golden frame in pixels" {
    for ([_]f32{ 1, 2 }) |density| {
        const golden = @embedFile("testdata/gallery_pixels.txt");
        try expect_golden(pixel_metrics.with_density(density), golden);
    }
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
        const frame = try @import("renderer.zig").run_frame(ctx, &t, &gallery);
        // The transparent controls have hit boxes even where they paint no background.
        const targets = [_]struct { []const u8, f32, f32, f32, f32 }{
            .{ "save", 4, 41, 56, 28 },      .{ "cancel", 68, 41, 72, 28 },
            .{ "off", 148, 45, 68, 20 },     .{ "add", 224, 41, 28, 28 },
            .{ "wrap", 4, 77, 124, 20 },     .{ "compact", 136, 77, 100, 20 },
            .{ "mode", 4, 105, 160, 28 },    .{ "name", 4, 141, 1392, 28 },
            .{ "notes", 4, 177, 1392, 60 },  .{ "item_1", 4, 245, 1392, 28 },
            .{ "item_2", 4, 273, 1392, 28 }, .{ "item_3", 4, 301, 1392, 28 },
        };
        for (targets) |target| {
            const tag, const x, const y, const width, const height = target;
            const id = ctx.find_tag(tag) orelse return error.TagNotFound;
            const box = ctx.box_of(id) orelse return error.BoxNotFound;
            const expected: metrics.Rect = .{ .x = x, .y = y, .width = width, .height = height };
            try std.testing.expectEqual(expected, box);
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
