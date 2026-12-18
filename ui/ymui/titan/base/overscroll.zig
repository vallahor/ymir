//! Kinetic scroll: fling momentum with exponential deceleration, a rubber band past the content
//! edges with a spring back, and a 2D coordinator over both axes. Pure values with no allocation.
//! Each part reports `is_active`; when nothing is active, the app needs no frame. With reduce
//! motion, the edges clamp hard and nothing bounces. No look.

const std = @import("std");
const assert = std.debug.assert;
const motion = @import("motion.zig");
const reduce_motion = @import("reduce_motion.zig");
const MotionPolicy = reduce_motion.MotionPolicy;

pub const Axis = enum(u8) { x, y };

/// A longer frame gap advances a fling by this much only.
pub const FLING_STEP_S_MAX: f32 = 0.1;

pub const FlingConfig = struct {
    /// The velocity decays as exp(-deceleration_rate * t), in 1/s.
    deceleration_rate: f32 = 4,
    /// The fastest fling, in px/s.
    velocity_max: f32 = 8000,
    /// A fling slower than this (px/s) stops.
    stop_velocity: f32 = 20,
};

pub const FlingState = struct {
    /// px/s; positive moves the offset toward the content end.
    velocity: f32 = 0,
    config: FlingConfig = .{},

    pub fn is_active(fling: FlingState) bool {
        return fling.velocity != 0;
    }

    pub fn stop(fling: *FlingState) void {
        fling.velocity = 0;
    }

    /// Adds `velocity` (px/s) to a fling in the same direction; a push against the motion
    /// replaces it. The result is clamped to `velocity_max`.
    pub fn impulse(fling: *FlingState, velocity: f32) void {
        assert(!std.math.isNan(velocity));
        const config = fling.config;
        assert(config.velocity_max > 0);
        const next = if (fling.velocity * velocity > 0) fling.velocity + velocity else velocity;
        fling.velocity = std.math.clamp(next, -config.velocity_max, config.velocity_max);
        if (@abs(fling.velocity) < config.stop_velocity) fling.velocity = 0;
    }

    /// Advances by `dt_s` and returns the distance moved, in px. The distance is the exact
    /// integral of the decay, so the result does not depend on the frame rate.
    pub fn step(fling: *FlingState, dt_s: f32) f32 {
        if (fling.velocity == 0) return 0;
        const rate = fling.config.deceleration_rate;
        assert(rate > 0);
        const dt = std.math.clamp(if (std.math.isNan(dt_s)) 0 else dt_s, 0, FLING_STEP_S_MAX);
        const decay = @exp(-rate * dt);
        const delta = fling.velocity * (1 - decay) / rate;
        fling.velocity *= decay;
        if (@abs(fling.velocity) < fling.config.stop_velocity) fling.velocity = 0;
        return delta;
    }
};

pub const OverscrollConfig = struct {
    /// The slope of the rubber band at the edge: 1 px of pull moves the content this much.
    resistance: f32 = 0.55,
    /// The bound of the displacement, as a part of the viewport extent.
    limit_ratio: f32 = 0.3,
    /// The part of a fling velocity at the edge that becomes a bounce.
    bounce_velocity_scale: f32 = 0.5,
    /// Close to critical damping, so the spring back does not cross the edge.
    spring: motion.SpringConfig = .{
        .stiffness = 300,
        .damping = 35,
        .rest_delta = 0.5,
        .rest_velocity = 5,
    },

    pub fn limit(config: OverscrollConfig, viewport_extent: f32) f32 {
        return @max(0, config.limit_ratio * viewport_extent);
    }

    /// The displacement for a pull of `excess` px past the edge. It rises with slope
    /// `resistance` at 0 and stays below `limit` for any pull.
    pub fn rubber_band(config: OverscrollConfig, excess: f32, viewport_extent: f32) f32 {
        assert(config.resistance > 0);
        const bound = config.limit(viewport_extent);
        if (bound == 0) return 0;
        const scaled = config.resistance * @abs(excess) / bound;
        return std.math.copysign(bound * (1 - 1 / (1 + scaled)), excess);
    }

    /// The pull that gives `displacement`, so a grab during a spring back has no jump.
    pub fn rubber_band_inverse(
        config: OverscrollConfig,
        displacement: f32,
        viewport_extent: f32,
    ) f32 {
        assert(config.resistance > 0);
        const bound = config.limit(viewport_extent);
        if (bound == 0) return 0;
        const fraction = @min(@abs(displacement) / bound, 0.999);
        const magnitude = bound / config.resistance * (1 / (1 - fraction) - 1);
        return std.math.copysign(magnitude, displacement);
    }
};

