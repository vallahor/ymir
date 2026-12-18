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
