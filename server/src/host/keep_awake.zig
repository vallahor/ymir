//! Host sleep policy. All times are from the host loop's monotonic clock.
const std = @import("std");

const files = @import("../settings/files.zig");
const layers = @import("../settings/layers.zig");
const table = @import("../settings/table.zig");
const Setting = table.KeepAwake;
const native = @import("../platform/sleep_assertion.zig");
const GRACE_NS = 60 * std.time.ns_per_s;

/// Only the global layer can control host-wide power management.
pub fn setting_at_start(gpa: std.mem.Allocator, io: std.Io, file: []const u8) Setting {
    if (file.len == 0) return .when_working;
    var storage: std.heap.ArenaAllocator = .init(gpa);
    defer storage.deinit();
    const read = files.read_layer(storage.allocator(), io, .cwd(), file) catch |err| {
        std.log.warn("host: cannot read keep_awake: {t}", .{err});
        return .when_working;
    };
    if (read.failure) |why| std.log.warn("host: {s}", .{why});
    const raw = read.values.get(@tagName(table.Key.keep_awake)) orelse return .when_working;
    if (layers.plain_string(raw)) |word| if (std.meta.stringToEnum(Setting, word)) |known|
        return known;
    std.log.warn("host: invalid keep_awake; using when_working", .{});
    return .when_working;
}

pub const Policy = struct {
    idle_since_ns: ?u64 = null,

    active: bool = false,

    fn wanted(policy: *Policy, setting: Setting, count: u32, now_ns: u64) bool {
        if (setting == .never) {
            policy.* = .{};
        } else if (count != 0) {
            policy.* = .{ .active = true };
        } else if (policy.active) {
            const since = policy.idle_since_ns orelse now_ns;
            policy.idle_since_ns = since;
            if (now_ns - since >= GRACE_NS) policy.* = .{};
        }
        return policy.active;
    }
};

/// Owned by the host loop thread, including the final release at shutdown.
pub const Controller = struct {
    policy: Policy = .{},
    assertion: ?native.Handle = null,
    warned: bool = false,

    pub fn update(c: *Controller, setting: Setting, count: u32, now_ns: u64) void {
        const was_active = c.policy.active;
        if (!c.policy.wanted(setting, count, now_ns)) return c.release();
        if (was_active or c.assertion != null) return;
        c.assertion = native.acquire(count) catch |err| {
            c.warn(err);
            return;
        };
    }

    pub fn release(c: *Controller) void {
        const handle = c.assertion orelse return;
        // In particular, do not retry close(2) with a possibly recycled fd number.
        c.assertion = null;
        native.release(handle) catch |err| c.warn(err);
    }

    fn warn(c: *Controller, err: native.Error) void {
        if (!c.warned) std.log.warn("host: sleep assertion: {t}", .{err});
        c.warned = true;
    }
};

test "keep awake: work, overlap, short gaps, expiry and opt-out" {
    var policy: Policy = .{};
    const expect = std.testing.expect;
    try expect(!policy.wanted(.when_working, 0, 0));
    try expect(policy.wanted(.when_working, 2, 1));
    try expect(policy.wanted(.when_working, 1, 2));
    try expect(policy.wanted(.when_working, 0, 3));
    try expect(policy.wanted(.when_working, 0, GRACE_NS));
    try expect(policy.wanted(.when_working, 1, GRACE_NS + 1));
    try expect(policy.wanted(.when_working, 0, GRACE_NS + 2));
    try expect(!policy.wanted(.when_working, 0, 2 * GRACE_NS + 2));
    try expect(!policy.wanted(.never, 1, 2 * GRACE_NS + 3));
    try expect(policy.wanted(.when_working, 1, 2 * GRACE_NS + 4));
    try expect(!policy.wanted(.never, 0, 2 * GRACE_NS + 5));
    try expect(!policy.wanted(.when_working, 0, 2 * GRACE_NS + 6));
}
