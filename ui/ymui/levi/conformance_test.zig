//! Hand-authored CSS conformance suite for Levi (docs/design/levi.md §6.2).
//! Written directly from CSS Box, Flexbox Level 1, Positioning, Sizing, and Box Alignment specs.
//! Includes deep-tree (200 levels) iterative proof, FailingAllocator 0-alloc/frame proof,
//! cache equivalence proof, and pure-layout throughput sanity check.
//! Pure L2: imports only `std` and Levi modules.

const std = @import("std");
const levi = @import("root.zig");

const Style = levi.Style;
const LayoutStore = levi.LayoutStore;
const LayoutEnv = levi.LayoutEnv;
const BoxRect = levi.BoxRect;
const SlotId = levi.SlotId;
const MeasureKey = levi.MeasureKey;
const MeasureRequest = levi.MeasureRequest;
const MeasureResult = levi.MeasureResult;
const MeasureCtx = levi.MeasureCtx;

fn compact_config() levi.StoreConfig {
    return .{
        .slot_capacity = 512,
        .children_capacity = 1024,
        .box_cold_capacity = 256,
        .grid_cold_capacity = 16,
        .overflow_sizes_capacity = 128,
        .cache_overflow_capacity = 256,
        .measure_cache_capacity = 256,
        .work_stack_cap = 256,
        .round_stack_cap = 512,
        .flex_items_cap = 512,
        .flex_lines_cap = 256,
        .oof_queue_cap = 64,
    };
}

fn expect_box(actual: BoxRect, x: f32, y: f32, w: f32, h: f32) !void {
    try std.testing.expectApproxEqAbs(x, actual.x, 1e-3);
    try std.testing.expectApproxEqAbs(y, actual.y, 1e-3);
    try std.testing.expectApproxEqAbs(w, actual.width, 1e-3);
    try std.testing.expectApproxEqAbs(h, actual.height, 1e-3);
}

// --- Declarative hand-authored CSS conformance cases (§6.2) ---

test "levi conformance: flex_basic_row (Flexbox §9)" {
    const gpa = std.testing.allocator;
    var s = try LayoutStore.init(gpa, compact_config());
    defer s.deinit(gpa);

    const env: LayoutEnv = .{ .scale_factor = 1.0, .rem_px = 16.0 };
    s.begin_frame(env, 1);
    const c0 = try s.acquire_leaf(10, Style.flex_row().size_px(50, 20).shrink(0), .{});
    const c1 = try s.acquire_leaf(11, Style.flex_row().size_px(50, 20).shrink(0), .{});
    const root = try s.acquire_node(
        1,
        Style.flex_row().size_px(300, 100).p(.{ .px = 10 }).gap(.{ .px = 8 }).items(.flex_start),
        &.{ c0, c1 },
    );
    _ = try s.solve(root, 300, 100, env, null);
    s.end_frame();

    try expect_box(s.box(root), 0, 0, 300, 100);
    try expect_box(s.box(c0), 10, 10, 50, 20);
    try expect_box(s.box(c1), 68, 10, 50, 20);
}

test "levi conformance: flex_weighted_grow (Flexbox §9.7)" {
    const gpa = std.testing.allocator;
    var s = try LayoutStore.init(gpa, compact_config());
    defer s.deinit(gpa);

    const env: LayoutEnv = .{ .scale_factor = 1.0, .rem_px = 16.0 };
    s.begin_frame(env, 1);
    const c0 = try s.acquire_leaf(10, Style.flex_row().grow(1).basis(.{ .px = 0 }), .{});
    const c1 = try s.acquire_leaf(11, Style.flex_row().grow(2).basis(.{ .px = 0 }), .{});
    const c2 = try s.acquire_leaf(12, Style.flex_row().w_px(50).shrink(0), .{});
    const root = try s.acquire_node(
        1,
        Style.flex_row().size_px(300, 40).gap(.{ .px = 10 }),
        &.{ c0, c1, c2 },
    );
    _ = try s.solve(root, 300, 40, env, null);
    s.end_frame();

    try expect_box(s.box(c0), 0, 0, 77, 40);
    try expect_box(s.box(c1), 87, 0, 153, 40);
    try expect_box(s.box(c2), 250, 0, 50, 40);
}

test "levi conformance: flex_weighted_shrink_freeze (Flexbox §9.7)" {
    const gpa = std.testing.allocator;
    var s = try LayoutStore.init(gpa, compact_config());
    defer s.deinit(gpa);

    const env: LayoutEnv = .{};
    s.begin_frame(env, 1);
    const c0 = try s.acquire_leaf(
        10,
        Style.flex_row().basis(.{ .px = 150 }).shrink(1).min_w(.{ .px = 120 }),
        .{},
    );
    const c1 = try s.acquire_leaf(
        11,
        Style.flex_row().basis(.{ .px = 150 }).shrink(1),
        .{},
    );
    const root = try s.acquire_node(1, Style.flex_row().size_px(200, 40), &.{ c0, c1 });
    _ = try s.solve(root, 200, 40, env, null);
    s.end_frame();

    try expect_box(s.box(c0), 0, 0, 120, 40);
    try expect_box(s.box(c1), 120, 0, 80, 40);
}

test "levi conformance: flex_basis_percent (Flexbox §9.2)" {
    const gpa = std.testing.allocator;
    var s = try LayoutStore.init(gpa, compact_config());
    defer s.deinit(gpa);

    const env: LayoutEnv = .{};
    s.begin_frame(env, 1);
    const c0 = try s.acquire_leaf(10, Style.flex_row().basis(.{ .percent = 0.25 }), .{});
    const c1 = try s.acquire_leaf(11, Style.flex_row().basis(.{ .percent = 0.50 }), .{});
    const root = try s.acquire_node(1, Style.flex_row().size_px(400, 40), &.{ c0, c1 });
    _ = try s.solve(root, 400, 40, env, null);
    s.end_frame();

    try expect_box(s.box(c0), 0, 0, 100, 40);
    try expect_box(s.box(c1), 100, 0, 200, 40);
}

test "levi conformance: flex_wrap_align_content (Flexbox §9.3, §9.6)" {
    const gpa = std.testing.allocator;
    var s = try LayoutStore.init(gpa, compact_config());
    defer s.deinit(gpa);

    const env: LayoutEnv = .{};
    s.begin_frame(env, 1);
    const item_s = Style.flex_row().size_px(45, 20).shrink(0);
    const c0 = try s.acquire_leaf(10, item_s, .{});
    const c1 = try s.acquire_leaf(11, item_s, .{});
    const c2 = try s.acquire_leaf(12, item_s, .{});
    const root = try s.acquire_node(
        1,
        Style.flex_row()
            .size_px(100, 100)
            .wrap(.wrap)
            .content(.space_between)
            .gap_xy(.{ .px = 10 }, .zero),
        &.{ c0, c1, c2 },
    );
    _ = try s.solve(root, 100, 100, env, null);
    s.end_frame();

    try expect_box(s.box(c0), 0, 0, 45, 20);
    try expect_box(s.box(c1), 55, 0, 45, 20);
    try expect_box(s.box(c2), 0, 80, 45, 20);
}

test "levi conformance: flex_justify space_between, space_around, space_evenly (Box Align §5.2)" {
    const gpa = std.testing.allocator;
    var s = try LayoutStore.init(gpa, compact_config());
    defer s.deinit(gpa);

    const env: LayoutEnv = .{};

    // space_between: 200x30, 3 x 40x30 -> x = 0, 80, 160
    s.begin_frame(env, 1);
    const b0 = try s.acquire_leaf(10, Style.flex_row().size_px(40, 30), .{});
    const b1 = try s.acquire_leaf(11, Style.flex_row().size_px(40, 30), .{});
    const b2 = try s.acquire_leaf(12, Style.flex_row().size_px(40, 30), .{});
    const rb = try s.acquire_node(
        1,
        Style.flex_row().size_px(200, 30).justify(.space_between),
        &.{ b0, b1, b2 },
    );
    _ = try s.solve(rb, 200, 30, env, null);
    s.end_frame();
    try expect_box(s.box(b0), 0, 0, 40, 30);
    try expect_box(s.box(b1), 80, 0, 40, 30);
    try expect_box(s.box(b2), 160, 0, 40, 30);

    // space_around: 200x30, 2 x 40x30 -> free 120, half-unit 30 -> x = 30, 130
    s.begin_frame(env, 1);
    const a0 = try s.acquire_leaf(20, Style.flex_row().size_px(40, 30), .{});
    const a1 = try s.acquire_leaf(21, Style.flex_row().size_px(40, 30), .{});
    const ra = try s.acquire_node(
        2,
        Style.flex_row().size_px(200, 30).justify(.space_around),
        &.{ a0, a1 },
    );
    _ = try s.solve(ra, 200, 30, env, null);
    s.end_frame();
    try expect_box(s.box(a0), 30, 0, 40, 30);
    try expect_box(s.box(a1), 130, 0, 40, 30);

    // space_evenly: 200x30, 2 x 40x30 -> free 120, 3 gaps of 40 -> x = 40, 120
    s.begin_frame(env, 1);
    const e0 = try s.acquire_leaf(30, Style.flex_row().size_px(40, 30), .{});
    const e1 = try s.acquire_leaf(31, Style.flex_row().size_px(40, 30), .{});
    const re = try s.acquire_node(
        3,
        Style.flex_row().size_px(200, 30).justify(.space_evenly),
        &.{ e0, e1 },
    );
    _ = try s.solve(re, 200, 30, env, null);
    s.end_frame();
    try expect_box(s.box(e0), 40, 0, 40, 30);
    try expect_box(s.box(e1), 120, 0, 40, 30);
}

test "levi conformance: flex_align_self_stretch (Flexbox §9.4)" {
    const gpa = std.testing.allocator;
    var s = try LayoutStore.init(gpa, compact_config());
    defer s.deinit(gpa);

    const env: LayoutEnv = .{};
    s.begin_frame(env, 1);
    const c0 = try s.acquire_leaf(10, Style.flex_row().w_px(50).self(.stretch), .{});
    const c1 = try s.acquire_leaf(11, Style.flex_row().size_px(50, 20).self(.flex_end), .{});
    const root = try s.acquire_node(
        1,
        Style.flex_row().size_px(200, 80).items(.flex_start),
        &.{ c0, c1 },
    );
    _ = try s.solve(root, 200, 80, env, null);
    s.end_frame();

    try expect_box(s.box(c0), 0, 0, 50, 80);
    try expect_box(s.box(c1), 50, 60, 50, 20);
}

const BaselineProbe = struct {
    fn measure(_: *anyopaque, req: MeasureRequest) MeasureResult {
        return switch (req.key.id) {
            10 => .{
                .width = 40,
                .height = 20,
                .min_content_width = 40,
                .max_content_width = 40,
                .first_baseline = 16,
            },
            11 => .{
                .width = 40,
                .height = 36,
                .min_content_width = 40,
                .max_content_width = 40,
                .first_baseline = 28,
            },
            12 => .{
                .width = 40,
                .height = 20,
                .min_content_width = 40,
                .max_content_width = 40,
                .first_baseline = 16,
            },
            else => .{},
        };
    }
};

