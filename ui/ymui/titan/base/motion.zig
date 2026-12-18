//! Motion: easing curves, damped springs with smooth retargeting, and the presence state machine
//! that runs enter and exit animations. Pure values with no allocation; with reduce motion, each
//! one goes to its end state in the same call, so a settled animation asks for no frame. No look.

const std = @import("std");
const assert = std.debug.assert;
const reduce_motion = @import("reduce_motion.zig");
const MotionPolicy = reduce_motion.MotionPolicy;

pub const Easing = enum(u8) {
    linear,
    ease_in,
    ease_out,
    ease_in_out,
    cubic_out,
    expo_out,
    /// A short underdamped settle: the only curve that goes past 1.
    spring_like,

    /// The curve at `t`, with `t` clamped to [0, 1] (NaN counts as 0). Each curve gives exactly
    /// 0 at 0 and 1 at 1.
    pub fn evaluate(easing: Easing, t: f32) f32 {
        if (!(t > 0)) return 0;
        if (t >= 1) return 1;
        return switch (easing) {
            .linear => t,
            .ease_in => t * t,
            .ease_out => 1 - (1 - t) * (1 - t),
            .ease_in_out => if (t < 0.5) 2 * t * t else 1 - 2 * (1 - t) * (1 - t),
            .cubic_out => 1 - (1 - t) * (1 - t) * (1 - t),
            // Scaled so the curve reaches 1 at t = 1 with no step.
            .expo_out => (1 - @exp2(-10 * t)) / (1 - @exp2(@as(f32, -10))),
            .spring_like => 1 - @exp(-7 * t) * @cos(2 * std.math.pi * t),
        };
    }
};

/// A damped spring with mass. A value at rest is within `rest_delta` of the target and moves
/// slower than `rest_velocity` (units per second).
pub const SpringConfig = struct {
    stiffness: f32,
    damping: f32,
    mass: f32 = 1,
    rest_delta: f32 = 0.001,
    rest_velocity: f32 = 0.01,

    /// Fast, with a very small overshoot.
    pub const snappy: SpringConfig = .{ .stiffness = 400, .damping = 36 };
    /// Slow and soft, close to critical damping.
    pub const gentle: SpringConfig = .{ .stiffness = 120, .damping = 20 };
    /// Visible overshoot and a few oscillations.
    pub const bouncy: SpringConfig = .{ .stiffness = 300, .damping = 12 };
    /// Fast and critically damped: no overshoot.
    pub const stiff: SpringConfig = .{ .stiffness = 700, .damping = 53 };

    pub fn damping_ratio(config: SpringConfig) f32 {
        return config.damping / (2 * @sqrt(config.stiffness * config.mass));
    }
};

/// The fixed integration substep. At the stiffest preset it keeps the semi-implicit step stable.
pub const SUBSTEP_S: f32 = 1.0 / 240.0;
/// A longer frame gap (a hidden window, a debugger stop) advances the spring by this much only.
pub const STEP_S_MAX: f32 = 0.1;
pub const SUBSTEP_COUNT_MAX: u32 = 25;

comptime {
    assert(@as(f32, @floatFromInt(SUBSTEP_COUNT_MAX)) * SUBSTEP_S >= STEP_S_MAX);
}

