//! The chained overlay widgets: each setter returns a changed copy and keeps the receiver.
const std = @import("std");
const alert = @import("alert.zig");
const dialog = @import("kit/dialog.zig");
const id_file = @import("id.zig");
const layer = @import("layer.zig");
const popover = @import("kit/popover.zig");
const toast_host = @import("kit/toast_host.zig");
const tooltip = @import("kit/tooltip.zig");

const equal = std.testing.expectEqual;
const expect = std.testing.expect;
const expect_text = std.testing.expectEqualStrings;

// no reference test: `git grep -nE 'Tooltip\.new|Dialog\.new|Popover\.new|Overlay\.new'`
// and `ToastHost|Alert\.new` at a0301b53d -- src find no chained builder.
test "overlay kit: Tooltip chain sets the owner, text and side" {
    const owner: id_file.Id = @fromBackingInt(7);
    const base = tooltip.Tooltip.new(owner);
    const tip = base.text("Copy").side(.beside).appearance(.subtle).notation(.mac);
    try equal(owner, tip.owner);
    try expect_text("Copy", tip.bytes);
    try equal(.beside, tip.options.side);
    try equal(.subtle, tip.options.appearance);
    try equal(.mac, tip.options.notation);
    try expect_text("", base.bytes);
    try equal(tooltip.Tooltip.new(owner).options.side, base.options.side);
}

// no reference test: `git grep -nE 'Tooltip\.new|Dialog\.new|Popover\.new|Overlay\.new'`
// and `ToastHost|Alert\.new` at a0301b53d -- src find no chained builder.
test "overlay kit: Overlay chain sets layer, placement, backdrop and card" {
    const base = layer.Overlay.new();
    const overlay = base.layer(.modal).placement(.center).backdrop().trap(true)
        .shadow(false).origin(.{ .x = 3, .y = 4 }).card(.{ .tag = "card" });
    try equal(.modal, overlay.spec.layer);
    try equal(.center, overlay.spec.placement);
    try expect(overlay.spec.backdrop);
    try equal(true, overlay.spec.trap.?);
    try equal(false, overlay.spec.shadow.?);
    try equal(3, overlay.spec.origin.?.x);
    try expect_text("card", overlay.spec.card.tag);
    try equal(.menu, base.spec.layer);
    try equal(.below, base.spec.placement);
    try expect(!base.spec.backdrop);
    try expect(base.spec.origin == null);
}

// no reference test: `git grep -nE 'Tooltip\.new|Dialog\.new|Popover\.new|Overlay\.new'`
// and `ToastHost|Alert\.new` at a0301b53d -- src find no chained builder.
test "overlay kit: Dialog, sheet and AlertDialog chains set their options" {
    const base = dialog.Dialog.new();
    const modal = base.tag("quit").title("Quit?").width(420).close_on_escape(false)
        .close_on_outside_press(false).padding(.compact_height);
    try expect_text("quit", modal.options.tag);
    try expect_text("Quit?", modal.options.title);
    try equal(420, modal.options.width.?);
    try expect(!modal.options.close_on_escape);
    try expect(!modal.options.close_on_outside_press);
    try expect(modal.side_sheet == null);
    try expect(base.options.close_on_escape);
    try expect(base.options.width == null);
    var size: @import("metrics.zig").Size = .{ .width = 640, .height = 480 };
    const sized = modal.min_size(.{ .width = 320, .height = 240 }).resizable(&size);
    try equal(320, sized.options.min_size.?.width);
    try equal(240, sized.options.min_size.?.height);
    try expect(sized.resize_size == &size);
    const sheet = modal.sheet(.{ .edge = .left });
    try equal(.left, sheet.side_sheet.?.edge);
    try equal(0.4, sheet.side_sheet.?.size.percent);
    const prompt = dialog.AlertDialog.new("Gone for good.").action("Discard", "discard")
        .cancel("Keep", "keep").destructive(true).prevent_close(true).icon(.info);
    try expect_text("Gone for good.", prompt.message);
    try expect_text("Discard", prompt.action_label);
    try expect_text("discard", prompt.action_tag);
    try expect_text("Keep", prompt.cancel_label);
    try expect_text("keep", prompt.cancel_tag);
    try expect(prompt.is_destructive);
    try expect(prompt.locked);
    try equal(.info, prompt.mark);
    try expect(!dialog.AlertDialog.new("").frame.options.close_on_outside_press);
}

// no reference test: `git grep -nE 'Tooltip\.new|Dialog\.new|Popover\.new|Overlay\.new'`
// and `ToastHost|Alert\.new` at a0301b53d -- src find no chained builder.
test "overlay kit: Popover chain sets its card and hover delays" {
    const base = popover.Popover.new();
    const card = base.tag("card").side(.above).width(140).height(80).close_on_escape(false);
    try expect_text("card", card.options.tag);
    try equal(.above, card.options.side);
    try equal(140, card.options.width.?);
    try equal(80, card.options.height.?);
    try expect(!card.options.close_on_escape);
    try expect(card.hover == null);
    const hover = card.hover_card(.{});
    try equal(500, hover.hover.?.open_ms);
    try equal(250, hover.hover.?.close_ms);
    try expect(base.options.width == null);
    try equal(.below, base.options.side);
}

// no reference test: `git grep -nE 'Tooltip\.new|Dialog\.new|Popover\.new|Overlay\.new'`
// and `ToastHost|Alert\.new` at a0301b53d -- src find no chained builder.
test "overlay kit: Alert and ToastHost chains set their options" {
    const base = alert.Alert.new(.warning);
    const banner = base.title("Low disk").description("Free some space.")
        .action("Open", "open").dismissable("close").tag("disk");
    try equal(.warning, banner.options.tone);
    try expect_text("Low disk", banner.options.title);
    try expect_text("Free some space.", banner.options.description);
    try expect_text("Open", banner.options.action);
    try expect_text("open", banner.options.action_tag);
    try expect(banner.options.dismissable);
    try expect_text("close", banner.options.close_tag);
    try expect(!base.options.dismissable);
    try expect_text("", base.options.action);
    const host = toast_host.ToastHost.new().placement(.top_left).tag("notice").disabled(true);
    try equal(.top_left, host.options.placement);
    try expect_text("notice", host.options.tag);
    try expect(host.options.disabled);
    try equal(.bottom_right, toast_host.ToastHost.new().options.placement);
}
