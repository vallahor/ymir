//! Iterative CSS Block flow solver (`display: .block`): vertical stacking, auto-width fill,
//! horizontal `auto` margin centering, adjacent-sibling vertical margin collapsing (parent/child
//! margin collapse is intentionally omitted so every block acts as a local margin boundary), and
//! OOF queueing.
//! Pure L2: imports only `std`, `style.zig`, `store.zig`, and `intrinsic.zig`.

const std = @import("std");
const st = @import("style.zig");
const store_mod = @import("store.zig");
const intr = @import("intrinsic.zig");

pub const LayoutEnv = st.LayoutEnv;
pub const LayoutStore = store_mod.LayoutStore;
pub const SlotId = store_mod.SlotId;
pub const LayoutInput = store_mod.LayoutInput;
pub const LayoutOutput = store_mod.LayoutOutput;
pub const BlockState = store_mod.BlockState;
pub const StoreError = store_mod.StoreError;

pub const BlockStep = union(enum) {
    done: LayoutOutput,
    push_child: struct {
        slot: SlotId,
        input: LayoutInput,
        is_containing_block: bool,
    },
};

/// CSS 2.2 §8.3.1 margin collapsing between two adjacent vertical margins.
pub inline fn collapse_margins(a: f32, b: f32) f32 {
    if (a >= 0 and b >= 0) return @max(a, b);
    if (a <= 0 and b <= 0) return @min(a, b);
    return a + b;
}

pub fn begin_block(
    store: *LayoutStore,
    slot: SlotId,
    input: LayoutInput,
    env: LayoutEnv,
) BlockState {
    const d = store.decode_style(slot);
    const inset = intr.resolve_inset(d, input.parent_width, env);
    const border = intr.resolve_border(d, input.parent_width, env);
    const h_inset = inset[0] + inset[2];
    const v_inset = inset[1] + inset[3];

    const min_w = intr.resolve_min_border_box(
        d.min_width,
        input.parent_width,
        h_inset,
        d.box_sizing,
        env,
    );
    const max_w = intr.resolve_max_border_box(
        d.max_width,
        input.parent_width,
        h_inset,
        d.box_sizing,
        env,
    );
    const min_h = intr.resolve_min_border_box(
        d.min_height,
        input.parent_height,
        v_inset,
        d.box_sizing,
        env,
    );
    const max_h = intr.resolve_max_border_box(
        d.max_height,
        input.parent_height,
        v_inset,
        d.box_sizing,
        env,
    );

    const style_w = intr.resolve_dim_border_box(
        d.width,
        input.parent_width,
        h_inset,
        d.box_sizing,
        env,
    );
    const style_h = intr.resolve_dim_border_box(
        d.height,
        input.parent_height,
        v_inset,
        d.box_sizing,
        env,
    );

    var w_opt: ?f32 = input.known_width orelse style_w;
    var h_opt: ?f32 = input.known_height orelse style_h;

    // A block container with `width: auto` fills definite available width.
    if (w_opt == null and d.width == .auto) {
        if (input.avail_width.into_option()) |aw| {
            w_opt = aw;
        }
    }

    if (d.aspect_ratio != null) {
        const pair = intr.apply_aspect_ratio(
            w_opt,
            h_opt,
            d.aspect_ratio,
            h_inset,
            v_inset,
            d.box_sizing,
        );
        w_opt = pair.w;
        h_opt = pair.h;
    }

    const definite_w: ?f32 = if (w_opt) |w| intr.clamp_min_max(w, min_w, max_w) else null;
    const definite_h: ?f32 = if (h_opt) |h| intr.clamp_min_max(h, min_h, max_h) else null;

    const avail_inner_w: store_mod.AvailableSpace = if (definite_w) |dw|
        .{ .definite = @max(0, dw - h_inset) }
    else switch (d.width) {
        .min_content => .min_content,
        .max_content => .max_content,
        else => input.avail_width.sub_or_zero(h_inset),
    };
    const avail_inner_h: store_mod.AvailableSpace = if (definite_h) |dh|
        .{ .definite = @max(0, dh - v_inset) }
    else
        input.avail_height.sub_or_zero(v_inset);

    const inner_w_definite = definite_w != null;
    const resolved_inner_w: f32 = if (definite_w) |dw| @max(0, dw - h_inset) else 0;

    const stage: store_mod.BlockStage = if (input.run_mode == .compute_size or !inner_w_definite)
        .measure_children
    else
        .layout_children;

    return .{
        .stage = stage,
        .child_cursor = 0,
        .inset = inset,
        .border = border,
        .definite_w = definite_w,
        .definite_h = definite_h,
        .min_w = min_w,
        .max_w = max_w,
        .min_h = min_h,
        .max_h = max_h,
        .avail_inner_w = avail_inner_w,
        .avail_inner_h = avail_inner_h,
        .resolved_inner_w = resolved_inner_w,
        .inner_w_definite = inner_w_definite,
        .cursor_y = inset[1],
        .contain_size = d.contain_size,
    };
}

