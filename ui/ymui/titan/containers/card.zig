//! Framed content: a card with an optional title, body and footer, or a passive titled group
//! frame (`variant(.group)`).
//! `if (try Card.new().title("Plan").clickable(true).begin(ctx, @src())) ...`, the body,
//! optionally `Card.footer_begin`/`Card.footer_end`, then `Card.end(ctx)`.

const std = @import("std");
const context = @import("ymui").context;
const element = @import("ymui").element;
const id_file = @import("ymui").id;
const metrics = @import("ymui").metrics;

const Card = @This();
const assert = std.debug.assert;
const Context = context.Context;
const Error = context.Error;
const Key = id_file.Key;
const Source = std.lang.SourceLocation;

pub const Variant = enum(u8) {
    outlined,
    elevated,
    /// A raised fill with no frame and no shadow, for a block inside a page or a list.
    filled,
    /// The fill of the theme's title band with no frame, for output inside a conversation.
    inset,
    /// An inset card with a thin frame in pixels.
    inset_framed,
    /// A passive frame with a thin border and the group radius.
    group,
};

options: Options,

const Options = struct {
    key: Key = .none,
    tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
    variant: Variant = .outlined,
    title: []const u8 = "",
    accessible_label: ?[]const u8 = null,
    width: element.Sizing = .grow,
    clickable: bool = false,
    padding: metrics.Space = .md,
    gap: metrics.Space = .sm,
    clip_x: bool = false,
};

pub fn new() Card {
    return .{ .options = .{} };
}

pub fn key(card: Card, value: Key) Card {
    var next = card;
    next.options.key = value;
    return next;
}

pub fn tag(card: Card, value: []const u8) Card {
    var next = card;
    next.options.tag = value;
    return next;
}

/// A bold title above the body.
pub fn title(card: Card, value: []const u8) Card {
    var next = card;
    next.options.title = value;
    return next;
}

pub fn variant(card: Card, value: Variant) Card {
    var next = card;
    next.options.variant = value;
    return next;
}

/// The card is one focus stop that fires on click, Enter and Space. Put only passive
/// children in it.
pub fn clickable(card: Card, value: bool) Card {
    var next = card;
    next.options.clickable = value;
    return next;
}

pub fn disabled(card: Card, value: bool) Card {
    var next = card;
    next.options.disabled = value;
    return next;
}

pub fn tab_index(card: Card, value: u16) Card {
    var next = card;
    next.options.tab_index = value;
    return next;
}

/// The name for assistive technology; the default is the title.
pub fn accessible_label(card: Card, value: []const u8) Card {
    var next = card;
    next.options.accessible_label = value;
    return next;
}

/// The inset on all four sides; the default is `md`.
pub fn padding(card: Card, value: metrics.Space) Card {
    var next = card;
    next.options.padding = value;
    return next;
}

/// The space between the title and the parts of the body; the default is `sm`.
pub fn gap(card: Card, value: metrics.Space) Card {
    var next = card;
    next.options.gap = value;
    return next;
}

pub fn width(card: Card, value: element.Sizing) Card {
    var next = card;
    next.options.width = value;
    return next;
}

/// Cuts a child that is wider than the card at the card edge, for text that does not wrap.
pub fn clip_x(card: Card, value: bool) Card {
    var next = card;
    next.options.clip_x = value;
    return next;
}

/// Opens the card column and draws the title. Returns true when a clickable card fires.
/// Close with `end`.
pub fn begin(card: Card, ctx: *Context, src: Source) Error!bool {
    const options = card.options;
    if (options.variant == .group) {
        assert(!options.clickable);
        _ = try element.box_begin(ctx, src, .{
            .key = options.key,
            .tag = options.tag,
            .width = options.width,
            .semantic = .group,
            .accessible_label = options.accessible_label orelse options.title,
            .direction = .column,
            .border = .thin,
            .radius = .group,
            .padding = options.padding,
            .gap = options.gap,
            .clip_x = options.clip_x,
            .overlay_border = true,
        });
        if (options.title.len > 0) {
            _ = try element.label(ctx, @src(), options.title, .{ .role = .bold, .color = .strong });
        }
        return false;
    }
    const id = try ctx.make_id(src, options.key);
    const hit = try element.interact(ctx, src, id, .{
        .disabled = options.disabled or !options.clickable,
        .tab_index = options.tab_index,
    });
    const pixel = ctx.metrics.unit == .pixel;
    const states = hit.states(false, options.disabled);
    var look = element.resolve(ctx, .card, .md, states);
    switch (options.variant) {
        .outlined, .group => {},
        .elevated, .filled => {
            look.look.fill = .raised;
            if (pixel) look.border = .none;
        },
        .inset, .inset_framed => {
            look.look.fill = ctx.options.theme.title_fill;
            if (!pixel or options.variant == .inset) look.border = .none;
        },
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
        .padding = options.padding,
        .gap = options.gap,
        .clip_x = options.clip_x,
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

/// Closes the card.
pub fn end(ctx: *Context) void {
    element.box_end(ctx);
}

/// Opens a body column when the body needs its own tag, padding or alignment.
pub fn body_begin(ctx: *Context, src: Source, options: element.BoxOptions) Error!void {
    var body = options;
    body.direction = .column;
    _ = try element.box_begin(ctx, src, body);
}

pub fn body_end(ctx: *Context) void {
    element.box_end(ctx);
}

/// Opens a footer row after the body. Its children may be labels or controls.
pub fn footer_begin(ctx: *Context, src: Source, options: element.BoxOptions) Error!void {
    var footer = options;
    footer.direction = .row;
    _ = try element.box_begin(ctx, src, footer);
}

pub fn footer_end(ctx: *Context) void {
    element.box_end(ctx);
}