test "levi conformance: flex_baseline_mixed (Flexbox §9.4)" {
    const gpa = std.testing.allocator;
    var s = try LayoutStore.init(gpa, compact_config());
    defer s.deinit(gpa);

    var dummy: u8 = 0;
    const mctx: MeasureCtx = .{ .ptr = &dummy, .measure_fn = BaselineProbe.measure };
    const env: LayoutEnv = .{};

    s.begin_frame(env, 1);
    const c0 = try s.acquire_leaf(10, Style.flex_row().size_px(40, 20), .{ .id = 10 });
    const c1 = try s.acquire_leaf(11, Style.flex_row().size_px(40, 36), .{ .id = 11 });
    var c2_style = Style.flex_row().size_px(40, 20);
    c2_style.margin.top = .auto;
    const c2 = try s.acquire_leaf(12, c2_style, .{ .id = 12 });
    const root = try s.acquire_node(
        1,
        Style.flex_row().size_px(200, 60).items(.baseline),
        &.{ c0, c1, c2 },
    );
    _ = try s.solve(root, 200, 60, env, mctx);
    s.end_frame();

    try expect_box(s.box(c0), 0, 12, 40, 20);
    try expect_box(s.box(c1), 40, 0, 40, 36);
    try expect_box(s.box(c2), 80, 40, 40, 20);
}

test "levi conformance: flex_margin_auto_center (Flexbox §8.1)" {
    const gpa = std.testing.allocator;
    var s = try LayoutStore.init(gpa, compact_config());
    defer s.deinit(gpa);

    const env: LayoutEnv = .{};
    s.begin_frame(env, 1);
    const c0 = try s.acquire_leaf(10, Style.flex_row().size_px(60, 40).m(.auto), .{});
    const root = try s.acquire_node(1, Style.flex_row().size_px(200, 100), &.{c0});
    _ = try s.solve(root, 200, 100, env, null);
    s.end_frame();

    try expect_box(s.box(c0), 70, 30, 60, 40);
}

test "levi conformance: flex_auto_min_overflow (Flexbox §4.5)" {
    const gpa = std.testing.allocator;
    var s = try LayoutStore.init(gpa, compact_config());
    defer s.deinit(gpa);

    const env: LayoutEnv = .{};
    s.begin_frame(env, 1);
    const wide_child = try s.acquire_leaf(20, Style.flex_row().size_px(300, 40).shrink(0), .{});
    const c0 = try s.acquire_node(
        10,
        Style.flex_row().flex_1().overflow_xy(.scroll, .visible),
        &.{wide_child},
    );
    const c1 = try s.acquire_leaf(11, Style.flex_row().w_px(40).shrink(0), .{});
    const root = try s.acquire_node(1, Style.flex_row().size_px(100, 40), &.{ c0, c1 });
    _ = try s.solve(root, 100, 40, env, null);
    s.end_frame();

    try expect_box(s.box(c0), 0, 0, 60, 40);
    try expect_box(s.box(c1), 60, 0, 40, 40);
    try std.testing.expectApproxEqAbs(@as(f32, 300), s.extra(c0).content_width, 1e-3);
}

test "levi conformance: abs_insets_two_edge (CSS Pos §3)" {
    const gpa = std.testing.allocator;
    var s = try LayoutStore.init(gpa, compact_config());
    defer s.deinit(gpa);

    const env: LayoutEnv = .{};
    s.begin_frame(env, 1);
    const abs_child = try s.acquire_leaf(
        10,
        Style.flex_row().abs().inset_trbl(
            .{ .px = 10 },
            .{ .px = 20 },
            .{ .px = 10 },
            .{ .px = 20 },
        ),
        .{},
    );
    const root = try s.acquire_node(
        1,
        Style.flex_row().rel().size_px(200, 100).p(.{ .px = 10 }),
        &.{abs_child},
    );
    _ = try s.solve(root, 200, 100, env, null);
    s.end_frame();

    try expect_box(s.box(abs_child), 20, 10, 160, 80);
}

test "levi conformance: abs_nearest_positioned skips static wrapper (CSS Pos §3)" {
    const gpa = std.testing.allocator;
    var s = try LayoutStore.init(gpa, compact_config());
    defer s.deinit(gpa);

    const env: LayoutEnv = .{};
    s.begin_frame(env, 1);
    const badge = try s.acquire_leaf(
        30,
        Style.flex_row().abs().size_px(16, 16).inset_trbl(
            .{ .px = 4 },
            .{ .px = 4 },
            .auto,
            .auto,
        ),
        .{},
    );
    const wrapper = try s.acquire_node(
        20,
        Style.block()
            .size_px(180, 60)
            .margin_edges(.trbl(.{ .px = 20 }, .zero, .zero, .{ .px = 10 })),
        &.{badge},
    );
    const card = try s.acquire_node(
        10,
        Style.block()
            .rel()
            .size_px(200, 100)
            .margin_edges(.trbl(.{ .px = 50 }, .zero, .zero, .{ .px = 50 })),
        &.{wrapper},
    );
    const root = try s.acquire_node(1, Style.block().size_px(400, 300), &.{card});
    _ = try s.solve(root, 400, 300, env, null);
    s.end_frame();

    // Note: Levi intentionally omits CSS 2.2 §8.3.1 parent/first-child margin collapse
    // (collapsing adjacent sibling vertical margins only), so `wrapper` sits at y = 50 + 20 = 70.
    try expect_box(s.box(card), 50, 50, 200, 100);
    try expect_box(s.box(wrapper), 60, 70, 180, 60);
    // Relative to card padding box: (180, 4, 16, 16); absolute: (230, 54, 16, 16).
    try expect_box(s.box(badge), 230, 54, 16, 16);
}

test "levi conformance: display_none_excluded (CSS Display §2)" {
    const gpa = std.testing.allocator;
    var s = try LayoutStore.init(gpa, compact_config());
    defer s.deinit(gpa);

    const env: LayoutEnv = .{};
    s.begin_frame(env, 1);
    const c0 = try s.acquire_leaf(10, Style.flex_row().size_px(50, 20), .{});
    const c1 = try s.acquire_leaf(11, Style.hidden().size_px(50, 20), .{});
    const c2 = try s.acquire_leaf(12, Style.flex_row().size_px(50, 20), .{});
    const root = try s.acquire_node(
        1,
        Style.flex_row().size_px(200, 40).gap(.{ .px = 10 }).items(.flex_start),
        &.{ c0, c1, c2 },
    );
    _ = try s.solve(root, 200, 40, env, null);
    s.end_frame();

    try expect_box(s.box(c0), 0, 0, 50, 20);
    try expect_box(s.box(c1), 0, 0, 0, 0);
    try expect_box(s.box(c2), 60, 0, 50, 20);

    // Toggling c1 back to visible reuses the exact same SlotId (state preserved!).
    s.begin_frame(env, 1);
    const c0_b = try s.acquire_leaf(10, Style.flex_row().size_px(50, 20), .{});
    const c1_b = try s.acquire_leaf(11, Style.flex_row().size_px(50, 20), .{});
    const c2_b = try s.acquire_leaf(12, Style.flex_row().size_px(50, 20), .{});
    const root_b = try s.acquire_node(
        1,
        Style.flex_row().size_px(200, 40).gap(.{ .px = 10 }).items(.flex_start),
        &.{ c0_b, c1_b, c2_b },
    );
    _ = try s.solve(root_b, 200, 40, env, null);
    s.end_frame();

    try std.testing.expectEqual(c1, c1_b);
    try expect_box(s.box(c1_b), 60, 0, 50, 20);
    try expect_box(s.box(c2_b), 120, 0, 50, 20);
}

test "levi conformance: block_flow_margin_collapse (CSS 2.2 §8.3.1)" {
    const gpa = std.testing.allocator;
    var s = try LayoutStore.init(gpa, compact_config());
    defer s.deinit(gpa);

    const env: LayoutEnv = .{};
    s.begin_frame(env, 1);
    var c0_s = Style.block().h_px(30);
    c0_s.margin.bottom = .{ .px = 20 };
    var c1_s = Style.block().h_px(30);
    c1_s.margin.top = .{ .px = 12 };
    const c0 = try s.acquire_leaf(10, c0_s, .{});
    const c1 = try s.acquire_leaf(11, c1_s, .{});
    const root = try s.acquire_node(1, Style.block().w_px(200), &.{ c0, c1 });
    _ = try s.solve(root, 400, 400, env, null);
    s.end_frame();

    try expect_box(s.box(c0), 0, 0, 200, 30);
    try expect_box(s.box(c1), 0, 50, 200, 30);
    try expect_box(s.box(root), 0, 0, 200, 80);
}

const HelloWorldProbe = struct {
    fn measure(_: *anyopaque, req: MeasureRequest) MeasureResult {
        // "hello world": hello=40, world=42, space=6 -> min=42, max=88
        const w: f32 = switch (req.avail_width) {
            .min_content => 42,
            .max_content => 88,
            .definite => |aw| if (aw >= 88) 88 else @max(42, aw),
        };
        const lines: f32 = if (w < 88) 2 else 1;
        return .{
            .width = w,
            .height = lines * 20,
            .min_content_width = 42,
            .max_content_width = 88,
            .first_baseline = 15,
        };
    }
};

test "levi conformance: intrinsic_min_max_content (Sizing §4)" {
    const gpa = std.testing.allocator;
    var s = try LayoutStore.init(gpa, compact_config());
    defer s.deinit(gpa);

    var dummy: u8 = 0;
    const mctx: MeasureCtx = .{ .ptr = &dummy, .measure_fn = HelloWorldProbe.measure };
    const env: LayoutEnv = .{};

    // Row w=min_content -> 42
    s.begin_frame(env, 1);
    const t_min = try s.acquire_leaf(10, Style.flex_row(), .{ .id = 100 });
    const r_min = try s.acquire_node(1, Style.flex_row().w(.min_content), &.{t_min});
    _ = try s.solve(r_min, 400, 200, env, mctx);
    s.end_frame();
    try expect_box(s.box(r_min), 0, 0, 42, 40);

    // Row w=max_content -> 88
    s.begin_frame(env, 1);
    const t_max = try s.acquire_leaf(20, Style.flex_row(), .{ .id = 100 });
    const r_max = try s.acquire_node(2, Style.flex_row().w(.max_content), &.{t_max});
    _ = try s.solve(r_max, 400, 200, env, mctx);
    s.end_frame();
    try expect_box(s.box(r_max), 0, 0, 88, 20);
}

test "levi conformance: aspect_ratio_clamped (Sizing §4)" {
    const gpa = std.testing.allocator;
    var s = try LayoutStore.init(gpa, compact_config());
    defer s.deinit(gpa);

    const env: LayoutEnv = .{};
    s.begin_frame(env, 1);
    const root = try s.acquire_leaf(
        1,
        Style.flex_row().w_px(200).aspect(2.0).max_h(.{ .px = 80 }),
        .{},
    );
    _ = try s.solve(root, 400, 400, env, null);
    s.end_frame();

    try expect_box(s.box(root), 0, 0, 200, 80);
}

