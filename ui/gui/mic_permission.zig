//! macOS can return silence instead of an open error when recording is denied.
const builtin = @import("builtin");
const manifest linksection("__TEXT,__info_plist") = @embedFile("Info.plist").*;
comptime {
    if (builtin.os.tag == .macos) @export(&manifest, .{ .name = "ymir_usage_description" });
}
extern fn objc_getClass([*:0]const u8) ?*anyopaque;
extern fn sel_registerName([*:0]const u8) *anyopaque;
extern fn objc_msgSend() void;
extern const AVMediaTypeAudio: *anyopaque;
extern var _NSConcreteGlobalBlock: anyopaque;
// Apple Block ABI: a global, capture-free completion block. The UI polls authorizationStatus.
const Descriptor = extern struct { reserved: usize = 0, size: usize = @sizeOf(Block) };
const Block = extern struct {
    isa: *anyopaque = &_NSConcreteGlobalBlock,
    flags: c_int = 1 << 28,
    reserved: c_int = 0,
    invoke: *const fn (*const Block, bool) callconv(.c) void = finished,
    descriptor: *const Descriptor = &descriptor,
};
const descriptor: Descriptor = .{};
const block: Block = .{};
fn finished(_: *const Block, _: bool) callconv(.c) void {}

pub const Status = enum { allowed, waiting, denied };
pub fn status(request: bool) Status {
    if (builtin.os.tag != .macos) return .allowed;
    const device = objc_getClass("AVCaptureDevice") orelse return .denied;
    const get: *const fn (*anyopaque, *anyopaque, *anyopaque) callconv(.c) c_long =
        @ptrCast(&objc_msgSend);
    switch (get(device, sel_registerName("authorizationStatusForMediaType:"), AVMediaTypeAudio)) {
        3 => return .allowed,
        0 => {
            if (request) {
                const Ask = fn (*anyopaque, *anyopaque, *anyopaque, *const Block) callconv(.c) void;
                const ask: *const Ask = @ptrCast(&objc_msgSend);
                const sel = sel_registerName("requestAccessForMediaType:completionHandler:");
                ask(device, sel, AVMediaTypeAudio, &block);
            }
            return .waiting;
        },
        else => return .denied,
    }
}
