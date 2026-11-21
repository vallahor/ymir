//! Plugins: Lua on the one evaluator with the harness API only, or native over the C ABI of
//! sdk/plugin/ymir_plugin.h. A package is a manifest and its entry; its registration is a batch
//! of descriptors the registry publishes as one set.
pub const manifest = @import("manifest.zig");
pub const descriptor = @import("descriptor.zig");
pub const registry = @import("registry.zig");
pub const invoke = @import("invoke.zig");
pub const lua_plugin = @import("lua_plugin.zig");
pub const native_plugin = @import("native_plugin.zig");
pub const package = @import("package.zig");
pub const custom_wire = @import("custom_wire.zig");
pub const check = @import("check.zig");
pub const consent = @import("consent.zig");
pub const host = @import("host.zig");
pub const cli = @import("cli.zig");
pub const service = @import("service.zig");

test {
    _ = manifest;
    _ = descriptor;
    _ = registry;
    _ = invoke;
    _ = lua_plugin;
    _ = native_plugin;
    _ = package;
    _ = custom_wire;
    _ = check;
    _ = consent;
    _ = host;
    _ = service;
    _ = @import("custom_wire_test.zig");
}
