//! Stories: the comptime matrix of variant x size x state of a control, a story frame that
//! draws one control per variant and size, and the token dump of a theme.

const std = @import("std");
const ymui = @import("ymui");
const tokens = @import("../tokens/tokens.zig");
const loader = @import("../tokens/loader.zig");
const recipe = @import("../recipe.zig");
const ds = @import("../ds.zig");
const core = @import("../core.zig");
const parts = @import("../parts.zig");
const harness = @import("harness.zig");
const animation = @import("animation.zig");
const diagnostics = @import("diagnostics.zig");
const base = @import("../base/root.zig");

pub fn StoryCase(comptime Variant: type) type {
    return struct {
        variant: Variant,
        size: tokens.ControlSize,
        state: recipe.InteractionState,
    };
}

/// The states each story shows: rest, then one interaction axis each.
pub const story_states = [_]recipe.InteractionState{
    .{},
    .{ .hovered = true },
    .{ .active = true },
    .{ .focus_visible = true },
    .{ .selected = true },
    .{ .disabled = true },
    .{ .loading = true },
};

fn case_count(comptime Variant: type, comptime states: []const recipe.InteractionState) usize {
    return std.enums.values(Variant).len * std.enums.values(tokens.ControlSize).len * states.len;
}

/// Every variant x size x state case, made at compile time.
pub fn matrix(
    comptime Variant: type,
    comptime states: []const recipe.InteractionState,
) [case_count(Variant, states)]StoryCase(Variant) {
    comptime {
        var out: [case_count(Variant, states)]StoryCase(Variant) = undefined;
        var n: usize = 0;
        for (std.enums.values(Variant)) |variant| {
            for (std.enums.values(tokens.ControlSize)) |size| {
                for (states) |state| {
                    out[n] = .{ .variant = variant, .size = size, .state = state };
                    n += 1;
                }
            }
        }
        return out;
    }
}

/// A frame with one button per variant and size of the design system of `Ds`.
pub fn ButtonStory(comptime Ds: type) type {
    return struct {
        runtime: *core.Runtime,
        theme: *const Ds.Theme,
        metrics: recipe.RecipeMetrics = .{},

        const Story = @This();

        pub fn run(story: *Story, ctx: *ymui.Context) parts.Error!void {
            var frame = story.runtime.begin_frame(ctx, null);
            var cx = Ds.context(&frame, story.theme);
            var n: u64 = 0;
            for (std.enums.values(Ds.DesignSpec.ButtonVariant)) |variant| {
                for (std.enums.values(tokens.ControlSize)) |size| {
                    _ = try Ds.Button.show(&cx, @src(), .{
                        .label = @tagName(variant),
                        .key = .{ .number = n },
                        .variant = variant,
                        .size = size,
                    });
                    n += 1;
                }
            }
            story.metrics = story.runtime.end_frame();
        }
    };
}

const Ui = ds.With(ds.DefaultDesignSystem);

test "titan: story matrix covers every button variant, size and state" {
    const cases = comptime matrix(Ui.DesignSpec.ButtonVariant, &story_states);
    try std.testing.expectEqual(5 * 4 * 7, cases.len);
    const theme = try Ui.Theme.compile(&.{}, .{});
    var differs: u32 = 0;
    for (cases) |case| {
        const rest = theme.button.resolve(
            &theme.recipes.button,
            &theme.core,
            &theme.extra_colors,
            case.variant,
            case.size,
            .{},
            .root,
            null,
        );
        const style = theme.button.resolve(
            &theme.recipes.button,
            &theme.core,
            &theme.extra_colors,
            case.variant,
            case.size,
            case.state,
            .root,
            null,
        );
        if (case.state.disabled) try std.testing.expectEqual(0.5, style.opacity);
        try std.testing.expectEqual(
            theme.core.component.control_height.get(case.size),
            style.height.px,
        );
        const same = std.meta.eql(rest, style);
        // The root keeps its rest look only where the recipe gives the state no root change:
        // a link has no fill, a danger press keeps the danger fill, and a primary border is
        // already the selected accent border.
        const same_by_design = case.state.bits() != 0 and switch (case.variant) {
            .link => case.state.hovered or case.state.active,
            .danger => case.state.active,
            .primary => case.state.selected,
            .secondary, .subtle => false,
        };
        try std.testing.expectEqual(same_by_design or case.state.bits() == 0, same);
        if (!same) differs += 1;
    }
    try std.testing.expectEqual(5 * 4 * 6 - 4 * 4, differs);
}

