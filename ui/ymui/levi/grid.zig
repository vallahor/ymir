//! Strictly iterative CSS Grid Level 1 solver (`display: .grid`):
//! - Explicit track expansion: `px`, `%`, `fr`, `auto`, `min_content`, `max_content`,
//!   `minmax(min, max)`, `fit_content(px|%)`, `repeat(N, ...)`, `repeat(auto_fill, ...)`,
//!   `repeat(auto_fit, ...)` (with empty-track and gutter collapse after placement).
//! - Placement pass (§8.5): definite items, primary-locked items, auto-placed items with
//!   sparse & dense cursors (`row`, `column`, `row_dense`, `column_dense`), positive & negative
//!   explicit lines, spans, and implicit track creation via `grid_auto_columns` / `grid_auto_rows`.
//! - Track sizing (§11): initialize -> resolve intrinsic sizes (single & spanning items) ->
//!   maximize tracks -> expand flexible `fr` tracks -> stretch `auto` tracks.
//! - Alignment: `justify_content`, `align_content`, `justify_items`/`justify_self`,
//!   `align_items`/`align_self`, `margin: auto`, baseline alignment, and grid-line-anchored OOF.
//! Zero recursion; zero heap allocations per frame.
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
pub const GridState = store_mod.GridState;
pub const GridItem = store_mod.GridItem;
pub const GridSolvedTrack = store_mod.GridSolvedTrack;
pub const StoreError = store_mod.StoreError;

pub const GridStep = union(enum) {
    done: LayoutOutput,
    push_child: struct {
        slot: SlotId,
        input: LayoutInput,
        is_containing_block: bool,
    },
};

const PLACE_BIAS: i32 = 16384;
const UNPLACED: u16 = std.math.maxInt(u16);
const EPS: f32 = 1e-4;

pub fn begin_grid(
    store: *LayoutStore,
    slot: SlotId,
    input: LayoutInput,
    is_containing_block: bool,
    env: LayoutEnv,
) StoreError!GridState {
    const d = store.decode_style(slot);
    const grid = store.decode_grid(slot);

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

    const definite_w: ?f32 = if (w_opt) |w| intr.clamp_min_max(w, min_w, max_w) else null;
    const definite_h: ?f32 = if (h_opt) |h| intr.clamp_min_max(h, min_h, max_h) else null;
    const inner_w: ?f32 = if (definite_w) |w| @max(0, w - h_inset) else null;
    const inner_h: ?f32 = if (definite_h) |h| @max(0, h - v_inset) else null;

    const min_inner_w = @max(0, min_w - h_inset);
    const max_inner_w = if (std.math.isFinite(max_w))
        @max(0, max_w - h_inset)
    else
        std.math.inf(f32);
    const min_inner_h = @max(0, min_h - v_inset);
    const max_inner_h = if (std.math.isFinite(max_h))
        @max(0, max_h - v_inset)
    else
        std.math.inf(f32);

    const avail_w: AvailableSpace = if (inner_w) |iw|
        .{ .definite = iw }
    else switch (d.width) {
        .min_content => .min_content,
        .max_content => .max_content,
        else => blk: {
            var aw = input.avail_width.sub_or_zero(h_inset);
            if (std.math.isFinite(max_inner_w)) {
                aw = switch (aw) {
                    .definite => |v| .{ .definite = @min(v, max_inner_w) },
                    .max_content => .max_content,
                    .min_content => .min_content,
                };
            }
            break :blk aw;
        },
    };

    const avail_h: AvailableSpace = if (inner_h) |ih|
        .{ .definite = ih }
    else switch (d.height) {
        .min_content => .min_content,
        .max_content => .max_content,
        else => blk: {
            var ah = input.avail_height.sub_or_zero(v_inset);
            if (std.math.isFinite(max_inner_h)) {
                ah = switch (ah) {
                    .definite => |v| .{ .definite = @min(v, max_inner_h) },
                    .max_content => .max_content,
                    .min_content => .min_content,
                };
            }
            break :blk ah;
        },
    };

    const col_gap = @max(0, d.gap_x.resolve_or_zero(inner_w, env));
    const row_gap = @max(0, d.gap_y.resolve_or_zero(inner_h, env));

    const items_start = store.scratch.grid_items_len;
    const cols_start = store.scratch.grid_tracks_len;

    if (d.contain_size and input.run_mode == .compute_size) {
        return .{
            .stage = .layout_items,
            .items_start = items_start,
            .items_end = items_start,
            .cols_start = cols_start,
            .cols_end = cols_start,
            .rows_start = cols_start,
            .rows_end = cols_start,
            .inset = inset,
            .border = border,
            .col_gap = col_gap,
            .row_gap = row_gap,
            .definite_w = definite_w,
            .definite_h = definite_h,
            .inner_w = inner_w,
            .inner_h = inner_h,
            .min_w = min_w,
            .max_w = max_w,
            .min_h = min_h,
            .max_h = max_h,
            .avail_w = avail_w,
            .avail_h = avail_h,
            .justify_content = d.justify_content,
            .align_content = d.align_content,
            .justify_items = d.justify_items,
            .align_items = d.align_items,
            .box_sizing = d.box_sizing,
            .aspect_ratio = d.aspect_ratio,
            .contain_size = true,
            .is_containing_block = is_containing_block,
        };
    }

    // 1. Collect in-flow children and stable-sort by CSS `order`.
    const children = store.children_of(slot);
    var any_order = false;
    for (children) |child| {
        const c_meta = store.meta[child.idx()];
        if (c_meta.is_display_none()) {
            if (input.run_mode == .perform_layout) intr.zero_display_none(store, child);
            continue;
        }
        const cd = store.decode_style(child);
        if (cd.position == .absolute) continue;

        if (store.scratch.grid_items_len >= store.scratch.grid_items.len) {
            return error.CapacityExceeded;
        }
        if (cd.order != 0) any_order = true;

        const j_self = cd.justify_self.resolve(d.justify_items);
        const a_self = cd.align_self.resolve(d.align_items);

        store.scratch.grid_items[store.scratch.grid_items_len] = .{
            .slot = child,
            .order = cd.order,
            .raw_col = cd.grid_col,
            .raw_row = cd.grid_row,
            .justify_self = j_self,
            .align_self = a_self,
            .margin_left = cd.margin.left.resolve_or_zero(inner_w, env),
            .margin_right = cd.margin.right.resolve_or_zero(inner_w, env),
            .margin_top = cd.margin.top.resolve_or_zero(inner_w, env),
            .margin_bottom = cd.margin.bottom.resolve_or_zero(inner_w, env),
            .margin_auto_l = cd.margin.left.is_auto(),
            .margin_auto_r = cd.margin.right.is_auto(),
            .margin_auto_t = cd.margin.top.is_auto(),
            .margin_auto_b = cd.margin.bottom.is_auto(),
            .overflow_x = cd.overflow_x,
            .overflow_y = cd.overflow_y,
            .width_is_auto = cd.width == .auto,
            .height_is_auto = cd.height == .auto,
            .has_aspect_ratio = cd.aspect_ratio != null,
        };
        store.scratch.grid_items_len += 1;
    }

    const items_end = store.scratch.grid_items_len;
    const items = store.scratch.grid_items[items_start..items_end];
    if (any_order and items.len > 1) {
        stable_sort_by_order(items);
    }

    // 2. Count explicit column and row tracks (resolving repeat / auto_fill / auto_fit).
    const explicit_col_count = count_explicit_tracks(
        grid.template_col_repeats,
        grid.template_col_tracks,
        inner_w,
        min_inner_w,
        max_inner_w,
        col_gap,
    );
    const explicit_row_count = count_explicit_tracks(
        grid.template_row_repeats,
        grid.template_row_tracks,
        inner_h,
        min_inner_h,
        max_inner_h,
        row_gap,
    );

    // 3. Run CSS Grid §8.5 placement pass (resolves explicit/implicit bounds & shifts to 0-based).
    const bounds = place_items(
        items,
        explicit_col_count,
        explicit_row_count,
        grid.auto_flow,
        store.scratch.grid_occ_bits,
    );

    const total_cols: u32 = bounds.total_cols;
    const total_rows: u32 = bounds.total_rows;
    if (cols_start + total_cols + total_rows > store.scratch.grid_tracks.len) {
        return error.CapacityExceeded;
    }

    const cols_end = cols_start + total_cols;
    const rows_start = cols_end;
    const rows_end = rows_start + total_rows;
    store.scratch.grid_tracks_len = rows_end;

    const cols = store.scratch.grid_tracks[cols_start..cols_end];
    const rows = store.scratch.grid_tracks[rows_start..rows_end];

    // 4. Materialize column & row tracks (leading implicit + explicit + trailing implicit).
    build_axis_tracks(
        cols,
        bounds.lead_cols,
        explicit_col_count,
        grid.template_col_repeats,
        grid.template_col_tracks,
        grid.auto_cols,
        inner_w,
        min_inner_w,
        max_inner_w,
        col_gap,
    );
    build_axis_tracks(
        rows,
        bounds.lead_rows,
        explicit_row_count,
        grid.template_row_repeats,
        grid.template_row_tracks,
        grid.auto_rows,
        inner_h,
        min_inner_h,
        max_inner_h,
        row_gap,
    );

    // 5. Mark occupied tracks and collapse empty `auto_fit` tracks (§7.2.3.2).
    for (items) |it| {
        for (cols[it.col_start..it.col_end]) |*t| t.has_items = true;
        for (rows[it.row_start..it.row_end]) |*t| t.has_items = true;
    }
    for (cols) |*t| {
        if (t.is_auto_fit and !t.has_items) {
            t.collapsed = true;
            t.base_size = 0;
            t.growth_limit = 0;
            t.size = 0;
        }
    }
    for (rows) |*t| {
        if (t.is_auto_fit and !t.has_items) {
            t.collapsed = true;
            t.base_size = 0;
            t.growth_limit = 0;
            t.size = 0;
        }
    }

    // 6. Initialize column tracks (§11.4) and mark which items need intrinsic width measures.
    init_tracks(cols, inner_w);
    mark_col_measure_needs(items, cols, inner_w, avail_w);

    return .{
        .stage = .measure_col_min,
        .item_cursor = items_start,
        .items_start = items_start,
        .items_end = items_end,
        .cols_start = cols_start,
        .cols_end = cols_end,
        .rows_start = rows_start,
        .rows_end = rows_end,
        .explicit_col_offset = bounds.lead_cols,
        .explicit_col_count = explicit_col_count,
        .explicit_row_offset = bounds.lead_rows,
        .explicit_row_count = explicit_row_count,
        .inset = inset,
        .border = border,
        .col_gap = col_gap,
        .row_gap = row_gap,
        .definite_w = definite_w,
        .definite_h = definite_h,
        .inner_w = inner_w,
        .inner_h = inner_h,
        .min_w = min_w,
        .max_w = max_w,
        .min_h = min_h,
        .max_h = max_h,
        .avail_w = avail_w,
        .avail_h = avail_h,
        .justify_content = d.justify_content,
        .align_content = d.align_content,
        .justify_items = d.justify_items,
        .align_items = d.align_items,
        .box_sizing = d.box_sizing,
        .aspect_ratio = d.aspect_ratio,
        .contain_size = false,
        .is_containing_block = is_containing_block,
    };
}

