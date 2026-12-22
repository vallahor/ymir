//! The windowless test harness: one ymui context, an in-memory renderer, the input driver and
//! the test scheduler on one virtual clock. It builds frames in memory with no window, so the
//! same tests run in TUI and GUI builds. Frames run only when a test asks: `frame` and
//! `settle` draw now; `advance`, `advance_to_next_timer` and `run_until_idle` draw only the
//! frames that the app asked for (a refresh or a `wake_at`), and count them as wakeups.

const std = @import("std");
const ymui = @import("ymui");
const clock = @import("clock.zig");
const query = @import("query.zig");
const diagnostics = @import("diagnostics.zig");
const animation = @import("animation.zig");
const lint = @import("lint.zig");

const Allocator = std.mem.Allocator;
const sim = ymui.sim;
const Context = ymui.Context;
const Frame = ymui.Frame;
const Metrics = ymui.metrics.Metrics;
const Point = ymui.metrics.Point;
const Diagnostics = diagnostics.Diagnostics;
const NS_PER_MS = clock.NS_PER_MS;

pub const SETTLE_FRAMES_MAX: u32 = ymui.testing.settle_frames_max;
pub const IDLE_STEPS_MAX: u32 = 10_000;
pub const FIRED_MAX: u32 = 256;

/// The renderer of the harness: text measure of `ymui.testing`, events from the driver and the
/// time of the scheduler's virtual clock.
pub const SimRenderer = struct {
    testing: ymui.testing.Testing,
    driver: sim.InputDriver = .empty,
    scheduler: clock.TestScheduler,

    pub const support_hover = true;

    pub fn metrics(r: *const SimRenderer) Metrics {
        return r.testing.frame_metrics;
    }

    pub fn measure_text(
        r: *SimRenderer,
        role: ymui.metrics.TextRole,
        text: []const u8,
    ) ymui.metrics.Size {
        return r.testing.measure_text(role, text);
    }

    pub fn begin_frame(_: *SimRenderer) error{}!void {}

    pub fn end_frame(r: *SimRenderer, _: *const Frame) error{}!void {
        r.driver.clear_frame();
    }

    pub fn now_ms(r: *const SimRenderer) u64 {
        return r.scheduler.now_ms();
    }

    pub fn events(r: *const SimRenderer) *const ymui.EventList {
        return &r.driver.events;
    }

    pub fn wait(_: *SimRenderer, _: u32, _: []const u32) ymui.renderer.Wake {
        return .timeout;
    }

    pub fn clipboard_set(r: *SimRenderer, text: []const u8) ymui.context.CopyError!void {
        return r.testing.clipboard_set(text);
    }

    pub fn clipboard_text(r: *const SimRenderer) []const u8 {
        return r.testing.clipboard_text();
    }

    pub fn title_set(_: *SimRenderer, _: []const u8) void {}
};

pub const Options = struct {
    metrics: Metrics = .pixels(.{ .width = 800, .height = 600 }, 1),
    scheduler: clock.Options = .{},
    frame_ms: u32 = 16,
    reduce_motion: bool = false,
    events_max: u32 = 256,
};

pub const Stats = struct {
    frames: u32 = 0,
    /// Frames that a refresh or a frame wake asked for (not the test).
    wakeups: u32 = 0,
    refresh_requests: u32 = 0,
    /// Frames that an occluded window did not draw.
    suppressed: u32 = 0,
};

