//! Keep the new gallery fixture separate from the original gallery goldens.
const std = @import("std");
const context = @import("context.zig");
const GalleryKit = @import("gallery_kit.zig");
const Gallery = @import("gallery.zig").Gallery;
const Metrics = @import("metrics.zig").Metrics;
const Testing = @import("testing.zig").Testing;

const gpa = std.testing.allocator;
const FIXTURE = @embedFile("testdata/gallery_wave7.txt");
const FIXTURE_BYTES_MAX = 4096;

comptime {
    std.debug.assert(FIXTURE.len <= FIXTURE_BYTES_MAX);
}

test "ymui wave7 gallery: the fixture renders all new pages in cells and pixels" {
    for ([_]Metrics{ .cells(110, 40), .pixels(.{ .width = 1280, .height = 800 }, 1) }) |metrics| {
        var seen: std.EnumSet(GalleryKit.Page) = .empty;
        var rows = std.mem.tokenizeScalar(u8, FIXTURE, '\n');
        while (rows.next()) |row| {
            var fields = std.mem.splitScalar(u8, row, '|');
            const page = std.meta.stringToEnum(GalleryKit.Page, fields.next().?) orelse
                return error.BadGalleryPage;
            try std.testing.expect(!seen.contains(page));
            seen.insert(page);
            const ctx = try context.Context.create(gpa, .{ .reduce_motion = true });
            defer ctx.destroy(gpa);
            var recording: Testing = .init(gpa, metrics);
            defer recording.deinit();
            var gallery: Gallery = .{ .kit = .{ .page = page } };
            _ = try recording.settle(ctx, &gallery);
            try std.testing.expect(ctx.find_tag("gallery_kit") != null);
            var labels: u16 = 0;
            while (fields.next()) |expected| {
                try std.testing.expect(expected.len > 0);
                if (std.mem.find(u8, recording.recorded(), expected) == null) {
                    std.debug.print("Missing {s} on gallery page {t}\n", .{ expected, page });
                    return error.GalleryLabelMissing;
                }
                labels += 1;
            }
            try std.testing.expect(labels > 0);
        }
        const expected: std.EnumSet(GalleryKit.Page) = .initMany(&.{
            .editing, .navigation, .arrangement, .dates, .fields,
        });
        try std.testing.expectEqual(expected, seen);
    }
}
