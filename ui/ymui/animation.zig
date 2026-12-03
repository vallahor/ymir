//! Animations by (element id, key) with easing, the fade helper and timers (G6, G7). They live
//! in the retained store, so a value that no frame reads goes. Reduce motion applies here only:
//! with it, every animation ends in the frame that starts it, and a running one ends at once.
//! A running animation asks for the next frame; a timer asks for a frame at its time.

const std = @import("std");
const context = @import("context.zig");
const id_file = @import("id.zig");

const Context = context.Context;
const Error = context.Error;
const Id = id_file.Id;
const SourceLocation = std.lang.SourceLocation;

const DECOR_STEP_MS: u32 = 33;
const BACKGROUND_STEP_MS: u32 = 3 * DECOR_STEP_MS;

/// Sample one clock for all visible decorations. Extra input frames within a step neither
/// advance its phase nor postpone its deadline. Call only while the decoration is visible.
/// Null requests its static appearance and arms no deadline.
pub fn anim_step(ctx: *Context, src: SourceLocation) ?u64 {
    return step_at(ctx, src, DECOR_STEP_MS);
}

/// Coarse decorations (for example a glyph with a 100 ms hold) need no intervening frames.
pub fn step_at(ctx: *Context, src: SourceLocation, hold_ms: u32) ?u64 {
    std.debug.assert(hold_ms > 0);
    if (ctx.reduce_motion) return null;
    const step = if (ctx.window_focused) DECOR_STEP_MS else BACKGROUND_STEP_MS;
    const quantum: u64 = @max(hold_ms, step);
    const sample = ctx.now_ms - ctx.now_ms % quantum;
    const due = sample +| quantum;
    if (due > ctx.now_ms) ctx.wake_at(due, src);
    return sample;
}

/// The clockwise angle in radians. Only visible spinners ask for a new sample.
pub fn spin_angle(ctx: *Context, src: SourceLocation, period_ms: u32) f32 {
    std.debug.assert(period_ms > 0);
    const sample = anim_step(ctx, src) orelse return 0;
    const phase: f32 = @floatFromInt(sample % period_ms);
    return phase / @as(f32, @floatFromInt(period_ms)) * (2 * std.math.pi);
}

pub const Easing = enum(u8) { linear, out_cubic, in_out_cubic };

pub const Pacing = enum(u8) { display, decorative };

pub const Animation = struct {
    pacing: Pacing = .display,
    start_ms: u64,
    end_ms: u64,
    from: f32,
    to: f32,
    easing: Easing = .out_cubic,

    pub fn done(animation: Animation, now_ms: u64) bool {
        return now_ms >= animation.end_ms;
    }

    pub fn value(animation: Animation, now_ms: u64) f32 {
        if (animation.done(now_ms)) return animation.to;
        if (now_ms <= animation.start_ms) return animation.from;
        const elapsed: f32 = @floatFromInt(now_ms - animation.start_ms);
        const length: f32 = @floatFromInt(animation.end_ms - animation.start_ms);
        const part = ease(animation.easing, elapsed / length);
        return animation.from + (animation.to - animation.from) * part;
    }
};

pub fn ease(easing: Easing, t: f32) f32 {
    std.debug.assert(t >= 0 and t <= 1);
    return switch (easing) {
        .linear => t,
        .out_cubic => 1 - (1 - t) * (1 - t) * (1 - t),
        .in_out_cubic => if (t < 0.5) 4 * t * t * t else 1 - std.math.pow(f32, -2 * t + 2, 3) / 2,
    };
}

pub const Spec = struct {
    pacing: Pacing = .display,
    from: f32,
    to: f32,
    duration_ms: u32,
    easing: Easing = .out_cubic,
};

const Timer = struct {
    due_ms: u64,
    fired: bool,
};

const Fade = struct {
    on: bool,
    animation: Animation,
};

/// The store slots of each kind; `key` tells apart the ones of one element.
const animation_slot: u32 = 0x8000_0000;
const fade_slot: u32 = 0x4000_0000;
const timer_slot: u32 = 0x2000_0000;

fn slot_of(base: u32, key: u16) u32 {
    return base | key;
}