pub const OverscrollPhase = enum(u8) { idle, pulling, releasing };

pub const OverscrollState = struct {
    axis: Axis = .y,
    config: OverscrollConfig = .{},
    phase: OverscrollPhase = .idle,
    /// The pull past the edge before the rubber band; negative before the content start.
    excess: f32 = 0,
    /// The visible offset past the edge; the same sign as the pull.
    boundary_displacement: f32 = 0,
    viewport_extent: f32 = 0,
    /// The side (-1 or 1) of a spring back: it ends when it reaches the other side.
    side: f32 = 0,
    spring: motion.SpringState = .{ .value = 0, .target = 0 },

    /// The spring back runs: the app needs another frame. A held pull needs none.
    pub fn is_active(state: OverscrollState) bool {
        return state.phase == .releasing;
    }

    pub fn reset(state: *OverscrollState) void {
        state.phase = .idle;
        state.excess = 0;
        state.boundary_displacement = 0;
        state.side = 0;
        state.spring.snap_to(0);
    }

    /// The pull that gives the current displacement, also during a spring back.
    pub fn current_excess(state: OverscrollState) f32 {
        return switch (state.phase) {
            .idle => 0,
            .pulling => state.excess,
            .releasing => state.config.rubber_band_inverse(
                state.boundary_displacement,
                state.viewport_extent,
            ),
        };
    }

    /// Sets the pull past the edge. With reduce motion, the edge clamps hard.
    pub fn pull_to(
        state: *OverscrollState,
        excess: f32,
        viewport_extent: f32,
        policy: MotionPolicy,
    ) void {
        assert(!std.math.isNan(excess));
        assert(viewport_extent >= 0);
        state.viewport_extent = viewport_extent;
        switch (policy) {
            .reduced => return state.reset(),
            .full => {},
        }
        if (excess == 0) return state.reset();
        state.phase = .pulling;
        state.excess = excess;
        state.boundary_displacement = state.config.rubber_band(excess, viewport_extent);
    }

    /// Ends a pull: the displacement springs back to 0 from `velocity` (px/s).
    pub fn release(state: *OverscrollState, velocity: f32, policy: MotionPolicy) void {
        if (state.phase != .pulling) return;
        switch (policy) {
            .reduced => return state.reset(),
            .full => {},
        }
        state.excess = 0;
        if (state.boundary_displacement == 0) return state.reset();
        state.start_spring(state.boundary_displacement, velocity);
    }

    /// A fling reached the edge with `velocity` (px/s): the content goes past the edge and back.
    pub fn bounce(
        state: *OverscrollState,
        velocity: f32,
        viewport_extent: f32,
        policy: MotionPolicy,
    ) void {
        assert(viewport_extent >= 0);
        if (state.phase != .idle) return;
        const scaled = velocity * state.config.bounce_velocity_scale * policy.bounce_scale();
        if (scaled == 0) return state.reset();
        state.viewport_extent = viewport_extent;
        state.start_spring(0, scaled);
    }

    /// Advances a spring back by `dt_s`. Returns true while another frame is needed.
    pub fn step(state: *OverscrollState, dt_s: f32, policy: MotionPolicy) bool {
        if (state.phase != .releasing) return false;
        switch (policy) {
            .reduced => {
                state.reset();
                return false;
            },
            .full => {},
        }
        assert(state.side != 0);
        const bound = state.config.limit(state.viewport_extent);
        const value = state.spring.step(dt_s, .full);
        const displacement = std.math.clamp(value, -bound, bound);
        if (state.spring.is_settled() or displacement * state.side < 0) {
            state.reset();
            return false;
        }
        state.boundary_displacement = displacement;
        return true;
    }

    fn start_spring(state: *OverscrollState, value: f32, velocity: f32) void {
        assert(value != 0 or velocity != 0);
        state.phase = .releasing;
        state.excess = 0;
        state.side = std.math.sign(if (value != 0) value else velocity);
        state.boundary_displacement = value;
        state.spring = .{
            .value = value,
            .velocity = velocity,
            .target = 0,
            .settled = false,
            .config = state.config.spring,
        };
    }
};

