//! Durable nets: the handlers of a transition and their typed result records (docs/nets.md).

pub const handlers = @import("handlers.zig");

test {
    _ = handlers;
    _ = @import("handlers_test.zig");
}
