//! The window gate delays work without changing its cause or consuming its deadline.
const std = @import("std");
const ymui = @import("ymui");
const Schedule = ymui.renderer.Schedule;
const frame_stats = @import("frame_stats.zig");
const power = @import("power.zig");
pub const PowerSource = power.PowerSource;

pub const Visibility = enum { focused, background, hidden };

/// What the OS shows of the window. Only a `.visible` window builds and presents frames.
pub const WindowState = enum(u8) { visible, occluded, minimized, hidden };

/// The OS window events that change `WindowState`, decoded once from SDL in the window.
pub const WindowEvent = enum(u8) { shown, hidden, exposed, occluded, minimized, restored };

pub fn next_window_state(state: WindowState, event: WindowEvent) WindowState {
    return switch (event) {
        .hidden => .hidden,
        .minimized => .minimized,
        // A minimized or hidden window that is also covered stays minimized or hidden.
        .occluded => if (state == .visible) .occluded else state,
        // An expose shows only a covered window again; a minimized or hidden one waits for
        // restore or show.
        .exposed => if (state == .occluded) .visible else state,
        .shown, .restored => .visible,
    };
}

/// An occluded, minimized or hidden window draws nothing: no frame, no present.
pub fn visibility_of(state: WindowState, focused: bool) Visibility {
    return switch (state) {
        .visible => if (focused) .focused else .background,
        .occluded, .minimized, .hidden => .hidden,
    };
}

/// The least time between two frames that only decorative timers cause (spinners, blinks).
/// On AC the display refresh paces them; on battery 30 Hz, in low-power mode 15 Hz. Input,
/// host messages and forced frames never wait for it.
pub fn decorative_interval_ms(source: PowerSource) u64 {
    return switch (source) {
        .ac, .unknown => 0,
        .battery => 1000 / 30,
        .low_power => 1000 / 15,
    };
}
pub const Activity = enum { active, idle };
const BACKGROUND_INTERVAL_MS = 33;
/// Unfocused idle window redraw floor (4 Hz) to keep background CPU near zero.
pub const BACKGROUND_IDLE_INTERVAL_MS = 250;
/// Milliseconds without input before an unfocused window transitions to idle throttling.
pub const IDLE_THRESHOLD_MS: u64 = 5_000;
/// Shortest supported display refresh interval (250 Hz).
pub const REFRESH_MIN_MS: u64 = ymui.renderer.REFRESH_INTERVAL_MIN_MS;
/// Longest interactive display refresh interval (60 Hz default).
pub const REFRESH_MAX_MS: u64 = ymui.renderer.FRAME_INTERVAL_MS;
/// The least time between two frames that only host messages cause, while focused, at 60 Hz.
const HOST_INTERVAL_MS = REFRESH_MAX_MS;

/// Converts a display refresh rate in Hz into a whole-millisecond frame interval clamped to
/// `[REFRESH_MIN_MS, REFRESH_MAX_MS]`. Falls back to 16 ms when the rate is unavailable.
pub fn refresh_ms_for_hz(hz: f32) u64 {
    if (!(hz > 0.0) or !std.math.isFinite(hz)) return REFRESH_MAX_MS;
    const raw = @round(1000.0 / @as(f64, hz));
    const clamped = std.math.clamp(raw, @as(f64, REFRESH_MIN_MS), @as(f64, REFRESH_MAX_MS));
    return @intFromFloat(clamped);
}
/// Computes idle activity state. Focused windows are always active; unfocused windows enter
/// `.idle` after `IDLE_THRESHOLD_MS` without input and return to `.active` immediately on input.
pub fn activity_of(visibility: Visibility, last_input_ms: u64, now_ms: u64) Activity {
    return switch (visibility) {
        .focused => .active,
        .background, .hidden => if (now_ms -| last_input_ms >= IDLE_THRESHOLD_MS)
            .idle
        else
            .active,
    };
}

/// Selects between active and throttled background poll intervals based on visibility and activity.
pub fn poll_interval(
    active_ms: u64,
    idle_ms: u64,
    visibility: Visibility,
    activity: Activity,
) u64 {
    return switch (visibility) {
        .focused => active_ms,
        .hidden => idle_ms,
        .background => switch (activity) {
            .active => active_ms,
            .idle => idle_ms,
        },
    };
}
/// The work that waits to be drawn beside the schedule.
pub const Pending = enum {
    none,
    /// Host messages changed the app: a stream of deltas.
    host,
    /// Input, an intent, an expose or a forced frame: drawn at once.
    now,

    pub fn of(reason: ?frame_stats.Reason) Pending {
        const known = reason orelse return .none;
        return switch (known) {
            .host => .host,
            .initial, .input, .intent, .deadline, .forced => .now,
        };
    }
};

