//! Box-model dimension resolution, aspect-ratio transfer, min/max clamping, and leaf sizing.
//! Pure L2: imports only `std`, `style.zig`, and `store.zig`.

const std = @import("std");
const st = @import("style.zig");
const store_mod = @import("store.zig");

pub const LayoutEnv = st.LayoutEnv;
pub const DecodedStyle = st.DecodedStyle;
pub const Dimension = st.Dimension;
pub const BoxSizing = st.BoxSizing;
pub const LayoutStore = store_mod.LayoutStore;
pub const SlotId = store_mod.SlotId;
pub const LayoutInput = store_mod.LayoutInput;
pub const LayoutOutput = store_mod.LayoutOutput;
pub const AvailableSpace = store_mod.AvailableSpace;
pub const MeasureCtx = store_mod.MeasureCtx;
pub const MeasureRequest = store_mod.MeasureRequest;
pub const MeasureCacheKey = store_mod.MeasureCacheKey;

pub inline fn clamp_min_max(val: f32, min_v: f32, max_v: f32) f32 {
    return @max(min_v, @min(val, max_v));
}

pub inline fn resolve_border(d: DecodedStyle, parent_w: ?f32, env: LayoutEnv) [4]f32 {
    return .{
        @max(0, d.border.left.resolve_or_zero(parent_w, env)),
        @max(0, d.border.top.resolve_or_zero(parent_w, env)),
        @max(0, d.border.right.resolve_or_zero(parent_w, env)),
        @max(0, d.border.bottom.resolve_or_zero(parent_w, env)),
    };
}

/// Returns [left, top, right, bottom] = padding + border in layout units.
pub inline fn resolve_inset(d: DecodedStyle, parent_w: ?f32, env: LayoutEnv) [4]f32 {
    const b = resolve_border(d, parent_w, env);
    return .{
        @max(0, d.padding.left.resolve_or_zero(parent_w, env)) + b[0],
        @max(0, d.padding.top.resolve_or_zero(parent_w, env)) + b[1],
        @max(0, d.padding.right.resolve_or_zero(parent_w, env)) + b[2],
        @max(0, d.padding.bottom.resolve_or_zero(parent_w, env)) + b[3],
    };
}

pub inline fn to_border_box(val: f32, inset_sum: f32, bs: BoxSizing) f32 {
    return switch (bs) {
        .border_box => @max(inset_sum, val),
        .content_box => @max(0, val) + inset_sum,
    };
}

pub fn resolve_dim_border_box(
    dim: Dimension,
    parent_dim: ?f32,
    inset_sum: f32,
    bs: BoxSizing,
    env: LayoutEnv,
) ?f32 {
    const raw = dim.resolve_definite(parent_dim, env) orelse return null;
    return to_border_box(raw, inset_sum, bs);
}

pub fn resolve_min_border_box(
    dim: Dimension,
    parent_dim: ?f32,
    inset_sum: f32,
    bs: BoxSizing,
    env: LayoutEnv,
) f32 {
    const raw = dim.resolve_definite(parent_dim, env) orelse return inset_sum;
    return to_border_box(raw, inset_sum, bs);
}

pub fn resolve_max_border_box(
    dim: Dimension,
    parent_dim: ?f32,
    inset_sum: f32,
    bs: BoxSizing,
    env: LayoutEnv,
) f32 {
    const raw = dim.resolve_definite(parent_dim, env) orelse return std.math.inf(f32);
    return to_border_box(raw, inset_sum, bs);
}

pub const AspectPair = struct {
    w: ?f32,
    h: ?f32,
};

pub fn apply_aspect_ratio(
    w: ?f32,
    h: ?f32,
    aspect_ratio: ?f32,
    h_inset: f32,
    v_inset: f32,
    bs: BoxSizing,
) AspectPair {
    const ar = aspect_ratio orelse return .{ .w = w, .h = h };
    if (!std.math.isFinite(ar) or ar <= 0) return .{ .w = w, .h = h };
    if (w != null and h == null) {
        const derived_h = switch (bs) {
            .border_box => w.? / ar,
            .content_box => @max(0, w.? - h_inset) / ar + v_inset,
        };
        return .{ .w = w, .h = derived_h };
    }
    if (h != null and w == null) {
        const derived_w = switch (bs) {
            .border_box => h.? * ar,
            .content_box => @max(0, h.? - v_inset) * ar + h_inset,
        };
        return .{ .w = derived_w, .h = h };
    }
    return .{ .w = w, .h = h };
}

pub fn zero_display_none(store: *LayoutStore, slot: SlotId) void {
    const idx = slot.idx();
    store.unrounded_pos[idx] = .{ 0, 0 };
    store.unrounded_size[idx] = .{ 0, 0 };
    store.unrounded_inset[idx] = .{ 0, 0, 0, 0 };
    store.boxes[idx] = .{};
    store.box_extras[idx] = .{};
}

