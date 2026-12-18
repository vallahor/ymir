//! Iterative out-of-flow (`position: .absolute`) resolution anchored to the padding box of
//! the nearest positioned ancestor (`position != .static`, or the layout root).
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
pub const OofState = store_mod.OofState;
pub const OofPending = store_mod.OofPending;

pub const OofStep = union(enum) {
    done: LayoutOutput,
    push_child: struct {
        slot: SlotId,
        input: LayoutInput,
        is_containing_block: bool,
    },
};

pub fn begin_oof(
    oof_base: u32,
    oof_end: u32,
    border: [4]f32,
    own_output: LayoutOutput,
) OofState {
    const cb_x = border[0];
    const cb_y = border[1];
    const cb_w = @max(0, own_output.width - border[0] - border[2]);
    const cb_h = @max(0, own_output.height - border[1] - border[3]);
    return .{
        .stage = .next_item,
        .cursor = oof_base,
        .oof_end = oof_end,
        .cb_x = cb_x,
        .cb_y = cb_y,
        .cb_w = cb_w,
        .cb_h = cb_h,
        .own_output = own_output,
    };
}

const AxisResolve = struct {
    pos: f32,
    size: ?f32,
};

fn resolve_abs_axis(
    start_opt: ?f32,
    end_opt: ?f32,
    style_size: ?f32,
    margin_start_auto: bool,
    margin_end_auto: bool,
    margin_start: f32,
    margin_end: f32,
    min_size: f32,
    max_size: f32,
    cb_origin: f32,
    cb_size: f32,
    static_pos_in_cb: f32,
) AxisResolve {
    if (start_opt != null and end_opt != null) {
        const s = start_opt.?;
        const e = end_opt.?;
        if (style_size) |sz| {
            const clamped = intr.clamp_min_max(sz, min_size, max_size);
            const free = cb_size - s - e - clamped;
            const ms = if (margin_start_auto and margin_end_auto)
                @max(0, free) * 0.5
            else if (margin_start_auto)
                @max(0, free - margin_end)
            else
                margin_start;
            return .{ .pos = cb_origin + s + ms, .size = clamped };
        }
        const raw = @max(0, cb_size - s - e - margin_start - margin_end);
        const clamped = intr.clamp_min_max(raw, min_size, max_size);
        return .{ .pos = cb_origin + s + margin_start, .size = clamped };
    }
    if (start_opt) |s| {
        const sz = if (style_size) |v| intr.clamp_min_max(v, min_size, max_size) else null;
        return .{ .pos = cb_origin + s + margin_start, .size = sz };
    }
    if (end_opt) |e| {
        if (style_size) |v| {
            const clamped = intr.clamp_min_max(v, min_size, max_size);
            return .{ .pos = cb_origin + cb_size - e - margin_end - clamped, .size = clamped };
        }
        return .{ .pos = cb_origin, .size = null };
    }
    const sz = if (style_size) |v| intr.clamp_min_max(v, min_size, max_size) else null;
    return .{ .pos = static_pos_in_cb + margin_start, .size = sz };
}

fn finalize_abs_pos(
    start_opt: ?f32,
    end_opt: ?f32,
    final_size: f32,
    margin_start_auto: bool,
    margin_end_auto: bool,
    margin_start: f32,
    margin_end: f32,
    cb_origin: f32,
    cb_size: f32,
    static_pos_in_cb: f32,
) f32 {
    if (start_opt != null and end_opt != null) {
        const s = start_opt.?;
        const e = end_opt.?;
        const free = cb_size - s - e - final_size;
        const ms = if (margin_start_auto and margin_end_auto)
            @max(0, free) * 0.5
        else if (margin_start_auto)
            @max(0, free - margin_end)
        else
            margin_start;
        return cb_origin + s + ms;
    }
    if (start_opt) |s| return cb_origin + s + margin_start;
    if (end_opt) |e| return cb_origin + cb_size - e - margin_end - final_size;
    return static_pos_in_cb + margin_start;
}

