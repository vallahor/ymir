//! Test-only Clay 0.14 vs. Levi differential oracle (docs/design/levi.md §6.1).
//! Translates declarative scene trees into BOTH Clay (`clay.zig`) and Levi (`levi`) using
//! the exact Clay-compat lowering (§2.1) and asserts matching geometry across:
//! 1. Simple flex rows/columns, nested padding, gaps, and all 9 child alignments
//! 2. Sizing matrix: fixed, fit, grow, percent + min/max bounds
//! 3. Documented Clay quirks (percent padding/gap subtraction & grow unequal-floor water-fill)
//! 4. 1000-turn timeline layout tree
//! 5. Settings form tree
//! 6. Gallery card grid/row tree
//! 7. 100k-row virtualized table window
//! 8. Nested form tree
//! 9. Simple-flex timing & zero-allocation sanity check

const std = @import("std");
const clay = @import("clay.zig");
const levi = @import("levi");

const AxisSizing = union(enum) {
    fit: struct { min: f32 = 0, max: f32 = 0 },
    grow: struct { min: f32 = 0, max: f32 = 0 },
    percent: f32,
    fixed: f32,

    fn to_clay(self: AxisSizing) clay.SizingAxis {
        return switch (self) {
            .fit => |b| .{ .type = .fit, .size = .{ .min_max = .{ .min = b.min, .max = b.max } } },
            .grow => |b| .{
                .type = .grow,
                .size = .{ .min_max = .{ .min = b.min, .max = b.max } },
            },
            .percent => |p| .{ .type = .percent, .size = .{ .percent = p } },
            .fixed => |v| .{ .type = .fixed, .size = .{ .min_max = .{ .min = v, .max = v } } },
        };
    }
};

const SceneNode = struct {
    id: u32,
    dir: clay.LayoutDirection = .left_to_right,
    w: AxisSizing = .{ .fit = .{} },
    h: AxisSizing = .{ .fit = .{} },
    pad: clay.Padding = .{},
    gap: u16 = 0,
    align_x: clay.AlignX = .left,
    align_y: clay.AlignY = .top,
    first_child: u32 = NONE,
    child_count: u32 = 0,

    const NONE: u32 = std.math.maxInt(u32);
};

const SceneBuilder = struct {
    nodes: std.ArrayList(SceneNode) = .empty,
    children: std.ArrayList(u32) = .empty,
    next_id: u32 = 1,

    fn deinit(self: *SceneBuilder, gpa: std.mem.Allocator) void {
        self.nodes.deinit(gpa);
        self.children.deinit(gpa);
    }

    fn leaf(self: *SceneBuilder, gpa: std.mem.Allocator, cfg: SceneNode) !u32 {
        var n = cfg;
        n.id = self.next_id;
        self.next_id += 1;
        n.first_child = SceneNode.NONE;
        n.child_count = 0;
        const idx: u32 = @intCast(self.nodes.items.len);
        try self.nodes.append(gpa, n);
        return idx;
    }

    fn container(
        self: *SceneBuilder,
        gpa: std.mem.Allocator,
        cfg: SceneNode,
        kids: []const u32,
    ) !u32 {
        var n = cfg;
        n.id = self.next_id;
        self.next_id += 1;
        n.first_child = @intCast(self.children.items.len);
        n.child_count = @intCast(kids.len);
        try self.children.appendSlice(gpa, kids);
        const idx: u32 = @intCast(self.nodes.items.len);
        try self.nodes.append(gpa, n);
        return idx;
    }

    fn children_of(self: *const SceneBuilder, idx: u32) []const u32 {
        const n = self.nodes.items[idx];
        if (n.child_count == 0) return &.{};
        return self.children.items[n.first_child .. n.first_child + n.child_count];
    }
};

const ParentInfo = struct {
    is_row: bool,
    cross_aligned: bool,
};

/// Exact Clay-compat lowering into `levi.Style` (docs/design/levi.md §2.1 & §6.1).
fn lower_to_levi(node: SceneNode, parent: ?ParentInfo) levi.Style {
    var s: levi.Style = .{
        .display = .flex,
        .direction = if (node.dir == .left_to_right) .row else .column,
        .padding = .{
            .left = .{ .px = @floatFromInt(node.pad.left) },
            .right = .{ .px = @floatFromInt(node.pad.right) },
            .top = .{ .px = @floatFromInt(node.pad.top) },
            .bottom = .{ .px = @floatFromInt(node.pad.bottom) },
        },
        .gap_x = .{ .px = @floatFromInt(node.gap) },
        .gap_y = .{ .px = @floatFromInt(node.gap) },
    };

    const is_row = node.dir == .left_to_right;
    if (is_row) {
        s.justify_content = switch (node.align_x) {
            .left => .flex_start,
            .center => .center,
            .right => .flex_end,
        };
        s.align_items = switch (node.align_y) {
            .top => .flex_start,
            .center => .center,
            .bottom => .flex_end,
        };
    } else {
        s.justify_content = switch (node.align_y) {
            .top => .flex_start,
            .center => .center,
            .bottom => .flex_end,
        };
        s.align_items = switch (node.align_x) {
            .left => .flex_start,
            .center => .center,
            .right => .flex_end,
        };
    }

    const w_is_main = if (parent) |p| p.is_row else true;
    const h_is_main = if (parent) |p| !p.is_row else false;
    const parent_cross_aligned = if (parent) |p| p.cross_aligned else false;

    apply_axis(&s, node.w, true, w_is_main, parent != null, parent_cross_aligned);
    apply_axis(&s, node.h, false, h_is_main, parent != null, parent_cross_aligned);
    return s;
}