pub const SpringState = struct {
    value: f32,
    velocity: f32 = 0,
    target: f32,
    settled: bool = true,
    config: SpringConfig = .snappy,

    /// A spring at rest at `value`.
    pub fn at(value: f32, config: SpringConfig) SpringState {
        return .{ .value = value, .target = value, .config = config };
    }

    pub fn is_settled(spring: SpringState) bool {
        return spring.settled;
    }

    /// Puts the spring at rest on `target`. A target that is not finite keeps the old target.
    pub fn snap_to(spring: *SpringState, target: f32) void {
        if (std.math.isFinite(target)) spring.target = target;
        spring.value = spring.target;
        spring.velocity = 0;
        spring.settled = true;
    }

    /// Changes the target and keeps the value and the velocity, so the motion has no jump.
    /// With reduce motion, the spring goes to rest on the new target at once. A target that is
    /// not finite (an input fault) is ignored, so the spring can still settle.
    pub fn retarget(spring: *SpringState, new_target: f32, policy: MotionPolicy) void {
        if (!std.math.isFinite(new_target)) return;
        switch (policy) {
            .reduced => spring.snap_to(new_target),
            .full => {
                spring.target = new_target;
                spring.settled = spring.value == new_target and spring.velocity == 0;
            },
        }
    }

    /// Advances the spring by `dt_s` seconds (clamped to `STEP_S_MAX`) in equal substeps of at
    /// most `SUBSTEP_S`, and returns the value. A settled spring does not change. A gap that is
    /// 0, negative or NaN does not move it; a value or velocity that is no longer finite (an
    /// overflow) puts it at rest on the target, so it never runs unsettled forever.
    pub fn step(spring: *SpringState, dt_s: f32, policy: MotionPolicy) f32 {
        assert(spring.config.stiffness > 0);
        assert(spring.config.mass > 0);
        assert(spring.config.damping >= 0);
        if (spring.settled) return spring.value;
        switch (policy) {
            .reduced => {
                spring.snap_to(spring.target);
                return spring.value;
            },
            .full => {},
        }
        const dt = std.math.clamp(if (std.math.isNan(dt_s)) 0 else dt_s, 0, STEP_S_MAX);
        if (dt == 0) return spring.value;
        const count_float = std.math.clamp(
            @ceil(dt / SUBSTEP_S),
            1,
            @as(f32, @floatFromInt(SUBSTEP_COUNT_MAX)),
        );
        const count: u32 = @intFromFloat(count_float);
        const h = dt / count_float;
        const config = spring.config;
        var value = spring.value;
        var velocity = spring.velocity;
        for (0..count) |_| {
            const force = -config.stiffness * (value - spring.target) - config.damping * velocity;
            velocity += force / config.mass * h;
            value += velocity * h;
        }
        if (!std.math.isFinite(value) or !std.math.isFinite(velocity)) {
            spring.snap_to(spring.target);
            return spring.value;
        }
        spring.value = value;
        spring.velocity = velocity;
        const near = @abs(value - spring.target) <= config.rest_delta;
        if (near and @abs(velocity) <= config.rest_velocity) spring.snap_to(spring.target);
        return spring.value;
    }
};

pub const PresencePhase = enum(u8) { hidden, entering, visible, exiting };

/// Enter and exit of a dialog, popover or toast. `progress` goes from 0 (hidden) to 1 (visible);
/// a new `show` or `hide` in flight turns back from the current progress.
pub const Presence = struct {
    phase: PresencePhase = .hidden,
    progress: f32 = 0,
    enter_ms: u32 = 150,
    exit_ms: u32 = 100,
    enter_easing: Easing = .cubic_out,
    exit_easing: Easing = .ease_in,

    /// The part is in the tree: visible or on its way in or out.
    pub fn is_mounted(presence: Presence) bool {
        return presence.phase != .hidden;
    }

    /// The part needs another frame.
    pub fn is_animating(presence: Presence) bool {
        return switch (presence.phase) {
            .entering, .exiting => true,
            .hidden, .visible => false,
        };
    }

    /// The eased progress, for opacity or scale.
    pub fn value(presence: Presence) f32 {
        return switch (presence.phase) {
            .entering, .visible => presence.enter_easing.evaluate(presence.progress),
            .exiting, .hidden => presence.exit_easing.evaluate(presence.progress),
        };
    }

    pub fn show(presence: *Presence, policy: MotionPolicy) void {
        switch (presence.phase) {
            .hidden, .exiting => presence.phase = .entering,
            .entering, .visible => {},
        }
        if (presence.phase == .entering and policy.duration_ms(presence.enter_ms) == 0) {
            presence.phase = .visible;
            presence.progress = 1;
        }
    }

    pub fn hide(presence: *Presence, policy: MotionPolicy) void {
        switch (presence.phase) {
            .visible, .entering => presence.phase = .exiting,
            .exiting, .hidden => {},
        }
        if (presence.phase == .exiting and policy.duration_ms(presence.exit_ms) == 0) {
            presence.phase = .hidden;
            presence.progress = 0;
        }
    }

    /// Advances by `dt_ms`. Returns true while another frame is needed.
    pub fn step(presence: *Presence, dt_ms: u32, policy: MotionPolicy) bool {
        assert(presence.progress >= 0 and presence.progress <= 1);
        switch (presence.phase) {
            .hidden, .visible => return false,
            .entering => {
                const duration_ms = policy.duration_ms(presence.enter_ms);
                const done = duration_ms == 0 or
                    presence.progress + ratio(dt_ms, duration_ms) >= 1;
                if (done) {
                    presence.phase = .visible;
                    presence.progress = 1;
                    return false;
                }
                presence.progress += ratio(dt_ms, duration_ms);
                return true;
            },
            .exiting => {
                const duration_ms = policy.duration_ms(presence.exit_ms);
                const done = duration_ms == 0 or
                    presence.progress - ratio(dt_ms, duration_ms) <= 0;
                if (done) {
                    presence.phase = .hidden;
                    presence.progress = 0;
                    return false;
                }
                presence.progress -= ratio(dt_ms, duration_ms);
                return true;
            },
        }
    }

    fn ratio(dt_ms: u32, duration_ms: u32) f32 {
        assert(duration_ms > 0);
        return @as(f32, @floatFromInt(dt_ms)) / @as(f32, @floatFromInt(duration_ms));
    }
};

