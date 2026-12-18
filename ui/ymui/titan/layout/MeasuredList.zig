//! Layer 4 (Titan): Variable-height virtual list (`titan.layout.MeasuredList`,
//! docs/design/levi.md §5.4). Retains a bounded per-list height cache keyed by row key and
//! available width, anchors scroll position by row index so mutations above the viewport never
//! jump, and runs `build_row` only for the visible window `[first..end]`. Zero allocations/frame.

const ymui = @import("ymui");
const kit_measured = ymui.components.MeasuredList;

pub const CACHE_CAPACITY = kit_measured.CACHE_CAPACITY;
pub const VISIBLE_MAX = kit_measured.VISIBLE_MAX;
pub const State = kit_measured.State;
pub const Options = kit_measured.Options;
pub const new = kit_measured.new;
