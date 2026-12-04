//! Durable nets: the handlers of a transition and their typed result records (docs/workers.md).

pub const blocks = @import("blocks.zig");
pub const engine = @import("engine.zig");
pub const handlers = @import("handlers.zig");
pub const markdown = @import("markdown.zig");
pub const store = @import("store.zig");

test {
    _ = blocks;
    _ = @import("builtin_nets_test.zig");
    _ = engine;
    _ = @import("engine_test.zig");
    _ = handlers;
    _ = @import("handlers_test.zig");
    _ = markdown;
    _ = @import("markdown_test.zig");
    _ = store;
}