pub fn step_block(
    store: *LayoutStore,
    slot: SlotId,
    input: LayoutInput,
    state: *BlockState,
    env: LayoutEnv,
    child_result: ?LayoutOutput,
) StoreError!BlockStep {
    const children = store.children_of(slot);
    const h_inset = state.inset[0] + state.inset[2];
    const v_inset = state.inset[1] + state.inset[3];

    if (state.contain_size and input.run_mode == .compute_size) {
        const fw = state.definite_w orelse intr.clamp_min_max(h_inset, state.min_w, state.max_w);
        const fh = state.definite_h orelse intr.clamp_min_max(v_inset, state.min_h, state.max_h);
        return .{
            .done = .{ .width = fw, .height = fh, .content_width = fw, .content_height = fh },
        };
    }

    // Consume result from the previously pushed child.
    if (child_result) |out| {
        const prev_idx = state.child_cursor - 1;
        const c_slot = children[prev_idx];

        if (state.stage == .measure_children) {
            const outer_w = out.width + state.pending_margin_l + state.pending_margin_r;
            state.max_child_w = @max(state.max_child_w, outer_w);
            state.cursor_y = state.pending_y + out.height;
            state.prev_margin_bottom = state.pending_margin_bottom;
            state.has_prev_flow = true;
            if (std.math.isNan(state.first_baseline)) {
                const cb = if (!std.math.isNan(out.first_baseline))
                    out.first_baseline
                else
                    out.height;
                state.first_baseline = state.pending_y + cb;
            }
        } else {
            // layout_children: finalize horizontal position with auto margins.
            const rem_x = state.resolved_inner_w - out.width;
            const x_off = if (state.pending_auto_l and state.pending_auto_r)
                @max(0, rem_x) * 0.5
            else if (state.pending_auto_l)
                @max(0, rem_x - state.pending_margin_r)
            else
                state.pending_margin_l;
            const cx = state.inset[0] + x_off;
            const cy = state.pending_y;
            store.unrounded_pos[c_slot.idx()] = .{ cx, cy };

            // Bubble escaping OOF entries from non-positioned children.
            if (store.styles[c_slot.idx()].box_flags.position == .static and
                store.scratch.oof_len > state.child_oof_base)
            {
                for (store.scratch.oof_queue[state.child_oof_base..store.scratch.oof_len]) |*oof| {
                    oof.parent_offset_x += cx;
                    oof.parent_offset_y += cy;
                }
            }

            const child_ext_w = if (state.pending_overflow_x == .visible)
                @max(out.width, out.content_width)
            else
                out.width;
            const child_ext_h = if (state.pending_overflow_y == .visible)
                @max(out.height, out.content_height)
            else
                out.height;
            state.content_w = @max(state.content_w, cx + child_ext_w + state.inset[2]);
            state.content_h = @max(state.content_h, cy + child_ext_h + state.inset[3]);

            state.cursor_y = cy + out.height;
            state.prev_margin_bottom = state.pending_margin_bottom;
            state.has_prev_flow = true;
            if (std.math.isNan(state.first_baseline)) {
                const cb = if (!std.math.isNan(out.first_baseline))
                    out.first_baseline
                else
                    out.height;
                state.first_baseline = cy + cb;
            }
        }
    }

    while (true) {
        if (state.child_cursor >= children.len) {
            if (state.stage == .measure_children) {
                const resolved_w = state.definite_w orelse intr.clamp_min_max(
                    state.max_child_w + h_inset,
                    state.min_w,
                    state.max_w,
                );
                const flow_h = if (state.has_prev_flow)
                    state.cursor_y + state.prev_margin_bottom + state.inset[3]
                else
                    v_inset;
                const resolved_h = state.definite_h orelse intr.clamp_min_max(
                    flow_h,
                    state.min_h,
                    state.max_h,
                );

                if (input.run_mode == .compute_size) {
                    return .{
                        .done = .{
                            .width = resolved_w,
                            .height = resolved_h,
                            .content_width = resolved_w,
                            .content_height = resolved_h,
                            .first_baseline = state.first_baseline,
                        },
                    };
                }

                // Switch to layout_children now that container inner width is known.
                state.resolved_inner_w = @max(0, resolved_w - h_inset);
                state.inner_w_definite = true;
                state.definite_w = resolved_w;
                state.stage = .layout_children;
                state.child_cursor = 0;
                state.cursor_y = state.inset[1];
                state.prev_margin_bottom = 0;
                state.has_prev_flow = false;
                state.content_w = 0;
                state.content_h = 0;
                state.first_baseline = std.math.nan(f32);
                continue;
            }

            // Finished layout_children.
            const final_w = state.definite_w orelse intr.clamp_min_max(
                state.max_child_w + h_inset,
                state.min_w,
                state.max_w,
            );
            const flow_h = if (state.has_prev_flow)
                state.cursor_y + state.prev_margin_bottom + state.inset[3]
            else
                v_inset;
            const final_h = state.definite_h orelse intr.clamp_min_max(
                flow_h,
                state.min_h,
                state.max_h,
            );
            const cw = @max(final_w, state.content_w);
            const ch = @max(final_h, state.content_h);

            const idx = slot.idx();
            store.unrounded_size[idx] = .{ final_w, final_h };
            store.unrounded_inset[idx] = state.inset;
            store.box_extras[idx] = .{
                .content_width = cw,
                .content_height = ch,
                .first_baseline = state.first_baseline,
                .flags = 0,
            };

            return .{
                .done = .{
                    .width = final_w,
                    .height = final_h,
                    .content_width = cw,
                    .content_height = ch,
                    .first_baseline = state.first_baseline,
                },
            };
        }

        const c_slot = children[state.child_cursor];
        state.child_cursor += 1;

        if (store.meta[c_slot.idx()].is_display_none()) {
            if (state.stage == .layout_children) {
                intr.zero_display_none(store, c_slot);
            }
            continue;
        }

        const cd = store.decode_style(c_slot);
        if (cd.position == .absolute) {
            if (state.stage == .layout_children) {
                if (store.scratch.oof_len >= store.scratch.oof_queue.len) {
                    return error.CapacityExceeded;
                }
                const static_y = if (state.has_prev_flow)
                    state.cursor_y + state.prev_margin_bottom
                else
                    state.cursor_y;
                store.scratch.oof_queue[store.scratch.oof_len] = .{
                    .slot = c_slot,
                    .parent_offset_x = 0,
                    .parent_offset_y = 0,
                    .static_local_x = state.inset[0],
                    .static_local_y = static_y,
                };
                store.scratch.oof_len += 1;
            }
            continue;
        }

        const parent_w_opt: ?f32 = if (state.inner_w_definite) state.resolved_inner_w else null;
        const parent_h_opt: ?f32 = if (state.definite_h) |dh| @max(0, dh - v_inset) else null;

        const ml = cd.margin.left.resolve_or_zero(parent_w_opt, env);
        const mr = cd.margin.right.resolve_or_zero(parent_w_opt, env);
        const mt = cd.margin.top.resolve_or_zero(parent_w_opt, env);
        const mb = cd.margin.bottom.resolve_or_zero(parent_w_opt, env);

        const c_y = if (state.has_prev_flow)
            state.cursor_y + collapse_margins(state.prev_margin_bottom, mt)
        else
            state.cursor_y + mt;

        const c_inset = intr.resolve_inset(cd, parent_w_opt, env);
        const c_h_inset = c_inset[0] + c_inset[2];
        const c_min_w = intr.resolve_min_border_box(
            cd.min_width,
            parent_w_opt,
            c_h_inset,
            cd.box_sizing,
            env,
        );
        const c_max_w = intr.resolve_max_border_box(
            cd.max_width,
            parent_w_opt,
            c_h_inset,
            cd.box_sizing,
            env,
        );
        const c_style_w = intr.resolve_dim_border_box(
            cd.width,
            parent_w_opt,
            c_h_inset,
            cd.box_sizing,
            env,
        );

        var child_known_w: ?f32 = if (c_style_w) |sw|
            intr.clamp_min_max(sw, c_min_w, c_max_w)
        else
            null;
        if (child_known_w == null and cd.width == .auto and state.inner_w_definite) {
            const fill = @max(0, state.resolved_inner_w - ml - mr);
            child_known_w = intr.clamp_min_max(fill, c_min_w, c_max_w);
        }

        state.pending_y = c_y;
        state.pending_margin_bottom = mb;
        state.pending_margin_l = ml;
        state.pending_margin_r = mr;
        state.pending_auto_l = cd.margin.left.is_auto();
        state.pending_auto_r = cd.margin.right.is_auto();
        state.pending_overflow_x = cd.overflow_x;
        state.pending_overflow_y = cd.overflow_y;
        state.child_oof_base = store.scratch.oof_len;

        const child_avail_w: store_mod.AvailableSpace = if (child_known_w) |kw|
            .{ .definite = kw }
        else
            state.avail_inner_w.sub_or_zero(ml + mr);

        const child_run: store_mod.RunMode = if (state.stage == .layout_children)
            .perform_layout
        else
            .compute_size;

        return .{
            .push_child = .{
                .slot = c_slot,
                .input = .{
                    .known_width = child_known_w,
                    .known_height = null,
                    .parent_width = parent_w_opt,
                    .parent_height = parent_h_opt,
                    .avail_width = child_avail_w,
                    .avail_height = state.avail_inner_h,
                    .run_mode = child_run,
                },
                .is_containing_block = cd.position != .static,
            },
        };
    }
}