const testing = std.testing;

test "titan: base easing curves start at 0, end at 1 and clamp t" {
    for (std.enums.values(Easing)) |easing| {
        try testing.expectEqual(0, easing.evaluate(0));
        try testing.expectEqual(1, easing.evaluate(1));
        try testing.expectEqual(0, easing.evaluate(-3));
        try testing.expectEqual(1, easing.evaluate(4));
        try testing.expectEqual(0, easing.evaluate(std.math.nan(f32)));
    }
}

test "titan: base easing curves other than spring_like rise monotonically in [0, 1]" {
    for (std.enums.values(Easing)) |easing| {
        var previous: f32 = 0;
        var peak: f32 = 0;
        for (0..201) |i| {
            const v = easing.evaluate(@as(f32, @floatFromInt(i)) / 200);
            peak = @max(peak, v);
            switch (easing) {
                .spring_like => {},
                else => {
                    try testing.expect(v >= previous);
                    try testing.expect(v <= 1);
                },
            }
            previous = v;
        }
        switch (easing) {
            .spring_like => try testing.expect(peak > 1 and peak < 1.1),
            else => try testing.expectEqual(1, peak),
        }
    }
}

test "titan: base spring converges to the target and settles exactly" {
    const configs = [_]SpringConfig{ .snappy, .gentle, .bouncy, .stiff };
    for (configs) |config| {
        var spring: SpringState = .at(0, config);
        spring.retarget(100, .full);
        try testing.expect(!spring.is_settled());
        var frames: u32 = 0;
        while (!spring.is_settled()) : (frames += 1) {
            try testing.expect(frames < 600);
            _ = spring.step(1.0 / 60.0, .full);
        }
        try testing.expectEqual(100, spring.value);
        try testing.expectEqual(0, spring.velocity);
        // A settled spring stays put: no frame is needed.
        try testing.expectEqual(100, spring.step(1.0 / 60.0, .full));
        try testing.expect(spring.is_settled());
    }
}

test "titan: base stiff spring does not overshoot; bouncy does" {
    var stiff: SpringState = .at(0, .stiff);
    var bouncy: SpringState = .at(0, .bouncy);
    stiff.retarget(1, .full);
    bouncy.retarget(1, .full);
    var stiff_peak: f32 = 0;
    var bouncy_peak: f32 = 0;
    for (0..240) |_| {
        stiff_peak = @max(stiff_peak, stiff.step(1.0 / 120.0, .full));
        bouncy_peak = @max(bouncy_peak, bouncy.step(1.0 / 120.0, .full));
    }
    try testing.expect(SpringConfig.stiff.damping_ratio() >= 1);
    try testing.expect(stiff_peak <= 1);
    try testing.expect(bouncy_peak > 1.1);
}

test "titan: base spring retarget mid-flight keeps value and velocity" {
    var spring: SpringState = .at(0, .snappy);
    spring.retarget(100, .full);
    for (0..6) |_| _ = spring.step(1.0 / 60.0, .full);
    const value = spring.value;
    const velocity = spring.velocity;
    try testing.expect(velocity > 0);
    spring.retarget(-50, .full);
    try testing.expectEqual(value, spring.value);
    try testing.expectEqual(velocity, spring.velocity);
    // The next frame moves by about one frame of the old velocity, not a jump.
    const next = spring.step(1.0 / 60.0, .full);
    try testing.expect(@abs(next - value) <= @abs(velocity) / 60.0 + 1);
    while (!spring.is_settled()) _ = spring.step(1.0 / 60.0, .full);
    try testing.expectEqual(-50, spring.value);
}

