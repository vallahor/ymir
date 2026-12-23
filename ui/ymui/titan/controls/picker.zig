//! A picker trigger: its text and a chevron on the subtle look; a click opens the caller's
//! menu. `Picker.new("base").label(name).text_role(.small).h(.{ .fixed = 22 })`: the small
//! role takes the caption face, the default role the body face.

const std = @import("std");
const command = @import("ymui").command;
const components = @import("../components.zig");
const context = @import("ymui").context;
const element = @import("ymui").element;
const elements = @import("ymui").elements;
const id_file = @import("ymui").id;
const metrics = @import("ymui").metrics;
const tooltip = @import("../overlays/tooltip.zig");

const assert = std.debug.assert;
const Context = context.Context;
const Error = context.Error;
const Element = elements.Element;
const Id = id_file.Id;
const Window = elements.Window;

pub const ELLIPSIS = "…";
pub const LABEL_BYTES_MAX: usize = 128;
const PIXEL_LINE: f32 = 20;

pub fn new(name: []const u8) Element {
    return elements.widget(.{ .lower = lower, .data = 0 })
        .id(name)
        .style(.subtle)
        .focusable()
        .semantic(.button);
}

/// Horizontal chrome of a Picker (insets, gap, and chevron), in the frame's unit.
pub fn chrome_width(ctx: *const Context) f32 {
    const m = &ctx.metrics;
    const gap: metrics.Space = if (m.unit == .pixel) .sm else .xs;
    const chevron_w: f32 = if (m.unit == .pixel)
        command.IconSize.small.pixels(.chevron_down) * m.line / PIXEL_LINE
    else
        m.text_width(ctx.label_size(.{ .role = .small }, command.Icon.chevron_down.glyph()).width);
    return m.gap(.picker_lead) + m.gap(gap) + chevron_w + m.gap(.picker_tail);
}

/// Keeps the head of `text` with "…" so that it fits in `max_width`, at a UTF-8 boundary.
/// Returns `text` unchanged when it fits.
pub fn clip_head_utf8(
    ctx: *const Context,
    kind: metrics.LabelType,
    text: []const u8,
    max_width: f32,
    buffer: []u8,
) []const u8 {
    assert(buffer.len >= ELLIPSIS.len);
    const m = &ctx.metrics;
    if (m.text_width(ctx.label_size(kind, text).width) <= max_width) return text;
    if (max_width <= 0) return "";
    if (m.text_width(ctx.label_size(kind, ELLIPSIS).width) > max_width) return "";
    var hi = @min(text.len, buffer.len - ELLIPSIS.len);
    while (hi > 0 and hi < text.len and (text[hi] & 0xC0) == 0x80) hi -= 1;
    var lo: usize = 0;
    // The longest head that fits: `lo` fits, `hi + 1` does not.
    while (lo < hi) {
        var mid = (lo + hi + 1) / 2;
        while (mid > lo and mid < text.len and (text[mid] & 0xC0) == 0x80) mid -= 1;
        if (mid == lo) break;
        @memcpy(buffer[0..mid], text[0..mid]);
        @memcpy(buffer[mid..][0..ELLIPSIS.len], ELLIPSIS);
        const width = m.text_width(ctx.label_size(kind, buffer[0 .. mid + ELLIPSIS.len]).width);
        if (width <= max_width) lo = mid else hi = mid - 1;
    }
    while (lo > 0 and lo < text.len and (text[lo] & 0xC0) == 0x80) lo -= 1;
    @memcpy(buffer[0..lo], text[0..lo]);
    @memcpy(buffer[lo..][0..ELLIPSIS.len], ELLIPSIS);
    return buffer[0 .. lo + ELLIPSIS.len];
}

fn lower(ctx: *Context, window: *Window, id: Id, node: Element) Error!void {
    const meta = window.meta_of(node);
    const hit = try element.interact(ctx, @src(), id, .{
        .tab = if (meta.no_tab_stop) null else .stop,
        .disabled = meta.disabled,
        .tab_index = meta.tab_index,
    });
    const states = hit.states(meta.selected, meta.disabled);
    const resolved = element.resolve(ctx, meta.style, .none, states);
    const role = if (meta.role_set) meta.role else .ui;
    const kind: metrics.LabelType = .{
        .role = role,
        .style = if (role == .small) .caption else .body,
    };
    var cut_buffer: [LABEL_BYTES_MAX + ELLIPSIS.len]u8 = undefined;
    const shown, const truncated = if (meta.width_max > 0) blk: {
        const room = @max(meta.width_max - chrome_width(ctx), 0);
        const clipped = clip_head_utf8(ctx, kind, meta.label, room, &cut_buffer);
        break :blk .{ clipped, clipped.ptr != meta.label.ptr };
    } else .{ meta.label, false };
    try element.styled_open(ctx, id, resolved, .{
        .tag = meta.tag,
        .semantic = .button,
        .width = meta.width,
        .width_min = meta.width_min,
        .width_max = meta.width_max,
        .height = meta.height,
        .insets = .{ .left = .picker_lead, .right = .picker_tail },
        .gap = if (ctx.metrics.unit == .pixel) .sm else .xs,
        .align_y = .center,
    });
    if (shown.len > 0) {
        _ = try element.label(ctx, @src(), shown, .{
            .role = role,
            .type_style = kind.style,
            .color = resolved.text(),
            .wrap = .none,
        });
    }
    const chevron: command.Icon = .chevron_down;
    _ = try element.label(ctx, @src(), chevron.glyph(), .{
        .role = .small,
        .color = if (meta.disabled) .faint else .faint_text,
        .icon = chevron,
        .icon_size = .small,
        .wrap = .none,
    });
    element.box_end(ctx);
    const tip = if (meta.tooltip_text.len > 0)
        meta.tooltip_text
    else if (truncated)
        meta.label
    else
        "";
    if (tip.len > 0) {
        try tooltip.Tooltip.new(id)
            .text(tip)
            .with(meta.tooltip_options)
            .show(ctx);
    }
    try components.queue_hit_events(ctx, window, meta, id, hit, hit.fired());
}
