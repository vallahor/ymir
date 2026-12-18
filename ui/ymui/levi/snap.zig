//! Cumulative device-pixel edge snapping (strictly iterative pre-order walk).
//! Prevents 1-device-pixel seams between adjacent siblings at 1.0x / 1.25x / 1.5x / 2.0x DPI
//! and snaps to exact integer cells at scale_factor = 1.0 in TUI.
//! Pure L2: imports only `std`, `style.zig`, and `store.zig`.

const std = @import("std");
const st = @import("style.zig");
const store_mod = @import("store.zig");

pub const LayoutEnv = st.LayoutEnv;
pub const LayoutStore = store_mod.LayoutStore;
pub const SlotId = store_mod.SlotId;
pub const StoreError = store_mod.StoreError;

/// Rounds `v` to the nearest integer, breaking exact `.5` ties toward zero
/// (`0.5 -> 0.0`, `-0.5 -> 0.0`, `0.5001 -> 1.0`, `1.5 -> 1.0`).
pub inline fn round_half_toward_zero(v: f32) f32 {
    if (!std.math.isFinite(v)) return 0;
    if (v >= 0) {
        const f = @floor(v);
        return if (v - f > 0.5) f + 1.0 else f;
    }
    const av = -v;
    const f = @floor(av);
    return -(if (av - f > 0.5) f + 1.0 else f);
}

/// Converts a logical coordinate `v` into rounded device pixels at `scale`.
pub inline fn round_dp(v: f32, scale: f32) f32 {
    return round_half_toward_zero(v * scale);
}

/// Iteratively walks the resolved tree from `root`, snapping cumulative edges from
/// unsnapped floating-point coordinates into `store.boxes`. Zero recursion, zero allocations.
pub fn round_tree(store: *LayoutStore, root: SlotId, env: LayoutEnv) StoreError!void {
    const s = if (env.scale_factor > 0) env.scale_factor else 1.0;
    const inv_s = 1.0 / s;

    store.scratch.round_len = 0;
    if (store.scratch.round_stack.len == 0) return error.CapacityExceeded;
    store.scratch.round_stack[0] = .{
        .slot = root,
        .parent_abs_x = 0,
        .parent_abs_y = 0,
    };
    store.scratch.round_len = 1;

    while (store.scratch.round_len > 0) {
        store.scratch.round_len -= 1;
        const frame = store.scratch.round_stack[store.scratch.round_len];
        const idx = frame.slot.idx();

        if (store.meta[idx].is_display_none()) {
            store.boxes[idx] = .{};
            continue;
        }

        const rel_pos = store.unrounded_pos[idx];
        const raw_size = store.unrounded_size[idx];
        const raw_inset = store.unrounded_inset[idx];

        const abs_x = frame.parent_abs_x + rel_pos[0];
        const abs_y = frame.parent_abs_y + rel_pos[1];

        const x0 = round_dp(abs_x, s);
        const y0 = round_dp(abs_y, s);
        const x1 = round_dp(abs_x + raw_size[0], s);
        const y1 = round_dp(abs_y + raw_size[1], s);

        store.boxes[idx] = .{
            .x = x0 * inv_s,
            .y = y0 * inv_s,
            .width = @max(0, x1 - x0) * inv_s,
            .height = @max(0, y1 - y0) * inv_s,
            .inset = .{
                round_dp(raw_inset[0], s) * inv_s,
                round_dp(raw_inset[1], s) * inv_s,
                round_dp(raw_inset[2], s) * inv_s,
                round_dp(raw_inset[3], s) * inv_s,
            },
        };

        const children = store.children_of(frame.slot);
        if (children.len > 0) {
            if (store.scratch.round_len + children.len > store.scratch.round_stack.len) {
                return error.CapacityExceeded;
            }
            var i: usize = children.len;
            while (i > 0) {
                i -= 1;
                store.scratch.round_stack[store.scratch.round_len] = .{
                    .slot = children[i],
                    .parent_abs_x = abs_x,
                    .parent_abs_y = abs_y,
                };
                store.scratch.round_len += 1;
            }
        }
    }
}