pub fn step_oof(
    store: *LayoutStore,
    state: *OofState,
    env: LayoutEnv,
    child_result: ?LayoutOutput,
) OofStep {
    while (true) {
        switch (state.stage) {
            .next_item => {
                if (state.cursor >= state.oof_end) {
                    return .{ .done = state.own_output };
                }
                const pending = store.scratch.oof_queue[state.cursor];
                const cb_x = if (pending.has_cb_override) pending.cb_x else state.cb_x;
                const cb_y = if (pending.has_cb_override) pending.cb_y else state.cb_y;
                const cb_w = if (pending.has_cb_override) pending.cb_w else state.cb_w;
                const cb_h = if (pending.has_cb_override) pending.cb_h else state.cb_h;
                const d = store.decode_style(pending.slot);
                const inset = intr.resolve_inset(d, cb_w, env);
                const h_inset = inset[0] + inset[2];
                const v_inset = inset[1] + inset[3];

                const min_w = intr.resolve_min_border_box(
                    d.min_width,
                    cb_w,
                    h_inset,
                    d.box_sizing,
                    env,
                );
                const max_w = intr.resolve_max_border_box(
                    d.max_width,
                    cb_w,
                    h_inset,
                    d.box_sizing,
                    env,
                );
                const min_h = intr.resolve_min_border_box(
                    d.min_height,
                    cb_h,
                    v_inset,
                    d.box_sizing,
                    env,
                );
                const max_h = intr.resolve_max_border_box(
                    d.max_height,
                    cb_h,
                    v_inset,
                    d.box_sizing,
                    env,
                );

                const style_w = intr.resolve_dim_border_box(
                    d.width,
                    cb_w,
                    h_inset,
                    d.box_sizing,
                    env,
                );
                const style_h = intr.resolve_dim_border_box(
                    d.height,
                    cb_h,
                    v_inset,
                    d.box_sizing,
                    env,
                );

                const left_opt = d.insets.left.resolve(cb_w, env);
                const right_opt = d.insets.right.resolve(cb_w, env);
                const top_opt = d.insets.top.resolve(cb_h, env);
                const bottom_opt = d.insets.bottom.resolve(cb_h, env);

                const ml = d.margin.left.resolve_or_zero(cb_w, env);
                const mr = d.margin.right.resolve_or_zero(cb_w, env);
                const mt = d.margin.top.resolve_or_zero(cb_h, env);
                const mb = d.margin.bottom.resolve_or_zero(cb_h, env);

                const static_x_in_cb = pending.parent_offset_x + pending.static_local_x;
                const static_y_in_cb = pending.parent_offset_y + pending.static_local_y;

                const rx = resolve_abs_axis(
                    left_opt,
                    right_opt,
                    style_w,
                    d.margin.left.is_auto(),
                    d.margin.right.is_auto(),
                    ml,
                    mr,
                    min_w,
                    max_w,
                    cb_x,
                    cb_w,
                    static_x_in_cb,
                );
                const ry = resolve_abs_axis(
                    top_opt,
                    bottom_opt,
                    style_h,
                    d.margin.top.is_auto(),
                    d.margin.bottom.is_auto(),
                    mt,
                    mb,
                    min_h,
                    max_h,
                    cb_y,
                    cb_h,
                    static_y_in_cb,
                );
                const ar_pair = intr.apply_aspect_ratio(
                    rx.size,
                    ry.size,
                    d.aspect_ratio,
                    h_inset,
                    v_inset,
                    d.box_sizing,
                );
                const kw: ?f32 = if (ar_pair.w) |w| intr.clamp_min_max(w, min_w, max_w) else null;
                const kh: ?f32 = if (ar_pair.h) |h| intr.clamp_min_max(h, min_h, max_h) else null;

                state.resolved_w = kw;
                state.resolved_h = kh;
                state.resolved_x = rx.pos;
                state.resolved_y = ry.pos;
                state.stage = .layout_item;

                const avail_w: store_mod.AvailableSpace = if (kw) |w|
                    .{ .definite = w }
                else blk: {
                    const rem_w = cb_w - (left_opt orelse 0) - (right_opt orelse 0);
                    break :blk .{ .definite = @max(0, rem_w) };
                };
                const avail_h: store_mod.AvailableSpace = if (kh) |h|
                    .{ .definite = h }
                else blk: {
                    const rem_h = cb_h - (top_opt orelse 0) - (bottom_opt orelse 0);
                    break :blk .{ .definite = @max(0, rem_h) };
                };

                return .{
                    .push_child = .{
                        .slot = pending.slot,
                        .input = .{
                            .known_width = kw,
                            .known_height = kh,
                            .parent_width = cb_w,
                            .parent_height = cb_h,
                            .avail_width = avail_w,
                            .avail_height = avail_h,
                            .run_mode = .perform_layout,
                        },
                        .is_containing_block = true,
                    },
                };
            },
            .measure_item => unreachable,
            .layout_item => {
                const out = child_result orelse LayoutOutput{};
                const pending = store.scratch.oof_queue[state.cursor];
                const cb_x = if (pending.has_cb_override) pending.cb_x else state.cb_x;
                const cb_y = if (pending.has_cb_override) pending.cb_y else state.cb_y;
                const cb_w = if (pending.has_cb_override) pending.cb_w else state.cb_w;
                const cb_h = if (pending.has_cb_override) pending.cb_h else state.cb_h;
                const d = store.decode_style(pending.slot);

                const left_opt = d.insets.left.resolve(cb_w, env);
                const right_opt = d.insets.right.resolve(cb_w, env);
                const top_opt = d.insets.top.resolve(cb_h, env);
                const bottom_opt = d.insets.bottom.resolve(cb_h, env);

                const ml = d.margin.left.resolve_or_zero(cb_w, env);
                const mr = d.margin.right.resolve_or_zero(cb_w, env);
                const mt = d.margin.top.resolve_or_zero(cb_h, env);
                const mb = d.margin.bottom.resolve_or_zero(cb_h, env);

                const static_x_in_cb = pending.parent_offset_x + pending.static_local_x;
                const static_y_in_cb = pending.parent_offset_y + pending.static_local_y;

                const cb_pos_x = finalize_abs_pos(
                    left_opt,
                    right_opt,
                    out.width,
                    d.margin.left.is_auto(),
                    d.margin.right.is_auto(),
                    ml,
                    mr,
                    cb_x,
                    cb_w,
                    static_x_in_cb,
                );
                const cb_pos_y = finalize_abs_pos(
                    top_opt,
                    bottom_opt,
                    out.height,
                    d.margin.top.is_auto(),
                    d.margin.bottom.is_auto(),
                    mt,
                    mb,
                    cb_y,
                    cb_h,
                    static_y_in_cb,
                );
                store.unrounded_pos[pending.slot.idx()] = .{
                    cb_pos_x - pending.parent_offset_x,
                    cb_pos_y - pending.parent_offset_y,
                };

                state.cursor += 1;
                state.stage = .next_item;
            },
        }
    }
}