fn apply_axis(
    s: *levi.Style,
    axis: AxisSizing,
    is_width: bool,
    is_main: bool,
    has_parent: bool,
    parent_cross_aligned: bool,
) void {
    const dim_ptr = if (is_width) &s.width else &s.height;
    const min_ptr = if (is_width) &s.min_width else &s.min_height;
    const max_ptr = if (is_width) &s.max_width else &s.max_height;

    switch (axis) {
        .fixed => |v| {
            dim_ptr.* = .{ .px = v };
            min_ptr.* = .{ .px = v };
            max_ptr.* = .{ .px = v };
            if (is_main) {
                s.flex_grow = 0;
                s.flex_shrink = 0;
            }
        },
        .fit => |b| {
            dim_ptr.* = .auto;
            // Explicit `min = .px(min)` (default `.px(0)`), matching docs/design/levi.md §2.1.
            min_ptr.* = .{ .px = b.min };
            max_ptr.* = if (b.max > 0) .{ .px = b.max } else .auto;
            if (is_main) {
                s.flex_grow = 0;
                s.flex_shrink = 1;
                s.flex_basis = .auto;
            }
        },
        .grow => |b| {
            min_ptr.* = .{ .px = b.min };
            max_ptr.* = if (b.max > 0) .{ .px = b.max } else .auto;
            if (!has_parent) {
                dim_ptr.* = .{ .percent = 1.0 };
            } else if (is_main) {
                dim_ptr.* = .auto;
                s.flex_grow = 1;
                s.flex_shrink = 1;
                s.flex_basis = .{ .px = 0 };
            } else if (parent_cross_aligned and b.max > 0) {
                // Keep align_self = .auto so parent center/end alignment centers max-capped box.
                dim_ptr.* = .{ .percent = 1.0 };
            } else {
                dim_ptr.* = .auto;
                s.align_self = .stretch;
            }
        },
        .percent => |p| {
            dim_ptr.* = .{ .percent = p };
            min_ptr.* = .{ .px = 0 };
            if (is_main) {
                s.flex_grow = 0;
                s.flex_shrink = 0;
            }
        },
    }
}

fn clay_error_handler(data: clay.ErrorData) callconv(.c) void {
    _ = data;
}

fn clay_noop_measure(
    _: clay.StringSlice,
    _: *clay.TextElementConfig,
    _: ?*anyopaque,
) callconv(.c) clay.Dimensions {
    return .{ .width = 0, .height = 0 };
}

fn emit_clay_tree(scene: *const SceneBuilder, idx: u32) void {
    const n = scene.nodes.items[idx];
    const eid: clay.ElementId = .{ .id = n.id, .base_id = n.id };
    clay.Clay__OpenElementWithId(eid);
    const decl: clay.ElementDeclaration = .{
        .layout = .{
            .sizing = .{
                .width = n.w.to_clay(),
                .height = n.h.to_clay(),
            },
            .padding = n.pad,
            .child_gap = n.gap,
            .child_alignment = .{ .x = n.align_x, .y = n.align_y },
            .layout_direction = n.dir,
        },
    };
    clay.Clay__ConfigureOpenElementPtr(&decl);
    for (scene.children_of(idx)) |cidx| {
        emit_clay_tree(scene, cidx);
    }
    clay.Clay__CloseElement();
}

