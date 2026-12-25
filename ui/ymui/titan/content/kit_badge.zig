//! Badge: a pill with a short status text and a tone. `neutral` has the chip look; the other
//! tones color the text and the thin frame with their token over the raised fill. It takes no
//! events and no tab stop. `Badge.new("Online", .success)`.

const std = @import("std");
const badge_file = @import("badges.zig");
const context = @import("ymui").context;
const element = @import("ymui").element;
const elements = @import("ymui").elements;
const id_file = @import("ymui").id;
const themes = @import("ymui").themes;

const assert = std.debug.assert;
const Context = context.Context;
const Error = context.Error;
const Element = elements.Element;
const Id = id_file.Id;
const Key = id_file.Key;
const SourceLocation = std.lang.SourceLocation;
const Window = elements.Window;
const Tone = badge_file.Tone;

pub const Options = struct {
    key: Key = .none,
    tag: []const u8 = "",
    tone: Tone = .neutral,
    /// The faint look.
    disabled: bool = false,
};

pub fn new(text: []const u8, tone: Tone) Element {
    assert(text.len > 0);
    return elements.widget(.{ .lower = lower, .data = @backingInt(tone) })
        .label(text)
        .semantic(.status);
}

fn lower(ctx: *Context, window: *Window, id: Id, node: Element) Error!void {
    const meta = window.meta_of(node);
    const tone: Tone = @fromBackingInt(@as(u8, @intCast(window.widget_of(node).data)));
    try draw(ctx, @src(), meta.label, .{
        .key = .{ .number = @backingInt(id) },
        .tag = meta.tag,
        .tone = tone,
        .disabled = meta.disabled,
    });
}

/// The badge in begin/end code.
pub fn draw(ctx: *Context, src: SourceLocation, text: []const u8, options: Options) Error!void {
    assert(text.len > 0);
    const id = try ctx.make_id(src, options.key);
    var look = badge_file.chip_look(ctx, options.disabled);
    if (options.tone != .neutral and !options.disabled) {
        look.look.text = badge_file.tone_ink(options.tone);
        look.look.border = badge_file.tone_color(options.tone);
    }
    look.radius = .pill;
    const pixel = ctx.metrics.unit == .pixel;
    const badge_cols: ?badge_file.BadgeColors = if (pixel and !options.disabled)
        badge_file.badge_colors(options.tone, themes.tokens_of(&ctx.options.theme))
    else
        null;
    if (badge_cols) |bc| look.fill_override = bc.bg;
    try element.styled_open(ctx, id, look, .{
        .tag = options.tag,
        .semantic = .status,
        .accessible_label = text,
        .height = badge_file.chip_height(ctx),
        .padding_x = .md,
        .align_y = .center,
        .overlay_border = true,
        .border_override = if (badge_cols) |bc| bc.border else null,
    });
    _ = try element.label(ctx, src, text, .{
        .role = .small,
        .color = look.text(),
        .ink_override = if (badge_cols) |bc| bc.fg else null,
        .wrap = .none,
    });
    ctx.close();
}
