//! Perf assertions for Titan frame tests: measure `frame_us`, `layout_us`,
//! `allocations_per_frame` and `wakeups`, and fail with one clear line when a value is above its
//! budget or above the stored baseline plus the allowed regression. The speed-target test at the
//! end prints the wall times of a pure layout pass, one component test and the component suite.

const std = @import("std");
const levi = @import("levi");
const ds = @import("../ds.zig");
const core = @import("../core.zig");
const tokens = @import("../tokens/tokens.zig");
const harness = @import("harness.zig");
const story = @import("story.zig");

const Allocator = std.mem.Allocator;

pub const Metric = enum { frame_us, layout_us, allocations_per_frame, wakeups };

/// One measurement; a field that a measure does not cover stays 0.
pub const Sample = struct {
    frame_us: u64 = 0,
    layout_us: u64 = 0,
    allocations_per_frame: u64 = 0,
    wakeups: u64 = 0,

    pub fn get(sample: Sample, metric: Metric) u64 {
        return switch (metric) {
            inline else => |tag| @field(sample, @tagName(tag)),
        };
    }
};

/// The hard limit of each metric, and the growth over a stored baseline that still passes.
pub const Budget = struct {
    max: Sample,
    regression_percent_max: u32 = 20,

    /// The smaller of the hard limit and the baseline plus `regression_percent_max`.
    pub fn limit(budget: Budget, baseline: ?Sample, metric: Metric) u64 {
        const hard = budget.max.get(metric);
        const base = baseline orelse return hard;
        const grown = @divFloor(base.get(metric) * (100 + budget.regression_percent_max), 100);
        return @min(hard, grown);
    }
};

pub const Regression = struct {
    metric: Metric,
    measured: u64,
    limit: u64,
    baseline: ?u64,

    pub fn format(regression: Regression, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("perf regression: {t} = {d}, limit {d}", .{
            regression.metric,
            regression.measured,
            regression.limit,
        });
        if (regression.baseline) |baseline| try w.print(" (baseline {d})", .{baseline});
    }
};

pub const Diagnostics = struct { regression: ?Regression = null };

/// Fails with `error.PerfRegression` on the first metric above its limit and prints it.
pub fn expect_within(
    sample: Sample,
    budget: Budget,
    baseline: ?Sample,
    diagnostics: ?*Diagnostics,
) error{PerfRegression}!void {
    for (std.enums.values(Metric)) |metric| {
        const limit = budget.limit(baseline, metric);
        const measured = sample.get(metric);
        if (measured <= limit) continue;
        const regression: Regression = .{
            .metric = metric,
            .measured = measured,
            .limit = limit,
            .baseline = if (baseline) |base| base.get(metric) else null,
        };
        // A caller with no diagnostics gets the line on stderr, like `std.testing.expect*`.
        if (diagnostics) |out| {
            out.regression = regression;
        } else {
            std.debug.print("{f}\n", .{regression});
        }
        return error.PerfRegression;
    }
}

/// An allocator that counts the allocations (new blocks, grows and remaps) of its child.
pub const CountingAllocator = struct {
    child: Allocator,
    allocations: u64 = 0,

    pub fn allocator(counting: *CountingAllocator) Allocator {
        return .{ .ptr = counting, .vtable = &vtable };
    }

    const vtable: Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const counting: *CountingAllocator = @ptrCast(@alignCast(context));
        counting.allocations += 1;
        return counting.child.rawAlloc(len, alignment, ra);
    }

    fn resize(
        context: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        ra: usize,
    ) bool {
        const counting: *CountingAllocator = @ptrCast(@alignCast(context));
        if (new_len > memory.len) counting.allocations += 1;
        return counting.child.rawResize(memory, alignment, new_len, ra);
    }

    fn remap(
        context: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        ra: usize,
    ) ?[*]u8 {
        const counting: *CountingAllocator = @ptrCast(@alignCast(context));
        if (new_len > memory.len) counting.allocations += 1;
        return counting.child.rawRemap(memory, alignment, new_len, ra);
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const counting: *CountingAllocator = @ptrCast(@alignCast(context));
        counting.child.rawFree(memory, alignment, ra);
    }
};

