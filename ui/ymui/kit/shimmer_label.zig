//! ShimmerLabel: a one-line caption with a light band that sweeps across it, the verb of a
//! running step. `new(text, sweep)` takes the band of this frame (null: a still caption). The
//! color comes from `text_color` (`.muted` without one), the font from `text_role` (`.ui`
//! without one).

const command = @import("../command.zig");
const context = @import("../context.zig");
const element = @import("../element.zig");
const elements = @import("../elements.zig");
const id_file = @import("../id.zig");

const Context = context.Context;
const Error = context.Error;
const Element = elements.Element;
const Window = elements.Window;

const Slot = struct { sweep: ?command.Sweep };

/// `text` with the band `sweep`; the bytes stay the caller's until the end of `mount`.
pub fn new(text: []const u8, sweep: ?command.Sweep) Element {
    const window = elements.active_window();
    const index = window.alloc_slot(Slot, .{ .sweep = sweep }) orelse return .none;
    return elements.widget(.{ .lower = lower, .data = index }).label(text);
}

fn lower(ctx: *Context, window: *Window, id: id_file.Id, node: Element) Error!void {
    const meta = window.meta_of(node);
    const slot = window.get_slot(Slot, window.widget_of(node).data);
    _ = try element.label(ctx, @src(), meta.label, .{
        .key = .{ .number = @backingInt(id) },
        .tag = meta.tag,
        .role = if (meta.role_set) meta.role else .ui,
        .color = if (meta.text_color != .none) meta.text_color else .muted,
        .wrap = .none,
        .shine = slot.sweep,
    });
}
