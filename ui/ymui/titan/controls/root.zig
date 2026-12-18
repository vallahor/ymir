//! Titan controls: generic input controls (button, toggle, field, slider).
//! It imports only `std`, `ymui`, `levi` and other Titan files (`zig build layer_check`).

const std = @import("std");

pub const catalog = @import("catalog.zig");
pub const ButtonPart = catalog.ButtonPart;
pub const TogglePart = catalog.TogglePart;
pub const BadgePart = catalog.BadgePart;
pub const ButtonVariant = catalog.ButtonVariant;
pub const BadgeVariant = catalog.BadgeVariant;
pub const HoverCardPart = catalog.HoverCardPart;
pub const ComboboxPart = catalog.ComboboxPart;
pub const DataGridPart = catalog.DataGridPart;
pub const DockPart = catalog.DockPart;
pub const CodeEditorPart = catalog.CodeEditorPart;
pub const AppMenuBarPart = catalog.AppMenuBarPart;
pub const NotificationsPart = catalog.NotificationsPart;
pub const Button = @import("button.zig").Button;
pub const Toggle = @import("toggle.zig").Toggle;
pub const Badge = @import("badge.zig").Badge;
pub const combobox = @import("combobox.zig");
pub const Combobox = combobox.Combobox;

test {
    std.testing.refAllDecls(@This());
    _ = combobox;
}