/// Microseconds since `start`, on the awake clock.
pub fn elapsed_us(io: std.Io, start: std.Io.Timestamp) u64 {
    const us = start.untilNow(io, .awake).toMicroseconds();
    return @intCast(@max(us, 0));
}

/// Draws one unmeasured frame and then `frames` steady frames of a settled app, and measures
/// `frame_us` (mean), `allocations_per_frame` (mean rounded up, from the counter the harness
/// allocates through) and the `wakeups` the frames asked for. `layout_us` is left to
/// `measure_layout`.
pub fn measure_frames(
    comptime App: type,
    h: *harness.TestHarness(App),
    app: *App,
    io: std.Io,
    counter: *const CountingAllocator,
    frames: u32,
) harness.TestHarness(App).Error!Sample {
    std.debug.assert(frames > 0);
    _ = try h.settle(app);
    // One frame that is not measured: the first frame after the settle sizes the frame buffers.
    _ = try h.frame(app);
    const allocations_before = counter.allocations;
    const wakeups_before = h.stats.wakeups;
    const start: std.Io.Timestamp = .now(io, .awake);
    for (0..frames) |_| _ = try h.frame(app);
    const total_us = elapsed_us(io, start);
    return .{
        .frame_us = @divFloor(total_us, frames),
        // Round up: one allocation in `frames` frames must not pass a budget of zero.
        .allocations_per_frame = std.math.divCeil(
            u64,
            counter.allocations - allocations_before,
            frames,
        ) catch unreachable,
        .wakeups = h.stats.wakeups - wakeups_before,
    };
}

/// Solves `root` `passes` times and returns the mean `layout_us`.
pub fn measure_layout(
    io: std.Io,
    store: *levi.LayoutStore,
    root: levi.SlotId,
    size: [2]f32,
    env: levi.LayoutEnv,
    passes: u32,
) levi.StoreError!Sample {
    std.debug.assert(passes > 0);
    const start: std.Io.Timestamp = .now(io, .awake);
    for (0..passes) |_| _ = try store.solve(root, size[0], size[1], env, null);
    return .{ .layout_us = @divFloor(elapsed_us(io, start), passes) };
}

const Ui = ds.With(ds.DefaultDesignSystem);

test "titan perf: expect_within names the metric over its limit" {
    const budget: Budget = .{ .max = .{
        .frame_us = 1000,
        .layout_us = 500,
        .allocations_per_frame = 0,
        .wakeups = 0,
    } };
    try expect_within(.{ .frame_us = 900, .layout_us = 100 }, budget, null, null);
    const baseline: Sample = .{ .frame_us = 500, .layout_us = 100 };
    var diagnostics: Diagnostics = .{};
    try std.testing.expectError(
        error.PerfRegression,
        expect_within(.{ .frame_us = 601, .layout_us = 100 }, budget, baseline, &diagnostics),
    );
    const regression = diagnostics.regression.?;
    try std.testing.expectEqual(Metric.frame_us, regression.metric);
    try std.testing.expectEqual(600, regression.limit);
    var buffer: [128]u8 = undefined;
    const text = try std.mem.print(&buffer, "{f}", .{regression});
    const expected = "perf regression: frame_us = 601, limit 600 (baseline 500)";
    try std.testing.expectEqualStrings(expected, text);
    try std.testing.expectError(
        error.PerfRegression,
        expect_within(.{ .allocations_per_frame = 1 }, budget, null, &diagnostics),
    );
    try std.testing.expectEqual(Metric.allocations_per_frame, diagnostics.regression.?.metric);
}

test "titan perf: a settled button story draws steady frames with no allocation or wakeup" {
    var counter: CountingAllocator = .{ .child = std.testing.allocator };
    const gpa = counter.allocator();
    var runtime: core.Runtime = try .init(gpa, .{});
    defer runtime.deinit(gpa);
    const theme = try Ui.Theme.compile(&.{}, .{});
    var button_story: story.ButtonStory(Ui) = .{ .runtime = &runtime, .theme = &theme };
    var h: harness.TestHarness(story.ButtonStory(Ui)) = try .init(gpa, .{});
    defer h.deinit();
    const sample = try measure_frames(
        story.ButtonStory(Ui),
        &h,
        &button_story,
        std.testing.io,
        &counter,
        8,
    );
    try expect_within(sample, .{ .max = .{
        .frame_us = std.time.us_per_s,
        .allocations_per_frame = 0,
        .wakeups = 0,
    } }, null, null);
}

