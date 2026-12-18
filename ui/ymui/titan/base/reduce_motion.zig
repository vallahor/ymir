//! Reduce motion: one closed policy that every animation reads. The OS preference and an explicit
//! user override give the effective policy; with `.reduced`, durations become 0, springs snap
//! and overscroll does not bounce, so the end state shows in the same frame. No look.

const std = @import("std");

pub const MotionPolicy = enum(u8) {
    full,
    reduced,

    /// A duration under this policy: 0 when reduced, so the change shows at once.
    pub fn duration_ms(policy: MotionPolicy, full_ms: u32) u32 {
        return switch (policy) {
            .full => full_ms,
            .reduced => 0,
        };
    }

    /// The scale of a decorative overshoot (bounce, rubber band): 0 when reduced.
    pub fn bounce_scale(policy: MotionPolicy) f32 {
        return switch (policy) {
            .full => 1,
            .reduced => 0,
        };
    }
};

/// The user choice over the OS preference.
pub const MotionOverride = enum(u8) { follow_system, full, reduced };

pub const ReduceMotionState = struct {
    /// The last preference the OS gave.
    system: MotionPolicy = .full,
    override: MotionOverride = .follow_system,

    /// The policy that animations use.
    pub fn effective(state: ReduceMotionState) MotionPolicy {
        return switch (state.override) {
            .follow_system => state.system,
            .full => .full,
            .reduced => .reduced,
        };
    }

    /// Records the OS preference. Returns true when the effective policy changed.
    pub fn set_system(state: *ReduceMotionState, policy: MotionPolicy) bool {
        const before = state.effective();
        state.system = policy;
        return before != state.effective();
    }

    /// Records the user override. Returns true when the effective policy changed.
    pub fn set_override(state: *ReduceMotionState, override: MotionOverride) bool {
        const before = state.effective();
        state.override = override;
        return before != state.effective();
    }
};

test "titan: base reduce motion override wins over the system preference" {
    var state: ReduceMotionState = .{};
    try std.testing.expectEqual(MotionPolicy.full, state.effective());
    try std.testing.expect(state.set_system(.reduced));
    try std.testing.expectEqual(MotionPolicy.reduced, state.effective());
    try std.testing.expect(state.set_override(.full));
    try std.testing.expectEqual(MotionPolicy.full, state.effective());
    // The OS change does not show while the override holds.
    try std.testing.expect(!state.set_system(.full));
    try std.testing.expect(state.set_override(.reduced));
    try std.testing.expect(!state.set_override(.reduced));
    try std.testing.expect(state.set_override(.follow_system));
    try std.testing.expectEqual(MotionPolicy.full, state.effective());
}

test "titan: base reduce motion collapses durations and bounce" {
    try std.testing.expectEqual(200, MotionPolicy.full.duration_ms(200));
    try std.testing.expectEqual(0, MotionPolicy.reduced.duration_ms(200));
    try std.testing.expectEqual(1, MotionPolicy.full.bounce_scale());
    try std.testing.expectEqual(0, MotionPolicy.reduced.bounce_scale());
}
