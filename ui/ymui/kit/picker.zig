//! A picker trigger: its text and a chevron on the subtle look; a click opens the caller's
//! menu. `Picker.new("base").label(name).text_role(.small).h(.{ .fixed = 22 })`: the small
//! role takes the caption face, the default role the body face.

const std = @import("std");
const command = @import("../command.zig");
const components = @import("../components.zig");
const context = @import("../context.zig");
const element = @import("../element.zig");
const elements = @import("../elements.zig");
const id_file = @import("../id.zig");
const tooltip = @import("../tooltip.zig");

const Context = context.Context;
const Error = context.Error;
const Element = elements.Element;
const Id = id_file.Id;
const Window = elements.Window;

pub fn new(name: []const u8) Element {
    return elements.widget(.{ .lower = lower, .data = 0 })
        .id(name)
        .style(.subtle)
        .focusable()
        .semantic(.button);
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
    try element.styled_open(ctx, id, resolved, .{
        .tag = meta.tag,
        .semantic = .button,
        .height = meta.height,
        .insets = .{ .left = .picker_lead, .right = .picker_tail },
        .gap = if (ctx.metrics.unit == .pixel) .sm else .xs,
        .align_y = .center,
    });
    const role = if (meta.role_set) meta.role else .ui;
    _ = try element.label(ctx, @src(), meta.label, .{
        .role = role,
        .type_style = if (role == .small) .caption else .body,
        .color = resolved.text(),
        .wrap = .none,
    });
    const chevron: command.Icon = .chevron_down;
    _ = try element.label(ctx, @src(), chevron.glyph(), .{
        .role = .small,
        .color = .faint,
        .icon = chevron,
        .icon_size = .small,
        .wrap = .none,
    });
    element.box_end(ctx);
    if (meta.tooltip_text.len > 0) {
        try tooltip.Tooltip.new(id)
            .text(meta.tooltip_text)
            .with(meta.tooltip_options)
            .show(ctx);
    }
    try components.queue_hit_events(ctx, window, meta, id, hit, hit.fired());
}