test "titan: base spring with reduce motion snaps at once" {
    var spring: SpringState = .at(0, .bouncy);
    spring.retarget(40, .reduced);
    try testing.expect(spring.is_settled());
    try testing.expectEqual(40, spring.value);
    spring.retarget(80, .full);
    _ = spring.step(1.0 / 60.0, .full);
    try testing.expectEqual(80, spring.step(1.0 / 60.0, .reduced));
    try testing.expectEqual(0, spring.velocity);
    try testing.expect(spring.is_settled());
}

test "titan: base spring clamps a long frame gap" {
    var spring: SpringState = .at(0, .snappy);
    spring.retarget(1, .full);
    const after_gap = spring.step(30, .full);
    var other: SpringState = .at(0, .snappy);
    other.retarget(1, .full);
    try testing.expectEqual(other.step(STEP_S_MAX, .full), after_gap);
    try testing.expect(!std.math.isNan(after_gap));
}

test "titan: base spring ignores bad frame gaps and targets and recovers from overflow" {
    const inf = std.math.inf(f32);
    var spring: SpringState = .at(0, .snappy);
    spring.retarget(1, .full);
    for ([_]f32{ 0, -1, -inf, std.math.nan(f32) }) |dt_s| {
        try testing.expectEqual(0, spring.step(dt_s, .full));
        try testing.expectEqual(0, spring.velocity);
        try testing.expect(!spring.is_settled());
    }
    var other: SpringState = .at(0, .snappy);
    other.retarget(1, .full);
    try testing.expectEqual(other.step(STEP_S_MAX, .full), spring.step(inf, .full));
    spring.retarget(inf, .full);
    spring.retarget(-inf, .full);
    spring.retarget(std.math.nan(f32), .full);
    spring.snap_to(std.math.nan(f32));
    try testing.expectEqual(1, spring.target);
    try testing.expectEqual(1, spring.value);
    spring.retarget(3, .full);
    var frames: u32 = 0;
    while (!spring.is_settled()) : (frames += 1) {
        try testing.expect(frames < 240);
        try testing.expect(std.math.isFinite(spring.step(1.0 / 60.0, .full)));
    }
    try testing.expectEqual(3, spring.value);
    // A velocity that overflows in the integration ends at rest on the target.
    var wild: SpringState = .{
        .value = 0,
        .velocity = std.math.floatMax(f32),
        .target = 5,
        .settled = false,
    };
    try testing.expectEqual(5, wild.step(1.0 / 60.0, .full));
    try testing.expectEqual(0, wild.velocity);
    try testing.expect(wild.is_settled());
}

test "titan: base presence enters, shows, exits and hides" {
    // Durations that are whole powers of two of the frame keep the float sums exact.
    var presence: Presence = .{ .enter_ms = 128, .exit_ms = 64 };
    try testing.expect(!presence.is_mounted());
    try testing.expect(!presence.step(16, .full));
    presence.show(.full);
    try testing.expectEqual(PresencePhase.entering, presence.phase);
    var frames: u32 = 0;
    while (presence.step(16, .full)) frames += 1;
    try testing.expectEqual(7, frames);
    try testing.expectEqual(PresencePhase.visible, presence.phase);
    try testing.expectEqual(1, presence.value());
    try testing.expect(!presence.step(16, .full));
    presence.hide(.full);
    try testing.expect(presence.is_mounted());
    frames = 0;
    while (presence.step(16, .full)) frames += 1;
    try testing.expectEqual(3, frames);
    try testing.expectEqual(PresencePhase.hidden, presence.phase);
    try testing.expect(!presence.is_mounted());
    try testing.expectEqual(0, presence.value());
}

test "titan: base presence turns back mid-flight and snaps with reduce motion" {
    var presence: Presence = .{ .enter_ms = 100, .exit_ms = 100 };
    presence.show(.full);
    for (0..3) |_| _ = presence.step(20, .full);
    const progress = presence.progress;
    presence.hide(.full);
    try testing.expectEqual(PresencePhase.exiting, presence.phase);
    try testing.expectEqual(progress, presence.progress);
    presence.show(.reduced);
    try testing.expectEqual(PresencePhase.visible, presence.phase);
    try testing.expect(!presence.is_animating());
    presence.hide(.reduced);
    try testing.expectEqual(PresencePhase.hidden, presence.phase);
    presence.show(.full);
    try testing.expect(!presence.step(16, .reduced));
    try testing.expectEqual(PresencePhase.visible, presence.phase);
}
