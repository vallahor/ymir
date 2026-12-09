//! Auto-rewait controller and progress formatter for waiting codemode blocks.
//!
//! When a codemode wait slice times out with `.still_waiting`, `WaitController` decides whether
//! to re-run the saved wait statement natively (0 model turns, keeping keepwarm active) or stop
//! at the threshold and emit a compact `Notice:` asking only for `continue{run="rN"}`.
//!
//! Pure, deterministic state machine driven by caller-supplied monotonic timestamps (`now_ms`),
//! so unit tests run in milliseconds with zero real sleeping.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

/// Default wait slice duration (60 seconds).
pub const DEFAULT_SLICE_MS: u64 = 60_000;
/// Default native auto-rewait threshold window (5 minutes).
pub const DEFAULT_THRESHOLD_MS: u64 = 300_000;
/// Default maximum slices per threshold window.
pub const DEFAULT_MAX_ATTEMPTS: u32 = 5;
/// Hard safety cap on attempts per threshold window.
pub const MAX_ATTEMPTS_LIMIT: u32 = 60;
/// Hard safety cap on threshold window length (60 minutes).
pub const MAX_THRESHOLD_MS: u64 = 60 * 60_000;

/// Overall outcome of a waiting codemode block.
pub const WaitOutcome = enum {
    completed,
    still_waiting,
    threshold_reached,
    cancelled,
    failed,
};

/// Result of a single wait slice fed into `WaitController.on_slice`.
pub const SliceResult = enum {
    completed,
    still_waiting,
    cancelled,
    failed,
};

/// Action the wait runner takes after one slice finishes.
pub const NextAction = enum {
    /// Re-run the saved waiting statement natively without spending a model turn.
    re_run,
    /// Threshold reached: keep the wait run and send the compact `Notice:` to the model.
    emit_notice,
    /// Wait finished (completed, cancelled, or failed): exit the wait loop.
    finish,
};

/// Policy governing native auto-rewait slices and keepwarm tracking.
pub const WaitPolicy = struct {
    slice_ms: u64 = DEFAULT_SLICE_MS,
    threshold_ms: u64 = DEFAULT_THRESHOLD_MS,
    max_attempts: u32 = DEFAULT_MAX_ATTEMPTS,
    keepwarm_enabled: bool = true,

    /// Effective attempt cap for one window, clamped to `[1, MAX_ATTEMPTS_LIMIT]`.
    pub fn effective_max_attempts(self: WaitPolicy) u32 {
        if (self.max_attempts == 0) return 1;
        return @min(self.max_attempts, MAX_ATTEMPTS_LIMIT);
    }

    /// Effective threshold duration for one window, clamped to `[1, MAX_THRESHOLD_MS]`.
    pub fn effective_threshold_ms(self: WaitPolicy) u64 {
        if (self.threshold_ms == 0) return 1;
        return @min(self.threshold_ms, MAX_THRESHOLD_MS);
    }
};

/// Progress snapshot emitted for UI/wire status indicators while waiting or re-running.
pub const WaitProgress = struct {
    run_id: u32,
    attempt: u32,
    max_attempts: u32,
    elapsed_ms: u64,
    threshold_ms: u64,
    keepwarm_pings: u32,
    re_running: bool,
};

/// Decision produced by `WaitController.on_slice`.
pub const StepDecision = struct {
    action: NextAction,
    outcome: WaitOutcome,
    progress: WaitProgress,
    keepwarm_active: bool,
};

