//! The gallery in both metric sets: golden frames, and the conformance check: one script of keys
//! and clicks by tag runs with the cell metrics and with the pixel metrics, and the focus order,
//! the actions and the visible text in reading order are equal. Only the boxes differ.

const std = @import("std");
const metrics = @import("metrics.zig");
const context = @import("context.zig");
const renderer = @import("renderer.zig");
const event = @import("event.zig");
const command = @import("command.zig");
const gallery_file = @import("gallery.zig");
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

const Step = union(enum) {
    tab,
    shift_tab,
    click: []const u8,
    key: event.KeyCode,
    ctrl: u21,
    write: []const u8,
    paste: []const u8,
    wheel: struct { tag: []const u8, lines: f32 },
};

const script = [_]Step{
    .tab,                                          .tab,                    .tab,                        .{ .key = .enter },         .tab,                 .tab,                       .{ .write = " " }, .tab,                 .{ .write = " " },
    .tab,                                          .tab,                    .{ .key = .right },          .{ .key = .right },         .tab,                 .{ .write = "Ana" },        .{ .key = .left }, .{ .paste = "b\nc" }, .{ .key = .enter },
    .tab,                                          .{ .write = "one" },     .{ .key = .enter },          .{ .paste = "two\nthree" }, .{ .key = .up },      .{ .ctrl = 'a' },           .{ .ctrl = 'c' },  .shift_tab,           .{ .click = "item_2" },
    .{ .wheel = .{ .tag = "items", .lines = 3 } }, .{ .click = "item_6" },  .{ .click = "toast_close" }, .{ .click = "save" },       .{ .click = "menu" }, .{ .click = "open_modal" }, .tab,              .tab,                 .tab,
    .{ .key = .enter },                            .{ .click = "compact" }, .{ .click = "off" },         .{ .key = .escape },
};

/// What a run of the script shows; equal for both metric sets.
const Trace = struct {
    text: std.Io.Writer.Allocating,
    clipboard: std.ArrayList(u8) = .empty,

    fn deinit(trace: *Trace) void {
        trace.text.deinit();
        trace.clipboard.deinit(gpa);
    }
};

/// The texts of a frame in command order (the reading order of the layout), one per line.
fn write_text(frame: *const command.Frame, writer: *std.Io.Writer) !void {
    for (frame.commands) |item| {
        switch (item.kind) {
            .text => |text| try writer.print("{f}\n", .{std.json.fmt(frame.bytes(text.text), .{})}),
            else => {},
        }
    }
}

fn run_script(frame_metrics: Metrics) !Trace {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, frame_metrics);
    defer t.deinit();
    var trace: Trace = .{ .text = .init(gpa) };
    errdefer trace.deinit();
    const writer = &trace.text.writer;
    var gallery: Gallery = .{};
    _ = try t.settle(ctx, &gallery);
    for (script, 0..) |step, index| {
        switch (step) {
            .tab => try t.press_key(.tab, .{}),
            .shift_tab => try t.press_key(.tab, .{ .shift = true }),
            .click => |tag| try t.click_tag(ctx, tag),
            .key => |code| try t.press_key(code, .{}),
            .ctrl => |codepoint| try t.push(.{ .key = .{ .code = .codepoint, .codepoint = codepoint, .mods = .{ .ctrl = true } } }),
            .write => |text| try t.write_text(text),
            .paste => |text| try t.paste(text),
            .wheel => |wheel| try t.push(.{ .wheel = .{
                .position = try Testing.center_of(ctx, wheel.tag),
                .delta = .{ .x = 0, .y = wheel.lines },
            } }),
        }
        _ = try t.settle(ctx, &gallery);
        const frame = try renderer.run_frame(ctx, &t, &gallery);
        const focus = ctx.tag_of(ctx.focus) orelse "";
        try writer.print("step {d} {t} focus={s} ring={}\n", .{ index, step, focus, ctx.tabs.visible });
        try write_text(&frame, writer);
    }
    try writer.writeAll("actions");
    for (gallery.log()) |action| try writer.print(" {t}", .{action});
    try writer.print("\nname {s}\nnotes {f}\n", .{
        gallery.name_bytes[0..gallery.name_len],
        std.json.fmt(gallery.notes_bytes[0..gallery.notes_len], .{}),
    });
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
    try std.testing.expectEqualStrings(@embedFile("testdata/gallery_script.txt"), cells.text.written());
    try std.testing.expectEqualStrings("one\ntwo\nthree", cells.clipboard.items);
}
