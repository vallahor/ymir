//! Animation and idle checks over a sampled timeline. The harness samples a property at fixed
//! virtual-clock steps; these leaves read the samples and name the first violation.

const std = @import("std");
const diagnostics = @import("diagnostics.zig");
const Diagnostics = diagnostics.Diagnostics;

pub const Sample = struct { t_ms: u32, value: f32 };

pub const Error = error{ AnimationMismatch, NotIdle };

pub const Trace = struct {
    samples: []const Sample,

    pub fn end_value(t: Trace) f32 {
        std.debug.assert(t.samples.len > 0);
        return t.samples[t.samples.len - 1].value;
    }

    /// The value at `t_ms`, linear between samples and held past the ends.
    pub fn value_at(t: Trace, t_ms: u32) f32 {
        std.debug.assert(t.samples.len > 0);
        if (t_ms <= t.samples[0].t_ms) return t.samples[0].value;
        for (t.samples[1..], t.samples[0 .. t.samples.len - 1]) |b, a| {
            if (t_ms > b.t_ms) continue;
            const span: f32 = @floatFromInt(b.t_ms - a.t_ms);
            const part: f32 = @as(f32, @floatFromInt(t_ms - a.t_ms)) / @max(span, 1);
            return a.value + (b.value - a.value) * part;
        }
        return t.end_value();
    }

    /// The time of the first sample after which every sample is within `epsilon` of the end.
    pub fn settle_ms(t: Trace, epsilon: f32) u32 {
        const end = t.end_value();
        var index = t.samples.len;
        while (index > 0) {
            if (@abs(t.samples[index - 1].value - end) > epsilon) break;
            index -= 1;
        }
        if (index == t.samples.len) return t.samples[index - 1].t_ms;
        return t.samples[index].t_ms;
    }

    /// The largest distance of a sample outside the range from `from` to `to`.
    pub fn overshoot(t: Trace, from: f32, to: f32) f32 {
        const low = @min(from, to);
        const high = @max(from, to);
        var worst: f32 = 0;
        for (t.samples) |s| worst = @max(worst, @max(low - s.value, s.value - high));
        return worst;
    }
};

const PATH = "animation";

pub fn expect_end(t: Trace, expected: f32, epsilon: f32, diag: *Diagnostics) Error!void {
    const end = t.end_value();
    if (@abs(end - expected) <= epsilon) return;
    diag.mismatch(PATH, .end_value, .{ .float = expected }, .{ .float = end });
    return error.AnimationMismatch;
}

/// The time to settle is `expected_ms` within `tolerance_ms` (one frame by default).
pub fn expect_duration(
    t: Trace,
    expected_ms: u32,
    tolerance_ms: u32,
    epsilon: f32,
    diag: *Diagnostics,
) Error!void {
    const start = t.samples[0].t_ms;
    const took = t.settle_ms(epsilon) - start;
    const low = expected_ms -| tolerance_ms;
    if (took >= low and took <= expected_ms +| tolerance_ms) return;
    diag.mismatch(PATH, .duration, .{ .integer = expected_ms }, .{ .integer = took });
    return error.AnimationMismatch;
}

/// A tween (not a spring) stays between its start and end values.
pub fn expect_no_overshoot(
    t: Trace,
    from: f32,
    to: f32,
    epsilon: f32,
    diag: *Diagnostics,
) Error!void {
    const worst = t.overshoot(from, to);
    if (worst <= epsilon) return;
    diag.mismatch(PATH, .overshoot, .{ .float = 0 }, .{ .float = worst });
    return error.AnimationMismatch;
}

/// With reduce motion on, the first sample already holds the end value.
pub fn expect_reduced_motion(t: Trace, expected: f32, epsilon: f32, diag: *Diagnostics) Error!void {
    const first = t.samples[0].value;
    if (@abs(first - expected) <= epsilon and t.settle_ms(epsilon) == t.samples[0].t_ms) return;
    diag.mismatch(PATH, .reduce_motion, .{ .float = expected }, .{ .float = first });
    return error.AnimationMismatch;
}

/// What a settled app asked for over a window of virtual time.
pub const IdleReport = struct {
    wakeups: u32,
    refresh_pending: bool,
    wake_pending: bool,
    pending_timers: u32,
};

/// A settled app draws no frame: no wakeups, no refresh, no frame wake.
pub fn expect_idle(report: IdleReport, diag: *Diagnostics) Error!void {
    if (report.wakeups != 0) {
        diag.mismatch("app", .wakeups, .{ .integer = 0 }, .{ .integer = report.wakeups });
    } else if (report.refresh_pending) {
        diag.mismatch("app refresh", .settle, .{ .boolean = false }, .{ .boolean = true });
    } else if (report.wake_pending) {
        diag.mismatch("app frame wake", .settle, .{ .boolean = false }, .{ .boolean = true });
    } else return;
    return error.NotIdle;
}

test "Trace: end, duration, overshoot and interpolation" {
    const samples = [_]Sample{
        .{ .t_ms = 0, .value = 0 },
        .{ .t_ms = 16, .value = 0.5 },
        .{ .t_ms = 32, .value = 1.1 },
        .{ .t_ms = 48, .value = 1 },
        .{ .t_ms = 64, .value = 1 },
    };
    const t: Trace = .{ .samples = &samples };
    var d: Diagnostics = .{};
    try expect_end(t, 1, 0.001, &d);
    try std.testing.expectEqual(48, t.settle_ms(0.001));
    try std.testing.expectApproxEqAbs(0.25, t.value_at(8), 0.0001);
    try std.testing.expectError(error.AnimationMismatch, expect_no_overshoot(t, 0, 1, 0.01, &d));
    try std.testing.expectEqual(diagnostics.Field.overshoot, d.field.?);
}
