//! Top-level strictly iterative explicit-stack layout solver driver.
//! Zero recursion; zero heap allocations per frame.
//! Pure L2: imports only `std` and sibling Levi modules.

const std = @import("std");
const st = @import("style.zig");
const store_mod = @import("store.zig");
const intr = @import("intrinsic.zig");
const flex = @import("flex.zig");
const block = @import("block.zig");
const grid = @import("grid.zig");
const absolute = @import("absolute.zig");
const snap = @import("snap.zig");

pub const LayoutEnv = st.LayoutEnv;
pub const LayoutStore = store_mod.LayoutStore;
pub const SlotId = store_mod.SlotId;
pub const LayoutInput = store_mod.LayoutInput;
pub const LayoutOutput = store_mod.LayoutOutput;
pub const MeasureCtx = store_mod.MeasureCtx;
pub const SolveError = store_mod.StoreError;

/// Runs the iterative layout solver without snapping, leaving unrounded positions and sizes
/// in `store`. Useful for differential testing before `snap.round_tree`.
pub fn solve_unrounded(
    store: *LayoutStore,
    root: SlotId,
    viewport_w: f32,
    viewport_h: f32,
    env: LayoutEnv,
    measure_ctx: ?MeasureCtx,
) SolveError!LayoutOutput {
    store.scratch.work_len = 0;
    store.scratch.flex_items_len = 0;
    store.scratch.flex_lines_len = 0;
    store.scratch.grid_items_len = 0;
    store.scratch.grid_tracks_len = 0;
    store.scratch.oof_len = 0;
    store.unrounded_pos[root.idx()] = .{ 0, 0 };

    const root_input: LayoutInput = .{
        .known_width = null,
        .known_height = null,
        .parent_width = viewport_w,
        .parent_height = viewport_h,
        .avail_width = .{ .definite = viewport_w },
        .avail_height = .{ .definite = viewport_h },
        .run_mode = .perform_layout,
    };

    // Fast path: when only a strictly fixed-size descendant mutated, keep the entire
    // ancestor spine cached and re-solve only the dirty boundary subtree(s).
    if (store.meta[root.idx()].has_descendant_dirty() and !store.meta[root.idx()].is_dirty()) {
        if (store.probe_root_descendant_cache(root, root_input)) |imm| {
            if (try_fast_solve_boundaries(store, root) or
                try resolve_dirty_descendants(store, root, env, measure_ctx))
            {
                return imm;
            }
        }
    }

    if (try push_or_resolve(store, root, root_input, true, false, env, measure_ctx)) |imm| {
        return imm;
    }
    var pending_result: ?LayoutOutput = null;

    while (store.scratch.work_len > 0) {
        const top_idx = store.scratch.work_len - 1;
        const frame = &store.scratch.work_stack[top_idx];
        const res = pending_result;
        pending_result = null;

        switch (frame.phase) {
            .flex => |*fs| {
                const step = try flex.step_flex(
                    store,
                    frame.slot,
                    frame.input,
                    fs,
                    env,
                    res,
                );
                switch (step) {
                    .push_child => |req| {
                        pending_result = try push_or_resolve(
                            store,
                            req.slot,
                            req.input,
                            req.is_containing_block,
                            req.cache_checked,
                            env,
                            measure_ctx,
                        );
                    },
                    .done => |out| {
                        const border = fs.border;
                        store.scratch.flex_items_len = frame.items_base;
                        store.scratch.flex_lines_len = frame.lines_base;

                        if (frame.is_containing_block and
                            frame.input.run_mode == .perform_layout and
                            store.scratch.oof_len > frame.oof_base)
                        {
                            frame.phase = .{
                                .oof_resolve = absolute.begin_oof(
                                    frame.oof_base,
                                    store.scratch.oof_len,
                                    border,
                                    out,
                                ),
                            };
                        } else {
                            store.store_node_cache(frame.slot, frame.input, out);
                            store.scratch.work_len -= 1;
                            if (store.scratch.work_len == 0) return out;
                            pending_result = out;
                        }
                    },
                }
            },

            .block => |*bs| {
                const step = try block.step_block(
                    store,
                    frame.slot,
                    frame.input,
                    bs,
                    env,
                    res,
                );
                switch (step) {
                    .push_child => |req| {
                        pending_result = try push_or_resolve(
                            store,
                            req.slot,
                            req.input,
                            req.is_containing_block,
                            false,
                            env,
                            measure_ctx,
                        );
                    },
                    .done => |out| {
                        const border = bs.border;
                        if (frame.is_containing_block and
                            frame.input.run_mode == .perform_layout and
                            store.scratch.oof_len > frame.oof_base)
                        {
                            frame.phase = .{
                                .oof_resolve = absolute.begin_oof(
                                    frame.oof_base,
                                    store.scratch.oof_len,
                                    border,
                                    out,
                                ),
                            };
                        } else {
                            store.store_node_cache(frame.slot, frame.input, out);
                            store.scratch.work_len -= 1;
                            if (store.scratch.work_len == 0) return out;
                            pending_result = out;
                        }
                    },
                }
            },
            .grid => |*gs| {
                const step = try grid.step_grid(
                    store,
                    frame.slot,
                    frame.input,
                    gs,
                    env,
                    res,
                );
                switch (step) {
                    .push_child => |req| {
                        pending_result = try push_or_resolve(
                            store,
                            req.slot,
                            req.input,
                            req.is_containing_block,
                            false,
                            env,
                            measure_ctx,
                        );
                    },
                    .done => |out| {
                        const border = gs.border;
                        store.scratch.grid_items_len = frame.grid_items_base;
                        store.scratch.grid_tracks_len = frame.grid_tracks_base;

                        if (frame.is_containing_block and
                            frame.input.run_mode == .perform_layout and
                            store.scratch.oof_len > frame.oof_base)
                        {
                            frame.phase = .{
                                .oof_resolve = absolute.begin_oof(
                                    frame.oof_base,
                                    store.scratch.oof_len,
                                    border,
                                    out,
                                ),
                            };
                        } else {
                            store.store_node_cache(frame.slot, frame.input, out);
                            store.scratch.work_len -= 1;
                            if (store.scratch.work_len == 0) return out;
                            pending_result = out;
                        }
                    },
                }
            },

            .oof_resolve => |*os| {
                const step = absolute.step_oof(store, os, env, res);
                switch (step) {
                    .push_child => |req| {
                        pending_result = try push_or_resolve(
                            store,
                            req.slot,
                            req.input,
                            req.is_containing_block,
                            false,
                            env,
                            measure_ctx,
                        );
                    },
                    .done => |out| {
                        store.scratch.oof_len = frame.oof_base;
                        store.store_node_cache(frame.slot, frame.input, out);
                        store.scratch.work_len -= 1;
                        if (store.scratch.work_len == 0) return out;
                        pending_result = out;
                    },
                }
            },
        }
    }

    return .{};
}

