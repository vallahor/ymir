//! Plugins: Lua on the one evaluator with the harness API only, or native over the C ABI of
//! sdk/plugin/ymir_plugin.h. A package is a manifest and its entry; its registration is a batch
//! of descriptors the registry publishes as one set.
pub const manifest = @import("manifest.zig");
pub const descriptor = @import("descriptor.zig");
pub const Registry = @import("registry.zig");
pub const Plugin = @import("invoke.zig");
pub const LuaPlugin = @import("lua_plugin.zig");
pub const NativePlugin = @import("native_plugin.zig");
pub const Package = @import("package.zig");
pub const custom_wire = @import("custom_wire.zig");
pub const check = @import("check.zig");
pub const consent = @import("consent.zig");
pub const Host = @import("host.zig");
pub const cli = @import("cli.zig");
pub const service = @import("service.zig");

test {
    _ = manifest;
    _ = descriptor;
    _ = Registry;
    _ = Plugin;
    _ = LuaPlugin;
    _ = NativePlugin;
    _ = Package;
    _ = custom_wire;
    _ = check;
    _ = consent;
    _ = Host;
    _ = cli;
    _ = service;
    _ = @import("custom_wire_test.zig");
    _ = @import("provider_catalog.zig");
    _ = @import("service_test.zig");
    _ = @import("websocket.zig");
    _ = @import("websocket_test.zig");
}
