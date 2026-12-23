//! Pure-data model-facing text: system prompts, role texts, fold prompts, codemode descriptions,
//! help prose, guide notes, hint prose, and coordination receipts/refusals. The texts are the
//! .zon files (texts.zig); the user and the project can override them (overrides.zig).

pub const system = @import("system.zig");
pub const codemode = @import("codemode.zig");
pub const guides = @import("guides.zig");
pub const hints = @import("hints.zig");
pub const coordination = @import("coordination.zig");
pub const topics = @import("topics.zig");

test {
    const std = @import("std");
    std.testing.refAllDecls(system);
    std.testing.refAllDecls(codemode);
    std.testing.refAllDecls(guides);
    std.testing.refAllDecls(hints);
    std.testing.refAllDecls(coordination);
    std.testing.refAllDecls(topics);
    std.testing.refAllDecls(overrides);
    std.testing.refAllDecls(cli);
}
pub const texts = @import("texts.zig");
pub const overrides = @import("overrides.zig");
pub const cli = @import("cli.zig");