const OracleContext = struct {
    clay_mem: []align(16) u8,
    clay_ctx: *clay.Context,
    prev_ctx: ?*clay.Context,
    levi_store: levi.LayoutStore,
    slot_map: []levi.SlotId,
    scratch_children: []levi.SlotId,

    fn init(gpa: std.mem.Allocator, max_nodes: u32, vw: f32, vh: f32) !OracleContext {
        const cap_i32: i32 = @intCast(@max(max_nodes * 2, 1024));
        const clay_bytes = clay.ymui_clay_min_memory_size(cap_i32, 1024);
        const clay_mem = try gpa.alignedAlloc(u8, .@"16", clay_bytes);
        errdefer gpa.free(clay_mem);

        const prev = clay.Clay_GetCurrentContext();
        const arena = clay.Clay_CreateArenaWithCapacityAndMemory(clay_bytes, clay_mem.ptr);
        const cctx = clay.ymui_clay_initialize(
            arena,
            .{ .width = vw, .height = vh },
            .{ .error_handler_function = clay_error_handler },
            cap_i32,
            1024,
        ) orelse {
            clay.Clay_SetCurrentContext(prev);
            return error.ClayInitFailed;
        };
        clay.Clay_SetCurrentContext(cctx);
        clay.Clay_SetMeasureTextFunction(clay_noop_measure, null);

        const lcfg: levi.StoreConfig = .{
            .slot_capacity = @max(max_nodes + 64, 512),
            .children_capacity = @max(max_nodes * 2 + 128, 1024),
            .box_cold_capacity = @max(max_nodes, 512),
            .grid_cold_capacity = 16,
            .overflow_sizes_capacity = @max(max_nodes / 2, 256),
            .cache_overflow_capacity = @max(max_nodes, 512),
            .measure_cache_capacity = 256,
            .work_stack_cap = 256,
            .round_stack_cap = @max(max_nodes + 64, 512),
            .flex_items_cap = @max(max_nodes + 64, 4096),
            .flex_lines_cap = 512,
            .oof_queue_cap = 128,
        };
        var lstore = try levi.LayoutStore.init(gpa, lcfg);
        errdefer lstore.deinit(gpa);

        const slot_map = try gpa.alloc(levi.SlotId, max_nodes);
        errdefer gpa.free(slot_map);
        const scratch_children = try gpa.alloc(levi.SlotId, max_nodes);

        return .{
            .clay_mem = clay_mem,
            .clay_ctx = cctx,
            .prev_ctx = prev,
            .levi_store = lstore,
            .slot_map = slot_map,
            .scratch_children = scratch_children,
        };
    }

    fn deinit(self: *OracleContext, gpa: std.mem.Allocator) void {
        if (clay.Clay_GetCurrentContext() == self.clay_ctx) {
            clay.Clay_SetCurrentContext(self.prev_ctx);
        }
        gpa.free(self.scratch_children);
        gpa.free(self.slot_map);
        self.levi_store.deinit(gpa);
        gpa.free(self.clay_mem);
    }

    fn build_levi(self: *OracleContext, scene: *const SceneBuilder, root_idx: u32) !levi.SlotId {
        // SceneBuilder creates children before parents, so linear order is bottom-up.
        var parent_info_buf: [8192]?ParentInfo = @splat(null);
        std.debug.assert(scene.nodes.items.len <= parent_info_buf.len);
        for (scene.nodes.items, 0..) |n, i| {
            const is_row = n.dir == .left_to_right;
            const cross_aligned = if (is_row) n.align_y != .top else n.align_x != .left;
            const pinfo: ParentInfo = .{ .is_row = is_row, .cross_aligned = cross_aligned };
            for (scene.children_of(@intCast(i))) |cidx| {
                parent_info_buf[cidx] = pinfo;
            }
        }

        for (scene.nodes.items, 0..) |n, i| {
            const style = lower_to_levi(n, parent_info_buf[i]);
            const kids = scene.children_of(@intCast(i));
            if (kids.len == 0) {
                self.slot_map[i] = try self.levi_store.acquire_leaf(n.id, style, .{});
            } else {
                for (kids, 0..) |cidx, k| {
                    self.scratch_children[k] = self.slot_map[cidx];
                }
                self.slot_map[i] = try self.levi_store.acquire_node(
                    n.id,
                    style,
                    self.scratch_children[0..kids.len],
                );
            }
        }
        return self.slot_map[root_idx];
    }

    fn compare_scene(
        self: *OracleContext,
        scene: *const SceneBuilder,
        root_idx: u32,
        vw: f32,
        vh: f32,
        tol: f32,
    ) !void {
        // Run Clay 0.14.
        clay.Clay_SetCurrentContext(self.clay_ctx);
        clay.Clay_SetLayoutDimensions(.{ .width = vw, .height = vh });
        clay.Clay_BeginLayout();
        emit_clay_tree(scene, root_idx);
        _ = clay.Clay_EndLayout(0);

        // Run Levi (unrounded + snapped).
        const env: levi.LayoutEnv = .{ .scale_factor = 1.0, .rem_px = 16.0 };
        self.levi_store.begin_frame(env, 1);
        const lroot = try self.build_levi(scene, root_idx);
        _ = try self.levi_store.solve(lroot, vw, vh, env, null);
        self.levi_store.end_frame();

        // Accumulate unrounded absolute positions for Levi top-down to check unrounded parity.
        var abs_pos: [8192][2]f32 = @splat(.{ 0, 0 });
        var idx_rev: usize = scene.nodes.items.len;
        while (idx_rev > 0) {
            idx_rev -= 1;
            const slot = self.slot_map[idx_rev];
            const lp = self.levi_store.unrounded_pos[slot.idx()];
            const my_x = abs_pos[idx_rev][0] + lp[0];
            const my_y = abs_pos[idx_rev][1] + lp[1];
            abs_pos[idx_rev] = .{ my_x, my_y };
            for (scene.children_of(@intCast(idx_rev))) |cidx| {
                abs_pos[cidx] = .{ my_x, my_y };
            }
        }

        // Compare every node: unrounded within `tol` AND snapped exact match.
        for (scene.nodes.items, 0..) |n, i| {
            const cdata = clay.Clay_GetElementData(.{ .id = n.id, .base_id = n.id });
            try std.testing.expect(cdata.found);
            const cb = cdata.bounding_box;
            const slot = self.slot_map[i];
            const lu_x = abs_pos[i][0];
            const lu_y = abs_pos[i][1];
            const lu_sz = self.levi_store.unrounded_size[slot.idx()];

            errdefer std.debug.print(
                "oracle unrounded mismatch node id={d}: clay=({d:.2},{d:.2},{d:.2},{d:.2}) " ++
                    "levi=({d:.2},{d:.2},{d:.2},{d:.2})\n",
                .{ n.id, cb.x, cb.y, cb.width, cb.height, lu_x, lu_y, lu_sz[0], lu_sz[1] },
            );
            try std.testing.expectApproxEqAbs(cb.x, lu_x, tol);
            try std.testing.expectApproxEqAbs(cb.y, lu_y, tol);
            try std.testing.expectApproxEqAbs(cb.width, lu_sz[0], tol);
            try std.testing.expectApproxEqAbs(cb.height, lu_sz[1], tol);

            // Post-snap exact match (snapping Clay's unrounded edges with round_dp at 1.0x).
            const cx0 = levi.round_dp(cb.x, 1.0);
            const cy0 = levi.round_dp(cb.y, 1.0);
            const cx1 = levi.round_dp(cb.x + cb.width, 1.0);
            const cy1 = levi.round_dp(cb.y + cb.height, 1.0);
            const lb = self.levi_store.box(slot);
            try std.testing.expectEqual(cx0, lb.x);
            try std.testing.expectEqual(cy0, lb.y);
            try std.testing.expectEqual(@max(0, cx1 - cx0), lb.width);
            try std.testing.expectEqual(@max(0, cy1 - cy0), lb.height);
        }
    }
};

// --- Test 1: Simple flex rows/columns, nested padding, gaps, all 9 alignments ---

