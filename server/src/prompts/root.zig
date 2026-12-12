//! Pure-data model-facing text: system prompts, role texts, fold prompts, codemode descriptions,
//! help prose, guide notes, and coordination receipts/refusals. Zero runtime or server
//! dependencies.

pub const system = @import("system.zig");
pub const codemode = @import("codemode.zig");
pub const guides = @import("guides.zig");
pub const coordination = @import("coordination.zig");

test {
    const std = @import("std");
    std.testing.refAllDecls(system);
    std.testing.refAllDecls(codemode);
    std.testing.refAllDecls(guides);
    std.testing.refAllDecls(coordination);
}