test "levi conformance: rem_scaling_gui_and_tui (§2.3 #11)" {
    const gpa = std.testing.allocator;
    var s = try LayoutStore.init(gpa, compact_config());
    defer s.deinit(gpa);

    const box_s = Style.flex_row().w_rem(2.0).h_rem(1.0).p(.{ .rem = 0.5 });

    // GUI 1x: rem_px = 16 -> w=32, h=16, pad=8
    const gui_1x: LayoutEnv = .{ .scale_factor = 1.0, .rem_px = 16.0 };
    s.begin_frame(gui_1x, 1);
    const n1 = try s.acquire_leaf(1, box_s, .{});
    _ = try s.solve(n1, 400, 400, gui_1x, null);
    s.end_frame();
    try expect_box(s.box(n1), 0, 0, 32, 16);
    try std.testing.expectEqual(@as(f32, 8), s.box(n1).inset[0]);

    // GUI 1.5x: rem_px = 24 -> w=48, h=24, pad=12
    const gui_15x: LayoutEnv = .{ .scale_factor = 1.5, .rem_px = 24.0 };
    s.begin_frame(gui_15x, 1);
    const n2 = try s.acquire_leaf(1, box_s, .{});
    _ = try s.solve(n2, 400, 400, gui_15x, null);
    s.end_frame();
    try expect_box(s.box(n2), 0, 0, 48, 24);
    try std.testing.expectEqual(@as(f32, 12), s.box(n2).inset[0]);

    // TUI: rem_px = 1, scale = 1 -> w=2, h=1, pad=0 (0.5 snaps to 0 under round_half_toward_zero)
    const tui: LayoutEnv = .{ .scale_factor = 1.0, .rem_px = 1.0 };
    s.begin_frame(tui, 1);
    const n3 = try s.acquire_leaf(1, box_s, .{});
    _ = try s.solve(n3, 80, 24, tui, null);
    s.end_frame();
    try expect_box(s.box(n3), 0, 0, 2, 1);
    try std.testing.expectEqual(@as(f32, 0), s.box(n3).inset[0]);
}

test "levi conformance: dpi_cumulative_edge_snap at 1.0x, 1.5x, 2.0x (§2.3 #12)" {
    const gpa = std.testing.allocator;
    var s = try LayoutStore.init(gpa, compact_config());
    defer s.deinit(gpa);

    // 1.0x: widths (33, 34, 33), zero gap/overlap
    const e1: LayoutEnv = .{ .scale_factor = 1.0, .rem_px = 16.0 };
    s.begin_frame(e1, 1);
    const a0 = try s.acquire_leaf(10, Style.flex_row().flex_1(), .{});
    const a1 = try s.acquire_leaf(11, Style.flex_row().flex_1(), .{});
    const a2 = try s.acquire_leaf(12, Style.flex_row().flex_1(), .{});
    const r1 = try s.acquire_node(1, Style.flex_row().size_px(100, 20), &.{ a0, a1, a2 });
    _ = try s.solve(r1, 100, 20, e1, null);
    s.end_frame();
    try expect_box(s.box(a0), 0, 0, 33, 20);
    try expect_box(s.box(a1), 33, 0, 34, 20);
    try expect_box(s.box(a2), 67, 0, 33, 20);

    // 1.5x: exact device pixels (50, 50, 50) -> logical (33.333, 33.333, 33.333), zero seam
    const e15: LayoutEnv = .{ .scale_factor = 1.5, .rem_px = 16.0 };
    s.begin_frame(e15, 1);
    const b0 = try s.acquire_leaf(10, Style.flex_row().flex_1(), .{});
    const b1 = try s.acquire_leaf(11, Style.flex_row().flex_1(), .{});
    const b2 = try s.acquire_leaf(12, Style.flex_row().flex_1(), .{});
    const r15 = try s.acquire_node(1, Style.flex_row().size_px(100, 20), &.{ b0, b1, b2 });
    _ = try s.solve(r15, 100, 20, e15, null);
    s.end_frame();
    try std.testing.expectApproxEqAbs(@as(f32, 50), s.box(b0).width * 1.5, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 50), s.box(b1).width * 1.5, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 50), s.box(b2).width * 1.5, 1e-4);
    try std.testing.expectApproxEqAbs(s.box(b0).x + s.box(b0).width, s.box(b1).x, 1e-5);
    try std.testing.expectApproxEqAbs(s.box(b1).x + s.box(b1).width, s.box(b2).x, 1e-5);

    // 2.0x: device pixels (67, 66, 67) -> logical (33.5, 33.0, 33.5), zero seam
    const e2: LayoutEnv = .{ .scale_factor = 2.0, .rem_px = 16.0 };
    s.begin_frame(e2, 1);
    const c0 = try s.acquire_leaf(10, Style.flex_row().flex_1(), .{});
    const c1 = try s.acquire_leaf(11, Style.flex_row().flex_1(), .{});
    const c2 = try s.acquire_leaf(12, Style.flex_row().flex_1(), .{});
    const r2 = try s.acquire_node(1, Style.flex_row().size_px(100, 20), &.{ c0, c1, c2 });
    _ = try s.solve(r2, 100, 20, e2, null);
    s.end_frame();
    try expect_box(s.box(c0), 0, 0, 33.5, 20);
    try expect_box(s.box(c1), 33.5, 0, 33.0, 20);
    try expect_box(s.box(c2), 66.5, 0, 33.5, 20);
}

// --- Additional CSS Flexbox, Block, Absolute, Reverse, Order & Cache Proofs ---

test "levi conformance: row_reverse, column_reverse, order, and wrap_reverse" {
    const gpa = std.testing.allocator;
    var s = try LayoutStore.init(gpa, compact_config());
    defer s.deinit(gpa);

    const env: LayoutEnv = .{};
    s.begin_frame(env, 1);
    const c0 = try s.acquire_leaf(10, Style.flex_row().size_px(40, 20).set_order(2), .{});
    const c1 = try s.acquire_leaf(11, Style.flex_row().size_px(60, 20).set_order(1), .{});
    const root = try s.acquire_node(
        1,
        Style.flex_row().dir(.row_reverse).size_px(200, 40).gap(.{ .px = 10 }).items(.flex_start),
        &.{ c0, c1 },
    );
    _ = try s.solve(root, 200, 40, env, null);
    s.end_frame();

    // Order places c1 first (at right edge: x=140), then gap 10, then c0 (x=90).
    try expect_box(s.box(c1), 140, 0, 60, 20);
    try expect_box(s.box(c0), 90, 0, 40, 20);

    // column_reverse
    s.begin_frame(env, 1);
    const v0 = try s.acquire_leaf(20, Style.flex_col().size_px(50, 20), .{});
    const v1 = try s.acquire_leaf(21, Style.flex_col().size_px(50, 30), .{});
    const rcol = try s.acquire_node(
        2,
        Style.flex_col()
            .dir(.column_reverse)
            .size_px(100, 100)
            .gap(.{ .px = 10 })
            .items(.flex_start),
        &.{ v0, v1 },
    );
    _ = try s.solve(rcol, 100, 100, env, null);
    s.end_frame();

    try expect_box(s.box(v0), 0, 80, 50, 20);
    try expect_box(s.box(v1), 0, 40, 50, 30);
}

test "levi conformance: block auto horizontal margins center and negative collapse" {
    const gpa = std.testing.allocator;
    var s = try LayoutStore.init(gpa, compact_config());
    defer s.deinit(gpa);

    const env: LayoutEnv = .{};
    s.begin_frame(env, 1);
    var c0_s = Style.block().size_px(80, 30).margin_x_auto();
    c0_s.margin.bottom = .{ .px = 20 };
    var c1_s = Style.block().size_px(60, 30).margin_x_auto();
    c1_s.margin.top = .{ .px = -5 };
    const c0 = try s.acquire_leaf(10, c0_s, .{});
    const c1 = try s.acquire_leaf(11, c1_s, .{});
    const root = try s.acquire_node(1, Style.block().w_px(200), &.{ c0, c1 });
    _ = try s.solve(root, 400, 400, env, null);
    s.end_frame();

    try expect_box(s.box(c0), 60, 0, 80, 30);
    // Opposite signs collapse by summing: 20 + (-5) = 15 -> y = 30 + 15 = 45.
    try expect_box(s.box(c1), 70, 45, 60, 30);
    try expect_box(s.box(root), 0, 0, 200, 75);
}

test "levi conformance: nested absolute positioned inside absolute" {
    const gpa = std.testing.allocator;
    var s = try LayoutStore.init(gpa, compact_config());
    defer s.deinit(gpa);

    const env: LayoutEnv = .{};
    s.begin_frame(env, 1);
    const inner_abs = try s.acquire_leaf(
        30,
        Style.flex_row().abs().size_px(10, 10).inset_trbl(.auto, .{ .px = 2 }, .{ .px = 3 }, .auto),
        .{},
    );
    const outer_abs = try s.acquire_node(
        20,
        Style.flex_row()
            .abs()
            .size_px(60, 40)
            .inset_trbl(.{ .px = 10 }, .auto, .auto, .{ .px = 20 }),
        &.{inner_abs},
    );
    const root = try s.acquire_node(1, Style.flex_row().rel().size_px(200, 100), &.{outer_abs});
    _ = try s.solve(root, 200, 100, env, null);
    s.end_frame();

    try expect_box(s.box(outer_abs), 20, 10, 60, 40);
    // inner_abs anchored to outer_abs (60x40): x = 20 + 48 = 68, y = 10 + 27 = 37.
    try expect_box(s.box(inner_abs), 68, 37, 10, 10);
}

test "levi conformance: box_sizing content_box adds padding and border" {
    const gpa = std.testing.allocator;
    var s = try LayoutStore.init(gpa, compact_config());
    defer s.deinit(gpa);

    const env: LayoutEnv = .{};
    s.begin_frame(env, 1);
    const root = try s.acquire_leaf(
        1,
        Style.flex_row()
            .sizing(.content_box)
            .size_px(100, 40)
            .p(.{ .px = 10 })
            .border_all(.{ .px = 2 }),
        .{},
    );
    _ = try s.solve(root, 400, 400, env, null);
    s.end_frame();

    // Border box = content (100x40) + 2*(10+2) = 124 x 64.
    try expect_box(s.box(root), 0, 0, 124, 64);
    try std.testing.expectEqual(@as(f32, 12), s.box(root).inset[0]);
}

test "levi conformance: 200-level deep tree resolves strictly iteratively" {
    const gpa = std.testing.allocator;
    var cfg = compact_config();
    cfg.slot_capacity = 512;
    cfg.work_stack_cap = 256;
    cfg.round_stack_cap = 512;
    var s = try LayoutStore.init(gpa, cfg);
    defer s.deinit(gpa);

    const env: LayoutEnv = .{};
    s.begin_frame(env, 1);

    const depth: usize = 200;
    var cur = try s.acquire_leaf(1000, Style.flex_row().size_px(20, 10), .{});
    const leaf = cur;
    var level: usize = 0;
    while (level < depth) : (level += 1) {
        const node_style = if (level % 2 == 0)
            Style.flex_row().p(.{ .px = 1 })
        else
            Style.block().p(.{ .px = 1 });
        cur = try s.acquire_node(1001 + @as(u64, @intCast(level)), node_style, &.{cur});
    }

    _ = try s.solve(cur, 2000, 2000, env, null);
    s.end_frame();

    // 200 levels * 1px padding on each side: leaf sits at (200, 200) with size (20, 10).
    try expect_box(s.box(leaf), 200, 200, 20, 10);
    // Root is a `display: block` wrapper (level 199), so width fills viewport 2000, height = 410.
    try expect_box(s.box(cur), 0, 0, 2000, 410);
}