test "levi oracle: simple flex rows/columns, nested padding, gaps, and all 9 alignments" {
    const gpa = std.testing.allocator;
    const x_aligns = [_]clay.AlignX{ .left, .center, .right };
    const y_aligns = [_]clay.AlignY{ .top, .center, .bottom };
    const dirs = [_]clay.LayoutDirection{ .left_to_right, .top_to_bottom };

    var oracle = try OracleContext.init(gpa, 128, 600, 400);
    defer oracle.deinit(gpa);

    for (dirs) |dir| {
        for (x_aligns) |ax| {
            for (y_aligns) |ay| {
                var sb: SceneBuilder = .{};
                defer sb.deinit(gpa);

                const c0 = try sb.leaf(
                    gpa,
                    .{ .id = 0, .w = .{ .fixed = 60 }, .h = .{ .fixed = 30 } },
                );
                const c1 = try sb.leaf(
                    gpa,
                    .{ .id = 0, .w = .{ .fixed = 80 }, .h = .{ .fixed = 40 } },
                );
                const c2 = try sb.leaf(
                    gpa,
                    .{ .id = 0, .w = .{ .fixed = 50 }, .h = .{ .fixed = 20 } },
                );
                const inner = try sb.container(gpa, .{
                    .id = 0,
                    .dir = dir,
                    .w = .{ .fixed = 400 },
                    .h = .{ .fixed = 240 },
                    .pad = .{ .left = 12, .right = 16, .top = 8, .bottom = 10 },
                    .gap = 12,
                    .align_x = ax,
                    .align_y = ay,
                }, &.{ c0, c1, c2 });
                const root = try sb.container(gpa, .{
                    .id = 0,
                    .dir = .top_to_bottom,
                    .w = .{ .fixed = 600 },
                    .h = .{ .fixed = 400 },
                    .pad = .{ .left = 20, .right = 20, .top = 20, .bottom = 20 },
                    .align_x = .center,
                    .align_y = .center,
                }, &.{inner});

                try oracle.compare_scene(&sb, root, 600, 400, 0.5);
            }
        }
    }
}

// --- Test 2: Sizing matrix (fixed, fit, grow, percent + min/max) ---

test "levi oracle: sizing matrix grow, fit, percent, fixed, and min/max bounds" {
    const gpa = std.testing.allocator;
    var sb: SceneBuilder = .{};
    defer sb.deinit(gpa);

    // Row 1: fixed + 2 equal grow + fixed
    const r1_a = try sb.leaf(gpa, .{ .id = 0, .w = .{ .fixed = 80 }, .h = .{ .fixed = 32 } });
    const r1_b = try sb.leaf(gpa, .{ .id = 0, .w = .{ .grow = .{} }, .h = .{ .fixed = 32 } });
    const r1_c = try sb.leaf(gpa, .{ .id = 0, .w = .{ .grow = .{} }, .h = .{ .fixed = 32 } });
    const r1_d = try sb.leaf(gpa, .{ .id = 0, .w = .{ .fixed = 60 }, .h = .{ .fixed = 32 } });
    const row1 = try sb.container(gpa, .{
        .id = 0,
        .dir = .left_to_right,
        .w = .{ .grow = .{} },
        .h = .{ .fit = .{} },
        .pad = .{ .left = 10, .right = 10, .top = 6, .bottom = 6 },
        .gap = 8,
    }, &.{ r1_a, r1_b, r1_c, r1_d });

    // Row 2: percentage sizing with zero padding/gap (matches CSS content-box percent exactly).
    const r2_a = try sb.leaf(gpa, .{ .id = 0, .w = .{ .percent = 0.25 }, .h = .{ .fixed = 40 } });
    const r2_b = try sb.leaf(gpa, .{ .id = 0, .w = .{ .percent = 0.50 }, .h = .{ .fixed = 40 } });
    const r2_c = try sb.leaf(gpa, .{ .id = 0, .w = .{ .percent = 0.25 }, .h = .{ .fixed = 40 } });
    const row2 = try sb.container(gpa, .{
        .id = 0,
        .dir = .left_to_right,
        .w = .{ .fixed = 400 },
        .h = .{ .fixed = 40 },
    }, &.{ r2_a, r2_b, r2_c });

    // Row 3: grow with max bound + fit with min bound.
    const r3_inner = try sb.leaf(gpa, .{ .id = 0, .w = .{ .fixed = 40 }, .h = .{ .fixed = 24 } });
    const r3_fit = try sb.container(gpa, .{
        .id = 0,
        .dir = .left_to_right,
        .w = .{ .fit = .{ .min = 120, .max = 200 } },
        .h = .{ .fixed = 24 },
    }, &.{r3_inner});
    const r3_capped = try sb.leaf(gpa, .{
        .id = 0,
        .w = .{ .grow = .{ .min = 0, .max = 150 } },
        .h = .{ .fixed = 24 },
    });
    const r3_rest = try sb.leaf(gpa, .{
        .id = 0,
        .w = .{ .grow = .{} },
        .h = .{ .fixed = 24 },
    });
    const row3 = try sb.container(gpa, .{
        .id = 0,
        .dir = .left_to_right,
        .w = .{ .grow = .{} },
        .h = .{ .fit = .{} },
        .gap = 10,
    }, &.{ r3_fit, r3_capped, r3_rest });

    const root = try sb.container(gpa, .{
        .id = 0,
        .dir = .top_to_bottom,
        .w = .{ .fixed = 600 },
        .h = .{ .fixed = 300 },
        .pad = .{ .left = 16, .right = 16, .top = 16, .bottom = 16 },
        .gap = 12,
    }, &.{ row1, row2, row3 });

    var oracle = try OracleContext.init(gpa, 128, 600, 300);
    defer oracle.deinit(gpa);
    try oracle.compare_scene(&sb, root, 600, 300, 0.5);
}

// --- Test 3: Documented Clay Quirks (percent gap subtraction & water-filling grow) ---

