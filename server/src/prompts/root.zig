//! Pure-data model-facing text: system prompts, role texts, fold prompts, codemode descriptions,
//! help prose, and guide notes. Zero runtime or server dependencies.

pub const system = @import("system.zig");
pub const codemode = @import("codemode.zig");
pub const guides = @import("guides.zig");

test {
    const std = @import("std");
    std.testing.refAllDecls(system);
    std.testing.refAllDecls(codemode);
    std.testing.refAllDecls(guides);
}
