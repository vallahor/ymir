//! The wire client the TUI and the GUI share: the connection to the host, the typed methods,
//! the event stream and the host discovery. It talks to ymir-server only through the wire and
//! imports no server code.

const std = @import("std");

pub const ask = @import("ask.zig");
pub const diff = @import("diff.zig");
pub const time = @import("time.zig");
pub const provider_usage = @import("provider_usage.zig");
pub const ProviderUsage = @import("ProviderUsage.zig");
pub const usage_format = @import("usage_format.zig");
pub const markdown = @import("markdown.zig");
pub const prompt_image = @import("prompt_image.zig");
pub const queue_order = @import("queue_order.zig");
pub const status = @import("status.zig");
pub const workflow_status = @import("workflow_status.zig");
pub const wire = @import("wire.zig");
pub const client = @import("client.zig");
pub const discover = @import("discover.zig");
pub const host_pipe = @import("host_pipe.zig");
pub const Link = @import("Link.zig");
pub const Wake = @import("Wake.zig");
pub const timeline = @import("timeline.zig");
pub const lua_format = @import("lua_format.zig");
pub const script_card = @import("script_card.zig");
pub const tool_words = @import("tool_words.zig");
pub const fixture = @import("fixture.zig");
pub const local_store = @import("local_store.zig");
pub const ephemeral = @import("ephemeral.zig");

pub const Client = client.Client;
pub const Message = client.Message;

test {
    std.testing.refAllDecls(@This());
    _ = @import("client_test.zig");
    _ = @import("lua_format_test.zig");
    _ = prompt_image;
    _ = @import("client_link_test.zig");
    _ = @import("usage_wire_test.zig");
    _ = @import("local_store_test.zig");
    _ = @import("ephemeral_test.zig");
}