pub fn step_grid(
    store: *LayoutStore,
    slot: SlotId,
    input: LayoutInput,
    state: *GridState,
    env: LayoutEnv,
    child_result: ?LayoutOutput,
) StoreError!GridStep {
    const h_inset = state.inset[0] + state.inset[2];
    const v_inset = state.inset[1] + state.inset[3];

    if (state.contain_size and input.run_mode == .compute_size) {
        const fw = state.definite_w orelse intr.clamp_min_max(h_inset, state.min_w, state.max_w);
        const fh = state.definite_h orelse intr.clamp_min_max(v_inset, state.min_h, state.max_h);
        return .{ .done = .{
            .width = fw,
            .height = fh,
            .content_width = fw,
            .content_height = fh,
        } };
    }

    // Consume result from the previously pushed child.
    if (child_result) |out| {
        const prev_idx = state.item_cursor - 1;
        const it = &store.scratch.grid_items[prev_idx];
        switch (state.stage) {
            .measure_col_min => {
                const cd = store.decode_style(it.slot);
                const item_margins = it.margin_left + it.margin_right;
                const min_content_w = out.width + item_margins;
                it.min_content_w = min_content_w;
                it.min_w_contrib = compute_min_contrib(
                    cd.width,
                    cd.min_width,
                    cd.max_width,
                    cd.overflow_x,
                    cd.box_sizing,
                    intr.resolve_inset(cd, state.inner_w, env),
                    true,
                    state.inner_w,
                    out.width,
                    item_margins,
                    env,
                );
                if (!it.needs_col_max) {
                    it.max_content_w = min_content_w;
                }
            },
            .measure_col_max => {
                const item_margins = it.margin_left + it.margin_right;
                it.max_content_w = out.width + item_margins;
                if (!it.needs_col_min) {
                    it.min_content_w = it.max_content_w;
                    it.min_w_contrib = it.max_content_w;
                }
            },
            .measure_row_min => {
                const cd = store.decode_style(it.slot);
                const area_w = span_size(
                    store.scratch.grid_tracks[state.cols_start..state.cols_end],
                    it.col_start,
                    it.col_end,
                    state.col_gap + state.col_extra_gap,
                );
                const item_margins = cd.margin.top.resolve_or_zero(area_w, env) +
                    cd.margin.bottom.resolve_or_zero(area_w, env);
                const min_content_h = out.height + item_margins;
                it.min_content_h = min_content_h;
                it.min_h_contrib = compute_min_contrib(
                    cd.height,
                    cd.min_height,
                    cd.max_height,
                    cd.overflow_y,
                    cd.box_sizing,
                    intr.resolve_inset(cd, area_w, env),
                    false,
                    state.inner_h,
                    out.height,
                    item_margins,
                    env,
                );
                if (!it.needs_row_max) {
                    it.max_content_h = min_content_h;
                }
            },
            .measure_row_max => {
                const cd = store.decode_style(it.slot);
                const area_w = span_size(
                    store.scratch.grid_tracks[state.cols_start..state.cols_end],
                    it.col_start,
                    it.col_end,
                    state.col_gap + state.col_extra_gap,
                );
                const item_margins = cd.margin.top.resolve_or_zero(area_w, env) +
                    cd.margin.bottom.resolve_or_zero(area_w, env);
                it.max_content_h = out.height + item_margins;
                if (!it.needs_row_min) {
                    it.min_content_h = it.max_content_h;
                    it.min_h_contrib = it.max_content_h;
                }
            },
            .layout_items => {
                it.final_w = out.width;
                it.final_h = out.height;
                it.first_baseline = out.first_baseline;
                it.oof_end = store.scratch.oof_len;
            },
        }
    }

    while (true) {
        switch (state.stage) {
            .measure_col_min => {
                while (state.item_cursor < state.items_end) {
                    const idx = state.item_cursor;
                    state.item_cursor += 1;
                    const it = store.scratch.grid_items[idx];
                    if (!it.needs_col_min) continue;
                    return .{
                        .push_child = .{
                            .slot = it.slot,
                            .input = .{
                                .known_width = null,
                                .known_height = null,
                                .parent_width = state.inner_w,
                                .parent_height = state.inner_h,
                                .avail_width = .min_content,
                                .avail_height = if (state.inner_h) |ih|
                                    .{ .definite = ih }
                                else
                                    .max_content,
                                .run_mode = .compute_size,
                            },
                            .is_containing_block = false,
                        },
                    };
                }
                state.stage = .measure_col_max;
                state.item_cursor = state.items_start;
            },

            .measure_col_max => {
                while (state.item_cursor < state.items_end) {
                    const idx = state.item_cursor;
                    state.item_cursor += 1;
                    const it = store.scratch.grid_items[idx];
                    if (!it.needs_col_max) continue;
                    return .{
                        .push_child = .{
                            .slot = it.slot,
                            .input = .{
                                .known_width = null,
                                .known_height = null,
                                .parent_width = state.inner_w,
                                .parent_height = state.inner_h,
                                .avail_width = .max_content,
                                .avail_height = if (state.inner_h) |ih|
                                    .{ .definite = ih }
                                else
                                    .max_content,
                                .run_mode = .compute_size,
                            },
                            .is_containing_block = false,
                        },
                    };
                }

                // Resolve column tracks now that column intrinsic contributions are known.
                const cols = store.scratch.grid_tracks[state.cols_start..state.cols_end];
                const items = store.scratch.grid_items[state.items_start..state.items_end];
                const min_inner_w = @max(0, state.min_w - h_inset);
                const max_inner_w = if (std.math.isFinite(state.max_w))
                    @max(0, state.max_w - h_inset)
                else
                    std.math.inf(f32);

                state.total_cols_w = resolve_axis_tracks(
                    cols,
                    items,
                    true,
                    state.col_gap,
                    state.inner_w,
                    min_inner_w,
                    max_inner_w,
                    state.avail_w,
                    state.justify_content == .stretch,
                );

                const outer_w = state.definite_w orelse intr.clamp_min_max(
                    state.total_cols_w + h_inset,
                    state.min_w,
                    state.max_w,
                );
                state.resolved_inner_w = @max(0, outer_w - h_inset);

                // Compute column offsets with `justify_content`.
                state.col_extra_gap = assign_track_offsets(
                    cols,
                    state.inset[0],
                    state.resolved_inner_w,
                    state.total_cols_w,
                    state.col_gap,
                    state.justify_content,
                );

                // Initialize row tracks and determine which items need intrinsic height measures.
                const rows = store.scratch.grid_tracks[state.rows_start..state.rows_end];
                init_tracks(rows, state.inner_h);
                mark_row_measure_needs(items, rows, state.inner_h, state.avail_h);

                state.stage = .measure_row_min;
                state.item_cursor = state.items_start;
            },

            .measure_row_min => {
                while (state.item_cursor < state.items_end) {
                    const idx = state.item_cursor;
                    state.item_cursor += 1;
                    const it = store.scratch.grid_items[idx];
                    if (!it.needs_row_min) continue;
                    const req_in = make_row_measure_input(store, state, it, .min_content, env);
                    return .{
                        .push_child = .{
                            .slot = it.slot,
                            .input = req_in,
                            .is_containing_block = false,
                        },
                    };
                }
                state.stage = .measure_row_max;
                state.item_cursor = state.items_start;
            },

            .measure_row_max => {
                while (state.item_cursor < state.items_end) {
                    const idx = state.item_cursor;
                    state.item_cursor += 1;
                    const it = store.scratch.grid_items[idx];
                    if (!it.needs_row_max) continue;
                    const req_in = make_row_measure_input(store, state, it, .max_content, env);
                    return .{
                        .push_child = .{
                            .slot = it.slot,
                            .input = req_in,
                            .is_containing_block = false,
                        },
                    };
                }

                // Resolve row tracks.
                const rows = store.scratch.grid_tracks[state.rows_start..state.rows_end];
                const items = store.scratch.grid_items[state.items_start..state.items_end];
                const min_inner_h = @max(0, state.min_h - v_inset);
                const max_inner_h = if (std.math.isFinite(state.max_h))
                    @max(0, state.max_h - v_inset)
                else
                    std.math.inf(f32);

                // For indefinite container height (`inner_h == null`), avoid expanding `fr` or
                // stretching `auto` to viewport height; size intrinsically unless definite.
                const row_track_avail: AvailableSpace = if (state.inner_h) |ih|
                    .{ .definite = ih }
                else switch (state.avail_h) {
                    .min_content => .min_content,
                    .max_content, .definite => .max_content,
                };

                state.total_rows_h = resolve_axis_tracks(
                    rows,
                    items,
                    false,
                    state.row_gap,
                    state.inner_h,
                    min_inner_h,
                    max_inner_h,
                    row_track_avail,
                    state.align_content == .stretch,
                );

                const final_w = state.definite_w orelse intr.clamp_min_max(
                    state.total_cols_w + h_inset,
                    state.min_w,
                    state.max_w,
                );
                const final_h = state.definite_h orelse intr.clamp_min_max(
                    state.total_rows_h + v_inset,
                    state.min_h,
                    state.max_h,
                );

                if (input.run_mode == .compute_size) {
                    return .{ .done = .{
                        .width = final_w,
                        .height = final_h,
                        .content_width = state.total_cols_w + h_inset,
                        .content_height = state.total_rows_h + v_inset,
                        .first_baseline = std.math.nan(f32),
                    } };
                }

                state.resolved_inner_h = @max(0, final_h - v_inset);
                state.row_extra_gap = assign_track_offsets(
                    rows,
                    state.inset[1],
                    state.resolved_inner_h,
                    state.total_rows_h,
                    state.row_gap,
                    align_content_to_justify(state.align_content),
                );

                state.stage = .layout_items;
                state.item_cursor = state.items_start;
            },

            .layout_items => {
                while (state.item_cursor < state.items_end) {
                    const idx = state.item_cursor;
                    state.item_cursor += 1;
                    const it = &store.scratch.grid_items[idx];
                    it.oof_start = store.scratch.oof_len;

                    const cols = store.scratch.grid_tracks[state.cols_start..state.cols_end];
                    const rows = store.scratch.grid_tracks[state.rows_start..state.rows_end];
                    const area_w = span_size(
                        cols,
                        it.col_start,
                        it.col_end,
                        state.col_gap + state.col_extra_gap,
                    );
                    const area_h = span_size(
                        rows,
                        it.row_start,
                        it.row_end,
                        state.row_gap + state.row_extra_gap,
                    );

                    const cd = store.decode_style(it.slot);
                    const c_inset = intr.resolve_inset(cd, area_w, env);
                    const ch_inset = c_inset[0] + c_inset[2];
                    const cv_inset = c_inset[1] + c_inset[3];

                    const ml = cd.margin.left.resolve_or_zero(area_w, env);
                    const mr = cd.margin.right.resolve_or_zero(area_w, env);
                    const mt = cd.margin.top.resolve_or_zero(area_w, env);
                    const mb = cd.margin.bottom.resolve_or_zero(area_w, env);
                    it.margin_left = ml;
                    it.margin_right = mr;
                    it.margin_top = mt;
                    it.margin_bottom = mb;

                    const c_min_w = intr.resolve_min_border_box(
                        cd.min_width,
                        area_w,
                        ch_inset,
                        cd.box_sizing,
                        env,
                    );
                    const c_max_w = intr.resolve_max_border_box(
                        cd.max_width,
                        area_w,
                        ch_inset,
                        cd.box_sizing,
                        env,
                    );
                    const c_min_h = intr.resolve_min_border_box(
                        cd.min_height,
                        area_h,
                        cv_inset,
                        cd.box_sizing,
                        env,
                    );
                    const c_max_h = intr.resolve_max_border_box(
                        cd.max_height,
                        area_h,
                        cv_inset,
                        cd.box_sizing,
                        env,
                    );

                    const style_w = intr.resolve_dim_border_box(
                        cd.width,
                        area_w,
                        ch_inset,
                        cd.box_sizing,
                        env,
                    );
                    const style_h = intr.resolve_dim_border_box(
                        cd.height,
                        area_h,
                        cv_inset,
                        cd.box_sizing,
                        env,
                    );

                    var kw: ?f32 = style_w;
                    var kh: ?f32 = style_h;
                    if (cd.aspect_ratio != null and (kw != null or kh != null)) {
                        const pair = intr.apply_aspect_ratio(
                            kw,
                            kh,
                            cd.aspect_ratio,
                            ch_inset,
                            cv_inset,
                            cd.box_sizing,
                        );
                        kw = pair.w;
                        kh = pair.h;
                    }

                    if (kw == null and it.width_is_auto and it.justify_self == .stretch and
                        !it.margin_auto_l and !it.margin_auto_r)
                    {
                        kw = @max(0, area_w - ml - mr);
                    }
                    if (kh == null and it.height_is_auto and it.align_self == .stretch and
                        !it.margin_auto_t and !it.margin_auto_b)
                    {
                        kh = @max(0, area_h - mt - mb);
                    }

                    if (kw) |w| kw = intr.clamp_min_max(w, c_min_w, c_max_w);
                    if (kh) |h| kh = intr.clamp_min_max(h, c_min_h, c_max_h);

                    const child_is_cb = store.styles[it.slot.idx()].box_flags.position != .static;
                    return .{
                        .push_child = .{
                            .slot = it.slot,
                            .input = .{
                                .known_width = kw,
                                .known_height = kh,
                                .parent_width = area_w,
                                .parent_height = area_h,
                                .avail_width = .{ .definite = kw orelse @max(0, area_w - ml - mr) },
                                .avail_height = .{
                                    .definite = kh orelse @max(0, area_h - mt - mb),
                                },
                                .run_mode = .perform_layout,
                            },
                            .is_containing_block = child_is_cb,
                        },
                    };
                }

                // All items laid out: finalize positions, baselines, OOF bubbling, and direct OOFs.
                const out = try finalize_grid_layout(store, slot, state);
                return .{ .done = out };
            },
        }
    }
}

