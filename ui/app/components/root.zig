//! Ymir's design system (L4): tokens, recipes and components built only from Titan. A look or a
//! component that two screens use moves here. It imports `titan` only, never `ymui` or `levi`
//! (`zig build layer_check`).

const std = @import("std");
const titan = @import("titan");

/// The Titan API this design system is built on.
pub const Titan = titan;

test {
    std.testing.refAllDecls(@This());
}
