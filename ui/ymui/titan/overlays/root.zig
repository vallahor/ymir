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

test {
    std.testing.refAllDecls(@This());
    _ = hover_card;
    _ = app_menu_bar;
    _ = notifications;
}
