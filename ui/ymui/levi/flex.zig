//! Iterative CSS Flexbox Level 1 solver (`display: .flex`):
//! row/col/row_reverse/col_reverse, weighted grow/shrink freeze loop, flex_basis,
//! flex_wrap + align_content, justify space-between/around/evenly, align_items/align_self
//! stretch & baseline, auto margins, aspect_ratio, overflow content sizing, and OOF queueing.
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
pub const AvailableSpace = store_mod.AvailableSpace;
pub const FlexState = store_mod.FlexState;
pub const FlexItem = store_mod.FlexItem;
pub const FlexLine = store_mod.FlexLine;
pub const StoreError = store_mod.StoreError;

pub const FlexStep = union(enum) {
    done: LayoutOutput,
    push_child: struct {
        slot: SlotId,
        input: LayoutInput,
        is_containing_block: bool,
        cache_checked: bool = false,
    },
};

inline fn resolve_hot_dim_opt(
    tag: st.InlineDimTag,
    val: f32,
    parent_dim: ?f32,
    inset_sum: f32,
    bs: st.BoxSizing,
) ?f32 {
    return switch (tag) {
        .auto, .cold => null,
        .px => intr.to_border_box(val, inset_sum, bs),
        .percent => if (parent_dim) |p|
            intr.to_border_box(p * val, inset_sum, bs)
        else
            null,
    };
}

