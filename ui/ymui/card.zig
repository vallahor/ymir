//! Framed content: cards with labeled sections, and titled group boxes.

const std = @import("std");
const context = @import("context.zig");
const element = @import("element.zig");
const Key = @import("id.zig").Key;
const Context = context.Context;
const Error = context.Error;
const SourceLocation = std.lang.SourceLocation;

pub const Variant = enum(u8) { outlined, elevated };

pub const CardOptions = struct {
    key: Key = .none,
    tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
    variant: Variant = .outlined,
    title: []const u8 = "",
    accessible_label: ?[]const u8 = null,
    width: element.Sizing = .grow,
    /// Use only passive children in this mode: the card is their one focus stop.
    clickable: bool = false,
};

/// Opens a card column and draws the optional title. Returns true on card activation.
/// Draw the body, optionally open a footer, then call `card_end`.
pub fn card_begin(ctx: *Context, src: SourceLocation, options: CardOptions) Error!bool {
    const id = try ctx.make_id(src, options.key);
    const hit = try element.interact(ctx, src, id, .{
        .disabled = options.disabled or !options.clickable,
        .tab_index = options.tab_index,
    });
    const pixel = ctx.metrics.unit == .pixel;
    const states = hit.states(false, options.disabled);
    var look = element.resolve(ctx, .card, .md, states);
    if (options.variant == .elevated) {
        look.look.fill = .raised;
        if (pixel) look.border = .none;
    }
    if (options.clickable) {
        if (hit.pressed) look.look.fill = .selection;
        if (hit.ring) look.border = if (pixel) .focus else .thin;
        if (options.disabled) look.look.text = .faint;
    }
    try element.styled_open(ctx, id, look, .{
        .tag = options.tag,
        .semantic = if (options.clickable) .button else .group,
        .accessible_label = options.accessible_label orelse options.title,
        .direction = .column,
        .width = options.width,
        .padding = .md,
        .gap = .sm,
        .overlay_border = true,
        .popup_shadow = pixel and options.variant == .elevated,
    });
    if (options.title.len > 0) {
        _ = try element.label(ctx, @src(), options.title, .{
            .role = .bold,
            .color = look.text(),
        });
    }
    return hit.fired();
}

/// Opens a separate body column when the card body needs its own tag, padding or alignment.
pub fn card_body_begin(ctx: *Context, src: SourceLocation, options: element.BoxOptions) Error!void {
    var body = options;
    body.direction = .column;
    _ = try element.box_begin(ctx, src, body);
}

/// Opens a footer row after the card body. Its children may be labels or controls.
pub fn card_footer_begin(
    ctx: *Context,
    src: SourceLocation,
    options: element.BoxOptions,
) Error!void {
    var footer = options;
    footer.direction = .row;
    _ = try element.box_begin(ctx, src, footer);
}

pub const card_body_end = element.box_end;
pub const card_footer_end = element.box_end;
pub const card_end = element.box_end;

pub const GroupBoxOptions = struct {
    key: Key = .none,
    tag: []const u8 = "",
    width: element.Sizing = .grow,
};

/// Opens a passive, titled border frame. Draw the children, then call `group_box_end`.
pub fn group_box_begin(
    ctx: *Context,
    src: SourceLocation,
    title: []const u8,
    options: GroupBoxOptions,
) Error!void {
    _ = try element.box_begin(ctx, src, .{
        .key = options.key,
        .tag = options.tag,
        .width = options.width,
        .semantic = .group,
        .accessible_label = title,
        .direction = .column,
        .border = .thin,
        .radius = .group,
        .padding = .md,
        .gap = .sm,
        .overlay_border = true,
    });
    if (title.len > 0) {
        _ = try element.label(ctx, @src(), title, .{ .role = .bold, .color = .strong });
    }
}

pub const group_box_end = element.box_end;