fn resolve_dirty_descendants(
    store: *LayoutStore,
    root: SlotId,
    env: LayoutEnv,
    measure_ctx: ?MeasureCtx,
) SolveError!bool {
    var stack: [64]SlotId = undefined;
    var sp: usize = 1;
    stack[0] = root;

    while (sp > 0) {
        sp -= 1;
        const cur = stack[sp];
        const cur_idx = cur.idx();
        store.meta[cur_idx].set_flag(store_mod.SlotMeta.FLAG_DESCENDANT_DIRTY, false);
        const cur_sz = store.unrounded_size[cur_idx];

        for (store.children_of(cur)) |child| {
            const c_idx = child.idx();
            const c_meta = store.meta[c_idx];
            if (!c_meta.has_descendant_dirty() and !c_meta.is_dirty()) continue;
            if (c_meta.is_dirty()) {
                store.meta[c_idx].set_flag(store_mod.SlotMeta.FLAG_DESCENDANT_DIRTY, false);
                if (try_fast_solve_single_leaf(store, child)) continue;
                const prev_pos = store.unrounded_pos[c_idx];
                const prev_sz = store.unrounded_size[c_idx];
                try solve_subtree_at(
                    store,
                    child,
                    .{
                        .known_width = prev_sz[0],
                        .known_height = prev_sz[1],
                        .parent_width = cur_sz[0],
                        .parent_height = cur_sz[1],
                        .avail_width = .{ .definite = prev_sz[0] },
                        .avail_height = .{ .definite = prev_sz[1] },
                        .run_mode = .perform_layout,
                    },
                    env,
                    measure_ctx,
                );
                store.unrounded_pos[c_idx] = prev_pos;
            } else {
                if (sp >= stack.len) {
                    store.invalidate_all_node_caches();
                    return false;
                }
                stack[sp] = child;
                sp += 1;
            }
        }
    }
    return true;
}
fn try_fast_solve_boundaries(store: *LayoutStore, root: SlotId) bool {
    if (store.dirty_boundary_overflow or store.dirty_boundary_len == 0) return false;
    var all_ok = true;
    for (store.dirty_boundaries[0..store.dirty_boundary_len]) |b_slot| {
        const b_idx = b_slot.idx();
        if (!store.meta[b_idx].is_dirty()) continue;
        if (!try_fast_solve_single_leaf(store, b_slot)) {
            all_ok = false;
        }
    }
    if (all_ok) {
        store.meta[root.idx()].set_flag(store_mod.SlotMeta.FLAG_DESCENDANT_DIRTY, false);
        store.dirty_boundary_len = 0;
    }
    return all_ok;
}

