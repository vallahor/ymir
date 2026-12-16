//! Zig C-ABI declarations matching `sdk/plugin/ymir_plugin.h`.

pub const YMIR_PLUGIN_ABI_MAJOR: u32 = 1;
pub const YMIR_PLUGIN_ABI_MINOR: u32 = 0;
pub const YMIR_PLUGIN_CONTRACT_MAJOR: u32 = 1;

pub const ymir_plugin_string = extern struct {
    data: [*c]const u8 = null,
    len: u64 = 0,
};

pub const ymir_plugin_emit = ?*const fn (
    emit_ctx: ?*anyopaque,
    is_error: i32,
    value: ymir_plugin_string,
) callconv(.c) void;

pub const ymir_plugin_api = extern struct {
    struct_size: u32 = 0,
    abi_major: u32 = 0,
    abi_minor: u32 = 0,
    contract_major: u32 = 0,
    create: ?*const fn (
        config: ymir_plugin_string,
        plugin_ctx: ?*?*anyopaque,
    ) callconv(.c) i32 = null,
    invoke: ?*const fn (
        plugin_ctx: ?*anyopaque,
        operation: ymir_plugin_string,
        input: ymir_plugin_string,
        config: ymir_plugin_string,
        emit: ymir_plugin_emit,
        emit_ctx: ?*anyopaque,
    ) callconv(.c) i32 = null,
    destroy: ?*const fn (plugin_ctx: ?*anyopaque) callconv(.c) void = null,
};