fn finalize_grid_layout(
    store: *LayoutStore,
    slot: SlotId,
    state: *GridState,
) StoreError!LayoutOutput {
    const h_inset = state.inset[0] + state.inset[2];
    const v_inset = state.inset[1] + state.inset[3];
    const final_w = state.definite_w orelse intr.clamp_min_max(
        state.total_cols_w + h_inset,
        state.min_w,
        state.max_w,
    );
    const final_h = state.definite_h orelse intr.clamp_min_max(
        state.total_rows_h + v_inset,
        state.min_h,
        state.max_h,
    );

    const cols = store.scratch.grid_tracks[state.cols_start..state.cols_end];
    const rows = store.scratch.grid_tracks[state.rows_start..state.rows_end];
    const items = store.scratch.grid_items[state.items_start..state.items_end];

    var content_w: f32 = final_w;
    var content_h: f32 = final_h;

    for (items) |*it| {
        const area_x = track_start_offset(cols, it.col_start, state.inset[0]);
        const area_y = track_start_offset(rows, it.row_start, state.inset[1]);
        const area_w = span_size(
            cols,
            it.col_start,
            it.col_end,
            state.col_gap + state.col_extra_gap,
        );
        const area_h = span_size(
            rows,
            it.row_start,
            it.row_end,
            state.row_gap + state.row_extra_gap,
        );

        const pos_x = align_in_area(
            area_x,
            area_w,
            it.final_w,
            it.margin_left,
            it.margin_right,
            it.margin_auto_l,
            it.margin_auto_r,
            it.justify_self,
            0,
            std.math.nan(f32),
        );

        var row_max_ascent: f32 = 0;
        if (it.align_self == .baseline and !it.margin_auto_t and !it.margin_auto_b) {
            for (items) |other| {
                if (other.row_start == it.row_start and other.align_self == .baseline and
                    !other.margin_auto_t and !other.margin_auto_b)
                {
                    const bl = if (!std.math.isNan(other.first_baseline))
                        other.first_baseline
                    else
                        other.final_h;
                    row_max_ascent = @max(row_max_ascent, other.margin_top + bl);
                }
            }
        }

        const pos_y = align_in_area(
            area_y,
            area_h,
            it.final_h,
            it.margin_top,
            it.margin_bottom,
            it.margin_auto_t,
            it.margin_auto_b,
            it.align_self,
            row_max_ascent,
            it.first_baseline,
        );

        it.pos_x = pos_x;
        it.pos_y = pos_y;
        store.unrounded_pos[it.slot.idx()] = .{ pos_x, pos_y };

        // Bubble escaping OOF descendants from non-positioned items.
        if (store.styles[it.slot.idx()].box_flags.position == .static and
            it.oof_end > it.oof_start)
        {
            for (store.scratch.oof_queue[it.oof_start..it.oof_end]) |*oof| {
                oof.parent_offset_x += pos_x;
                oof.parent_offset_y += pos_y;
            }
        }

        const c_ext = store.box_extras[it.slot.idx()];
        const child_w = if (it.overflow_x == .visible)
            @max(it.final_w, c_ext.content_width)
        else
            it.final_w;
        const child_h = if (it.overflow_y == .visible)
            @max(it.final_h, c_ext.content_height)
        else
            it.final_h;
        content_w = @max(content_w, pos_x + child_w + state.inset[2]);
        content_h = @max(content_h, pos_y + child_h + state.inset[3]);
    }

    // Queue direct `position: .absolute` children (anchoring to grid lines if CB & placed).
    const pad_x0 = state.border[0];
    const pad_y0 = state.border[1];
    const pad_x1 = @max(pad_x0, final_w - state.border[2]);
    const pad_y1 = @max(pad_y0, final_h - state.border[3]);

    for (store.children_of(slot)) |child| {
        const c_meta = store.meta[child.idx()];
        if (c_meta.is_display_none()) continue;
        if (store.styles[child.idx()].box_flags.position != .absolute) continue;

        if (store.scratch.oof_len >= store.scratch.oof_queue.len) {
            return error.CapacityExceeded;
        }
        const cd = store.decode_style(child);
        const has_grid_lines = cd.grid_col.start.kind != .auto or cd.grid_col.end.kind != .auto or
            cd.grid_row.start.kind != .auto or cd.grid_row.end.kind != .auto;

        if (state.is_containing_block and has_grid_lines) {
            const cx_bounds = resolve_abs_grid_bounds(
                cd.grid_col,
                cols,
                state.explicit_col_offset,
                state.explicit_col_count,
                pad_x0,
                pad_x1,
                state.col_gap + state.col_extra_gap,
            );
            const cy_bounds = resolve_abs_grid_bounds(
                cd.grid_row,
                rows,
                state.explicit_row_offset,
                state.explicit_row_count,
                pad_y0,
                pad_y1,
                state.row_gap + state.row_extra_gap,
            );
            store.scratch.oof_queue[store.scratch.oof_len] = .{
                .slot = child,
                .parent_offset_x = 0,
                .parent_offset_y = 0,
                .static_local_x = cx_bounds[0],
                .static_local_y = cy_bounds[0],
                .has_cb_override = true,
                .cb_x = cx_bounds[0],
                .cb_y = cy_bounds[0],
                .cb_w = @max(0, cx_bounds[1] - cx_bounds[0]),
                .cb_h = @max(0, cy_bounds[1] - cy_bounds[0]),
            };
        } else {
            store.scratch.oof_queue[store.scratch.oof_len] = .{
                .slot = child,
                .parent_offset_x = 0,
                .parent_offset_y = 0,
                .static_local_x = state.inset[0],
                .static_local_y = state.inset[1],
            };
        }
        store.scratch.oof_len += 1;
    }

    const first_baseline = synthesize_baseline(items);

    const s_idx = slot.idx();
    store.unrounded_size[s_idx] = .{ final_w, final_h };
    store.unrounded_inset[s_idx] = state.inset;
    store.box_extras[s_idx] = .{
        .content_width = content_w,
        .content_height = content_h,
        .first_baseline = first_baseline,
        .flags = 0,
    };

    return .{
        .width = final_w,
        .height = final_h,
        .content_width = content_w,
        .content_height = content_h,
        .first_baseline = first_baseline,
    };
}

// --- Track expansion & auto_fill / auto_fit repetition (§7.2.3.2) ---

fn track_auto_repeat_size(t: st.GridTrack, ref_size: ?f32) f32 {
    if (t.max_tag == .fixed) return @max(0, t.max_val);
    if (t.max_tag == .percent) {
        if (ref_size) |rs| return @max(0, t.max_val * rs);
    }
    if (t.min_tag == .fixed) return @max(0, t.min_val);
    if (t.min_tag == .percent) {
        if (ref_size) |rs| return @max(0, t.min_val * rs);
    }
    return 0;
}

fn compute_auto_repeat_count(
    reps: []const st.RepeatSpan,
    tracks: []const st.GridTrack,
    target_rep_idx: usize,
    inner_size: ?f32,
    min_inner: f32,
    max_inner: f32,
    gap: f32,
) u16 {
    const rep = reps[target_rep_idx];
    if (rep.track_len == 0) return 0;

    const ref_size: ?f32 = inner_size orelse if (std.math.isFinite(max_inner)) max_inner else null;
    const use_ceil = (inner_size == null and !std.math.isFinite(max_inner) and min_inner > 0);
    const target_size: f32 = inner_size orelse
        if (std.math.isFinite(max_inner)) max_inner else if (min_inner > 0) min_inner else return 1;

    var pattern_sum: f32 = 0;
    for (tracks[rep.track_start .. rep.track_start + rep.track_len]) |t| {
        pattern_sum += track_auto_repeat_size(t, ref_size);
    }
    const k: f32 = @floatFromInt(rep.track_len);
    const step = pattern_sum + k * gap;
    if (step <= 0) return 1;

    var other_count: u32 = 0;
    var other_sum: f32 = 0;
    for (reps, 0..) |other, idx| {
        if (idx == target_rep_idx) continue;
        const c: u32 = if (other.kind == .count) other.count else 1;
        other_count += c * other.track_len;
        var s: f32 = 0;
        for (tracks[other.track_start .. other.track_start + other.track_len]) |t| {
            s += track_auto_repeat_size(t, ref_size);
        }
        other_sum += s * @as(f32, @floatFromInt(c));
    }

    const other_gaps = @as(f32, @floatFromInt(other_count)) * gap;
    const avail_for_rep = target_size + gap - other_sum - other_gaps;
    if (avail_for_rep <= 0) return 1;

    const raw = if (use_ceil) @ceil(avail_for_rep / step) else @floor(avail_for_rep / step);
    if (raw < 1.0) return 1;
    if (raw > 1024.0) return 1024;
    return @intFromFloat(raw);
}