test "titan: story frame draws every button with provenance" {
    var runtime: core.Runtime = try .init(std.testing.allocator, .{});
    defer runtime.deinit(std.testing.allocator);
    const theme = try Ui.Theme.compile(&.{}, .{});
    var story: ButtonStory(Ui) = .{ .runtime = &runtime, .theme = &theme };
    var h: harness.TestHarness(ButtonStory(Ui)) = try .init(std.testing.allocator, .{});
    defer h.deinit();
    _ = try h.settle(&story);
    try std.testing.expectEqual(4, h.snapshot.count(.by_role(.button, "primary")));
    try std.testing.expectEqual(4, h.snapshot.count(.by_role(.button, "link")));
    // One root and one label record per button.
    try std.testing.expectEqual(5 * 4 * 2, runtime.inspector.len);
    const first = runtime.inspector.items()[0];
    try std.testing.expectEqualStrings("button", first.component);
    try std.testing.expectEqualStrings("primary", first.variant);
    try std.testing.expectEqualStrings("accent_bg", first.fill_token);
    try std.testing.expect(story.metrics.lookups >= 5 * 4 * 4);
}

test "titan: story token dump lists the semantic colors" {
    const theme = try tokens.CompiledTheme.compile(&.{}, .{ .mode = .light });
    var buffer: [16384]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try loader.dump_tokens(&writer, &theme);
    const dump = writer.buffered();
    inline for (@typeInfo(tokens.ColorRole).@"enum".field_names) |name| {
        try std.testing.expect(std.mem.find(u8, dump, "color." ++ name ++ " ") != null);
    }
}

test "titan: story runtime theme file changes the drawn accent" {
    const gpa = std.testing.allocator;
    var runtime: core.Runtime = try .init(gpa, .{});
    defer runtime.deinit(gpa);
    var registry: Ui.ThemeRegistry = try .init(gpa);
    defer registry.deinit(gpa);
    var source: Ui.ThemeSource = .{};
    var metrics: recipe.RecipeMetrics = .{};
    registry.begin_frame();
    const before = try registry.acquire(
        &source,
        .{ .source_id = 1, .source_version = 0, .env = .{} },
        &metrics,
    );
    var story: ButtonStory(Ui) = .{ .runtime = &runtime, .theme = registry.get(before) };
    var h: harness.TestHarness(ButtonStory(Ui)) = try .init(gpa, .{});
    defer h.deinit();
    _ = try h.settle(&story);
    const default_fill = runtime.inspector.items()[0].fill;
    try std.testing.expect(!tokens.rgba_eql(tokens.rgb(0xff8800), default_fill));

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var diag: loader.Diagnostics = .{};
    const json =
        \\{"colors": {"dark": {"accent_bg": "#ff8800"}}}
    ;
    try loader.load_core(arena_state.allocator(), .json, json, &source.core, &diag);
    registry.begin_frame();
    const after = try registry.acquire(
        &source,
        .{ .source_id = 1, .source_version = 1, .env = .{} },
        &metrics,
    );
    story.theme = registry.get(after);
    _ = try h.frame(&story);
    const record = runtime.inspector.items()[0];
    try std.testing.expectEqualStrings("accent_bg", record.fill_token);
    try std.testing.expect(tokens.rgba_eql(tokens.rgb(0xff8800), record.fill));
    try std.testing.expectEqual(2, metrics.theme_compiles);
}
const FRAME_MS: u32 = 16;
const SAMPLE_COUNT_MAX = 64;

/// The samples of `count` frames of `FRAME_MS`, with the first sample at t = 0.
const Samples = struct {
    buffer: [SAMPLE_COUNT_MAX]animation.Sample = undefined,
    len: u32 = 0,

    fn add(samples: *Samples, value: f32) void {
        std.debug.assert(samples.len < SAMPLE_COUNT_MAX);
        samples.buffer[samples.len] = .{ .t_ms = samples.len * FRAME_MS, .value = value };
        samples.len += 1;
    }

    fn trace(samples: *const Samples) animation.Trace {
        return .{ .samples = samples.buffer[0..samples.len] };
    }
};

test "titan: story motion easing curves end on time with no overshoot" {
    var d: diagnostics.Diagnostics = .{};
    for (std.enums.values(base.motion.Easing)) |easing| {
        var samples: Samples = .{};
        for (0..17) |i| samples.add(easing.evaluate(@as(f32, @floatFromInt(i)) / 16));
        const trace = samples.trace();
        try animation.expect_end(trace, 1, 0.0001, &d);
        try animation.expect_duration(trace, 16 * FRAME_MS, FRAME_MS, 0.001, &d);
        switch (easing) {
            .spring_like => try std.testing.expectError(
                error.AnimationMismatch,
                animation.expect_no_overshoot(trace, 0, 1, 0.001, &d),
            ),
            else => try animation.expect_no_overshoot(trace, 0, 1, 0.000001, &d),
        }
    }
}

test "titan: story motion spring settles, and snaps with reduce motion" {
    var d: diagnostics.Diagnostics = .{};
    const dt_s = @as(f32, @floatFromInt(FRAME_MS)) / 1000;
    var spring: base.motion.SpringState = .at(0, .stiff);
    spring.retarget(1, .full);
    var samples: Samples = .{};
    samples.add(spring.value);
    while (!spring.is_settled()) samples.add(spring.step(dt_s, .full));
    // Settled: the next frames hold the value, so no frame is needed.
    for (0..3) |_| samples.add(spring.step(dt_s, .full));
    try animation.expect_end(samples.trace(), 1, 0, &d);
    try animation.expect_no_overshoot(samples.trace(), 0, 1, 0.000001, &d);

    var reduced: base.motion.SpringState = .at(0, .bouncy);
    reduced.retarget(1, .reduced);
    var few: Samples = .{};
    for (0..4) |_| few.add(reduced.step(dt_s, .reduced));
    try animation.expect_reduced_motion(few.trace(), 1, 0, &d);
}