test "levi conformance: 200-level deep pure-flex tree wraps tightly" {
    const gpa = std.testing.allocator;
    var cfg = compact_config();
    cfg.slot_capacity = 512;
    cfg.cache_overflow_capacity = 512;
    cfg.work_stack_cap = 256;
    cfg.round_stack_cap = 512;
    var s = try LayoutStore.init(gpa, cfg);
    defer s.deinit(gpa);

    const env: LayoutEnv = .{};
    s.begin_frame(env, 1);

    const depth: usize = 200;
    var cur = try s.acquire_leaf(2000, Style.flex_row().size_px(20, 10), .{});
    const leaf = cur;
    var level: usize = 0;
    while (level < depth) : (level += 1) {
        cur = try s.acquire_node(
            2001 + @as(u64, @intCast(level)),
            Style.flex_row().p(.{ .px = 1 }),
            &.{cur},
        );
    }

    _ = try s.solve(cur, 2000, 2000, env, null);
    s.end_frame();

    try expect_box(s.box(leaf), 200, 200, 20, 10);
    try expect_box(s.box(cur), 0, 0, 420, 410);
}

test "levi conformance: zero allocations per frame in steady state (FailingAllocator proof)" {
    const gpa = std.testing.allocator;
    var failing: std.testing.FailingAllocator = .init(gpa, .{});
    const counted = failing.allocator();
    var s = try LayoutStore.init(counted, compact_config());
    defer s.deinit(counted);

    var dummy: u8 = 0;
    const mctx: MeasureCtx = .{ .ptr = &dummy, .measure_fn = HelloWorldProbe.measure };

    // Warm-up frame.
    const env1: LayoutEnv = .{ .scale_factor = 1.0, .rem_px = 16.0 };
    s.begin_frame(env1, 1);
    const w0 = try s.acquire_leaf(10, Style.flex_row().flex_1(), .{ .id = 10 });
    const w1 = try s.acquire_leaf(11, Style.flex_row().w_px(80).shrink(0), .{});
    const wroot = try s.acquire_node(
        1,
        Style.flex_row().size_px(400, 60).gap(.{ .px = 8 }),
        &.{ w0, w1 },
    );
    _ = try s.solve(wroot, 400, 60, env1, mctx);
    s.end_frame();

    // Steady state: arm FailingAllocator at the current allocation index so any further
    // allocation fails immediately (docs/design/levi.md §4.3).
    const allocs_after_init = failing.allocations;
    try std.testing.expect(allocs_after_init > 0);
    failing.fail_index = failing.alloc_index;

    var frame: u32 = 0;
    while (frame < 120) : (frame += 1) {
        const scale: f32 = if (frame % 30 == 0) 1.5 else 1.0;
        const env: LayoutEnv = .{ .scale_factor = scale, .rem_px = 16.0 };
        const vw: f32 = 360.0 + @as(f32, @floatFromInt(frame % 20)) * 4.0;
        s.begin_frame(env, 1);

        const c0 = try s.acquire_leaf(
            10,
            Style.flex_row().flex_1(),
            .{ .id = 10, .content_version = frame / 10 },
        );
        const c1 = try s.acquire_leaf(
            11,
            if (frame % 7 == 0) Style.hidden() else Style.flex_row().w_px(80).shrink(0),
            .{},
        );
        const badge = try s.acquire_leaf(
            12,
            Style.flex_row()
                .abs()
                .size_px(12, 12)
                .inset_trbl(.{ .px = 4 }, .{ .px = 4 }, .auto, .auto),
            .{},
        );
        const root = try s.acquire_node(
            1,
            Style.flex_row().rel().size_px(vw, 60).gap(.{ .px = 8 }),
            &.{ c0, c1, badge },
        );
        _ = try s.solve(root, vw, 60, env, mctx);
        s.end_frame();

        try std.testing.expectEqual(allocs_after_init, failing.allocations);
    }

    const st = s.stats();
    try std.testing.expect(st.live_nodes <= st.slot_capacity);
    try std.testing.expect(st.total_bytes > 0);
}

test "levi conformance: ScopeTable evicts empty scopes across virtualized ID churn" {
    const gpa = std.testing.allocator;
    var failing: std.testing.FailingAllocator = .init(gpa, .{});
    const counted = failing.allocator();
    var cfg = compact_config();
    cfg.slot_capacity = 64;
    cfg.children_capacity = 128;
    var s = try LayoutStore.init(counted, cfg);
    defer s.deinit(counted);

    const allocs_after_init = failing.allocations;
    failing.fail_index = failing.alloc_index;

    const env: LayoutEnv = .{};
    var rows: [20]SlotId = undefined;

    // 200 frames x 20 brand-new id_paths = 4,000 unique scopes >> slot_capacity (64).
    var frame: u64 = 0;
    while (frame < 200) : (frame += 1) {
        s.begin_frame(env, 1);
        for (0..20) |r| {
            const id: u64 = 10_000 + frame * 20 + @as(u64, @intCast(r));
            rows[r] = try s.acquire_leaf(id, Style.flex_row().size_px(100, 20), .{});
        }
        const root = try s.acquire_node(
            1,
            Style.flex_col().size_px(200, 400),
            &rows,
        );
        _ = try s.solve(root, 200, 400, env, null);
        s.end_frame();

        try std.testing.expectEqual(@as(u32, 21), s.scopes.active_len);
        try std.testing.expectEqual(@as(u32, 21), s.stats().live_nodes);
        try std.testing.expectEqual(allocs_after_init, failing.allocations);
    }

    // Verify slot positions remain accurate on the last frame.
    try expect_box(s.box(rows[0]), 0, 0, 100, 20);
    try expect_box(s.box(rows[19]), 0, 380, 100, 20);
}

test "levi conformance: ScopeTable reclaims and compacts spill regions across churn" {
    const gpa = std.testing.allocator;
    var failing: std.testing.FailingAllocator = .init(gpa, .{});
    const counted = failing.allocator();
    var cfg = compact_config();
    cfg.slot_capacity = 64;
    cfg.children_capacity = 128;
    var s = try LayoutStore.init(counted, cfg);
    defer s.deinit(counted);

    const allocs_after_init = failing.allocations;
    failing.fail_index = failing.alloc_index;

    const env: LayoutEnv = .{};
    var kids: [20]SlotId = undefined;

    // Repeatedly spill (> 4 anonymous slots under one scope), rotate scope IDs, and grow/shrink
    // across 100 frames so total historical spilled slots >> slot_capacity (64).
    var frame: u64 = 0;
    while (frame < 100) : (frame += 1) {
        s.begin_frame(env, 1);
        const count: usize = if (frame % 3 == 0) 20 else if (frame % 3 == 1) 12 else 3;
        const scope_id: u64 = 500 + (frame / 3);
        for (0..count) |k| {
            kids[k] = try s.acquire_leaf(scope_id, Style.flex_row().size_px(10, 10), .{});
        }
        const root = try s.acquire_node(
            1,
            Style.flex_row().size_px(300, 20),
            kids[0..count],
        );
        _ = try s.solve(root, 300, 20, env, null);
        s.end_frame();

        try std.testing.expectEqual(@as(u32, @intCast(count + 1)), s.stats().live_nodes);
        if (count <= 4) {
            try std.testing.expectEqual(@as(u32, 0), s.scopes.spill_len);
        }
        try std.testing.expectEqual(allocs_after_init, failing.allocations);
    }

    // Two scopes simultaneously spilling and growing in the same frame must compact cleanly
    // (24 new slots + 27 prior-frame slots = 51 <= 64, while 30 rounds allocate 720 >> 64).
    var a_kids: [12]SlotId = undefined;
    var b_kids: [12]SlotId = undefined;
    var round: u64 = 0;
    while (round < 30) : (round += 1) {
        s.begin_frame(env, 1);
        const sa: u64 = 9000 + round * 2;
        const sb: u64 = sa + 1;
        for (0..12) |k| {
            a_kids[k] = try s.acquire_leaf(sa, Style.flex_row().size_px(5, 10), .{});
            b_kids[k] = try s.acquire_leaf(sb, Style.flex_row().size_px(5, 10), .{});
        }
        const ga = try s.acquire_node(2, Style.flex_row().size_px(60, 10), &a_kids);
        const gb = try s.acquire_node(3, Style.flex_row().size_px(60, 10), &b_kids);
        const root = try s.acquire_node(1, Style.flex_col().size_px(60, 20), &.{ ga, gb });
        _ = try s.solve(root, 60, 20, env, null);
        s.end_frame();

        try expect_box(s.box(a_kids[11]), 55, 0, 5, 10);
        try expect_box(s.box(b_kids[11]), 55, 10, 5, 10);
        try std.testing.expectEqual(@as(u32, 27), s.stats().live_nodes);
        try std.testing.expectEqual(allocs_after_init, failing.allocations);
    }
}

test "levi conformance: Layer 2 NodeCache matches cold full solve bit-for-bit" {
    const gpa = std.testing.allocator;
    var cached = try LayoutStore.init(gpa, compact_config());
    defer cached.deinit(gpa);
    var cold = try LayoutStore.init(gpa, compact_config());
    defer cold.deinit(gpa);
    cold.set_cache_enabled(false);

    var dummy: u8 = 0;
    const mctx: MeasureCtx = .{ .ptr = &dummy, .measure_fn = HelloWorldProbe.measure };

    const env: LayoutEnv = .{ .scale_factor = 1.5, .rem_px = 16.0 };
    var step: u32 = 0;
    while (step < 5) : (step += 1) {
        const w_val: f32 = if (step == 3) 420 else 360;
        const left_w: f32 = if (step == 2) 90 else 60;

        inline for (.{ &cached, &cold }) |st_ptr| {
            st_ptr.begin_frame(env, 1);
            const badge = try st_ptr.acquire_leaf(
                30,
                Style.flex_row()
                    .abs()
                    .size_px(16, 16)
                    .inset_trbl(.{ .px = 4 }, .{ .px = 4 }, .auto, .auto),
                .{},
            );
            const wrap_node = try st_ptr.acquire_node(
                20,
                Style.flex_row().size_px(120, 40),
                &.{badge},
            );
            const left = try st_ptr.acquire_leaf(10, Style.flex_row().size_px(left_w, 40), .{});
            const txt = try st_ptr.acquire_leaf(11, Style.flex_row().flex_1(), .{ .id = 100 });
            const root = try st_ptr.acquire_node(
                1,
                Style.flex_row().rel().size_px(w_val, 80).gap(.{ .px = 8 }),
                &.{ left, txt, wrap_node },
            );
            _ = try st_ptr.solve(root, w_val, 80, env, mctx);
            st_ptr.end_frame();
        }

        // Idle frame (step == 1) should hit L2 cache and solve 0 nodes on `cached`.
        if (step == 1) {
            try std.testing.expectEqual(@as(u32, 0), cached.stats().solved_nodes_last_frame);
            try std.testing.expect(cached.stats().l2_hits > 0);
        }

        var idx: u32 = 0;
        while (idx < cached.slot_count) : (idx += 1) {
            const slot = SlotId.from_u32(idx);
            const a = cached.box(slot);
            const b = cold.box(slot);
            try std.testing.expectEqual(b.x, a.x);
            try std.testing.expectEqual(b.y, a.y);
            try std.testing.expectEqual(b.width, a.width);
            try std.testing.expectEqual(b.height, a.height);
        }
    }
}

