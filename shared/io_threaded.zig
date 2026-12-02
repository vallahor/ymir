//! The `std.Io.Threaded` that ymir's processes run on. On Windows it is std's file with the
//! park fix of tools/threaded_patch.zig: in Zig 0.17.1 a thread alert that no wait took ends
//! the next park, and std then takes it as the unpark (a ReleaseFast ymir.exe crash in
//! `ParkingMutex`). On the other systems it is std's own.
//!
//! The Io of an object stays the same for its whole life: two Threaded files have two sets of
//! futex buckets, so a wait through one never sees a wake through the other.
const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;

pub const Threaded = if (builtin.os.tag == .windows)
    @import("threaded_windows")
else
    std.Io.Threaded;

/// The Init that a process runs on. On Windows: `os_init` with the Io of a new `Threaded` in
/// `threaded`, which the caller keeps alive while it uses the Io and then deinits. Elsewhere:
/// `os_init` itself, and `threaded` stays null.
pub fn process_init(os_init: std.process.Init, threaded: *?Threaded) std.process.Init {
    assert(threaded.* == null);
    if (comptime builtin.os.tag != .windows) return os_init;
    threaded.* = .init(os_init.gpa, .{
        .argv0 = .init(os_init.minimal.args),
        .environ = os_init.minimal.environ,
    });
    var init = os_init;
    init.io = threaded.*.?.io();
    return init;
}

const testing = std.testing;

test "io_threaded: a pending thread alert does not end a timed futex wait or a sleep" {
    // no reference test: std has no test with a pending alert (grep "NtAlertThreadByThreadId"
    // in lib/std/Io/Threaded/test.zig: none). On std's Threaded the futex wait returns at once
    // and the test fails (Windows 11 ARM64, Debug and ReleaseFast).
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const ntdll = std.os.windows.ntdll;
    var threaded: Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const wait_ms = 100;
    // Windows can end a relative wait a few milliseconds early by the clock that measures it.
    const elapsed_ms_min = 50;

    _ = ntdll.NtAlertThreadByThreadId(@intCast(std.Thread.getCurrentId()));
    var word: u32 = 0;
    var start = std.Io.Timestamp.now(io, .awake);
    io.futexWaitTimeout(u32, &word, 0, .{ .duration = .{
        .raw = .fromMilliseconds(wait_ms),
        .clock = .awake,
    } }) catch |err| switch (err) {
        error.Canceled => return error.TestUnexpectedResult,
    };
    try testing.expect(start.untilNow(io, .awake).toMilliseconds() >= elapsed_ms_min);

    _ = ntdll.NtAlertThreadByThreadId(@intCast(std.Thread.getCurrentId()));
    start = std.Io.Timestamp.now(io, .awake);
    io.sleep(.fromMilliseconds(wait_ms), .awake) catch |err| switch (err) {
        error.Canceled => return error.TestUnexpectedResult,
    };
    try testing.expect(start.untilNow(io, .awake).toMilliseconds() >= elapsed_ms_min);
}