/// Pure deterministic state machine for native auto-rewait with keepwarm up to a threshold.
pub const WaitController = struct {
    run_id: u32,
    policy: WaitPolicy,
    started_ms: u64,
    window_started_ms: u64,
    window_elapsed_ms: u64 = 0,
    total_elapsed_ms: u64 = 0,
    attempt: u32 = 1,
    total_attempts: u32 = 1,
    re_runs: u32 = 0,
    continue_count: u32 = 0,
    keepwarm_pings: u32 = 0,
    keepwarm_active: bool = false,
    outcome: WaitOutcome = .still_waiting,

    pub fn init(run_id: u32, policy: WaitPolicy, started_ms: u64) WaitController {
        assert(run_id > 0);
        return .{
            .run_id = run_id,
            .policy = policy,
            .started_ms = started_ms,
            .window_started_ms = started_ms,
            .keepwarm_active = policy.keepwarm_enabled,
        };
    }

    /// Current progress snapshot at `now_ms`.
    pub fn progress_at(self: *const WaitController, now_ms: u64, re_running: bool) WaitProgress {
        const elapsed = now_ms -| self.window_started_ms;
        return .{
            .run_id = self.run_id,
            .attempt = self.attempt,
            .max_attempts = self.policy.effective_max_attempts(),
            .elapsed_ms = elapsed,
            .threshold_ms = self.policy.effective_threshold_ms(),
            .keepwarm_pings = self.keepwarm_pings,
            .re_running = re_running,
        };
    }

    /// Processes the result of the current wait slice at monotonic timestamp `now_ms`.
    /// `keepwarm_pings` is the current cumulative keepwarm ping count observed by the caller;
    /// `keepwarm_live` reports whether keepwarm stayed active during the slice.
    pub fn on_slice(
        self: *WaitController,
        result: SliceResult,
        now_ms: u64,
        keepwarm_pings: u32,
        keepwarm_live: bool,
    ) StepDecision {
        const max_attempts = self.policy.effective_max_attempts();
        const threshold_ms = self.policy.effective_threshold_ms();
        self.window_elapsed_ms = now_ms -| self.window_started_ms;
        self.total_elapsed_ms = now_ms -| self.started_ms;
        self.keepwarm_pings = keepwarm_pings;
        self.keepwarm_active = self.policy.keepwarm_enabled and keepwarm_live;

        switch (result) {
            .completed => {
                self.outcome = .completed;
                return .{
                    .action = .finish,
                    .outcome = .completed,
                    .progress = self.snapshot(max_attempts, threshold_ms, false),
                    .keepwarm_active = self.keepwarm_active,
                };
            },
            .cancelled => {
                self.outcome = .cancelled;
                return .{
                    .action = .finish,
                    .outcome = .cancelled,
                    .progress = self.snapshot(max_attempts, threshold_ms, false),
                    .keepwarm_active = self.keepwarm_active,
                };
            },
            .failed => {
                self.outcome = .failed;
                return .{
                    .action = .finish,
                    .outcome = .failed,
                    .progress = self.snapshot(max_attempts, threshold_ms, false),
                    .keepwarm_active = self.keepwarm_active,
                };
            },
            .still_waiting => {
                if (self.window_elapsed_ms < threshold_ms and self.attempt < max_attempts) {
                    self.attempt += 1;
                    self.total_attempts += 1;
                    self.re_runs += 1;
                    self.outcome = .still_waiting;
                    return .{
                        .action = .re_run,
                        .outcome = .still_waiting,
                        .progress = self.snapshot(max_attempts, threshold_ms, true),
                        .keepwarm_active = self.keepwarm_active,
                    };
                }
                self.outcome = .threshold_reached;
                return .{
                    .action = .emit_notice,
                    .outcome = .threshold_reached,
                    .progress = self.snapshot(max_attempts, threshold_ms, false),
                    .keepwarm_active = self.keepwarm_active,
                };
            },
        }
    }

    /// Resets the current threshold window when `continue{run="rN"}` resumes the kept wait block,
    /// preserving cumulative total elapsed time, total attempts, and continue count.
    pub fn continue_window(self: *WaitController, now_ms: u64) void {
        assert(self.outcome == .threshold_reached or self.outcome == .still_waiting);
        self.continue_count += 1;
        self.window_started_ms = now_ms;
        self.window_elapsed_ms = 0;
        self.total_elapsed_ms = now_ms -| self.started_ms;
        self.attempt = 1;
        self.total_attempts += 1;
        self.outcome = .still_waiting;
    }

    fn snapshot(
        self: *const WaitController,
        max_attempts: u32,
        threshold_ms: u64,
        re_running: bool,
    ) WaitProgress {
        return .{
            .run_id = self.run_id,
            .attempt = self.attempt,
            .max_attempts = max_attempts,
            .elapsed_ms = self.window_elapsed_ms,
            .threshold_ms = threshold_ms,
            .keepwarm_pings = self.keepwarm_pings,
            .re_running = re_running,
        };
    }
};

/// Formats milliseconds into a compact duration string: `45s`, `2m 0s`, or `1h 5m 0s`.
pub fn format_duration(arena: Allocator, ms: u64) Allocator.Error![]const u8 {
    const total_secs = ms / 1000;
    const hours = total_secs / 3600;
    const mins = (total_secs % 3600) / 60;
    const secs = total_secs % 60;
    if (hours > 0) return arena.print("{d}h {d}m {d}s", .{ hours, mins, secs });
    if (mins > 0) return arena.print("{d}m {d}s", .{ mins, secs });
    return arena.print("{d}s", .{secs});
}