test "levi conformance: pure-layout cold throughput loop (200 nodes x 200 frames)" {
    const gpa = std.testing.allocator;
    var s = try LayoutStore.init(gpa, compact_config());
    defer s.deinit(gpa);
    s.set_cache_enabled(false); // Force cold full solve every frame.

    const env: LayoutEnv = .{ .scale_factor = 1.0, .rem_px = 16.0 };
    var row_slots: [40]SlotId = undefined;
    var child_slots: [4]SlotId = undefined;

    var f: u32 = 0;
    while (f < 200) : (f += 1) {
        s.begin_frame(env, 1);
        for (0..40) |r| {
            const base_id: u64 = 1000 + @as(u64, @intCast(r)) * 10;
            const s0 = Style.flex_row().size_px(40, 24).shrink(0);
            const s1 = Style.flex_row().flex_1().h_px(24);
            const s3 = Style.flex_row().size_px(60, 24).shrink(0);
            child_slots[0] = try s.acquire_leaf(base_id + 1, s0, .{});
            child_slots[1] = try s.acquire_leaf(base_id + 2, s1, .{});
            child_slots[2] = try s.acquire_leaf(base_id + 3, s1, .{});
            child_slots[3] = try s.acquire_leaf(base_id + 4, s3, .{});
            row_slots[r] = try s.acquire_node(
                base_id,
                Style.flex_row().w_full().h_px(32).p(.{ .px = 4 }).gap(.{ .px = 8 }).items(.center),
                &child_slots,
            );
        }
        const root = try s.acquire_node(
            1,
            Style.flex_col().size_px(800, 1400).gap(.{ .px = 2 }),
            &row_slots,
        );
        _ = try s.solve(root, 800, 1400, env, null);
        s.end_frame();
    }

    // 800 - 8 (pad) - 40 - 60 - 24 (3 gaps) = 668 split across 2 flex_1 children = 334 each.
    try expect_box(s.box(child_slots[1]), 52, 4 + 39 * 34, 334, 24);
    try expect_box(s.box(child_slots[2]), 394, 4 + 39 * 34, 334, 24);
    try std.testing.expectEqual(@as(u32, 201), s.stats().live_nodes);
    try std.testing.expect(s.stats().solved_nodes_last_frame >= 201);
}

// --- Hand-Authored CSS Grid Level 1 Conformance Suite (WP6) ---

const GridTrack = levi.GridTrack;
const TrackComponent = levi.TrackComponent;

fn grid_test_config() levi.StoreConfig {
    var cfg = compact_config();
    cfg.grid_cold_capacity = 128;
    cfg.grid_track_pool_capacity = 1024;
    cfg.grid_repeat_pool_capacity = 512;
    cfg.grid_items_cap = 1024;
    cfg.grid_tracks_scratch_cap = 1024;
    return cfg;
}

test "levi conformance: grid_tracks_px_pct_fr (CSS Grid §11)" {
    const gpa = std.testing.allocator;
    var s = try LayoutStore.init(gpa, grid_test_config());
    defer s.deinit(gpa);

    const env: LayoutEnv = .{ .scale_factor = 1.0, .rem_px = 16.0 };
    const cols = [_]TrackComponent{
        TrackComponent.px(60),
        TrackComponent.percent(0.25),
        TrackComponent.fr(1),
        TrackComponent.fr(2),
    };
    const rows = [_]TrackComponent{
        TrackComponent.px(40),
        TrackComponent.fr(1),
    };

    s.begin_frame(env, 1);
    const c0 = try s.acquire_leaf(10, Style.block(), .{});
    const c1 = try s.acquire_leaf(11, Style.block(), .{});
    const c2 = try s.acquire_leaf(12, Style.block(), .{});
    const c3 = try s.acquire_leaf(13, Style.block(), .{});
    const c4 = try s.acquire_leaf(14, Style.block(), .{});
    const root = try s.acquire_node(
        1,
        Style.grid()
            .size_px(420, 100)
            .col_gap(.{ .px = 10 })
            .row_gap(.{ .px = 10 })
            .grid_cols(&cols)
            .grid_rows(&rows),
        &.{ c0, c1, c2, c3, c4 },
    );
    _ = try s.solve(root, 420, 100, env, null);
    s.end_frame();

    // 420 - 60 - 105 (25%) - 30 (3 gaps) = 225 -> 1fr = 75, 2fr = 150.
    // Rows: 40, gap 10, 1fr = 50.
    try expect_box(s.box(c0), 0, 0, 60, 40);
    try expect_box(s.box(c1), 70, 0, 105, 40);
    try expect_box(s.box(c2), 185, 0, 75, 40);
    try expect_box(s.box(c3), 270, 0, 150, 40);
    try expect_box(s.box(c4), 0, 50, 60, 50);

    // Fractional fr sum < 1 (CSS Grid §11.7.1): 0.25fr of 400px = 100px.
    const sub_cols = [_]TrackComponent{TrackComponent.fr(0.25)};
    s.begin_frame(env, 1);
    const f0 = try s.acquire_leaf(20, Style.block(), .{});
    const r2 = try s.acquire_node(2, Style.grid().size_px(400, 40).grid_cols(&sub_cols), &.{f0});
    _ = try s.solve(r2, 400, 40, env, null);
    s.end_frame();
    try expect_box(s.box(f0), 0, 0, 100, 40);
}

test "levi conformance: grid_minmax_repeat (CSS Grid §7.2, §11.6-11.7)" {
    const gpa = std.testing.allocator;
    var s = try LayoutStore.init(gpa, grid_test_config());
    defer s.deinit(gpa);

    const env: LayoutEnv = .{};

    // Case A: repeat(3, minmax(60px, 100px)) in 240px -> maximize grows each to 80px.
    const mm_pat = [_]GridTrack{GridTrack.minmax(.fixed, 60, .fixed, 100)};
    const cols_a = [_]TrackComponent{TrackComponent.repeat_count(3, &mm_pat)};
    s.begin_frame(env, 1);
    const a0 = try s.acquire_leaf(10, Style.block(), .{});
    const a1 = try s.acquire_leaf(11, Style.block(), .{});
    const a2 = try s.acquire_leaf(12, Style.block(), .{});
    const ra = try s.acquire_node(
        1,
        Style.grid().size_px(240, 30).grid_cols(&cols_a),
        &.{ a0, a1, a2 },
    );
    _ = try s.solve(ra, 240, 30, env, null);
    s.end_frame();
    try expect_box(s.box(a0), 0, 0, 80, 30);
    try expect_box(s.box(a1), 80, 0, 80, 30);
    try expect_box(s.box(a2), 160, 0, 80, 30);

    // Case B: same tracks in 400px -> capped at 100px each.
    s.begin_frame(env, 1);
    const b0 = try s.acquire_leaf(10, Style.block(), .{});
    const b1 = try s.acquire_leaf(11, Style.block(), .{});
    const b2 = try s.acquire_leaf(12, Style.block(), .{});
    const rb = try s.acquire_node(
        1,
        Style.grid().size_px(400, 30).grid_cols(&cols_a),
        &.{ b0, b1, b2 },
    );
    _ = try s.solve(rb, 400, 30, env, null);
    s.end_frame();
    try expect_box(s.box(b0), 0, 0, 100, 30);
    try expect_box(s.box(b1), 100, 0, 100, 30);
    try expect_box(s.box(b2), 200, 0, 100, 30);

    // Case C: repeat(2, [40px, minmax(50px, 1fr)]) in 300px with 10px gap -> 40, 95, 40, 95.
    const pair_pat = [_]GridTrack{ GridTrack.px(40), GridTrack.minmax(.fixed, 50, .fr, 1) };
    const cols_c = [_]TrackComponent{TrackComponent.repeat_count(2, &pair_pat)};
    s.begin_frame(env, 1);
    const c0 = try s.acquire_leaf(20, Style.block(), .{});
    const c1 = try s.acquire_leaf(21, Style.block(), .{});
    const c2 = try s.acquire_leaf(22, Style.block(), .{});
    const c3 = try s.acquire_leaf(23, Style.block(), .{});
    const rc = try s.acquire_node(
        2,
        Style.grid().size_px(300, 25).col_gap(.{ .px = 10 }).grid_cols(&cols_c),
        &.{ c0, c1, c2, c3 },
    );
    _ = try s.solve(rc, 300, 25, env, null);
    s.end_frame();
    try expect_box(s.box(c0), 0, 0, 40, 25);
    try expect_box(s.box(c1), 50, 0, 95, 25);
    try expect_box(s.box(c2), 155, 0, 40, 25);
    try expect_box(s.box(c3), 205, 0, 95, 25);

    // Case D: minmax(120px, 1fr) + 1fr in 200px -> col 0 freezes at 120, col 1 gets 80.
    const cols_d = [_]TrackComponent{
        TrackComponent.minmax(.fixed, 120, .fr, 1),
        TrackComponent.fr(1),
    };
    s.begin_frame(env, 1);
    const d0 = try s.acquire_leaf(30, Style.block(), .{});
    const d1 = try s.acquire_leaf(31, Style.block(), .{});
    const rd = try s.acquire_node(
        3,
        Style.grid().size_px(200, 25).grid_cols(&cols_d),
        &.{ d0, d1 },
    );
    _ = try s.solve(rd, 200, 25, env, null);
    s.end_frame();
    try expect_box(s.box(d0), 0, 0, 120, 25);
    try expect_box(s.box(d1), 120, 0, 80, 25);
}

test "levi conformance: grid_auto_fill_vs_auto_fit (CSS Grid §7.2.3.2)" {
    const gpa = std.testing.allocator;
    var s = try LayoutStore.init(gpa, grid_test_config());
    defer s.deinit(gpa);

    const env: LayoutEnv = .{};
    const pat = [_]GridTrack{GridTrack.minmax(.fixed, 80, .fr, 1)};
    const fill_cols = [_]TrackComponent{TrackComponent.repeat_auto_fill(&pat)};
    const fit_cols = [_]TrackComponent{TrackComponent.repeat_auto_fit(&pat)};

    // 300px wide, 10px gap -> floor((300 + 10) / (80 + 10)) = 3 repetitions.
    // With 1 child:
    // - auto_fill keeps empty tracks 1 & 2 -> (300 - 20) / 3 = 93.333... (snapped to 93).
    // - auto_fit collapses empty tracks 1 & 2 AND their gutters -> 1 track = 300px!
    s.begin_frame(env, 1);
    const fill_c0 = try s.acquire_leaf(10, Style.block(), .{});
    const fill_root = try s.acquire_node(
        1,
        Style.grid().size_px(300, 40).col_gap(.{ .px = 10 }).grid_cols(&fill_cols),
        &.{fill_c0},
    );
    _ = try s.solve(fill_root, 300, 40, env, null);
    s.end_frame();
    try expect_box(s.box(fill_c0), 0, 0, 93, 40);

    s.begin_frame(env, 1);
    const fit_c0 = try s.acquire_leaf(20, Style.block(), .{});
    const fit_root = try s.acquire_node(
        2,
        Style.grid().size_px(300, 40).col_gap(.{ .px = 10 }).grid_cols(&fit_cols),
        &.{fit_c0},
    );
    _ = try s.solve(fit_root, 300, 40, env, null);
    s.end_frame();
    try expect_box(s.box(fit_c0), 0, 0, 300, 40);

    // auto_fit with 2 children: track 2 collapses -> 2 active tracks + 1 gap (10) -> 145px each.
    s.begin_frame(env, 1);
    const f2_0 = try s.acquire_leaf(30, Style.block(), .{});
    const f2_1 = try s.acquire_leaf(31, Style.block(), .{});
    const f2_root = try s.acquire_node(
        3,
        Style.grid().size_px(300, 40).col_gap(.{ .px = 10 }).grid_cols(&fit_cols),
        &.{ f2_0, f2_1 },
    );
    _ = try s.solve(f2_root, 300, 40, env, null);
    s.end_frame();
    try expect_box(s.box(f2_0), 0, 0, 145, 40);
    try expect_box(s.box(f2_1), 155, 0, 145, 40);
}

