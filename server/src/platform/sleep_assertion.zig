//! A system (not display) sleep assertion. Acquire and release on the same host thread.
const std = @import("std");
const builtin = @import("builtin");

pub const Error = error{ Unsupported, NoSessionBus, InhibitFailed, ReleaseFailed };
pub const Handle = switch (builtin.os.tag) {
    .linux => c_int,
    .macos => u32,
    else => void,
};

pub fn acquire(count: u32) Error!Handle {
    std.debug.assert(count != 0);
    var buffer: ["ymir: 4294967295 runs active".len:0]u8 = undefined;
    const reason = std.mem.printSentinel(&buffer, "ymir: {d} runs active", .{count}, 0) catch
        unreachable;
    switch (builtin.os.tag) {
        .macos => return mac.acquire(reason),
        .linux => return @import("sleep_logind.zig").inhibit(reason),
        .windows => if (SetThreadExecutionState(CONTINUOUS | SYSTEM_REQUIRED) == 0)
            return error.InhibitFailed,
        else => return error.Unsupported,
    }
}

pub fn release(handle: Handle) Error!void {
    switch (builtin.os.tag) {
        .macos => if (mac.IOPMAssertionRelease(handle) != 0) return error.ReleaseFailed,
        .linux => if (std.c.close(handle) != 0) return error.ReleaseFailed,
        .windows => if (SetThreadExecutionState(CONTINUOUS) == 0) return error.ReleaseFailed,
        else => unreachable,
    }
}

const CONTINUOUS: u32 = 0x80000000;
const SYSTEM_REQUIRED: u32 = 1;
extern "kernel32" fn SetThreadExecutionState(u32) callconv(.winapi) u32;

const mac = struct {
    const Ref = *const anyopaque;
    extern "c" fn CFStringCreateWithCString(?Ref, [*:0]const u8, u32) ?Ref;
    extern "c" fn CFRelease(Ref) void;
    extern "c" fn IOPMAssertionCreateWithName(Ref, u32, Ref, *u32) i32;
    extern "c" fn IOPMAssertionRelease(u32) i32;

    fn string(value: [:0]const u8) Error!Ref {
        // kCFStringEncodingUTF8, CoreFoundation/CFString.h.
        return CFStringCreateWithCString(null, value.ptr, 0x08000100) orelse error.InhibitFailed;
    }

    fn acquire(reason: [:0]const u8) Error!u32 {
        const kind = try string("PreventSystemSleep");
        defer CFRelease(kind);
        const name = try string(reason);
        defer CFRelease(name);
        var id: u32 = undefined;
        // kIOPMAssertionLevelOn, IOKit/pwr_mgt/IOPMLib.h.
        if (IOPMAssertionCreateWithName(kind, 255, name, &id) != 0) return error.InhibitFailed;
        return id;
    }

    extern "c" fn IOPMCopyAssertionsByProcess(*?Ref) i32;
    extern "c" fn CFNumberCreate(?Ref, c_long, *const c_int) ?Ref;
    extern "c" fn CFDictionaryGetValue(Ref, Ref) ?Ref;
    extern "c" fn CFArrayGetCount(Ref) c_long;
    extern "c" fn CFArrayGetValueAtIndex(Ref, c_long) Ref;
    extern "c" fn CFEqual(Ref, Ref) u8;

    fn listed(reason: [:0]const u8) !bool {
        var by_pid: ?Ref = null;
        if (IOPMCopyAssertionsByProcess(&by_pid) != 0) return error.ReadAssertionsFailed;
        const dict = by_pid orelse return error.ReadAssertionsFailed;
        defer CFRelease(dict);
        const pid = std.c.getpid();
        // kCFNumberIntType: the dictionary is keyed by process ID.
        const key = CFNumberCreate(null, 9, &pid) orelse return error.OutOfMemory;
        defer CFRelease(key);
        const list = CFDictionaryGetValue(dict, key) orelse return false;
        const type_key = try string("AssertType");
        defer CFRelease(type_key);
        const name_key = try string("AssertName");
        defer CFRelease(name_key);
        const kind = try string("PreventSystemSleep");
        defer CFRelease(kind);
        const name = try string(reason);
        defer CFRelease(name);
        const count = CFArrayGetCount(list);
        var index: c_long = 0;
        while (index < count) : (index += 1) {
            const row = CFArrayGetValueAtIndex(list, index);
            const t = CFDictionaryGetValue(row, type_key) orelse continue;
            const n = CFDictionaryGetValue(row, name_key) orelse continue;
            if (CFEqual(kind, t) != 0 and CFEqual(name, n) != 0) return true;
        }
        return false;
    }
};

test "keep awake: macOS lists this process's system assertion only until release" {
    if (builtin.os.tag != .macos) {
        std.debug.print("IOPMCopyAssertionsByProcess needs macOS\n", .{});
        return error.SkipZigTest;
    }
    const reason = "ymir: 37 runs active";
    try std.testing.expect(!try mac.listed(reason));
    {
        const handle = try acquire(37);
        defer release(handle) catch @panic("failed to release test assertion");
        try std.testing.expect(try mac.listed(reason));
    }
    try std.testing.expect(!try mac.listed(reason));
}
