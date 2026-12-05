//! Toggle: a switch with a label. A click, Enter or Space flips it. `draw` flips the caller's
//! bool and returns true when it flipped; the element shows `.selected(on)` and fires its click
//! listener, and the listener flips the state. `Toggle.new("wrap").label("Wrap").selected(on)`.

const std = @import("std");
const components = @import("../components.zig");
const context = @import("../context.zig");
const element = @import("../element.zig");
const elements = @import("../elements.zig");
const id_file = @import("../id.zig");
const metrics = @import("../metrics.zig");
const tooltip = @import("../tooltip.zig");

const Context = context.Context;
const Error = context.Error;
const Element = elements.Element;
const Id = id_file.Id;
const Key = id_file.Key;
const SourceLocation = std.lang.SourceLocation;
const Window = elements.Window;

pub const LabelPlacement = enum(u8) { before, after };

pub const Options = struct {
    key: Key = .none,
    tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
    label_placement: LabelPlacement = .after,
    size: metrics.ControlSize = .default,
    /// A tooltip below the switch.
    hint: []const u8 = "",
};

pub fn new(name: []const u8) Element {
    return elements.widget(.{ .lower = lower, .data = 0 })
        .id(name)
        .focusable()
        .semantic(.toggle);
}

fn lower(ctx: *Context, window: *Window, id: Id, node: Element) Error!void {
    const meta = window.meta_of(node);
    const hit = try element.interact(ctx, @src(), id, .{
        .disabled = meta.disabled,
        .tab_index = meta.tab_index,
    });
    try paint(ctx, @src(), id, hit, meta.label, meta.selected, .{
        .tag = meta.tag,
        .disabled = meta.disabled,
        .size = meta.control_size,
        .hint = meta.tooltip_text,
    });
    try components.queue_hit_events(ctx, window, meta, id, hit, hit.fired());
}

/// The switch in begin/end code: flips `on`; true when it flipped.
pub fn draw(
    ctx: *Context,
    src: SourceLocation,
    text: []const u8,
    on: *bool,
    options: Options,
) Error!bool {
    const id = try ctx.make_id(src, options.key);
    const hit = try element.interact(ctx, src, id, .{
        .disabled = options.disabled,
        .tab_index = options.tab_index,
    });
    const flipped = hit.fired();
    if (flipped) on.* = !on.*;
    try paint(ctx, src, id, hit, text, on.*, options);
    return flipped;
}

fn paint(
    ctx: *Context,
    src: SourceLocation,
    id: Id,
    hit: element.Interaction,
    text: []const u8,
    on: bool,
    options: Options,
) Error!void {
    const accessible_label = if (text.len > 0) text else ctx.settings_row_title();
    if (accessible_label.len == 0 and ctx.unnamed_toggle_source == null) {
        ctx.unnamed_toggle_source = src;
    }
    var row = element.resolve(ctx, .subtle, .xs, hit.states(false, options.disabled));
    // The track paints the checked look; the switch owns the checked state.
    row.states.on = on;
    try element.styled_open(ctx, id, row, .{
        .overlay_border = true,
        .align_y = .center,
        .gap = .md,
        .tag = options.tag,
        .semantic = .toggle,
        .accessible_label = accessible_label,
    });
    if (options.hint.len > 0) try tooltip.Tooltip.new(id)
        .text(options.hint)
        .side(.below)
        .show(ctx);
    if (options.label_placement == .before) try label(ctx, src, text, row);
    const track = element.resolve(ctx, .toggle_track_look, .none, .{
        .hover = hit.hovered,
        .on = on,
        .disabled = options.disabled,
    });
    const track_id = try ctx.make_id(src, .{ .text = "track" });
    const pixel = ctx.metrics.unit == .pixel;
    const scale = ctx.metrics.line / 20;
    const height: f32 = switch (options.size) {
        .compact => 16,
        .default => 20,
        .medium => 24,
        .large => 28,
    };
    try element.styled_open(ctx, track_id, track, .{
        .width = .{ .fixed = if (pixel) (2 * height - 4) * scale else 2 },
        .height = .{ .fixed = if (pixel) height * scale else 1 },
        .padding = .xs,
        .align_x = if (on) .end else .start,
        .align_y = .center,
    });
    const knob: element.Sizing = .{ .fixed = if (pixel) (height - 4) * scale else 1 };
    _ = try element.box_begin(ctx, @src(), .{
        .width = knob,
        .height = knob,
        .radius = .card,
        .fill = if (options.disabled) .faint else .strong,
    });
    ctx.close();
    ctx.close();
    if (options.label_placement == .after) try label(ctx, src, text, row);
    ctx.close();
}

fn label(ctx: *Context, src: SourceLocation, text: []const u8, row: element.Resolved) Error!void {
    _ = try element.label(ctx, src, text, .{
        .color = row.text(),
        .mods = row.focus_mark(&ctx.metrics),
        .wrap = .none,
    });
}
