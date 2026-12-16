//! Leaf test root for provider wire adapters, streams, descriptors, usage, and golden tests.
//! Kept independent of tree-sitter, stb_png, fixture binaries, agent, codemode, runner, and host.

test {
    _ = @import("providers/types.zig");
    _ = @import("providers/descriptor.zig");
    _ = @import("providers/sse.zig");
    _ = @import("providers/stream.zig");
    _ = @import("providers/tool_args.zig");
    _ = @import("providers/anthropic.zig");
    _ = @import("providers/chat.zig");
    _ = @import("providers/responses.zig");
    _ = @import("providers/adapter.zig");
    _ = @import("providers/recover.zig");
    _ = @import("providers/fake.zig");
    _ = @import("providers/cli.zig");
    _ = @import("providers/credential_pool.zig");
    _ = @import("providers/UsageCache.zig");
    _ = @import("providers/UsageSnapshot.zig");
    _ = @import("telemetry.zig");
    _ = @import("agent/cache_watch.zig");
}