test "titan: story motion presence fades in and out, and at once with reduce motion" {
    var d: diagnostics.Diagnostics = .{};
    var presence: base.motion.Presence = .{ .enter_ms = 8 * FRAME_MS, .exit_ms = 4 * FRAME_MS };
    presence.show(.full);
    var enter: Samples = .{};
    enter.add(presence.value());
    while (presence.step(FRAME_MS, .full)) enter.add(presence.value());
    enter.add(presence.value());
    try animation.expect_end(enter.trace(), 1, 0, &d);
    try animation.expect_no_overshoot(enter.trace(), 0, 1, 0, &d);
    try animation.expect_duration(enter.trace(), 8 * FRAME_MS, 0, 0, &d);
    try std.testing.expect(!presence.step(FRAME_MS, .full));

    presence.hide(.full);
    var exit: Samples = .{};
    exit.add(presence.value());
    while (presence.step(FRAME_MS, .full)) exit.add(presence.value());
    exit.add(presence.value());
    try animation.expect_end(exit.trace(), 0, 0, &d);
    try animation.expect_no_overshoot(exit.trace(), 1, 0, 0, &d);
    try std.testing.expect(!presence.is_mounted());

    presence.show(.reduced);
    var few: Samples = .{};
    for (0..3) |_| {
        few.add(presence.value());
        _ = presence.step(FRAME_MS, .reduced);
    }
    try animation.expect_reduced_motion(few.trace(), 1, 0, &d);
}

test "titan: story kinetic overscroll springs back, and clamps with reduce motion" {
    var d: diagnostics.Diagnostics = .{};
    const dt_s = @as(f32, @floatFromInt(FRAME_MS)) / 1000;
    var scroll: base.overscroll.KineticScroll = .{};
    scroll.set_bounds(.{ .y = 200 }, .{ .y = 1000 });
    scroll.scroll_by(.{ .y = -200 }, .precise, .full);
    const pulled = scroll.visual_offset().y;
    try std.testing.expect(pulled < 0);
    scroll.release(.{}, .full);
    var samples: Samples = .{};
    samples.add(scroll.visual_offset().y);
    while (scroll.step(dt_s, .full)) samples.add(scroll.visual_offset().y);
    samples.add(scroll.visual_offset().y);
    try animation.expect_end(samples.trace(), 0, 0, &d);
    try animation.expect_no_overshoot(samples.trace(), pulled, 0, 0, &d);

    var reduced: base.overscroll.KineticScroll = .{};
    reduced.set_bounds(.{ .y = 200 }, .{ .y = 1000 });
    reduced.scroll_by(.{ .y = -200 }, .precise, .reduced);
    reduced.release(.{}, .reduced);
    var few: Samples = .{};
    for (0..3) |_| {
        few.add(reduced.visual_offset().y);
        _ = reduced.step(dt_s, .reduced);
    }
    try animation.expect_reduced_motion(few.trace(), 0, 0, &d);
}

test "titan: story motion and kinetic scroll allocate nothing over 500 steps" {
    var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = 0 });
    const gpa = failing.allocator();
    _ = gpa;
    const dt_s = @as(f32, @floatFromInt(FRAME_MS)) / 1000;
    var spring: base.motion.SpringState = .at(0, .bouncy);
    var presence: base.motion.Presence = .{};
    var scroll: base.overscroll.KineticScroll = .{};
    var motion_state: base.reduce_motion.ReduceMotionState = .{};
    scroll.set_bounds(.{ .x = 300, .y = 200 }, .{ .x = 900, .y = 1000 });
    var frames_active: u32 = 0;
    for (0..500) |i| {
        if (i % 100 == 50) _ = motion_state.set_system(.reduced);
        if (i % 100 == 75) _ = motion_state.set_system(.full);
        const policy = motion_state.effective();
        if (i % 40 == 0) {
            spring.retarget(@floatFromInt(i % 7), policy);
            if (presence.is_mounted()) presence.hide(policy) else presence.show(policy);
            scroll.scroll_by(.{ .x = -30, .y = 40 }, .precise, policy);
            scroll.release(.{ .x = -900, .y = 2500 }, policy);
        }
        _ = spring.step(dt_s, policy);
        _ = presence.step(FRAME_MS, policy);
        if (scroll.step(dt_s, policy)) frames_active += 1;
    }
    try std.testing.expect(frames_active > 0);
    try std.testing.expectEqual(0, failing.allocations);
    try std.testing.expect(!failing.has_induced_failure);
}
