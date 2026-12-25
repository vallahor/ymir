//! The chip the chat draws in a line of text: a draft reference in the editor, or a sent one in
//! a user bubble. It has the look of the Titan inline chip (`titan.Tag.inline_chip`, spec 1.2):
//! the same height, radius and semantic tokens. Its width is the advance the text layout gave it,
//! so it draws its own box in place of `Tag`, which sizes itself from its content.

const std = @import("std");
const titan = @import("titan");
const mention = @import("mention.zig");

const assert = std.debug.assert;
const elements = titan.elements;
const div = elements.div;
const Rgba = titan.command.Rgba;

pub const Kind = titan.Tag.ChipKind;

pub const Look = struct {
    kind: Kind,
    /// The room of the chip in its line, with the gap after it.
    advance: f32,
    tag: []const u8 = "chip",
    /// The close target, drawn in place of the icon. It takes its click before the chip does.
    remove: ?titan.Id = null,
    /// The glyph icon when `file_icon` is null.
    icon: titan.command.Icon = .file,
    file_icon: ?titan.command.FileIcon = .image,
    hovered: bool = false,
    pressed: bool = false,
    ring: bool = false,
};

/// The inline chip kind of a context token.
pub fn kind_of(kind: mention.ChipKind) Kind {
    return switch (kind) {
        inline else => |tag| @field(Kind, @tagName(tag)),
    };
}

pub fn draw(
    ctx: *titan.Context,
    id: titan.Id,
    name: []const u8,
    look: Look,
) titan.context.Error!void {
    assert(ctx.metrics.unit == .pixel);
    assert(look.advance > 0);
    const sem = titan.themes.tokens_of(&ctx.options.theme);
    const inset = @min(ctx.metrics.space(.xs), look.advance);
    const lead: elements.Sizing = .{ .fixed = ctx.text_size(.ui, mention.TOK_PAD).width };
    const height: elements.Sizing = .{ .fixed = ctx.metrics.inline_chip_height() };
    const over = look.hovered or look.pressed or look.remove != null;
    const style = titan.element.resolve(ctx, .chip, .none, .{
        .hover = over,
        .active = look.pressed,
        .focus = look.ring,
    });
    var tree = elements.open(ctx);
    defer tree.close();
    var box = div().at(@src()).with_id(id).tag(look.tag)
        .w(.{ .fixed = look.advance - inset }).h(height)
        .items_center().overflow_x_hidden().overlay_border()
        .bg(style.look.fill).border(style.border).border_color(style.look.border)
        .rounded(style.radius);
    var ink: ?Rgba = null;
    if (look.kind == .image) {
        box = box.fill_override(if (over) sem.img_chip_hover_bg else sem.img_chip_bg);
        if (!look.ring) box = box.border_rgba(sem.img_chip_border);
        ink = sem.img_chip_fg;
    }
    var chip = try tree.begin(ctx, box);
    // The close target takes the place of the icon, so the advance stays fixed.
    var lead_box = div().at(@src()).w(lead).h(height).justify_center().items_center();
    if (look.remove) |remove| {
        lead_box = lead_box.with_id(remove).tag("remove_image").semantic(.button);
    }
    const lead_tree = try chip.begin(ctx, lead_box);
    const icon: titan.command.Icon = if (look.remove == null) look.icon else .close;
    const icon_ink: ?Rgba = if (look.kind == .image)
        sem.img_chip_fg
    else if (look.remove == null)
        look.kind.icon_color(sem)
    else
        ink;
    _ = try titan.label(ctx, @src(), icon.glyph(), .{
        .icon = icon,
        .file_icon = if (look.remove == null) look.file_icon else null,
        .icon_size = titan.Tag.ICON_SIZE,
        .color = style.text(),
        .ink_override = icon_ink,
        .wrap = .none,
    });
    lead_tree.end(ctx);
    _ = try titan.label(ctx, @src(), name, .{
        .type_style = .editor,
        .color = style.text(),
        .ink_override = ink,
        .wrap = .none,
    });
    chip.end(ctx);
    try tree.lower(ctx, div().at(@src()).key(@backingInt(id)).w(.{ .fixed = inset }));
}