test "levi conformance: grid_span_dense_auto (CSS Grid §8.5 row_dense & column flow)" {
    const gpa = std.testing.allocator;
    var s = try LayoutStore.init(gpa, grid_test_config());
    defer s.deinit(gpa);

    const env: LayoutEnv = .{};
    const c_pat = [_]GridTrack{GridTrack.px(100)};
    const r_pat = [_]GridTrack{GridTrack.px(40)};
    const cols = [_]TrackComponent{TrackComponent.repeat_count(3, &c_pat)};
    const rows = [_]TrackComponent{TrackComponent.repeat_count(3, &r_pat)};

    // Sparse row flow: A (span 2) at (0,0), B (span 2) wraps to (0,1), C (1x1) at (2,1).
    s.begin_frame(env, 1);
    const sa = try s.acquire_leaf(10, Style.block().col_span(2), .{});
    const sb = try s.acquire_leaf(11, Style.block().col_span(2), .{});
    const sc = try s.acquire_leaf(12, Style.block(), .{});
    const r_sparse = try s.acquire_node(
        1,
        Style.grid().size_px(300, 120).grid_cols(&cols).grid_rows(&rows).auto_flow(.row),
        &.{ sa, sb, sc },
    );
    _ = try s.solve(r_sparse, 300, 120, env, null);
    s.end_frame();
    try expect_box(s.box(sa), 0, 0, 200, 40);
    try expect_box(s.box(sb), 0, 40, 200, 40);
    try expect_box(s.box(sc), 200, 40, 100, 40);

    // Dense row flow: C backfills the empty cell at (col 2, row 0)!
    s.begin_frame(env, 1);
    const da = try s.acquire_leaf(20, Style.block().col_span(2), .{});
    const db = try s.acquire_leaf(21, Style.block().col_span(2), .{});
    const dc = try s.acquire_leaf(22, Style.block(), .{});
    const r_dense = try s.acquire_node(
        2,
        Style.grid().size_px(300, 120).grid_cols(&cols).grid_rows(&rows).auto_flow(.row_dense),
        &.{ da, db, dc },
    );
    _ = try s.solve(r_dense, 300, 120, env, null);
    s.end_frame();
    try expect_box(s.box(da), 0, 0, 200, 40);
    try expect_box(s.box(db), 0, 40, 200, 40);
    try expect_box(s.box(dc), 200, 0, 100, 40);

    // Column auto-flow with 2 explicit rows & auto_cols = [80px]: fills down col 0, then col 1.
    const two_rows = [_]TrackComponent{TrackComponent.repeat_count(2, &r_pat)};
    const auto_c = [_]GridTrack{GridTrack.px(80)};
    s.begin_frame(env, 1);
    const k0 = try s.acquire_leaf(30, Style.block(), .{});
    const k1 = try s.acquire_leaf(31, Style.block(), .{});
    const k2 = try s.acquire_leaf(32, Style.block(), .{});
    const k3 = try s.acquire_leaf(33, Style.block(), .{});
    const r_col = try s.acquire_node(
        3,
        Style.grid().grid_rows(&two_rows).auto_cols(&auto_c).auto_flow(.column),
        &.{ k0, k1, k2, k3 },
    );
    _ = try s.solve(r_col, 300, 200, env, null);
    s.end_frame();
    try expect_box(s.box(k0), 0, 0, 80, 40);
    try expect_box(s.box(k1), 0, 40, 80, 40);
    try expect_box(s.box(k2), 80, 0, 80, 40);
    try expect_box(s.box(k3), 80, 40, 80, 40);
    try expect_box(s.box(r_col), 0, 0, 160, 80);
}

test "levi conformance: grid explicit positive/negative lines and overlap (CSS Grid §8.3)" {
    const gpa = std.testing.allocator;
    var s = try LayoutStore.init(gpa, grid_test_config());
    defer s.deinit(gpa);

    const env: LayoutEnv = .{};
    const c_pat = [_]GridTrack{GridTrack.px(100)};
    const r_pat = [_]GridTrack{GridTrack.px(50)};
    const cols = [_]TrackComponent{TrackComponent.repeat_count(3, &c_pat)};
    const rows = [_]TrackComponent{TrackComponent.repeat_count(2, &r_pat)};

    s.begin_frame(env, 1);
    // Line 2..4 -> cols 1..3, row 1 -> (100, 0, 200, 50)
    const a = try s.acquire_leaf(10, Style.block().col_range(2, 4).row_start(1), .{});
    // Negative lines: col -2..-1 -> col 2..3; row -3..-1 -> rows 0..2 (overlaps `a`).
    const b = try s.acquire_leaf(11, Style.block().col_range(-2, -1).row_range(-3, -1), .{});
    // col_start(1).col_span(2), row_start(2) -> (0, 50, 200, 50)
    const c = try s.acquire_leaf(12, Style.block().col_start(1).col_span(2).row_start(2), .{});
    const root = try s.acquire_node(
        1,
        Style.grid().size_px(300, 100).grid_cols(&cols).grid_rows(&rows),
        &.{ a, b, c },
    );
    _ = try s.solve(root, 300, 100, env, null);
    s.end_frame();

    try expect_box(s.box(a), 100, 0, 200, 50);
    try expect_box(s.box(b), 200, 0, 100, 100);
    try expect_box(s.box(c), 0, 50, 200, 50);
}

test "levi conformance: grid implicit auto_rows and auto_cols (CSS Grid §7.5)" {
    const gpa = std.testing.allocator;
    var s = try LayoutStore.init(gpa, grid_test_config());
    defer s.deinit(gpa);

    const env: LayoutEnv = .{};
    const cols = [_]TrackComponent{ TrackComponent.px(100), TrackComponent.px(100) };
    const rows = [_]TrackComponent{TrackComponent.px(40)};
    const auto_r = [_]GridTrack{ GridTrack.px(30), GridTrack.px(50) };
    const auto_c = [_]GridTrack{GridTrack.px(60)};

    s.begin_frame(env, 1);
    const item0 = try s.acquire_leaf(10, Style.block(), .{});
    const item1 = try s.acquire_leaf(11, Style.block(), .{});
    const item2 = try s.acquire_leaf(12, Style.block(), .{});
    const item3 = try s.acquire_leaf(13, Style.block(), .{});
    const item4 = try s.acquire_leaf(14, Style.block(), .{});
    const item5 = try s.acquire_leaf(15, Style.block(), .{});
    // Placed explicitly in col 3 (implicit col 2 -> auto_cols[0] = 60px), row 1.
    const item6 = try s.acquire_leaf(16, Style.block().col_start(3).row_start(1), .{});
    const root = try s.acquire_node(
        1,
        Style.grid()
            .grid_cols(&cols)
            .grid_rows(&rows)
            .auto_rows(&auto_r)
            .auto_cols(&auto_c),
        &.{ item0, item1, item2, item3, item4, item5, item6 },
    );
    _ = try s.solve(root, 400, 300, env, null);
    s.end_frame();

    // CSS Grid §8.5 step 3: `item6` at col 3 widens the implicit grid to 3 columns before
    // auto-placement, so Row 0 holds (item0, item1, item6), Row 1 holds (item2, item3, item4),
    // and Row 2 holds (item5).
    // Row 0 = 40px (explicit), Row 1 = 30px (auto[0]), Row 2 = 50px (auto[1]) -> total h = 120.
    // Col 0 = 100, Col 1 = 100, Col 2 = 60 (auto_c[0]) -> total w = 260.
    try expect_box(s.box(root), 0, 0, 260, 120);
    try expect_box(s.box(item0), 0, 0, 100, 40);
    try expect_box(s.box(item2), 0, 40, 100, 30);
    try expect_box(s.box(item4), 200, 40, 60, 30);
    try expect_box(s.box(item5), 0, 70, 100, 50);
    try expect_box(s.box(item6), 200, 0, 60, 40);
}

test "levi conformance: grid justify_content, align_content, and empty grid sizing" {
    const gpa = std.testing.allocator;
    var s = try LayoutStore.init(gpa, grid_test_config());
    defer s.deinit(gpa);

    const env: LayoutEnv = .{};
    const cols = [_]TrackComponent{ TrackComponent.px(50), TrackComponent.px(50) };
    const rows = [_]TrackComponent{ TrackComponent.px(30), TrackComponent.px(30) };

    // 200x120 container: 2x50px cols (space_between -> gap 100), 2x30px rows (center -> y=30).
    s.begin_frame(env, 1);
    const a = try s.acquire_leaf(10, Style.block(), .{});
    const b = try s.acquire_leaf(11, Style.block(), .{});
    const c = try s.acquire_leaf(12, Style.block(), .{});
    const d = try s.acquire_leaf(13, Style.block(), .{});
    const root = try s.acquire_node(
        1,
        Style.grid()
            .size_px(200, 120)
            .grid_cols(&cols)
            .grid_rows(&rows)
            .place_content(.center, .space_between),
        &.{ a, b, c, d },
    );
    _ = try s.solve(root, 200, 120, env, null);
    s.end_frame();

    try expect_box(s.box(a), 0, 30, 50, 30);
    try expect_box(s.box(b), 150, 30, 50, 30);
    try expect_box(s.box(c), 0, 60, 50, 30);
    try expect_box(s.box(d), 150, 60, 50, 30);

    // Empty grid container with explicit tracks resolves intrinsic size from tracks + gaps.
    s.begin_frame(env, 1);
    const empty_g = try s.acquire_node(
        2,
        Style.grid()
            .col_gap(.{ .px = 10 })
            .row_gap(.{ .px = 8 })
            .grid_cols(&cols)
            .grid_rows(&rows),
        &.{},
    );
    _ = try s.solve(empty_g, 400, 400, env, null);
    s.end_frame();
    try expect_box(s.box(empty_g), 0, 0, 110, 68);
}