fn format_keepwarm(arena: Allocator, active: bool, pings: u32) Allocator.Error![]const u8 {
    if (!active) return "keepwarm off";
    return switch (pings) {
        0 => "keepwarm active",
        1 => "keepwarm active, 1 ping",
        else => arena.print("keepwarm active, {d} pings", .{pings}),
    };
}

/// Formats a visible UI/wire status line for a wait progress snapshot.
/// Example: `"Waiting · re-running saved block r4 (2/5 · 2m 0s / 5m 0s · keepwarm active)"`.
pub fn format_status(
    arena: Allocator,
    progress: WaitProgress,
    keepwarm_active: bool,
) Allocator.Error![]const u8 {
    const elapsed = try format_duration(arena, progress.elapsed_ms);
    const threshold = try format_duration(arena, progress.threshold_ms);
    const kw = try format_keepwarm(arena, keepwarm_active, progress.keepwarm_pings);
    if (progress.re_running) {
        return arena.print(
            "Waiting · re-running saved block r{d} ({d}/{d} · {s} / {s} · {s})",
            .{
                progress.run_id,
                progress.attempt,
                progress.max_attempts,
                elapsed,
                threshold,
                kw,
            },
        );
    }
    return arena.print(
        "Waiting · saved block r{d} ({d}/{d} · {s} / {s} · {s})",
        .{
            progress.run_id,
            progress.attempt,
            progress.max_attempts,
            elapsed,
            threshold,
            kw,
        },
    );
}

/// Formats the compact `Notice:` emitted when the wait threshold is reached, asking the model
/// only for `continue{run="rN"}` (or another command to inspect/cancel) without rewriting code.
pub fn format_threshold_notice(
    arena: Allocator,
    ctrl: *const WaitController,
) Allocator.Error![]const u8 {
    const max_attempts = ctrl.policy.effective_max_attempts();
    const threshold_ms = ctrl.policy.effective_threshold_ms();
    const window_elapsed = try format_duration(arena, ctrl.window_elapsed_ms);
    const threshold_str = try format_duration(arena, threshold_ms);
    const kw = try format_keepwarm(arena, ctrl.keepwarm_active, ctrl.keepwarm_pings);
    if (ctrl.continue_count == 0) {
        return arena.print(
            "Notice: saved wait block r{d} is still waiting after {d}/{d} attempts " ++
                "({s} elapsed; {s}).\n" ++
                "Send continue{{run=\"r{d}\"}} to keep waiting for another {s} without " ++
                "rewriting the script, or send another command to inspect or cancel.",
            .{
                ctrl.run_id,
                ctrl.attempt,
                max_attempts,
                window_elapsed,
                kw,
                ctrl.run_id,
                threshold_str,
            },
        );
    }
    const total_elapsed = try format_duration(arena, ctrl.total_elapsed_ms);
    const windows = ctrl.continue_count + 1;
    return arena.print(
        "Notice: saved wait block r{d} is still waiting after {d}/{d} attempts " ++
            "({s} in this window, {s} total across {d} windows; {s}).\n" ++
            "Send continue{{run=\"r{d}\"}} to keep waiting for another {s} without " ++
            "rewriting the script, or send another command to inspect or cancel.",
        .{
            ctrl.run_id,
            ctrl.attempt,
            max_attempts,
            window_elapsed,
            total_elapsed,
            windows,
            kw,
            ctrl.run_id,
            threshold_str,
        },
    );
}

const testing = std.testing;

test "wait_loop: completes on attempt 1 with zero re-runs" {
    var ctrl = WaitController.init(1, .{}, 10_000);
    const step = ctrl.on_slice(.completed, 22_000, 0, true);
    try testing.expectEqual(NextAction.finish, step.action);
    try testing.expectEqual(WaitOutcome.completed, step.outcome);
    try testing.expectEqual(WaitOutcome.completed, ctrl.outcome);
    try testing.expectEqual(@as(u32, 1), step.progress.attempt);
    try testing.expectEqual(@as(u32, 5), step.progress.max_attempts);
    try testing.expectEqual(@as(u64, 12_000), step.progress.elapsed_ms);
    try testing.expect(!step.progress.re_running);
    try testing.expectEqual(@as(u32, 0), ctrl.re_runs);
    try testing.expectEqual(@as(u32, 0), ctrl.continue_count);
    try testing.expectEqual(@as(u32, 1), ctrl.total_attempts);
}

