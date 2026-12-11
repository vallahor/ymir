//! The conformance check (14-tui.md section 8, G-R1 of the GUI): one script of keys and clicks
//! by tag runs the gallery on a renderer, and its trace must equal the trace of the cell run.
//! The trace holds, after each step, the focus, the ring and the visible text in reading
//! order, then the actions and the typed text. Only the boxes differ between renderers, so a
//! renderer with the testing metrics and a real one (the GUI's pixels) give the same trace.

const std = @import("std");
const context = @import("context.zig");
const renderer = @import("renderer.zig");
const event = @import("event.zig");
const command = @import("command.zig");
const gallery_file = @import("gallery.zig");
const testing_file = @import("testing.zig");

const Context = context.Context;
const Gallery = gallery_file.Gallery;
const Script = testing_file.Script;

/// The trace of the gallery script with the cell metrics.
pub const gallery_trace = @embedFile("testdata/gallery_script.txt");
/// What the script copies to the clipboard.
pub const gallery_clipboard = "one\ntwo\nthree";

pub const Step = union(enum) {
    tab,
    shift_tab,
    click: []const u8,
    key: event.KeyCode,
    ctrl: u21,
    write: []const u8,
    paste: []const u8,
    wheel: struct { tag: []const u8, lines: f32 },
};

pub const gallery_script = [_]Step{
    .tab,                                          .tab,                    .tab,                        .{ .key = .enter },         .tab,                 .tab,                       .{ .write = " " }, .tab,                 .{ .write = " " },
    .tab,                                          .tab,                    .{ .key = .right },          .{ .key = .right },         .tab,                 .{ .write = "Ana" },        .{ .key = .left }, .{ .paste = "b\nc" }, .{ .key = .enter },
    .tab,                                          .{ .write = "one" },     .{ .key = .enter },          .{ .paste = "two\nthree" }, .{ .key = .up },      .{ .ctrl = 'a' },           .{ .ctrl = 'c' },  .shift_tab,           .{ .click = "item_2" },
    .{ .wheel = .{ .tag = "items", .lines = 3 } }, .{ .click = "item_6" },  .{ .click = "toast_close" }, .{ .click = "save" },       .{ .click = "menu" }, .{ .click = "open_modal" }, .tab,              .tab,                 .tab,
    .{ .key = .enter },                            .{ .click = "compact" }, .{ .click = "off" },         .{ .key = .escape },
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

/// The events of one step, for the next frame.
fn push_step(script: *Script, ctx: *const Context, step: Step) !void {
    switch (step) {
        .tab => try script.press_key(.tab, .{}),
        .shift_tab => try script.press_key(.tab, .{ .shift = true }),
        .click => |tag| try script.click_tag(ctx, tag),
        .key => |code| try script.press_key(code, .{}),
        .ctrl => |codepoint| try script.push(.{ .key = .{
            .code = .codepoint,
            .codepoint = codepoint,
            .mods = .{ .ctrl = true },
        } }),
        .write => |text| try script.write_text(text),
        .paste => |text| try script.paste(text),
        .wheel => |wheel| try script.push(.{ .wheel = .{
            .position = try Script.center_of(ctx, wheel.tag),
            .delta = .{ .x = 0, .y = wheel.lines },
        } }),
    }
}

/// Runs the gallery script on `r`, whose events come from `script` (a `Testing` or a
/// `Driver`), and writes the trace.
pub fn run_gallery(ctx: *Context, r: anytype, script: *Script, writer: *std.Io.Writer) !void {
    var gallery: Gallery = .{};
    _ = try testing_file.settle_frames(ctx, r, &gallery);
    for (gallery_script, 0..) |step, index| {
        try push_step(script, ctx, step);
        _ = try testing_file.settle_frames(ctx, r, &gallery);
        const frame = try renderer.run_frame(ctx, r, &gallery);
        const focus = ctx.tag_of(ctx.focus) orelse "";
        const ring = ctx.tabs.visible;
        try writer.print("step {d} {t} focus={s} ring={}\n", .{ index, step, focus, ring });
        try write_text(&frame, writer);
    }
    try writer.writeAll("actions");
    for (gallery.log()) |action| try writer.print(" {t}", .{action});
    try writer.print("\nname {s}\nnotes {f}\n", .{
        gallery.name_bytes[0..gallery.name_len],
        std.json.fmt(gallery.notes_bytes[0..gallery.notes_len], .{}),
    });
}

/// The first line (from 1) where two traces differ, or null when they are equal.
pub fn first_difference(expected: []const u8, actual: []const u8) ?u32 {
    var expected_lines = std.mem.splitScalar(u8, expected, '\n');
    var actual_lines = std.mem.splitScalar(u8, actual, '\n');
    var line: u32 = 1;
    // Each pass takes one line of each; the shorter text ends the loop.
    while (line < std.math.maxInt(u32)) : (line += 1) {
        const want = expected_lines.next();
        const got = actual_lines.next();
        if (want == null and got == null) return null;
        if (want == null or got == null) return line;
        if (!std.mem.eql(u8, want.?, got.?)) return line;
    }
    return line;
}

test "ymui conformance: the first different line" {
    try std.testing.expectEqual(null, first_difference("a\nb\n", "a\nb\n"));
    try std.testing.expectEqual(2, first_difference("a\nb\n", "a\nc\n"));
    try std.testing.expectEqual(3, first_difference("a\nb\n", "a\nb\nc"));
    try std.testing.expectEqual(1, first_difference("", "x"));
}
