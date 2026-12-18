//! Levi (L2): the pure layout engine of the UI (docs/design/levi.md). It imports only `std` and
//! `builtin`: no rendering, no events, no platform. The core (L1) and Titan (L3) import it; the
//! layer check (`zig build layer_check`) fails on any other import.

const std = @import("std");

pub const style = @import("style.zig");
pub const store = @import("store.zig");
pub const intrinsic = @import("intrinsic.zig");
pub const snap = @import("snap.zig");
pub const flex = @import("flex.zig");
pub const block = @import("block.zig");
pub const grid = @import("grid.zig");
pub const absolute = @import("absolute.zig");
pub const solver = @import("solver.zig");

/// Module boundary version (incremented for WP5 style model & solver).
pub const VERSION: u32 = 1;

// --- Core re-exports ---

pub const LayoutEnv = style.LayoutEnv;
pub const Style = style.Style;
pub const Display = style.Display;
pub const FlexDirection = style.FlexDirection;
pub const Direction = style.Direction;
pub const FlexWrap = style.FlexWrap;
pub const Position = style.Position;
pub const BoxSizing = style.BoxSizing;
pub const Overflow = style.Overflow;
pub const JustifyContent = style.JustifyContent;
pub const AlignItems = style.AlignItems;
pub const AlignSelf = style.AlignSelf;
pub const AlignContent = style.AlignContent;
pub const GridAutoFlow = style.GridAutoFlow;
pub const Length = style.Length;
pub const LengthPercent = style.LengthPercent;
pub const LengthAuto = style.LengthAuto;
pub const Dimension = style.Dimension;
pub const Edges = style.Edges;
pub const Size = style.Size;
pub const TrackTag = style.TrackTag;
pub const GridTrack = style.GridTrack;
pub const RepeatKind = style.RepeatKind;
pub const TrackComponent = style.TrackComponent;
pub const GridPlacement = style.GridPlacement;
pub const GridLine = style.GridLine;
pub const HotStyle = style.HotStyle;
pub const BoxCold = style.BoxCold;
pub const GridCold = style.GridCold;
pub const OverflowSizes = style.OverflowSizes;
pub const ColdIndex = style.ColdIndex;
pub const GridIndex = style.GridIndex;

pub const LayoutStore = store.LayoutStore;
pub const StoreConfig = store.StoreConfig;
pub const StoreStats = store.StoreStats;
pub const StoreError = store.StoreError;
pub const SlotId = store.SlotId;
pub const SlotMeta = store.SlotMeta;
pub const BoxRect = store.BoxRect;
pub const BoxExtra = store.BoxExtra;
pub const RunMode = store.RunMode;
pub const AvailableSpace = store.AvailableSpace;
pub const Constraints = store.Constraints;
pub const LayoutInput = store.LayoutInput;
pub const LayoutOutput = store.LayoutOutput;
pub const MeasureKey = store.MeasureKey;
pub const MeasureCacheKey = store.MeasureCacheKey;
pub const MeasureRequest = store.MeasureRequest;
pub const MeasureInput = store.MeasureInput;
pub const MeasureResult = store.MeasureResult;
pub const MeasureFn = store.MeasureFn;
pub const MeasureCtx = store.MeasureCtx;
pub const INITIAL_WORK_STACK_CAP = store.INITIAL_WORK_STACK_CAP;
pub const MAX_WORK_STACK_CAP = store.MAX_WORK_STACK_CAP;

pub const solve = solver.solve;
pub const solve_unrounded = solver.solve_unrounded;
pub const round_tree = snap.round_tree;
pub const round_half_toward_zero = snap.round_half_toward_zero;
pub const round_dp = snap.round_dp;

test {
    std.testing.refAllDecls(@This());
    _ = @import("style.zig");
    _ = @import("conformance_test.zig");
}

test "levi: a box contains its top-left edge and not its bottom-right edge" {
    const box: BoxRect = .{ .x = 2, .y = 3, .width = 4, .height = 5 };
    try std.testing.expect(box.contains(2, 3));
    try std.testing.expect(box.contains(5.5, 7.5));
    try std.testing.expect(!box.contains(6, 3));
    try std.testing.expect(!box.contains(2, 8));
}

test "levi: rem resolves through the layout env" {
    const pixels: LayoutEnv = .{ .rem_px = 16.0 };
    const cells: LayoutEnv = .{ .rem_px = 1.0 };
    try std.testing.expectEqual(@as(f32, 32.0), pixels.rem(2.0));
    try std.testing.expectEqual(@as(f32, 2.0), cells.rem(2.0));
}