fn count_explicit_tracks(
    reps: []const st.RepeatSpan,
    tracks: []const st.GridTrack,
    inner_size: ?f32,
    min_inner: f32,
    max_inner: f32,
    gap: f32,
) u16 {
    var total: u32 = 0;
    for (reps, 0..) |rep, idx| {
        const mult: u32 = switch (rep.kind) {
            .count => rep.count,
            .auto_fill, .auto_fit => compute_auto_repeat_count(
                reps,
                tracks,
                idx,
                inner_size,
                min_inner,
                max_inner,
                gap,
            ),
        };
        total += mult * rep.track_len;
    }
    return @intCast(@min(total, 4096));
}

fn build_axis_tracks(
    out: []GridSolvedTrack,
    lead_implicit: u16,
    explicit_count: u16,
    reps: []const st.RepeatSpan,
    tracks: []const st.GridTrack,
    auto_tracks: []const st.GridTrack,
    inner_size: ?f32,
    min_inner: f32,
    max_inner: f32,
    gap: f32,
) void {
    // Leading implicit tracks (indices 0..lead_implicit, cycling backwards from auto_tracks).
    var i: usize = 0;
    while (i < lead_implicit) : (i += 1) {
        const dist_before: usize = lead_implicit - i;
        const spec = if (auto_tracks.len > 0) blk: {
            const m = dist_before % auto_tracks.len;
            break :blk auto_tracks[if (m == 0) 0 else auto_tracks.len - m];
        } else st.GridTrack.auto;
        out[i] = .{ .spec = spec };
    }

    // Explicit tracks.
    var cursor: usize = lead_implicit;
    const explicit_end = @min(out.len, @as(usize, lead_implicit) + explicit_count);
    for (reps, 0..) |rep, idx| {
        const mult: u32 = switch (rep.kind) {
            .count => rep.count,
            .auto_fill, .auto_fit => compute_auto_repeat_count(
                reps,
                tracks,
                idx,
                inner_size,
                min_inner,
                max_inner,
                gap,
            ),
        };
        const is_af = rep.kind == .auto_fit;
        var r: u32 = 0;
        while (r < mult) : (r += 1) {
            for (tracks[rep.track_start .. rep.track_start + rep.track_len]) |t| {
                if (cursor >= explicit_end) break;
                out[cursor] = .{ .spec = t, .is_auto_fit = is_af };
                cursor += 1;
            }
        }
    }

    // Trailing implicit tracks.
    var trail_idx: usize = 0;
    while (cursor < out.len) : (cursor += 1) {
        const spec = if (auto_tracks.len > 0)
            auto_tracks[trail_idx % auto_tracks.len]
        else
            st.GridTrack.auto;
        out[cursor] = .{ .spec = spec };
        trail_idx += 1;
    }
}

// --- CSS Grid §8.5 Item Placement Algorithm ---

const ResolvedAxis = union(enum) {
    definite: struct { start: i32, end: i32 },
    auto_span: i32,
};

fn resolve_grid_line(p: st.GridPlacement, explicit_count: i32) ?i32 {
    if (p.kind != .line) return null;
    const v: i32 = p.value;
    if (v == 0) return null;
    if (v > 0) return v - 1;
    return explicit_count + 1 + v;
}

fn resolve_axis_placement(line: st.GridLine, explicit_count: u16) ResolvedAxis {
    const ec: i32 = explicit_count;
    const s_line = resolve_grid_line(line.start, ec);
    const e_line = resolve_grid_line(line.end, ec);

    if (s_line != null and e_line != null) {
        var s = s_line.?;
        var e = e_line.?;
        if (s > e) {
            const tmp = s;
            s = e;
            e = tmp;
        }
        if (s == e) e = s + 1;
        return .{ .definite = .{ .start = s, .end = e } };
    }
    if (s_line) |s| {
        const sp: i32 = if (line.end.kind == .span and line.end.value > 0) line.end.value else 1;
        return .{ .definite = .{ .start = s, .end = s + sp } };
    }
    if (e_line) |e| {
        const sp: i32 = if (line.start.kind == .span and line.start.value > 0)
            line.start.value
        else
            1;
        return .{ .definite = .{ .start = e - sp, .end = e } };
    }
    const sp: i32 = if (line.start.kind == .span and line.start.value > 0)
        line.start.value
    else if (line.end.kind == .span and line.end.value > 0)
        line.end.value
    else
        1;
    return .{ .auto_span = sp };
}

const PlacementBounds = struct {
    lead_cols: u16,
    lead_rows: u16,
    total_cols: u32,
    total_rows: u32,
};

inline fn enc(v: i32) u16 {
    return @intCast(@max(0, @min(std.math.maxInt(u16) - 1, v + PLACE_BIAS)));
}

inline fn dec(v: u16) i32 {
    return @as(i32, v) - PLACE_BIAS;
}

fn area_overlaps_placed(items: []const GridItem, c0: i32, c1: i32, r0: i32, r1: i32) bool {
    for (items) |it| {
        if (it.col_start == UNPLACED) continue;
        const ic0 = dec(it.col_start);
        const ic1 = dec(it.col_end);
        const ir0 = dec(it.row_start);
        const ir1 = dec(it.row_end);
        if (c0 < ic1 and ic0 < c1 and r0 < ir1 and ir0 < r1) return true;
    }
    return false;
}

const OccGrid = struct {
    bits: []u64,
    pri_base: i32,
    sec_base: i32,
    sec_width: u32,
    max_pri_rows: u32,
    active: bool,

    fn init(bits: []u64, pri_base: i32, sec_base: i32, sec_width: u32) OccGrid {
        if (sec_width == 0 or bits.len == 0) {
            return .{
                .bits = bits,
                .pri_base = pri_base,
                .sec_base = sec_base,
                .sec_width = sec_width,
                .max_pri_rows = 0,
                .active = false,
            };
        }
        const total_bits: u32 = @intCast(bits.len * 64);
        const max_rows = total_bits / sec_width;
        if (max_rows == 0) {
            return .{
                .bits = bits,
                .pri_base = pri_base,
                .sec_base = sec_base,
                .sec_width = sec_width,
                .max_pri_rows = 0,
                .active = false,
            };
        }
        @memset(bits, 0);
        return .{
            .bits = bits,
            .pri_base = pri_base,
            .sec_base = sec_base,
            .sec_width = sec_width,
            .max_pri_rows = max_rows,
            .active = true,
        };
    }

    fn mark(self: *OccGrid, p0: i32, p1: i32, s0: i32, s1: i32) void {
        if (!self.active) return;
        const pri_end = self.pri_base + @as(i32, @intCast(self.max_pri_rows));
        const sec_end = self.sec_base + @as(i32, @intCast(self.sec_width));
        var p = p0;
        while (p < p1) : (p += 1) {
            if (p < self.pri_base or p >= pri_end) continue;
            var s = s0;
            while (s < s1) : (s += 1) {
                if (s < self.sec_base or s >= sec_end) continue;
                const bit_idx: u32 = @as(u32, @intCast(p - self.pri_base)) * self.sec_width +
                    @as(u32, @intCast(s - self.sec_base));
                self.bits[bit_idx >> 6] |= (@as(u64, 1) << @intCast(bit_idx & 63));
            }
        }
    }

    fn is_free(
        self: *const OccGrid,
        items: []const GridItem,
        is_row_flow: bool,
        p0: i32,
        p1: i32,
        s0: i32,
        s1: i32,
    ) bool {
        if (self.active and
            p0 >= self.pri_base and p1 <= self.pri_base + @as(i32, @intCast(self.max_pri_rows)) and
            s0 >= self.sec_base and s1 <= self.sec_base + @as(i32, @intCast(self.sec_width)))
        {
            var p = p0;
            while (p < p1) : (p += 1) {
                var s = s0;
                while (s < s1) : (s += 1) {
                    const bit_idx: u32 = @as(u32, @intCast(p - self.pri_base)) * self.sec_width +
                        @as(u32, @intCast(s - self.sec_base));
                    if ((self.bits[bit_idx >> 6] & (@as(u64, 1) << @intCast(bit_idx & 63))) != 0) {
                        return false;
                    }
                }
            }
            return true;
        }
        const c0 = if (is_row_flow) s0 else p0;
        const c1 = if (is_row_flow) s1 else p1;
        const r0 = if (is_row_flow) p0 else s0;
        const r1 = if (is_row_flow) p1 else s1;
        return !area_overlaps_placed(items, c0, c1, r0, r1);
    }
};

