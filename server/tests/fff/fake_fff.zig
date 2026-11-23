//! A library with fff's function names whose index never opens: the search tests load it to
//! check that a broken fff falls back. Every call that gives a result fails.

const FfiResult = extern struct {
    success: bool,
    error_text: ?[*:0]const u8,
    handle: ?*anyopaque,
    int_value: i64,
};

var failed: FfiResult = .{
    .success = false,
    .error_text = "fake fff: no index",
    .handle = null,
    .int_value = 0,
};

fn fail() ?*FfiResult {
    return &failed;
}

export fn fff_create_instance_with(_: *const anyopaque) callconv(.c) ?*FfiResult {
    return fail();
}
export fn fff_destroy(_: *anyopaque) callconv(.c) void {}
export fn fff_wait_for_scan(_: *anyopaque, _: u64) callconv(.c) ?*FfiResult {
    return fail();
}
export fn fff_scan_files(_: *anyopaque) callconv(.c) ?*FfiResult {
    return fail();
}
export fn fff_search_mixed(
    _: *anyopaque,
    _: [*:0]const u8,
    _: [*:0]const u8,
    _: u32,
    _: u32,
    _: u32,
    _: i32,
    _: u32,
) callconv(.c) ?*FfiResult {
    return fail();
}
export fn fff_mixed_search_result_get_item(_: *anyopaque, _: u32) callconv(.c) ?*const anyopaque {
    return null;
}
export fn fff_free_mixed_search_result(_: *anyopaque) callconv(.c) void {}
/// The one result is static: nothing to free.
export fn fff_free_result(_: *FfiResult) callconv(.c) void {}
export fn fff_live_grep_ex(
    _: *anyopaque,
    _: [*:0]const u8,
    _: u8,
    _: u64,
    _: u32,
    _: bool,
    _: u32,
    _: u32,
    _: u64,
    _: bool,
    _: u32,
    _: u32,
    _: u8,
) callconv(.c) ?*FfiResult {
    return fail();
}
export fn fff_free_grep_result(_: *anyopaque) callconv(.c) void {}
export fn fff_glob(
    _: *anyopaque,
    _: [*:0]const u8,
    _: ?[*:0]const u8,
    _: u32,
    _: u32,
    _: u32,
) callconv(.c) ?*FfiResult {
    return fail();
}
export fn fff_free_search_result(_: *anyopaque) callconv(.c) void {}