test "levi oracle: documented Clay quirks (percent gap subtraction and water-filling grow)" {
    const gpa = std.testing.allocator;
    var oracle = try OracleContext.init(gpa, 64, 400, 200);
    defer oracle.deinit(gpa);

    // Quirk A: Clay subtracts child_gap from percentage parent width (`50%` of 200 with gap=20
    // yields (200-20)*0.5 = 90 in Clay, whereas CSS content-box percent yields 200*0.5 = 100).
    {
        var sb: SceneBuilder = .{};
        defer sb.deinit(gpa);
        const a = try sb.leaf(gpa, .{ .id = 0, .w = .{ .percent = 0.5 }, .h = .{ .fixed = 20 } });
        const b = try sb.leaf(gpa, .{ .id = 0, .w = .{ .percent = 0.5 }, .h = .{ .fixed = 20 } });
        const root = try sb.container(gpa, .{
            .id = 0,
            .dir = .left_to_right,
            .w = .{ .fixed = 200 },
            .h = .{ .fixed = 40 },
            .gap = 20,
        }, &.{ a, b });

        clay.Clay_SetCurrentContext(oracle.clay_ctx);
        clay.Clay_SetLayoutDimensions(.{ .width = 400, .height = 200 });
        clay.Clay_BeginLayout();
        emit_clay_tree(&sb, root);
        _ = clay.Clay_EndLayout(0);

        const env: levi.LayoutEnv = .{};
        oracle.levi_store.begin_frame(env, 1);
        const lroot = try oracle.build_levi(&sb, root);
        _ = try oracle.levi_store.solve(lroot, 400, 200, env, null);
        oracle.levi_store.end_frame();

        const clay_a = clay.Clay_GetElementData(.{ .id = sb.nodes.items[a].id }).bounding_box;
        const levi_a = oracle.levi_store.box(oracle.slot_map[a]);
        try std.testing.expectApproxEqAbs(@as(f32, 90), clay_a.width, 0.5);
        try std.testing.expectApproxEqAbs(@as(f32, 100), levi_a.width, 0.5);
    }

    // Quirk B (docs/design/levi.md §6.1): Clay water-fills content-backed `grow` siblings from
    // their intrinsic content widths, whereas CSS Flexbox §9.7 distributes free space from
    // `flex_basis = 0` proportionally to `flex_grow` (`min = 0`).
    // Container width 200px: C0 (`grow`, contains `fixed(120)`), C1 (`grow`, empty).
    // - Clay starts C0 at content 120 and water-fills C1 to 80 -> (120, 80).
    // - Levi (CSS §9.7, flex_basis=0, min=0) distributes 200 equally -> (100, 100).
    {
        var sb: SceneBuilder = .{};
        defer sb.deinit(gpa);
        const inner = try sb.leaf(gpa, .{ .id = 0, .w = .{ .fixed = 120 }, .h = .{ .fixed = 20 } });
        const a = try sb.container(gpa, .{
            .id = 0,
            .dir = .left_to_right,
            .w = .{ .grow = .{} },
            .h = .{ .fixed = 20 },
        }, &.{inner});
        const b = try sb.leaf(gpa, .{ .id = 0, .w = .{ .grow = .{} }, .h = .{ .fixed = 20 } });
        const root = try sb.container(gpa, .{
            .id = 0,
            .dir = .left_to_right,
            .w = .{ .fixed = 200 },
            .h = .{ .fixed = 40 },
        }, &.{ a, b });

        clay.Clay_SetCurrentContext(oracle.clay_ctx);
        clay.Clay_SetLayoutDimensions(.{ .width = 400, .height = 200 });
        clay.Clay_BeginLayout();
        emit_clay_tree(&sb, root);
        _ = clay.Clay_EndLayout(0);

        const env: levi.LayoutEnv = .{};
        oracle.levi_store.begin_frame(env, 1);
        const lroot = try oracle.build_levi(&sb, root);
        _ = try oracle.levi_store.solve(lroot, 400, 200, env, null);
        oracle.levi_store.end_frame();

        const clay_a = clay.Clay_GetElementData(.{ .id = sb.nodes.items[a].id }).bounding_box;
        const clay_b = clay.Clay_GetElementData(.{ .id = sb.nodes.items[b].id }).bounding_box;
        const levi_a = oracle.levi_store.box(oracle.slot_map[a]);
        const levi_b = oracle.levi_store.box(oracle.slot_map[b]);
        try std.testing.expectApproxEqAbs(@as(f32, 120), clay_a.width, 0.5);
        try std.testing.expectApproxEqAbs(@as(f32, 80), clay_b.width, 0.5);
        try std.testing.expectApproxEqAbs(@as(f32, 100), levi_a.width, 0.5);
        try std.testing.expectApproxEqAbs(@as(f32, 100), levi_b.width, 0.5);
    }
}

// --- Test 4: 1000-turn timeline layout tree ---

test "levi oracle: 1000-turn timeline layout tree matches Clay" {
    const gpa = std.testing.allocator;
    var sb: SceneBuilder = .{};
    defer sb.deinit(gpa);

    var turn_ids: [1000]u32 = undefined;
    for (0..1000) |t| {
        const avatar = try sb.leaf(gpa, .{ .id = 0, .w = .{ .fixed = 28 }, .h = .{ .fixed = 28 } });
        const body_h: f32 = 20.0 + @as(f32, @floatFromInt((t % 5) * 16));
        const body = try sb.leaf(
            gpa,
            .{ .id = 0, .w = .{ .grow = .{} }, .h = .{ .fixed = body_h } },
        );
        const stamp = try sb.leaf(gpa, .{ .id = 0, .w = .{ .fixed = 48 }, .h = .{ .fixed = 16 } });
        turn_ids[t] = try sb.container(gpa, .{
            .id = 0,
            .dir = .left_to_right,
            .w = .{ .grow = .{} },
            .h = .{ .fit = .{} },
            .pad = .{ .left = 12, .right = 12, .top = 8, .bottom = 8 },
            .gap = 10,
        }, &.{ avatar, body, stamp });
    }

    const header = try sb.leaf(gpa, .{ .id = 0, .w = .{ .grow = .{} }, .h = .{ .fixed = 44 } });
    const feed = try sb.container(gpa, .{
        .id = 0,
        .dir = .top_to_bottom,
        .w = .{ .grow = .{} },
        .h = .{ .fit = .{} },
        .gap = 6,
    }, &turn_ids);
    const composer = try sb.leaf(gpa, .{ .id = 0, .w = .{ .grow = .{} }, .h = .{ .fixed = 88 } });
    const root = try sb.container(gpa, .{
        .id = 0,
        .dir = .top_to_bottom,
        .w = .{ .fixed = 1024 },
        .h = .{ .fit = .{} },
        .gap = 8,
    }, &.{ header, feed, composer });

    var oracle = try OracleContext.init(gpa, 4200, 1024, 900);
    defer oracle.deinit(gpa);
    try oracle.compare_scene(&sb, root, 1024, 900, 0.5);
}