/// Computes the size (and baseline) of a leaf node (`child_len == 0`).
pub fn compute_leaf(
    store: *LayoutStore,
    slot: SlotId,
    input: LayoutInput,
    env: LayoutEnv,
    measure_ctx: ?MeasureCtx,
) LayoutOutput {
    const idx = slot.idx();
    const d = store.decode_style(slot);
    const inset = resolve_inset(d, input.parent_width, env);
    const h_inset = inset[0] + inset[2];
    const v_inset = inset[1] + inset[3];

    const min_w = resolve_min_border_box(
        d.min_width,
        input.parent_width,
        h_inset,
        d.box_sizing,
        env,
    );
    const max_w = resolve_max_border_box(
        d.max_width,
        input.parent_width,
        h_inset,
        d.box_sizing,
        env,
    );
    const min_h = resolve_min_border_box(
        d.min_height,
        input.parent_height,
        v_inset,
        d.box_sizing,
        env,
    );
    const max_h = resolve_max_border_box(
        d.max_height,
        input.parent_height,
        v_inset,
        d.box_sizing,
        env,
    );

    const style_w = resolve_dim_border_box(
        d.width,
        input.parent_width,
        h_inset,
        d.box_sizing,
        env,
    );
    const style_h = resolve_dim_border_box(
        d.height,
        input.parent_height,
        v_inset,
        d.box_sizing,
        env,
    );

    var w_opt: ?f32 = input.known_width orelse style_w;
    var h_opt: ?f32 = input.known_height orelse style_h;

    // Apply aspect ratio when one axis is definite and the other is auto.
    if (d.aspect_ratio != null) {
        const allow_w = w_opt != null or d.width == .auto;
        const allow_h = h_opt != null or d.height == .auto;
        if (allow_w and allow_h) {
            const pair = apply_aspect_ratio(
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

    var first_baseline: f32 = std.math.nan(f32);
    const has_measure = store.meta[idx].has_measure();

    if (has_measure and measure_ctx != null) {
        const req_avail_w: AvailableSpace = if (w_opt) |w|
            .{ .definite = @max(0, clamp_min_max(w, min_w, max_w) - h_inset) }
        else switch (d.width) {
            .min_content => .min_content,
            .max_content => .max_content,
            .fit_content_px => |lim| blk: {
                const eff = switch (input.avail_width) {
                    .definite => |a| @min(a, lim),
                    .min_content => 0,
                    .max_content => lim,
                };
                break :blk .{ .definite = @max(0, eff - h_inset) };
            },
            .fit_content_percent => |p| blk: {
                if (input.parent_width) |pw| {
                    const lim = pw * p;
                    const eff = switch (input.avail_width) {
                        .definite => |a| @min(a, lim),
                        .min_content => 0,
                        .max_content => lim,
                    };
                    break :blk .{ .definite = @max(0, eff - h_inset) };
                }
                break :blk input.avail_width.sub_or_zero(h_inset);
            },
            else => blk: {
                var aw = input.avail_width.sub_or_zero(h_inset);
                if (std.math.isFinite(max_w)) {
                    const cap = @max(0, max_w - h_inset);
                    aw = switch (aw) {
                        .definite => |v| .{ .definite = @min(v, cap) },
                        .max_content => .{ .definite = cap },
                        .min_content => .min_content,
                    };
                }
                break :blk aw;
            },
        };
        const req_avail_h: AvailableSpace = if (h_opt) |h|
            .{ .definite = @max(0, clamp_min_max(h, min_h, max_h) - v_inset) }
        else
            input.avail_height.sub_or_zero(v_inset);

        const req: MeasureRequest = .{
            .key = store.measure_keys[idx],
            .known_width = if (w_opt) |w|
                @max(0, clamp_min_max(w, min_w, max_w) - h_inset)
            else
                null,
            .known_height = if (h_opt) |h|
                @max(0, clamp_min_max(h, min_h, max_h) - v_inset)
            else
                null,
            .avail_width = req_avail_w,
            .avail_height = req_avail_h,
            .run_mode = input.run_mode,
        };

        const mkey = MeasureCacheKey.make(req, env.scale_factor);
        const res = if (store.l1_cache_enabled)
            store.measure_cache.lookup(mkey) orelse blk: {
                const measured = measure_ctx.?.call(req);
                store.measure_cache.insert(mkey, measured);
                break :blk measured;
            }
        else
            measure_ctx.?.call(req);

        if (w_opt == null) {
            const inner_w: f32 = switch (d.width) {
                .min_content => res.min_content_width,
                .max_content => res.max_content_width,
                .fit_content_px => |lim| clamp_min_max(
                    res.max_content_width,
                    res.min_content_width,
                    @max(0, lim - h_inset),
                ),
                .fit_content_percent => |p| if (input.parent_width) |pw|
                    clamp_min_max(
                        res.max_content_width,
                        res.min_content_width,
                        @max(0, pw * p - h_inset),
                    )
                else
                    res.max_content_width,
                else => switch (input.avail_width) {
                    .min_content => res.min_content_width,
                    .max_content => res.max_content_width,
                    .definite => res.width,
                },
            };
            w_opt = inner_w + h_inset;
        }
        if (h_opt == null) {
            h_opt = res.height + v_inset;
        }
        if (!std.math.isNan(res.first_baseline)) {
            first_baseline = res.first_baseline + inset[1];
        }
    }

    if (d.aspect_ratio != null) {
        const pair = apply_aspect_ratio(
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

    const final_w = @max(0, clamp_min_max(w_opt orelse h_inset, min_w, max_w));
    const final_h = @max(0, clamp_min_max(h_opt orelse v_inset, min_h, max_h));

    if (input.run_mode == .perform_layout) {
        store.unrounded_size[idx] = .{ final_w, final_h };
        store.unrounded_inset[idx] = inset;
        store.box_extras[idx] = .{
            .content_width = final_w,
            .content_height = final_h,
            .first_baseline = first_baseline,
            .flags = 0,
        };
    }

    return .{
        .width = final_w,
        .height = final_h,
        .content_width = final_w,
        .content_height = final_h,
        .first_baseline = first_baseline,
    };
}