test "levi conformance: grid intrinsic min/max/auto/fit_content with text measure" {
    const gpa = std.testing.allocator;
    var s = try LayoutStore.init(gpa, grid_test_config());
    defer s.deinit(gpa);

    var dummy: u8 = 0;
    const mctx: MeasureCtx = .{ .ptr = &dummy, .measure_fn = HelloWorldProbe.measure };
    const env: LayoutEnv = .{};

    // HelloWorldProbe: min_content=42 (2 lines -> h=40), max_content=88 (1 line -> h=20).
    const cols = [_]TrackComponent{
        TrackComponent.min_content,
        TrackComponent.max_content,
        TrackComponent.auto,
        TrackComponent.fit_content_px(60),
    };
    const rows = [_]TrackComponent{TrackComponent.auto};

    s.begin_frame(env, 1);
    const t0 = try s.acquire_leaf(10, Style.block(), .{ .id = 101 });
    const t1 = try s.acquire_leaf(11, Style.block(), .{ .id = 102 });
    const t2 = try s.acquire_leaf(12, Style.block(), .{ .id = 103 });
    const t3 = try s.acquire_leaf(13, Style.block(), .{ .id = 104 });
    const root = try s.acquire_node(
        1,
        Style.grid().grid_cols(&cols).grid_rows(&rows).items(.flex_start),
        &.{ t0, t1, t2, t3 },
    );
    _ = try s.solve(root, 500, 200, env, mctx);
    s.end_frame();

    // Col widths: 42, 88, 88, 60 (fit_content clamped at 60) -> total w = 278.
    // Row 0 height: max(40, 20, 20, 40) = 40.
    try expect_box(s.box(root), 0, 0, 278, 40);
    try expect_box(s.box(t0), 0, 0, 42, 40);
    try expect_box(s.box(t1), 42, 0, 88, 20);
    try expect_box(s.box(t2), 130, 0, 88, 20);
    try expect_box(s.box(t3), 218, 0, 60, 40);

    // Spanning item across [auto, auto] with 10px gap and w=110 -> 50px + 10px + 50px.
    const auto2 = [_]TrackComponent{ TrackComponent.auto, TrackComponent.auto };
    s.begin_frame(env, 1);
    const sp = try s.acquire_leaf(20, Style.block().size_px(110, 20).col_span(2), .{});
    const g2 = try s.acquire_node(
        2,
        Style.grid().col_gap(.{ .px = 10 }).grid_cols(&auto2),
        &.{sp},
    );
    _ = try s.solve(g2, 300, 100, env, null);
    s.end_frame();
    try expect_box(s.box(g2), 0, 0, 110, 20);
    try expect_box(s.box(sp), 0, 0, 110, 20);
}

test "levi conformance: grid alignment, margin auto, baseline, and absolute children" {
    const gpa = std.testing.allocator;
    var s = try LayoutStore.init(gpa, grid_test_config());
    defer s.deinit(gpa);

    var dummy: u8 = 0;
    const mctx: MeasureCtx = .{ .ptr = &dummy, .measure_fn = HelloWorldProbe.measure };
    const env: LayoutEnv = .{};

    // Part 1: justify_self / align_self / margin: auto inside 2x1 grid.
    const cols2 = [_]TrackComponent{ TrackComponent.px(100), TrackComponent.px(100) };
    const rows1 = [_]TrackComponent{TrackComponent.px(100)};
    s.begin_frame(env, 1);
    const a0 = try s.acquire_leaf(
        10,
        Style.block().size_px(40, 20).set_justify_self(.flex_end).self(.center),
        .{},
    );
    const a1 = try s.acquire_leaf(
        11,
        Style.block().size_px(40, 20).margin_all(.auto),
        .{},
    );
    const g1 = try s.acquire_node(
        1,
        Style.grid().size_px(200, 100).grid_cols(&cols2).grid_rows(&rows1),
        &.{ a0, a1 },
    );
    _ = try s.solve(g1, 200, 100, env, null);
    s.end_frame();
    try expect_box(s.box(a0), 60, 40, 40, 20);
    try expect_box(s.box(a1), 130, 40, 40, 20);
    // Part 2: baseline alignment in a grid row.
    s.begin_frame(env, 1);
    const bl_text = try s.acquire_leaf(20, Style.block().self(.baseline), .{ .id = 200 });
    const bl_box = try s.acquire_leaf(21, Style.block().size_px(40, 30).self(.baseline), .{});
    const g_bl = try s.acquire_node(
        2,
        Style.grid()
            .size_px(200, 60)
            .grid_cols(&cols2)
            .grid_rows(&[_]TrackComponent{TrackComponent.px(60)}),
        &.{ bl_text, bl_box },
    );
    _ = try s.solve(g_bl, 200, 60, env, mctx);
    s.end_frame();
    // bl_text baseline=15, bl_box fallback=30 -> max_ascent=30 -> bl_text.y=15, bl_box.y=0.
    try expect_box(s.box(bl_text), 0, 15, 100, 20);
    try expect_box(s.box(bl_box), 100, 0, 40, 30);

    // Part 3: absolute children anchored to grid container AND to explicit grid lines.
    const cols3 = [_]TrackComponent{
        TrackComponent.px(100),
        TrackComponent.px(100),
        TrackComponent.px(100),
    };
    const rows2 = [_]TrackComponent{ TrackComponent.px(60), TrackComponent.px(60) };
    s.begin_frame(env, 1);
    const flow_child = try s.acquire_leaf(30, Style.block(), .{});
    const abs_container = try s.acquire_leaf(
        31,
        Style.block()
            .abs()
            .size_px(20, 20)
            .inset_trbl(.{ .px = 10 }, .{ .px = 10 }, .auto, .auto),
        .{},
    );
    const abs_lined = try s.acquire_leaf(
        32,
        Style.block()
            .abs()
            .col_range(2, 4)
            .row_range(2, 3)
            .inset_all(.{ .px = 5 }),
        .{},
    );
    const g_abs = try s.acquire_node(
        3,
        Style.grid().rel().size_px(300, 120).grid_cols(&cols3).grid_rows(&rows2),
        &.{ flow_child, abs_container, abs_lined },
    );
    _ = try s.solve(g_abs, 300, 120, env, null);
    s.end_frame();
    try expect_box(s.box(flow_child), 0, 0, 100, 60);
    try expect_box(s.box(abs_container), 270, 10, 20, 20);
    // Grid area cols 2..4 (x=100..300), rows 2..3 (y=60..120), inset 5 -> (105, 65, 190, 50).
    try expect_box(s.box(abs_lined), 105, 65, 190, 50);
}

test "levi conformance: nested grid/flex and 50-level nested grid iterative proof" {
    const gpa = std.testing.allocator;
    var s = try LayoutStore.init(gpa, grid_test_config());
    defer s.deinit(gpa);

    const env: LayoutEnv = .{};

    // Part 1: Grid (auto-sized) inside Row Flex, plus Row Flex inside Grid cell.
    const gcols = [_]TrackComponent{ TrackComponent.px(60), TrackComponent.px(80) };
    const grows = [_]TrackComponent{TrackComponent.px(40)};
    s.begin_frame(env, 1);
    const fl_a = try s.acquire_leaf(100, Style.block().size_px(20, 20), .{});
    const fl_b = try s.acquire_leaf(101, Style.block().size_px(20, 20), .{});
    const inner_flex = try s.acquire_node(
        10,
        Style.flex_row().justify(.space_between).items(.center),
        &.{ fl_a, fl_b },
    );
    const cell_plain = try s.acquire_leaf(11, Style.block(), .{});
    const inner_grid = try s.acquire_node(
        2,
        Style.grid().col_gap(.{ .px = 10 }).grid_cols(&gcols).grid_rows(&grows),
        &.{ cell_plain, inner_flex },
    );
    const sibling = try s.acquire_leaf(3, Style.flex_row().flex_1().h_px(40), .{});
    const outer_flex = try s.acquire_node(
        1,
        Style.flex_row().size_px(300, 40).items(.flex_start),
        &.{ inner_grid, sibling },
    );
    _ = try s.solve(outer_flex, 300, 40, env, null);
    s.end_frame();

    // inner_grid intrinsic width = 60 + 10 + 80 = 150, height = 40; sibling gets remaining 150.
    try expect_box(s.box(inner_grid), 0, 0, 150, 40);
    try expect_box(s.box(sibling), 150, 0, 150, 40);
    try expect_box(s.box(inner_flex), 70, 0, 80, 40);
    try expect_box(s.box(fl_a), 70, 10, 20, 20);
    try expect_box(s.box(fl_b), 130, 10, 20, 20);

    // Part 2: 50-level nested Grid (ZERO recursion; explicit work stack).
    const one_fr = [_]TrackComponent{TrackComponent.fr(1)};
    s.begin_frame(env, 1);
    var cur = try s.acquire_leaf(9000, Style.block(), .{});
    const leaf = cur;
    var lvl: u64 = 0;
    while (lvl < 50) : (lvl += 1) {
        const base_style = Style.grid().grid_cols(&one_fr).grid_rows(&one_fr).p(.{ .px = 2 });
        const styled = if (lvl == 49) base_style.size_px(300, 300) else base_style;
        cur = try s.acquire_node(9001 + lvl, styled, &.{cur});
    }
    _ = try s.solve(cur, 300, 300, env, null);
    s.end_frame();

    // 50 levels * 2px padding per edge = 100px inset -> innermost leaf at (100, 100, 100, 100).
    try expect_box(s.box(cur), 0, 0, 300, 300);
    try expect_box(s.box(leaf), 100, 100, 100, 100);
}

test "levi conformance: grid FailingAllocator 0-alloc steady state and L2 NodeCache bit-equality" {
    const gpa = std.testing.allocator;
    var failing: std.testing.FailingAllocator = .init(gpa, .{});
    const counted = failing.allocator();

    var cfg = grid_test_config();
    cfg.grid_track_pool_capacity = 64;
    cfg.grid_repeat_pool_capacity = 32;
    var s = try LayoutStore.init(counted, cfg);
    defer s.deinit(counted);

    const allocs_after_init = failing.allocations;
    failing.fail_index = failing.alloc_index;

    const env: LayoutEnv = .{ .scale_factor = 1.5, .rem_px = 16.0 };
    const cols_a = [_]TrackComponent{
        TrackComponent.px(80),
        TrackComponent.fr(1),
        TrackComponent.fr(2),
    };
    const cols_b = [_]TrackComponent{
        TrackComponent.px(60),
        TrackComponent.fr(1),
        TrackComponent.fr(1),
    };

    // 40 frames including steady state AND template mutation churn exceeding track pool cap (64)
    // to prove zero allocations AND lossless double-buffer compaction!
    var frame: u32 = 0;
    while (frame < 40) : (frame += 1) {
        const cols = if (frame >= 20 and frame % 2 == 1) &cols_b else &cols_a;
        s.begin_frame(env, 1);
        const c0 = try s.acquire_leaf(10, Style.block(), .{});
        const c1 = try s.acquire_leaf(11, Style.block(), .{});
        const c2 = try s.acquire_leaf(12, Style.block(), .{});
        const root = try s.acquire_node(
            1,
            Style.grid().size_px(320, 60).col_gap(.{ .px = 10 }).grid_cols(cols),
            &.{ c0, c1, c2 },
        );
        _ = try s.solve(root, 320, 60, env, null);
        s.end_frame();
        try std.testing.expectEqual(allocs_after_init, failing.allocations);
    }

    // L2 NodeCache cached vs cold bit-for-bit equality on Grid with round_tree at 1.5x DPI.
    var cached = try LayoutStore.init(gpa, grid_test_config());
    defer cached.deinit(gpa);
    var cold = try LayoutStore.init(gpa, grid_test_config());
    defer cold.deinit(gpa);
    cold.set_cache_enabled(false);

    var dummy: u8 = 0;
    const mctx: MeasureCtx = .{ .ptr = &dummy, .measure_fn = HelloWorldProbe.measure };

    var step: u32 = 0;
    while (step < 5) : (step += 1) {
        const w_val: f32 = if (step == 3) 380 else 320;
        const active_cols = if (step == 2) &cols_b else &cols_a;
        inline for (.{ &cached, &cold }) |st_ptr| {
            st_ptr.begin_frame(env, 1);
            const g0 = try st_ptr.acquire_leaf(10, Style.block(), .{ .id = 300 });
            const g1 = try st_ptr.acquire_leaf(11, Style.block().col_span(2), .{});
            const g2 = try st_ptr.acquire_leaf(
                12,
                Style.block().set_justify_self(.center).size_px(50, 20),
                .{},
            );
            const g3 = try st_ptr.acquire_leaf(
                13,
                Style.block().abs().col_range(2, 4).inset_all(.{ .px = 4 }),
                .{},
            );
            const root = try st_ptr.acquire_node(
                1,
                Style.grid()
                    .rel()
                    .size_px(w_val, 100)
                    .col_gap(.{ .px = 10 })
                    .row_gap(.{ .px = 8 })
                    .grid_cols(active_cols),
                &.{ g0, g1, g2, g3 },
            );
            _ = try st_ptr.solve(root, w_val, 100, env, mctx);
            st_ptr.end_frame();
        }

        // Idle frame (step == 1) must solve 0 nodes on cached store.
        if (step == 1) {
            try std.testing.expectEqual(@as(u32, 0), cached.stats().solved_nodes_last_frame);
            try std.testing.expect(cached.stats().l2_hits > 0);
        }

        var idx: u32 = 0;
        while (idx < cached.slot_count) : (idx += 1) {
            const slot = SlotId.from_u32(idx);
            const a = cached.box(slot);
            const b = cold.box(slot);
            try std.testing.expectEqual(b.x, a.x);
            try std.testing.expectEqual(b.y, a.y);
            try std.testing.expectEqual(b.width, a.width);
            try std.testing.expectEqual(b.height, a.height);
        }
    }
}

