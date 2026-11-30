//! Durable nets: the handlers of a transition and their typed result records (docs/nets.md).

pub const handlers = @import("handlers.zig");
pub const markdown = @import("markdown.zig");

test {
    _ = handlers;
    _ = @import("handlers_test.zig");
    _ = markdown;
    _ = @import("markdown_test.zig");
}