// --- Test 5: Settings form tree ---

test "levi oracle: settings form tree matches Clay" {
    const gpa = std.testing.allocator;
    var sb: SceneBuilder = .{};
    defer sb.deinit(gpa);

    var nav_items: [6]u32 = undefined;
    for (0..6) |i| {
        nav_items[i] = try sb.leaf(gpa, .{ .id = 0, .w = .{ .grow = .{} }, .h = .{ .fixed = 30 } });
    }
    const sidebar = try sb.container(gpa, .{
        .id = 0,
        .dir = .top_to_bottom,
        .w = .{ .fixed = 220 },
        .h = .{ .grow = .{} },
        .pad = .{ .left = 12, .right = 12, .top = 16, .bottom = 16 },
        .gap = 4,
    }, &nav_items);

    var sections: [4]u32 = undefined;
    for (0..4) |s_i| {
        var rows: [5]u32 = undefined;
        for (0..5) |r_i| {
            const lbl = try sb.leaf(
                gpa,
                .{ .id = 0, .w = .{ .grow = .{} }, .h = .{ .fixed = 22 } },
            );
            const ctrl_w: f32 = if ((s_i + r_i) % 2 == 0) 44 else 180;
            const ctrl = try sb.leaf(
                gpa,
                .{ .id = 0, .w = .{ .fixed = ctrl_w }, .h = .{ .fixed = 28 } },
            );
            rows[r_i] = try sb.container(gpa, .{
                .id = 0,
                .dir = .left_to_right,
                .w = .{ .grow = .{} },
                .h = .{ .fit = .{} },
                .gap = 12,
                .align_y = .center,
            }, &.{ lbl, ctrl });
        }
        sections[s_i] = try sb.container(gpa, .{
            .id = 0,
            .dir = .top_to_bottom,
            .w = .{ .grow = .{ .max = 680 } },
            .h = .{ .fit = .{} },
            .pad = .{ .left = 16, .right = 16, .top = 14, .bottom = 14 },
            .gap = 10,
        }, &rows);
    }
    const content = try sb.container(gpa, .{
        .id = 0,
        .dir = .top_to_bottom,
        .w = .{ .grow = .{} },
        .h = .{ .grow = .{} },
        .pad = .{ .left = 24, .right = 24, .top = 20, .bottom = 20 },
        .gap = 16,
        .align_x = .center,
    }, &sections);

    const root = try sb.container(gpa, .{
        .id = 0,
        .dir = .left_to_right,
        .w = .{ .fixed = 1200 },
        .h = .{ .fixed = 960 },
    }, &.{ sidebar, content });

    var oracle = try OracleContext.init(gpa, 256, 1200, 960);
    defer oracle.deinit(gpa);
    try oracle.compare_scene(&sb, root, 1200, 960, 0.5);
}

// --- Test 6: Gallery card grid/row tree ---

test "levi oracle: gallery card grid/row tree matches Clay" {
    const gpa = std.testing.allocator;
    var sb: SceneBuilder = .{};
    defer sb.deinit(gpa);

    var tb_btns: [5]u32 = undefined;
    for (0..5) |i| {
        tb_btns[i] = try sb.leaf(gpa, .{ .id = 0, .w = .{ .fixed = 72 }, .h = .{ .fixed = 28 } });
    }
    const toolbar = try sb.container(gpa, .{
        .id = 0,
        .dir = .left_to_right,
        .w = .{ .grow = .{} },
        .h = .{ .fit = .{} },
        .pad = .{ .left = 12, .right = 12, .top = 8, .bottom = 8 },
        .gap = 8,
        .align_y = .center,
    }, &tb_btns);

    var card_rows: [4]u32 = undefined;
    for (0..4) |r| {
        var cards: [3]u32 = undefined;
        for (0..3) |c| {
            const title = try sb.leaf(
                gpa,
                .{ .id = 0, .w = .{ .grow = .{} }, .h = .{ .fixed = 20 } },
            );
            const badge = try sb.leaf(
                gpa,
                .{ .id = 0, .w = .{ .fixed = 48 }, .h = .{ .fixed = 18 } },
            );
            const hdr = try sb.container(gpa, .{
                .id = 0,
                .dir = .left_to_right,
                .w = .{ .grow = .{} },
                .h = .{ .fit = .{} },
                .gap = 6,
                .align_y = .center,
            }, &.{ title, badge });
            const preview = try sb.leaf(gpa, .{
                .id = 0,
                .w = .{ .grow = .{} },
                .h = .{ .fixed = 64 + @as(f32, @floatFromInt((r + c) % 2)) * 20 },
            });
            const act_a = try sb.leaf(
                gpa,
                .{ .id = 0, .w = .{ .fixed = 64 }, .h = .{ .fixed = 24 } },
            );
            const act_b = try sb.leaf(
                gpa,
                .{ .id = 0, .w = .{ .fixed = 64 }, .h = .{ .fixed = 24 } },
            );
            const footer = try sb.container(gpa, .{
                .id = 0,
                .dir = .left_to_right,
                .w = .{ .grow = .{} },
                .h = .{ .fit = .{} },
                .gap = 6,
                .align_x = .right,
            }, &.{ act_a, act_b });
            cards[c] = try sb.container(gpa, .{
                .id = 0,
                .dir = .top_to_bottom,
                .w = .{ .grow = .{} },
                .h = .{ .fit = .{} },
                .pad = .{ .left = 12, .right = 12, .top = 12, .bottom = 12 },
                .gap = 8,
            }, &.{ hdr, preview, footer });
        }
        card_rows[r] = try sb.container(gpa, .{
            .id = 0,
            .dir = .left_to_right,
            .w = .{ .grow = .{} },
            .h = .{ .fit = .{} },
            .gap = 12,
        }, &cards);
    }

    const root = try sb.container(gpa, .{
        .id = 0,
        .dir = .top_to_bottom,
        .w = .{ .fixed = 1080 },
        .h = .{ .fit = .{} },
        .pad = .{ .left = 16, .right = 16, .top = 16, .bottom = 16 },
        .gap = 12,
    }, &.{ toolbar, card_rows[0], card_rows[1], card_rows[2], card_rows[3] });

    var oracle = try OracleContext.init(gpa, 256, 1080, 900);
    defer oracle.deinit(gpa);
    try oracle.compare_scene(&sb, root, 1080, 900, 0.5);
}