/// One axis of a kinetic scroll: the offset in [0, offset_max], a fling and the edge overscroll.
pub const AxisScroll = struct {
    offset: f32 = 0,
    offset_max: f32 = 0,
    viewport_extent: f32 = 0,
    fling: FlingState = .{},
    overscroll: OverscrollState = .{},

    /// The offset to draw: the scroll offset plus the displacement past the edge.
    pub fn visual_offset(lane: AxisScroll) f32 {
        return lane.offset + lane.overscroll.boundary_displacement;
    }

    pub fn is_active(lane: AxisScroll) bool {
        return lane.fling.is_active() or lane.overscroll.is_active();
    }

    pub fn set_bounds(lane: *AxisScroll, viewport_extent: f32, content_extent: f32) void {
        assert(viewport_extent >= 0);
        assert(content_extent >= 0);
        lane.viewport_extent = viewport_extent;
        lane.offset_max = @max(0, content_extent - viewport_extent);
        lane.offset = std.math.clamp(lane.offset, 0, lane.offset_max);
    }

    /// A wheel notch: moves the offset and clamps at the edges, with no overscroll.
    pub fn wheel(lane: *AxisScroll, delta: f32) void {
        lane.fling.stop();
        lane.offset = std.math.clamp(lane.offset + delta, 0, lane.offset_max);
    }

    /// A precise (trackpad or touch) delta with the finger down: the part past an edge pulls the
    /// rubber band. A grab during a spring back goes on from the shown displacement.
    pub fn precise(lane: *AxisScroll, delta: f32, policy: MotionPolicy) void {
        assert(!std.math.isNan(delta));
        lane.fling.stop();
        const logical = lane.offset + lane.overscroll.current_excess() + delta;
        lane.offset = std.math.clamp(logical, 0, lane.offset_max);
        lane.overscroll.pull_to(logical - lane.offset, lane.viewport_extent, policy);
    }

    /// The finger lifts with `velocity` (px/s): a pull springs back, else the fling starts.
    pub fn release(lane: *AxisScroll, velocity: f32, policy: MotionPolicy) void {
        if (lane.overscroll.phase == .pulling) return lane.overscroll.release(0, policy);
        lane.fling.impulse(velocity);
    }

    /// Advances the fling and the spring back. Returns true while another frame is needed.
    pub fn step(lane: *AxisScroll, dt_s: f32, policy: MotionPolicy) bool {
        if (lane.fling.is_active()) {
            const logical = lane.offset + lane.fling.step(dt_s);
            lane.offset = std.math.clamp(logical, 0, lane.offset_max);
            if (logical != lane.offset) {
                const velocity = lane.fling.velocity;
                lane.fling.stop();
                lane.overscroll.bounce(velocity, lane.viewport_extent, policy);
            }
        }
        _ = lane.overscroll.step(dt_s, policy);
        return lane.is_active();
    }
};

pub const ScrollSource = enum(u8) { wheel, precise };

pub const Vector = struct {
    x: f32 = 0,
    y: f32 = 0,
};