/// Starts (or starts again) the animation `key` of `id`.
pub fn animate(ctx: *Context, src: SourceLocation, id: Id, key: u16, spec: Spec) Error!void {
    const duration: u64 = if (ctx.reduce_motion) 0 else spec.duration_ms;
    const value: Animation = .{
        .start_ms = ctx.now_ms,
        .end_ms = ctx.now_ms +| duration,
        .pacing = spec.pacing,
        .from = spec.from,
        .to = spec.to,
        .easing = spec.easing,
    };
    const slot = try ctx.state(Animation, id, slot_of(animation_slot, key), value);
    slot.* = value;
    _ = sample_value(ctx, src, slot);
}

/// The value of the animation `key` of `id` now, or null when none started. While it runs it
/// asks for the next frame.
pub fn animation_value(ctx: *Context, src: SourceLocation, id: Id, key: u16) Error!?f32 {
    const slot = try ctx.store.find(Animation, .{ .id = id, .slot = slot_of(animation_slot, key) }) orelse return null;
    return sample_value(ctx, src, slot);
}

fn sample_value(ctx: *Context, src: SourceLocation, slot: *Animation) f32 {
    if (ctx.reduce_motion) slot.end_ms = @min(slot.end_ms, ctx.now_ms);
    if (slot.done(ctx.now_ms)) return slot.to;
    switch (slot.pacing) {
        .display => {
            ctx.refresh(src);
            return slot.value(ctx.now_ms);
        },
        .decorative => {
            ctx.wake_at(slot.end_ms, src);
            return slot.value(anim_step(ctx, src).?);
        },
    }
}

/// A value from 0 to 1 that moves to 1 while `on` and to 0 while not (hover and selection
/// fades). The first frame starts at its target.
pub fn fade(ctx: *Context, src: SourceLocation, id: Id, key: u16, on: bool, duration_ms: u32) Error!f32 {
    const target: f32 = if (on) 1 else 0;
    const initial: Fade = .{
        .on = on,
        .animation = .{ .start_ms = ctx.now_ms, .end_ms = ctx.now_ms, .from = target, .to = target },
    };
    // Settled fades do not mark an enclosing cached view live; active fades call ctx.refresh.
    const slot = try ctx.store.get(Fade, .{ .id = id, .slot = slot_of(fade_slot, key) }, initial);
    if (slot.on != on) {
        const current = slot.animation.value(ctx.now_ms);
        const duration: u64 = if (ctx.reduce_motion) 0 else duration_ms;
        slot.* = .{
            .on = on,
            .animation = .{
                .start_ms = ctx.now_ms,
                .end_ms = ctx.now_ms + duration,
                .from = current,
                .to = target,
                .easing = .out_cubic,
            },
        };
    }
    if (ctx.reduce_motion) slot.animation.end_ms = @min(slot.animation.end_ms, ctx.now_ms);
    if (!slot.animation.done(ctx.now_ms)) ctx.refresh(src);
    return slot.animation.value(ctx.now_ms);
}

/// Starts the timer `key` of `id` for `duration_ms`, unless it runs: it asks for a frame at its
/// time, and `timer_done` is true once in that frame. A timer that fired starts again.
pub fn timer(ctx: *Context, src: SourceLocation, id: Id, key: u16, duration_ms: u32) Error!void {
    const due = ctx.now_ms + duration_ms;
    const slot = try ctx.state(Timer, id, slot_of(timer_slot, key), .{ .due_ms = due, .fired = false });
    if (slot.fired) slot.* = .{ .due_ms = due, .fired = false };
    ctx.wake_at(slot.due_ms, src);
}

/// True in the first frame at or after the time of the timer `key` of `id`.
pub fn timer_done(ctx: *Context, id: Id, key: u16) Error!bool {
    const slot = try ctx.store.find(Timer, .{ .id = id, .slot = slot_of(timer_slot, key) }) orelse return false;
    if (slot.fired) return false;
    if (ctx.now_ms < slot.due_ms) return false;
    slot.fired = true;
    return true;
}

test "ymui animation: easing goes from 0 to 1" {
    for (std.enums.values(Easing)) |easing| {
        try std.testing.expectEqual(0, ease(easing, 0));
        try std.testing.expectEqual(1, ease(easing, 1));
    }
    const half: Animation = .{ .start_ms = 100, .end_ms = 200, .from = 10, .to = 20, .easing = .linear };
    try std.testing.expectEqual(15, half.value(150));
    try std.testing.expectEqual(10, half.value(50));
    try std.testing.expectEqual(20, half.value(300));
}
