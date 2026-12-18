//! Layer 4 (Titan): Two-axis scroll viewport (`titan.layout.ScrollArea`,
//! docs/design/levi.md §5.4). Backed by Levi overflow + `ScrollHints` for L0 scroll-blit
//! acceleration and translating child render/hit origins cleanly on wheel/trackpad scroll.

const ymui = @import("ymui");
const kit_scroll = ymui.components.ScrollArea;

pub const Axis = kit_scroll.Axis;
pub const Axes = kit_scroll.Axes;
pub const Options = kit_scroll.Options;
pub const State = kit_scroll.State;
pub const Result = kit_scroll.Result;

pub const new = kit_scroll.new;
pub const begin = kit_scroll.begin;
pub const end = kit_scroll.end;