fn place_items(
    items: []GridItem,
    explicit_cols: u16,
    explicit_rows: u16,
    auto_flow: st.GridAutoFlow,
    occ_bits: []u64,
) PlacementBounds {
    for (items) |*it| {
        it.col_start = UNPLACED;
        it.col_end = UNPLACED;
        it.row_start = UNPLACED;
        it.row_end = UNPLACED;
    }

    const is_row_flow = auto_flow == .row or auto_flow == .row_dense;
    const is_dense = auto_flow == .row_dense or auto_flow == .column_dense;

    var min_col: i32 = 0;
    var max_col: i32 = explicit_cols;
    var min_row: i32 = 0;
    var max_row: i32 = explicit_rows;

    // Step 1: Place items with definite position on BOTH axes (may overlap).
    for (items) |*it| {
        const col_res = resolve_axis_placement(it.raw_col, explicit_cols);
        const row_res = resolve_axis_placement(it.raw_row, explicit_rows);
        if (col_res == .definite and row_res == .definite) {
            const c = col_res.definite;
            const r = row_res.definite;
            it.col_start = enc(c.start);
            it.col_end = enc(c.end);
            it.row_start = enc(r.start);
            it.row_end = enc(r.end);
            min_col = @min(min_col, c.start);
            max_col = @max(max_col, c.end);
            min_row = @min(min_row, r.start);
            max_row = @max(max_row, r.end);
        }
    }

    // Step 2: Place items locked to a definite primary axis (row in row-flow, col in col-flow).
    for (items, 0..) |*it, idx| {
        if (it.col_start != UNPLACED) continue;
        const col_res = resolve_axis_placement(it.raw_col, explicit_cols);
        const row_res = resolve_axis_placement(it.raw_row, explicit_rows);
        const pri_res = if (is_row_flow) row_res else col_res;
        const sec_res = if (is_row_flow) col_res else row_res;
        if (pri_res != .definite) continue;

        const p = pri_res.definite;
        const s_span = sec_res.auto_span;
        var s_pos: i32 = if (is_row_flow) min_col else min_row;

        // In sparse mode, advance past items placed by Step 2 on overlapping primary tracks.
        if (!is_dense) {
            for (items[0..idx]) |prev| {
                if (prev.col_start == UNPLACED) continue;
                const prev_col = resolve_axis_placement(prev.raw_col, explicit_cols);
                const prev_row = resolve_axis_placement(prev.raw_row, explicit_rows);
                const prev_pri_def = if (is_row_flow)
                    prev_row == .definite
                else
                    prev_col == .definite;
                const prev_sec_def = if (is_row_flow)
                    prev_col == .definite
                else
                    prev_row == .definite;
                if (!prev_pri_def or prev_sec_def) continue;
                const pp0 = dec(if (is_row_flow) prev.row_start else prev.col_start);
                const pp1 = dec(if (is_row_flow) prev.row_end else prev.col_end);
                if (p.start < pp1 and pp0 < p.end) {
                    const ps1 = dec(if (is_row_flow) prev.col_end else prev.row_end);
                    s_pos = @max(s_pos, ps1);
                }
            }
        }

        while (true) {
            const c0 = if (is_row_flow) s_pos else p.start;
            const c1 = if (is_row_flow) s_pos + s_span else p.end;
            const r0 = if (is_row_flow) p.start else s_pos;
            const r1 = if (is_row_flow) p.end else s_pos + s_span;
            if (!area_overlaps_placed(items, c0, c1, r0, r1)) {
                it.col_start = enc(c0);
                it.col_end = enc(c1);
                it.row_start = enc(r0);
                it.row_end = enc(r1);
                min_col = @min(min_col, c0);
                max_col = @max(max_col, c1);
                min_row = @min(min_row, r0);
                max_row = @max(max_row, r1);
                break;
            }
            s_pos += 1;
        }
    }

    // Step 3: Determine implicit grid secondary-axis count before auto-placement cursor.
    var max_unplaced_sec_span: i32 = 1;
    for (items) |it| {
        if (it.col_start != UNPLACED) continue;
        const sec_res = if (is_row_flow)
            resolve_axis_placement(it.raw_col, explicit_cols)
        else
            resolve_axis_placement(it.raw_row, explicit_rows);
        switch (sec_res) {
            .definite => |d| {
                if (is_row_flow) {
                    min_col = @min(min_col, d.start);
                    max_col = @max(max_col, d.end);
                } else {
                    min_row = @min(min_row, d.start);
                    max_row = @max(max_row, d.end);
                }
            },
            .auto_span => |sp| {
                max_unplaced_sec_span = @max(max_unplaced_sec_span, sp);
            },
        }
    }

    const min_sec = if (is_row_flow) min_col else min_row;
    const min_pri = if (is_row_flow) min_row else min_col;
    var sec_count: i32 = if (is_row_flow) (max_col - min_col) else (max_row - min_row);
    sec_count = @max(sec_count, max_unplaced_sec_span);
    if (sec_count < 1) sec_count = 1;

    // Initialize O(1) occupancy bitmap for Step 4 when grid is large.
    var occ = OccGrid.init(
        if (items.len > 32) occ_bits else &.{},
        min_pri,
        min_sec,
        @intCast(sec_count),
    );
    if (occ.active) {
        for (items) |it| {
            if (it.col_start == UNPLACED) continue;
            const p0 = dec(if (is_row_flow) it.row_start else it.col_start);
            const p1 = dec(if (is_row_flow) it.row_end else it.col_end);
            const s0 = dec(if (is_row_flow) it.col_start else it.row_start);
            const s1 = dec(if (is_row_flow) it.col_end else it.row_end);
            occ.mark(p0, p1, s0, s1);
        }
    }

    // Step 4: Auto-placement cursor for remaining (secondary-locked & fully auto) items.
    var cur_pri: i32 = min_pri;
    var cur_sec: i32 = min_sec;

    for (items) |*it| {
        if (it.col_start != UNPLACED) continue;
        const col_res = resolve_axis_placement(it.raw_col, explicit_cols);
        const row_res = resolve_axis_placement(it.raw_row, explicit_rows);
        const pri_res = if (is_row_flow) row_res else col_res;
        const sec_res = if (is_row_flow) col_res else row_res;
        const p_span = pri_res.auto_span;

        switch (sec_res) {
            .definite => |s| {
                if (is_dense) {
                    cur_pri = min_pri;
                } else {
                    if (s.start < cur_sec) {
                        cur_pri += 1;
                    }
                    cur_sec = s.start;
                }
                while (!occ.is_free(
                    items,
                    is_row_flow,
                    cur_pri,
                    cur_pri + p_span,
                    s.start,
                    s.end,
                )) {
                    cur_pri += 1;
                }
                const c0 = if (is_row_flow) s.start else cur_pri;
                const c1 = if (is_row_flow) s.end else cur_pri + p_span;
                const r0 = if (is_row_flow) cur_pri else s.start;
                const r1 = if (is_row_flow) cur_pri + p_span else s.end;
                it.col_start = enc(c0);
                it.col_end = enc(c1);
                it.row_start = enc(r0);
                it.row_end = enc(r1);
                occ.mark(cur_pri, cur_pri + p_span, s.start, s.end);
                min_col = @min(min_col, c0);
                max_col = @max(max_col, c1);
                min_row = @min(min_row, r0);
                max_row = @max(max_row, r1);
                if (!is_dense) {
                    cur_sec = s.end;
                }
            },
            .auto_span => |s_span| {
                if (is_dense) {
                    cur_pri = min_pri;
                    cur_sec = min_sec;
                }
                const sec_limit = min_sec + sec_count;
                while (true) {
                    if (cur_sec + s_span > sec_limit) {
                        if (cur_sec == min_sec) {
                            // Span exceeds current sec_count; check at min_sec.
                            if (occ.is_free(
                                items,
                                is_row_flow,
                                cur_pri,
                                cur_pri + p_span,
                                cur_sec,
                                cur_sec + s_span,
                            )) {
                                break;
                            }
                            cur_pri += 1;
                            continue;
                        }
                        cur_sec = min_sec;
                        cur_pri += 1;
                        continue;
                    }
                    if (occ.is_free(
                        items,
                        is_row_flow,
                        cur_pri,
                        cur_pri + p_span,
                        cur_sec,
                        cur_sec + s_span,
                    )) {
                        break;
                    }
                    cur_sec += 1;
                }
                const c0 = if (is_row_flow) cur_sec else cur_pri;
                const c1 = if (is_row_flow) cur_sec + s_span else cur_pri + p_span;
                const r0 = if (is_row_flow) cur_pri else cur_sec;
                const r1 = if (is_row_flow) cur_pri + p_span else cur_sec + s_span;
                it.col_start = enc(c0);
                it.col_end = enc(c1);
                it.row_start = enc(r0);
                it.row_end = enc(r1);
                occ.mark(cur_pri, cur_pri + p_span, cur_sec, cur_sec + s_span);
                min_col = @min(min_col, c0);
                max_col = @max(max_col, c1);
                min_row = @min(min_row, r0);
                max_row = @max(max_row, r1);
                if (!is_dense) {
                    cur_sec += s_span;
                }
            },
        }
    }

    // Shift all items to 0-based indices relative to `(min_col, min_row)`.
    const col_shift = @min(@as(i32, 0), min_col);
    const row_shift = @min(@as(i32, 0), min_row);
    const col_end_bound = @max(@as(i32, explicit_cols), max_col);
    const row_end_bound = @max(@as(i32, explicit_rows), max_row);

    for (items) |*it| {
        it.col_start = @intCast(dec(it.col_start) - col_shift);
        it.col_end = @intCast(dec(it.col_end) - col_shift);
        it.row_start = @intCast(dec(it.row_start) - row_shift);
        it.row_end = @intCast(dec(it.row_end) - row_shift);
    }

    return .{
        .lead_cols = @intCast(-col_shift),
        .lead_rows = @intCast(-row_shift),
        .total_cols = @intCast(@max(@as(i32, 0), col_end_bound - col_shift)),
        .total_rows = @intCast(@max(@as(i32, 0), row_end_bound - row_shift)),
    };
}

// --- CSS Grid §11 Track Sizing Algorithm ---

fn is_intrinsic_min_tag(tag: st.TrackTag, container_definite: bool) bool {
    return switch (tag) {
        .auto, .min_content, .max_content, .fit_content_px, .fit_content_percent => true,
        .percent => !container_definite,
        .fixed, .fr => false,
    };
}

fn is_intrinsic_max_tag(tag: st.TrackTag, container_definite: bool) bool {
    return switch (tag) {
        .auto, .min_content, .max_content, .fit_content_px, .fit_content_percent => true,
        .percent => !container_definite,
        .fixed, .fr => false,
    };
}

fn resolve_fit_limit(spec: st.GridTrack, container_inner: ?f32) f32 {
    return switch (spec.max_tag) {
        .fit_content_px => @max(0, spec.max_val),
        .fit_content_percent => if (container_inner) |ci|
            @max(0, spec.max_val * ci)
        else
            std.math.inf(f32),
        else => std.math.inf(f32),
    };
}

fn init_tracks(tracks: []GridSolvedTrack, container_inner: ?f32) void {
    for (tracks) |*t| {
        if (t.collapsed) {
            t.base_size = 0;
            t.growth_limit = 0;
            t.size = 0;
            continue;
        }
        t.base_size = switch (t.spec.min_tag) {
            .fixed => @max(0, t.spec.min_val),
            .percent => if (container_inner) |ci| @max(0, t.spec.min_val * ci) else 0,
            .auto, .min_content, .max_content, .fr, .fit_content_px, .fit_content_percent => 0,
        };
        t.growth_limit = switch (t.spec.max_tag) {
            .fixed => @max(0, t.spec.max_val),
            .percent => if (container_inner) |ci|
                @max(0, t.spec.max_val * ci)
            else
                std.math.inf(f32),
            .auto,
            .min_content,
            .max_content,
            .fr,
            .fit_content_px,
            .fit_content_percent,
            => std.math.inf(f32),
        };
        if (t.growth_limit < t.base_size) {
            t.growth_limit = t.base_size;
        }
        t.infinitely_growable = false;
        t.planned_increase = 0;
        t.item_incurred_increase = 0;
    }
}

fn mark_col_measure_needs(
    items: []GridItem,
    cols: []const GridSolvedTrack,
    inner_w: ?f32,
    avail_w: AvailableSpace,
) void {
    const def = inner_w != null;
    for (items) |*it| {
        var need_min = false;
        var need_max = false;
        for (cols[it.col_start..it.col_end]) |t| {
            if (t.collapsed) continue;
            if (is_intrinsic_min_tag(t.spec.min_tag, def)) {
                need_min = true;
                if (t.spec.min_tag == .max_content) need_max = true;
            }
            if (is_intrinsic_max_tag(t.spec.max_tag, def)) {
                need_min = true;
                if (t.spec.max_tag != .min_content) need_max = true;
            }
            if (t.spec.max_tag == .fr and (!def or avail_w != .definite)) {
                need_min = true;
                need_max = true;
            }
        }
        it.needs_col_min = need_min;
        it.needs_col_max = need_max;
    }
}

