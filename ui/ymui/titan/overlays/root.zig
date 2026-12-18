//! Titan overlays: floating layers: popover, menu, dialog, tooltip, toast, hover card.
//! It imports only `std`, `ymui`, `levi` and other Titan files (`zig build layer_check`).

const std = @import("std");

pub const hover_card = @import("hover_card.zig");
pub const HoverCard = hover_card.HoverCard;
pub const HoverCardPhase = hover_card.Phase;
pub const HoverCardTiming = hover_card.Timing;
pub const app_menu_bar = @import("app_menu_bar.zig");
pub const AppMenuBar = app_menu_bar.AppMenuBar;
pub const MenuDescriptor = app_menu_bar.MenuDescriptor;
pub const notifications = @import("notifications.zig");
pub const Notifications = notifications.Notifications;
pub const NotificationQueue = notifications.NotificationQueue;
pub const NativeNotice = notifications.NativeNotice;

pub const popover = @import("popover.zig");
pub const tooltip = @import("tooltip.zig");
pub const menu = @import("menu.zig");
pub const context_menu = @import("context_menu.zig");
pub const edit_menu = @import("edit_menu.zig");
pub const dialog = @import("dialog.zig");
pub const dialog_header = @import("dialog_header.zig");
pub const overlay_bar = @import("overlay_bar.zig");
pub const toast_host = @import("toast_host.zig");
pub const toast_card = @import("toast_card.zig");
pub const alert = @import("alert.zig");

test {
    std.testing.refAllDecls(@This());
    _ = hover_card;
    _ = app_menu_bar;
    _ = notifications;
    _ = tooltip;
    _ = toast_card;
    _ = toast_host;
    _ = overlay_bar;
    _ = edit_menu;
    _ = @import("alert_test.zig");
    _ = @import("dialog_test.zig");
    _ = @import("menu_test.zig");
    _ = @import("overlay_kit_test.zig");
    _ = @import("popover_test.zig");
    _ = @import("toast_host_test.zig");
}