/// Null means wait for an event. Zero means draw now. A new focus or show event
/// causes the caller to check again, even if the previous wait had no deadline.
pub fn delay(
    visibility: Visibility,
    last_present_ms: ?u64,
    now_ms: u64,
    schedule: Schedule,
    pending: Pending,
) ?u32 {
    return delay_with_activity(visibility, .active, last_present_ms, now_ms, schedule, pending);
}

/// Activity-aware frame pacing at the default 60 Hz refresh interval.
pub fn delay_with_activity(
    visibility: Visibility,
    activity: Activity,
    last_present_ms: ?u64,
    now_ms: u64,
    schedule: Schedule,
    pending: Pending,
) ?u32 {
    return delay_for_refresh(
        visibility,
        activity,
        last_present_ms,
        now_ms,
        schedule,
        pending,
        HOST_INTERVAL_MS,
    );
}

/// Activity- and display-refresh-aware frame pacing. Focused host bursts pace at `refresh_ms`
/// (clamped to `4..16 ms`), decorative timers keep their own scheduled wake deadlines, and
/// unfocused windows keep the 33 ms / 250 ms throttling floor.
pub fn delay_for_refresh(
    visibility: Visibility,
    activity: Activity,
    last_present_ms: ?u64,
    now_ms: u64,
    schedule: Schedule,
    pending: Pending,
    refresh_ms: u64,
) ?u32 {
    return delay_for_power(
        visibility,
        activity,
        last_present_ms,
        now_ms,
        schedule,
        pending,
        refresh_ms,
        .ac,
    );
}

/// `delay_for_refresh` on the power source: frames that only decorative timers cause wait
/// `decorative_interval_ms(source)` after the last present.
pub fn delay_for_power(
    visibility: Visibility,
    activity: Activity,
    last_present_ms: ?u64,
    now_ms: u64,
    schedule: Schedule,
    pending: Pending,
    refresh_ms: u64,
    source: PowerSource,
) ?u32 {
    if (visibility == .hidden) return null;
    const host_interval = std.math.clamp(refresh_ms, REFRESH_MIN_MS, REFRESH_MAX_MS);
    const timer = schedule.timeout_ms(now_ms);
    const work: u32 = if (schedule.input) 0 else switch (pending) {
        .now => 0,
        // A stream of deltas draws once per display refresh, or earlier when a timer is due.
        .host => @min(
            timer orelse @as(u32, @intCast(host_interval)),
            since_present(last_present_ms, now_ms, host_interval),
        ),
        .none => @max(
            timer orelse return null,
            since_present(last_present_ms, now_ms, decorative_interval_ms(source)),
        ),
    };
    if (visibility == .focused) return work;
    const interval: u64 = switch (activity) {
        .active => BACKGROUND_INTERVAL_MS,
        .idle => BACKGROUND_IDLE_INTERVAL_MS,
    };
    return @max(work, since_present(last_present_ms, now_ms, interval));
}
fn focused_delay(
    last_present_ms: ?u64,
    now_ms: u64,
    schedule: Schedule,
    pending: Pending,
    refresh_ms: u64,
    source: PowerSource,
) ?u32 {
    return delay_for_power(
        .focused,
        .active,
        last_present_ms,
        now_ms,
        schedule,
        pending,
        refresh_ms,
        source,
    );
}

fn since_present(last_present_ms: ?u64, now_ms: u64, interval_ms: u64) u32 {
    const last = last_present_ms orelse return 0;
    const remaining = (last +| interval_ms) -| now_ms;
    return @intCast(@min(remaining, std.math.maxInt(u32)));
}

test "window pacing: a dirty background window waits but a focused window draws now" {
    const expect = std.testing.expectEqual;
    const input: Schedule = .{ .input = true };
    try expect(@as(?u32, 0), delay(.background, null, 50, input, .none));
    try expect(@as(?u32, 33), delay(.background, 50, 50, input, .none));
    try expect(@as(?u32, 1), delay(.background, 50, 82, .{}, .now));
    try expect(@as(?u32, 0), delay(.background, 50, 83, input, .none));
    try expect(@as(?u32, 0), delay(.focused, 50, 51, input, .none));
    try expect(@as(?u32, null), delay(.background, 50, 51, .{}, .none));
}