pub fn begin_flex(
    store: *LayoutStore,
    slot: SlotId,
    input: LayoutInput,
    env: LayoutEnv,
) StoreError!FlexState {
    const d = store.decode_style(slot);
    const is_row = d.direction == .row or d.direction == .row_reverse;
    const is_reverse = d.direction == .row_reverse or d.direction == .column_reverse;
    const is_wrap = d.flex_wrap != .no_wrap;
    const is_wrap_reverse = d.flex_wrap == .wrap_reverse;

    const inset = intr.resolve_inset(d, input.parent_width, env);
    const border = intr.resolve_border(d, input.parent_width, env);
    const h_inset = inset[0] + inset[2];
    const v_inset = inset[1] + inset[3];
    const main_inset = if (is_row) h_inset else v_inset;
    const cross_inset = if (is_row) v_inset else h_inset;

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
    if (d.aspect_ratio != null) {
        const allow_w = w_opt != null or d.width == .auto;
        const allow_h = h_opt != null or d.height == .auto;
        if (allow_w and allow_h) {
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
    }

    const def_w: ?f32 = if (w_opt) |w| intr.clamp_min_max(w, min_w, max_w) else null;
    const def_h: ?f32 = if (h_opt) |h| intr.clamp_min_max(h, min_h, max_h) else null;

    const definite_main = if (is_row) def_w else def_h;
    const definite_cross = if (is_row) def_h else def_w;
    const min_main = if (is_row) min_w else min_h;
    const max_main = if (is_row) max_w else max_h;
    const min_cross = if (is_row) min_h else min_w;
    const max_cross = if (is_row) max_h else max_w;

    const style_main_dim = if (is_row) d.width else d.height;
    const style_cross_dim = if (is_row) d.height else d.width;
    const style_main_is_min = style_main_dim == .min_content;
    const style_main_is_max = style_main_dim == .max_content;

    const in_avail_main = if (is_row) input.avail_width else input.avail_height;
    const in_avail_cross = if (is_row) input.avail_height else input.avail_width;

    const avail_main: AvailableSpace = if (style_main_is_min)
        .min_content
    else if (style_main_is_max)
        .max_content
    else if (definite_main) |dm|
        .{ .definite = @max(0, dm - main_inset) }
    else blk: {
        var am = in_avail_main.sub_or_zero(main_inset);
        if (std.math.isFinite(max_main)) {
            const cap = @max(0, max_main - main_inset);
            am = switch (am) {
                .definite => |v| .{ .definite = @min(v, cap) },
                .max_content => .{ .definite = cap },
                .min_content => .min_content,
            };
        }
        break :blk am;
    };

    const avail_cross: AvailableSpace = if (style_cross_dim == .min_content)
        .min_content
    else if (style_cross_dim == .max_content)
        .max_content
    else if (definite_cross) |dc|
        .{ .definite = @max(0, dc - cross_inset) }
    else blk: {
        var ac = in_avail_cross.sub_or_zero(cross_inset);
        if (std.math.isFinite(max_cross)) {
            const cap = @max(0, max_cross - cross_inset);
            ac = switch (ac) {
                .definite => |v| .{ .definite = @min(v, cap) },
                .max_content => .{ .definite = cap },
                .min_content => .min_content,
            };
        }
        break :blk ac;
    };

    const inner_w_opt: ?f32 = if (def_w) |dw| @max(0, dw - h_inset) else null;
    const inner_h_opt: ?f32 = if (def_h) |dh| @max(0, dh - v_inset) else null;
    const inner_main_opt: ?f32 = if (is_row) inner_w_opt else inner_h_opt;
    const inner_cross_opt: ?f32 = if (is_row) inner_h_opt else inner_w_opt;

    const gap_x = @max(0, d.gap_x.resolve_or_zero(inner_w_opt, env));
    const gap_y = @max(0, d.gap_y.resolve_or_zero(inner_h_opt, env));
    const gap_main = if (is_row) gap_x else gap_y;
    const gap_cross = if (is_row) gap_y else gap_x;

    const items_start = store.scratch.flex_items_len;
    const children = store.children_of(slot);
    var has_nonzero_order = false;
    var has_abs_children = false;

    for (children) |c_slot| {
        const c_idx = c_slot.idx();
        const c_meta = store.meta[c_idx];
        if (c_meta.is_display_none()) {
            if (input.run_mode == .perform_layout) {
                intr.zero_display_none(store, c_slot);
            }
            continue;
        }
        const c_hot = store.styles[c_idx];
        if (c_hot.box_flags.position == .absolute) {
            has_abs_children = true;
            continue;
        }

        if (store.scratch.flex_items_len >= store.scratch.flex_items.len) {
            return error.CapacityExceeded;
        }

        const is_empty_leaf = c_meta.child_len() == 0 and !c_meta.has_measure();

        if (c_hot.cold_index == .none and c_hot.flow_flags.pad_pct_mask == 0) {
            const c_h_inset = @max(0, @as(f32, @floatCast(c_hot.pad_f16[0]))) +
                @max(0, @as(f32, @floatCast(c_hot.pad_f16[1])));
            const c_v_inset = @max(0, @as(f32, @floatCast(c_hot.pad_f16[2]))) +
                @max(0, @as(f32, @floatCast(c_hot.pad_f16[3])));
            const c_main_inset = if (is_row) c_h_inset else c_v_inset;
            const c_cross_inset = if (is_row) c_v_inset else c_h_inset;
            const bs = c_hot.align_flags.box_sizing;
            const lt = c_hot.len_tags;

            const main_tag = if (is_row) lt.width else lt.height;
            const main_val = if (is_row) c_hot.width_val else c_hot.height_val;
            const cross_tag = if (is_row) lt.height else lt.width;
            const cross_val = if (is_row) c_hot.height_val else c_hot.width_val;
            const min_m_tag = if (is_row) lt.min_w else lt.min_h;
            const min_m_val: f32 = @floatCast(if (is_row) c_hot.min_w_f16 else c_hot.min_h_f16);
            const max_m_tag = if (is_row) lt.max_w else lt.max_h;
            const max_m_val: f32 = @floatCast(if (is_row) c_hot.max_w_f16 else c_hot.max_h_f16);
            const min_c_tag = if (is_row) lt.min_h else lt.min_w;
            const min_c_val: f32 = @floatCast(if (is_row) c_hot.min_h_f16 else c_hot.min_w_f16);
            const max_c_tag = if (is_row) lt.max_h else lt.max_w;
            const max_c_val: f32 = @floatCast(if (is_row) c_hot.max_h_f16 else c_hot.max_w_f16);

            const explicit_min_main = resolve_hot_dim_opt(
                min_m_tag,
                min_m_val,
                inner_main_opt,
                c_main_inset,
                bs,
            );
            const c_max_main = resolve_hot_dim_opt(
                max_m_tag,
                max_m_val,
                inner_main_opt,
                c_main_inset,
                bs,
            ) orelse std.math.inf(f32);
            const c_min_cross = resolve_hot_dim_opt(
                min_c_tag,
                min_c_val,
                inner_cross_opt,
                c_cross_inset,
                bs,
            ) orelse c_cross_inset;
            const c_max_cross = resolve_hot_dim_opt(
                max_c_tag,
                max_c_val,
                inner_cross_opt,
                c_cross_inset,
                bs,
            ) orelse std.math.inf(f32);
            const c_def_main = resolve_hot_dim_opt(
                main_tag,
                main_val,
                inner_main_opt,
                c_main_inset,
                bs,
            );
            const c_def_cross = resolve_hot_dim_opt(
                cross_tag,
                cross_val,
                inner_cross_opt,
                c_cross_inset,
                bs,
            );
            const overflow_main = if (is_row)
                c_hot.flow_flags.overflow_x
            else
                c_hot.flow_flags.overflow_y;
            const overflow_cross = if (is_row)
                c_hot.flow_flags.overflow_y
            else
                c_hot.flow_flags.overflow_x;

            var item: FlexItem = .{
                .slot = c_slot,
                .align_self = c_hot.align_flags.align_self.resolve(d.align_items),
                .overflow_main = overflow_main,
                .overflow_cross = overflow_cross,
                .cross_is_auto = cross_tag == .auto,
                .is_empty_leaf = is_empty_leaf,
                .flex_grow = @max(0, @as(f32, @floatCast(c_hot.flex_grow_f16))),
                .flex_shrink = @max(0, @as(f32, @floatCast(c_hot.flex_shrink_f16))),
                .min_main = explicit_min_main orelse c_main_inset,
                .max_main = c_max_main,
                .min_cross = c_min_cross,
                .max_cross = c_max_cross,
                .definite_cross = c_def_cross,
                .main_inset = c_main_inset,
                .cross_inset = c_cross_inset,
                .box_sizing = bs,
            };

            if (explicit_min_main == null and
                min_m_tag == .auto and overflow_main == .visible and !is_empty_leaf)
            {
                item.needs_min_content = true;
            }

            if (c_hot.align_flags.basis_is_zero) {
                item.flex_base_size = c_main_inset;
                item.needs_base_measure = false;
            } else if (c_def_main) |dm| {
                item.flex_base_size = dm;
                item.needs_base_measure = false;
            } else if (is_empty_leaf) {
                item.flex_base_size = c_main_inset;
                item.needs_base_measure = false;
            } else {
                item.needs_base_measure = true;
            }

            store.scratch.flex_items[store.scratch.flex_items_len] = item;
            store.scratch.flex_items_len += 1;
            continue;
        }

        const cd = store.decode_style(c_slot);

        const c_inset = intr.resolve_inset(cd, inner_w_opt, env);
        const c_h_inset = c_inset[0] + c_inset[2];
        const c_v_inset = c_inset[1] + c_inset[3];
        const c_main_inset = if (is_row) c_h_inset else c_v_inset;
        const c_cross_inset = if (is_row) c_v_inset else c_h_inset;

        const ml = cd.margin.left.resolve_or_zero(inner_w_opt, env);
        const mr = cd.margin.right.resolve_or_zero(inner_w_opt, env);
        const mt = cd.margin.top.resolve_or_zero(inner_w_opt, env);
        const mb = cd.margin.bottom.resolve_or_zero(inner_w_opt, env);

        const c_main_dim = if (is_row) cd.width else cd.height;
        const c_cross_dim = if (is_row) cd.height else cd.width;
        const c_min_main_dim = if (is_row) cd.min_width else cd.min_height;
        const c_max_main_dim = if (is_row) cd.max_width else cd.max_height;
        const c_min_cross_dim = if (is_row) cd.min_height else cd.min_width;
        const c_max_cross_dim = if (is_row) cd.max_height else cd.max_width;

        const explicit_min_main = intr.resolve_dim_border_box(
            c_min_main_dim,
            inner_main_opt,
            c_main_inset,
            cd.box_sizing,
            env,
        );
        const c_max_main = intr.resolve_max_border_box(
            c_max_main_dim,
            inner_main_opt,
            c_main_inset,
            cd.box_sizing,
            env,
        );
        const c_min_cross = intr.resolve_min_border_box(
            c_min_cross_dim,
            inner_cross_opt,
            c_cross_inset,
            cd.box_sizing,
            env,
        );
        const c_max_cross = intr.resolve_max_border_box(
            c_max_cross_dim,
            inner_cross_opt,
            c_cross_inset,
            cd.box_sizing,
            env,
        );

        const c_def_main = intr.resolve_dim_border_box(
            c_main_dim,
            inner_main_opt,
            c_main_inset,
            cd.box_sizing,
            env,
        );
        const c_def_cross = intr.resolve_dim_border_box(
            c_cross_dim,
            inner_cross_opt,
            c_cross_inset,
            cd.box_sizing,
            env,
        );

        const overflow_main = if (is_row) cd.overflow_x else cd.overflow_y;
        const overflow_cross = if (is_row) cd.overflow_y else cd.overflow_x;

        var item: FlexItem = .{
            .slot = c_slot,
            .order = cd.order,
            .align_self = cd.align_self.resolve(d.align_items),
            .overflow_main = overflow_main,
            .overflow_cross = overflow_cross,
            .main_auto_start = if (is_row) cd.margin.left.is_auto() else cd.margin.top.is_auto(),
            .main_auto_end = if (is_row) cd.margin.right.is_auto() else cd.margin.bottom.is_auto(),
            .cross_auto_start = if (is_row) cd.margin.top.is_auto() else cd.margin.left.is_auto(),
            .cross_auto_end = if (is_row) cd.margin.bottom.is_auto() else cd.margin.right.is_auto(),
            .cross_is_auto = c_cross_dim == .auto,
            .is_empty_leaf = is_empty_leaf,
            .margin_main_start = if (is_row) ml else mt,
            .margin_main_end = if (is_row) mr else mb,
            .margin_cross_start = if (is_row) mt else ml,
            .margin_cross_end = if (is_row) mb else mr,
            .flex_grow = @max(0, cd.flex_grow),
            .flex_shrink = @max(0, cd.flex_shrink),
            .min_main = explicit_min_main orelse c_main_inset,
            .max_main = c_max_main,
            .min_cross = c_min_cross,
            .max_cross = c_max_cross,
            .definite_cross = c_def_cross,
            .main_inset = c_main_inset,
            .cross_inset = c_cross_inset,
            .aspect_ratio = cd.aspect_ratio,
            .box_sizing = cd.box_sizing,
        };

        if (cd.order != 0) has_nonzero_order = true;

        // Automatic minimum size (CSS Flexbox §4.5):
        // Explicit min_main or non-visible overflow skips probing min_content.
        if (explicit_min_main == null and
            (c_min_main_dim == .min_content or
                (c_min_main_dim == .auto and overflow_main == .visible and !is_empty_leaf)))
        {
            item.needs_min_content = true;
        }

        // Determine flex base size (CSS Flexbox §9.2).
        const basis_def = intr.resolve_dim_border_box(
            cd.flex_basis,
            inner_main_opt,
            c_main_inset,
            cd.box_sizing,
            env,
        );
        if (basis_def) |b| {
            item.flex_base_size = b;
            item.needs_base_measure = false;
        } else if (cd.flex_basis == .min_content) {
            if (is_empty_leaf) {
                item.flex_base_size = c_main_inset;
            } else {
                item.needs_base_measure = true;
                item.basis_is_min_content = true;
            }
        } else if (cd.flex_basis == .max_content) {
            if (is_empty_leaf) {
                item.flex_base_size = c_main_inset;
            } else {
                item.needs_base_measure = true;
            }
        } else if (c_def_main) |dm| {
            item.flex_base_size = dm;
            item.needs_base_measure = false;
        } else if (cd.aspect_ratio != null and c_def_cross != null) {
            const pair = if (is_row)
                intr.apply_aspect_ratio(
                    null,
                    c_def_cross,
                    cd.aspect_ratio,
                    c_h_inset,
                    c_v_inset,
                    cd.box_sizing,
                )
            else
                intr.apply_aspect_ratio(
                    c_def_cross,
                    null,
                    cd.aspect_ratio,
                    c_h_inset,
                    c_v_inset,
                    cd.box_sizing,
                );
            item.flex_base_size = (if (is_row) pair.w else pair.h) orelse c_main_inset;
            item.needs_base_measure = false;
        } else if (is_empty_leaf) {
            item.flex_base_size = c_main_inset;
            item.needs_base_measure = false;
        } else {
            item.needs_base_measure = true;
            if (c_main_dim == .min_content) item.basis_is_min_content = true;
        }

        store.scratch.flex_items[store.scratch.flex_items_len] = item;
        store.scratch.flex_items_len += 1;
    }

    const items_end = store.scratch.flex_items_len;
    if (has_nonzero_order and items_end > items_start + 1) {
        stable_sort_by_order(store.scratch.flex_items[items_start..items_end]);
    }

    return .{
        .stage = .measure_base,
        .item_cursor = items_start,
        .items_start = items_start,
        .items_end = items_end,
        .lines_start = store.scratch.flex_lines_len,
        .lines_end = store.scratch.flex_lines_len,
        .is_row = is_row,
        .is_reverse = is_reverse,
        .is_wrap = is_wrap,
        .is_wrap_reverse = is_wrap_reverse,
        .inset = inset,
        .border = border,
        .gap_main = gap_main,
        .gap_cross = gap_cross,
        .definite_main = definite_main,
        .definite_cross = definite_cross,
        .min_main = min_main,
        .max_main = max_main,
        .min_cross = min_cross,
        .max_cross = max_cross,
        .avail_main = avail_main,
        .avail_cross = avail_cross,
        .justify_content = d.justify_content,
        .align_items = d.align_items,
        .align_content = d.align_content,
        .contain_size = d.contain_size,
        .style_main_is_min = style_main_is_min,
        .style_main_is_max = style_main_is_max,
        .has_abs_children = has_abs_children,
    };
}

fn stable_sort_by_order(items: []FlexItem) void {
    var i: usize = 1;
    while (i < items.len) : (i += 1) {
        const key = items[i];
        var j: usize = i;
        while (j > 0 and items[j - 1].order > key.order) : (j -= 1) {
            items[j] = items[j - 1];
        }
        items[j] = key;
    }
}
inline fn is_cb(store: *const LayoutStore, slot: SlotId) bool {
    return store.styles[slot.idx()].box_flags.position != .static;
}

pub fn step_flex(
    store: *LayoutStore,
    slot: SlotId,
    input: LayoutInput,
    state: *FlexState,
    env: LayoutEnv,
    child_result: ?LayoutOutput,
) StoreError!FlexStep {
    const h_inset = state.inset[0] + state.inset[2];
    const v_inset = state.inset[1] + state.inset[3];
    const main_inset = if (state.is_row) h_inset else v_inset;
    const cross_inset = if (state.is_row) v_inset else h_inset;

    if (state.contain_size and input.run_mode == .compute_size) {
        const fm = state.definite_main orelse
            intr.clamp_min_max(main_inset, state.min_main, state.max_main);
        const fc = state.definite_cross orelse
            intr.clamp_min_max(cross_inset, state.min_cross, state.max_cross);
        const fw = if (state.is_row) fm else fc;
        const fh = if (state.is_row) fc else fm;
        return .{
            .done = .{ .width = fw, .height = fh, .content_width = fw, .content_height = fh },
        };
    }

    // Consume child_result from previous push_child.
    if (child_result) |out| {
        const prev = &store.scratch.flex_items[state.item_cursor - 1];
        switch (state.stage) {
            .measure_base => {
                prev.flex_base_size = if (state.is_row) out.width else out.height;
                if (prev.did_perform_in_base) {
                    prev.first_baseline = out.first_baseline;
                }
            },
            .measure_min_content => {
                const mc = if (state.is_row) out.width else out.height;
                const cd = store.decode_style(prev.slot);
                const inner_m: ?f32 = if (state.definite_main) |dm|
                    @max(0, dm - main_inset)
                else
                    null;
                const spec_dim = if (state.is_row) cd.width else cd.height;
                const spec = intr.resolve_dim_border_box(
                    spec_dim,
                    inner_m,
                    prev.main_inset,
                    cd.box_sizing,
                    env,
                );
                var auto_min = mc;
                if (spec) |sv| auto_min = @min(auto_min, sv);
                auto_min = @min(auto_min, prev.max_main);
                prev.min_main = @max(prev.main_inset, auto_min);
            },
            .measure_cross => {
                if (prev.definite_cross) |dc| {
                    prev.hyp_cross_size = intr.clamp_min_max(dc, prev.min_cross, prev.max_cross);
                } else {
                    const raw_c = if (state.is_row) out.height else out.width;
                    prev.hyp_cross_size = intr.clamp_min_max(raw_c, prev.min_cross, prev.max_cross);
                }
                prev.first_baseline = out.first_baseline;
            },
            .perform_children => {
                store.unrounded_pos[prev.slot.idx()] = .{ prev.pos_x, prev.pos_y };
                // Bubble escaping OOF entries from non-positioned child.
                if (store.styles[prev.slot.idx()].box_flags.position == .static and
                    store.scratch.oof_len > state.child_oof_base)
                {
                    const q = store.scratch.oof_queue[state.child_oof_base..store.scratch.oof_len];
                    for (q) |*oof| {
                        oof.parent_offset_x += prev.pos_x;
                        oof.parent_offset_y += prev.pos_y;
                    }
                }
                const c_ov_x = if (state.is_row) prev.overflow_main else prev.overflow_cross;
                const c_ov_y = if (state.is_row) prev.overflow_cross else prev.overflow_main;
                const ext_w = if (c_ov_x == .visible)
                    @max(out.width, out.content_width)
                else
                    out.width;
                const ext_h = if (c_ov_y == .visible)
                    @max(out.height, out.content_height)
                else
                    out.height;
                state.content_w = @max(state.content_w, prev.pos_x + ext_w + state.inset[2]);
                state.content_h = @max(state.content_h, prev.pos_y + ext_h + state.inset[3]);
                if (std.math.isNan(prev.first_baseline)) {
                    prev.first_baseline = out.first_baseline;
                }
            },
        }
    }

    while (true) {
        switch (state.stage) {
            .measure_base => {
                const inner_w_opt: ?f32 = if (state.is_row)
                    (if (state.definite_main) |dm| @max(0, dm - h_inset) else null)
                else
                    (if (state.definite_cross) |dc| @max(0, dc - h_inset) else null);
                const inner_h_opt: ?f32 = if (state.is_row)
                    (if (state.definite_cross) |dc| @max(0, dc - v_inset) else null)
                else
                    (if (state.definite_main) |dm| @max(0, dm - v_inset) else null);
                const unconstrained_main = state.definite_main == null and
                    state.min_main <= main_inset and
                    !std.math.isFinite(state.max_main);
                const base_single_pass_ok = input.run_mode == .perform_layout and
                    !state.is_wrap and
                    (!state.is_row or state.definite_main != null) and
                    state.avail_main != .min_content;

                while (state.item_cursor < state.items_end) {
                    const idx_item = state.item_cursor;
                    state.item_cursor += 1;
                    const item = &store.scratch.flex_items[idx_item];
                    if (!item.needs_base_measure) continue;

                    // Compute cross hint (especially stretched width for column flex text!).
                    var known_cross: ?f32 = item.definite_cross;
                    if (known_cross == null and !state.is_wrap and state.definite_cross != null and
                        item.align_self == .stretch and item.cross_is_auto and
                        !item.cross_auto_start and !item.cross_auto_end)
                    {
                        const sc = @max(
                            0,
                            state.definite_cross.? - cross_inset -
                                item.margin_cross_start - item.margin_cross_end,
                        );
                        known_cross = intr.clamp_min_max(sc, item.min_cross, item.max_cross);
                    }

                    const child_avail_main: AvailableSpace = if (item.basis_is_min_content or
                        state.avail_main == .min_content)
                        .min_content
                    else if (!state.is_row)
                        state.avail_main
                    else
                        .max_content;

                    const child_avail_cross: AvailableSpace = if (known_cross) |kc|
                        .{ .definite = kc }
                    else
                        state.avail_cross.sub_or_zero(
                            item.margin_cross_start + item.margin_cross_end,
                        );

                    const cross_ok = known_cross != null and
                        (item.definite_cross == null or
                            (item.definite_cross.? >= item.min_cross and
                                item.definite_cross.? <= item.max_cross));
                    const main_fixed = (item.flex_grow == 0 and item.flex_shrink == 0) or
                        unconstrained_main;
                    const can_single_pass = base_single_pass_ok and
                        cross_ok and
                        main_fixed and
                        !item.needs_min_content and
                        !item.basis_is_min_content and
                        item.min_main <= item.main_inset and
                        !std.math.isFinite(item.max_main) and
                        !store.meta[item.slot.idx()].has_escaping_oof();
                    item.did_perform_in_base = can_single_pass;
                    const child_input: LayoutInput = .{
                        .known_width = if (state.is_row) null else known_cross,
                        .known_height = if (state.is_row) known_cross else null,
                        .parent_width = inner_w_opt,
                        .parent_height = inner_h_opt,
                        .avail_width = if (state.is_row)
                            child_avail_main
                        else
                            child_avail_cross,
                        .avail_height = if (state.is_row)
                            child_avail_cross
                        else
                            child_avail_main,
                        .run_mode = if (can_single_pass)
                            .perform_layout
                        else
                            .compute_size,
                    };
                    if (store.probe_node_cache(item.slot, child_input)) |out| {
                        item.flex_base_size = if (state.is_row) out.width else out.height;
                        if (item.did_perform_in_base) {
                            item.first_baseline = out.first_baseline;
                        }
                        continue;
                    }
                    return .{
                        .push_child = .{
                            .slot = item.slot,
                            .input = child_input,
                            .is_containing_block = is_cb(store, item.slot),
                            .cache_checked = true,
                        },
                    };
                }
                // Skip min_content probes when single-line container will not shrink any item
                // and every auto-min item's flex_base_size came from content measurement.
                var skip_min_content = !state.is_wrap;
                if (skip_min_content) {
                    const items = store.scratch.flex_items[state.items_start..state.items_end];
                    var hyp_sum: f32 = if (items.len > 1)
                        state.gap_main * @as(f32, @floatFromInt(items.len - 1))
                    else
                        0;
                    const limit: f32 = if (state.definite_main) |dm|
                        @max(0, dm - main_inset)
                    else if (std.math.isFinite(state.max_main))
                        @max(0, state.max_main - main_inset)
                    else
                        std.math.inf(f32);
                    for (items) |*it| {
                        if (it.needs_min_content and !it.needs_base_measure) {
                            skip_min_content = false;
                            break;
                        }
                        const h = intr.clamp_min_max(
                            it.flex_base_size,
                            it.min_main,
                            it.max_main,
                        );
                        hyp_sum += h + it.margin_main_start + it.margin_main_end;
                    }
                    if (hyp_sum > limit + 1e-4) skip_min_content = false;
                }
                if (skip_min_content) {
                    const any_cross = try resolve_lines_and_flex_lengths(
                        store,
                        state,
                        main_inset,
                        cross_inset,
                    );
                    state.stage = .measure_cross;
                    state.item_cursor = if (any_cross) state.items_start else state.items_end;
                } else {
                    state.stage = .measure_min_content;
                    state.item_cursor = state.items_start;
                }
            },

            .measure_min_content => {
                while (state.item_cursor < state.items_end) {
                    const idx_item = state.item_cursor;
                    state.item_cursor += 1;
                    const item = &store.scratch.flex_items[idx_item];
                    if (!item.needs_min_content) continue;

                    const inner_w_opt: ?f32 = if (state.is_row)
                        (if (state.definite_main) |dm| @max(0, dm - h_inset) else null)
                    else
                        (if (state.definite_cross) |dc| @max(0, dc - h_inset) else null);
                    const inner_h_opt: ?f32 = if (state.is_row)
                        (if (state.definite_cross) |dc| @max(0, dc - v_inset) else null)
                    else
                        (if (state.definite_main) |dm| @max(0, dm - v_inset) else null);

                    const child_input: LayoutInput = .{
                        .known_width = if (state.is_row) null else item.definite_cross,
                        .known_height = if (state.is_row) item.definite_cross else null,
                        .parent_width = inner_w_opt,
                        .parent_height = inner_h_opt,
                        .avail_width = if (state.is_row) .min_content else state.avail_cross,
                        .avail_height = if (state.is_row) state.avail_cross else .min_content,
                        .run_mode = .compute_size,
                    };
                    if (store.probe_node_cache(item.slot, child_input)) |out| {
                        const mc = if (state.is_row) out.width else out.height;
                        const cd = store.decode_style(item.slot);
                        const inner_m: ?f32 = if (state.definite_main) |dm|
                            @max(0, dm - main_inset)
                        else
                            null;
                        const spec_dim = if (state.is_row) cd.width else cd.height;
                        const spec = intr.resolve_dim_border_box(
                            spec_dim,
                            inner_m,
                            item.main_inset,
                            cd.box_sizing,
                            env,
                        );
                        var auto_min = mc;
                        if (spec) |sv| auto_min = @min(auto_min, sv);
                        auto_min = @min(auto_min, item.max_main);
                        item.min_main = @max(item.main_inset, auto_min);
                        continue;
                    }
                    return .{
                        .push_child = .{
                            .slot = item.slot,
                            .input = child_input,
                            .is_containing_block = is_cb(store, item.slot),
                            .cache_checked = true,
                        },
                    };
                }

                // Transition: collect flex lines and resolve flexible lengths (CSS §9.3 & §9.7).
                const any_cross = try resolve_lines_and_flex_lengths(
                    store,
                    state,
                    main_inset,
                    cross_inset,
                );
                state.stage = .measure_cross;
                state.item_cursor = if (any_cross) state.items_start else state.items_end;
            },

            .measure_cross => {
                while (state.item_cursor < state.items_end) {
                    const idx_item = state.item_cursor;
                    state.item_cursor += 1;
                    const item = &store.scratch.flex_items[idx_item];
                    if (!item.needs_cross_measure) continue;

                    const inner_w: f32 = if (state.is_row)
                        state.container_inner_main
                    else if (state.definite_cross) |dc|
                        @max(0, dc - h_inset)
                    else
                        0;
                    const inner_h: f32 = if (state.is_row)
                        (if (state.definite_cross) |dc| @max(0, dc - v_inset) else 0)
                    else
                        state.container_inner_main;
                    const pw_opt: ?f32 = if (state.is_row)
                        inner_w
                    else if (state.definite_cross != null)
                        inner_w
                    else
                        null;
                    const ph_opt: ?f32 = if (state.is_row)
                        (if (state.definite_cross != null) inner_h else null)
                    else
                        inner_h;

                    const child_avail_cross = state.avail_cross.sub_or_zero(
                        item.margin_cross_start + item.margin_cross_end,
                    );

                    const child_input: LayoutInput = .{
                        .known_width = if (state.is_row)
                            item.target_main_size
                        else
                            item.definite_cross,
                        .known_height = if (state.is_row)
                            item.definite_cross
                        else
                            item.target_main_size,
                        .parent_width = pw_opt,
                        .parent_height = ph_opt,
                        .avail_width = if (state.is_row)
                            .{ .definite = item.target_main_size }
                        else
                            child_avail_cross,
                        .avail_height = if (state.is_row)
                            child_avail_cross
                        else
                            .{ .definite = item.target_main_size },
                        .run_mode = .compute_size,
                    };
                    if (store.probe_node_cache(item.slot, child_input)) |out| {
                        if (item.definite_cross) |dc| {
                            item.hyp_cross_size = intr.clamp_min_max(
                                dc,
                                item.min_cross,
                                item.max_cross,
                            );
                        } else {
                            const raw_c = if (state.is_row) out.height else out.width;
                            item.hyp_cross_size = intr.clamp_min_max(
                                raw_c,
                                item.min_cross,
                                item.max_cross,
                            );
                        }
                        item.first_baseline = out.first_baseline;
                        continue;
                    }
                    return .{
                        .push_child = .{
                            .slot = item.slot,
                            .input = child_input,
                            .is_containing_block = is_cb(store, item.slot),
                            .cache_checked = true,
                        },
                    };
                }

                // Transition: compute line cross sizes, align_content, stretch, and positions.
                finalize_cross_and_positions(store, state, main_inset, cross_inset);

                if (input.run_mode == .compute_size) {
                    const synth_bl = synthesize_baseline(store, state);
                    return .{
                        .done = .{
                            .width = state.final_w,
                            .height = state.final_h,
                            .content_width = state.final_w,
                            .content_height = state.final_h,
                            .first_baseline = synth_bl,
                        },
                    };
                }

                state.stage = .perform_children;
                state.item_cursor = state.items_start;
            },

            .perform_children => {
                const inner_w = @max(0, state.final_w - h_inset);
                const inner_h = @max(0, state.final_h - v_inset);
                while (state.item_cursor < state.items_end) {
                    const idx_item = state.item_cursor;
                    state.item_cursor += 1;
                    const item = &store.scratch.flex_items[idx_item];
                    const kw = if (state.is_row) item.target_main_size else item.target_cross_size;
                    const kh = if (state.is_row) item.target_cross_size else item.target_main_size;

                    const c_idx = item.slot.idx();
                    if (item.did_perform_in_base) {
                        const sz = store.unrounded_size[c_idx];
                        if (@abs(sz[0] - kw) <= 1e-3 and @abs(sz[1] - kh) <= 1e-3) {
                            store.unrounded_pos[c_idx] = .{ item.pos_x, item.pos_y };
                            const ex = store.box_extras[c_idx];
                            const c_ov_x = if (state.is_row)
                                item.overflow_main
                            else
                                item.overflow_cross;
                            const c_ov_y = if (state.is_row)
                                item.overflow_cross
                            else
                                item.overflow_main;
                            const ext_w = if (c_ov_x == .visible)
                                @max(sz[0], ex.content_width)
                            else
                                sz[0];
                            const ext_h = if (c_ov_y == .visible)
                                @max(sz[1], ex.content_height)
                            else
                                sz[1];
                            state.content_w = @max(
                                state.content_w,
                                item.pos_x + ext_w + state.inset[2],
                            );
                            state.content_h = @max(
                                state.content_h,
                                item.pos_y + ext_h + state.inset[3],
                            );
                            continue;
                        }
                    }

                    // Fast path for empty leaves without cold styles: write resolved geometry
                    // directly without round-tripping through solver stack & L2 cache hashing.
                    const c_meta = store.meta[c_idx];
                    const c_hot = store.styles[c_idx];
                    if (c_meta.child_len() == 0 and !c_meta.has_measure() and
                        c_hot.cold_index == .none and c_hot.flow_flags.pad_pct_mask == 0)
                    {
                        if (c_meta.is_dirty()) {
                            store.solved_nodes_last_frame += 1;
                            store.meta[c_idx].set_flag(store_mod.SlotMeta.FLAG_DIRTY, false);
                        }
                        store.unrounded_pos[c_idx] = .{ item.pos_x, item.pos_y };
                        store.unrounded_size[c_idx] = .{ kw, kh };
                        store.unrounded_inset[c_idx] = .{
                            @max(0, @as(f32, @floatCast(c_hot.pad_f16[0]))),
                            @max(0, @as(f32, @floatCast(c_hot.pad_f16[2]))),
                            @max(0, @as(f32, @floatCast(c_hot.pad_f16[1]))),
                            @max(0, @as(f32, @floatCast(c_hot.pad_f16[3]))),
                        };
                        store.box_extras[c_idx] = .{
                            .content_width = kw,
                            .content_height = kh,
                            .first_baseline = std.math.nan(f32),
                            .flags = 0,
                        };
                        state.content_w = @max(state.content_w, item.pos_x + kw + state.inset[2]);
                        state.content_h = @max(state.content_h, item.pos_y + kh + state.inset[3]);
                        continue;
                    }

                    const child_input: LayoutInput = .{
                        .known_width = kw,
                        .known_height = kh,
                        .parent_width = inner_w,
                        .parent_height = inner_h,
                        .avail_width = .{ .definite = kw },
                        .avail_height = .{ .definite = kh },
                        .run_mode = .perform_layout,
                    };
                    if (store.probe_node_cache(item.slot, child_input)) |out| {
                        store.unrounded_pos[c_idx] = .{ item.pos_x, item.pos_y };
                        const c_ov_x = if (state.is_row)
                            item.overflow_main
                        else
                            item.overflow_cross;
                        const c_ov_y = if (state.is_row)
                            item.overflow_cross
                        else
                            item.overflow_main;
                        const ext_w = if (c_ov_x == .visible)
                            @max(out.width, out.content_width)
                        else
                            out.width;
                        const ext_h = if (c_ov_y == .visible)
                            @max(out.height, out.content_height)
                        else
                            out.height;
                        state.content_w = @max(
                            state.content_w,
                            item.pos_x + ext_w + state.inset[2],
                        );
                        state.content_h = @max(
                            state.content_h,
                            item.pos_y + ext_h + state.inset[3],
                        );
                        if (std.math.isNan(item.first_baseline)) {
                            item.first_baseline = out.first_baseline;
                        }
                        continue;
                    }

                    state.child_oof_base = store.scratch.oof_len;

                    return .{
                        .push_child = .{
                            .slot = item.slot,
                            .input = child_input,
                            .is_containing_block = is_cb(store, item.slot),
                            .cache_checked = true,
                        },
                    };
                }
                // All in-flow children done: enqueue direct absolute children.
                if (state.has_abs_children) {
                    const children = store.children_of(slot);
                    for (children) |c_slot| {
                        if (store.meta[c_slot.idx()].is_display_none()) continue;
                        if (store.styles[c_slot.idx()].box_flags.position != .absolute) continue;
                        if (store.scratch.oof_len >= store.scratch.oof_queue.len) {
                            return error.CapacityExceeded;
                        }
                        store.scratch.oof_queue[store.scratch.oof_len] = .{
                            .slot = c_slot,
                            .parent_offset_x = 0,
                            .parent_offset_y = 0,
                            .static_local_x = state.inset[0],
                            .static_local_y = state.inset[1],
                        };
                        store.scratch.oof_len += 1;
                    }
                }

                const cw = @max(state.final_w, state.content_w);
                const ch = @max(state.final_h, state.content_h);
                const synth_bl = synthesize_baseline(store, state);

                const idx = slot.idx();
                store.unrounded_size[idx] = .{ state.final_w, state.final_h };
                store.unrounded_inset[idx] = state.inset;
                store.box_extras[idx] = .{
                    .content_width = cw,
                    .content_height = ch,
                    .first_baseline = synth_bl,
                    .flags = 0,
                };

                return .{
                    .done = .{
                        .width = state.final_w,
                        .height = state.final_h,
                        .content_width = cw,
                        .content_height = ch,
                        .first_baseline = synth_bl,
                    },
                };
            },
        }
    }
}

fn resolve_lines_and_flex_lengths(
    store: *LayoutStore,
    state: *FlexState,
    main_inset: f32,
    cross_inset: f32,
) StoreError!bool {
    const items = store.scratch.flex_items[state.items_start..state.items_end];
    for (items) |*item| {
        item.hyp_main_size = intr.clamp_min_max(item.flex_base_size, item.min_main, item.max_main);
    }

    // Collect items into flex lines (CSS Flexbox §9.3).
    state.lines_start = store.scratch.flex_lines_len;
    if (items.len > 0) {
        if (!state.is_wrap or state.avail_main == .max_content) {
            if (store.scratch.flex_lines_len >= store.scratch.flex_lines.len) {
                return error.CapacityExceeded;
            }
            store.scratch.flex_lines[store.scratch.flex_lines_len] = .{
                .start = state.items_start,
                .end = state.items_end,
            };
            store.scratch.flex_lines_len += 1;
        } else {
            const line_limit: f32 = switch (state.avail_main) {
                .definite => |v| v,
                .min_content => 0,
                .max_content => std.math.inf(f32),
            };
            var line_start = state.items_start;
            var line_used: f32 = 0;
            var line_count: u32 = 0;

            var i = state.items_start;
            while (i < state.items_end) : (i += 1) {
                const it = &store.scratch.flex_items[i];
                const outer = it.hyp_main_size + it.margin_main_start + it.margin_main_end;
                const needed = if (line_count == 0) outer else line_used + state.gap_main + outer;
                if (line_count > 0 and needed > line_limit + 1e-4) {
                    if (store.scratch.flex_lines_len >= store.scratch.flex_lines.len) {
                        return error.CapacityExceeded;
                    }
                    store.scratch.flex_lines[store.scratch.flex_lines_len] = .{
                        .start = line_start,
                        .end = i,
                    };
                    store.scratch.flex_lines_len += 1;
                    line_start = i;
                    line_used = outer;
                    line_count = 1;
                } else {
                    line_used = needed;
                    line_count += 1;
                }
            }
            if (store.scratch.flex_lines_len >= store.scratch.flex_lines.len) {
                return error.CapacityExceeded;
            }
            store.scratch.flex_lines[store.scratch.flex_lines_len] = .{
                .start = line_start,
                .end = state.items_end,
            };
            store.scratch.flex_lines_len += 1;
        }
    }
    state.lines_end = store.scratch.flex_lines_len;

    const lines = store.scratch.flex_lines[state.lines_start..state.lines_end];
    const min_inner_main = @max(0, state.min_main - main_inset);
    const max_inner_main = if (std.math.isFinite(state.max_main))
        @max(0, state.max_main - main_inset)
    else
        std.math.inf(f32);

    var max_line_main: f32 = 0;
    for (lines) |line| {
        const line_items = store.scratch.flex_items[line.start..line.end];
        const gaps = if (line_items.len > 1)
            state.gap_main * @as(f32, @floatFromInt(line_items.len - 1))
        else
            0;

        var hyp_sum: f32 = gaps;
        for (line_items) |it| {
            hyp_sum += it.hyp_main_size + it.margin_main_start + it.margin_main_end;
        }

        const line_target: f32 = if (state.definite_main) |dm|
            @max(0, dm - main_inset)
        else
            intr.clamp_min_max(hyp_sum, min_inner_main, max_inner_main);

        const resolved_sum = resolve_flexible_lengths_line(
            line_items,
            line_target,
            gaps,
            hyp_sum,
        );
        max_line_main = @max(max_line_main, resolved_sum);
    }

    state.container_inner_main = if (state.definite_main) |dm|
        @max(0, dm - main_inset)
    else
        intr.clamp_min_max(max_line_main, min_inner_main, max_inner_main);

    // Prepare which items need Stage 3 (`measure_cross`).
    var any_needs_cross = false;
    for (items) |*item| {
        const is_empty_leaf = item.is_empty_leaf;
        const needs_baseline = state.is_row and
            item.align_self == .baseline and
            !item.cross_auto_start and !item.cross_auto_end and
            !is_empty_leaf;

        if (needs_baseline) {
            item.needs_cross_measure = true;
            any_needs_cross = true;
            continue;
        }

        if (item.definite_cross) |dc| {
            item.hyp_cross_size = intr.clamp_min_max(dc, item.min_cross, item.max_cross);
            item.needs_cross_measure = false;
            continue;
        }

        if (item.aspect_ratio) |ar| {
            const c_h_inset = if (state.is_row) item.main_inset else item.cross_inset;
            const c_v_inset = if (state.is_row) item.cross_inset else item.main_inset;
            const pair = if (state.is_row)
                intr.apply_aspect_ratio(
                    item.target_main_size,
                    null,
                    ar,
                    c_h_inset,
                    c_v_inset,
                    item.box_sizing,
                )
            else
                intr.apply_aspect_ratio(
                    null,
                    item.target_main_size,
                    ar,
                    c_h_inset,
                    c_v_inset,
                    item.box_sizing,
                );
            const derived = (if (state.is_row) pair.h else pair.w) orelse item.cross_inset;
            item.hyp_cross_size = intr.clamp_min_max(derived, item.min_cross, item.max_cross);
            item.needs_cross_measure = false;
            continue;
        }

        if (!state.is_wrap and state.definite_cross != null and
            item.align_self == .stretch and item.cross_is_auto and
            !item.cross_auto_start and !item.cross_auto_end)
        {
            const stretched = @max(
                0,
                state.definite_cross.? - cross_inset -
                    item.margin_cross_start - item.margin_cross_end,
            );
            item.hyp_cross_size = intr.clamp_min_max(stretched, item.min_cross, item.max_cross);
            item.needs_cross_measure = false;
            continue;
        }

        if (is_empty_leaf) {
            item.hyp_cross_size = intr.clamp_min_max(
                item.cross_inset,
                item.min_cross,
                item.max_cross,
            );
            item.needs_cross_measure = false;
            continue;
        }

        item.needs_cross_measure = true;
        any_needs_cross = true;
    }
    return any_needs_cross;
}

/// CSS Flexbox §9.7 iterative freeze-and-redistribute loop (guaranteed <= N+1 iterations).
fn resolve_flexible_lengths_line(
    line_items: []FlexItem,
    line_target: f32,
    gaps: f32,
    hyp_outer_sum: f32,
) f32 {
    const using_grow = hyp_outer_sum < line_target;

    var unfrozen_count: usize = 0;
    var initial_used: f32 = gaps;
    for (line_items) |*it| {
        const factor = if (using_grow) it.flex_grow else it.flex_shrink;
        const inflexible = factor == 0 or
            (using_grow and it.flex_base_size > it.hyp_main_size) or
            (!using_grow and it.flex_base_size < it.hyp_main_size);
        if (inflexible) {
            it.frozen = true;
            it.target_main_size = it.hyp_main_size;
            initial_used += it.target_main_size + it.margin_main_start + it.margin_main_end;
        } else {
            it.frozen = false;
            it.target_main_size = it.flex_base_size;
            initial_used += it.flex_base_size + it.margin_main_start + it.margin_main_end;
            unfrozen_count += 1;
        }
    }

    const initial_free = line_target - initial_used;
    var iter: usize = 0;
    while (unfrozen_count > 0 and iter <= line_items.len) : (iter += 1) {
        var used: f32 = gaps;
        var sum_factor: f32 = 0;
        var sum_scaled_shrink: f32 = 0;
        for (line_items) |it| {
            const m = it.margin_main_start + it.margin_main_end;
            if (it.frozen) {
                used += it.target_main_size + m;
            } else {
                used += it.flex_base_size + m;
                if (using_grow) {
                    sum_factor += it.flex_grow;
                } else {
                    sum_factor += it.flex_shrink;
                    const inner_base = @max(0, it.flex_base_size - it.main_inset);
                    sum_scaled_shrink += it.flex_shrink * inner_base;
                }
            }
        }

        var rem_free = line_target - used;
        if (sum_factor < 1.0) {
            const capped = initial_free * sum_factor;
            if (@abs(capped) < @abs(rem_free)) rem_free = capped;
        }

        var total_violation: f32 = 0;
        for (line_items) |*it| {
            if (it.frozen) continue;
            var unclamped = it.flex_base_size;
            if (using_grow) {
                if (rem_free > 0 and sum_factor > 0) {
                    unclamped = it.flex_base_size + rem_free * (it.flex_grow / sum_factor);
                }
            } else {
                if (rem_free < 0) {
                    if (sum_scaled_shrink > 0) {
                        const inner_base = @max(0, it.flex_base_size - it.main_inset);
                        const ratio = (it.flex_shrink * inner_base) / sum_scaled_shrink;
                        unclamped = it.flex_base_size + rem_free * ratio;
                    } else if (sum_factor > 0) {
                        unclamped = it.flex_base_size + rem_free * (it.flex_shrink / sum_factor);
                    }
                }
            }
            const clamped = intr.clamp_min_max(unclamped, it.min_main, it.max_main);
            total_violation += clamped - unclamped;
            it.target_main_size = clamped;
        }

        if (@abs(total_violation) < 1e-4) {
            for (line_items) |*it| it.frozen = true;
            break;
        }

        var froze_any = false;
        for (line_items) |*it| {
            if (it.frozen) continue;
            if (total_violation > 0 and it.target_main_size <= it.min_main + 1e-4) {
                it.frozen = true;
                unfrozen_count -= 1;
                froze_any = true;
            } else if (total_violation < 0 and it.target_main_size >= it.max_main - 1e-4) {
                it.frozen = true;
                unfrozen_count -= 1;
                froze_any = true;
            }
        }
        if (!froze_any) {
            for (line_items) |*it| it.frozen = true;
            break;
        }
    }
    var resolved_sum: f32 = gaps;
    for (line_items) |it| {
        resolved_sum += it.target_main_size + it.margin_main_start + it.margin_main_end;
    }
    return resolved_sum;
}

fn finalize_cross_and_positions(
    store: *LayoutStore,
    state: *FlexState,
    main_inset: f32,
    cross_inset: f32,
) void {
    const lines = store.scratch.flex_lines[state.lines_start..state.lines_end];
    const min_inner_cross = @max(0, state.min_cross - cross_inset);
    const max_inner_cross = if (std.math.isFinite(state.max_cross))
        @max(0, state.max_cross - cross_inset)
    else
        std.math.inf(f32);

    // Phase 5: Compute flex line cross sizes (CSS Flexbox §9.4.8).
    for (lines) |*line| {
        const line_items = store.scratch.flex_items[line.start..line.end];
        var max_ascent: f32 = 0;
        var max_descent: f32 = 0;
        var has_baseline = false;
        var max_other: f32 = 0;

        for (line_items) |it| {
            if (state.is_row and it.align_self == .baseline and
                !it.cross_auto_start and !it.cross_auto_end)
            {
                const bl = if (!std.math.isNan(it.first_baseline))
                    it.first_baseline
                else
                    it.hyp_cross_size;
                const ascent = it.margin_cross_start + bl;
                const descent = (it.hyp_cross_size - bl) + it.margin_cross_end;
                max_ascent = @max(max_ascent, ascent);
                max_descent = @max(max_descent, descent);
                has_baseline = true;
            } else {
                const outer_c = it.hyp_cross_size + it.margin_cross_start + it.margin_cross_end;
                max_other = @max(max_other, outer_c);
            }
        }

        line.max_ascent = max_ascent;
        line.max_descent = max_descent;
        const computed = @max(if (has_baseline) max_ascent + max_descent else 0, max_other);

        if (!state.is_wrap and state.definite_cross != null) {
            line.cross_size = @max(0, state.definite_cross.? - cross_inset);
        } else if (!state.is_wrap) {
            line.cross_size = intr.clamp_min_max(computed, min_inner_cross, max_inner_cross);
        } else {
            line.cross_size = computed;
        }
    }

    // Phase 6: Container final dimensions & align_content (CSS Flexbox §9.6).
    const cross_gaps = if (lines.len > 1)
        state.gap_cross * @as(f32, @floatFromInt(lines.len - 1))
    else
        0;
    var sum_lines_cross: f32 = cross_gaps;
    for (lines) |line| sum_lines_cross += line.cross_size;

    const final_main = state.definite_main orelse intr.clamp_min_max(
        state.container_inner_main + main_inset,
        state.min_main,
        state.max_main,
    );
    const final_cross = state.definite_cross orelse intr.clamp_min_max(
        sum_lines_cross + cross_inset,
        state.min_cross,
        state.max_cross,
    );

    state.container_inner_main = @max(0, final_main - main_inset);
    state.container_inner_cross = @max(0, final_cross - cross_inset);
    state.final_w = if (state.is_row) final_main else final_cross;
    state.final_h = if (state.is_row) final_cross else final_main;

    // Distribute cross-axis free space across lines via align_content.
    var free_cross = state.container_inner_cross - sum_lines_cross;
    if (state.align_content == .stretch and free_cross > 0 and lines.len > 0) {
        const extra = free_cross / @as(f32, @floatFromInt(lines.len));
        for (lines) |*line| line.cross_size += extra;
        free_cross = 0;
    }

    const ac_dist = distribute_space(
        free_cross,
        lines.len,
        align_content_to_justify(state.align_content),
        state.is_wrap_reverse,
    );

    if (!state.is_wrap_reverse) {
        var cy = ac_dist.leading;
        for (lines, 0..) |*line, li| {
            line.cross_offset = cy;
            cy += line.cross_size;
            if (li + 1 < lines.len) cy += state.gap_cross + ac_dist.between;
        }
    } else {
        var cy = state.container_inner_cross - ac_dist.leading;
        for (lines, 0..) |*line, li| {
            cy -= line.cross_size;
            line.cross_offset = cy;
            if (li + 1 < lines.len) cy -= state.gap_cross + ac_dist.between;
        }
    }

    // Phase 7: Stretch cross sizes and compute final (pos_x, pos_y) per item.
    const main_origin = if (state.is_row) state.inset[0] else state.inset[1];
    const cross_origin = if (state.is_row) state.inset[1] else state.inset[0];

    for (lines) |line| {
        const line_items = store.scratch.flex_items[line.start..line.end];
        const main_gaps = if (line_items.len > 1)
            state.gap_main * @as(f32, @floatFromInt(line_items.len - 1))
        else
            0;

        var used_main: f32 = main_gaps;
        var auto_main_count: u32 = 0;
        for (line_items) |*it| {
            if (it.align_self == .stretch and it.cross_is_auto and
                !it.cross_auto_start and !it.cross_auto_end)
            {
                const sc = @max(
                    0,
                    line.cross_size - it.margin_cross_start - it.margin_cross_end,
                );
                it.target_cross_size = intr.clamp_min_max(sc, it.min_cross, it.max_cross);
            } else {
                it.target_cross_size = it.hyp_cross_size;
            }
            used_main += it.target_main_size + it.margin_main_start + it.margin_main_end;
            if (it.main_auto_start) auto_main_count += 1;
            if (it.main_auto_end) auto_main_count += 1;
        }

        var rem_main = state.container_inner_main - used_main;
        var auto_main_each: f32 = 0;
        if (auto_main_count > 0 and rem_main > 0) {
            auto_main_each = rem_main / @as(f32, @floatFromInt(auto_main_count));
            rem_main = 0;
        }

        const jc_dist = distribute_space(
            rem_main,
            line_items.len,
            state.justify_content,
            state.is_reverse,
        );

        var main_cursor: f32 = if (!state.is_reverse)
            main_origin + jc_dist.leading
        else
            main_origin + state.container_inner_main - jc_dist.leading;

        for (line_items, 0..) |*it, idx_in_line| {
            const ms = if (it.main_auto_start) auto_main_each else it.margin_main_start;
            const me = if (it.main_auto_end) auto_main_each else it.margin_main_end;

            var main_pos: f32 = 0;
            if (!state.is_reverse) {
                main_pos = main_cursor + ms;
                main_cursor += ms + it.target_main_size + me;
                if (idx_in_line + 1 < line_items.len) {
                    main_cursor += state.gap_main + jc_dist.between;
                }
            } else {
                main_cursor -= me + it.target_main_size;
                main_pos = main_cursor;
                main_cursor -= ms;
                if (idx_in_line + 1 < line_items.len) {
                    main_cursor -= state.gap_main + jc_dist.between;
                }
            }

            // Cross-axis alignment (auto margins override align_self per CSS Flexbox §8.1).
            const cross_free = line.cross_size - it.target_cross_size;
            var cross_local: f32 = 0;
            if (it.cross_auto_start and it.cross_auto_end) {
                cross_local = @max(0, cross_free) * 0.5;
            } else if (it.cross_auto_start) {
                cross_local = cross_free - it.margin_cross_end;
            } else if (it.cross_auto_end) {
                cross_local = it.margin_cross_start;
            } else {
                const eff_align = flip_align_if_wrap_reverse(it.align_self, state.is_wrap_reverse);
                cross_local = switch (eff_align) {
                    .flex_start, .stretch => it.margin_cross_start,
                    .flex_end => cross_free - it.margin_cross_end,
                    .center => it.margin_cross_start +
                        (cross_free - it.margin_cross_start - it.margin_cross_end) * 0.5,
                    .baseline => blk: {
                        if (!state.is_row) break :blk it.margin_cross_start;
                        const bl = if (!std.math.isNan(it.first_baseline))
                            it.first_baseline
                        else
                            it.target_cross_size;
                        break :blk line.max_ascent - bl;
                    },
                };
            }

            const cross_pos = cross_origin + line.cross_offset + cross_local;
            it.pos_x = if (state.is_row) main_pos else cross_pos;
            it.pos_y = if (state.is_row) cross_pos else main_pos;
        }
    }
}

const SpaceDist = struct {
    leading: f32,
    between: f32,
};

fn distribute_space(free: f32, count: usize, mode: st.JustifyContent, reverse: bool) SpaceDist {
    _ = reverse;
    if (count == 0) return .{ .leading = 0, .between = 0 };
    const n: f32 = @floatFromInt(count);
    return switch (mode) {
        .flex_start, .stretch => .{ .leading = 0, .between = 0 },
        .flex_end => .{ .leading = free, .between = 0 },
        .center => .{ .leading = free * 0.5, .between = 0 },
        .space_between => if (count <= 1 or free <= 0)
            .{ .leading = 0, .between = 0 }
        else
            .{ .leading = 0, .between = free / (n - 1.0) },
        .space_around => if (free <= 0)
            .{ .leading = free * 0.5, .between = 0 }
        else blk: {
            const step = free / n;
            break :blk .{ .leading = step * 0.5, .between = step };
        },
        .space_evenly => if (free <= 0)
            .{ .leading = free * 0.5, .between = 0 }
        else blk: {
            const step = free / (n + 1.0);
            break :blk .{ .leading = step, .between = step };
        },
    };
}

fn align_content_to_justify(ac: st.AlignContent) st.JustifyContent {
    return switch (ac) {
        .stretch => .stretch,
        .flex_start => .flex_start,
        .flex_end => .flex_end,
        .center => .center,
        .space_between => .space_between,
        .space_around => .space_around,
        .space_evenly => .space_evenly,
    };
}

fn flip_align_if_wrap_reverse(a: st.AlignItems, wrap_reverse: bool) st.AlignItems {
    if (!wrap_reverse) return a;
    return switch (a) {
        .flex_start => .flex_end,
        .flex_end => .flex_start,
        else => a,
    };
}

fn synthesize_baseline(store: *const LayoutStore, state: *const FlexState) f32 {
    const items = store.scratch.flex_items[state.items_start..state.items_end];
    if (items.len == 0) return std.math.nan(f32);
    if (state.is_row) {
        for (items) |it| {
            if (it.align_self == .baseline and !it.cross_auto_start and !it.cross_auto_end) {
                const bl = if (!std.math.isNan(it.first_baseline))
                    it.first_baseline
                else
                    it.target_cross_size;
                return it.pos_y + bl;
            }
        }
    }
    const first = items[0];
    const bl = if (!std.math.isNan(first.first_baseline))
        first.first_baseline
    else if (state.is_row)
        first.target_cross_size
    else
        first.target_main_size;
    return first.pos_y + bl;
}
