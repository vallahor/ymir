//! Layer 4 (Titan): Uniform and virtualized list (`titan.layout.List`, docs/design/levi.md §5.4).
//! Only the visible window `[first..end]` (plus optional overscan) enters Levi layout.
//! Re-exports the L1 `List` primitives so screens import `titan.List` / `titan.layout.List`
//! with zero layer violations while legacy `ui/ymui/kit/List.zig` stays intact until WP9.

const std = @import("std");
const ymui = @import("ymui");
const kit_list = ymui.components.List;

pub const ROWS_MAX = kit_list.ROWS_MAX;
pub const WINDOW_ROWS_MAX = kit_list.WINDOW_ROWS_MAX;
pub const ROW_ACTIONS_MAX = kit_list.ROW_ACTIONS_MAX;
pub const DEFAULT_OVERSCAN: u32 = 2;

pub const Cache = kit_list.Cache;
pub const Error = kit_list.Error;
pub const Action = kit_list.Action;
pub const Row = kit_list.Row;
pub const Mode = kit_list.Mode;
pub const Selection = kit_list.Selection;
pub const Measurement = kit_list.Measurement;
pub const Options = kit_list.Options;
pub const Window = kit_list.Window;
pub const RowSlot = kit_list.RowSlot;
pub const VirtualOptions = kit_list.VirtualOptions;
pub const Result = kit_list.Result;

pub const new = kit_list.new;
pub const virtual = kit_list.virtual;
pub const begin = kit_list.begin;
pub const row_begin = kit_list.row_begin;
pub const row_actions = kit_list.row_actions;
pub const row_end = kit_list.row_end;
pub const row_click = kit_list.row_click;
pub const navigation_target = kit_list.navigation_target;
pub const end = kit_list.end;

/// Visible slice `[first..end]` of a uniform-height virtual list with top/bottom spacer heights
/// so 100k+ rows enter Levi as `O(visible_rows)` nodes (docs/design/levi.md §5.4).
pub const UniformWindow = struct {
    first: u32 = 0,
    end: u32 = 0,
    top_spacer: f32 = 0,
    bottom_spacer: f32 = 0,
    total_height: f32 = 0,
};

/// Computes the visible row range `[first..end]` plus `overscan` rows on each side directly from
/// `scroll_offset / row_height` and `viewport_height`. Zero allocations.
pub fn visible_range(
    total_rows: u32,
    row_height: f32,
    scroll_offset: f32,
    viewport_height: f32,
    overscan: u32,
) UniformWindow {
    if (total_rows == 0 or row_height <= 0 or viewport_height <= 0) return .{};
    const total_h = @as(f32, @floatFromInt(total_rows)) * row_height;
    const max_offset = @max(@as(f32, 0), total_h - viewport_height);
    const clamped_offset = @max(@as(f32, 0), @min(scroll_offset, max_offset));
    const raw_first: u32 = @intFromFloat(@floor(clamped_offset / row_height));
    const visible_count: u32 = @intFromFloat(@ceil(viewport_height / row_height));
    const first = raw_first -| overscan;
    const end_idx = @min(total_rows, raw_first +| visible_count +| overscan +| 1);
    const top_spacer = @as(f32, @floatFromInt(first)) * row_height;
    const bottom_spacer = @as(f32, @floatFromInt(total_rows - end_idx)) * row_height;
    return .{
        .first = first,
        .end = end_idx,
        .top_spacer = top_spacer,
        .bottom_spacer = bottom_spacer,
        .total_height = total_h,
    };
}

test "titan.layout.List: visible_range virtualizes 100k rows with overscan and spacers" {
    const w = visible_range(100_000, 24.0, 24_000.0, 480.0, DEFAULT_OVERSCAN);
    try std.testing.expectEqual(@as(u32, 998), w.first);
    try std.testing.expectEqual(@as(u32, 1023), w.end);
    try std.testing.expectEqual(@as(f32, 998.0 * 24.0), w.top_spacer);
    try std.testing.expectEqual(@as(f32, (100_000.0 - 1023.0) * 24.0), w.bottom_spacer);
    try std.testing.expectEqual(@as(f32, 100_000.0 * 24.0), w.total_height);
}