fn mark_row_measure_needs(
    items: []GridItem,
    rows: []const GridSolvedTrack,
    inner_h: ?f32,
    avail_h: AvailableSpace,
) void {
    const def = inner_h != null;
    for (items) |*it| {
        var need_min = false;
        var need_max = false;
        for (rows[it.row_start..it.row_end]) |t| {
            if (t.collapsed) continue;
            if (is_intrinsic_min_tag(t.spec.min_tag, def)) {
                need_min = true;
                if (t.spec.min_tag == .max_content) need_max = true;
            }
            if (is_intrinsic_max_tag(t.spec.max_tag, def)) {
                need_min = true;
                if (t.spec.max_tag != .min_content) need_max = true;
            }
            if (t.spec.max_tag == .fr and (!def or avail_h != .definite)) {
                need_min = true;
                need_max = true;
            }
        }
        it.needs_row_min = need_min;
        it.needs_row_max = need_max;
    }
}

fn compute_min_contrib(
    size_dim: st.Dimension,
    min_dim: st.Dimension,
    max_dim: st.Dimension,
    overflow: st.Overflow,
    box_sizing: st.BoxSizing,
    inset: [4]f32,
    is_horiz: bool,
    parent_dim: ?f32,
    measured_min_content: f32,
    item_margins: f32,
    env: LayoutEnv,
) f32 {
    const axis_inset = if (is_horiz) inset[0] + inset[2] else inset[1] + inset[3];
    const min_b = intr.resolve_min_border_box(min_dim, parent_dim, axis_inset, box_sizing, env);
    const max_b = intr.resolve_max_border_box(max_dim, parent_dim, axis_inset, box_sizing, env);

    // Per CSS Grid §6.6 / §11.5: a definite preferred size sets the min-content contribution
    // (floored by min-size and clamped by max-size) even when overflow != .visible.
    if (intr.resolve_dim_border_box(
        size_dim,
        parent_dim,
        axis_inset,
        box_sizing,
        env,
    )) |explicit_sz| {
        return intr.clamp_min_max(explicit_sz, min_b, max_b) + item_margins;
    }
    // Explicit definite min-size overrides automatic minimum size.
    if (min_dim.resolve_definite(parent_dim, env) != null) {
        return intr.clamp_min_max(min_b, axis_inset, max_b) + item_margins;
    }
    // Non-visible overflow makes automatic minimum size 0 (per CSS Grid §6.6).
    if (overflow != .visible) {
        return intr.clamp_min_max(axis_inset, min_b, max_b) + item_margins;
    }
    return intr.clamp_min_max(measured_min_content, min_b, max_b) + item_margins;
}

fn active_track_count(tracks: []const GridSolvedTrack) usize {
    var count: usize = 0;
    for (tracks) |t| {
        if (!t.collapsed) count += 1;
    }
    return count;
}

fn total_gaps_in_slice(tracks: []const GridSolvedTrack, gap: f32) f32 {
    const active = active_track_count(tracks);
    if (active <= 1) return 0;
    return gap * @as(f32, @floatFromInt(active - 1));
}

const DistKind = enum {
    min_auto,
    min_min_content,
    min_max_content,
    max_min_content,
    max_max_content,
};

fn track_matches_dist(t: GridSolvedTrack, kind: DistKind, container_definite: bool) bool {
    if (t.collapsed) return false;
    return switch (kind) {
        .min_auto => t.spec.min_tag == .auto or
            (t.spec.min_tag == .percent and !container_definite) or
            t.spec.min_tag == .fit_content_px or
            t.spec.min_tag == .fit_content_percent,
        .min_min_content => t.spec.min_tag == .min_content,
        .min_max_content => t.spec.min_tag == .max_content,
        .max_min_content => t.spec.max_tag == .min_content or
            t.spec.max_tag == .max_content or
            t.spec.max_tag == .auto or
            t.spec.max_tag == .fit_content_px or
            t.spec.max_tag == .fit_content_percent or
            (t.spec.max_tag == .percent and !container_definite),
        .max_max_content => t.spec.max_tag == .max_content or
            t.spec.max_tag == .auto or
            t.spec.max_tag == .fit_content_px or
            t.spec.max_tag == .fit_content_percent or
            (t.spec.max_tag == .percent and !container_definite),
    };
}

fn distribute_to_tracks(
    sub_tracks: []GridSolvedTrack,
    extra_space: f32,
    kind: DistKind,
    container_inner: ?f32,
) void {
    if (extra_space <= EPS) return;
    const container_def = container_inner != null;
    const to_limit = (kind == .max_min_content or kind == .max_max_content);

    var affected_count: usize = 0;
    for (sub_tracks) |*t| {
        t.item_incurred_increase = 0;
        if (track_matches_dist(t.*, kind, container_def)) {
            t.inflexible = false;
            affected_count += 1;
        } else {
            t.inflexible = true;
        }
    }
    if (affected_count == 0) return;

    var remaining = extra_space;

    // Phase A: Distribute up to limits (§11.5.1):
    // - For base_size (`!to_limit`): cap is `growth_limit`.
    // - For growth_limit (`to_limit`): tracks with infinite growth_limit or marked
    //   `infinitely_growable` grow up to their fit-content cap; tracks with already-finite
    //   growth_limits are capped at their current growth_limit so infinitely-growable tracks
    //   absorb space first.
    while (remaining > EPS) {
        var active: usize = 0;
        var min_headroom: f32 = std.math.inf(f32);
        for (sub_tracks) |t| {
            if (t.inflexible) continue;
            active += 1;
            const cap: f32 = if (!to_limit)
                t.growth_limit
            else if (!std.math.isFinite(t.growth_limit) or t.infinitely_growable)
                resolve_fit_limit(t.spec, container_inner)
            else
                t.growth_limit;
            if (std.math.isFinite(cap)) {
                const cur: f32 = if (!to_limit)
                    t.base_size
                else if (std.math.isFinite(t.growth_limit))
                    t.growth_limit
                else
                    t.base_size;
                const hr = @max(0, cap - (cur + t.item_incurred_increase));
                if (hr < min_headroom) min_headroom = hr;
            }
        }
        if (active == 0) break;
        const share = remaining / @as(f32, @floatFromInt(active));
        if (std.math.isFinite(min_headroom) and min_headroom <= share) {
            for (sub_tracks) |*t| {
                if (t.inflexible) continue;
                t.item_incurred_increase += min_headroom;
                const cap: f32 = if (!to_limit)
                    t.growth_limit
                else if (!std.math.isFinite(t.growth_limit) or t.infinitely_growable)
                    resolve_fit_limit(t.spec, container_inner)
                else
                    t.growth_limit;
                if (std.math.isFinite(cap)) {
                    const cur: f32 = if (!to_limit)
                        t.base_size
                    else if (std.math.isFinite(t.growth_limit))
                        t.growth_limit
                    else
                        t.base_size;
                    if (cap - (cur + t.item_incurred_increase) <= EPS) {
                        t.inflexible = true;
                    }
                }
            }
            remaining -= min_headroom * @as(f32, @floatFromInt(active));
        } else {
            for (sub_tracks) |*t| {
                if (t.inflexible) continue;
                t.item_incurred_increase += share;
            }
            remaining = 0;
            break;
        }
    }

    // Phase B: Distribute any space remaining beyond Phase A limits (§11.5.1 step 3).
    if (!to_limit and remaining > EPS) {
        var growable: usize = 0;
        for (sub_tracks) |t| {
            if (!track_matches_dist(t, kind, container_def)) continue;
            if (is_intrinsic_max_tag(t.spec.max_tag, container_def) or t.spec.max_tag == .fr) {
                growable += 1;
            }
        }
        if (growable > 0) {
            const share = remaining / @as(f32, @floatFromInt(growable));
            for (sub_tracks) |*t| {
                if (!track_matches_dist(t.*, kind, container_def)) continue;
                if (is_intrinsic_max_tag(t.spec.max_tag, container_def) or t.spec.max_tag == .fr) {
                    t.item_incurred_increase += share;
                }
            }
        } else {
            const share = remaining / @as(f32, @floatFromInt(affected_count));
            for (sub_tracks) |*t| {
                if (!track_matches_dist(t.*, kind, container_def)) continue;
                t.item_incurred_increase += share;
            }
        }
    } else if (to_limit and remaining > EPS) {
        for (sub_tracks) |*t| {
            t.inflexible = !track_matches_dist(t.*, kind, container_def);
        }
        while (remaining > EPS) {
            var active: usize = 0;
            var min_headroom: f32 = std.math.inf(f32);
            for (sub_tracks) |t| {
                if (t.inflexible) continue;
                active += 1;
                const cap = resolve_fit_limit(t.spec, container_inner);
                if (std.math.isFinite(cap)) {
                    const cur: f32 = if (std.math.isFinite(t.growth_limit))
                        t.growth_limit
                    else
                        t.base_size;
                    const hr = @max(0, cap - (cur + t.item_incurred_increase));
                    if (hr < min_headroom) min_headroom = hr;
                }
            }
            if (active == 0) break;
            const share = remaining / @as(f32, @floatFromInt(active));
            if (std.math.isFinite(min_headroom) and min_headroom <= share) {
                for (sub_tracks) |*t| {
                    if (t.inflexible) continue;
                    t.item_incurred_increase += min_headroom;
                    const cap = resolve_fit_limit(t.spec, container_inner);
                    if (std.math.isFinite(cap)) {
                        const cur: f32 = if (std.math.isFinite(t.growth_limit))
                            t.growth_limit
                        else
                            t.base_size;
                        if (cap - (cur + t.item_incurred_increase) <= EPS) {
                            t.inflexible = true;
                        }
                    }
                }
                remaining -= min_headroom * @as(f32, @floatFromInt(active));
            } else {
                for (sub_tracks) |*t| {
                    if (t.inflexible) continue;
                    t.item_incurred_increase += share;
                }
                remaining = 0;
                break;
            }
        }
    }

    for (sub_tracks) |*t| {
        if (t.item_incurred_increase > t.planned_increase) {
            t.planned_increase = t.item_incurred_increase;
        }
    }
}

fn commit_planned(tracks: []GridSolvedTrack, to_limit: bool, container_inner: ?f32) void {
    for (tracks) |*t| {
        if (t.planned_increase > 0) {
            if (!to_limit) {
                t.base_size += t.planned_increase;
                if (t.growth_limit < t.base_size) {
                    t.growth_limit = t.base_size;
                }
            } else {
                if (!std.math.isFinite(t.growth_limit)) {
                    t.growth_limit = t.base_size + t.planned_increase;
                    t.infinitely_growable = true;
                } else {
                    t.growth_limit += t.planned_increase;
                }
                const fit_cap = resolve_fit_limit(t.spec, container_inner);
                if (std.math.isFinite(fit_cap)) {
                    t.growth_limit = @max(t.base_size, @min(t.growth_limit, fit_cap));
                }
            }
            t.planned_increase = 0;
        }
    }
}

