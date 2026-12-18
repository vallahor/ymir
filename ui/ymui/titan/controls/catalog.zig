//! The part and default variant enums of the Titan base controls. A design system may replace
//! a variant enum (`ButtonVariant`, `BadgeVariant`); the part enums are fixed per control.

pub const ButtonPart = enum(u8) { root, label, leading, trailing };
pub const TogglePart = enum(u8) { root, track, thumb, label };
pub const BadgePart = enum(u8) { root, label };

pub const ButtonVariant = enum(u8) { primary, secondary, subtle, danger, link };
pub const ToggleVariant = enum(u8) { standard };
pub const BadgeVariant = enum(u8) { neutral, accent, success, warning, danger };