test "window pacing: focused host work waits one frame interval after the last present" {
    const expect = std.testing.expectEqual;
    try expect(@as(?u32, 11), delay(.focused, 100, 105, .{}, .host));
    try expect(@as(?u32, 0), delay(.focused, 100, 116, .{}, .host));
    try expect(@as(?u32, 0), delay(.focused, null, 105, .{}, .host));
    try expect(@as(?u32, 3), delay(.focused, 100, 105, .{ .wake_at_ms = 108 }, .host));
    // A key press during a stream draws at once.
    try expect(@as(?u32, 0), delay(.focused, 100, 105, .{ .input = true }, .host));
    try expect(@as(?u32, 0), delay(.focused, 100, 105, .{}, .now));
    try expect(@as(?u32, 33), delay(.background, 100, 100, .{}, .host));
}

test "window pacing: hidden suppresses input, work and animation until restored" {
    const expect = std.testing.expectEqual;
    const timer: Schedule = .{ .wake_at_ms = 120 };
    try expect(@as(?u32, null), delay(.hidden, 0, 200, .{ .input = true }, .none));
    try expect(@as(?u32, null), delay(.hidden, 0, 200, timer, .now));
    try expect(@as(?u32, null), delay(.hidden, 0, 200, timer, .none));
    try expect(@as(?u32, 0), delay(.focused, 0, 200, timer, .none));
    try expect(@as(?u32, 0), delay(.background, 0, 200, timer, .none));
    try expect(@as(?u32, 70), delay(.background, 40, 50, timer, .none));
    try expect(@as(?u32, 23), delay(.background, 40, 50, .{ .wake_at_ms = 54 }, .none));
}

test "window pacing: idle background throttles and resumes on focus or input" {
    const expect = std.testing.expectEqual;
    try expect(Activity.active, activity_of(.focused, 0, 100_000));
    try expect(Activity.active, activity_of(.background, 1_000, 5_999));
    try expect(Activity.idle, activity_of(.background, 1_000, 6_000));
    try expect(Activity.idle, activity_of(.hidden, 0, IDLE_THRESHOLD_MS));

    try expect(@as(u64, 250), poll_interval(250, 2000, .focused, .idle));
    try expect(@as(u64, 250), poll_interval(250, 2000, .background, .active));
    try expect(@as(u64, 2000), poll_interval(250, 2000, .background, .idle));
    try expect(@as(u64, 2000), poll_interval(250, 2000, .hidden, .active));

    // Background + idle paces host deltas to BACKGROUND_IDLE_INTERVAL_MS (250 ms).
    try expect(
        @as(?u32, BACKGROUND_IDLE_INTERVAL_MS),
        delay_with_activity(.background, .idle, 100, 100, .{}, .host),
    );
    try expect(
        @as(?u32, 0),
        delay_with_activity(.background, .idle, 100, 350, .{}, .host),
    );
    // Focus restores immediate response.
    try expect(
        @as(?u32, 0),
        delay_with_activity(.focused, .idle, 100, 110, .{ .input = true }, .now),
    );
}

