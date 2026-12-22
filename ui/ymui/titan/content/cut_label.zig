//! One line of text that never widens its parent: cut text ends in "…" and has a tooltip with the
//! full text (D9). `CutLabel.show(ctx, @src(), title, .{ .color = .strong })`.

const std = @import("std");
const command = @import("ymui").command;
const context = @import("ymui").context;
const element = @import("ymui").element;
const id_file = @import("ymui").id;
const metrics = @import("ymui").metrics;
const tooltip = @import("../overlays/tooltip.zig");

const assert = std.debug.assert;
const Context = context.Context;
const Error = context.Error;
const SourceLocation = std.lang.SourceLocation;

const ELLIPSIS = "…";
/// The longest line that shows; a longer text is cut here at any width.
pub const LINE_BYTES_MAX = 512;

pub const Cut = struct {
    text: []const u8,
    cut: bool,
};

pub const Options = struct {
    key: id_file.Key = .none,
    tag: []const u8 = "",
    role: metrics.TextRole = .ui,
    color: command.ColorToken = .text,
    mods: metrics.Modifiers = .{},
    /// `grow` takes the free space of the row; a fixed width makes a column.
    width: element.Sizing = .grow,
    align_x: element.Align = .start,
};

/// Keeps the start of `value` that fits in `room` and ends it with "…". It cuts only between
/// codepoints. A text that fits, and any text with no room for one glyph, returns unchanged.
pub fn cut_end(
    ctx: *const Context,
    role: metrics.TextRole,
    value: []const u8,
    room: f32,
    buffer: []u8,
) Cut {
    const whole: Cut = .{ .text = value, .cut = false };
    if (value.len == 0 or room <= 0 or buffer.len < ELLIPSIS.len) return whole;
    const bytes_max = buffer.len - ELLIPSIS.len;
    if (value.len <= bytes_max and ctx.text_size(role, value).width <= room) return whole;
    const left = room - ctx.text_size(role, ELLIPSIS).width;
    if (left <= 0) return whole;
    var low: usize = 0;
    var high: usize = @min(value.len, bytes_max);
    // The width grows with the length, so the search halves the range on each step.
    while (low < high) {
        const middle = low + (high - low + 1) / 2;
        const end = codepoint_start(value, middle);
        if (end <= low) {
            // No codepoint starts in (low, middle]: the next one starts after `middle`.
            const next = codepoint_end(value, middle);
            if (next > high or ctx.text_size(role, value[0..next]).width > left) break;
            low = next;
        } else if (ctx.text_size(role, value[0..end]).width <= left) {
            low = end;
        } else {
            high = end - 1;
        }
    }
    const kept = std.mem.trimEnd(u8, value[0..codepoint_start(value, low)], " ");
    @memcpy(buffer[0..kept.len], kept);
    @memcpy(buffer[kept.len..][0..ELLIPSIS.len], ELLIPSIS);
    return .{ .text = buffer[0 .. kept.len + ELLIPSIS.len], .cut = true };
}

fn codepoint_start(value: []const u8, index: usize) usize {
    var at = index;
    while (at > 0 and at < value.len and (value[at] & 0xc0) == 0x80) at -= 1;
    return at;
}

fn codepoint_end(value: []const u8, index: usize) usize {
    var at = index;
    while (at < value.len and (value[at] & 0xc0) == 0x80) at += 1;
    return at;
}

pub fn show(ctx: *Context, src: SourceLocation, value: []const u8, options: Options) Error!void {
    const id = try ctx.make_id(src, options.key);
    // The cut reads the last layout: a new width needs one more frame to settle.
    const room = if (ctx.box_of(id)) |box| box.width else 0;
    const last = try ctx.state(f32, id, 0, -1);
    if (last.* != room) {
        last.* = room;
        ctx.refresh(@src());
    }
    var buffer: [LINE_BYTES_MAX]u8 = undefined;
    // Half a device pixel absorbs the rounding of a box that is as wide as its text.
    const shown = cut_end(ctx, options.role, value, if (room > 0) room + 0.5 else 0, &buffer);
    try element.box_open(ctx, id, .{
        .tag = options.tag,
        .width = options.width,
        .align_x = options.align_x,
        .clip_x = true,
    });
    defer ctx.close();
    if (value.len == 0) return;
    assert(shown.text.len > 0);
    _ = try element.label(ctx, @src(), shown.text, .{
        .role = options.role,
        .color = options.color,
        .mods = options.mods,
        .wrap = .none,
        .accessible_label = if (shown.cut) value else "",
    });
    if (shown.cut) try tooltip.Tooltip.new(id).text(value).side(.below).show(ctx);
}