test "wait_loop: auto-rewait succeeds on attempt 3 with status lines and keepwarm pings" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var ctrl = WaitController.init(4, .{}, 0);

    // Slice 1 times out at 60s -> re-run attempt 2 (0 model turns).
    const s1 = ctrl.on_slice(.still_waiting, 60_000, 0, true);
    try testing.expectEqual(NextAction.re_run, s1.action);
    try testing.expectEqual(WaitOutcome.still_waiting, s1.outcome);
    try testing.expect(s1.progress.re_running);
    try testing.expect(s1.keepwarm_active);
    try testing.expectEqual(@as(u32, 2), s1.progress.attempt);
    const line1 = try format_status(arena, s1.progress, s1.keepwarm_active);
    try testing.expectEqualStrings(
        "Waiting · re-running saved block r4 (2/5 · 1m 0s / 5m 0s · keepwarm active)",
        line1,
    );

    // Slice 2 times out at 120s with 1 keepwarm ping -> re-run attempt 3.
    const s2 = ctrl.on_slice(.still_waiting, 120_000, 1, true);
    try testing.expectEqual(NextAction.re_run, s2.action);
    try testing.expect(s2.progress.re_running);
    try testing.expectEqual(@as(u32, 3), s2.progress.attempt);
    try testing.expectEqual(@as(u32, 1), s2.progress.keepwarm_pings);
    const line2 = try format_status(arena, s2.progress, s2.keepwarm_active);
    try testing.expectEqualStrings(
        "Waiting · re-running saved block r4 (3/5 · 2m 0s / 5m 0s · keepwarm active, 1 ping)",
        line2,
    );

    // Slice 3 completes at 150s with 2 keepwarm pings -> finish, 0 model turns spent.
    const s3 = ctrl.on_slice(.completed, 150_000, 2, true);
    try testing.expectEqual(NextAction.finish, s3.action);
    try testing.expectEqual(WaitOutcome.completed, s3.outcome);
    try testing.expect(!s3.progress.re_running);
    try testing.expectEqual(@as(u32, 3), s3.progress.attempt);
    try testing.expectEqual(@as(u32, 2), s3.progress.keepwarm_pings);
    try testing.expectEqual(@as(u32, 2), ctrl.re_runs);
    try testing.expectEqual(@as(u32, 0), ctrl.continue_count);
    try testing.expectEqual(@as(u32, 3), ctrl.total_attempts);
}

test "wait_loop: hits threshold and emits compact Notice with continue{run}" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var ctrl = WaitController.init(4, .{}, 1_000);
    // Attempts 1..4 trigger native re-runs.
    for (1..5) |i| {
        const now = 1_000 + @as(u64, i) * 60_000;
        const step = ctrl.on_slice(.still_waiting, now, 1, true);
        try testing.expectEqual(NextAction.re_run, step.action);
        try testing.expectEqual(@as(u32, @intCast(i + 1)), step.progress.attempt);
    }
    // Attempt 5 reaches 5m 0s threshold -> emit compact Notice:.
    const hit = ctrl.on_slice(.still_waiting, 301_000, 2, true);
    try testing.expectEqual(NextAction.emit_notice, hit.action);
    try testing.expectEqual(WaitOutcome.threshold_reached, hit.outcome);
    try testing.expect(!hit.progress.re_running);
    try testing.expectEqual(@as(u32, 5), hit.progress.attempt);
    try testing.expectEqual(@as(u64, 300_000), hit.progress.elapsed_ms);

    const notice = try format_threshold_notice(arena, &ctrl);
    try testing.expect(std.mem.startsWith(u8, notice, "Notice:"));
    try testing.expect(std.mem.find(u8, notice, "r4") != null);
    try testing.expect(std.mem.find(u8, notice, "5/5 attempts") != null);
    try testing.expect(std.mem.find(u8, notice, "5m 0s elapsed") != null);
    try testing.expect(std.mem.find(u8, notice, "keepwarm active, 2 pings") != null);
    try testing.expect(std.mem.find(u8, notice, "continue{run=\"r4\"}") != null);
}