test "window pacing: dynamic display refresh clamps to 4..16 ms and keeps 33 ms decorative pacing" {
    const expect = std.testing.expectEqual;
    try expect(@as(u64, 8), refresh_ms_for_hz(120.0));
    try expect(@as(u64, 16), refresh_ms_for_hz(60.0));
    try expect(@as(u64, 7), refresh_ms_for_hz(144.0));
    try expect(@as(u64, 4), refresh_ms_for_hz(240.0));
    try expect(@as(u64, 4), refresh_ms_for_hz(500.0));
    try expect(@as(u64, 16), refresh_ms_for_hz(30.0));
    try expect(@as(u64, 16), refresh_ms_for_hz(0.0));
    try expect(@as(u64, 16), refresh_ms_for_hz(-120.0));
    try expect(@as(u64, 16), refresh_ms_for_hz(std.math.nan(f32)));

    // 120 Hz display (8 ms): focused host burst wakes at 8 ms after last present.
    const hz120 = refresh_ms_for_hz(120.0);
    try expect(@as(?u32, 8), delay_for_refresh(.focused, .active, 100, 100, .{}, .host, hz120));
    try expect(@as(?u32, 3), delay_for_refresh(.focused, .active, 100, 105, .{}, .host, hz120));
    try expect(@as(?u32, 0), delay_for_refresh(.focused, .active, 100, 108, .{}, .host, hz120));

    // Decorative animations keep their 33 ms scheduled deadline even on a 120 Hz display.
    const decor: Schedule = .{ .wake_at_ms = 133 };
    try expect(@as(?u32, 33), delay_for_refresh(.focused, .active, 100, 100, decor, .none, hz120));

    // Unfocused windows keep the 33 ms floor even on a 120 Hz display.
    try expect(@as(?u32, 33), delay_for_refresh(.background, .active, 100, 100, .{}, .host, hz120));

    // Interactive refresh requests pace at 8 ms at 120 Hz and 16 ms at 60 Hz.
    const frame_refresh: ymui.command.Frame = .{
        .metrics = .pixels(.{ .width = 800, .height = 600 }, 1),
        .commands = &.{},
        .data = &.{},
        .text = "",
        .refresh = @src(),
    };
    const fast = Schedule.after_frame_interval(&frame_refresh, 100, hz120);
    try expect(@as(?u64, 108), fast.wake_at_ms);
    const slow = Schedule.after_frame_interval(&frame_refresh, 100, refresh_ms_for_hz(60.0));
    try expect(@as(?u64, 116), slow.wake_at_ms);
}

test "window pacing: an occluded, minimized or hidden window draws no frame until shown" {
    const expect = std.testing.expectEqual;
    const timer: Schedule = .{ .wake_at_ms = 120 };
    const events = [_]WindowEvent{ .occluded, .minimized, .hidden };
    for (events) |event| {
        const state = next_window_state(.visible, event);
        try std.testing.expect(state != .visible);
        const visibility = visibility_of(state, true);
        try expect(Visibility.hidden, visibility);
        // Input, host deltas, forced frames and timers: 0 frames while not visible.
        try expect(@as(?u32, null), delay(visibility, 0, 200, .{ .input = true }, .now));
        try expect(@as(?u32, null), delay(visibility, 0, 200, timer, .host));
        try expect(@as(?u32, null), delay(visibility, 0, 200, timer, .none));
    }
    // Covered while minimized stays minimized; an expose or a restore draws at once.
    try expect(WindowState.minimized, next_window_state(.minimized, .occluded));
    try expect(WindowState.visible, next_window_state(.occluded, .exposed));
    try expect(WindowState.visible, next_window_state(.minimized, .restored));
    try expect(WindowState.visible, next_window_state(.hidden, .shown));
    const shown = visibility_of(next_window_state(.occluded, .exposed), true);
    try expect(@as(?u32, 0), delay(shown, 0, 200, .{}, .now));
    try expect(Visibility.background, visibility_of(.visible, false));
}

test "window pacing: an idle focused window waits for an event, with no timeout" {
    const expect = std.testing.expectEqual;
    // No input, no host work and no timer: no wakeup at all, on every power source.
    for ([_]PowerSource{ .ac, .battery, .low_power, .unknown }) |source| {
        try expect(@as(?u32, null), focused_delay(0, 5_000, .{}, .none, 16, source));
    }
    // A slow decorative timer keeps its own deadline: one wakeup per second, not more.
    const slow: Schedule = .{ .wake_at_ms = 6_000 };
    try expect(@as(?u32, 1_000), focused_delay(4_990, 5_000, slow, .none, 16, .ac));
}

test "window pacing: battery and low power slow decorative timers, not input" {
    const expect = std.testing.expectEqual;
    try expect(@as(u64, 0), decorative_interval_ms(.ac));
    try expect(@as(u64, 33), decorative_interval_ms(.battery));
    try expect(@as(u64, 66), decorative_interval_ms(.low_power));
    // A 60 Hz spinner tick, due now, 1 ms after the last present.
    const tick: Schedule = .{ .wake_at_ms = 101 };
    try expect(@as(?u32, 0), focused_delay(100, 101, tick, .none, 16, .ac));
    try expect(@as(?u32, 32), focused_delay(100, 101, tick, .none, 16, .battery));
    try expect(@as(?u32, 65), focused_delay(100, 101, tick, .none, 16, .low_power));
    // Input and forced frames draw at once on every source.
    const input: Schedule = .{ .input = true };
    try expect(@as(?u32, 0), focused_delay(100, 101, input, .none, 16, .low_power));
    try expect(@as(?u32, 0), focused_delay(100, 101, .{}, .now, 16, .low_power));
}
