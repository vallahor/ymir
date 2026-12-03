//! The notice card: a one-line message, an action and a close button on one row. In pixels the
//! card has the notice size and a popup shadow, and the buttons take the full card height and
//! paint only their text; in cells they are a button and an icon button.
const std = @import("std");
const command = @import("../command.zig");
const context = @import("../context.zig");
const element = @import("../element.zig");
const elements = @import("../elements.zig");
const Key = @import("../id.zig").Key;

const Context = context.Context;
const Element = elements.Element;
const div = elements.div;

/// The card width in pixels: 380 at the 20 point line, less where the frame is narrower.
pub fn width(ctx: *const Context) f32 {
    const scale = ctx.metrics.line / 20;
    const available = @max(0, ctx.metrics.size.width - 2 * ctx.metrics.gap(.xl));
    return @min(380 * scale, available);
}

/// The card height in pixels for one line of text.
pub fn height(ctx: *const Context) f32 {
    return 36 * (ctx.metrics.line / 20);
}

/// The card of a host that opens it as a layer box, with the sizes of `new`.
pub fn pixels(ctx: *const Context, key: Key, border: command.ColorToken) element.BoxOptions {
    std.debug.assert(ctx.metrics.unit == .pixel);
    const theme = &ctx.options.theme;
    return .{
        .key = key,
        .tag = "toast",
        .width = .{ .fixed = width(ctx) },
        .height = .{ .fixed = height(ctx) },
        .padding_x = .lg,
        .gap = .lg,
        .fill = .surface,
        .border = .thin,
        .border_color = border,
        .border_override = if (border == .success) theme.notice_success_border else null,
        .overlay_border = true,
        .popup_shadow = true,
        .radius = .card,
        .align_y = .center,
    };
}

/// The card row; its children are the message and the buttons.
pub fn new(ctx: *const Context, border: command.ColorToken) Element {
    const box = div().tag("toast").gap(.lg).bg(.surface).border(.thin).border_color(border)
        .items_center();
    if (ctx.metrics.unit == .cell) return box.w(.{ .fixed = 40 }).p(.sm).rounded(.round);
    const theme = &ctx.options.theme;
    const override = if (border == .success) theme.notice_success_border else null;
    return box.w(.{ .fixed = width(ctx) }).h(.{ .fixed = height(ctx) }).px(.lg)
        .border_rgba(override).overlay_border().popup_shadow().rounded(.card);
}

/// A one-line message: it takes the room that the buttons leave, and the rest is cut.
pub fn message(bytes: []const u8) Element {
    return div().w_full().overflow_x_hidden().child(elements.text(bytes).whitespace_nowrap());
}

/// The action button of a card, by its label.
pub fn action(ctx: *const Context, name: []const u8, label: []const u8) Element {
    if (ctx.metrics.unit == .cell) return elements.Button.new(name).tag(name).label(label);
    return pixel_button(name).accessible_label(label).text_color(.accent)
        .hover(.{ .text = .strong }).child(elements.text(label).whitespace_nowrap());
}

/// The close button of a card.
pub fn close(ctx: *const Context, name: []const u8) Element {
    if (ctx.metrics.unit == .cell) {
        const side = element.ButtonSize.medium.height(&ctx.metrics);
        return div().id(name).tag(name).style(.icon).w(side).h(side).justify_center()
            .items_center().overlay_border().focusable().semantic(.button)
            .accessible_label("close").child(close_glyph().icon_size(.medium));
    }
    return pixel_button(name).accessible_label("Close").w(.{ .fixed = ctx.metrics.line })
        .text_color(.faint).hover(.{ .text = .text }).child(close_glyph());
}

fn pixel_button(name: []const u8) Element {
    return div().id(name).tag(name).semantic(.button).h_full().justify_center()
        .items_center().overlay_border().border_color(.focus).focus(.{ .border_kind = .thin })
        .focusable();
}

fn close_glyph() Element {
    const icon: command.Icon = .close;
    return elements.text(icon.glyph()).icon(icon).whitespace_nowrap();
}

/// A message line in a box that the caller opened with the begin/end API.
pub fn draw_message(ctx: *Context, bytes: []const u8) context.Error!void {
    var line: MessageLine = .{ .bytes = bytes };
    try elements.mount(ctx, MessageLine, &line, MessageLine.render);
}

const MessageLine = struct {
    bytes: []const u8,

    fn render(
        line: *MessageLine,
        _: *elements.Window,
        _: *elements.Cx(MessageLine),
    ) Element {
        return message(line.bytes).id("toast_message");
    }
};

const SavedCard = struct {
    closed: u32 = 0,

    pub fn run(card: *SavedCard, ctx: *Context) context.Error!void {
        try elements.mount(ctx, SavedCard, card, render);
    }

    fn render(card: *SavedCard, window: *elements.Window, cx: *elements.Cx(SavedCard)) Element {
        _ = card;
        const ctx = window.context();
        return new(ctx, .border_focus).child(message("Saved"))
            .child(action(ctx, "toast_button", "Copy"))
            .child(close(ctx, "toast_x").on_click(cx.listener(on_close)));
    }

    fn on_close(card: *SavedCard, _: *elements.Cx(SavedCard)) void {
        card.closed += 1;
    }
};

// no reference test: the reference app has no element API
// (git grep -n "fn div" a0301b53d -- src: 0 hits)
test "kit toast_card: the card has the notice size, the close takes one line, a click closes" {
    const gpa = std.testing.allocator;
    const Testing = @import("../testing.zig").Testing;
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 800, .height = 600 }, 1));
    defer t.deinit();
    var card: SavedCard = .{};
    _ = try t.settle(ctx, &card);
    const box = ctx.box_of(ctx.find_tag("toast").?).?;
    try std.testing.expectEqual(380, box.width);
    try std.testing.expectEqual(36, box.height);
    const x = ctx.box_of(ctx.find_tag("toast_x").?).?;
    try std.testing.expectEqual(ctx.metrics.line, x.width);
    try std.testing.expectEqual(36, x.height);
    try t.click_tag(ctx, "toast_x");
    _ = try t.settle(ctx, &card);
    try std.testing.expectEqual(1, card.closed);
}
