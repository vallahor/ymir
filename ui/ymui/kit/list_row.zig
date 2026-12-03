//! A list row that holds other elements: the fill, size and insets of its layout methods, a
//! bar on its leading edge under the pointer (in pixels), and a click of its own. A press on a
//! child control is the control's: the row does not fire for it.
//! `ListRow.new().key(i).h(.{ .fixed = 24 }).px(.md).bg(.raised).child(...).on_click(...)`.

const std = @import("std");
const context = @import("../context.zig");
const element = @import("../element.zig");
const elements = @import("../elements.zig");
const id_file = @import("../id.zig");

const assert = std.debug.assert;
const Context = context.Context;
const Error = context.Error;
const Element = elements.Element;
const Id = id_file.Id;
const Window = elements.Window;

/// The alpha of the hover bar's text-colored fill (61 of 255: a quarter).
const HOVER_BAR_ALPHA: u8 = 61;

pub fn new() Element {
    return elements.widget(.{ .lower = lower, .data = 0 });
}

fn lower(ctx: *Context, window: *Window, id: Id, node: Element) Error!void {
    const meta = window.meta_of(node);
    var options = window.box_options_of(node);
    options.tag = meta.tag;
    const resolved: element.Resolved = .{
        .states = .{},
        .look = .{ .fill = options.fill },
        .fill_override = options.fill_override,
        .radius = options.radius,
        .border = options.border,
    };
    try element.styled_open(ctx, id, resolved, options);
    if (ctx.metrics.unit == .pixel) {
        if (ctx.target_of(id)) |target| {
            if (ctx.hovered(target)) try hover_bar(ctx, options.height);
        }
    }
    const fired_before = window.fired.items.len;
    var position: u32 = 0;
    var child = window.first_child(node);
    while (child != .none) : (child = window.next_of(child)) {
        _ = try window.lower_at(child, position);
        position += 1;
    }
    element.box_end(ctx);
    // The row reads its press after its children: a press on a child is the child's.
    const hit = try element.interact(ctx, @src(), id, .{
        .tab = if (meta.focusable and !meta.no_tab_stop) .stop else null,
        .disabled = meta.disabled,
        .tab_index = meta.tab_index,
    });
    const child_fired = window.fired.items.len > fired_before;
    if (meta.click != .none and hit.clicked and !child_fired) {
        try window.queue(meta.click, .{ .click = hit.click_mods });
    }
}

/// A bar of a sixth of a line on the row's leading edge; the pointer passes through it.
fn hover_bar(ctx: *Context, height: element.Sizing) Error!void {
    const bar = 3 * ctx.metrics.line / 20;
    var declaration = element.box_declaration(ctx, .{
        .width = .{ .fixed = bar },
        .height = height,
        .fill = .text,
    });
    declaration.floating = .{ .attach_to = .parent, .pointer_capture_mode = .passthrough };
    const bar_id = try ctx.make_id(@src(), .none);
    try ctx.open(bar_id, declaration, .{ .color = .text, .fill_alpha_max = HOVER_BAR_ALPHA });
    ctx.close();
}
