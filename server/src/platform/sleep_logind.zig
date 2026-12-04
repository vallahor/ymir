//! Optional runtime libsystemd dependency. login1 is on the system bus, not the user bus.
const std = @import("std");
const Error = @import("sleep_assertion.zig").Error;
const Bus = opaque {};
const Message = opaque {};
const Z = [*:0]const u8;
const Open = *const fn (*?*Bus) callconv(.c) c_int;
const Close = *const fn (*Bus) callconv(.c) ?*Bus;
const Timeout = *const fn (*Bus, u64) callconv(.c) c_int;
const Call = *const fn (*Bus, Z, Z, Z, Z, ?*anyopaque, *?*Message, Z, ...) callconv(.c) c_int;
const Read = *const fn (*Message, Z, ...) callconv(.c) c_int;
const Unref = *const fn (*Message) callconv(.c) ?*Message;

pub fn inhibit(reason: [:0]const u8) Error!c_int {
    var lib = std.DynLib.open("libsystemd.so.0") catch return error.Unsupported;
    defer lib.close();
    const open_user = lib.lookup(Open, "sd_bus_open_user") orelse return error.Unsupported;
    const open_system = lib.lookup(Open, "sd_bus_open_system") orelse return error.Unsupported;
    const close = lib.lookup(Close, "sd_bus_unref") orelse return error.Unsupported;
    const timeout = lib.lookup(Timeout, "sd_bus_set_method_call_timeout") orelse
        return error.Unsupported;
    const call = lib.lookup(Call, "sd_bus_call_method") orelse return error.Unsupported;
    const read = lib.lookup(Read, "sd_bus_message_read") orelse return error.Unsupported;
    const unref = lib.lookup(Unref, "sd_bus_message_unref") orelse return error.Unsupported;

    var user: ?*Bus = null;
    if (open_user(&user) < 0) return error.NoSessionBus;
    _ = close(user.?);
    var bus: ?*Bus = null;
    if (open_system(&bus) < 0) return error.InhibitFailed;
    defer _ = close(bus.?);
    if (timeout(bus.?, std.time.us_per_s) < 0) return error.InhibitFailed;
    var reply: ?*Message = null;
    const result = call(
        bus.?,
        "org.freedesktop.login1",
        "/org/freedesktop/login1",
        "org.freedesktop.login1.Manager",
        "Inhibit",
        null,
        &reply,
        "ssss",
        @as(Z, "sleep:idle"),
        @as(Z, "ymir"),
        reason.ptr,
        @as(Z, "block"),
    );
    if (result < 0) return error.InhibitFailed;
    defer _ = unref(reply.?);
    var borrowed: c_int = undefined;
    if (read(reply.?, "h", &borrowed) <= 0) return error.InhibitFailed;
    // The reply owns the original fd; a runner must not inherit the host's duplicate.
    const owned = std.c.fcntl(borrowed, std.c.F.DUPFD_CLOEXEC, @as(c_int, 0));
    if (owned < 0) return error.InhibitFailed;
    return owned;
}