fn try_fast_solve_single_leaf(store: *LayoutStore, parent: SlotId) bool {
    const p_idx = parent.idx();
    const children = store.children_of(parent);
    if (children.len != 1) return false;
    const p_s = store.styles[p_idx];
    if (p_s.box_flags.display != .flex or
        p_s.box_flags.position != .static or
        p_s.box_flags.wrap != .no_wrap or
        (p_s.box_flags.direction != .row and p_s.box_flags.direction != .column) or
        p_s.cold_index != .none or
        p_s.align_flags.justify_content != .flex_start or
        p_s.align_flags.align_items != .flex_start)
    {
        return false;
    }
    if (p_s.pad_f16[0] != 0 or p_s.pad_f16[1] != 0 or
        p_s.pad_f16[2] != 0 or p_s.pad_f16[3] != 0)
    {
        return false;
    }
    const leaf = children[0];
    const l_idx = leaf.idx();
    const l_meta = store.meta[l_idx];
    if (l_meta.child_len() != 0 or l_meta.is_display_none() or l_meta.has_measure()) {
        return false;
    }
    const l_s = store.styles[l_idx];
    if (l_s.box_flags.display == .grid or
        l_s.box_flags.position != .static or
        l_s.cold_index != .none or
        l_s.flex_grow_f16 != 0 or
        l_s.flex_shrink_f16 != 0 or
        l_s.align_flags.basis_is_zero or
        (l_s.align_flags.align_self != .auto and l_s.align_flags.align_self != .flex_start) or
        l_s.len_tags.width != .px or
        l_s.len_tags.height != .px or
        (l_s.len_tags.min_w != .auto and (l_s.len_tags.min_w != .px or l_s.min_w_f16 != 0)) or
        (l_s.len_tags.min_h != .auto and (l_s.len_tags.min_h != .px or l_s.min_h_f16 != 0)) or
        l_s.len_tags.max_w != .auto or
        l_s.len_tags.max_h != .auto)
    {
        return false;
    }
    if (l_s.pad_f16[0] != 0 or l_s.pad_f16[1] != 0 or
        l_s.pad_f16[2] != 0 or l_s.pad_f16[3] != 0)
    {
        return false;
    }
    if (!std.math.isFinite(l_s.width_val) or !std.math.isFinite(l_s.height_val)) {
        return false;
    }
    const lw = @max(@as(f32, 0), l_s.width_val);
    const lh = @max(@as(f32, 0), l_s.height_val);
    const prev_sz = store.unrounded_size[p_idx];

    store.unrounded_pos[l_idx] = .{ 0, 0 };
    store.unrounded_size[l_idx] = .{ lw, lh };
    store.unrounded_inset[l_idx] = .{ 0, 0, 0, 0 };
    store.box_extras[l_idx] = .{
        .content_width = lw,
        .content_height = lh,
        .first_baseline = std.math.nan(f32),
        .flags = 0,
    };
    store.meta[l_idx].set_flag(store_mod.SlotMeta.FLAG_DIRTY, false);

    store.unrounded_inset[p_idx] = .{ 0, 0, 0, 0 };
    store.box_extras[p_idx] = .{
        .content_width = @max(prev_sz[0], lw),
        .content_height = @max(prev_sz[1], lh),
        .first_baseline = lh,
        .flags = 0,
    };
    store.caches[p_idx].final_entry.first_baseline = lh;
    store.meta[p_idx].set_flag(store_mod.SlotMeta.FLAG_DIRTY, false);
    store.meta[p_idx].set_flag(store_mod.SlotMeta.FLAG_DESCENDANT_DIRTY, false);
    store.solved_nodes_last_frame += 1;
    return true;
}