fn resolve_axis_tracks(
    tracks: []GridSolvedTrack,
    items: []const GridItem,
    is_cols: bool,
    gap: f32,
    container_inner: ?f32,
    min_inner: f32,
    max_inner: f32,
    avail: AvailableSpace,
    stretch_auto: bool,
) f32 {
    if (tracks.len == 0) return 0;

    // §11.5 Resolve Intrinsic Track Sizes:
    // Group 1: Items NOT spanning any flex track, processed by increasing span length.
    var max_span: u16 = 0;
    for (items) |it| {
        const s = if (is_cols) (it.col_end - it.col_start) else (it.row_end - it.row_start);
        if (s > max_span) max_span = s;
    }

    var span_len: u16 = 1;
    while (span_len <= max_span) : (span_len += 1) {
        var has_any_in_span = false;
        for (items) |it| {
            const t0 = if (is_cols) it.col_start else it.row_start;
            const t1 = if (is_cols) it.col_end else it.row_end;
            if (t1 - t0 != span_len) continue;
            if (span_len > 1 and slice_has_flex(tracks[t0..t1])) continue;
            has_any_in_span = true;
            break;
        }
        if (!has_any_in_span) continue;

        // 1a. Intrinsic minimum contributions -> base_size.
        const min_passes = [_]DistKind{ .min_auto, .min_min_content, .min_max_content };
        for (min_passes) |kind| {
            for (items) |it| {
                const t0 = if (is_cols) it.col_start else it.row_start;
                const t1 = if (is_cols) it.col_end else it.row_end;
                if (t1 - t0 != span_len) continue;
                if (span_len > 1 and slice_has_flex(tracks[t0..t1])) continue;

                const sub = tracks[t0..t1];
                const contrib = switch (kind) {
                    .min_auto => if (is_cols) it.min_w_contrib else it.min_h_contrib,
                    .min_min_content => if (is_cols) it.min_content_w else it.min_content_h,
                    .min_max_content => if (is_cols) it.max_content_w else it.max_content_h,
                    else => unreachable,
                };
                var base_sum: f32 = 0;
                for (sub) |t| {
                    if (!t.collapsed) base_sum += t.base_size;
                }
                const extra = contrib - total_gaps_in_slice(sub, gap) - base_sum;
                distribute_to_tracks(sub, extra, kind, container_inner);
            }
            commit_planned(tracks, false, container_inner);
        }

        // 1b. Intrinsic maximum contributions -> growth_limit.
        const max_passes = [_]DistKind{ .max_min_content, .max_max_content };
        for (max_passes) |kind| {
            for (items) |it| {
                const t0 = if (is_cols) it.col_start else it.row_start;
                const t1 = if (is_cols) it.col_end else it.row_end;
                if (t1 - t0 != span_len) continue;
                if (span_len > 1 and slice_has_flex(tracks[t0..t1])) continue;

                const sub = tracks[t0..t1];
                if (span_len == 1 and
                    track_matches_dist(sub[0], kind, container_inner != null) and
                    !std.math.isFinite(sub[0].growth_limit))
                {
                    sub[0].growth_limit = sub[0].base_size;
                    sub[0].infinitely_growable = true;
                }
                const contrib = switch (kind) {
                    .max_min_content => if (is_cols) it.min_content_w else it.min_content_h,
                    .max_max_content => if (is_cols) it.max_content_w else it.max_content_h,
                    else => unreachable,
                };
                var lim_sum: f32 = 0;
                for (sub) |t| {
                    if (t.collapsed) continue;
                    lim_sum += if (std.math.isFinite(t.growth_limit))
                        t.growth_limit
                    else
                        t.base_size;
                }
                const extra = contrib - total_gaps_in_slice(sub, gap) - lim_sum;
                distribute_to_tracks(sub, extra, kind, container_inner);
            }
            commit_planned(tracks, true, container_inner);
        }
        for (tracks) |*t| {
            t.infinitely_growable = false;
        }
    }

    // Group 2: Spanning items (span > 1) that span a flexible (`fr`) track (§11.5 step 3).
    for (items) |it| {
        const t0 = if (is_cols) it.col_start else it.row_start;
        const t1 = if (is_cols) it.col_end else it.row_end;
        if (t1 - t0 <= 1) continue;
        const sub = tracks[t0..t1];
        if (!slice_has_flex(sub)) continue;

        const contrib = if (is_cols) it.min_w_contrib else it.min_h_contrib;
        var base_sum: f32 = 0;
        var flex_sum: f32 = 0;
        var flex_cnt: usize = 0;
        for (sub) |t| {
            if (t.collapsed) continue;
            base_sum += t.base_size;
            const intrinsic_min = switch (t.spec.min_tag) {
                .auto, .min_content, .max_content => true,
                else => false,
            };
            if (t.spec.max_tag == .fr and intrinsic_min) {
                flex_sum += @max(0, t.spec.max_val);
                flex_cnt += 1;
            }
        }
        const extra = contrib - total_gaps_in_slice(sub, gap) - base_sum;
        if (extra > EPS and flex_cnt > 0) {
            const denom = @max(flex_sum, 1.0);
            for (sub) |*t| {
                const intrinsic_min = switch (t.spec.min_tag) {
                    .auto, .min_content, .max_content => true,
                    else => false,
                };
                if (t.collapsed or t.spec.max_tag != .fr or !intrinsic_min) continue;
                const share = if (flex_sum > 0)
                    extra * (@max(0, t.spec.max_val) / denom)
                else
                    extra / @as(f32, @floatFromInt(flex_cnt));
                if (share > t.planned_increase) t.planned_increase = share;
            }
        }
    }
    commit_planned(tracks, false, container_inner);

    // Finalize any remaining infinite growth_limits (§11.5 step 4).
    for (tracks) |*t| {
        if (t.collapsed) continue;
        if (!std.math.isFinite(t.growth_limit)) {
            t.growth_limit = t.base_size;
        }
        if (t.growth_limit < t.base_size) {
            t.growth_limit = t.base_size;
        }
    }

    const gaps_total = total_gaps_in_slice(tracks, gap);

    // §11.6 Maximize Tracks.
    switch (avail) {
        .definite => |av| maximize_tracks_definite(tracks, @max(0, av - gaps_total)),
        .max_content => {
            var projected: f32 = gaps_total;
            for (tracks) |t| {
                if (t.collapsed) continue;
                projected += if (std.math.isFinite(t.growth_limit))
                    @max(t.base_size, t.growth_limit)
                else
                    t.base_size;
            }
            if (std.math.isFinite(max_inner) and projected > max_inner) {
                maximize_tracks_definite(tracks, @max(0, @max(min_inner, max_inner) - gaps_total));
            } else {
                for (tracks) |*t| {
                    if (!t.collapsed and std.math.isFinite(t.growth_limit)) {
                        t.base_size = @max(t.base_size, t.growth_limit);
                    }
                }
            }
        },
        .min_content => {},
    }

    // §11.7 Expand Flexible (`fr`) Tracks.
    var has_flex = false;
    for (tracks) |t| {
        if (!t.collapsed and t.spec.max_tag == .fr and t.spec.max_val > 0) {
            has_flex = true;
            break;
        }
    }
    if (has_flex) {
        if (container_inner) |ci| {
            expand_fr_definite(tracks, @max(0, ci - gaps_total));
        } else switch (avail) {
            .definite => |av| {
                expand_fr_definite(tracks, @max(0, @max(min_inner, av) - gaps_total));
            },
            .max_content => {
                // §11.7 (free space is indefinite):
                // Used flex fraction is the maximum of:
                // 1. For each flexible track: base_size / flex if flex > 1, else base_size.
                // 2. For each item crossing a flexible track: find_size_of_fr (§11.7.1) over
                //    the tracks it crosses with space_to_fill = item max-content - spanned gaps.
                var fr_unit: f32 = 0;
                for (tracks) |t| {
                    if (t.collapsed or t.spec.max_tag != .fr or t.spec.max_val <= 0) continue;
                    const candidate = if (t.spec.max_val > 1.0)
                        t.base_size / t.spec.max_val
                    else
                        t.base_size;
                    if (candidate > fr_unit) fr_unit = candidate;
                }
                for (items) |it| {
                    const t0 = if (is_cols) it.col_start else it.row_start;
                    const t1 = if (is_cols) it.col_end else it.row_end;
                    const sub = tracks[t0..t1];
                    if (!slice_has_positive_flex(sub)) continue;
                    const max_contrib = if (is_cols) it.max_content_w else it.max_content_h;
                    const item_space = @max(0, max_contrib - total_gaps_in_slice(sub, gap));
                    const item_fr = find_size_of_fr(sub, item_space);
                    if (item_fr > fr_unit) fr_unit = item_fr;
                }

                // Check min_inner / max_inner bounds (§11.7): if the flex fraction violates
                // either bound, redo treating free space as definite at that bound.
                var projected_total = gaps_total;
                for (tracks) |t| {
                    if (t.collapsed) continue;
                    if (t.spec.max_tag == .fr and t.spec.max_val > 0) {
                        projected_total += @max(t.base_size, fr_unit * t.spec.max_val);
                    } else {
                        projected_total += t.base_size;
                    }
                }
                if (min_inner > 0 and projected_total < min_inner) {
                    expand_fr_definite(tracks, @max(0, min_inner - gaps_total));
                } else if (std.math.isFinite(max_inner) and projected_total > max_inner) {
                    expand_fr_definite(tracks, @max(0, @max(min_inner, max_inner) - gaps_total));
                } else {
                    for (tracks) |*t| {
                        if (!t.collapsed and t.spec.max_tag == .fr and t.spec.max_val > 0) {
                            t.base_size = @max(t.base_size, fr_unit * t.spec.max_val);
                        }
                    }
                }
            },
            .min_content => {},
        }
    }

    // §11.8 Stretch `auto` Tracks (only when container has definite inner size or min_inner).
    if (stretch_auto) {
        const stretch_target: ?f32 = container_inner orelse if (min_inner > 0) min_inner else null;
        if (stretch_target) |target| {
            var base_sum: f32 = 0;
            var auto_count: usize = 0;
            for (tracks) |t| {
                if (t.collapsed) continue;
                base_sum += t.base_size;
                if (t.spec.max_tag == .auto) auto_count += 1;
            }
            const free = target - gaps_total - base_sum;
            if (free > EPS and auto_count > 0) {
                const add = free / @as(f32, @floatFromInt(auto_count));
                for (tracks) |*t| {
                    if (!t.collapsed and t.spec.max_tag == .auto) {
                        t.base_size += add;
                    }
                }
            }
        }
    }

    var total: f32 = gaps_total;
    for (tracks) |*t| {
        t.size = if (t.collapsed) 0 else t.base_size;
        total += t.size;
    }
    return total;
}

