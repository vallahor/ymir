//! Keep the new gallery fixture separate from the original gallery goldens.
const std = @import("std");
const context = @import("ymui").context;
const GalleryKit = @import("gallery_kit.zig");
const Gallery = @import("gallery.zig").Gallery;
const Metrics = @import("ymui").metrics.Metrics;
const Testing = @import("ymui").testing.Testing;
const command = @import("ymui").command;
const renderer = @import("ymui").renderer;

const gpa = std.testing.allocator;
const FIXTURE = @embedFile("../testdata/gallery_wave7.txt");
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

// A label is text with a letter or a digit: a terminal draws bars and marks with other glyphs.
test "ymui gallery: no page writes a label in the accent fill color" {
    var labels: u32 = 0;
    for ([_]Metrics{ .cells(110, 40), .pixels(.{ .width = 1280, .height = 800 }, 1) }) |metrics| {
        for (std.enums.values(GalleryKit.Page)) |page| {
            const ctx = try context.Context.create(gpa, .{ .reduce_motion = true });
            defer ctx.destroy(gpa);
            var recording: Testing = .init(gpa, metrics);
            defer recording.deinit();
            var gallery: Gallery = .{ .kit = .{ .page = page } };
            _ = try recording.settle(ctx, &gallery);
            var lines = std.mem.tokenizeScalar(u8, recording.recorded(), '\n');
            while (lines.next()) |line| {
                const key = " color=accent \"";
                const start = std.mem.find(u8, line, key) orelse continue;
                if (std.mem.find(u8, line, " icon=") != null) continue;
                const tail = line[start + key.len ..];
                const end = std.mem.findScalar(u8, tail, '"') orelse return error.BadRecord;
                for (tail[0..end]) |byte| {
                    if (!std.ascii.isAlphanumeric(byte)) continue;
                    std.debug.print("page {t}: {s}\n", .{ page, line });
                    labels += 1;
                    break;
                }
            }
        }
    }
    try std.testing.expectEqual(0, labels);
}

test "ymui wave8 arrangement: card insets, slide centering and disabled action paint" {
    for ([_]f32{ 1, 2 }) |density| {
        const metrics: Metrics = .pixels(.{ .width = 1280, .height = 800 }, density);
        const ctx = try context.Context.create(gpa, .{ .reduce_motion = true });
        defer ctx.destroy(gpa);
        var recording: Testing = .init(gpa, metrics);
        defer recording.deinit();
        var gallery: Gallery = .{ .kit = .{ .page = .arrangement } };
        _ = try recording.settle(ctx, &gallery);
        const frame = try renderer.run_frame(ctx, &recording, &gallery);
        const theme = ctx.options.theme;
        for ([_][]const u8{ "Notes", "Tasks" }) |title| {
            const label = try text_command(frame, title);
            const card = try fill_behind(frame, label, theme.rgba(.surface));
            try std.testing.expectEqual(metrics.gap(.lg), label.box.x - card.box.x);
        }
        const plan = try text_command(frame, "Plan");
        const slide = try fill_behind(frame, plan, theme.rgba(.raised));
        try std.testing.expectApproxEqAbs(slide.box.center().y, plan.box.center().y, 0.5);
        try std.testing.expect(plan.box.y >= slide.box.y + metrics.gap(.section_pad));
        const next = try text_command(frame, "Next");
        const fill = try fill_behind(frame, next, theme.rgba(.selection));
        try std.testing.expectEqual(theme.rgba(.text), next.kind.text.color);
        const contrast = luminance(next.kind.text.color) / luminance(fill.kind.rectangle.color);
        try std.testing.expect(contrast >= 4.5);
        _ = try text_command(frame, "Answer required");
    }
}

fn text_command(frame: command.Frame, label: []const u8) !command.Command {
    for (frame.commands) |item| {
        if (item.kind != .text) continue;
        if (std.mem.eql(u8, frame.bytes(item.kind.text.text), label)) return item;
    }
    return error.MissingLabel;
}

/// The last rectangle of `color` under the label: the innermost one, since a box paints after
/// its parent. A theme can give the page and a card the same color (Targino: surface and
/// background are both #121112), so the first match can be the page, not the card.
fn fill_behind(frame: command.Frame, label: command.Command, color: command.Rgba) !command.Command {
    var found: ?command.Command = null;
    for (frame.commands) |item| {
        if (item.kind != .rectangle) continue;
        if (!std.meta.eql(color, item.kind.rectangle.color)) continue;
        if (item.box.contains(label.box.center())) found = item;
    }
    return found orelse error.MissingFill;
}

fn luminance(color: command.Rgba) f64 {
    const weights = [_]f64{ 0.2126, 0.7152, 0.0722 };
    var biased: f64 = 0.05; // The offset keeps the contrast ratio defined for black.
    for ([_]u8{ color.r, color.g, color.b }, weights) |byte, weight| {
        const scaled = @as(f64, @floatFromInt(byte)) / 255;
        const gamma = (scaled + 0.055) / 1.055;
        const linear = if (scaled <= 0.04045) scaled / 12.92 else std.math.pow(f64, gamma, 2.4);
        biased += weight * linear;
    }
    return biased;
}
