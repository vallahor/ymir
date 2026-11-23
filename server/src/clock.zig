//! The clock interface: one monotonic source and one wall source. Production code takes a
//! `Clock` value; tests pass a `FakeClock` through the same interface, so no production
//! struct carries a test hook.

const std = @import("std");

pub const Clock = struct {
    context: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Nanoseconds since an unspecified start; never goes back.
        monotonic_ns: *const fn (context: *anyopaque) u64,
        /// Milliseconds since 1970-01-01 UTC; can jump when the system time changes.
        wall_ms: *const fn (context: *anyopaque) i64,
    };

    pub fn monotonic_ns(clock: Clock) u64 {
        return clock.vtable.monotonic_ns(clock.context);
    }

    pub fn wall_ms(clock: Clock) i64 {
        return clock.vtable.wall_ms(clock.context);
    }
};

/// The operating system clocks, read through `std.Io`.
pub const SystemClock = struct {
    io: std.Io,

    pub fn init(io: std.Io) SystemClock {
        return .{ .io = io };
    }

    pub fn clock(self: *SystemClock) Clock {
        return .{ .context = self, .vtable = &vtable };
    }

    const vtable: Clock.VTable = .{
        .monotonic_ns = system_monotonic_ns,
        .wall_ms = system_wall_ms,
    };

    fn system_monotonic_ns(context: *anyopaque) u64 {
        const self: *SystemClock = @ptrCast(@alignCast(context));
        const now = std.Io.Clock.awake.now(self.io);
        return @intCast(@max(now.nanoseconds, 0));
    }

    fn system_wall_ms(context: *anyopaque) i64 {
        const self: *SystemClock = @ptrCast(@alignCast(context));
        const now = std.Io.Clock.real.now(self.io);
        return @intCast(@divFloor(now.nanoseconds, std.time.ns_per_ms));
    }
};

/// A clock that moves only when the test moves it.
pub const FakeClock = struct {
    monotonic: u64 = 0,
    wall: i64 = 0,

    pub fn clock(self: *FakeClock) Clock {
        return .{ .context = self, .vtable = &vtable };
    }

    /// Moves both sources forward by `ns`.
    pub fn advance_ns(self: *FakeClock, ns: u64) void {
        self.monotonic += ns;
        self.wall += @intCast(@divFloor(ns, std.time.ns_per_ms));
    }

    /// Sets the wall source only, as a system time change does.
    pub fn set_wall_ms(self: *FakeClock, ms: i64) void {
        self.wall = ms;
    }

    const vtable: Clock.VTable = .{ .monotonic_ns = fake_monotonic_ns, .wall_ms = fake_wall_ms };

    fn fake_monotonic_ns(context: *anyopaque) u64 {
        const self: *FakeClock = @ptrCast(@alignCast(context));
        return self.monotonic;
    }

    fn fake_wall_ms(context: *anyopaque) i64 {
        const self: *FakeClock = @ptrCast(@alignCast(context));
        return self.wall;
    }
};

test "clock: the fake clock moves only when advanced" {
    var fake: FakeClock = .{ .monotonic = 5, .wall = 1_000 };
    const clock = fake.clock();
    try std.testing.expectEqual(@as(u64, 5), clock.monotonic_ns());
    fake.advance_ns(3 * std.time.ns_per_ms);
    try std.testing.expectEqual(@as(u64, 5 + 3 * std.time.ns_per_ms), clock.monotonic_ns());
    try std.testing.expectEqual(@as(i64, 1_003), clock.wall_ms());
    fake.set_wall_ms(10);
    try std.testing.expectEqual(@as(i64, 10), clock.wall_ms());
    try std.testing.expectEqual(@as(u64, 5 + 3 * std.time.ns_per_ms), clock.monotonic_ns());
}

test "clock: the system monotonic source does not go back" {
    var system: SystemClock = .init(std.testing.io);
    const clock = system.clock();
    const first = clock.monotonic_ns();
    const second = clock.monotonic_ns();
    try std.testing.expect(second >= first);
    // After 2020-01-01: the wall source counts from the Unix epoch.
    try std.testing.expect(clock.wall_ms() > 1_577_836_800_000);
}
