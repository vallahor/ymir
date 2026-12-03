//! Kbd: a key cap, the chip look with mono text, for a shortcut such as "Cmd+K". It takes no
//! events and no tab stop. `Kbd.new("Cmd+K")`.

const std = @import("std");
const badge_file = @import("../badge.zig");
const context = @import("../context.zig");
const element = @import("../element.zig");
const elements = @import("../elements.zig");
const id_file = @import("../id.zig");

const assert = std.debug.assert;
const Context = context.Context;
const Error = context.Error;
const Element = elements.Element;
const Id = id_file.Id;
const Key = id_file.Key;
const SourceLocation = std.lang.SourceLocation;
const Window = elements.Window;
pub const Options = struct {
    key: Key = .none,
    tag: []const u8 = "",
    /// The faint look.
    disabled: bool = false,
};

pub fn new(text: []const u8) Element {
    assert(text.len > 0);
    return elements.widget(.{ .lower = lower, .data = 0 }).label(text);
}

fn lower(ctx: *Context, window: *Window, _: Id, node: Element) Error!void {
    const meta = window.meta_of(node);
    try draw(ctx, @src(), meta.label, .{ .tag = meta.tag, .disabled = meta.disabled });
}

/// The key cap in begin/end code.
pub fn draw(ctx: *Context, src: SourceLocation, text: []const u8, options: Options) Error!void {
    assert(text.len > 0);
    const id = try ctx.make_id(src, options.key);
    var look = badge_file.chip_look(ctx, options.disabled);
    look.radius = .chip;
    try element.styled_open(ctx, id, look, .{
        .tag = options.tag,
        .semantic = .text,
        .accessible_label = text,
        .height = badge_file.chip_height(ctx),
        .padding_x = .xs,
        .align_y = .center,
        .overlay_border = true,
    });
    _ = try element.label(ctx, src, text, .{ .role = .mono, .color = look.text(), .wrap = .none });
    ctx.close();
}