fn solve_subtree_at(
    store: *LayoutStore,
    root: SlotId,
    root_input: LayoutInput,
    env: LayoutEnv,
    measure_ctx: ?MeasureCtx,
) SolveError!void {
    store.scratch.work_len = 0;
    store.scratch.flex_items_len = 0;
    store.scratch.flex_lines_len = 0;
    store.scratch.grid_items_len = 0;
    store.scratch.grid_tracks_len = 0;
    store.scratch.oof_len = 0;

    if (try push_or_resolve(store, root, root_input, true, true, env, measure_ctx)) |_| {
        return;
    }

    var pending_result: ?LayoutOutput = null;
    while (store.scratch.work_len > 0) {
        const top_idx = store.scratch.work_len - 1;
        const frame = &store.scratch.work_stack[top_idx];
        const res = pending_result;
        pending_result = null;

        switch (frame.phase) {
            .flex => |*fs| {
                const step = try flex.step_flex(store, frame.slot, frame.input, fs, env, res);
                switch (step) {
                    .push_child => |req| {
                        pending_result = try push_or_resolve(
                            store,
                            req.slot,
                            req.input,
                            req.is_containing_block,
                            req.cache_checked,
                            env,
                            measure_ctx,
                        );
                    },
                    .done => |out| {
                        const border = fs.border;
                        store.scratch.flex_items_len = frame.items_base;
                        store.scratch.flex_lines_len = frame.lines_base;
                        if (frame.is_containing_block and
                            frame.input.run_mode == .perform_layout and
                            store.scratch.oof_len > frame.oof_base)
                        {
                            frame.phase = .{
                                .oof_resolve = absolute.begin_oof(
                                    frame.oof_base,
                                    store.scratch.oof_len,
                                    border,
                                    out,
                                ),
                            };
                        } else {
                            store.store_node_cache(frame.slot, frame.input, out);
                            store.scratch.work_len -= 1;
                            if (store.scratch.work_len == 0) return;
                            pending_result = out;
                        }
                    },
                }
            },
            .block => |*bs| {
                const step = try block.step_block(store, frame.slot, frame.input, bs, env, res);
                switch (step) {
                    .push_child => |req| {
                        pending_result = try push_or_resolve(
                            store,
                            req.slot,
                            req.input,
                            req.is_containing_block,
                            false,
                            env,
                            measure_ctx,
                        );
                    },
                    .done => |out| {
                        const border = bs.border;
                        if (frame.is_containing_block and
                            frame.input.run_mode == .perform_layout and
                            store.scratch.oof_len > frame.oof_base)
                        {
                            frame.phase = .{
                                .oof_resolve = absolute.begin_oof(
                                    frame.oof_base,
                                    store.scratch.oof_len,
                                    border,
                                    out,
                                ),
                            };
                        } else {
                            store.store_node_cache(frame.slot, frame.input, out);
                            store.scratch.work_len -= 1;
                            if (store.scratch.work_len == 0) return;
                            pending_result = out;
                        }
                    },
                }
            },
            .grid => |*gs| {
                const step = try grid.step_grid(store, frame.slot, frame.input, gs, env, res);
                switch (step) {
                    .push_child => |req| {
                        pending_result = try push_or_resolve(
                            store,
                            req.slot,
                            req.input,
                            req.is_containing_block,
                            false,
                            env,
                            measure_ctx,
                        );
                    },
                    .done => |out| {
                        const border = gs.border;
                        store.scratch.grid_items_len = frame.grid_items_base;
                        store.scratch.grid_tracks_len = frame.grid_tracks_base;
                        if (frame.is_containing_block and
                            frame.input.run_mode == .perform_layout and
                            store.scratch.oof_len > frame.oof_base)
                        {
                            frame.phase = .{
                                .oof_resolve = absolute.begin_oof(
                                    frame.oof_base,
                                    store.scratch.oof_len,
                                    border,
                                    out,
                                ),
                            };
                        } else {
                            store.store_node_cache(frame.slot, frame.input, out);
                            store.scratch.work_len -= 1;
                            if (store.scratch.work_len == 0) return;
                            pending_result = out;
                        }
                    },
                }
            },
            .oof_resolve => |*os| {
                const step = absolute.step_oof(store, os, env, res);
                switch (step) {
                    .push_child => |req| {
                        pending_result = try push_or_resolve(
                            store,
                            req.slot,
                            req.input,
                            req.is_containing_block,
                            false,
                            env,
                            measure_ctx,
                        );
                    },
                    .done => |out| {
                        store.scratch.oof_len = frame.oof_base;
                        store.store_node_cache(frame.slot, frame.input, out);
                        store.scratch.work_len -= 1;
                        if (store.scratch.work_len == 0) return;
                        pending_result = out;
                    },
                }
            },
        }
    }
}