test "wait_loop: elapsed threshold stops early even before max_attempts" {
    var ctrl = WaitController.init(7, .{
        .slice_ms = 60_000,
        .threshold_ms = 120_000,
        .max_attempts = 10,
        .keepwarm_enabled = false,
    }, 0);
    const s1 = ctrl.on_slice(.still_waiting, 65_000, 0, true);
    try testing.expectEqual(NextAction.re_run, s1.action);
    try testing.expect(!s1.keepwarm_active);
    const s2 = ctrl.on_slice(.still_waiting, 125_000, 0, true);
    try testing.expectEqual(NextAction.emit_notice, s2.action);
    try testing.expectEqual(WaitOutcome.threshold_reached, s2.outcome);
    try testing.expectEqual(@as(u32, 2), s2.progress.attempt);
}

test "wait_loop: continue resets window while preserving cumulative elapsed and completes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var ctrl = WaitController.init(9, .{
        .slice_ms = 60_000,
        .threshold_ms = 120_000,
        .max_attempts = 2,
    }, 0);
    const first = ctrl.on_slice(.still_waiting, 60_000, 0, true);
    try testing.expectEqual(NextAction.re_run, first.action);
    const first_hit = ctrl.on_slice(.still_waiting, 120_000, 1, true);
    try testing.expectEqual(NextAction.emit_notice, first_hit.action);

    // Model replies continue{run="r9"} at t = 125s.
    ctrl.continue_window(125_000);
    try testing.expectEqual(@as(u32, 1), ctrl.continue_count);
    try testing.expectEqual(@as(u32, 1), ctrl.attempt);
    try testing.expectEqual(@as(u32, 3), ctrl.total_attempts);
    try testing.expectEqual(WaitOutcome.still_waiting, ctrl.outcome);

    // Next slice completes at t = 155s (30s into window 2, 155s total).
    const done = ctrl.on_slice(.completed, 155_000, 1, true);
    try testing.expectEqual(NextAction.finish, done.action);
    try testing.expectEqual(WaitOutcome.completed, done.outcome);
    try testing.expectEqual(@as(u64, 30_000), done.progress.elapsed_ms);
    try testing.expectEqual(@as(u64, 155_000), ctrl.total_elapsed_ms);

    // Verify multi-window threshold notice formatting as well.
    var ctrl2 = WaitController.init(9, .{
        .slice_ms = 60_000,
        .threshold_ms = 120_000,
        .max_attempts = 1,
    }, 0);
    _ = ctrl2.on_slice(.still_waiting, 120_000, 1, true);
    ctrl2.continue_window(125_000);
    _ = ctrl2.on_slice(.still_waiting, 245_000, 2, true);
    const notice2 = try format_threshold_notice(arena, &ctrl2);
    try testing.expect(std.mem.find(u8, notice2, "2m 0s in this window") != null);
    try testing.expect(std.mem.find(u8, notice2, "4m 5s total across 2 windows") != null);
    try testing.expect(std.mem.find(u8, notice2, "continue{run=\"r9\"}") != null);
}

test "wait_loop: cancellation and failure stop immediately without re-running" {
    var ctrl_cancel = WaitController.init(2, .{}, 0);
    const cancelled = ctrl_cancel.on_slice(.cancelled, 15_000, 0, true);
    try testing.expectEqual(NextAction.finish, cancelled.action);
    try testing.expectEqual(WaitOutcome.cancelled, cancelled.outcome);
    try testing.expect(!cancelled.progress.re_running);
    try testing.expectEqual(@as(u32, 0), ctrl_cancel.re_runs);

    var ctrl_fail = WaitController.init(3, .{}, 0);
    _ = ctrl_fail.on_slice(.still_waiting, 60_000, 0, true);
    const failed = ctrl_fail.on_slice(.failed, 75_000, 1, true);
    try testing.expectEqual(NextAction.finish, failed.action);
    try testing.expectEqual(WaitOutcome.failed, failed.outcome);
    try testing.expect(!failed.progress.re_running);
    try testing.expectEqual(@as(u32, 1), ctrl_fail.re_runs);
}

test "wait_loop: policy clamps zero and excessive limits" {
    const zero_policy: WaitPolicy = .{ .threshold_ms = 0, .max_attempts = 0 };
    try testing.expectEqual(@as(u32, 1), zero_policy.effective_max_attempts());
    try testing.expectEqual(@as(u64, 1), zero_policy.effective_threshold_ms());
    const huge_policy: WaitPolicy = .{ .threshold_ms = 999_999_999, .max_attempts = 999 };
    try testing.expectEqual(MAX_ATTEMPTS_LIMIT, huge_policy.effective_max_attempts());
    try testing.expectEqual(MAX_THRESHOLD_MS, huge_policy.effective_threshold_ms());
}
