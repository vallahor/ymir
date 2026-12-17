//! The provider library: normalized types, pure wire adapters, provider descriptors and the
//! host transport.

pub const types = @import("types.zig");
pub const descriptor = @import("descriptor.zig");
pub const Framer = @import("sse.zig");
pub const stream = @import("stream.zig");
pub const tool_args = @import("tool_args.zig");
pub const anthropic = @import("anthropic.zig");
pub const chat = @import("chat.zig");
pub const responses = @import("responses.zig");
pub const responses_ws = @import("responses_ws.zig");
pub const adapter = @import("adapter.zig");
pub const recover = @import("recover.zig");
pub const transport = @import("transport.zig");
pub const fake = @import("fake.zig");
pub const cli = @import("cli.zig");
pub const credential_pool = @import("credential_pool.zig");

test {
    const std = @import("std");
    inline for (.{
        types,
        descriptor,
        Framer,
        stream,
        tool_args,
        anthropic,
        chat,
        responses,
        responses_ws,
        adapter,
        recover,
        transport,
        fake,
        credential_pool,
    }) |module| {
        std.testing.refAllDecls(module);
    }
    _ = @import("golden.zig");
}