/// A harness for the app type `App`: `app.run(ctx)` builds one frame.
pub fn TestHarness(comptime App: type) type {
    return struct {
        const Harness = @This();

        pub const FrameError = @typeInfo(@TypeOf(ymui.renderer.run_frame(
            @as(*Context, undefined),
            @as(*SimRenderer, undefined),
            @as(*App, undefined),
        ))).error_union.error_set;
        pub const Error = FrameError || sim.Error || clock.Error || query.CaptureError ||
            query.FindError ||
            error{ DidNotSettle, FiredFull, FocusWalkFull };

        gpa: Allocator,
        ctx: *Context,
        sim: SimRenderer,
        snapshot_arena: std.heap.ArenaAllocator,
        snapshot: query.FrameSnapshot = .empty,
        frame_ms: u32,
        stats: Stats = .{},
        refresh_pending: bool = false,
        wake_pending: bool = false,
        wake_task: clock.TaskId = .none,
        occluded: bool = false,
        theme: sim.EnvEvent.Theme = .{ .mode = .dark },
        /// The timer, debounce and user tasks fired by the last time call.
        fired: std.ArrayList(clock.Task),

        pub fn init(gpa: Allocator, options: Options) Allocator.Error!Harness {
            std.debug.assert(options.frame_ms > 0);
            const ctx = try Context.create(gpa, .{ .reduce_motion = options.reduce_motion });
            errdefer ctx.destroy(gpa);
            var scheduler: clock.TestScheduler = try .init(gpa, options.scheduler);
            errdefer scheduler.deinit(gpa);
            var testing: ymui.testing.Testing = .init(gpa, options.metrics);
            errdefer testing.deinit();
            var driver: sim.InputDriver = .empty;
            errdefer driver.deinit(gpa);
            try driver.reserve(gpa, options.events_max);
            const fired: std.ArrayList(clock.Task) = try .initCapacity(gpa, FIRED_MAX);
            return .{
                .gpa = gpa,
                .ctx = ctx,
                .sim = .{ .testing = testing, .driver = driver, .scheduler = scheduler },
                .snapshot_arena = .init(gpa),
                .frame_ms = options.frame_ms,
                .fired = fired,
            };
        }

        pub fn deinit(h: *Harness) void {
            const gpa = h.gpa;
            h.fired.deinit(gpa);
            h.snapshot_arena.deinit();
            h.sim.driver.deinit(gpa);
            h.sim.testing.deinit();
            h.sim.scheduler.deinit(gpa);
            h.ctx.destroy(gpa);
            h.* = undefined;
        }

        pub fn now_ms(h: *const Harness) u64 {
            return h.sim.scheduler.now_ms();
        }

        /// Draws one frame now. The frame is valid until the next frame.
        pub fn frame(h: *Harness, app: *App) Error!Frame {
            h.apply_env();
            const f = try ymui.renderer.run_frame(h.ctx, &h.sim, app);
            try h.after_frame(&f);
            return f;
        }

        pub fn frame_with(h: *Harness, app: *App, ops: []const sim.InputOp) Error!Frame {
            try h.sim.driver.emit_all(h.gpa, ops);
            return h.frame(app);
        }

        /// Draws frames until the app asks for no refresh; each later frame is one frame time
        /// later. Returns the frames drawn.
        pub fn settle(h: *Harness, app: *App) Error!u32 {
            h.fired.clearRetainingCapacity();
            _ = try h.frame(app);
            var frames: u32 = 1;
            while (h.refresh_pending) {
                if (frames >= SETTLE_FRAMES_MAX) return error.DidNotSettle;
                try h.tick(h.frame_ms);
                _ = try h.frame(app);
                frames += 1;
            }
            return frames;
        }

        pub fn settle_with(h: *Harness, app: *App, ops: []const sim.InputOp) Error!u32 {
            try h.sim.driver.emit_all(h.gpa, ops);
            return h.settle(app);
        }

        /// Moves the clock by `ms` along exact chronological task/refresh deadlines.
        pub fn advance(h: *Harness, app: *App, ms: u64) Error!u32 {
            h.fired.clearRetainingCapacity();
            const target_ns = h.sim.scheduler.now_ns() +| (ms *| clock.NS_PER_MS);
            const frame_ns = @max(h.frame_ms, 1) *| clock.NS_PER_MS;
            var frames: u32 = 0;
            for (0..IDLE_STEPS_MAX) |_| {
                const now = h.sim.scheduler.now_ns();
                const next_task = h.sim.scheduler.next_due_ns();
                const next_refresh: ?u64 = if (h.refresh_pending and !h.occluded)
                    now +| frame_ns
                else
                    null;
                const next_due: ?u64 = if (next_task != null and next_refresh != null)
                    @min(next_task.?, next_refresh.?)
                else
                    next_task orelse next_refresh;
                const due = next_due orelse break;
                if (due > target_ns) break;
                try h.fire(h.sim.scheduler.advance(due - now));
                frames += try h.wake_frame(app);
                if (due == target_ns and !h.needs_frame()) {
                    const more = h.sim.scheduler.next_due_ns() orelse break;
                    if (more > target_ns) break;
                }
            }
            const final_now = h.sim.scheduler.now_ns();
            if (target_ns > final_now) {
                try h.fire(h.sim.scheduler.advance(target_ns - final_now));
                frames += try h.wake_frame(app);
            }
            return frames;
        }

        /// Jumps to the next task and draws a frame if the app asked for one.
        pub fn advance_to_next_timer(h: *Harness, app: *App) Error!u32 {
            h.fired.clearRetainingCapacity();
            try h.fire(try h.sim.scheduler.advance_to_next_timer());
            return h.wake_frame(app);
        }

        /// One frame time later, one frame.
        pub fn step_frame(h: *Harness, app: *App) Error!Frame {
            h.fired.clearRetainingCapacity();
            try h.tick(h.frame_ms);
            if (h.needs_frame()) h.stats.wakeups += 1;
            return h.frame(app);
        }

        /// Draws the asked frames and fires the timers until nothing is pending.
        pub fn run_until_idle(h: *Harness, app: *App) Error!u32 {
            h.fired.clearRetainingCapacity();
            var frames: u32 = 0;
            for (0..IDLE_STEPS_MAX) |_| {
                if (h.needs_frame() and !h.occluded) {
                    try h.tick(h.frame_ms);
                    frames += try h.wake_frame(app);
                } else if (h.sim.scheduler.pending() > 0) {
                    try h.fire(try h.sim.scheduler.advance_to_next_timer());
                    frames += try h.wake_frame(app);
                } else return frames;
            }
            return error.DidNotSettle;
        }

        pub fn schedule(
            h: *Harness,
            kind: clock.TaskKind,
            delay_ms: u64,
            tag: u32,
        ) Error!clock.TaskId {
            return h.sim.scheduler.schedule_ms(kind, delay_ms, tag);
        }

        pub fn debounce(h: *Harness, tag: u32, delay_ms: u64) Error!clock.TaskId {
            return h.sim.scheduler.debounce(tag, delay_ms *| NS_PER_MS);
        }

        pub fn idle_report(h: *const Harness) animation.IdleReport {
            return .{
                .wakeups = h.stats.wakeups,
                .refresh_pending = h.refresh_pending,
                .wake_pending = h.wake_pending,
                .pending_timers = h.sim.scheduler.pending(),
            };
        }

        /// The app draws no frame for `window_ms` of virtual time.
        pub fn expect_idle(
            h: *Harness,
            app: *App,
            window_ms: u64,
            diag: *Diagnostics,
        ) (Error || animation.Error)!void {
            const before = h.stats.wakeups;
            _ = try h.advance(app, window_ms);
            var report = h.idle_report();
            report.wakeups -= before;
            return animation.expect_idle(report, diag);
        }

        /// Samples `probe` once per frame time for `out.len` frames, from this frame on.
        pub fn sample(
            h: *Harness,
            app: *App,
            probe: *const fn (app: *const App) f32,
            out: []animation.Sample,
        ) Error!animation.Trace {
            const start = h.now_ms();
            for (out, 0..) |*slot, index| {
                if (index > 0) _ = try h.step_frame(app);
                slot.* = .{ .t_ms = @intCast(h.now_ms() - start), .value = probe(app) };
            }
            return .{ .samples = out };
        }

        pub fn expect(
            h: *const Harness,
            q: query.Query,
            e: query.NodeExpectation,
            diag: ?*Diagnostics,
        ) query.ExpectError!void {
            return h.snapshot.expect(q, e, diag);
        }

        pub fn find(
            h: *const Harness,
            q: query.Query,
            diag: ?*Diagnostics,
        ) query.FindError!query.NodeView {
            return h.snapshot.find_one(q, diag);
        }

        pub fn click(h: *Harness, app: *App, q: query.Query) Error!u32 {
            const node = try h.snapshot.find_one(q, null);
            return h.click_at(app, node.center());
        }

        pub fn click_at(h: *Harness, app: *App, position: Point) Error!u32 {
            const press: sim.InputOp.PointerButton = .{ .position = position };
            return h.settle_with(app, &.{
                .{ .pointer_move = .{ .position = position } },
                .{ .pointer_press = press },
                .{ .pointer_release = press },
            });
        }

        pub fn key(
            h: *Harness,
            app: *App,
            code: ymui.event.KeyCode,
            mods: ymui.event.Modifiers,
        ) Error!u32 {
            return h.settle_with(app, &.{.{ .key = .{ .code = code, .mods = mods } }});
        }

        pub fn type_text(h: *Harness, app: *App, text: []const u8) Error!u32 {
            return h.settle_with(app, &.{.{ .text = text }});
        }

        pub fn scroll(h: *Harness, app: *App, q: query.Query, dx: f32, dy: f32) Error!u32 {
            const node = try h.snapshot.find_one(q, null);
            const op: sim.InputOp.Scroll = .{ .position = node.center(), .dx = dx, .dy = dy };
            return h.settle_with(app, &.{.{ .scroll = op }});
        }

        pub fn resize(h: *Harness, app: *App, width: f32, height: f32) Error!u32 {
            const size: ymui.metrics.Size = .{ .width = width, .height = height };
            return h.settle_with(app, &.{.{ .env = .{ .resize = size } }});
        }

        pub fn set_scale(h: *Harness, app: *App, scale: f32) Error!u32 {
            return h.settle_with(app, &.{.{ .env = .{ .scale_factor = scale } }});
        }

        /// An occluded window draws nothing: asked frames wait until it shows again.
        pub fn set_occluded(h: *Harness, app: *App, occluded: bool) Error!u32 {
            h.occluded = occluded;
            if (occluded) return 0;
            if (!h.needs_frame()) return 0;
            return h.settle(app);
        }

        /// Draws one frame and checks its layout. `allow` adds to `lint.ALLOW_DEFAULT`. The
        /// report lives in `arena`.
        pub fn lint_frame(
            h: *Harness,
            app: *App,
            arena: Allocator,
            allow: []const lint.Allow,
        ) Error!lint.Report {
            const f = try h.frame(app);
            const all = try std.mem.concat(arena, lint.Allow, &.{ &lint.ALLOW_DEFAULT, allow });
            return lint.check(arena, &f, h.ctx, .{ .allow = all, .measure = .of(&h.sim) });
        }

        /// The same scene at each size of `lint.SWEEP_SIZES`, with the lint on each; the size
        /// from before the sweep is set again.
        pub fn lint_sizes(
            h: *Harness,
            app: *App,
            arena: Allocator,
            allow: []const lint.Allow,
        ) Error![lint.SWEEP_SIZES.len]lint.Report {
            const before = h.sim.testing.frame_metrics.size;
            var reports: [lint.SWEEP_SIZES.len]lint.Report = undefined;
            for (&reports, lint.SWEEP_SIZES) |*report, size| {
                _ = try h.resize(app, size.width, size.height);
                report.* = try h.lint_frame(app, arena, allow);
            }
            _ = try h.resize(app, before.width, before.height);
            return reports;
        }

        /// Presses Tab (or Shift+Tab) until a stop comes again; `out` gets the stops in the
        /// order of the walk. A field that keeps Tab for itself ends the walk.
        pub fn focus_walk(
            h: *Harness,
            app: *App,
            direction: enum { forward, backward },
            out: []ymui.Id,
        ) Error![]const ymui.Id {
            var len: u32 = 0;
            while (true) {
                _ = try h.key(app, .tab, .{ .shift = direction == .backward });
                const at = h.ctx.focus;
                if (at == .none) return out[0..len];
                if (std.mem.findScalar(ymui.Id, out[0..len], at) != null) return out[0..len];
                if (len >= out.len) return error.FocusWalkFull;
                out[len] = at;
                len += 1;
            }
        }

        /// Enter on the focused `opener` opens its layer (elements appear); Escape closes
        /// it and gives the focus back to `opener`.
        pub fn expect_escape_returns(
            h: *Harness,
            app: *App,
            opener: query.Query,
            diag: *Diagnostics,
        ) (Error || query.ExpectError)!void {
            try h.expect(opener, .{ .focused = true }, diag);
            const closed: i64 = @intCast(h.snapshot.nodes.len);
            _ = try h.key(app, .enter, .none);
            const opened: i64 = @intCast(h.snapshot.nodes.len);
            if (opened <= closed) {
                diag.mismatch("open layer", .tab_stops, .none, .{ .integer = opened });
                return error.ExpectationFailed;
            }
            _ = try h.key(app, .escape, .none);
            const after: i64 = @intCast(h.snapshot.nodes.len);
            if (after != closed) {
                diag.mismatch(
                    "closed layer",
                    .tab_stops,
                    .{ .integer = closed },
                    .{ .integer = after },
                );
                return error.ExpectationFailed;
            }
            return h.expect(opener, .{ .focused = true }, diag);
        }

        /// Types `text` and expects it in the value of `field`, not in another element.
        pub fn expect_typed(
            h: *Harness,
            app: *App,
            field: query.Query,
            text: []const u8,
            diag: *Diagnostics,
        ) (Error || query.ExpectError)!void {
            const before = (try h.find(field, diag)).value.len;
            _ = try h.type_text(app, text);
            const after = try h.find(field, diag);
            if (after.value.len == before + text.len and
                std.mem.find(u8, after.value, text) != null) return;
            diag.mismatch(after.id_path, .value, .{ .text = text }, .{ .text = after.value });
            return error.ExpectationFailed;
        }

        fn needs_frame(h: *const Harness) bool {
            return h.refresh_pending or h.wake_pending;
        }

        fn tick(h: *Harness, ms: u64) Error!void {
            try h.fire(h.sim.scheduler.advance_ms(ms));
        }

        fn wake_frame(h: *Harness, app: *App) Error!u32 {
            if (!h.needs_frame()) return 0;
            if (h.occluded) {
                h.stats.suppressed += 1;
                return 0;
            }
            h.stats.wakeups += 1;
            _ = try h.frame(app);
            return 1;
        }

        fn fire(h: *Harness, tasks: []const clock.Task) Error!void {
            for (tasks) |task| switch (task.kind) {
                .frame_wake => {
                    h.wake_pending = true;
                    if (task.id == h.wake_task) h.wake_task = .none;
                },
                .timer, .debounce, .user => {
                    if (h.fired.items.len >= FIRED_MAX) return error.FiredFull;
                    h.fired.appendAssumeCapacity(task);
                },
            };
        }

        fn apply_env(h: *Harness) void {
            const metrics_now = &h.sim.testing.frame_metrics;
            for (h.sim.driver.env_queue.items) |env| switch (env) {
                .resize => |size| metrics_now.size = size,
                .scale_factor => |scale| metrics_now.* = metrics_now.with_density(scale),
                .theme => |theme| h.theme = theme,
                .focus => |focused| h.ctx.window_focused = focused,
                .occlusion => |occluded| h.occluded = occluded,
                .reduce_motion => |enabled| h.ctx.reduce_motion = enabled,
            };
        }

        fn after_frame(h: *Harness, f: *const Frame) Error!void {
            h.stats.frames += 1;
            h.refresh_pending = f.refresh != null;
            if (h.refresh_pending) h.stats.refresh_requests += 1;
            h.wake_pending = false;
            if (h.wake_task != .none) {
                _ = h.sim.scheduler.cancel(h.wake_task);
                h.wake_task = .none;
            }
            if (f.wake_at_ms) |ms| {
                const due_ns = ms *| NS_PER_MS;
                h.wake_task = try h.sim.scheduler.schedule_at(.frame_wake, due_ns, .high, 0);
            }
            // A failed capture must not leave slices into the reset arena.
            h.snapshot = .empty;
            _ = h.snapshot_arena.reset(.retain_capacity);
            h.snapshot = try .capture(h.snapshot_arena.allocator(), f, h.ctx);
        }
    };
}