// The speed targets of docs/design/titan-testing.md: a pure layout pass under 1 s, one
// component test under 10 ms and the Titan component suite under 10 s.
test "titan perf: speed targets for layout, one component and the component suite" {
    const io = std.testing.io;
    // The times are of the UI code, not of the leak-checking test allocator.
    const gpa = std.heap.smp_allocator;

    var store: levi.LayoutStore = try .init(gpa, .{});
    defer store.deinit(gpa);
    const env: levi.LayoutEnv = .{ .scale_factor = 1.0, .rem_px = 16.0 };
    store.begin_frame(env, 1);
    var children: [64]levi.SlotId = undefined;
    for (&children, 0..) |*child, index| {
        const style = levi.Style.flex_row().size_px(40, 20);
        child.* = try store.acquire_leaf(@intCast(index + 10), style, .{});
    }
    const root = try store.acquire_node(1, levi.Style.flex_row().size_px(800, 600), &children);
    const layout = try measure_layout(io, &store, root, .{ 800, 600 }, env, 100);
    store.end_frame();

    // One button case: the fastest of three runs, as the first one also pays the cold caches
    // of the process. The theme is the shared fixture of a component test file.
    const Case = story.ButtonCaseStory(Ui);
    const cases_all = comptime story.matrix(Ui.DesignSpec.ButtonVariant, &story.story_states);
    const dark_theme = try Ui.Theme.compile(&.{}, .{});
    var component_us: u64 = std.math.maxInt(u64);
    for (0..3) |_| {
        const component_start: std.Io.Timestamp = .now(io, .awake);
        defer component_us = @min(component_us, elapsed_us(io, component_start));
        var runtime: core.Runtime = try .init(gpa, .{});
        defer runtime.deinit(gpa);
        var case_story: Case = .{ .runtime = &runtime, .theme = &dark_theme, .case = cases_all[0] };
        var h: harness.TestHarness(Case) = try .init(gpa, .{});
        defer h.deinit();
        _ = try h.settle(&case_story);
    }

    const suite_start: std.Io.Timestamp = .now(io, .awake);
    var cases: u32 = 0;
    for ([_]tokens.ThemeMode{ .dark, .light }) |mode| {
        var runtime: core.Runtime = try .init(gpa, .{});
        defer runtime.deinit(gpa);
        const theme = try Ui.Theme.compile(&.{}, .{ .mode = mode });
        for (cases_all) |case| {
            var case_story: Case = .{ .runtime = &runtime, .theme = &theme, .case = case };
            var h: harness.TestHarness(Case) = try .init(gpa, .{});
            defer h.deinit();
            _ = try h.settle(&case_story);
            cases += 1;
        }
        var overlay: story.OverlayStory(Ui) = .{ .runtime = &runtime, .theme = &theme };
        var overlay_h: harness.TestHarness(story.OverlayStory(Ui)) = try .init(gpa, .{});
        defer overlay_h.deinit();
        _ = try overlay_h.settle(&overlay);
        var shell: story.ShellStory(Ui) = try .init(&runtime, &theme);
        var shell_h: harness.TestHarness(story.ShellStory(Ui)) = try .init(gpa, .{});
        defer shell_h.deinit();
        _ = try shell_h.settle(&shell);
        cases += 2;
    }
    const suite_us = elapsed_us(io, suite_start);

    std.debug.print(
        "titan speed targets: layout pass {d} us (< 1 s), one component {d} us (< 10 ms), " ++
            "suite of {d} stories {d} us (< 10 s)\n",
        .{ layout.layout_us, component_us, cases, suite_us },
    );
    try std.testing.expect(layout.layout_us < std.time.us_per_s);
    try std.testing.expect(component_us < 10 * std.time.us_per_ms);
    try std.testing.expect(suite_us < 10 * std.time.us_per_s);
}