// --- Test 7: 100k-row virtualized table window ---

test "levi oracle: 100k-row virtualized table window matches Clay" {
    const gpa = std.testing.allocator;
    var sb: SceneBuilder = .{};
    defer sb.deinit(gpa);

    const total_rows: usize = 100_000;
    const row_h: f32 = 24;
    const first_vis: usize = 42_000;
    const vis_count: usize = 60;
    const top_spacer_h: f32 = @as(f32, @floatFromInt(first_vis)) * row_h;
    const tail_rows: f32 = @floatFromInt(total_rows - first_vis - vis_count);
    const bottom_spacer_h: f32 = tail_rows * row_h;

    const h0 = try sb.leaf(gpa, .{ .id = 0, .w = .{ .fixed = 64 }, .h = .{ .fixed = 28 } });
    const h1 = try sb.leaf(gpa, .{ .id = 0, .w = .{ .grow = .{} }, .h = .{ .fixed = 28 } });
    const h2 = try sb.leaf(gpa, .{ .id = 0, .w = .{ .grow = .{} }, .h = .{ .fixed = 28 } });
    const h3 = try sb.leaf(gpa, .{ .id = 0, .w = .{ .fixed = 100 }, .h = .{ .fixed = 28 } });
    const header = try sb.container(gpa, .{
        .id = 0,
        .dir = .left_to_right,
        .w = .{ .grow = .{} },
        .h = .{ .fixed = 28 },
        .pad = .{ .left = 8, .right = 8 },
        .gap = 8,
    }, &.{ h0, h1, h2, h3 });

    const top_spacer = try sb.leaf(
        gpa,
        .{ .id = 0, .w = .{ .grow = .{} }, .h = .{ .fixed = top_spacer_h } },
    );
    var vis_rows: [vis_count]u32 = undefined;
    for (0..vis_count) |i| {
        const c0 = try sb.leaf(gpa, .{ .id = 0, .w = .{ .fixed = 64 }, .h = .{ .fixed = row_h } });
        const c1 = try sb.leaf(gpa, .{ .id = 0, .w = .{ .grow = .{} }, .h = .{ .fixed = row_h } });
        const c2 = try sb.leaf(gpa, .{ .id = 0, .w = .{ .grow = .{} }, .h = .{ .fixed = row_h } });
        const c3 = try sb.leaf(gpa, .{ .id = 0, .w = .{ .fixed = 100 }, .h = .{ .fixed = row_h } });
        vis_rows[i] = try sb.container(gpa, .{
            .id = 0,
            .dir = .left_to_right,
            .w = .{ .grow = .{} },
            .h = .{ .fixed = row_h },
            .pad = .{ .left = 8, .right = 8 },
            .gap = 8,
        }, &.{ c0, c1, c2, c3 });
    }
    const bottom_spacer = try sb.leaf(gpa, .{
        .id = 0,
        .w = .{ .grow = .{} },
        .h = .{ .fixed = bottom_spacer_h },
    });

    const vis_group = try sb.container(gpa, .{
        .id = 0,
        .dir = .top_to_bottom,
        .w = .{ .grow = .{} },
        .h = .{ .fit = .{} },
    }, &vis_rows);

    const root = try sb.container(gpa, .{
        .id = 0,
        .dir = .top_to_bottom,
        .w = .{ .fixed = 960 },
        .h = .{ .fit = .{} },
    }, &.{ header, top_spacer, vis_group, bottom_spacer });

    var oracle = try OracleContext.init(gpa, 512, 960, 720);
    defer oracle.deinit(gpa);
    try oracle.compare_scene(&sb, root, 960, 720, 0.5);
}

// --- Test 8: Nested form ---