/// Both axes of a scroll area.
pub const KineticScroll = struct {
    x: AxisScroll = .{ .overscroll = .{ .axis = .x } },
    y: AxisScroll = .{ .overscroll = .{ .axis = .y } },

    pub fn axis_scroll(scroll: *KineticScroll, axis: Axis) *AxisScroll {
        return switch (axis) {
            .x => &scroll.x,
            .y => &scroll.y,
        };
    }

    pub fn set_bounds(scroll: *KineticScroll, viewport: Vector, content: Vector) void {
        scroll.x.set_bounds(viewport.x, content.x);
        scroll.y.set_bounds(viewport.y, content.y);
    }

    pub fn scroll_by(
        scroll: *KineticScroll,
        delta: Vector,
        source: ScrollSource,
        policy: MotionPolicy,
    ) void {
        switch (source) {
            .wheel => {
                scroll.x.wheel(delta.x);
                scroll.y.wheel(delta.y);
            },
            .precise => {
                scroll.x.precise(delta.x, policy);
                scroll.y.precise(delta.y, policy);
            },
        }
    }

    pub fn release(scroll: *KineticScroll, velocity: Vector, policy: MotionPolicy) void {
        scroll.x.release(velocity.x, policy);
        scroll.y.release(velocity.y, policy);
    }

    /// Advances both axes. Returns true while another frame is needed.
    pub fn step(scroll: *KineticScroll, dt_s: f32, policy: MotionPolicy) bool {
        const x_active = scroll.x.step(dt_s, policy);
        const y_active = scroll.y.step(dt_s, policy);
        return x_active or y_active;
    }

    pub fn is_active(scroll: KineticScroll) bool {
        return scroll.x.is_active() or scroll.y.is_active();
    }

    pub fn offset(scroll: KineticScroll) Vector {
        return .{ .x = scroll.x.offset, .y = scroll.y.offset };
    }

    pub fn visual_offset(scroll: KineticScroll) Vector {
        return .{ .x = scroll.x.visual_offset(), .y = scroll.y.visual_offset() };
    }
};

const testing = std.testing;
const FRAME_S: f32 = 1.0 / 60.0;

test "titan: base fling decelerates to rest over the exact decay distance" {
    var fling: FlingState = .{};
    fling.impulse(2000);
    var total: f32 = 0;
    var previous_velocity = fling.velocity;
    var frames: u32 = 0;
    while (fling.is_active()) : (frames += 1) {
        try testing.expect(frames < 300);
        total += fling.step(FRAME_S);
        try testing.expect(@abs(fling.velocity) < previous_velocity);
        previous_velocity = fling.velocity;
    }
    // The whole distance is v / rate; the stop threshold cuts at most stop / rate.
    const full = 2000.0 / 4.0;
    try testing.expect(total <= full);
    try testing.expect(total >= full - 20.0 / 4.0 - 0.5);
    try testing.expectEqual(0, fling.step(FRAME_S));
}

test "titan: base fling clamps the velocity and a reverse push replaces it" {
    var fling: FlingState = .{};
    fling.impulse(6000);
    fling.impulse(6000);
    try testing.expectEqual(8000, fling.velocity);
    fling.impulse(-500);
    try testing.expectEqual(-500, fling.velocity);
    fling.impulse(10);
    try testing.expect(!fling.is_active());
}

test "titan: base rubber band rises with resistance and stays below its limit" {
    const config: OverscrollConfig = .{};
    const extent: f32 = 400;
    const bound = config.limit(extent);
    try testing.expectEqual(0, config.rubber_band(0, extent));
    try testing.expectApproxEqAbs(config.resistance, config.rubber_band(0.01, extent) / 0.01, 0.01);
    var previous: f32 = 0;
    for (1..200) |i| {
        const pull: f32 = @floatFromInt(i * 50);
        const shown = config.rubber_band(pull, extent);
        try testing.expect(shown > previous);
        try testing.expect(shown < bound);
        try testing.expect(shown < pull);
        try testing.expectEqual(-shown, config.rubber_band(-pull, extent));
        try testing.expectApproxEqRel(pull, config.rubber_band_inverse(shown, extent), 0.01);
        previous = shown;
    }
    try testing.expect(config.rubber_band(1.0e9, extent) < bound);
    try testing.expectEqual(0, config.rubber_band(100, 0));
}