test "levi conformance: grid fr tracks under indefinite and intrinsic sizing (CSS Grid §11.7.1)" {
    const gpa = std.testing.allocator;
    var s = try LayoutStore.init(gpa, grid_test_config());
    defer s.deinit(gpa);

    var dummy: u8 = 0;
    const mctx: MeasureCtx = .{ .ptr = &dummy, .measure_fn = HelloWorldProbe.measure };
    const env: LayoutEnv = .{};

    // Case 1: Grid with `1fr 1fr` and HelloWorldProbe text items (min=42/h=40, max=88/h=20)
    // inside a flex row (indefinite width, measured at max-content).
    // Each 1fr column must expand to item max-content (88px -> total 176px, height 20px),
    // NOT min-content (42px -> 84px, wrapped height 40px).
    const fr_cols = [_]TrackComponent{ TrackComponent.fr(1), TrackComponent.fr(1) };
    s.begin_frame(env, 1);
    const t0 = try s.acquire_leaf(10, Style.block(), .{ .id = 301 });
    const t1 = try s.acquire_leaf(11, Style.block(), .{ .id = 302 });
    const inner_grid = try s.acquire_node(
        2,
        Style.grid().grid_cols(&fr_cols),
        &.{ t0, t1 },
    );
    const sibling = try s.acquire_leaf(3, Style.flex_row().flex_1().h_px(20), .{});
    const flex_root = try s.acquire_node(
        1,
        Style.flex_row().size_px(400, 60).items(.flex_start),
        &.{ inner_grid, sibling },
    );
    _ = try s.solve(flex_root, 400, 60, env, mctx);
    s.end_frame();
    try expect_box(s.box(inner_grid), 0, 0, 176, 20);
    try expect_box(s.box(t0), 0, 0, 88, 20);
    try expect_box(s.box(t1), 88, 0, 88, 20);
    try expect_box(s.box(sibling), 176, 0, 224, 20);

    // Case 2: Explicit `width: min-content` vs `width: max-content` on `1fr 1fr` grid with text.
    s.begin_frame(env, 1);
    const m0 = try s.acquire_leaf(20, Style.block(), .{ .id = 303 });
    const m1 = try s.acquire_leaf(21, Style.block(), .{ .id = 304 });
    const g_min = try s.acquire_node(
        22,
        Style.grid().w(.min_content).grid_cols(&fr_cols),
        &.{ m0, m1 },
    );
    _ = try s.solve(g_min, 400, 100, env, mctx);
    s.end_frame();
    try expect_box(s.box(g_min), 0, 0, 84, 40);
    try expect_box(s.box(m0), 0, 0, 42, 40);
    try expect_box(s.box(m1), 42, 0, 42, 40);

    s.begin_frame(env, 1);
    const x0 = try s.acquire_leaf(23, Style.block(), .{ .id = 305 });
    const x1 = try s.acquire_leaf(24, Style.block(), .{ .id = 306 });
    const g_max = try s.acquire_node(
        25,
        Style.grid().w(.max_content).grid_cols(&fr_cols),
        &.{ x0, x1 },
    );
    _ = try s.solve(g_max, 400, 100, env, mctx);
    s.end_frame();
    try expect_box(s.box(g_max), 0, 0, 176, 20);
    try expect_box(s.box(x0), 0, 0, 88, 20);
    try expect_box(s.box(x1), 88, 0, 88, 20);

    // Case 3: Sub-unit flex factors (`0.5fr 0.5fr`) with bases 100 and 50 under indefinite width.
    // CSS Grid §11.7 divides base_size by flex only when flex > 1; otherwise uses base_size.
    // fr_unit = max(100, 50) = 100 -> tracks stay 100 and 50 (not 100/100).
    const half_fr = [_]TrackComponent{
        TrackComponent.minmax(.fixed, 100, .fr, 0.5),
        TrackComponent.minmax(.fixed, 50, .fr, 0.5),
    };
    s.begin_frame(env, 1);
    const h0 = try s.acquire_leaf(30, Style.block().h_px(20), .{});
    const h1 = try s.acquire_leaf(31, Style.block().h_px(20), .{});
    const g_half = try s.acquire_node(
        32,
        Style.grid().w(.max_content).grid_cols(&half_fr),
        &.{ h0, h1 },
    );
    _ = try s.solve(g_half, 400, 100, env, null);
    s.end_frame();
    try expect_box(s.box(g_half), 0, 0, 150, 20);
    try expect_box(s.box(h0), 0, 0, 100, 20);
    try expect_box(s.box(h1), 100, 0, 50, 20);

    // Case 4: Spanning item across `[50px, 1fr, 1fr]` with 10px gap under indefinite width.
    // Item max-content = 220, spanned gaps = 20 -> leftover for tracks = 200 -> fixed 50 + 75 + 75.
    const span_cols = [_]TrackComponent{
        TrackComponent.px(50),
        TrackComponent.fr(1),
        TrackComponent.fr(1),
    };
    s.begin_frame(env, 1);
    const sp = try s.acquire_leaf(40, Style.block().size_px(220, 20).col_span(3), .{});
    const s0 = try s.acquire_leaf(41, Style.block().h_px(20), .{});
    const s1 = try s.acquire_leaf(42, Style.block().h_px(20), .{});
    const s2 = try s.acquire_leaf(43, Style.block().h_px(20), .{});
    const g_span = try s.acquire_node(
        44,
        Style.grid().w(.max_content).col_gap(.{ .px = 10 }).grid_cols(&span_cols),
        &.{ sp, s0, s1, s2 },
    );
    _ = try s.solve(g_span, 500, 100, env, null);
    s.end_frame();
    try expect_box(s.box(g_span), 0, 0, 220, 40);
    try expect_box(s.box(s0), 0, 20, 50, 20);
    try expect_box(s.box(s1), 60, 20, 75, 20);
    try expect_box(s.box(s2), 145, 20, 75, 20);

    // Case 5: Definite available width with auto-width `1fr 1fr` grid fills 400px.
    s.begin_frame(env, 1);
    const d0 = try s.acquire_leaf(50, Style.block().h_px(20), .{});
    const d1 = try s.acquire_leaf(51, Style.block().h_px(20), .{});
    const g_def = try s.acquire_node(
        52,
        Style.grid().grid_cols(&fr_cols),
        &.{ d0, d1 },
    );
    _ = try s.solve(g_def, 400, 100, env, null);
    s.end_frame();
    try expect_box(s.box(g_def), 0, 0, 400, 20);
    try expect_box(s.box(d0), 0, 0, 200, 20);
    try expect_box(s.box(d1), 200, 0, 200, 20);

    // Case 6: §11.5.1 infinitely_growable favors tracks with infinite growth_limit over
    // tracks whose growth_limit was already fixed in an earlier span pass.
    // Col 0 has a span-1 item (min_w=30, stretched) -> Col 0 growth_limit becomes finite 30.
    // Col 1 has no span-1 item -> Col 1 growth_limit stays infinite.
    // Span-2 item (w=110, gap=10) needs 70 -> all 70 goes to Col 1 (Col 0 stays 30).
    const auto2 = [_]TrackComponent{ TrackComponent.auto, TrackComponent.auto };
    s.begin_frame(env, 1);
    const ig0 = try s.acquire_leaf(60, Style.block().min_w(.{ .px = 30 }).h_px(20), .{});
    const ig_span = try s.acquire_leaf(61, Style.block().size_px(110, 20).col_span(2), .{});
    const g_ig = try s.acquire_node(
        63,
        Style.grid().w(.max_content).col_gap(.{ .px = 10 }).grid_cols(&auto2),
        &.{ ig0, ig_span },
    );
    _ = try s.solve(g_ig, 400, 100, env, null);
    s.end_frame();
    try expect_box(s.box(g_ig), 0, 0, 110, 40);
    try expect_box(s.box(ig0), 0, 0, 30, 20);
    try expect_box(s.box(ig_span), 0, 20, 110, 20);
}
test "levi conformance: grid definite width with overflow hidden preserves min contribution" {
    const testing = std.testing;
    var s = try LayoutStore.init(testing.allocator, .{});
    defer s.deinit(testing.allocator);
    const env: LayoutEnv = .{};

    const auto2 = [_]TrackComponent{ TrackComponent.auto, TrackComponent.auto };
    s.begin_frame(env, 1);
    const a = try s.acquire_leaf(
        1,
        Style.block().size_px(80, 20).overflow(.hidden),
        .{},
    );
    const b = try s.acquire_leaf(
        2,
        Style.block().size_px(80, 20).min_w(.{ .px = 20 }),
        .{},
    );
    const g = try s.acquire_node(
        3,
        Style.grid().w(.min_content).grid_cols(&auto2),
        &.{ a, b },
    );
    _ = try s.solve(g, 400, 100, env, null);
    s.end_frame();
    try expect_box(s.box(a), 0, 0, 80, 20);
    try expect_box(s.box(b), 80, 0, 80, 20);
    try expect_box(s.box(g), 0, 0, 160, 20);
}

test "levi conformance: grid spanning item does not grow minmax(0, 1fr) fixed-min base sizes" {
    const testing = std.testing;
    var s = try LayoutStore.init(testing.allocator, .{});
    defer s.deinit(testing.allocator);
    const env: LayoutEnv = .{};

    const cols = [_]TrackComponent{
        TrackComponent.minmax(.fixed, 0, .fr, 1),
        TrackComponent.minmax(.fixed, 0, .fr, 1),
    };
    s.begin_frame(env, 1);
    const span_item = try s.acquire_leaf(1, Style.block().size_px(300, 20).col_span(2), .{});
    const c0 = try s.acquire_leaf(2, Style.block().h_px(20), .{});
    const c1 = try s.acquire_leaf(3, Style.block().h_px(20), .{});
    const g = try s.acquire_node(
        4,
        Style.grid().w_px(200).grid_cols(&cols),
        &.{ span_item, c0, c1 },
    );
    _ = try s.solve(g, 400, 100, env, null);
    s.end_frame();
    // Both minmax(0, 1fr) tracks stay within the 200px container (100px each), not inflated to 150px.
    try expect_box(s.box(c0), 0, 20, 100, 20);
    try expect_box(s.box(c1), 100, 20, 100, 20);
}
