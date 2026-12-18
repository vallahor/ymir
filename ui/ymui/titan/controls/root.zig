//! Titan controls: generic input controls (button, toggle, field, slider).
//! It imports only `std`, `ymui`, `levi` and other Titan files (`zig build layer_check`).

const std = @import("std");

pub const catalog = @import("catalog.zig");
pub const ButtonPart = catalog.ButtonPart;
pub const TogglePart = catalog.TogglePart;
pub const BadgePart = catalog.BadgePart;
pub const ButtonVariant = catalog.ButtonVariant;
pub const BadgeVariant = catalog.BadgeVariant;
pub const Button = @import("button.zig").Button;
pub const Toggle = @import("toggle.zig").Toggle;
pub const Badge = @import("badge.zig").Badge;

test {
    std.testing.refAllDecls(@This());
}
