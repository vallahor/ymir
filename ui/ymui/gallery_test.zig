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
    try expect_golden(pixel_metrics, @embedFile("testdata/gallery_pixels.txt"));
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