fn maximize_tracks_definite(tracks: []GridSolvedTrack, space_to_fill: f32) void {
    var base_sum: f32 = 0;
    for (tracks) |t| {
        if (!t.collapsed) base_sum += t.base_size;
    }
    var free = space_to_fill - base_sum;
    if (free <= EPS) return;

    for (tracks) |*t| {
        t.inflexible = t.collapsed or (t.growth_limit - t.base_size <= EPS);
    }
    while (free > EPS) {
        var active: usize = 0;
        var min_room: f32 = std.math.inf(f32);
        for (tracks) |t| {
            if (t.inflexible) continue;
            active += 1;
            const room = @max(0, t.growth_limit - t.base_size);
            if (room < min_room) min_room = room;
        }
        if (active == 0) break;
        const share = free / @as(f32, @floatFromInt(active));
        if (min_room <= share) {
            for (tracks) |*t| {
                if (t.inflexible) continue;
                t.base_size += min_room;
                if (t.growth_limit - t.base_size <= EPS) t.inflexible = true;
            }
            free -= min_room * @as(f32, @floatFromInt(active));
        } else {
            for (tracks) |*t| {
                if (t.inflexible) continue;
                t.base_size += share;
            }
            break;
        }
    }
}

/// CSS Grid §11.7.1: Find the Size of an `fr` given a slice of tracks and space to fill.
fn find_size_of_fr(tracks: []GridSolvedTrack, space_to_fill: f32) f32 {
    for (tracks) |*t| {
        t.inflexible = t.collapsed or t.spec.max_tag != .fr or t.spec.max_val <= 0;
    }

    var hyp_fr: f32 = 0;
    while (true) {
        var used: f32 = 0;
        var flex_sum: f32 = 0;
        for (tracks) |t| {
            if (t.collapsed) continue;
            if (t.inflexible) {
                used += t.base_size;
            } else {
                flex_sum += t.spec.max_val;
            }
        }
        if (flex_sum <= 0) return 0;
        const denom = @max(1.0, flex_sum);
        const leftover = @max(0, space_to_fill - used);
        hyp_fr = leftover / denom;

        var froze_any = false;
        for (tracks) |*t| {
            if (t.inflexible) continue;
            if (hyp_fr * t.spec.max_val < t.base_size - EPS) {
                t.inflexible = true;
                froze_any = true;
            }
        }
        if (!froze_any) break;
    }
    return hyp_fr;
}

fn expand_fr_definite(tracks: []GridSolvedTrack, space_to_fill: f32) void {
    const hyp_fr = find_size_of_fr(tracks, space_to_fill);
    for (tracks) |*t| {
        if (!t.collapsed and t.spec.max_tag == .fr and t.spec.max_val > 0) {
            t.base_size = @max(t.base_size, hyp_fr * t.spec.max_val);
        }
    }
}

fn slice_has_flex(tracks: []const GridSolvedTrack) bool {
    for (tracks) |t| {
        if (!t.collapsed and t.spec.max_tag == .fr) return true;
    }
    return false;
}

fn slice_has_positive_flex(tracks: []const GridSolvedTrack) bool {
    for (tracks) |t| {
        if (!t.collapsed and t.spec.max_tag == .fr and t.spec.max_val > 0) return true;
    }
    return false;
}

// --- Track Offset Assignment, Span Helpers, Alignment & OOF ---

const SpaceDist = struct {
    leading: f32,
    between: f32,
};

fn distribute_space(free: f32, count: usize, mode: st.JustifyContent) SpaceDist {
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

fn assign_track_offsets(
    tracks: []GridSolvedTrack,
    origin: f32,
    inner_size: f32,
    total_tracks_size: f32,
    gap: f32,
    mode: st.JustifyContent,
) f32 {
    const active = active_track_count(tracks);
    const free = inner_size - total_tracks_size;
    const dist = distribute_space(free, active, mode);

    var cursor = origin + dist.leading;
    var seen_active: usize = 0;
    for (tracks) |*t| {
        t.offset = cursor;
        if (!t.collapsed) {
            cursor += t.size;
            seen_active += 1;
            if (seen_active < active) {
                cursor += gap + dist.between;
            }
        }
    }
    return dist.between;
}

fn track_start_offset(tracks: []const GridSolvedTrack, start_idx: u16, fallback: f32) f32 {
    if (tracks.len == 0) return fallback;
    const idx = @min(@as(usize, start_idx), tracks.len - 1);
    return tracks[idx].offset;
}

fn span_size(tracks: []const GridSolvedTrack, start_idx: u16, end_idx: u16, eff_gap: f32) f32 {
    if (tracks.len == 0 or start_idx >= end_idx or start_idx >= tracks.len) return 0;
    const clamped_end = @min(@as(usize, end_idx), tracks.len);
    const sub = tracks[start_idx..clamped_end];
    var total: f32 = 0;
    var active: usize = 0;
    for (sub) |t| {
        if (!t.collapsed) {
            total += t.size;
            active += 1;
        }
    }
    if (active > 1) {
        total += eff_gap * @as(f32, @floatFromInt(active - 1));
    }
    return total;
}

fn make_row_measure_input(
    store: *const LayoutStore,
    state: *const GridState,
    it: GridItem,
    avail_h: AvailableSpace,
    env: LayoutEnv,
) LayoutInput {
    const cols = store.scratch.grid_tracks[state.cols_start..state.cols_end];
    const area_w = span_size(cols, it.col_start, it.col_end, state.col_gap + state.col_extra_gap);

    const cd = store.decode_style(it.slot);
    const c_inset = intr.resolve_inset(cd, area_w, env);
    const ch_inset = c_inset[0] + c_inset[2];
    const ml = cd.margin.left.resolve_or_zero(area_w, env);
    const mr = cd.margin.right.resolve_or_zero(area_w, env);

    const c_min_w = intr.resolve_min_border_box(cd.min_width, area_w, ch_inset, cd.box_sizing, env);
    const c_max_w = intr.resolve_max_border_box(cd.max_width, area_w, ch_inset, cd.box_sizing, env);
    const style_w = intr.resolve_dim_border_box(cd.width, area_w, ch_inset, cd.box_sizing, env);

    var kw: ?f32 = style_w;
    if (kw == null and it.width_is_auto and it.justify_self == .stretch and
        !it.margin_auto_l and !it.margin_auto_r and !it.has_aspect_ratio)
    {
        kw = @max(0, area_w - ml - mr);
    }
    if (kw) |w| kw = intr.clamp_min_max(w, c_min_w, c_max_w);

    return .{
        .known_width = kw,
        .known_height = null,
        .parent_width = area_w,
        .parent_height = state.inner_h,
        .avail_width = .{ .definite = kw orelse @max(0, area_w - ml - mr) },
        .avail_height = avail_h,
        .run_mode = .compute_size,
    };
}

fn align_in_area(
    area_origin: f32,
    area_size: f32,
    item_size: f32,
    m_start: f32,
    m_end: f32,
    auto_start: bool,
    auto_end: bool,
    align_mode: st.AlignItems,
    row_max_ascent: f32,
    item_baseline: f32,
) f32 {
    const free = area_size - item_size;
    if (auto_start and auto_end) {
        return area_origin + @max(0, free) * 0.5;
    }
    if (auto_start) {
        return area_origin + free - m_end;
    }
    if (auto_end) {
        return area_origin + m_start;
    }
    return switch (align_mode) {
        .flex_start, .stretch => area_origin + m_start,
        .flex_end => area_origin + free - m_end,
        .center => area_origin + m_start + (free - m_start - m_end) * 0.5,
        .baseline => blk: {
            const bl = if (!std.math.isNan(item_baseline)) item_baseline else item_size;
            break :blk area_origin + row_max_ascent - bl;
        },
    };
}

fn synthesize_baseline(items: []const GridItem) f32 {
    if (items.len == 0) return std.math.nan(f32);
    // Prefer first baseline-aligned item in row 0, else first item in row 0, else first item.
    for (items) |it| {
        if (it.row_start == 0 and it.align_self == .baseline and
            !it.margin_auto_t and !it.margin_auto_b)
        {
            const bl = if (!std.math.isNan(it.first_baseline)) it.first_baseline else it.final_h;
            return it.pos_y + bl;
        }
    }
    for (items) |it| {
        if (it.row_start == 0) {
            const bl = if (!std.math.isNan(it.first_baseline)) it.first_baseline else it.final_h;
            return it.pos_y + bl;
        }
    }
    const first = items[0];
    const bl = if (!std.math.isNan(first.first_baseline)) first.first_baseline else first.final_h;
    return first.pos_y + bl;
}

/// Resolves grid-line containing-block bounds `[start, end]` for an absolute child (§9.1).
fn resolve_abs_grid_bounds(
    line: st.GridLine,
    tracks: []const GridSolvedTrack,
    explicit_offset: u16,
    explicit_count: u16,
    pad_start: f32,
    pad_end: f32,
    eff_gap: f32,
) [2]f32 {
    const ec: i32 = explicit_count;
    const s_line = resolve_grid_line(line.start, ec);
    const e_line = resolve_grid_line(line.end, ec);

    var s_idx: ?i32 = s_line;
    var e_idx: ?i32 = e_line;

    if (s_idx != null and e_idx != null) {
        if (s_idx.? > e_idx.?) {
            const tmp = s_idx.?;
            s_idx = e_idx.?;
            e_idx = tmp;
        }
    } else if (s_idx != null and line.end.kind == .span and line.end.value > 0) {
        e_idx = s_idx.? + line.end.value;
    } else if (e_idx != null and line.start.kind == .span and line.start.value > 0) {
        s_idx = e_idx.? - line.start.value;
    }

    const x0 = if (s_idx) |si|
        line_coord_start(tracks, si + @as(i32, explicit_offset), pad_start, pad_end, eff_gap)
    else
        pad_start;
    const x1 = if (e_idx) |ei|
        line_coord_end(tracks, ei + @as(i32, explicit_offset), pad_start, pad_end)
    else
        pad_end;

    return if (x1 >= x0) .{ x0, x1 } else .{ x0, x0 };
}

fn line_coord_start(
    tracks: []const GridSolvedTrack,
    line_idx: i32,
    pad_start: f32,
    pad_end: f32,
    eff_gap: f32,
) f32 {
    if (tracks.len == 0) return pad_start;
    if (line_idx <= 0) return tracks[0].offset;
    const u_idx: usize = @intCast(line_idx);
    if (u_idx < tracks.len) return tracks[u_idx].offset;
    const last = tracks[tracks.len - 1];
    _ = eff_gap;
    return @min(pad_end, last.offset + last.size);
}

fn line_coord_end(
    tracks: []const GridSolvedTrack,
    line_idx: i32,
    pad_start: f32,
    pad_end: f32,
) f32 {
    if (tracks.len == 0) return pad_end;
    if (line_idx <= 0) return pad_start;
    const u_idx: usize = @intCast(line_idx);
    if (u_idx <= tracks.len) {
        const prev = tracks[u_idx - 1];
        return prev.offset + prev.size;
    }
    return pad_end;
}

fn stable_sort_by_order(items: []GridItem) void {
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