test "levi oracle: nested form tree matches Clay" {
    const gpa = std.testing.allocator;
    var sb: SceneBuilder = .{};
    defer sb.deinit(gpa);

    const f1_lbl = try sb.leaf(gpa, .{ .id = 0, .w = .{ .grow = .{} }, .h = .{ .fixed = 18 } });
    const f1_in = try sb.leaf(gpa, .{ .id = 0, .w = .{ .grow = .{} }, .h = .{ .fixed = 30 } });
    const f1_help = try sb.leaf(gpa, .{ .id = 0, .w = .{ .grow = .{} }, .h = .{ .fixed = 14 } });
    const field1 = try sb.container(gpa, .{
        .id = 0,
        .dir = .top_to_bottom,
        .w = .{ .grow = .{} },
        .h = .{ .fit = .{} },
        .gap = 4,
    }, &.{ f1_lbl, f1_in, f1_help });

    const f2_lbl = try sb.leaf(gpa, .{ .id = 0, .w = .{ .grow = .{} }, .h = .{ .fixed = 18 } });
    const f2_in = try sb.leaf(gpa, .{ .id = 0, .w = .{ .grow = .{} }, .h = .{ .fixed = 30 } });
    const field2 = try sb.container(gpa, .{
        .id = 0,
        .dir = .top_to_bottom,
        .w = .{ .grow = .{} },
        .h = .{ .fit = .{} },
        .gap = 4,
    }, &.{ f2_lbl, f2_in });

    const split_row = try sb.container(gpa, .{
        .id = 0,
        .dir = .left_to_right,
        .w = .{ .grow = .{} },
        .h = .{ .fit = .{} },
        .gap = 16,
    }, &.{ field1, field2 });

    const fieldset = try sb.container(gpa, .{
        .id = 0,
        .dir = .top_to_bottom,
        .w = .{ .grow = .{} },
        .h = .{ .fit = .{} },
        .pad = .{ .left = 14, .right = 14, .top = 14, .bottom = 14 },
        .gap = 12,
    }, &.{split_row});

    const cancel_btn = try sb.leaf(gpa, .{ .id = 0, .w = .{ .fixed = 84 }, .h = .{ .fixed = 32 } });
    const save_btn = try sb.leaf(gpa, .{ .id = 0, .w = .{ .fixed = 96 }, .h = .{ .fixed = 32 } });
    const actions = try sb.container(gpa, .{
        .id = 0,
        .dir = .left_to_right,
        .w = .{ .grow = .{} },
        .h = .{ .fit = .{} },
        .gap = 8,
        .align_x = .right,
    }, &.{ cancel_btn, save_btn });

    const root = try sb.container(gpa, .{
        .id = 0,
        .dir = .top_to_bottom,
        .w = .{ .fixed = 640 },
        .h = .{ .fit = .{} },
        .pad = .{ .left = 20, .right = 20, .top = 20, .bottom = 20 },
        .gap = 16,
    }, &.{ fieldset, actions });

    var oracle = try OracleContext.init(gpa, 128, 640, 480);
    defer oracle.deinit(gpa);
    try oracle.compare_scene(&sb, root, 640, 480, 0.5);
}

// --- Test 9: Simple-flex timing sanity & 0-alloc proof ---

test "levi oracle: simple-flex timing sanity and zero allocations per frame" {
    const gpa = std.testing.allocator;
    var sb: SceneBuilder = .{};
    defer sb.deinit(gpa);

    var rows: [50]u32 = undefined;
    for (0..50) |r| {
        const a = try sb.leaf(gpa, .{ .id = 0, .w = .{ .fixed = 40 }, .h = .{ .fixed = 24 } });
        const b = try sb.leaf(gpa, .{ .id = 0, .w = .{ .grow = .{} }, .h = .{ .fixed = 24 } });
        const c = try sb.leaf(gpa, .{ .id = 0, .w = .{ .grow = .{} }, .h = .{ .fixed = 24 } });
        const d = try sb.leaf(gpa, .{ .id = 0, .w = .{ .fixed = 60 }, .h = .{ .fixed = 24 } });
        rows[r] = try sb.container(gpa, .{
            .id = 0,
            .dir = .left_to_right,
            .w = .{ .grow = .{} },
            .h = .{ .fixed = 28 },
            .pad = .{ .left = 6, .right = 6, .top = 2, .bottom = 2 },
            .gap = 8,
        }, &.{ a, b, c, d });
    }
    const root = try sb.container(gpa, .{
        .id = 0,
        .dir = .top_to_bottom,
        .w = .{ .fixed = 800 },
        .h = .{ .fit = .{} },
        .gap = 4,
    }, &rows);

    var failing: std.testing.FailingAllocator = .init(gpa, .{});
    const counted = failing.allocator();
    var oracle = try OracleContext.init(counted, 512, 800, 1600);
    defer oracle.deinit(counted);

    // Warm-up + correctness parity check first.
    try oracle.compare_scene(&sb, root, 800, 1600, 0.5);

    // Lock FailingAllocator after init + warm-up so any steady-state allocation fails immediately.
    const allocs_after_warmup = failing.allocations;
    try std.testing.expect(allocs_after_warmup > 0);
    failing.fail_index = failing.alloc_index;

    const iters: u32 = 100;
    const env: levi.LayoutEnv = .{};

    // Clay steady-state loop (100 frames).
    var i: u32 = 0;
    while (i < iters) : (i += 1) {
        clay.Clay_SetCurrentContext(oracle.clay_ctx);
        clay.Clay_SetLayoutDimensions(.{ .width = 800, .height = 1600 });
        clay.Clay_BeginLayout();
        emit_clay_tree(&sb, root);
        _ = clay.Clay_EndLayout(0);
    }

    // Levi cold loop (100 frames, cache disabled) + 0-alloc proof.
    oracle.levi_store.set_cache_enabled(false);
    i = 0;
    while (i < iters) : (i += 1) {
        oracle.levi_store.begin_frame(env, 1);
        const lroot = try oracle.build_levi(&sb, root);
        _ = try oracle.levi_store.solve(lroot, 800, 1600, env, null);
        oracle.levi_store.end_frame();
    }
    try std.testing.expectEqual(@as(u32, 251), oracle.levi_store.stats().solved_nodes_last_frame);

    // Levi cached steady-state loop (100 frames) + 0-alloc proof.
    oracle.levi_store.set_cache_enabled(true);
    oracle.levi_store.begin_frame(env, 1);
    const lroot_w = try oracle.build_levi(&sb, root);
    _ = try oracle.levi_store.solve(lroot_w, 800, 1600, env, null);
    oracle.levi_store.end_frame();

    i = 0;
    while (i < iters) : (i += 1) {
        oracle.levi_store.begin_frame(env, 1);
        const lroot = try oracle.build_levi(&sb, root);
        _ = try oracle.levi_store.solve(lroot, 800, 1600, env, null);
        oracle.levi_store.end_frame();
    }

    const st = oracle.levi_store.stats();
    try std.testing.expectEqual(allocs_after_warmup, failing.allocations);
    try std.testing.expectEqual(@as(u32, 0), st.solved_nodes_last_frame);
    try std.testing.expect(st.l2_hits > 0);
}
