//! Ymir's design system (L4): tokens, recipes and components built only from Titan. A look or a
//! component that two screens use moves here. It imports `titan` only, never `ymui` or `levi`
//! (`zig build layer_check`).

const std = @import("std");
const titan = @import("titan");

/// The Titan API this design system is built on.
pub const Titan = titan;

pub const ymir_ds = @import("ymir_ds.zig");
pub const YmirDS = ymir_ds.YmirDS;
pub const Ymir = ymir_ds.Ymir;
pub const targino_source = ymir_ds.targino_source;
pub const compile_targino = ymir_ds.compile_targino;
pub const StatusBadge = @import("status_badge.zig");
pub const StatusCard = @import("status_card.zig");
pub const ActionRow = @import("action_row.zig");
test {
    std.testing.refAllDecls(@This());
}