/// Runs the iterative layout solver followed by cumulative device-pixel snapping (`round_tree`).
pub fn solve(
    store: *LayoutStore,
    root: SlotId,
    viewport_w: f32,
    viewport_h: f32,
    env: LayoutEnv,
    measure_ctx: ?MeasureCtx,
) SolveError!LayoutOutput {
    const out = try solve_unrounded(store, root, viewport_w, viewport_h, env, measure_ctx);
    try snap.round_tree(store, root, env);
    return out;
}

fn push_or_resolve(
    store: *LayoutStore,
    slot: SlotId,
    input: LayoutInput,
    is_containing_block: bool,
    cache_checked: bool,
    env: LayoutEnv,
    measure_ctx: ?MeasureCtx,
) SolveError!?LayoutOutput {
    const idx = slot.idx();
    const meta = store.meta[idx];

    if (meta.is_display_none()) {
        if (input.run_mode == .perform_layout) {
            intr.zero_display_none(store, slot);
        }
        return LayoutOutput{};
    }

    if (!cache_checked) {
        if (store.probe_node_cache(slot, input)) |cached| {
            return cached;
        }
    }

    store.solved_nodes_last_frame += 1;

    const display = store.styles[idx].box_flags.display;
    if (meta.child_len() == 0 and (display != .grid or meta.has_measure())) {
        const out = intr.compute_leaf(store, slot, input, env, measure_ctx);
        store.store_node_cache(slot, input, out);
        return out;
    }

    if (store.scratch.work_len >= store.scratch.work_stack.len) {
        return error.CapacityExceeded;
    }

    const items_base = store.scratch.flex_items_len;
    const lines_base = store.scratch.flex_lines_len;
    const grid_items_base = store.scratch.grid_items_len;
    const grid_tracks_base = store.scratch.grid_tracks_len;
    const oof_base = store.scratch.oof_len;

    const phase: store_mod.FramePhase = switch (display) {
        .flex => .{ .flex = try flex.begin_flex(store, slot, input, env) },
        .block => .{ .block = block.begin_block(store, slot, input, env) },
        .grid => .{ .grid = try grid.begin_grid(store, slot, input, is_containing_block, env) },
        .none => unreachable,
    };

    store.scratch.work_stack[store.scratch.work_len] = .{
        .slot = slot,
        .input = input,
        .is_containing_block = is_containing_block,
        .items_base = items_base,
        .lines_base = lines_base,
        .grid_items_base = grid_items_base,
        .grid_tracks_base = grid_tracks_base,
        .oof_base = oof_base,
        .phase = phase,
    };
    store.scratch.work_len += 1;
    return null;
}