test "titan: base overscroll release springs back to 0 and stops" {
    var state: OverscrollState = .{};
    state.pull_to(-120, 400, .full);
    try testing.expect(state.boundary_displacement < 0);
    try testing.expect(!state.is_active());
    state.release(0, .full);
    try testing.expect(state.is_active());
    var frames: u32 = 0;
    while (state.step(FRAME_S, .full)) : (frames += 1) {
        try testing.expect(frames < 120);
        try testing.expect(state.boundary_displacement <= 0);
    }
    try testing.expectEqual(0, state.boundary_displacement);
    try testing.expectEqual(OverscrollPhase.idle, state.phase);
    try testing.expect(!state.step(FRAME_S, .full));
}

test "titan: base kinetic scroll pulls past the edge and springs back" {
    var scroll: KineticScroll = .{};
    scroll.set_bounds(.{ .x = 300, .y = 200 }, .{ .x = 300, .y = 1000 });
    scroll.scroll_by(.{ .y = 50 }, .precise, .full);
    try testing.expectEqual(50, scroll.offset().y);
    scroll.scroll_by(.{ .y = -150 }, .precise, .full);
    try testing.expectEqual(0, scroll.offset().y);
    const pulled = scroll.visual_offset().y;
    try testing.expect(pulled < 0 and pulled > -60);
    // Scrolling back in eats the pull before the offset moves.
    scroll.scroll_by(.{ .y = 50 }, .precise, .full);
    try testing.expectEqual(0, scroll.offset().y);
    try testing.expect(scroll.visual_offset().y < 0);
    scroll.release(.{}, .full);
    try testing.expect(scroll.is_active());
    var frames: u32 = 0;
    while (scroll.step(FRAME_S, .full)) : (frames += 1) try testing.expect(frames < 120);
    try testing.expectEqual(Vector{}, scroll.visual_offset());
    try testing.expect(!scroll.is_active());
}

test "titan: base kinetic fling bounces at the end edge and settles there" {
    var scroll: KineticScroll = .{};
    scroll.set_bounds(.{ .y = 200 }, .{ .y = 1000 });
    scroll.scroll_by(.{ .y = 700 }, .wheel, .full);
    scroll.release(.{ .y = 3000 }, .full);
    var peak: f32 = 0;
    var frames: u32 = 0;
    while (scroll.step(FRAME_S, .full)) : (frames += 1) {
        try testing.expect(frames < 240);
        try testing.expect(scroll.offset().y <= 800);
        peak = @max(peak, scroll.y.overscroll.boundary_displacement);
    }
    try testing.expect(peak > 0);
    try testing.expect(peak < OverscrollConfig.limit(.{}, 200));
    try testing.expectEqual(800, scroll.visual_offset().y);
}

test "titan: base kinetic scroll with reduce motion clamps with no bounce" {
    var scroll: KineticScroll = .{};
    scroll.set_bounds(.{ .y = 200 }, .{ .y = 1000 });
    scroll.scroll_by(.{ .y = -300 }, .precise, .reduced);
    try testing.expectEqual(0, scroll.visual_offset().y);
    scroll.release(.{}, .reduced);
    try testing.expect(!scroll.is_active());
    scroll.scroll_by(.{ .y = 700 }, .wheel, .reduced);
    scroll.release(.{ .y = 3000 }, .reduced);
    var frames: u32 = 0;
    while (scroll.step(FRAME_S, .reduced)) : (frames += 1) {
        try testing.expect(frames < 240);
        try testing.expectEqual(0, scroll.y.overscroll.boundary_displacement);
    }
    try testing.expectEqual(800, scroll.visual_offset().y);
    // A spring back in flight ends at once when reduce motion turns on.
    scroll.scroll_by(.{ .y = 100 }, .precise, .full);
    scroll.release(.{}, .full);
    try testing.expect(scroll.is_active());
    try testing.expect(!scroll.step(FRAME_S, .reduced));
    try testing.expectEqual(800, scroll.visual_offset().y);
}

test "titan: base wheel scroll clamps at the edges with no overscroll" {
    var lane: AxisScroll = .{};
    lane.set_bounds(100, 250);
    lane.wheel(-40);
    try testing.expectEqual(0, lane.visual_offset());
    lane.wheel(500);
    try testing.expectEqual(150, lane.visual_offset());
    try testing.expect(!lane.is_active());
    lane.set_bounds(100, 120);
    try testing.expectEqual(20, lane.offset);
}
